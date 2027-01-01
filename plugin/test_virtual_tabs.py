"""Run: python -m unittest discover -s plugin -p 'test_*.py' -v"""

import base64
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import sqlite3
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import ProxyHandler, Request, build_opener

from virtual_tabs import Bridge, Store, configure


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.store = Store(self.temp.name)
        self.path = str(Path(self.temp.name) / "论文 'a', (1)|x.pdf")

    def call(self, op, **args):
        return self.store.dispatch(dict(op=op, **args))

    def test_group_lifecycle_preserves_tabs_and_history_across_restart(self):
        self.call("observe", path=self.path)
        group = self.call("create_group", name="研究 | papers")
        self.call("move", path=self.path, group_id=group["id"])
        self.assertEqual(self.call("snapshot")["tabs"][0]["group_id"], group["id"])
        # A fresh process sees the saved grouping.
        self.store = Store(self.temp.name)
        self.call("delete_group", group_id=group["id"])
        self.assertIsNone(self.call("snapshot")["tabs"][0]["group_id"])
        self.assertEqual(len(self.call("history")), 1)

    def test_remove_not_resurrected_by_observe_but_history_can_restore(self):
        self.call("observe", path=self.path)
        self.call("remove", path=self.path)
        self.call("observe", path=self.path)
        self.assertEqual(self.call("snapshot")["tabs"], [])
        self.assertEqual(self.call("history")[0]["visit_count"], 1)
        self.call("visit", path=self.path)
        self.assertEqual(len(self.call("snapshot")["tabs"]), 1)
        self.assertEqual(self.call("history")[0]["visit_count"], 2)

    def test_observation_deduplicates_and_counts_transitions_per_window(self):
        for _ in range(5):
            self.call("observe", path=self.path, window="1")
        self.call("observe", path=self.path + ".other", window="2")
        self.call("observe", path=self.path, window="1")
        self.assertEqual(next(r for r in self.call("history") if r["path"] == self.store.path_key(self.path))["visit_count"], 1)
        self.call("observe", path=self.path + ".other", window="1")
        self.call("observe", path=self.path, window="1")
        self.assertEqual(self.call("history")[0]["visit_count"], 2)

    def test_missing_group_move_rolls_back_without_losing_document(self):
        self.call("observe", path=self.path)
        with self.assertRaises(ValueError):
            self.call("move", path=self.path, group_id="deleted-group")
        self.assertEqual(len(self.call("snapshot")["tabs"]), 1)
        self.assertIsNone(self.call("snapshot")["tabs"][0]["group_id"])

    def test_duplicate_group_is_rejected_without_erasing_other_groups(self):
        self.call("create_group", name="Math")
        with self.assertRaises(sqlite3.IntegrityError):
            self.call("create_group", name=" Math ")
        self.assertEqual(len(self.call("snapshot")["groups"]), 1)

    def test_concurrent_writers_do_not_overwrite_each_other(self):
        def add(i):
            self.call("observe", path=self.path + str(i), window=str(i))
        with ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(add, range(40)))
        self.assertEqual(len(self.call("snapshot")["tabs"]), 40)

    def test_check_does_not_add_missing_file(self):
        self.assertFalse(self.call("check", path=self.path)["exists"])
        self.assertEqual(self.call("snapshot")["tabs"], [])

    def test_unknown_database_version_is_preserved(self):
        with self.store.connect() as db:
            db.execute("PRAGMA user_version=9")
        with self.assertRaises(ValueError):
            Store(self.temp.name)
        with self.store.connect() as db:
            self.assertEqual(db.execute("PRAGMA user_version").fetchone()[0], 9)


class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.server = Bridge(self.temp.name)
        self.thread = threading.Thread(target=self.server.run)
        self.thread.start()
        self.addCleanup(self.stop)
        self.opener = build_opener(ProxyHandler({}))

    def rpc(self, op, token=None, headers=None, **args):
        url = "http://127.0.0.1:{}/{}?{}".format(self.server.server_port,
            token or self.server.token, urlencode({"q": json.dumps(dict(op=op, **args))}))
        with self.opener.open(Request(url, headers=headers or {}), timeout=5) as response:
            return json.load(response)

    def stop(self):
        if self.thread.is_alive():
            self.server.stopping = True
            self.thread.join(3)
        self.assertFalse(self.thread.is_alive())

    def test_authenticated_request_and_single_ui_owner(self):
        self.assertTrue(self.rpc("hello")["ok"])
        owner = self.rpc("acquire_ui")["result"]
        self.assertFalse(self.rpc("acquire_ui")["result"])
        self.assertFalse(self.rpc("snapshot")["ok"])
        self.assertTrue(self.rpc("snapshot", owner=owner)["ok"])
        self.rpc("release_ui", owner="wrong")
        self.assertFalse(self.rpc("acquire_ui")["result"])
        self.rpc("release_ui", owner=owner)
        self.assertTrue(self.rpc("acquire_ui")["result"])

    def test_rejects_bad_token_and_browser_origin(self):
        for kwargs in ({"token": "wrong"}, {"headers": {"Origin": "http://example.test"}}):
            with self.assertRaises(HTTPError) as caught:
                self.rpc("hello", **kwargs)
            self.assertEqual(caught.exception.code, 403)

    def test_large_unicode_snapshot_roundtrip(self):
        owner = self.rpc("acquire_ui")["result"]
        for i in range(60):
            self.server.store.dispatch({"op": "observe", "path": str(Path(self.temp.name) / ("论文" * 40 + str(i) + ".pdf"))})
        result = self.rpc("snapshot", owner=owner)
        self.assertEqual(len(result["result"]["tabs"]), 60)
        self.assertIn("论文", result["result"]["tabs"][0]["path"])

    def test_second_service_cannot_replace_live_descriptor(self):
        info = self.server.descriptor.read_bytes()
        with self.assertRaises(sqlite3.OperationalError):
            Bridge(self.temp.name)
        self.assertEqual(self.server.descriptor.read_bytes(), info)

    @unittest.skipUnless(shutil.which("node"), "Node is optional; only used for JS development tests")
    def test_javascript_interaction_against_real_backend(self):
        result = subprocess.run([shutil.which("node"), str(Path(__file__).with_suffix(".js")), self.temp.name],
                                capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", errors="replace"))


class ConfigureTests(unittest.TestCase):
    def test_generated_bootstrap_handles_unicode_spaces_and_starts_service(self):
        with tempfile.TemporaryDirectory(prefix="virtual tabs ") as temporary:
            root = Path(temporary)
            output, data = root / "config 研究", root / "data 研究"
            configure(output, data, sys.executable)
            config = (output / "prefs_user.config").read_text(encoding="utf-8")
            starter = next(line for line in config.splitlines() if line.startswith("new_command"))
            code = starter.split(" -c ", 1)[1]
            self.assertFalse(any(c.isspace() for c in code))
            encoded = code.split("b64decode('", 1)[1].split("'", 1)[0]
            compile(base64.b64decode(encoded), "bootstrap", "exec")
            assignment = (output / "virtual_tabs.js").read_text(encoding="utf-8").splitlines()[1]
            self.assertEqual(json.loads(assignment.split(" = ", 1)[1][:-1]), str(data.resolve()))
            process = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                deadline = time.monotonic() + 8
                descriptor = data / "bridge.json"
                while not descriptor.is_file() and time.monotonic() < deadline and process.poll() is None:
                    time.sleep(0.05)
                self.assertTrue(descriptor.is_file())
                stopper = subprocess.run([sys.executable, str(Path(__file__).with_name("virtual_tabs.py")),
                    "stop", "--data-dir", str(data)], capture_output=True, timeout=8)
                self.assertEqual(stopper.returncode, 0, stopper.stderr)
                process.communicate(timeout=8)
                self.assertEqual(process.returncode, 0)
                self.assertFalse(descriptor.exists())
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate()


if __name__ == "__main__":
    unittest.main()

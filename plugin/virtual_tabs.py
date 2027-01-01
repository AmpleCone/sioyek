#!/usr/bin/env python3
"""Virtual-tab storage/bridge for Sioyek development. Python 3.9+, stdlib only."""

import argparse
import base64
import contextlib
import hmac
import json
import os
from pathlib import Path
import secrets
import shutil
import sqlite3
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlsplit
from urllib.request import ProxyHandler, build_opener
import uuid


PROTOCOL = 1
MAX_REQUEST = 65536
DATA_DIR = Path(os.environ.get("SIOYEK_VT_DATA_DIR", Path.home() / ".sioyek-virtual-tabs"))


class Store:
    def __init__(self, directory):
        self.directory = Path(directory).expanduser().resolve()
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.path = self.directory / "tabs.sqlite3"
        with self.connect() as db:
            version = db.execute("PRAGMA user_version").fetchone()[0]
            if version not in (0, PROTOCOL):
                raise ValueError("Unsupported database version; keep the existing file intact")
            db.executescript("""
                CREATE TABLE IF NOT EXISTS groups (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE);
                CREATE TABLE IF NOT EXISTS documents (
                    path TEXT PRIMARY KEY,
                    group_id TEXT REFERENCES groups(id) ON DELETE SET NULL,
                    active INTEGER NOT NULL DEFAULT 1,
                    added_at REAL NOT NULL, last_visited_at REAL NOT NULL,
                    visit_count INTEGER NOT NULL DEFAULT 1);
                CREATE INDEX IF NOT EXISTS active_group ON documents(active, group_id);
                CREATE TABLE IF NOT EXISTS observed (
                    window TEXT PRIMARY KEY, path TEXT NOT NULL);
                PRAGMA user_version = 1;
            """)
        with contextlib.suppress(OSError):
            self.path.chmod(0o600)

    @contextlib.contextmanager
    def connect(self):
        db = sqlite3.connect(str(self.path), timeout=5)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys = ON")
        try:
            with db:
                yield db
        finally:
            db.close()

    @staticmethod
    def path_key(path):
        if not isinstance(path, str) or not path or "\0" in path:
            raise ValueError("A document path is required")
        return os.path.normcase(os.path.realpath(os.path.expanduser(path)))

    def dispatch(self, request):
        op = request.get("op")
        if op == "hello":
            return {"protocol": PROTOCOL}
        with self.connect() as db:
            if op == "snapshot":
                return {
                    "groups": [dict(r) for r in db.execute("SELECT id, name FROM groups ORDER BY rowid")],
                    "tabs": [dict(r) for r in db.execute(
                        "SELECT path, group_id FROM documents WHERE active=1 ORDER BY added_at, rowid")],
                }
            if op == "history":
                return [dict(r) for r in db.execute(
                    "SELECT path, active, last_visited_at, visit_count FROM documents "
                    "ORDER BY last_visited_at DESC LIMIT 200")]
            if op in ("observe", "visit", "add"):
                path = self.path_key(request.get("path"))
                window = str(request.get("window", "default"))
                now = time.time()
                row = db.execute("SELECT active FROM documents WHERE path=?", (path,)).fetchone()
                previous = db.execute("SELECT path FROM observed WHERE window=?", (window,)).fetchone()
                if row is None:
                    db.execute("INSERT INTO documents(path, added_at, last_visited_at) VALUES(?,?,?)",
                               (path, now, now))
                elif op != "observe" or row["active"]:
                    # Sampling an unchanged document does not inflate visit counts.
                    if not previous or previous["path"] != path or not row["active"]:
                        db.execute("UPDATE documents SET last_visited_at=?, visit_count=visit_count+1 "
                                   "WHERE path=?", (now, path))
                    if op in ("visit", "add"):
                        db.execute("UPDATE documents SET active=1 WHERE path=?", (path,))
                db.execute("INSERT INTO observed(window,path) VALUES(?,?) "
                           "ON CONFLICT(window) DO UPDATE SET path=excluded.path", (window, path))
                return {"path": path}
            if op == "create_group":
                name = request.get("name")
                if not isinstance(name, str) or not name.strip() or len(name.strip()) > 200:
                    raise ValueError("Group name must contain 1 to 200 characters")
                name = name.strip()
                if any(ord(c) < 32 or ord(c) == 127 for c in name):
                    raise ValueError("Group name must not contain control characters")
                group_id = uuid.uuid4().hex
                db.execute("INSERT INTO groups(id,name) VALUES(?,?)", (group_id, name))
                return {"id": group_id, "name": name}
            if op == "delete_group":
                # ON DELETE SET NULL keeps every document and its usage history.
                db.execute("DELETE FROM groups WHERE id=?", (request.get("group_id"),))
                return True
            if op in ("move", "remove", "check"):
                path = self.path_key(request.get("path"))
                if op == "check":
                    return {"path": path, "exists": Path(path).is_file()}
                if op == "move":
                    group = request.get("group_id")
                    if group is not None and not db.execute("SELECT 1 FROM groups WHERE id=?", (group,)).fetchone():
                        raise ValueError("Group no longer exists; reopen the menu")
                    changed = db.execute("UPDATE documents SET group_id=? WHERE path=? AND active=1",
                                         (group, path)).rowcount
                    if not changed:
                        raise ValueError("Document is not an active virtual tab")
                else:
                    db.execute("UPDATE documents SET active=0 WHERE path=?", (path,))
                return True
            raise ValueError("Unknown operation")


def atomic_json(path, value):
    fd, temporary = tempfile.mkstemp(prefix=".bridge-", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(value, stream, ensure_ascii=False)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(temporary)


class Bridge(HTTPServer):
    allow_reuse_address = True

    def __init__(self, directory, idle_seconds=1800):
        self.store = Store(directory)
        # A separate SQLite transaction is an OS-released, cross-platform service lock.
        self.lease = sqlite3.connect(str(self.store.directory / "service.sqlite3"), timeout=0,
                                     check_same_thread=False)
        try:
            self.lease.execute("BEGIN EXCLUSIVE")
            super().__init__(("127.0.0.1", 0), Handler)
        except Exception:
            self.lease.close()
            raise
        self.token = secrets.token_urlsafe(32)
        self.last_request = time.monotonic()
        self.idle_seconds = idle_seconds
        self.timeout = 1
        self.descriptor = self.store.directory / "bridge.json"
        self.info = {"protocol": PROTOCOL, "port": self.server_port, "token": self.token}
        atomic_json(self.descriptor, self.info)
        self.stopping = False
        self.ui_owner = None
        self.ui_until = 0

    def dispatch(self, request):
        op = request.get("op")
        owner = request.get("owner")
        if op == "acquire_ui":
            if self.ui_owner and self.ui_until > time.monotonic():
                return False
            self.ui_owner = secrets.token_hex(16)
            self.ui_until = time.monotonic() + 86400
            return self.ui_owner
        if op == "release_ui":
            if owner == self.ui_owner:
                self.ui_owner = None
            return True
        if op == "shutdown":
            self.stopping = True
            return True
        if op not in ("hello",) and (not owner or owner != self.ui_owner):
            raise ValueError("This command no longer owns the menu; try again")
        return self.store.dispatch(request)

    def run(self):
        try:
            while not self.stopping:
                self.handle_request()
                # Never expire a server while a native selector is awaiting input.
                ui_active = self.ui_owner and self.ui_until > time.monotonic()
                if not ui_active and time.monotonic() - self.last_request > self.idle_seconds:
                    break
        finally:
            self.server_close()
            try:
                if json.loads(self.descriptor.read_text(encoding="utf-8")) == self.info:
                    self.descriptor.unlink()
            except (OSError, ValueError):
                pass
            self.lease.close()


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(5)

    def log_message(self, *_):
        pass

    def do_GET(self):
        self.connection.settimeout(5)
        expected_host = "127.0.0.1:{}".format(self.server.server_port)
        if self.headers.get("Host") != expected_host or self.headers.get("Origin"):
            self.send_error(403)
            return
        parsed = urlsplit(self.path)
        if not hmac.compare_digest(parsed.path, "/" + self.server.token):
            self.send_error(403)
            return
        self.server.last_request = time.monotonic()
        try:
            if len(parsed.query) > MAX_REQUEST:
                raise ValueError("Request is too large")
            request = json.loads(parse_qs(parsed.query, strict_parsing=True)["q"][0])
            if not isinstance(request, dict):
                raise ValueError("Expected an object")
            result = {"ok": True, "result": self.server.dispatch(request)}
        except (ValueError, KeyError, TypeError, sqlite3.Error) as error:
            result = {"ok": False, "error": str(error)}
        body = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


COMMANDS = {
    "tabs": "browse", "tab_add": "add", "tab_remove": "removeCurrent",
    "tab_manage": "manage", "tab_next": "next", "tab_prev": "previous",
    "tab_group_create": "createGroup", "tab_group_move": "moveCurrent",
    "tab_group_delete": "deleteGroup", "tab_history": "history",
}


def configure(output, directory, python):
    output = Path(output).resolve()
    output.mkdir(parents=True, exist_ok=True)
    directory = Path(directory).expanduser().resolve()
    source = Path(__file__).with_name("virtual_tabs.js")
    bridge = output / "virtual_tabs.js"
    bridge.write_text(source.read_text(encoding="utf-8").replace(
        'var VT_DATA_DIR = "";', 'var VT_DATA_DIR = ' + json.dumps(str(directory)) + ';'), encoding="utf-8")
    script = str(Path(__file__).resolve())
    # Sioyek splits external commands on whitespace before launching them. Keep
    # the -c argument whitespace/quote-safe on both QProcess and ShellExecute.
    bootstrap = "import runpy,sys;sys.argv={!r};runpy.run_path({!r},run_name='__main__')".format(
        [script, "serve", "--data-dir", str(directory)], script)
    encoded = base64.b64encode(bootstrap.encode("utf-8")).decode("ascii")
    executable_path = shutil.which(str(python)) or str(Path(python).expanduser().resolve())
    if not Path(executable_path).is_file():
        raise ValueError("Python executable does not exist: " + executable_path)
    executable = executable_path.replace(" ", "\\ ")
    lines = ["# Generated by plugin/virtual_tabs.py; append to prefs_user.config.",
             "new_command _vt_start {} -c exec(__import__('base64').b64decode('{}'))".format(executable, encoded)]
    lines.extend("new_async_js_command _{} {}::{}".format(name, bridge.as_posix(), entry)
                 for name, entry in COMMANDS.items())
    (output / "prefs_user.config").write_text("\n".join(lines) + "\n", encoding="utf-8")
    (output / "keys_user.config").write_text(
        "# Suggested bindings; append/change to suit your existing keys.\n"
        "_tabs gT\n_tab_manage gM\n_tab_add gA\n_tab_remove gX\n"
        "_tab_next ]t\n_tab_prev [t\n_tab_group_create gC\n"
        "_tab_group_move gV\n_tab_group_delete gD\n_tab_history gH\n", encoding="utf-8")
    print("Generated configuration in {}".format(output))
    print("Append prefs_user.config and optional keys_user.config to your Sioyek user configuration.")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    serve = sub.add_parser("serve", help="Run the on-demand loopback storage service")
    serve.add_argument("--data-dir", type=Path, default=DATA_DIR)
    serve.add_argument("--idle-seconds", type=float, default=1800)
    config = sub.add_parser("configure", help="Generate config snippets; never edit user config")
    config.add_argument("--output", type=Path, default=Path(__file__).with_name("generated"))
    config.add_argument("--data-dir", type=Path, default=DATA_DIR)
    config.add_argument("--python", default=sys.executable)
    stop = sub.add_parser("stop", help="Stop the service (also recovers an abandoned menu lock)")
    stop.add_argument("--data-dir", type=Path, default=DATA_DIR)
    args = parser.parse_args(argv)
    if args.command == "configure":
        configure(args.output, args.data_dir, args.python)
    elif args.command == "stop":
        descriptor = args.data_dir.expanduser() / "bridge.json"
        if not descriptor.is_file():
            print("Service is not running")
            return
        info = json.loads(descriptor.read_text(encoding="utf-8"))
        from urllib.parse import urlencode
        url = "http://127.0.0.1:{}/{}?{}".format(
            int(info["port"]), info["token"], urlencode({"q": json.dumps({"op": "shutdown"})}))
        with build_opener(ProxyHandler({})).open(url, timeout=5) as response:
            response.read()
        print("Service stopped; data kept")
    else:
        try:
            Bridge(args.data_dir, args.idle_seconds).run()
        except sqlite3.OperationalError as error:
            if "locked" not in str(error):
                raise
            # Another launch already owns this data directory.
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()

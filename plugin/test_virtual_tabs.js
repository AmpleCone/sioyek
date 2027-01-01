/* Invoked by the Python suite; mocks the native UI, uses the real HTTP/SQLite backend. */
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const {Worker} = require("node:worker_threads");

const directory = process.argv[2];
const info = JSON.parse(fs.readFileSync(path.join(directory, "bridge.json"), "utf8"));
const responseBuffer = new SharedArrayBuffer(4 * 1024 * 1024);
const flags = new Int32Array(responseBuffer, 0, 2);
const bytes = new Uint8Array(responseBuffer, 8);
const worker = new Worker(`
    const {parentPort,workerData} = require('node:worker_threads');
    const http = require('node:http');
    const flags = new Int32Array(workerData,0,2);
    const bytes = new Uint8Array(workerData,8);
    function finish(body) {
        if (body.length > bytes.length) body=Buffer.from('test response too large');
        bytes.set(body); Atomics.store(flags,1,body.length);
        Atomics.store(flags,0,1); Atomics.notify(flags,0);
    }
    parentPort.on('message',url=>{
        const request=http.get(url,response=>{
            const chunks=[];
            response.on('data',chunk=>chunks.push(chunk));
            response.on('end',()=>finish(Buffer.concat(chunks)));
        });
        request.setTimeout(4000,()=>request.destroy(new Error('timeout')));
        request.on('error',error=>finish(Buffer.from(error.message)));
    });`, {eval: true, workerData: responseBuffer});
worker.unref();
function http(url) {
    Atomics.store(flags, 0, 0);
    worker.postMessage(url);
    assert.notEqual(Atomics.wait(flags, 0, 0, 5000), "timed-out");
    return Buffer.from(bytes.slice(0, Atomics.load(flags, 1))).toString("utf8");
}
function rpc(payload) {
    const response = JSON.parse(http(`http://127.0.0.1:${info.port}/${info.token}?q=${encodeURIComponent(JSON.stringify(payload))}`));
    assert.ok(response.ok, response.error);
    return response.result;
}
function stored(op, args = {}) {
    const owner = rpc({op: "acquire_ui"});
    assert.ok(owner, "previous UI operation must release its lease");
    try { return rpc({op, owner, ...args}); }
    finally { rpc({op: "release_ui", owner}); }
}

const a = path.join(directory, process.platform === "win32" ? "论文 'a', (1)-x.pdf" : "论文 'a', (1)|x.pdf");
const b = path.join(directory, "other.pdf");
fs.writeFileSync(a, "fake PDF; native opener is mocked");
fs.writeFileSync(b, "fake PDF; native opener is mocked");
let current = a;
let menus = [];
let prompts = [];
let notifications = [];
let failOpen = false;

function decodeMacro(macro) {
    const match = /^(\w+)(?:\((.*)\))?$/s.exec(macro);
    assert.ok(match, macro);
    if (match[2] === undefined) { return [match[1], ""]; }
    const arg = match[2];
    assert.ok(arg[0] === "'" && arg[arg.length - 1] === "'", macro);
    return [match[1], arg.slice(1, -1).replace(/\\(['\\,])/g, "$1")];
}
const context = vm.createContext({console, sioyek_api: {
    read_file(file) { return fs.existsSync(file) ? fs.readFileSync(file, "utf8") : ""; },
    perform_network_request: http,
    get_json_state() { return {document_path: current, window_id: 1}; },
    run_macro_on_main_thread(macro) {
        const [name, arg] = decodeMacro(macro);
        if (name === "set_status_string") { notifications.push(arg); return ""; }
        if (name === "show_text_prompt") { return prompts.shift() || ""; }
        if (name === "get_state_json") { return JSON.stringify([{document_path: current, window_id: 1}]); }
        if (name === "goto_tab") {
            assert.ok(fs.existsSync(arg), arg);
            if (!failOpen) { current = arg; }
            return "";
        }
        if (name === "show_custom_options") {
            const options = arg.split("|");
            assert.equal(new Set(options).size, options.length, "native list labels must be unique");
            assert.ok(menus.length, "unexpected selector");
            const selection = menus.shift();
            return selection === null ? "" : options[selection];
        }
        throw new Error("Unexpected native macro: " + name);
    }
}});
const script = fs.readFileSync(path.join(__dirname, "virtual_tabs.js"), "utf8").replace(
    'var VT_DATA_DIR = "";', `var VT_DATA_DIR = ${JSON.stringify(directory)};`);
vm.runInContext(script, context);
function run(entry) { vm.runInContext(entry + "()", context); }
function assertFile(actual, expected) {
    assert.equal(fs.statSync(actual).dev, fs.statSync(expected).dev);
    assert.equal(fs.statSync(actual).ino, fs.statSync(expected).ino);
}

// Create/move/browse with characters that would otherwise split native options.
prompts.push("研究 | papers"); run("createGroup");
menus.push(1); run("moveCurrent");
let state = stored("snapshot");
assert.equal(state.groups[0].name, "研究 | papers");
assert.equal(state.tabs[0].group_id, state.groups[0].id);
menus.push(2, 1); run("browse");
assertFile(current, a);

// Cancelling releases ownership and leaves group metadata unchanged.
prompts.push(""); run("createGroup");
menus.push(null); run("browse");
assert.equal(stored("snapshot").groups.length, 1);

// Cycling and remove-current use the real backend and keep usage history.
stored("add", {path: b, window: "1"});
run("next"); assertFile(current, b);
run("removeCurrent"); assertFile(current, a);
assert.equal(stored("snapshot").tabs.length, 1);
assert.equal(stored("history").length, 2);

// Failed native opening must not remove the current virtual tab.
stored("add", {path: b, window: "2"});
failOpen = true; run("removeCurrent"); failOpen = false;
assert.equal(stored("snapshot").tabs.length, 2);
assertFile(current, a);
stored("remove", {path: b});

// Last removal leaves the PDF displayed; observation doesn't resurrect it.
run("removeCurrent");
menus.push(null); run("browse");
assert.equal(stored("snapshot").tabs.length, 0);
assertFile(current, a);
run("add");
assert.equal(stored("snapshot").tabs.length, 1);

// Group deletion ungroups documents; history can restore a removed tab.
menus.push(0); run("deleteGroup");
state = stored("snapshot");
assert.equal(state.groups.length, 0);
assert.equal(state.tabs[0].group_id, null);
run("removeCurrent");
menus.push(0); run("history");
assert.equal(stored("snapshot").tabs.length, 1);
assert.equal(menus.length, 0);
assert.ok(notifications.some(text => text.includes("could not open")));
console.log("JS/native-UI mock + real backend integration passed");

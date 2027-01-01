/* Sioyek development async extension. Generated copies set the data directory. */
var VT_DATA_DIR = "";
var VirtualTabs = (function () {
    function quote(value) {
        return "'" + String(value).replace(/\\/g, "\\\\").replace(/'/g, "\\'") + "'";
    }
    function command(name, args) {
        return sioyek_api.run_macro_on_main_thread(
            name + (args && args.length ? "(" + args.map(quote).join(",") + ")" : ""), true);
    }
    function notify(message) {
        command("set_status_string", ["[Virtual tabs] " + message]);
    }
    function dataDirectory() {
        if (VT_DATA_DIR) { return VT_DATA_DIR; }
        var env = sioyek_api.get_environment_variable("SIOYEK_VT_DATA_DIR");
        var home = sioyek_api.get_environment_variable("HOME") ||
            sioyek_api.get_environment_variable("USERPROFILE");
        if (!env && !home) { throw new Error("Generate configuration with virtual_tabs.py configure first"); }
        return env || home + "/.sioyek-virtual-tabs";
    }
    function readBridge() {
        try {
            var info = JSON.parse(sioyek_api.read_file(dataDirectory() + "/bridge.json"));
            if (info.protocol !== 1 || typeof info.port !== "number" ||
                info.port < 1 || info.port > 65535 ||
                !/^[A-Za-z0-9_-]{32,64}$/.test(info.token)) { return null; }
            return info;
        } catch (error) { return null; }
    }
    function request(info, payload) {
        // This API reads on QNetworkReply::finished, unlike the headers API's
        // first-readyRead result. Unicode and large lists survive chunking.
        var text = sioyek_api.perform_network_request(
            "http://127.0.0.1:" + info.port + "/" + info.token +
            "?q=" + encodeURIComponent(JSON.stringify(payload)));
        if (!text) { throw new Error("Storage service is unavailable"); }
        var response = JSON.parse(text);
        if (!response.ok) { throw new Error(response.error || "Storage request failed"); }
        return response.result;
    }
    function connect() {
        var info = readBridge();
        if (info) {
            try {
                if (request(info, {op: "hello"}).protocol === 1) { return info; }
            } catch (error) { /* Stale descriptor: start a new service. */ }
        }
        command("_vt_start");
        for (var attempt = 0; attempt < 30; attempt++) {
            info = readBridge();
            if (info) {
                try {
                    if (request(info, {op: "hello"}).protocol === 1) { return info; }
                } catch (error) { /* The process may still be starting. */ }
            }
            command("wait", ["100"]);
        }
        throw new Error("Cannot start storage service; check _vt_start and Python in prefs_user.config");
    }
    function display(value) {
        return String(value).replace(/[|\x00-\x1f\x7f]/g, " ");
    }
    function choose(items) {
        if (!items.length) { return null; }
        // Labels are unique even for same-named PDFs, groups and reserved labels.
        var labels = items.map(function (item, i) { return (i + 1) + ". " + display(item.label); });
        var selected = command("show_custom_options", [labels.join("|")]);
        var index = labels.indexOf(selected);
        return index < 0 ? null : items[index]; // Escape returns the empty result.
    }
    function title(path) {
        var parts = path.replace(/\\/g, "/").split("/");
        return parts[parts.length - 1] + "  —  " + path;
    }
    function samePath(a, b) {
        a = String(a); b = String(b);
        if (/^[A-Za-z]:[\\/]/.test(a) || a.indexOf("\\\\") === 0) {
            a = a.replace(/\\/g, "/").toLowerCase();
            b = b.replace(/\\/g, "/").toLowerCase();
        }
        return a === b;
    }
    function snapshot(ctx) { return ctx.rpc({op: "snapshot"}); }
    function open(ctx, path) {
        var checked = ctx.rpc({op: "check", path: path});
        if (!checked.exists) { notify("File not found: " + path); return false; }
        command("goto_tab", [checked.path]);
        var states = JSON.parse(command("get_state_json"));
        // goto_tab can activate a different window, leaving this window unchanged.
        var opened = states.filter(function (state) {
            return state.document_path && samePath(state.document_path, checked.path);
        });
        if (!opened.length) { notify("Sioyek could not open: " + path); return false; }
        ctx.rpc({op: "visit", path: checked.path, window: String(opened[0].window_id)});
        return true;
    }
    function groupChoices(state) {
        return [{label: "Ungrouped", id: null}].concat(state.groups.map(function (group) {
            return {label: group.name, id: group.id};
        }));
    }
    function move(ctx, path) {
        var selected = choose(groupChoices(snapshot(ctx)));
        if (!selected) { return; }
        ctx.rpc({op: "move", path: path, group_id: selected.id});
        notify("Moved to " + selected.label);
    }
    function removePath(ctx, path) {
        var state = snapshot(ctx);
        var index = -1;
        state.tabs.forEach(function (tab, i) { if (samePath(tab.path, path)) { index = i; } });
        if (index < 0) { notify("Current document is not an active virtual tab"); return; }
        var isCurrent = ctx.path && samePath(path, ctx.path);
        if (isCurrent && state.tabs.length > 1) {
            var next = state.tabs[(index + 1) % state.tabs.length].path;
            if (!open(ctx, next)) { return; } // Keep the tab if switching failed.
        }
        ctx.rpc({op: "remove", path: path});
        notify(isCurrent && state.tabs.length === 1 ?
            "Removed last virtual tab; the PDF remains displayed" : "Removed virtual tab; history kept");
    }
    var actions = {
        browse: function (ctx) {
            while (true) {
                var state = snapshot(ctx);
                var groups = [{label: "All documents (" + state.tabs.length + ")", all: true}];
                groups = groups.concat(groupChoices(state).map(function (group) {
                    var count = state.tabs.filter(function (tab) { return tab.group_id === group.id; }).length;
                    return {label: group.label + " (" + count + ")", id: group.id};
                }));
                var group = choose(groups);
                if (!group) { return; }
                var tabs = state.tabs.filter(function (tab) { return group.all || tab.group_id === group.id; });
                var selection = choose([{label: "← Back to groups", back: true}].concat(tabs.map(function (tab) {
                    return {label: title(tab.path), path: tab.path};
                })));
                if (!selection) { return; }
                if (!selection.back) { open(ctx, selection.path); return; }
            }
        },
        add: function (ctx) {
            if (!ctx.path) { throw new Error("Open a document first"); }
            ctx.rpc({op: "add", path: ctx.path, window: ctx.window});
            notify("Added current document");
        },
        removeCurrent: function (ctx) {
            if (ctx.path) { removePath(ctx, ctx.path); }
        },
        manage: function (ctx) {
            var selected = choose(snapshot(ctx).tabs.map(function (tab) {
                return {label: title(tab.path), path: tab.path};
            }));
            if (!selected) { return; }
            var action = choose([{label: "Open", action: "open"},
                {label: "Move to group", action: "move"}, {label: "Remove virtual tab", action: "remove"}]);
            if (!action) { return; }
            if (action.action === "open") { open(ctx, selected.path); }
            if (action.action === "move") { move(ctx, selected.path); }
            if (action.action === "remove") { removePath(ctx, selected.path); }
        },
        next: function (ctx) { cycle(ctx, 1); },
        previous: function (ctx) { cycle(ctx, -1); },
        createGroup: function (ctx) {
            var name = command("show_text_prompt", ["Group name"]);
            if (name && name.trim()) {
                ctx.rpc({op: "create_group", name: name});
                notify("Created group: " + name.trim());
            }
        },
        moveCurrent: function (ctx) {
            if (ctx.path) { move(ctx, ctx.path); }
        },
        deleteGroup: function (ctx) {
            var group = choose(snapshot(ctx).groups.map(function (g) { return {label: g.name, id: g.id}; }));
            if (!group) { return; }
            ctx.rpc({op: "delete_group", group_id: group.id});
            notify("Deleted group; documents moved to Ungrouped");
        },
        history: function (ctx) {
            var rows = ctx.rpc({op: "history"});
            var selected = choose(rows.map(function (row) {
                return {label: (row.active ? "[active] " : "[removed] ") + title(row.path) +
                    "  visits: " + row.visit_count, path: row.path};
            }));
            if (selected) { open(ctx, selected.path); }
        }
    };
    function cycle(ctx, direction) {
        var tabs = snapshot(ctx).tabs;
        if (!tabs.length) { notify("No virtual tabs"); return; }
        var index = -1;
        tabs.forEach(function (tab, i) { if (samePath(tab.path, ctx.path)) { index = i; } });
        var target = index < 0 ? (direction > 0 ? 0 : tabs.length - 1) :
            (index + direction + tabs.length) % tabs.length;
        open(ctx, tabs[target].path);
    }
    function run(action) {
        var info = null;
        var owner = null;
        try {
            info = connect();
            owner = request(info, {op: "acquire_ui"});
            if (!owner) {
                // Do not run a status macro: another invocation owns pending_command_instance.
                console.log("Virtual tabs: finish or cancel the existing menu first");
                return;
            }
            var current = sioyek_api.get_json_state();
            var ctx = {
                path: current.document_path || "",
                window: String(current.window_id === undefined ? "default" : current.window_id),
                rpc: function (payload) { payload.owner = owner; return request(info, payload); }
            };
            if (ctx.path) { ctx.rpc({op: "observe", path: ctx.path, window: ctx.window}); }
            actions[action](ctx);
        } catch (error) {
            notify(String(error.message || error));
            console.log("Virtual tabs: " + String(error.stack || error));
        } finally {
            if (info && owner) {
                try { request(info, {op: "release_ui", owner: owner}); } catch (ignored) { /* Server stopped. */ }
            }
        }
    }
    return {run: run, quote: quote, display: display, samePath: samePath};
}());

function browse() { VirtualTabs.run("browse"); }
function add() { VirtualTabs.run("add"); }
function removeCurrent() { VirtualTabs.run("removeCurrent"); }
function manage() { VirtualTabs.run("manage"); }
function next() { VirtualTabs.run("next"); }
function previous() { VirtualTabs.run("previous"); }
function createGroup() { VirtualTabs.run("createGroup"); }
function moveCurrent() { VirtualTabs.run("moveCurrent"); }
function deleteGroup() { VirtualTabs.run("deleteGroup"); }
function history() { VirtualTabs.run("history"); }

pragma Singleton

import QtQuick
import Quickshell

// Shared Service: the Compositor Model (Outputs, Workspaces, Windows and the
// Focused Window) and the commands that act on it, kept up to date from
// saturnctl. Objects have the protocol's fields (docs/saturnctl-protocol.md),
// e.g. a Workspace is {id, index, name, output, is_active, is_focused,
// is_urgent}. Every list is replaced whole on each change, so bindings on
// these properties update automatically.
//
// While saturnctl is unreachable, the last known state is kept and
// `available` is false.
Singleton {
    id: root

    // "niri", "hyprland", or "none"; "" until known.
    property string compositor: ""
    // saturnctl's session.info answer; null until known.
    property var session: null
    // There is a live Compositor Model to show and act on.
    readonly property bool available: Saturnctl.ready && compositor !== "" && compositor !== "none"

    property var outputs: []
    property var workspaces: []
    property var windows: []
    // The Focused Window, or null.
    property var focusedWindow: null

    readonly property var focusedOutput: outputs.find(o => o.is_focused) ?? null
    readonly property var focusedWorkspace: workspaces.find(w => w.is_focused) ?? null

    // The Workspaces on one Output, in order.
    function workspacesOn(outputName) {
        return workspaces.filter(w => w.output === outputName);
    }

    // The Windows on one Workspace.
    function windowsOn(workspaceId) {
        return windows.filter(w => w.workspace_id === workspaceId);
    }

    // Commands. callback(result, error) is optional; the resulting change
    // arrives as an update of the lists above, not through the callback.
    function focusWindow(id, callback) {
        Saturnctl.request("windows.focus", {
            id: id
        }, callback);
    }

    function closeWindow(id, callback) {
        Saturnctl.request("windows.close", {
            id: id
        }, callback);
    }

    function activateWorkspace(id, callback) {
        Saturnctl.request("workspaces.activate", {
            id: id
        }, callback);
    }

    function fetchSession() {
        Saturnctl.request("session.info", {}, (info, err) => {
            if (err)
                return;
            root.session = info;
            root.compositor = info.connected ? info.compositor : "none";
        });
    }

    // Used only when this Service is created after the connection is ready:
    // the initial `state` event has been sent already, so ask for each list.
    function fetchAll() {
        fetchSession();
        Saturnctl.request("outputs.list", {}, (r, err) => {
            if (!err)
                root.outputs = r;
        });
        Saturnctl.request("workspaces.list", {}, (r, err) => {
            if (!err)
                root.workspaces = r;
        });
        Saturnctl.request("windows.list", {}, (r, err) => {
            if (!err)
                root.windows = r;
        });
        Saturnctl.request("windows.focused", {}, (r, err) => {
            if (!err)
                root.focusedWindow = r;
        });
    }

    Connections {
        target: Saturnctl

        // On every (re)connection; the lists themselves arrive in the
        // `state` event that follows the subscription.
        function onReadyChanged() {
            if (Saturnctl.ready)
                root.fetchSession();
        }

        function onEvent(name, data) {
            switch (name) {
            case "state":
                root.outputs = data.outputs;
                root.workspaces = data.workspaces;
                root.windows = data.windows;
                root.focusedWindow = data.focused_window;
                break;
            case "outputs.changed":
                root.outputs = data;
                break;
            case "workspaces.changed":
                root.workspaces = data;
                break;
            case "windows.changed":
                root.windows = data;
                break;
            case "focus.changed":
                root.focusedWindow = data;
                break;
            }
        }
    }

    Component.onCompleted: {
        if (Saturnctl.ready)
            fetchAll();
    }
}

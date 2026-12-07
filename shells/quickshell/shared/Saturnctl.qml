pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io

// The Shared layer's single connection to saturnctl, the Daemon
// (docs/saturnctl-protocol.md). It connects, checks the protocol version,
// subscribes to every topic, and reconnects with backoff when the Daemon goes
// away. Services (Compositor, System) build on `request()` and `event`;
// Themes use those Services, never this connection.
Singleton {
    id: root

    // The protocol version this client speaks; see PROTOCOL_VERSION in saturnctl.
    readonly property int protocolVersion: 1

    // $SATURNCTL_SOCKET, else $XDG_RUNTIME_DIR/saturnctl.sock, as in saturnctl.
    readonly property string socketPath: {
        const override = Quickshell.env("SATURNCTL_SOCKET");
        if (override)
            return override;
        const runtimeDir = Quickshell.env("XDG_RUNTIME_DIR");
        return (runtimeDir ? runtimeDir : "/tmp") + "/saturnctl.sock";
    }

    // The socket is open.
    readonly property bool connected: socket.connected
    // Connected to a Daemon that speaks our protocol version, and subscribed.
    // Services wait for this before asking for data.
    readonly property bool ready: socket.connected && compatible && subscribed
    // The Daemon's daemon.info answer: {name, version, protocol_version, pid}.
    property var daemonInfo: null
    // The latest connection problem, for display or logs; "" when none.
    property string lastError: ""

    // Every event the Daemon sends, e.g. ("workspaces.changed", [...]).
    signal event(string name, var data)

    property bool compatible: false
    property bool subscribed: false
    property int nextId: 1
    property var pending: ({})
    property int retryMs: 500

    // Sends one request. callback(result, error) is called with the result,
    // or with error = {code, message} using the protocol's error codes plus
    // "disconnected" when the connection is not available or drops first.
    function request(method, params, callback) {
        if (!socket.connected) {
            if (callback)
                callback(null, {
                    code: "disconnected",
                    message: "not connected to saturnctl"
                });
            return;
        }
        const id = nextId++;
        if (callback)
            pending[id] = callback;
        socket.write(JSON.stringify({
            id: id,
            method: method,
            params: params ? params : {}
        }) + "\n");
        socket.flush();
    }

    function handleLine(line) {
        if (line.trim() === "")
            return;
        let msg;
        try {
            msg = JSON.parse(line);
        } catch (e) {
            console.warn("saturnctl: ignoring a line that is not JSON:", line);
            return;
        }
        if (msg.event !== undefined) {
            root.event(msg.event, msg.data);
            return;
        }
        const callback = pending[msg.id];
        if (callback === undefined)
            return;
        delete pending[msg.id];
        callback(msg.error ? null : msg.result, msg.error ? msg.error : null);
    }

    function onSocketConnected() {
        retryMs = 500;
        lastError = "";
        request("daemon.info", {}, (info, err) => {
            if (err) {
                lastError = "daemon.info failed: " + err.message;
                return;
            }
            daemonInfo = info;
            if (info.protocol_version !== protocolVersion) {
                lastError = "saturnctl speaks protocol " + info.protocol_version + ", this Shell speaks " + protocolVersion;
                console.warn("saturnctl:", lastError);
                return;
            }
            compatible = true;
            request("subscribe", {}, (result, subErr) => {
                if (subErr) {
                    lastError = "subscribe failed: " + subErr.message;
                    return;
                }
                subscribed = true;
            });
        });
    }

    function onSocketDisconnected() {
        compatible = false;
        subscribed = false;
        const dropped = pending;
        pending = {};
        for (const id in dropped)
            dropped[id](null, {
                code: "disconnected",
                message: "the connection to saturnctl dropped"
            });
        retry.restart();
    }

    Socket {
        id: socket

        path: root.socketPath
        connected: true

        parser: SplitParser {
            onRead: data => root.handleLine(data)
        }

        onConnectionStateChanged: connected ? root.onSocketConnected() : root.onSocketDisconnected()

        onError: error => {
            // QLocalSocket::LocalSocketError values.
            const names = ["connection refused", "connection closed", "socket not found", "permission denied"];
            const reason = error >= 0 && error < names.length ? names[error] : "socket error " + error;
            root.lastError = "cannot reach saturnctl at " + root.socketPath + ": " + reason;
            retry.restart();
        }
    }

    // Reconnects with backoff, from 0.5 s up to 5 s between attempts.
    Timer {
        id: retry

        interval: root.retryMs
        onTriggered: {
            if (socket.connected)
                return;
            root.retryMs = Math.min(root.retryMs * 2, 5000);
            socket.connected = true;
        }
    }
}

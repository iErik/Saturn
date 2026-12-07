pragma Singleton

import QtQuick
import Quickshell

// Shared Service: system information from saturnctl. `host` rarely changes;
// `stats` is refreshed every 2 seconds by the Daemon. Objects have the
// protocol's fields (docs/saturnctl-protocol.md).
Singleton {
    id: root

    // {hostname, kernel, arch, os_id, os_name, os_pretty_name, os_version}; null until known.
    property var host: null
    // {uptime_seconds, load: [1m, 5m, 15m], cpu: {usage_percent, cores},
    //  memory: {total, available, used, ...}} with sizes in bytes; null until known.
    property var stats: null

    readonly property bool available: Saturnctl.ready && stats !== null

    function fetchHost() {
        Saturnctl.request("system.host", {}, (r, err) => {
            if (!err)
                root.host = r;
        });
    }

    Connections {
        target: Saturnctl

        // Stats arrive as an event right after the subscription.
        function onReadyChanged() {
            if (Saturnctl.ready)
                root.fetchHost();
        }

        function onEvent(name, data) {
            if (name === "system.stats")
                root.stats = data;
        }
    }

    Component.onCompleted: {
        if (!Saturnctl.ready)
            return;
        fetchHost();
        Saturnctl.request("system.stats", {}, (r, err) => {
            if (!err)
                root.stats = r;
        });
    }
}

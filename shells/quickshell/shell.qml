// The Quickshell Shell's entry point. It will create the Shared layer and load
// the Active Theme (docs/architecture.md §2); for now it only exposes the
// Shared layer over IPC, so it can be inspected while there is no Theme:
//
//   qs -p shells/quickshell ipc call saturn status
//   qs -p shells/quickshell ipc call saturn workspaces

import QtQuick
import Quickshell
import Quickshell.Io
import qs.shared

ShellRoot {
    IpcHandler {
        target: "saturn"

        // Connection and Service summary as JSON.
        function status(): string {
            return JSON.stringify({
                connected: Saturnctl.connected,
                ready: Saturnctl.ready,
                last_error: Saturnctl.lastError,
                daemon: Saturnctl.daemonInfo,
                compositor: Compositor.compositor,
                available: Compositor.available,
                outputs: Compositor.outputs.length,
                workspaces: Compositor.workspaces.length,
                windows: Compositor.windows.length,
                focused_window: Compositor.focusedWindow ? Compositor.focusedWindow.id : null,
                focused_workspace: Compositor.focusedWorkspace ? Compositor.focusedWorkspace.id : null,
                hostname: System.host ? System.host.hostname : null,
                cpu_percent: System.stats ? System.stats.cpu.usage_percent : null
            });
        }

        function workspaces(): string {
            return JSON.stringify(Compositor.workspaces);
        }

        function activateWorkspace(id: string): void {
            Compositor.activateWorkspace(id);
        }
    }
}

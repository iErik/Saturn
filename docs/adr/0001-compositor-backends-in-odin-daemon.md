# Compositor Backends live in a separate daemon written in Odin

The Compositor Backends and system Services run in **saturnctl**, a separate daemon process written in Odin. The Shell reaches them over a Unix socket using a newline-delimited JSON protocol ([`docs/saturnctl-protocol.md`](../saturnctl-protocol.md)). They do not run as a QML adapter layer inside Quickshell. The daemon lets the Backends be tested on their own and keeps compositor logic out of QML. It also lets other tools (scripts, launchers, other bars) use the same Compositor Model through the `saturnctl` CLI or the socket. Odin was the project owner's choice of language for the daemon.

## Considered Options

- **Adapter layer inside Quickshell** (one QML singleton per compositor): simpler to start, with no second process and no wire protocol to version. Rejected because only Saturn could use it and the Backend logic would live in QML/JS.

## Consequences

- Saturn has two processes to start and supervise. saturnctl exits when it loses the compositor connection, so whatever launches it (the compositor's autostart or a user service) should restart it.
- The protocol is a public contract between the daemon and the Shell. Breaking changes bump `PROTOCOL_VERSION`, which `daemon.info` reports.
- Quickshell cannot load Odin code, so the Shell side needs a small QML client that speaks the protocol over a `Socket`.

# Two Shells: Quickshell with Themes, Pleamar with Skins

Saturn has two independent Shell implementations in this monorepo, both clients of saturnctl. The **Quickshell Shell** (`shells/quickshell/`) is built from live-switchable Themes that can differ radically in structure ([ADR 0002](0002-themes-are-self-contained-and-hot-swapped.md)). The **Pleamar Shell** (`shells/pleamar/`), built on [Pleamar](https://github.com/k4ditano/pleamar), is one fixed structure with a few basic Skins. They differ because Pleamar expands everything at load time and has no `Loader` or deferred loading, so swapping whole structures at runtime, as ADR 0002 does, isn't available there. Pleamar re-renders live when a value changes, which is how [Marea](https://github.com/k4ditano/marea-plm) switches its looks, so Skins as value sets are the natural fit.

## Considered Options

- **Pleamar with radically different Themes**, every Theme included in one scene and its surfaces gated with `open:`: possible, but every Theme stays loaded forever, and an error in any one of them stops the whole Shell from loading. Rejected as too complex for this Shell.
- **One Pleamar process per Theme**: rejected for the same reason as in ADR 0002 (a flicker and a Daemon reconnect on every switch).

## Consequences

- The two Shells share no code; QML and Pleamar scenes can't import each other. What they share is saturnctl and its protocol, so compositor support and system information are written once, in the Daemon.
- Pleamar's scripts can't open sockets, so the Pleamar Shell talks to saturnctl through a child process: it reads `saturnctl subscribe` line by line and runs `saturnctl <command>` for actions. This makes the CLI's output format part of what the Pleamar Shell depends on.
- A user runs one Shell at a time.

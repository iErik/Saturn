# Themes are self-contained folders, hot-swapped in one Quickshell process

This applies to the Quickshell Shell. The Pleamar Shell uses Skins instead ([ADR 0004](0004-two-shells-quickshell-with-themes-pleamar-with-skins.md)).

Each Theme is a self-contained folder (`shells/quickshell/themes/<name>/`) with its own panels, widgets and structure, sharing no visual components with other Themes. Everything non-visual (the saturnctl connection, Services, Settings, persistent state) lives in a Shared layer that all Themes use. The Quickshell Shell runs as **one** Quickshell process that creates the Shared layer once and loads the Active Theme through a `Loader`, so switching Themes live only swaps the presentation, while the Daemon connection and state survive. We chose this because the goal is Themes that differ radically in structure (a Mac OS 9 menu bar vs. a Windows XP taskbar), which a shared set of themed components would constrain, and because in-process swapping makes switching near-instant.

## Considered Options

- **A shared component contract** (every Theme implements the same Primitives and Layout Slots): needed only so third-party Extensions could render in every Theme. Dropped along with Extensions ([ADR 0003](0003-no-extensions-for-now.md)).
- **One Quickshell process per Theme**, switching by stopping one and starting another: isolates a broken Theme completely, but every switch flickers and reconnects to the Daemon. Rejected.

## Consequences

- A Theme that fails to load must not leave the user without a Shell: `shell.qml` falls back to the previous or default Theme.
- State a Theme keeps for itself is lost on a switch. State that should survive belongs in the Shared layer.
- Code is duplicated between Themes when two of them want similar widgets. That is accepted: Themes are meant to be independent.

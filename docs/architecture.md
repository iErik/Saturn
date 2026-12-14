# Saturn Architecture

Status: **in progress**. The compositor side is decided and has a first implementation in [`saturnctl/`](../saturnctl/). Both Shells are decided ([ADR 0002](adr/0002-themes-are-self-contained-and-hot-swapped.md), [ADR 0004](adr/0004-two-shells-quickshell-with-themes-pleamar-with-skins.md)). The Quickshell Shell has its Shared layer's saturnctl client; the Pleamar Shell has a first bar.

Saturn is a desktop shell for Linux. It has two goals:

1. **Compositor independence.** It runs under Niri and Hyprland, and can support other compositors later.
2. **Switchable looks, live.** The user can change how Saturn looks without restarting anything.

The monorepo holds **two independent Shells**, each a different take on the second goal ([ADR 0004](adr/0004-two-shells-quickshell-with-themes-pleamar-with-skins.md)):

| | Quickshell Shell | Pleamar Shell |
|---|---|---|
| Toolkit | [Quickshell](https://quickshell.org) (QML) | [Pleamar](https://github.com/k4ditano/pleamar) (`.plm` scenes, Luau logic) |
| Looks | **Themes**: each a whole structure of its own, e.g. a Mac OS 9 "Platinum" menu bar vs. a Windows XP "Luna" taskbar | **Skins**: one fixed structure; a Skin changes only values such as colors, materials and fonts |
| Switching | hot-swaps the Active Theme in a `Loader` | changes the Active Skin value; everything re-renders |
| Folder | `shells/quickshell/` | `shells/pleamar/` |

Both Shells get the Compositor Model and system stats from the Daemon, saturnctl, so compositor support is written once. Device Services (audio, network, Bluetooth, battery) come from each Shell's own toolkit ([ADR 0005](adr/0005-device-services-come-from-each-shells-toolkit.md)). A user runs one Shell at a time. Extensions (third-party add-ons) are **out of scope for now** ([ADR 0003](adr/0003-no-extensions-for-now.md)).

See [`CONTEXT.md`](../CONTEXT.md) for the project vocabulary used throughout.

---

## 1. Compositor independence

### The principle

Each Shell sees only a neutral **Compositor Model**: Outputs, Workspaces, Windows and the Focused Window, plus the commands that act on them (focus a Window, switch Workspace, and so on). Neither Shell talks to Hyprland or Niri directly, even where its toolkit offers compositor-specific features.

Each supported compositor gets a **Compositor Backend** that translates the compositor's native interface into the Compositor Model:

- **Hyprland:** its IPC sockets.
- **Niri:** the JSON event stream on `$NIRI_SOCKET`.
- **Standard Wayland protocols** where the compositor supports them. Window lists can come from foreign-toplevel management, and support for a cross-compositor workspace protocol (`ext-workspace`) is growing. A Backend should prefer the standard protocols and use compositor-specific IPC only for what they don't cover.

### Where the Backends run: decided, a daemon

**Decision:** the Backends run in **saturnctl**, a separate Daemon written in Odin ([ADR 0001](adr/0001-compositor-backends-in-odin-daemon.md)). Its code is in [`saturnctl/`](../saturnctl/), and the protocol the Shells use to talk to it is in [`saturnctl-protocol.md`](saturnctl-protocol.md). Having two Shells is a further reason for the Daemon: neither Shell implements compositor support.

### How each Shell reaches the Daemon

- **Quickshell Shell:** a QML singleton connects to the socket with a Quickshell `Socket`, sends requests and receives events on the same connection.
- **Pleamar Shell:** Pleamar's Luau logic can't open sockets, but it can run programs and read their output line by line. The logic starts `saturnctl subscribe` with `spawn` and gets one JSON event per line. For actions it uses `run("saturnctl", {"focus-window", id})`. The scene must declare `permissions { run: "saturnctl" }`. So for this Shell, the CLI's output (one compact JSON object per line) is part of the contract.

---

## 2. The Quickshell Shell: Themes

### A Theme is a whole Shell, not a color palette

"Radically different" means the Platinum and Luna Themes differ in **structure**, not just in skin:

- Mac OS 9: a global menu bar at the top, the Apple menu, the Application menu at the right.
- Windows XP: a bottom taskbar, the Start menu, the notification area.

So each Theme is a **self-contained folder** with its own panels, widgets and structure. Themes don't share visual components and don't have to follow a common layout.

### The Shared layer

Everything that isn't visual lives in the **Shared layer** and is used by every Theme:

- **The saturnctl client:** the single socket connection to the Daemon. It subscribes and keeps the Compositor Model and system stats up to date as QML properties.
- **Services** built on it: `Compositor` (Outputs, Workspaces, Windows, Focused Window, and commands) and `System` (stats, host). Later, audio, network, tray, notifications, etc., wrapping Quickshell's own modules ([ADR 0005](adr/0005-device-services-come-from-each-shells-toolkit.md)).
- **Settings**, including which Theme is active, persisted between runs.
- **Persistent state**: anything that should survive a Theme switch.

The Shared layer holds no visuals, and a Theme never talks to the Daemon or a Compositor directly; it only uses Shared Services.

### Live switching: one Quickshell process, the Theme in a Loader

The Shell is **one Quickshell process**. Its entry point, `shell.qml`, creates the Shared layer once, then loads the **Active Theme** with a `Loader` whose source is `themes/<name>/Theme.qml`. Switching Themes means changing one property: the old Theme's panels are destroyed and the new Theme's panels are created, while the Daemon connection and all Shared state stay in place.

Three rules make this robust:

1. **Fall back on failure.** If the new Theme fails to load, go back to the previous Theme, or to a default if there is none, so the user never ends up without a Shell.
2. **State that matters lives in the Shared layer.** Anything a Theme keeps itself (an open menu, half-typed search text) is lost on a switch, by design.
3. **Switching can be triggered from outside.** An `IpcHandler` in the Shared layer exposes it, e.g. `qs ipc call saturn setTheme luna`.

---

## 3. The Pleamar Shell: Skins

The Pleamar Shell is **one scene with one structure**, like [Marea](https://github.com/k4ditano/marea-plm), which it takes as its model. It is kept deliberately simple.

- **One structure.** Its surfaces, panels and layout are the same in every Skin.
- **Skins are value sets.** A Skin chooses values such as colors, materials (Pleamar's glass amount), fonts, corner radii and spacing. The Skins' values live in one palette library, and elements read the **Active Skin** through expressions like `pick(skin, …)` or `if(skin == classic, …)`. This is how Marea switches its looks.
- **Switching is live.** Changing the Active Skin is just a value change, so Pleamar re-renders everything that depends on it. Nothing is loaded or unloaded, and a Skin can't stop the Shell from loading the way a broken Theme could.
- **Switching from outside** goes through Pleamar's `--say`, e.g. `pleamar --say saturn "emit set_skin classic"`.
- **The non-visual logic** (the saturnctl bridge, Settings including the Active Skin) lives in the scene's Luau logic, separate from the drawing. It plays the role the Shared layer plays in the Quickshell Shell.

The starting set is a few basic Skins. Adding one means adding its values to the palette library and its name to the Skin choice.

### What it is now

The first version is **one glass pill at the bottom centre of every monitor** (`screens: each`). It shows a search button that opens the **Launcher** (a search field on a second level of the pill, with its results above it: apps, Windows from saturnctl, session and Shell commands, the clipboard history, emoji, and calculations by qalc, mixed in sections or one at a time in tabs), that monitor's Workspaces as dots on the left, a toolbar button that opens the **Toolbar**, a second level of the pill above it (six tools; the colour picker opens a third level with the colour picked with its own magnifier, its code and a switch between HEX, RGB, HSL, HSV, OKLCH and CMYK; the clipboard tool shows the clipboard history from cliphist; the emoji tool opens an emoji selector, searchable and by category, that copies the emoji pressed; camera and video are not wired up yet), a dock in the centre (an icon per Window on the active Workspace, from saturnctl's Windows, in the order of niri's columns from their `column` and `row`, each icon found through Pleamar's `apps` service), then the battery, where there is one, and a settings button, and in the right corner a 12-hour clock (the hour, the minutes in the accent colour, and the weekday over am or pm). That button grows the **Control Center** out of the pill, as one piece of glass with it (the pill stretches to hold it): Wi-Fi and Bluetooth rows with a switch for each radio, and sliders for volume and brightness. Each row opens a page inside the Control Center: the Wi-Fi networks in range, to join one (with a password prompt), or the Bluetooth devices, to connect one and answer its pairing questions (a PIN or passkey to type, a code to compare, a code to type on the device, a yes). The wheel over the settings button changes the volume directly, and with Ctrl held, the brightness (as does the wheel over the Control Center's brightness row). A pin at the pill's left end chooses between keeping a strip of the screen (pinned) and hiding below the edge until the pointer is held against it for a moment (unpinned). Icons are [Lucide](https://lucide.dev)'s, and the fonts are Geist and Geist Mono; both are vendored in `shells/pleamar/`.

Where its data comes from:

| What | Source |
|---|---|
| Workspaces, switching them | saturnctl: `saturnctl subscribe compositor`, `saturnctl activate-workspace <id>` |
| Audio, Wi-Fi, Bluetooth, battery | Pleamar's built-in services ([ADR 0005](adr/0005-device-services-come-from-each-shells-toolkit.md)) |
| External monitors' brightness | `ddcutil` (DDC/CI), run by the logic, one monitor per copy |
| A laptop panel's brightness | Pleamar's `brightness` service |

Saturn Settings' **Keybindings** page shows the Compositor's Key Bindings, from saturnctl (`binds.list`): the Saturn Shortcuts first, then the user's by what they do, each with two slots of keys, recorded by pressing them (or typed, for keys the Compositor keeps for itself, which never reach the window). What it sets goes to Saturn's bindings file (`binds.set`), which the user's config has to load last: the page says so, with the line to add, until it does. Saturn never edits the user's config, so a key of theirs that is replaced stays bound, and the row says so.

The three Skins are **Liquid** (the default: clear, bending glass), **Frosted** (more frost and tint) and **Classic** (an opaque plate, no glass). The Active Skin is saved in the scene's own folder (`~/.local/share/pleamar/saturn/settings.json`).

---

## 4. A limit for both Shells

Window title bars belong to the applications (client-side decorations) or to the compositor, and neither Niri nor Hyprland can draw Platinum- or Luna-style title bars. A Theme or Skin changes the Shell, not the windows. Matching GTK/Qt themes can cover part of the gap, but that is outside Saturn's control.

---

## 5. Monorepo layout

```
saturnctl/                 # the Daemon (Odin): Compositor Backends, system Services, protocol server + CLI
shells/
  quickshell/              # the Quickshell Shell; run with `qs -p shells/quickshell`
    shell.qml              # entry point: creates the Shared layer, loads the Active Theme
    shared/                # the Shared layer: saturnctl client, Services, Settings; no visuals
    themes/
      platinum/Theme.qml   # each Theme: its own panels, menus, widgets
      luna/Theme.qml
  pleamar/                 # the Pleamar Shell: one scene with Skins
    saturn.plm             # the scene's root; includes the parts below
    saturn.luau            # logic: saturnctl bridge, ddcutil brightness, Settings
    scene/                 # the scene split into included parts: glass, pill/, control_center/
    common/skins.plm       # the palette library: every Skin's values
    icons/  fonts/         # vendored Lucide icons, Geist and Geist Mono
docs/
  adr/                     # architecture decision records
```

Themes live inside the Quickshell config folder so that Quickshell's relative imports and live reloading cover them. The Pleamar Shell's file names follow Marea's layout.

---

## 6. Next steps

1. ~~Define the Compositor Model and implement the Niri and Hyprland Backends~~: done in saturnctl v0.1.0 (see [`saturnctl-protocol.md`](saturnctl-protocol.md)).
2. ~~Decide where the Backends run~~: a daemon ([ADR 0001](adr/0001-compositor-backends-in-odin-daemon.md)).
3. **Quickshell Shell:** ~~the Shared layer's saturnctl client~~ (done: `shells/quickshell/shared/`), then `shell.qml` with the Theme `Loader`, failure fallback, persisted Active Theme and the `setTheme` IPC handler, then two minimal Themes (a Platinum-style menu bar and a Luna-style taskbar) to prove live switching.
4. **Pleamar Shell:** ~~a first bar with the `saturnctl subscribe` bridge and three Skins~~ (done: `shells/pleamar/`). Next, perhaps the Focused Window's title and a Skin picker.
5. **Maybe later:** a `saturnctl connect` mode that bridges stdin/stdout to the socket, so the Pleamar Shell can use one child process for both events and commands instead of one `run` per command.

# Saturn

Saturn is a desktop shell for Linux that runs on top of several Wayland compositors and can change its look live. It comes as two Shells that share one Daemon: a Quickshell Shell with Themes and a Pleamar Shell with Skins.

## Language

### Compositor

**Compositor**:
The Wayland compositor Saturn runs under, such as Niri or Hyprland.
_Avoid_: window manager, WM

**Compositor Model**:
Saturn's compositor-neutral view of the desktop: its Outputs, Workspaces, Windows and Focused Window, plus the commands that act on them.
_Avoid_: compositor state, IPC data

**Compositor Backend**:
The part of the Daemon that translates one Compositor's native interface into the Compositor Model.
_Avoid_: driver, adapter, plugin

**Key Binding**:
Keys (or a modifier held with the wheel or a mouse button) that the Compositor runs an action for. The user's are in their Compositor config; Saturn's, set in Saturn Settings, are in Saturn's bindings file (`saturn-keybindings.kdl` or `.conf`), which the user's config loads last so they win. Saturn writes only its own file, and never removes one of the user's.
_Avoid_: hotkey, keymap

**Saturn Shortcut**:
One of the Pleamar Shell's actions that a Key Binding can run (the Launcher, the Control Center, the Toolbar…), on the focused Output, through `saturn-shortcut N`.
_Avoid_: global shortcut, hotkey

**Session**:
The graphical login Saturn runs in, identified by which Compositor is running it.
_Avoid_: seat, login, environment

**Output**:
A physical or virtual display that the Compositor shows content on.
_Avoid_: monitor, screen, display

**Workspace**:
A named or numbered group of Windows that the user switches between.
_Avoid_: virtual desktop, desktop, tag, space

**Window**:
A top-level application surface managed by the Compositor.
_Avoid_: toplevel, client, app

**Focused Window**:
The single Window that currently receives keyboard input.
_Avoid_: active window, current window

### Daemon

**Daemon**:
saturnctl, the separate process that hosts the Compositor Backends and Services and serves them to the Shell and other clients over a socket.
_Avoid_: server, backend, service

**Subscriber**:
A connection to the Daemon that has asked to receive events.
_Avoid_: listener, watcher

### Shell

**Shell**:
One of Saturn's programs that draw its panels, menus, widgets and popups (as opposed to application Windows). There are two, the Quickshell Shell and the Pleamar Shell, and a user runs one at a time.
_Avoid_: bar, desktop environment, DE, frontend

**Quickshell Shell**:
The Shell built on Quickshell, whose looks are Themes.
_Avoid_: QML shell, main shell

**Pleamar Shell**:
The Shell built on Pleamar: one fixed structure whose looks are Skins.
_Avoid_: plm shell, lite shell

**Control Center**:
The Pleamar Shell's quick-settings panel: Wi-Fi and Bluetooth switches, each opening a page to join a network or pair a device, and volume and brightness sliders. It grows out of the pill, as one piece of glass with it, when the pill's settings button is pressed.
_Avoid_: quick settings, card, popup, control panel

**Toolbar**:
The Pleamar Shell's row of tools that grows out of the pill as a second level above it, as one piece of glass with it, when the pill's toolbar button (the tool-case icon) is pressed. It and the Control Center close each other.
_Avoid_: floor, tray, drawer

**Launcher**:
The Pleamar Shell's search: a second level of the pill opened by its search button, with a field and the results above it, from apps, Windows, commands, the clipboard history, emoji and math.
_Avoid_: search bar, spotlight, runner, app menu

**Dock**:
The row of icons at the centre of the Pleamar Shell's pill: one per Window on that Output's active Workspace, its app's icon, in the order of the Compositor's columns where it has them (niri). Pressing one focuses its Window.
_Avoid_: taskbar, app bar, launcher

**Shared layer**:
The non-visual part of the Quickshell Shell that every Theme uses: the connection to the Daemon, the Services, Settings, and state that must survive a Theme switch.
_Avoid_: core, common, shared module

**Service**:
A source of system information or actions, independent of any Theme or Skin, such as the Compositor Model, system stats, audio, network, tray or notifications. The Compositor Model and system stats come from the Daemon; device Services such as audio or network come from each Shell's toolkit.
_Avoid_: provider, manager

### Themes

**Theme**:
A self-contained look for the Quickshell Shell, with its own panels, widgets and structure, built on the Shared layer and independent of every other Theme.
_Avoid_: shell, skin (a Skin never changes structure), appearance, style, flavor

**Active Theme**:
The one Theme currently loaded and drawn.
_Avoid_: current theme, selected theme

**Theme switch**:
Replacing the Active Theme with another while the Quickshell Shell keeps running, without losing Shared state.
_Avoid_: reload, restart

### Skins

**Skin**:
A named set of visual values (colors, materials, fonts, sizes) applied to the Pleamar Shell's single structure.
_Avoid_: theme (a Theme can change structure), palette, look, style

**Active Skin**:
The one Skin whose values the Pleamar Shell is currently drawn with.
_Avoid_: current skin, selected skin

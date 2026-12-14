# saturnctl protocol

Protocol version: **1** (reported by `daemon.info` as `protocol_version`).

saturnctl is the Saturn Daemon. It serves the Compositor Model and system information to the Shell and to any other local client over a Unix socket. This document is the contract between the Daemon and its clients. Terms follow [`CONTEXT.md`](../CONTEXT.md).

## Transport

- **Socket path**, first match wins:
  1. `--socket PATH` on the command line
  2. `$SATURNCTL_SOCKET`
  3. `$XDG_RUNTIME_DIR/saturnctl.sock`
  4. `/tmp/saturnctl-<uid>.sock`

  Unix socket paths are limited to 107 bytes.
- **Access:** the socket file is mode `0600`, and the Daemon also checks each connection's peer credentials (`SO_PEERCRED`), accepting only the same uid.
- **Framing:** UTF-8 JSON, one message per line, each line ending in `\n`. Requests longer than 1 MiB are rejected and the connection is closed.
- **One connection can carry many requests**, and the same connection can also receive events after `subscribe`. Responses carry an `id`; events don't.
- A client may half-close its write side after sending requests (as `socat` does). The Daemon still answers everything it received, then closes.

## Messages

### Request

```json
{"id": 1, "method": "windows.focus", "params": {"id": "17"}}
```

- `id`: any JSON value, echoed back unchanged. Optional; omitted ids are answered with `"id": null`.
- `method`: required string.
- `params`: optional object. `null` or a missing field both mean no params.

The JSON must be strict: JSON5 extensions such as unquoted keys are rejected.

### Response

Success:

```json
{"id": 1, "result": <any JSON value>}
```

Failure:

```json
{"id": 1, "error": {"code": "invalid_params", "message": "params.id (string or number) is required"}}
```

`message` is for humans and may change. Branch on `code`:

| code | meaning |
|---|---|
| `parse_error` | the line is not valid JSON |
| `invalid_request` | valid JSON, but not a request object (missing `method`, `params` not an object, line too long) |
| `unknown_method` | no such method |
| `invalid_params` | missing or malformed params, such as an id the Compositor can't use |
| `no_compositor` | the Daemon runs without a Compositor (none detected, or `--compositor none`) |
| `not_supported` | the current Compositor can't do this |
| `compositor_error` | the Compositor refused the command or could not be reached |
| `internal_error` | a bug in the Daemon |

Commands that return nothing (`windows.focus`, …) answer with `"result": null`.

### Event

```json
{"event": "workspaces.changed", "data": <any JSON value>}
```

## Data types

All ids are **opaque strings**. A niri id looks like `"17"` and a Hyprland window id like `"0x55d1c0de"`. Keep them as strings, don't do arithmetic on them, and treat them as unique only within one Compositor session. Field names never change within a protocol version.

**Output**

| field | type | notes |
|---|---|---|
| `name` | string | connector name, e.g. `DP-1` |
| `description` | string | make/model; may be `""` |
| `x`, `y`, `width`, `height` | integer | logical (scaled) coordinates; rotation already applied |
| `scale` | number | |
| `refresh_rate` | number | Hz; `0` when unknown |
| `transform` | string | `"normal"`, `"90"`, `"180"`, `"270"`, `"flipped"`, `"flipped-90"`, `"flipped-180"`, `"flipped-270"` |
| `is_focused` | bool | |
| `is_primary` | bool | primary Output (origin `(0, 0)` or first Output) |
| `modes` | `[Output_Mode]` | available modes: `{"width", "height", "refresh_rate", "is_preferred", "is_current"}` |

Disabled Outputs are not listed.

**Workspace**

| field | type | notes |
|---|---|---|
| `id` | string | |
| `index` | integer | 1-based position on its Output; `0` when the Compositor has no such notion (e.g. Hyprland special workspaces) |
| `name` | string | `""` when unnamed |
| `output` | string | Output name; `""` when unknown |
| `is_active` | bool | visible on its Output |
| `is_focused` | bool | the active Workspace of the focused Output |
| `is_urgent` | bool | always `false` on Hyprland for now |
| `column` | integer | its column in a scrolling layout, from 1, left to right (niri); `0` when the Compositor has no columns (Hyprland), or the Window is floating or on no Workspace |
| `row` | integer | its place in that column, from 1, top to bottom; `0` when `column` is |

Sorted by `output`, then `index`.

**Window**

| field | type | notes |
|---|---|---|
| `id` | string | |
| `title` | string | may be `""` |
| `app_id` | string | Wayland app id (Hyprland: `class`); may be `""` |
| `workspace_id` | string | `""` when on no Workspace |
| `pid` | integer | `0` when unknown |
| `is_focused` | bool | |
| `is_floating` | bool | |
| `is_fullscreen` | bool | always `false` on niri versions that don't report it |
| `is_urgent` | bool | always `false` on Hyprland for now |
| `column` | integer | its column in a scrolling layout, from 1, left to right (niri); `0` when the Compositor has no columns (Hyprland), or the Window is floating or on no Workspace |
| `row` | integer | its place in that column, from 1, top to bottom; `0` when `column` is |
| `has_geometry` | bool | `true` when `x`, `y`, `width`, `height` hold exact Output-local logical bounds (every mapped Window on Hyprland; floating Windows on niri) |
| `x`, `y` | integer | Output-local logical top-left coordinates when `has_geometry` is `true`; `0` otherwise |
| `width`, `height` | integer | logical tile/window size (`tile_size` on niri even when `has_geometry` is `false`) |

## Methods

| method | params | result |
|---|---|---|
| `daemon.info` | none | `{"name", "version", "protocol_version", "pid"}` |
| `session.info` | none | Session object, below |
| `outputs.list` | none | `[Output]` |
| `outputs.configure` | `{"outputs": [{"name", "x"?, "y"?, "width"?, "height"?, "refresh_rate"?, "scale"?, "transform"?, "is_primary"?}]}` | `{"config_file", "included"}` |
| `workspaces.list` | none | `[Workspace]` |
| `windows.list` | none | `[Window]` |
| `windows.focused` | none | `Window` or `null` |
| `windows.focus` | `{"id": string\|number}` | `null` |
| `windows.close` | `{"id": string\|number}` | `null` |
| `workspaces.activate` | `{"id": string\|number}` | `null` |
| `compositor.set_appearance` | `{"gaps"?, "corner_radius"?, "border_size"?, "border_color"?, "cursor_theme"?, "cursor_size"?, "blur_enabled"?, "blur_passes"?, "blur_offset"?, "blur_noise"?, "blur_saturation"?}` | `{"config_file", "included"}` |
| `binds.list` | none | Binds object, below |
| `binds.set` | `{"binds": [Bind_Spec]}` | Binds object, below |
| `system.host` | none | Host object, below |
| `system.stats` | none | Stats object, below |
| `files.search` | `{"query"?: string, "limit"?: int (1..100, default 20), "dirs_only"?: bool}` | File search response, below |
| `files.status` | none | File index status object, below |
| `files.reindex` | none | `{"started": bool}` |
| `subscribe` | `{"topics": ["compositor", "system"]}` (optional; default: all) | `{"topics": [...]}` |
| `unsubscribe` | none | `null` |

The `outputs.*`, `workspaces.*`, `windows.*` and `binds.*` methods return `no_compositor` when the Daemon runs without a Compositor.

**Binds object.** The Compositor's key bindings: the user's, from their config and the files it includes, and Saturn's, from Saturn's own bindings file, which only `binds.set` writes (`saturn-keybindings.kdl` beside niri's `config.kdl`, or beside `$NIRI_CONFIG`; `saturn-keybindings.conf` in Hyprland's config directory). saturnctl never writes the user's config: it only reports whether that config loads Saturn's file.

```json
{
  "config_file": "/home/u/.config/niri/saturn-keybindings.kdl",
  "main_config": "/home/u/.config/niri/config.kdl",
  "include": "last",                 // "last" | "early" | "missing"
  "include_line": "include \"saturn-keybindings.kdl\"",
  "mod_key": "Super",                // what the Compositor's "Mod" stands for
  "binds": [Bind]
}
```

`include` is `last` when the main config loads Saturn's file after every other binding, `early` when it loads it but bindings come after it (and win over Saturn's), and `missing` when it doesn't load it; `include_line` is the line to add at the end of `main_config`. Bindings are in the order the Compositor reads them.

| Bind field | type | notes |
|---|---|---|
| `keys` | string | `"Super+Shift+Q"`: modifiers in the order `Super`, `Ctrl`, `Alt`, `Shift`, `ISO_Level3_Shift`, `ISO_Level5_Shift`, then the key: an xkb keysym name (a single letter in upper case), or `WheelScrollUp`/`Down`/`Left`/`Right`, `MouseLeft`/`Right`/`Middle`/`Back`/`Forward`. Compare them ignoring case |
| `action` | string | what it does, in the Compositor's own words (niri: `focus-workspace 3`; Hyprland: `workspace, 3`). Opaque: hand it back to `binds.set` unchanged |
| `options` | string | its options, in the Compositor's own words (niri: `repeat=false`; Hyprland: bind flags, `le`). Opaque, like `action` |
| `command` | [string] | the program and arguments it runs, when it runs one (a shell command is `["sh", "-c", …]`); else `[]` |
| `title` | string | its name in the config (niri: `hotkey-overlay-title`; Hyprland: a `bindd` description); `""` when it has none |
| `name` | string | a readable name: `title`, or one made from the action ("Focus Workspace 3", "Run kitty") |
| `category` | string | `apps` \| `media` \| `windows` \| `workspaces` \| `monitors` \| `screenshots` \| `system` |
| `source` | string | `"user"` or `"saturn"` |
| `file` | string | the file it is in; `""` when the Compositor doesn't say (the user's bindings on Hyprland) |
| `active` | bool | `false` when the Compositor doesn't use it: a later binding of the same keys wins, or Saturn's file isn't loaded |

**Bind_Spec**, one binding of Saturn's file for `binds.set`: `keys` (in Bind's form), `title` (optional), and either `command` (an array of strings: the program and its arguments) or `action` with `options` (optional), handed back from a Bind. `binds.set` replaces Saturn's whole file and returns the new list; the same `keys` twice is `invalid_params`. A Saturn binding wins over the user's for the same keys once the file is loaded last: niri lets a later binding win, and on Hyprland Saturn's file unbinds each key before binding it. Keys that only the user's config binds stay bound; Saturn removes none.

**Session object**

```json
{
  "compositor": "niri",            // "niri" | "hyprland" | "none"
  "connected": true,               // false if detected but unreachable
  "compositor_version": "26.04 (8ed0da4)",
  "source": "environment",         // "override" | "environment" | "discovery" | "none"
  "endpoint": "/run/user/1000/niri.wayland-1.1234.sock",
  "instance": "",                  // Hyprland instance signature
  "desktop": "niri",               // $XDG_CURRENT_DESKTOP
  "session_type": "wayland",       // $XDG_SESSION_TYPE
  "wayland_display": "wayland-1",
  "socket": "/run/user/1000/saturnctl.sock"
}
```

Detection order: `--compositor`, then `$HYPRLAND_INSTANCE_SIGNATURE`, then `$NIRI_SOCKET`, then sockets found in `$XDG_RUNTIME_DIR` (the Compositor named by `$XDG_CURRENT_DESKTOP` is tried first).

**Host object:** `hostname`, `kernel`, `arch`, `os_id`, `os_name`, `os_pretty_name`, `os_version` (all strings; `os_version` is `""` on rolling releases).

**Stats object**

```json
{
  "uptime_seconds": 3480,
  "load": [2.14, 1.81, 1.46],
  "cpu": {"usage_percent": 7.5, "cores": 32},
  "memory": {"total": 0, "available": 0, "used": 0, "free": 0, "cached": 0,
             "swap_total": 0, "swap_free": 0, "swap_used": 0}
}
```

Memory values are bytes. `cpu.usage_percent` covers all cores over the last 2-second sampling interval, so it reads `0` in the Daemon's first 2 seconds.

**File search response (`files.search`):**

```json
{
  "ready": true,
  "indexing": false,
  "total": 27326,
  "results": [
    {
      "path": "/home/u/Documents/notes.md",
      "name": "notes.md",
      "dir": "~/Documents",
      "parent": "/home/u/Documents",
      "kind": "text",
      "is_dir": false,
      "mtime": 1734190000
    }
  ]
}
```

`kind` is one of `"dir"`, `"file"`, `"image"`, `"video"`, `"audio"`, `"code"`, `"text"`, `"document"`, or `"archive"`. The index runs on a background thread (skipping hidden entries, build/cache directories, and symlinks) and refreshes automatically via debounced `inotify` watches plus a periodic safety rescan.

**File index status (`files.status`):** `{"ready", "indexing", "root", "count", "watches", "truncated", "indexed_at", "build_ms"}`.

## Events

After a successful `subscribe` reply, the Daemon sends these events on the same connection:

| event | topic | data | when |
|---|---|---|---|
| `state` | compositor | `{"compositor", "outputs", "workspaces", "windows", "focused_window"}` | once, right after the `subscribe` reply |
| `outputs.changed` | compositor | `[Output]` | the Output list changed in any field |
| `workspaces.changed` | compositor | `[Workspace]` | the Workspace list changed in any field |
| `windows.changed` | compositor | `[Window]` | the Window list changed in any field |
| `focus.changed` | compositor | `Window` or `null` | the Focused Window, or any of its fields, changed |
| `system.stats` | system | Stats object | right after the `subscribe` reply, then every 2 seconds |

Events are **coarse on purpose**: every `*.changed` event carries the whole new list, so a client only ever replaces its copy. One user action often produces several events. For example, switching Workspace changes `is_focused` on Outputs, Workspaces and Windows, so all three lists and `focus.changed` arrive. Finer-grained events may be added later as new event names; existing names keep their meaning within a protocol version.

Calling `subscribe` again replaces the topic set and sends the initial events again.

## Lifecycle

- A Daemon holds an exclusive `flock` on `<socket path>.lock` for its whole lifetime. If another Daemon holds it, or already answers on the socket, a new one refuses to start and exits with status 1. Only the Daemon holding the lock removes a stale socket file, so Daemons started at the same time can't remove each other's socket. The lock file is left in place on exit.
- `SIGINT`, `SIGTERM` and `SIGHUP` shut the Daemon down cleanly and remove the socket file.
- If the Compositor closes its event connection, the Daemon exits with status 1, so a supervisor can restart it.
- A client that doesn't read its events and falls more than 16 MiB behind is disconnected.

## The CLI as a transport

Clients that can't open Unix sockets, such as the Pleamar Shell, use the `saturnctl` CLI as a child process instead. Its output is part of this contract:

- `saturnctl subscribe [topic...]` prints each event as one line on stdout, exactly as the event appears on the socket (`{"event":...,"data":...}`). It does not print the `subscribe` reply. It exits with status 0 when the Daemon closes the connection.
- `saturnctl <command>` (e.g. `focus-window <id>`) prints the `result` JSON as one line on stdout and exits with status 0. On an error it prints `saturnctl: <code>: <message>` on stderr and exits with status 1. It exits with status 2 on usage errors.

## Example

```sh
$ printf '{"id":1,"method":"windows.focused"}\n' | socat - UNIX-CONNECT:$XDG_RUNTIME_DIR/saturnctl.sock
{"id":1,"result":{"id":"17","title":"Terminal","app_id":"kitty","workspace_id":"3","pid":1234,"is_focused":true,"is_floating":false,"is_fullscreen":false,"is_urgent":false}}
```

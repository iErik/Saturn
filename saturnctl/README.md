# saturnctl

saturnctl is the Saturn Daemon and its command-line client, in one Odin binary. The Daemon detects which Compositor is running (niri or Hyprland) and keeps a cached Compositor Model (Outputs, Workspaces, Windows and the Focused Window) up to date from the Compositor's events. It also provides system information, and serves all of it over a Unix socket. See [`docs/saturnctl-protocol.md`](../docs/saturnctl-protocol.md) for the protocol and [`docs/adr/0001-compositor-backends-in-odin-daemon.md`](../docs/adr/0001-compositor-backends-in-odin-daemon.md) for why it is a separate daemon.

## Build and test

Requires a recent Odin (developed with `dev-2026-12`, the version the flake pins; older ones fail to build `jsonx`) and Linux.

```sh
make            # debug build: build/saturnctl
make release    # optimized build
make test       # unit tests of every package that has them
make check      # type-check with -vet -strict-style -warnings-as-errors
make run        # build, then run the daemon in the foreground with debug logging
```

## Usage

```sh
saturnctl daemon                       # run the daemon (foreground)
saturnctl daemon --compositor none     # system information only
saturnctl session                      # which Compositor was detected, and how
saturnctl workspaces                   # JSON on stdout; pipe into jq
saturnctl focus-window 17
saturnctl subscribe                    # stream events (one JSON object per line)
saturnctl subscribe system
saturnctl search-files "notes"         # search indexed files under $HOME
saturnctl files-status                 # file index stats and watch count
saturnctl reindex-files                # trigger a background file reindex
saturnctl call windows.list            # any protocol method, with optional JSON params
saturnctl --help
```

To start it with niri, add `spawn-at-startup "saturnctl" "daemon"` to the niri config. With Hyprland, add `exec-once = saturnctl daemon`.

## Layout

| package | role |
|---|---|
| `main.odin` | argument parsing; `daemon` runs the Daemon, anything else is a client command |
| `daemon/` | epoll loop, client connections, method dispatch, state cache, event broadcasting |
| `client/` | CLI subcommands |
| `protocol/` | wire format, error codes, socket path resolution |
| `model/` | the Compositor Model types (their field names are the JSON names) |
| `session/` | Compositor detection (a pure function over the environment) |
| `backend/` | the `Backend` union and dispatch: the only package that knows which compositors exist |
| `backend/niri/`, `backend/hyprland/` | Compositor Backends: IPC and translation into the Compositor Model |
| `system/` | host, uptime, load, memory and CPU from `/proc` and syscalls |
| `files/` | native in-memory file indexer (BFS walker, `inotify` live refresh, fuzzy/multi-token search) |
| `eventlines/` | splits a Compositor's event stream into lines, dropping one too long to keep |
| `jsonx/` | JSON helpers |
| `unixsock/` | Unix-socket syscall wrappers (Odin's `core:net` has none) |

### How it works

- **Single thread, one `epoll` loop** over the listening socket, client connections, the Compositor's event connection, a `signalfd` and a `timerfd` (stats sampling). There are no locks.
- **Compositor requests are short blocking calls** on a fresh connection with a 2-second timeout. Hyprland requires a fresh connection per request, and niri accepts one.
- **Refresh on change:** when an event that can affect the Compositor Model arrives, the Backend re-queries all lists rather than patching state from event payloads, so each compositor has one translation path per entity. The new state is encoded to JSON in a fresh arena. Lists whose JSON changed are broadcast, and the old arena is freed.
- **Memory:** per-request work uses `context.temp_allocator`, freed once per loop iteration. The cached state lives in one `virtual.Arena` per refresh.

### Adding a Compositor Backend

1. Create `backend/<name>/` with the same procedures as `backend/niri/`: `create`, `destroy`, `refresh`, `version`, `start_events`, `event_fd`, `on_readable`, `focus_window`, `close_window`, `activate_workspace`.
2. Add the variant to `model.Compositor_Kind` and to the `Backend` union in `backend/backend.odin`. The compiler then points at every `switch` that needs a new case.
3. Teach `session.detect` how to find it, and add table cases to `session/session_test.odin`.
4. Add translation tests with fixtures under `backend/<name>/testdata/`.

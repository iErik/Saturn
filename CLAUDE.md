# CLAUDE.md

Saturn is a Linux desktop shell. This repository is a monorepo for its Daemon (**saturnctl**, written in Odin) and two independent Shells that both use it: the **Quickshell Shell** (QML, a Shared layer plus live-switchable Themes) and the **Pleamar Shell** ([Pleamar](https://github.com/k4ditano/pleamar), one structure with basic Skins). See ADR 0004.

## Status

- **saturnctl** (`saturnctl/`) has a first working version: niri and Hyprland Backends, Session detection, system stats, Key Bindings (`binds.list`, `binds.set`: niri's read from its KDL config and its includes, Hyprland's from `hyprctl binds`), the socket protocol and the CLI.
- **The Quickshell Shell** has its Shared layer's saturnctl client and Services (`shells/quickshell/shared/`: `Saturnctl`, `Compositor`, `System`), verified live against niri. There is no Theme or Theme `Loader` yet; `shell.qml` only exposes an IPC target, `saturn`, for inspection. Structure: `docs/architecture.md` §2 and ADR 0002.
- **The Pleamar Shell** (`shells/pleamar/`) has a first version, verified live on niri: a liquid-glass pill at the bottom of each monitor with Workspaces and a dock of the active Workspace's Windows (both from saturnctl), a clock, the battery, and a settings button that grows a Control Center out of the pill (Wi-Fi and Bluetooth with pages to join networks and pair devices, volume, brightness), a Launcher (search field on a second level of the pill; apps, Windows, commands, clipboard, emoji and qalc math), Saturn Shortcuts (`saturn-shortcut N`) that Key Bindings run, a Keybindings page in Saturn Settings, and three Skins (`docs/architecture.md` §3). Keep it simple: one structure and a few Skins; don't add Theme-style structural switching to it.
- **Extensions are out of scope** (ADR 0003). Don't design for them or add hooks for them.

## Read first

- [`CONTEXT.md`](./CONTEXT.md): the project glossary. Use its terms in code, comments, docs, commit messages and issues, and avoid the synonyms it lists under _Avoid_ (e.g. say **Workspace**, not "virtual desktop"; **Theme** only for the Quickshell Shell and **Skin** only for the Pleamar Shell, never interchangeably; **Shared layer**, not "core").
- [`docs/architecture.md`](./docs/architecture.md): the design direction and its open questions.
- [`docs/saturnctl-protocol.md`](./docs/saturnctl-protocol.md): the Daemon's wire protocol, the contract between saturnctl and the Shells. The Pleamar Shell reaches the Daemon through the CLI (`saturnctl subscribe`, `saturnctl <command>`), so the CLI's output format is part of the contract too.
- [`saturnctl/README.md`](./saturnctl/README.md): how the Daemon is built and laid out, and how to add a Compositor Backend.
- [`docs/adr/`](./docs/adr/): architecture decision records. If a change contradicts an ADR, say so explicitly instead of silently overriding it.

## Commands (saturnctl)

Run these from `saturnctl/`:

```sh
make            # debug build -> build/saturnctl
make test       # odin test for every package with *_test.odin
make check      # odin check . -vet -strict-style -warnings-as-errors
make run        # run the daemon in the foreground with debug logging
```

`make check` and `make test` must pass before a change is done. For live testing, use a short socket path such as `SATURNCTL_SOCKET=$XDG_RUNTIME_DIR/saturnctl-test.sock`: Unix socket paths are limited to 107 bytes, and the scratchpad path is too long.

## Running the Quickshell Shell

```sh
qs -p shells/quickshell                                  # run it (live-reloads on save)
qs -p shells/quickshell ipc call saturn status           # connection and Service summary
```

It finds saturnctl at `$SATURNCTL_SOCKET`, else `$XDG_RUNTIME_DIR/saturnctl.sock`; set the same variable for the daemon when testing on a test socket. QML files use 4-space indentation.

## Running the Pleamar Shell

On NixOS, enter `nix develop` first: it has every program the Shell and Pinboard run, and puts `saturnctl/build` first on PATH. `./run <target>` (`./run --help`) starts each app from the checkout.

```sh
pleamar --check shells/pleamar/saturn.plm                # after every edit: parts and library included
pleamar --layout shells/pleamar/saturn.plm               # texts that overlap or are cut
pleamar --scene shells/pleamar/saturn.plm                # run it (live-reloads on save)
pleamar --say saturn describe                            # every zone, per monitor copy
pleamar --say saturn "fact skin frosted"                 # switch the Active Skin: liquid | frosted | classic
```

Its logic runs `saturnctl` from PATH (`make install` in `saturnctl/` puts it in `~/.local/bin`), `ddcutil` for external monitors' brightness, `grim`, `magick` and `wl-copy` for the colour picker (through `scripts/color.sh`), and `cliphist` (through `scripts/clip.sh`, with `wl-copy`) for the clipboard history, which needs `wl-paste --watch cliphist store` running in the session. Follow the `pleamar` skill: never guess a keyword (`pleamar --grammar`), and give icon-only zones a `label:`. Quirks of pleamar 0.8.11 worked around here:

- Expressions are numbers only, so a copy can't compare its `screen.name` with text. The logic reads `screen.N.name` and tags each Workspace with its copy's screen index.
- Under `screens: each`, a layout's measured size (`pill.width`, `col.height`) reads 0 for shapes, even through a `follow`. So the pill-and-Control-Center glass is drawn from computed numbers: every piece of the pill has a fixed width (`pill_w` in `saturn.plm`), and each Control Center page's height is spelled out (`content_h` in `scene/control_center/sizes.plm`). The pill's top edge is `pill_top` (`scene/glass.plm`), which the toolbar raises by `toolbar_h`: anything that stands on the pill uses it, not `cy - pill_h / 2`. Keep them in step when changing the layout. A `follow`ed prop inside a `for` isn't kept per copy, so the active-Workspace indicator is one prop outside the `for`, gliding to a slot place the logic reports (`strip`).
- A glass's light is worked out per shape, even inside a `body` where `blend:` melts them, so a hidden edge shows as a lit line. The pill and the Control Center are therefore one closed `path` (`scene/glass.plm`), not two blended boxes.
- The lens bends the desktop from screenshots taken at most every 50 ms, after every frame of the scene: a moving glass's background jumped, a screenshot arriving just after the opening changed the glass as it settled, and hover animations over an open panel made it flicker. `lens hold while (cc_open or toolbar_open or cc_moving) and not cc_peek` takes none while the Control Center or the Toolbar is open or moving, except one: `moving()` in `saturn.luau` raises `cc_peek` for 70 ms near the end of a motion that leaves something open, where the change is lost in the motion. That one is needed because a screenshot reaches only about 230 px above the glass, whatever the frosting's `reach:` says (tested up to 600), so the one taken closed can't cover a tall page. Don't widen the screenshot with a faint glass box: the box showed, and too faint it was ignored. Anything that animates the glass's size must call `moving()`.
- A fact the logic writes fires none of its own `on("fact:…")` handlers; only a rule's (or `--say`'s) does. So whatever closing the Control Center must do is in `cc_closed()` in `saturn.luau`, which the logic calls itself when it closes it.
- `shine: pointer` turns the glass's light round its rim in 2° steps, which over the big open panel swung it about with every small pointer move. `shine:` can't switch between the pointer and a point, so `scene/glass.plm` has two bodies over one outline (`scene/glass_outline.plm`): the pointer's while closed, a fixed light while open.
- A list with `view:` inside another layout scrolls with the wheel only if it has a name (`column wifi_list { view: … }`); unnamed, it stays put. Each list sits in a `group` with its scroll bar, drawn from `name.scroll` and `name.content`.
- A new or changed `surface` is not applied by a live reload: the Shell has to be restarted (the colour picker's cover, `picker.plm`).
- A shader's `behind()` reads the right part of the screen only on the main surface of a pleamar process that runs the scene alone. On a named surface, or in a scene brought in with `import scene`, it read elsewhere, and there `screen.width` was the main scene's surface (640 × 400). So the colour picker's cover is a process of its own, `picker.plm` (with `picker.luau`), which `saturn.luau` starts with `spawn` and drives with `pleamar --say saturn-picker "fact picking true"`; the cover answers with `pleamar --say saturn "emit color_picked N"` (one number per event). It ends with the Shell's logic. A named surface also draws only what is written inside its `surface name { }` block.
- On niri, `name.cursor.x` is not kept up to date, so something that follows the pointer on a surface is drawn by a shader from `s.pointer` over the whole surface (the magnifier). A full-screen surface gets the room the pinned pill reserves only with `reserve: -1`.
- What a shader's `behind()` sees is worked out from a screenshot with the scene in it, so a shader that is fully opaque somewhere loses what is behind it there for good, The magnifier (`shaders/magnifier.wgsl`) stops at 0.88 alpha, like pleamar's own lens.
- Under `screens: each`, pleamar 0.8.12 places monitor copy `k` at plane origin `(0, k * 10000)` while leaving a shader's `s.origin` at `(0, 0)`, so `behind(s, at)` subtracts `k * 10000` and samples mirrored pixels on `screen.index > 0`. `picker.plm` passes `screen.index` to `shaders/magnifier.wgsl`, which adds `max(screen.index * 10000.0 - s.origin.y, 0.0)` to `at.y`.
- hyprpicker 0.4.8 can't run on niri 26.04 (it needs `ext-image-copy-capture-v1`), which is why the colour picker draws its own magnifier and reads the pixel with grim.
- A list's measured `name.content` isn't reliable under `screens: each` either (it showed a scroll bar under lists that fit), so the emoji page and the Launcher give `Scrollbar` a computed height (`emoji_content_h`, `ln_content_h`).
- A list with `view:` whose only child is an unkeyed `for` is taken for a windowed list (pleamar's long-list mode): it scrolls over a length worked out as if every row were as tall as the first. With rows of different heights (the Launcher's All: a short heading first), it didn't scroll at all. Give such a list its real length with `content:` (`content: ln_content_h`).
- Luau allows 200 locals in one function, and `saturn.luau`'s top level is close to it: put a new feature's logic in a module of its own (`require("launcher")(shared)`, as `launcher.luau` does), handing it what it needs from `saturn.luau`.
- Event payloads are numbers. An event with named arguments reaches the logic as a table by name (`arg()` in `saturn.luau`).
- `spawn` throws when the program isn't on PATH.
- pleamar can't inhibit the Compositor's shortcuts, and niri runs its own Key Bindings before any window hears the keys. So Saturn Settings' Keybindings page records only keys still free; for one the Compositor already uses (taking it over), it takes the keys typed into a field (`Super+Q`). A Saturn Key Binding runs `saturn-shortcut N` (the flake's package); from a checkout without it, Settings writes pleamar's full store path instead, as the Compositor's PATH has no pleamar.
- In `--film`, `keydown:Super_L` is heard by the logic's `held()` but not by a rule's `key.super`: the Keybindings page reads both.

## Architectural rules

1. **Only Compositor Backends know about specific Compositors.** In saturnctl, compositor-specific code lives only under `saturnctl/backend/<name>/`, and `saturnctl/backend/backend.odin` is the only place that lists them. Both Shells use the Compositor Model from saturnctl and never talk to a Compositor directly, even where their toolkit offers compositor-specific features.
2. **The protocol is a public contract.** Field names in `saturnctl/model/` are the JSON names. Renaming or removing a field, method, event or error code is a breaking change: update `docs/saturnctl-protocol.md` and bump `PROTOCOL_VERSION`. Adding things is not breaking.
3. **The two Shells share no code.** QML and Pleamar scenes can't import each other. Anything both need belongs in saturnctl, except device Services (audio, network, Bluetooth, battery), which each Shell takes from its own toolkit (ADR 0005).
4. **(Quickshell Shell) The Shared layer holds no visuals.** Services, Settings and the saturnctl client contain no styling or layout; that belongs to Themes.
5. **(Quickshell Shell) Themes are self-contained.** A Theme lives entirely in `shells/quickshell/themes/<name>/`, owns its whole structure, and never imports from another Theme. Themes talk to the world only through Shared Services, never to the Daemon or a Compositor directly. Duplicating code between Themes is accepted.
6. **(Quickshell Shell) State that must survive a Theme switch lives in the Shared layer.** Anything a Theme keeps itself is lost when the Active Theme changes. `shell.qml` must fall back to the previous or default Theme if a Theme fails to load.

## saturnctl conventions

- The daemon is single-threaded with one `epoll` loop. Don't add threads or blocking waits without a timeout.
- Keep translation and parsing logic in pure procedures that take parsed JSON or text (e.g. `niri.parse_windows`, `system.parse_meminfo`, `session.detect`) and test them with fixtures in `testdata/`. Fixtures are synthetic; don't commit real window titles or hostnames.
- Per-request allocations go on `context.temp_allocator`, which the loop frees each iteration.
- Odin's stdlib quirks worked around here: `core:net` has no Unix sockets (use `unixsock/`); `core:sys/linux` has no `signalfd` wrapper, and its `getsockopt` truncates `ucred`; `core:encoding/json` prints f64 at full precision (`jsonx` registers a shortest-form marshaler).

## Planned layout

```
saturnctl/                 # the Daemon (Odin)
shells/
  quickshell/              # one process: `qs -p shells/quickshell`
    shell.qml              # creates the Shared layer, loads the Active Theme in a Loader
    shared/                # Shared layer: saturnctl client, Services, Settings; no visuals
    themes/<name>/         # one folder per Theme, root component Theme.qml
  pleamar/                 # one scene; names follow Marea and may change after prototyping
    saturn.plm, saturn.luau, scene/, common/skins.plm
docs/                      # architecture.md, saturnctl-protocol.md, adr/
```

## Repository setup

The repo is a bare repository (`Saturn.git/`) with worktrees inside it; this checkout is the `master` worktree. Worktree links use absolute paths, so if `Saturn.git` is moved, run `git worktree repair <worktree>` from inside `Saturn.git`.

## Agent skills

### Issue tracker

Issues are tracked in GitHub Issues on `iErik/Saturn`, through the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

The five default labels: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: `CONTEXT.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.

# Saturn repository instructions

Use [CONTEXT.md](../CONTEXT.md) for domain vocabulary (Workspace, Output, Focused Window, Shared layer; Theme only for Quickshell, Skin only for Pleamar). Read [the architecture](../docs/architecture.md) and relevant [ADRs](../docs/adr/) before changing a component boundary. Extensions are out of scope (ADR 0003).

## Build, test, and check

From the repository root:

```sh
nix develop                  # Odin, Pleamar, and runtime utilities
make -C saturnctl             # debug build -> saturnctl/build/saturnctl
make -C saturnctl check       # Odin type-check with -vet -strict-style -warnings-as-errors
make -C saturnctl test        # all packages containing *_test.odin
(cd saturnctl && odin test ./session -vet -strict-style -warnings-as-errors -define:ODIN_TEST_NAMES=session.test_detect)
```

The last command runs one test; use the package directory and fully qualified `package.procedure` for another test. Run both `make check` and `make test` for Daemon changes. `nix build .#saturnctl .#saturn-shell .#pinboard` builds the packaged outputs.

After changing Pleamar scenes or shared parts, run `pleamar --check shells/pleamar/saturn.plm` or check the affected entry point (`shells/pleamar/settings.plm`, `shells/pleamar/snap.plm`, `apps/pinboard/pinboard.plm`). Use `pleamar --layout <scene>` to inspect layout clipping and overlap, and `pleamar --grammar` to verify scene syntax.

For live work, run `./run daemon` and `./run shell` separately. The Pleamar Shell resolves `saturnctl` on `PATH`; `./run shell` appends the repo build directory, so an installed copy can take precedence. Inspect the Quickshell Shared layer with `./run quickshell ipc call saturn status` after starting `./run quickshell`. To isolate a live test, pass the same `SATURNCTL_SOCKET` to the Daemon and clients; use a short path such as `$XDG_RUNTIME_DIR/saturnctl-test.sock` (107-byte maximum).

## Architecture

- **`saturnctl/`** is one Odin binary containing both the Daemon and CLI. Niri and Hyprland Compositor Backends translate native IPC into a cached, neutral Compositor Model. Compositor-specific IPC belongs in `backend/<name>/`; `backend/backend.odin` owns Backend dispatch. Both Shells use the model rather than talking directly to Compositors. They share no UI code and get device Services (audio, network, Bluetooth, battery) from their own toolkits, not saturnctl.
- **Quickshell Shell:** `shells/quickshell/shared/` owns a persistent QML socket connection and exposes `Compositor` and `System` Services. `shell.qml` currently exposes status IPC, not a Theme Loader. When adding Themes, keep each under `themes/<name>/` with a `Theme.qml` entry point and no imports from other Themes. The Shared layer stays nonvisual and owns state that survives a Theme switch; Themes use Shared Services only. A failed Theme load must fall back to the previous or default Theme.
- **Pleamar Shell:** `shells/pleamar/saturn.plm` declares the scene, permissions and bindings; `saturn.luau` bridges model updates into the scene by spawning `saturnctl subscribe` and invokes CLI commands for actions. Skins in `common/skins.plm` change values in one fixed structure, not the structure itself. Settings and Snap have separate scene entry points.
- **Pinboard:** a standalone Pleamar app launched or focused from the Toolbar. Its Luau logic owns canvas interactions, while `apps/pinboard/scripts/board.py` handles isolated per-window sessions, shared preferences, and `.pin` archives. Preserve the documented ZIP format and original media when changing persistence; see [Pinboard's README](../apps/pinboard/README.md).

## Repository-specific conventions

- Treat [the saturnctl protocol](../docs/saturnctl-protocol.md) and the CLI's JSON output as public contracts. Keep IDs as opaque strings, keep model field names as the wire names, and preserve one compact JSON object per line from `saturnctl subscribe`. Document protocol changes; bump `PROTOCOL_VERSION` for breaking changes to fields, methods, events, or error codes.
- Keep the Daemon single-threaded with one `epoll` loop and bound blocking waits. Model-changing events trigger a Backend refresh, not patches from event payloads; the Daemon broadcasts changed JSON lists. The cache owns an arena per refresh, while per-request allocations use `context.temp_allocator` and are freed each loop iteration. Keep translation and parsing pure and use synthetic `testdata/` fixtures.
- Pleamar's `screens: each` does not provide reliable measured layout sizes to shapes. Keep the computed pill width, per-page heights in `scene/control_center/sizes.plm`, and the glass geometry in step. Anchor parts above the pill to `pill_top`; keep the pill and Control Center as one closed path to avoid a lit seam. Changes that animate the glass's size must call `moving()` in `saturn.luau` to coordinate lens captures.
- A fact written by Luau does not fire its own `on("fact:...")` handlers; call shared transition logic explicitly (for example, `cc_closed()`). Give icon-only zones a `label:` and restart the scene after changing a `surface`; live reload does not apply those changes. See [CLAUDE.md](../CLAUDE.md) for more Pleamar runtime quirks. Use four-space indentation in QML.

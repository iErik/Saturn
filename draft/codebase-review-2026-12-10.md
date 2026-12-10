# Saturn Codebase Review — 2026-12-10

Full-repository audit covering the Daemon (`saturnctl`), Quickshell Shell (`shells/quickshell`), Pleamar Shell & Settings (`shells/pleamar`), and Pinboard (`apps/pinboard`).

---

## 1. Potential Bugs & Reliability Issues

### 1.1 Quickshell Shell fallback socket path mismatch
- **Files:** `shells/quickshell/shared/Saturnctl.qml:23-24`, `saturnctl/protocol/protocol.odin:137-147`
- **Issue:** When `XDG_RUNTIME_DIR` is unset, `Saturnctl.qml` falls back to `/tmp/saturnctl.sock`, whereas the Daemon and CLI fall back to `/tmp/saturnctl-<uid>.sock`. In environments without `XDG_RUNTIME_DIR`, the Quickshell Shell cannot connect to the Daemon.
- **Fix:** Update `Saturnctl.qml` to compute `/tmp/saturnctl-<uid>.sock` to match `protocol.default_socket_path`.

### 1.2 Unbounded Compositor Backend event buffers
- **Files:** `saturnctl/backend/niri/niri.odin:149-160`, `saturnctl/backend/hyprland/hyprland.odin:131-142`
- **Issue:** Incoming bytes from the Compositor event stream are appended to the read buffer with no maximum line/buffer bound. A malformed or unterminated event stream can grow memory indefinitely.
- **Fix:** Enforce a maximum buffer/line size in both Compositor Backends and treat overflow as an invalid/disconnected stream so the Daemon resets and reconnects cleanly.

### 1.3 Unchecked `set_nonblocking` on Compositor Backend event sockets
- **Files:** `saturnctl/backend/niri/niri.odin:125-126`, `saturnctl/backend/hyprland/hyprland.odin:107-108`
- **Issue:** Both Compositor Backends ignore the error returned by `set_nonblocking`. Because event handlers drain reads until `EAGAIN`, a socket left in blocking mode can stall the Daemon's single-threaded `epoll` event loop.
- **Fix:** Check the return value of `set_nonblocking`, close the fd on failure, and return the error from connection setup.

### 1.4 Socket unlink race on concurrent Daemon startup
- **Files:** `saturnctl/daemon/daemon.odin:120-130`
- **Issue:** After a failed liveness probe, Daemon startup unconditionally unlinks the socket path before binding. Two simultaneous `saturnctl daemon` starts can both pass the probe; the second then unlinks the live socket bound by the first.
- **Fix:** Protect startup with an `flock` lockfile (or distinguish `ECONNREFUSED` from other connect errors and make stale-socket replacement race-safe).

### 1.5 Concurrent write races in `settings_backend.py` and `weather.py`
- **Files:** `shells/pleamar/scripts/settings_backend.py:206-212, 436-473`, `shells/pleamar/scripts/weather.py:179-184`
- **Issue:** Both Python helpers write to a fixed temporary filename (`.settings.json.tmp` / `.weather.json.tmp`) before `os.replace`. In `settings_backend.py`, overlapping invocations (e.g. rapid slider drags or setting toggles) can collide on the temp file or clobber each other's read-modify-write patches.
- **Fix:** Standardize on an `atomic_write_json` helper using `tempfile.NamedTemporaryFile(dir=..., delete=False)` + `os.replace`, and guard `settings_backend.py`'s read-modify-write cycle with `fcntl.flock`.

### 1.6 Temporary files leaked on error in `color.sh` and `clip.sh`
- **Files:** `shells/pleamar/scripts/color.sh:17-28`, `shells/pleamar/scripts/clip.sh:16-19`
- **Issue:** Under `set -e`, `color.sh` exits without removing fixed `shot.ppm` if `grim`, `identify`, or the crop fails; `clip.sh` exits without removing `"$out.part"` if `cliphist decode` fails.
- **Fix:** Use `mktemp` where appropriate and register a `trap 'rm -f ...' EXIT` cleanup handler in both scripts.

### 1.7 Cramped bottom row spacing in Pleamar Settings → Apps
- **Files:** `shells/pleamar/settings/apps.plm:32-34, 102-120, 178-196`
- **Issue:** Mirrors the `Icon Theme` spacing bug previously fixed in `appearance.plm`: Rows 1–2 and 4–5 are `50px` tall starting `+4px` below their dividers, whereas Row 3 (`Terminal`) and Row 6 (`Video Player`) start only `+2px` below divider `150` (`y = 152`), shrink to `48px`, and leave only `6px` above the bottom of Card 1 (`206px` vs `10px` left/right hover inset).
- **Fix:** Start Row 3 and Row 6 at `y = 154` with height `50px`, and increase Card 1 height from `206` to `214` (and adjust Card 2's status text / card height accordingly) so all hover rows have symmetric margins.

### 1.8 Pinboard session temp directories are never cleaned up
- **Files:** `apps/pinboard/scripts/board.py:113-116, 160-163, 601`, `apps/pinboard/pinboard.luau:111, 1076`
- **Issue:** Each launch and `.pinboard` archive open creates a new session directory under `XDG_RUNTIME_DIR` (or `/tmp`) and extracts media into it, but no board-switch or shutdown path deletes owned session directories. Repeated launches accumulate media in runtime/tmp storage.
- **Fix:** Remove owned session directories on board switch and orderly exit, and optionally prune stale session directories from dead PIDs on startup.

### 1.9 Pinboard video filmstrip thumbnail cache grows unbounded
- **Files:** `apps/pinboard/pinboard.luau:217-219, 462-466, 506-515`
- **Issue:** `film_thumbs` stores every extracted video thumbnail path for the lifetime of the process without eviction when switching videos, removing items, or changing boards.
- **Fix:** Clear or evict entries (and delete their temporary thumbnail files) when changing boards, deleting video items, or exceeding a bounded LRU/size limit.

### 1.10 Pinboard `new-window.sh` fails when `XDG_RUNTIME_DIR` is missing or invalid
- **Files:** `apps/pinboard/scripts/new-window.sh:14`
- **Issue:** `new-window.sh` passes `$XDG_RUNTIME_DIR` directly to `mktemp` without checking whether it is set/writable or falling back to `/tmp` (unlike `board.py:new_session_dir`).
- **Fix:** Validate `XDG_RUNTIME_DIR` (create or verify writable) and fall back to `/tmp` consistently with `board.py`.

---

## 2. Standardization & Component / Code Reuse Opportunities

### 2.1 Extract reusable `.plm` UI components and spacing tokens in Pleamar Settings
- **Files:** `shells/pleamar/settings/appearance.plm`, `apps.plm`, `display.plm`, `location.plm`, `power.plm`, `about.plm`, `services.plm`, `wallpaper.plm`, `style.plm`
- **Opportunity:** Card containers, section headers, hoverable picker rows, slider+badge rows, switch rows, and segmented pill controls are hand-coded with magic `y` coordinates in every Settings page. Extracting shared components (`Card`, `SliderRow`, `PickerRow`, `SwitchRow`, `SegmentedControl`) and layout tokens (`row_h`, `row_gap`, `card_pad`, `hover_inset`) eliminates boilerplate and prevents off-by-2px spacing bugs.

### 2.2 Deduplicate `Scrollbar` and `GlassFrame` between Pleamar Shell and Pinboard
- **Files:** `apps/pinboard/style.plm:44-132`, `apps/pinboard/pinboard.plm:278-316`, `apps/pinboard/scene/menu.plm:76-128`, `apps/pinboard/scene/video_hud.plm:48-91`, `shells/pleamar/common/scrollbar.plm`, `shells/pleamar/common/glass_frame.plm`
- **Opportunity:** Pinboard forks `Scrollbar` in `apps/pinboard/style.plm` and inlines glass body + rim shader setup in three places instead of reusing `CommonScrollbar` and `GlassFrame`. Move/parameterize shared Pleamar UI primitives so both Pleamar Shell and Pinboard import a single source of truth.

### 2.3 Extract reusable `.plm` menu components in Pinboard
- **Files:** `apps/pinboard/scene/menu.plm`
- **Opportunity:** Menu action rows, Settings tiles, segmented controls, and Keybindings shortcut pills repeat identical box/hover/zone/text patterns across the 900+ line `menu.plm`. Extracting small local components (`MenuRow`, `SettingsTile`, `ShortcutPill`, `SegControl`) will simplify maintenance and guarantee consistent sizing and hit targets.

### 2.4 Modularize monolithic Luau scripts and deduplicate shared helpers
- **Files:** `apps/pinboard/pinboard.luau` (3,613 lines), `shells/pleamar/settings.luau` (3,248 lines), `shells/pleamar/saturn.luau` (2,136 lines), `shells/pleamar/picker.luau`, `shells/pleamar/snap.luau`
- **Opportunity:**
  - Helpers like `arg()` (4 copies) and `trim()` (3 copies) are duplicated across Luau entry points.
  - `settings.luau` repeats `run("python3", ...)` + JSON decoding + error handling across dozens of handlers; a single backend request helper would centralize error reporting and parsing.
  - If Pleamar's Luau runtime supports module loading (`require`), split the 2k–3.6k line monoliths by domain (e.g. keybindings, video, persistence, canvas in Pinboard; per-section handlers in Settings).

### 2.5 Deduplicate identical SVG icon assets
- **Files:** `shells/pleamar/icons/`, `shells/pleamar/settings/icons/`, `apps/pinboard/icons/`
- **Opportunity:** Five byte-identical SVG icons are duplicated across directories (`moon.svg` in `shells/pleamar/icons/` and `shells/pleamar/settings/icons/`; `chevron-left.svg`, `chevron-right.svg`, `lock.svg`, and `settings-2.svg` in both `shells/pleamar/icons/` and `apps/pinboard/icons/`). Consolidate shared icons or verify whether Pinboard needs self-contained assets for standalone Nix packaging.

---

## 3. GitHub Issues Index

| Issue | Type | Summary |
| --- | --- | --- |
| [#1](https://github.com/iErik/Saturn/issues/1) | `bug` | Quickshell Shell: match Daemon fallback socket path when `XDG_RUNTIME_DIR` is unset |
| [#2](https://github.com/iErik/Saturn/issues/2) | `bug` | saturnctl: bound Compositor Backend event buffers to prevent unbounded memory growth |
| [#3](https://github.com/iErik/Saturn/issues/3) | `bug` | saturnctl: check `set_nonblocking` errors on Compositor Backend event sockets |
| [#4](https://github.com/iErik/Saturn/issues/4) | `bug` | saturnctl: prevent socket unlink race during concurrent Daemon startup |
| [#5](https://github.com/iErik/Saturn/issues/5) | `bug` | Pleamar Shell: prevent concurrent write races in `settings_backend.py` and `weather.py` |
| [#6](https://github.com/iErik/Saturn/issues/6) | `bug` | Pleamar Shell: clean up temporary files on failure in `color.sh` and `clip.sh` |
| [#7](https://github.com/iErik/Saturn/issues/7) | `bug` | Pleamar Settings: fix cramped bottom row spacing on Apps page (`Terminal` and `Video Player`) |
| [#8](https://github.com/iErik/Saturn/issues/8) | `bug` | Pinboard: clean up session temp directories on board switch and exit |
| [#9](https://github.com/iErik/Saturn/issues/9) | `bug` | Pinboard: evict or bound the video filmstrip thumbnail cache (`film_thumbs`) |
| [#10](https://github.com/iErik/Saturn/issues/10) | `bug` | Pinboard: validate `XDG_RUNTIME_DIR` and fall back to `/tmp` in `new-window.sh` |
| [#11](https://github.com/iErik/Saturn/issues/11) | `enhancement` | Pleamar Settings: extract reusable `.plm` UI components and layout spacing tokens |
| [#12](https://github.com/iErik/Saturn/issues/12) | `enhancement` | Pinboard: deduplicate `Scrollbar` and `GlassFrame` with shared Pleamar components |
| [#13](https://github.com/iErik/Saturn/issues/13) | `enhancement` | Pinboard: extract reusable `.plm` menu components in `scene/menu.plm` |
| [#14](https://github.com/iErik/Saturn/issues/14) | `enhancement` | Pleamar Shell & Pinboard: modularize monolithic Luau scripts and deduplicate shared helpers |
| [#15](https://github.com/iErik/Saturn/issues/15) | `enhancement` | Pleamar Shell & Pinboard: deduplicate identical SVG icon assets |

# Pinboard

An infinite-canvas reference image board built with [Pleamar](https://github.com/k4ditano/pleamar), inspired by PureRef.

## Running

```sh
pleamar --scene apps/pinboard/pinboard.plm --no-hud
```

Pinboard can also be launched (or focused if already open) from the Pleamar Shell's Toolbar via the **Pinboard** (`tool_book`) button.

## Controls

| Action | Input |
|---|---|
| Copy selected image(s) to clipboard | `Ctrl+C` or Context menu → **Copy** |
| Paste image / copied media files | `Ctrl+V` or Context menu → **Paste** |
| Drop images, videos (`.mp4`/`.webm`/`.mkv`/`.mov`, animated `.webp`), or `.pin` boards | Drag & drop onto the window |
| Select & bring to front | Left-click item (videos remain clickable to control playback while locked) |
| Multi-select items | `Ctrl` + drag on empty canvas (box-select), `Shift` + drag (add to selection), `Shift`/`Ctrl` + click item, or `Ctrl+A` |
| Align selected items (left / right / top / bottom) | `Ctrl+Left` / `Ctrl+Right` / `Ctrl+Up` / `Ctrl+Down` or Context menu → **Selection** |
| Play / pause selected video | Video HUD button, `K`, or `Space` (when canvas is unlocked) |
| Skip selected video back / forward 5 seconds | `←` / `→` |
| Cycle playback speed (`x1`, `x0.5`, `x0.25`, `x1.25`, `x1.5`, `x1.75`, `x2`) | Video HUD speed button |
| Step selected video frame-by-frame | Video HUD Prev/Next buttons or `,` / `.` |
| Scrub selected video timeline | Click or drag the video HUD scrubber bar |
| Show frame-by-frame thumbnail strip | Video HUD `gallery-horizontal-end` toggle button (scroll with wheel or scrollbar, click any frame to jump, `Ctrl+C` to copy active frame, or drag a frame onto the canvas) |
| Move selected image(s) | Left-drag selected item |
| Deselect | Left-click empty canvas or `Escape` |
| Delete selected image(s) | `Delete` or `Backspace` |
| Undo / Redo last canvas edit (move, align, delete, paste/drop) | `Ctrl+Z` / `Ctrl+Shift+Z` (or `Ctrl+Y`) |
| Pan canvas | Left-drag empty canvas, middle-drag anywhere, or `Space` + left-drag anywhere |
| Zoom toward cursor | Scroll wheel or touchpad pinch |
| Smooth zoom | `Alt` + left-drag anywhere (up/right zooms in, down/left zooms out) |
| Reset view (100% at origin) | `0` or `Home` |
| Fit all images in view | `F` |
| New window | `Ctrl+N` or Context menu → **File → New** |
| Open `.pin` board | `Ctrl+O` or Context menu → **File → Open…** |
| Open recent `.pin` board | Context menu → **File → Recents** |
| Save / Save as `.pin` | `Ctrl+S` / `Ctrl+Shift+S` or Context menu → **File → Save / Save as…** |
| Move window | `Super` + left-drag anywhere, or drag the auto-hiding top strip |
| Resize window | Drag window edges or corners |
| Maximize / restore | Double-click top strip or its maximize button |
| Fullscreen | `F11` |
| Lock / unlock canvas | `Ctrl+L` or Context menu → **Lock canvas** |
| Context menu (File, Lock canvas, Settings) | Right-click anywhere on the canvas |
| Quit | `Ctrl+Q` or close button on top strip |

All keyboard shortcuts (primary and secondary slots) and canvas/mouse controls (**Left-drag canvas**: Pan / Select box, **Drag-zoom key**: Alt / Ctrl / Shift / Off, **Scroll-zoom key**: None / Ctrl / Alt / Shift) can be customized in **Settings → Keybindings** (right-click → Settings → Keybindings). Context-menu shortcut labels and the empty-canvas hint update automatically.

Pasted and dropped images and videos are always kept at their natural pixel dimensions and proportions. Videos loop automatically without audio (live decode capped at 1080p height while keeping the original file untouched); paused videos hold their exact frame at zero CPU and restore it on reopen.

## Storage & `.pin` format

Fresh Pinboard windows always open as a blank canvas in an isolated session directory (under `$XDG_RUNTIME_DIR`, or `/tmp` without it), while global preferences (appearance, dot grid, canvas/mouse behavior, and keybindings) persist in `$XDG_DATA_HOME/pinboard/settings.json` (defaulting to `~/.local/share/pinboard/settings.json`).

Session directories are temporary: every board a Window opens (a blank one, or a `.pin` unpacked) gets one, marked with the Window's process, and Pinboard deletes it when the Window shows another board and when the Window ends, however it ends (a small reaper process waits for it). Starting Pinboard also deletes those left by Windows no longer running. A board that was never saved to a `.pin` is therefore gone when its Window closes or opens another board, as it always was: no Window ever reopened a session. Only directories Pinboard marked as its own sessions are deleted; a `PINBOARD_BOARD_DIR` never is.

Saved boards use the **`.pin`** format — a standard ZIP container (`application/x-pinboard`) written atomically:

```
my-board.pin (ZIP)
├── mimetype            # uncompressed: "application/x-pinboard"
├── board.json          # deflate-compressed version 1 manifest (camera, lock, optional overrides, items)
└── images/
    └── img-<id>.<ext>  # stored uncompressed for PNG/JPEG/WebP/GIF/AVIF (100% lossless), deflate for BMP/TIFF/SVG
```

Opening or saving a `.pin` file binds the window to that document (`Pinboard · my-board.pin`, with `•` when modified) so subsequent `Ctrl+S` saves overwrite it directly.

### File manager integration

Run once to register `*.pin` (`application/x-pinboard`) and install `saturn.pinboard.desktop` so double-clicking a `.pin` file in your file manager opens it in a new Pinboard Window:

```sh
apps/pinboard/scripts/install-desktop.sh
```

Or open any `.pin` file directly from a terminal:

```sh
apps/pinboard/scripts/open.sh path/to/board.pin
```

## Layout

| File | What it holds |
|---|---|
| `pinboard.plm` | the Pleamar scene: frameless window, canvas zones, image list, auto-hiding top strip, resize handles, HUD pill |
| `pinboard.luau` | camera math, clipboard & drag-and-drop import, selection/z-order/drag/delete, session & `.pin` persistence |
| `sessions.luau` | deletes the session a Window leaves when it opens another board (after any save from it), required by `pinboard.luau` |
| `recents.luau` | tracks and publishes recently opened `.pin` files (`$XDG_DATA_HOME/pinboard/recents.json`), required by `pinboard.luau` |
| `style.plm` | visual tokens (kept separate so a future Saturn liquid-glass frame Skin can plug in) |
| `shaders/grid.wgsl` | adaptive infinite dot-grid shader |
| `scene/menu.plm` | morphing translucent liquid-glass context menu, Settings, Appearance, and Keybindings widget |
| `scene/video_hud.plm` | translucent liquid-glass floating video playback HUD & virtualized frame-by-frame filmstrip |
| `scripts/board.py` | per-window session dirs (and deleting them), global settings, lossless media copying, probing (`ffprobe` for videos), and `.pin` pack/unpack |
| `scripts/video_feed.py` | silent `ffmpeg` frame feeder (with playback speed), zero-CPU paused still frames (`PLMS`), and lazy chunked thumbnail extraction |
| `scripts/new-window.sh` | launches an independent empty Pinboard Window |
| `scripts/open.sh` | launches Pinboard, optionally opening a `.pin` file in a new Window (`PINBOARD_OPEN_FILE`) |
| `scripts/install-desktop.sh` | installs `saturn.pinboard.desktop` and registers `*.pin` (`application/x-pinboard`) |
| `desktop/saturn-pinboard-mime.xml` | Freedesktop MIME type definition for `.pin` archives |
| `icons/` | Lucide icons (`book-image` as `saturn.pinboard.svg`, `lock`, `chevron-left`, `chevron-right`, `settings-2`, `play`, `pause`, `step-back`, `step-forward`, `gallery-horizontal-end`, `loader-circle`), ISC (`icons/LICENSE`) |

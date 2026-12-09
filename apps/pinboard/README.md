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
| Multi-select items | `Shift`/`Ctrl` + click item, `Shift`/`Ctrl` + drag marquee on empty canvas, or `Ctrl+A` |
| Play / pause selected video | Video HUD button or `K` |
| Cycle playback speed (`x1`, `x0.5`, `x0.25`, `x2`) | Video HUD speed button |
| Step selected video frame-by-frame | Video HUD Prev/Next buttons or `,` / `.` |
| Scrub selected video timeline | Click or drag the video HUD scrubber bar |
| Show frame-by-frame thumbnail strip | Video HUD `gallery-horizontal-end` toggle button (scroll with wheel or scrollbar, click any frame to jump) |
| Move selected image(s) | Left-drag selected item |
| Deselect | Left-click empty canvas or `Escape` |
| Delete selected image(s) | `Delete` or `Backspace` |
| Pan canvas | Left-drag empty canvas, or `Space` + left-drag anywhere |
| Zoom toward cursor | Scroll wheel or touchpad pinch |
| Smooth zoom | `Alt` + left-drag anywhere (up/right zooms in, down/left zooms out) |
| Reset view (100% at origin) | `0` or `Home` |
| Fit all images in view | `F` |
| New window | `Ctrl+N` or Context menu → **File → New** |
| Open `.pin` board | `Ctrl+O` or Context menu → **File → Open…** |
| Save / Save as `.pin` | `Ctrl+S` / `Ctrl+Shift+S` or Context menu → **File → Save / Save as…** |
| Move window | `Super` + left-drag anywhere, or drag the auto-hiding top strip |
| Resize window | Drag window edges or corners |
| Maximize / restore | Double-click top strip or its maximize button |
| Fullscreen | `F11` |
| Context menu (File, Lock canvas, Settings) | Right-click anywhere on the canvas |
| Quit | `Ctrl+Q` or close button on top strip |

Pasted and dropped images and videos are always kept at their natural pixel dimensions and proportions. Videos loop automatically without audio (live decode capped at 1080p height while keeping the original file untouched); paused videos hold their exact frame at zero CPU and restore it on reopen.

## Storage & `.pin` format

Untitled boards auto-save to `$XDG_DATA_HOME/pinboard/autosave/` (defaulting to `~/.local/share/pinboard/autosave/`), and global preferences live in `~/.local/share/pinboard/settings.json`.

Explicitly saved boards use the **`.pin`** format — a standard ZIP container (`application/x-pinboard`) written atomically:

```
my-board.pin (ZIP)
├── mimetype            # uncompressed: "application/x-pinboard"
├── board.json          # deflate-compressed version 1 manifest (camera, lock, optional overrides, items)
└── images/
    └── img-<id>.<ext>  # stored uncompressed for PNG/JPEG/WebP/GIF/AVIF (100% lossless), deflate for BMP/TIFF/SVG
```

Opening or saving a `.pin` file binds the window to that document (`Pinboard · my-board.pin`, with `•` when modified) in an isolated session directory so your `~/.local/share/pinboard/autosave/` scratchpad is never overwritten.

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
| `pinboard.luau` | camera math, clipboard & drag-and-drop import, selection/z-order/drag/delete, debounced autosave |
| `style.plm` | visual tokens (kept separate so a future Saturn liquid-glass frame Skin can plug in) |
| `shaders/grid.wgsl` | adaptive infinite dot-grid shader |
| `scene/menu.plm` | morphing translucent liquid-glass context menu, Settings, and Appearance widget |
| `scene/video_hud.plm` | translucent liquid-glass floating video playback HUD & virtualized frame-by-frame filmstrip |
| `scripts/board.py` | autosave, global settings, lossless media copying, probing (`ffprobe` for videos), and `.pin` pack/unpack |
| `scripts/video_feed.py` | silent `ffmpeg` frame feeder (with playback speed), zero-CPU paused still frames (`PLMS`), and lazy chunked thumbnail extraction |
| `scripts/new-window.sh` | launches an independent empty Pinboard Window (`PINBOARD_BOARD_DIR`) |
| `scripts/open.sh` | launches Pinboard, optionally opening a `.pin` file in a new Window (`PINBOARD_OPEN_FILE`) |
| `scripts/install-desktop.sh` | installs `saturn.pinboard.desktop` and registers `*.pin` (`application/x-pinboard`) |
| `desktop/saturn-pinboard-mime.xml` | Freedesktop MIME type definition for `.pin` archives |
| `icons/` | Lucide icons (`book-image` as `saturn.pinboard.svg`, `lock`, `chevron-left`, `chevron-right`, `settings-2`, `play`, `pause`, `step-back`, `step-forward`, `gallery-horizontal-end`), ISC (`icons/LICENSE`) |

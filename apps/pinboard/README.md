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
| Paste image / copied image files | `Ctrl+V` |
| Drop image files | Drag & drop onto the window |
| Select & bring to front | Left-click image |
| Move image | Left-drag image |
| Deselect | Left-click empty canvas or `Escape` |
| Delete selected image | `Delete` or `Backspace` |
| Pan canvas | Left-drag empty canvas, or `Space` + left-drag anywhere |
| Zoom toward cursor | Scroll wheel or touchpad pinch |
| Smooth zoom | `Ctrl` + left-drag anywhere (up/right zooms in, down/left zooms out) |
| Reset view (100% at origin) | `0` or `Home` |
| Fit all images in view | `F` |
| Move window | `Super` + left-drag anywhere, or drag the auto-hiding top strip |
| Resize window | Drag window edges or corners |
| Maximize / restore | Double-click top strip or its maximize button |
| Fullscreen | `F11` |
| Context menu (New, Lock canvas, Settings) | Right-click anywhere on the canvas |
| Quit | `Ctrl+Q` or close button on top strip |

Pasted and dropped images are always kept at their natural pixel dimensions and proportions.

## Storage & `.pin` format

Pinboard auto-saves to `$XDG_DATA_HOME/pinboard/autosave/` (defaulting to `~/.local/share/pinboard/autosave/`):

```
~/.local/share/pinboard/autosave/
├── board.json          # version 1 manifest (camera state + z-ordered items with relative paths)
└── images/
    └── img-<id>.<ext>  # lossless copies of pasted PNGs and dropped/imported image files
```

Deleting an image from the board removes its copy under `images/` and never touches the original file on disk. This self-contained directory layout maps directly to the planned `.pin` archive format (a lossless ZIP archive bundling `board.json` and `images/`).

## Layout

| File | What it holds |
|---|---|
| `pinboard.plm` | the Pleamar scene: frameless window, canvas zones, image list, auto-hiding top strip, resize handles, HUD pill |
| `pinboard.luau` | camera math, clipboard & drag-and-drop import, selection/z-order/drag/delete, debounced autosave |
| `style.plm` | visual tokens (kept separate so a future Saturn liquid-glass frame Skin can plug in) |
| `shaders/grid.wgsl` | adaptive infinite dot-grid shader |
| `scene/menu.plm` | morphing translucent liquid-glass context menu, Settings, and Appearance widget |
| `scripts/board.py` | autosave & global settings I/O, lossless image copying, URI decoding, and natural pixel dimension probing |
| `scripts/new-window.sh` | launches an independent empty Pinboard Window (`PINBOARD_BOARD_DIR`) |
| `icons/` | Lucide icons (`book-image` as `saturn.pinboard.svg`, `lock`, `chevron-left`, `chevron-right`, `settings-2`), ISC (`icons/LICENSE`) |

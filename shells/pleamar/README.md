# The Pleamar Shell

A liquid-glass pill at the bottom centre of every monitor, built on [Pleamar](https://github.com/k4ditano/pleamar). On the left are the pin, a search button that opens the Launcher, the Settings gear, and that monitor's Workspaces; in the centre, a dock with an icon for each Window on its active Workspace, in the order of niri's columns (pressing one focuses it); then the battery (where there is one), a toolbar button that opens the Toolbar, a second level of the pill above it, with camera, video, colour-picker, Pinboard, clipboard and emoji tools (the colour picker opens a third level above the toolbar and picks with its own magnifier, showing the colour under the pointer live while picking: the colour clicked is copied, shown in a square, and written in HEX, RGB, HSL, HSV, OKLCH or CMYK; Pinboard focuses or launches the standalone `apps/pinboard/` app; clipboard opens your clipboard history from cliphist above the toolbar, with a Clear button that asks first; emoji opens an emoji selector above the toolbar, with a search field and a tab per category, and pressing an emoji copies it; camera and video do nothing yet), and a settings button, and the clock in the right corner. The settings button grows the Control Center out of the pill, one piece of glass with it: Wi-Fi and Bluetooth rows, each with its switch, and volume and brightness sliders. Pressing the Wi-Fi row opens a page with the networks in range: pick one to join it, typing its password if it needs one, or disconnect from the one in use. Pressing the Bluetooth row opens a page with the devices: pick one to connect it (or disconnect it), and answer what it asks to pair, such as a code to type on a keyboard. The wheel over the settings button changes the volume directly, and with Ctrl held, the monitor's brightness; in the Control Center, the wheel over the brightness row changes it too. The Launcher searches as you type: All mixes the best apps, Windows, files (from `saturnctl`'s native index), commands (shut down, restart, log out, suspend, Settings, pin, Skin, screenshot, colour picker, Pinboard, Reindex files), clipboard entries and emoji in sections, with a calculation's answer on top (`10+10` shows 20; press it to copy it). Its tabs, or a prefix (`>` commands, `:` emoji, `#` clipboard, `@` Windows, `/` files, `=` a calculation), search one source. Up and Down move the highlight, Tab changes tab, Enter activates (Ctrl+Enter or Ctrl+click copies an emoji or an answer and keeps it open, or reveals a file's containing folder), and Escape clears the field, then closes it. Shut down, restart and log out ask for a second press. `pleamar --say saturn "emit ln_toggle 0"` opens it on monitor copy 0, for a keyboard shortcut. See `docs/architecture.md` §3 for the design.

## Requirements

- **pleamar** 0.8.11 or later.
- **saturnctl** on PATH, with its daemon running, for the Workspaces: `make install` in `saturnctl/`, then `saturnctl daemon`. Without the daemon the pill still works and shows a placeholder where the Workspaces go.
- **ddcutil** for external monitors' brightness. Your user needs access to `/dev/i2c-*` (usually the `i2c` group). A monitor without DDC/CI says so in the Control Center.
- **cliphist** and **wl-clipboard** for the clipboard history. Something must record into it for the whole session, e.g. in niri's config: `spawn-at-startup "wl-paste" "--watch" "cliphist" "store"`.
- **qalc** (libqalculate) for the Launcher's calculations, and **xdg-terminal-exec** for launching apps that run in a terminal; the flake bundles both, and its Home Manager module's `programs.saturn.terminal` chooses the terminal.
- **Noto Color Emoji** for the emoji selector. The flake's wrappers and devShell point fontconfig at it, and the Home Manager module installs it.
- **grim** and **ImageMagick** (`magick`) for the colour picker, which reads the pixel clicked with them; the colour is copied with `wl-copy`.
- NetworkManager or iwd, BlueZ and PipeWire/PulseAudio, through Pleamar's own services.

## Running

```sh
pleamar --scene shells/pleamar/saturn.plm
```

To start it with the desktop, add this line to `~/.config/pleamar/autostart` (with the absolute path to this folder):

```
pleamar --scene /path/to/Saturn/shells/pleamar/saturn.plm --no-hud
```

## Pinning, Auto-hide & Control Bar Width

The pin at the pill's left end (or **Settings → Control Bar**) decides how it behaves. **Pinned** (the default), it keeps a strip at the bottom of the screen and windows stay clear of it. **Unpinned**, windows use the whole screen and auto-hide takes over per Output: with **Intelligent Auto-hide** enabled (the default), the Control Bar and bottom-right Notification Pill stay visible whenever no window on that Output's active Workspace overlaps them (such as an empty desktop, or floating windows placed clear of the bar), and slide below the edge whenever any window overlaps them—regardless of focus. Turning **Intelligent Auto-hide** off in **Settings → Control Bar** switches both pills to classic auto-hide, hiding whenever unpinned until the pointer rests at the bottom edge. While hidden, pushing the pointer against the bottom edge brings it back after holding for about half a second while the line fills up (passing by only half-fills it, and nothing happens); it hides again a moment after the pointer leaves, unless the Control Center, Toolbar, or Launcher is open.

**Settings → Control Bar** also controls the bar's **Screen Edge** (**Bottom** or **Top**, with popovers, Toolbar, and Control Center opening downward when anchored at the top while the Notification Pill stays in the bottom-right corner), **Horizontal Alignment** (**Left**, **Center**, or **Right**), **Bar Width** (**Fit**, **Percent** `10%–100%`, **Pixels** `360–2560 px`, or **Full**), and **Spacing** (**Screen Edge Spacing** `0–32 px` and **Window Spacing** `0–32 px`, which adjusts the pinned exclusive zone live via a transparent strut surface). Extra width spreads evenly around the centered dock and clamps per Output. All Control Bar preferences persist across restarts and sync live via `pleamar --say saturn`.

## Skins

There are three: **liquid** (the default), **frosted** and **classic** (opaque, no glass). Switch live with:

```sh
pleamar --say saturn "fact skin frosted"
pleamar --say saturn "emit next_skin"      # the next one, e.g. from a key binding
```

The choice, and the pin, are saved in `~/.local/share/pleamar/saturn/settings.json`. A Skin's values live in `common/skins.plm`.

## Layout

| File | What it holds |
|---|---|
| `saturn.plm` | the scene: surface, permissions, services, facts and events |
| `saturn.luau` | the logic: the saturnctl bridge, ddcutil, audio/network/Bluetooth commands, the clipboard history, Settings |
| `common/skins.plm` | every Skin's values |
| `scene/declarations.plm` | the icons, shared by the parts |
| `scene/autohide.plm` | sliding the pill away while unpinned, and the edge that brings it back; includes the three below |
| `scene/glass.plm` | the glass: the pill and the Control Center as one shape, and its edge light |
| `scene/glass_outline.plm` | the glass's outline, one closed path, shared by its bodies and its edge light |
| `scene/pill/` | what sits on the pill: `pill.plm` (its row), `pin.plm`, `workspaces.plm`, `dock.plm`, `clock.plm`, `battery.plm`, `gear_button.plm` (does nothing yet), `toolbar_button.plm`, `settings_button.plm` |
| `scene/toolbar/toolbar.plm` | the toolbar: the pill's second level, opened by the toolbar button |
| `scene/toolbar/picker.plm` | the colour picker, a third level above the toolbar: the colour picked, its code, and the colour model |
| `picker.plm`, `picker.luau`, `shaders/magnifier.wgsl` | picking: a pleamar process of its own, which `saturn.luau` starts, with a clear cover over every monitor and a magnifier at the cursor; it reads the pixel under the pointer as it moves, and the one clicked, and sends them back |
| `scripts/color.sh` | reads the pixel clicked, with grim and ImageMagick |
| `scene/control_center/clipboard/clipboard.plm` | the clipboard history page, opened by the toolbar's clipboard tool |
| `scene/control_center/emoji/emoji.plm` | the emoji selector page, opened by the toolbar's emoji tool |
| `emoji.luau`, `scripts/gen_emoji.py` | the emoji selector's list (each emoji's name, keywords and category), generated by the script from Unicode's `emoji-test.txt` and CLDR's English annotations (how, in the script); don't edit it by hand |
| `scene/pill/search_button.plm`, `scene/launcher/field.plm` | the Launcher's button on the pill, and its search field on a second level of the pill |
| `scene/control_center/launcher/launcher.plm` | the Launcher's results, a Control Center page above its field: the list (or the Emoji tab's tiles) and the tabs |
| `launcher.luau` | the Launcher's logic, required by `saturn.luau`: searching apps, Windows, commands, the clipboard history and emoji, qalc for calculations, and `launcher.json` (how often each app was launched, recent emoji) |
| `scripts/clip.sh` | copies a cliphist entry back to the clipboard, and writes pictures' thumbnails |
| `scripts/pinboard.sh` | launches the standalone Pinboard app (`apps/pinboard/pinboard.plm`) detached from the Shell |
| `scene/control_center/` | the Control Center: `control_center.plm` (its pages and the slide between them), `sizes.plm` (every page's height, which the glass is drawn from), `components.plm` (a page's head, a list row), `main/` (`toggles.plm`: the Wi-Fi and Bluetooth rows; `sliders.plm`: volume and brightness), `wifi/wifi.plm` (networks and the password prompt), `bluetooth/bluetooth.plm` (devices and pairing questions), `sound/sound.plm` (audio output and input device pickers, plus per-direction volume and mute) |
| `shaders/rim_light.wgsl` | the open Control Center's edge light: a thin rim lit where it faces the light, after the chrome edge of [liquid-glass](https://github.com/sudarshanmg/liquid-glass) |
| `shaders/frost.wgsl` | the frosting behind the glass, a gaussian like pleamar's own, there for its wide `reach:` (see `lens hold` in `saturn.plm`) |
| `icons/` | [Lucide](https://lucide.dev) icons, ISC (`icons/LICENSE`) |
| `fonts/` | [Geist and Geist Mono](https://github.com/vercel/geist-font) v1.9.2, SIL OFL 1.1 (`fonts/OFL.txt`) |

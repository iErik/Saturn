# The Pleamar Shell

A liquid-glass pill at the bottom centre of every monitor, built on [Pleamar](https://github.com/k4ditano/pleamar). On the left are that monitor's Workspaces, in the middle the clock, and on the right the audio, brightness, Wi-Fi and Bluetooth buttons, plus the battery where there is one. Each button opens a card above the pill, and the wheel over audio or brightness changes it directly. See `docs/architecture.md` §3 for the design.

## Requirements

- **pleamar** 0.8.11 or later.
- **saturnctl** on PATH, with its daemon running, for the Workspaces: `make install` in `saturnctl/`, then `saturnctl daemon`. Without the daemon the pill still works and shows a placeholder where the Workspaces go.
- **ddcutil** for external monitors' brightness. Your user needs access to `/dev/i2c-*` (usually the `i2c` group). A monitor without DDC/CI says so in its card.
- NetworkManager or iwd, BlueZ and PipeWire/PulseAudio, through Pleamar's own services.

## Running

```sh
pleamar --scene shells/pleamar/saturn.plm
```

To start it with the desktop, add this line to `~/.config/pleamar/autostart` (with the absolute path to this folder):

```
pleamar --scene /path/to/Saturn/shells/pleamar/saturn.plm --no-hud
```

## Pinning

The pin at the pill's left end decides how it behaves. **Pinned** (the default), it keeps a strip at the bottom of the screen and windows stay clear of it. **Unpinned**, windows use the whole screen and the pill hides below the edge, leaving a short line where it was. Pushing the pointer against the bottom edge, where the pill sits, brings it back: hold it there for about half a second while the line fills up (passing by only half-fills it, and nothing happens); it hides again a moment after the pointer leaves, unless a card is open. The choice is saved with the Skin.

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
| `saturn.luau` | the logic: the saturnctl bridge, ddcutil, audio/network/Bluetooth commands, Settings |
| `common/skins.plm` | every Skin's values |
| `scene/declarations.plm` | the icons and the control button, shared by the parts |
| `scene/autohide.plm` | sliding the pill and its cards away while unpinned, and the edge that brings them back |
| `scene/pill.plm` | the pill, holding `pin.plm`, `workspaces.plm`, `clock.plm` and `controls.plm` |
| `scene/cards.plm` | the cards the buttons open |
| `icons/` | [Lucide](https://lucide.dev) icons, ISC (`icons/LICENSE`) |
| `fonts/` | [Geist and Geist Mono](https://github.com/vercel/geist-font) v1.9.2, SIL OFL 1.1 (`fonts/OFL.txt`) |

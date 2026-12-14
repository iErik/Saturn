# Saturn

A compositor-agnostic Wayland desktop shell built on [Pleamar](https://github.com/k4ditano/pleamar), paired with a shared control Daemon (`saturnctl`) for Niri and Hyprland, and [Pinboard](apps/pinboard/README.md), an infinite-canvas reference image and video board.

## Nix Flake

Saturn provides a Nix flake (`x86_64-linux`, `aarch64-linux`) that pins [`github:k4ditano/pleamar`](https://github.com/k4ditano/pleamar) as an input so `nix flake update` keeps Pleamar up to date automatically.

### Exposed Outputs

| Output | Description |
|---|---|
| `packages.<system>.default` | Alias for `saturn-shell` |
| `packages.<system>.saturn-shell` | Pleamar Shell + Settings + Snap wrappers (`saturn-shell`, `saturn-settings`, `saturn-snap`) and `saturn-shortcut`, which Saturn's Key Bindings run, with every program they need on their PATH, `ddcutil`, `tesseract` (English), `awww`, `matugen` and `pinboard` included |
| `packages.<system>.saturnctl` | `saturnctl` compositor Daemon & CLI (Odin release build) |
| `packages.<system>.pinboard` | Pinboard app (`pinboard`), `.desktop` entry, icon, and `.pin` MIME registration |
| `packages.<system>.pleamar` | Re-exported `pleamar` runtime from `github:k4ditano/pleamar` |
| `apps.<system>.*` | Runnable apps for `default`, `saturn-shell`, `saturnctl`, `pinboard`, `pleamar` |
| `overlays.default` | Adds `saturn-shell`, `saturnctl`, `pinboard`, and `pleamar` to `pkgs` |
| `homeManagerModules.default` | Home Manager module (alias: `homeManagerModules.saturn`) |
| `devShells.<system>.default` | Dev shell with `odin`, `make` and every program the Shell and Pinboard wrappers put on PATH; the checkout's `saturnctl/build` comes first on PATH |

### Home Manager Module

Add Saturn to your flake inputs and import `homeManagerModules.default`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    saturn.url = "github:iErik/Saturn";
  };

  # Inside your Home Manager configuration:
  imports = [ inputs.saturn.homeManagerModules.default ];

  programs.saturn = {
    enable = true;
    # Idle tools for Settings → Power, which writes their config (run the daemon yourself):
    # extraPackages = with pkgs; [ hypridle hyprlock wlopm ];
  };
}
```

#### Module Options (`programs.saturn.*`)

| Option | Type | Default | Description |
|---|---|---|---|
| `enable` | `bool` | `false` | Enable Saturn Shell (`saturn-shell`) |
| `package` | `package` | `saturn-shell` | Saturn Shell package to install |
| `pleamar.enable` | `bool` | `enable` | Install the `pleamar` runtime |
| `pleamar.package` | `package` | `pleamar` | Pleamar package to install |
| `pinboard.enable` | `bool` | `enable` | Install Pinboard |
| `pinboard.package` | `package` | `pinboard` | Pinboard package to install |
| `saturnctl.enable` | `bool` | `enable` | Install `saturnctl` and run `saturnctl.service` (`saturnctl daemon`) on `graphical-session.target` |
| `saturnctl.package` | `package` | `saturnctl` | `saturnctl` package to install |
| `clipboard.enable` | `bool` | `enable`, unless `services.cliphist.enable` | Record the clipboard history with `saturn-clipboard.service` (`wl-paste --watch cliphist store`) on `graphical-session.target` |
| `clipboard.package` | `package` | `pkgs.cliphist` | `cliphist` package the service stores copies with |
| `clipboard.wl-clipboard` | `package` | `pkgs.wl-clipboard` | `wl-clipboard` package whose `wl-paste` watches the clipboard |
| `wallpaper.enable` | `bool` | `enable`, unless another Home Manager wallpaper service is on | Run `awww-daemon` with `saturn-wallpaper.service` on `graphical-session.target`, and install `awww` |
| `wallpaper.package` | `package` | the Shell's bundled `awww` | `awww` package to run the daemon from |
| `wallpaper.extraArgs` | `listOf str` | `[ ]` | Arguments given to `awww-daemon` |
| `devCheckout` | `null or str` | `null` | Dev mode: run Saturn from this checkout (absolute path); see [Developing on NixOS](#developing-on-nixos) |
| `systemd.enable` | `bool` | `enable` | Auto-start `saturn-shell.service` on `graphical-session.target` |
| `extraPackages` | `listOf package` | `[ ]` | Extra optional packages installed alongside Saturn |

Some of what the Shell uses is system-level and can't be set up by a Home Manager module. On NixOS:

- **External monitors' brightness:** `ddcutil` needs `/dev/i2c-*`: set `hardware.i2c.enable = true;` and add your user to the `i2c` group.
- **Wi-Fi, Bluetooth and volume:** NetworkManager or iwd, BlueZ (`hardware.bluetooth.enable`) and PipeWire (`services.pipewire.enable`).
- **Power profiles:** `services.power-profiles-daemon.enable`, which also puts `powerprofilesctl` on PATH.
- **Idle and lock:** Settings → Power only writes a config for `hypridle` (`~/.config/hypr/saturn-idle.conf`) or `swayidle` (`~/.config/swayidle/saturn-idle`). Install the idle daemon, a locker and `wlopm` yourself and run the daemon with that config.

Update Pleamar and nixpkgs lock pins with:

```sh
nix flake update pleamar
```

### Developing on NixOS

The flake builds from a copy of the repository in the Nix store, so to see your edits without a commit and a Home Manager switch each time, run Saturn from your checkout. Pleamar reloads scenes on save, so the Shell, Settings, Snap and Pinboard update live; saturnctl is compiled, so it takes a rebuild and a restart.

**From a terminal (`nix develop` and `./run`).** The devShell has the same programs the packaged wrappers have, plus `odin` and `make`, and puts the checkout's `saturnctl/build` first on PATH:

```sh
systemctl --user stop saturn-shell saturnctl   # the Home Manager copies, if they are running
nix develop
./run daemon        # builds and runs saturnctl from the checkout; Ctrl-C, then again after a change
./run shell         # in another terminal; also ./run settings, ./run snap, ./run pinboard
```

`./run` warns when the Home Manager service for what it starts is running too. To try a Daemon without stopping yours, give both the same test socket: `SATURNCTL_SOCKET=$XDG_RUNTIME_DIR/saturnctl-test.sock`.

**From your session (`programs.saturn.devCheckout`).** Set it once and switch Home Manager:

```nix
programs.saturn.devCheckout = "/home/you/src/Saturn";   # a string, never copied into the store
```

The services, `saturn-shell`, `saturn-settings`, `saturn-snap`, `pinboard` and `saturnctl` on your PATH then run from the checkout:

- Scenes reload on save. A new or changed `surface` still needs `systemctl --user restart saturn-shell`.
- `make` in `saturnctl/` (inside `nix develop`) rebuilds the Daemon, and `saturnctl-dev.path` restarts `saturnctl.service` when the binary changes; the Shell resubscribes by itself. Until it is built there, the packaged saturnctl runs.
- To switch worktrees without a rebuild, point `devCheckout` at a symlink (e.g. `~/.local/share/saturn-dev`), then `ln -sfn <worktree> ~/.local/share/saturn-dev` and `systemctl --user restart saturnctl-dev.path saturnctl saturn-shell`.

Set it back to `null` to return to the packaged Shell.

## Non-Nix Systems

### Prerequisites

- **Build:** `odin` (recent, developed with `dev-2026-12`, the version the flake pins), `make`
- **Runtime (Core):** [`pleamar`](https://github.com/k4ditano/pleamar) (`>= 0.8.11`), `python3` (`>= 3.10`, standard library only), `wl-clipboard`, `cliphist`, `grim`, `imagemagick` (v7, `magick`), `libnotify`, `jq`, `ffmpeg` (including `ffprobe`, for Pinboard video playback), `util-linux` (`setsid`, `lsblk`)
- **Runtime (Desktop & Settings):** `glib` (`gsettings`), `fontconfig` (`fc-list`), `xdg-utils` (`xdg-mime`, `xdg-settings`, `xdg-open`), `pciutils` (`lspci`); `shared-mime-info` and `desktop-file-utils` for Pinboard's desktop MIME registration (`install-desktop.sh`)
- **System Services:** A supported Wayland compositor (**Niri** or **Hyprland**), **NetworkManager** or **iwd** (Wi-Fi), **BlueZ** (Bluetooth), **PipeWire** or **PulseAudio** (audio), a notification daemon (Snap), and **systemd** (Settings → Services, timezone, and suspend/hibernate)
- **Optional:** `awww` (wallpapers), `matugen` (dynamic wallpaper colors), `tesseract` (Snap OCR & auto-redaction), `ddcutil` (external monitor brightness; requires `/dev/i2c-*` access, usually the `i2c` group), `power-profiles-daemon` (`powerprofilesctl`, Settings → Power), `hypridle` or `swayidle` with `hyprlock` / `wlopm` (idle & DPMS config generation), `quickshell` (`qs`, only for `./run quickshell`)

> **Clipboard history:** `cliphist` requires a session watcher to record copies — e.g. `wl-paste --watch cliphist store` in your compositor startup config.

### Build & Install `saturnctl`

```sh
make -C saturnctl install
```

This builds an optimized release binary and installs it to `~/.local/bin/saturnctl` (override with `PREFIX=/usr/local`).

### Running the Daemon and Shell

Use the repository launcher `./run` (run `./run --help` for all targets):

```sh
# 1. Start the compositor Daemon
./run daemon

# 2. Start the Pleamar Shell (in another terminal or background)
./run shell
```

Other handy targets:

```sh
./run settings               # Open Saturn Settings
./run pinboard [board.pin]   # Open Pinboard
./run saturnctl workspaces   # Query the Daemon CLI
```

### Autostart on Login

Start `saturnctl daemon` and the Pleamar Shell from your Compositor config (or systemd user units):

- **Niri** (`~/.config/niri/config.kdl`):
  ```kdl
  spawn-at-startup "saturnctl" "daemon"
  spawn-at-startup "pleamar" "--scene" "/path/to/Saturn/shells/pleamar/saturn.plm" "--no-hud"
  ```
- **Hyprland** (`~/.config/hypr/hyprland.conf`):
  ```ini
  exec-once = saturnctl daemon
  exec-once = pleamar --scene /path/to/Saturn/shells/pleamar/saturn.plm --no-hud
  ```

For live Compositor appearance sync (corners, gaps, borders, blur), include the generated config (`saturn-appearance.kdl` in Niri or `saturn-appearance.conf` in Hyprland) as indicated in **Settings → Appearance**.

## Repository Layout

- [`saturnctl/`](saturnctl/) — Compositor-agnostic Daemon & CLI (Odin) with Niri and Hyprland Backends
- [`shells/pleamar/`](shells/pleamar/) — Pleamar Shell (Control Bar, Control Center, Toolbar, Settings, Snap)
- [`apps/pinboard/`](apps/pinboard/) — Infinite-canvas reference image & video board
- [`nix/`](nix/) — Nix package derivations and Home Manager module
- [`docs/`](docs/) — Architecture and `saturnctl` protocol documentation

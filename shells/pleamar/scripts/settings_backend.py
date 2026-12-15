#!/usr/bin/env python3
"""Saturn Settings backend helper for the Pleamar Shell.

Handles:
  load              Read ~/.config/saturn/settings.json merged with live desktop
                    defaults, plus installed font families, cursor themes, and
                    icon themes.
  apply-appearance  Persist settings JSON from stdin and apply live to:
                      - Pleamar Shell (`pleamar --say saturn ...`)
                      - GTK/Desktop (`gsettings org.gnome.desktop.interface`)
                      - Compositor (`saturnctl call compositor.set_appearance`)
  dynamic-colors    Query active wallpaper (`awww query --json` or arg) and
                    extract Material accent & glass tint via `matugen`.
  about             Gather System & Hardware info (via `saturnctl` + /proc,
                    lspci, lsblk, distro package / AUR / Nix counts).
  check-updates     Async-friendly package update counter.
"""

from __future__ import annotations

import configparser
import contextlib
import concurrent.futures
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from collections.abc import Iterator
from pathlib import Path
from typing import Any

from safe_files import atomic_write_text, locked

WALLPAPER_EXTS = {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".avif", ".jxl"}

DEFAULT_SETTINGS: dict[str, Any] = {
    "appearance": {
        "widget_style": "liquid",  # "liquid" | "solid"
        "color_scheme": "dark",    # "dark" | "light"
        "accent_color": "#9cc4ff",
        "tint_color": "#14171c",
        "tint_intensity": 24,
        "use_custom_accent": False,
        "use_custom_tint": False,
        "dynamic_color": False,
        "font_family": "Geist",
        "font_size": 11,
        "cursor_theme": "",
        "cursor_size": 24,
        "icon_theme": "",
        "corner_size": 22,
        "widget_corner_size": 22,
        "gaps": 10,
        "border_size": 2,
        "blur_enabled": True,
        "blur_intensity": 50,
        "blur_noise": 8,
        "blur_frost": 30,
        "refraction_intensity": 50,
        "blur_advanced": False,
        "blur_passes": 3,
        "blur_offset": 3.0,
        "blur_saturation": 120,
    },
    "wallpaper": {
        "folder": str(Path.home() / "Pictures" / "Wallpapers"),
        "per_output": {},
    },
    "default_apps": {
        "terminal": "",
    },
    "location": {
        "timezone": "",
        "clock_24h": False,
        "weather_city": "",
    },
    "power": {
        "profile": "balanced",
        "screen_off_min": 10,
        "lock_min": 5,
        "suspend_min": 30,
        "hibernate_min": 0,
        "lid_action": "suspend",
    },
    "control_bar": {
        "pinned": True,
        "intelligent_autohide": True,
        "edge": "bottom",      # "bottom" | "top"
        "align": "center",     # "left" | "center" | "right"
        "width_mode": "fit",   # "fit" | "percent" | "pixels" | "full"
        "width_pct": 60,
        "width_px": 720,
        "edge_gap": 14,        # 0..32 px between bar and screen edge
        "window_gap": 4,       # 0..32 px extra gap between bar and tiled windows
    },
}


def config_path() -> Path:
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    base = Path(xdg) if xdg else (Path.home() / ".config")
    return base / "saturn" / "settings.json"


def shell_settings_path() -> Path:
    xdg = os.environ.get("XDG_DATA_HOME", "").strip()
    base = Path(xdg) if xdg else (Path.home() / ".local" / "share")
    return base / "pleamar" / "saturn" / "settings.json"


def read_shell_settings() -> dict[str, Any]:
    """Pleamar shell's own settings.json (where the pill saves `pinned`, etc.)."""
    path = shell_settings_path()
    if path.is_file():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except Exception:
            pass
    return {}


def deep_merge(base: dict[str, Any], override: dict[str, Any]) -> dict[str, Any]:
    out = {}
    for k, v in base.items():
        if isinstance(v, dict):
            ov = override.get(k)
            out[k] = deep_merge(v, ov if isinstance(ov, dict) else {})
        else:
            out[k] = override.get(k, v)
    for k, v in override.items():
        if k not in out:
            out[k] = v
    return out


def run_cmd(cmd: list[str], timeout: float = 3.0) -> tuple[int, str, str]:
    try:
        r = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return r.returncode, r.stdout, r.stderr
    except Exception as exc:
        return 1, "", str(exc)


def gsettings_get(key: str) -> str:
    if not shutil.which("gsettings"):
        return ""
    rc, out, _ = run_cmd(["gsettings", "get", "org.gnome.desktop.interface", key], timeout=1.5)
    if rc != 0:
        return ""
    val = out.strip()
    if len(val) >= 2 and val[0] == "'" and val[-1] == "'":
        val = val[1:-1]
    return val


def gsettings_set(key: str, value: str) -> bool:
    if not shutil.which("gsettings"):
        return False
    rc, _, _ = run_cmd(["gsettings", "set", "org.gnome.desktop.interface", key, value], timeout=1.5)
    return rc == 0


def parse_hex_rgb(hex_color: str) -> tuple[float, float, float] | None:
    s = hex_color.strip().lstrip("#")
    if len(s) != 6:
        return None
    try:
        r = int(s[0:2], 16) / 255.0
        g = int(s[2:4], 16) / 255.0
        b = int(s[4:6], 16) / 255.0
        return (round(r, 4), round(g, 4), round(b, 4))
    except ValueError:
        return None


def normalize_hex(hex_color: str, fallback: str) -> str:
    s = hex_color.strip()
    if not s.startswith("#"):
        s = "#" + s
    if re.fullmatch(r"#[0-9a-fA-F]{6}", s):
        return s.lower()
    return fallback


def read_saved_settings() -> dict[str, Any]:
    """settings.json as saved, without defaults: {} if missing or unreadable."""
    path = config_path()
    if path.is_file():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except Exception:
            pass
    return {}


def desktop_keys_needed(merged: dict[str, Any], saved: dict[str, Any]) -> list[str]:
    """The gsettings keys whose live values fill in appearance values that are
    empty or not saved yet, so the first view matches the desktop."""
    app = merged["appearance"]
    saved_app = saved.get("appearance") if isinstance(saved.get("appearance"), dict) else {}
    keys = []
    if not app.get("cursor_theme"):
        keys.append("cursor-theme")
    if "cursor_size" not in saved_app:
        keys.append("cursor-size")
    if not app.get("icon_theme"):
        keys.append("icon-theme")
    if "font_family" not in saved_app:
        keys.append("font-name")
    if "color_scheme" not in saved_app:
        keys.append("color-scheme")
    return keys


def read_desktop(keys: list[str]) -> dict[str, str]:
    return {k: gsettings_get(k) for k in keys}


def fill_from_desktop(merged: dict[str, Any], saved: dict[str, Any], desktop: dict[str, str]) -> None:
    """Fill in the values desktop_keys_needed names from `desktop`, the live
    values read_desktop got (a key it lacks is left as it is)."""
    app = merged["appearance"]
    needed = desktop_keys_needed(merged, saved)
    cur = desktop.get("cursor-theme", "") if "cursor-theme" in needed else ""
    if cur:
        app["cursor_theme"] = cur
    csize = desktop.get("cursor-size", "") if "cursor-size" in needed else ""
    if csize.isdigit():
        app["cursor_size"] = max(16, min(64, int(csize)))
    ico = desktop.get("icon-theme", "") if "icon-theme" in needed else ""
    if ico:
        app["icon_theme"] = ico
    gfont = desktop.get("font-name", "") if "font-name" in needed else ""
    if gfont:
        parts = gfont.rsplit(" ", 1)
        if len(parts) == 2 and parts[1].replace(".", "", 1).isdigit():
            app["font_family"] = parts[0].strip()
            app["font_size"] = max(8, min(20, int(round(float(parts[1])))))
        else:
            app["font_family"] = gfont
    scheme = desktop.get("color-scheme", "") if "color-scheme" in needed else ""
    if "light" in scheme:
        app["color_scheme"] = "light"


VALID_BAR_EDGES = ("bottom", "top")
VALID_BAR_ALIGNS = ("left", "center", "right")
VALID_BAR_WIDTH_MODES = ("fit", "percent", "pixels", "full")


def sanitize_control_bar(cb: dict[str, Any]) -> None:
    cb["pinned"] = bool(cb.get("pinned", True))
    cb["intelligent_autohide"] = bool(cb.get("intelligent_autohide", True))
    edge = str(cb.get("edge", "bottom")).strip().lower()
    cb["edge"] = edge if edge in VALID_BAR_EDGES else "bottom"
    align = str(cb.get("align", "center")).strip().lower()
    cb["align"] = align if align in VALID_BAR_ALIGNS else "center"
    mode = str(cb.get("width_mode", "fit")).strip().lower()
    cb["width_mode"] = mode if mode in VALID_BAR_WIDTH_MODES else "fit"
    try:
        pct = int(round(float(cb.get("width_pct", 60))))
    except (TypeError, ValueError):
        pct = 60
    cb["width_pct"] = max(10, min(100, pct))
    try:
        px = int(round(float(cb.get("width_px", 720))))
    except (TypeError, ValueError):
        px = 720
    cb["width_px"] = max(360, min(2560, px))
    try:
        eg = int(round(float(cb.get("edge_gap", 14))))
    except (TypeError, ValueError):
        eg = 14
    cb["edge_gap"] = max(0, min(32, eg))
    try:
        wg = int(round(float(cb.get("window_gap", 4))))
    except (TypeError, ValueError):
        wg = 4
    cb["window_gap"] = max(0, min(32, wg))


def fill_from_shell_settings(merged: dict[str, Any], saved: dict[str, Any]) -> None:
    """Sync live Control Bar state saved by the Pleamar shell (such as pinning
    from the pill itself) into Settings' control_bar section, and seed
    `widget_corner_size` on first upgrade from older configs."""
    app = merged["appearance"]
    saved_app = saved.get("appearance") if isinstance(saved.get("appearance"), dict) else {}
    cb = merged["control_bar"]
    saved_cb = saved.get("control_bar") if isinstance(saved.get("control_bar"), dict) else {}
    shell = read_shell_settings()
    if "widget_corner_size" not in saved_app:
        if isinstance(shell.get("corner_override"), (int, float)) and shell["corner_override"] >= 0:
            app["widget_corner_size"] = max(0, min(28, int(round(shell["corner_override"]))))
        elif isinstance(saved_app.get("corner_size"), (int, float)):
            app["widget_corner_size"] = max(0, min(28, int(round(saved_app["corner_size"]))))
    if isinstance(shell.get("pinned"), bool):
        cb["pinned"] = shell["pinned"]
    if "intelligent_autohide" not in saved_cb and isinstance(shell.get("intelligent_autohide"), bool):
        cb["intelligent_autohide"] = shell["intelligent_autohide"]
    if "edge" not in saved_cb and shell.get("bar_edge") in VALID_BAR_EDGES:
        cb["edge"] = shell["bar_edge"]
    if "align" not in saved_cb and shell.get("bar_align") in VALID_BAR_ALIGNS:
        cb["align"] = shell["bar_align"]
    if "width_mode" not in saved_cb and shell.get("bar_width_mode") in VALID_BAR_WIDTH_MODES:
        cb["width_mode"] = shell["bar_width_mode"]
    if "width_pct" not in saved_cb and isinstance(shell.get("bar_width_pct"), (int, float)):
        cb["width_pct"] = shell["bar_width_pct"]
    if "width_px" not in saved_cb and isinstance(shell.get("bar_width_px"), (int, float)):
        cb["width_px"] = shell["bar_width_px"]
    if "edge_gap" not in saved_cb and isinstance(shell.get("bar_edge_gap"), (int, float)):
        cb["edge_gap"] = shell["bar_edge_gap"]
    if "window_gap" not in saved_cb and isinstance(shell.get("bar_window_gap"), (int, float)):
        cb["window_gap"] = shell["bar_window_gap"]
    sanitize_control_bar(cb)


def load_settings_dict() -> dict[str, Any]:
    saved = read_saved_settings()
    merged = deep_merge(DEFAULT_SETTINGS, saved)
    fill_from_desktop(merged, saved, read_desktop(desktop_keys_needed(merged, saved)))
    fill_from_shell_settings(merged, saved)
    return merged


def save_settings_dict(data: dict[str, Any]) -> None:
    atomic_write_text(config_path(), json.dumps(data, indent=2) + "\n")


@contextlib.contextmanager
def settings_update() -> Iterator[dict[str, Any]]:
    """Read settings.json, let the caller change it, and write it back, all
    under its lock, so a change made meanwhile by another helper (or by
    weather.py) is not lost.

    The lock is held only for the file: the desktop values it may need are read
    with gsettings before taking it (a writer that saved meanwhile has filled
    them in itself). Keep other slow work (gsettings, saturnctl) outside too."""
    before = read_saved_settings()
    desktop = read_desktop(desktop_keys_needed(deep_merge(DEFAULT_SETTINGS, before), before))
    with locked(config_path()):
        saved = read_saved_settings()
        settings = deep_merge(DEFAULT_SETTINGS, saved)
        fill_from_desktop(settings, saved, desktop)
        yield settings
        save_settings_dict(settings)


def request_order_path(channel: str) -> Path:
    runtime = os.environ.get("XDG_RUNTIME_DIR", "").strip()
    base = Path(runtime) if runtime and os.path.isdir(runtime) else Path(tempfile.gettempdir())
    return base / "saturn" / f"settings-{channel}.order"


@contextlib.contextmanager
def latest_request(channel: str, req: dict[str, Any]) -> Iterator[bool]:
    """Apply Settings' requests on `channel` in the order Settings sent them.

    Some pages send their whole state on every change (a slider, every 140 ms),
    each to a helper of its own, and the helpers take the locks in whatever
    order they get there: an older state could land after a newer one. Each
    request carries Settings' `session` (one per run) and a `seq` that grows
    with every request. Under the channel's lock, held while the request is
    saved and applied, this yields False for a request older than the last one
    applied, which the caller then drops; True otherwise. A request without
    them (an older Settings) is always applied."""
    path = request_order_path(channel)
    session = req.get("session")
    seq = req.get("seq")
    ordered = isinstance(session, str) and session != "" and isinstance(seq, (int, float))
    with locked(path):
        if ordered:
            try:
                last = json.loads(path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                last = {}
            if (isinstance(last, dict) and last.get("session") == session
                    and isinstance(last.get("seq"), (int, float)) and seq <= last["seq"]):
                yield False
                return
        yield True
        if ordered:
            atomic_write_text(path, json.dumps({"session": session, "seq": seq}) + "\n")


def list_fonts() -> list[str]:
    fonts: set[str] = {"Geist"}
    if shutil.which("fc-list"):
        rc, out, _ = run_cmd(["fc-list", ":", "family"], timeout=2.5)
        if rc == 0:
            for line in out.splitlines():
                for part in line.split(","):
                    name = part.strip()
                    if name and not name.startswith("."):
                        fonts.add(name)
    ordered = sorted(fonts, key=lambda s: (s.lower() != "geist", s.lower()))
    return ordered[:120]


def icon_search_dirs() -> list[Path]:
    dirs: list[Path] = []
    xdg_data = os.environ.get("XDG_DATA_HOME", "").strip()
    data_home = Path(xdg_data) if xdg_data else (Path.home() / ".local" / "share")
    for p in [
        data_home / "icons",
        Path.home() / ".icons",
        Path("/usr/local/share/icons"),
        Path("/usr/share/icons"),
    ]:
        if p.is_dir():
            dirs.append(p)
    return dirs


def list_cursor_and_icon_themes() -> tuple[list[str], list[str]]:
    cursors: set[str] = set()
    icons: set[str] = set()
    skip_icons = {"default", "hicolor", "locolor"}
    for root in icon_search_dirs():
        try:
            entries = list(root.iterdir())
        except OSError:
            continue
        for entry in entries:
            if not entry.is_dir():
                continue
            name = entry.name
            if (entry / "cursors").is_dir():
                cursors.add(name)
            idx = entry / "index.theme"
            if idx.is_file() and name.lower() not in skip_icons:
                try:
                    cp = configparser.ConfigParser(interpolation=None)
                    cp.read(idx, encoding="utf-8")
                    if cp.has_section("Icon Theme"):
                        has_dirs = bool(cp.get("Icon Theme", "Directories", fallback="").strip())
                        hidden = cp.get("Icon Theme", "Hidden", fallback="false").strip().lower() == "true"
                        if has_dirs and not hidden:
                            icons.add(name)
                except Exception:
                    pass
    return sorted(cursors, key=str.lower)[:40], sorted(icons, key=str.lower)[:40]


def cmd_load_settings() -> None:
    settings = load_settings_dict()
    print(json.dumps({
        "ok": True,
        "settings": settings,
    }))


def cmd_load_themes() -> None:
    settings = load_settings_dict()
    fonts = list_fonts()
    cursors, icons = list_cursor_and_icon_themes()

    cur_font = settings["appearance"].get("font_family", "Geist")
    if cur_font and cur_font not in fonts:
        fonts.insert(0, cur_font)
    cur_cursor = settings["appearance"].get("cursor_theme", "")
    if cur_cursor and cur_cursor not in cursors:
        cursors.insert(0, cur_cursor)
    cur_icon = settings["appearance"].get("icon_theme", "")
    if cur_icon and cur_icon not in icons:
        icons.insert(0, cur_icon)

    print(json.dumps({
        "ok": True,
        "fonts": fonts,
        "cursors": cursors,
        "icons": icons,
    }))


def cmd_load() -> None:
    settings = load_settings_dict()
    fonts = list_fonts()
    cursors, icons = list_cursor_and_icon_themes()

    cur_font = settings["appearance"].get("font_family", "Geist")
    if cur_font and cur_font not in fonts:
        fonts.insert(0, cur_font)
    cur_cursor = settings["appearance"].get("cursor_theme", "")
    if cur_cursor and cur_cursor not in cursors:
        cursors.insert(0, cur_cursor)
    cur_icon = settings["appearance"].get("icon_theme", "")
    if cur_icon and cur_icon not in icons:
        icons.insert(0, cur_icon)

    print(json.dumps({
        "ok": True,
        "settings": settings,
        "fonts": fonts,
        "cursors": cursors,
        "icons": icons,
    }))


def push_shell_appearance(app: dict[str, Any]) -> None:
    if not shutil.which("pleamar"):
        return
    skin = "classic" if app.get("widget_style") == "solid" else "liquid"
    light = "true" if app.get("color_scheme") == "light" else "false"
    use_accent = "true" if app.get("use_custom_accent") else "false"
    use_tint = "true" if app.get("use_custom_tint") else "false"
    tint_intensity = max(0, min(90, int(app.get("tint_intensity", 24))))
    widget_corner = max(0, min(28, int(app.get("widget_corner_size", app.get("corner_size", 22)))))
    blur_enabled = bool(app.get("blur_enabled", True))
    blur_advanced = bool(app.get("blur_advanced", False))
    blur_intensity = max(0, min(100, int(app.get("blur_intensity", 50))))
    blur_noise = max(0, min(100, int(app.get("blur_noise", 8))))
    blur_passes = max(1, min(6, int(app.get("blur_passes", 3))))
    blur_offset = max(0.5, min(10.0, float(app.get("blur_offset", 3.0))))
    blur_saturation = max(0, min(200, int(app.get("blur_saturation", 120))))
    blur_frost = max(0, min(100, int(app.get("blur_frost", 30))))
    refraction_intensity = max(0, min(100, int(app.get("refraction_intensity", 50))))

    if not blur_enabled:
        eff_blur_intensity = 0
        eff_blur_saturation = 100
    elif blur_advanced:
        eff_blur_intensity = max(1, min(100, round(((blur_passes * blur_offset) / 18.0) * 100.0)))
        eff_blur_saturation = blur_saturation
    else:
        eff_blur_intensity = blur_intensity
        eff_blur_saturation = 120

    cmds: list[str] = [
        f"fact skin {skin}",
        f"fact light_mode {light}",
        f"fact use_custom_accent {use_accent}",
        f"fact use_custom_tint {use_tint}",
        f"fact tint_intensity {tint_intensity}",
        f"fact corner_override {widget_corner}",
        f"fact blur_enabled {'true' if blur_enabled else 'false'}",
        f"fact blur_intensity {eff_blur_intensity}",
        f"fact blur_noise {blur_noise}",
        f"fact blur_saturation {eff_blur_saturation}",
        f"fact blur_frost {blur_frost}",
        f"fact refraction_intensity {refraction_intensity}",
    ]
    acc = parse_hex_rgb(str(app.get("accent_color", "#9cc4ff")))
    if acc:
        cmds.extend([
            f"fact accent_r {acc[0]}",
            f"fact accent_g {acc[1]}",
            f"fact accent_b {acc[2]}",
        ])
    tnt = parse_hex_rgb(str(app.get("tint_color", "#14171c")))
    if tnt:
        cmds.extend([
            f"fact tint_r {tnt[0]}",
            f"fact tint_g {tnt[1]}",
            f"fact tint_b {tnt[2]}",
        ])
    for expr in cmds:
        run_cmd(["pleamar", "--say", "saturn", expr], timeout=0.6)


def apply_gsettings(app: dict[str, Any]) -> None:
    scheme = "prefer-light" if app.get("color_scheme") == "light" else "prefer-dark"
    gsettings_set("color-scheme", scheme)

    font_family = str(app.get("font_family", "")).strip()
    font_size = int(app.get("font_size", 11))
    if font_family:
        gsettings_set("font-name", f"{font_family} {font_size}")

    cursor_theme = str(app.get("cursor_theme", "")).strip()
    if cursor_theme:
        gsettings_set("cursor-theme", cursor_theme)

    cursor_size = max(16, min(64, int(app.get("cursor_size", 24))))
    gsettings_set("cursor-size", str(cursor_size))

    icon_theme = str(app.get("icon_theme", "")).strip()
    if icon_theme:
        gsettings_set("icon-theme", icon_theme)


def apply_compositor_appearance(app: dict[str, Any]) -> dict[str, Any]:
    if not shutil.which("saturnctl"):
        return {"applied": False, "reason": "no_saturnctl"}
    payload: dict[str, Any] = {
        "gaps": max(0, min(128, int(app.get("gaps", 10)))),
        "corner_radius": max(0, min(64, int(app.get("corner_size", 22)))),
        "border_size": max(0, min(32, int(app.get("border_size", 2)))),
    }
    accent = normalize_hex(str(app.get("accent_color", "#9cc4ff")), "#9cc4ff")
    payload["border_color"] = accent
    cursor_theme = str(app.get("cursor_theme", "")).strip()
    if cursor_theme:
        payload["cursor_theme"] = cursor_theme
    cursor_size = int(app.get("cursor_size", 24))
    if 8 <= cursor_size <= 128:
        payload["cursor_size"] = cursor_size

    blur_enabled = bool(app.get("blur_enabled", True))
    blur_advanced = bool(app.get("blur_advanced", False))
    blur_intensity = max(0, min(100, int(app.get("blur_intensity", 50))))
    blur_noise_pct = max(0, min(100, int(app.get("blur_noise", 8))))
    blur_passes = max(1, min(6, int(app.get("blur_passes", 3))))
    blur_offset = max(0.5, min(10.0, float(app.get("blur_offset", 3.0))))
    blur_sat_pct = max(0, min(200, int(app.get("blur_saturation", 120))))

    if not blur_enabled or (not blur_advanced and blur_intensity <= 0):
        payload["blur_enabled"] = False
    elif not blur_advanced:
        eff_passes = max(1, min(6, 1 + round((blur_intensity / 100.0) * 4.0)))
        eff_offset = max(0.5, min(10.0, round((0.5 + (blur_intensity / 100.0) * 5.0) * 2.0) / 2.0))
        payload["blur_enabled"] = True
        payload["blur_passes"] = eff_passes
        payload["blur_offset"] = round(eff_offset, 2)
        payload["blur_noise"] = round((blur_noise_pct / 100.0) * 0.25, 4)
        payload["blur_saturation"] = 1.2
    else:
        payload["blur_enabled"] = True
        payload["blur_passes"] = blur_passes
        payload["blur_offset"] = round(blur_offset, 2)
        payload["blur_noise"] = round((blur_noise_pct / 100.0) * 0.25, 4)
        payload["blur_saturation"] = round(blur_sat_pct / 100.0, 2)

    rc, out, err = run_cmd(
        ["saturnctl", "call", "compositor.set_appearance", json.dumps(payload)],
        timeout=2.0,
    )
    if rc != 0:
        return {"applied": False, "error": err.strip()}
    try:
        res = json.loads(out)
        if isinstance(res, dict):
            return {"applied": True, **res}
    except Exception:
        pass
    return {"applied": True}


def apply_appearance_patch(app: dict[str, Any], patch: dict[str, Any]) -> None:
    for key in DEFAULT_SETTINGS["appearance"]:
        if key in patch:
            app[key] = patch[key]

    app["widget_style"] = "solid" if app.get("widget_style") == "solid" else "liquid"
    app["color_scheme"] = "light" if app.get("color_scheme") == "light" else "dark"
    app["accent_color"] = normalize_hex(str(app.get("accent_color", "#9cc4ff")), "#9cc4ff")
    app["tint_color"] = normalize_hex(str(app.get("tint_color", "#14171c")), "#14171c")
    app["tint_intensity"] = max(0, min(90, int(app.get("tint_intensity", 24))))
    app["font_size"] = max(8, min(20, int(app.get("font_size", 11))))
    app["cursor_size"] = max(16, min(64, int(app.get("cursor_size", 24))))
    app["corner_size"] = max(0, min(28, int(app.get("corner_size", 22))))
    app["widget_corner_size"] = max(0, min(28, int(app.get("widget_corner_size", app["corner_size"]))))
    app["gaps"] = max(0, min(48, int(app.get("gaps", 10))))
    app["border_size"] = max(0, min(8, int(app.get("border_size", 2))))
    app["blur_enabled"] = bool(app.get("blur_enabled", True))
    app["blur_intensity"] = max(0, min(100, int(app.get("blur_intensity", 50))))
    app["blur_noise"] = max(0, min(100, int(app.get("blur_noise", 8))))
    app["blur_frost"] = max(0, min(100, int(app.get("blur_frost", 30))))
    app["refraction_intensity"] = max(0, min(100, int(app.get("refraction_intensity", 50))))
    app["blur_advanced"] = bool(app.get("blur_advanced", False))
    app["blur_passes"] = max(1, min(6, int(app.get("blur_passes", 3))))
    app["blur_offset"] = round(max(0.5, min(10.0, float(app.get("blur_offset", 3.0)))), 1)
    app["blur_saturation"] = max(0, min(200, int(app.get("blur_saturation", 120))))


def cmd_apply_appearance() -> None:
    raw = sys.stdin.read().strip()
    try:
        patch = json.loads(raw) if raw else {}
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return
    if not isinstance(patch, dict):
        print(json.dumps({"ok": False, "error": "expected JSON object"}))
        return

    with latest_request("appearance", patch) as latest:
        if not latest:
            print(json.dumps({"ok": True, "stale": True}))
            return
        with settings_update() as current:
            app = current["appearance"]
            apply_appearance_patch(app, patch)
        push_shell_appearance(app)
        apply_gsettings(app)
        comp_res = apply_compositor_appearance(app)

    print(json.dumps({
        "ok": True,
        "appearance": app,
        "compositor": comp_res,
    }))


def push_shell_control_bar(cb: dict[str, Any]) -> None:
    if not shutil.which("pleamar"):
        return
    sanitize_control_bar(cb)
    cmds = [
        f"fact pinned {'true' if cb['pinned'] else 'false'}",
        f"fact intelligent_autohide {'true' if cb['intelligent_autohide'] else 'false'}",
        f"fact bar_edge {cb['edge']}",
        f"fact bar_align {cb['align']}",
        f"fact bar_width_mode {cb['width_mode']}",
        f"fact bar_width_pct {cb['width_pct']}",
        f"fact bar_width_px {cb['width_px']}",
        f"fact bar_edge_gap {cb['edge_gap']}",
        f"fact bar_window_gap {cb['window_gap']}",
    ]
    for expr in cmds:
        run_cmd(["pleamar", "--say", "saturn", expr], timeout=0.6)


def apply_control_bar_patch(cb: dict[str, Any], patch: dict[str, Any]) -> None:
    for key in DEFAULT_SETTINGS["control_bar"]:
        if key in patch:
            cb[key] = patch[key]
    sanitize_control_bar(cb)


def cmd_control_bar_load() -> None:
    settings = load_settings_dict()
    print(json.dumps({
        "ok": True,
        "control_bar": settings["control_bar"],
    }))


def cmd_apply_control_bar() -> None:
    raw = sys.stdin.read().strip()
    try:
        patch = json.loads(raw) if raw else {}
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return
    if not isinstance(patch, dict):
        print(json.dumps({"ok": False, "error": "expected JSON object"}))
        return

    with latest_request("control_bar", patch) as latest:
        if not latest:
            print(json.dumps({"ok": True, "stale": True}))
            return
        with settings_update() as current:
            cb = current["control_bar"]
            apply_control_bar_patch(cb, patch)
        push_shell_control_bar(cb)

    print(json.dumps({
        "ok": True,
        "control_bar": cb,
    }))


def detect_active_wallpapers_map() -> tuple[list[str], dict[str, str]]:
    """Return (output_names, {output_name: wallpaper_path}) from awww + saturnctl."""
    outputs: list[str] = []
    active: dict[str, str] = {}

    if shutil.which("saturnctl"):
        rc, out, _ = run_cmd(["saturnctl", "outputs"], timeout=1.5)
        if rc == 0 and out.strip():
            try:
                arr = json.loads(out)
                if isinstance(arr, list):
                    for o in arr:
                        if isinstance(o, dict) and isinstance(o.get("name"), str) and o["name"]:
                            if o["name"] not in outputs:
                                outputs.append(o["name"])
            except Exception:
                pass

    if shutil.which("awww"):
        rc, out, _ = run_cmd(["awww", "query", "--json"], timeout=2.0)
        if rc == 0 and out.strip():
            try:
                data = json.loads(out)
                entries: list[Any] = []
                if isinstance(data, dict):
                    for v in data.values():
                        if isinstance(v, list):
                            entries.extend(v)
                elif isinstance(data, list):
                    entries = data
                for item in entries:
                    if not isinstance(item, dict):
                        continue
                    oname = str(item.get("name") or "")
                    if oname and oname not in outputs:
                        outputs.append(oname)
                    disp = item.get("displaying")
                    img = ""
                    if isinstance(disp, dict) and isinstance(disp.get("Image"), str):
                        img = disp["Image"]
                    elif isinstance(item.get("image"), str):
                        img = item["image"]
                    elif isinstance(item.get("path"), str):
                        img = item["path"]
                    if oname and img and Path(img).is_file():
                        active[oname] = img
            except Exception:
                pass
        if not active:
            rc2, out2, _ = run_cmd(["awww", "query"], timeout=2.0)
            if rc2 == 0:
                for line in out2.splitlines():
                    # Format: ": DP-1: 2560x1440, ... currently displaying: image: /path"
                    m_out = re.match(r"^(?:[^:]*:\s*)?([^:]+):.*image:\s*(.+)$", line)
                    if m_out:
                        oname = m_out.group(1).strip()
                        img = m_out.group(2).strip()
                        if oname and oname not in outputs:
                            outputs.append(oname)
                        if oname and img and Path(img).is_file():
                            active[oname] = img

    settings = load_settings_dict()
    per_out = settings.get("wallpaper", {}).get("per_output", {})
    if isinstance(per_out, dict):
        for oname, p in per_out.items():
            if oname not in active and isinstance(p, str) and Path(p).is_file():
                active[oname] = p

    return outputs, active


def detect_active_wallpaper() -> str:
    _, active = detect_active_wallpapers_map()
    for p in active.values():
        if p and Path(p).is_file():
            return p
    return ""


def wp_thumb_cache_dir() -> Path:
    runtime = os.environ.get("XDG_RUNTIME_DIR", "").strip()
    base = Path(runtime) if runtime and os.path.isdir(runtime) else Path(tempfile.gettempdir())
    out = base / "saturn-wp-thumbs"
    out.mkdir(parents=True, exist_ok=True)
    return out


def ensure_wp_thumb(src: Path, cache: Path) -> str:
    try:
        st = src.stat()
        key = hashlib.sha1(f"{src.resolve()}|{st.st_size}|{st.st_mtime_ns}".encode("utf-8")).hexdigest()[:16]
    except OSError:
        return str(src)
    dst = cache / f"{key}.jpg"
    if dst.is_file() and dst.stat().st_size > 0:
        return str(dst)

    tmp = cache / f".{key}.tmp.jpg"
    if shutil.which("magick"):
        rc, _, _ = run_cmd(
            ["magick", f"{src}[0]", "-auto-orient", "-thumbnail", "320x180^", "-gravity", "center", "-extent", "320x180", "-quality", "82", str(tmp)],
            timeout=3.0,
        )
        if rc == 0 and tmp.is_file() and tmp.stat().st_size > 0:
            os.replace(tmp, dst)
            return str(dst)
        tmp.unlink(missing_ok=True)
    if shutil.which("ffmpeg"):
        rc, _, _ = run_cmd(
            ["ffmpeg", "-y", "-hide_banner", "-loglevel", "error", "-i", str(src), "-frames:v", "1", "-vf", "scale=320:180:force_original_aspect_ratio=increase,crop=320:180", "-q:v", "5", str(tmp)],
            timeout=3.0,
        )
        if rc == 0 and tmp.is_file() and tmp.stat().st_size > 0:
            os.replace(tmp, dst)
            return str(dst)
        tmp.unlink(missing_ok=True)
    return str(src)


def awww_is_running() -> bool:
    if not shutil.which("awww"):
        return False
    rc, _, _ = run_cmd(["awww", "query"], timeout=1.2)
    return rc == 0


def ensure_awww_daemon() -> tuple[bool, str]:
    if not shutil.which("awww"):
        return False, "awww is not installed"
    if awww_is_running():
        return True, ""
    daemon = shutil.which("awww-daemon")
    if not daemon:
        return False, "awww-daemon is not installed or running"
    try:
        subprocess.Popen(
            [daemon],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except Exception as exc:
        return False, f"Failed to start awww-daemon: {exc}"
    for _ in range(15):
        time.sleep(0.1)
        if awww_is_running():
            return True, ""
    return False, "awww-daemon started but did not respond in time"


def _first_image_in_dir(d: Path) -> tuple[Path | None, int]:
    """Return (first image path found up to 2 levels deep, direct child count)."""
    first_img: Path | None = None
    count = 0
    try:
        entries = sorted(d.iterdir(), key=lambda p: p.name.lower())
    except OSError:
        return None, 0
    sub_dirs: list[Path] = []
    for entry in entries:
        if entry.name.startswith("."):
            continue
        if entry.is_file() and entry.suffix.lower() in WALLPAPER_EXTS:
            count += 1
            if first_img is None:
                first_img = entry
        elif entry.is_dir():
            count += 1
            sub_dirs.append(entry)
    if first_img is None:
        for sd in sub_dirs[:8]:
            try:
                for sub in sorted(sd.iterdir(), key=lambda p: p.name.lower()):
                    if sub.is_file() and sub.suffix.lower() in WALLPAPER_EXTS and not sub.name.startswith("."):
                        first_img = sub
                        break
            except OSError:
                pass
            if first_img is not None:
                break
    return first_img, count


def cmd_wallpapers_list(explicit_root: str = "", explicit_browse: str = "") -> None:
    settings = load_settings_dict()
    root_str = explicit_root.strip() or str(settings.get("wallpaper", {}).get("folder") or "")
    if not root_str:
        root_str = str(Path.home() / "Pictures" / "Wallpapers")
    root = Path(root_str).expanduser()

    if explicit_root.strip():
        with settings_update() as saved:
            saved["wallpaper"]["folder"] = str(root)

    browse = Path(explicit_browse).expanduser() if explicit_browse.strip() else root
    try:
        root_res = root.resolve()
        browse_res = browse.resolve()
        browse_res.relative_to(root_res)
    except Exception:
        browse = root
        root_res = root
        browse_res = root

    outputs, active = detect_active_wallpapers_map()
    cache = wp_thumb_cache_dir()

    dir_entries: list[tuple[Path, Path | None, int]] = []
    img_entries: list[Path] = []

    if browse.is_dir():
        try:
            for entry in sorted(browse.iterdir(), key=lambda p: p.name.lower()):
                if entry.name.startswith("."):
                    continue
                if entry.is_dir():
                    cover, cnt = _first_image_in_dir(entry)
                    dir_entries.append((entry, cover, cnt))
                elif entry.is_file() and entry.suffix.lower() in WALLPAPER_EXTS:
                    img_entries.append(entry)
        except OSError:
            pass

    # Cap total gallery entries to 60 (matching Pleamar model limit), prioritizing folders first.
    dir_slice = dir_entries[:24]
    img_slice = img_entries[: max(0, 60 - len(dir_slice))]

    # Generate thumbnails in parallel so large uncached folders finish quickly.
    thumb_jobs: list[Path] = []
    for _, cover, _ in dir_slice:
        if cover is not None:
            thumb_jobs.append(cover)
    thumb_jobs.extend(img_slice)
    for apath in active.values():
        if apath and Path(apath).is_file():
            thumb_jobs.append(Path(apath))

    thumb_map: dict[str, str] = {}
    unique_jobs = list({str(p): p for p in thumb_jobs}.values())
    if unique_jobs:
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            futs = {pool.submit(ensure_wp_thumb, p, cache): str(p) for p in unique_jobs}
            for fut in concurrent.futures.as_completed(futs):
                src_key = futs[fut]
                try:
                    thumb_map[src_key] = fut.result()
                except Exception:
                    thumb_map[src_key] = src_key

    items: list[dict[str, Any]] = []
    for dpath, cover, cnt in dir_slice:
        items.append({
            "kind": "dir",
            "path": str(dpath),
            "name": dpath.name,
            "meta": f"{cnt} item{'s' if cnt != 1 else ''}",
            "thumb": thumb_map.get(str(cover), "") if cover is not None else "",
        })
    for ipath in img_slice:
        items.append({
            "kind": "image",
            "path": str(ipath),
            "name": ipath.name,
            "meta": "",
            "thumb": thumb_map.get(str(ipath), str(ipath)),
        })

    active_thumbs: dict[str, str] = {}
    for oname, apath in active.items():
        if apath and Path(apath).is_file():
            active_thumbs[oname] = thumb_map.get(apath, apath)

    can_up = browse_res != root_res
    parent_dir = str(browse.parent) if can_up else str(root)
    try:
        rel_parts = browse_res.relative_to(root_res).parts
        crumb = " / ".join((root.name, *rel_parts)) if rel_parts else root.name
    except Exception:
        crumb = browse.name or str(browse)

    print(json.dumps({
        "ok": True,
        "folder": str(root),
        "browse_dir": str(browse),
        "parent_dir": parent_dir,
        "can_up": can_up,
        "crumb": crumb,
        "folder_exists": browse.is_dir(),
        "outputs": outputs,
        "active": active,
        "active_thumbs": active_thumbs,
        "items": items,
        "dir_count": len(dir_entries),
        "img_count": len(img_entries),
        "awww_available": bool(shutil.which("awww")),
        "awww_running": awww_is_running(),
    }))


def cmd_wallpaper_set(target_output: str, wp_path_raw: str) -> None:
    wp = Path(wp_path_raw).expanduser()
    if not wp.is_file():
        print(json.dumps({"ok": False, "error": "not_found", "detail": f"File not found: {wp}"}))
        return

    ok_daemon, daemon_err = ensure_awww_daemon()
    if not ok_daemon:
        print(json.dumps({"ok": False, "error": "no_awww", "detail": daemon_err}))
        return

    cmd = [
        "awww",
        "img",
        str(wp),
        "--transition-type",
        "grow",
        "--transition-fps",
        "60",
        "--transition-duration",
        "0.6",
    ]
    if target_output and target_output != "ALL":
        cmd.extend(["-o", target_output])

    rc, _, err = run_cmd(cmd, timeout=5.0)
    if rc != 0:
        print(json.dumps({"ok": False, "error": "awww_failed", "detail": err.strip() or "awww img failed"}))
        return

    outputs, active = detect_active_wallpapers_map()
    with settings_update() as settings:
        per_out = settings.setdefault("wallpaper", {}).setdefault("per_output", {})
        if target_output and target_output != "ALL":
            per_out[target_output] = str(wp)
            active[target_output] = str(wp)
        else:
            for o in outputs:
                per_out[o] = str(wp)
                active[o] = str(wp)
            if not outputs:
                per_out["default"] = str(wp)

    thumb = ensure_wp_thumb(wp, wp_thumb_cache_dir())
    print(json.dumps({
        "ok": True,
        "output": target_output or "ALL",
        "path": str(wp),
        "name": wp.name,
        "thumb": thumb,
        "active": active,
    }))


def cmd_outputs_list() -> None:
    if not shutil.which("saturnctl"):
        print(json.dumps({"ok": False, "error": "no_saturnctl", "detail": "saturnctl not found in PATH"}))
        return
    rc, out, err = run_cmd(["saturnctl", "outputs"], timeout=2.0)
    if rc != 0 or not out.strip():
        print(json.dumps({"ok": False, "error": "saturnctl_failed", "detail": err.strip() or "Cannot query outputs from saturnctl"}))
        return
    try:
        arr = json.loads(out)
        if not isinstance(arr, list):
            raise ValueError("expected array")
    except Exception as exc:
        print(json.dumps({"ok": False, "error": "parse_error", "detail": str(exc)}))
        return
    print(json.dumps({"ok": True, "outputs": arr}))


def cmd_outputs_apply() -> None:
    raw = sys.stdin.read().strip()
    if not raw:
        print(json.dumps({"ok": False, "error": "empty_payload"}))
        return
    if not shutil.which("saturnctl"):
        print(json.dumps({"ok": False, "error": "no_saturnctl", "detail": "saturnctl not found in PATH"}))
        return
    rc, out, err = run_cmd(["saturnctl", "call", "outputs.configure", raw], timeout=4.0)
    if rc != 0:
        print(json.dumps({"ok": False, "error": "apply_failed", "detail": err.strip() or "outputs.configure failed"}))
        return
    res_obj: dict[str, Any] = {}
    try:
        parsed = json.loads(out)
        if isinstance(parsed, dict):
            res_obj = parsed
    except Exception:
        pass
    print(json.dumps({"ok": True, "result": res_obj}))


def _pick_matugen_color(colors: dict[str, Any], name: str, mode: str) -> str:
    entry = colors.get(name)
    if isinstance(entry, str):
        return entry
    if isinstance(entry, dict):
        # matugen 4.x structure: { "dark": { "color": "#..." }, "light": { "color": "#..." } }
        # or { "dark": "#...", "light": "#..." }
        sub = entry.get(mode) or entry.get("default") or next(iter(entry.values()), None)
        if isinstance(sub, str):
            return sub
        if isinstance(sub, dict):
            for k in ("color", "hex", "default"):
                if isinstance(sub.get(k), str):
                    return sub[k]
    return ""


def cmd_dynamic_colors(mode: str = "dark", explicit_path: str = "") -> None:
    mode = "light" if mode == "light" else "dark"
    wp = explicit_path.strip() or detect_active_wallpaper()
    if not wp or not Path(wp).is_file():
        print(json.dumps({"ok": False, "error": "no_wallpaper", "detail": "No active wallpaper found via awww"}))
        return

    if not shutil.which("matugen"):
        print(json.dumps({"ok": False, "error": "no_matugen", "detail": "matugen is not installed"}))
        return

    matugen_cfg = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "matugen" / "config.toml"
    cmd = [
        "matugen",
        "image",
        wp,
        "-m",
        mode,
        "--source-color-index",
        "0",
        "-j",
        "hex",
        "--continue-on-error",
    ]
    if not matugen_cfg.is_file():
        cmd.append("--dry-run")

    rc, out, err = run_cmd(cmd, timeout=6.0)
    if rc != 0 or not out.strip():
        print(json.dumps({"ok": False, "error": "matugen_failed", "detail": err.strip()}))
        return

    try:
        parsed = json.loads(out)
    except Exception as exc:
        print(json.dumps({"ok": False, "error": "parse_error", "detail": str(exc)}))
        return

    colors = parsed.get("colors") if isinstance(parsed, dict) else None
    if not isinstance(colors, dict):
        print(json.dumps({"ok": False, "error": "empty_palette"}))
        return

    # Support both matugen 4.x (`colors.<token>.<mode>.color`) and legacy (`colors.<mode>.<token>`)
    if mode in colors and isinstance(colors[mode], dict) and "primary" in colors[mode]:
        cset = colors[mode]
        accent = str(cset.get("primary") or "")
        tint = str(cset.get("surface_container_low") or cset.get("surface") or "")
    else:
        accent = _pick_matugen_color(colors, "primary", mode)
        tint = (
            _pick_matugen_color(colors, "surface_container_low", mode)
            or _pick_matugen_color(colors, "surface", mode)
        )

    accent = normalize_hex(accent, "#9cc4ff")
    tint = normalize_hex(tint, "#edf1f8" if mode == "light" else "#14171c")

    print(json.dumps({
        "ok": True,
        "wallpaper": wp,
        "accent": accent,
        "tint": tint,
    }))


def saturnctl_json(subcmd: str) -> dict[str, Any] | None:
    if not shutil.which("saturnctl"):
        return None
    rc, out, _ = run_cmd(["saturnctl", subcmd], timeout=1.5)
    if rc != 0 or not out.strip():
        return None
    try:
        data = json.loads(out)
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def read_os_release() -> dict[str, str]:
    out: dict[str, str] = {}
    for p in (Path("/etc/os-release"), Path("/usr/lib/os-release")):
        if p.is_file():
            try:
                for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
                    if "=" not in line or line.startswith("#"):
                        continue
                    k, v = line.split("=", 1)
                    out[k.strip()] = v.strip().strip('"').strip("'")
                break
            except OSError:
                pass
    return out


def format_uptime(seconds: int) -> str:
    if seconds < 60:
        return f"{seconds}s"
    mins = seconds // 60
    hours = mins // 60
    days = hours // 24
    hours %= 24
    mins %= 60
    parts = []
    if days:
        parts.append(f"{days}d")
    if hours:
        parts.append(f"{hours}h")
    parts.append(f"{mins}m")
    return " ".join(parts)


def read_cpu_info() -> str:
    model = ""
    cores = 0
    try:
        for line in Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("processor"):
                cores += 1
            elif not model and (line.startswith("model name") or line.startswith("Hardware")):
                _, v = line.split(":", 1)
                model = re.sub(r"\s+", " ", v.strip())
    except OSError:
        pass
    if model:
        # Strip noisy CPU marketing boilerplate for readability.
        model = re.sub(r"\(R\)|\(TM\)|CPU\s*@.*$|with Radeon.*$", "", model).strip()
        model = re.sub(r"\s+", " ", model)
        return f"{model} ({cores} threads)" if cores else model
    return f"{cores} cores" if cores else "Unknown CPU"


def read_gpu_info() -> str:
    if not shutil.which("lspci"):
        return "Unknown GPU"
    rc, out, _ = run_cmd(["lspci", "-mm"], timeout=2.0)
    if rc != 0:
        return "Unknown GPU"
    gpus: list[str] = []
    for line in out.splitlines():
        if not any(tag in line for tag in ("VGA compatible controller", "3D controller", "Display controller")):
            continue
        quoted = re.findall(r'"([^"]*)"', line)
        # Format: "Class" "Vendor" "Device" ...
        if len(quoted) >= 3:
            vendor = quoted[1].replace("Corporation", "").replace("Inc.", "").replace("Advanced Micro Devices, [AMD/ATI]", "AMD").strip()
            device = quoted[2].strip()
            # Prefer bracketed marketing name if present, e.g. "Navi 31 [Radeon RX 7900 XTX]"
            m = re.search(r"\[([^\]]+)\]", device)
            clean_dev = m.group(1) if m else device
            if "AMD" in vendor and not clean_dev.startswith("AMD"):
                label = f"AMD {clean_dev}"
            elif "NVIDIA" in vendor.upper() and not clean_dev.upper().startswith("NVIDIA"):
                label = f"NVIDIA {clean_dev}"
            elif "Intel" in vendor and not clean_dev.startswith("Intel"):
                label = f"Intel {clean_dev}"
            else:
                label = f"{vendor} {clean_dev}".strip()
            if label and label not in gpus:
                gpus.append(label)
    return " · ".join(gpus) if gpus else "Unknown GPU"


def read_storage_info() -> tuple[str, float]:
    total_disk_bytes = 0
    if shutil.which("lsblk"):
        rc, out, _ = run_cmd(["lsblk", "-bdno", "SIZE,TYPE"], timeout=2.0)
        if rc == 0:
            for line in out.splitlines():
                parts = line.split()
                if len(parts) == 2 and parts[1] == "disk" and parts[0].isdigit():
                    total_disk_bytes += int(parts[0])
    try:
        st = os.statvfs("/")
        fs_total = st.f_blocks * st.f_frsize
        fs_avail = st.f_bavail * st.f_frsize
        fs_used = max(0, fs_total - fs_avail)
        pct = (fs_used / fs_total) if fs_total > 0 else 0.0
    except OSError:
        fs_total = 0
        fs_used = 0
        pct = 0.0

    def fmt_bytes(b: int) -> str:
        tb = b / (1024 ** 4)
        if tb >= 1.0:
            return f"{tb:.2f} TiB"
        gb = b / (1024 ** 3)
        return f"{gb:.1f} GiB"

    if total_disk_bytes > 0 and fs_total > 0:
        return f"{fmt_bytes(fs_used)} / {fmt_bytes(fs_total)} root ({fmt_bytes(total_disk_bytes)} total)", round(pct, 4)
    if fs_total > 0:
        return f"{fmt_bytes(fs_used)} / {fmt_bytes(fs_total)}", round(pct, 4)
    if total_disk_bytes > 0:
        return fmt_bytes(total_disk_bytes), 0.0
    return "Unknown", 0.0


def count_packages(os_id: str, os_like: str) -> dict[str, Any]:
    id_set = {os_id.lower()} | {x.strip().lower() for x in os_like.split() if x.strip()}
    is_arch = bool(id_set & {"arch", "archlinux", "cachyos", "endeavouros", "manjaro", "garuda"})
    is_nixos = ("nixos" in id_set) or Path("/run/current-system/sw").exists()

    total_pkgs = -1
    pkg_manager = ""
    aur_pkgs = -1
    nix_derivations = -1

    if shutil.which("pacman"):
        rc, out, _ = run_cmd(["pacman", "-Qq"], timeout=2.0)
        if rc == 0:
            total_pkgs = len(out.splitlines())
            pkg_manager = "pacman"
        if is_arch:
            rc2, out2, _ = run_cmd(["pacman", "-Qqm"], timeout=2.0)
            if rc2 == 0:
                aur_pkgs = len(out2.splitlines())
    elif shutil.which("dpkg-query"):
        rc, out, _ = run_cmd(["dpkg-query", "-f", ".\n", "-W"], timeout=2.0)
        if rc == 0:
            total_pkgs = len(out.splitlines())
            pkg_manager = "dpkg"
    elif shutil.which("rpm"):
        rc, out, _ = run_cmd(["rpm", "-qa"], timeout=2.5)
        if rc == 0:
            total_pkgs = len(out.splitlines())
            pkg_manager = "rpm"

    if is_nixos and shutil.which("nix-store"):
        rc, out, _ = run_cmd(["nix-store", "-qR", "/run/current-system"], timeout=3.0)
        if rc == 0:
            nix_derivations = len(out.splitlines())
            if total_pkgs < 0:
                total_pkgs = nix_derivations
                pkg_manager = "nix"
    elif is_nixos and shutil.which("nix-env"):
        rc, out, _ = run_cmd(["nix-env", "-q"], timeout=2.0)
        if rc == 0:
            nix_derivations = len(out.splitlines())

    return {
        "is_arch": is_arch,
        "is_nixos": is_nixos,
        "total": total_pkgs,
        "manager": pkg_manager,
        "aur": aur_pkgs,
        "nix_derivations": nix_derivations,
    }


def cmd_about() -> None:
    host = saturnctl_json("host") or {}
    session = saturnctl_json("session") or {}
    dinfo = saturnctl_json("info") or {}
    stats = saturnctl_json("system") or {}
    osrel = read_os_release()

    os_id = str(host.get("os_id") or osrel.get("ID") or "linux")
    os_like = str(osrel.get("ID_LIKE") or "")
    os_pretty = str(host.get("os_pretty_name") or osrel.get("PRETTY_NAME") or "Linux")
    os_version = str(host.get("os_version") or osrel.get("VERSION_ID") or "")
    distro_display = f"{os_pretty} ({os_version})" if os_version and os_version not in os_pretty else os_pretty

    uname = os.uname()
    hostname = str(host.get("hostname") or uname.nodename)
    kernel = str(host.get("kernel") or uname.release)
    arch = str(host.get("arch") or uname.machine)

    comp_name = str(session.get("compositor") or os.environ.get("XDG_CURRENT_DESKTOP") or "unknown")
    comp_ver = str(session.get("compositor_version") or "")
    compositor_display = f"{comp_name} {comp_ver}".strip() if comp_ver else comp_name

    pleamar_ver = ""
    if shutil.which("pleamar"):
        rc, out, _ = run_cmd(["pleamar", "--version"], timeout=1.5)
        if rc == 0:
            pleamar_ver = out.strip().splitlines()[0]
    daemon_ver = str(dinfo.get("version") or "")
    shell_parts = ["Pleamar Shell"]
    if pleamar_ver:
        shell_parts.append(pleamar_ver.split("·")[0].strip())
    if daemon_ver:
        shell_parts.append(f"saturnctl {daemon_ver}")
    shell_display = " · ".join(shell_parts)

    uptime_sec = int(stats.get("uptime_seconds") or 0)
    if uptime_sec <= 0:
        try:
            uptime_sec = int(float(Path("/proc/uptime").read_text(encoding="utf-8").split()[0]))
        except Exception:
            uptime_sec = 0

    mem = stats.get("memory") if isinstance(stats.get("memory"), dict) else {}
    mem_total = int(mem.get("total") or 0)
    mem_used = int(mem.get("used") or 0)
    if mem_total <= 0:
        try:
            kv: dict[str, int] = {}
            for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
                if ":" in line:
                    k, v = line.split(":", 1)
                    parts = v.split()
                    if parts and parts[0].isdigit():
                        kv[k.strip()] = int(parts[0]) * 1024
            mem_total = kv.get("MemTotal", 0)
            mem_avail = kv.get("MemAvailable", kv.get("MemFree", 0))
            mem_used = max(0, mem_total - mem_avail)
        except Exception:
            pass
    ram_pct = round((mem_used / mem_total), 4) if mem_total > 0 else 0.0
    ram_display = (
        f"{mem_used / (1024 ** 3):.1f} / {mem_total / (1024 ** 3):.1f} GiB"
        if mem_total > 0
        else "Unknown"
    )

    storage_display, storage_pct = read_storage_info()
    pkgs = count_packages(os_id, os_like)

    print(json.dumps({
        "ok": True,
        "hostname": hostname,
        "distro": distro_display,
        "os_id": os_id,
        "kernel": kernel,
        "arch": arch,
        "compositor": compositor_display,
        "shell": shell_display,
        "uptime": format_uptime(uptime_sec),
        "packages": pkgs,
        "cpu": read_cpu_info(),
        "gpu": read_gpu_info(),
        "ram": ram_display,
        "ram_pct": ram_pct,
        "storage": storage_display,
        "storage_pct": storage_pct,
    }))


def cmd_check_updates() -> None:
    if shutil.which("checkupdates"):
        rc, out, _ = run_cmd(["checkupdates"], timeout=15.0)
        # checkupdates exits 2 when there are 0 updates, 0 when updates exist
        if rc in (0, 2):
            lines = [l for l in out.splitlines() if l.strip()]
            n = len(lines)
            label = "Up to date" if n == 0 else f"{n} update{'s' if n != 1 else ''} available"
            print(json.dumps({"ok": True, "count": n, "label": label}))
            return
    if shutil.which("pacman"):
        rc, out, _ = run_cmd(["pacman", "-Qu"], timeout=5.0)
        if rc in (0, 1):
            lines = [l for l in out.splitlines() if l.strip()]
            n = len(lines)
            label = "Up to date" if n == 0 else f"{n} update{'s' if n != 1 else ''} available"
            print(json.dumps({"ok": True, "count": n, "label": label}))
            return
    if shutil.which("dnf"):
        rc, out, _ = run_cmd(["dnf", "check-update", "-q"], timeout=15.0)
        if rc in (0, 100):
            lines = [l for l in out.splitlines() if l.strip() and not l.startswith("Last metadata")]
            n = len(lines)
            label = "Up to date" if n == 0 else f"{n} update{'s' if n != 1 else ''} available"
            print(json.dumps({"ok": True, "count": n, "label": label}))
            return
    print(json.dumps({"ok": False, "count": -1, "label": "Unavailable"}))


# ---------------------------------------------------------------------------
# Phase 3: Default Applications (`xdg-mime` / `xdg-settings`)
# ---------------------------------------------------------------------------

APP_CATEGORIES: dict[str, dict[str, Any]] = {
    "browser": {
        "label": "Web Browser",
        "mimes": ["x-scheme-handler/http", "x-scheme-handler/https", "text/html"],
        "cat_hints": {"WebBrowser"},
        "mime_prefixes": ("x-scheme-handler/http", "text/html"),
    },
    "files": {
        "label": "File Manager",
        "mimes": ["inode/directory"],
        "cat_hints": {"FileManager"},
        "mime_prefixes": ("inode/directory",),
    },
    "terminal": {
        "label": "Terminal",
        "mimes": ["x-scheme-handler/terminal"],
        "cat_hints": {"TerminalEmulator"},
        "mime_prefixes": ("x-scheme-handler/terminal",),
    },
    "editor": {
        "label": "Text Editor",
        "mimes": ["text/plain"],
        "cat_hints": {"TextEditor", "IDE"},
        "mime_prefixes": ("text/plain", "text/x-"),
    },
    "image": {
        "label": "Image Viewer",
        "mimes": ["image/png", "image/jpeg", "image/webp", "image/gif"],
        "cat_hints": {"Viewer", "RasterGraphics", "2DGraphics"},
        "mime_prefixes": ("image/",),
    },
    "video": {
        "label": "Video Player",
        "mimes": ["video/mp4", "video/x-matroska", "video/webm"],
        "cat_hints": {"AudioVideo", "Video", "Player"},
        "mime_prefixes": ("video/",),
    },
}


def xdg_app_dirs() -> list[Path]:
    dirs: list[Path] = []
    xdg_data = os.environ.get("XDG_DATA_HOME", "").strip()
    data_home = Path(xdg_data) if xdg_data else (Path.home() / ".local" / "share")
    dirs.append(data_home / "applications")
    xdg_dirs = os.environ.get("XDG_DATA_DIRS", "/usr/local/share:/usr/share")
    for raw in xdg_dirs.split(":"):
        p = Path(raw.strip()) / "applications"
        if raw.strip() and p not in dirs:
            dirs.append(p)
    return [d for d in dirs if d.is_dir()]


def parse_desktop_file(path: Path) -> dict[str, Any] | None:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    in_entry = False
    fields: dict[str, str] = {}
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("["):
            if in_entry:
                break
            in_entry = (s == "[Desktop Entry]")
            continue
        if in_entry and "=" in s:
            k, v = s.split("=", 1)
            k = k.strip()
            if k not in fields:
                fields[k] = v.strip()
    if fields.get("Type") != "Application":
        return None
    if fields.get("Hidden", "").lower() == "true":
        return None
    name = fields.get("Name", "").strip()
    if not name:
        return None
    nodisplay = fields.get("NoDisplay", "").lower() == "true"
    cats = {c.strip() for c in fields.get("Categories", "").split(";") if c.strip()}
    mimes = [m.strip() for m in fields.get("MimeType", "").split(";") if m.strip()]
    exec_cmd = fields.get("Exec", "").strip()
    return {
        "id": path.name,
        "name": name,
        "nodisplay": nodisplay,
        "categories": cats,
        "mimes": mimes,
        "exec": exec_cmd,
    }


def scan_desktop_apps() -> dict[str, dict[str, Any]]:
    apps: dict[str, dict[str, Any]] = {}
    for root in xdg_app_dirs():
        try:
            entries = list(root.glob("*.desktop"))
        except OSError:
            continue
        for p in entries:
            if p.name in apps:
                continue
            parsed = parse_desktop_file(p)
            if parsed is not None:
                apps[p.name] = parsed
    return apps


def xdg_mime_query(mime: str) -> str:
    if not shutil.which("xdg-mime"):
        return ""
    rc, out, _ = run_cmd(["xdg-mime", "query", "default", mime], timeout=1.5)
    return out.strip() if rc == 0 else ""


def read_xdg_terminals_list() -> str:
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    base = Path(xdg) if xdg else (Path.home() / ".config")
    p = base / "xdg-terminals.list"
    if not p.is_file():
        return ""
    try:
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if s and not s.startswith("#"):
                return s
    except OSError:
        pass
    return ""


def write_xdg_terminals_list(desktop_id: str) -> None:
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    base = Path(xdg) if xdg else (Path.home() / ".config")
    base.mkdir(parents=True, exist_ok=True)
    p = base / "xdg-terminals.list"
    existing: list[str] = []
    if p.is_file():
        try:
            for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
                s = line.strip()
                if s and not s.startswith("#") and s != desktop_id:
                    existing.append(s)
        except OSError:
            pass
    lines = ["# Managed by Saturn Settings (xdg-terminal-exec)", desktop_id, *existing]
    atomic_write_text(p, "\n".join(lines) + "\n")


def current_default_app_id(cat: str, settings: dict[str, Any], apps: dict[str, dict[str, Any]]) -> str:
    if cat == "browser":
        if shutil.which("xdg-settings"):
            rc, out, _ = run_cmd(["xdg-settings", "get", "default-web-browser"], timeout=1.5)
            if rc == 0 and out.strip():
                return out.strip()
        return xdg_mime_query("x-scheme-handler/https") or xdg_mime_query("text/html")
    if cat == "terminal":
        saved = str(settings.get("default_apps", {}).get("terminal") or "").strip()
        if saved and saved in apps:
            return saved
        from_list = read_xdg_terminals_list()
        if from_list:
            return from_list
        mime_term = xdg_mime_query("x-scheme-handler/terminal")
        if mime_term:
            return mime_term
        term_env = os.environ.get("TERMINAL", "").strip()
        if term_env:
            low = Path(term_env).name.lower()
            for aid, info in apps.items():
                if low in aid.lower() or low in info["name"].lower():
                    return aid
        return ""
    spec = APP_CATEGORIES.get(cat)
    if not spec:
        return ""
    for m in spec["mimes"]:
        val = xdg_mime_query(m)
        if val:
            return val
    return ""


def app_display_name(desktop_id: str, apps: dict[str, dict[str, Any]]) -> str:
    if not desktop_id:
        return "Not set"
    info = apps.get(desktop_id)
    if info:
        return str(info["name"])
    return desktop_id.removesuffix(".desktop")


def cmd_apps_list() -> None:
    settings = load_settings_dict()
    apps = scan_desktop_apps()
    current: dict[str, dict[str, str]] = {}
    candidates: dict[str, list[dict[str, str]]] = {}

    cur_ids: dict[str, str] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        futs = {pool.submit(current_default_app_id, cat, settings, apps): cat for cat in APP_CATEGORIES}
        for fut in concurrent.futures.as_completed(futs):
            cat = futs[fut]
            try:
                cur_ids[cat] = fut.result()
            except Exception:
                cur_ids[cat] = ""

    for cat, spec in APP_CATEGORIES.items():
        cur_id = cur_ids.get(cat, "")
        current[cat] = {
            "id": cur_id,
            "name": app_display_name(cur_id, apps),
        }
        matched: list[dict[str, str]] = []
        seen: set[str] = set()
        for aid, info in apps.items():
            if info["nodisplay"] and aid != cur_id:
                continue
            cat_hit = bool(info["categories"] & spec["cat_hints"])
            mime_hit = any(
                m.startswith(pref)
                for m in info["mimes"]
                for pref in spec["mime_prefixes"]
            )
            if cat_hit or mime_hit or aid == cur_id:
                if aid not in seen:
                    seen.add(aid)
                    matched.append({"id": aid, "name": str(info["name"])})
        if cur_id and cur_id not in seen:
            matched.append({"id": cur_id, "name": app_display_name(cur_id, apps)})
        matched.sort(key=lambda x: (x["name"].lower(), x["id"].lower()))
        candidates[cat] = matched[:80]

    print(json.dumps({
        "ok": True,
        "current": current,
        "candidates": candidates,
        "xdg_available": bool(shutil.which("xdg-mime") or shutil.which("xdg-settings")),
    }))


def cmd_app_set(cat: str, desktop_id: str) -> None:
    if cat not in APP_CATEGORIES:
        print(json.dumps({"ok": False, "error": "unknown_category", "detail": f"Unknown category: {cat}"}))
        return
    desktop_id = desktop_id.strip()
    if not desktop_id or "/" in desktop_id or "\n" in desktop_id:
        print(json.dumps({"ok": False, "error": "invalid_desktop_id"}))
        return

    apps = scan_desktop_apps()
    errors: list[str] = []

    if cat == "browser":
        if shutil.which("xdg-settings"):
            rc, _, err = run_cmd(["xdg-settings", "set", "default-web-browser", desktop_id], timeout=2.5)
            if rc != 0 and err.strip():
                errors.append(err.strip())
        if shutil.which("xdg-mime"):
            run_cmd(["xdg-mime", "default", desktop_id, *APP_CATEGORIES["browser"]["mimes"]], timeout=2.5)
    elif cat == "terminal":
        with settings_update() as settings:
            settings.setdefault("default_apps", {})["terminal"] = desktop_id
        try:
            write_xdg_terminals_list(desktop_id)
        except OSError as exc:
            errors.append(str(exc))
        if shutil.which("xdg-mime"):
            run_cmd(["xdg-mime", "default", desktop_id, "x-scheme-handler/terminal"], timeout=2.0)
        info = apps.get(desktop_id)
        if info and info.get("exec") and shutil.which("gsettings"):
            exe = info["exec"].split()[0]
            if exe:
                run_cmd(["gsettings", "set", "org.gnome.desktop.default-applications.terminal", "exec", exe], timeout=1.5)
    else:
        if not shutil.which("xdg-mime"):
            print(json.dumps({"ok": False, "error": "no_xdg_mime", "detail": "xdg-mime is not installed"}))
            return
        rc, _, err = run_cmd(["xdg-mime", "default", desktop_id, *APP_CATEGORIES[cat]["mimes"]], timeout=2.5)
        if rc != 0:
            errors.append(err.strip() or "xdg-mime failed")

    name = app_display_name(desktop_id, apps)
    if errors:
        print(json.dumps({"ok": False, "error": "apply_failed", "detail": "; ".join(errors), "id": desktop_id, "name": name}))
        return
    print(json.dumps({"ok": True, "category": cat, "id": desktop_id, "name": name}))


# ---------------------------------------------------------------------------
# Phase 3: Location (Timezone, 12h/24h Clock, Weather City)
# ---------------------------------------------------------------------------

def detect_current_timezone() -> str:
    if shutil.which("timedatectl"):
        rc, out, _ = run_cmd(["timedatectl", "show", "-p", "Timezone", "--value"], timeout=1.5)
        if rc == 0 and out.strip():
            return out.strip()
    try:
        target = os.path.realpath("/etc/localtime")
        marker = "/zoneinfo/"
        if marker in target:
            return target.split(marker, 1)[1]
    except OSError:
        pass
    try:
        tz = Path("/etc/timezone").read_text(encoding="utf-8").strip()
        if tz:
            return tz
    except OSError:
        pass
    return "UTC"


def list_all_timezones() -> list[str]:
    if shutil.which("timedatectl"):
        rc, out, _ = run_cmd(["timedatectl", "list-timezones"], timeout=2.5)
        if rc == 0 and out.strip():
            tzs = [line.strip() for line in out.splitlines() if line.strip()]
            if tzs:
                return tzs
    # Offline fallback from tzdata's zone1970.tab
    tz_set: set[str] = {"UTC"}
    for tab in (Path("/usr/share/zoneinfo/zone1970.tab"), Path("/usr/share/zoneinfo/zone.tab")):
        if tab.is_file():
            try:
                for line in tab.read_text(encoding="utf-8", errors="replace").splitlines():
                    if not line or line.startswith("#"):
                        continue
                    parts = line.split("\t")
                    if len(parts) >= 3 and parts[2].strip():
                        tz_set.add(parts[2].strip())
                break
            except OSError:
                pass
    return sorted(tz_set)


def push_shell_clock_format(clock_24h: bool) -> None:
    if not shutil.which("pleamar"):
        return
    val = "true" if clock_24h else "false"
    run_cmd(["pleamar", "--say", "saturn", f"fact clock_24h {val}"], timeout=0.6)


def cmd_location_load() -> None:
    settings = load_settings_dict()
    loc = settings.get("location", {})
    cur_tz = detect_current_timezone()
    tzs = list_all_timezones()
    if cur_tz and cur_tz not in tzs:
        tzs.insert(0, cur_tz)

    clock_24h = bool(loc.get("clock_24h", False))
    weather_city = str(loc.get("weather_city") or "").strip()

    print(json.dumps({
        "ok": True,
        "timezone": cur_tz,
        "timezones": tzs,
        "clock_24h": clock_24h,
        "weather_city": weather_city,
        "timedatectl_available": bool(shutil.which("timedatectl")),
    }))


def cmd_location_apply() -> None:
    raw = sys.stdin.read().strip()
    try:
        patch = json.loads(raw) if raw else {}
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return
    if not isinstance(patch, dict):
        print(json.dumps({"ok": False, "error": "expected JSON object"}))
        return

    changes: dict[str, Any] = {}

    tz_applied = True
    tz_error = ""
    if "timezone" in patch and isinstance(patch["timezone"], str) and patch["timezone"].strip():
        new_tz = patch["timezone"].strip()
        cur_tz = detect_current_timezone()
        changes["timezone"] = new_tz
        if new_tz != cur_tz:
            if shutil.which("timedatectl"):
                rc, _, err = run_cmd(["timedatectl", "set-timezone", new_tz], timeout=10.0)
                if rc != 0:
                    tz_applied = False
                    tz_error = err.strip() or "timedatectl set-timezone failed"
            else:
                tz_applied = False
                tz_error = "timedatectl is not installed"
    else:
        changes["timezone"] = detect_current_timezone()

    if "clock_24h" in patch:
        clock_24h = bool(patch["clock_24h"])
        changes["clock_24h"] = clock_24h
        gsettings_set("clock-format", "24h" if clock_24h else "12h")
        push_shell_clock_format(clock_24h)

    if "weather_city" in patch and isinstance(patch["weather_city"], str):
        changes["weather_city"] = patch["weather_city"].strip()[:80]

    with settings_update() as settings:
        loc = settings.setdefault("location", {})
        loc.update(changes)

    print(json.dumps({
        "ok": True,
        "timezone": detect_current_timezone() if tz_applied else str(loc.get("timezone") or ""),
        "clock_24h": bool(loc.get("clock_24h", False)),
        "weather_city": str(loc.get("weather_city") or ""),
        "tz_applied": tz_applied,
        "tz_error": tz_error,
    }))


# ---------------------------------------------------------------------------
# Phase 3: Power Management (`powerprofilesctl` + idle daemon config)
# ---------------------------------------------------------------------------

VALID_POWER_PROFILES = ("power-saver", "balanced", "performance")
VALID_LID_ACTIONS = ("ignore", "lock", "suspend", "hibernate")


def query_power_profiles() -> tuple[str, list[str], bool, str]:
    if not shutil.which("powerprofilesctl"):
        return "", [], False, "powerprofilesctl is not installed"
    rc_get, out_get, err_get = run_cmd(["powerprofilesctl", "get"], timeout=1.5)
    rc_list, out_list, err_list = run_cmd(["powerprofilesctl", "list"], timeout=1.5)
    if rc_get != 0 or rc_list != 0:
        err = (err_get or err_list).strip() or "power-profiles-daemon is not running"
        return "", [], False, err
    active = out_get.strip()
    avail: list[str] = []
    for line in out_list.splitlines():
        m = re.match(r"^\s*\*?\s*(power-saver|balanced|performance)\s*:", line)
        if m and m.group(1) not in avail:
            avail.append(m.group(1))
    if not avail:
        avail = ["power-saver", "balanced", "performance"]
    return active, avail, True, ""


def detect_idle_daemon() -> str:
    if shutil.which("hypridle"):
        return "hypridle"
    if shutil.which("swayidle"):
        return "swayidle"
    return ""


# Screen lockers, in the order they are looked for, and how the idle daemon
# starts one: only if none is running, and returning once the screen is locked
# (swaylock -f, gtklock -d) so swayidle's before-sleep holds the sleep for it.
LOCKERS = (
    ("hyprlock", "pidof hyprlock || hyprlock"),
    ("swaylock", "pidof swaylock || swaylock -f"),
    ("gtklock", "pidof gtklock || gtklock -d"),
)


def detect_locker() -> tuple[str, str]:
    """The first screen locker on PATH and its command, or ("", "")."""
    for name, cmd in LOCKERS:
        if shutil.which(name):
            return name, cmd
    return "", ""


def write_idle_config(pwr: dict[str, Any]) -> tuple[str, str, str]:
    """Generate a compositor-neutral idle daemon config from Saturn power settings.

    Returns the idle daemon, the file written and the screen locker used ("" when
    there is none). The daemon's lock handler starts the locker itself: it answers
    logind's Lock, which `loginctl lock-session` sends, so it must not send it
    again. Without a locker, nothing is said to lock: no lock handler, and no lock
    timeout."""
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    cfg_root = Path(xdg) if xdg else (Path.home() / ".config")
    daemon = detect_idle_daemon()

    lock_sec = max(0, int(pwr.get("lock_min", 5))) * 60
    screen_sec = max(0, int(pwr.get("screen_off_min", 10))) * 60
    suspend_sec = max(0, int(pwr.get("suspend_min", 30))) * 60
    hibernate_sec = max(0, int(pwr.get("hibernate_min", 0))) * 60
    lid_action = str(pwr.get("lid_action") or "suspend")

    locker, lock_cmd = detect_locker()
    no_locker = "# No screen locker found (hyprlock, swaylock, gtklock): the screen is not locked."
    dpms_off = "wlopm --off '*'"
    dpms_on = "wlopm --on '*'" if shutil.which("wlopm") else ""

    if daemon == "hypridle":
        target = cfg_root / "hypr" / "saturn-idle.conf"
        target.parent.mkdir(parents=True, exist_ok=True)
        lines = [
            "# Managed by Saturn Settings (Power Management).",
            "# Source from hypridle.conf or run: hypridle -c ~/.config/hypr/saturn-idle.conf",
            f"# Lid close preference: {lid_action}",
        ]
        if not locker:
            lines.append(no_locker)
        lines.extend(["", "general {"])
        if locker:
            lines.extend([
                f"    lock_cmd = {lock_cmd}",
                "    before_sleep_cmd = loginctl lock-session",
            ])
        if dpms_on:
            lines.append(f"    after_sleep_cmd = {dpms_on}")
        lines.extend(["}", ""])
        if lock_sec > 0 and locker:
            lines.extend([
                "listener {",
                f"    timeout = {lock_sec}",
                "    on-timeout = loginctl lock-session",
                "}",
                "",
            ])
        if screen_sec > 0 and shutil.which("wlopm"):
            lines.extend([
                "listener {",
                f"    timeout = {screen_sec}",
                f"    on-timeout = {dpms_off}",
                f"    on-resume = {dpms_on}",
                "}",
                "",
            ])
        if suspend_sec > 0:
            lines.extend([
                "listener {",
                f"    timeout = {suspend_sec}",
                "    on-timeout = systemctl suspend",
                "}",
                "",
            ])
        if hibernate_sec > 0:
            lines.extend([
                "listener {",
                f"    timeout = {hibernate_sec}",
                "    on-timeout = systemctl hibernate",
                "}",
                "",
            ])
        atomic_write_text(target, "\n".join(lines))
        return "hypridle", str(target), locker

    if daemon == "swayidle":
        target = cfg_root / "swayidle" / "saturn-idle"
        target.parent.mkdir(parents=True, exist_ok=True)
        lines = [
            "# Managed by Saturn Settings (Power Management).",
            f"# Lid close preference: {lid_action}",
        ]
        if locker:
            lines.extend([f"before-sleep '{lock_cmd}'", f"lock '{lock_cmd}'"])
        else:
            lines.append(no_locker)
        if lock_sec > 0 and locker:
            lines.append(f"timeout {lock_sec} 'loginctl lock-session'")
        if screen_sec > 0 and shutil.which("wlopm"):
            lines.append(f"timeout {screen_sec} \"{dpms_off}\" resume \"{dpms_on}\"")
        if suspend_sec > 0:
            lines.append(f"timeout {suspend_sec} 'systemctl suspend'")
        if hibernate_sec > 0:
            lines.append(f"timeout {hibernate_sec} 'systemctl hibernate'")
        atomic_write_text(target, "\n".join(lines) + "\n")
        return "swayidle", str(target), locker

    # Fallback: write generic summary in ~/.config/saturn/idle.conf
    target = cfg_root / "saturn" / "idle.conf"
    target.parent.mkdir(parents=True, exist_ok=True)
    atomic_write_text(target, json.dumps({
        "lock_sec": lock_sec,
        "screen_off_sec": screen_sec,
        "suspend_sec": suspend_sec,
        "hibernate_sec": hibernate_sec,
        "lid_action": lid_action,
    }, indent=2) + "\n")
    return "none", str(target), locker


def cmd_power_load() -> None:
    settings = load_settings_dict()
    pwr = settings.get("power", {})
    active, avail, ppd_ok, ppd_err = query_power_profiles()
    profile = active if (ppd_ok and active in VALID_POWER_PROFILES) else str(pwr.get("profile") or "balanced")
    if profile not in VALID_POWER_PROFILES:
        profile = "balanced"

    print(json.dumps({
        "ok": True,
        "profile": profile,
        "available_profiles": avail if ppd_ok else list(VALID_POWER_PROFILES),
        "ppd_available": ppd_ok,
        "ppd_error": ppd_err,
        "lock_min": int(pwr.get("lock_min", 5)),
        "screen_off_min": int(pwr.get("screen_off_min", 10)),
        "suspend_min": int(pwr.get("suspend_min", 30)),
        "hibernate_min": int(pwr.get("hibernate_min", 0)),
        "lid_action": str(pwr.get("lid_action") or "suspend"),
        "idle_daemon": detect_idle_daemon(),
        "locker": detect_locker()[0],
    }))


def cmd_power_set_profile(profile: str) -> None:
    profile = profile.strip()
    if profile not in VALID_POWER_PROFILES:
        print(json.dumps({"ok": False, "error": "invalid_profile"}))
        return
    with settings_update() as settings:
        settings.setdefault("power", {})["profile"] = profile

    if not shutil.which("powerprofilesctl"):
        print(json.dumps({"ok": False, "error": "no_ppd", "detail": "powerprofilesctl is not installed", "profile": profile}))
        return
    rc, _, err = run_cmd(["powerprofilesctl", "set", profile], timeout=2.0)
    if rc != 0:
        print(json.dumps({"ok": False, "error": "ppd_failed", "detail": err.strip() or "Failed to set power profile", "profile": profile}))
        return
    print(json.dumps({"ok": True, "profile": profile}))


def cmd_power_apply_idle() -> None:
    raw = sys.stdin.read().strip()
    try:
        patch = json.loads(raw) if raw else {}
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return
    if not isinstance(patch, dict):
        print(json.dumps({"ok": False, "error": "expected JSON object"}))
        return

    with latest_request("power-idle", patch) as latest:
        if not latest:
            print(json.dumps({"ok": True, "stale": True}))
            return
        with settings_update() as settings:
            pwr = settings.setdefault("power", {})
            for k in ("lock_min", "screen_off_min", "suspend_min", "hibernate_min"):
                if k in patch:
                    try:
                        pwr[k] = max(0, min(480, int(patch[k])))
                    except (ValueError, TypeError):
                        pass
            if "lid_action" in patch and str(patch["lid_action"]) in VALID_LID_ACTIONS:
                pwr["lid_action"] = str(patch["lid_action"])
            daemon, cfg_file, locker = write_idle_config(pwr)

    print(json.dumps({
        "ok": True,
        "power": pwr,
        "idle_daemon": daemon,
        "config_file": cfg_file,
        "locker": locker,
    }))


# ===========================================================================
# Systemd Services & Units management
# ===========================================================================

SERVICE_UNIT_TYPES = ("service", "timer", "socket", "mount", "path")
SERVICE_TYPE_ARG = ",".join(SERVICE_UNIT_TYPES)
UNIT_NAME_RE = re.compile(r"^[A-Za-z0-9@._:\\-]+$")
VALID_SVC_SCOPES = {"user", "system"}
VALID_SVC_ACTIONS = {"enable", "disable", "start", "stop", "restart"}
TOGGLEABLE_FILE_STATES = {"enabled", "disabled", "enabled-runtime"}


def _systemctl_base(scope: str) -> list[str]:
    return ["systemctl", "--user"] if scope == "user" else ["systemctl"]


def _valid_unit(unit: str) -> bool:
    return bool(unit) and len(unit) <= 256 and bool(UNIT_NAME_RE.match(unit)) and not unit.startswith("-")


def _unit_type_of(name: str) -> str:
    if "." not in name:
        return ""
    return name.rsplit(".", 1)[1].lower()


def _format_mem_bytes(raw: str) -> str:
    s = raw.strip()
    if not s or s in ("[not set]", "infinity", "18446744073709551615"):
        return "—"
    try:
        n = int(s)
    except ValueError:
        return "—"
    if n < 0 or n >= (1 << 62):
        return "—"
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    if n < 1024 * 1024 * 1024:
        return f"{n / (1024 * 1024):.1f} MB"
    return f"{n / (1024 * 1024 * 1024):.2f} GB"


def _parse_exec_start(raw: str) -> str:
    s = raw.strip()
    if not s:
        return "—"
    m = re.search(r"argv\[\]=([^;]+)", s)
    if m:
        return m.group(1).strip()
    m = re.search(r"path=([^;]+)", s)
    if m:
        return m.group(1).strip()
    return s


def _split_unit_file_list(out: str) -> dict[str, tuple[str, str]]:
    """Parse `systemctl list-unit-files --no-legend --no-pager --plain`."""
    res: dict[str, tuple[str, str]] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 2:
            continue
        name = parts[0].strip()
        state = parts[1].strip().lower()
        preset = parts[2].strip().lower() if len(parts) >= 3 else ""
        utype = _unit_type_of(name)
        if utype not in SERVICE_UNIT_TYPES:
            continue
        # Skip uninstantiated templates like `getty@.service`.
        if name.endswith(f"@.{utype}"):
            continue
        res[name] = (state, preset)
    return res


def _split_loaded_units(out: str) -> dict[str, tuple[str, str, str, str]]:
    """Parse `systemctl list-units --all --no-legend --no-pager --plain --full`."""
    res: dict[str, tuple[str, str, str, str]] = {}
    for line in out.splitlines():
        s = line.strip()
        if not s:
            continue
        parts = s.split(None, 4)
        if len(parts) < 4:
            continue
        name = parts[0].strip()
        utype = _unit_type_of(name)
        if utype not in SERVICE_UNIT_TYPES:
            continue
        load_state = parts[1].strip().lower()
        active_state = parts[2].strip().lower()
        sub_state = parts[3].strip().lower()
        desc = parts[4].strip() if len(parts) >= 5 else ""
        res[name] = (load_state, active_state, sub_state, desc)
    return res


def cmd_services_list(scope: str = "user") -> None:
    if scope not in VALID_SVC_SCOPES:
        scope = "user"
    if not shutil.which("systemctl"):
        print(json.dumps({
            "ok": False,
            "scope": scope,
            "systemd_available": False,
            "error": "no_systemctl",
            "detail": "systemctl is not installed on this system",
            "units": [],
        }))
        return

    base = _systemctl_base(scope)
    cmd_files = base + [
        "list-unit-files",
        f"--type={SERVICE_TYPE_ARG}",
        "--no-legend",
        "--no-pager",
        "--plain",
    ]
    cmd_units = base + [
        "list-units",
        f"--type={SERVICE_TYPE_ARG}",
        "--all",
        "--no-legend",
        "--no-pager",
        "--plain",
        "--full",
    ]

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        f_files = pool.submit(run_cmd, cmd_files, 5.0)
        f_units = pool.submit(run_cmd, cmd_units, 5.0)
        rc_f, out_f, err_f = f_files.result()
        rc_u, out_u, err_u = f_units.result()

    if rc_f != 0 and rc_u != 0:
        detail = (err_u or err_f).strip() or "Unable to connect to systemd"
        print(json.dumps({
            "ok": False,
            "scope": scope,
            "systemd_available": False,
            "error": "systemd_failed",
            "detail": detail,
            "units": [],
        }))
        return

    file_map = _split_unit_file_list(out_f) if rc_f == 0 else {}
    loaded_map = _split_loaded_units(out_u) if rc_u == 0 else {}

    all_names = set(file_map.keys()) | set(loaded_map.keys())
    units: list[dict[str, Any]] = []
    running_n = 0
    enabled_n = 0
    failed_n = 0

    for name in all_names:
        utype = _unit_type_of(name)
        if utype not in SERVICE_UNIT_TYPES:
            continue
        file_state, preset = file_map.get(name, ("", ""))
        load_state, active_state, sub_state, desc = loaded_map.get(name, ("", "inactive", "dead", ""))

        # Skip pure not-found ghost units that have no unit file either.
        if not file_state and load_state == "not-found":
            continue

        if not file_state:
            file_state = "transient" if load_state == "loaded" else load_state or "unknown"

        enabled = file_state in ("enabled", "enabled-runtime")
        can_toggle = file_state in TOGGLEABLE_FILE_STATES
        if active_state == "active":
            running_n += 1
        if enabled:
            enabled_n += 1
        if active_state == "failed":
            failed_n += 1

        short_name = name[: -(len(utype) + 1)] if name.endswith("." + utype) else name
        units.append({
            "name": name,
            "short_name": short_name,
            "unit_type": utype,
            "file_state": file_state,
            "preset": preset,
            "enabled": enabled,
            "can_toggle": can_toggle,
            "active_state": active_state,
            "sub_state": sub_state,
            "description": desc,
        })

    # Sort: failed -> active -> enabled -> disabled (available to enable) -> static/other, then alphabetically.
    def _sort_key(u: dict[str, Any]) -> tuple[int, str]:
        if u["active_state"] == "failed":
            rank = 0
        elif u["active_state"] == "active":
            rank = 1
        elif u["enabled"]:
            rank = 2
        elif u["can_toggle"]:
            rank = 3
        else:
            rank = 4
        return (rank, u["name"].lower())

    units.sort(key=_sort_key)

    print(json.dumps({
        "ok": True,
        "scope": scope,
        "systemd_available": True,
        "counts": {
            "total": len(units),
            "running": running_n,
            "enabled": enabled_n,
            "failed": failed_n,
        },
        "units": units,
    }))


def cmd_service_detail(scope: str, unit: str) -> None:
    if scope not in VALID_SVC_SCOPES or not _valid_unit(unit):
        print(json.dumps({"ok": False, "error": "invalid_args", "detail": "Invalid scope or unit name"}))
        return
    if not shutil.which("systemctl"):
        print(json.dumps({"ok": False, "error": "no_systemctl", "detail": "systemctl not installed"}))
        return

    base = _systemctl_base(scope)
    props = (
        "Id,Description,LoadState,ActiveState,SubState,UnitFileState,"
        "UnitFilePreset,MainPID,MemoryCurrent,ActiveEnterTimestamp,"
        "FragmentPath,DropInPaths,ExecStart,After,Wants,Requires,"
        "TriggeredBy,Triggers"
    )
    cmd_show = base + ["show", unit, "--no-pager", f"-p", props]
    cmd_cat = base + ["cat", unit, "--no-pager"]
    jbase = ["journalctl", "--user"] if scope == "user" else ["journalctl"]
    cmd_logs = jbase + ["-u", unit, "-n", "80", "--no-pager", "--output=short-iso"]

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        f_show = pool.submit(run_cmd, cmd_show, 4.0)
        f_cat = pool.submit(run_cmd, cmd_cat, 4.0)
        f_logs = pool.submit(run_cmd, cmd_logs, 4.0) if shutil.which("journalctl") else None

        rc_s, out_s, err_s = f_show.result()
        rc_c, out_c, err_c = f_cat.result()
        if f_logs is not None:
            rc_l, out_l, err_l = f_logs.result()
        else:
            rc_l, out_l, err_l = 1, "", "journalctl is not installed"

    if rc_s != 0:
        print(json.dumps({"ok": False, "error": "show_failed", "detail": err_s.strip() or "systemctl show failed"}))
        return

    kv: dict[str, str] = {}
    for line in out_s.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            kv[k.strip()] = v.strip()

    file_state = kv.get("UnitFileState", "").lower() or "unknown"
    active_state = kv.get("ActiveState", "").lower() or "inactive"
    sub_state = kv.get("SubState", "").lower() or "dead"
    main_pid = kv.get("MainPID", "0")
    pid_str = main_pid if (main_pid.isdigit() and int(main_pid) > 0) else "—"
    mem_str = _format_mem_bytes(kv.get("MemoryCurrent", ""))
    since = kv.get("ActiveEnterTimestamp", "") or "—"
    exec_start = _parse_exec_start(kv.get("ExecStart", ""))
    frag_path = kv.get("FragmentPath", "") or ""
    dropins = kv.get("DropInPaths", "") or "—"
    deps_parts = []
    for key in ("Requires", "Wants", "After", "TriggeredBy", "Triggers"):
        val = kv.get(key, "").strip()
        if val:
            items = val.split()
            preview = " ".join(items[:6]) + (f" (+{len(items) - 6})" if len(items) > 6 else "")
            deps_parts.append(f"{key}: {preview}")
    deps_str = "  ·  ".join(deps_parts) if deps_parts else "—"

    max_blob = 24000
    if rc_c == 0 and out_c.strip():
        unit_file_text = out_c.rstrip()
        if len(unit_file_text) > max_blob:
            unit_file_text = unit_file_text[:max_blob] + "\n\n# … truncated (open in editor to view full file)"
    else:
        unit_file_text = f"# Unable to read unit file via systemctl cat\n# {err_c.strip() or 'No unit file on disk (transient or generated unit)'}"

    if rc_l == 0:
        logs_text = out_l.strip() or "No journal entries recorded for this unit."
        if len(logs_text) > max_blob:
            logs_text = "… (earlier lines truncated)\n" + logs_text[-max_blob:]
    else:
        logs_text = f"Unable to read journal logs.\n{err_l.strip()}"

    print(json.dumps({
        "ok": True,
        "scope": scope,
        "unit": kv.get("Id") or unit,
        "unit_type": _unit_type_of(unit),
        "description": kv.get("Description") or unit,
        "active_state": active_state,
        "sub_state": sub_state,
        "file_state": file_state,
        "preset": kv.get("UnitFilePreset") or "—",
        "enabled": file_state in ("enabled", "enabled-runtime"),
        "can_toggle": file_state in TOGGLEABLE_FILE_STATES,
        "pid": pid_str,
        "memory": mem_str,
        "since": since,
        "exec_start": exec_start,
        "fragment_path": frag_path or "—",
        "has_fragment": bool(frag_path and Path(frag_path).is_file()),
        "dropins": dropins,
        "deps": deps_str,
        "unit_file": unit_file_text,
        "logs": logs_text,
    }))


def cmd_service_action(scope: str, action: str, unit: str) -> None:
    if scope not in VALID_SVC_SCOPES or action not in VALID_SVC_ACTIONS or not _valid_unit(unit):
        print(json.dumps({"ok": False, "error": "invalid_args", "detail": "Invalid service action arguments"}))
        return
    if not shutil.which("systemctl"):
        print(json.dumps({"ok": False, "error": "no_systemctl", "detail": "systemctl not installed"}))
        return

    base = _systemctl_base(scope)
    # Generous timeout so Polkit authentication dialogs for system units have time to complete.
    rc, _, err = run_cmd(base + [action, unit], timeout=35.0)
    if rc != 0:
        print(json.dumps({
            "ok": False,
            "scope": scope,
            "action": action,
            "unit": unit,
            "error": "action_failed",
            "detail": err.strip() or f"systemctl {action} {unit} failed",
        }))
        return

    # Query refreshed state immediately.
    rc_s, out_s, _ = run_cmd(
        base + ["show", unit, "--no-pager", "-p", "ActiveState,SubState,UnitFileState"],
        timeout=3.0,
    )
    kv: dict[str, str] = {}
    if rc_s == 0:
        for line in out_s.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                kv[k.strip()] = v.strip().lower()

    file_state = kv.get("UnitFileState", "")
    print(json.dumps({
        "ok": True,
        "scope": scope,
        "action": action,
        "unit": unit,
        "active_state": kv.get("ActiveState", ""),
        "sub_state": kv.get("SubState", ""),
        "file_state": file_state,
        "enabled": file_state in ("enabled", "enabled-runtime"),
        "can_toggle": file_state in TOGGLEABLE_FILE_STATES,
    }))


def _resolve_terminal_argv(inner_cmd: list[str]) -> list[str] | None:
    """Build a command list to run `inner_cmd` inside the user's preferred terminal."""
    if shutil.which("xdg-terminal-exec"):
        return ["xdg-terminal-exec", *inner_cmd]

    # Map known terminal binaries to their exec-command flag.
    candidates: list[tuple[str, list[str]]] = [
        ("ghostty", ["ghostty", "-e"]),
        ("kitty", ["kitty", "--"]),
        ("alacritty", ["alacritty", "-e"]),
        ("foot", ["foot", "--"]),
        ("wezterm", ["wezterm", "start", "--"]),
        ("konsole", ["konsole", "-e"]),
        ("gnome-terminal", ["gnome-terminal", "--"]),
        ("ptyxis", ["ptyxis", "--"]),
        ("xterm", ["xterm", "-e"]),
    ]

    # Prioritize Saturn's configured default terminal if set.
    settings = load_settings_dict()
    preferred = (
        str(settings.get("default_apps", {}).get("terminal") or "").strip()
        or read_xdg_terminals_list()
        or os.environ.get("TERMINAL", "").strip()
    ).lower()
    if preferred:
        candidates.sort(key=lambda pair: 0 if pair[0] in preferred else 1)

    for exe, prefix in candidates:
        if shutil.which(exe):
            return [*prefix, *inner_cmd]
    return None


def cmd_service_open(scope: str, mode: str, unit: str) -> None:
    if scope not in VALID_SVC_SCOPES or mode not in ("open", "edit") or not _valid_unit(unit):
        print(json.dumps({"ok": False, "error": "invalid_args", "detail": "Invalid arguments"}))
        return
    if not shutil.which("systemctl"):
        print(json.dumps({"ok": False, "error": "no_systemctl", "detail": "systemctl not installed"}))
        return

    base = _systemctl_base(scope)
    if mode == "open":
        rc, out, err = run_cmd(base + ["show", unit, "-p", "FragmentPath", "--value"], timeout=3.0)
        path = out.strip() if rc == 0 else ""
        if not path or not Path(path).is_file():
            print(json.dumps({
                "ok": False,
                "error": "no_file",
                "detail": err.strip() or "No unit file found on disk for this unit",
            }))
            return
        opener = shutil.which("xdg-open")
        if not opener:
            print(json.dumps({"ok": False, "error": "no_opener", "detail": "xdg-open is not installed"}))
            return
        try:
            subprocess.Popen(
                [opener, path],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            print(json.dumps({"ok": True, "mode": "open", "path": path}))
        except Exception as exc:
            print(json.dumps({"ok": False, "error": "launch_failed", "detail": str(exc)}))
        return

    # mode == "edit": open `systemctl [--user] edit <unit>` inside default terminal.
    edit_cmd = base + ["edit", unit]
    term_argv = _resolve_terminal_argv(edit_cmd)
    if not term_argv:
        print(json.dumps({"ok": False, "error": "no_terminal", "detail": "No supported terminal emulator found"}))
        return
    try:
        subprocess.Popen(
            term_argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        print(json.dumps({"ok": True, "mode": "edit", "unit": unit}))
    except Exception as exc:
        print(json.dumps({"ok": False, "error": "launch_failed", "detail": str(exc)}))


# --- Keyboard: the Compositor's key bindings, through saturnctl ------------


def shortcut_command() -> list[str]:
    """What Saturn's own bindings run, without their number: saturn-shortcut
    (the flake's package) when it is on PATH, else pleamar's full path, as a
    checkout run from `nix develop` has no saturn-shortcut and the
    Compositor's PATH has no pleamar."""
    if shutil.which("saturn-shortcut"):
        return ["saturn-shortcut"]
    pleamar = shutil.which("pleamar")
    if pleamar:
        return [os.path.realpath(pleamar), "--say", "saturn"]
    return ["saturn-shortcut"]


def binds_reply(rc: int, out: str, err: str) -> None:
    if rc != 0 or not out.strip():
        print(json.dumps({"ok": False, "error": "saturnctl_failed", "detail": err.strip() or "saturnctl did not answer"}))
        return
    try:
        res = json.loads(out)
    except Exception as exc:
        print(json.dumps({"ok": False, "error": "parse_error", "detail": str(exc)}))
        return
    print(json.dumps({"ok": True, "result": res, "shortcut": shortcut_command()}))


def cmd_binds_list() -> None:
    if not shutil.which("saturnctl"):
        print(json.dumps({"ok": False, "error": "no_saturnctl", "detail": "saturnctl not found in PATH"}))
        return
    binds_reply(*run_cmd(["saturnctl", "call", "binds.list"], timeout=4.0))


def cmd_binds_set() -> None:
    raw = sys.stdin.read().strip()
    if not raw:
        print(json.dumps({"ok": False, "error": "empty_payload"}))
        return
    if not shutil.which("saturnctl"):
        print(json.dumps({"ok": False, "error": "no_saturnctl", "detail": "saturnctl not found in PATH"}))
        return
    binds_reply(*run_cmd(["saturnctl", "call", "binds.set", raw], timeout=6.0))


def main() -> None:
    if len(sys.argv) < 2:
        sys.exit(2)
    cmd = sys.argv[1]
    if cmd == "load":
        cmd_load()
    elif cmd == "load-settings":
        cmd_load_settings()
    elif cmd == "load-themes":
        cmd_load_themes()
    elif cmd == "apply-appearance":
        cmd_apply_appearance()
    elif cmd == "apply-control-bar":
        cmd_apply_control_bar()
    elif cmd == "control-bar-load":
        cmd_control_bar_load()
    elif cmd == "dynamic-colors":
        mode = sys.argv[2] if len(sys.argv) >= 3 else "dark"
        wp = sys.argv[3] if len(sys.argv) >= 4 else ""
        cmd_dynamic_colors(mode, wp)
    elif cmd == "about":
        cmd_about()
    elif cmd == "check-updates":
        cmd_check_updates()
    elif cmd == "wallpapers-list":
        root = sys.argv[2] if len(sys.argv) >= 3 else ""
        browse = sys.argv[3] if len(sys.argv) >= 4 else ""
        cmd_wallpapers_list(root, browse)
    elif cmd == "wallpaper-set" and len(sys.argv) >= 4:
        cmd_wallpaper_set(sys.argv[2], sys.argv[3])
    elif cmd == "outputs-list":
        cmd_outputs_list()
    elif cmd == "outputs-apply":
        cmd_outputs_apply()
    elif cmd == "apps-list":
        cmd_apps_list()
    elif cmd == "app-set" and len(sys.argv) >= 4:
        cmd_app_set(sys.argv[2], sys.argv[3])
    elif cmd == "location-load":
        cmd_location_load()
    elif cmd == "location-apply":
        cmd_location_apply()
    elif cmd == "power-load":
        cmd_power_load()
    elif cmd == "power-set-profile" and len(sys.argv) >= 3:
        cmd_power_set_profile(sys.argv[2])
    elif cmd == "power-apply-idle":
        cmd_power_apply_idle()
    elif cmd == "services-list":
        scope = sys.argv[2] if len(sys.argv) >= 3 else "user"
        cmd_services_list(scope)
    elif cmd == "service-detail" and len(sys.argv) >= 4:
        cmd_service_detail(sys.argv[2], sys.argv[3])
    elif cmd == "service-action" and len(sys.argv) >= 5:
        cmd_service_action(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == "service-open" and len(sys.argv) >= 5:
        cmd_service_open(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == "binds-list":
        cmd_binds_list()
    elif cmd == "binds-set":
        cmd_binds_set()
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()

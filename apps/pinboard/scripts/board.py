#!/usr/bin/env python3
"""Pinboard filesystem & image helper.

Handles storage in $XDG_DATA_HOME/pinboard/autosave/ (defaulting to
~/.local/share/pinboard/autosave/), lossless image copying into images/,
natural pixel dimension probing, and atomic board.json saves.

Subcommands:
  init                       Ensure autosave & settings dirs exist; print JSON
                             {dir, board, settings}.
  save                       Read board.json JSON from stdin; write atomically.
  save-settings              Read settings.json JSON from stdin; write globally.
  probe <path>               Print JSON {ok, w, h, name} for an image file.
  import-file <src> <id>     Losslessly copy <src> (path or file:// URI) into
                             images/<id>.<ext> and print JSON metadata.
  paste-clipboard <id>       Read Wayland clipboard via wl-paste into images/.
  delete-file <rel_path>     Delete an image file inside autosave/images/.
"""

import json
import os
import shutil
import struct
import subprocess
import sys
import urllib.parse
from pathlib import Path

SUPPORTED_EXTS = {
    ".png",
    ".jpg",
    ".jpeg",
    ".webp",
    ".gif",
    ".bmp",
    ".tif",
    ".tiff",
    ".avif",
    ".svg",
}

IMAGE_MIMES = [
    ("image/png", ".png"),
    ("image/x-png", ".png"),
    ("image/webp", ".webp"),
    ("image/gif", ".gif"),
    ("image/jpeg", ".jpg"),
    ("image/jpg", ".jpg"),
    ("image/pjpeg", ".jpg"),
    ("image/bmp", ".bmp"),
    ("image/tiff", ".tiff"),
    ("image/avif", ".avif"),
    ("image/svg+xml", ".svg"),
]


def config_root() -> Path:
    xdg = os.environ.get("XDG_DATA_HOME", "").strip()
    base = Path(xdg) if xdg else (Path.home() / ".local" / "share")
    return base / "pinboard"


def settings_file() -> Path:
    return config_root() / "settings.json"


def autosave_dir() -> Path:
    override = os.environ.get("PINBOARD_BOARD_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return config_root() / "autosave"


def ensure_dirs(root: Path) -> Path:
    images = root / "images"
    images.mkdir(parents=True, exist_ok=True)
    return images


def probe_png(data: bytes):
    if len(data) >= 24 and data[:8] == b"\x89PNG\r\n\x1a\n" and data[12:16] == b"IHDR":
        w, h = struct.unpack(">II", data[16:24])
        return (w, h) if w > 0 and h > 0 else None
    return None


def probe_gif(data: bytes):
    if len(data) >= 10 and data[:6] in (b"GIF87a", b"GIF89a"):
        w, h = struct.unpack("<HH", data[6:10])
        return (w, h) if w > 0 and h > 0 else None
    return None


def probe_bmp(data: bytes):
    if len(data) >= 26 and data[:2] == b"BM":
        w, h = struct.unpack("<ii", data[18:26])
        h = abs(h)
        return (w, h) if w > 0 and h > 0 else None
    return None


def probe_webp(data: bytes):
    if len(data) < 30 or data[:4] != b"RIFF" or data[8:12] != b"WEBP":
        return None
    chunk = data[12:16]
    if chunk == b"VP8X" and len(data) >= 30:
        w = 1 + int.from_bytes(data[24:27], "little")
        h = 1 + int.from_bytes(data[27:30], "little")
        return (w, h)
    if chunk == b"VP8 " and len(data) >= 30:
        if data[23:26] == b"\x9d\x01\x2a":
            w, h = struct.unpack("<HH", data[26:30])
            return (w & 0x3FFF, h & 0x3FFF)
    if chunk == b"VP8L" and len(data) >= 25 and data[20] == 0x2F:
        bits = struct.unpack("<I", data[21:25])[0]
        w = (bits & 0x3FFF) + 1
        h = ((bits >> 14) & 0x3FFF) + 1
        return (w, h)
    return None


def probe_jpeg(fp):
    fp.seek(0)
    if fp.read(2) != b"\xff\xd8":
        return None
    while True:
        byte = fp.read(1)
        if not byte:
            return None
        while byte != b"\xff":
            byte = fp.read(1)
            if not byte:
                return None
        while byte == b"\xff":
            byte = fp.read(1)
            if not byte:
                return None
        marker = byte[0]
        if marker in (0xD8, 0xD9, 0x01) or (0xD0 <= marker <= 0xD7):
            continue
        length_bytes = fp.read(2)
        if len(length_bytes) < 2:
            return None
        seg_len = struct.unpack(">H", length_bytes)[0]
        if seg_len < 2:
            return None
        # SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
        if marker in (
            0xC0, 0xC1, 0xC2, 0xC3,
            0xC5, 0xC6, 0xC7,
            0xC9, 0xCA, 0xCB,
            0xCD, 0xCE, 0xCF,
        ):
            sof = fp.read(5)
            if len(sof) < 5:
                return None
            h, w = struct.unpack(">HH", sof[1:5])
            return (w, h) if w > 0 and h > 0 else None
        fp.seek(seg_len - 2, os.SEEK_CUR)


def probe_identify(path: Path):
    for cmd in (["identify", "-ping", "-format", "%w %h\n", f"{path}[0]"],
                ["magick", "identify", "-ping", "-format", "%w %h\n", f"{path}[0]"]):
        if shutil.which(cmd[0]):
            try:
                res = subprocess.run(
                    cmd, capture_output=True, text=True, timeout=3, check=False
                )
                if res.returncode == 0:
                    first = res.stdout.strip().splitlines()[0]
                    parts = first.split()
                    if len(parts) >= 2:
                        w, h = int(parts[0]), int(parts[1])
                        if w > 0 and h > 0:
                            return (w, h)
            except Exception:
                pass
    return None


def probe_dimensions(path: Path):
    try:
        with path.open("rb") as fp:
            head = fp.read(64)
            for fn in (probe_png, probe_gif, probe_webp, probe_bmp):
                dims = fn(head)
                if dims:
                    return dims
            if head[:2] == b"\xff\xd8":
                dims = probe_jpeg(fp)
                if dims:
                    return dims
    except OSError:
        return None
    return probe_identify(path)


def normalize_source_path(raw: str) -> Path | None:
    s = raw.strip()
    if not s:
        return None
    if s.startswith("file://"):
        parsed = urllib.parse.urlparse(s)
        if parsed.netloc not in ("", "localhost"):
            return None
        s = urllib.parse.unquote(parsed.path)
    p = Path(s).expanduser()
    if not p.is_absolute():
        return None
    if not p.is_file():
        return None
    return p


def cmd_init():
    root = autosave_dir()
    ensure_dirs(root)
    board_path = root / "board.json"
    board = None
    if board_path.is_file():
        try:
            board = json.loads(board_path.read_text(encoding="utf-8"))
        except Exception:
            board = None
    if isinstance(board, dict) and isinstance(board.get("items"), list):
        # Resolve relative paths against autosave dir and drop missing files.
        valid_items = []
        for it in board["items"]:
            if not isinstance(it, dict):
                continue
            rel = it.get("file")
            if not isinstance(rel, str) or not rel:
                continue
            abs_path = (root / rel).resolve()
            try:
                abs_path.relative_to(root.resolve())
            except ValueError:
                continue
            if not abs_path.is_file():
                continue
            it["abs"] = str(abs_path)
            valid_items.append(it)
        board["items"] = valid_items

    settings = None
    sp = settings_file()
    if sp.is_file():
        try:
            settings = json.loads(sp.read_text(encoding="utf-8"))
        except Exception:
            settings = None

    print(json.dumps({"dir": str(root), "board": board, "settings": settings}))


def cmd_save():
    root = autosave_dir()
    ensure_dirs(root)
    raw = sys.stdin.read()
    data = json.loads(raw)
    board_path = root / "board.json"
    tmp_path = root / ".board.json.tmp"
    tmp_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp_path, board_path)
    print(json.dumps({"ok": True}))


def cmd_save_settings():
    root = config_root()
    root.mkdir(parents=True, exist_ok=True)
    raw = sys.stdin.read()
    data = json.loads(raw)
    sp = settings_file()
    tmp = root / ".settings.json.tmp"
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, sp)
    print(json.dumps({"ok": True}))


def cmd_probe(arg: str):
    p = Path(arg)
    if not p.is_file():
        print(json.dumps({"ok": False, "error": "missing"}))
        return
    dims = probe_dimensions(p)
    if not dims:
        print(json.dumps({"ok": False, "error": "unreadable"}))
        return
    w, h = dims
    print(json.dumps({"ok": True, "w": w, "h": h, "name": p.name}))


def import_one_file(raw_src: str, item_id: str) -> dict | None:
    src = normalize_source_path(raw_src)
    if src is None:
        return None
    ext = src.suffix.lower()
    if ext not in SUPPORTED_EXTS:
        return None
    dims = probe_dimensions(src)
    if not dims:
        return None
    safe_id = "".join(c for c in item_id if c.isalnum() or c in ("-", "_"))
    if not safe_id:
        return None
    root = autosave_dir()
    images = ensure_dirs(root)
    rel = f"images/{safe_id}{ext}"
    dst = images / f"{safe_id}{ext}"
    shutil.copy2(src, dst)
    w, h = dims
    return {
        "id": safe_id,
        "rel": rel,
        "abs": str(dst),
        "w": w,
        "h": h,
        "name": src.name,
    }


def cmd_import_file(raw_src: str, item_id: str):
    src = normalize_source_path(raw_src)
    if src is None:
        print(json.dumps({"ok": False, "error": "not_a_file"}))
        return
    ext = src.suffix.lower()
    if ext not in SUPPORTED_EXTS:
        print(json.dumps({"ok": False, "error": "unsupported"}))
        return
    dims = probe_dimensions(src)
    if not dims:
        print(json.dumps({"ok": False, "error": "unreadable"}))
        return
    safe_id = "".join(c for c in item_id if c.isalnum() or c in ("-", "_"))
    if not safe_id:
        print(json.dumps({"ok": False, "error": "bad_id"}))
        return
    root = autosave_dir()
    images = ensure_dirs(root)
    rel = f"images/{safe_id}{ext}"
    dst = images / f"{safe_id}{ext}"
    shutil.copy2(src, dst)
    w, h = dims
    print(json.dumps({
        "ok": True,
        "rel": rel,
        "abs": str(dst),
        "w": w,
        "h": h,
        "name": src.name,
    }))


def cmd_paste_clipboard(base_id: str):
    wl_paste = shutil.which("wl-paste")
    if not wl_paste or not os.environ.get("WAYLAND_DISPLAY"):
        print(json.dumps({"ok": False, "reason": "no_wl_paste"}))
        return

    safe_base = "".join(c for c in base_id if c.isalnum() or c in ("-", "_"))
    if not safe_base:
        print(json.dumps({"ok": False, "reason": "bad_id"}))
        return

    try:
        listed = subprocess.run(
            [wl_paste, "--list-types"],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        )
    except Exception as exc:
        print(json.dumps({"ok": False, "reason": "error", "detail": str(exc)}))
        return

    if listed.returncode != 0:
        print(json.dumps({"ok": False, "reason": "empty", "detail": listed.stderr.strip()}))
        return

    offered = [line.strip() for line in listed.stdout.splitlines() if line.strip()]
    offered_lower = {t.lower(): t for t in offered}

    # 1. Raw image bytes on clipboard (e.g. Niri screenshot, browser Copy Image).
    chosen_mime = None
    chosen_ext = None
    for mime, ext in IMAGE_MIMES:
        if mime in offered_lower:
            chosen_mime = offered_lower[mime]
            chosen_ext = ext
            break

    if chosen_mime and chosen_ext:
        root = autosave_dir()
        images = ensure_dirs(root)
        rel = f"images/{safe_base}{chosen_ext}"
        dst = images / f"{safe_base}{chosen_ext}"
        tmp = images / f".{safe_base}{chosen_ext}.tmp"
        try:
            with tmp.open("wb") as out_fp:
                res = subprocess.run(
                    [wl_paste, "--no-newline", "--type", chosen_mime],
                    stdout=out_fp,
                    stderr=subprocess.PIPE,
                    timeout=5,
                    check=False,
                )
            if res.returncode != 0 or tmp.stat().st_size == 0:
                tmp.unlink(missing_ok=True)
                print(json.dumps({
                    "ok": False,
                    "reason": "error",
                    "detail": res.stderr.decode("utf-8", "replace").strip(),
                    "types": offered,
                }))
                return
            os.replace(tmp, dst)
        except Exception as exc:
            tmp.unlink(missing_ok=True)
            print(json.dumps({"ok": False, "reason": "error", "detail": str(exc), "types": offered}))
            return

        dims = probe_dimensions(dst)
        if not dims:
            dst.unlink(missing_ok=True)
            print(json.dumps({"ok": False, "reason": "unreadable", "types": offered}))
            return
        w, h = dims
        print(json.dumps({
            "ok": True,
            "kind": "image",
            "items": [{
                "id": safe_base,
                "rel": rel,
                "abs": str(dst),
                "w": w,
                "h": h,
                "name": f"{safe_base}{chosen_ext}",
            }],
        }))
        return

    # 2. Copied files from a file manager (text/uri-list or gnome-copied-files).
    for uri_mime in ("text/uri-list", "x-special/gnome-copied-files"):
        if uri_mime in offered_lower:
            try:
                res = subprocess.run(
                    [wl_paste, "--no-newline", "--type", offered_lower[uri_mime]],
                    capture_output=True,
                    text=True,
                    timeout=2,
                    check=False,
                )
            except Exception:
                continue
            if res.returncode == 0 and res.stdout:
                imported = []
                for idx, line in enumerate(res.stdout.splitlines()):
                    s = line.strip()
                    if not s or s.startswith("#"):
                        continue
                    if uri_mime == "x-special/gnome-copied-files" and idx == 0 and s in ("copy", "cut"):
                        continue
                    item = import_one_file(s, f"{safe_base}-{len(imported) + 1}")
                    if item:
                        imported.append(item)
                if imported:
                    print(json.dumps({"ok": True, "kind": "files", "items": imported}))
                    return

    # 3. Plain-text local file paths or file:// URIs.
    for txt_mime in ("text/plain;charset=utf-8", "text/plain", "utf8_string"):
        if txt_mime in offered_lower:
            try:
                res = subprocess.run(
                    [wl_paste, "--no-newline", "--type", offered_lower[txt_mime]],
                    capture_output=True,
                    text=True,
                    timeout=2,
                    check=False,
                )
            except Exception:
                continue
            if res.returncode == 0 and res.stdout:
                imported = []
                for line in res.stdout.splitlines():
                    s = line.strip()
                    if not s or s.startswith("#"):
                        continue
                    if s.startswith(("file://", "/", "~/")):
                        item = import_one_file(s, f"{safe_base}-{len(imported) + 1}")
                        if item:
                            imported.append(item)
                if imported:
                    print(json.dumps({"ok": True, "kind": "files", "items": imported}))
                    return

    print(json.dumps({"ok": False, "reason": "no_image", "types": offered}))


def cmd_delete_file(rel: str):
    root = autosave_dir().resolve()
    images = (root / "images").resolve()
    target = (root / rel).resolve()
    try:
        target.relative_to(images)
    except ValueError:
        print(json.dumps({"ok": False, "error": "outside_images"}))
        return
    try:
        target.unlink(missing_ok=True)
    except OSError as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return
    print(json.dumps({"ok": True}))


def main():
    if len(sys.argv) < 2:
        sys.exit(2)
    cmd = sys.argv[1]
    if cmd == "init":
        cmd_init()
    elif cmd == "save":
        cmd_save()
    elif cmd == "save-settings":
        cmd_save_settings()
    elif cmd == "probe" and len(sys.argv) >= 3:
        cmd_probe(sys.argv[2])
    elif cmd == "import-file" and len(sys.argv) >= 4:
        cmd_import_file(sys.argv[2], sys.argv[3])
    elif cmd == "paste-clipboard" and len(sys.argv) >= 3:
        cmd_paste_clipboard(sys.argv[2])
    elif cmd == "delete-file" and len(sys.argv) >= 3:
        cmd_delete_file(sys.argv[2])
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()

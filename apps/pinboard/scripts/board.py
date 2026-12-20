#!/usr/bin/env python3
"""Pinboard filesystem & image helper.

Handles per-window isolated session directories (in $XDG_RUNTIME_DIR,
deleted when the window switches boards or ends; see new_session_dir),
global preferences in $XDG_DATA_HOME/pinboard/settings.json (defaulting to
~/.local/share/pinboard/settings.json), lossless image copying into images/,
natural pixel dimension probing, and atomic board.json / .pin archive saves.

Subcommands:
  init [--defer-open]        Create a fresh empty session working dir and load
                             global settings; if PINBOARD_OPEN_FILE is set,
                             unpack that .pin into a fresh session dir (or, with
                             --defer-open, return pending_open_file immediately
                             so the UI can display a loading state first); if
                             PINBOARD_BOARD_DIR is set, use that dir instead.
                             First deletes the session dirs of windows no
                             longer running.
                             Print JSON {dir, board, settings, current_file, is_autosave}.
  save                       Read board.json JSON from stdin; write atomically
                             into the active working directory.
  save-settings              Read settings.json JSON from stdin; write globally.
  recents                    Print JSON {ok, items} of recently opened .pin files.
  recents-add <path.pin>     Record <path.pin> at the top of recents.json.
  recents-remove <path.pin>  Remove <path.pin> from recents.json.
  recents-clear              Clear all entries from recents.json.
  pack <dest.pin>            Read board.json JSON from stdin and write a
                             lossless .pin ZIP archive atomically.
  unpack <src.pin>           Unpack a .pin archive into a fresh session working
                             dir and print JSON {ok, dir, board, current_file}.
  drop-session <dir>         Delete <dir> if it is a session dir of the window
                             running this helper (its marker says so); print
                             JSON {ok}. Anything else is left alone.
  probe <path>               Print JSON {ok, w, h, name} for an image file.
  import-file <src> <id>     Losslessly copy <src> (path or file:// URI) into
                             images/<id>.<ext> and print JSON metadata.
  paste-clipboard <id>       Read Wayland clipboard via wl-paste into images/.
  copy-clipboard             Read JSON array of file paths from stdin and copy
                             image bytes (single image) or URI list via wl-copy.
  delete-file <rel_path>     Delete an image file inside <work_dir>/images/.

Optional environment variables:
  PINBOARD_BOARD_DIR         Explicit working directory instead of a fresh session dir.
  PINBOARD_OPEN_FILE         .pin file to unpack and load on startup.
"""

import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.parse
import zipfile
from pathlib import Path

VIDEO_EXTS = {
    ".mp4",
    ".webm",
    ".mkv",
    ".mov",
}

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
} | VIDEO_EXTS

# Already-compressed raster and video formats are stored uncompressed in .pin
# archives (instant, 100% bit-for-bit lossless); raw/vector formats use deflate.
ALREADY_COMPRESSED_EXTS = {
    ".png",
    ".jpg",
    ".jpeg",
    ".webp",
    ".gif",
    ".avif",
} | VIDEO_EXTS

PIN_MIMETYPE = "application/x-pinboard"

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


MAX_RECENTS = 20


def recents_file() -> Path:
    return config_root() / "recents.json"


def format_recent_dir(path: Path) -> str:
    parent = path.parent
    try:
        rel = parent.relative_to(Path.home())
    except ValueError:
        return str(parent)
    rel_s = rel.as_posix()
    return "~" if rel_s == "." else f"~/{rel_s}"


def read_recent_paths() -> list[str]:
    rp = recents_file()
    if not rp.is_file():
        return []
    try:
        raw = json.loads(rp.read_text(encoding="utf-8"))
    except Exception:
        return []
    items = raw.get("items") if isinstance(raw, dict) else (raw if isinstance(raw, list) else None)
    if not isinstance(items, list):
        return []
    seen: set[str] = set()
    out: list[str] = []
    for entry in items:
        if not isinstance(entry, str):
            continue
        s = entry.strip()
        if not s or not s.lower().endswith(".pin") or s in seen:
            continue
        seen.add(s)
        out.append(s)
        if len(out) >= MAX_RECENTS:
            break
    return out


def write_recent_paths(paths: list[str]):
    root = config_root()
    root.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".recents.json-", suffix=".tmp", dir=str(root))
    tmp = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fp:
            fp.write(json.dumps({"version": 1, "items": paths[:MAX_RECENTS]}, indent=2) + "\n")
        os.replace(tmp, recents_file())
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


def list_recents() -> list[dict]:
    out: list[dict] = []
    for raw in read_recent_paths():
        p = Path(raw)
        if p.suffix.lower() != ".pin" or not p.is_file():
            continue
        out.append({
            "path": str(p),
            "name": p.name,
            "dir": format_recent_dir(p),
        })
    return out


def record_recent(pin_path: Path) -> list[dict]:
    try:
        p = pin_path.expanduser().resolve()
    except OSError:
        return list_recents()
    if p.suffix.lower() != ".pin" or not p.is_file():
        return list_recents()
    p_str = str(p)
    existing = read_recent_paths()
    updated = [p_str] + [x for x in existing if x != p_str]
    updated = updated[:MAX_RECENTS]
    try:
        write_recent_paths(updated)
    except OSError:
        pass
    return list_recents()


def autosave_dir(override_arg: str | None = None) -> Path:
    if override_arg:
        return Path(override_arg).expanduser()
    override = os.environ.get("PINBOARD_BOARD_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return config_root() / "autosave"


# Session directories are temporary: one per board a Pinboard window has open,
# made by this helper and deleted by it. Each holds a marker naming the window
# that owns it: the pleamar process that runs the helper (its parent), by PID,
# start time and boot, so a reused PID is never taken for the owner. Only a
# directory directly in session_base(), named SESSION_PREFIX*, with a readable
# marker is ever deleted; anything else (PINBOARD_BOARD_DIR, autosave/, a
# session made before markers existed) is left alone.
SESSION_PREFIX = "pinboard-session-"
SESSION_MARKER = ".pinboard-session"


def session_base() -> Path:
    return Path(os.environ.get("XDG_RUNTIME_DIR", "").strip() or tempfile.gettempdir())


def boot_id() -> str:
    try:
        return Path("/proc/sys/kernel/random/boot_id").read_text(encoding="ascii").strip()
    except OSError:
        return ""


def task_state(path: str) -> tuple[str, int] | None:
    """A task's state letter (field 3) and start time in clock ticks since boot
    (field 22) from its /proc stat file, or None if it's gone."""
    try:
        stat = Path(path).read_text(encoding="utf-8", errors="replace")
        # The command name (field 2) may hold spaces and parentheses.
        fields = stat.rsplit(")", 1)[1].split()
        return fields[0], int(fields[19])
    except (OSError, IndexError, ValueError):
        return None


EXITED_STATES = ("Z", "X", "x")


def process_start(pid: int) -> int | None:
    """The process's start time in clock ticks since boot, or None if it's gone
    or has exited. An exited process stays a zombie until its parent reaps it,
    and its stat still shows its start time, so a zombie counts as exited. Only
    the whole process: a main thread that ended while other threads run also
    reads as a zombie, so then its other threads decide."""
    state = task_state(f"/proc/{pid}/stat")
    if state is None:
        return None
    if state[0] not in EXITED_STATES:
        return state[1]
    try:
        tids = os.listdir(f"/proc/{pid}/task")
    except OSError:
        return None
    for tid in tids:
        if tid == str(pid):
            continue
        task = task_state(f"/proc/{pid}/task/{tid}/stat")
        if task is not None and task[0] not in EXITED_STATES:
            return state[1]
    return None


def owner_of_helper() -> dict | None:
    """The window running this helper: pleamar runs it as a direct child."""
    pid = os.getppid()
    start = process_start(pid)
    if pid <= 1 or start is None:
        return None
    return {"pid": pid, "start": start, "boot": boot_id()}


def owner_alive(owner: dict) -> bool:
    if owner.get("boot") != boot_id():
        return False
    pid = owner.get("pid")
    return isinstance(pid, int) and pid > 1 and process_start(pid) == owner.get("start")


def is_session_path(path: Path) -> bool:
    """Whether `path` is where this helper puts session directories (whether
    or not it exists): directly in session_base(), named SESSION_PREFIX*."""
    try:
        return path.name.startswith(SESSION_PREFIX) and path.parent.resolve() == session_base().resolve()
    except OSError:
        return False


def read_session_owner(path: Path) -> dict | None:
    """The owner recorded in a Pinboard session directory, or None if `path`
    is not one (wrong place or name, a symlink, no readable marker)."""
    try:
        if not is_session_path(path) or path.is_symlink() or not path.is_dir():
            return None
        marker = path / SESSION_MARKER
        if marker.is_symlink() or not marker.is_file():
            return None
        owner = json.loads(marker.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    # The whole ownership record, or nothing: a marker without a start or boot
    # (or with the wrong types) can't tell a live window from a dead one, and
    # would read as dead, so such a session is left alone.
    if not isinstance(owner, dict):
        return None
    pid, start, boot = owner.get("pid"), owner.get("start"), owner.get("boot")
    if (not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1
            or not isinstance(start, int) or isinstance(start, bool) or start < 0
            or not isinstance(boot, str)):
        return None
    return owner


def same_owner(a: dict | None, b: dict | None) -> bool:
    if a is None or b is None:
        return False
    return all(a.get(k) == b.get(k) for k in ("pid", "start", "boot"))


def prune_sessions(only_owner: dict | None = None) -> list[str]:
    """Delete session directories whose owner is no longer running (only those
    of `only_owner`, if given). A live window's sessions are never touched."""
    removed = []
    try:
        entries = list(session_base().iterdir())
    except OSError:
        return removed
    for path in entries:
        if not path.name.startswith(SESSION_PREFIX):
            continue
        owner = read_session_owner(path)
        if owner is None or owner_alive(owner):
            continue
        if only_owner is not None and not same_owner(owner, only_owner):
            continue
        delete_session(path)
        removed.append(str(path))
    return removed


def delete_session(path: Path):
    """Delete a session directory. It is first renamed (keeping its prefix and
    marker), so a write still on its way to it finds its path gone and fails
    instead of landing in it while it's being deleted, which would leave the
    directory behind without its marker."""
    gone = path.with_name(f"{path.name}.dropped-{os.getpid()}")
    try:
        os.rename(path, gone)
    except FileNotFoundError:
        return
    except OSError:
        gone = path
    shutil.rmtree(gone, ignore_errors=True)


def wait_for_exit(pid: int, start: int):
    import select
    import time

    try:
        fd = os.pidfd_open(pid)
    except (AttributeError, OSError):
        fd = None
    if fd is None:
        while process_start(pid) == start:
            time.sleep(2)
        return
    try:
        # The PID may have been reused before the pidfd was opened.
        if process_start(pid) == start:
            poller = select.poll()
            poller.register(fd, select.POLLIN)
            poller.poll()
    finally:
        os.close(fd)
    # The pidfd is readable once the process has exited, and process_start
    # reads an exited process as gone; still, don't give up on its sessions
    # if /proc disagrees for a moment.
    for _ in range(50):
        if process_start(pid) != start:
            return
        time.sleep(0.1)


def start_session_reaper(owner: dict):
    """Start, once per window, a process that waits for the window to end and
    then deletes its session directories. pleamar ends what its logic started
    when it quits, with SIGKILL, so nothing it started can clean up on the way
    out; a process that has left pleamar's session is not ended. This catches
    every way a window ends, a crash or the Compositor closing it included.
    What it misses (the reaper killed with the whole cgroup, /tmp kept across a
    reboot) the next start prunes."""
    try:
        pid = os.fork()
    except OSError:
        return
    if pid > 0:
        os.waitpid(pid, 0)
        return
    try:
        # First child: leave pleamar's session and fork again, so the reaper is
        # nobody's child and outlives the window.
        os.setsid()
        if os.fork() > 0:
            os._exit(0)
        import socket

        # pleamar reads the helper's output until every copy of it is closed.
        devnull = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(devnull, fd)
        os.closerange(3, 1 << 16)
        os.chdir("/")
        # One reaper per window: an abstract socket name is released when its
        # holder dies, so it needs no file and can't be left behind.
        lock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        lock.bind(f"\0pinboard-reaper-{owner['boot']}-{owner['pid']}-{owner['start']}")
        wait_for_exit(owner["pid"], owner["start"])
        prune_sessions(only_owner=owner)
    except BaseException:
        pass
    os._exit(0)


def new_session_dir() -> Path:
    base = session_base()
    base.mkdir(parents=True, exist_ok=True)
    path = Path(tempfile.mkdtemp(prefix=SESSION_PREFIX, dir=str(base)))
    owner = owner_of_helper()
    if owner is not None:
        # Written whole, then renamed into place: a marker is never half there.
        tmp = path / (SESSION_MARKER + ".tmp")
        tmp.write_text(json.dumps(owner) + "\n", encoding="utf-8")
        os.replace(tmp, path / SESSION_MARKER)
        start_session_reaper(owner)
    return path


def drop_session_dir(raw: str) -> bool:
    """Delete a session directory of the window running this helper. Refuses
    anything else: another window's, one without a marker, not a session."""
    path = Path(raw).expanduser()
    if not path.is_absolute():
        return False
    owner = read_session_owner(path)
    if owner is None or not same_owner(owner, owner_of_helper()):
        return False
    delete_session(path)
    return not path.exists()


def resolve_board_items(root: Path, board: dict | None) -> dict | None:
    if isinstance(board, dict) and isinstance(board.get("items"), list):
        root_res = root.resolve()
        valid_items = []
        for it in board["items"]:
            if not isinstance(it, dict):
                continue
            rel = it.get("file")
            if not isinstance(rel, str) or not rel:
                continue
            abs_path = (root / rel).resolve()
            try:
                abs_path.relative_to(root_res)
            except ValueError:
                continue
            if not abs_path.is_file():
                continue
            it["abs"] = str(abs_path)
            ext = abs_path.suffix.lower()
            if ext in VIDEO_EXTS:
                it["is_video"] = True
                if not it.get("duration") or not it.get("fps"):
                    vmeta = probe_video(abs_path)
                    if vmeta:
                        if not it.get("duration"):
                            it["duration"] = vmeta["duration"]
                        if not it.get("fps"):
                            it["fps"] = vmeta["fps"]
            elif ext == ".webp":
                ameta = probe_animated_webp(abs_path)
                if ameta:
                    it["is_video"] = True
                    if not it.get("duration"):
                        it["duration"] = ameta["duration"]
                    if not it.get("fps"):
                        it["fps"] = ameta["fps"]
            valid_items.append(it)
        board["items"] = valid_items
    return board


def unpack_pin_archive(pin_path: Path) -> tuple[Path, dict]:
    if not pin_path.is_file():
        raise FileNotFoundError(f"not found: {pin_path}")
    dest = new_session_dir()
    # A board that fails to open leaves no session behind.
    try:
        images_dir = ensure_dirs(dest)
        board = extract_pin_archive(pin_path, dest, images_dir.resolve())
        if not isinstance(board, dict):
            raise ValueError("archive is missing board.json")
        resolve_board_items(dest, board)
        # Also persist the unpacked manifest inside the session dir for consistency.
        (dest / "board.json").write_text(json.dumps(board, indent=2) + "\n", encoding="utf-8")
    except BaseException:
        shutil.rmtree(dest, ignore_errors=True)
        raise
    return dest, board


def extract_pin_archive(pin_path: Path, dest: Path, images_res: Path):
    board = None
    with zipfile.ZipFile(pin_path, "r") as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            name = info.filename.replace("\\", "/").lstrip("/")
            if not name or ".." in Path(name).parts:
                continue
            if name == "board.json":
                board = json.loads(zf.read(info).decode("utf-8"))
            elif name.startswith("images/"):
                rel = Path(name)
                if len(rel.parts) != 2:
                    continue
                target = (dest / rel).resolve()
                try:
                    target.relative_to(images_res)
                except ValueError:
                    continue
                with zf.open(info, "r") as src_fp, target.open("wb") as dst_fp:
                    shutil.copyfileobj(src_fp, dst_fp)
    return board


def read_global_settings():
    sp = settings_file()
    if sp.is_file():
        try:
            return json.loads(sp.read_text(encoding="utf-8"))
        except Exception:
            return None
    return None


class SessionGone(Exception):
    """The session directory a command writes to was deleted (its board was
    replaced or its window ended) while the command was on its way."""


def ensure_dirs(root: Path) -> Path:
    images = root / "images"
    if not is_session_path(root):
        images.mkdir(parents=True, exist_ok=True)
        return images
    # Only board.py makes a session directory (new_session_dir), with its
    # marker. Never make a missing one here: a session dropped while a write
    # to it was on its way would come back without a marker, and nothing
    # would ever delete it. Writes under it never make parents either, so
    # they fail once it's gone (see main).
    try:
        images.mkdir(exist_ok=True)
    except FileNotFoundError:
        raise SessionGone(str(root)) from None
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


def _parse_fps(raw: str | None) -> float | None:
    if not raw or not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s or s in ("0/0", "N/A"):
        return None
    try:
        if "/" in s:
            num_s, den_s = s.split("/", 1)
            num, den = float(num_s), float(den_s)
            if den <= 0 or num <= 0:
                return None
            val = num / den
        else:
            val = float(s)
        if 1.0 <= val <= 240.0:
            return round(val, 4)
    except ValueError:
        return None
    return None


def probe_video(path: Path) -> dict | None:
    ffprobe = shutil.which("ffprobe")
    if not ffprobe:
        return None
    cmd = [
        ffprobe,
        "-v",
        "error",
        "-select_streams",
        "v:0",
        "-show_entries",
        "stream=width,height,avg_frame_rate,r_frame_rate,duration,side_data_list:stream_tags=rotate:format=duration",
        "-of",
        "json",
        str(path),
    ]
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=5, check=False)
    except Exception:
        return None
    if res.returncode != 0 or not res.stdout:
        return None
    try:
        info = json.loads(res.stdout)
    except Exception:
        return None
    streams = info.get("streams") or []
    if not streams or not isinstance(streams[0], dict):
        return None
    st = streams[0]
    try:
        w = int(st.get("width") or 0)
        h = int(st.get("height") or 0)
    except (TypeError, ValueError):
        return None
    if w <= 0 or h <= 0:
        return None

    # Honor 90/270 degree rotation metadata (common in mobile .mov/.mp4 clips).
    rotation = 0
    tags = st.get("tags")
    if isinstance(tags, dict) and "rotate" in tags:
        try:
            rotation = int(float(tags["rotate"]))
        except (TypeError, ValueError):
            pass
    if rotation == 0:
        for sd in st.get("side_data_list") or []:
            if isinstance(sd, dict) and "rotation" in sd:
                try:
                    rotation = int(float(sd["rotation"]))
                    break
                except (TypeError, ValueError):
                    pass
    if abs(rotation) % 180 == 90:
        w, h = h, w

    duration = 0.0
    for candidate in (st.get("duration"), (info.get("format") or {}).get("duration")):
        if candidate is not None and candidate != "N/A":
            try:
                d = float(candidate)
                if d > 0:
                    duration = round(d, 4)
                    break
            except (TypeError, ValueError):
                pass

    fps = _parse_fps(st.get("avg_frame_rate")) or _parse_fps(st.get("r_frame_rate")) or 30.0
    return {
        "w": w,
        "h": h,
        "duration": duration,
        "fps": fps,
        "is_video": True,
    }


def probe_animated_webp(path: Path) -> dict | None:
    """Detect animated WebP files by scanning RIFF VP8X/ANMF chunks.

    Returns video metadata {w, h, duration, fps, is_video: True} when the file
    has the VP8X animation flag set, at least 2 ANMF frames, and `ffmpeg` is
    available for decoding; otherwise returns None (static image).
    """
    if not shutil.which("ffmpeg"):
        return None
    try:
        file_size = path.stat().st_size
        with path.open("rb") as fp:
            header = fp.read(20)
            if len(header) < 20 or header[:4] != b"RIFF" or header[8:12] != b"WEBP":
                return None
            if header[12:16] != b"VP8X":
                return None
            vp8x_size = struct.unpack_from("<I", header, 16)[0]
            if vp8x_size < 10:
                return None
            vp8x = fp.read(10)
            if len(vp8x) < 10:
                return None
            flags = vp8x[0]
            if not (flags & 0x02):
                return None
            w = 1 + int.from_bytes(vp8x[4:7], "little")
            h = 1 + int.from_bytes(vp8x[7:10], "little")
            if w <= 0 or h <= 0:
                return None

            extra_vp8x = (vp8x_size - 10) + (vp8x_size & 1)
            if extra_vp8x > 0:
                fp.seek(extra_vp8x, os.SEEK_CUR)

            frames = 0
            total_ms = 0
            while fp.tell() + 8 <= file_size:
                ch = fp.read(8)
                if len(ch) < 8:
                    break
                fourcc = ch[:4]
                chunk_size = struct.unpack_from("<I", ch, 4)[0]
                padded = chunk_size + (chunk_size & 1)
                if fourcc == b"ANMF" and chunk_size >= 16:
                    anmf = fp.read(16)
                    if len(anmf) < 16:
                        break
                    dur_ms = int.from_bytes(anmf[12:15], "little")
                    frames += 1
                    total_ms += dur_ms
                    skip = padded - 16
                else:
                    skip = padded
                if skip > 0:
                    next_pos = fp.tell() + skip
                    if next_pos > file_size:
                        break
                    fp.seek(next_pos)
    except OSError:
        return None

    if frames <= 1:
        return None

    if total_ms > 0:
        duration = round(total_ms / 1000.0, 4)
        raw_fps = frames / (total_ms / 1000.0)
        fps = round(max(1.0, min(240.0, raw_fps)), 4)
    else:
        fps = 10.0
        duration = round(frames / fps, 4)

    return {
        "w": w,
        "h": h,
        "duration": duration,
        "fps": fps,
        "is_video": True,
    }


def probe_media(path: Path) -> dict | None:
    ext = path.suffix.lower()
    if ext in VIDEO_EXTS:
        return probe_video(path)
    if ext == ".webp":
        ameta = probe_animated_webp(path)
        if ameta is not None:
            return ameta
    dims = probe_dimensions(path)
    if not dims:
        return None
    w, h = dims
    return {"w": w, "h": h, "is_video": False}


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


def cmd_init(defer_open: bool = False):
    # Sessions of windows that ended without their reaper (see
    # start_session_reaper); a running window's are left alone.
    prune_sessions()
    settings = read_global_settings()
    open_env = os.environ.get("PINBOARD_OPEN_FILE", "").strip()
    if open_env:
        pin_path = Path(open_env).expanduser().resolve()
        if defer_open:
            # Return global settings and the pending file path immediately so
            # the UI can render the loading overlay with the user's theme
            # before unpacking the archive asynchronously.
            root = new_session_dir()
            ensure_dirs(root)
            print(json.dumps({
                "dir": str(root),
                "board": None,
                "settings": settings,
                "recents": list_recents(),
                "current_file": None,
                "is_autosave": False,
                "pending_open_file": str(pin_path),
                "pending_open_name": pin_path.name,
            }))
            return
        try:
            root, board = unpack_pin_archive(pin_path)
            recents = record_recent(pin_path)
            print(json.dumps({
                "dir": str(root),
                "board": board,
                "settings": settings,
                "recents": recents,
                "current_file": str(pin_path),
                "is_autosave": False,
            }))
            return
        except Exception as exc:
            # Fall back to an empty session dir and report the open error.
            root = new_session_dir()
            ensure_dirs(root)
            print(json.dumps({
                "dir": str(root),
                "board": None,
                "settings": settings,
                "recents": list_recents(),
                "current_file": None,
                "is_autosave": False,
                "open_error": str(exc),
            }))
            return

    override = os.environ.get("PINBOARD_BOARD_DIR", "").strip()
    if override:
        root = Path(override).expanduser()
        ensure_dirs(root)
        board_path = root / "board.json"
        board = None
        if board_path.is_file():
            try:
                board = json.loads(board_path.read_text(encoding="utf-8"))
            except Exception:
                board = None
        resolve_board_items(root, board)
        print(json.dumps({
            "dir": str(root),
            "board": board,
            "settings": settings,
            "recents": list_recents(),
            "current_file": None,
            "is_autosave": False,
        }))
        return

    # Fresh window without a .pin file always starts as a clean blank canvas
    # in its own isolated session directory (preserving global settings only).
    root = new_session_dir()
    ensure_dirs(root)
    print(json.dumps({
        "dir": str(root),
        "board": None,
        "settings": settings,
        "recents": list_recents(),
        "current_file": None,
        "is_autosave": False,
    }))


def cmd_save(work_dir: str | None = None):
    root = autosave_dir(work_dir)
    ensure_dirs(root)
    raw = sys.stdin.read()
    data = json.loads(raw)
    board_path = root / "board.json"
    tmp_path = root / ".board.json.tmp"
    tmp_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp_path, board_path)
    print(json.dumps({"ok": True}))


def cmd_pack(dest_raw: str, work_dir: str | None = None):
    dest = Path(dest_raw).expanduser()
    if dest.suffix.lower() != ".pin":
        dest = dest.with_name(dest.name + ".pin")
    dest = dest.resolve()
    dest.parent.mkdir(parents=True, exist_ok=True)

    root = autosave_dir(work_dir).resolve()
    raw = sys.stdin.read()
    data = json.loads(raw)
    if not isinstance(data, dict):
        print(json.dumps({"ok": False, "error": "invalid_board"}))
        return

    # Write archive atomically beside destination, then replace.
    fd, tmp_name = tempfile.mkstemp(prefix=".pinboard-pack-", suffix=".tmp", dir=str(dest.parent))
    os.close(fd)
    tmp_path = Path(tmp_name)
    try:
        with zipfile.ZipFile(tmp_path, "w") as zf:
            # 1. Uncompressed mimetype first (ODF/EPUB/ORA magic convention).
            zi_mime = zipfile.ZipInfo("mimetype")
            zi_mime.compress_type = zipfile.ZIP_STORED
            zf.writestr(zi_mime, PIN_MIMETYPE.encode("ascii"))

            # 2. Deflate-compressed board.json manifest.
            board_bytes = (json.dumps(data, indent=2) + "\n").encode("utf-8")
            zf.writestr("board.json", board_bytes, compress_type=zipfile.ZIP_DEFLATED)

            # 3. Referenced images (stored uncompressed if already compressed).
            seen: set[str] = set()
            for it in data.get("items") or []:
                if not isinstance(it, dict):
                    continue
                rel = it.get("file")
                if not isinstance(rel, str) or not rel or rel in seen:
                    continue
                seen.add(rel)
                src = (root / rel).resolve()
                try:
                    src.relative_to(root)
                except ValueError:
                    continue
                if not src.is_file():
                    continue
                comp = (
                    zipfile.ZIP_STORED
                    if src.suffix.lower() in ALREADY_COMPRESSED_EXTS
                    else zipfile.ZIP_DEFLATED
                )
                zf.write(src, arcname=rel, compress_type=comp)

        os.replace(tmp_path, dest)
    except Exception as exc:
        tmp_path.unlink(missing_ok=True)
        print(json.dumps({"ok": False, "error": str(exc)}))
        return

    recents = record_recent(dest)
    print(json.dumps({"ok": True, "path": str(dest), "name": dest.name, "recents": recents}))


def cmd_clone_session(work_dir: str | None = None):
    """Clone the current board dir into an isolated session dir so subsequent
    edits to a newly saved .pin file never mutate autosave/."""
    src = autosave_dir(work_dir).resolve()
    dst = new_session_dir()
    dst_images = ensure_dirs(dst)
    src_images = src / "images"
    if src_images.is_dir():
        for f in src_images.iterdir():
            if f.is_file():
                shutil.copy2(f, dst_images / f.name)
    src_board = src / "board.json"
    if src_board.is_file():
        shutil.copy2(src_board, dst / "board.json")
    print(json.dumps({"ok": True, "dir": str(dst)}))


def cmd_drop_session(raw: str):
    print(json.dumps({"ok": drop_session_dir(raw)}))


def cmd_unpack(src_raw: str):
    src = normalize_source_path(src_raw)
    if src is None:
        src = Path(src_raw).expanduser()
    src = src.resolve()
    try:
        root, board = unpack_pin_archive(src)
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return
    recents = record_recent(src)
    print(json.dumps({
        "ok": True,
        "dir": str(root),
        "board": board,
        "current_file": str(src),
        "name": src.name,
        "recents": recents,
    }))


def cmd_recents():
    print(json.dumps({"ok": True, "items": list_recents()}))


def cmd_recents_add(src_raw: str):
    src = normalize_source_path(src_raw)
    if src is None:
        src = Path(src_raw).expanduser()
    items = record_recent(src)
    print(json.dumps({"ok": True, "items": items}))


def cmd_recents_remove(src_raw: str):
    raw_clean = src_raw.strip()
    targets = {raw_clean}
    try:
        targets.add(str(Path(raw_clean).expanduser().resolve()))
    except OSError:
        pass
    existing = read_recent_paths()
    updated = [x for x in existing if x not in targets]
    try:
        write_recent_paths(updated)
    except OSError:
        pass
    print(json.dumps({"ok": True, "items": list_recents()}))


def cmd_recents_clear():
    try:
        write_recent_paths([])
    except OSError:
        pass
    print(json.dumps({"ok": True, "items": []}))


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
    meta = probe_media(p)
    if not meta:
        print(json.dumps({"ok": False, "error": "unreadable"}))
        return
    out = {"ok": True, "w": meta["w"], "h": meta["h"], "name": p.name}
    if meta.get("is_video"):
        out["is_video"] = True
        out["duration"] = meta.get("duration", 0.0)
        out["fps"] = meta.get("fps", 30.0)
    print(json.dumps(out))


def import_one_file(raw_src: str, item_id: str, work_dir: str | None = None) -> dict | None:
    src = normalize_source_path(raw_src)
    if src is None:
        return None
    ext = src.suffix.lower()
    if ext not in SUPPORTED_EXTS:
        return None
    meta = probe_media(src)
    if not meta:
        return None
    safe_id = "".join(c for c in item_id if c.isalnum() or c in ("-", "_"))
    if not safe_id:
        return None
    root = autosave_dir(work_dir)
    images = ensure_dirs(root)
    rel = f"images/{safe_id}{ext}"
    dst = images / f"{safe_id}{ext}"
    shutil.copy2(src, dst)
    out = {
        "id": safe_id,
        "rel": rel,
        "abs": str(dst),
        "w": meta["w"],
        "h": meta["h"],
        "name": src.name,
    }
    if meta.get("is_video"):
        out["is_video"] = True
        out["duration"] = meta.get("duration", 0.0)
        out["fps"] = meta.get("fps", 30.0)
    return out


def cmd_import_file(raw_src: str, item_id: str, work_dir: str | None = None):
    src = normalize_source_path(raw_src)
    if src is None:
        print(json.dumps({"ok": False, "error": "not_a_file"}))
        return
    ext = src.suffix.lower()
    if ext not in SUPPORTED_EXTS:
        print(json.dumps({"ok": False, "error": "unsupported"}))
        return
    meta = probe_media(src)
    if not meta:
        print(json.dumps({"ok": False, "error": "unreadable"}))
        return
    safe_id = "".join(c for c in item_id if c.isalnum() or c in ("-", "_"))
    if not safe_id:
        print(json.dumps({"ok": False, "error": "bad_id"}))
        return
    root = autosave_dir(work_dir)
    images = ensure_dirs(root)
    rel = f"images/{safe_id}{ext}"
    dst = images / f"{safe_id}{ext}"
    shutil.copy2(src, dst)
    out = {
        "ok": True,
        "rel": rel,
        "abs": str(dst),
        "w": meta["w"],
        "h": meta["h"],
        "name": src.name,
    }
    if meta.get("is_video"):
        out["is_video"] = True
        out["duration"] = meta.get("duration", 0.0)
        out["fps"] = meta.get("fps", 30.0)
    print(json.dumps(out))


def cmd_paste_clipboard(base_id: str, work_dir: str | None = None):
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
        root = autosave_dir(work_dir)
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

        meta = probe_media(dst)
        if not meta:
            dst.unlink(missing_ok=True)
            print(json.dumps({"ok": False, "reason": "unreadable", "types": offered}))
            return
        item = {
            "id": safe_base,
            "rel": rel,
            "abs": str(dst),
            "w": meta["w"],
            "h": meta["h"],
            "name": f"{safe_base}{chosen_ext}",
        }
        if meta.get("is_video"):
            item["is_video"] = True
            item["duration"] = meta.get("duration", 0.0)
            item["fps"] = meta.get("fps", 30.0)
        print(json.dumps({
            "ok": True,
            "kind": "video" if meta.get("is_video") else "image",
            "items": [item],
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
                    item = import_one_file(s, f"{safe_base}-{len(imported) + 1}", work_dir)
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
                        item = import_one_file(s, f"{safe_base}-{len(imported) + 1}", work_dir)
                        if item:
                            imported.append(item)
                if imported:
                    print(json.dumps({"ok": True, "kind": "files", "items": imported}))
                    return

    print(json.dumps({"ok": False, "reason": "no_image", "types": offered}))


EXT_TO_IMAGE_MIME = {
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".webp": "image/webp",
    ".gif": "image/gif",
    ".bmp": "image/bmp",
    ".tif": "image/tiff",
    ".tiff": "image/tiff",
    ".avif": "image/avif",
    ".svg": "image/svg+xml",
}


def cmd_copy_clipboard():
    wl_copy = shutil.which("wl-copy")
    if not wl_copy or not os.environ.get("WAYLAND_DISPLAY"):
        print(json.dumps({"ok": False, "reason": "no_wl_copy"}))
        return

    raw = sys.stdin.read().strip()
    try:
        paths = json.loads(raw) if raw else []
    except Exception as exc:
        print(json.dumps({"ok": False, "reason": "bad_json", "detail": str(exc)}))
        return

    if not isinstance(paths, list):
        print(json.dumps({"ok": False, "reason": "bad_input"}))
        return

    valid: list[Path] = []
    for p in paths:
        if isinstance(p, str) and p.strip():
            path = Path(p).expanduser()
            if path.is_file():
                valid.append(path)

    if not valid:
        print(json.dumps({"ok": False, "reason": "no_files"}))
        return

    try:
        if len(valid) == 1 and valid[0].suffix.lower() in EXT_TO_IMAGE_MIME:
            mime = EXT_TO_IMAGE_MIME[valid[0].suffix.lower()]
            with valid[0].open("rb") as fp:
                res = subprocess.run(
                    [wl_copy, "--type", mime],
                    stdin=fp,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=3,
                    check=False,
                )
            if res.returncode != 0:
                print(json.dumps({"ok": False, "reason": "wl_copy_failed"}))
                return
            print(json.dumps({"ok": True, "count": 1, "mode": "image", "mime": mime}))
            return

        uri_list = "\r\n".join(p.resolve().as_uri() for p in valid) + "\r\n"
        res = subprocess.run(
            [wl_copy, "--type", "text/uri-list"],
            input=uri_list.encode("utf-8"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
            check=False,
        )
        if res.returncode != 0:
            print(json.dumps({"ok": False, "reason": "wl_copy_failed"}))
            return
        print(json.dumps({"ok": True, "count": len(valid), "mode": "uris"}))
    except Exception as exc:
        print(json.dumps({"ok": False, "reason": "error", "detail": str(exc)}))


def cmd_delete_file(rel: str, work_dir: str | None = None):
    root = autosave_dir(work_dir).resolve()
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
    args = sys.argv[1:]
    work_dir = None
    if len(args) >= 2 and args[0] == "--dir":
        work_dir = args[1]
        args = args[2:]
    if not args:
        sys.exit(2)
    try:
        run_command(args, work_dir)
    except (SessionGone, FileNotFoundError):
        # A write to a session dropped under it: fail without a traceback.
        # Other missing files are real errors.
        root = autosave_dir(work_dir)
        if not is_session_path(root) or root.is_dir():
            raise
        print(json.dumps({"ok": False, "error": "session_gone"}))
        sys.exit(1)


def run_command(args: list[str], work_dir: str | None):
    cmd = args[0]
    if cmd == "init":
        cmd_init(defer_open=("--defer-open" in args[1:]))
    elif cmd == "save":
        cmd_save(work_dir)
    elif cmd == "save-settings":
        cmd_save_settings()
    elif cmd == "recents":
        cmd_recents()
    elif cmd == "recents-add" and len(args) >= 2:
        cmd_recents_add(args[1])
    elif cmd == "recents-remove" and len(args) >= 2:
        cmd_recents_remove(args[1])
    elif cmd == "recents-clear":
        cmd_recents_clear()
    elif cmd == "pack" and len(args) >= 2:
        cmd_pack(args[1], work_dir)
    elif cmd == "clone-session":
        cmd_clone_session(work_dir)
    elif cmd == "unpack" and len(args) >= 2:
        cmd_unpack(args[1])
    elif cmd == "drop-session" and len(args) >= 2:
        cmd_drop_session(args[1])
    elif cmd == "probe" and len(args) >= 2:
        cmd_probe(args[1])
    elif cmd == "import-file" and len(args) >= 3:
        cmd_import_file(args[1], args[2], work_dir)
    elif cmd == "paste-clipboard" and len(args) >= 2:
        cmd_paste_clipboard(args[1], work_dir)
    elif cmd == "copy-clipboard":
        cmd_copy_clipboard()
    elif cmd == "delete-file" and len(args) >= 2:
        cmd_delete_file(args[1], work_dir)
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()

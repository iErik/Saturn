#!/usr/bin/env python3
"""Pinboard video frame feeder & lazy thumbnail extractor.

Spawns `ffmpeg` without audio/subtitles (`-an -sn -dn`), optionally capping
decode height while keeping aspect ratio intact:

  play <path> <start_sec> [max_h] [speed]
      Streams real-time looping MJPEG frames to stdout at `speed` (0.25..4.0).
      When `start_sec` > 0, plays once from `start_sec` to EOF and then loops
      continuously from 0.

  still <path> <pos_sec> [max_h]
      Extracts a single exact frame at `pos_sec` and writes it as a single
      Pleamar `PLMS` framed JPEG message, then exits cleanly (0% idle CPU).

  thumbs <path> <start_frame> <count> <fps> [total_frames]
      Lazily extracts a small chunk of consecutive 160px-wide JPEG thumbnails
      into a session cache directory ($XDG_RUNTIME_DIR/pinboard-thumbs/<key>/)
      using a single fast `ffmpeg` pass and prints JSON mapping frame numbers
      to cached file paths. Already-cached chunks return immediately.

  drop-thumbs <dir> (--all | frame...)
      Deletes the named frames' thumbnails from a video's thumbnail directory
      (one that `thumbs` printed), or with `--all` the whole directory. With
      neither, it deletes nothing. Anything outside
      $XDG_RUNTIME_DIR/pinboard-thumbs/ is left alone.

  export <path> <pos_sec> <dest_png>
      Extracts a single exact frame at full native resolution as a lossless
      PNG to `dest_png` and prints JSON with its natural width and height.

  copy-frame <path> <pos_sec>
      Extracts a single exact frame at full native resolution as a lossless
      PNG and copies it to the Wayland clipboard via `wl-copy --type image/png`.
"""

import hashlib
import json
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DEFAULT_MAX_H = 1080
THUMB_WIDTH = 160


def stream_pid_file(key: str) -> Path | None:
    safe = "".join(ch for ch in key if ch.isalnum() or ch in ("_", "-"))
    if not safe:
        return None
    runtime = os.environ.get("XDG_RUNTIME_DIR", "").strip()
    base = Path(runtime) if runtime and os.path.isdir(runtime) else Path(tempfile.gettempdir())
    out = base / "pinboard-streams"
    out.mkdir(parents=True, exist_ok=True)
    return out / f"{safe}.pid"


def register_stream_pid(key: str) -> None:
    pf = stream_pid_file(key)
    if pf is None:
        return
    try:
        pf.write_text(f"{os.getpid()}\n", encoding="utf-8")
    except OSError:
        pass


def stop_stream_pid(key: str) -> None:
    pf = stream_pid_file(key)
    if pf is None:
        return
    try:
        raw = pf.read_text(encoding="utf-8").strip()
    except OSError:
        return
    try:
        pf.unlink()
    except OSError:
        pass
    try:
        pid = int(raw)
    except ValueError:
        return
    if pid <= 1 or pid == os.getpid():
        return
    # Verify the target is still our feeder/ffmpeg process before signalling.
    try:
        cmdline = Path(f"/proc/{pid}/cmdline").read_bytes()
    except OSError:
        return
    if b"ffmpeg" not in cmdline and b"video_feed.py" not in cmdline:
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        pass


def is_nonseekable_anim(path: str) -> bool:
    """Return True for animated image containers whose FFmpeg demuxer does not
    support input-side seeking (-ss before -i), -sseof, or -stream_loop -1."""
    return Path(path).suffix.lower() == ".webp"


def webp_last_frame_sec(path: str) -> float | None:
    """Return the start timestamp (in seconds) of the final ANMF frame in an
    animated WebP file, or None if unavailable."""
    p = Path(path)
    try:
        file_size = p.stat().st_size
        with p.open("rb") as fp:
            header = fp.read(20)
            if len(header) < 20 or header[:4] != b"RIFF" or header[8:12] != b"WEBP":
                return None
            if header[12:16] != b"VP8X":
                return None
            vp8x_size = struct.unpack_from("<I", header, 16)[0]
            if vp8x_size < 10:
                return None
            vp8x = fp.read(10)
            if len(vp8x) < 10 or not (vp8x[0] & 0x02):
                return None
            extra = (vp8x_size - 10) + (vp8x_size & 1)
            if extra > 0:
                fp.seek(extra, os.SEEK_CUR)

            frames = 0
            total_ms = 0
            last_dur_ms = 0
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
                    last_dur_ms = int.from_bytes(anmf[12:15], "little")
                    frames += 1
                    total_ms += last_dur_ms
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
    if frames <= 0:
        return None
    return max(0.0, (total_ms - last_dur_ms) / 1000.0)


def build_vf(max_h: int) -> str:
    if max_h > 0:
        # Cap decode height to max_h (keeping aspect ratio, even dimensions) and
        # normalize pixel format so 10-bit / alpha / ProRes clips encode cleanly.
        return f"scale=-2:'min(ih,{max_h})',format=yuvj420p"
    return "scale=trunc(iw/2)*2:trunc(ih/2)*2,format=yuvj420p"


def run_play_nonseekable(path: str, start_sec: float, max_h: int, speed: float) -> None:
    """Loop playback for animated WebP using filter-graph trim + realtime pacing
    and clean per-loop ffmpeg restarts (since webp_anim rejects input seek and
    -stream_loop -1)."""
    base_vf = build_vf(max_h)
    rate = max(0.25, min(4.0, speed))
    rate_str = f"{rate:g}"
    realtime = f"realtime=speed={rate_str}:limit=10"

    active: list[subprocess.Popen | None] = [None]
    stopping = False

    def _forward_stop(_signum, _frame):
        nonlocal stopping
        stopping = True
        p = active[0]
        if p is not None and p.poll() is None:
            try:
                p.terminate()
            except OSError:
                pass
        sys.exit(0)

    signal.signal(signal.SIGTERM, _forward_stop)
    signal.signal(signal.SIGINT, _forward_stop)
    signal.signal(signal.SIGPIPE, _forward_stop)

    def _run_pass(vf_expr: str) -> tuple[int, float]:
        cmd = [
            "ffmpeg",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            path,
            "-an",
            "-sn",
            "-dn",
            "-vf",
            vf_expr,
            "-f",
            "mjpeg",
            "-q:v",
            "4",
            "-",
        ]
        t0 = time.monotonic()
        proc = subprocess.Popen(cmd, stdout=sys.stdout.buffer)
        active[0] = proc
        try:
            rc = proc.wait()
        finally:
            active[0] = None
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    proc.kill()
        return rc, time.monotonic() - t0

    if start_sec > 0.02:
        first_vf = f"trim=start={start_sec:.6f},setpts=PTS-STARTPTS,{base_vf},{realtime}"
        rc, _ = _run_pass(first_vf)
        if stopping or rc != 0 or sys.stdout.closed:
            return

    loop_vf = f"{base_vf},{realtime}"
    fast_passes = 0
    while not stopping:
        rc, elapsed = _run_pass(loop_vf)
        if stopping or rc != 0 or sys.stdout.closed:
            return
        if elapsed < 0.02:
            fast_passes += 1
            if fast_passes >= 3:
                return
        else:
            fast_passes = 0


def run_play(path: str, start_sec: float, max_h: int, speed: float, pid_key: str = "") -> None:
    if pid_key:
        register_stream_pid(pid_key)
    if is_nonseekable_anim(path):
        run_play_nonseekable(path, start_sec, max_h, speed)
        return

    vf = build_vf(max_h)
    rate = max(0.25, min(4.0, speed))
    rate_str = f"{rate:g}"
    loop_cmd = [
        "ffmpeg",
        "-hide_banner",
        "-loglevel",
        "error",
        "-stream_loop",
        "-1",
        "-readrate",
        rate_str,
        "-i",
        path,
        "-an",
        "-sn",
        "-dn",
        "-vf",
        vf,
        "-f",
        "mjpeg",
        "-q:v",
        "4",
        "-",
    ]

    if start_sec <= 0.02:
        os.execvp("ffmpeg", loop_cmd)

    # First pass from start_sec to EOF, then exec into seamless looping from 0.
    first_cmd = [
        "ffmpeg",
        "-hide_banner",
        "-loglevel",
        "error",
        "-readrate",
        rate_str,
        "-ss",
        f"{start_sec:.6f}",
        "-i",
        path,
        "-an",
        "-sn",
        "-dn",
        "-vf",
        vf,
        "-f",
        "mjpeg",
        "-q:v",
        "4",
        "-",
    ]

    proc = subprocess.Popen(first_cmd, stdout=sys.stdout.buffer)

    def _forward_stop(_signum, _frame):
        try:
            proc.terminate()
        except OSError:
            pass
        sys.exit(0)

    signal.signal(signal.SIGTERM, _forward_stop)
    signal.signal(signal.SIGINT, _forward_stop)
    signal.signal(signal.SIGPIPE, _forward_stop)

    try:
        rc = proc.wait()
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                proc.kill()

    if rc != 0 and sys.stdout.closed:
        return

    os.execvp("ffmpeg", loop_cmd)


def extract_frame(
    path: str,
    seek_args: list[str],
    vf: str,
    output_seek_args: list[str] | None = None,
) -> bytes:
    cmd = [
        "ffmpeg",
        "-hide_banner",
        "-loglevel",
        "error",
        *seek_args,
        "-i",
        path,
        *(output_seek_args or []),
        "-frames:v",
        "1",
        "-an",
        "-sn",
        "-dn",
        "-vf",
        vf,
        "-f",
        "mjpeg",
        "-q:v",
        "3",
        "-",
    ]
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    if res.returncode == 0 and len(res.stdout) >= 4 and res.stdout[:2] == b"\xff\xd8":
        return res.stdout
    return b""


def run_still(path: str, pos_sec: float, max_h: int, stop_key: str = "") -> None:
    if stop_key:
        stop_stream_pid(stop_key)
    vf = build_vf(max_h)
    pos = max(0.0, pos_sec)

    if is_nonseekable_anim(path):
        out_seek = ["-ss", f"{pos:.6f}"] if pos > 0.0 else []
        jpeg = extract_frame(path, [], vf, out_seek)
        if not jpeg and pos > 0.0:
            last_sec = webp_last_frame_sec(path)
            if last_sec is not None:
                jpeg = extract_frame(path, [], vf, ["-ss", f"{last_sec:.6f}"])
        if not jpeg:
            jpeg = extract_frame(path, [], vf)
    else:
        jpeg = extract_frame(path, ["-ss", f"{pos:.6f}"], vf)
        if not jpeg and pos > 0.0:
            # Near or at EOF: grab the final decodable frame instead of emitting nothing.
            jpeg = extract_frame(path, ["-sseof", "-0.1"], vf)
        if not jpeg:
            jpeg = extract_frame(path, ["-ss", "0"], vf)
    if not jpeg:
        sys.exit(1)

    header = struct.pack("<IBIIQ", len(jpeg), ord("J"), 0, 0, 0)
    out = sys.stdout.buffer
    out.write(b"PLMS")
    out.write(header)
    out.write(jpeg)
    out.flush()


def thumbs_root() -> Path:
    runtime = os.environ.get("XDG_RUNTIME_DIR", "").strip()
    base = Path(runtime) if runtime and os.path.isdir(runtime) else Path(tempfile.gettempdir())
    return base / "pinboard-thumbs"


def thumb_cache_dir(path: str) -> Path:
    p = Path(path)
    try:
        st = p.stat()
        key_src = f"{p.resolve()}|{st.st_size}|{st.st_mtime_ns}"
    except OSError:
        key_src = str(p)
    digest = hashlib.sha1(key_src.encode("utf-8")).hexdigest()[:14]
    out = thumbs_root() / digest
    out.mkdir(parents=True, exist_ok=True)
    return out


def run_drop_thumbs(dir_raw: str, frames: list[str]) -> None:
    target = Path(dir_raw)
    root = thumbs_root().resolve()
    try:
        if target.is_symlink() or target.resolve().parent != root:
            return
    except OSError:
        return
    if frames == ["--all"]:
        shutil.rmtree(target, ignore_errors=True)
        return
    for raw in frames:
        try:
            f = int(raw)
        except ValueError:
            continue
        if f >= 0:
            (target / f"f_{f:06d}.jpg").unlink(missing_ok=True)


def run_thumbs(path: str, start_frame: int, count: int, fps: float, total_frames: int) -> None:
    if not os.path.isfile(path):
        print(json.dumps({"ok": False, "error": "missing"}))
        return

    fps = max(1.0, min(240.0, fps))
    start = max(0, start_frame)
    count = max(1, min(64, count))
    if total_frames > 0:
        if start >= total_frames:
            print(json.dumps({"ok": True, "start": start, "files": {}}))
            return
        count = min(count, total_frames - start)

    cache = thumb_cache_dir(path)
    wanted = list(range(start, start + count))
    missing = [f for f in wanted if not (cache / f"f_{f:06d}.jpg").is_file()]

    if missing:
        req_start = missing[0]
        req_count = missing[-1] - req_start + 1
        start_sec = req_start / fps
        tmp_dir = Path(tempfile.mkdtemp(prefix=".chunk-", dir=str(cache)))
        try:
            seek_pair = ["-ss", f"{start_sec:.6f}"]
            nonseek = is_nonseekable_anim(path)
            cmd = [
                "ffmpeg",
                "-hide_banner",
                "-loglevel",
                "error",
                *([] if nonseek else seek_pair),
                "-i",
                path,
                *(seek_pair if nonseek and start_sec > 0.0 else []),
                "-frames:v",
                str(req_count),
                "-an",
                "-sn",
                "-dn",
                "-vf",
                f"scale={THUMB_WIDTH}:-2,format=yuvj420p",
                "-q:v",
                "7",
                "-start_number",
                str(req_start),
                str(tmp_dir / "f_%06d.jpg"),
            ]
            subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
            for jpg in tmp_dir.glob("f_*.jpg"):
                if jpg.stat().st_size > 0:
                    os.replace(jpg, cache / jpg.name)
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)

    files: dict[str, str] = {}
    for f in wanted:
        fp = cache / f"f_{f:06d}.jpg"
        if fp.is_file():
            files[str(f)] = str(fp)

    print(json.dumps({"ok": True, "dir": str(cache), "start": start, "files": files}))


def _extract_png_attempt(
    path: str,
    seek_args: list[str],
    output_seek_args: list[str] | None = None,
) -> bytes:
    cmd = [
        "ffmpeg",
        "-hide_banner",
        "-loglevel",
        "error",
        *seek_args,
        "-i",
        path,
        *(output_seek_args or []),
        "-frames:v",
        "1",
        "-an",
        "-sn",
        "-dn",
        "-f",
        "image2pipe",
        "-vcodec",
        "png",
        "-",
    ]
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    if res.returncode == 0 and len(res.stdout) >= 24 and res.stdout[:8] == b"\x89PNG\r\n\x1a\n":
        return res.stdout
    return b""


def extract_png_frame(path: str, pos_sec: float) -> tuple[bytes, int, int]:
    """Extract a single frame at full native resolution as lossless PNG bytes."""
    pos = max(0.0, pos_sec)
    if is_nonseekable_anim(path):
        out_seek = ["-ss", f"{pos:.6f}"] if pos > 0.0 else []
        png = _extract_png_attempt(path, [], out_seek)
        if not png and pos > 0.0:
            last_sec = webp_last_frame_sec(path)
            if last_sec is not None:
                png = _extract_png_attempt(path, [], ["-ss", f"{last_sec:.6f}"])
        if not png:
            png = _extract_png_attempt(path, [])
    else:
        png = _extract_png_attempt(path, ["-ss", f"{pos:.6f}"])
        if not png and pos > 0.0:
            png = _extract_png_attempt(path, ["-sseof", "-0.1"])
        if not png:
            png = _extract_png_attempt(path, ["-ss", "0"])
    if not png or len(png) < 24:
        return b"", 0, 0
    w, h = struct.unpack(">II", png[16:24])
    return png, int(w), int(h)


def run_export(path: str, pos_sec: float, dest_raw: str) -> None:
    if not os.path.isfile(path):
        print(json.dumps({"ok": False, "error": "missing"}))
        return
    png, w, h = extract_png_frame(path, pos_sec)
    if not png or w <= 0 or h <= 0:
        print(json.dumps({"ok": False, "error": "extract_failed"}))
        return
    dest = Path(dest_raw)
    try:
        # The frame goes into a board's images/ folder. Make only that folder:
        # if the board itself is gone (a Pinboard session deleted on a board
        # switch while the frame was decoded), fail rather than recreate it.
        if not dest.parent.parent.is_dir():
            print(json.dumps({"ok": False, "error": "board_gone"}))
            return
        dest.parent.mkdir(exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=".frame-", suffix=".png", dir=str(dest.parent))
        try:
            with os.fdopen(fd, "wb") as fp:
                fp.write(png)
            os.replace(tmp_name, dest)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    except OSError as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return
    print(json.dumps({"ok": True, "path": str(dest), "w": w, "h": h}))


def run_copy_frame(path: str, pos_sec: float) -> None:
    wl_copy = shutil.which("wl-copy")
    if not wl_copy or not os.environ.get("WAYLAND_DISPLAY"):
        print(json.dumps({"ok": False, "reason": "no_wl_copy"}))
        return
    if not os.path.isfile(path):
        print(json.dumps({"ok": False, "reason": "missing"}))
        return
    png, w, h = extract_png_frame(path, pos_sec)
    if not png or w <= 0 or h <= 0:
        print(json.dumps({"ok": False, "reason": "extract_failed"}))
        return
    try:
        res = subprocess.run(
            [wl_copy, "--type", "image/png"],
            input=png,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
            check=False,
        )
        if res.returncode != 0:
            print(json.dumps({"ok": False, "reason": "wl_copy_failed"}))
            return
    except Exception as exc:
        print(json.dumps({"ok": False, "reason": "error", "detail": str(exc)}))
        return
    print(json.dumps({"ok": True, "w": w, "h": h}))


def main() -> None:
    if len(sys.argv) >= 3 and sys.argv[1] == "drop-thumbs":
        run_drop_thumbs(sys.argv[2], sys.argv[3:])
        return
    if len(sys.argv) < 4:
        sys.exit(2)
    mode = sys.argv[1]
    path = sys.argv[2]

    if mode == "thumbs":
        if len(sys.argv) < 6:
            sys.exit(2)
        try:
            start_frame = int(sys.argv[3])
            count = int(sys.argv[4])
            fps = float(sys.argv[5])
            total_frames = int(sys.argv[6]) if len(sys.argv) >= 7 else 0
        except ValueError:
            sys.exit(2)
        run_thumbs(path, start_frame, count, fps, total_frames)
        return

    try:
        sec = max(0.0, float(sys.argv[3]))
    except ValueError:
        sec = 0.0

    if mode == "export":
        if len(sys.argv) < 5:
            sys.exit(2)
        run_export(path, sec, sys.argv[4])
        return

    if mode == "copy-frame":
        run_copy_frame(path, sec)
        return

    max_h = DEFAULT_MAX_H
    if len(sys.argv) >= 5:
        try:
            max_h = max(0, int(sys.argv[4]))
        except ValueError:
            max_h = DEFAULT_MAX_H

    if mode == "play":
        speed = 1.0
        if len(sys.argv) >= 6:
            try:
                speed = float(sys.argv[5])
            except ValueError:
                speed = 1.0
        pid_key = sys.argv[6] if len(sys.argv) >= 7 else ""
        run_play(path, sec, max_h, speed, pid_key)
    elif mode == "still":
        stop_key = sys.argv[5] if len(sys.argv) >= 6 else ""
        run_still(path, sec, max_h, stop_key)
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()

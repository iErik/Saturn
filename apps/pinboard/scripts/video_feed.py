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
from pathlib import Path

DEFAULT_MAX_H = 1080
THUMB_WIDTH = 160


def build_vf(max_h: int) -> str:
    if max_h > 0:
        # Cap decode height to max_h (keeping aspect ratio, even dimensions) and
        # normalize pixel format so 10-bit / alpha / ProRes clips encode cleanly.
        return f"scale=-2:'min(ih,{max_h})',format=yuvj420p"
    return "scale=trunc(iw/2)*2:trunc(ih/2)*2,format=yuvj420p"


def run_play(path: str, start_sec: float, max_h: int, speed: float) -> None:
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


def extract_frame(path: str, seek_args: list[str], vf: str) -> bytes:
    cmd = [
        "ffmpeg",
        "-hide_banner",
        "-loglevel",
        "error",
        *seek_args,
        "-i",
        path,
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


def run_still(path: str, pos_sec: float, max_h: int) -> None:
    vf = build_vf(max_h)
    pos = max(0.0, pos_sec)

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


def thumb_cache_dir(path: str) -> Path:
    p = Path(path)
    try:
        st = p.stat()
        key_src = f"{p.resolve()}|{st.st_size}|{st.st_mtime_ns}"
    except OSError:
        key_src = str(p)
    digest = hashlib.sha1(key_src.encode("utf-8")).hexdigest()[:14]
    runtime = os.environ.get("XDG_RUNTIME_DIR", "").strip()
    base = Path(runtime) if runtime and os.path.isdir(runtime) else Path(tempfile.gettempdir())
    out = base / "pinboard-thumbs" / digest
    out.mkdir(parents=True, exist_ok=True)
    return out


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
            cmd = [
                "ffmpeg",
                "-hide_banner",
                "-loglevel",
                "error",
                "-ss",
                f"{start_sec:.6f}",
                "-i",
                path,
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


def main() -> None:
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
        run_play(path, sec, max_h, speed)
    elif mode == "still":
        run_still(path, sec, max_h)
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()

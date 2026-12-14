"""Writing files that more than one helper process may write at once.

Saturn Settings starts a helper process for every change (a slider sends one
every 140 ms), and the Shell's weather script writes the same settings.json,
so two of them can run together. A fixed temporary name let them write into
each other's file, and a read-modify-write without a lock let the later one
drop the other's change.
"""

from __future__ import annotations

import contextlib
import errno
import fcntl
import os
import stat
import sys
import tempfile
from collections.abc import Iterator
from pathlib import Path


def atomic_write_text(path: Path, text: str) -> None:
    """Replace `path` with `text` at once, through a temporary file of its own
    beside it. A regular file keeps its permissions. Anything else (a new file,
    or a symlink, such as Home Manager's into the read-only Nix store) becomes a
    regular file with the umask's, as a plain write would have made it."""
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        st = path.lstat()
    except OSError:
        st = None
    if st is not None and stat.S_ISREG(st.st_mode):
        mode = st.st_mode & 0o777
    else:
        umask = os.umask(0)
        os.umask(umask)
        mode = 0o666 & ~umask
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise


# Errors that mean the lock can't be had here at all (a lock file left by root,
# a filesystem without flock), rather than a bug: write without it then.
UNLOCKABLE = {errno.EACCES, errno.EPERM, errno.EROFS, errno.ENOLCK, errno.EOPNOTSUPP, errno.EINVAL}


@contextlib.contextmanager
def locked(path: Path) -> Iterator[None]:
    """Hold the lock of `path` (a `.lock` file beside it) for a whole
    read-modify-write of it. Every writer of `path` must take it.

    The lock file is opened read-only, which flock allows, so one left behind
    by root still works. If it can't be locked at all, the write goes ahead
    without the lock, as it did before there was one, rather than fail."""
    lock_path = path.with_name(path.name + ".lock")
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(lock_path, os.O_RDONLY | os.O_CREAT | os.O_CLOEXEC, 0o644)
    except OSError as exc:
        if exc.errno not in UNLOCKABLE:
            raise
        print(f"safe_files: cannot open {lock_path}: {exc}; writing unlocked", file=sys.stderr)
        yield
        return
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
        except OSError as exc:
            if exc.errno not in UNLOCKABLE:
                raise
            print(f"safe_files: cannot lock {lock_path}: {exc}; writing unlocked", file=sys.stderr)
        yield
    finally:
        os.close(fd)

"""Owner-only directory creation and deterministic, non-following filesystem reads."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import stat
from typing import Iterator

from .schema import SafetyError


def mkdir_0700(path: Path) -> None:
    """Create missing parents privately without chmod'ing existing directories."""
    if path.is_dir():
        return
    if path != path.parent:
        mkdir_0700(path.parent)
    try:
        path.mkdir(mode=0o700)
    except FileExistsError:
        if not path.is_dir():
            raise
    else:
        path.chmod(0o700)


def sha256_file(path: Path) -> str:
    """Stream large files; a replacement FIFO or symlink must not block or be followed."""
    h = hashlib.sha256()
    flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
    with os.fdopen(os.open(path, flags), "rb") as f:
        before = os.fstat(f.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise SafetyError("UnsafeFile", f"not a regular file: {path}")
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
        after = os.fstat(f.fileno())
        if (before.st_size, before.st_ctime_ns) != (after.st_size, after.st_ctime_ns):
            raise SafetyError("FileChanged", f"file changed while hashing: {path}")
    return h.hexdigest()


def _raise_walk_error(exc: OSError) -> None:
    raise exc


def walk_tree(root: Path) -> Iterator[tuple[Path, list[str], list[str]]]:
    """Walk in stable order, never silently omitting unreadable subtrees."""
    for cur, dirs, files in os.walk(root, onerror=_raise_walk_error, followlinks=False):
        dirs.sort()
        yield Path(cur), dirs, sorted(files)


def hash_tree(hasher: hashlib._Hash, root: Path, *, frozen: dict[Path, bytes] | None = None) -> None:
    """Hash relative paths, symlink targets, executable flags, sizes and contents."""
    if root.is_symlink():
        raise SafetyError("UnsafeDirectory", f"unexpected symlink at tree root: {root}")
    for cur, dirs, files in walk_tree(root):
        hasher.update(f"D:{cur.relative_to(root).as_posix()}\n".encode())
        for name in dirs + files:
            path = cur / name
            rel = path.relative_to(root).as_posix()
            st = path.lstat()
            if stat.S_ISLNK(st.st_mode):
                hasher.update(f"L:{rel}->{os.readlink(path)}\n".encode())
            elif not stat.S_ISDIR(st.st_mode):
                executable = "x" if st.st_mode & 0o100 else "-"
                if frozen and path in frozen:
                    data = frozen[path]
                    size, digest = len(data), hashlib.sha256(data).hexdigest()
                else:
                    size, digest = st.st_size, sha256_file(path)
                hasher.update(f"F:{rel}:{executable}:{size}:{digest}\n".encode())

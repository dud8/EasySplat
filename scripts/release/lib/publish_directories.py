"""Publish completed macOS build products without removing a working install first."""

import ctypes
import fcntl
import os
from pathlib import Path
import sys


def publish(source, destination):
    if destination.is_symlink() or (destination.exists() and not destination.is_dir()):
        raise OSError(f"Expected a build directory at {destination}")
    if not destination.exists():
        source.rename(destination)
        return
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    RENAME_SWAP = 0x2
    if rename(os.fsencode(source), os.fsencode(destination), RENAME_SWAP) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), destination)


if __name__ == "__main__":
    stage, target = map(Path, sys.argv[1:3])
    names = sys.argv[3:]
    pairs = [(stage / name, target / name) for name in names] or [(stage, target)]
    parent = pairs[0][1].parent
    lock = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    published = []
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        for source, destination in pairs:
            publish(source, destination)
            published.append((source, destination))
    except BaseException:
        for source, destination in reversed(published):
            publish(destination, source)
        raise
    finally:
        os.close(lock)

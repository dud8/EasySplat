#!/usr/bin/env python3

from __future__ import annotations

import os
import shutil
import sys
import tarfile
from pathlib import Path, PurePosixPath
from typing import Dict, Iterable, Tuple


class ExtractionError(ValueError):
    pass


MemberPath = Tuple[str, ...]


def member_path(name: str) -> MemberPath:
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts:
        raise ExtractionError(f"path escapes root: {name}")
    parts = tuple(p for p in path.parts if p not in ("", "."))
    if not parts:
        raise ExtractionError(f"empty path: {name}")
    return parts


def resolve_link_path(parent: MemberPath, raw_target: str) -> MemberPath:
    target = PurePosixPath(raw_target)
    if target.is_absolute():
        raise ExtractionError(f"link escapes root: {raw_target}")
    resolved = list(parent)
    for part in target.parts:
        if part in ("", "."):
            continue
        if part == "..":
            if not resolved:
                raise ExtractionError(f"link escapes root: {raw_target}")
            resolved.pop()
        else:
            resolved.append(part)
    if not resolved:
        raise ExtractionError(f"link escapes root: {raw_target}")
    return tuple(resolved)


def validate_members(
    members: Iterable[tarfile.TarInfo],
) -> tuple[Dict[MemberPath, tarfile.TarInfo], MemberPath]:
    by_path: Dict[MemberPath, tarfile.TarInfo] = {}
    for member in members:
        path = member_path(member.name)
        if path in by_path or member.islnk() or not (member.isdir() or member.isfile() or member.issym()):
            raise ExtractionError(f"unsupported or duplicate archive entry: {member.name}")
        by_path[path] = member

    roots = {path[0] for path in by_path}
    if len(roots) != 1:
        raise ExtractionError("archive must have exactly one root directory")
    root_path = (next(iter(roots)),)
    if not by_path.get(root_path) or not by_path[root_path].isdir():
        raise ExtractionError("archive root must be a directory")

    symlink_paths = {p for p, m in by_path.items() if m.issym()}
    for path in by_path:
        if any(path[:i] in symlink_paths for i in range(1, len(path))):
            raise ExtractionError(f"member descends through symlink: {'/'.join(path)}")

    def final_target(path: MemberPath, visited: set[MemberPath]) -> MemberPath:
        if path in visited:
            raise ExtractionError(f"symlink cycle: {'/'.join(path)}")
        member = by_path.get(path)
        if member is None:
            raise ExtractionError(f"dangling symlink: {'/'.join(path)}")
        if not member.issym():
            return path
        return final_target(resolve_link_path(path[:-1], member.linkname), visited | {path})

    for path in symlink_paths:
        if final_target(path, set())[0] != root_path[0]:
            raise ExtractionError(f"link escapes root: {'/'.join(path)}")

    return by_path, root_path


def extract(archive_path: Path, destination: Path) -> Path:
    if destination.is_symlink() or not destination.is_dir() or any(destination.iterdir()):
        raise ExtractionError("destination must be an empty directory")
    extraction_root = destination.resolve(strict=True)

    with tarfile.open(archive_path, mode="r:*") as archive:
        members = archive.getmembers()
        if not members:
            raise ExtractionError("empty archive")
        by_path, root_path = validate_members(members)

        for parts, member in sorted(
            ((p, m) for p, m in by_path.items() if m.isdir()),
            key=lambda item: (len(item[0]), item[0]),
        ):
            extraction_root.joinpath(*parts).mkdir(mode=(member.mode & 0o755) | 0o700)

        for parts, member in ((p, m) for p, m in by_path.items() if m.isfile()):
            target = extraction_root.joinpath(*parts)
            source = archive.extractfile(member)
            if source is None:
                raise ExtractionError(f"missing payload: {member.name}")
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
            fd = os.open(target, flags, (member.mode & 0o755) | 0o600)
            with source, os.fdopen(fd, "wb") as out:
                shutil.copyfileobj(source, out, length=1024 * 1024)

        for parts, member in sorted((p, m) for p, m in by_path.items() if m.issym()):
            os.symlink(member.linkname, extraction_root.joinpath(*parts))

        for parts, member in by_path.items():
            if member.issym() and not extraction_root.joinpath(*parts).exists():
                raise ExtractionError(f"dangling symlink: {member.name}")

    return extraction_root.joinpath(*root_path)


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: safe_extract_source.py <archive> <empty-destination>", file=sys.stderr)
        return 2
    try:
        print(extract(Path(sys.argv[1]), Path(sys.argv[2])))
    except (ExtractionError, OSError, tarfile.TarError) as error:
        print(f"safe extraction failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

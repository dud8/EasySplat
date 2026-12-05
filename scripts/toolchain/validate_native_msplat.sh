#!/usr/bin/env bash
set -euo pipefail

EXPECTED_VERSION="1.1.3 (git 106499b)"

fail() {
  echo "native msplat validation failed: $*" >&2
  exit 1
}

usage() {
  echo "Usage: validate_native_msplat.sh --source <msplat-root> | --packaged <toolchain-root> | --packaged-static <toolchain-root> | --archive <core.zip>" >&2
  exit 2
}

sha256() {
  shasum -a 256 "$1" | awk '{print $1}'
}

validate_build_info() {
  local build_info="$1" executable="$2" metallib="$3"
  python3 - "$build_info" "$(sha256 "$executable")" "$(sha256 "$metallib")" <<'PY'
import json, sys
from pathlib import Path

payload = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert payload.get("toolchain_name") == "msplat", "toolchain_name mismatch"
assert payload.get("source_version") == "1.1.3", "source_version mismatch"
assert payload.get("source_commit") == "106499b0a53f82b0c92d013b0861fbebd341b17e", "source_commit mismatch"
assert payload.get("executable_sha256") == sys.argv[2], "executable_sha256 mismatch"
assert payload.get("metallib_sha256") == sys.argv[3], "metallib_sha256 mismatch"
PY
}

validate_binary() {
  local executable="$1" metallib="$2" mode="${3:-runtime}"
  [ -x "$executable" ] || fail "not executable: $executable"
  [ -s "$metallib" ] || fail "empty metallib: $metallib"
  local desc
  desc="$(/usr/bin/file -b "$executable")"
  [ "$desc" = "Mach-O 64-bit executable arm64" ] || fail "not arm64 Mach-O: $desc"
  if /usr/bin/nm -gU "$executable" | grep -Fq "_for_testing"; then
    fail "native trainer exports test hooks"
  fi
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    case "$dep" in
      /System/Library/*|/usr/lib/*) ;;
      *) fail "non-system dependency: $dep" ;;
    esac
  done < <(/usr/bin/otool -L "$executable" | tail -n +2 | awk '{print $1}')

  [ "$mode" = static ] && return 0

  local out
  out="$("$executable" --self-check --events-fd 1)" || fail "self-check failed"
  python3 - "$out" "$EXPECTED_VERSION" <<'PY'
import json, sys
ev = json.loads(sys.argv[1])
assert ev.get("event") == "self_check" and ev.get("status") == "ok" and ev.get("version") == sys.argv[2], ev
PY
}

validate_source() {
  local root="$1"
  for f in bin/easysplat-train bin/default.metallib build_info.json LICENSE; do
    [ -f "$root/$f" ] && [ ! -L "$root/$f" ] || fail "missing $root/$f"
  done
  validate_build_info "$root/build_info.json" "$root/bin/easysplat-train" "$root/bin/default.metallib"
  validate_binary "$root/bin/easysplat-train" "$root/bin/default.metallib"
}

validate_packaged() {
  local root="$1" mode="${2:-runtime}"
  for f in bin/easysplat-train bin/default.metallib msplat/build_info.json msplat/LICENSE; do
    [ -f "$root/$f" ] && [ ! -L "$root/$f" ] || fail "missing $root/$f"
  done
  validate_build_info "$root/msplat/build_info.json" "$root/bin/easysplat-train" "$root/bin/default.metallib"
  validate_binary "$root/bin/easysplat-train" "$root/bin/default.metallib" "$mode"
}

validate_archive() {
  local archive="$1" tmp
  [ -f "$archive" ] || fail "missing archive: $archive"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/easysplat-msplat-archive.XXXXXX")"
  trap 'rm -rf "$tmp"' RETURN
  python3 - "$archive" "$tmp" <<'PY'
import os, sys, zipfile
from pathlib import Path
req = {"bin/easysplat-train", "bin/default.metallib", "msplat/build_info.json", "msplat/LICENSE"}
with zipfile.ZipFile(sys.argv[1]) as zf:
    names = set(zf.namelist())
    missing = req - names
    assert not missing, f"missing from archive: {sorted(missing)}"
    for name in req:
        target = Path(sys.argv[2]) / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(zf.read(name))
os.chmod(Path(sys.argv[2]) / "bin/easysplat-train", 0o755)
PY
  validate_packaged "$tmp"
}

[ "$#" -eq 2 ] || usage
case "$1" in
  --source) validate_source "$2" ;;
  --packaged) validate_packaged "$2" ;;
  --packaged-static) validate_packaged "$2" static ;;
  --archive) validate_archive "$2" ;;
  *) usage ;;
esac

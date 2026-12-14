#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT/scripts/release/lib/strict_semver.sh"
VERSION=""
CORE_ONLY=0
DEVELOPMENT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --core-only) CORE_ONLY=1; shift ;;
    --development) DEVELOPMENT=1; shift ;;
    --version)
      [ "$#" -gt 1 ] || { echo "Missing version after --version" >&2; exit 1; }
      VERSION="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

[ -n "$VERSION" ] || { echo "Usage: package_toolchain.sh --version <semver> [--core-only] [--development]" >&2; exit 1; }
easysplat_is_strict_semver_without_build_metadata "$VERSION" || { echo "Invalid toolchain version" >&2; exit 1; }

COLMAP_INSTALL="${COLMAP_INSTALL:-$ROOT/Toolchains/build/colmap/install}"
COLMAP_SUPPORT_INSTALL="${COLMAP_SUPPORT_INSTALL:-$ROOT/Toolchains/build/colmap-support/install}"
CERES_INSTALL="${CERES_INSTALL:-$ROOT/Toolchains/build/ceres/install}"
OPENIMAGEIO_INSTALL="${OPENIMAGEIO_INSTALL:-$ROOT/Toolchains/build/openimageio/install}"
MSPLAT_INSTALL="${MSPLAT_INSTALL:-$ROOT/Toolchains/build/msplat/install}"
DA3_MPS_INSTALL="${DA3_MPS_INSTALL:-$ROOT/Toolchains/build/da3_mps/install}"
MSPLAT_VALIDATOR="$ROOT/scripts/toolchain/validate_native_msplat.sh"

DEST="$ROOT/Toolchains/out"
[ "$DEVELOPMENT" -eq 0 ] || DEST="$ROOT/Toolchains/dev/$VERSION"
mkdir -p "$(dirname "$DEST")"
OUT="$(mktemp -d "$(dirname "$DEST")/.easysplat-package.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT

BIN="$OUT/bin"
LIB="$OUT/lib"
LICENSES="$OUT/licenses"
PROVENANCE="$OUT/provenance"
SUPPLY_CHAIN="$OUT/supply-chain"
CORE_ZIP="$OUT/toolchain-macos-arm64-$VERSION-core.zip"
DA3_BASE_ZIP="$OUT/toolchain-geometry-da3-base-$VERSION.zip"
DA3_SMALL_ZIP="$OUT/toolchain-geometry-da3-small-$VERSION.zip"

die() { echo "$*" >&2; exit 1; }

for p in \
  "$COLMAP_INSTALL/bin/colmap" "$COLMAP_INSTALL/build_info.json" \
  "$COLMAP_SUPPORT_INSTALL/lib/libomp.dylib" "$COLMAP_SUPPORT_INSTALL/build_info.json" \
  "$CERES_INSTALL/build_info.json" "$OPENIMAGEIO_INSTALL/build_info.json"; do
  [ -f "$p" ] && [ ! -L "$p" ] && [ -s "$p" ] || die "missing toolchain input: $p"
done

mkdir -p "$BIN" "$LIB" "$LICENSES/EasySplat" "$PROVENANCE" "$SUPPLY_CHAIN" "$OUT/msplat"

install -m 0755 "$COLMAP_INSTALL/bin/colmap" "$BIN/colmap"
install -m 0755 "$COLMAP_SUPPORT_INSTALL/lib/libomp.dylib" "$LIB/libomp.dylib"
install -m 0644 "$COLMAP_INSTALL/build_info.json" "$PROVENANCE/colmap.json"
install -m 0644 "$COLMAP_SUPPORT_INSTALL/build_info.json" "$PROVENANCE/colmap-support.json"
install -m 0644 "$CERES_INSTALL/build_info.json" "$PROVENANCE/ceres.json"
install -m 0644 "$OPENIMAGEIO_INSTALL/build_info.json" "$PROVENANCE/openimageio.json"

cp -R "$COLMAP_INSTALL/licenses/COLMAP" "$LICENSES/COLMAP"
cp -R "$COLMAP_SUPPORT_INSTALL/licenses/COLMAPSupport" "$LICENSES/COLMAPSupport"
cp -R "$CERES_INSTALL/licenses/Ceres" "$LICENSES/Ceres"
cp -R "$CERES_INSTALL/licenses/Eigen" "$LICENSES/Eigen"
cp -R "$OPENIMAGEIO_INSTALL/licenses/OpenImageIO" "$LICENSES/OpenImageIO"
install -m 0644 "$ROOT/LICENSE" "$LICENSES/EasySplat/LICENSE"

/usr/bin/codesign --verify --strict "$BIN/colmap" || die "invalid colmap codesign"
/usr/bin/codesign --verify --strict "$LIB/libomp.dylib" || die "invalid libomp codesign"
"$BIN/colmap" help >/dev/null 2>&1 || die "colmap failed to run"

"$MSPLAT_VALIDATOR" --source "$MSPLAT_INSTALL/msplat"
install -m 0755 "$MSPLAT_INSTALL/msplat/bin/easysplat-train" "$BIN/easysplat-train"
install -m 0644 "$MSPLAT_INSTALL/msplat/bin/default.metallib" "$BIN/default.metallib"
install -m 0644 "$MSPLAT_INSTALL/msplat/build_info.json" "$OUT/msplat/build_info.json"
install -m 0644 "$MSPLAT_INSTALL/msplat/LICENSE" "$OUT/msplat/LICENSE"

MSPLAT_DEPS="$ROOT/Toolchains/build/msplat/dependencies"
if [ -d "$MSPLAT_DEPS" ]; then
  mkdir -p "$LICENSES/msplat/CLI11" "$LICENSES/msplat/nanoflann" "$LICENSES/msplat/nlohmann-json"
  install -m 0644 "$MSPLAT_DEPS/CLI11-2.4.2/LICENSE" "$LICENSES/msplat/CLI11/LICENSE"
  install -m 0644 "$MSPLAT_DEPS/nanoflann-1.5.5/COPYING" "$LICENSES/msplat/nanoflann/COPYING"
  install -m 0644 "$MSPLAT_DEPS/nlohmann-json-3.11.3/LICENSE.MIT" "$LICENSES/msplat/nlohmann-json/LICENSE.MIT"
fi

if [ "$CORE_ONLY" -eq 0 ]; then
  DA3_ROOT="$DA3_MPS_INSTALL/da3_mps"
  for p in \
    "$DA3_ROOT/bin/easysplat_da3_sfm" "$DA3_ROOT/python/bin/python3" \
    "$DA3_ROOT/build_info.json" "$DA3_ROOT/app/easysplat_da3_sfm/run.py" \
    "$DA3_ROOT/vendor/depth-anything-3/src/depth_anything_3/api.py"; do
    [ -f "$p" ] && [ ! -L "$p" ] || die "missing DA3 file: $p"
  done
  mkdir -p "$OUT/da3_mps/models"
  cp -R "$DA3_ROOT/"{bin,python,app,vendor,licenses} "$OUT/da3_mps/"
  cp -R "$DA3_ROOT/models/DA3-BASE" "$OUT/da3_mps/models/DA3-BASE"
  cp -R "$DA3_ROOT/models/DA3-SMALL" "$OUT/da3_mps/models/DA3-SMALL"
  install -m 0644 "$DA3_ROOT/build_info.json" "$OUT/da3_mps/build_info.json"
  find "$OUT/da3_mps/python" -type f -name '*.pyc' -delete
  find "$OUT/da3_mps/python" -type d -name '__pycache__' -empty -delete
fi

"$MSPLAT_VALIDATOR" --packaged "$OUT"

python3 - "$OUT" "$VERSION" "$CORE_ONLY" <<'PY'
import hashlib, json, sys
from pathlib import Path

root = Path(sys.argv[1])
version = sys.argv[2]
core_only = sys.argv[3] == "1"

components = [
    {"id": "colmap", "license": "BSD-3-Clause"},
    {"id": "msplat", "license": "MIT"},
]
if not core_only:
    components.extend([
        {"id": "da3", "license": "Apache-2.0"},
        {"id": "easysplat-da3-runner", "license": "MIT"},
        {"id": "python-build-standalone", "license": "PSF-2.0"},
        {"id": "model:da3-base", "license": "Apache-2.0"},
        {"id": "model:da3-small", "license": "Apache-2.0"},
    ])

files = []
for p in sorted(root.rglob("*")):
    if p.is_file() and p.relative_to(root).as_posix() != "supply-chain/components.json":
        rel = p.relative_to(root).as_posix()
        digest = hashlib.sha256()
        with p.open("rb") as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(chunk)
        files.append({"path": rel, "sha256": digest.hexdigest(), "size": p.stat().st_size})

(root / "supply-chain/components.json").write_text(
    json.dumps({"schema_version": 1, "version": version, "components": components, "files": files}, indent=2) + "\n",
    encoding="utf-8",
)
PY

make_zip() {
  local out_zip="$1"
  shift
  python3 - "$OUT" "$out_zip" "$@" <<'PY'
import os, shutil, stat, sys, zipfile
from pathlib import Path

root = Path(sys.argv[1])
out_zip = Path(sys.argv[2])
targets = sys.argv[3:]
out_zip.unlink(missing_ok=True)
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
    entries = []
    for rel in targets:
        p = root / rel
        if p.is_file():
            entries.append(p)
        elif p.is_dir():
            entries.extend(sorted(c for c in p.rglob("*") if c.is_file()))
    for p in sorted(set(entries)):
        info = zipfile.ZipInfo(p.relative_to(root).as_posix(), date_time=(2000, 1, 1, 0, 0, 0))
        mode = 0o755 if os.access(p, os.X_OK) else 0o644
        info.external_attr = (stat.S_IFREG | mode) << 16
        info.compress_type = zipfile.ZIP_DEFLATED
        info.file_size = p.stat().st_size
        with p.open("rb") as source, zf.open(info, "w") as dest:
            shutil.copyfileobj(source, dest, 1024 * 1024)
PY
}

make_zip "$CORE_ZIP" bin lib licenses provenance supply-chain/components.json msplat/build_info.json msplat/LICENSE
if [ "$CORE_ONLY" -eq 0 ]; then
  make_zip "$DA3_BASE_ZIP" da3_mps/bin da3_mps/python da3_mps/app da3_mps/vendor da3_mps/licenses da3_mps/build_info.json da3_mps/models/DA3-BASE
  make_zip "$DA3_SMALL_ZIP" da3_mps/models/DA3-SMALL
fi

python3 "$ROOT/scripts/release/lib/publish_directories.py" "$OUT" "$DEST"

echo "Packaged toolchain (core): $DEST/${CORE_ZIP##*/}"
if [ "$CORE_ONLY" -eq 0 ]; then
  echo "Packaged optional component (DA3 runtime + BASE): $DEST/${DA3_BASE_ZIP##*/}"
  echo "Packaged optional component (DA3-SMALL): $DEST/${DA3_SMALL_ZIP##*/}"
fi

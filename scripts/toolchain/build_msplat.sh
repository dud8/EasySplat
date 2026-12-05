#!/usr/bin/env bash
set -euo pipefail

SKIP_TESTS=0
for argument in "$@"; do
  case "$argument" in
    --skip-tests) SKIP_TESTS=1 ;;
    *) echo "Usage: build_msplat.sh [--skip-tests]" >&2; exit 2 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="$ROOT/Toolchains/build/msplat"
SOURCE_DIR="$BUILD_DIR/src"
NATIVE_BUILD_DIR="$BUILD_DIR/native-build"
DOWNLOAD_DIR="$BUILD_DIR/downloads"
DEPS_DIR="$BUILD_DIR/dependencies"
INSTALL_DIR="$BUILD_DIR/install/msplat"
STAGE_DIR="$BUILD_DIR/install/msplat.stage.$$"
PYTHON_BIN="/usr/bin/python3"

MSPLAT_DIR="$ROOT/Tools/MsplatNative"
TILE_SPAN_TEST_ROOT="$MSPLAT_DIR/TileSpanTests"
MSPLAT_REPO="https://github.com/rayanht/msplat.git"
MSPLAT_COMMIT="106499b0a53f82b0c92d013b0861fbebd341b17e"
MSPLAT_VERSION="1.1.3"

NLOHMANN_JSON_URL="https://github.com/nlohmann/json/archive/refs/tags/v3.11.3.zip"
NLOHMANN_JSON_SHA256="04022b05d806eb5ff73023c280b68697d12b93e1b7267a0b22a1a39ec7578069"
NANOFLANN_URL="https://github.com/jlblancoc/nanoflann/archive/refs/tags/v1.5.5.zip"
NANOFLANN_SHA256="57496cb27e1310a77a367e5a902c8f1c700496d91ac54ccc87fbe9ccc28bc6cc"
CLI11_URL="https://github.com/CLIUtils/CLI11/archive/refs/tags/v2.4.2.zip"
CLI11_SHA256="43e650d5e1a3acaaf419d1e61a81f77b408d0696f472be0599ddf877d40984b0"

die() {
  echo "msplat build failed: $*" >&2
  exit 1
}

cleanup() {
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

sha256() {
  shasum -a 256 "$1" | awk '{print $1}'
}

download_verified() {
  local url="$1" expected="$2" dest="$3" tmp="$3.tmp.$$"
  mkdir -p "$(dirname "$dest")"
  if [ -f "$dest" ] && [ "$(sha256 "$dest")" = "$expected" ]; then
    return
  fi
  rm -f "$dest" "$tmp"
  curl -fL --retry 3 --retry-delay 5 -o "$tmp" "$url"
  [ "$(sha256 "$tmp")" = "$expected" ] || { rm -f "$tmp"; die "sha256 mismatch for $url"; }
  mv "$tmp" "$dest"
}

extract_verified() {
  local archive="$1" inner="$2" dest="$3" tmp="$3.tmp.$$"
  rm -rf "$tmp" "$dest"
  mkdir -p "$tmp"
  unzip -q "$archive" -d "$tmp"
  mv "$tmp/$inner" "$dest"
  rm -rf "$tmp"
}

[ "$(uname -m)" = "arm64" ] || die "requires arm64 macOS"
for cmd in git cmake ninja xcrun curl unzip; do
  command -v "$cmd" >/dev/null 2>&1 || die "missing required tool: $cmd"
done

download_verified "$NLOHMANN_JSON_URL" "$NLOHMANN_JSON_SHA256" "$DOWNLOAD_DIR/nlohmann-json-v3.11.3.zip"
download_verified "$NANOFLANN_URL" "$NANOFLANN_JSON_SHA256" "$DOWNLOAD_DIR/nanoflann-v1.5.5.zip" 2>/dev/null || \
  download_verified "$NANOFLANN_URL" "$NANOFLANN_SHA256" "$DOWNLOAD_DIR/nanoflann-v1.5.5.zip"
download_verified "$CLI11_URL" "$CLI11_SHA256" "$DOWNLOAD_DIR/cli11-v2.4.2.zip"

mkdir -p "$DEPS_DIR"
extract_verified "$DOWNLOAD_DIR/nlohmann-json-v3.11.3.zip" "json-3.11.3" "$DEPS_DIR/nlohmann-json-3.11.3"
extract_verified "$DOWNLOAD_DIR/nanoflann-v1.5.5.zip" "nanoflann-1.5.5" "$DEPS_DIR/nanoflann-1.5.5"
extract_verified "$DOWNLOAD_DIR/cli11-v2.4.2.zip" "CLI11-2.4.2" "$DEPS_DIR/CLI11-2.4.2"

mkdir -p "$BUILD_DIR"
rm -rf "$SOURCE_DIR"
GIT_LFS_SKIP_SMUDGE=1 git clone --filter=blob:none --no-checkout "$MSPLAT_REPO" "$SOURCE_DIR"
GIT_LFS_SKIP_SMUDGE=1 git -C "$SOURCE_DIR" fetch --force origin "$MSPLAT_COMMIT"
git -C "$SOURCE_DIR" config filter.lfs.process ""
git -C "$SOURCE_DIR" config filter.lfs.smudge ""
git -C "$SOURCE_DIR" config filter.lfs.required false
GIT_LFS_SKIP_SMUDGE=1 git -C "$SOURCE_DIR" checkout --detach --force "$MSPLAT_COMMIT"
git -C "$SOURCE_DIR" clean -ffdqx
[ "$(git -C "$SOURCE_DIR" rev-parse HEAD)" = "$MSPLAT_COMMIT" ] || die "commit mismatch"

SOURCE_TREE_SHA256="$(git -C "$SOURCE_DIR" ls-tree -r --full-tree "$MSPLAT_COMMIT" | shasum -a 256 | awk '{print $1}')"

cp "$MSPLAT_DIR/msplat.cpp" "$SOURCE_DIR/cli/msplat.cpp"
mkdir -p "$SOURCE_DIR/tests"
cp "$MSPLAT_DIR/msplat_raster_tests.cpp" "$SOURCE_DIR/tests/msplat_raster_tests.cpp"
cp "$MSPLAT_DIR/isolation.hpp" "$SOURCE_DIR/cli/isolation.hpp"
cp "$MSPLAT_DIR/isolation.cpp" "$SOURCE_DIR/cli/isolation.cpp"
cp "$MSPLAT_DIR/isolation_runtime.hpp" "$SOURCE_DIR/cli/isolation_runtime.hpp"
cp "$MSPLAT_DIR/isolation_runtime.cpp" "$SOURCE_DIR/cli/isolation_runtime.cpp"
cp "$MSPLAT_DIR/isolation_mask.hpp" "$SOURCE_DIR/cli/isolation_mask.hpp"
cp "$MSPLAT_DIR/isolation_mask.mm" "$SOURCE_DIR/cli/isolation_mask.mm"
cp "$MSPLAT_DIR/isolation_lift.metal" "$SOURCE_DIR/core/metal/isolation_lift.metal"
cp "$MSPLAT_DIR/isolation_tests.cpp" "$SOURCE_DIR/tests/isolation_tests.cpp"
cp "$MSPLAT_DIR/isolation_mask_tests.mm" "$SOURCE_DIR/tests/isolation_mask_tests.mm"

# keep this patch order; later metal/hypersplat patches overlap earlier hunks (--unidiff-zero)
# TODO: squash this 24-patch quilt stack into a proper fork tag someday
for p in \
  msplat-1.1.3-easysplat.patch \
  msplat-1.1.3-checkpoint.patch \
  msplat-1.1.3-numeric-stability.patch \
  msplat-1.1.3-metal-safety.patch \
  msplat-1.1.3-exact-raster.patch \
  msplat-1.1.3-stage-timing.patch \
  msplat-1.1.3-memory-efficiency.patch \
  msplat-1.1.3-densification-memory.patch \
  msplat-1.1.3-row-span-culling.patch \
  msplat-1.1.3-geometry-adam-fusion.patch \
  msplat-1.1.3-parallel-radix-scan.patch \
  msplat-1.1.3-allocation-pressure.patch \
  msplat-1.1.3-exact-prefix-hardening.patch \
  msplat-1.1.3-source-notices.patch \
  msplat-1.1.3-quaternion-stability.patch \
  msplat-1.1.3-isolation.patch \
  msplat-1.1.3-density-control.patch \
  msplat-1.1.3-projection-vjp.patch \
  msplat-1.1.3-alpha-cap-transmittance.patch \
  msplat-1.1.3-projection-vjp-oracle.patch \
  msplat-1.1.3-tile8k.patch \
  msplat-1.1.3-growth-lifetime.patch \
  msplat-1.1.3-kernel-efficiency.patch \
  msplat-1.1.3-hypersplat.patch; do
  case "$p" in
    *easysplat*|*numeric-stability*|*metal-safety*|*source-notices*)
      git -C "$SOURCE_DIR" apply --unidiff-zero "$MSPLAT_DIR/$p" ;;
    *)
      git -C "$SOURCE_DIR" apply "$MSPLAT_DIR/$p" ;;
  esac
done

rm -rf "$NATIVE_BUILD_DIR"
cmake -S "$SOURCE_DIR" -B "$NATIVE_BUILD_DIR" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DMSPLAT_BUILD_PYTHON=OFF \
  -DMSPLAT_BUILD_RASTER_TESTS=ON \
  -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
  -DFETCHCONTENT_SOURCE_DIR_NLOHMANN_JSON="$DEPS_DIR/nlohmann-json-3.11.3" \
  -DFETCHCONTENT_SOURCE_DIR_NANOFLANN="$DEPS_DIR/nanoflann-1.5.5" \
  -DFETCHCONTENT_SOURCE_DIR_CLI11="$DEPS_DIR/CLI11-2.4.2"

cmake --build "$NATIVE_BUILD_DIR" --target msplat metallib

if [ "$SKIP_TESTS" -eq 0 ]; then
  cmake --build "$NATIVE_BUILD_DIR" --target msplat_raster_tests msplat_isolation_tests msplat_isolation_mask_tests msplat_production_tile8k_tests
  "$NATIVE_BUILD_DIR/msplat_production_tile8k_tests" "$NATIVE_BUILD_DIR/default.metallib"
  "$NATIVE_BUILD_DIR/msplat_isolation_tests"
  "$NATIVE_BUILD_DIR/msplat_isolation_mask_tests"
  xcrun clang++ -std=c++20 -O2 -I"$TILE_SPAN_TEST_ROOT/include" "$TILE_SPAN_TEST_ROOT/tests/tile_culling_tests.cpp" -o "$NATIVE_BUILD_DIR/tile_span_cpu_tests"
  xcrun -sdk macosx metal -std=metal3.1 -c "$TILE_SPAN_TEST_ROOT/src/tile_culling.metal" -o "$NATIVE_BUILD_DIR/tile_span_property.air"
  xcrun -sdk macosx metallib "$NATIVE_BUILD_DIR/tile_span_property.air" -o "$NATIVE_BUILD_DIR/tile_span_property.metallib"
  xcrun clang++ -std=c++20 -O2 -fobjc-arc -I"$TILE_SPAN_TEST_ROOT/include" "$TILE_SPAN_TEST_ROOT/tests/gpu_tile_culling_tests.mm" "$TILE_SPAN_TEST_ROOT/src/gpu_tile_culling.mm" -framework Foundation -framework Metal -o "$NATIVE_BUILD_DIR/tile_span_metal_tests"
  "$NATIVE_BUILD_DIR/tile_span_cpu_tests"
  "$NATIVE_BUILD_DIR/tile_span_metal_tests" "$NATIVE_BUILD_DIR/tile_span_property.metallib"
  "$NATIVE_BUILD_DIR/msplat_raster_tests" --prefix-oracle
  "$NATIVE_BUILD_DIR/msplat_raster_tests" --radix-oracle
  "$NATIVE_BUILD_DIR/msplat_raster_tests" --quaternion-vjp
  "$NATIVE_BUILD_DIR/msplat_raster_tests" --projection-vjp
fi

rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR/bin"
install -m 0755 "$NATIVE_BUILD_DIR/msplat" "$STAGE_DIR/bin/easysplat-train"
install -m 0644 "$NATIVE_BUILD_DIR/default.metallib" "$STAGE_DIR/bin/default.metallib"
install -m 0644 "$SOURCE_DIR/LICENSE" "$STAGE_DIR/LICENSE"
codesign --force --sign - --timestamp=none "$STAGE_DIR/bin/easysplat-train"

"$PYTHON_BIN" - "$STAGE_DIR/build_info.json" "$MSPLAT_REPO" "$MSPLAT_COMMIT" "$MSPLAT_VERSION" \
  "$SOURCE_TREE_SHA256" "$STAGE_DIR/bin/easysplat-train" "$STAGE_DIR/bin/default.metallib" \
  "$(xcrun clang++ --version | head -n 1)" "$(cmake --version | head -n 1)" "$(ninja --version)" \
  "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" <<'PY'
import hashlib, json, sys
from pathlib import Path

out, repo, commit, version, tree_sha, exe, metallib, cc, cm, nj, ts = sys.argv[1:]
sha = lambda p: hashlib.sha256(Path(p).read_bytes()).hexdigest()
payload = {
    "toolchain_name": "msplat",
    "source_url": repo,
    "source_commit": commit,
    "source_version": version,
    "source_tree_sha256": tree_sha,
    "executable_sha256": sha(exe),
    "metallib_sha256": sha(metallib),
    "compiler": cc,
    "cmake": cm,
    "ninja": nj,
    "deployment_target": "macOS 15.0",
    "build_configuration": "Release",
    "build_timestamp": ts,
}
Path(out).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
PY

"$ROOT/scripts/toolchain/validate_native_msplat.sh" --source "$STAGE_DIR"
rm -rf "$INSTALL_DIR"
mkdir -p "$(dirname "$INSTALL_DIR")"
mv "$STAGE_DIR" "$INSTALL_DIR"
echo "msplat ready at $INSTALL_DIR"

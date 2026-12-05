#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$ROOT/Toolchains/build/colmap"
SRC="$WORK/src"
BUILD="$WORK/build"
STAGE="$WORK/install.stage.$$"
INSTALL="$WORK/install"
CERES_INSTALL="$ROOT/Toolchains/build/ceres/install"
OPENIMAGEIO_INSTALL="$ROOT/Toolchains/build/openimageio/install"
COLMAP_SUPPORT_INSTALL="$ROOT/Toolchains/build/colmap-support/install"
COLMAP_PATCH="$ROOT/scripts/toolchain/patches/colmap-4.1.1-easysplat.patch"
RETRIEVER_H="$ROOT/Tools/NativeColmap/local_vocab_retriever.h"
RETRIEVER_CC="$ROOT/Tools/NativeColmap/local_vocab_retriever.cc"

COLMAP_REPO="https://github.com/colmap/colmap.git"
COLMAP_COMMIT="a0d785fba74b2664f31edc4a29026a8b27c00f67"
COLMAP_VERSION="4.1.1"
POSELIB_URL="https://github.com/PoseLib/PoseLib/archive/fa7280fee27f97aff31ae7f98bab7f583fac7d08.zip"
POSELIB_COMMIT="fa7280fee27f97aff31ae7f98bab7f583fac7d08"
POSELIB_SHA256="5408d4ae8ce367cb2f076bc2f0f6f78abd3573d2c015304b04e46f23455f5b"
FAISS_URL="https://github.com/facebookresearch/faiss/archive/refs/tags/v1.14.3.zip"
FAISS_COMMIT="0ca9df4792b173d573044ee14ca0704780176e82"
FAISS_VERSION="1.14.3"
FAISS_SHA256="fdb01044e707caa7e16d009a8ed11816aebe17fefbccb428c495486e28e6046d"

die() {
  echo "COLMAP build failed: $*" >&2
  exit 1
}

cleanup() {
  rm -rf "$STAGE"
}
trap cleanup EXIT

[ "$#" -eq 0 ] || die "usage: build_colmap.sh"
[ "$(uname -m)" = "arm64" ] || die "requires arm64 macOS"
[ -d "$COLMAP_SUPPORT_INSTALL" ] || die "colmap-support must be built first"
[ -d "$CERES_INSTALL/share/eigen3/cmake" ] || die "ceres must be built first"
[ -s "$OPENIMAGEIO_INSTALL/lib/cmake/OpenImageIO/OpenImageIOConfig.cmake" ] || die "openimageio must be built first"
[ -s "$COLMAP_PATCH" ] || die "missing patch: $COLMAP_PATCH"

CMAKE_BIN="$(command -v cmake)"
GIT_BIN="$(command -v git)"
NINJA_BIN="$(command -v ninja)"
PYTHON_BIN="$(xcrun --find python3)"
CLANG_BIN="$(xcrun --find clang)"
CLANGXX_BIN="$(xcrun --find clang++)"
LD_BIN="$(xcrun --find ld)"
AR_BIN="$(xcrun --find ar)"
RANLIB_BIN="$(xcrun --find ranlib)"
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"
MACOS_SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"

export LC_ALL=C LANG=C TZ=UTC MACOSX_DEPLOYMENT_TARGET=15.0
unset DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH || true

rm -rf "$SRC" "$BUILD" "$STAGE"
mkdir -p "$WORK" "$STAGE/bin" "$STAGE/licenses/COLMAP"

"$GIT_BIN" clone --filter=blob:none --no-checkout "$COLMAP_REPO" "$SRC"
"$GIT_BIN" -C "$SRC" fetch --depth 1 --force origin "$COLMAP_COMMIT"
"$GIT_BIN" -C "$SRC" checkout --detach --force "$COLMAP_COMMIT"
"$GIT_BIN" -C "$SRC" clean -ffdqx
[ "$("$GIT_BIN" -C "$SRC" rev-parse HEAD)" = "$COLMAP_COMMIT" ] || die "commit mismatch"

"$GIT_BIN" -C "$SRC" apply --index "$COLMAP_PATCH"
cp "$RETRIEVER_H" "$SRC/src/colmap/exe/local_vocab_retriever.h"
cp "$RETRIEVER_CC" "$SRC/src/colmap/exe/local_vocab_retriever.cc"

PREFIX_PATH="$CERES_INSTALL;$OPENIMAGEIO_INSTALL;$COLMAP_SUPPORT_INSTALL"
IGNORE_PREFIXES="/opt/homebrew/opt/ceres-solver;/opt/homebrew/opt/suite-sparse;/opt/homebrew/opt/openimageio;/usr/local/opt/ceres-solver;/usr/local/opt/suite-sparse;/usr/local/opt/openimageio"
PREFIX_MAP="-ffile-prefix-map=${ROOT}=/easysplat -fdebug-prefix-map=${ROOT}=/easysplat"

"$CMAKE_BIN" -S "$SRC" -B "$BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$CLANG_BIN" \
  -DCMAKE_CXX_COMPILER="$CLANGXX_BIN" \
  -DCMAKE_OBJCXX_COMPILER="$CLANGXX_BIN" \
  -DCMAKE_LINKER="$LD_BIN" \
  -DCMAKE_AR="$AR_BIN" \
  -DCMAKE_RANLIB="$RANLIB_BIN" \
  -DCMAKE_MAKE_PROGRAM="$NINJA_BIN" \
  -DCMAKE_INSTALL_PREFIX="$STAGE" \
  -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON \
  -DCMAKE_INSTALL_RPATH='@executable_path/../lib' \
  -DCMAKE_INSTALL_RPATH_USE_LINK_PATH=OFF \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_OSX_SYSROOT="$MACOS_SDK" \
  -DCMAKE_C_FLAGS="$PREFIX_MAP" \
  -DCMAKE_CXX_FLAGS="$PREFIX_MAP" \
  -DCMAKE_OBJCXX_FLAGS="$PREFIX_MAP" \
  -DCMAKE_EXE_LINKER_FLAGS=-Wl,-dead_strip \
  -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF \
  -DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY=OFF \
  -DGIT_EXECUTABLE="$GIT_BIN" \
  -DCMAKE_PREFIX_PATH="$PREFIX_PATH" \
  -DCMAKE_IGNORE_PREFIX_PATH="$IGNORE_PREFIXES" \
  -DOpenMP_ROOT="$COLMAP_SUPPORT_INSTALL" \
  -DBoost_ROOT="$COLMAP_SUPPORT_INSTALL" \
  -DOpenImageIO_DIR="$OPENIMAGEIO_INSTALL/lib/cmake/OpenImageIO" \
  -DEigen3_DIR="$CERES_INSTALL/share/eigen3/cmake" \
  -Dgflags_DIR="$COLMAP_SUPPORT_INSTALL/lib/cmake/gflags" \
  -Dglog_DIR="$COLMAP_SUPPORT_INSTALL/lib/cmake/glog" \
  -DCeres_DIR="$CERES_INSTALL/lib/cmake/Ceres" \
  -DGUI_ENABLED=OFF -DCUDA_ENABLED=OFF -DOPENGL_ENABLED=OFF -DMVS_ENABLED=OFF \
  -DCGAL_ENABLED=OFF -DLSD_ENABLED=OFF -DONNX_ENABLED=OFF -DFETCH_ONNX=OFF \
  -DDOWNLOAD_ENABLED=OFF -DCASPAR_ENABLED=OFF -DTESTS_ENABLED=OFF -DBENCHMARK_ENABLED=OFF \
  -DALL_SOURCE_TARGET=OFF -DFETCH_POSELIB=ON -DFETCH_FAISS=ON \
  -DFAISS_ENABLE_GPU=OFF -DFAISS_ENABLE_METAL=OFF -DFAISS_ENABLE_PYTHON=OFF \
  -DFAISS_ENABLE_MKL=OFF -DFAISS_OPT_LEVEL=generic

"$CMAKE_BIN" --build "$BUILD" --target colmap_main --parallel "$(sysctl -n hw.ncpu)"

install -m 0755 "$BUILD/src/colmap/exe/colmap" "$STAGE/bin/colmap"
codesign --force --sign - --timestamp=none "$STAGE/bin/colmap"

stage_license() {
  local dir="$1" dest="$2" found
  found="$(find "$dir" -maxdepth 1 -type f -iname 'LICENSE*' | LC_ALL=C sort | head -n 1)"
  [ -n "$found" ] || die "missing license in $dir"
  install -m 0644 "$found" "$dest"
}

install -m 0644 "$SRC/COPYING.txt" "$STAGE/licenses/COLMAP/COPYING.txt"
install -m 0644 "$SRC/src/thirdparty/VLFeat/LICENSE" "$STAGE/licenses/COLMAP/VLFeat-LICENSE"
stage_license "$BUILD/_deps/poselib-src" "$STAGE/licenses/COLMAP/PoseLib-LICENSE"
stage_license "$BUILD/_deps/faiss-src" "$STAGE/licenses/COLMAP/FAISS-LICENSE"

"$PYTHON_BIN" - "$STAGE" "$COLMAP_REPO" "$COLMAP_COMMIT" "$COLMAP_VERSION" "$MACOS_SDK_VERSION" \
  "$POSELIB_URL" "$POSELIB_COMMIT" "$POSELIB_SHA256" \
  "$FAISS_URL" "$FAISS_COMMIT" "$FAISS_VERSION" "$FAISS_SHA256" <<'PY'
import hashlib, json, sys
from pathlib import Path

root = Path(sys.argv[1])
repo, commit, version, sdk_ver, p_url, p_commit, p_sha, f_url, f_commit, f_ver, f_sha = sys.argv[2:]
bin_sha = hashlib.sha256((root / "bin/colmap").read_bytes()).hexdigest()
payload = {
    "schema_version": 2,
    "toolchain_name": "colmap",
    "source_url": repo,
    "source_commit": commit,
    "source_version": version,
    "license": "BSD-3-Clause",
    "executable_sha256": bin_sha,
    "enabled_capabilities": [
        "feature_extractor", "matches_importer", "local_vocab_retriever", "mapper",
        "point_triangulator", "bundle_adjuster", "model_analyzer",
        "image_undistorter", "model_converter",
    ],
    "build_options": {
        "architecture": "arm64",
        "build_type": "Release",
        "deployment_target": "15.0",
        "faiss_opt_level": "generic",
        "gpu": False,
        "mvs": False,
        "sdk_version": sdk_ver,
        "sift_metal": True,
        "tests": False,
    },
    "dependencies": {
        "faiss": {"source_url": f_url, "source_commit": f_commit, "source_version": f_ver, "source_archive_sha256": f_sha, "license": "MIT", "license_files": ["licenses/COLMAP/FAISS-LICENSE"], "linkage": "compiled-in"},
        "poselib": {"source_url": p_url, "source_commit": p_commit, "source_version": p_commit, "source_archive_sha256": p_sha, "license": "BSD-3-Clause", "license_files": ["licenses/COLMAP/PoseLib-LICENSE"], "linkage": "compiled-in"},
    },
}
(root / "build_info.json").write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
PY

rm -rf "$INSTALL"
mv "$STAGE" "$INSTALL"
echo "COLMAP installed to: $INSTALL"

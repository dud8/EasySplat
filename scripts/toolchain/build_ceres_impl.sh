#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$ROOT/Toolchains/build/ceres"
DOWNLOADS="$WORK/downloads"
SOURCES="$WORK/sources"
BUILDS="$WORK/builds"
LOGS="$WORK/logs"
STAGE="$WORK/install.stage.$$"
INSTALL="$WORK/install"
SUPPORT="$ROOT/Toolchains/build/colmap-support/install"
LOCK="$ROOT/scripts/toolchain/ceres-lock.json"
PATCH_FILE="$ROOT/scripts/toolchain/patches/ceres-2.2.0-wave4.patch"
EXTRACTOR="$ROOT/scripts/toolchain/safe_extract_source.py"
DEPLOYMENT_TARGET="15.0"

die() {
  echo "Ceres build failed: $*" >&2
  exit 1
}

cleanup() {
  rm -rf "$STAGE"
}
trap cleanup EXIT

if [ "${1:-}" = "--validate-only" ]; then
  PREFIX="${2:-$INSTALL}"
  [ -s "$PREFIX/lib/libceres.a" ] || die "missing libceres.a at $PREFIX"
  [ -d "$PREFIX/share/eigen3/cmake" ] || die "missing Eigen3 cmake at $PREFIX"
  [ -s "$PREFIX/build_info.json" ] || die "missing build_info.json at $PREFIX"
  exit 0
fi

[ "$#" -eq 0 ] || die "usage: build_ceres.sh [--validate-only <prefix>]"
[ "$(uname -m)" = "arm64" ] || die "requires arm64 macOS"
[ -d "$SUPPORT/lib/cmake/glog" ] || die "colmap-support must be built first"

CMAKE_BIN="$(command -v cmake)"
NINJA_BIN="$(command -v ninja)"
RG_BIN="$(command -v rg)"
PYTHON_BIN="$(xcrun --find python3)"
CLANG_BIN="$(xcrun --find clang)"
CLANGXX_BIN="$(xcrun --find clang++)"
AR_BIN="$(xcrun --find ar)"
RANLIB_BIN="$(xcrun --find ranlib)"
LD_BIN="$(xcrun --find ld)"
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"

export LC_ALL=C LANG=C TZ=UTC MACOSX_DEPLOYMENT_TARGET=15.0 ZERO_AR_DATE=1 SOURCE_DATE_EPOCH=0
export PKG_CONFIG_PATH="" PKG_CONFIG_LIBDIR="/dev/null"
unset DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH DYLD_FRAMEWORK_PATH || true

COMMON_C_FLAGS="-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET -isysroot $MACOS_SDK -ffile-prefix-map=$ROOT=/easysplat-source -fdebug-prefix-map=$ROOT=/easysplat-source -ffile-prefix-map=$SUPPORT=/easysplat-support -fdebug-prefix-map=$SUPPORT=/easysplat-support"
COMMON_CXX_FLAGS="$COMMON_C_FLAGS -DEIGEN_MPL2_ONLY"
COMMON_LINK_FLAGS="-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET -isysroot $MACOS_SDK"

load_pin() {
  local name="$1" values
  values="$("$PYTHON_BIN" - "$LOCK" "$name" <<'PY'
import json, sys
from pathlib import Path
entry = json.loads(Path(sys.argv[1]).read_text())["dependencies"][sys.argv[2]]
print("\t".join((entry["version"], entry["commit"], entry["source"]["url"], entry["source"]["sha256"], entry["license"])))
PY
)"
  IFS=$'\t' read -r _ _ PIN_URL PIN_SHA256 _ <<<"$values"
}

prepare_source() {
  local name="$1" archive="$DOWNLOADS/$1.archive" dest="$SOURCES/$1" tmp="$SOURCES/$1.extract.$$"
  load_pin "$name"
  mkdir -p "$DOWNLOADS" "$SOURCES"
  if [ ! -f "$archive" ] || [ "$(shasum -a 256 "$archive" | awk '{print $1}')" != "$PIN_SHA256" ]; then
    rm -f "$archive" "$archive.tmp.$$"
    curl --proto '=https' --tlsv1.2 -fL --retry 3 --retry-delay 2 -o "$archive.tmp.$$" "$PIN_URL"
    [ "$(shasum -a 256 "$archive.tmp.$$" | awk '{print $1}')" = "$PIN_SHA256" ] || die "sha256 mismatch: $name"
    mv "$archive.tmp.$$" "$archive"
  fi
  rm -rf "$tmp" "$dest"
  mkdir -p "$tmp"
  local extracted
  extracted="$("$PYTHON_BIN" "$EXTRACTOR" "$archive" "$tmp")"
  mv "$extracted" "$dest"
  rm -rf "$tmp"
  PREPARED_SOURCE="$dest"
}

cmake_common() {
  local source="$1" build="$2"
  shift 2
  "$CMAKE_BIN" -S "$source" -B "$build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$STAGE" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DCMAKE_OSX_SYSROOT="$MACOS_SDK" \
    -DCMAKE_C_COMPILER="$CLANG_BIN" \
    -DCMAKE_CXX_COMPILER="$CLANGXX_BIN" \
    -DCMAKE_AR="$AR_BIN" \
    -DCMAKE_RANLIB="$RANLIB_BIN" \
    -DCMAKE_LINKER="$LD_BIN" \
    -DCMAKE_MAKE_PROGRAM="$NINJA_BIN" \
    -DCMAKE_C_FLAGS="$COMMON_C_FLAGS" \
    -DCMAKE_CXX_FLAGS="$COMMON_CXX_FLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_SHARED_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_MODULE_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_PREFIX_PATH="$STAGE;$SUPPORT" \
    '-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local' \
    -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF \
    -DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY=OFF \
    -DCMAKE_FIND_USE_CMAKE_ENVIRONMENT_PATH=OFF \
    -DCMAKE_EXPORT_NO_PACKAGE_REGISTRY=ON \
    -DPython3_EXECUTABLE="$PYTHON_BIN" \
    "$@"
}

rm -rf "$STAGE" "$BUILDS" "$LOGS"
mkdir -p "$DOWNLOADS" "$SOURCES" "$BUILDS" "$LOGS" "$STAGE"

prepare_source eigen
cmake_common "$PREPARED_SOURCE" "$BUILDS/eigen" \
  -DBUILD_TESTING=OFF -DEIGEN_BUILD_DOC=OFF -DEIGEN_BUILD_PKGCONFIG=OFF \
  -DCMAKE_Fortran_COMPILER=NOTFOUND 2>&1 | tee "$LOGS/eigen.log"
"$CMAKE_BIN" --build "$BUILDS/eigen" --target install --parallel "$(sysctl -n hw.ncpu)" 2>&1 | tee -a "$LOGS/eigen.log"

prepare_source ceres
CERES_SRC="$PREPARED_SOURCE"
/usr/bin/patch --posix -f -F 0 -p1 -d "$CERES_SRC" < "$PATCH_FILE"

cmake_common "$CERES_SRC" "$BUILDS/ceres" \
  -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF \
  -DBUILD_BENCHMARKS=OFF -DBUILD_DOCUMENTATION=OFF \
  -DSUITESPARSE=OFF -DACCELERATESPARSE=ON -DEIGENSPARSE=ON -DEIGENMETIS=OFF \
  -DUSE_CUDA=OFF -DMINIGLOG=OFF -DGFLAGS=ON -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DEigen3_DIR="$STAGE/share/eigen3/cmake" \
  -Dgflags_DIR="$SUPPORT/lib/cmake/gflags" \
  -Dglog_DIR="$SUPPORT/lib/cmake/glog" 2>&1 | tee "$LOGS/ceres.log"
"$CMAKE_BIN" --build "$BUILDS/ceres" --target install --parallel "$(sysctl -n hw.ncpu)" 2>&1 | tee -a "$LOGS/ceres.log"

rm -rf \
  "${STAGE:?}/bin" "$STAGE/share/doc" "$STAGE/share/man" "$STAGE/lib/pkgconfig" \
  "$STAGE/include/eigen3/unsupported" \
  "$STAGE/include/eigen3/Eigen/"{Cholmod,Metis,Pardiso,PaStiX,SPQR,SuperLU,UmfPack}Support \
  "$STAGE/include/eigen3/Eigen/src/"{Cholmod,Metis,Pardiso,PaStiX,SPQR,SuperLU,UmfPack}Support
find "$STAGE" -type d -empty -delete

"$AR_BIN" -d "$STAGE/lib/libceres.a" \
  cuda_block_sparse_crs_view.cc.o cuda_partitioned_block_sparse_crs_view.cc.o \
  cuda_block_structure.cc.o cuda_sparse_matrix.cc.o cuda_vector.cc.o \
  float_suitesparse.cc.o suitesparse.cc.o 2>/dev/null || true
"$RANLIB_BIN" "$STAGE/lib/libceres.a"

mkdir -p "$STAGE/licenses/Ceres" "$STAGE/licenses/Eigen"
install -m 0644 "$SOURCES/ceres/LICENSE" "$STAGE/licenses/Ceres/LICENSE"
for name in COPYING.APACHE COPYING.BSD COPYING.GPL COPYING.LGPL COPYING.MINPACK COPYING.MPL2 COPYING.README; do
  install -m 0644 "$SOURCES/eigen/$name" "$STAGE/licenses/Eigen/$name"
done

"$PYTHON_BIN" - "$LOCK" "$STAGE" <<'PY'
import hashlib, json, sys
from pathlib import Path
lock = json.loads(Path(sys.argv[1]).read_text())
root = Path(sys.argv[2])
deps = {
    "ceres": {
        "source_url": lock["dependencies"]["ceres"]["source"]["url"],
        "source_sha256": lock["dependencies"]["ceres"]["source"]["sha256"],
        "source_version": lock["dependencies"]["ceres"]["version"],
        "source_commit": lock["dependencies"]["ceres"]["commit"],
        "license": lock["dependencies"]["ceres"]["license"],
        "license_files": ["licenses/Ceres/LICENSE"],
        "linkage": "static",
    },
    "eigen": {
        "source_url": lock["dependencies"]["eigen"]["source"]["url"],
        "source_sha256": lock["dependencies"]["eigen"]["source"]["sha256"],
        "source_version": lock["dependencies"]["eigen"]["version"],
        "source_commit": lock["dependencies"]["eigen"]["commit"],
        "license": lock["dependencies"]["eigen"]["license"],
        "license_files": ["licenses/Eigen/COPYING.MPL2"],
        "linkage": "header-only",
    },
}
payload = {
    "schema_version": 1,
    "toolchain_name": "ceres-static",
    "deployment_target": "macOS 15.0",
    "architecture": "arm64",
    "dependencies": deps,
    "library_sha256": {"lib/libceres.a": hashlib.sha256((root / "lib/libceres.a").read_bytes()).hexdigest()},
}
(root / "build_info.json").write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
PY

rm -rf "$INSTALL"
mv "$STAGE" "$INSTALL"
echo "Ceres installed to: $INSTALL"

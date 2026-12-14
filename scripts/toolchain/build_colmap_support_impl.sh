#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$ROOT/Toolchains/build/colmap-support"
DOWNLOADS="$WORK/downloads"
SOURCES="$WORK/sources"
BUILDS="$WORK/builds"
LOGS="$WORK/logs"
STAGE="$WORK/install.stage.$$"
INSTALL="$WORK/install"
LOCK="$ROOT/scripts/toolchain/colmap-support-lock.json"
EXTRACTOR="$ROOT/scripts/toolchain/safe_extract_source.py"
DEPLOYMENT_TARGET="15.0"

die() {
  echo "COLMAP support build failed: $*" >&2
  exit 1
}

cleanup() {
  rm -rf "$STAGE"
}
trap cleanup EXIT

[ "$#" -eq 0 ] || die "usage: build_colmap_support.sh"
[ "$(uname -m)" = "arm64" ] || die "requires arm64 macOS"

for cmd in cmake ninja rg curl; do
  command -v "$cmd" >/dev/null 2>&1 || die "missing required tool: $cmd"
done

CMAKE_BIN="$(command -v cmake)"
NINJA_BIN="$(command -v ninja)"
PYTHON_BIN="$(xcrun --find python3)"
CLANG_BIN="$(xcrun --find clang)"
CLANGXX_BIN="$(xcrun --find clang++)"
AR_BIN="$(xcrun --find ar)"
RANLIB_BIN="$(xcrun --find ranlib)"
LD_BIN="$(xcrun --find ld)"
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"
MACOS_SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"

export LC_ALL=C LANG=C TZ=UTC MACOSX_DEPLOYMENT_TARGET=15.0 ZERO_AR_DATE=1 SOURCE_DATE_EPOCH=0
export PKG_CONFIG_PATH="" PKG_CONFIG_LIBDIR="/dev/null"
unset DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH DYLD_FRAMEWORK_PATH || true

COMMON_C_FLAGS="-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET -isysroot $MACOS_SDK -ffile-prefix-map=$ROOT=/easysplat-source -fdebug-prefix-map=$ROOT=/easysplat-source"
COMMON_CXX_FLAGS="$COMMON_C_FLAGS"
COMMON_LINK_FLAGS="-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET -isysroot $MACOS_SDK"

load_pin() {
  local name="$1" values
  values="$("$PYTHON_BIN" - "$LOCK" "$name" <<'PY'
import json, sys
from pathlib import Path
entry = json.loads(Path(sys.argv[1]).read_text())["dependencies"][sys.argv[2]]
print("\t".join((entry["version"], entry["source"]["url"], entry["source"]["sha256"], entry["license"])))
PY
)"
  IFS=$'\t' read -r PIN_VERSION PIN_URL PIN_SHA256 PIN_LICENSE <<<"$values"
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

cmake_build_install() {
  local name="$1" source="$2"
  shift 2
  local build="$BUILDS/$name" log="$LOGS/$name.log"
  rm -rf "$build"
  "$CMAKE_BIN" -S "$source" -B "$build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$STAGE" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_OSX_SYSROOT="$MACOS_SDK" \
    -DCMAKE_C_COMPILER="$CLANG_BIN" \
    -DCMAKE_CXX_COMPILER="$CLANGXX_BIN" \
    -DCMAKE_AR="$AR_BIN" \
    -DCMAKE_RANLIB="$RANLIB_BIN" \
    -DCMAKE_LINKER="$LD_BIN" \
    -DCMAKE_MAKE_PROGRAM="$NINJA_BIN" \
    -DCMAKE_C_FLAGS="$COMMON_C_FLAGS" \
    -DCMAKE_CXX_FLAGS="$COMMON_CXX_FLAGS" \
    -DCMAKE_ASM_FLAGS="$COMMON_C_FLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_SHARED_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_MODULE_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_PREFIX_PATH="$STAGE" \
    '-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local' \
    -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF \
    -DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY=OFF \
    -DCMAKE_FIND_USE_CMAKE_ENVIRONMENT_PATH=OFF \
    -DCMAKE_EXPORT_NO_PACKAGE_REGISTRY=ON \
    "$@" 2>&1 | tee "$log"
  "$CMAKE_BIN" --build "$build" --target install --parallel "$(sysctl -n hw.ncpu)" 2>&1 | tee -a "$log"
}

build_boost() {
  prepare_source boost
  local source="$PREPARED_SOURCE" build="$BUILDS/boost" log="$LOGS/boost.log"
  local user_config="$build/user-config.jam"
  rm -rf "$build"
  mkdir -p "$build"
  printf 'using clang : easysplat : "%s" ;\n' "$CLANGXX_BIN" > "$user_config"
  (
    cd "$source"
    CC="$CLANG_BIN" CXX="$CLANGXX_BIN" ./bootstrap.sh \
      --prefix="$STAGE" \
      --with-libraries=atomic,chrono,container,date_time,graph,program_options,thread
    ./b2 -q -d2 \
      --ignore-site-config \
      --user-config="$user_config" \
      --build-dir="$build" \
      --prefix="$STAGE" \
      toolset=clang-easysplat \
      cxxstd=17 \
      architecture=arm \
      address-model=64 \
      target-os=darwin \
      variant=release \
      threading=multi \
      link=static \
      runtime-link=shared \
      visibility=hidden \
      --layout=system \
      cflags="$COMMON_C_FLAGS" \
      cxxflags="$COMMON_CXX_FLAGS" \
      linkflags="$COMMON_LINK_FLAGS" \
      install
  ) >"$log" 2>&1 || { tail -n 100 "$log" >&2; die "Boost build failed"; }
}

build_gflags() {
  prepare_source gflags
  cmake_build_install gflags "$PREPARED_SOURCE" \
    -DBUILD_SHARED_LIBS=OFF -DGFLAGS_BUILD_SHARED_LIBS=OFF -DGFLAGS_BUILD_STATIC_LIBS=ON \
    -DGFLAGS_BUILD_gflags_LIB=ON -DGFLAGS_BUILD_gflags_nothreads_LIB=OFF \
    -DGFLAGS_BUILD_TESTING=OFF -DGFLAGS_BUILD_PACKAGING=OFF \
    -DREGISTER_BUILD_DIR=OFF -DREGISTER_INSTALL_PREFIX=OFF
}

build_glog() {
  prepare_source glog
  cmake_build_install glog "$PREPARED_SOURCE" \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DWITH_GFLAGS=ON \
    -DWITH_GTEST=OFF -DWITH_UNWIND=none -Dgflags_DIR="$STAGE/lib/cmake/gflags"
}

build_libomp() {
  prepare_source libomp
  [ -d "$PREPARED_SOURCE/openmp" ] || die "LLVM archive missing openmp/"
  cmake_build_install libomp "$PREPARED_SOURCE/openmp" \
    -DBUILD_SHARED_LIBS=ON -DLIBOMP_ENABLE_SHARED=ON \
    -DLIBOMP_USE_ITT_NOTIFY=OFF -DLIBOMP_INSTALL_ALIASES=OFF \
    -DLIBOMP_OMPT_SUPPORT=OFF -DLIBOMP_USE_HWLOC=OFF \
    -DLIBOMP_ENABLE_ASSERTIONS=OFF -DOPENMP_ENABLE_LIBOMPTARGET=OFF \
    -DPython3_EXECUTABLE="$PYTHON_BIN" -DCMAKE_INSTALL_NAME_DIR=@rpath
}

rm -rf "$STAGE" "$BUILDS" "$LOGS"
mkdir -p "$DOWNLOADS" "$SOURCES" "$BUILDS" "$LOGS" "$STAGE"

build_boost
build_gflags
build_glog
build_libomp

rm -rf "${STAGE:?}/bin" "$STAGE/share/doc" "$STAGE/share/man" "$STAGE/lib/pkgconfig"
find "$STAGE" -type d -empty -delete

"$PYTHON_BIN" - "$STAGE" <<'PY'
import re, sys
from pathlib import Path
root = Path(sys.argv[1])
pattern = re.compile(
    r"\n# If the computed and the original directories are symlink-equivalent, use original\n"
    r"if\(EXISTS \"[^\"]+\"\)\n"
    r"  get_filename_component\(_BOOST_CMAKEDIR_ORIGINAL \"[^\"]+\" REALPATH\)\n"
    r"  if\(_BOOST_CMAKEDIR STREQUAL _BOOST_CMAKEDIR_ORIGINAL\)\n"
    r"    set\(_BOOST_CMAKEDIR \"[^\"]+\"\)\n"
    r"  endif\(\)\n"
    r"  unset\(_BOOST_CMAKEDIR_ORIGINAL\)\n"
    r"endif\(\)\n"
)
for path in sorted((root / "lib/cmake").glob("boost_*-*/boost_*-config.cmake")):
    path.write_text(pattern.sub("\n", path.read_text(encoding="utf-8")), encoding="utf-8")
PY

LIBOMP="$STAGE/lib/libomp.dylib"
[ -f "$LIBOMP" ] || die "missing libomp.dylib"
install_name_tool -id @rpath/libomp.dylib "$LIBOMP"
codesign --force --sign - --timestamp=none "$LIBOMP"

mkdir -p "$STAGE/licenses/COLMAPSupport"
install -m 0644 "$SOURCES/boost/LICENSE_1_0.txt" "$STAGE/licenses/COLMAPSupport/Boost-LICENSE_1_0.txt"
install -m 0644 "$SOURCES/gflags/COPYING.txt" "$STAGE/licenses/COLMAPSupport/gflags-COPYING.txt"
install -m 0644 "$SOURCES/glog/COPYING" "$STAGE/licenses/COLMAPSupport/glog-COPYING"
install -m 0644 "$SOURCES/libomp/openmp/LICENSE.TXT" "$STAGE/licenses/COLMAPSupport/OpenMP-LICENSE.txt"

"$PYTHON_BIN" - "$LOCK" "$STAGE" "$MACOS_SDK_VERSION" <<'PY'
import hashlib, json, sys
from pathlib import Path

lock = json.loads(Path(sys.argv[1]).read_text())
root = Path(sys.argv[2])
sdk_version = sys.argv[3]
linkage = {"boost": "static", "gflags": "static", "glog": "static", "libomp": "shared"}
license_files = {
    "boost": ["licenses/COLMAPSupport/Boost-LICENSE_1_0.txt"],
    "gflags": ["licenses/COLMAPSupport/gflags-COPYING.txt"],
    "glog": ["licenses/COLMAPSupport/glog-COPYING"],
    "libomp": ["licenses/COLMAPSupport/OpenMP-LICENSE.txt"],
}
deps = {
    name: {
        "source_url": lock["dependencies"][name]["source"]["url"],
        "source_sha256": lock["dependencies"][name]["source"]["sha256"],
        "source_version": lock["dependencies"][name]["version"],
        "license": lock["dependencies"][name]["license"],
        "license_files": license_files[name],
        "linkage": linkage[name],
    }
    for name in ("boost", "gflags", "glog", "libomp")
}
libs = {
    p.relative_to(root).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
    for p in sorted((root / "lib").glob("*"))
    if p.is_file() and p.suffix in {".a", ".dylib"}
}
payload = {
    "schema_version": 1,
    "toolchain_name": "colmap-support",
    "deployment_target": "macOS 15.0",
    "architecture": "arm64",
    "macos_sdk": sdk_version,
    "dependencies": deps,
    "library_sha256": libs,
}
(root / "build_info.json").write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
PY

rm -rf "$INSTALL"
mv "$STAGE" "$INSTALL"
echo "COLMAP support installed to: $INSTALL"

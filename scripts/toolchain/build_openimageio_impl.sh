#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$ROOT/Toolchains/build/openimageio"
DOWNLOADS="$WORK/downloads"
SOURCES="$WORK/sources"
BUILDS="$WORK/builds"
LOGS="$WORK/logs"
STAGE="$WORK/install.stage.$$"
PRUNED="$WORK/install.pruned.$$"
INSTALL="$WORK/install"
SUPPORT="$ROOT/Toolchains/build/colmap-support/install"
LOCK="$ROOT/scripts/toolchain/openimageio-lock.json"
EXTRACTOR="$ROOT/scripts/toolchain/safe_extract_source.py"
DEPLOYMENT_TARGET="15.0"

die() {
  echo "OpenImageIO build failed: $*" >&2
  exit 1
}

cleanup() {
  rm -rf "$STAGE" "$PRUNED"
}
trap cleanup EXIT

if [ "${1:-}" = "--validate-only" ]; then
  PREFIX="${2:-$INSTALL}"
  for lib in libOpenImageIO.a libOpenImageIO_Util.a libImath-3_2.a libjpeg.a libpng16.a; do
    [ -s "$PREFIX/lib/$lib" ] || die "missing $lib at $PREFIX"
  done
  [ -s "$PREFIX/lib/cmake/OpenImageIO/OpenImageIOConfig.cmake" ] || die "missing OpenImageIOConfig.cmake at $PREFIX"
  [ -s "$PREFIX/build_info.json" ] || die "missing build_info.json at $PREFIX"
  exit 0
fi

[ "$#" -eq 0 ] || die "usage: build_openimageio.sh [--validate-only <prefix>]"
[ "$(uname -m)" = "arm64" ] || die "requires arm64 macOS"
[ -f "$SUPPORT/lib/libboost_thread.a" ] || die "colmap-support must be built first"

CMAKE_BIN="$(command -v cmake)"
NINJA_BIN="$(command -v ninja)"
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

COMMON_C_FLAGS="-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET -isysroot $MACOS_SDK -O3 -DNDEBUG -g0 -ffile-prefix-map=$ROOT=. -fdebug-prefix-map=$ROOT=. -fmacro-prefix-map=$ROOT=."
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

# COLMAP requires OpenImageIO, and upstream OIIO drags in libtiff, OpenEXR, ffmpeg, Qt, etc.
# Stub TIFF tag constants in tiffutils.h, strip non-jpeg/png .imageio plugins, and write a minimal
# OpenImageIOConfig.cmake so it builds in <2 min with zero external dylibs.

install_tiff_free_exif_compatibility() {
  "$PYTHON_BIN" - "$OIIO_SOURCE" <<'PY'
import sys
from pathlib import Path

root = Path(sys.argv[1])
path = root / "src/include/OpenImageIO/tiffutils.h"
text = path.read_text(encoding="utf-8")
start_marker = '''extern "C" {
#include "tiff.h"
}

#include <OpenImageIO/imageio.h>


#ifdef TIFF_VERSION_BIG
// In old versions of TIFF, this was defined in tiff.h.  It's gone from
// "BIG TIFF" (libtiff 4.x), so we just define it here.

struct TIFFHeader {
    uint16_t tiff_magic;  /* magic number (defines byte order) */
    uint16_t tiff_version;/* TIFF version number */
    uint32_t tiff_diroff; /* byte offset to first directory */
};

struct TIFFDirEntry {
    uint16_t tdir_tag;    /* tag ID */
    uint16_t tdir_type;   /* data type -- see TIFFDataType enum */
    uint32_t tdir_count;  /* number of items; length in spec */
    uint32_t tdir_offset; /* byte offset to field data */
};
#endif
'''
replacement = '''#include <cstdint>

#include <OpenImageIO/imageio.h>

// inline TIFF scalar/tag constants so OIIO's EXIF parser compiles without libtiff
#define TIFF_VERSION_BIG 43

enum TIFFDataType {
    TIFF_NOTYPE = 0, TIFF_BYTE = 1, TIFF_ASCII = 2, TIFF_SHORT = 3,
    TIFF_LONG = 4, TIFF_RATIONAL = 5, TIFF_SBYTE = 6, TIFF_UNDEFINED = 7,
    TIFF_SSHORT = 8, TIFF_SLONG = 9, TIFF_SRATIONAL = 10, TIFF_FLOAT = 11,
    TIFF_DOUBLE = 12, TIFF_IFD = 13, TIFF_LONG8 = 16, TIFF_SLONG8 = 17, TIFF_IFD8 = 18,
};

struct TIFFHeader {
    std::uint16_t tiff_magic;
    std::uint16_t tiff_version;
    std::uint32_t tiff_diroff;
};

struct TIFFDirEntry {
    std::uint16_t tdir_tag;
    std::uint16_t tdir_type;
    std::uint32_t tdir_count;
    std::uint32_t tdir_offset;
};

enum : int {
    TIFFTAG_IMAGEWIDTH = 256, TIFFTAG_IMAGELENGTH = 257, TIFFTAG_BITSPERSAMPLE = 258,
    TIFFTAG_COMPRESSION = 259, TIFFTAG_PHOTOMETRIC = 262, TIFFTAG_DOCUMENTNAME = 269,
    TIFFTAG_IMAGEDESCRIPTION = 270, TIFFTAG_MAKE = 271, TIFFTAG_MODEL = 272,
    TIFFTAG_ORIENTATION = 274, TIFFTAG_SAMPLESPERPIXEL = 277, TIFFTAG_XRESOLUTION = 282,
    TIFFTAG_YRESOLUTION = 283, TIFFTAG_PLANARCONFIG = 284, TIFFTAG_PAGENAME = 285,
    TIFFTAG_RESOLUTIONUNIT = 296, TIFFTAG_PAGENUMBER = 297, TIFFTAG_SOFTWARE = 305,
    TIFFTAG_DATETIME = 306, TIFFTAG_ARTIST = 315, TIFFTAG_HOSTCOMPUTER = 316,
    TIFFTAG_YCBCRSUBSAMPLING = 530, TIFFTAG_YCBCRPOSITIONING = 531, TIFFTAG_XMLPACKET = 700,
    TIFFTAG_PIXAR_TEXTUREFORMAT = 33302, TIFFTAG_PIXAR_WRAPMODES = 33303,
    TIFFTAG_PIXAR_FOVCOT = 33304, TIFFTAG_COPYRIGHT = 33432, TIFFTAG_EXIFIFD = 34665,
    TIFFTAG_GPSIFD = 34853, TIFFTAG_INTEROPERABILITYIFD = 40965,
    TIFFTAG_JPEGQUALITY = 65537, TIFFTAG_ZIPQUALITY = 65557,
};
'''
assert text.count(start_marker) == 1, "tiffutils.h upstream block changed"
text = text.replace(start_marker, replacement, 1)
text = text.replace("defined in tiff.h", "defined above", 1)
path.write_text(text, encoding="utf-8")

xmp_path = root / "src/libOpenImageIO/xmp.cpp"
xmp_include = '''extern "C" {
#include "tiff.h"
}

'''
xmp_text = xmp_path.read_text(encoding="utf-8")
assert xmp_text.count(xmp_include) == 1, "xmp.cpp upstream include changed"
xmp_path.write_text(xmp_text.replace(xmp_include, "", 1), encoding="utf-8")
PY
}

install_minimal_embedded_plugin_catalog() {
  "$PYTHON_BIN" - "$OIIO_SOURCE/src/libOpenImageIO/imageioplugin.cpp" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
d_start = text.index("PLUGENTRY(bmp);")
d_end = text.index("\n\n\n#endif  // defined(EMBED_PLUGINS)", d_start)
text = text[:d_start] + "PLUGENTRY(jpeg);\nPLUGENTRY(png);" + text[d_end:]

c_start = text.index("// Declare the most commonly used formats we encounter first")
c_end_marker = "#if !defined(DISABLE_ZFILE)\n    DECLAREPLUG (zfile);\n#endif\n"
c_end = text.index(c_end_marker, c_start) + len(c_end_marker)
text = text[:c_start] + "    DECLAREPLUG (jpeg);\n    DECLAREPLUG (png);\n" + text[c_end:]
path.write_text(text, encoding="utf-8")
PY
}

cmake_configure_and_build() {
  local name="$1" source="$2"
  shift 2
  local build="$BUILDS/$name" log="$LOGS/$name.log"
  rm -rf "$build"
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
    -DCMAKE_ASM_FLAGS="$COMMON_C_FLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_SHARED_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_MODULE_LINKER_FLAGS="$COMMON_LINK_FLAGS" \
    -DCMAKE_PREFIX_PATH="$STAGE;$SUPPORT" \
    '-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local' \
    -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF \
    -DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY=OFF \
    -DCMAKE_FIND_USE_CMAKE_ENVIRONMENT_PATH=OFF \
    -DCMAKE_EXPORT_NO_PACKAGE_REGISTRY=ON \
    -DCMAKE_DISABLE_FIND_PACKAGE_PkgConfig=TRUE \
    -DCMAKE_DISABLE_FIND_PACKAGE_Git=TRUE \
    -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
    -DPython3_EXECUTABLE="$PYTHON_BIN" \
    "$@" 2>&1 | tee "$log"
  "$CMAKE_BIN" --build "$build" --target install --parallel "$(sysctl -n hw.ncpu)" 2>&1 | tee -a "$log"
}

rm -rf "$STAGE" "$PRUNED" "$BUILDS" "$LOGS"
mkdir -p "$DOWNLOADS" "$SOURCES" "$BUILDS" "$LOGS" "$STAGE"

prepare_source openimageio; OIIO_SOURCE="$PREPARED_SOURCE"
install_tiff_free_exif_compatibility
install_minimal_embedded_plugin_catalog
prepare_source fmt; FMT_SOURCE="$PREPARED_SOURCE"
prepare_source robin-map; ROBIN_SOURCE="$PREPARED_SOURCE"
prepare_source imath; IMATH_SOURCE="$PREPARED_SOURCE"
prepare_source libjpeg-turbo; JPEG_SOURCE="$PREPARED_SOURCE"
prepare_source libpng; PNG_SOURCE="$PREPARED_SOURCE"

"$PYTHON_BIN" - "$OIIO_SOURCE" "$FMT_SOURCE" "$ROBIN_SOURCE" <<'PY'
import shutil, sys
from pathlib import Path

oiio, fmt, robin = map(Path, sys.argv[1:])
for name, source in (("fmt", fmt), ("robin-map", robin)):
    dest = oiio / "ext" / name
    shutil.rmtree(dest, ignore_errors=True)
    shutil.copytree(source, dest, symlinks=False)

for path in (oiio / "src").glob("*.imageio"):
    if path.name not in {"jpeg.imageio", "png.imageio"}:
        shutil.rmtree(path)

ext_cmake = oiio / "src/cmake/externalpackages.cmake"
text = ext_cmake.read_text(encoding="utf-8")
start = text.index("checked_find_package (ZLIB REQUIRED)")
end = text.index("# JPEG -- prefer JPEG-Turbo", start)
replacement = r'''checked_find_package (ZLIB REQUIRED)
set (USE_TIFF OFF CACHE BOOL "" FORCE)
set (USE_OPENEXR OFF CACHE BOOL "" FORCE)
set (ENABLE_JPEG ON CACHE BOOL "" FORCE)
set (ENABLE_PNG ON CACHE BOOL "" FORCE)
checked_find_package (Imath CONFIG REQUIRED VERSION_MIN 3.1)
get_target_property (IMATH_INCLUDES Imath::Imath INTERFACE_INCLUDE_DIRECTORIES)
include_directories (BEFORE ${IMATH_INCLUDES})
set (OIIO_USING_IMATH 3)
set (OPENIMAGEIO_IMATH_TARGETS Imath::Imath)
set (OPENIMAGEIO_OPENEXR_TARGETS "")
set (OPENIMAGEIO_IMATH_DEPENDENCY_VISIBILITY "PUBLIC" CACHE STRING "")
set (OPENIMAGEIO_CONFIG_DO_NOT_FIND_IMATH OFF CACHE BOOL "")
set (OpenEXR_VERSION 0)
set (OPENEXR_INCLUDES "")
set (FOUND_OPENEXR_WITH_CONFIG 0)
'''
ext_cmake.write_text(text[:start] + replacement + text[end:], encoding="utf-8")
PY

cmake_configure_and_build imath "$IMATH_SOURCE" \
  -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DIMATH_INSTALL=ON \
  -DIMATH_INSTALL_PKG_CONFIG=OFF -DIMATH_INSTALL_SYM_LINK=OFF \
  -DIMATH_USE_CLANG_TIDY=OFF -DPYTHON=OFF -DPYBIND11=OFF -DBUILD_WEBSITE=OFF

cmake_configure_and_build libjpeg-turbo "$JPEG_SOURCE" \
  -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DREQUIRE_SIMD=ON -DWITH_SIMD=ON \
  -DWITH_TURBOJPEG=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF -DWITH_FUZZ=OFF \
  -DWITH_JAVA=OFF -DWITH_JPEG7=OFF -DWITH_JPEG8=OFF

cmake_configure_and_build libpng "$PNG_SOURCE" \
  -DPNG_SHARED=OFF -DPNG_STATIC=ON -DPNG_FRAMEWORK=OFF -DPNG_TESTS=OFF \
  -DPNG_TOOLS=OFF -DPNG_EXECUTABLES=OFF -DPNG_HARDWARE_OPTIMIZATIONS=ON \
  -DPNG_ARM_NEON=on -DPNG_BUILD_ZLIB=OFF -Dld-version-script=OFF

cmake_configure_and_build openimageio "$OIIO_SOURCE" \
  -DBUILD_SHARED_LIBS=OFF -DLINKSTATIC=ON -DEMBEDPLUGINS=ON \
  -DOIIO_BUILD_TOOLS=OFF -DOIIO_BUILD_TESTS=OFF -DBUILD_TESTING=OFF \
  -DBUILD_DOCS=OFF -DINSTALL_DOCS=OFF -DINSTALL_FONTS=OFF -DUSE_PYTHON=OFF \
  -DBUILD_MISSING_DEPS=OFF -DBUILD_MISSING_FMT=OFF -DBUILD_FMT_FORCE=ON \
  -DBUILD_MISSING_ROBINMAP=OFF -DBUILD_ROBINMAP_FORCE=ON \
  -DBUILD_FMT_VERSION=10.0.0 -DBUILD_ROBINMAP_VERSION=0.6.2 \
  -DINTERNALIZE_FMT=ON -DUSE_EXTERNAL_PUGIXML=OFF -DUSE_STD_FILESYSTEM=ON -DUSE_CCACHE=OFF \
  -DUSE_LIBJPEG-TURBO=ON -DUSE_JPEG=ON -DUSE_PNG=ON -DUSE_TIFF=OFF -DUSE_OPENEXR=OFF \
  -DENABLE_JPEG=ON -DENABLE_PNG=ON -DUSE_FREETYPE=OFF -DUSE_OPENCOLORIO=OFF \
  -DUSE_OPENCV=OFF -DUSE_TBB=OFF -DUSE_DCMTK=OFF -DUSE_FFMPEG=OFF -DUSE_GIF=OFF \
  -DUSE_LIBHEIF=OFF -DUSE_LIBRAW=OFF -DUSE_OPENJPEG=OFF -DUSE_OPENVDB=OFF \
  -DUSE_PTEX=OFF -DUSE_WEBP=OFF -DUSE_JXL=OFF -DUSE_R3DSDK=OFF -DUSE_NUKE=OFF -DUSE_QT=OFF \
  -DOIIO_DISABLE_BOOST_STACKTRACE=ON -DBoost_NO_BOOST_CMAKE=ON -DBoost_USE_STATIC_LIBS=ON \
  -DBOOST_ROOT="$SUPPORT" -DBoost_ROOT="$SUPPORT" -DBoost_INCLUDE_DIR="$SUPPORT/include" \
  -DImath_DIR="$STAGE/lib/cmake/Imath" -Dlibjpeg-turbo_DIR="$STAGE/lib/cmake/libjpeg-turbo" \
  -DJPEG_ROOT="$STAGE" -DPNG_ROOT="$STAGE" \
  -DCMAKE_CXX_STANDARD=17 -DCMAKE_CXX_STANDARD_REQUIRED=ON

"$PYTHON_BIN" - "$STAGE" "$PRUNED" <<'PY'
import shutil, sys
from pathlib import Path

source, dest = Path(sys.argv[1]), Path(sys.argv[2])
dest.mkdir(parents=True)
shutil.copytree(source / "include", dest / "include", symlinks=False)
libdir = dest / "lib"
libdir.mkdir()
libs = {
    "libOpenImageIO.a": [source / "lib/libOpenImageIO.a"],
    "libOpenImageIO_Util.a": [source / "lib/libOpenImageIO_Util.a"],
    "libImath-3_2.a": [source / "lib/libImath-3_2.a"],
    "libjpeg.a": [source / "lib/libjpeg.a"],
    "libpng16.a": [source / "lib/libpng16.a", source / "lib/libpng16_static.a", source / "lib/libpng.a"],
}
for name, candidates in libs.items():
    hit = next((c for c in candidates if c.is_file()), None)
    assert hit is not None, f"missing {name}"
    shutil.copyfile(hit, libdir / name)

cmakedir = libdir / "cmake/OpenImageIO"
cmakedir.mkdir(parents=True)
(cmakedir / "OpenImageIOConfig.cmake").write_text(r'''include(CMakeFindDependencyMacro)
set(Boost_NO_BOOST_CMAKE ON)
set(Boost_USE_STATIC_LIBS ON)
find_dependency(Boost 1.53 REQUIRED COMPONENTS thread)
find_dependency(Threads REQUIRED)
find_dependency(ZLIB REQUIRED)
get_filename_component(_OIIO_PREFIX "${CMAKE_CURRENT_LIST_DIR}/../../.." ABSOLUTE)
if(NOT TARGET OpenImageIO::OpenImageIO_Util)
  add_library(OpenImageIO::OpenImageIO_Util STATIC IMPORTED)
  set_target_properties(OpenImageIO::OpenImageIO_Util PROPERTIES
    IMPORTED_LOCATION "${_OIIO_PREFIX}/lib/libOpenImageIO_Util.a"
    INTERFACE_INCLUDE_DIRECTORIES "${_OIIO_PREFIX}/include"
    INTERFACE_COMPILE_DEFINITIONS "OIIO_STATIC_DEFINE=1"
    INTERFACE_LINK_LIBRARIES "${_OIIO_PREFIX}/lib/libImath-3_2.a;Boost::thread;Threads::Threads")
endif()
if(NOT TARGET OpenImageIO::OpenImageIO)
  add_library(OpenImageIO::OpenImageIO STATIC IMPORTED)
  set_target_properties(OpenImageIO::OpenImageIO PROPERTIES
    IMPORTED_LOCATION "${_OIIO_PREFIX}/lib/libOpenImageIO.a"
    INTERFACE_INCLUDE_DIRECTORIES "${_OIIO_PREFIX}/include"
    INTERFACE_COMPILE_DEFINITIONS "OIIO_STATIC_DEFINE=1"
    INTERFACE_COMPILE_FEATURES "cxx_std_17"
    INTERFACE_LINK_LIBRARIES "OpenImageIO::OpenImageIO_Util;${_OIIO_PREFIX}/lib/libImath-3_2.a;${_OIIO_PREFIX}/lib/libjpeg.a;${_OIIO_PREFIX}/lib/libpng16.a;ZLIB::ZLIB;Boost::thread;Threads::Threads")
endif()
set(OpenImageIO_FOUND TRUE)
set(OpenImageIO_VERSION "2.5.19.1")
set(OpenImageIO_INCLUDE_DIR "${_OIIO_PREFIX}/include")
set(OpenImageIO_INCLUDES "${_OIIO_PREFIX}/include")
''', encoding="utf-8")
(cmakedir / "OpenImageIOConfigVersion.cmake").write_text('set(PACKAGE_VERSION "2.5.19.1")\nset(PACKAGE_VERSION_COMPATIBLE TRUE)\n', encoding="utf-8")
PY

rm -rf "$STAGE"
mv "$PRUNED" "$STAGE"

mkdir -p "$STAGE/licenses/OpenImageIO"
install -m 0644 "$OIIO_SOURCE/LICENSE.md" "$STAGE/licenses/OpenImageIO/OpenImageIO-LICENSE.md"
install -m 0644 "$OIIO_SOURCE/THIRD-PARTY.md" "$STAGE/licenses/OpenImageIO/OpenImageIO-THIRD-PARTY.md"
install -m 0644 "$OIIO_SOURCE/RELICENSING.md" "$STAGE/licenses/OpenImageIO/OpenImageIO-RELICENSING.md"
install -m 0644 "$OIIO_SOURCE/ext/fmt/LICENSE.rst" "$STAGE/licenses/OpenImageIO/fmt-LICENSE.rst"
install -m 0644 "$OIIO_SOURCE/ext/robin-map/LICENSE" "$STAGE/licenses/OpenImageIO/robin-map-LICENSE"
install -m 0644 "$IMATH_SOURCE/LICENSE.md" "$STAGE/licenses/OpenImageIO/Imath-LICENSE.md"
install -m 0644 "$JPEG_SOURCE/LICENSE.md" "$STAGE/licenses/OpenImageIO/libjpeg-turbo-LICENSE.md"
install -m 0644 "$JPEG_SOURCE/README.ijg" "$STAGE/licenses/OpenImageIO/libjpeg-turbo-README.ijg"
install -m 0644 "$PNG_SOURCE/LICENSE" "$STAGE/licenses/OpenImageIO/libpng-LICENSE"
install -m 0644 "$SUPPORT/licenses/COLMAPSupport/Boost-LICENSE_1_0.txt" "$STAGE/licenses/OpenImageIO/Boost-LICENSE_1_0.txt"

"$PYTHON_BIN" - "$LOCK" "$STAGE" <<'PY'
import hashlib, json, sys
from pathlib import Path
lock = json.loads(Path(sys.argv[1]).read_text())
root = Path(sys.argv[2])
license_files = {
    "openimageio": ["licenses/OpenImageIO/OpenImageIO-LICENSE.md"],
    "fmt": ["licenses/OpenImageIO/fmt-LICENSE.rst"],
    "robin-map": ["licenses/OpenImageIO/robin-map-LICENSE"],
    "imath": ["licenses/OpenImageIO/Imath-LICENSE.md"],
    "libjpeg-turbo": ["licenses/OpenImageIO/libjpeg-turbo-LICENSE.md"],
    "libpng": ["licenses/OpenImageIO/libpng-LICENSE"],
}
deps = {
    name: {
        "source_url": entry["source"]["url"],
        "source_sha256": entry["source"]["sha256"],
        "source_version": entry["version"],
        "license": entry["license"],
        "license_files": license_files[name],
        "linkage": "static",
    }
    for name, entry in lock["dependencies"].items()
}
libs = {
    f"lib/{name}": hashlib.sha256((root / "lib" / name).read_bytes()).hexdigest()
    for name in ("libOpenImageIO.a", "libOpenImageIO_Util.a", "libImath-3_2.a", "libjpeg.a", "libpng16.a")
}
payload = {
    "schema_version": 1,
    "toolchain_name": "openimageio-static",
    "deployment_target": "macOS 15.0",
    "architecture": "arm64",
    "dependencies": deps,
    "library_sha256": libs,
}
(root / "build_info.json").write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
PY

rm -rf "$INSTALL"
mv "$STAGE" "$INSTALL"
echo "Static OpenImageIO installed to: $INSTALL"

#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/release/lib/strict_semver.sh"
VERSION="${VERSION:-2.0.0}"
TOOLCHAIN_ROOT=""
FAST=0
REBUILD=0
WITH_DA3=0

log() {
  printf '[run] %s\n' "$*"
}

launch_app() {
  export EASYSPLAT_LOCAL_TOOLCHAIN_ROOT="$TOOLCHAIN_ROOT"
  SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
  export SDKROOT
  log "Launching EasySplatApp ($1)."
  swift run --package-path "$ROOT" EasySplatApp
}

usage() {
  cat <<'EOF'
Usage: ./scripts/run.sh [options]

Options:
  --fast                 Run with existing tools (no rebuild)
  --rebuild              Rebuild and install tools
  --with-da3             Include optional DA3 runtime and models
  --version <semver>     Toolchain version (default: 2.0.0)
  --toolchain-root <dir> Toolchain root (default: Toolchains/dev/<version>)
  -h, --help             Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version|--toolchain-root)
      if [[ -z "${2:-}" || "$2" == --* ]]; then
        echo "$1 requires a value." >&2
        exit 1
      fi
      if [ "$1" = --version ]; then VERSION="$2"; else TOOLCHAIN_ROOT="$2"; fi
      shift 2 ;;
    --fast) FAST=1; shift ;;
    --rebuild) REBUILD=1; shift ;;
    --with-da3) WITH_DA3=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

easysplat_is_strict_semver_without_build_metadata "$VERSION" || { echo "Invalid toolchain version" >&2; exit 1; }
if [ "$FAST" -eq 1 ] && [ "$REBUILD" -eq 1 ]; then
  echo "Cannot combine --fast and --rebuild." >&2
  exit 1
fi

OUT="$ROOT/Toolchains/dev/$VERSION"
TOOLCHAIN_ROOT="${TOOLCHAIN_ROOT:-$OUT}"
[[ "$TOOLCHAIN_ROOT" = /* ]] || TOOLCHAIN_ROOT="$PWD/$TOOLCHAIN_ROOT"
CORE_ZIP="$OUT/toolchain-macos-arm64-$VERSION-core.zip"
DA3_BASE_ZIP="$OUT/toolchain-geometry-da3-base-$VERSION.zip"
DA3_SMALL_ZIP="$OUT/toolchain-geometry-da3-small-$VERSION.zip"
MSPLAT_INSTALL="${MSPLAT_INSTALL:-$ROOT/Toolchains/build/msplat/install}"
MSPLAT_BUNDLE="$MSPLAT_INSTALL/msplat"
MSPLAT_VALIDATOR="$ROOT/scripts/toolchain/validate_native_msplat.sh"
DA3_MPS_INSTALL="${DA3_MPS_INSTALL:-$ROOT/Toolchains/build/da3_mps/install}"
DA3_MPS_BUNDLE="$DA3_MPS_INSTALL/da3_mps"

validate_installed_core() {
  local root="$1"
  [ -x "$root/bin/colmap" ] || return 1
  "$MSPLAT_VALIDATOR" --packaged "$root" >/dev/null 2>&1 || return 1
  for f in lib/libomp.dylib provenance/colmap.json provenance/colmap-support.json provenance/ceres.json provenance/openimageio.json supply-chain/components.json; do
    [ -f "$root/$f" ] || return 1
  done
  /usr/bin/codesign --verify --strict "$root/bin/colmap" >/dev/null 2>&1 || return 1
  "$root/bin/colmap" -h >/dev/null 2>&1 || return 1
}

validate_installed_da3() {
  local root="$1"
  for f in \
    da3_mps/bin/easysplat_da3_sfm da3_mps/python/bin/python3 da3_mps/build_info.json \
    da3_mps/app/easysplat_da3_sfm/run.py da3_mps/vendor/depth-anything-3/src/depth_anything_3/api.py \
    da3_mps/models/DA3-BASE/model.safetensors da3_mps/models/DA3-BASE/config.json da3_mps/models/DA3-BASE/easysplat_model_info.json \
    da3_mps/models/DA3-SMALL/model.safetensors da3_mps/models/DA3-SMALL/config.json da3_mps/models/DA3-SMALL/easysplat_model_info.json; do
    [ -f "$root/$f" ] || return 1
  done
}

validate_installed_toolchain() {
  validate_installed_core "$1" || return 1
  if [ "$WITH_DA3" -eq 1 ]; then
    validate_installed_da3 "$1" || return 1
  fi
}

INSTALLED_OK=0
if [ -d "$TOOLCHAIN_ROOT" ] && validate_installed_toolchain "$TOOLCHAIN_ROOT"; then
  INSTALLED_OK=1
fi

if [ "$FAST" -eq 1 ]; then
  [ "$INSTALLED_OK" -eq 1 ] || {
    echo "Toolchain missing or incomplete at $TOOLCHAIN_ROOT (rerun without --fast)." >&2
    exit 1
  }
  launch_app "installed toolchain at $TOOLCHAIN_ROOT"
  exit 0
fi

if [ "$REBUILD" -eq 0 ] && [ "$INSTALLED_OK" -eq 1 ]; then
  launch_app "installed toolchain at $TOOLCHAIN_ROOT"
  exit 0
fi

NEED_PACKAGE=0
if [ "$REBUILD" -eq 1 ] || [ ! -f "$CORE_ZIP" ]; then
  NEED_PACKAGE=1
elif [ "$WITH_DA3" -eq 1 ] && { [ ! -f "$DA3_BASE_ZIP" ] || [ ! -f "$DA3_SMALL_ZIP" ]; }; then
  NEED_PACKAGE=1
elif [ "$INSTALLED_OK" -eq 0 ] && [ -f "$CORE_ZIP" ]; then
  if find "$ROOT/Tools/MsplatNative" "$ROOT/Tools/NativeColmap" "$ROOT/scripts/toolchain" -type f -newer "$CORE_ZIP" -print -quit | grep -q .; then
    NEED_PACKAGE=1
  fi
fi

if [ "$NEED_PACKAGE" -eq 1 ]; then
  "$ROOT/scripts/toolchain/build_colmap_support.sh"
  "$ROOT/scripts/toolchain/build_ceres.sh"
  "$ROOT/scripts/toolchain/build_openimageio.sh"
  "$ROOT/scripts/toolchain/build_colmap.sh"
  if [ "$REBUILD" -eq 1 ] || ! "$MSPLAT_VALIDATOR" --source "$MSPLAT_BUNDLE" >/dev/null 2>&1 || \
     find "$ROOT/Tools/MsplatNative" -type f -newer "$MSPLAT_BUNDLE/build_info.json" -print -quit | grep -q .; then
    "$ROOT/scripts/toolchain/build_msplat.sh"
  fi
  package_args=(--version "$VERSION" --development)
  if [ "$WITH_DA3" -eq 1 ]; then
    if [ ! -f "$DA3_MPS_BUNDLE/build_info.json" ] || \
       find "$ROOT/Tools/Da3Sfm" -type f -newer "$DA3_MPS_BUNDLE/build_info.json" -print -quit | grep -q .; then
      "$ROOT/scripts/toolchain/build_da3_mps.sh"
    fi
  else
    package_args+=(--core-only)
  fi
  "$ROOT/scripts/toolchain/package_toolchain.sh" "${package_args[@]}"
fi

archives=("$CORE_ZIP")
[ "$WITH_DA3" -eq 0 ] || archives+=("$DA3_BASE_ZIP" "$DA3_SMALL_ZIP")

if { [ "$REBUILD" -eq 1 ] && ! [[ "$TOOLCHAIN_ROOT" -ef "$OUT" ]]; } || ! validate_installed_toolchain "$TOOLCHAIN_ROOT"; then
  mkdir -p "$TOOLCHAIN_ROOT"
  for archive in "${archives[@]}"; do
    /usr/bin/ditto -x -k "$archive" "$TOOLCHAIN_ROOT"
  done
  chmod 755 "$TOOLCHAIN_ROOT/bin/colmap" "$TOOLCHAIN_ROOT/bin/easysplat-train" 2>/dev/null || true
fi

validate_installed_toolchain "$TOOLCHAIN_ROOT" || {
  echo "Toolchain tree incomplete after packaging: $TOOLCHAIN_ROOT" >&2
  exit 1
}

launch_app "toolchain at $TOOLCHAIN_ROOT"

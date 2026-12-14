#!/bin/bash -p
set -euo pipefail

ROOT="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT/scripts/release/lib/strict_semver.sh"

APP_VERSION=""
TOOLCHAIN_DIR="$ROOT/Toolchains/out"
PROJECT_URL=""
RELEASE_MODE="development-unsigned"
IDENTITY=""
NOTARY_PROFILE=""
BUILD_ROOT="$ROOT/build"
OUT_DIR="$ROOT/release/DMG"
PACKAGE_BUILD_ROOT=""

cleanup() {
  [ -z "$PACKAGE_BUILD_ROOT" ] || rm -rf "$PACKAGE_BUILD_ROOT"
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-version) APP_VERSION="$2"; shift 2 ;;
    --toolchain-version) shift 2 ;;
    --toolchain-dir) TOOLCHAIN_DIR="$2"; shift 2 ;;
    --project-url) PROJECT_URL="$2"; shift 2 ;;
    --development-unsigned) RELEASE_MODE="development-unsigned"; shift ;;
    --production) RELEASE_MODE="production"; shift ;;
    --identity-fingerprint|--sign-identity) IDENTITY="$2"; shift 2 ;;
    --team-id) shift 2 ;;
    --notary-keychain-profile|--notary-profile) NOTARY_PROFILE="$2"; shift 2 ;;
    --build-root) BUILD_ROOT="$2"; shift 2 ;;
    --output-dir) OUT_DIR="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$APP_VERSION" ]; then
  echo "Usage: build_dmg.sh --app-version <semver> [--toolchain-dir <path>] [--development-unsigned | --production --sign-identity <id> --notary-profile <name>] [--project-url <url>] [--build-root <path>] [--output-dir <path>]" >&2
  exit 1
fi

easysplat_is_strict_semver_without_build_metadata "$APP_VERSION" || {
  echo "Invalid semver: $APP_VERSION" >&2
  exit 1
}

mkdir -p "$BUILD_ROOT" "$OUT_DIR"
PACKAGE_BUILD_ROOT="$(mktemp -d "$BUILD_ROOT/.EasySplat-$APP_VERSION.package.XXXXXX")"

build_app_args=(
  --version "$APP_VERSION"
  --toolchain-dir "$TOOLCHAIN_DIR"
  --build-root "$PACKAGE_BUILD_ROOT"
  "--$RELEASE_MODE"
)
[ -z "$PROJECT_URL" ] || build_app_args+=(--project-url "$PROJECT_URL")
[ -z "$IDENTITY" ] || build_app_args+=(--sign-identity "$IDENTITY")

"$ROOT/scripts/release/build_app.sh" "${build_app_args[@]}"

APP_PATH="$PACKAGE_BUILD_ROOT/Export/EasySplat.app"
DSYM_PATH="$PACKAGE_BUILD_ROOT/Export/EasySplat.app.dSYM"

if [ "$RELEASE_MODE" = production ]; then
  [ -n "$IDENTITY" ] || { echo "Production DMG requires --sign-identity" >&2; exit 1; }
  if [ -n "$NOTARY_PROFILE" ]; then
    APP_ZIP="$PACKAGE_BUILD_ROOT/EasySplat-notarize.zip"
    /usr/bin/ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"
    /usr/bin/xcrun notarytool submit "$APP_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    /usr/bin/xcrun stapler staple "$APP_PATH"
  fi
  DMG_PATH="$OUT_DIR/EasySplat-$APP_VERSION.dmg"
else
  DMG_PATH="$OUT_DIR/EasySplat-$APP_VERSION-unsigned.dmg"
fi

"$ROOT/scripts/release/create_dmg.sh" --app-path "$APP_PATH" --out "$DMG_PATH" --volname "EasySplat"

if [ "$RELEASE_MODE" = production ]; then
  /usr/bin/codesign --force --sign "$IDENTITY" --timestamp "$DMG_PATH"
  if [ -n "$NOTARY_PROFILE" ]; then
    /usr/bin/xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    /usr/bin/xcrun stapler staple "$DMG_PATH"
  fi
  /usr/bin/hdiutil verify "$DMG_PATH"
fi

(cd "$(dirname "$DMG_PATH")" && /usr/bin/shasum -a 256 "$(basename "$DMG_PATH")" >"$(basename "$DMG_PATH").sha256")
DSYM_ZIP="$OUT_DIR/EasySplat-$APP_VERSION-dSYM.zip"
rm -f "$DSYM_ZIP"
(cd "$(dirname "$DSYM_PATH")" && ZIPOPT='' /usr/bin/zip -qryX "$DSYM_ZIP" "$(basename "$DSYM_PATH")")

echo "DMG ready: $DMG_PATH"

#!/bin/bash -p
set -euo pipefail

APP_PATH=""
OUT_PATH=""
VOLNAME="EasySplat"
STAGING=""

cleanup() {
  [ -z "$STAGING" ] || rm -rf "$STAGING"
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-path) APP_PATH="$2"; shift 2 ;;
    --out) OUT_PATH="$2"; shift 2 ;;
    --volname) VOLNAME="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$APP_PATH" ] || [ -z "$OUT_PATH" ]; then
  echo "Usage: create_dmg.sh --app-path <path> --out <path> [--volname <name>]" >&2
  exit 1
fi
[ -d "$APP_PATH" ] || { echo "Missing app bundle at $APP_PATH" >&2; exit 1; }

OUT_PARENT="$(dirname "$OUT_PATH")"
mkdir -p "$OUT_PARENT"
STAGING="$(mktemp -d "$OUT_PARENT/.EasySplat-dmg-staging.XXXXXX")"

/usr/bin/ditto "$APP_PATH" "$STAGING/$(basename "$APP_PATH")"
ln -s /Applications "$STAGING/Applications"
rm -f "$OUT_PATH"

/usr/bin/hdiutil create -volname "$VOLNAME" -srcfolder "$STAGING" -ov -format UDZO "$OUT_PATH"
/usr/bin/hdiutil verify "$OUT_PATH"
echo "Created DMG at: $OUT_PATH"

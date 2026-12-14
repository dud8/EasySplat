#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RES="$ROOT/EasySplatApp/Resources"
GENERATOR="$ROOT/scripts/design/generate_app_icon.swift"

for tool in swift iconutil; do
  command -v "$tool" >/dev/null || { echo "Missing $tool; install Xcode." >&2; exit 1; }
done
xcrun --find actool >/dev/null 2>&1 \
  || { echo "Missing actool; select Xcode 26 or later with xcode-select or DEVELOPER_DIR." >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/easysplat-icon.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

swift -O "$GENERATOR" "$WORK/art"

ICONSET="$WORK/EasySplatAppIcon.iconset"
mkdir "$ICONSET"
for pair in \
  16:icon_16x16 32:icon_16x16@2x \
  32:icon_32x32 64:icon_32x32@2x \
  128:icon_128x128 256:icon_128x128@2x \
  256:icon_256x256 512:icon_256x256@2x \
  512:icon_512x512 1024-masked:icon_512x512@2x; do
  cp "$WORK/art/icon-${pair%%:*}.png" "$ICONSET/${pair#*:}.png"
done
iconutil -c icns "$ICONSET" -o "$WORK/EasySplatAppIcon.icns"

mkdir "$WORK/compiled"
xcrun actool "$WORK/art/EasySplat.icon" --compile "$WORK/compiled" --platform macosx \
  --minimum-deployment-target 15.0 --app-icon EasySplat --target-device mac \
  --output-partial-info-plist "$WORK/compiled/partial.plist" >/dev/null
[ -s "$WORK/compiled/Assets.car" ] || { echo "actool wrote no Assets.car." >&2; exit 1; }

cp "$WORK/EasySplatAppIcon.icns" "$RES/EasySplatAppIcon.icns"
cp "$WORK/compiled/Assets.car" "$RES/Assets.car"
rm -rf "$RES/EasySplat.icon"
cp -R "$WORK/art/EasySplat.icon" "$RES/EasySplat.icon"
echo "Wrote $RES/EasySplatAppIcon.icns, Assets.car, and EasySplat.icon"

#!/bin/bash -p
set -euo pipefail

ROOT="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT/scripts/release/lib/strict_semver.sh"

TOOLCHAIN_DIR=""
PROJECT_URL=""
VERSION=""
BUILD_NUMBER=""
RELEASE_MODE="development-unsigned"
IDENTITY=""
PROVISIONING_PROFILE=""
BUILD_ROOT="$ROOT/build"
XCODEBUILD_BIN="${EASYSPLAT_XCODEBUILD_BIN:-xcodebuild}"
CODESIGN_BIN="${EASYSPLAT_CODESIGN_BIN:-codesign}"
XCRUN_BIN="${EASYSPLAT_XCRUN_BIN:-xcrun}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --toolchain-dir|--project-url|--version|--build-number|--build-root|--identity-fingerprint|--sign-identity|--team-id|--provisioning-profile)
      if [[ $# -lt 2 || "${2-}" == --* ]]; then
        echo "Missing value after $1" >&2
        exit 1
      fi ;;
  esac
  case "$1" in
    --toolchain-dir) TOOLCHAIN_DIR="$2"; shift 2 ;;
    --project-url) PROJECT_URL="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --build-number) BUILD_NUMBER="$2"; shift 2 ;;
    --build-root) BUILD_ROOT="$2"; shift 2 ;;
    --development-unsigned) RELEASE_MODE="development-unsigned"; shift ;;
    --production) RELEASE_MODE="production"; shift ;;
    --app-store) RELEASE_MODE="app-store"; shift ;;
    --identity-fingerprint|--sign-identity) IDENTITY="$2"; shift 2 ;;
    --team-id) shift 2 ;;
    --provisioning-profile) PROVISIONING_PROFILE="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$TOOLCHAIN_DIR" ] || [ -z "$VERSION" ]; then
  echo "Usage: build_app.sh --toolchain-dir <path> --version <semver> [--build-number <n>] [--project-url <url>] [--build-root <path>] [--development-unsigned | --production --sign-identity <id> | --app-store --sign-identity <id> --provisioning-profile <path>]" >&2
  exit 1
fi

if ! easysplat_is_strict_semver_without_build_metadata "$VERSION"; then
  echo "Invalid semver: $VERSION" >&2
  exit 1
fi

NUMERIC_VERSION="${VERSION%%-*}"
BUILD_NUMBER="${BUILD_NUMBER:-$NUMERIC_VERSION}"

if [ "$RELEASE_MODE" != development-unsigned ] && [ -z "$IDENTITY" ]; then
  echo "Signed builds require --sign-identity (or --identity-fingerprint)" >&2
  exit 1
fi
if [ "$RELEASE_MODE" = app-store ] && [ ! -f "$PROVISIONING_PROFILE" ]; then
  echo "App Store build requires a valid --provisioning-profile" >&2
  exit 1
fi

for rel in bin/colmap bin/easysplat-train bin/default.metallib lib/libomp.dylib msplat/build_info.json msplat/LICENSE provenance/colmap.json supply-chain/components.json; do
  [ -f "$TOOLCHAIN_DIR/$rel" ] || { echo "Missing toolchain file: $TOOLCHAIN_DIR/$rel" >&2; exit 1; }
done

"$ROOT/scripts/toolchain/validate_native_msplat.sh" --packaged-static "$TOOLCHAIN_DIR"

if [ "${XCODEBUILD_BIN##*/}" = "xcodebuild" ]; then
  "$XCODEBUILD_BIN" -license check >/dev/null 2>&1 || {
    echo "Xcode license not accepted. Run: sudo xcodebuild -license accept" >&2
    exit 1
  }
fi

if [ "${EASYSPLAT_SKIP_METAL_TOOLCHAIN_CHECK:-}" != "1" ] && [ "${XCODEBUILD_BIN##*/}" = "xcodebuild" ]; then
  "$XCRUN_BIN" -sdk macosx metal -v >/dev/null 2>&1 || {
    echo "Metal Toolchain not installed. Run: xcodebuild -downloadComponent MetalToolchain" >&2
    exit 1
  }
fi

mkdir -p "$BUILD_ROOT"
BUILD_ROOT="$(cd "$BUILD_ROOT" && pwd -P)"
DERIVED="$BUILD_ROOT/DerivedData"
EXPORT="$BUILD_ROOT/Export"
if [ -L "$EXPORT" ]; then
  echo "Export points to another directory. Choose a different build root." >&2
  exit 1
fi
OUT="$(mktemp -d "$BUILD_ROOT/.easysplat-export.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
BIN_PATH="$DERIVED/Build/Products/Release/EasySplatApp"
BUILT_DSYM_PATH="$DERIVED/Build/Products/Release/EasySplatApp.dSYM"
APP_BUNDLE="$OUT/EasySplat.app"
EXPORTED_DSYM_PATH="$OUT/EasySplat.app.dSYM"
RES_DIR="$APP_BUNDLE/Contents/Resources"
MACOS_DIR="$APP_BUNDLE/Contents/MacOS"

if [ -z "$PROJECT_URL" ] && [ -f "$ROOT/EasySplatApp/Resources/project_home_url.txt" ]; then
  PROJECT_URL="$(cat "$ROOT/EasySplatApp/Resources/project_home_url.txt")"
fi

(
  cd "$ROOT"
  SDKROOT="$("$XCRUN_BIN" --sdk macosx --show-sdk-path)"
  export SDKROOT
  "$XCODEBUILD_BIN" \
    -scheme EasySplatApp \
    -configuration Release \
    -destination "platform=macOS" \
    -derivedDataPath "$DERIVED" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    ENABLE_CODE_COVERAGE=NO \
    DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
    MACOSX_DEPLOYMENT_TARGET=15.0 \
    SDK_STAT_CACHE_ENABLE=NO \
    SDKROOT=macosx \
    build
)

[ -f "$BIN_PATH" ] || { echo "Missing built binary at $BIN_PATH" >&2; exit 1; }
[ -d "$BUILT_DSYM_PATH" ] || { echo "Missing dSYM at $BUILT_DSYM_PATH" >&2; exit 1; }

mkdir -p "$MACOS_DIR" "$RES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/EasySplatApp"
chmod +x "$MACOS_DIR/EasySplatApp"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>EasySplatApp</string>
  <key>CFBundleIdentifier</key>
  <string>com.easysplat.app</string>
  <key>CFBundleIconFile</key>
  <string>EasySplatAppIcon</string>
  <key>CFBundleIconName</key>
  <string>EasySplat</string>
  <key>CFBundleName</key>
  <string>EasySplat</string>
  <key>CFBundleDisplayName</key>
  <string>EasySplat</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$NUMERIC_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$NUMERIC_VERSION</string>
  <key>ITSAppUsesNonExemptEncryption</key>
  <false/>
  <key>EasySplatReleaseChannel</key>
  <string>$RELEASE_MODE</string>
  <key>EasySplatReleaseVersion</key>
  <string>$VERSION</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Gaussian Splat</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.polygon-file-format</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Splat</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>CFBundleTypeExtensions</key>
      <array>
        <string>splat</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>
      <string>SPZ Splat</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>CFBundleTypeExtensions</key>
      <array>
        <string>spz</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>
      <string>EasySplat Project</string>
      <key>CFBundleTypeRole</key>
      <string>Editor</string>
      <key>LSHandlerRank</key>
      <string>Owner</string>
      <key>LSTypeIsPackage</key>
      <true/>
      <key>CFBundleTypeIconFile</key>
      <string>EasySplatAppIcon</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>com.easysplat.project</string>
      </array>
    </dict>
  </array>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key>
      <string>com.easysplat.project</string>
      <key>UTTypeDescription</key>
      <string>EasySplat Project</string>
      <key>UTTypeConformsTo</key>
      <array>
        <string>com.apple.package</string>
        <string>public.composite-content</string>
      </array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array>
          <string>easysplatproj</string>
        </array>
      </dict>
    </dict>
  </array>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.graphics-design</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>EasySplat opens and saves projects in the EasySplat Projects folder.</string>
  <key>NSHumanReadableCopyright</key>
  <string>© 2026 EasySplat contributors. MIT License.</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
EOF
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP_BUNDLE/Contents/Info.plist"

if [ -d "$ROOT/EasySplatApp/Resources" ]; then
  cp -R "$ROOT/EasySplatApp/Resources/." "$RES_DIR/"
  rm -rf "$RES_DIR/EasySplat.icon"
fi

# codesign rejects plain data files inside Contents/Helpers as invalid sub-bundles,
# so only Mach-O binaries/dylibs go in Helpers and metallib/json stay in Resources/Toolchain
HELPERS_DIR="$APP_BUNDLE/Contents/Helpers"
TOOLCHAIN_RES_DIR="$RES_DIR/Toolchain"
mkdir -p "$HELPERS_DIR/bin" "$HELPERS_DIR/lib" "$TOOLCHAIN_RES_DIR"
install -m 0755 "$TOOLCHAIN_DIR/bin/colmap" "$HELPERS_DIR/bin/colmap"
install -m 0755 "$TOOLCHAIN_DIR/bin/easysplat-train" "$HELPERS_DIR/bin/easysplat-train"
install -m 0755 "$TOOLCHAIN_DIR/lib/libomp.dylib" "$HELPERS_DIR/lib/libomp.dylib"
install -m 0644 "$TOOLCHAIN_DIR/bin/default.metallib" "$TOOLCHAIN_RES_DIR/default.metallib"
for payload in msplat provenance supply-chain licenses; do
  if [ -d "$TOOLCHAIN_DIR/$payload" ]; then
    cp -R "$TOOLCHAIN_DIR/$payload" "$TOOLCHAIN_RES_DIR/$payload"
  fi
done

LICENSE_DIR="$RES_DIR/Licenses"
mkdir -p "$LICENSE_DIR"
cp "$ROOT/LICENSE" "$LICENSE_DIR/EasySplat-LICENSE.txt"
cp "$ROOT/NOTICE.md" "$LICENSE_DIR/EasySplat-NOTICE.md"
cp "$ROOT/ThirdParty/MetalSplatter/LICENSE" "$LICENSE_DIR/MetalSplatter-LICENSE.txt"
cp "$ROOT/ThirdParty/MetalSplatter/SPZCodec/LICENSE" "$LICENSE_DIR/SPZ-LICENSE.txt"
cp "$ROOT/ThirdParty/MetalSplatter/Zstd/LICENSE" "$LICENSE_DIR/Zstd-LICENSE.txt"

printf "%s" "$PROJECT_URL" > "$RES_DIR/project_home_url.txt"
case "$RELEASE_MODE" in
  production) printf '%s' 'production release' >"$RES_DIR/release_channel.txt" ;;
  app-store) printf '%s' 'app store release' >"$RES_DIR/release_channel.txt" ;;
  *) printf '%s' 'unsigned developer build' >"$RES_DIR/release_channel.txt" ;;
esac

# HACK: xcodebuild and swift build lay out SwiftPM resource bundles differently, TODO clean this up
if [ -d "$DERIVED/Build/Products/Release/EasySplat_EasySplatApp.bundle" ]; then
  cp -R "$DERIVED/Build/Products/Release/EasySplat_EasySplatApp.bundle" "$RES_DIR/"
  cp "$RES_DIR/project_home_url.txt" "$RES_DIR/EasySplat_EasySplatApp.bundle/"
  if [ -d "$RES_DIR/EasySplat_EasySplatApp.bundle/Contents/Resources" ]; then
    cp "$RES_DIR/project_home_url.txt" "$RES_DIR/EasySplat_EasySplatApp.bundle/Contents/Resources/"
  fi
fi
if [ -d "$DERIVED/Build/Products/Release/MetalSplatter_MetalSplatter.bundle" ]; then
  cp -R "$DERIVED/Build/Products/Release/MetalSplatter_MetalSplatter.bundle" "$RES_DIR/"
fi

cp -R "$BUILT_DSYM_PATH" "$EXPORTED_DSYM_PATH"
plutil -lint "$APP_BUNDLE/Contents/Info.plist" >/dev/null

# sign strictly inside-out; `codesign --deep` strips helper entitlements and breaks MAS sandbox inheritance
if [ "$RELEASE_MODE" = app-store ]; then
  /usr/bin/ditto --noqtn "$PROVISIONING_PROFILE" "$APP_BUNDLE/Contents/embedded.provisionprofile"
  /usr/bin/xattr -c "$APP_BUNDLE/Contents/embedded.provisionprofile"
  chmod 0644 "$APP_BUNDLE/Contents/embedded.provisionprofile"
  ENTITLEMENTS_DIR="$ROOT/scripts/release/entitlements"
  "$CODESIGN_BIN" --force --sign "$IDENTITY" --timestamp "$HELPERS_DIR/lib/libomp.dylib"
  for helper in colmap easysplat-train; do
    "$CODESIGN_BIN" --force --sign "$IDENTITY" --timestamp --options runtime \
      --entitlements "$ENTITLEMENTS_DIR/mas-helper-inherit.plist" "$HELPERS_DIR/bin/$helper"
  done
  "$CODESIGN_BIN" --force --sign "$IDENTITY" --timestamp --options runtime \
    --entitlements "$ENTITLEMENTS_DIR/mas-app.plist" "$APP_BUNDLE"
elif [ "$RELEASE_MODE" = production ]; then
  "$CODESIGN_BIN" --force --sign "$IDENTITY" --timestamp "$HELPERS_DIR/lib/libomp.dylib"
  for helper in colmap easysplat-train; do
    "$CODESIGN_BIN" --force --sign "$IDENTITY" --timestamp --options runtime "$HELPERS_DIR/bin/$helper"
  done
  "$CODESIGN_BIN" --force --sign "$IDENTITY" --timestamp --options runtime "$APP_BUNDLE"
else
  "$CODESIGN_BIN" --force --sign - --timestamp=none "$HELPERS_DIR/lib/libomp.dylib"
  for helper in colmap easysplat-train; do
    "$CODESIGN_BIN" --force --sign - --timestamp=none "$HELPERS_DIR/bin/$helper"
  done
  "$CODESIGN_BIN" --force --sign - --timestamp=none "$APP_BUNDLE"
fi

"$CODESIGN_BIN" --verify --deep --strict "$APP_BUNDLE"
mkdir -p "$EXPORT"
# Keep both versions available for recovery if publication itself is interrupted.
trap - EXIT
python3 "$ROOT/scripts/release/lib/publish_directories.py" "$OUT" "$EXPORT" EasySplat.app.dSYM EasySplat.app
rm -rf "$OUT"
echo "Built app at: $EXPORT/EasySplat.app"
echo "Preserved dSYM at: $EXPORT/EasySplat.app.dSYM"

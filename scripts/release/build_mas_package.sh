#!/bin/bash -p
set -euo pipefail

ROOT="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT/scripts/release/lib/strict_semver.sh"

APP=""
APP_VERSION=""
IDENTITY=""
OUT_DIR="$ROOT/release/MAS"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --app-version) APP_VERSION="$2"; shift 2 ;;
    --identity-fingerprint|--sign-identity) IDENTITY="$2"; shift 2 ;;
    --output-dir) OUT_DIR="$2"; shift 2 ;;
    --app-signing-receipt|--app-build|--team-id|--source-commit) shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$APP" ] || [ -z "$APP_VERSION" ] || [ -z "$IDENTITY" ]; then
  echo "Usage: build_mas_package.sh --app <EasySplat.app> --app-version <semver> --sign-identity <id> [--output-dir <dir>]" >&2
  exit 1
fi
[ -d "$APP" ] || { echo "Missing app bundle: $APP" >&2; exit 1; }
easysplat_is_strict_semver_stable "$APP_VERSION" || {
  echo "Store packaging requires stable semver: $APP_VERSION" >&2
  exit 1
}

/usr/bin/codesign --verify --deep --strict "$APP"

if /usr/bin/find "$APP" -type f -exec /usr/bin/xattr -p com.apple.quarantine {} \; -print 2>/dev/null | grep -q .; then
  echo "App carries quarantined files; strip com.apple.quarantine first." >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
PACKAGE="$OUT_DIR/EasySplat-$APP_VERSION.pkg"
rm -f "$PACKAGE" "$PACKAGE.sha256"

/usr/bin/productbuild --component "$APP" /Applications --sign "$IDENTITY" "$PACKAGE"
/usr/sbin/pkgutil --check-signature "$PACKAGE"
(cd "$OUT_DIR" && /usr/bin/shasum -a 256 "$(basename "$PACKAGE")" >"$(basename "$PACKAGE").sha256")

echo "Store package ready: $PACKAGE"

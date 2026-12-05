#!/bin/bash -p
set -euo pipefail

PACKAGE=""
KEY_ID=""
ISSUER_ID=""
ACTION=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --package) PACKAGE="$2"; shift 2 ;;
    --key-id) KEY_ID="$2"; shift 2 ;;
    --issuer-id) ISSUER_ID="$2"; shift 2 ;;
    --validate) ACTION=validate; shift ;;
    --upload) ACTION=upload; shift ;;
    --evidence|--apple-id|--bundle-version|--bundle-short-version) shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$PACKAGE" ] || [ -z "$KEY_ID" ] || [ -z "$ISSUER_ID" ] || [ -z "$ACTION" ]; then
  echo "Usage: upload_mas_package.sh --package <signed.pkg> --key-id <id> --issuer-id <uuid> (--validate | --upload)" >&2
  exit 1
fi

PRIVATE_KEY_PATH="$HOME/.appstoreconnect/private_keys/AuthKey_${KEY_ID}.p8"
[ -f "$PACKAGE" ] || { echo "Missing package: $PACKAGE" >&2; exit 1; }
[ -f "$PRIVATE_KEY_PATH" ] || { echo "Missing App Store Connect key: $PRIVATE_KEY_PATH" >&2; exit 1; }

if [ "$ACTION" = validate ]; then
  /usr/bin/xcrun altool --validate-app \
    --file "$PACKAGE" \
    --type macos \
    --apiKey "$KEY_ID" \
    --apiIssuer "$ISSUER_ID" \
    --p8-file-path "$PRIVATE_KEY_PATH"
else
  /usr/bin/xcrun altool --upload-app \
    --file "$PACKAGE" \
    --type macos \
    --apiKey "$KEY_ID" \
    --apiIssuer "$ISSUER_ID" \
    --p8-file-path "$PRIVATE_KEY_PATH"
fi

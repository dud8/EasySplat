#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if ! command -v rg >/dev/null 2>&1; then
  echo "ripgrep (rg) is required" >&2
  exit 1
fi

for doc in "$ROOT/README.md"; do
  if [ -f "$doc" ] && rg -n '/Users/|/home/' "$doc" >/dev/null; then
    echo "Machine-specific path found in $doc" >&2
    exit 1
  fi
done

if rg -n --glob '*.swift' '"[^"]*[·•][^"]*"' "$ROOT/EasySplatApp" "$ROOT/EasySplatCore/Sources" \
  | rg -v ':[0-9]+:[[:space:]]*//' >/dev/null; then
  echo "UI string contains a middle dot or bullet" >&2
  exit 1
fi

if rg -n 'activate\s*\(\s*ignoringOtherApps\s*:' "$ROOT/EasySplatApp" >/dev/null; then
  echo "Deprecated activate(ignoringOtherApps:) used in EasySplatApp" >&2
  exit 1
fi

if find "$ROOT/scripts" -name '*.sh' -print0 | xargs -0 -n1 bash -n 2>/dev/null; then
  :
else
  echo "Shell syntax check failed" >&2
  exit 1
fi

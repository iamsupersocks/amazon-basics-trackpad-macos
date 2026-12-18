#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
NAME='Gestes Pavé.app'
SRC="${OUT:-$ROOT/target/gestes-pave-kit}/$NAME"
SYSTEM="/Applications/$NAME"
PERSONAL="$HOME/Applications/$NAME"
[[ $(id -u) != 0 && -d "$SRC" && ! -L "$SRC" ]] || { echo 'Build and sign first. Do not use sudo.' >&2; exit 1; }
codesign --verify --deep --strict "$SRC"
[[ $(plutil -extract CFBundleIdentifier raw "$SRC/Contents/Info.plist") == local.gestes-pave ]]
if [[ -e "$PERSONAL" || -e "$SYSTEM" || -L "$PERSONAL" || -L "$SYSTEM" ]]; then
  echo 'An installation already exists. Quit it, back it up and replace it in Finder.' >&2
  exit 1
fi
case "${1:-}" in
  --user) DEST="$PERSONAL" ;;
  '') if [[ -w /Applications ]]; then DEST="$SYSTEM"; else DEST="$PERSONAL"; fi ;;
  *) echo "Usage: $0 [--user]" >&2; exit 2 ;;
esac
mkdir -p "$(dirname "$DEST")"
mkdir "$DEST"
ditto "$SRC" "$DEST"
codesign --verify --deep --strict "$DEST"
echo "Installed: $DEST. Launch it in Finder. Login is opt-in in System Settings."

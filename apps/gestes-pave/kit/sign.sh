#!/usr/bin/env bash
# Signe « Gestes Pavé.app » avec l'identité choisie par l'opérateur.
#   IDENTITE="Nom de l'identité" apps/gestes-pave/kit/sign.sh ["chemin/Gestes Pavé.app"]
#   HARDENED=1 ajoute --options runtime.
# Garder la même identité d'une construction à l'autre : l'autorisation
# d'Accessibilité (TCC) suit l'identité de signature.
set -euo pipefail

if [[ -z "${IDENTITE:-}" ]]; then
  echo "IDENTITE non définie : refus. Exemple : IDENTITE=\"Mon identité\" $0" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
APP="${1:-$ROOT/target/gestes-pave-kit/Gestes Pavé.app}"
PREFIXE="$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")"
[[ -d "$APP" ]] || { echo "App introuvable : $APP" >&2; exit 1; }

OPTS=(--force --timestamp=none --sign "$IDENTITE")
if [[ "${HARDENED:-0}" == "1" ]]; then OPTS+=(--options runtime); fi

# Intérieur d'abord, puis le paquet.
codesign "${OPTS[@]}" --identifier "$PREFIXE.probe" "$APP/Contents/Helpers/apple-gestures-usb-probe"
codesign "${OPTS[@]}" --identifier "$PREFIXE.engine" "$APP/Contents/Helpers/amazon-gestures"
codesign "${OPTS[@]}" "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dv "$APP/Contents/Helpers/apple-gestures-usb-probe"
codesign -dv "$APP/Contents/Helpers/amazon-gestures"
codesign -dv "$APP"
echo "OK : signé avec l'identité choisie."

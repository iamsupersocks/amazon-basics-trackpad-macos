#!/usr/bin/env bash
# Construit « Gestes Pavé.app » sur le Mac, depuis la racine du dépôt.
#   apps/gestes-pave/kit/build.sh            # cargo --locked (lockfile existant)
#   OFFLINE=1 apps/gestes-pave/kit/build.sh  # ajoute --offline si le cache cargo est déjà rempli
#   OUT=/chemin apps/gestes-pave/kit/build.sh
# Ni signature, ni installation, ni réseau au-delà de ce que cargo --locked exige.
set -euo pipefail
umask 022

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$ROOT"
OUT="${OUT:-target/gestes-pave-kit}"
APP="$OUT/Gestes Pavé.app"
BIN="$OUT/bin"
KIT="$ROOT/apps/gestes-pave/kit"
export CARGO_TARGET_DIR="$ROOT/target"
export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$HOME=/build"$'\x1f'"--remap-path-prefix=$ROOT=/source"
SWIFT_FLAGS=(-swift-version 6 -O -target arm64-apple-macosx27.0 -file-prefix-map "$ROOT=/source" -file-prefix-map "$HOME=/build" -file-compilation-dir /source)
[[ "$(uname -sm)" == 'Darwin arm64' ]] || { echo 'Build on an Apple silicon Mac.' >&2; exit 1; }
unset MACOSX_DEPLOYMENT_TARGET
CARGO_FLAGS=(--locked)
if [[ "${OFFLINE:-0}" == "1" ]]; then CARGO_FLAGS+=(--offline); fi

[[ -f Cargo.lock ]] || { echo "Cargo.lock absent : refus (build --locked impossible)" >&2; exit 1; }
mkdir -p "$BIN"

echo "== moteur amazon-gestures"
cargo build --release --target aarch64-apple-darwin "${CARGO_FLAGS[@]}" --bin amazon-gestures

echo "== sonde apple-gestures-usb-probe"
swiftc "${SWIFT_FLAGS[@]}" -framework IOKit -framework IOUSBHost -framework CoreGraphics \
  -o "$BIN/apple-gestures-usb-probe" probes/apple-gestures-usb-probe/Sources/*.swift

echo "== app gestes-pave"
swiftc "${SWIFT_FLAGS[@]}" -framework AppKit -framework CoreGraphics \
  -o "$BIN/gestes-pave" apps/gestes-pave/Sources/*.swift

echo "== tests hors ligne"
"$BIN/gestes-pave" --selftest
"$BIN/apple-gestures-usb-probe" selftest
env -u CARGO_ENCODED_RUSTFLAGS cargo test "${CARGO_FLAGS[@]}"

echo "== assemblage"
if [[ -e "$APP" ]]; then mv "$APP" "$OUT/previous-$(uuidgen).app"; fi
RES="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$RES"
cp LICENSE-MIT LICENSE-APACHE THIRD-PARTY-NOTICES.txt "$RES/"
ICONS="$OUT/Trackpad.iconset"
mkdir -p "$ICONS"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$KIT/Trackpad.png" --out "$ICONS/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size*2))" "$((size*2))" "$KIT/Trackpad.png" --out "$ICONS/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONS" -o "$RES/Trackpad.icns"
cp "apps/gestes-pave/kit/Info.plist" "$APP/Contents/Info.plist"
chmod 644 "$RES"/* "$APP/Contents/Info.plist"
cp "$BIN/gestes-pave" "$APP/Contents/MacOS/gestes-pave"
cp "target/aarch64-apple-darwin/release/amazon-gestures" "$APP/Contents/Helpers/amazon-gestures"
cp "$BIN/apple-gestures-usb-probe" "$APP/Contents/Helpers/apple-gestures-usb-probe"
strip -x "$APP/Contents/Helpers/amazon-gestures" "$APP/Contents/Helpers/apple-gestures-usb-probe" "$APP/Contents/MacOS/gestes-pave"
chmod 755 "$APP/Contents/MacOS/gestes-pave" "$APP/Contents/Helpers/amazon-gestures" \
  "$APP/Contents/Helpers/apple-gestures-usb-probe"
plutil -lint "$APP/Contents/Info.plist"

echo "OK : $APP — next: IDENTITE=- bash apps/gestes-pave/kit/sign.sh"

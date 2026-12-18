#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
APP="${1:-target/gestes-pave-kit/Gestes Pavé.app}"
PROBE="$APP/Contents/Helpers/apple-gestures-usb-probe"
ENGINE="$APP/Contents/Helpers/amazon-gestures"
VECTORS=probes/apple-gestures-usb-probe/vectors
WORK=$(mktemp -d "${TMPDIR:-/tmp}/gestes-check.XXXXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
codesign --verify --deep --strict "$APP"
"$APP/Contents/MacOS/gestes-pave" --selftest > "$WORK/menu"
tail -1 "$WORK/menu"
"$PROBE" selftest | tail -1
"$PROBE" decode < "$VECTORS/valid.hex" | grep 'accepted=4 rejected=0'
rejection=0
"$PROBE" decode < "$VECTORS/malformed.hex" > "$WORK/refused" || rejection=$?
[[ $rejection == 5 ]]
grep 'accepted=0 rejected=13' "$WORK/refused"
"$ENGINE" replay --summary-only "$VECTORS/amazon-swipe-left.hex" | grep 'accepted=9 rejected=0 .*shortcuts=1 ctrl_right=0 ctrl_left=1 ctrl_up=0 ctrl_down=0'
python3 bench/mirror.py < "$VECTORS/amazon-swipe-left.hex" | "$ENGINE" replay --summary-only | grep 'accepted=9 rejected=0 .*shortcuts=1 ctrl_right=1 ctrl_left=0 ctrl_up=0 ctrl_down=0'
swiftc -swift-version 6 -parse-as-library -framework AppKit -framework CoreGraphics -o "$WORK/pipes" \
  apps/gestes-pave/Sources/{App,SupervisorPolicy}.swift bench/PipeTest.swift
"$WORK/pipes"
echo 'Offline checks passed. No USB device opened or input posted.'

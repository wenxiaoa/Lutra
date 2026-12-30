#!/usr/bin/env bash
set -euo pipefail

XCODE_VOLUME="${LUTRA_XCODE_VOLUME:-}"
XCODE_SPARSEBUNDLE="${LUTRA_XCODE_SPARSEBUNDLE:-}"
if [[ -n "$XCODE_VOLUME" && ! -d "$XCODE_VOLUME" && -n "$XCODE_SPARSEBUNDLE" && -d "$XCODE_SPARSEBUNDLE" ]]; then
  echo "==> Mounting Xcode disk image ($XCODE_VOLUME)..."
  diskutil image attach "$XCODE_SPARSEBUNDLE" >/dev/null
fi

XCODE_DEV_DIR=""
if [[ -n "$XCODE_VOLUME" && -d "$XCODE_VOLUME/Xcode.app/Contents/Developer" ]]; then
  XCODE_DEV_DIR="$XCODE_VOLUME/Xcode.app/Contents/Developer"
elif [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  XCODE_DEV_DIR="/Applications/Xcode.app/Contents/Developer"
else
  CURRENT_DEV="$(xcode-select -p 2>/dev/null || true)"
  if [[ "$CURRENT_DEV" == *".app/Contents/Developer" && -d "$CURRENT_DEV" ]]; then
    XCODE_DEV_DIR="$CURRENT_DEV"
  fi
fi

if [[ -z "$XCODE_DEV_DIR" ]]; then
  echo "ERROR: Xcode.app not found. Set LUTRA_XCODE_VOLUME or install /Applications/Xcode.app."
  exit 1
fi

XCODE_APP="${XCODE_DEV_DIR%/Contents/Developer}"
export DEVELOPER_DIR="$XCODE_DEV_DIR"

echo "==> Checking paired Apple TV devices..."
PAIRED_TV=$(xcrun devicectl list devices 2>/dev/null | grep -i "Apple TV" || true)

if [ -z "$PAIRED_TV" ]; then
  echo "==> No paired Apple TV found yet."
  echo "    1. On Apple TV: 设置 -> 遥控器与设备 -> 远程 App 与设备"
  echo "    2. Opening Xcode Devices & Simulators for one-time wireless pairing..."
  open -a "$XCODE_APP"
  sleep 2
  osascript -e 'tell application "Xcode" to activate' \
            -e 'tell application "System Events" to keystroke "2" using {command down, shift down}' 2>/dev/null || true
  echo "    After pairing finishes, re-run this script to launch QuickTime live view."
  exit 0
fi

echo "==> Found paired Apple TV:"
echo "$PAIRED_TV"
echo "==> Launching QuickTime Player live screen window..."
osascript -e 'tell application "QuickTime Player" to activate' \
          -e 'tell application "QuickTime Player" to new movie recording'
echo "==> Done! Click the 'v' next to the red record button and select Apple TV 4K (remembered after first time)."

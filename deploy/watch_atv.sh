#!/usr/bin/env bash
set -euo pipefail

SPARSEBUNDLE="/Volumes/T7_Shield/XcodeDev.sparsebundle"
MOUNT_POINT="/Volumes/XcodeDev"
XCODE_APP="$MOUNT_POINT/Xcode.app"

if [ ! -d "$XCODE_APP" ]; then
  if [ -d "$SPARSEBUNDLE" ]; then
    echo "==> Mounting XcodeDev..."
    hdiutil attach "$SPARSEBUNDLE" -nobrowse -quiet
  else
    echo "Error: $SPARSEBUNDLE not found. Please connect Samsung T7 Shield SSD."
    exit 1
  fi
fi

export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"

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

#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TVOS_DIR="$REPO_ROOT/tvOS"
OUT_DIR="$HOME/Downloads/LutraTV-IPA"
FILE_VERSION="$(grep -E '^LUTRA_VERSION=' "$REPO_ROOT/VERSION" 2>/dev/null | head -n 1 | cut -d'=' -f2- | tr -d '[:space:]' || true)"
VERSION="${LUTRA_VERSION:-$FILE_VERSION}"
if [[ -z "$VERSION" ]]; then
  echo "ERROR: Missing LUTRA_VERSION in $REPO_ROOT/VERSION (or set LUTRA_VERSION env var)." >&2
  exit 1
fi
IPA_NAME="LutraTV-${VERSION}-tvOS.ipa"
IPA_PATH="$OUT_DIR/$IPA_NAME"
CLEAN_BUILD=0

if [[ "${1:-}" == "--clean" ]]; then
  CLEAN_BUILD=1
fi

START_TS="$(date +%s)"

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

export DEVELOPER_DIR="$XCODE_DEV_DIR"
echo "==> Using Xcode: $DEVELOPER_DIR"
xcodebuild -version

if ! xcodebuild -showsdks | grep -q "appletvos"; then
  echo "ERROR: tvOS device SDK (appletvos) not found in $DEVELOPER_DIR."
  echo "Open Xcode once or run: xcodebuild -downloadPlatform tvOS"
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "ERROR: xcodegen not found. Install it first with: brew install xcodegen"
  exit 1
fi

if [[ -n "${LUTRA_BUILD_DIR:-}" ]]; then
  BUILD_DIR="$LUTRA_BUILD_DIR"
elif [[ -n "$XCODE_VOLUME" && -d "$XCODE_VOLUME" && -w "$XCODE_VOLUME" ]]; then
  BUILD_DIR="$XCODE_VOLUME/LutraTV-Build"
else
  BUILD_DIR="$REPO_ROOT/build/tvOS-local"
fi

if [[ "$CLEAN_BUILD" -eq 1 ]]; then
  echo "==> Cleaning build directory: $BUILD_DIR/Build"
  rm -rf "$BUILD_DIR/Build"
fi

mkdir -p "$BUILD_DIR/SourcePackages" "$OUT_DIR"

echo "==> Generating tvOS/LutraTV.xcodeproj..."
(cd "$TVOS_DIR" && xcodegen generate)

echo "==> Building LutraTV (Release, unsigned, tvOS arm64)..."
echo "    Build cache: $BUILD_DIR"
xcodebuild \
  -project "$TVOS_DIR/LutraTV.xcodeproj" \
  -scheme LutraTV \
  -configuration Release \
  -destination 'generic/platform=tvOS' \
  -derivedDataPath "$BUILD_DIR" \
  -clonedSourcePackagesDirPath "$BUILD_DIR/SourcePackages" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP_PATH="$BUILD_DIR/Build/Products/Release-appletvos/LutraTV.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "ERROR: LutraTV.app not found at $APP_PATH"
  exit 1
fi

echo "==> Packaging $IPA_NAME..."
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
mkdir -p "$STAGE_DIR/Payload"
cp -R "$APP_PATH" "$STAGE_DIR/Payload/LutraTV.app"
rm -f "$IPA_PATH"
(cd "$STAGE_DIR" && zip -qry "$IPA_PATH" Payload)

END_TS="$(date +%s)"
ELAPSED="$((END_TS - START_TS))"

echo "==> Done in ${ELAPSED}s!"
echo "    IPA: $IPA_PATH ($(du -h "$IPA_PATH" | awk '{print $1}'))"
open -R "$IPA_PATH"

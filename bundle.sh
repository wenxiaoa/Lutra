#!/usr/bin/env zsh
set -euo pipefail

cd "$(dirname "$0")"

HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-/opt/homebrew}"
export HOMEBREW_PREFIX
export PATH="${HOMEBREW_PREFIX}/bin:/usr/local/bin:$PATH"

APP_NAME="Lutra"
VERSION="${LUTRA_VERSION:-1.3.1}"
BUILD_NUM="${LUTRA_BUILD:-15}"
BUNDLE_DIR="dist/${APP_NAME}.app"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
DMG_PATH="dist/${APP_NAME}-${VERSION}-arm64.dmg"

chmod +x Scripts/BuildMoltenVKLibmpv.sh
./Scripts/BuildMoltenVKLibmpv.sh

echo "==> 1/6 Building ${APP_NAME} ${VERSION} (Release arm64)..."
swift build -c release
BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"

echo "==> 2/6 Creating macOS .app bundle structure..."
rm -rf "${BUNDLE_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

echo "==> 3/6 Bundling self-contained libmpv + MoltenVK Frameworks closure..."
if [[ "${LUTRA_STRICT_MINOS:-0}" == "1" ]]; then
    python3 Scripts/BundleDylibs.py "${BUNDLE_DIR}" --strict-minos
else
    python3 Scripts/BundleDylibs.py "${BUNDLE_DIR}"
fi
mkdir -p "${RESOURCES_DIR}/vulkan/icd.d"
cat > "${RESOURCES_DIR}/vulkan/icd.d/MoltenVK_icd.json" << 'EOF'
{
    "file_format_version": "1.0.0",
    "ICD": {
        "library_path": "../../../Frameworks/libMoltenVK.dylib",
        "api_version": "1.4.0",
        "is_portability_driver": true
    }
}
EOF

echo "==> 4/6 Generating native Lutra AppIcon.icns..."
ICONSET_TMP="$(mktemp -d)/AppIcon.iconset"
swift Scripts/GenerateIcon.swift "${ICONSET_TMP}" "Resources/LutraMasterIcon.png"
iconutil -c icns "${ICONSET_TMP}" -o "${RESOURCES_DIR}/AppIcon.icns"
rm -rf "$(dirname "${ICONSET_TMP}")"

cat > "${CONTENTS_DIR}/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.lutra.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.entertainment</string>
    <key>NSHumanReadableCopyright</key>
    <string>Lutra ${VERSION} · Native Liquid Glass Cinema</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "==> 5/6 Ad-hoc signing ${BUNDLE_DIR}..."
codesign --force --deep --sign - "${BUNDLE_DIR}"
codesign --verify --deep --strict "${BUNDLE_DIR}"

if [[ "${BUILD_DMG:-1}" == "1" ]]; then
    echo "==> 6/6 Packaging drag-to-Applications installer ${DMG_PATH}..."
    rm -f "${DMG_PATH}"
    STAGING_DIR="$(mktemp -d)"
    cp -R "${BUNDLE_DIR}" "${STAGING_DIR}/${APP_NAME}.app"
    ln -s /Applications "${STAGING_DIR}/Applications"
    cp "${RESOURCES_DIR}/AppIcon.icns" "${STAGING_DIR}/.VolumeIcon.icns"
    SetFile -a C "${STAGING_DIR}" 2>/dev/null || true

    hdiutil create \
        -volname "${APP_NAME} ${VERSION}" \
        -srcfolder "${STAGING_DIR}" \
        -ov \
        -format UDZO \
        -imagekey zlib-level=9 \
        "${DMG_PATH}" >/dev/null

    rm -rf "${STAGING_DIR}"
    shasum -a 256 "${DMG_PATH}"
    echo "✅ Packaged DMG successfully: $(pwd)/${DMG_PATH}"
else
    echo "✅ Packaged App successfully: $(pwd)/${BUNDLE_DIR}"
fi

#!/usr/bin/env zsh
set -euo pipefail

cd "$(dirname "$0")"

HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-/opt/homebrew}"
export HOMEBREW_PREFIX
export PATH="${HOMEBREW_PREFIX}/bin:/usr/local/bin:$PATH"

APP_NAME="Lutra"
VERSION_FILE="VERSION"
if [[ ! -f "${VERSION_FILE}" ]]; then
    echo "❌ Missing ${VERSION_FILE} single source of truth." >&2
    exit 1
fi
FILE_VERSION="$(grep -E '^LUTRA_VERSION=' "${VERSION_FILE}" | head -n 1 | cut -d'=' -f2- | tr -d '[:space:]')"
FILE_BUILD="$(grep -E '^LUTRA_BUILD=' "${VERSION_FILE}" | head -n 1 | cut -d'=' -f2- | tr -d '[:space:]')"
if [[ -z "${FILE_VERSION}" || -z "${FILE_BUILD}" ]]; then
    echo "❌ ${VERSION_FILE} must define LUTRA_VERSION and LUTRA_BUILD." >&2
    exit 1
fi
VERSION_OVERRIDDEN=0
if [[ -n "${LUTRA_VERSION:-}" || -n "${LUTRA_BUILD:-}" ]]; then
    VERSION_OVERRIDDEN=1
fi
VERSION="${LUTRA_VERSION:-${FILE_VERSION}}"
BUILD_NUM="${LUTRA_BUILD:-${FILE_BUILD}}"
if [[ "${VERSION_OVERRIDDEN}" == "0" ]]; then
    SWIFT_VER="$(grep -E 'fallbackVersion[[:space:]]*=' Sources/Lutra/Services/ClientIdentity.swift | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')"
    SWIFT_BUILD="$(grep -E 'fallbackBuild[[:space:]]*=' Sources/Lutra/Services/ClientIdentity.swift | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')"
    if [[ "${SWIFT_VER}" != "${FILE_VERSION}" || "${SWIFT_BUILD}" != "${FILE_BUILD}" ]]; then
        echo "❌ Version mismatch: VERSION has ${FILE_VERSION} (${FILE_BUILD}), ClientIdentity.swift has ${SWIFT_VER} (${SWIFT_BUILD})." >&2
        exit 1
    fi
    if [[ -f "tvOS/project.yml" ]]; then
        TV_VER="$(grep -E 'MARKETING_VERSION:' tvOS/project.yml | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')"
        TV_BUILD="$(grep -E 'CURRENT_PROJECT_VERSION:' tvOS/project.yml | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')"
        if [[ "${TV_VER}" != "${FILE_VERSION}" || "${TV_BUILD}" != "${FILE_BUILD}" ]]; then
            echo "❌ Version mismatch: VERSION has ${FILE_VERSION} (${FILE_BUILD}), tvOS/project.yml has ${TV_VER} (${TV_BUILD})." >&2
            exit 1
        fi
    fi
fi
INSTALL_APP="${INSTALL_APP:-0}"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
BUILD_DMG="${BUILD_DMG:-0}"
BUNDLE_DIR="dist/${APP_NAME}.app"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
DMG_PATH="dist/${APP_NAME}-${VERSION}-arm64.dmg"

chmod +x Scripts/BuildMoltenVKLibmpv.sh
./Scripts/BuildMoltenVKLibmpv.sh

echo "==> 1/5 Building ${APP_NAME} ${VERSION} (Release arm64)..."
swift build -c release
BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"

echo "==> 2/5 Creating macOS .app bundle structure..."
rm -rf "${BUNDLE_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

echo "==> 3/5 Bundling self-contained libmpv + MoltenVK Frameworks closure..."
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

echo "==> 4/5 Generating native Lutra AppIcon.icns..."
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

echo "==> 5/5 Ad-hoc signing ${BUNDLE_DIR}..."
codesign --force --deep --sign - "${BUNDLE_DIR}"
codesign --verify --deep --strict "${BUNDLE_DIR}"

if [[ "${INSTALL_APP}" == "1" ]]; then
    TARGET_APP="${INSTALL_DIR}/${APP_NAME}.app"
    STAGING_APP="${INSTALL_DIR}/.${APP_NAME}.staging.$$.app"
    BACKUP_APP="${INSTALL_DIR}/.${APP_NAME}.backup.$(date +%Y%m%d-%H%M%S).app"
    echo "==> Staging ${APP_NAME}.app before replacing ${TARGET_APP}..."
    if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
        echo "⚠️  ${APP_NAME} is currently running; please restart it after installation completes."
    fi
    rm -rf "${STAGING_APP}"
    ditto "${BUNDLE_DIR}" "${STAGING_APP}"
    xattr -dr com.apple.quarantine "${STAGING_APP}" 2>/dev/null || true
    codesign --verify --deep --strict "${STAGING_APP}"

    if [[ -d "${TARGET_APP}" ]]; then
        mv "${TARGET_APP}" "${BACKUP_APP}"
    fi
    if ! mv "${STAGING_APP}" "${TARGET_APP}"; then
        echo "❌ Install swap failed; restoring previous app from ${BACKUP_APP}..." >&2
        if [[ -d "${BACKUP_APP}" ]]; then
            mv "${BACKUP_APP}" "${TARGET_APP}"
        fi
        exit 1
    fi
    if ! codesign --verify --deep --strict "${TARGET_APP}"; then
        echo "❌ Installed app failed signature verification; rolling back to ${BACKUP_APP}..." >&2
        rm -rf "${TARGET_APP}"
        if [[ -d "${BACKUP_APP}" ]]; then
            mv "${BACKUP_APP}" "${TARGET_APP}"
        fi
        exit 1
    fi
    echo "✅ Installed safely to: ${TARGET_APP}"
    if [[ -d "${BACKUP_APP}" ]]; then
        echo "ℹ️  Previous app backed up at: ${BACKUP_APP}"
    fi
fi

if [[ "${BUILD_DMG}" == "1" ]]; then
    echo "==> Packaging drag-to-Applications installer ${DMG_PATH}..."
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
elif [[ "${INSTALL_APP}" != "1" ]]; then
    echo "✅ Candidate App ready (not installed): $(pwd)/${BUNDLE_DIR}"
    echo "ℹ️  To install safely with backup: INSTALL_APP=1 ./bundle.sh"
fi

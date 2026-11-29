#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="ChainBar"
BUNDLE_ID="art.ethever.ChainBar"
VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
DO_ZIP=0
DO_INSTALL=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            VERSION="${2:?missing version}"
            shift 2
            ;;
        --zip)
            DO_ZIP=1
            shift
            ;;
        --install)
            DO_INSTALL=1
            shift
            ;;
        -h|--help)
            echo "Usage: ./build-app.sh [--version 0.1.0] [--zip] [--install]"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

DIST_DIR="${PROJECT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ICON_ICNS="${PROJECT_DIR}/Resources/AppIcon.icns"

cd "${PROJECT_DIR}"

if [[ ! -f "${ICON_ICNS}" && -f "${PROJECT_DIR}/scripts/generate-icon.swift" ]]; then
    echo "==> 生成原生 macOS 应用图标 (${ICON_ICNS}) ..."
    mkdir -p "${PROJECT_DIR}/Resources"
    swift "${PROJECT_DIR}/scripts/generate-icon.swift" "${ICON_ICNS}"
fi

echo "==> 编译 Release 版本 (${APP_NAME} v${VERSION}) ..."
swift build --disable-sandbox -c release

BIN_PATH="${PROJECT_DIR}/.build/release/${APP_NAME}"
[[ -x "${BIN_PATH}" ]] || { echo "ERROR: 未找到编译产物 ${BIN_PATH}" >&2; exit 1; }

echo "==> 组装原生 macOS 应用包 ${APP_BUNDLE} ..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod 755 "${MACOS_DIR}/${APP_NAME}"

ICON_PLIST_ENTRY=""
if [[ -f "${ICON_ICNS}" ]]; then
    cp "${ICON_ICNS}" "${RESOURCES_DIR}/AppIcon.icns"
    ICON_PLIST_ENTRY="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
fi

cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
${ICON_PLIST_ENTRY}
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "==> Ad-hoc 代码签名 ..."
codesign --force --deep --sign - "${APP_BUNDLE}"

echo "OK: 应用已打包 -> ${APP_BUNDLE}"

if [[ "${DO_ZIP}" -eq 1 ]]; then
    ARCH="$(uname -m)"
    ZIP_PATH="${DIST_DIR}/${APP_NAME}-v${VERSION}-${ARCH}.zip"
    rm -f "${ZIP_PATH}"
    ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"
    SHA="$(shasum -a 256 "${ZIP_PATH}" | awk '{print $1}')"
    echo "OK: Release 压缩包 -> ${ZIP_PATH}"
    echo "SHA256: ${SHA}"
fi

if [[ "${DO_INSTALL}" -eq 1 ]]; then
    echo "==> 安装到 /Applications/${APP_NAME}.app ..."
    pkill -x "${APP_NAME}" 2>/dev/null || true
    sleep 0.4
    rm -rf "/Applications/${APP_NAME}.app"
    ditto "${APP_BUNDLE}" "/Applications/${APP_NAME}.app"
    open "/Applications/${APP_NAME}.app"
    echo "OK: 已安装并启动 /Applications/${APP_NAME}.app"
fi

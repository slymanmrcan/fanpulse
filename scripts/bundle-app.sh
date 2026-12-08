#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
APP_NAME="FanPulse.app"
APP_DIR="${DIST_DIR}/${APP_NAME}"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
DAEMONS_DIR="${CONTENTS_DIR}/Library/LaunchDaemons"

APP_BUNDLE_ID="com.fanpulse.app"
HELPER_BUNDLE_ID="com.fanpulse.helper"
DAEMON_PLIST_NAME="com.fanpulse.helper.plist"

VERSION_FILE="${ROOT_DIR}/VERSION"
if [[ -n "${FANPULSE_VERSION:-}" ]]; then
    APP_VERSION="${FANPULSE_VERSION}"
elif [[ -f "${VERSION_FILE}" ]]; then
    APP_VERSION="$(tr -d '[:space:]' < "${VERSION_FILE}")"
else
    APP_VERSION="0.1.0"
fi

if [[ -n "${FANPULSE_BUILD_NUMBER:-}" ]]; then
    BUILD_NUMBER="${FANPULSE_BUILD_NUMBER}"
elif command -v git >/dev/null 2>&1 && git -C "${ROOT_DIR}" rev-parse --git-dir >/dev/null 2>&1; then
    BUILD_NUMBER="$(git -C "${ROOT_DIR}" rev-list --count HEAD 2>/dev/null || echo 1)"
else
    BUILD_NUMBER="1"
fi

SIGN_IDENTITY="${FANPULSE_SIGN_IDENTITY:--}"
TEAM_ID="${FANPULSE_TEAM_ID:-}"
ICON_SRC="${ROOT_DIR}/assets/FanPulse.icns"

echo "==> Building FanPulse v${APP_VERSION} (build ${BUILD_NUMBER})..."
cd "${ROOT_DIR}"
swift build -c release --product fanpulse
swift build -c release --product fanpulse-helper

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="${BIN_DIR}/fanpulse"
HELPER_BIN="${BIN_DIR}/fanpulse-helper"

echo "==> Assembling ${APP_DIR}..."
rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}" "${DAEMONS_DIR}"

cp "${APP_BIN}" "${MACOS_DIR}/FanPulse"
cp "${HELPER_BIN}" "${DAEMONS_DIR}/FanControlHelper"
chmod 755 "${MACOS_DIR}/FanPulse" "${DAEMONS_DIR}/FanControlHelper"

ICON_PLIST_XML=""
if [[ -f "${ICON_SRC}" ]]; then
    cp "${ICON_SRC}" "${RESOURCES_DIR}/FanPulse.icns"
    ICON_PLIST_XML="    <key>CFBundleIconFile</key>
    <string>FanPulse</string>"
fi

# 1. Sign FanControlHelper first so its cdhash is fixed before embedding into FanPulse's Info.plist
echo "==> Signing FanControlHelper (identity: ${SIGN_IDENTITY})..."
if [[ "${SIGN_IDENTITY}" == "-" ]]; then
    codesign --force --sign - \
        --identifier "${HELPER_BUNDLE_ID}" \
        "${DAEMONS_DIR}/FanControlHelper"
else
    codesign --force --sign "${SIGN_IDENTITY}" \
        --options runtime \
        --identifier "${HELPER_BUNDLE_ID}" \
        "${DAEMONS_DIR}/FanControlHelper"
fi

HELPER_CDHASH="$(codesign -dvvv "${DAEMONS_DIR}/FanControlHelper" 2>&1 | awk -F= '/^CDHash=/{print $2; exit}')"
if [[ -z "${HELPER_CDHASH}" ]]; then
    echo "ERROR: Could not extract CDHash from FanControlHelper" >&2
    exit 1
fi
echo "    FanControlHelper CDHash: ${HELPER_CDHASH}"

# 2. Write Contents/Library/LaunchDaemons/com.fanpulse.helper.plist
if [[ -n "${TEAM_ID}" ]]; then
    HELPER_ARGS_XML="        <string>Contents/Library/LaunchDaemons/FanControlHelper</string>
        <string>--team-id</string>
        <string>${TEAM_ID}</string>"
    INFO_PIN_XML="    <key>FanPulseTeamID</key>
    <string>${TEAM_ID}</string>"
else
    HELPER_ARGS_XML="        <string>Contents/Library/LaunchDaemons/FanControlHelper</string>
        <string>--pin-enclosing-app</string>"
    INFO_PIN_XML="    <key>FanPulseHelperCDHash</key>
    <string>${HELPER_CDHASH}</string>"
fi

cat > "${DAEMONS_DIR}/${DAEMON_PLIST_NAME}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${HELPER_BUNDLE_ID}</string>
    <key>BundleProgram</key>
    <string>Contents/Library/LaunchDaemons/FanControlHelper</string>
    <key>ProgramArguments</key>
    <array>
${HELPER_ARGS_XML}
    </array>
    <key>MachServices</key>
    <dict>
        <key>${HELPER_BUNDLE_ID}</key>
        <true/>
    </dict>
    <key>RunAtLoad</key>
    <false/>
    <key>ProcessType</key>
    <string>Adaptive</string>
    <key>EnablePressuredExit</key>
    <false/>
</dict>
</plist>
EOF

# 3. Write Contents/Info.plist (LSUIElement=true -> pure menu bar app, no Dock icon)
cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>tr</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>FanPulse</string>
    <key>CFBundleIdentifier</key>
    <string>${APP_BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>FanPulse</string>
    <key>CFBundleDisplayName</key>
    <string>FanPulse</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
${ICON_PLIST_XML}
${INFO_PIN_XML}
</dict>
</plist>
EOF

# 4. Sign the outer FanPulse.app bundle (sealing Info.plist & LaunchDaemons plist)
echo "==> Signing ${APP_NAME}..."
if [[ "${SIGN_IDENTITY}" == "-" ]]; then
    codesign --force --sign - \
        --identifier "${APP_BUNDLE_ID}" \
        "${APP_DIR}"
else
    codesign --force --sign "${SIGN_IDENTITY}" \
        --options runtime \
        --identifier "${APP_BUNDLE_ID}" \
        "${APP_DIR}"
fi

echo "==> Verifying code signatures..."
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"
APP_CDHASH="$(codesign -dvvv "${APP_DIR}" 2>&1 | awk -F= '/^CDHash=/{print $2; exit}')"
echo "    FanPulse.app CDHash:     ${APP_CDHASH}"
echo "    FanControlHelper CDHash: ${HELPER_CDHASH}"

if [[ "${1:-}" == "--install" ]]; then
    echo "==> Stopping any running FanPulse instance before install..."
    pkill -x FanPulse 2>/dev/null || true
    sleep 0.4
    echo "==> Installing to /Applications/${APP_NAME}..."
    rm -rf "/Applications/${APP_NAME}"
    cp -R "${APP_DIR}" "/Applications/${APP_NAME}"
    echo "==> Installed: /Applications/${APP_NAME}"
    echo "    Note: After rebuilding ad-hoc signed builds, launch /Applications/${APP_NAME}"
    echo "    and toggle Remove -> Install / Enable in Settings if Helper XPC reports a signature mismatch."
else
    echo "==> Bundle ready: ${APP_DIR}"
    echo "    To install to /Applications: ./scripts/bundle-app.sh --install"
fi

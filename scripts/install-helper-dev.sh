#!/usr/bin/env bash
# Installs FanControlHelper as a classic root LaunchDaemon (/Library/LaunchDaemons)
# with strict mutual CDHash code-signing pinning.
#
# Use this for local ad-hoc signed builds where macOS Sequoia's SMAppService/LWCR
# refuses to spawn ad-hoc signed daemons without an Apple Team ID certificate.
#
# Usage:
#   sudo ./scripts/install-helper-dev.sh [install|uninstall] [/Applications/FanPulse.app]
set -euo pipefail

LABEL="com.fanpulse.helper"
DEST="/Library/PrivilegedHelperTools/${LABEL}"
PLIST="/Library/LaunchDaemons/${LABEL}.plist"
ACTION="${1:-install}"
APP_PATH="${2:-/Applications/FanPulse.app}"

if [[ "${EUID}" -ne 0 ]]; then
    echo "ERROR: Please run with sudo:" >&2
    echo "  sudo $0 ${ACTION} ${APP_PATH}" >&2
    exit 1
fi

launchctl bootout "system/${LABEL}" 2>/dev/null || true

case "${ACTION}" in
    install)
        HELPER_SRC="${APP_PATH}/Contents/Library/LaunchDaemons/FanControlHelper"
        if [[ ! -x "${HELPER_SRC}" ]]; then
            echo "ERROR: Helper binary not found at ${HELPER_SRC}" >&2
            echo "       Build and install first: ./scripts/bundle-app.sh --install" >&2
            exit 1
        fi

        APP_CDHASH="$(codesign -dvvv "${APP_PATH}" 2>&1 | awk -F= '/^CDHash=/{print $2; exit}')"
        if [[ -z "${APP_CDHASH}" ]]; then
            echo "ERROR: Could not extract CDHash from ${APP_PATH}" >&2
            exit 1
        fi

        mkdir -p /Library/PrivilegedHelperTools
        install -m 755 -o root -g wheel "${HELPER_SRC}" "${DEST}"

        cat > "${PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${DEST}</string>
        <string>--client-cdhash</string>
        <string>${APP_CDHASH}</string>
    </array>
    <key>MachServices</key>
    <dict>
        <key>${LABEL}</key>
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
        chown root:wheel "${PLIST}"
        chmod 644 "${PLIST}"

        launchctl bootstrap system "${PLIST}"
        echo "==> Installed ${LABEL} (pinned to FanPulse.app CDHash: ${APP_CDHASH})"
        echo "    Click the refresh icon in FanPulse Settings to verify connection."
        ;;
    uninstall)
        rm -f "${DEST}" "${PLIST}"
        echo "==> Removed ${LABEL} LaunchDaemon."
        ;;
    *)
        echo "Usage: sudo $0 [install|uninstall] [/Applications/FanPulse.app]" >&2
        exit 64
        ;;
esac

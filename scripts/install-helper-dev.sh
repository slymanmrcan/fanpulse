#!/usr/bin/env bash
# Installs FanControlHelper as a classic root LaunchDaemon (/Library/LaunchDaemons)
# with strict mutual CDHash code-signing pinning.
#
# Use this for local ad-hoc signed builds where macOS Sequoia's SMAppService/LWCR
# refuses to spawn ad-hoc signed daemons without an Apple Team ID certificate.
#
# Usage:
#   ./scripts/install-helper-dev.sh verify [/Applications/FanPulse.app]
#   sudo ./scripts/install-helper-dev.sh [install|uninstall] [/Applications/FanPulse.app]
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

LABEL="com.fanpulse.helper"
DEST="/Library/PrivilegedHelperTools/${LABEL}"
PLIST="/Library/LaunchDaemons/${LABEL}.plist"
ACTION="${1:-install}"
APP_PATH="${2:-/Applications/FanPulse.app}"

if [[ "${ACTION}" != verify && "${EUID}" -ne 0 ]]; then
    echo "ERROR: Please run with sudo:" >&2
    echo "  sudo $0 ${ACTION} ${APP_PATH}" >&2
    exit 1
fi

cdhash() {
    codesign -dvvv "$1" 2>&1 | awk -F= '/^CDHash=/{print $2}'
}

case "${ACTION}" in
    install|verify)
        # Verify and install the same private copy. The original app can change
        # during installation, and ad-hoc signatures require a trusted local build.
        STAGE="$(mktemp -d /private/tmp/fanpulse-install.XXXXXXXX)"
        trap 'rm -rf -- "${STAGE}"' EXIT
        APP="${STAGE}/FanPulse.app"
        cp -R -P -X "${APP_PATH}" "${APP}"
        HELPER_SRC="${APP}/Contents/Library/LaunchDaemons/FanControlHelper"
        SYMLINK="$(find "${APP}" -type l -print -quit)"
        if [[ -n "${SYMLINK}" || ! -f "${HELPER_SRC}" || ! -x "${HELPER_SRC}" ]]; then
            echo "ERROR: Expected a self-contained FanPulse bundle with an executable helper." >&2
            exit 1
        fi

        codesign --verify --strict --deep -R='identifier "com.fanpulse.app"' "${APP}"
        codesign --verify --strict -R='identifier "com.fanpulse.helper"' "${HELPER_SRC}"
        APP_CDHASH="$(cdhash "${APP}")"
        PIN="$(plutil -extract FanPulseHelperCDHash raw "${APP}/Contents/Info.plist")"
        if [[ ! "${APP_CDHASH}" =~ ^[0-9a-f]{40}$ || ! "${PIN}" =~ ^[0-9a-f]{40}$ || "${PIN}" != "$(cdhash "${HELPER_SRC}")" ]]; then
            echo "ERROR: Invalid app CDHash or mismatched helper pin." >&2
            exit 1
        fi
        echo "==> Verified local app and helper signatures and CDHash pin."
        if [[ "${ACTION}" == verify ]]; then exit 0; fi

        mkdir -p /Library/PrivilegedHelperTools
        launchctl bootout "system/${LABEL}" 2>/dev/null || true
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
        launchctl bootout "system/${LABEL}" 2>/dev/null || true
        rm -f "${DEST}" "${PLIST}"
        echo "==> Removed ${LABEL} LaunchDaemon."
        ;;
    *)
        echo "Usage: $0 [verify|install|uninstall] [/Applications/FanPulse.app]" >&2
        exit 64
        ;;
esac

#!/usr/bin/env bash
set -euo pipefail

APP_NAME="FanPulse.app"
APP_PATH="/Applications/${APP_NAME}"
APP_BUNDLE_ID="com.fanpulse.app"
HELPER_LABEL="com.fanpulse.helper"
LOGS_DIR="${HOME}/Library/Logs/FanPulse"
PREFS_DIR="${HOME}/Library/Preferences"

PURGE=0
for arg in "$@"; do
    case "$arg" in
        --purge) PURGE=1 ;;
        -h|--help)
            echo "Usage: $0 [--purge]"
            echo "  (default)  Quit FanPulse, stop/unload FanControlHelper, remove /Applications/FanPulse.app"
            echo "  --purge    Also remove saved preferences and ~/Library/Logs/FanPulse"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

echo "==> Quitting FanPulse gracefully (restoring macOS automatic fan control)..."
if pgrep -x FanPulse >/dev/null 2>&1; then
    osascript -e 'tell application "FanPulse" to quit' 2>/dev/null || true
    for _ in 1 2 3 4 5 6; do
        pgrep -x FanPulse >/dev/null 2>&1 || break
        sleep 0.5
    done
    pkill -x FanPulse 2>/dev/null || true
fi

HELPER_PIDS="$(pgrep -f 'Contents/Library/LaunchDaemons/FanControlHelper' 2>/dev/null || true)"
HAS_LAUNCHD_JOB=0
if launchctl print "system/${HELPER_LABEL}" >/dev/null 2>&1; then
    HAS_LAUNCHD_JOB=1
fi

if [[ "${HAS_LAUNCHD_JOB}" -eq 1 || -n "${HELPER_PIDS}" ]]; then
    echo "==> Stopping and unloading privileged helper (${HELPER_LABEL}) [sudo required]..."
    sudo launchctl bootout "system/${HELPER_LABEL}" 2>/dev/null || true
    sudo rm -f "/Library/PrivilegedHelperTools/${HELPER_LABEL}" "/Library/LaunchDaemons/${HELPER_LABEL}.plist" 2>/dev/null || true
    # Clean up any orphaned FanControlHelper processes from earlier builds
    REMAINING_PIDS="$(pgrep -f 'Contents/Library/LaunchDaemons/FanControlHelper' 2>/dev/null || true)"
    if [[ -n "${REMAINING_PIDS}" ]]; then
        echo "    Terminating remaining FanControlHelper PIDs: ${REMAINING_PIDS}"
        sudo kill -TERM ${REMAINING_PIDS} 2>/dev/null || true
        sleep 0.5
    fi
else
    echo "==> No running FanControlHelper daemon found."
fi

if [[ -d "${APP_PATH}" ]]; then
    echo "==> Removing ${APP_PATH}..."
    rm -rf "${APP_PATH}"
else
    echo "==> ${APP_PATH} not present."
fi

# Clean temporary single-instance lock & screenshot test plists
rm -f "${TMPDIR:-/tmp}/${APP_BUNDLE_ID}.lock" 2>/dev/null || true
rm -f "${PREFS_DIR}"/com.fanpulse.screenshots.*.plist 2>/dev/null || true

if [[ "${PURGE}" -eq 1 ]]; then
    echo "==> Purging user preferences and local telemetry logs..."
    defaults delete "${APP_BUNDLE_ID}" 2>/dev/null || true
    rm -f "${PREFS_DIR}/${APP_BUNDLE_ID}.plist" 2>/dev/null || true
    rm -rf "${LOGS_DIR}"
else
    echo "==> Kept preferences & logs (run 'make uninstall PURGE=1' to remove them too)."
fi

echo "==> FanPulse uninstalled cleanly."

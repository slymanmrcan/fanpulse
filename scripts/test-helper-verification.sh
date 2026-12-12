#!/usr/bin/env bash
# Test the local installer without loading a daemon or writing to /Library.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="dist/FanPulse.app"
TMP="$(mktemp -d /private/tmp/fanpulse-verify-test.XXXXXXXX)"
trap 'rm -rf -- "${TMP}"' EXIT

expect_rejected() {
    if ./scripts/install-helper-dev.sh verify "$1"; then
        echo "ERROR: Verification accepted $1" >&2
        exit 1
    fi
    echo "Rejected $1 as expected"
}

./scripts/install-helper-dev.sh verify "${APP}"
cp -R "${APP}" "${TMP}/Modified.app"
printf 'invalid' >> "${TMP}/Modified.app/Contents/Library/LaunchDaemons/FanControlHelper"
expect_rejected "${TMP}/Modified.app"

# A valid outer signature alone must not make an incorrect helper pin acceptable.
cp -R "${APP}" "${TMP}/Mismatch.app"
plutil -replace FanPulseHelperCDHash -string 0000000000000000000000000000000000000000 \
    "${TMP}/Mismatch.app/Contents/Info.plist"
codesign --force --sign - --identifier com.fanpulse.app "${TMP}/Mismatch.app"
codesign --verify --strict --deep "${TMP}/Mismatch.app"
expect_rejected "${TMP}/Mismatch.app"

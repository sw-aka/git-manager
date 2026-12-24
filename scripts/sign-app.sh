#!/bin/sh
# Sign GitManager.app and the code inside it, innermost first.
# Usage: SIGN_IDENTITY=<certificate SHA-1 or name> scripts/sign-app.sh GitManager.app
#
# To move to a Developer ID certificate, set SIGN_OPTIONS='--options runtime
# --timestamp' and notarize the archive before publishing it.
set -eu
app=${1:?Usage: scripts/sign-app.sh path/to/GitManager.app}
identity=${SIGN_IDENTITY:?Set SIGN_IDENTITY to a code-signing identity, or - for ad-hoc}
sign() {
	# shellcheck disable=SC2086 # SIGN_OPTIONS holds separate words.
	codesign --force --sign "$identity" ${SIGN_OPTIONS:---timestamp=none} "$@"
}
sparkle="$app/Contents/Frameworks/Sparkle.framework"
for helper in "$sparkle"/Versions/B/XPCServices/*.xpc "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app"; do
	sign --preserve-metadata=entitlements "$helper"
done
sign "$sparkle"
sign "$app/Contents/Frameworks/GitManagerCore.framework"
sign "$app"
codesign --verify --deep --strict "$app"

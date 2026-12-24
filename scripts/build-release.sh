#!/bin/sh
# Build the universal release app, not yet signed for distribution.
# Usage: scripts/build-release.sh MAJOR.MINOR.PATCH
# Result: build/release/GitManager-unsigned.zip
set -eu
cd "$(dirname "$0")/.."
version=${1:?Usage: scripts/build-release.sh MAJOR.MINOR.PATCH}
python3 scripts/check-version.py "$version" </dev/null
key=$(sed -n 's/^UPDATE_PUBLIC_KEY=//p' "${RELEASE_IDENTITY:-scripts/release-identity.txt}")
[ "${#key}" -eq 44 ] || { echo 'build-release: UPDATE_PUBLIC_KEY is not set in scripts/release-identity.txt' >&2; exit 1; }

make gen PROJECT_SPEC=project.yml
rm -rf build/release
mkdir -p build/release
set -- "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=$version" "UPDATE_PUBLIC_KEY=$key" \
	'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO
if [ -n "${NONO_CAP_FILE:-}" ]; then
	# shellcheck disable=SC2016 # Xcode expands $(inherited), not the shell.
	set -- "$@" 'OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -disable-sandbox'
fi
if [ -n "${UPDATE_FEED_URL:-}" ]; then set -- "$@" "UPDATE_FEED_URL=$UPDATE_FEED_URL"; fi
xcodebuild -project GitManager.xcodeproj -scheme GitManager -configuration Release \
	-destination 'generic/platform=macOS' -derivedDataPath build/ReleaseData "$@" build
app=build/ReleaseData/Build/Products/Release/GitManager.app
for binary in MacOS/GitManager Frameworks/GitManagerCore.framework/GitManagerCore Frameworks/Sparkle.framework/Sparkle; do
	case " $(lipo -archs "$app/Contents/$binary") " in
	' arm64 x86_64 ' | ' x86_64 arm64 ') ;;
	*) echo "build-release: $binary is not universal" >&2; exit 1 ;;
	esac
done
ditto -c -k --norsrc --noextattr --keepParent "$app" build/release/GitManager-unsigned.zip

#!/bin/sh
# Sign the app, check it, and create the files of a release in build/release.
# Usage: SIGN_IDENTITY=... SPARKLE_PRIVATE_KEY=... scripts/package-release.sh VERSION GitManager.app
set -eu
cd "$(dirname "$0")/.."
version=${1:?Usage: scripts/package-release.sh VERSION GitManager.app}
app=${2:?Usage: scripts/package-release.sh VERSION GitManager.app}
identity_file=${RELEASE_IDENTITY:-scripts/release-identity.txt}
repository=${GITHUB_REPOSITORY:-sw-aka/git-manager}
fail() {
	echo "package-release: $1" >&2
	exit 1
}
pinned() { sed -n "s/^$1=//p" "$identity_file"; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }

python3 scripts/check-version.py "$version" </dev/null
certificate=$(pinned SIGNING_CERTIFICATE_SHA256)
key=$(pinned UPDATE_PUBLIC_KEY)
[ "${#certificate}" -eq 64 ] && [ "${#key}" -eq 44 ] || fail "$identity_file has no certificate or update key yet"
[ "$(plist CFBundleIdentifier)" = com.alldeploy.gitmanager ] || fail 'wrong bundle identifier'
[ "$(plist CFBundleShortVersionString)" = "$version" ] && [ "$(plist CFBundleVersion)" = "$version" ] || fail 'wrong version'
[ "$(plist SUPublicEDKey)" = "$key" ] || fail 'the app does not contain the pinned update key'
[ "$(plist SURequireSignedFeed)" = true ] || fail 'the app does not ask for a signed update list'

sh scripts/sign-app.sh "$app"

# Every signed part must carry the pinned certificate.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
frameworks="$app/Contents/Frameworks"
for part in "$app" "$frameworks/GitManagerCore.framework" "$frameworks/Sparkle.framework" \
	"$frameworks/Sparkle.framework/Versions/B/Autoupdate" "$frameworks/Sparkle.framework/Versions/B/Updater.app" \
	"$frameworks/Sparkle.framework/Versions/B/XPCServices/"*.xpc; do
	rm -f "$work/certificate0"
	codesign -d --extract-certificates="$work/certificate" "$part" 2>/dev/null || true
	[ -f "$work/certificate0" ] || fail "$part has no signing certificate"
	[ "$(shasum -a 256 "$work/certificate0" | cut -d ' ' -f 1)" = "$certificate" ] ||
		fail "$part is not signed with the certificate in $identity_file"
done

archive="GitManager-$version.zip"
mkdir -p build/release
rm -f "build/release/$archive" "build/release/$archive.sha256" build/release/appcast.xml
ditto -c -k --norsrc --noextattr --keepParent "$app" "build/release/$archive"
# Check the archive itself, as someone who downloads it would.
ditto -x -k "build/release/$archive" "$work/unpacked"
codesign --verify --deep --strict "$work/unpacked/GitManager.app"
(cd build/release && shasum -a 256 "$archive" >"$archive.sha256")
signature=$(swift scripts/sign-update.swift "$key" "build/release/$archive")
[ "${#signature}" -eq 88 ] || fail 'could not sign the update'

cat >build/release/appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Git Manager</title>
    <item>
      <title>Version $version</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$version</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(plist LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/$repository/releases</sparkle:fullReleaseNotesLink>
      <enclosure url="${UPDATE_DOWNLOAD_BASE:-https://github.com/$repository/releases/download/v$version}/$archive" length="$(stat -f %z "build/release/$archive")" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
# Installed copies refuse a list without this signature. Nothing may change the file afterwards.
swift scripts/sign-update.swift --feed "$key" build/release/appcast.xml
xmllint --noout build/release/appcast.xml
cat "build/release/$archive.sha256"

#!/bin/sh
# Download the pinned build dependencies into vendor/ and check their SHA-256.
# Sparkle provides in-app updates; XcodeGen generates the Xcode project.
set -eu
cd "$(dirname "$0")/.."
mkdir -p vendor/downloads

# fetch NAME VERSION SHA256 URL: prints nothing when the version is already there.
fetch() {
	name=$1 version=$2 checksum=$3 url=$4
	archive="vendor/downloads/$name-$version.${url##*/}"
	[ "$(cat "vendor/$name/.version" 2>/dev/null || true)" != "$version $checksum" ] || return 0
	echo "Downloading $name $version"
	curl --fail --silent --show-error --location --proto '=https' --retry 3 --output "$archive" "$url"
	if ! printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c - >/dev/null; then
		rm -f "$archive"
		echo "bootstrap: $name $version does not match its checksum" >&2
		exit 1
	fi
	rm -rf "vendor/$name"
	mkdir -p "vendor/$name"
	case "$archive" in
	*.zip) ditto -x -k "$archive" "vendor/$name" ;;
	*) tar -xf "$archive" -C "vendor/$name" ;;
	esac
	rm -f "$archive"
	echo "$version $checksum" >"vendor/$name/.version"
}

fetch Sparkle 2.10.0 c2bf58aa8387266ac179357b1415d6f2635f044da8be41042af32425dae6da0c \
	https://github.com/sparkle-project/Sparkle/releases/download/2.10.0/Sparkle-2.10.0.tar.xz
fetch XcodeGen 2.45.4 090ec29491aad50aec10631bf6e62253fed733c50f3aab0f5ffc86bc170bdbef \
	https://github.com/yonaskolb/XcodeGen/releases/download/2.45.4/xcodegen.zip

#!/bin/sh
# Import the release certificate on a GitHub Actions runner, into a temporary
# keychain that the workflow deletes. Do not run this on your own Mac: it
# changes the keychain search list.
set -eu
umask 077
[ "${GITHUB_ACTIONS:-}" = true ] || { echo 'import-signing-cert: runs only on GitHub Actions' >&2; exit 1; }
: "${RUNNER_TEMP:?}" "${GITHUB_ENV:?}"
: "${GIT_MANAGER_SIGNING_P12_BASE64:?Add the GIT_MANAGER_SIGNING_P12_BASE64 secret}"
: "${GIT_MANAGER_SIGNING_P12_PASSWORD:?Add the GIT_MANAGER_SIGNING_P12_PASSWORD secret}"
# Passwords go to security through its input, because other processes can read
# command arguments. Its command parser treats some characters specially.
case "$GIT_MANAGER_SIGNING_P12_PASSWORD" in
*[!A-Za-z0-9+/=_.-]*) echo 'import-signing-cert: use a password of letters, digits and + / = _ . -' >&2; exit 1 ;;
esac
keychain="$RUNNER_TEMP/release-signing.keychain-db"
p12="$RUNNER_TEMP/release-signing.p12"
trap 'rm -f "$p12"' EXIT
password=$(openssl rand -hex 32)
printf '%s' "$GIT_MANAGER_SIGNING_P12_BASE64" | base64 --decode >"$p12"
echo "create-keychain -p $password \"$keychain\"" | security -i
security set-keychain-settings -lut 3600 "$keychain"
echo "unlock-keychain -p $password \"$keychain\"" | security -i
# -x makes the key non-extractable; only codesign may use it without a prompt.
echo "import \"$p12\" -k \"$keychain\" -f pkcs12 -P $GIT_MANAGER_SIGNING_P12_PASSWORD -x -T /usr/bin/codesign" |
	security -i >/dev/null
rm -f "$p12"
echo "set-key-partition-list -S apple:,codesign: -s -k $password \"$keychain\"" | security -i >/dev/null
# codesign finds an identity only in a keychain on the search list.
security list-keychains -d user | xargs security list-keychains -d user -s "$keychain"
# A self-signed certificate is listed as untrusted, but codesign accepts it.
identity=$(security find-identity -p codesigning "$keychain" |
	awk '$1 ~ /^[0-9]+\)$/ && $2 ~ /^[0-9A-F]+$/ && length($2) == 40 { print $2 }' | sort -u)
[ "${#identity}" -eq 40 ] || { echo 'import-signing-cert: the .p12 file must hold exactly one code-signing identity' >&2; exit 1; }
echo "SIGN_IDENTITY=$identity" >>"$GITHUB_ENV"

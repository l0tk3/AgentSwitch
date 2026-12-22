#!/usr/bin/env bash
# CI only (.github/workflows ci.yml's release build and mac-notarize.yml): a keychain of the run's own with the
# Developer ID Application certificate, for scripts/build-app.sh to sign with. It writes SIGN_KEYCHAIN and
# SIGN_IDENTITY to $GITHUB_ENV. The keychain is $RUNNER_TEMP/signing.keychain-db; the job deletes it at its end.
#
#   MAC_CERT_P12 (the .p12 in base64) MAC_CERT_PASSWORD scripts/ci-signing-keychain.sh
#
# Nothing of the certificate, its password or the keychain's password is printed; the .p12 is removed once imported.
set -euo pipefail
umask 077
: "${RUNNER_TEMP:?}" "${GITHUB_ENV:?}" "${MAC_CERT_P12:?}" "${MAC_CERT_PASSWORD:?}"
kc="$RUNNER_TEMP/signing.keychain-db"
p12="$RUNNER_TEMP/cert.p12"
trap 'rm -f "$p12"' EXIT
kcpass="$(uuidgen)"
printf '%s' "$MAC_CERT_P12" | base64 --decode > "$p12"
unset MAC_CERT_P12
security create-keychain -p "$kcpass" "$kc"
# Locked again by itself after an hour; the job locks it as soon as the app is signed.
security set-keychain-settings -lut 3600 "$kc"
security unlock-keychain -p "$kcpass" "$kc"
security import "$p12" -k "$kc" -P "$MAC_CERT_PASSWORD" -T /usr/bin/codesign
unset MAC_CERT_PASSWORD
security set-key-partition-list -S apple-tool:,apple: -s -k "$kcpass" "$kc" > /dev/null
unset kcpass
rm -f "$p12"
# The intermediate the certificate is issued by (Developer ID G2), which the runner lacks: without it the identity is
# not trusted, not "valid" (the first try, 2026-12-22). Apple's, checked against its SHA-256.
ca="$RUNNER_TEMP/DeveloperIDG2CA.cer"
curl -fsSLo "$ca" https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer
echo "f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a  $ca" | shasum -a 256 -c -
security import "$ca" -k "$kc"
identity="$(security find-identity -v -p codesigning "$kc" | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1)"
if [ -z "$identity" ]; then
  echo "no valid Developer ID Application identity in MAC_CERT_P12 ($(security find-identity -p codesigning "$kc" | grep -c 'Developer ID Application' || true) found, not valid)" >&2
  exit 1
fi
# codesign looks for the identity through the search list even with --keychain: the keychain goes first on it, the
# others kept as they are, one per line with their quotes taken off (a path may hold spaces; review #4027).
listed="$(security list-keychains -d user)"
keep=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
  line="${line#\"}"; line="${line%\"}"
  [ -n "$line" ] && [ "$line" != "$kc" ] && keep+=("$line")
done <<< "$listed"
security list-keychains -d user -s "$kc" ${keep[@]+"${keep[@]}"}
echo "SIGN_KEYCHAIN=$kc" >> "$GITHUB_ENV"
echo "SIGN_IDENTITY=$identity" >> "$GITHUB_ENV"

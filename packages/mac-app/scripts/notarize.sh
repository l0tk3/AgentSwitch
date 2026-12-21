#!/usr/bin/env bash
# Notarizes a Developer ID-signed AgentSwitch.app (scripts/build-app.sh with SIGN_IDENTITY="Developer ID Application…")
# and staples the ticket to it, then packs it: what Gatekeeper opens without a warning, offline too.
#
#   ASC_KEY_PATH=… ASC_KEY_ID=… ASC_ISSUER_ID=… scripts/notarize.sh build/AgentSwitch.app out.zip
#
# The App Store Connect API key (a .p8) is read by notarytool from its path; nothing of it is printed. Apple's log for
# the submission is printed whatever the verdict: on "Invalid" it names each file it refused and why.
set -euo pipefail
APP="${1:?the app}"; OUT="${2:?the zip to write}"
: "${ASC_KEY_PATH:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
ditto -c -k --keepParent "$APP" "$work/submit.zip"
auth=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
xcrun notarytool submit "$work/submit.zip" "${auth[@]}" --wait --timeout 60m --output-format json > "$work/result.json" || true
id="$(plutil -extract id raw -o - "$work/result.json" 2>/dev/null || true)"
status="$(plutil -extract status raw -o - "$work/result.json" 2>/dev/null || true)"
echo "notarization ${id:-?}: ${status:-no answer}"
[ -n "$id" ] && xcrun notarytool log "$id" "${auth[@]}" || true
[ "$status" = "Accepted" ] || { echo "not accepted" >&2; exit 1; }
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"
ditto -c -k --keepParent "$APP" "$OUT"

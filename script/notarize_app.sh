#!/bin/bash
set -euo pipefail
app="${1:?usage: notarize_app.sh path/to/Yuji.app}"
: "${YUJI_NOTARY_KEY:?Missing App Store Connect notarization key}"
: "${YUJI_NOTARY_KEY_ID:?Missing notarization key ID}"
: "${YUJI_NOTARY_ISSUER_ID:?Missing notarization issuer ID}"
[[ "$YUJI_NOTARY_KEY_ID" =~ ^[A-Z0-9]{10}$ ]]
[[ "$YUJI_NOTARY_ISSUER_ID" =~ ^[a-fA-F0-9-]{36}$ ]]
umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
printf '%s\n' "$YUJI_NOTARY_KEY" > "$work/AuthKey.p8"
unset YUJI_NOTARY_KEY
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "$work/Yuji.zip"
submitted=0
for attempt in 1 2; do
  if xcrun notarytool submit "$work/Yuji.zip" --key "$work/AuthKey.p8" \
    --key-id "$YUJI_NOTARY_KEY_ID" --issuer "$YUJI_NOTARY_ISSUER_ID" \
    --wait --timeout 45m --output-format json > "$work/result.json"; then
    submitted=1
    break
  fi
  sleep 10
done
[[ "$submitted" == 1 ]] || { echo "::error::notarytool submit failed after retries."; exit 1; }
status="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "$work/result.json")"
if [[ "$status" != Accepted ]]; then
  submission_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "$work/result.json" 2>/dev/null || true)"
  if [[ -n "$submission_id" ]]; then
    xcrun notarytool log "$submission_id" --key "$work/AuthKey.p8" \
      --key-id "$YUJI_NOTARY_KEY_ID" --issuer "$YUJI_NOTARY_ISSUER_ID" || true
  fi
  echo "::error::Apple notarization did not accept the app ($status)."
  exit 1
fi
stapled=0
for attempt in 1 2 3 4 5; do
  if xcrun stapler staple "$app"; then
    stapled=1
    break
  fi
  sleep 5
done
[[ "$stapled" == 1 ]] || { echo "::error::stapler staple failed after retries."; exit 1; }
xcrun stapler validate "$app"
syspolicy_check distribution "$app"

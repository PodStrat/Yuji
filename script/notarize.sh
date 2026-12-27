#!/bin/bash
set -euo pipefail
product="${1:?usage: notarize.sh path/to/Yuji.app|path/to/Yuji-arm64.dmg}"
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
auth=(--key "$work/AuthKey.p8" --key-id "$YUJI_NOTARY_KEY_ID" --issuer "$YUJI_NOTARY_ISSUER_ID")
case "$product" in
  *.app)
    codesign --verify --deep --strict "$product"
    archive="$work/Yuji.zip"
    ditto -c -k --keepParent "$product" "$archive"
    ;;
  *.dmg)
    # Submit the actual signed disk image, never a ZIP of its contents.
    archive="$product"
    codesign --verify --strict "$archive"
    ;;
  *) echo "Unsupported notarization target: $product" >&2; exit 1 ;;
esac
for attempt in 1 2; do
  if xcrun notarytool submit "$archive" "${auth[@]}" --wait --timeout 45m \
    --output-format json > "$work/result.json"; then
    break
  fi
  if [[ "$attempt" == 2 ]]; then
    echo "::error::notarytool submit failed for $product after retries."
    exit 1
  fi
  sleep 10
done
status="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["status"])' "$work/result.json")"
submission_id="$(python3 -c 'import json,sys,uuid; print(uuid.UUID(json.load(open(sys.argv[1]))["id"]))' "$work/result.json")"
echo "Notarization of ${product##*/}: $status ($submission_id)"
if [[ "$status" != Accepted ]]; then
  xcrun notarytool log "$submission_id" "${auth[@]}" || true
  echo "::error::Apple notarization did not accept $product ($status)."
  exit 1
fi
for attempt in 1 2 3 4 5; do
  if xcrun stapler staple "$product"; then
    break
  fi
  if [[ "$attempt" == 5 ]]; then
    echo "::error::Failed to staple $product after retries."
    exit 1
  fi
  sleep 5
done
xcrun stapler validate "$product"
if [[ "$product" == *.app ]]; then
  syspolicy_check distribution "$product"
else
  spctl --assess --type open --context context:primary-signature --verbose=2 "$product"
fi

#!/bin/bash
set -euo pipefail
: "${YUJI_DEVELOPER_ID_P12:?Missing Developer ID certificate}"
: "${YUJI_DEVELOPER_ID_P12_PASSWORD:?Missing Developer ID certificate password}"
: "${YUJI_DEVELOPER_ID_TEAM_ID:?Missing Developer ID team}"
[[ "$YUJI_DEVELOPER_ID_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]

umask 077
keychain="$RUNNER_TEMP/yuji-release.keychain-db"
certificate="$RUNNER_TEMP/yuji-release.p12"
trap 'rm -f "$certificate"' EXIT
if [[ -f "$keychain" ]]; then
  security delete-keychain "$keychain" >/dev/null 2>&1 || rm -f "$keychain"
fi
printf '%s' "$YUJI_DEVELOPER_ID_P12" | base64 -D >"$certificate"
password="$(openssl rand -hex 24)"
echo "::add-mask::$password"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 5400 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$certificate" -k "$keychain" -f pkcs12 -P "$YUJI_DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
existing_keychains=()
while IFS= read -r line; do
  kc="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*"(.*)"[[:space:]]*$/\1/')"
  [[ -n "$kc" && "$kc" != "$keychain" ]] && existing_keychains+=("$kc")
done < <(security list-keychains -d user)
security list-keychains -d user -s "$keychain" "${existing_keychains[@]}"
identity="$(security find-identity -v -p codesigning "$keychain" |
  awk -v team="($YUJI_DEVELOPER_ID_TEAM_ID)" '/Developer ID Application:/ && index($0, team) { print $2 }')"
[[ "$identity" =~ ^[A-F0-9]{40}$ ]]
printf 'YUJI_SIGN_IDENTITY=%s\n' "$identity" >>"$GITHUB_ENV"
printf 'YUJI_SIGN_KEYCHAIN=%s\n' "$keychain" >>"$GITHUB_ENV"

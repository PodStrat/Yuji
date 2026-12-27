#!/bin/bash
# Build a Finder-mountable release image from a complete, signed app bundle.
set -euo pipefail
app="${1:?usage: make_dmg.sh /path/to/语记.app output-directory}"
output="${2:?missing output directory}"
release="${YUJI_RELEASE_DMG:-0}"
if [[ "$release" == 1 ]]; then
  identity="${YUJI_SIGN_IDENTITY:?Missing Developer ID signing identity}"
  team="${YUJI_DEVELOPER_ID_TEAM_ID:?Missing Developer ID team}"
  [[ "$identity" =~ ^[A-F0-9]{40}$ && "$team" =~ ^[A-Z0-9]{10}$ ]]
  # Keep the key out of the environment of packaging and runtime checks.
  export -n YUJI_NOTARY_KEY
fi
mkdir -p "$output"
output="$(cd "$output" && pwd)"
work="$(mktemp -d "$output/.image.XXXXXX")"
mountpoint="$work/mounted"
mounted=0
detach_dmg() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if hdiutil detach "$mountpoint" 2>/dev/null; then
      mounted=0
      return 0
    fi
    sleep 2
  done
  lsof +f -- "$mountpoint" 2>/dev/null || true
  for attempt in 1 2 3; do
    if hdiutil detach -force "$mountpoint" 2>/dev/null; then
      mounted=0
      return 0
    fi
    sleep 2
  done
  hdiutil detach -force "$mountpoint"
  mounted=0
}
cleanup() {
  if [[ "$mounted" == 1 ]]; then detach_dmg >/dev/null 2>&1 || return; fi
  rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/payload" "$work/assets" "$mountpoint"
codesign --verify --deep --strict "$app"
cp -cR "$app" "$work/payload/语记.app" 2>/dev/null || ditto "$app" "$work/payload/语记.app"
ln -s /Applications "$work/payload/Applications"
name=Yuji-arm64
# ULMO uses LZMA and is supported by every macOS release Yuji targets.
created=0
for attempt in 1 2 3; do
  rm -f "$work/assets/$name.dmg"
  if hdiutil create -fs HFS+ -volname '语记 Yuji' -srcfolder "$work/payload" -format ULMO \
    "$work/assets/$name.dmg"; then
    created=1
    break
  fi
  if [[ "$attempt" != 3 ]]; then sleep 3; fi
done
[[ "$created" == 1 ]] || { echo "Failed to create $name.dmg" >&2; exit 1; }
dmg="$work/assets/$name.dmg"
if [[ "$release" == 1 ]]; then
  # Stapling changes the image, so do it before the final mount and checksums.
  dmg_sign=(codesign --sign "$identity" --timestamp --identifier local.yuji.voice.dmg)
  if [[ -n "${YUJI_SIGN_KEYCHAIN:-}" ]]; then
    dmg_sign+=(--keychain "$YUJI_SIGN_KEYCHAIN")
  fi
  "${dmg_sign[@]}" "$dmg"
  YUJI_NOTARY_KEY="${YUJI_NOTARY_KEY:?Missing notarization key}" "$(dirname "$0")/notarize.sh" "$dmg"
  unset YUJI_NOTARY_KEY
  codesign --verify --strict -R="anchor apple generic and identifier \"local.yuji.voice.dmg\" and certificate leaf[subject.OU] = \"$team\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" "$dmg"
fi
hdiutil verify "$dmg"
hdiutil attach -nobrowse -noautoopen -readonly -mountpoint "$mountpoint" "$dmg"
mounted=1
[[ "$(readlink "$mountpoint/Applications")" == /Applications ]]
codesign --verify --deep --strict "$mountpoint/语记.app"
if [[ "$release" == 1 || "${YUJI_REQUIRE_STAPLED_APP:-0}" == 1 ]]; then
  xcrun stapler validate "$mountpoint/语记.app"
fi
/usr/bin/lipo "$mountpoint/语记.app/Contents/MacOS/Yuji" -verify_arch arm64
env -i PATH=/nonexistent "$mountpoint/语记.app/Contents/MacOS/Yuji" --check-python-runtime
resources="$mountpoint/语记.app/Contents/Resources"
test -s "$resources/ModelCatalog.json"
test -s "$resources/YujiModels.json"
[[ -z "$(find "$resources" -name '*.safetensors' -print -quit)" ]]

detach_dmg
(
  cd "$work/assets"
  for file in "$name".*; do
    (( $(stat -f %z "$file") < 2147483648 )) || { echo "Oversize release part: $file" >&2; exit 1; }
  done
  shasum -a 256 "$name".* > SHA256SUMS.txt
)
# Publish only this invocation's verified set; discard obsolete parts on reruns.
find "$output" -maxdepth 1 -type f \( -name "$name.dmg" -o -name "$name.*.dmgpart" -o -name SHA256SUMS.txt \) -delete
mv "$work/assets/"* "$output/"

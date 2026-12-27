#!/bin/bash
set -euo pipefail
tag="${1:?usage: publish_release.sh vX.Y.Z asset-directory}"
assets="${2:?missing asset-directory}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Use a stable version tag, e.g. v1.0.1" >&2; exit 1; }
[[ -f "$assets/Yuji-arm64.dmg" && -f "$assets/SHA256SUMS.txt" ]]
( cd "$assets" && shasum -a 256 -c SHA256SUMS.txt )
if [[ "${YUJI_RELEASE_NOTARIZED:-0}" == 1 ]]; then
  # Do not stage an unsigned or unstapled installer, even if packaging was skipped.
  xcrun stapler validate "$assets/Yuji-arm64.dmg"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$assets/Yuji-arm64.dmg"
fi
notes="$(mktemp)"
trap 'rm -f "$notes"' EXIT
cat >"$notes" <<'BODY'
适用于 Apple Silicon Mac，macOS 15 或以上。首次打开后请选择并下载本地模型。

BODY
python3 - "$assets/appcast.xml" "$tag" >>"$notes" <<'PY'
import sys
import xml.etree.ElementTree as ET

feed = ET.parse(sys.argv[1])
version = sys.argv[2][1:]
sparkle = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
summary = feed.findtext(f"channel/item[sparkle:shortVersionString='{version}']/description", namespaces=sparkle)
if not summary or not summary.strip():
    raise SystemExit(f"Missing release notes for {version} in the signed appcast")
print(summary.strip(), end="\n\n")
PY
printf '下载 **Yuji-arm64.dmg**，双击打开，将「语记」拖到 Applications。\n' >>"$notes"
cat >>"$notes" <<'BODY'

已安装支持更新的版本时，点击菜单栏的「语记 → 检查更新…」，可直接安装并重新启动。磁盘镜像供首次安装。

首次打开时，按系统提示授予麦克风和辅助功能权限。在输入框按 Fn 开始听写，再按 Fn 写入。

BODY
if [[ -n "${YUJI_DEVELOPER_ID_TEAM_ID:-}" ]]; then
  printf '此版本使用 Developer ID 签名。从临时签名的旧版本迁移时，macOS 可能会要求重新确认一次权限。\n' >>"$notes"
  if [[ "${YUJI_RELEASE_NOTARIZED:-}" == 1 ]]; then
    printf '\n完整安装版和应用内更新版均已通过 Apple 公证。\n' >>"$notes"
  fi
else
  printf '此版本使用临时签名，未经 Apple 公证。macOS 可能需要重新确认辅助功能。若系统拦截启动，请核对 SHA256SUMS.txt，再为此 App 选择「仍要打开」。\n' >>"$notes"
fi
if gh release view "$tag" --json isDraft >/dev/null 2>&1; then
  [[ "$(gh release view "$tag" --json isDraft --jq .isDraft)" == true ]] || {
    echo "Release $tag is already public; use a new tag to publish a different build." >&2; exit 1; }
else
  gh release create "$tag" --verify-tag --draft --title "语记 $tag · Apple Silicon" --notes-file "$notes"
fi
gh release upload "$tag" "$assets/Yuji-arm64.dmg" "$assets/Yuji-update.zip" "$assets/appcast.xml" "$assets/Yuji-update.json" "$assets/Yuji-speech-tokenizer.json" "$assets/SHA256SUMS.txt" --clobber
# Compare GitHub's asset digests to the local bytes before revealing the draft.
python3 - "$tag" "$assets" <<'PY'
import hashlib, json, pathlib, subprocess, sys
tag, directory = sys.argv[1], pathlib.Path(sys.argv[2])
data = json.loads(subprocess.check_output(["gh","release","view",tag,"--json","assets"]))
remote = {item["name"]:item for item in data["assets"]}
checks = {name:digest for digest,name in (line.split(None,1) for line in (directory/"SHA256SUMS.txt").read_text().splitlines())}
checks["SHA256SUMS.txt"] = hashlib.sha256((directory/"SHA256SUMS.txt").read_bytes()).hexdigest()
if set(remote) != set(checks):
    raise SystemExit(f"Remote assets differ: {set(remote) ^ set(checks)}")
for name, digest in checks.items():
    item=remote[name]
    if item["size"] != (directory/name).stat().st_size or item.get("digest") != "sha256:"+digest:
        raise SystemExit(f"Remote size or digest mismatch: {name}")
PY
# Keep the signed assets private until the physical-Mac acceptance record exists.
# Promoting the draft later preserves the exact installer and update bytes tested.
gh release edit "$tag" --notes-file "$notes" --draft=true
gh release view "$tag" --json url,isDraft

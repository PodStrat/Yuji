#!/usr/bin/env python3
"""Publishable Sparkle payload: a sealed app-only ZIP, signed feed and signed model inventory."""
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

app, assets = [Path(s).resolve() for s in sys.argv[1:3]]
notarized_update = Path(sys.argv[3]).resolve() if len(sys.argv) == 4 else None
info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
if not re.fullmatch(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)", version) or build != version:
    raise SystemExit("Version and Sparkle build number must match the stable version tag")
notes_path = Path(__file__).resolve().parents[1] / "docs" / "releases" / f"{version}.md"
release_notes = os.environ.get("YUJI_RELEASE_SUMMARY", "").strip()
if not release_notes and notes_path.is_file():
    release_notes = notes_path.read_text(encoding="utf-8").strip()
if not release_notes:
    raise SystemExit(f"Missing release notes for {version}: fill in {notes_path} or set YUJI_RELEASE_SUMMARY")
base = "https://github.com/PodStrat/Yuji/releases/download/v" + version + "/"
assets.mkdir(parents=True, exist_ok=True)
sparkle_version = "2.10.1"
tools_sha = "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", ns)


def checksum(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


key = os.environ.pop("YUJI_UPDATE_SIGNING_KEY", None)
with tempfile.TemporaryDirectory(prefix='yuji-update-') as tmp:
    temp = Path(tmp)
    tools = os.environ.get("YUJI_SPARKLE_TOOLS")
    if not tools:
        archive = temp / "sparkle.tar.xz"
        url = f"https://github.com/sparkle-project/Sparkle/releases/download/{sparkle_version}/Sparkle-{sparkle_version}.tar.xz"
        subprocess.run(["curl","-fsSL","--connect-timeout","30","--retry","3","--retry-all-errors","--retry-delay","2","--max-time","300","-o",str(archive),url],check=True)
        if checksum(archive) != tools_sha:
            raise SystemExit("Sparkle tools checksum mismatch")
        subprocess.run(["tar","xJf",str(archive),"-C",tmp,"./bin/sign_update","./bin/generate_keys"],check=True)
        tools = temp / "bin"
    signer = str(Path(tools) / "sign_update")
    if os.getenv("CI") and not key:
        raise SystemExit("Missing signing secret")
    if not key:
        local_key=temp/"signing-key"
        subprocess.run([str(Path(tools)/"generate_keys"),"--account","Paikchu.Yuji.update-signing","-x",str(local_key)],check=True,stdout=subprocess.DEVNULL)
        local_key.chmod(0o600)
        key=local_key.read_text().strip()
        local_key.unlink()
    def sign(file, verify=None):
        args = [signer, "--ed-key-file", "-", "--verify" if verify is not None else "-p"]
        args.append(str(file))
        if verify: args.append(verify)
        return subprocess.run(args,input=(key.strip()+"\n").encode(),
                              stdout=subprocess.PIPE,check=True).stdout.decode().strip()

    thin = notarized_update or app
    if notarized_update:
        thin_info = plistlib.loads((thin / "Contents/Info.plist").read_bytes())
        for name in ("CFBundleShortVersionString", "CFBundleVersion", "CFBundleIdentifier", "SUPublicEDKey"):
            if thin_info[name] != info[name]:
                raise SystemExit(f"Installer and notarized update have different {name}")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(thin)], check=True)
    if notarized_update:
        subprocess.run(["xcrun", "stapler", "validate", str(thin)], check=True)
    if any((thin/"Contents/Resources").rglob("*.safetensors")):
        raise SystemExit("The updater must not bundle model weights")
    if os.getenv("YUJI_DEVELOPER_ID_TEAM_ID"):
        def requirement(bundle):
            entitlements = subprocess.check_output(
                ["codesign", "-d", "--xml", "--entitlements", "-", str(bundle)], stderr=subprocess.DEVNULL
            )
            if not entitlements or plistlib.loads(entitlements).get("com.apple.security.device.audio-input") is not True:
                raise SystemExit(f"Missing audio input entitlement: {bundle}")
            result = subprocess.run(["codesign","-dr","-",str(bundle)],capture_output=True,check=True,text=True)
            return next(line for line in (result.stdout + result.stderr).splitlines() if line.startswith("designated => "))
        if requirement(app) != requirement(thin):
            raise SystemExit("Installer and in-app update have different macOS signing requirements")
    package = assets / "Yuji-update.zip"
    package.unlink(missing_ok=True)
    subprocess.run(["ditto","-c","-k","--keepParent","--norsrc",str(thin),str(package)],check=True)
    if package.stat().st_size >= 2**31: raise SystemExit("App update exceeds the Release asset limit")
    archive_sig = sign(package)
    assert len(base64.b64decode(archive_sig,validate=True)) == 64
    sign(package, archive_sig)
    rss = ET.Element("rss",version="2.0")
    channel = ET.SubElement(rss,"channel")
    ET.SubElement(channel,"title").text = "语记 · macOS 更新"
    item = ET.SubElement(channel,"item")
    ET.SubElement(item,"title").text = "语记 "+version
    ET.SubElement(item, "description", {f"{{{ns}}}format": "markdown"}).text = release_notes
    ET.SubElement(item, f"{{{ns}}}fullReleaseNotesLink").text = f"https://github.com/PodStrat/Yuji/releases/tag/v{version}"
    for name,value in [("version",build),("shortVersionString",version),("minimumSystemVersion",info["LSMinimumSystemVersion"])]:
        ET.SubElement(item,f"{{{ns}}}{name}").text = value
    ET.SubElement(item,"enclosure",{"url":base+package.name,"type":"application/octet-stream",
                  "length":str(package.stat().st_size),f"{{{ns}}}edSignature":archive_sig})
    feed = assets/"appcast.xml"
    ET.ElementTree(rss).write(feed,encoding="utf-8",xml_declaration=True)
    sign(feed)
    sign(feed, "")
    manifest = (thin/"Contents/Resources/YujiModels.json").read_bytes()
    # Older installed clients still consume the signed inventory and tokenizer sidecar.
    subprocess.run([sys.executable, str(Path(__file__).with_name("fetch_models.py")),
                    "--legacy-tokenizer", str(assets/"Yuji-speech-tokenizer.json")], check=True)
    payload = temp/"catalog.payload"
    payload.write_bytes(json.dumps(dict(schema=1,version=version,minimumSystemVersion=info["LSMinimumSystemVersion"],
                            models=base64.b64encode(manifest).decode(),downloadBytes=package.stat().st_size),
                            sort_keys=True,separators=(',',':')).encode())
    signature=sign(payload)
    sign(payload,signature)
    (assets/"Yuji-update.json").write_text(json.dumps({"payload":base64.b64encode(payload.read_bytes()).decode(),"signature":signature}))
    # Verify the publishing key against the key actually pinned in the application.
    subprocess.run(["swift",str(Path(__file__).with_name("verify_update_key.swift")),info["SUPublicEDKey"],str(payload),signature],check=True)
    files = sorted(f for f in assets.iterdir() if f.is_file() and f.name != "SHA256SUMS.txt")
    (assets/"SHA256SUMS.txt").write_text("".join(f"{checksum(f)}  {f.name}\n" for f in files))
    print("Verified signed in-app update:",package.stat().st_size,"bytes")

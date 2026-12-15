#!/usr/bin/env python3
"""Build the private arm64 interpreter from hash-checked upstream distributions."""
import hashlib
import json
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

SUPPORT = Path(__file__).resolve().parents[1] / "Support"
PYTHON = (
    "https://releases.astral.sh/github/python-build-standalone/releases/download/20261021/"
    "cpython-3.13.17%2B20261021-aarch64-apple-darwin-pgo%2Blto-full.tar.zst",
    "3ccb423f96990a6ac6a10e23052ba6c70144117559af097cd0c0305939dc015b",
)
PILLOW = (
    "https://files.pythonhosted.org/packages/98/c8/ccede3dcc4f274b80fb49199eed1ef34ba05566c8b71976b9d1f111da2e3/"
    "pillow-13.0.0-cp313-cp313-macosx_11_0_arm64.whl",
    "f11a3c1358bb3c68012a7b1f41b223c3db9f7bfde90b481df028cfe1c3363313",
)


def download(cache, url, sha):
    dest = cache / url.rsplit("/", 1)[1]
    if dest.is_file() and hashlib.sha256(dest.read_bytes()).hexdigest() == sha:
        return dest
    with tempfile.TemporaryDirectory(dir=cache) as scratch:
        tmp = Path(scratch) / "download"
        subprocess.run(["curl", "-fLsS", "--proto", "=https", "--connect-timeout", "30",
                        "--retry", "3", "--retry-all-errors", "--retry-delay", "2",
                        "--max-time", "300", "-o", str(tmp), url], check=True)
        if hashlib.sha256(tmp.read_bytes()).hexdigest() != sha:
            raise SystemExit(f"Incorrect SHA-256: {dest.name}")
        tmp.replace(dest)
    return dest


def office_source(path, data):
    # Office templates need real resource paths. Native lxml modules live alongside
    # Pillow in the signed Frameworks directory, never beside writable user data.
    if path in ("lxml/__init__.py", "lxml/html/__init__.py"):
        data += (b"\nimport os as _os, sys as _sys\n"
                 b"__path__.append(_os.path.dirname(_os.path.dirname(_sys.executable)) + '/Frameworks')\n")
    # Openpyxl normally spills worksheet XML to disk even when saving to BytesIO.
    # Use its memory-backed worksheet writer instead. Fail closed if upstream changes.
    substitutions = {
        "openpyxl/worksheet/_writer.py": [
            (b"out = create_temporary_file()", b"out = BytesIO()"),
            (b"os.remove(self.out)", b"if isinstance(self.out, BytesIO):\n            self.out.close()\n            return\n        os.remove(self.out)"),
        ],
        "openpyxl/writer/excel.py": [
            (b"self._archive.write(writer.out, ws.path[1:])",
             b"self._archive.writestr(ws.path[1:], writer.read())"),
        ],
        "xlsxwriter/workbook.py": [
            (b'self.in_memory = options.get("in_memory", False)', b"self.in_memory = True"),
        ],
    }
    for old, new in substitutions.get(path, ()):
        if data.count(old) != 1:
            raise SystemExit(f"Review in-memory writer support in {path}")
        data = data.replace(old, new)
    return data


def bundle_office(cache, resources, frameworks):
    catalog = SUPPORT / "OfficePackages.json"
    office = resources / "lib/office"
    shutil.copy(catalog, resources)
    for package in json.loads(catalog.read_text()):
        url = package["url"]
        if not url.startswith("https://files.pythonhosted.org/packages/") or not url.endswith(".whl"):
            raise SystemExit(f"Unsupported office package source: {url}")
        wheel = download(cache, url, package["sha256"])
        root = package["module"]
        notices = False
        with zipfile.ZipFile(wheel) as bundle:
            for name in sorted(bundle.namelist()):
                rel = Path(name)
                if name.endswith("/") or rel.is_absolute() or ".." in rel.parts:
                    continue
                # Skip Windows timezone shims: they probe ctypes before importing winreg.
                if name in ("dateutil/tzwin.py", "dateutil/tz/win.py"):
                    continue
                if rel.parts[0].endswith(".dist-info"):
                    if rel.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "NOTICE")):
                        notices = True
                    elif rel.name not in ("METADATA", "entry_points.txt", "AUTHORS", "AUTHORS.txt", "AUTHORS.md"):
                        continue
                elif rel.parts[0] not in (root, root + ".py") or set(rel.parts) & {"tests", "__pycache__", "includes"}:
                    continue
                elif rel.suffix == ".so":
                    if root != "lxml" or not name.endswith(".cpython-313-darwin.so"):
                        raise SystemExit(f"Unexpected native extension: {name}")
                    dest = frameworks / rel.name
                    if dest.exists():
                        raise SystemExit(f"Duplicate native module: {name}")
                    with tempfile.NamedTemporaryFile(dir=cache) as universal:
                        universal.write(bundle.read(name))
                        universal.flush()
                        subprocess.run(["/usr/bin/lipo", universal.name, "-thin", "arm64",
                                        "-output", str(dest)], check=True)
                    dest.chmod(0o755)
                    continue
                elif rel.suffix in (".pyx", ".pxi", ".pxd", ".h", ".typed"):
                    continue
                elif rel.suffix in (".pth", ".pyc", ".dylib", ".pyd"):
                    raise SystemExit(f"Unexpected office package member: {name}")
                dest = office / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                with dest.open("xb") as out:
                    out.write(office_source(name, bundle.read(name)))
        if not notices:
            raise SystemExit(f"Missing wheel license for {package['name']}")


def build(app, cache):
    cache.mkdir(exist_ok=True, parents=True)
    archive = download(cache, *PYTHON)
    wheel = download(cache, *PILLOW)
    helper = app / "Contents/Helpers/YujiPython.app"
    helper.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as scratch:
        temp = Path(scratch)
        subprocess.run(["/usr/bin/tar", "-xf", str(archive), "-C", scratch,
                        "python/install/bin/python3.13", "python/install/lib/python3.13",
                        "python/licenses"], check=True)
        install = temp / "python/install"
        stdlib = install / "lib/python3.13"
        contents = temp / "YujiPython.app/Contents"
        frameworks = contents / "Frameworks"
        resources = contents / "Resources"
        for folder in (frameworks, resources / "lib", contents / "MacOS"):
            folder.mkdir(exist_ok=True, parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "local.yuji.voice.python",
            "CFBundleName": "YujiPython", "CFBundleExecutable": "YujiPython",
            "CFBundlePackageType": "APPL", "CFBundleVersion": "3.13.17",
            "CFBundleShortVersionString": "3.13.17", "LSMinimumSystemVersion": "15.0",
            "LSBackgroundOnly": True,
        }))
        exe = contents / "MacOS/YujiPython"
        shutil.copy(install / "bin/python3.13", exe)
        subprocess.run(["/usr/bin/strip", "-S", str(exe)], check=True)
        # This build links the interpreter and most extensions statically, including zlib.
        # Keep pure Python in a read-only ZIP and native modules in a signed code directory.
        skip = {"site-packages", "test", "tests", "idlelib", "tkinter", "turtledemo",
                "ensurepip", "venv", "__pycache__", "lib-dynload"}
        for module in (stdlib / "lib-dynload").glob("_dbm.*.so"):
            shutil.copy(module, frameworks)
        with zipfile.ZipFile(wheel) as pil, zipfile.ZipFile(
            resources / "lib/python313.zip", "w", zipfile.ZIP_DEFLATED, compresslevel=9
        ) as library:
            for name in ("yuji_progress.py", "yuji_packages.py", "yuji_repair.py", "yuji_ops.py"):
                library.write(SUPPORT / name, name)
            for src in sorted(stdlib.rglob("*.py")):
                rel = src.relative_to(stdlib)
                if not skip.intersection(rel.parts) and rel.name != "turtle.py":
                    library.write(src, rel.as_posix())
            for name in sorted(pil.namelist()):
                if name.startswith("PIL/") and name.endswith(".py"):
                    library.writestr(zipfile.ZipInfo(name), pil.read(name), zipfile.ZIP_DEFLATED)
                if name.startswith("PIL/") and name.endswith((".so", ".dylib")) and "_imagingtk." not in name:
                    dest = frameworks / Path(name).name
                    dest.write_bytes(pil.read(name))
                    dest.chmod(0o755)
            (resources / "Pillow-LICENSE.txt").write_bytes(pil.read("pillow-13.0.0.dist-info/licenses/LICENSE"))
        shutil.copytree(temp / "python/licenses", resources / "Python-Licenses")
        bundle_office(cache, resources, frameworks)
        # Pillow wheels nest libs in .dylibs. Flatten them before signing, preserve relative loads.
        for binary in [exe, *sorted(frameworks.iterdir())]:
            # Xcode 26 treats every argument after -verify_arch as an architecture.
            subprocess.run(["/usr/bin/lipo", str(binary), "-verify_arch", "arm64"], check=True)
            loads = subprocess.check_output(["otool", "-L", str(binary)], text=True).splitlines()[1:]
            edits = []
            if binary.suffix == ".dylib":
                # The first entry is the library's own install ID, not a dependency.
                loads = loads[1:]
                edits = ["-id", "@loader_path/" + binary.name]
            for line in loads:
                dep = line.strip().split(" (compatibility", 1)[0]
                if dep.startswith(("/usr/lib/", "/System/Library/")):
                    continue
                if not dep.startswith("@loader_path/") or not (frameworks / Path(dep).name).is_file():
                    raise SystemExit(f"External dependency in {binary.name}: {dep}")
                new = "@loader_path/" + Path(dep).name
                if dep != new:
                    edits.extend(["-change", dep, new])
            if edits:
                subprocess.run(["install_name_tool", *edits, str(binary)], check=True)
        if helper.exists():
            shutil.rmtree(helper)
        shutil.move(str(contents.parent), helper)


if __name__ == "__main__":
    build(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve())

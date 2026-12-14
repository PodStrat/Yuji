#!/usr/bin/env python3
"""Prepare pinned development fixtures or the tokenizer sidecar for legacy update clients."""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from urllib.parse import quote

ROOT = Path(__file__).resolve().parents[1]
LOCK = json.loads((ROOT / "Support" / "models.lock.json").read_text())


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def fetch(model, folder, name, expected, verify):
    target = folder / name
    if target.is_file() and sha256(target) == expected:
        return
    if verify:
        raise RuntimeError(f"Missing or incorrect model file: {target}")
    url = f"https://huggingface.co/{model['repository']}/resolve/{model['revision']}/{quote(name)}"
    with tempfile.NamedTemporaryFile(dir=folder, delete=False) as file:
        partial = Path(file.name)
    try:
        subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                        "--connect-timeout", "30", "--retry", "3", "--retry-all-errors",
                        "--retry-delay", "2", "--max-time", "300",
                        "--output", str(partial), url], check=True)
        if sha256(partial) != expected:
            raise RuntimeError(f"SHA-256 mismatch for {name} at {model['revision']}")
        partial.chmod(0o644)
        os.replace(partial, target)
    finally:
        partial.unlink(missing_ok=True)


def speech_tokenizer(folder):
    config = json.loads((folder / "tokenizer_config.json").read_text())
    vocab = json.loads((folder / "vocab.json").read_text())
    merges = [s for s in (folder / "merges.txt").read_text().splitlines() if s and not s.startswith("#version: ")]
    added = [dict(id=int(index), **token) for index, token in
             sorted(config["added_tokens_decoder"].items(), key=lambda item: int(item[0]))]
    template = json.loads((ROOT / "Support/SpeechBPETemplate.json").read_text())
    template["added_tokens"] = added
    template["model"].update(vocab=vocab, merges=merges)
    return template


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, default=ROOT / "Models")
    parser.add_argument("--verify-only", action="store_true")
    parser.add_argument("--legacy-tokenizer", type=Path,
                        help="Generate only the small sidecar required by older updaters")
    args = parser.parse_args()
    if args.legacy_tokenizer:
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            spec = LOCK["Speech"]
            for name in ("vocab.json", "merges.txt", "tokenizer_config.json"):
                fetch(spec, folder, name, spec["files"][name], False)
            data = json.dumps(speech_tokenizer(folder), ensure_ascii=False, sort_keys=True,
                              separators=(",", ":")).encode()
            if hashlib.sha256(data).hexdigest() != spec["tokenizer_semantic_sha256"]:
                raise RuntimeError("Unexpected legacy tokenizer")
            args.legacy_tokenizer.write_bytes(data)
        return
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        tasks = []
        for kind, model in LOCK.items():
            folder = args.directory / kind
            if not args.verify_only:
                folder.mkdir(parents=True, exist_ok=True)
            for name, checksum in model["files"].items():
                tasks.append(pool.submit(fetch, model, folder, name, checksum, args.verify_only))
        for task in tasks:
            task.result()
    folder = args.directory / "Speech"
    expected = speech_tokenizer(folder)
    canonical = json.dumps(expected, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    if hashlib.sha256(canonical.encode()).hexdigest() != LOCK["Speech"]["tokenizer_semantic_sha256"]:
        raise RuntimeError("Speech tokenizer differs from the tested reference")
    tokenizer = folder / "tokenizer.json"
    if args.verify_only:
        if json.loads(tokenizer.read_text()) != expected:
            raise RuntimeError("Packaged speech tokenizer differs from the model configuration")
    else:
        temporary = tokenizer.with_suffix(".json.tmp")
        temporary.write_text(canonical)
        os.replace(temporary, tokenizer)
    print("Both offline models and the speech tokenizer verified.")


if __name__ == "__main__":
    main()

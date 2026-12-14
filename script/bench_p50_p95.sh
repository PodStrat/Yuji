#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CMD="${1:-all}"
shift || true

APP_BIN="${YUJI_APP_BIN:-$ROOT/.build-local/dist/语记.app/Contents/MacOS/Yuji}"
if [[ ! -x "$APP_BIN" && -x "$ROOT/.build-local/build/Build/Products/Release/Yuji.app/Contents/MacOS/Yuji" ]]; then
  APP_BIN="$ROOT/.build-local/build/Build/Products/Release/Yuji.app/Contents/MacOS/Yuji"
fi

run_clipboard() {
  local out="$1"
  local work
  work=$(mktemp -d "${TMPDIR:-/tmp}/yuji-perf-cb.XXXXXX")
  trap 'rm -rf "$work"' RETURN
  swiftc -O Sources/{Shortcut,ClipboardStore,ClipboardPlatform,ClipboardManager}.swift \
    Verification/PerfBenchmarks.swift -o "$work/perf-clipboard"
  "$work/perf-clipboard" "$out"
}

prepare_stop_to_draft_manifest() {
  local dir="$1"
  local manifest="$dir/stop_to_draft_manifest.json"
  python3 - "$ROOT" "$dir" "$manifest" <<'PY'
import json, sys, zipfile
from pathlib import Path

root = Path(sys.argv[1])
out_dir = Path(sys.argv[2])
manifest_path = Path(sys.argv[3])
audio_dir = out_dir / "asr_clips"
audio_dir.mkdir(parents=True, exist_ok=True)

zip_path = root / "benchmark/ASR100/audio.zip"
if not zip_path.exists():
    zip_path = root / "benchmark/ASR100/human-audio.zip"

cases = {c["id"]: c for c in (json.loads(l) for l in (root / "benchmark/ASR100/cases.jsonl").read_text().splitlines())}
selected = [
    ("B001", "dictate", None),
    ("B004", "dictate", None),
    ("B010", "dictate", None),
    ("B025", "dictate", None),
    ("B036", "dictate", None),
    ("B051", "dictate", None),
    ("B061", "dictate", None),
    ("B065", "dictate", None),
    ("B070", "dictate", None),
    ("B074", "dictate", None),
    ("B077", "dictate", None),
    ("B080", "dictate", None),
    ("B084", "dictate", None),
    ("B088", "dictate", None),
    ("B089", "dictate", None),
    ("B092", "dictate", None),
    ("B095", "dictate", None),
    ("B098", "dictate", None),
    ("B100", "dictate", None),
    ("B074", "translate", None),
    ("B084", "translate", None),
    ("B089", "translate", None),
]

rows = []
with zipfile.ZipFile(zip_path) as z:
    names = set(z.namelist())
    for cid, mode, source in selected:
        member = f"{cid}.wav"
        if member not in names:
            continue
        wav_path = audio_dir / member
        if not wav_path.exists():
            wav_path.write_bytes(z.read(member))
        c = cases[cid]
        rows.append({
            "tag": f"{cid}_{mode}",
            "mode": mode,
            "file": str(wav_path),
            "terms": c.get("terms", []),
            **({"source": source} if source else {}),
        })

manifest_path.write_text(json.dumps(rows, ensure_ascii=False, indent=2))
print(f"Prepared {len(rows)} stop-to-draft cases at {manifest_path}")
PY
}

diff_reports() {
  local before_dir="$1"
  local after_dir="$2"
  python3 - "$before_dir" "$after_dir" <<'PY'
import json, sys
from pathlib import Path

b_dir, a_dir = Path(sys.argv[1]), Path(sys.argv[2])

def load(p):
    return json.loads(p.read_text()) if p.exists() else None

def fmt(v):
    return "-" if v is None else f"{v:.2f}"

def delta(b, a):
    if b is None or a is None or b == 0:
        return "-"
    pct = (a - b) / b * 100.0
    sign = "+" if pct > 0 else ""
    return f"{sign}{pct:.1f}%"

rows = []
def add_stat(name, b_stat, a_stat, unit="ms"):
    for pct_key, label in [("p50", "P50"), ("p95", "P95"), ("max", "Max")]:
        bv = b_stat.get(pct_key) if b_stat else None
        av = a_stat.get(pct_key) if a_stat else None
        rows.append((f"{name} ({label})", unit, fmt(bv), fmt(av), delta(bv, av)))

cb_b, cb_a = load(b_dir / "clipboard.json"), load(a_dir / "clipboard.json")
if cb_b or cb_a:
    for k, title in [
        ("plain_text", "剪贴板 · 普通文本 (主线程)"),
        ("image_12_6mb_first", "剪贴板 · 12.6MB 首次 (主线程)"),
        ("image_12_6mb_duplicate", "剪贴板 · 12.6MB 重复 (主线程)"),
    ]:
        add_stat(title, (cb_b or {}).get(k, {}).get("main_thread_ms"), (cb_a or {}).get(k, {}).get("main_thread_ms"))
    for k, title in [
        ("image_12_6mb_first", "剪贴板 · 12.6MB 首次 (端到端总耗时)"),
        ("image_12_6mb_duplicate", "剪贴板 · 12.6MB 重复 (端到端总耗时)"),
    ]:
        add_stat(title, (cb_b or {}).get(k, {}).get("total_ms"), (cb_a or {}).get(k, {}).get("total_ms"))
    rows.append((
        "剪贴板 · 重复图缩略图生成次数", "count",
        str((cb_b or {}).get("image_12_6mb_duplicate", {}).get("thumbnail_builds", "-")),
        str((cb_a or {}).get("image_12_6mb_duplicate", {}).get("thumbnail_builds", "-")),
        "-"
    ))

mb_b, mb_a = load(b_dir / "models_ui.json"), load(a_dir / "models_ui.json")
if mb_b or mb_a:
    rows.append(("打开模型页 · 首次打开", "ms", fmt((mb_b or {}).get("first_open_ms")), fmt((mb_a or {}).get("first_open_ms")), delta((mb_b or {}).get("first_open_ms"), (mb_a or {}).get("first_open_ms"))))
    add_stat("打开模型页 · 切回打开", (mb_b or {}).get("reopen_ms"), (mb_a or {}).get("reopen_ms"))
    rows.append((
        "打开模型页 · 每次切入遍历目录数", "scans",
        fmt((mb_b or {}).get("reopen_folder_scans_per_open")),
        fmt((mb_a or {}).get("reopen_folder_scans_per_open")),
        "-"
    ))

hk_b, hk_a = load(b_dir / "hotkey_ui.json"), load(a_dir / "hotkey_ui.json")
if hk_b or hk_a:
    add_stat("按键到界面出现 (to flush)", (hk_b or {}).get("key_to_flush_ms"), (hk_a or {}).get("key_to_flush_ms"))
    add_stat("按键到界面出现 (完整 MainActor Turn)", (hk_b or {}).get("key_turn_total_ms"), (hk_a or {}).get("key_turn_total_ms"))
    rows.append((
        "按听写键 · 每次按键遍历目录数", "scans",
        fmt((hk_b or {}).get("folder_scans_per_press")),
        fmt((hk_a or {}).get("folder_scans_per_press")),
        "-"
    ))

sd_b, sd_a = load(b_dir / "stop_to_draft.json"), load(a_dir / "stop_to_draft.json")
if sd_b or sd_a:
    bw, aw = (sd_b or {}).get("warm_summary", {}), (sd_a or {}).get("warm_summary", {})
    add_stat("停录到成稿 · 全部热态总耗时", bw.get("all_total_ms"), aw.get("all_total_ms"))
    add_stat("停录到成稿 · 听写热态", bw.get("dictate_total_ms"), aw.get("dictate_total_ms"))
    add_stat("停录到成稿 · 翻译热态", bw.get("translate_total_ms"), aw.get("translate_total_ms"))
    add_stat("停录到成稿 · ASR 阶段", bw.get("asr_ms"), aw.get("asr_ms"))
    add_stat("停录到成稿 · Writer 阶段", bw.get("writer_ms"), aw.get("writer_ms"))

print(f"| {'指标':<36} | {'单位':<5} | {'优化前':>10} | {'优化后':>10} | {'变化':>9} |")
print("|" + "-"*38 + "|" + "-"*7 + "|" + "-"*12 + "|" + "-"*12 + "|" + "-"*11 + "|")
for name, unit, bv, av, dv in rows:
    print(f"| {name:<36} | {unit:<5} | {bv:>10} | {av:>10} | {dv:>9} |")
PY
}

case "$CMD" in
  clipboard)
    run_clipboard "${1:?Usage: $0 clipboard <out.json>}"
    ;;
  models-ui)
    "$APP_BIN" --bench-models-ui "${1:?Usage: $0 models-ui <out.json> [rounds]}" "${2:-30}"
    ;;
  hotkey-ui)
    "$APP_BIN" --bench-hotkey-ui "${1:?Usage: $0 hotkey-ui <out.json> [rounds]}" "${2:-50}"
    ;;
  stop-to-draft)
    out="${1:?Usage: $0 stop-to-draft <out.json>}"
    dir="$(dirname "$out")"
    prepare_stop_to_draft_manifest "$dir"
    "$APP_BIN" --bench-stop-to-draft "$dir/stop_to_draft_manifest.json" "$out"
    ;;
  long-capacity)
    "$APP_BIN" --bench-long-capacity "${1:?Usage: $0 long-capacity <out.json>}"
    ;;
  all)
    dir="${1:?Usage: $0 all <out_dir>}"
    mkdir -p "$dir"
    run_clipboard "$dir/clipboard.json"
    "$APP_BIN" --bench-models-ui "$dir/models_ui.json" 30
    "$APP_BIN" --bench-hotkey-ui "$dir/hotkey_ui.json" 50
    prepare_stop_to_draft_manifest "$dir"
    "$APP_BIN" --bench-stop-to-draft "$dir/stop_to_draft_manifest.json" "$dir/stop_to_draft.json"
    "$APP_BIN" --bench-long-capacity "$dir/long_capacity.json"
    ;;
  diff)
    diff_reports "${1:?Usage: $0 diff <before_dir> <after_dir>}" "${2:?Usage: $0 diff <before_dir> <after_dir>}"
    ;;
  *)
    echo "Unknown command: $CMD" >&2
    exit 2
    ;;
esac

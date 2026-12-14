#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

MODE="${1:-}"
shift || true

usage() {
  echo "Usage:" >&2
  echo "  $0 --baseline <out_dir> [--full]" >&2
  echo "  $0 --verify <baseline_dir> <current_dir> [--full]" >&2
  exit 2
}

FULL=0
OUT_DIR=""
BASE_DIR=""

case "$MODE" in
  --baseline)
    OUT_DIR="${1:-}"
    shift || true
    ;;
  --verify)
    BASE_DIR="${1:-}"
    OUT_DIR="${2:-}"
    shift 2 || true
    ;;
  *)
    usage
    ;;
esac

if [[ -z "$OUT_DIR" ]]; then usage; fi
if [[ "${1:-}" == "--full" ]]; then FULL=1; fi

mkdir -p "$OUT_DIR"

APP_DIR="${YUJI_APP_BUNDLE:-$ROOT/.build-local/dist/语记.app}"
APP_BIN="$APP_DIR/Contents/MacOS/Yuji"
if [[ ! -x "$APP_BIN" ]]; then
  echo "Missing packaged app at $APP_DIR (run build step first)." >&2
  exit 1
fi

export YUJI_APP_BIN="$APP_BIN"
STATUS_JSON="$OUT_DIR/acceptance_status.json"

run_group() {
  local name="$1"
  shift
  echo "" >&2
  echo "==================== [$name] ====================" >&2
  "$@"
}

run_nonfatal_record() {
  local name="$1"
  local logfile="$2"
  shift 2
  echo "" >&2
  echo "==================== [$name] ====================" >&2
  if "$@" > "$logfile" 2>&1; then
    return 0
  else
    return $?
  fi
}

# Group A: Core regressions, dictation fidelity, router, Arabic numerals, clipboard
run_group "Group A: Core Regressions & Clipboard" ./script/check_regressions.sh

# Group B: File automation & Python tasks (offline + live model)
run_group "Group B1: Offline Python & File Task Suites (8 suites)" ./script/check_python_tasks.sh "$APP_DIR"
run_group "Group B2: Python Sandbox Runtime Check" "$APP_BIN" --check-python-runtime
run_group "Group B3: Live File Task Routing" "$APP_BIN" --check-voice-tasks Verification/FileTaskRouting.json > "$OUT_DIR/voice_tasks_routing.jsonl"
run_group "Group B4: Live File Task Outputs" "$APP_BIN" --check-voice-tasks Verification/FileTaskOutputs.json > "$OUT_DIR/voice_tasks_outputs.jsonl"
run_group "Group B5: Live Image & Text Tasks" "$APP_BIN" --check-voice-tasks Verification/ImageTask.json > "$OUT_DIR/voice_tasks_image.jsonl"
run_group "Group B6: Live Spoken File Tasks (Long Image / Multi-File)" "$APP_BIN" --check-voice-tasks Verification/SpokenFileTasks.json > "$OUT_DIR/voice_tasks_spoken.jsonl"
run_group "Group B7: Live Rewrite Model Cases (20 cases)" bash -c '"$1" --check-voice-tasks Verification/RewriteModelCases.json > "$2" || true' _ "$APP_BIN" "$OUT_DIR/voice_tasks_rewrite.jsonl"

# Group C: Dynamic Effects & UI Animations
run_group "Group C1: VoiceFileHandoff & FileTaskPanel Live UI Checks" bash -c '
  work=$(mktemp -d "${TMPDIR:-/tmp}/yuji-ui-anim.XXXXXX")
  trap "rm -rf \"$work\"" EXIT
  swiftc -parse-as-library Sources/{BottomPanel,Shortcut,TaskFile,Overlay,FileTaskPanel}.swift Verification/VoiceFileHandoffChecks.swift -o "$work/handoff"
  "$work/handoff"
  swiftc -parse-as-library Sources/{TaskFile,BottomPanel,FileTaskPanel}.swift Verification/FileTaskPanelChecks.swift -o "$work/panel"
  "$work/panel"
'

run_group "Group C2: Overlay Replay Dynamic Frame & Snapshot Check" bash -c '
  mkdir -p "'"$OUT_DIR"'/overlay_replay"
  clip="'"$OUT_DIR"'/overlay_sample.wav"
  python3 -c "
import zipfile
from pathlib import Path
z = zipfile.ZipFile(\"benchmark/ASR100/audio.zip\" if Path(\"benchmark/ASR100/audio.zip\").exists() else \"benchmark/ASR100/human-audio.zip\")
Path(\"$clip\").write_bytes(z.read(\"B001.wav\"))
"
  "'"$APP_BIN"'" --overlay-replay "$clip" "'"$OUT_DIR"'/overlay_replay"
  python3 - "'"$OUT_DIR"'/overlay_replay" <<PY
import json, math, sys
from pathlib import Path

d = Path(sys.argv[1])
expected = ["idle","speaking","processing","translate","translating","rewrite","rewriting","compose","composing","notice","file-listening","file-recognizing"]
missing = [name for name in expected if not (d / f"{name}.png").exists() or (d / f"{name}.png").stat().st_size == 0]
if missing:
    raise SystemExit(f"Missing or empty overlay snapshots: {missing}")

ts = json.loads((d / "callbacks.json").read_text())
if len(ts) < 60:
    raise SystemExit(f"Too few overlay animation frames: {len(ts)}")
dts = sorted((ts[i+1] - ts[i]) * 1000.0 for i in range(len(ts) - 1))
def pct(p):
    idx = min(len(dts)-1, max(0, math.ceil(p * len(dts)) - 1))
    return round(dts[idx], 3)
stats = {"frames": len(ts), "dt_p50_ms": pct(0.50), "dt_p95_ms": pct(0.95), "dt_max_ms": round(dts[-1], 3), "snapshots": len(expected)}
(d / "frame_stats.json").write_text(json.dumps(stats, indent=2))
print("Overlay replay stats:", json.dumps(stats))
PY
'

# Group D: Pipeline, Learning, Dictation Flow & Literal Fidelity
run_group "Group D1: Pipeline & MemoryProfile Self-Check" "$APP_BIN" --check-pipeline > "$OUT_DIR/pipeline_check.json"
run_group "Group D2: Personalization & Lexicon Check" bash -c '
  work=$(mktemp -d "${TMPDIR:-/tmp}/yuji-learn.XXXXXX")
  trap "rm -rf \"$work\"" EXIT
  "'"$APP_BIN"'" --check-learning "$work" > "'"$OUT_DIR"'/learning_check.json"
'
run_group "Group D3: DictationFlowChecks (43 end-to-end draft/rewrite/compose cases)" bash -c 'python3 -B Verification/DictationFlowChecks.py "$1" | tee "$2" || true' _ "$APP_BIN" "$OUT_DIR/dictation_flow.txt"
run_group "Group D4: DictationLiteralChecks (24 verbatim command/question cases)" bash -c 'python3 -B Verification/DictationLiteralChecks.py "$1" | tee "$2"' _ "$APP_BIN" "$OUT_DIR/dictation_literal.txt"

if swift -e 'import ApplicationServices; exit(AXIsProcessTrusted() ? 0 : 1)' 2>/dev/null; then
  run_group "Group D5: Input Fields & Finder Selection (AX Trusted)" bash -c '
    set +e
    ./script/check_input_fields.sh > "$1/input_fields.log" 2>&1
    input_rc=$?
    cat "$1/input_fields.log"
    work=$(mktemp -d "${TMPDIR:-/tmp}/yuji-finder.XXXXXX")
    trap "rm -rf \"$work\"" EXIT
    swiftc -parse-as-library Sources/{Target,Shortcut,Personalization,Language}.swift Verification/FinderSelectionChecks.swift -o "$work/finder"
    "$work/finder" > "$1/finder_selection.log" 2>&1
    finder_rc=$?
    cat "$1/finder_selection.log"
    echo "{\"input_fields_ok\":$([[ $input_rc -eq 0 ]] && echo true || echo false),\"finder_selection_ok\":$([[ $finder_rc -eq 0 ]] && echo true || echo false)}" > "$1/ax_checks.json"
    exit 0
  ' _ "$OUT_DIR"
  AX_RAN="true"
else
  echo ""
  echo "==================== [Group D5: Skipped (No AX permission in current session)] ===================="
  AX_RAN="false"
fi

# Group E: P50 / P95 / P99 / Max Performance & Long Capacity
run_group "Group E1: P50/P95 Clipboard, Models UI, Hotkey UI, Stop-to-Draft & Capacity" ./script/bench_p50_p95.sh all "$OUT_DIR"

if [[ "$FULL" == "1" ]]; then
  run_group "Group E2: Full 100-case ASR100 Benchmark" bash -c '
    runner=(python3 -B)
    if ! python3 -c "import opencc" 2>/dev/null && command -v uv >/dev/null 2>&1; then
      runner=(uv run --no-project --with opencc-python-reimplemented python3 -B)
    fi
    "${runner[@]}" - "'"$ROOT"'" "'"$APP_BIN"'" "'"$OUT_DIR"'" <<PY
import json, subprocess, sys, tempfile, zipfile
from pathlib import Path
root = Path(sys.argv[1])
app_bin = sys.argv[2]
out_dir = Path(sys.argv[3])
asr_dir = out_dir / "asr100"
asr_dir.mkdir(parents=True, exist_ok=True)
sys.path.insert(0, str(root / "benchmark/ASR100"))
from score import load_cases, score_run

cases = load_cases()
with tempfile.TemporaryDirectory() as td:
    td_path = Path(td)
    entries = []
    with zipfile.ZipFile(root / "benchmark/ASR100/audio.zip") as z:
        for c in cases:
            wav = td_path / (c["id"] + ".wav")
            wav.write_bytes(z.read(c["id"] + ".wav"))
            entries.append({"tag": c["id"], "file": str(wav), "mode": "dictate", "terms": [], "rawOnly": False})
    manifest = td_path / "manifest.json"
    manifest.write_text(json.dumps(entries))
    raw_out = subprocess.check_output([app_bin, "--evaluate", str(manifest)], text=True)
(asr_dir / "predictions.jsonl").write_text(raw_out)
summary = score_run(asr_dir)
overall = summary["overall"]
(out_dir / "asr100_summary.json").write_text(json.dumps(overall, ensure_ascii=False, indent=2))
print("ASR100 full summary:", json.dumps(overall, ensure_ascii=False))
PY
  '
fi

python3 - "$OUT_DIR" "$AX_RAN" "$FULL" <<'PY'
import json, re, sys
from pathlib import Path

d = Path(sys.argv[1])
ax_ran = sys.argv[2] == "true"
full = sys.argv[3] == "1"

def check_jsonl_passes(path):
    rows = [json.loads(l) for l in path.read_text().splitlines() if l.strip()]
    passed = sum(1 for r in rows if r.get("passed") is True)
    return {"passed": passed, "total": len(rows)}

def parse_ratio(path):
    if not path.exists():
        return None
    text = path.read_text()
    m = re.findall(r"(\d+)/(\d+)\s+.*passed", text)
    if not m:
        return None
    p, t = m[-1]
    return {"passed": int(p), "total": int(t)}

summary = {
    "ax_checks_ran": ax_ran,
    "full_asr100": full,
    "voice_tasks_routing": check_jsonl_passes(d / "voice_tasks_routing.jsonl"),
    "voice_tasks_outputs": check_jsonl_passes(d / "voice_tasks_outputs.jsonl"),
    "voice_tasks_image": check_jsonl_passes(d / "voice_tasks_image.jsonl"),
    "voice_tasks_spoken": check_jsonl_passes(d / "voice_tasks_spoken.jsonl"),
    "voice_tasks_rewrite": check_jsonl_passes(d / "voice_tasks_rewrite.jsonl"),
    "dictation_flow": parse_ratio(d / "dictation_flow.txt"),
    "dictation_literal": parse_ratio(d / "dictation_literal.txt"),
    "overlay_replay": json.loads((d / "overlay_replay/frame_stats.json").read_text()),
    "long_capacity": json.loads((d / "long_capacity.json").read_text()),
}
if (d / "ax_checks.json").exists():
    summary["ax_checks"] = json.loads((d / "ax_checks.json").read_text())
if (d / "asr100_summary.json").exists():
    summary["asr100_summary"] = json.loads((d / "asr100_summary.json").read_text())

(d / "acceptance_status.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2))
print("\nAcceptance Summary Saved:", d / "acceptance_status.json")
print(json.dumps(summary, ensure_ascii=False, indent=2))
PY

if [[ "$MODE" == "--verify" ]]; then
  echo ""
  echo "==================== [Verification Diff vs Baseline] ===================="
  ./script/bench_p50_p95.sh diff "$BASE_DIR" "$OUT_DIR"
  python3 - "$BASE_DIR" "$OUT_DIR" <<'PY'
import json, sys
from pathlib import Path

b_dir, c_dir = Path(sys.argv[1]), Path(sys.argv[2])
b_status = json.loads((b_dir / "acceptance_status.json").read_text())
c_status = json.loads((c_dir / "acceptance_status.json").read_text())

errors = []
for key in ["voice_tasks_routing", "voice_tasks_outputs", "voice_tasks_image", "voice_tasks_spoken", "voice_tasks_rewrite", "dictation_flow", "dictation_literal"]:
    if key not in b_status or b_status[key] is None or key not in c_status or c_status[key] is None:
        continue
    bp = b_status[key]["passed"]
    cp = c_status[key]["passed"]
    bt = b_status[key]["total"]
    if cp < bp:
        errors.append(f"{key} regressed: {cp}/{c_status[key]['total']} < baseline {bp}/{bt}")

if b_status.get("ax_checks") and c_status.get("ax_checks"):
    for k in ["input_fields_ok", "finder_selection_ok"]:
        if b_status["ax_checks"].get(k) and not c_status["ax_checks"].get(k):
            errors.append(f"ax_checks.{k} regressed from true to false")

b_cap = b_status["long_capacity"]
c_cap = c_status["long_capacity"]
if not c_cap["text_8000_chars"]["preserved_length"]:
    errors.append("8000-char text capacity regressed")
if c_cap["audio_32s"]["transcript_chars"] == 0:
    errors.append("32s audio capacity returned empty")

b_sd = json.loads((b_dir / "stop_to_draft.json").read_text())
c_sd = json.loads((c_dir / "stop_to_draft.json").read_text())
b_map = {item["tag"]: item for item in b_sd["items"]}
c_map = {item["tag"]: item for item in c_sd["items"]}
empty_regressions = [
    tag for tag, b_item in b_map.items()
    if b_item["raw"] and not c_map.get(tag, {}).get("raw")
]
if empty_regressions:
    errors.append(f"Empty transcript regressions on golden items: {empty_regressions}")

if "asr100_summary" in b_status and "asr100_summary" in c_status:
    b_acc = b_status["asr100_summary"].get("accuracy_pct", 0)
    c_acc = c_status["asr100_summary"].get("accuracy_pct", 0)
    if c_acc + 0.05 < b_acc:
        errors.append(f"ASR100 accuracy regressed: {c_acc} < baseline {b_acc}")

if errors:
    print("VERIFICATION FAILED:")
    for e in errors:
        print(" -", e)
    raise SystemExit(1)
print("ALL ACCEPTANCE GATES PASSED WITH ZERO REGRESSION.")
PY
fi

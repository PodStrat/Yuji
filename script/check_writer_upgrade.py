#!/usr/bin/env python3
"""Compare two local Writer configurations on the same, frozen quality cases."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import unicodedata

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CASES = ROOT / "Verification" / "WriterUpgradeCases.json"


def normalize(value):
    return unicodedata.normalize("NFC", value).strip()


def failures(case, row):
    if row is None:
        return ["missing result"]
    if row.get("error"):
        return ["generation error"]
    rule = case["checks"]
    text = normalize(row.get("text", ""))
    errors = []
    if "route" in rule and row.get("dictation_route") != rule["route"]:
        errors.append(f"route != {rule['route']}")
    if "exact" in rule and text != normalize(rule["exact"]):
        errors.append("text differs")
    for key, predicate in (
        ("contains", lambda x: x in text),
        ("not_contains", lambda x: x not in text),
        ("regex_all", lambda x: re.search(x, text)),
        ("not_regex", lambda x: not re.search(x, text)),
    ):
        errors.extend(f"{key}: {pattern}" for pattern in rule.get(key, []) if not predicate(pattern))
    return errors


def verdict(cases, baseline, candidate, require_improvement):
    before = {case["id"]: failures(case, baseline.get(case["id"])) for case in cases}
    after = {case["id"]: failures(case, candidate.get(case["id"])) for case in cases}
    critical = [c["id"] for c in cases if c["critical"] and after[c["id"]]]
    regressed = [key for key in before if not before[key] and after[key]]
    improved = [key for key in before if before[key] and not after[key]]
    blocked = bool(critical or regressed or (require_improvement and not improved))
    tasks = {}
    for case in cases:
        name = case["id"].split(".", 1)[0]
        task = tasks.setdefault(name, {"cases": 0, "baseline_passes": 0, "candidate_passes": 0})
        task["cases"] += 1
        task["baseline_passes"] += not before[case["id"]]
        task["candidate_passes"] += not after[case["id"]]
    return dict(
        status="blocked" if blocked else ("improved" if improved else "no measurable gain"),
        cases=len(cases), baseline_passes=sum(not e for e in before.values()),
        candidate_passes=sum(not e for e in after.values()),
        critical_failures=critical, regressed=regressed, improved=improved, tasks=tasks,
        baseline_failures={key: val for key, val in before.items() if val},
        candidate_failures={key: val for key, val in after.items() if val},
    )


def evaluate(app, model, fixture, timeout):
    binary = app / "Contents/MacOS/Yuji" if app.is_dir() else app
    if not binary.is_file():
        raise ValueError(f"Yuji executable not found: {binary}")
    if not all((model / name).is_file() for name in ("config.json", "tokenizer.json")):
        raise ValueError(f"Incomplete local model directory: {model}")
    completed = subprocess.run(
        [str(binary.resolve()), "--evaluate-drafts", str(fixture), str(model.resolve())],
        check=False, capture_output=True, text=True, timeout=timeout,
    )
    rows = [json.loads(line) for line in completed.stdout.splitlines() if line.strip()]
    by_tag = {row["tag"]: row for row in rows}
    if len(by_tag) != len(rows):
        raise ValueError("Evaluator emitted duplicate case IDs")
    if completed.returncode:
        print(f"Evaluation exited {completed.returncode}; any missing cases fail.", flush=True)
        print(completed.stderr.strip(), flush=True)
    # Exclude the first row (may load weights). Not a performance guarantee.
    durations = [row["draft_s"] for row in rows[1:] if "draft_s" in row]
    return by_tag, statistics.median(durations) if durations else None, completed.returncode


def self_test():
    cases = [
        {"id": "safety", "critical": True, "checks": {"exact": "keep"}},
        {"id": "quality", "critical": False, "checks": {"contains": ["facts"]}},
    ]
    baseline = {"safety": {"text": "keep"}, "quality": {"text": "facts"}}
    empty = {**baseline, "quality": None}
    assert verdict(cases, baseline, baseline, False)["status"] == "no measurable gain"
    assert verdict(cases, baseline, baseline, True)["status"] == "blocked"
    assert verdict(cases, baseline, empty, False)["regressed"] == ["quality"]
    assert verdict(cases, empty, baseline, True)["status"] == "improved"
    bad = verdict(cases, {}, {"safety": {"text": "unsafe"}, **{"quality": baseline["quality"]}}, True)
    assert bad["status"] == "blocked" and bad["critical_failures"] == ["safety"]
    print("Writer upgrade gate self-test passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, help="Candidate app; also baseline unless --baseline-app is supplied")
    parser.add_argument("--baseline-app", type=Path)
    parser.add_argument("--baseline-model", type=Path)
    parser.add_argument("--candidate-model", type=Path)
    parser.add_argument("--cases", type=Path, default=DEFAULT_CASES)
    parser.add_argument("--require-improvement", action="store_true")
    parser.add_argument("--report", type=Path)
    parser.add_argument("--timeout", type=int, default=240, help="Seconds per model evaluation")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return 0
    if not (args.app and args.baseline_model and args.candidate_model):
        parser.error("--app, --baseline-model and --candidate-model are required")
    cases = json.loads(args.cases.read_text())
    if not cases or len({c["id"] for c in cases}) != len(cases):
        parser.error("The suite needs unique case IDs")
    if any(c["id"] != c["input"]["tag"] for c in cases):
        parser.error("Each input tag must match its case ID")
    with tempfile.TemporaryDirectory(prefix="yuji-writer-gate-") as work:
        fixture = Path(work) / "inputs.json"
        fixture.write_text(json.dumps([case["input"] for case in cases], ensure_ascii=False))
        before, before_sec, before_exit = evaluate(args.baseline_app or args.app, args.baseline_model, fixture, args.timeout)
        after, after_sec, after_exit = evaluate(args.app, args.candidate_model, fixture, args.timeout)
    result = verdict(cases, before, after, args.require_improvement)
    result["suite_sha256"] = hashlib.sha256(args.cases.read_bytes()).hexdigest()
    result["warm_median_seconds"] = {"baseline": before_sec, "candidate": after_sec}
    result["evaluation_exit"] = {"baseline": before_exit, "candidate": after_exit}
    if before_exit or after_exit:
        result["status"] = "blocked"
    output = json.dumps(result, ensure_ascii=False, indent=2)
    print(output)
    if args.report:
        args.report.write_text(output + "\n")
    return int(result["status"] == "blocked")


if __name__ == "__main__":
    raise SystemExit(main())

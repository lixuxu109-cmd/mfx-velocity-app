#!/usr/bin/env python3
"""Validate an L1 behavior-acceptance record.

The checklist and evidence rules live in `docs/BEHAVIOR-ACCEPTANCE.md`.
This tool only enforces them mechanically:

* all eight blocking cases must be present and `pass`;
* `swiftTest`, `toolsTests`, `benchTests` must be present and `pass`;
* metadata (app version/build, commit, device, sensor, date) must be filled;
* non-blocking cases are reported as warnings when not `pass`.

Exit codes: 0 = pass, 1 = fail/invalid record, 2 = pending/incomplete.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any, Optional

BLOCKING = [
    ("B1-open-and-count", "开机即录、正常深蹲计数与自动开组"),
    ("B2-auto-close-archive", "20 s 自动关组、存档、收组语音"),
    ("B3-rerack-no-false-rep", "回杠/静置不产生假 rep"),
    ("B4-pause-10s", "组内停 10 s 不切组"),
    ("B5-warmup-small-moves", "4–6 cm 热身小动作不误报，随后正常动作计数"),
    ("B6-slow-squat", "慢速深蹲 3 次可计数"),
    ("B7-labeling-card", "待标注卡出现、标注保存、raw 重放重算成功"),
    ("B8-auto-finalize", "断开/后台自动收尾，下一动作新 workout"),
]

NON_BLOCKING = [
    ("N1-deadlift-continuous", "硬拉连续组"),
    ("N2-horizontal-sled-push", "水平雪橇推与两连次确认"),
    ("N3-manual-set-corrections", "历史组修正与审计"),
]

REQUIRED_REGRESSION = ["swiftTest", "toolsTests", "benchTests"]
ALLOWED_STATUS = {"pass", "fail", "pending"}
META_FIELDS = ["appVersion", "appBuild", "commit", "device", "sensor", "date"]


def _status(value: Any) -> str:
    if isinstance(value, dict):
        raw = value.get("status", "pending")
    else:
        raw = value
    return str(raw).strip().lower() if raw is not None else "pending"


def _blank(value: Any) -> bool:
    if value is None:
        return True
    text = str(value).strip()
    return not text or "TODO" in text or "REPLACE" in text


def evaluate_record(record: dict[str, Any]) -> dict[str, Any]:
    issues: list[str] = []
    invalid = False

    if not isinstance(record, dict):
        return {
            "verdict": "fail",
            "issues": ["record must be a JSON object"],
            "blocking": [],
            "nonBlocking": [],
            "regression": [],
            "metaMissing": META_FIELDS,
            "warnings": [],
        }
    if record.get("schema") != 1:
        issues.append("schema must be 1")
        invalid = True
    cases = record.get("cases", {})
    if not isinstance(cases, dict):
        issues.append("cases must be an object keyed by case id")
        invalid = True
        cases = {}
    regression = record.get("regression", {})
    if not isinstance(regression, dict):
        issues.append("regression must be an object")
        invalid = True
        regression = {}

    meta_missing = [field for field in META_FIELDS if _blank(record.get(field))]
    if meta_missing:
        issues.append("metadata not filled: " + ", ".join(meta_missing))

    blocking_results: list[dict[str, Any]] = []
    for case_id, label in BLOCKING:
        raw = cases.get(case_id)
        status = _status(raw)
        if case_id not in cases or raw is None:
            status = "pending"
            issues.append(f"blocking case missing: {case_id}")
        elif status not in ALLOWED_STATUS:
            issues.append(f"blocking case {case_id} has invalid status {status!r}")
            invalid = True
            status = "pending"
        blocking_results.append({"id": case_id, "label": label, "status": status})

    non_blocking_results: list[dict[str, Any]] = []
    warnings: list[str] = []
    for case_id, label in NON_BLOCKING:
        raw = cases.get(case_id)
        status = _status(raw) if raw is not None else "pending"
        if status not in ALLOWED_STATUS:
            warnings.append(f"non-blocking case {case_id} has invalid status {status!r}; treated as pending")
            status = "pending"
        if status != "pass":
            warnings.append(f"non-blocking case {case_id} is {status} (does not block this acceptance)")
        non_blocking_results.append({"id": case_id, "label": label, "status": status})

    regression_results: list[dict[str, Any]] = []
    for suite in REQUIRED_REGRESSION:
        raw = regression.get(suite)
        status = _status(raw)
        if suite not in regression or raw is None:
            status = "pending"
            issues.append(f"required regression missing: {suite}")
        elif status not in ALLOWED_STATUS:
            issues.append(f"required regression {suite} has invalid status {status!r}")
            invalid = True
            status = "pending"
        regression_results.append({"suite": suite, "status": status})

    any_fail = any(item["status"] == "fail" for item in blocking_results)
    any_fail = any_fail or any(item["status"] == "fail" for item in regression_results)
    any_pending = any(item["status"] != "pass" for item in blocking_results)
    any_pending = any_pending or any(item["status"] != "pass" for item in regression_results)
    if invalid or any_fail:
        verdict = "fail"
    elif meta_missing or any_pending:
        verdict = "pending"
    else:
        verdict = "pass"

    return {
        "verdict": verdict,
        "issues": issues,
        "blocking": blocking_results,
        "nonBlocking": non_blocking_results,
        "regression": regression_results,
        "metaMissing": meta_missing,
        "warnings": warnings,
    }


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--record", required=True, help="behavior acceptance JSON record")
    parser.add_argument("--json-out", default=None, help="write the validation result as JSON")
    args = parser.parse_args(argv)

    path = Path(args.record)
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except OSError as error:
        print(f"error: cannot read record: {error}", file=sys.stderr)
        return 1
    except json.JSONDecodeError as error:
        print(f"error: record is not valid JSON: {error}", file=sys.stderr)
        return 1

    result = evaluate_record(record)
    print(f"Behavior acceptance — {path.name}")
    print(f"  verdict: {result['verdict']}")
    for item in result["blocking"]:
        print(f"  [B] {item['status']:7} {item['id']}: {item['label']}")
    for item in result["nonBlocking"]:
        print(f"  [N] {item['status']:7} {item['id']}: {item['label']}")
    for item in result["regression"]:
        print(f"  [R] {item['status']:7} {item['suite']}")
    for issue in result["issues"]:
        print(f"  issue: {issue}")
    for warning in result["warnings"]:
        print(f"  warning: {warning}")
    if args.json_out:
        Path(args.json_out).write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"wrote {args.json_out}")
    return {"pass": 0, "fail": 1, "pending": 2}[result["verdict"]]


if __name__ == "__main__":
    sys.exit(main())
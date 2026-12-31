#!/usr/bin/env python3
"""Tests for the behavior-acceptance record validator and regression runner."""

from __future__ import annotations

import copy
import json
import sys
import tempfile
import unittest
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS_DIR))

import behavior_acceptance as acceptance  # noqa: E402
import behavior_regression as regression  # noqa: E402


def pass_record() -> dict:
    return {
        "schema": 1,
        "name": "unit",
        "date": "2026-12-31",
        "appVersion": "0.5.4",
        "appBuild": "15",
        "commit": "abc1234",
        "device": "iPhone test",
        "sensor": "MFX-S-TEST",
        "operator": "tester",
        "cases": {
            case_id: {"status": "pass", "observed": "ok", "evidence": []}
            for case_id, _ in acceptance.BLOCKING + acceptance.NON_BLOCKING
        },
        "regression": {
            "swiftTest": {"status": "pass"},
            "toolsTests": {"status": "pass"},
            "benchTests": {"status": "pass"},
        },
    }


class BehaviorAcceptanceTests(unittest.TestCase):
    def test_all_blocking_and_regression_pass(self) -> None:
        result = acceptance.evaluate_record(pass_record())
        self.assertEqual(result["verdict"], "pass")
        self.assertEqual(result["issues"], [])

    def test_missing_blocking_case_is_pending(self) -> None:
        record = pass_record()
        del record["cases"]["B3-rerack-no-false-rep"]
        result = acceptance.evaluate_record(record)
        self.assertEqual(result["verdict"], "pending")
        self.assertTrue(any("B3-rerack-no-false-rep" in issue for issue in result["issues"]))

    def test_blocking_fail_fails(self) -> None:
        record = pass_record()
        record["cases"]["B1-open-and-count"]["status"] = "fail"
        result = acceptance.evaluate_record(record)
        self.assertEqual(result["verdict"], "fail")

    def test_regression_fail_fails(self) -> None:
        record = pass_record()
        record["regression"]["swiftTest"]["status"] = "fail"
        result = acceptance.evaluate_record(record)
        self.assertEqual(result["verdict"], "fail")

    def test_non_blocking_fail_is_warning_only(self) -> None:
        record = pass_record()
        record["cases"]["N1-deadlift-continuous"]["status"] = "fail"
        result = acceptance.evaluate_record(record)
        self.assertEqual(result["verdict"], "pass")
        self.assertTrue(any("N1-deadlift-continuous" in warning for warning in result["warnings"]))

    def test_missing_metadata_is_pending(self) -> None:
        record = pass_record()
        record["commit"] = ""
        result = acceptance.evaluate_record(record)
        self.assertEqual(result["verdict"], "pending")
        self.assertIn("commit", result["metaMissing"])

    def test_invalid_status_fails(self) -> None:
        record = pass_record()
        record["cases"]["B1-open-and-count"]["status"] = "passed"
        result = acceptance.evaluate_record(record)
        self.assertEqual(result["verdict"], "fail")

    def test_template_is_pending_and_exits_2(self) -> None:
        template = TOOLS_DIR.parent / "bench" / "behavior-acceptance-template.json"
        record = json.loads(template.read_text(encoding="utf-8"))
        result = acceptance.evaluate_record(record)
        self.assertEqual(result["verdict"], "pending")
        with tempfile.TemporaryDirectory(prefix="behavior-accept-") as temp:
            path = Path(temp) / "record.json"
            path.write_text(json.dumps(record), encoding="utf-8")
            self.assertEqual(acceptance.main(["--record", str(path)]), 2)

    def test_regression_suite_names(self) -> None:
        suites = regression.build_suites(sys.executable)
        self.assertEqual([suite["name"] for suite in suites], ["swiftTest", "benchTests", "toolsTests"])


if __name__ == "__main__":
    unittest.main()
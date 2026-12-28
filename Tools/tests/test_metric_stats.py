#!/usr/bin/env python3
"""Tests for Tools/metric_stats.py (pure standard library).

Run from the repository root:

    python3 -m unittest discover -s Tools/tests -v
    python3 -m unittest Tools.tests.test_metric_stats -v
"""

from __future__ import annotations

import csv
import json
import math
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


TOOLS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS_DIR))

import metric_stats as stats  # noqa: E402


class PairStatsTests(unittest.TestCase):
    def test_bias_mae_loa_known_values(self):
        truth = [1.0, 2.0, 3.0, 4.0]
        app = [1.1, 1.9, 3.2, 4.0]
        result = stats.pair_stats(app, truth, reps=50, seed=0)

        self.assertAlmostEqual(result["bias"], 0.05, places=12)
        self.assertAlmostEqual(result["mae"], 0.10, places=12)
        self.assertAlmostEqual(result["rmse"], math.sqrt(0.015), places=12)
        expected_sd = math.sqrt(0.05 / 3.0)
        self.assertAlmostEqual(result["sd_difference"], expected_sd, places=12)
        self.assertAlmostEqual(result["bland_altman"]["bias"], 0.05, places=12)
        self.assertAlmostEqual(
            result["bland_altman"]["lower"], 0.05 - 1.96 * expected_sd, places=12
        )
        self.assertAlmostEqual(
            result["bland_altman"]["upper"], 0.05 + 1.96 * expected_sd, places=12
        )
        self.assertEqual(result["n"], 4)

    def test_deming_zero_error_is_identity(self):
        x = [1.0, 2.0, 3.0, 4.0, 5.0]
        result = stats.deming_regression(x, x)
        self.assertAlmostEqual(result["slope"], 1.0, places=12)
        self.assertAlmostEqual(result["intercept"], 0.0, places=12)
        self.assertIsNone(result["degenerate"])

    def test_deming_recovers_proportional_error(self):
        truth = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0]
        app = [1.15 * value for value in truth]
        result = stats.deming_regression(app, truth)
        self.assertAlmostEqual(result["slope"], 1.15, places=12)
        self.assertAlmostEqual(result["intercept"], 0.0, places=12)

    def test_deming_recovers_constant_offset(self):
        truth = [1.0, 2.0, 3.0, 4.0, 5.0]
        app = [value + 0.03 for value in truth]
        result = stats.deming_regression(app, truth)
        self.assertAlmostEqual(result["slope"], 1.0, places=12)
        self.assertAlmostEqual(result["intercept"], 0.03, places=12)

    def test_deming_lambda_moves_slope_for_errors_in_both_variables(self):
        # Larger lambda means truth is assumed relatively noisier, moving the
        # fit toward the ordinary regression of app on truth (sxy/sxx).
        truth = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0]
        app = [2.0 * v for v in truth]
        app[0] += 0.3
        app[-1] -= 0.3
        one = stats.deming_regression(app, truth, lam=1.0)["slope"]
        two = stats.deming_regression(app, truth, lam=4.0)["slope"]
        self.assertLess(two, one)

    def test_deming_degenerate_inputs(self):
        with self.assertRaises(stats.MetricStatsError):
            stats.deming_regression([1.0, 2.0], [1.0, 2.0])
        constant = stats.deming_regression([2.0, 2.0, 2.0], [1.0, 1.0, 1.0])
        self.assertIsNone(constant["slope"])
        self.assertIsNotNone(constant["degenerate"])
        # Truth varies but app is constant: slope 0 is well defined.
        flat_app = stats.deming_regression([2.0, 2.0, 2.0, 2.0], [1.0, 2.0, 3.0, 4.0])
        self.assertAlmostEqual(flat_app["slope"], 0.0, places=12)
        self.assertAlmostEqual(flat_app["intercept"], 2.0, places=12)

    def test_bootstrap_is_reproducible_with_seed(self):
        truth = [1.0 + 0.13 * i for i in range(12)]
        app = [t + 0.01 * ((i % 5) - 2) for i, t in enumerate(truth)]
        first = stats.bootstrap_ci(app, truth, reps=300, seed=12345)
        second = stats.bootstrap_ci(app, truth, reps=300, seed=12345)
        third = stats.bootstrap_ci(app, truth, reps=300, seed=54321)
        self.assertEqual(first, second)
        self.assertNotEqual(first["mae_ci"], third["mae_ci"])
        self.assertLessEqual(first["mae_ci"][0], first["mae_ci"][1])
        self.assertLessEqual(first["bias_ci"][0], first["bias_ci"][1])

    def test_too_few_pairs_is_an_error(self):
        with self.assertRaises(stats.MetricStatsError):
            stats.pair_stats([1.0, 2.0], [1.0, 2.0], reps=20)
        with self.assertRaises(stats.MetricStatsError):
            stats.pair_stats([1.0, 2.0, 3.0], [1.0, 2.0, 3.0], reps=20, groups=["a", "a", "b"])

    def test_unit_mm_converts_differences_and_keeps_slope(self):
        truth = [1.0, 2.0, 3.0, 4.0]
        app = [1.01, 2.02, 3.02, 4.04]
        metres = stats.pair_stats(app, truth, reps=50)
        millimetres = stats.pair_stats(app, truth, reps=50, scale=1000.0, unit="mm")
        self.assertAlmostEqual(millimetres["bias"], metres["bias"] * 1000, places=9)
        self.assertAlmostEqual(millimetres["mae"], metres["mae"] * 1000, places=9)
        self.assertAlmostEqual(millimetres["deming"]["slope"], metres["deming"]["slope"], places=12)


class GaugeRRTest(unittest.TestCase):
    @staticmethod
    def _rows(units, conditions, repeats=2, value_fn=None):
        rows = []
        for unit in units:
            for condition in conditions:
                for rep in range(1, repeats + 1):
                    value = value_fn(unit, condition, rep) if value_fn else 0.0
                    rows.append({"unit": str(unit), "mount": str(condition),
                                 "rep": str(rep), "value": value})
        return rows

    def test_perfect_repeatability_gives_zero_grr(self):
        rows = self._rows(
            ["u1", "u2", "u3"], ["m1", "m2"], repeats=2,
            value_fn=lambda unit, _condition, _rep: {"u1": 0.0, "u2": 0.5, "u3": 1.0}[unit],
        )
        result = stats.gauge_rr(rows, repro_cols=("mount",))
        self.assertEqual(result["parts"], 3)
        self.assertEqual(result["conditions"], 2)
        self.assertEqual(result["repeats_per_cell"], 2)
        self.assertAlmostEqual(result["variance_components"]["repeatability"], 0.0, places=12)
        self.assertAlmostEqual(result["variance_components"]["reproducibility"], 0.0, places=12)
        self.assertAlmostEqual(result["variance_components"]["grr"], 0.0, places=12)
        self.assertAlmostEqual(result["percent_grr"], 0.0, places=12)
        self.assertIsNone(result["ndc"])
        self.assertAlmostEqual(result["variance_components"]["part"], 0.25, places=12)

    def test_known_additive_model_variance_components(self):
        # 3 parts × 3 conditions × 2 repeats.  value = part effect + condition
        # effect exactly.  The part variance component is the sample variance
        # of [-10,0,10] (100); the condition component is the sample variance
        # of [0,1,2] (1).  Both are the ANOVA unbiased estimates.
        parts = {"u1": -10.0, "u2": 0.0, "u3": 10.0}
        conditions = {"m1": 0.0, "m2": 1.0, "m3": 2.0}
        rows = self._rows(
            ["u1", "u2", "u3"], ["m1", "m2", "m3"], repeats=2,
            value_fn=lambda unit, condition, _rep: parts[unit] + conditions[condition],
        )
        result = stats.gauge_rr(rows, repro_cols=("mount",))
        vc = result["variance_components"]
        self.assertAlmostEqual(vc["repeatability"], 0.0, places=12)
        self.assertAlmostEqual(vc["interaction"], 0.0, places=12)
        self.assertAlmostEqual(vc["reproducibility"], 1.0, places=12)
        self.assertAlmostEqual(vc["part"], 100.0, places=12)
        self.assertAlmostEqual(vc["grr"], 1.0, places=12)
        self.assertAlmostEqual(vc["total"], 101.0, places=12)
        # ndc = floor(1.41 * sqrt(100 / 1)) = floor(14.1) = 14.
        self.assertEqual(result["ndc"], 14)
        self.assertAlmostEqual(
            result["percent_grr"], 100.0 * math.sqrt(1.0 / 101.0), places=9
        )
        self.assertAlmostEqual(result["max_condition_mean_difference"], 2.0, places=12)

    def test_combined_condition_columns(self):
        # Repro columns are combined into one condition factor: 2 mounts ×
        # 2 days = 4 conditions.  A single additive day effect is detected as
        # reproducibility.
        rows = []
        for unit_index, unit in enumerate(("u1", "u2", "u3")):
            for mount in ("m1", "m2"):
                for day in ("d1", "d2"):
                    for rep in (1, 2):
                        value = unit_index * 1.0 + (0.0 if day == "d1" else 0.5)
                        rows.append({
                            "unit": unit, "mount": mount, "day": day,
                            "rep": str(rep), "value": value,
                        })
        result = stats.gauge_rr(rows, repro_cols=("mount", "day"))
        self.assertEqual(result["conditions"], 4)
        self.assertEqual(result["condition_columns"], ["mount", "day"])
        self.assertGreater(result["percent_reproducibility"], 0.0)
        self.assertAlmostEqual(result["variance_components"]["repeatability"], 0.0, places=12)

    def test_unbalanced_or_too_few_repeats_is_an_error(self):
        rows = self._rows(["u1", "u2"], ["m1"], repeats=1, value_fn=lambda *_: 1.0)
        with self.assertRaises(stats.MetricStatsError):
            stats.gauge_rr(rows, repro_cols=("mount",))
        rows = self._rows(["u1", "u2", "u3"], ["m1", "m2"], repeats=2,
                          value_fn=lambda *_: 1.0)
        rows.pop()
        with self.assertRaises(stats.MetricStatsError):
            stats.gauge_rr(rows, repro_cols=("mount",))

    def test_single_condition_reduces_to_repeatability(self):
        rows = self._rows(
            ["u1", "u2", "u3"], ["m1"], repeats=2,
            value_fn=lambda unit, _c, rep: {"u1": 0.0, "u2": 0.5, "u3": 1.0}[unit]
                + (0.01 if rep == 2 else 0.0),
        )
        result = stats.gauge_rr(rows, repro_cols=())
        self.assertEqual(result["conditions"], 1)
        self.assertEqual(result["variance_components"]["reproducibility"], 0.0)
        self.assertGreater(result["variance_components"]["repeatability"], 0.0)


class MetricsCLITests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def _write_csv(self, name, header, rows):
        path = self.dir / name
        with path.open("w", encoding="utf-8", newline="") as handle:
            writer = csv.writer(handle)
            writer.writerow(header)
            writer.writerows(rows)
        return path

    def test_cli_writes_markdown_and_json(self):
        pairs = self._write_csv(
            "pairs.csv", ["app", "truth", "group"],
            [
                [1.01, 1.0, "slow"], [2.02, 2.0, "slow"], [3.03, 3.0, "slow"],
                [4.04, 4.0, "slow"], [5.05, 5.0, "slow"], [6.06, 6.0, "slow"],
                [1.01, 1.0, "fast"], [2.01, 2.0, "fast"], [3.01, 3.0, "fast"],
                [4.01, 4.0, "fast"], [5.01, 5.0, "fast"], [6.01, 6.0, "fast"],
            ],
        )
        out = self.dir / "report.md"
        json_out = self.dir / "report.json"
        process = subprocess.run(
            [
                sys.executable, str(TOOLS_DIR / "metric_stats.py"), str(pairs),
                "--boot", "100", "--seed", "7", "--unit", "mm",
                "--out", str(out), "--json-out", str(json_out),
            ],
            capture_output=True, text=True,
        )
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertTrue(out.read_text(encoding="utf-8").startswith("# Metric agreement report"))
        payload = json.loads(json_out.read_text(encoding="utf-8"))
        self.assertEqual(payload["mode"], "agreement")
        self.assertEqual(payload["n"], 12)
        self.assertEqual(payload["unit"], "mm")
        # Slow rows differ by 0.01..0.06 m/s, fast rows by 0.01 m/s each:
        # mean bias = 0.0225 m/s = 22.5 mm under --unit mm.
        self.assertAlmostEqual(payload["bias"], 22.5, places=9)
        self.assertEqual(len(payload["groups"]), 2)
        self.assertEqual(payload["bootstrap"]["seed"], 7)
        self.assertEqual(payload["bootstrap"]["reps"], 100)

    def test_cli_gauge_rr_and_auto_conditions(self):
        rows = []
        for unit_index, unit in enumerate(("u1", "u2", "u3")):
            for mount in ("m1", "m2"):
                for day in ("d1", "d2"):
                    for rep in (1, 2):
                        value = unit_index + (0.0 if day == "d1" else 1.0)
                        rows.append([unit, mount, day, rep, value])
        path = self._write_csv("study.csv", ["unit", "mount", "day", "rep", "value"], rows)
        out = self.dir / "gauge.md"
        json_out = self.dir / "gauge.json"
        process = subprocess.run(
            [
                sys.executable, str(TOOLS_DIR / "metric_stats.py"), str(path),
                "--gauge-rr", "--out", str(out), "--json-out", str(json_out),
            ],
            capture_output=True, text=True,
        )
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertTrue(out.read_text(encoding="utf-8").startswith("# Gauge R&R"))
        payload = json.loads(json_out.read_text(encoding="utf-8"))
        self.assertEqual(payload["mode"], "gauge_rr")
        self.assertEqual(payload["parts"], 3)
        self.assertEqual(payload["conditions"], 4)  # mount × day auto-detected
        self.assertEqual(payload["condition_columns"], ["mount", "day"])
        self.assertEqual(payload["n"], 24)

    def test_cli_reports_too_few_rows_clearly(self):
        path = self._write_csv("tiny.csv", ["app", "truth"], [[1.0, 1.0], [2.0, 2.0]])
        process = subprocess.run(
            [sys.executable, str(TOOLS_DIR / "metric_stats.py"), str(path)],
            capture_output=True, text=True,
        )
        self.assertEqual(process.returncode, 2)
        self.assertIn("at least 3", process.stderr.lower())
        self.assertEqual(process.stdout, "")


if __name__ == "__main__":
    unittest.main()

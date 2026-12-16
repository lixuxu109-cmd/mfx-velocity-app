#!/usr/bin/env python3
"""Unit and CLI tests for the L1 accuracy bench.

Run from the repo root:

    python3 -m unittest discover -s bench/tests -v
"""

from __future__ import annotations

import csv
import json
import math
import os
import statistics
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


BENCH_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = BENCH_DIR.parent
sys.path.insert(0, str(BENCH_DIR))

import accuracy_bench as bench  # noqa: E402


GATES = json.loads((BENCH_DIR / "l1_gates.json").read_text(encoding="utf-8"))


def write_truth(path: Path, rows: list[dict[str, float]]) -> None:
    with path.open("w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(
            handle,
            fieldnames=[
                "rep",
                "video_distance_m",
                "video_mean_mps",
                "video_peak_mps_smooth25ms",
                "video_bottom_session_s",
                "video_top_session_s",
            ],
        )
        writer.writeheader()
        for row in rows:
            writer.writerow(
                {
                    "rep": int(row["rep"]),
                    "video_distance_m": row["distanceM"],
                    "video_mean_mps": row["meanVelocityMps"],
                    "video_peak_mps_smooth25ms": row["peakVelocityMps"],
                    "video_bottom_session_s": row["bottomS"],
                    "video_top_session_s": row["topS"],
                }
            )


def write_fake_replay(path: Path, reps: list[dict[str, float]]) -> None:
    payload = {
        "schema": 1,
        "config": {},
        "reps": reps,
        "discardReason": None,
    }
    path.write_text(
        "#!/usr/bin/env python3\n"
        "import json\n"
        f"print(json.dumps({payload!r}))\n",
        encoding="utf-8",
    )
    os.chmod(path, 0o755)


def make_capture(
    root: Path,
    role: str = "validation",
    amplitude_uncertainty: float = 0.002,
) -> tuple[dict, Path, dict, Path, Path]:
    truth_rows = [
        {
            "rep": 1,
            "distanceM": 0.500,
            "meanVelocityMps": 1.000,
            "peakVelocityMps": 1.200,
            "bottomS": 10.0,
            "topS": 10.5,
        },
        {
            "rep": 2,
            "distanceM": 0.500,
            "meanVelocityMps": 1.000,
            "peakVelocityMps": 1.200,
            "bottomS": 20.0,
            "topS": 20.5,
        },
        {
            "rep": 3,
            "distanceM": 0.500,
            "meanVelocityMps": 1.000,
            "peakVelocityMps": 1.200,
            "bottomS": 30.0,
            "topS": 30.5,
        },
    ]
    app_reps = [
        {
            "index": 1,
            "distanceM": 0.503,
            "meanVelocityMps": 1.005,
            "peakVelocityMps": 1.210,
            "durationS": 0.5,
            "waveformSamples": 50,
            "descentDriveCycles": 1,
            "startS": 9.0,
            "endS": 11.2,
        },
        {
            "index": 2,
            "distanceM": 0.500,
            "meanVelocityMps": 1.000,
            "peakVelocityMps": 1.200,
            "durationS": 0.5,
            "waveformSamples": 50,
            "descentDriveCycles": 1,
            "startS": 19.0,
            "endS": 21.2,
        },
        {
            "index": 3,
            "distanceM": 0.497,
            "meanVelocityMps": 0.995,
            "peakVelocityMps": 1.190,
            "durationS": 0.5,
            "waveformSamples": 50,
            "descentDriveCycles": 1,
            "startS": 29.0,
            "endS": 31.2,
        },
    ]
    session_path = root / "session.json"
    truth_path = root / "truth.csv"
    fake_replay = root / "fake_replay.py"
    session_path.write_text('{"raw": [{"kind": "a"}], "reps": []}', encoding="utf-8")
    write_truth(truth_path, truth_rows)
    write_fake_replay(fake_replay, app_reps)
    capture = {
        "id": "synthetic",
        "role": role,
        "session": str(session_path),
        "truth": str(truth_path),
        "reference": {
            "grade": "A",
            "kind": "synthetic",
            "amplitude": {"type": "relative", "value": amplitude_uncertainty},
            "meanVelocity": {"type": "relative", "value": 0.002},
            "peakVelocity": {"type": "absolute", "value": 0.005},
        },
        "repeatability": {
            "reps": [1, 2, 3],
            "sameAmplitude": True,
        },
    }
    return capture, truth_path, app_reps, fake_replay, session_path


class MetricTests(unittest.TestCase):
    def test_error_statistics(self) -> None:
        self.assertAlmostEqual(bench.mae([2.0, -4.0, 6.0]), 4.0)
        self.assertAlmostEqual(bench.rmse([2.0, -4.0, 6.0]), math.sqrt(56.0 / 3.0))
        self.assertAlmostEqual(bench.max_abs([2.0, -4.0, 6.0]), 6.0)
        self.assertAlmostEqual(bench.safe_mean([2.0, -4.0, 6.0]), 4.0 / 3.0)

    def test_cv_requires_two_samples(self) -> None:
        self.assertIsNone(bench.coefficient_of_variation([1.0]))
        self.assertAlmostEqual(
            bench.coefficient_of_variation([1.0, 1.0, 1.0]), 0.0
        )
        self.assertAlmostEqual(
            bench.coefficient_of_variation([1.0, 2.0, 3.0]),
            statistics.stdev([1.0, 2.0, 3.0]) / 2.0,
        )

    def test_travel_scale_is_passed_to_replay_and_must_be_positive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake = root / "fake.py"
            fake.write_text(
                "#!/usr/bin/env python3\n"
                "import json, sys\n"
                "i = sys.argv.index('--travel-scale')\n"
                "ok = sys.argv[i + 1] == '1.05'\n"
                "print(json.dumps({'schema': 1, 'config': {}, 'reps': [], 'discardReason': None}) if ok else 'bad args')\n"
                "sys.exit(0 if ok else 9)\n",
                encoding="utf-8",
            )
            os.chmod(fake, 0o755)
            result = bench.run_replay(
                fake, root / "session.json", {"travelScale": 1.05}
            )
            self.assertEqual(result["reps"], [])
            with self.assertRaises(bench.BenchError):
                bench.run_replay(
                    fake, root / "session.json", {"travelScale": 0}
                )


class EvaluateRunTests(unittest.TestCase):
    def test_validation_with_adequate_reference_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, _, fake_replay, _ = make_capture(root)
            truth_rows = bench.load_truth(truth_path, capture)
            run = {
                "id": "synthetic-pass",
                "capture": "synthetic",
                "primary": True,
                "config": {"gyroEnabled": False, "gyroScale": 0.0305},
            }
            result = bench.evaluate_run(
                run=run,
                capture=capture,
                truth_rows=truth_rows,
                gates_spec=GATES,
                replay_bin=fake_replay,
            )
            self.assertEqual(result["overall"]["status"], "pass")
            self.assertTrue(result["overall"]["eligible"])
            self.assertEqual(result["overall"]["observedFailures"], [])
            self.assertAlmostEqual(result["metrics"]["amplitudeMaeMm"], 2.0)
            self.assertAlmostEqual(
                result["metrics"]["meanVelocityMaeMps"], 0.0033333333333333335
            )
            self.assertAlmostEqual(
                result["metrics"]["peakVelocityMaeMps"], 0.006666666666666667
            )
            self.assertEqual(result["metrics"]["missedReps"], 0)
            self.assertEqual(result["metrics"]["extraReps"], 0)
            self.assertTrue(result["repeatability"]["valid"])

    def test_development_capture_is_informational_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, _, fake_replay, _ = make_capture(root, role="development")
            truth_rows = bench.load_truth(truth_path, capture)
            run = {"id": "dev", "capture": "synthetic", "config": {}}
            result = bench.evaluate_run(
                run=run,
                capture=capture,
                truth_rows=truth_rows,
                gates_spec=GATES,
                replay_bin=fake_replay,
            )
            self.assertEqual(result["overall"]["status"], "informational")
            self.assertFalse(result["overall"]["eligible"])
            self.assertTrue(all(gate["status"] == "informational" for gate in result["gates"]))
            self.assertTrue(all(gate["observedPass"] for gate in result["gates"]))

    def test_inadequate_reference_is_not_evaluable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, _, fake_replay, _ = make_capture(
                root, amplitude_uncertainty=0.05
            )
            truth_rows = bench.load_truth(truth_path, capture)
            run = {"id": "bad-ref", "capture": "synthetic", "config": {}}
            result = bench.evaluate_run(
                run=run,
                capture=capture,
                truth_rows=truth_rows,
                gates_spec=GATES,
                replay_bin=fake_replay,
            )
            self.assertEqual(result["overall"]["status"], "not_evaluable")
            self.assertFalse(result["overall"]["eligible"])
            amplitude_gates = [
                gate
                for gate in result["gates"]
                if gate["id"] in ("amplitudeMaeMm", "amplitudeMaxAbsMm")
            ]
            self.assertTrue(amplitude_gates)
            self.assertTrue(
                all(gate["status"] == "not_evaluable" for gate in amplitude_gates)
            )
            self.assertTrue(all(gate["observedPass"] for gate in amplitude_gates))
            mean_gate = next(
                gate for gate in result["gates"] if gate["id"] == "meanVelocityMaeMps"
            )
            self.assertEqual(mean_gate["status"], "pass")

    def test_missing_rep_is_counted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, app_reps, fake_replay, _ = make_capture(root)
            write_fake_replay(fake_replay, app_reps[:2])
            truth_rows = bench.load_truth(truth_path, capture)
            run = {"id": "missing", "capture": "synthetic", "config": {}}
            result = bench.evaluate_run(
                run=run,
                capture=capture,
                truth_rows=truth_rows,
                gates_spec=GATES,
                replay_bin=fake_replay,
            )
            self.assertEqual(result["metrics"]["missedReps"], 1)
            self.assertEqual(result["metrics"]["extraReps"], 0)
            self.assertEqual(result["detection"]["missingReps"], [3])
            self.assertEqual(result["overall"]["status"], "fail")
            self.assertFalse(result["overall"]["eligible"])

    def test_mixed_amplitudes_invalidate_cv_gate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, _, fake_replay, _ = make_capture(root)
            capture["repeatability"]["sameAmplitude"] = False
            truth_rows = bench.load_truth(truth_path, capture)
            run = {"id": "mixed", "capture": "synthetic", "config": {}}
            result = bench.evaluate_run(
                run=run,
                capture=capture,
                truth_rows=truth_rows,
                gates_spec=GATES,
                replay_bin=fake_replay,
            )
            self.assertFalse(result["repeatability"]["valid"])
            cv_gate = next(
                gate for gate in result["gates"] if gate["id"] == "amplitudeCv"
            )
            self.assertEqual(cv_gate["status"], "not_evaluable")
            self.assertEqual(result["overall"]["status"], "not_evaluable")
            self.assertFalse(result["overall"]["eligible"])

    def test_negative_reference_uncertainty_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, _, fake_replay, _ = make_capture(
                root, amplitude_uncertainty=-0.05
            )
            truth_rows = bench.load_truth(truth_path, capture)
            run = {"id": "negative-ref", "capture": "synthetic", "config": {}}
            with self.assertRaises(bench.BenchError):
                bench.evaluate_run(
                    run=run,
                    capture=capture,
                    truth_rows=truth_rows,
                    gates_spec=GATES,
                    replay_bin=fake_replay,
                )

    def test_explicit_time_mapping_without_columns_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, _, _, _ = make_capture(root)
            truth_path.write_text(
                "rep,video_distance_m,video_mean_mps,video_peak_mps_smooth25ms\n"
                "1,0.5,1.0,1.2\n",
                encoding="utf-8",
            )
            capture["truthColumns"] = {
                "bottomSessionS": "video_bottom_session_s",
                "topSessionS": "video_top_session_s",
            }
            with self.assertRaises(bench.BenchError):
                bench.load_truth(truth_path, capture)

    def test_time_pairing_detects_index_shift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, app_reps, fake_replay, _ = make_capture(root)
            # Equal counts (3 vs 3), but App rep 2 is physically the third rep.
            app_reps[1]["startS"] = 29.0
            app_reps[1]["endS"] = 31.2
            write_fake_replay(fake_replay, app_reps)
            truth_rows = bench.load_truth(truth_path, capture)
            run = {"id": "shifted", "capture": "synthetic", "config": {}}
            result = bench.evaluate_run(
                run=run,
                capture=capture,
                truth_rows=truth_rows,
                gates_spec=GATES,
                replay_bin=fake_replay,
            )
            self.assertEqual(result["metrics"]["missedReps"], 0)
            self.assertEqual(result["metrics"]["extraReps"], 0)
            self.assertEqual(result["metrics"]["pairingMismatches"], 1)
            self.assertEqual(result["pairing"]["mismatches"], [2])
            pairing_gate = next(
                gate
                for gate in result["gates"]
                if gate["id"] == "pairingMismatches"
            )
            self.assertEqual(pairing_gate["status"], "fail")
            self.assertEqual(result["overall"]["status"], "fail")
            # It is still "eligible" in the sense that enough evidence exists
            # to issue a verdict; that verdict is fail, not pass.
            self.assertTrue(result["overall"]["eligible"])


class CLITests(unittest.TestCase):
    def _manifest(self, root: Path, capture: dict) -> Path:
        manifest = {
            "schema": 1,
            "dataset": "synthetic",
            "title": "synthetic validation",
            "captures": [capture],
            "runs": [
                {
                    "id": "gyro-off",
                    "capture": "synthetic",
                    "primary": True,
                    "config": {"gyroEnabled": False, "gyroScale": 0.0305},
                }
            ],
        }
        path = root / "manifest.json"
        path.write_text(json.dumps(manifest), encoding="utf-8")
        return path

    def _run(self, root: Path, manifest: Path, fake_replay: Path, *extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [
                sys.executable,
                str(BENCH_DIR / "accuracy_bench.py"),
                "--manifest",
                str(manifest),
                "--gates",
                str(BENCH_DIR / "l1_gates.json"),
                "--replay-bin",
                str(fake_replay),
                "--no-build",
                "--out",
                str(root / "report.md"),
                "--json-out",
                str(root / "report.json"),
                *extra,
            ],
            cwd=REPO_ROOT,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_cli_writes_markdown_and_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, _, fake_replay, session_path = make_capture(root)
            manifest_path = self._manifest(root, capture)
            out_md = root / "report.md"
            out_json = root / "report.json"
            proc = self._run(root, manifest_path, fake_replay)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertTrue(out_md.exists())
            self.assertTrue(out_json.exists())
            report = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(report["dataset"], "synthetic")
            self.assertEqual(report["runs"][0]["overall"]["status"], "pass")
            self.assertIn("L1 判定：通过", out_md.read_text(encoding="utf-8"))
            self.assertTrue(session_path.exists())
            self.assertTrue(truth_path.exists())

    def test_fail_on_gate_rejects_missed_rep(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, app_reps, fake_replay, _ = make_capture(root)
            write_fake_replay(fake_replay, app_reps[:2])
            manifest = self._manifest(root, capture)
            proc = self._run(root, manifest, fake_replay, "--fail-on-gate")
            self.assertEqual(proc.returncode, 1, proc.stderr + proc.stdout)
            report = json.loads((root / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(report["runs"][0]["overall"]["status"], "fail")
            self.assertFalse(report["runs"][0]["overall"]["eligible"])

    def test_fail_on_gate_rejects_not_evaluable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, _, _, fake_replay, _ = make_capture(
                root, amplitude_uncertainty=0.05
            )
            manifest = self._manifest(root, capture)
            proc = self._run(root, manifest, fake_replay, "--fail-on-gate")
            self.assertEqual(proc.returncode, 2, proc.stderr + proc.stdout)
            report = json.loads((root / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(
                report["runs"][0]["overall"]["status"], "not_evaluable"
            )

    def test_report_survives_missing_truth_cv(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            capture, truth_path, _, fake_replay, _ = make_capture(root)
            write_truth(
                truth_path,
                [
                    {
                        "rep": 1,
                        "distanceM": 0.500,
                        "meanVelocityMps": 1.000,
                        "peakVelocityMps": 1.200,
                        "bottomS": 10.0,
                        "topS": 10.5,
                    }
                ],
            )
            manifest = self._manifest(root, capture)
            proc = self._run(root, manifest, fake_replay)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            report_text = (root / "report.md").read_text(encoding="utf-8")
            self.assertIn("真值 CV 无法计算", report_text)
            self.assertTrue((root / "report.json").exists())


if __name__ == "__main__":
    unittest.main()

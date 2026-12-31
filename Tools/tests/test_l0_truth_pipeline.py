#!/usr/bin/env python3
"""Tests for the L0 truth qualification pipeline.

Run with the numpy-enabled venv:

    .venv/bin/python -m unittest Tools/tests/test_l0_truth_pipeline.py -v
"""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parents[1]
TESTS_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS_DIR))
sys.path.insert(0, str(TESTS_DIR))

import l0_truth_pipeline as pipeline  # noqa: E402


def base_cfg() -> dict:
    return {
        "minSourceFps": 240.0,
        "requireProtocolScale": True,
        "minScaleSpanMm": 900.0,
        "scale": {"spanMm": 1000.0},
        "minSourceFps": 240.0,
    }


def base_qa() -> dict:
    return {
        "timeBase": "pts+cfr",
        "sourceFps": 240.0,
        "tracker": "circle",
        "tracking": {"staticSigmaPx": 0.25, "qualityP05": 0.9},
        "droppedFrames": 0,
        "warnings": [],
    }


def good_row() -> dict:
    return {
        "rep": "1",
        "video_distance_m": "0.76",
        "video_mean_mps": "1.15",
        "video_peak_mps": "1.85",
        "video_u_amp_mm": "0.81",
        "video_u_mean_mps": "0.0042",
        "video_u_peak_mps": "0.0109",
    }


class EvaluateReferenceTests(unittest.TestCase):
    def test_clean_truth_passes(self) -> None:
        result = pipeline.evaluate_reference([good_row()], base_qa(), base_cfg())
        self.assertEqual(result["verdict"], "pass")
        self.assertAlmostEqual(result["worst"]["mean velocity"], 0.0042)

    def test_over_limit_mean_is_not_evaluable(self) -> None:
        row = good_row()
        row["video_u_mean_mps"] = "0.0084"
        result = pipeline.evaluate_reference([row], base_qa(), base_cfg())
        self.assertEqual(result["verdict"], "not_evaluable")
        failed = [c for c in result["checks"] if c["status"] == "FAIL"]
        self.assertTrue(any("mean velocity" in c["name"] for c in failed))

    def test_legacy_timebase_is_a_failure(self) -> None:
        qa = base_qa()
        qa["timeBase"] = "legacy"
        result = pipeline.evaluate_reference([good_row()], qa, base_cfg())
        self.assertEqual(result["verdict"], "fail")

    def test_low_source_fps_is_a_failure(self) -> None:
        qa = base_qa()
        qa["sourceFps"] = 120.0
        result = pipeline.evaluate_reference([good_row()], qa, base_cfg())
        self.assertEqual(result["verdict"], "fail")

    def test_short_protocol_scale_is_a_failure(self) -> None:
        result = pipeline.evaluate_reference([good_row()], base_qa(), base_cfg() | {
            "scale": {"spanMm": 450.0}
        })
        self.assertEqual(result["verdict"], "fail")

    def test_short_scale_can_be_disabled_for_synthetic_diagnostic(self) -> None:
        cfg = base_cfg()
        cfg["requireProtocolScale"] = False
        cfg["scale"] = {"spanMm": 300.0}
        result = pipeline.evaluate_reference([good_row()], base_qa(), cfg)
        self.assertEqual(result["verdict"], "pass")

    def test_static_noise_over_limit_is_a_failure(self) -> None:
        qa = base_qa()
        qa["tracking"]["staticSigmaPx"] = 0.31
        result = pipeline.evaluate_reference([good_row()], qa, base_cfg())
        self.assertEqual(result["verdict"], "fail")

    def test_missing_frames_are_warning_when_budget_passes(self) -> None:
        qa = base_qa()
        qa["droppedFrames"] = 24
        result = pipeline.evaluate_reference([good_row()], qa, base_cfg())
        self.assertEqual(result["verdict"], "pass")
        self.assertTrue(any("frame" in warning.lower() for warning in result["warnings"]))

    def test_empty_truth_fails(self) -> None:
        result = pipeline.evaluate_reference([], base_qa(), base_cfg())
        self.assertEqual(result["verdict"], "fail")


class ConfigTests(unittest.TestCase):
    def test_template_is_rejected_until_filled(self) -> None:
        template = TOOLS_DIR.parent / "bench" / "l0" / "capture-config.template.json"
        with self.assertRaises(pipeline.ConfigError):
            pipeline.load_config(template)

    def test_valid_config_normalises_values(self) -> None:
        payload = {
            "schema": 1,
            "name": "unit-test",
            "video": "/tmp/video.mov",
            "sourceFps": 240,
            "minSourceFps": 240,
            "tracking": {
                "tracker": "circle",
                "targetCenter": "800,900",
                "targetRadius": 35,
                "search": 30,
            },
            "scale": {"points": "120,300,120,815", "spanMm": 1000},
            "timing": {"offset": 12.35},
        }
        with tempfile.TemporaryDirectory(prefix="l0-config-") as temp:
            path = Path(temp) / "cfg.json"
            path.write_text(json.dumps(payload), encoding="utf-8")
            cfg = pipeline.load_config(path)
        self.assertEqual(cfg["tracking"]["targetCenter"], [800.0, 900.0])
        self.assertEqual(cfg["scale"]["points"], [120.0, 300.0, 120.0, 815.0])
        self.assertEqual(cfg["timing"]["offset"], 12.35)


class EndToEndTests(unittest.TestCase):
    """Render the same synthetic clip used by the truth-extractor e2e test."""

    @classmethod
    def setUpClass(cls) -> None:
        import test_truth_extract_e2e as e2e  # noqa: E402

        cls.e2e = e2e
        cls.tempdir = tempfile.mkdtemp(prefix="mfx-l0-pipeline-")
        cls.video = Path(cls.tempdir) / "synthetic.mov"
        try:
            e2e.encode_video(cls.video)
        except unittest.SkipTest:
            shutil.rmtree(cls.tempdir, ignore_errors=True)
            cls.tempdir = None
            raise
        cls.out = Path(cls.tempdir) / "out"
        cls.cfg = {
            "schema": 1,
            "name": "synthetic-l0",
            "video": str(cls.video),
            "sourceFps": e2e.FPS,
            "minSourceFps": e2e.FPS,
            "requireProtocolScale": False,
            "minScaleSpanMm": 900,
            "expectReps": 0,
            "session": None,
            "tracking": {
                "tracker": "circle",
                "targetCenter": f"{e2e.DISC_X},{e2e.TOP_PX}",
                "targetRadius": e2e.DISC_RADIUS,
                "search": 30,
            },
            "scale": {
                "points": f"37,{e2e.TOP_PX},37,{e2e.REST_BOTTOM_PX}",
                "spanMm": 300,
                "edgePx": 0.25,
                "depthDeltaMm": 0,
                "cameraDistanceMm": 0,
            },
            "timing": {"offset": 0},
            "extraction": {"minRest": 0.6, "vRest": 0.06, "aRest": 0.6},
        }
        cls.config_path = Path(cls.tempdir) / "cfg.json"
        cls.config_path.write_text(json.dumps(cls.cfg), encoding="utf-8")

    @classmethod
    def tearDownClass(cls) -> None:
        if getattr(cls, "tempdir", None):
            shutil.rmtree(cls.tempdir, ignore_errors=True)

    def test_pipeline_produces_report_and_truth(self) -> None:
        proc = subprocess.run(
            [
                sys.executable,
                str(TOOLS_DIR / "l0_truth_pipeline.py"),
                "--config",
                str(self.config_path),
                "--out-dir",
                str(self.out),
            ],
            capture_output=True,
            text=True,
            check=False,
            timeout=300,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        report = json.loads((self.out / "l0_report.json").read_text(encoding="utf-8"))
        self.assertEqual(report["overall"], "pass")
        self.assertEqual(report["reference"]["verdict"], "pass")
        self.assertEqual(len(report["rows"]), 1)
        self.assertTrue((self.out / "video_truth.csv").is_file())
        self.assertTrue((self.out / "truth_qa.json").is_file())
        self.assertTrue((self.out / "clip_audit.json").is_file())
        self.assertTrue((self.out / "l0_report.md").is_file())
        self.assertIn("Reference verdict", (self.out / "l0_report.md").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
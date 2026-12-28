#!/usr/bin/env python3
"""Tests for the post-flight capture checker.

Run with the tool's virtualenv (numpy is only needed by truth_extract, but the
virtualenv is the documented environment):

    .venv/bin/python -m unittest discover -s Tools/tests -v
"""

from __future__ import annotations

import csv
import json
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path


TOOLS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS_DIR))

import capture_check as check  # noqa: E402


BASE = datetime(2026, 12, 20, 15, 30, 0, tzinfo=timezone.utc)


def iso(offset_seconds: float) -> str:
    return (BASE + timedelta(seconds=offset_seconds)).strftime("%Y-%m-%dT%H:%M:%SZ")


def make_packet(kind: str, counter: int, arrival: float, device_time: float) -> dict:
    return {
        "kind": kind,
        "counter": counter,
        "arrival": arrival,
        "t": device_time,
        "hex": "00" * 20,
    }


def make_session(
    reps: int = 12,
    accel_packets: int = 600,
    gyro_packets: int = 590,
    gap_at: int | None = None,
    duplicate_at: int | None = None,
) -> dict:
    raw: list[dict] = []
    counter = 0x50E9
    for index in range(accel_packets):
        if duplicate_at is not None and index == duplicate_at:
            raw.append(make_packet("a", counter, index * 0.03, index * 0.03))
        if gap_at is not None and index == gap_at:
            counter = (counter + 2) & 0xFFFF  # one packet lost
        counter = (counter + 1) & 0xFFFF
        raw.append(make_packet("a", counter, index * 0.03, index * 0.03))
    for index in range(gyro_packets):
        raw.append(make_packet("g", index & 0xFF, index * 0.0301, index * 0.0301))

    rep_list = []
    for index in range(1, reps + 1):
        start = 5.0 + (index - 1) * 6.0
        rep_list.append(
            {
                "index": index,
                "start": iso(start + 0.5),
                "end": iso(start + 2.3),
                "distance": 0.76,
                "meanVelocity": 1.15,
                "peakVelocity": 1.85,
                "duration": 1.8,
                "descentDriveCycles": 1,
                "samples": [{"t": 0.0, "v": 0.0, "a": 0.0}] * 90,
            }
        )
    return {
        "schema": 2,
        "device": "MFX-S-004666",
        "startedAt": iso(0.0),
        "savedAt": iso(90.0),
        "reps": rep_list,
        "raw": raw,
    }


def write_truth(path: Path, rows: int = 12, u_amp_mm: float = 1.0) -> None:
    with path.open("w", encoding="utf-8", newline="") as handle:
        fieldnames = [
            "rep",
            "video_distance_m",
            "video_mean_mps",
            "video_peak_mps",
            "video_bottom_session_s",
            "video_top_session_s",
            "video_u_amp_mm",
            "video_u_mean_mps",
            "video_u_peak_mps",
        ]
        writer = csv.DictWriter(handle, fieldnames=fieldnames)
        writer.writeheader()
        for index in range(1, rows + 1):
            start = 5.0 + (index - 1) * 6.0
            writer.writerow(
                {
                    "rep": index,
                    "video_distance_m": 0.76,
                    "video_mean_mps": 1.15,
                    "video_peak_mps": 1.85,
                    "video_bottom_session_s": start + 1.3,
                    "video_top_session_s": start + 1.9,
                    "video_u_amp_mm": u_amp_mm,
                    "video_u_mean_mps": 0.004,
                    "video_u_peak_mps": 0.010,
                }
            )


def write_qa(
    path: Path,
    quality_p05: float = 0.9,
    slow: float = 8.0,
    sigma: float = 0.12,
    **extra,
) -> None:
    payload = {
        "tracker": "circle",
        "slowMotionFactor": slow,
        "tracking": {"qualityP05": quality_p05, "staticSigmaPx": sigma},
        "warnings": [],
    }
    payload.update(extra)
    path.write_text(json.dumps(payload), encoding="utf-8")


class CounterTests(unittest.TestCase):
    def test_clean_stream_has_no_gaps(self) -> None:
        # The firmware keeps the high byte fixed and wraps only the low byte.
        counters = [0x5000 | ((0xE9 + index) & 0xFF) for index in range(300)]
        _, stats = check.counter_deltas(counters, "EA03")
        self.assertEqual(stats["gaps"], 0)
        self.assertEqual(stats["lostPackets"], 0)
        self.assertGreaterEqual(stats["wraps"], 1)

    def test_dropped_packet_is_counted(self) -> None:
        counters = list(range(100, 120))
        counters[10:] = [value + 1 for value in counters[10:]]
        _, stats = check.counter_deltas(counters, "EA03")
        self.assertEqual(stats["gaps"], 1)
        self.assertEqual(stats["lostPackets"], 1)

    def test_duplicate_is_counted(self) -> None:
        counters = list(range(100, 120))
        counters.insert(10, counters[9])
        _, stats = check.counter_deltas(counters, "EA03")
        self.assertEqual(stats["duplicates"], 1)


class SessionCheckTests(unittest.TestCase):
    def _run(self, session: dict, reps: int = 12) -> list[check.Check]:
        checks, _ = check.check_session(session, reps)
        return checks

    def _status(self, checks: list[check.Check], needle: str) -> str:
        for item in checks:
            if needle in item.name:
                return item.status
        raise AssertionError(f"no check named {needle!r}: {[c.name for c in checks]}")

    def test_clean_session_passes(self) -> None:
        checks = self._run(make_session())
        self.assertEqual([c for c in checks if c.status == check.FAIL], [])

    def test_wrong_rep_count_fails(self) -> None:
        checks = self._run(make_session(reps=11), reps=12)
        self.assertEqual(self._status(checks, "rep count"), check.FAIL)

    def test_lost_packets_warn(self) -> None:
        checks = self._run(make_session(gap_at=10))
        self.assertEqual(self._status(checks, "EA03 counter"), check.WARN)

    def test_missing_raw_fails(self) -> None:
        session = make_session()
        session["raw"] = []
        checks = self._run(session)
        self.assertEqual(checks[0].status, check.FAIL)


class TruthCheckTests(unittest.TestCase):
    def _prepare(self, root: Path, **truth_kwargs):
        session = make_session()
        _, meta = check.check_session(session, 12)
        truth = root / "video_truth.csv"
        qa = root / "truth_qa.json"
        write_truth(truth, rows=truth_kwargs.pop("rows", 12), **truth_kwargs)
        write_qa(qa, **{k: v for k, v in truth_kwargs.items() if k in ("quality_p05", "slow", "sigma")})
        return meta, truth, qa

    def _status(self, checks: list[check.Check], needle: str) -> str:
        for item in checks:
            if needle in item.name:
                return item.status
        raise AssertionError(f"no check named {needle!r}")

    def test_good_truth_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root)
            checks = check.check_truth(truth, qa, meta, require_validation=True)
            self.assertEqual([c for c in checks if c.status == check.FAIL], [])

    def test_row_mismatch_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root, rows=11)
            checks = check.check_truth(truth, qa, meta, require_validation=True)
            self.assertEqual(self._status(checks, "truth rows"), check.FAIL)

    def test_pairing_mismatch_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root)
            # Move rep 3's truth window far away from its App rep.
            with truth.open(encoding="utf-8") as handle:
                rows = list(csv.DictReader(handle))
            fieldnames = list(rows[0].keys())
            rows[2]["video_bottom_session_s"] = "80.0"
            rows[2]["video_top_session_s"] = "80.6"
            with truth.open("w", encoding="utf-8", newline="") as handle:
                writer = csv.DictWriter(handle, fieldnames=fieldnames)
                writer.writeheader()
                writer.writerows(rows)
            checks = check.check_truth(truth, qa, meta, require_validation=True)
            self.assertEqual(self._status(checks, "pairing"), check.FAIL)

    def test_coarse_reference_cannot_be_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root, u_amp_mm=5.0)
            checks = check.check_truth(truth, qa, meta, require_validation=True)
            self.assertEqual(self._status(checks, "reference amplitude"), check.FAIL)
            self.assertEqual(self._status(checks, "validation eligibility"), check.FAIL)

    def test_coarse_reference_is_tune_only_when_not_required(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root, u_amp_mm=5.0)
            checks = check.check_truth(truth, qa, meta, require_validation=False)
            self.assertEqual(self._status(checks, "validation eligibility"), check.WARN)

    def test_bad_slow_motion_factor_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root)
            write_qa(qa, slow=1.37)
            checks = check.check_truth(truth, qa, meta, require_validation=True)
            self.assertEqual(self._status(checks, "slow-motion"), check.FAIL)

    def test_poor_tracking_quality_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root)
            write_qa(qa, quality_p05=0.2)
            checks = check.check_truth(truth, qa, meta, require_validation=True)
            self.assertEqual(self._status(checks, "tracking quality"), check.FAIL)

    def test_missing_frames_warn_but_do_not_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root)
            write_qa(
                qa,
                slow=1.0,
                timeBase="pts+cfr",
                sampleFps=240.0,
                framesDecodedRaw=2123,
                droppedFrames=244,
            )
            checks = check.check_truth(truth, qa, meta, require_validation=True)
            self.assertEqual(
                self._status(checks, "video frame completeness"), check.WARN
            )
            self.assertEqual(self._status(checks, "slow-motion factor"), check.PASS)
            self.assertEqual([c for c in checks if c.status == check.FAIL], [])

    def test_pts_time_base_without_missing_frames_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta, truth, qa = self._prepare(root)
            write_qa(
                qa,
                slow=1.0,
                timeBase="pts+cfr",
                sampleFps=240.0,
                framesDecodedRaw=2367,
                droppedFrames=0,
            )
            checks = check.check_truth(truth, qa, meta, require_validation=True)
            self.assertEqual(
                self._status(checks, "video frame completeness"), check.PASS
            )
            self.assertEqual(self._status(checks, "slow-motion factor"), check.PASS)


class CliTests(unittest.TestCase):
    def test_cli_exit_codes(self) -> None:
        import subprocess

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            session = root / "session.json"
            session.write_text(json.dumps(make_session()), encoding="utf-8")
            truth = root / "truth.csv"
            qa = root / "qa.json"
            write_truth(truth)
            write_qa(qa)
            command = [
                sys.executable,
                str(TOOLS_DIR / "capture_check.py"),
                "--session",
                str(session),
                "--truth",
                str(truth),
                "--truth-qa",
                str(qa),
                "--require-validation",
            ]
            proc = subprocess.run(command, capture_output=True, text=True, check=False)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("all checks passed", proc.stdout)

            write_qa(qa, slow=1.37)
            proc = subprocess.run(command, capture_output=True, text=True, check=False)
            self.assertEqual(proc.returncode, 1)
            self.assertIn("cannot be used", proc.stdout)

            proc = subprocess.run(
                [sys.executable, str(TOOLS_DIR / "capture_check.py"), "--session", str(root / "nope.json")],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 2)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Tests for the offline gyroscope calibration fit.

    .venv/bin/python -m unittest discover -s Tools/tests -v
"""

from __future__ import annotations

import json
import math
import struct
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np


TOOLS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS_DIR))

import gyro_calibrate as cal  # noqa: E402


TRUE_SCALE = 0.0300  # deg/s per LSB
BIAS = np.array([12.0, -7.0, 3.0])
GRAVITY_LSB = 9000.0
PACKET_HZ = 33.0


def encode(values: np.ndarray) -> str:
    """Three identical (x, y, z) samples -> the app's 20-byte JSON hex form."""
    # 3 groups of (X, Y, Z), not 3 repeats of each axis.
    samples = np.tile(np.asarray(values, dtype=np.float64), 3).astype(np.int16)
    return "0000" + struct.pack("<9h", *samples).hex()


def make_session(
    angle_degrees: float = 30.0,
    rotate_seconds: float = 2.0,
    axis: int = 0,
    path: Path | None = None,
) -> Path:
    """Session with a static hold, a controlled rotation, then a static hold."""
    accel: list[dict] = []
    gyro_packets: list[dict] = []
    rate = math.radians(angle_degrees / rotate_seconds)
    rotate_start = 3.0
    rotate_end = rotate_start + rotate_seconds
    total = rotate_end + 3.0
    steps = int(round(total * PACKET_HZ))
    gravity = np.array([0.0, 0.0, -GRAVITY_LSB])
    for index in range(steps):
        t = index / PACKET_HZ
        rate_vector = np.zeros(3)
        if rotate_start <= t < rotate_end:
            rate_vector[axis] = rate
        # Advance the measured gravity by the true rotation (engine's Rodrigues).
        gravity = cal.rotate(gravity, rate_vector, 1.0 / PACKET_HZ)
        accel.append(
            {
                "kind": "a",
                "counter": 0x5000 | (index & 0xFF),
                "t": round(t, 6),
                "arrival": round(t, 6),
                "hex": encode(gravity),
            }
        )
        raw = BIAS - rate_vector * 0.0  # holds: just the bias
        if np.any(rate_vector):
            raw = BIAS - rate_vector / math.radians(TRUE_SCALE)
        # New-capture layout: gyro.t is the device clock, arrival carries a
        # small transport jitter, so the tool must pick the device clock.
        gyro_packets.append(
            {
                "kind": "g",
                "counter": index & 0xFF,
                "t": round(t, 6),
                "arrival": round(t + 0.012, 6),
                "hex": encode(raw),
            }
        )
    payload = {
        "schema": 2,
        "device": "MFX-S-TEST",
        "startedAt": "2026-12-20T15:30:00Z",
        "savedAt": "2026-12-20T15:30:30Z",
        "reps": [{"index": 1, "samples": []}],
        "raw": accel + gyro_packets,
    }
    if path is None:
        return payload  # type: ignore[return-value]
    path.write_text(json.dumps(payload), encoding="utf-8")
    return path


class FitTests(unittest.TestCase):
    def test_recovers_scale_from_one_roll(self) -> None:
        session = make_session()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / "session.json"
            path.write_text(json.dumps(session), encoding="utf-8")
            out = root / "cal.json"
            code = cal.main(
                [
                    str(path),
                    "--segment",
                    "0.5,2.5,5.5,7.5",
                    "--json-out",
                    str(out),
                ]
            )
            self.assertEqual(code, 0)
            envelope = json.loads(out.read_text(encoding="utf-8"))
        result = envelope["result"]
        self.assertAlmostEqual(result["scale"], TRUE_SCALE, delta=TRUE_SCALE * 0.02)
        self.assertAlmostEqual(result["angleDegrees"], 30.0, delta=0.5)
        self.assertLess(result["residualDegrees"], 0.5)
        self.assertEqual(envelope["device"], "MFX-S-TEST")
        self.assertEqual(result["source"], "offline-fit")
        self.assertEqual(len(result["axisSigns"]), 3)
        self.assertIsInstance(result["calibratedAt"], float, "the app stores Date as seconds since 2001")

    def test_two_segments_reduce_residual(self) -> None:
        session = make_session()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / "session.json"
            path.write_text(json.dumps(session), encoding="utf-8")
            out = root / "cal2.json"
            code = cal.main(
                [
                    str(path),
                    "--segment",
                    "0.5,2.5,5.5,7.5",
                    # A second hold pair over the same tilt: the fit is anchored
                    # by two independent gravity comparisons.
                    "--segment",
                    "0.5,2.0,6.0,8.0",
                    "--json-out",
                    str(out),
                ]
            )
            self.assertEqual(code, 0)
            envelope = json.loads(out.read_text(encoding="utf-8"))
        self.assertAlmostEqual(envelope["result"]["scale"], TRUE_SCALE, delta=TRUE_SCALE * 0.02)
        self.assertLess(envelope["result"]["residualDegrees"], 0.5)

    def test_legacy_pre_post_flags_still_work(self) -> None:
        session = make_session()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / "session.json"
            path.write_text(json.dumps(session), encoding="utf-8")
            code = cal.main([str(path), "--pre", "0.5", "2.5", "--post", "5.5", "7.5"])
            self.assertEqual(code, 0)

    def test_missing_raw_packets_is_an_error(self) -> None:
        payload = {"schema": 2, "device": "X", "raw": []}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "session.json"
            path.write_text(json.dumps(payload), encoding="utf-8")
            self.assertEqual(cal.main([str(path), "--pre", "0", "1", "--post", "2", "3"]), 2)

    def test_no_segments_is_an_error(self) -> None:
        session = make_session()
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "session.json"
            path.write_text(json.dumps(session), encoding="utf-8")
            self.assertEqual(cal.main([str(path)]), 2)


class TimeBaseTests(unittest.TestCase):
    def test_prefers_device_clock_for_new_captures(self) -> None:
        accel = [{"t": 0.0, "arrival": 0.0}, {"t": 0.03, "arrival": 0.03}]
        gyro = [{"t": 0.0, "arrival": 0.011}, {"t": 0.03, "arrival": 0.041}]
        accel_times, gyro_times = cal.choose_time_base(accel, gyro)
        self.assertEqual(accel_times, [0.0, 0.03])
        self.assertEqual(gyro_times, [0.0, 0.03])

    def test_falls_back_to_arrival_for_old_captures(self) -> None:
        # Old sidecars wrote t == arrival for EA04 while EA03 used the packet clock.
        accel = [{"t": 10.0, "arrival": 10.0}, {"t": 10.03, "arrival": 10.03}]
        gyro = [{"t": 12.0, "arrival": 12.0}, {"t": 12.03, "arrival": 12.03}]
        _, gyro_times = cal.choose_time_base(accel, gyro)
        self.assertEqual(gyro_times, [12.0, 12.03])


if __name__ == "__main__":
    unittest.main()
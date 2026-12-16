#!/usr/bin/env python3
"""End-to-end test: render a synthetic slow-motion video with a known motion,
run the extractor on it, and compare the recovered truth with the analytic
values. This is the decisive check that frame timing, scale, tracking,
segmentation, endpoints and peak all line up.

Run with the tool's virtualenv:

    .venv/bin/python -m unittest discover -s Tools/tests -v
"""

from __future__ import annotations

import csv
import math
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np


TOOLS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS_DIR))

import truth_extract as truth  # noqa: E402


FFMPEG = shutil.which("ffmpeg") or os.path.expanduser("~/.local/bin/ffmpeg")

# Synthetic capture geometry.
WIDTH, HEIGHT = 480, 360
FPS = 240
PX_PER_MM = 0.8
REST_BOTTOM_PX = 300.0
TOP_PX = REST_BOTTOM_PX - 0.30 * 1000.0 * PX_PER_MM  # 60 px
DISC_RADIUS = 20.0
DISC_X = 300.0

# The rest plateaus must exceed --min-rest (0.6 s) so the extractor can
# separate the movement from the rests.
LEAD = 0.8
TAIL = 0.8
DESCENT = 0.5
ASCENT = 0.5
TOTAL = LEAD + DESCENT + ASCENT + TAIL
DISTANCE_M = 0.30
MEAN_MPS = DISTANCE_M / ASCENT
PEAK_MPS = DISTANCE_M * math.pi / (2.0 * ASCENT)


def height_mm(t: float) -> float:
    """Bar height above the bottom in mm at video time t (analytic squat).

    A squat starts standing (top), goes down to the bottom, and comes back up:
    the bottom is at LEAD + DESCENT and the top at LEAD + DESCENT + ASCENT.
    """
    total_mm = DISTANCE_M * 1000.0
    if t < LEAD:
        return total_mm
    if t < LEAD + DESCENT:
        u = (t - LEAD) / DESCENT
        return total_mm * (1.0 + math.cos(math.pi * u)) / 2.0
    if t < LEAD + DESCENT + ASCENT:
        u = (t - LEAD - DESCENT) / ASCENT
        return total_mm * (1.0 - math.cos(math.pi * u)) / 2.0
    return total_mm


def render_frames() -> bytes:
    frames = []
    yy, xx = np.mgrid[0:HEIGHT, 0:WIDTH]
    for index in range(int(round(TOTAL * FPS))):
        t = index / FPS
        frame = np.full((HEIGHT, WIDTH), 235, dtype=np.uint8)
        # In-plane ruler: strip at x=28..48, ticks every 10 mm (8 px) covering
        # the full travel; the tick at the top (60 px) and bottom (300 px) are
        # the scale points.
        frame[:, 28:48] = 250
        for tick in range(0, 301, 10):
            y = int(round(REST_BOTTOM_PX - tick * PX_PER_MM))
            if 0 <= y < HEIGHT:
                long_tick = tick % 50 == 0
                frame[y : y + 2, 28 : 48 if long_tick else 40] = 20
        # Dark disc target.
        center_y = REST_BOTTOM_PX - height_mm(t) * PX_PER_MM
        distance = np.hypot(xx - DISC_X, yy - center_y)
        frame[distance <= DISC_RADIUS] = 25
        frame[(distance > DISC_RADIUS) & (distance <= DISC_RADIUS + 1.0)] = 140
        # A few static landmarks to make the scene non-synthetic-looking.
        frame[330:340, 200:420] = 60
        frames.append(frame.tobytes())
    return b"".join(frames)


def encode_video(path: Path) -> None:
    if not FFMPEG or not os.path.exists(FFMPEG):
        raise unittest.SkipTest("ffmpeg is not available")
    frames = render_frames()
    command = [
        FFMPEG,
        "-hide_banner",
        "-loglevel",
        "error",
        "-y",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "gray",
        "-s",
        f"{WIDTH}x{HEIGHT}",
        "-r",
        str(FPS),
        "-i",
        "-",
        "-c:v",
        "libx264",
        "-pix_fmt",
        "yuv420p",
        "-crf",
        "16",
        str(path),
    ]
    proc = subprocess.run(command, input=frames, capture_output=True, check=False)
    if proc.returncode != 0:
        raise unittest.SkipTest(f"ffmpeg could not encode the test video: {proc.stderr[-400:]}")


class EndToEndTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tempdir = tempfile.mkdtemp(prefix="mfx-truth-e2e-")
        cls.video = Path(cls.tempdir) / "synthetic.mov"
        encode_video(cls.video)

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls.tempdir, ignore_errors=True)

    def _run_tool(self, *extra: str) -> tuple[list[dict], dict]:
        out = Path(self.tempdir) / "truth.csv"
        qa_path = Path(self.tempdir) / "qa.json"
        command = [
            sys.executable,
            str(TOOLS_DIR / "truth_extract.py"),
            "--video",
            str(self.video),
            "--source-fps",
            str(FPS),
            "--tracker",
            "circle",
            "--target-center",
            f"{DISC_X},{TOP_PX}",
            "--target-radius",
            str(DISC_RADIUS),
            "--scale-points",
            f"37,{TOP_PX},37,{REST_BOTTOM_PX}",
            "--scale-mm",
            "300",
            "--out",
            str(out),
            "--qa-json",
            str(qa_path),
            *extra,
        ]
        proc = subprocess.run(command, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            self.fail(f"truth_extract failed: {proc.stderr[-1500:]}")
        rows = list(csv.DictReader(out.open(encoding="utf-8")))
        qa = __import__("json").loads(qa_path.read_text(encoding="utf-8"))
        return rows, qa

    def test_recovers_known_motion(self) -> None:
        rows, qa = self._run_tool()
        self.assertEqual(len(rows), 1, f"expected one rep, got {len(rows)}: {rows}")
        row = rows[0]

        # Frame timing: a 240 fps file has a slow-motion factor of 1.
        self.assertAlmostEqual(qa["slowMotionFactor"], 1.0, delta=0.01)

        # Frame numbers map straight to time.
        self.assertAlmostEqual(float(row["video_bottom_s"]), LEAD + DESCENT, delta=1.0 / FPS)
        self.assertAlmostEqual(float(row["video_top_s"]), LEAD + DESCENT + ASCENT, delta=1.0 / FPS)

        self.assertAlmostEqual(float(row["video_distance_m"]), DISTANCE_M, delta=0.005)
        self.assertAlmostEqual(float(row["video_mean_mps"]), MEAN_MPS, delta=0.01)
        self.assertAlmostEqual(float(row["video_peak_mps"]), PEAK_MPS, delta=0.02)

        # The synthetic target is clean, so the budget must be small.
        self.assertLess(float(row["video_u_amp_mm"]), 3.0)
        self.assertLess(float(row["video_u_peak_mps"]), 0.03)
        self.assertLess(float(row["video_u_mean_mps"]), 0.01)

        # The session columns are the video times plus the offset.
        self.assertAlmostEqual(
            float(row["video_bottom_session_s"]) - float(row["video_bottom_s"]), 0.0, delta=1e-6
        )

    def test_offset_moves_only_the_session_columns(self) -> None:
        rows, _ = self._run_tool("--offset", "12.5")
        row = rows[0]
        self.assertAlmostEqual(
            float(row["video_bottom_session_s"]), float(row["video_bottom_s"]) + 12.5, delta=1e-6
        )

    def test_platform_and_extremum_endpoints_agree_without_pauses(self) -> None:
        extremum_rows, _ = self._run_tool()
        platform_rows, _ = self._run_tool("--endpoint", "platform")
        self.assertAlmostEqual(
            float(platform_rows[0]["video_distance_m"]),
            float(extremum_rows[0]["video_distance_m"]),
            delta=0.01,
        )

    def test_min_distance_filter_drops_a_twitch(self) -> None:
        # A large --min-distance must reject the only movement.
        out = Path(self.tempdir) / "filtered.csv"
        command = [
            sys.executable,
            str(TOOLS_DIR / "truth_extract.py"),
            "--video",
            str(self.video),
            "--source-fps",
            str(FPS),
            "--tracker",
            "circle",
            "--target-center",
            f"{DISC_X},{TOP_PX}",
            "--target-radius",
            str(DISC_RADIUS),
            "--scale-points",
            f"37,{TOP_PX},37,{REST_BOTTOM_PX}",
            "--scale-mm",
            "300",
            "--min-distance",
            "0.5",
            "--out",
            str(out),
        ]
        proc = subprocess.run(command, capture_output=True, text=True, check=False)
        self.assertNotEqual(proc.returncode, 0, "a filtered-out capture must fail loudly")
        self.assertIn("no reps detected", proc.stderr + proc.stdout)


if __name__ == "__main__":
    unittest.main()
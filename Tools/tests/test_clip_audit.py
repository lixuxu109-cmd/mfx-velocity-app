#!/usr/bin/env python3
"""Tests for `Tools/clip_audit.py` (the frame-count/duration pre-flight check).

Run with the tool's virtualenv:

    .venv/bin/python -m unittest discover -s Tools/tests -v
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


TOOLS_DIR = Path(__file__).resolve().parents[1]
FFMPEG = shutil.which("ffmpeg") or os.path.expanduser("~/.local/bin/ffmpeg")
FPS = 240
WIDTH, HEIGHT = 160, 120
SECONDS = 1


def encode_video(path: Path, missing: bool = False) -> None:
    if not FFMPEG or not os.path.exists(FFMPEG):
        raise unittest.SkipTest("ffmpeg is not available")
    frame = bytes([120]) * (WIDTH * HEIGHT)
    data = frame * (FPS * SECONDS)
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
    ]
    if missing:
        # Drop every 10th frame but keep the original pts on the 240 grid.
        command += [
            "-vf",
            "select='mod(n,10)'",
            "-fps_mode",
            "passthrough",
        ]
    command += ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "20", str(path)]
    proc = subprocess.run(command, input=data, capture_output=True, check=False)
    if proc.returncode != 0:
        raise unittest.SkipTest(f"ffmpeg could not encode the fixture: {proc.stderr[-400:]}")


class ClipAuditTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tempdir = tempfile.mkdtemp(prefix="mfx-clip-audit-")
        cls.good = Path(cls.tempdir) / "good.mp4"
        cls.missing = Path(cls.tempdir) / "missing.mp4"
        encode_video(cls.good)
        encode_video(cls.missing, missing=True)

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls.tempdir, ignore_errors=True)

    def _run(self, *extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(TOOLS_DIR / "clip_audit.py"), *extra],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_cfr_240_clip_passes(self) -> None:
        json_out = Path(self.tempdir) / "good.json"
        proc = self._run(
            "--video", str(self.good), "--json-out", str(json_out)
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("PASS", proc.stdout)
        self.assertIn("240", proc.stdout)
        payload = json.loads(json_out.read_text(encoding="utf-8"))
        self.assertEqual(payload["frames_decoded_raw"], FPS * SECONDS)
        self.assertEqual(payload["verdict"], "PASS")
        self.assertLessEqual(abs(payload["deviation"]), 0.02)

    def test_clip_missing_frames_fails(self) -> None:
        proc = self._run("--video", str(self.missing))
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("FAIL", proc.stdout)
        self.assertIn("dropped", proc.stdout)

    def test_missing_input_exits_2(self) -> None:
        proc = self._run("--video", str(Path(self.tempdir) / "nope.mov"))
        self.assertEqual(proc.returncode, 2)
        self.assertIn("error", proc.stderr)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Frame audit for one capture clip (run it before the subject leaves).

Answers one question: do the frame count, the clip duration and the expected
frame rate agree? Recent iPhone files can sit in a 240 fps container with
missing frames (their pts still use the 240 fps grid, but every ~10th frame is
absent), so a clip that looks fine in the Photos app can be unusable as truth.

Run this before `truth_extract.py`; `truth_extract.py` resamples such clips to
a CFR grid, but a frame-complete clip still has the lower timing uncertainty.

Usage
-----
```
python3 Tools/clip_audit.py --video ~/Downloads/IMG_8831.MOV [--expect-fps 240] \
    [--json-out /tmp/IMG_8831_audit.json]
```

Exit codes: 0 = frame rate within 2% of --expect-fps, 1 = not usable,
2 = the video could not be read/decoded.

Only ffmpeg is used (no ffprobe, no numpy). The pass decodes the video but
writes nothing: it drains the ``showinfo`` pts from stderr and counts frames.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
from dataclasses import asdict, dataclass
from typing import Optional


FFMPEG_CANDIDATES = (
    "ffmpeg",
    os.path.expanduser("~/.local/bin/ffmpeg"),
    "/opt/homebrew/bin/ffmpeg",
    "/usr/local/bin/ffmpeg",
)

SHOWINFO_PTS = re.compile(r"\bpts_time:\s*(-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?)")
DURATION = re.compile(r"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)")
STREAM_FPS = re.compile(r"(\d+(?:\.\d+)?)\s*fps")

TOLERANCE = 0.02  # |effective - expected| / expected


class AuditError(RuntimeError):
    """The clip could not be read or decoded."""


def find_ffmpeg(explicit: Optional[str]) -> str:
    if explicit:
        if not os.path.exists(explicit):
            raise AuditError(f"ffmpeg not found at {explicit}")
        return explicit
    for candidate in FFMPEG_CANDIDATES:
        found = candidate if os.path.isabs(candidate) else shutil.which(candidate)
        if found and os.path.exists(found):
            return found
    raise AuditError("ffmpeg not found. Install it or pass --ffmpeg /path/to/ffmpeg.")


@dataclass
class ClipAudit:
    video: str
    expect_fps: float
    container_duration_s: Optional[float]
    frames_decoded_raw: int
    effective_fps: Optional[float]
    dropped_frames: Optional[int]
    max_interval_s: Optional[float]
    median_interval_s: Optional[float]
    nominal_stream_fps: Optional[float]
    duration_estimated: bool
    deviation: Optional[float]

    @property
    def passed(self) -> bool:
        return self.deviation is not None and abs(self.deviation) <= TOLERANCE

    @property
    def verdict(self) -> str:
        return "PASS" if self.passed else "FAIL"

    @staticmethod
    def _ms(value: Optional[float]) -> str:
        return f"{value * 1000:.2f} ms" if value is not None else "n/a"

    def summary_line(self) -> str:
        name = os.path.basename(self.video)
        if self.effective_fps is None or self.container_duration_s is None:
            return f"{name}: FAIL — no duration, cannot compute the effective frame rate"
        return (
            f"{name}: {self.verdict} · {self.effective_fps:.1f} fps vs "
            f"{self.expect_fps:g} fps ({self.deviation * 100:+.1f}%) · "
            f"{self.frames_decoded_raw} frames / {self.container_duration_s:.3f} s · "
            f"dropped {self.dropped_frames} · max gap {self._ms(self.max_interval_s)}"
        )

    def detail_lines(self) -> list[str]:
        duration = (
            f"{self.container_duration_s:.3f} s"
            if self.container_duration_s is not None
            else "n/a"
        )
        effective = (
            f"{self.effective_fps:.2f}" if self.effective_fps is not None else "n/a"
        )
        lines = [
            f"  duration: {duration}"
            + (" (estimated from pts)" if self.duration_estimated else ""),
            f"  raw frames: {self.frames_decoded_raw}"
            + (f" (nominal stream rate {self.nominal_stream_fps:.2f} fps)"
               if self.nominal_stream_fps else ""),
            f"  effective fps: {effective}",
            f"  expect fps: {self.expect_fps:g} (tolerance {TOLERANCE * 100:.0f}%)",
            f"  dropped frames vs duration×expect: {self.dropped_frames}",
            f"  frame interval: median {self._ms(self.median_interval_s)}, "
            f"max {self._ms(self.max_interval_s)}",
        ]
        if self.passed:
            lines.append(
                "  verdict: PASS — frame count and duration agree with the expected rate"
            )
        else:
            lines.append(
                f"  verdict: FAIL — effective rate is off by {self.deviation * 100:+.1f}%; "
                "re-record this clip (or check that the export is the original file)"
            )
        return lines


def audit_video(
    video: str,
    expect_fps: float = 240.0,
    ffmpeg: Optional[str] = None,
    timeout: float = 600.0,
) -> ClipAudit:
    """Count frames and parse pts from one passthrough decode of `video`."""
    if not os.path.exists(video):
        raise AuditError(f"video not found: {video}")
    if expect_fps <= 0:
        raise AuditError("--expect-fps must be positive")
    executable = find_ffmpeg(ffmpeg)
    command = [
        executable,
        "-hide_banner",
        "-loglevel",
        "info",
        "-nostats",
        "-i",
        video,
        "-map",
        "0:v:0",
        "-fps_mode",
        "passthrough",
        "-vf",
        "showinfo",
        "-an",
        "-sn",
        "-dn",
        "-f",
        "null",
        "-",
    ]
    try:
        probe = subprocess.run(
            command,
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as error:
        raise AuditError(f"ffmpeg timed out after {timeout:g} s on {video}") from error
    except OSError as error:
        raise AuditError(f"could not run ffmpeg: {error}") from error

    stderr = probe.stderr or ""
    if probe.returncode != 0 and not any(
        "pts_time:" in line for line in stderr.splitlines()
    ):
        tail = "\n".join(stderr.strip().splitlines()[-8:])
        raise AuditError(f"ffmpeg could not decode {video}:\n{tail}")

    duration: Optional[float] = None
    nominal_stream_fps: Optional[float] = None
    for line in stderr.splitlines():
        stripped = line.strip()
        match = DURATION.search(stripped)
        if match and duration is None:
            duration = (
                int(match.group(1)) * 3600
                + int(match.group(2)) * 60
                + float(match.group(3))
            )
        if "Video:" in stripped and nominal_stream_fps is None:
            rate = STREAM_FPS.search(stripped)
            if rate:
                nominal_stream_fps = float(rate.group(1))

    pts: list[float] = []
    for line in stderr.splitlines():
        match = SHOWINFO_PTS.search(line)
        if match:
            try:
                pts.append(float(match.group(1)))
            except ValueError:
                continue
    if not pts:
        raise AuditError(f"no frames decoded from {video} (is there a video stream?)")

    intervals = [b - a for a, b in zip(pts, pts[1:]) if b > a]
    intervals.sort()
    median_interval = intervals[len(intervals) // 2] if intervals else None
    max_interval = intervals[-1] if intervals else None
    duration_estimated = False
    if duration is None:
        duration_estimated = True
        if median_interval is None:
            raise AuditError(f"could not determine the duration of {video}")
        duration = max(pts[-1] - pts[0] + median_interval, median_interval)

    frames = len(pts)
    effective_fps = frames / duration if duration > 0 else None
    dropped = int(round(duration * expect_fps)) - frames
    deviation = (
        (effective_fps - expect_fps) / expect_fps if effective_fps is not None else None
    )
    return ClipAudit(
        video=os.path.abspath(video),
        expect_fps=expect_fps,
        container_duration_s=duration,
        frames_decoded_raw=frames,
        effective_fps=effective_fps,
        dropped_frames=dropped,
        max_interval_s=max_interval,
        median_interval_s=median_interval,
        nominal_stream_fps=nominal_stream_fps,
        duration_estimated=duration_estimated,
        deviation=deviation,
    )


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--video", required=True, help="original .mov/.mp4 clip")
    parser.add_argument(
        "--expect-fps",
        type=float,
        default=240.0,
        help="nominal source frame rate to check against (default 240)",
    )
    parser.add_argument("--ffmpeg", default=None, help="explicit ffmpeg path")
    parser.add_argument("--json-out", default=None, help="write the audit as JSON")
    args = parser.parse_args(argv)

    try:
        audit = audit_video(args.video, args.expect_fps, args.ffmpeg)
    except AuditError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2

    print(audit.summary_line())
    for line in audit.detail_lines():
        print(line)

    if args.json_out:
        payload = asdict(audit)
        payload["verdict"] = audit.verdict
        with open(args.json_out, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2)
        print(f"wrote {args.json_out}")

    return 0 if audit.passed else 1


if __name__ == "__main__":
    sys.exit(main())

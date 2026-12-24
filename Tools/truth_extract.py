#!/usr/bin/env python3
"""Video -> `video_truth.csv` for the MFX L1 accuracy bench.

What it does
------------
1. Decodes the **source frames** of a slow-motion `.mov` onto a uniform
   ``source_fps`` grid. Modern iPhone files can be missing frames inside a
   240 fps container (the frame pts still sit on the 240 fps grid, but every
   ~10th frame is absent), so the tool reads each decoded frame's ``pts_time``
   from ``showinfo`` and asks ffmpeg to resample to a CFR grid with
   ``fps=<source_fps>``. Missing frames become duplicates, which keeps the
   downstream ``time = frame_index / source_fps`` arithmetic correct. The QA
   JSON reports the raw decoded count, the resampled count and the number of
   dropped frames. Slow-motion playback containers (30 fps container carrying
   120 fps source) still use the legacy frame-index time base.
2. Tracks the bar's tracking target frame by frame:
   - ``circle``: the 50 mm matte disc from the L1 capture protocol (subpixel
     centre from a darkness centroid plus an algebraic circle fit on the edge);
   - ``template``: normalized cross-correlation on a template patch (used for
     older footage without a dedicated target, e.g. the 2026-12-15b box).
3. Splits the trajectory into reps (rest plateau -> descent -> ascent -> rest),
   locates bottom/top with a **sub-frame** quadratic fit, and takes the
   concentric mean/peak from the first ascent.
4. Computes a reference uncertainty budget (scale, depth, uniformity, tracking,
   endpoint, SG smoothing) and writes it into the CSV and a QA JSON.

The CSV columns match `bench/accuracy_bench.py` (`truthColumns` in the
manifest), including the session-time columns the bench's pairing gate needs.

Usage
-----
```
# New capture with the 50 mm target and an in-plane 1 m scale
.venv/bin/python Tools/truth_extract.py \
  --video analysis/2026-12-20-l1-v1/tune/IMG_0001.mov \
  --source-fps 240 \
  --tracker circle --target-center 800,900 --target-radius 35 \
  --scale-points 120,300,120,815 --scale-mm 1000 \
  --offset 12.35 \
  --out bench/data/2026-12-20-l1-v1/tune/video_truth.csv \
  --qa-json bench/data/2026-12-20-l1-v1/tune/truth_qa.json

# Old 120 fps check (box template), for regression against the manual truth
.venv/bin/python Tools/truth_extract.py \
  --video analysis/2026-12-15b/IMG_9630.mov --source-fps 120 \
  --tracker template \
  --crop 400,780,220,640 --template 65,62,62,40 --template-frame 360 \
  --scale-px-per-mm 0.5128 --offset 15.40 \
  --out /tmp/old_truth.csv
```

Dependencies: `numpy` and system `ffmpeg` on PATH (no OpenCV required).
"""

from __future__ import annotations

import argparse
import csv
import io
import json
import math
import os
import re
import shutil
import subprocess
import sys
import threading
from collections import deque
from dataclasses import dataclass, field
from typing import Optional

import numpy as np


FFMPEG_CANDIDATES = (
    "ffmpeg",
    os.path.expanduser("~/.local/bin/ffmpeg"),
    "/opt/homebrew/bin/ffmpeg",
    "/usr/local/bin/ffmpeg",
)


def find_ffmpeg(explicit: Optional[str]) -> str:
    if explicit:
        return explicit
    for candidate in FFMPEG_CANDIDATES:
        found = candidate if os.path.isabs(candidate) else shutil.which(candidate)
        if found and os.path.exists(found):
            return found
    raise SystemExit("ffmpeg not found. Install it or pass --ffmpeg /path/to/ffmpeg.")


# ---------------------------------------------------------------------------
# Video decoding
# ---------------------------------------------------------------------------


def video_stream_info(ffmpeg: str, video: str) -> dict:
    """Container duration and video stream size, parsed from `ffmpeg -i`."""
    probe = subprocess.run(
        [ffmpeg, "-hide_banner", "-i", video],
        capture_output=True,
        text=True,
        check=False,
    )
    info: dict = {"raw": probe.stderr}
    for line in probe.stderr.splitlines():
        stripped = line.strip()
        if stripped.startswith("Duration:"):
            token = stripped.split("Duration:")[1].split(",")[0].strip()
            hours, minutes, seconds = token.split(":")
            info["container_duration_s"] = (
                int(hours) * 3600 + int(minutes) * 60 + float(seconds)
            )
        if "Video:" in stripped:
            for token in stripped.split(","):
                parts = token.strip().split("x")
                if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                    info["width"] = int(parts[0])
                    info["height"] = int(parts[1])
                    break
            rate = re.search(r"(\d+(?:\.\d+)?)\s*fps", stripped)
            if rate:
                info["stream_fps"] = float(rate.group(1))
    return info


SHOWINFO_PTS = re.compile(r"\bpts_time:\s*(-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?)")


class ShowInfoReader(threading.Thread):
    """Drains ffmpeg's stderr and records each frame's ``pts_time`` in order.

    ``showinfo`` logs at INFO level, so the decode must not run at
    ``-loglevel error``. Reading stderr on a background thread is essential:
    otherwise ffmpeg blocks once the 64 KiB pipe buffer is full and the frame
    pipe deadlocks.
    """

    def __init__(self, stream: io.TextIOBase) -> None:
        super().__init__(daemon=True)
        self._stream = stream
        self.pts_times: list[float] = []
        self.messages: deque[str] = deque(maxlen=200)

    def run(self) -> None:
        try:
            for line in self._stream:
                match = SHOWINFO_PTS.search(line)
                if match:
                    try:
                        self.pts_times.append(float(match.group(1)))
                    except ValueError:
                        continue
                elif line.strip():
                    self.messages.append(line.rstrip())
        except (OSError, ValueError):
            pass


def probe_frame_pts(ffmpeg: str, video: str, frames: int = 6) -> list[float]:
    """Decode the first few frames with ``showinfo`` and return their pts.

    This decides the time base before the expensive pass: a source-rate
    container has pts spacing near ``1/source_fps``; a slow-motion playback
    container has much wider spacing (e.g. 1/30 s for a 120 fps source), so
    the legacy frame-index time base must stay in effect.
    """
    command = [
        ffmpeg,
        "-hide_banner",
        "-loglevel",
        "info",
        "-nostats",
        "-i",
        video,
        "-map",
        "0:v:0",
        "-vf",
        "showinfo",
        "-frames:v",
        str(frames),
        "-an",
        "-sn",
        "-dn",
        "-f",
        "null",
        "-",
    ]
    try:
        probe = subprocess.run(
            command, capture_output=True, text=True, check=False, timeout=120
        )
    except (OSError, subprocess.TimeoutExpired):
        return []
    times: list[float] = []
    for line in probe.stderr.splitlines():
        match = SHOWINFO_PTS.search(line)
        if match:
            try:
                times.append(float(match.group(1)))
            except ValueError:
                continue
    return times


def plan_time_base(
    pts_times: list[float], source_fps: float
) -> tuple[str, Optional[float], Optional[str]]:
    """Choose between ``pts+cfr`` and the legacy frame-index time base.

    Returns ``(time_base, median_interval_s, warning)``. The warning explains
    a fallback; it is None when the pts path can be used.
    """
    if len(pts_times) < 2:
        return (
            "legacy",
            None,
            "showinfo reported no usable frame pts_time; "
            "falling back to the legacy frame-index time base",
        )
    intervals = [b - a for a, b in zip(pts_times, pts_times[1:]) if b > a]
    if not intervals:
        return (
            "legacy",
            None,
            "showinfo reported non-increasing pts; "
            "falling back to the legacy frame-index time base",
        )
    intervals.sort()
    median = intervals[len(intervals) // 2]
    nominal = 1.0 / source_fps
    if median > 1.5 * nominal:
        return (
            "legacy",
            median,
            f"container presents a frame every {median * 1000.0:.2f} ms "
            f"(~{1.0 / median:.1f} fps, source is {source_fps:g} fps): "
            "slow-motion playback container, keeping the legacy frame-index time base",
        )
    return "pts+cfr", median, None


class FrameSource:
    """Streams grayscale frames out of ffmpeg, one at a time.

    With ``sample_fps`` set the filter chain is
    ``crop,showinfo,fps=<sample_fps>,format=gray`` and the output is CFR on
    that grid, so frame *i* is at ``i / sample_fps``. ``showinfo`` sits before
    the ``fps`` filter, so ``raw_frame_count``/``pts_times`` describe the frames
    actually present in the container (after the crop). Without ``sample_fps``
    the legacy ``-vsync 0`` raw-frame stream is used.
    """

    def __init__(
        self,
        video: str,
        ffmpeg: str,
        crop: Optional[tuple[int, int, int, int]] = None,
        max_frames: Optional[int] = None,
        stream_info: Optional[dict] = None,
        sample_fps: Optional[float] = None,
    ) -> None:
        self.video = video
        self.ffmpeg = ffmpeg
        self.crop = crop
        self.index = 0
        self.sample_fps = sample_fps
        self.raw_frame_count = 0
        self.pts_times: list[float] = []
        self._reader: Optional[ShowInfoReader] = None
        self._stderr: Optional[io.TextIOBase] = None
        self._remaining = max_frames
        chain: list[str] = []
        if crop is not None:
            x, y, w, h = crop
            self.width, self.height = w, h
            chain.append(f"crop={w}:{h}:{x}:{y}")
        else:
            if not stream_info or "width" not in stream_info:
                stderr = video_stream_info(ffmpeg, video)["raw"]
                raise SystemExit(
                    "could not determine the video frame size; pass --crop.\n" + stderr[-800:]
                )
            self.width, self.height = stream_info["width"], stream_info["height"]
        if sample_fps:
            chain.extend(("showinfo", f"fps={sample_fps:g}", "format=gray"))
            command = [
                ffmpeg,
                "-hide_banner",
                "-loglevel",
                "info",
                "-nostats",
                "-i",
                video,
                "-vf",
                ",".join(chain),
                "-fps_mode",
                "cfr",
                "-f",
                "rawvideo",
                "-pix_fmt",
                "gray",
                "-",
            ]
            self.proc = subprocess.Popen(
                command, stdout=subprocess.PIPE, stderr=subprocess.PIPE
            )
            if self.proc.stderr is not None:
                self._stderr = io.TextIOWrapper(
                    self.proc.stderr, encoding="utf-8", errors="replace"
                )
                self._reader = ShowInfoReader(self._stderr)
                self._reader.start()
        else:
            chain.append("format=gray")
            self.proc = subprocess.Popen(
                [
                    ffmpeg,
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-i",
                    video,
                    "-vsync",
                    "0",
                    "-vf",
                    ",".join(chain),
                    "-f",
                    "rawvideo",
                    "-pix_fmt",
                    "gray",
                    "-",
                ],
                stdout=subprocess.PIPE,
            )

    def read(self) -> Optional[np.ndarray]:
        if self._remaining is not None and self._remaining <= 0:
            return None
        size = self.width * self.height
        buffer = self.proc.stdout.read(size)
        if buffer is None or len(buffer) < size:
            return None
        if self._remaining is not None:
            self._remaining -= 1
        self.index += 1
        return np.frombuffer(buffer, dtype=np.uint8).reshape(self.height, self.width)

    def close(self) -> None:
        try:
            if self.proc.stdout is not None:
                self.proc.stdout.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        if self._reader is not None:
            self._reader.join(timeout=5)
            if self._reader.is_alive() and self._stderr is not None:
                try:
                    self._stderr.close()
                except Exception:
                    pass
                self._reader.join(timeout=2)
            self.pts_times = list(self._reader.pts_times)
            self.raw_frame_count = len(self.pts_times)
        else:
            self.raw_frame_count = self.index

    def stderr_tail(self, lines: int = 8) -> str:
        """Last ffmpeg messages, for error reporting when decoding fails early."""
        if self._reader is None:
            return ""
        return "\n".join(list(self._reader.messages)[-lines:])


# ---------------------------------------------------------------------------
# Tracking
# ---------------------------------------------------------------------------


@dataclass
class TrackSample:
    frame: int
    t_video: float
    x: float
    y: float
    quality: float = 1.0


class Tracker:
    def track(self, frame: np.ndarray, index: int, t_video: float) -> TrackSample:
        raise NotImplementedError


def _integral(image: np.ndarray) -> np.ndarray:
    out = np.zeros((image.shape[0] + 1, image.shape[1] + 1), dtype=np.float64)
    out[1:, 1:] = np.cumsum(np.cumsum(image, axis=0), axis=1)
    return out


def _window_sum(integral: np.ndarray, height: int, width: int) -> np.ndarray:
    return (
        integral[height:, width:]
        - integral[:-height, width:]
        - integral[height:, :-width]
        + integral[:-height, :-width]
    )


class TemplateTracker(Tracker):
    """Normalized cross-correlation of a template patch, subpixel by parabola.

    The NCC map is computed over the whole decoded frame (the caller crops to a
    narrow band), and the peak is searched around the previous position. This is
    the same method that produced the 2026-12-15b manual truth; limiting the
    correlation itself to a small window distorted the map whenever the patch
    sat on the window edge.
    """

    def __init__(
        self,
        template: np.ndarray,
        origin: tuple[float, float],
        search_radius: int = 28,
    ) -> None:
        self.template = template.astype(np.float64)
        self.template0 = self.template - self.template.mean()
        self.template_energy = float((self.template0 ** 2).sum())
        self.center = origin
        self.search_radius = search_radius
        # Adaptive template (the method the 2026-12-15b manual truth used):
        # blend the matched patch into the template when the match is confident,
        # so motion blur and slight perspective changes do not make the NCC
        # lock onto a neighbouring edge during the fastest frames.
        self.adaptive = True
        self.adapt_quality = 0.55
        self.adapt_weight = 0.3

    def _ncc(self, frame: np.ndarray) -> np.ndarray:
        h, w = self.template.shape
        image = frame.astype(np.float64)
        height, width = image.shape
        nh, nw = height + h - 1, width + w - 1
        fh, fw = 1 << (nh - 1).bit_length(), 1 << (nw - 1).bit_length()
        spectrum = np.fft.rfft2(image, (fh, fw))
        flipped = np.fft.rfft2(self.template0[::-1, ::-1], (fh, fw))
        cross = np.fft.irfft2(spectrum * flipped, (fh, fw))
        numerator = cross[h - 1 : height, w - 1 : width]
        sums = _window_sum(_integral(image), h, w)
        squares = _window_sum(_integral(image ** 2), h, w)
        n = float(h * w)
        variance = squares - sums * sums / n
        return numerator / np.sqrt(np.maximum(variance, 1e-6) * self.template_energy)

    def track(self, frame: np.ndarray, index: int, t_video: float) -> TrackSample:
        h, w = self.template.shape
        ncc = self._ncc(frame)
        cx, cy = self.center
        radius = self.search_radius
        ry0 = max(0, int(math.floor(cy - radius - h / 2)))
        ry1 = min(ncc.shape[0], int(math.ceil(cy + radius - h / 2)) + 1)
        rx0 = max(0, int(math.floor(cx - radius - w / 2)))
        rx1 = min(ncc.shape[1], int(math.ceil(cx + radius - w / 2)) + 1)
        if ry1 <= ry0 or rx1 <= rx0:
            return TrackSample(index, t_video, cx, cy, 0.0)
        sub = ncc[ry0:ry1, rx0:rx1]
        peak = np.unravel_index(int(np.argmax(sub)), sub.shape)
        quality = float(sub[peak])

        oy = ox = 0.0
        if 0 < peak[0] < sub.shape[0] - 1:
            d2 = sub[peak[0] + 1, peak[1]] - 2 * sub[peak] + sub[peak[0] - 1, peak[1]]
            if abs(d2) > 1e-9:
                oy = 0.5 * (sub[peak[0] - 1, peak[1]] - sub[peak[0] + 1, peak[1]]) / d2
        if 0 < peak[1] < sub.shape[1] - 1:
            d2 = sub[peak[0], peak[1] + 1] - 2 * sub[peak] + sub[peak[0], peak[1] - 1]
            if abs(d2) > 1e-9:
                ox = 0.5 * (sub[peak[0], peak[1] - 1] - sub[peak[0], peak[1] + 1]) / d2
        oy = float(np.clip(oy, -0.5, 0.5))
        ox = float(np.clip(ox, -0.5, 0.5))
        new_x = rx0 + peak[1] + ox + w / 2
        new_y = ry0 + peak[0] + oy + h / 2
        if self.adaptive and quality >= self.adapt_quality:
            top = ry0 + peak[0]
            left = rx0 + peak[1]
            patch = frame[top : top + h, left : left + w].astype(np.float64)
            if patch.shape == self.template.shape:
                self.template = (
                    (1.0 - self.adapt_weight) * self.template
                    + self.adapt_weight * patch
                )
                self.template0 = self.template - self.template.mean()
                self.template_energy = float((self.template0 ** 2).sum())
        self.center = (new_x, new_y)
        return TrackSample(index, t_video, new_x, new_y, quality)


class CircleTracker(Tracker):
    """Dark circular target on a light card: centroid + subpixel circle fit."""

    def __init__(
        self,
        center: tuple[float, float],
        radius: float,
        search_radius: float = 40.0,
        dark_is_target: bool = True,
    ) -> None:
        self.center = center
        self.radius = radius
        self.search_radius = search_radius
        self.dark_is_target = dark_is_target

    def track(self, frame: np.ndarray, index: int, t_video: float) -> TrackSample:
        cx, cy = self.center
        reach = int(math.ceil(self.search_radius + self.radius))
        x0 = max(0, int(round(cx)) - reach)
        x1 = min(frame.shape[1], int(round(cx)) + reach + 1)
        y0 = max(0, int(round(cy)) - reach)
        y1 = min(frame.shape[0], int(round(cy)) + reach + 1)
        if x1 - x0 < 16 or y1 - y0 < 16:
            return TrackSample(index, t_video, cx, cy, 0.0)
        patch = frame[y0:y1, x0:x1].astype(np.float64)
        if not self.dark_is_target:
            patch = 255.0 - patch

        low, high = float(patch.min()), float(patch.max())
        if high - low < 12:  # flat window: the target is not there
            return TrackSample(index, t_video, cx, cy, 0.0)
        threshold = 0.5 * (low + high)
        ys, xs = np.mgrid[y0:y1, x0:x1]
        mask = (xs - cx) ** 2 + (ys - cy) ** 2 <= (self.search_radius + self.radius) ** 2
        selection = self._select_blob(patch, threshold, mask, xs, ys, cx, cy)
        if selection is None:
            return TrackSample(index, t_video, cx, cy, 0.0)
        coarse, blob = selection

        fitted, radius, quality = self._fit_circle(patch, blob, x0, y0, coarse[0], coarse[1])
        if fitted is not None and 0.5 * self.radius <= radius <= 2.2 * self.radius:
            center = fitted
        else:
            center = coarse
        self.center = center
        return TrackSample(index, t_video, center[0], center[1], quality)

    def _select_blob(
        self,
        patch: np.ndarray,
        threshold: float,
        mask: np.ndarray,
        xs: np.ndarray,
        ys: np.ndarray,
        cx: float,
        cy: float,
    ) -> Optional[tuple[float, float]]:
        """Pick the dark blob that looks like the disc.

        The sensor box sits next to the bar, plates and a person, all of which
        are dark too. A plain darkness-weighted centroid merges them and biases
        the target (a synthetic test with a dark stripe 30 px below the disc was
        pulled 8 px off). Connected components make the choice explicit: prefer
        the blob whose area matches the expected disc and whose centre is
        closest to the prediction.
        """
        dark = (patch < threshold) & mask
        if not dark.any():
            return None
        height, width = dark.shape
        labels = np.zeros(dark.shape, dtype=np.int32)
        expected_area = math.pi * self.radius * self.radius
        best_score = float("inf")
        best_center: Optional[tuple[float, float]] = None
        best_mask: Optional[np.ndarray] = None
        current = 0
        for start_y, start_x in zip(*np.nonzero(dark)):
            if labels[start_y, start_x] != 0:
                continue
            current += 1
            stack = [(int(start_y), int(start_x))]
            labels[start_y, start_x] = current
            pixels_y: list[int] = []
            pixels_x: list[int] = []
            while stack:
                y, x = stack.pop()
                pixels_y.append(y)
                pixels_x.append(x)
                for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                    ny, nx = y + dy, x + dx
                    if (
                        0 <= ny < height
                        and 0 <= nx < width
                        and dark[ny, nx]
                        and labels[ny, nx] == 0
                    ):
                        labels[ny, nx] = current
                        stack.append((ny, nx))
            area = len(pixels_y)
            if area < 20:
                continue
            center_x = float(np.mean([xs[p_y, p_x] for p_y, p_x in zip(pixels_y, pixels_x)]))
            center_y = float(np.mean([ys[p_y, p_x] for p_y, p_x in zip(pixels_y, pixels_x)]))
            distance = math.hypot(center_x - cx, center_y - cy)
            score = abs(area - expected_area) / expected_area + distance / max(self.search_radius, 1.0)
            if score < best_score:
                best_score = score
                best_center = (center_x, center_y)
                best_mask = labels == current
        if best_center is None or best_mask is None:
            return None
        return best_center, best_mask


    def _fit_circle(
        self,
        patch: np.ndarray,
        blob: np.ndarray,
        x0: int,
        y0: int,
        cx: float,
        cy: float,
    ) -> tuple[Optional[tuple[float, float]], float, float]:
        """Algebraic circle fit on the blob's boundary pixels (subpixel centre).

        Fitting on an annulus around the coarse centre let the neighbouring dark
        bar pull the centre a few pixels down in the synthetic test; the blob
        boundary only contains the disc.
        """
        if blob.shape != patch.shape:
            return None, 0.0, 0.0
        inside = blob
        eroded = (
            inside[1:-1, 1:-1]
            & inside[:-2, 1:-1]
            & inside[2:, 1:-1]
            & inside[1:-1, :-2]
            & inside[1:-1, 2:]
        )
        boundary = inside.copy()
        boundary[1:-1, 1:-1] = inside[1:-1, 1:-1] & ~eroded
        ys, xs = np.nonzero(boundary)
        if len(xs) < 12:
            return None, 0.0, 0.0
        ex = xs.astype(np.float64) + x0
        ey = ys.astype(np.float64) + y0
        design = np.column_stack((ex, ey, np.ones_like(ex)))
        target = -(ex * ex + ey * ey)
        try:
            solution, *_ = np.linalg.lstsq(design, target, rcond=None)
        except np.linalg.LinAlgError:
            return None, 0.0, 0.0
        d, e, f = solution
        fx = -d / 2.0
        fy = -e / 2.0
        squared = fx * fx + fy * fy - f
        if squared <= 0:
            return None, 0.0, 0.0
        radius = math.sqrt(float(squared))
        residual = np.abs(np.hypot(ex - fx, ey - fy) - radius)
        spread = float(np.mean(residual))
        quality = max(0.0, 1.0 - spread / max(radius, 1.0))
        return (float(fx), float(fy)), radius, quality


# ---------------------------------------------------------------------------
# Scale calibration
# ---------------------------------------------------------------------------


@dataclass
class Scale:
    px_per_mm: float
    source: str
    u_edge_px: float = 0.25
    span_px: Optional[float] = None
    depth_delta_mm: float = 0.0
    camera_distance_mm: float = 0.0
    uniformity_px_per_mm: list[float] = field(default_factory=list)

    @property
    def mm_per_px(self) -> float:
        return 1.0 / self.px_per_mm

    def relative_uncertainty(self) -> tuple[float, dict[str, float]]:
        terms: dict[str, float] = {}
        if self.span_px:
            terms["scale"] = math.sqrt(2.0) * self.u_edge_px / self.span_px
        if self.camera_distance_mm > 0 and self.depth_delta_mm:
            terms["depth"] = abs(self.depth_delta_mm) / self.camera_distance_mm
        if len(self.uniformity_px_per_mm) >= 2:
            values = np.array(self.uniformity_px_per_mm, dtype=np.float64)
            terms["uniformity"] = float((values.max() - values.min()) / values.mean())
        return math.sqrt(sum(value * value for value in terms.values())), terms


# ---------------------------------------------------------------------------
# Signal analysis
# ---------------------------------------------------------------------------


def savitzky_golay_coefficients(window: int, order: int, derivative: int = 0) -> np.ndarray:
    """SG coefficients for the centre point (no scipy dependency)."""
    if window % 2 == 0 or window <= order:
        raise ValueError("SG window must be odd and larger than the polynomial order")
    half = window // 2
    x = np.arange(-half, half + 1, dtype=np.float64)
    design = np.vander(x, order + 1, increasing=True)
    pseudo_inverse = np.linalg.pinv(design.T @ design) @ design.T
    return pseudo_inverse[derivative] * math.factorial(derivative)


def sg_derivative(values: np.ndarray, dt: float, window: int, order: int = 2) -> np.ndarray:
    coefficients = savitzky_golay_coefficients(window, order, derivative=1)
    half = window // 2
    padded = np.pad(values, (half, half), mode="edge")
    out = np.empty_like(values)
    for index in range(len(values)):
        out[index] = float(np.dot(coefficients, padded[index : index + window]))
    return out / dt


def moving_average(values: np.ndarray, window: int) -> np.ndarray:
    if window <= 1:
        return values.copy()
    kernel = np.ones(window, dtype=np.float64) / window
    half = window // 2
    padded = np.pad(values, (half, half), mode="edge")
    return np.convolve(padded, kernel, mode="valid")[: len(values)]


@dataclass
class Endpoint:
    frame: int
    time: float
    position_mm: float
    u_time: float
    u_position_mm: float


def subframe_extremum(
    values: np.ndarray,
    times: np.ndarray,
    index: int,
    half: int,
    want_minimum: bool,
) -> Endpoint:
    """Quadratic vertex around a sample extremum (sub-frame time and position)."""
    lo = max(0, index - half)
    hi = min(len(values), index + half + 1)
    if hi - lo < 3:
        return Endpoint(index, float(times[index]), float(values[index]), 0.0, 0.0)
    local_t = times[lo:hi] - times[index]
    local_y = values[lo:hi]
    design = np.vander(local_t, 3, increasing=True)
    coefficients, *_ = np.linalg.lstsq(design, local_y, rcond=None)
    a, b, c = coefficients
    curvature_sign = np.sign(c)
    if (want_minimum and curvature_sign <= 0) or ((not want_minimum) and curvature_sign >= 0):
        return Endpoint(index, float(times[index]), float(values[index]), 0.0, 0.0)
    vertex_t = -b / (2.0 * c)
    vertex_t = float(np.clip(vertex_t, local_t[0], local_t[-1]))
    vertex_y = a + b * vertex_t + c * vertex_t * vertex_t
    residuals = local_y - (a + b * local_t + c * local_t * local_t)
    sigma = float(np.std(residuals, ddof=1)) if len(residuals) > 2 else 0.0
    curvature = abs(2.0 * c)
    if curvature > 1e-9:
        u_y = sigma / math.sqrt(max(len(local_y), 1)) * 1.5
        u_t = sigma / (math.sqrt(max(len(local_y), 1)) * curvature) * 1.5
    else:
        u_y = sigma
        u_t = 0.0
    dt = float(np.median(np.diff(times))) if len(times) > 1 else 0.0
    if dt > 0:
        u_t = min(max(u_t, 0.1 * dt), 2.0 * dt)
    frame = int(round(index + vertex_t / dt)) if dt > 0 else index
    return Endpoint(
        frame=frame,
        time=float(times[index] + vertex_t),
        position_mm=float(vertex_y),
        u_time=float(u_t),
        u_position_mm=float(u_y),
    )


@dataclass
class RepSegment:
    bottom_frame: int
    top_frame: int
    bottom: Endpoint
    top: Endpoint
    distance_m: float
    mean_velocity: float
    peak_velocity: float
    peak_frame: int
    peak_window_frames: int
    ascent_seconds: float
    notes: str = ""


def detect_rest_runs(
    velocity: np.ndarray,
    acceleration: np.ndarray,
    dt: float,
    v_rest: float,
    a_rest: float,
    min_rest_seconds: float,
) -> list[tuple[int, int]]:
    quiet = (np.abs(velocity) <= v_rest) & (np.abs(acceleration) <= a_rest)
    runs: list[tuple[int, int]] = []
    start: Optional[int] = None
    for index, is_quiet in enumerate(quiet):
        if is_quiet and start is None:
            start = index
        elif not is_quiet and start is not None:
            if (index - start) * dt >= min_rest_seconds:
                runs.append((start, index - 1))
            start = None
    if start is not None and (len(quiet) - start) * dt >= min_rest_seconds:
        runs.append((start, len(quiet) - 1))
    return runs


def first_peak_after(
    position_mm: np.ndarray,
    start: int,
    end: int,
    valley: int,
    fraction: float = 0.8,
) -> int:
    """First local maximum after the bottom that reaches `fraction` of the rise.

    A fast ascent often overshoots the standing height and settles back; the
    protocol (and the engine's `summit` rule) ends the concentric phase at the
    first peak, not at the global maximum. Without this the top time can be
    several tenths of a second late.

    The comparison is strict on both sides. A CFR resample of a clip with
    missing frames duplicates the previous frame in the gap; treating a
    plateau (``p[i] == p[i + 1]``) as a peak ended the ascent at ~80% of the
    rise and biased the amplitude low by ~18%. A true plateau at the top is
    still found by the global-maximum fallback.
    """
    window = position_mm[start : end + 1]
    lowest = float(position_mm[valley])
    highest = float(window.max())
    rise = highest - lowest
    if rise <= 0:
        return valley
    for index in range(valley + 1, end):
        if position_mm[index] <= position_mm[index - 1]:
            continue
        if index + 1 <= end and position_mm[index] <= position_mm[index + 1]:
            continue
        if position_mm[index] - lowest >= fraction * rise:
            return index
    # No strict peak (a flat top, or the top frame fell into a gap and was
    # duplicated): take the first maximum of the ascent, not of the whole
    # window - the window starts at the standing top before the descent.
    ascent = position_mm[valley + 1 : end + 1]
    return valley + 1 + int(np.argmax(ascent))


def turnaround_valley(
    position_mm: np.ndarray,
    velocity_mm_s: np.ndarray,
    start: int,
    end: int,
    velocity_gate_mm_s: float,
) -> int:
    """Index of the lowest point between the descent and the ascent.

    Uses the velocity sign change (the physical turnaround) and then takes the
    minimum position between the last negative sample and the first positive
    one, so a one-pixel tracker offset at rest cannot move the bottom to the
    end of the movement window.
    """
    last_negative = None
    for index in range(start + 1, end):
        if velocity_mm_s[index] < -velocity_gate_mm_s:
            last_negative = index
    if last_negative is None:
        return int(np.argmin(position_mm[start : end + 1])) + start
    first_positive = None
    for index in range(last_negative, end):
        if velocity_mm_s[index] > velocity_gate_mm_s:
            first_positive = index
            break
    if first_positive is None:
        return int(np.argmin(position_mm[start : end + 1])) + start
    segment = position_mm[last_negative : first_positive + 1]
    return last_negative + int(np.argmin(segment))


def find_movements(
    position_mm: np.ndarray,
    velocity_mm_s: np.ndarray,
    acceleration_mm_s2: np.ndarray,
    dt: float,
    args: argparse.Namespace,
) -> list[tuple[int, int, int]]:
    """Returns (valley, summit, movement_start) for each rest-to-rest movement."""
    rests = detect_rest_runs(
        velocity_mm_s,
        acceleration_mm_s2,
        dt,
        args.v_rest * 1000.0,
        args.a_rest * 1000.0,
        args.min_rest,
    )
    movements: list[tuple[int, int, int]] = []
    for (_, rest_end), (next_start, _) in zip(rests, rests[1:]):
        start = rest_end + 1
        end = next_start - 1
        if end - start < args.min_move_frames:
            continue
        # Bottom = the turnaround at the end of the descent, not simply the
        # global minimum: with a resting tracker offset the last resting sample
        # can be a pixel lower than the true bottom, which made the global
        # minimum land after the ascent.
        valley = turnaround_valley(position_mm, velocity_mm_s, start, end, args.v_rest * 1000.0)
        summit = first_peak_after(position_mm, start, end, valley)
        if summit <= valley:
            continue
        movements.append((valley, summit, start))
    return movements


def peak_in_ascent(
    velocity_mm_s: np.ndarray,
    bottom_time: float,
    top_time: float,
    times: np.ndarray,
) -> tuple[float, int]:
    mask = (times >= bottom_time - 1e-9) & (times <= top_time + 1e-9)
    if not mask.any():
        index = int(np.argmin(np.abs(times - bottom_time)))
        return float(velocity_mm_s[index]), index
    indices = np.flatnonzero(mask)
    local = velocity_mm_s[indices]
    best = int(np.argmax(local))
    if 0 < best < len(local) - 1:
        y0, y1, y2 = local[best - 1], local[best], local[best + 1]
        denominator = y0 - 2 * y1 + y2
        if abs(denominator) > 1e-12:
            offset = float(np.clip(0.5 * (y0 - y2) / denominator, -0.5, 0.5))
            peak = y1 - 0.25 * (y0 - y2) * offset
            return float(peak), int(indices[best])
    return float(local[best]), int(indices[best])


def platform_endpoint(
    position_mm: np.ndarray,
    velocity_mm_s: np.ndarray,
    times: np.ndarray,
    index: int,
    value_mm: float,
    tol_mm: float,
    v_limit_mm_s: float,
) -> Endpoint:
    """Mean position/time over the local plateau around an extremum.

    Kept for comparing against reference data produced with a "platform"
    convention (the 2026-12-15b manual truth). The L1 protocol uses the
    sub-frame extremum instead, so `--endpoint extremum` is the default.
    """
    low = index
    while low > 0 and abs(position_mm[low - 1] - value_mm) <= tol_mm and abs(velocity_mm_s[low - 1]) <= v_limit_mm_s:
        low -= 1
    high = index
    while high < len(position_mm) - 1 and abs(position_mm[high + 1] - value_mm) <= tol_mm and abs(velocity_mm_s[high + 1]) <= v_limit_mm_s:
        high += 1
    if high <= low:
        return Endpoint(index, float(times[index]), float(value_mm), 0.0, 0.0)
    window_t = times[low : high + 1]
    window_y = position_mm[low : high + 1]
    u_time = float(np.std(window_t)) if len(window_t) > 1 else 0.0
    u_position = float(np.std(window_y)) if len(window_y) > 1 else 0.0
    return Endpoint(
        frame=(low + high) // 2,
        time=float(window_t.mean()),
        position_mm=float(window_y.mean()),
        u_time=max(u_time, 0.5 * float(np.median(np.diff(times)))),
        u_position_mm=max(u_position, 0.05),
    )


def crossing_endpoint(
    times: np.ndarray,
    position_mm: np.ndarray,
    start: int,
    end: int,
    want_minimum: bool,
    dt: float,
    threshold_mm: float,
) -> Optional[Endpoint]:
    """Sub-frame turnaround from a change in the frame-to-frame displacement.

    Using the raw position difference instead of a smoothed velocity avoids the
    SG smoothing lag, which made the top of a fast rep land ~6 frames late in
    the synthetic end-to-end test. `threshold_mm` is the tracking noise floor:
    only frames moving faster than that count as motion, so a resting plateau
    cannot trigger a crossing.
    """
    start = max(1, start)
    end = min(len(position_mm) - 2, end)
    deltas = position_mm[1:] - position_mm[:-1]  # deltas[i] = p[i+1]-p[i]
    last_moving = None
    for index in range(start, end + 1):
        delta = deltas[index]
        if want_minimum:
            if delta < -threshold_mm:
                last_moving = index
        else:
            if delta > threshold_mm:
                last_moving = index
    if last_moving is None:
        return None
    # Interpolate the sign change between the last moving frame and the first
    # frame after it that moves the other way.
    index = last_moving
    for candidate in range(last_moving + 1, min(end + 1, last_moving + 6)):
        first = deltas[candidate - 1]
        second = deltas[candidate]
        if (want_minimum and second >= 0) or ((not want_minimum) and second <= 0):
            denominator = first - second
            fraction = float(first / denominator) if denominator != 0 else 1.0
            fraction = min(max(fraction, 0.0), 1.0)
            time = float(times[candidate - 1] + fraction * (times[candidate] - times[candidate - 1]))
            position = float(
                position_mm[candidate - 1]
                + fraction * (position_mm[candidate] - position_mm[candidate - 1])
            )
            u_time = 0.5 * dt
            u_position = max(0.05, threshold_mm * 0.5)
            return Endpoint(
                frame=candidate,
                time=time,
                position_mm=position,
                u_time=u_time,
                u_position_mm=u_position,
            )
        index = candidate
    # No sign change inside the window: fall back to the last moving frame.
    time = float(times[index])
    return Endpoint(
        frame=index,
        time=time,
        position_mm=float(position_mm[index]),
        u_time=0.5 * dt,
        u_position_mm=max(0.05, threshold_mm * 0.5),
    )


def measure_rep(
    times: np.ndarray,
    position_mm: np.ndarray,
    velocity_mm_s: np.ndarray,
    valley: int,
    summit: int,
    dt: float,
    args: argparse.Namespace,
) -> RepSegment:
    if args.endpoint == "platform":
        bottom = platform_endpoint(
            position_mm, velocity_mm_s, times, valley, float(position_mm[valley]),
            args.platform_tol_mm, args.platform_v * 1000.0,
        )
        top = platform_endpoint(
            position_mm, velocity_mm_s, times, summit, float(position_mm[summit]),
            args.platform_tol_mm, args.platform_v * 1000.0,
        )
    else:
        threshold = max(0.01, args.endpoint_noise_mm)
        bottom = crossing_endpoint(
            times, position_mm, valley - 2, summit, True, dt, threshold
        ) or subframe_extremum(
            position_mm, times, valley, args.fit_half, want_minimum=True
        )
        window = position_mm[valley : len(position_mm) - 1]
        argmax_index = int(np.argmax(window)) + valley
        overshoot_mm = float(position_mm[argmax_index] - position_mm[summit])
        if overshoot_mm > 2.0 and argmax_index > summit:
            # Overshoot: the protocol's first peak ends the ascent. Its timing
            # is only as good as the frame grid, so say so in the budget.
            top = Endpoint(
                frame=summit,
                time=float(times[summit]),
                position_mm=float(position_mm[summit]),
                u_time=1.0 * dt,
                u_position_mm=max(0.05, threshold),
            )
        else:
            top = crossing_endpoint(
                times, position_mm, valley + 1, len(times) - 2, False, dt, threshold
            ) or subframe_extremum(
                position_mm, times, argmax_index, args.fit_half, want_minimum=False
            )
    distance_mm = top.position_mm - bottom.position_mm
    ascent = max(top.time - bottom.time, 1e-6)
    peak_mm_s, peak_index = peak_in_ascent(velocity_mm_s, bottom.time, top.time, times)
    return RepSegment(
        bottom_frame=bottom.frame,
        top_frame=top.frame,
        bottom=bottom,
        top=top,
        distance_m=distance_mm / 1000.0,
        mean_velocity=distance_mm / ascent / 1000.0,
        peak_velocity=peak_mm_s / 1000.0,
        peak_frame=peak_index,
        peak_window_frames=args.sg_window,
        ascent_seconds=ascent,
    )


# ---------------------------------------------------------------------------
# Uncertainty budget
# ---------------------------------------------------------------------------


@dataclass
class Budget:
    amplitude_mm: float
    mean_mps: float
    peak_mps: float
    terms: dict[str, dict[str, float]]


def compute_budget(
    rep: RepSegment,
    scale: Scale,
    static_sigma_px: float,
    peak_sensitivity_mps: float,
    dt: float,
    args: argparse.Namespace,
) -> Budget:
    mm_per_px = scale.mm_per_px
    relative_scale, scale_terms = scale.relative_uncertainty()
    distance_mm = rep.distance_m * 1000.0
    mean_mm_s = rep.mean_velocity * 1000.0
    peak_mm_s = rep.peak_velocity * 1000.0

    amp_track = static_sigma_px * mm_per_px * math.sqrt(2.0)
    amp_end = math.sqrt(rep.bottom.u_position_mm ** 2 + rep.top.u_position_mm ** 2)
    amp_terms = {
        "scale": relative_scale * distance_mm,
        "depth": scale_terms.get("depth", 0.0) * distance_mm,
        "uniformity": scale_terms.get("uniformity", 0.0) * distance_mm,
        "tracking": amp_track,
        "endpoint": amp_end,
    }
    amp_total = math.sqrt(sum(value * value for value in amp_terms.values()))

    u_time = math.sqrt(rep.bottom.u_time ** 2 + rep.top.u_time ** 2)
    mean_terms = {
        "scale": relative_scale * mean_mm_s,
        "tracking": amp_track / rep.ascent_seconds,
        "time": mean_mm_s * u_time / rep.ascent_seconds,
    }
    mean_total = math.sqrt(sum(value * value for value in mean_terms.values()))

    track_peak = static_sigma_px * mm_per_px * 2.0 / (args.sg_window * dt)
    peak_terms = {
        "smoothing": peak_sensitivity_mps * 1000.0,
        "tracking": track_peak,
        "scale": relative_scale * peak_mm_s,
    }
    peak_total = math.sqrt(sum(value * value for value in peak_terms.values()))

    return Budget(
        amplitude_mm=amp_total,
        mean_mps=mean_total / 1000.0,
        peak_mps=peak_total / 1000.0,
        terms={
            "amplitude": {**amp_terms, "combined": amp_total},
            "mean": {**mean_terms, "combined": mean_total},
            "peak": {**peak_terms, "combined": peak_total},
        },
    )


# ---------------------------------------------------------------------------
# CLI helpers
# ---------------------------------------------------------------------------


def parse_numbers(value: str, count: int, name: str) -> tuple[float, ...]:
    parts = [float(part) for part in value.replace(":", ",").split(",") if part.strip()]
    if len(parts) != count:
        raise SystemExit(f"{name} needs {count} comma-separated numbers, got {value!r}")
    return tuple(parts)


def build_tracker(args: argparse.Namespace) -> Tracker:
    if args.tracker == "circle":
        if args.target_center is None or args.target_radius is None:
            raise SystemExit("--tracker circle needs --target-center x,y and --target-radius px")
        cx, cy = parse_numbers(args.target_center, 2, "--target-center")
        return CircleTracker((cx, cy), float(args.target_radius), args.search)
    if args.template is None:
        raise SystemExit("--tracker template needs --template x,y,w,h")
    return TemplateTrackerForArgs(args)


class TemplateTrackerForArgs(Tracker):
    """Builds the template patch lazily from the requested template frame."""

    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.inner: Optional[TemplateTracker] = None
        tx, ty, tw, th = (int(part) for part in args.template.replace(":", ",").split(","))
        self.box = (tx, ty, tw, th)
        self.origin = (tx + tw / 2, ty + th / 2)

    def prepare(self, frame: np.ndarray) -> None:
        tx, ty, tw, th = self.box
        patch = frame[ty : ty + th, tx : tx + tw]
        self.inner = TemplateTracker(patch, self.origin, self.args.search)

    def track(self, frame: np.ndarray, index: int, t_video: float) -> TrackSample:
        if self.inner is None:
            self.prepare(frame)
        assert self.inner is not None
        return self.inner.track(frame, index, t_video)


def extract_template_frame(
    args: argparse.Namespace,
    ffmpeg: str,
    crop,
    stream_info: dict,
    sample_fps: Optional[float] = None,
) -> np.ndarray:
    """Second pass: decode only up to --template-frame and return that frame."""
    source = FrameSource(
        args.video,
        ffmpeg,
        crop=crop,
        max_frames=args.template_frame + 1,
        stream_info=stream_info,
        sample_fps=sample_fps,
    )
    frame = source.read()
    while frame is not None and source.index - 1 < args.template_frame:
        frame = source.read()
    source.close()
    if frame is None:
        raise SystemExit("could not read --template-frame")
    return frame


def build_tracker_for_source(
    args: argparse.Namespace,
    ffmpeg: str,
    crop,
    stream_info: dict,
    sample_fps: Optional[float],
) -> Tracker:
    """Build a tracker whose template frame (if any) comes from the same grid."""
    if args.tracker == "template" and args.template_frame > 0:
        template_frame = extract_template_frame(args, ffmpeg, crop, stream_info, sample_fps)
        tracker = TemplateTrackerForArgs(args)
        tracker.prepare(template_frame)
        return tracker
    return build_tracker(args)


def track_source(
    args: argparse.Namespace,
    ffmpeg: str,
    crop,
    stream_info: dict,
    sample_fps: Optional[float],
    dt: float,
) -> tuple[list[TrackSample], FrameSource]:
    """Decode and track one pass; returns samples and the closed source."""
    tracker = build_tracker_for_source(args, ffmpeg, crop, stream_info, sample_fps)
    source = FrameSource(
        args.video,
        ffmpeg,
        crop=crop,
        max_frames=args.max_frames,
        stream_info=stream_info,
        sample_fps=sample_fps,
    )
    samples: list[TrackSample] = []
    frame = source.read()
    frame_index = 0
    while frame is not None:
        samples.append(tracker.track(frame, frame_index, frame_index * dt))
        frame_index += 1
        frame = source.read()
    source.close()
    return samples, source


# ---------------------------------------------------------------------------
# Main pipeline
# ---------------------------------------------------------------------------


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--video", required=True)
    parser.add_argument("--ffmpeg", default=None)
    parser.add_argument(
        "--source-fps",
        type=float,
        required=True,
        help="native source frame rate (240 for the L1 protocol; 120 for old checks)",
    )
    parser.add_argument("--crop", default=None, help="x,y,w,h decode crop")
    parser.add_argument("--tracker", choices=("circle", "template"), default="circle")
    parser.add_argument("--target-center", default=None, help="initial circle centre x,y")
    parser.add_argument("--target-radius", type=float, default=None, help="target radius in px")
    parser.add_argument("--template", default=None, help="x,y,w,h template patch (template tracker)")
    parser.add_argument("--template-frame", type=int, default=0)
    parser.add_argument("--search", type=int, default=30, help="search radius in px")
    parser.add_argument("--scale-px-per-mm", type=float, default=None)
    parser.add_argument("--scale-points", default=None, help="x1,y1,x2,y2 on a static frame")
    parser.add_argument("--scale-mm", type=float, default=None)
    parser.add_argument("--scale-edge-px", type=float, default=0.25)
    parser.add_argument("--depth-delta-mm", type=float, default=0.0)
    parser.add_argument("--camera-distance-mm", type=float, default=0.0)
    parser.add_argument("--uniformity", default=None, help="px/mm at top,mid,bottom")
    parser.add_argument("--offset", type=float, default=0.0, help="session_time = video_time + offset")
    parser.add_argument("--sg-window", type=int, default=13)
    parser.add_argument("--sg-order", type=int, default=2)
    parser.add_argument("--fit-half", type=int, default=3)
    parser.add_argument("--endpoint", choices=("extremum", "platform"), default="extremum")
    parser.add_argument(
        "--endpoint-noise-mm", type=float, default=0.15,
        help="frame-to-frame displacement below this is treated as tracking noise for endpoint detection",
    )
    parser.add_argument("--platform-tol-mm", type=float, default=0.5)
    parser.add_argument("--platform-v", type=float, default=0.05, help="m/s plateau velocity limit")
    parser.add_argument("--v-rest", type=float, default=0.06, help="m/s rest gate")
    parser.add_argument("--a-rest", type=float, default=0.6, help="m/s^2 rest gate")
    parser.add_argument("--min-rest", type=float, default=0.6, help="s shortest rest plateau")
    parser.add_argument("--min-move-frames", type=int, default=20)
    parser.add_argument("--min-distance", type=float, default=0.10, help="m, drop smaller movements")
    parser.add_argument("--min-peak", type=float, default=0.12, help="m/s, drop weaker movements")
    parser.add_argument("--exclude", default=None, help="detected rep indices to drop (1-based, comma list)")
    parser.add_argument("--windows", default=None, help='manual rep windows "bottom:top;..."')
    parser.add_argument("--windows-are-session", action="store_true", help="--windows are session times, not video times")
    parser.add_argument("--max-frames", type=int, default=None)
    parser.add_argument("--out", required=True)
    parser.add_argument("--qa-json", default=None)
    parser.add_argument("--track-csv", default=None)
    args = parser.parse_args(argv)

    if args.sg_window % 2 == 0:
        raise SystemExit("--sg-window must be odd")
    ffmpeg = find_ffmpeg(args.ffmpeg)
    crop = tuple(int(part) for part in args.crop.replace(":", ",").split(",")) if args.crop else None
    if crop is not None and len(crop) != 4:
        raise SystemExit("--crop needs x,y,w,h")
    dt = 1.0 / args.source_fps
    stream_info = video_stream_info(ffmpeg, args.video)
    container_duration = stream_info.get("container_duration_s")

    time_base_notes: list[str] = []
    probe_pts = probe_frame_pts(ffmpeg, args.video)
    time_base, _probe_interval, time_base_warning = plan_time_base(probe_pts, args.source_fps)
    if time_base_warning:
        time_base_notes.append(time_base_warning)

    sample_fps = args.source_fps if time_base == "pts+cfr" else None
    samples, source = track_source(args, ffmpeg, crop, stream_info, sample_fps, dt)
    frames_raw = source.raw_frame_count
    if time_base == "pts+cfr" and frames_raw == 0:
        # showinfo worked in the probe but not in the full pass: keep the
        # documented fallback rather than silently tagging the wrong time base.
        time_base = "legacy"
        sample_fps = None
        time_base_notes.append(
            "showinfo yielded no frame pts while decoding; re-decoded with the "
            "legacy frame-index time base"
        )
        samples, source = track_source(args, ffmpeg, crop, stream_info, None, dt)
        frames_raw = len(samples)
    if len(samples) < 10:
        detail = source.stderr_tail()
        raise SystemExit(
            "not enough frames tracked; check --crop / --template"
            + (f"\nffmpeg: {detail}" if detail else "")
        )

    decoded_seconds = len(samples) * dt
    slow_factor = (container_duration / decoded_seconds) if container_duration else None
    frames_out = len(samples)
    is_pts_time_base = time_base == "pts+cfr"
    frames_decoded_raw = frames_raw if is_pts_time_base else len(samples)
    effective_fps = (
        frames_decoded_raw / container_duration
        if container_duration and container_duration > 0
        else None
    )
    dropped_frames = None
    if container_duration and is_pts_time_base:
        expected_out = int(round(container_duration * args.source_fps))
        dropped_frames = expected_out - frames_decoded_raw

    # Scale.
    if args.scale_px_per_mm:
        scale = Scale(px_per_mm=args.scale_px_per_mm, source="px_per_mm")
    else:
        if not args.scale_points or args.scale_mm is None or args.scale_mm <= 0:
            raise SystemExit("need --scale-px-per-mm, or --scale-points + --scale-mm")
        x1, y1, x2, y2 = parse_numbers(args.scale_points, 4, "--scale-points")
        span_px = math.hypot(x2 - x1, y2 - y1)
        if span_px <= 1:
            raise SystemExit("scale points are too close together")
        scale = Scale(
            px_per_mm=span_px / args.scale_mm,
            source="rigid_scale",
            u_edge_px=args.scale_edge_px,
            span_px=span_px,
        )
    scale.depth_delta_mm = args.depth_delta_mm
    scale.camera_distance_mm = args.camera_distance_mm
    if args.uniformity:
        scale.uniformity_px_per_mm = [
            float(part) for part in args.uniformity.replace(":", ",").split(",") if part.strip()
        ]

    times = np.array([sample.t_video for sample in samples])
    x_px = np.array([sample.x for sample in samples])
    y_px = np.array([sample.y for sample in samples])
    quality = np.array([sample.quality for sample in samples])

    if args.track_csv:
        np.savetxt(
            args.track_csv,
            np.column_stack((times, x_px, y_px, quality)),
            delimiter=",",
            header="t_video,x_px,y_px,quality",
            comments="",
            fmt="%.6f",
        )

    mm_per_px = scale.mm_per_px
    position_mm = -y_px * mm_per_px  # up positive
    smoothed_position = moving_average(position_mm, 5)
    velocity_seg = sg_derivative(smoothed_position, dt, 9, 2)
    acceleration_seg = sg_derivative(velocity_seg, dt, 9, 2)
    velocity_mm_s = sg_derivative(position_mm, dt, args.sg_window, args.sg_order)

    rests = detect_rest_runs(
        velocity_seg,
        acceleration_seg,
        dt,
        args.v_rest * 1000.0,
        args.a_rest * 1000.0,
        args.min_rest,
    )
    static_sigmas = [
        float(np.std(y_px[start : end + 1])) for start, end in rests if end - start >= 8
    ]
    static_sigma = (
        float(np.median(static_sigmas))
        if static_sigmas
        else float(np.std(np.diff(y_px)) / math.sqrt(2.0))
    )

    reps: list[RepSegment] = []
    filtered: list[dict] = []
    if args.windows:
        for window in args.windows.split(";"):
            if not window.strip():
                continue
            bottom_s, top_s = parse_numbers(window, 2, "--windows")
            video_bottom = bottom_s - args.offset if args.windows_are_session else bottom_s
            video_top = top_s - args.offset if args.windows_are_session else top_s
            valley = int(round(video_bottom / dt))
            summit = int(round(video_top / dt))
            reps.append(measure_rep(times, position_mm, velocity_mm_s, valley, summit, dt, args))
    else:
        for valley, summit, start in find_movements(position_mm, velocity_seg, acceleration_seg, dt, args):
            candidate = measure_rep(times, position_mm, velocity_mm_s, valley, summit, dt, args)
            if candidate.distance_m < args.min_distance or candidate.peak_velocity < args.min_peak:
                filtered.append(
                    {
                        "bottom_s": candidate.bottom.time,
                        "distance_m": candidate.distance_m,
                        "peak_velocity": candidate.peak_velocity,
                        "reason": "below --min-distance/--min-peak",
                    }
                )
                continue
            reps.append(candidate)
    excluded: list[dict] = []
    if args.exclude:
        keep = set(range(1, len(reps) + 1))
        for token in args.exclude.split(","):
            if token.strip():
                keep.discard(int(token))
        for index, rep in enumerate(reps, start=1):
            if index not in keep:
                excluded.append({"index": index, "bottom_s": rep.bottom.time})
        reps = [rep for index, rep in enumerate(reps, start=1) if index in keep]

    # SG-window sensitivity for the peak budget.
    peak_sensitivities = []
    for window in (args.sg_window - 4, args.sg_window + 4):
        if window % 2 == 0:
            window += 1
        alternative = sg_derivative(position_mm, dt, window, args.sg_order)
        for rep in reps:
            peak, _ = peak_in_ascent(alternative, rep.bottom.time, rep.top.time, times)
            peak_sensitivities.append(abs(peak / 1000.0 - rep.peak_velocity))
    peak_sensitivity = float(np.median(peak_sensitivities)) if peak_sensitivities else 0.0

    rows = []
    for index, rep in enumerate(reps, start=1):
        budget = compute_budget(rep, scale, static_sigma, peak_sensitivity, dt, args)
        rows.append(
            {
                "rep": index,
                "video_distance_m": round(rep.distance_m, 6),
                "video_mean_mps": round(rep.mean_velocity, 6),
                "video_peak_mps": round(rep.peak_velocity, 6),
                "video_bottom_frame": rep.bottom.frame,
                "video_top_frame": rep.top.frame,
                "video_bottom_s": round(rep.bottom.time, 6),
                "video_top_s": round(rep.top.time, 6),
                "video_peak_frame": rep.peak_frame,
                "video_peak_window_frames": rep.peak_window_frames,
                "video_peak_window_ms": round(rep.peak_window_frames * dt * 1000.0, 3),
                "video_peak_sensitivity_mps": round(peak_sensitivity, 6),
                "video_u_amp_mm": round(budget.amplitude_mm, 4),
                "video_u_mean_mps": round(budget.mean_mps, 6),
                "video_u_peak_mps": round(budget.peak_mps, 6),
                "video_notes": rep.notes,
                "video_bottom_session_s": round(rep.bottom.time + args.offset, 6),
                "video_top_session_s": round(rep.top.time + args.offset, 6),
            }
        )
    if not rows:
        raise SystemExit("no reps detected; check the tracking quality or pass --windows")
    with open(args.out, "w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        writer.writerows(rows)
    print(f"wrote {args.out} ({len(rows)} reps)")

    if args.qa_json:
        relative_scale, scale_terms = scale.relative_uncertainty()
        warnings: list[str] = list(time_base_notes)
        if slow_factor is not None and abs(slow_factor - round(slow_factor)) > 0.05:
            warnings.append(
                f"slow-motion factor {slow_factor:.3f} is not close to an integer; "
                "check --source-fps against the expected capture duration"
            )
        if (
            is_pts_time_base
            and effective_fps is not None
            and abs(effective_fps - args.source_fps) / args.source_fps > 0.02
        ):
            missing_percent = 100.0 * (1.0 - effective_fps / args.source_fps)
            expected = int(round((container_duration or 0.0) * args.source_fps))
            warnings.append(
                f"素材缺帧 {missing_percent:.1f}% (missing frames: {frames_decoded_raw} decoded "
                f"vs {expected} expected at {args.source_fps:g} fps); "
                f"已按 pts 重采样到 {args.source_fps:g} fps CFR 网格"
            )
        quality_p05 = float(np.nanpercentile(quality, 5))
        if quality_p05 < 0.5:
            warnings.append(
                f"5% of frames have tracking quality {quality_p05:.2f}; possible occlusion or a weak target"
            )
        qa = {
            "schema": 1,
            "video": os.path.abspath(args.video),
            "sourceFps": args.source_fps,
            "sampleFps": args.source_fps,
            "timeBase": time_base,
            "framesDecodedRaw": frames_decoded_raw,
            "framesOut": frames_out,
            "containerDurationS": container_duration,
            "decodedVideoSeconds": decoded_seconds,
            "effectiveFps": effective_fps,
            "droppedFrames": dropped_frames,
            "slowMotionFactor": slow_factor,
            "tracker": args.tracker,
            "scale": {
                "pxPerMm": scale.px_per_mm,
                "source": scale.source,
                "relativeUncertainty": relative_scale,
                "terms": scale_terms,
            },
            "tracking": {
                "frames": frames_out,
                "qualityMin": float(np.nanmin(quality)),
                "qualityMean": float(np.nanmean(quality)),
                "qualityP05": quality_p05,
                "staticSigmaPx": static_sigma,
                "restRuns": len(rests),
                "xRangePx": [float(x_px.min()), float(x_px.max())],
                "yRangePx": [float(y_px.min()), float(y_px.max())],
            },
            "offsetSeconds": args.offset,
            "filteredMovements": filtered,
            "excludedReps": excluded,
            "reps": rows,
            "warnings": warnings,
        }
        with open(args.qa_json, "w", encoding="utf-8") as handle:
            json.dump(qa, handle, ensure_ascii=False, indent=2)
        print(f"wrote {args.qa_json}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

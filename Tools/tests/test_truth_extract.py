#!/usr/bin/env python3
"""Tests for the video-truth extractor.

Run with the tool's virtualenv (numpy required):

    .venv/bin/python -m unittest discover -s Tools/tests -v
"""

from __future__ import annotations

import math
import sys
import unittest
from pathlib import Path

import numpy as np


TOOLS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS_DIR))

import truth_extract as truth  # noqa: E402


class SignalTests(unittest.TestCase):
    def test_sg_derivative_recovers_known_slope(self) -> None:
        dt = 1.0 / 240.0
        times = np.arange(0, 1.0, dt)
        # v(t) = 0.5 + 1.2 t  ->  position y = 0.5 t + 0.6 t^2
        position = 0.5 * times + 0.6 * times ** 2
        velocity = truth.sg_derivative(position, dt, 13, 2)
        # Ignore the first/last window where edge padding dominates.
        middle = slice(20, -20)
        np.testing.assert_allclose(velocity[middle], 0.5 + 1.2 * times[middle], atol=2e-3)

    def test_sg_coefficients_derivative_of_parabola(self) -> None:
        coefficients = truth.savitzky_golay_coefficients(13, 2, derivative=1)
        # For a parabola sampled at unit spacing, the centre derivative is
        # (y[+1]-y[-1])/2 = 1 for y = t^2 / 2.
        x = np.arange(-6, 7, dtype=np.float64)
        y = 0.5 * x ** 2
        self.assertAlmostEqual(float(np.dot(coefficients, y)), 0.0, places=6)
        y_shifted = 0.5 * (x - 2.0) ** 2
        # d/dt 0.5 (t-2)^2 at t=0 is -2.
        self.assertAlmostEqual(float(np.dot(coefficients, y_shifted)), -2.0, places=6)

    def test_subframe_extremum_between_samples(self) -> None:
        dt = 1.0 / 240.0
        times = np.arange(0, 1.0, dt)
        # Vertex at t = 0.4031 s, 30.5 samples after sample 96.
        vertex_time = 0.4031
        position = -1000.0 + 8000.0 * (times - vertex_time) ** 2
        index = int(np.argmin(position))
        endpoint = truth.subframe_extremum(position, times, index, 3, want_minimum=True)
        self.assertAlmostEqual(endpoint.time, vertex_time, delta=0.2 * dt)
        self.assertAlmostEqual(endpoint.position_mm, -1000.0, delta=1.0)

    def test_peak_in_ascent_interpolates_between_samples(self) -> None:
        dt = 1.0 / 240.0
        times = np.arange(0, 1.0, dt)
        bottom, top = 0.2, 0.7
        # Peak at 0.451 s, between samples.
        peak_time = 0.451
        velocity = 1000.0 - 5000.0 * (times - peak_time) ** 2
        peak, frame = truth.peak_in_ascent(velocity, bottom, top, times)
        self.assertAlmostEqual(peak, 1000.0, delta=1.0)
        self.assertAlmostEqual(times[frame], peak_time, delta=dt)

    def test_rest_runs_find_the_plateaus(self) -> None:
        dt = 0.01
        times = np.arange(0, 3.0, dt)
        velocity = np.zeros_like(times)
        acceleration = np.zeros_like(times)
        # Moving between 1.0 and 2.0 s.
        moving = (times >= 1.0) & (times <= 2.0)
        velocity[moving] = 0.4
        acceleration[moving] = 0.3
        runs = truth.detect_rest_runs(velocity, acceleration, dt, 0.06, 0.6, 0.3)
        self.assertEqual(len(runs), 2)
        self.assertLess(runs[0][1] * dt, 1.0)
        self.assertGreater(runs[1][0] * dt, 2.0)


class TrackerTests(unittest.TestCase):
    @staticmethod
    def _disc_frame(center: tuple[float, float], radius: float, size=(120, 160)) -> np.ndarray:
        height, width = size
        ys, xs = np.mgrid[0:height, 0:width]
        distance = np.hypot(xs - center[0], ys - center[1])
        frame = np.full((height, width), 230, dtype=np.uint8)
        frame[distance <= radius] = 30
        # Soft edge (one pixel of anti-aliasing) so subpixel fitting is tested.
        edge = (distance > radius) & (distance <= radius + 1)
        frame[edge] = 130
        return frame

    def test_circle_tracker_recovers_subpixel_center(self) -> None:
        true_center = (81.35, 59.62)
        tracker = truth.CircleTracker((80.0, 60.0), radius=29.0, search_radius=20.0)
        frame = self._disc_frame(true_center, 29.0)
        sample = tracker.track(frame, 0, 0.0)
        self.assertAlmostEqual(sample.x, true_center[0], delta=0.35)
        self.assertAlmostEqual(sample.y, true_center[1], delta=0.35)
        self.assertGreater(sample.quality, 0.5)

    def test_template_tracker_follows_a_moving_patch(self) -> None:
        height, width = 160, 200
        # A non-periodic patch: repeating rows would make the NCC match
        # ambiguous along y and the parabolic interpolation meaningless.
        rng = np.random.default_rng(7)
        pattern = rng.integers(40, 240, size=(31, 25), dtype=np.uint8)
        frame = np.full((height, width), 90, dtype=np.uint8)
        frame[40:71, 30:55] = pattern
        tracker = truth.TemplateTracker(pattern, (30 + 12.5, 40 + 15.5), search_radius=12)
        sample = tracker.track(frame, 0, 0.0)
        self.assertAlmostEqual(sample.x, 42.5, delta=0.5)
        self.assertAlmostEqual(sample.y, 55.5, delta=0.5)

        # 10 px is a realistic per-frame step at 240 fps (~2 m/s at 0.5 px/mm);
        # the search radius is 12 px.
        moved = np.full((height, width), 90, dtype=np.uint8)
        moved[40:71, 40:65] = pattern
        sample = tracker.track(moved, 1, 1 / 240.0)
        self.assertAlmostEqual(sample.x, 52.5, delta=0.5)
        self.assertAlmostEqual(sample.y, 55.5, delta=0.5)


class ScaleTests(unittest.TestCase):
    def test_relative_uncertainty_of_a_rigid_scale(self) -> None:
        scale = truth.Scale(px_per_mm=0.25, source="rigid_scale", u_edge_px=0.25, span_px=250.0)
        relative, terms = scale.relative_uncertainty()
        self.assertAlmostEqual(relative, math.sqrt(2.0) * 0.25 / 250.0, places=12)
        self.assertIn("scale", terms)

    def test_depth_term_uses_camera_distance(self) -> None:
        scale = truth.Scale(
            px_per_mm=0.25,
            source="rigid_scale",
            span_px=250.0,
            depth_delta_mm=3.0,
            camera_distance_mm=3000.0,
        )
        relative, terms = scale.relative_uncertainty()
        self.assertAlmostEqual(terms["depth"], 3.0 / 3000.0)
        self.assertGreater(relative, terms["scale"])


class SegmentationTests(unittest.TestCase):
    def test_one_squat_between_rests(self) -> None:
        dt = 1.0 / 240.0
        times = np.arange(0, 3.0, dt)
        down = truth.sg_derivative if False else None  # keep linters quiet
        position = np.zeros_like(times)
        descent = (times > 1.0) & (times <= 1.4)
        ascent = (times > 1.4) & (times <= 1.8)
        position[descent] = -700.0 * (times[descent] - 1.0) / 0.4
        position[ascent] = -700.0 + 700.0 * (times[ascent] - 1.4) / 0.4
        position[times > 1.8] = 0.0
        velocity = truth.sg_derivative(position, dt, 9, 2)
        acceleration = truth.sg_derivative(velocity, dt, 9, 2)
        args = type(
            "Args",
            (),
            {"v_rest": 0.06, "a_rest": 0.6, "min_rest": 0.3, "min_move_frames": 20, "sg_window": 13, "sg_order": 2, "fit_half": 3},
        )()
        movements = truth.find_movements(position, velocity, acceleration, dt, args)
        self.assertEqual(len(movements), 1)
        valley, summit, _ = movements[0]
        self.assertGreater(times[valley], 1.3)
        self.assertLess(times[valley], 1.5)
        self.assertGreater(times[summit], 1.7)
        self.assertLess(times[summit], 1.9)
        del down


class TimeBaseTests(unittest.TestCase):
    def test_source_rate_pts_use_the_cfr_resample(self) -> None:
        # 240 fps grid with every ~10th frame missing: median interval 4.17 ms.
        pts = [index / 240.0 for index in range(60) if index % 10 != 0]
        mode, interval, warning = truth.plan_time_base(pts, 240.0)
        self.assertEqual(mode, "pts+cfr")
        self.assertIsNone(warning)
        self.assertAlmostEqual(interval, 1.0 / 240.0, places=9)

    def test_slow_motion_container_keeps_the_legacy_time_base(self) -> None:
        # A 30 fps playback container carrying a 120 fps source: pts every 1/30 s.
        pts = [index / 30.0 for index in range(12)]
        mode, interval, warning = truth.plan_time_base(pts, 120.0)
        self.assertEqual(mode, "legacy")
        self.assertAlmostEqual(interval, 1.0 / 30.0, places=9)
        self.assertIsNotNone(warning)
        self.assertIn("slow-motion", warning)

    def test_missing_pts_falls_back(self) -> None:
        mode, interval, warning = truth.plan_time_base([], 240.0)
        self.assertEqual(mode, "legacy")
        self.assertIsNone(interval)
        self.assertIn("no usable frame pts", warning)


if __name__ == "__main__":
    unittest.main()

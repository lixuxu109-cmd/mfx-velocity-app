#!/usr/bin/env python3
"""Fit the EA04 gyroscope scale, axis signs and bias from controlled holds.

The sensor is held still in two orientations (level, then rolled ~30° about one
axis and held). The accelerometer gives the gravity direction in each pose; the
gyroscope integrates the rotation between them. The fit searches the scale and
the per-axis signs that make the integrated attitude land on the post gravity
vector.

Two or more segments are better than one: a fit that only sees one direction
can absorb a sign error into the scale. Repeat `--segment` for the return roll
or the opposite direction.

Usage
-----
```
# New capture (schema 2 session JSON with raw EA03/EA04)
python3 Tools/gyro_calibrate.py analysis/.../mfx_20261220_153000.json \\
  --segment 2.0,4.0,17.0,19.0 \\
  --segment 21.0,23.0,36.0,38.0 \\
  --json-out gyro_calibration.json

# Old single-tilt invocation (still supported)
python3 Tools/gyro_calibrate.py sessions/mfx_xxx.json --pre 2 16 --post 21.8 23.6
```

The JSON file uses the envelope the app imports from `Documents/gyro_calibration.json`
(see `MFXGyroCalibrationStore.importFromDocuments`). Times are seconds on the
session clock: `--segment PRE_A,PRE_B,POST_A,POST_B` gives two static holds.

Dependencies: numpy (see `Tools/requirements.txt`).
"""

from __future__ import annotations

import argparse
import json
import math
import struct
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Optional

import numpy as np


# Engine convention (MFXMotionEngine.ingestGyro): gravity is rotated by
#   w = -(raw - bias) * axisSign * scale_rad   (per axis)
# so the attitude propagates with the chip's sign convention baked in.
SIGN_COMBINATIONS = [
    (sx, sy, sz) for sx in (1.0, -1.0) for sy in (1.0, -1.0) for sz in (1.0, -1.0)
]


def decode_packet(hex_string: str) -> np.ndarray:
    """EA03/EA04 20-byte packet -> 3x3 matrix of (x, y, z) samples in LSB."""
    payload = bytes.fromhex(hex_string)
    return np.array(struct.unpack("<9h", payload[2:20]), dtype=np.float64).reshape(3, 3)


def decode_mean(hex_string: str) -> np.ndarray:
    return decode_packet(hex_string).mean(axis=0)


def rotate(vector: np.ndarray, omega: np.ndarray, dt: float) -> np.ndarray:
    """Rodrigues rotation of `vector` by `omega` (rad/s) over `dt` (same as the engine)."""
    angle = float(np.linalg.norm(omega)) * dt
    if angle < 1e-15:
        return vector
    axis = omega / np.linalg.norm(omega)
    c, s = math.cos(angle), math.sin(angle)
    return (
        vector * c
        + np.cross(axis, vector) * s
        + axis * float(np.dot(axis, vector)) * (1.0 - c)
    )


def choose_time_base(accel: list[dict], gyro: list[dict]) -> tuple[list[float], list[float]]:
    """Prefer the device clock (`t`), fall back to BLE arrival for old captures.

    Old sidecars wrote `t == arrival` for EA04 while EA03 uses the packet clock,
    so pairing on `t` would mix two time bases. Detect that case and pair the
    arrivals instead (the method the 2026-12-15b analysis used).
    """
    gyro_t_matches_arrival = all(
        abs(float(entry.get("t", 0.0)) - float(entry.get("arrival", 0.0))) < 1e-3
        for entry in gyro
    )
    if gyro_t_matches_arrival:
        return (
            [float(entry["arrival"]) for entry in accel],
            [float(entry["arrival"]) for entry in gyro],
        )
    return (
        [float(entry["t"]) for entry in accel],
        [float(entry["t"]) for entry in gyro],
    )


def pair_gyro_to_accel(accel_times: np.ndarray, gyro_times: np.ndarray) -> np.ndarray:
    """For each gyro packet, the nearest accelerometer timestamp."""
    if len(accel_times) == 0:
        raise SystemExit("session has no EA03 packets")
    indices = np.searchsorted(accel_times, gyro_times)
    indices = np.clip(indices, 1, len(accel_times) - 1)
    left = accel_times[indices - 1]
    right = accel_times[indices]
    nearest = np.where(np.abs(gyro_times - left) < np.abs(right - gyro_times), indices - 1, indices)
    return accel_times[nearest]


class Segment:
    def __init__(self, pre: tuple[float, float], post: tuple[float, float]):
        self.pre = pre
        self.post = post
        self.g0: Optional[np.ndarray] = None
        self.g1: Optional[np.ndarray] = None
        self.angle = 0.0
        self.times: np.ndarray = np.array([])
        self.gyro: np.ndarray = np.empty((0, 3))
        self.bias = np.zeros(3)

    def gravity_angle(self) -> float:
        assert self.g0 is not None and self.g1 is not None
        dot = float(np.clip(np.dot(self.g0, self.g1), -1.0, 1.0))
        return math.degrees(math.acos(dot))


def prepare_segment(
    segment: Segment,
    accel_times: np.ndarray,
    accel_values: np.ndarray,
    gyro_device_times: np.ndarray,
    gyro_values: np.ndarray,
) -> None:
    pre_mask = (accel_times >= segment.pre[0]) & (accel_times <= segment.pre[1])
    post_mask = (accel_times >= segment.post[0]) & (accel_times <= segment.post[1])
    if pre_mask.sum() < 8 or post_mask.sum() < 8:
        raise SystemExit(
            f"segment {segment.pre}->{segment.post}: fewer than 8 accelerometer samples in a hold"
        )
    g0 = accel_values[pre_mask].mean(axis=0)
    g1 = accel_values[post_mask].mean(axis=0)
    segment.g0 = g0 / np.linalg.norm(g0)
    segment.g1 = g1 / np.linalg.norm(g1)

    bias_mask = (gyro_device_times >= segment.pre[0] + 0.1) & (
        gyro_device_times <= segment.pre[1] - 0.1
    )
    if not bias_mask.any():
        bias_mask = pre_mask[: len(gyro_device_times)]
    segment.bias = gyro_values[bias_mask].mean(axis=0) if bias_mask.any() else np.zeros(3)

    t_start = 0.5 * (segment.pre[0] + segment.pre[1])
    t_end = 0.5 * (segment.post[0] + segment.post[1])
    move_mask = (gyro_device_times > t_start) & (gyro_device_times < t_end)
    segment.times = gyro_device_times[move_mask]
    segment.gyro = gyro_values[move_mask]
    segment.angle = segment.gravity_angle()
    if len(segment.times) < 5:
        raise SystemExit(
            f"segment {segment.pre}->{segment.post}: no gyro packets between the holds"
        )


def fit_accel_axis_gains(accel_times, accel_values, segments: list[Segment]):
    """Per-axis accelerometer gain correction from the static hold poses.

    Cheap MEMS axes can differ by ~10%: raw |a| was 8789 LSB with z up but
    7900 LSB with x up in the 2026-12-27 roll. We assume y and z share the
    reference gain (only a roll about y was performed, so ky cannot be
    separated) and solve kx such that all hold vectors have equal magnitude.
    Returns [kx, 1, 1] or None when the hold poses cannot identify it.
    """
    rows = []
    for segment in segments:
        for t0, t1 in (segment.pre, segment.post):
            mask = (accel_times >= t0) & (accel_times <= t1)
            if mask.sum() < 8:
                continue
            rows.append(accel_values[mask].mean(axis=0))
    if len(rows) < 2:
        return None
    a = np.array([[m[0] ** 2, m[1] ** 2 + m[2] ** 2] for m in rows])
    b = np.ones(len(rows))
    sol, *_ = np.linalg.lstsq(a, b, rcond=None)
    u, w = float(sol[0]), float(sol[1])
    if u <= 0 or w <= 0:
        return None
    kx = math.sqrt(u / w)
    if not (0.5 <= kx <= 2.0):
        return None
    gains = np.array([kx, 1.0, 1.0])
    scaled = np.array(rows) * gains
    norms = np.linalg.norm(scaled, axis=1)
    spread = float((norms.max() - norms.min()) / np.mean(norms)) if len(norms) else 0.0
    print(f"  accel axis gains: x={kx:.4f} (y,z=1) — |K·a| spread {spread*100:.2f}% across holds")
    return [round(kx, 4), 1.0, 1.0]

def integrate_residual(segments: list[Segment], scale: float, signs: np.ndarray) -> float:
    """Sum of gravity-angle errors (degrees) over all segments."""
    total = 0.0
    scale_rad = scale * math.pi / 180.0
    for segment in segments:
        up = segment.g0.copy()
        last = 0.5 * (segment.pre[0] + segment.pre[1])
        for index in range(len(segment.times)):
            current = segment.times[index]
            dt = current - last
            if dt > 0:
                corrected = (segment.gyro[index] - segment.bias) * signs
                omega = -corrected * scale_rad
                up = rotate(up, omega, dt)
                last = current
        up = up / np.linalg.norm(up)
        dot = float(np.clip(np.dot(up, segment.g1), -1.0, 1.0))
        total += math.degrees(math.acos(dot))
    return total


def fit(segments: list[Segment], coarse: tuple[float, float, float], refine: int = 3) -> dict:
    """Grid search scale x signs, then refine the scale around the best value."""
    best = {"residual": float("inf"), "scale": 0.0, "signs": (1.0, 1.0, 1.0)}
    low, high, step = coarse
    values = np.arange(low, high + step / 2, step)
    for signs in SIGN_COMBINATIONS:
        sign_array = np.array(signs)
        for scale in values:
            residual = integrate_residual(segments, float(scale), sign_array)
            if residual < best["residual"]:
                best = {
                    "residual": residual,
                    "scale": float(scale),
                    "signs": signs,
                }
    # Refine around the winning scale, narrowest step 4x smaller each pass.
    for _ in range(refine):
        span = step * 2.0
        step = step / 4.0
        centre = best["scale"]
        sign_array = np.array(best["signs"])
        for candidate in np.arange(centre - span, centre + span + step / 2, step):
            if candidate <= 0:
                continue
            residual = integrate_residual(segments, float(candidate), sign_array)
            if residual < best["residual"]:
                best = {"residual": residual, "scale": float(candidate), "signs": best["signs"]}
    return best


def calibrated_at_reference_date() -> float:
    """App's JSONEncoder stores Date as seconds since 2001-01-01 (default strategy)."""
    reference = datetime(2001, 1, 1, tzinfo=timezone.utc)
    return (datetime.now(timezone.utc) - reference).total_seconds()


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("session", help="App session JSON with raw EA03/EA04 packets")
    parser.add_argument(
        "--segment",
        action="append",
        default=None,
        metavar="PRE_A,PRE_B,POST_A,POST_B",
        help="one hold pair; repeat for a return roll or reverse direction (recommended: 2+)",
    )
    parser.add_argument("--pre", nargs=2, type=float, metavar=("START", "END"), help="legacy single tilt: level hold")
    parser.add_argument("--post", nargs=2, type=float, metavar=("START", "END"), help="legacy single tilt: tilted hold")
    parser.add_argument("--device", default=None, help="device name for the import envelope (default: session device)")
    parser.add_argument("--json-out", default=None, help="write the app import envelope (gyro_calibration.json)")
    parser.add_argument("--scale-range", nargs=2, type=float, default=(0.005, 0.080), metavar=("LOW", "HIGH"))
    parser.add_argument("--step", type=float, default=0.0005)
    args = parser.parse_args(argv)

    session_path = Path(args.session)
    try:
        session = json.loads(session_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        print(f"error: cannot read session: {error}", file=sys.stderr)
        return 2
    raw = session.get("raw") or []
    accel = [entry for entry in raw if entry.get("kind") == "a"]
    gyro = [entry for entry in raw if entry.get("kind") == "g"]
    if not accel or not gyro:
        print("error: session has no raw EA03/EA04 packets (schema 2 required)", file=sys.stderr)
        return 2

    accel_times_list, gyro_times_list = choose_time_base(accel, gyro)
    accel_times = np.array(accel_times_list)
    accel_values = np.array([decode_mean(entry["hex"]) for entry in accel])
    gyro_raw_times = np.array(gyro_times_list)
    gyro_values = np.array([decode_mean(entry["hex"]) for entry in gyro])
    # Put the gyro stream on the accelerometer clock (nearest packet).
    gyro_device_times = pair_gyro_to_accel(accel_times, gyro_raw_times)

    segment_specs: list[tuple[float, float, float, float]] = []
    for text in args.segment or []:
        parts = [float(part) for part in text.split(",")]
        if len(parts) != 4:
            print(f"error: --segment needs PRE_A,PRE_B,POST_A,POST_B, got {text!r}", file=sys.stderr)
            return 2
        segment_specs.append(tuple(parts))  # type: ignore[arg-type]
    if args.pre and args.post:
        segment_specs.append((args.pre[0], args.pre[1], args.post[0], args.post[1]))
    if not segment_specs:
        print("error: give --segment (repeatable) or --pre/--post", file=sys.stderr)
        return 2

    segments: list[Segment] = []
    for pre_a, pre_b, post_a, post_b in segment_specs:
        segment = Segment((pre_a, pre_b), (post_a, post_b))
        prepare_segment(segment, accel_times, accel_values, gyro_device_times, gyro_values)
        segments.append(segment)

    print(f"session: {session_path.name}  device: {session.get('device', '?')}")
    for index, segment in enumerate(segments, start=1):
        print(
            f"  segment {index}: holds {segment.pre} -> {segment.post}, "
            f"gravity angle {segment.angle:.2f} deg, {len(segment.times)} gyro packets"
        )

    if min(segment.angle for segment in segments) < 5:
        print("error: a tilt smaller than 5 deg cannot identify the scale", file=sys.stderr)
        return 1

    best = fit(segments, (args.scale_range[0], args.scale_range[1], args.step))
    print(
        f"\nbest scale {best['scale']:.4f} deg/s/LSB, signs {best['signs']}, "
        f"total residual {best['residual']:.2f} deg over {len(segments)} segment(s)"
    )
    if len(segments) == 1:
        print(
            "note: one segment cannot separate scale from a sign error; add the return roll "
            "(--segment again) before using this for production."
        )
    if best["residual"] > 2.0 * len(segments):
        print(
            "WARNING: residual > 2 deg per segment — check that the bar was really still in "
            "both holds, that the roll was mostly about one axis, and that no yaw/translation "
            "happened."
        )

    gains = fit_accel_axis_gains(accel_times, accel_values, segments)

    if args.json_out:
        result = {
            "scale": round(best["scale"], 6),
            "residualDegrees": round(best["residual"] / len(segments), 4),
            "angleDegrees": round(float(np.mean([segment.angle for segment in segments])), 2),
            "calibratedAt": calibrated_at_reference_date(),
            "sampleCount": int(sum(len(segment.times) for segment in segments)),
            "axisSigns": [float(sign) for sign in best["signs"]],
            "biasLSB": [round(float(value), 3) for value in segments[0].bias],
            "accelerometerAxisGains": gains,
            "source": "offline-fit",
        }
        envelope = {
            "device": args.device or session.get("device"),
            "result": result,
        }
        Path(args.json_out).write_text(json.dumps(envelope, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"wrote {args.json_out} (copy it to the app's Documents folder, then relaunch the app)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
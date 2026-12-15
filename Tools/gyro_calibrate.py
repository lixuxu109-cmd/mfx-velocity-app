#!/usr/bin/env python3
"""Fit the EA04 gyroscope scale from a controlled tilt capture.

The sensor is held still in two known orientations. The accelerometer gives
the gravity vector in each orientation (the rotation angle between them is
known from the two vectors), while the gyroscope integrates the raw rotation
between the same two times. The scale (deg/s per LSB) is the value that makes
the two agree.

Usage:
  python3 Tools/gyro_calibrate.py sessions/mfx_xxx.json --pre 2 16 --post 21.8 23.6

The session JSON is the app's sidecar with raw EA03/EA04 packets (schema 2).
Times are seconds on the session's accelerometer/packet clock. For a clean
calibration make a one-way tilt and hold (e.g. level -> 30 deg -> hold), then
a full rep so the app archives the session.
"""
import argparse, json, struct
import numpy as np


def decode3(hex_string):
    b = bytes.fromhex(hex_string)
    return np.array(struct.unpack("<9h", b[2:20])).reshape(3, 3)


def decode(hex_string):
    return decode3(hex_string).mean(0)


def rot(v, w, dt):
    """Rodrigues: rotate v by the vector w (rad/s) over dt seconds."""
    angle = np.linalg.norm(w) * dt
    if angle < 1e-15:
        return v
    axis = w / np.linalg.norm(w)
    c, s = np.cos(angle), np.sin(angle)
    return v * c + np.cross(axis, v) * s + axis * np.dot(axis, v) * (1 - c)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("session")
    ap.add_argument("--pre", nargs=2, type=float, required=True, metavar=("START", "END"))
    ap.add_argument("--post", nargs=2, type=float, required=True, metavar=("START", "END"))
    ap.add_argument("--sign", type=float, default=-1.0, help="-1 = -omega x g (default), +1 = opposite")
    args = ap.parse_args()

    d = json.load(open(args.session))
    raw = d.get("raw", [])
    acc = [(x["t"], decode(x["hex"])) for x in raw if x.get("kind") == "a"]
    gyr = [(x["arrival"], decode(x["hex"])) for x in raw if x.get("kind") == "g"]
    if not acc or not gyr:
        raise SystemExit("session has no raw EA03/EA04 packets (schema 2 required)")

    ta = np.array([t for t, _ in acc])
    A = np.array([a for _, a in acc])
    tg_arr = np.array([t for t, _ in gyr])
    G = np.array([g for _, g in gyr])
    # Pair each gyro packet with the nearest accelerometer packet clock time.
    acc_arr = np.array([x.get("arrival", x["t"]) for x in raw if x.get("kind") == "a"])
    idx = np.searchsorted(acc_arr, tg_arr)
    idx = np.clip(idx, 1, len(acc_arr) - 1)
    nearest = np.where(np.abs(acc_arr[idx] - tg_arr) < np.abs(acc_arr[idx - 1] - tg_arr), idx, idx - 1)
    tg = ta[nearest]

    def window(a, b):
        m = (ta >= a) & (ta <= b)
        if m.sum() < 5:
            raise SystemExit(f"not enough accelerometer samples in {a}-{b} s")
        g = A[m].mean(0)
        bm = (tg >= a + 0.1) & (tg <= b - 0.1)
        bias = G[bm].mean(0) if bm.any() else G.mean(0)
        return g, bias

    g0, bias = window(*args.pre)
    g1, _ = window(*args.post)
    g0n = g0 / np.linalg.norm(g0)
    g1n = g1 / np.linalg.norm(g1)
    target = np.degrees(np.arccos(np.clip(np.dot(g0n, g1n), -1, 1)))

    t_start = (args.pre[0] + args.pre[1]) / 2
    t_end = (args.post[0] + args.post[1]) / 2
    m = (tg > t_start) & (tg < t_end)
    t = tg[m]
    gg = G[m] - bias
    if len(t) < 5:
        raise SystemExit("no gyro packets between the two rest windows")

    # Integrate the raw rotation vector over the interval.
    integral = np.zeros(3)
    for i in range(1, len(t)):
        dt = t[i] - t[i - 1]
        if dt > 0:
            integral += 0.5 * (gg[i - 1] + gg[i]) * dt

    def residual(k):
        up = g0n.copy()
        last = t_start
        # use packet-level integration at the same times
        for i in range(len(t)):
            dt = t[i] - last
            if dt > 0:
                w = gg[i] * k * np.pi / 180.0 * args.sign
                up = rot(up, w, dt)
                last = t[i]
        up = up / np.linalg.norm(up)
        return np.degrees(np.arccos(np.clip(np.dot(up, g1n), -1, 1)))

    best = (1e9, 0.0)
    for k in np.arange(0.001, 0.2001, 0.0005):
        e = residual(k)
        if e < best[0]:
            best = (e, k)

    print(f"pre gravity  {np.round(g0, 1)}")
    print(f"post gravity {np.round(g1, 1)}")
    print(f"gravity angle {target:.2f} deg")
    print(f"raw gyro integral {np.round(integral, 1)} (LSB*s), bias {np.round(bias, 1)}")
    print(f"best scale {best[1]:.4f} deg/s/LSB, residual {best[0]:.2f} deg (sign {args.sign:+.0f})")
    if best[0] > 2.0:
        print("WARNING: residual > 2 deg — make sure the bar was really still before/after, "
              "the tilt was mostly about one axis, and no yaw/translation happened.")


if __name__ == "__main__":
    main()

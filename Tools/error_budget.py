#!/usr/bin/env python3
"""MFX sensor / error-budget analysis from raw EA03/EA04 session sidecars.

Reads the raw 20-byte packets that the iOS recorder stores in a schema-2
session JSON (``raw`` entries with ``arrival``, ``kind``, ``counter``, ``t``
and ``hex``) and derives the numbers used in ``docs/ERROR-BUDGET.md``:

  * packet / counter integrity and timing (counter width, wraps, gaps,
    arrival clustering, packet rate vs effective sample rate),
  * genuinely still windows and their accelerometer / gyroscope noise, bias
    and drift,
  * quantization and integration error budget against the L1 gates,
  * sample-rate / time-resolution and packet-loss contributions.

Only the Python standard library is used so the script runs from the repo root
with the system ``python3``:

    python3 Tools/error_budget.py
    python3 Tools/error_budget.py analysis/2026-12-15b/app_sessions/*.json
    python3 Tools/error_budget.py --json

The default session is ``bench/data/2026-12-15b/mfx_20261215_155337.json``
(the committed copy; it is identical to the local
``analysis/2026-12-15b/app_sessions/mfx_20261215_155337.json``).
Data files are never modified.  Numbers in ``docs/ERROR-BUDGET.md`` are the
output of this script on the hashes printed at the top of the report.
"""

from __future__ import annotations

import argparse
import bisect
import collections
import hashlib
import json
import math
import os
import statistics as st
import struct
import sys

G0 = 9.80665                       # standard gravity, m/s^2
NOMINAL_MG_PER_LSB = 0.1           # protocol claim: 0.1 mg/LSB
NOMINAL_LSB_MPS2 = NOMINAL_MG_PER_LSB * 1e-3 * G0
GYRO_NOMINAL_DEG_PER_S_LSB = 0.0305  # ~±1000 deg/s, 16 bit; NOT verified
DEFAULT_SESSION = os.path.join(
    "bench", "data", "2026-12-15b", "mfx_20261215_155337.json"
)

# L1 internal acceptance gates (bench/l1_gates.json, 2026-12-16).
GATES = {
    "rom_mae": 0.005,          # m
    "rom_worst": 0.010,        # m
    "mean_vel_mae": 0.02,      # m/s
    "peak_vel_mae": 0.05,      # m/s
    "amplitude_cv": 0.03,      # ratio
}

# Heuristic still-window detector.  The unit of the raw values is LSB, so the
# variance thresholds are in LSB; the magnitude band is derived from the data
# (see detect_static_windows) so the same code can run on another unit/session.
STILL_HALF_WINDOW = 0.15       # s, centred rolling window
STILL_MIN_PACKETS = 6
STILL_AXIS_STD_MAX = 80.0      # LSB
STILL_MAG_STD_MAX = 60.0       # LSB
STILL_MAG_BAND = 0.07          # +-7 % around the data-derived resting |g|
STILL_MERGE_GAP = 0.10         # s
STILL_MIN_DURATION = 0.5       # s
STILL_START_SKIP = 1.0         # s, skip the connection transient at the start

# Representative half-sine velocity profiles for the timing / loss budget.
# The fast one matches the 2026-12-15 fast reps (~0.6 s concentric, 1.8 m/s
# peak); the slow one matches the analytic slow-lift test in MFX-PROTOCOL.md
# (0.50 m / 1.2 s, peak acceleration 1.71 m/s^2, peak velocity 0.655 m/s).
PROFILES = [
    ("fast 0.6 s / 1.8 m/s", 0.6, 1.8),
    ("slow 1.2 s / 0.655 m/s", 1.2, 0.655),
]


# --------------------------------------------------------------------------
# small math helpers (stdlib only)
# --------------------------------------------------------------------------

def rnd(x, nd=3):
    if x is None or (isinstance(x, float) and not math.isfinite(x)):
        return x
    v = round(float(x), nd)
    if v == 0:
        v = 0.0
    return v


def norm(v):
    return math.sqrt(sum(c * c for c in v))


def unit(v):
    n = norm(v)
    return [c / n for c in v] if n else [0.0, 0.0, 0.0]


def dot(a, b):
    return sum(x * y for x, y in zip(a, b))


def angle_deg(a, b):
    return math.degrees(math.acos(max(-1.0, min(1.0, dot(unit(a), unit(b))))))


def mean(xs):
    xs = list(xs)
    return sum(xs) / len(xs) if xs else float("nan")


def pstdev(xs):
    xs = list(xs)
    if len(xs) < 2:
        return 0.0
    m = sum(xs) / len(xs)
    return math.sqrt(sum((x - m) ** 2 for x in xs) / len(xs))


def percentile(values, p):
    s = sorted(values)
    if not s:
        return float("nan")
    k = (len(s) - 1) * p / 100.0
    f, c = int(math.floor(k)), int(math.ceil(k))
    if f == c:
        return s[f]
    return s[f] + (s[c] - s[f]) * (k - f)


def linear_fit(xs, ys):
    """OLS y = intercept + slope * x; returns slope, intercept, residuals."""
    xs, ys = list(xs), list(ys)
    n = len(xs)
    mx, my = mean(xs), mean(ys)
    den = sum((x - mx) ** 2 for x in xs)
    slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / den if den else 0.0
    intercept = my - slope * mx
    res = [y - (intercept + slope * x) for x, y in zip(xs, ys)]
    return slope, intercept, res


def diff_noise(values):
    """White-noise sigma from first differences: std(diff)/sqrt(2)."""
    vals = list(values)
    if len(vals) < 2:
        return 0.0
    d = [vals[i + 1] - vals[i] for i in range(len(vals) - 1)]
    return math.sqrt(sum(x * x for x in d) / len(d) / 2.0)


def rms_over_sqrt2(diffs):
    """Noise sigma from a list of adjacent-sample differences."""
    diffs = list(diffs)
    if not diffs:
        return 0.0
    return math.sqrt(sum(x * x for x in diffs) / len(diffs) / 2.0)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# --------------------------------------------------------------------------
# packet decoding / streams
# --------------------------------------------------------------------------

def decode_packet(entry):
    """Decode one 20-byte packet -> (counter16, [[x,y,z] x 3])."""
    raw = bytes.fromhex(entry["hex"])
    if len(raw) != 20:
        raise ValueError("packet is %d bytes, expected 20" % len(raw))
    ctr16 = struct.unpack_from("<H", raw, 0)[0]
    vals = struct.unpack_from("<9h", raw, 2)
    return ctr16, [list(vals[0:3]), list(vals[3:6]), list(vals[6:9])]


def build_stream(raw, kind):
    """Decode all raw entries of one kind into a list of packet dicts."""
    packets = []
    bad_hex = 0
    counter_mismatch = 0
    for entry in raw:
        if entry.get("kind") != kind:
            continue
        try:
            ctr16, samples = decode_packet(entry)
        except Exception:
            bad_hex += 1
            continue
        ctr_field = int(entry.get("counter", ctr16))
        if ctr_field != ctr16:
            counter_mismatch += 1
        pkt_mean = [sum(s[k] for s in samples) / 3.0 for k in range(3)]
        packets.append({
            "t": float(entry["t"]),
            "arrival": float(entry["arrival"]),
            "counter": ctr_field,
            "ctr16": ctr16,
            "samples": samples,
            "mean": pkt_mean,
            "mag": norm(pkt_mean),
        })
    return packets, {"bad_hex": bad_hex, "counter_field_mismatch": counter_mismatch}


def sample_times(stream):
    """Approximate per-sample times: packet t - 2/3*dt, -1/3*dt, t."""
    out = []
    for i, p in enumerate(stream):
        if i == 0:
            interval = (stream[1]["t"] - stream[0]["t"]) if len(stream) > 1 else 0.03
        else:
            interval = p["t"] - stream[i - 1]["t"]
        if not (interval > 0):
            interval = 0.03
        spacing = interval / 3.0
        for k in range(3):
            out.append(p["t"] - spacing * (2 - k))
    return out


# --------------------------------------------------------------------------
# counters / timing
# --------------------------------------------------------------------------

def counter_stats(stream):
    """Counter width, wraps, duplicates, gaps and out-of-order detection.

    The protocol describes a 16-bit wrapping counter.  In the captured session
    only the low byte increments: EA03 has a constant high byte 0x50 and EA04
    0x00.  We therefore classify both the 8-bit low-byte deltas (the effective
    sequence) and the nominal 16-bit deltas, and report the difference.
    """
    c = [p["counter"] for p in stream]
    low = [x & 0xFF for x in c]
    high = collections.Counter(x >> 8 for x in c)
    low_deltas = [(low[i] - low[i - 1]) % 256 for i in range(1, len(c))]
    delta16 = [(c[i] - c[i - 1]) % 65536 for i in range(1, len(c))]
    dups = sum(1 for d in low_deltas if d == 0)
    gaps = [i + 1 for i, d in enumerate(low_deltas) if 1 < d <= 32]
    backward = [i + 1 for i, d in enumerate(low_deltas) if d >= 224]
    big_forward = [i + 1 for i, d in enumerate(low_deltas) if 32 < d < 224]
    wraps = [i + 1 for i, d in enumerate(low_deltas)
             if d == 1 and low[i] == 255 and low[i + 1] == 0]
    nonunit16 = collections.Counter(d for d in delta16 if d != 1)
    # cumulative packet index in the device sequence (8-bit wrap aware)
    cum = [0]
    for d in low_deltas:
        if d == 0:
            cum.append(cum[-1])
        elif d >= 224:          # out-of-order packet: count it once
            cum.append(cum[-1] + 1)
        else:
            cum.append(cum[-1] + d)
    return {
        "packets": len(c),
        "counter_first": c[0] if c else None,
        "counter_last": c[-1] if c else None,
        "high_bytes": dict(high),
        "unique_counters_16": len(set(c)),
        "low_byte_wraps": len(wraps),
        "low_byte_wrap_indices": wraps,
        "contiguous_deltas": sum(1 for d in low_deltas if d == 1),
        "duplicates": dups,
        "gap_count": len(gaps),
        "gap_indices": gaps,
        "out_of_order": len(backward),
        "large_forward_gaps": len(big_forward),
        "nonunit_16_deltas": {str(k): v for k, v in nonunit16.items()},
        "cumulative_last": cum[-1] if cum else 0,
        "effective_width_bits": 8 if len(high) == 1 else 16,
    }


def interval_stats(times, cluster_gap=0.005, long_gap=0.060):
    dt = [times[i] - times[i - 1] for i in range(1, len(times))]
    if not dt:
        return {"n": 0}
    # arrival clusters: runs of consecutive gaps below cluster_gap
    clusters = []
    cur = 1
    for x in dt:
        if x < cluster_gap:
            cur += 1
        else:
            clusters.append(cur)
            cur = 1
    clusters.append(cur)
    multi = [c for c in clusters if c > 1]
    return {
        "n": len(dt),
        "mean_ms": mean(dt) * 1e3,
        "median_ms": percentile(dt, 50) * 1e3,
        "p1_ms": percentile(dt, 1) * 1e3,
        "p5_ms": percentile(dt, 5) * 1e3,
        "p25_ms": percentile(dt, 25) * 1e3,
        "p75_ms": percentile(dt, 75) * 1e3,
        "p95_ms": percentile(dt, 95) * 1e3,
        "p99_ms": percentile(dt, 99) * 1e3,
        "min_ms": min(dt) * 1e3,
        "max_ms": max(dt) * 1e3,
        "std_ms": pstdev(dt) * 1e3,
        "frac_lt_2ms": sum(1 for x in dt if x < 0.002) / len(dt),
        "frac_lt_5ms": sum(1 for x in dt if x < 0.005) / len(dt),
        "frac_lt_10ms": sum(1 for x in dt if x < 0.010) / len(dt),
        "frac_gt_60ms": sum(1 for x in dt if x > long_gap) / len(dt),
        "clusters_total": len(clusters),
        "clusters_multi": len(multi),
        "cluster_max": max(clusters),
        "packets_in_multi_clusters": sum(multi),
        "gaps_gt_60ms": [(round(times[i], 3), round(dt[i], 3))
                         for i in range(len(dt)) if dt[i] > long_gap],
    }


# --------------------------------------------------------------------------
# still-window detection
# --------------------------------------------------------------------------

def detect_static_windows(acc):
    """Find still segments from accelerometer variance and |a| near gravity.

    Pass 1: a packet is a variance candidate when the centred 0.30 s window
    has per-axis std <= 80 LSB and |a| std <= 60 LSB.  The median of the
    candidate window mean magnitudes is used as this session's resting |g|
    estimate (no hard-coded unit scale).
    Pass 2: keep candidates whose window mean |a| is within +-7 % of that
    estimate.  Merge runs separated by <= 0.10 s and keep >= 0.5 s.
    The first second after stream start is skipped: the capture begins with a
    connection transient (see the report's startup line).
    """
    t = [p["t"] for p in acc]
    v = [p["mean"] for p in acc]
    m = [p["mag"] for p in acc]
    n = len(acc)
    cand = [False] * n
    win_mean = [0.0] * n
    cand_means = []
    for i in range(n):
        if t[i] - STILL_HALF_WINDOW < STILL_START_SKIP:
            continue
        lo = bisect.bisect_left(t, t[i] - STILL_HALF_WINDOW)
        hi = bisect.bisect_right(t, t[i] + STILL_HALF_WINDOW)
        if hi - lo < STILL_MIN_PACKETS:
            continue
        seg = v[lo:hi]
        mm = m[lo:hi]
        axis_std = max(pstdev([s[k] for s in seg]) for k in range(3))
        mag_std = pstdev(mm)
        wm = mean(mm)
        win_mean[i] = wm
        if axis_std <= STILL_AXIS_STD_MAX and mag_std <= STILL_MAG_STD_MAX:
            cand[i] = True
            cand_means.append(wm)
    g_est = st.median(cand_means) if cand_means else st.median(m)
    lo_band, hi_band = g_est * (1 - STILL_MAG_BAND), g_est * (1 + STILL_MAG_BAND)
    still = [cand[i] and lo_band <= win_mean[i] <= hi_band for i in range(n)]

    raw_segs = []
    start = None
    for i, f in enumerate(still):
        if f and start is None:
            start = i
        if not f and start is not None:
            raw_segs.append([start, i - 1])
            start = None
    if start is not None:
        raw_segs.append([start, n - 1])
    merged = []
    for s, e in raw_segs:
        if merged and t[s] - t[merged[-1][1]] <= STILL_MERGE_GAP:
            merged[-1][1] = e
        else:
            merged.append([s, e])
    windows = [(s, e) for s, e in merged if t[e] - t[s] >= STILL_MIN_DURATION]
    return {
        "windows": windows,
        "g_est": g_est,
        "band": (lo_band, hi_band),
        "candidates": len(cand_means),
        "thresholds": {
            "half_window_s": STILL_HALF_WINDOW,
            "axis_std_max_lsb": STILL_AXIS_STD_MAX,
            "mag_std_max_lsb": STILL_MAG_STD_MAX,
            "mag_band_pct": STILL_MAG_BAND * 100,
            "merge_gap_s": STILL_MERGE_GAP,
            "min_duration_s": STILL_MIN_DURATION,
            "start_skip_s": STILL_START_SKIP,
        },
    }


def motion_segments(acc, windows):
    """Complement of the static windows, as packet-index ranges."""
    segs = []
    prev = -1
    for s, e in windows:
        if s > prev + 1:
            segs.append((prev + 1, s - 1))
        prev = e
    if prev < len(acc) - 1:
        segs.append((prev + 1, len(acc) - 1))
    return segs


# --------------------------------------------------------------------------
# gyro alignment
# --------------------------------------------------------------------------

def map_gyro_to_accel(acc, gyr):
    """Align EA04 packets to the EA03 device timeline.

    Both streams share the same device counter sequence.  In the captured
    session the low bytes match and EA04 simply starts N packets later.  If
    that check fails, fall back to nearest arrival.
    """
    if not gyr:
        return {"method": "none", "offset": None, "mapping": [], "matched": False}
    low_a = [p["counter"] & 0xFF for p in acc]
    low_g = [p["counter"] & 0xFF for p in gyr]
    off = (low_g[0] - low_a[0]) % 256
    if off > 128:
        off -= 256
    mapping = [gi + off for gi in range(len(gyr))]
    ok = all(0 <= ai < len(acc) and low_a[ai] == low_g[gi]
             for gi, ai in enumerate(mapping))
    if ok:
        missing_start = max(mapping[0], 0)
        missing_end = (len(acc) - 1) - mapping[-1]
        return {
            "method": "counter",
            "offset": off,
            "mapping": mapping,
            "matched": True,
            "missing_start": missing_start,
            "missing_end": missing_end,
        }
    # fallback: nearest arrival time
    arr_a = [p["arrival"] for p in acc]
    mapping = []
    for g in gyr:
        idx = bisect.bisect_left(arr_a, g["arrival"])
        idx = min(max(idx, 1), len(arr_a) - 1)
        choose = idx if abs(arr_a[idx] - g["arrival"]) < abs(arr_a[idx - 1] - g["arrival"]) else idx - 1
        mapping.append(choose)
    return {"method": "arrival", "offset": None, "mapping": mapping, "matched": False}


# --------------------------------------------------------------------------
# window metrics
# --------------------------------------------------------------------------

def block_mean_std(residuals, times, block_s, anchor=0.0):
    """Std of block means of a residual series (low-frequency component)."""
    blocks = {}
    for t, r in zip(times, residuals):
        blocks.setdefault(int(math.floor((t - anchor) / block_s)), []).append(r)
    bm = [mean(v) for v in blocks.values() if len(v) >= 2]
    return pstdev(bm), len(bm)


def window_metrics(acc, gyr, windows, gyro_map, g_ref, t_samp):
    """Per-window gravity direction, residual, noise and gyro statistics."""
    out = []
    if not windows:
        return out
    u0 = unit([mean(acc[i]["mean"][k] for i in range(windows[0][0], windows[0][1] + 1))
               for k in range(3)])
    scale = G0 / g_ref
    for wi, (i0, i1) in enumerate(windows):
        idx = list(range(i0, i1 + 1))
        gv = [mean(acc[i]["mean"][k] for i in idx) for k in range(3)]
        gm = norm(gv)
        u = unit(gv)
        ang0 = angle_deg(u, u0)
        # raw samples and their approximate times, in acquisition order
        sam = []
        stimes = []
        for i in idx:
            sam.extend(acc[i]["samples"])
            stimes.extend(t_samp[i * 3:i * 3 + 3])
        res_own = [dot(s, u) * scale - G0 for s in sam]
        res_fix = [dot(s, u0) * scale - G0 for s in sam]
        mag_series = [norm(s) for s in sam]
        axis_noise = [diff_noise([s[ax] for s in sam]) for ax in range(3)]
        within_axis = [rms_over_sqrt2(
            [q for i in idx for q in
             (acc[i]["samples"][1][ax] - acc[i]["samples"][0][ax],
              acc[i]["samples"][2][ax] - acc[i]["samples"][1][ax])])
            for ax in range(3)]
        pkt_mags = [acc[i]["mag"] for i in idx]
        rec = {
            "index": wi,
            "t0": acc[i0]["t"],
            "t1": acc[i1]["t"],
            "duration": acc[i1]["t"] - acc[i0]["t"],
            "packets": len(idx),
            "samples": len(sam),
            "mean_mag_lsb": mean(pkt_mags),
            "mag_std_lsb": pstdev(pkt_mags),
            "angle_to_w0_deg": ang0,
            "res_own_mean": mean(res_own),
            "res_own_std": pstdev(res_own),
            "res_own_noise": diff_noise(res_own),
            "res_fixed_mean": mean(res_fix),
            "res_fixed_std": pstdev(res_fix),
            "mag_sample_std": pstdev(mag_series) * scale,
            "mag_noise": diff_noise(mag_series) * scale,
            "axis_noise_lsb": axis_noise,
            "axis_noise_mps2": [x * scale for x in axis_noise],
            "within_axis_lsb": within_axis,
            "within_axis_mps2": [x * scale for x in within_axis],
        }
        # low-frequency residual: block means at 0.1 / 0.5 / 1.0 s of the
        # packet-mean residual, blocks anchored at the window start
        if rec["duration"] >= 3.0:
            rec["block_means"] = {}
            pkt_t = [acc[i]["t"] for i in idx]
            pkt_res = [dot(acc[i]["mean"], u) * scale - G0 for i in idx]
            for bs in (0.1, 0.5, 1.0):
                sd, nb = block_mean_std(pkt_res, pkt_t, bs, anchor=pkt_t[0])
                rec["block_means"][str(bs)] = {"std": sd, "blocks": nb}
        # gyro in the same time window, mapped through the device counter
        gidx = [gi for gi, ai in enumerate(gyro_map["mapping"]) if i0 <= ai <= i1]
        if gidx:
            gmeans = [gyr[gi]["mean"] for gi in gidx]
            gsam = [s for gi in gidx for s in gyr[gi]["samples"]]
            axes = list(range(3))
            g_axis_noise = [diff_noise([s[ax] for s in gsam]) for ax in axes]
            g_within = [rms_over_sqrt2(
                [q for gi in gidx for q in
                 (gyr[gi]["samples"][1][ax] - gyr[gi]["samples"][0][ax],
                  gyr[gi]["samples"][2][ax] - gyr[gi]["samples"][1][ax])])
                for ax in axes]
            rec["gyro"] = {
                "packets": len(gidx),
                "bias_lsb": [mean(gm[ax] for gm in gmeans) for ax in axes],
                "pkt_std_lsb": [pstdev([gm[ax] for gm in gmeans]) for ax in axes],
                "sample_noise_lsb": g_axis_noise,
                "within_lsb": g_within,
                "bias_deg_s": [mean(gm[ax] for gm in gmeans) * GYRO_NOMINAL_DEG_PER_S_LSB
                               for ax in axes],
                "sample_noise_deg_s": [x * GYRO_NOMINAL_DEG_PER_S_LSB for x in g_axis_noise],
            }
        out.append(rec)
    return out


# --------------------------------------------------------------------------
# synthetic timing / loss checks (clearly labelled as synthetic)
# --------------------------------------------------------------------------

def half_sine_sim(T, vpk, dt, drop_at=None, detected=True):
    """Integrate a half-sine velocity profile with trapezoidal samples.

    Acceleration a(t) = vpk*pi/T*cos(pi*t/T) on [0, T].  If ``drop_at`` is
    given, three consecutive samples (one 30 ms EA03 packet) around that time
    are removed.  ``detected=True`` keeps the true device time (the counter
    gap is recognised, so the trapezoid spans the 40 ms hole); ``False``
    compresses the timeline by 30 ms (the missing packet is not accounted).
    Returns (rom, peak, analytic_rom, analytic_peak, end_velocity).
    """
    n = int(round(T / dt))
    ts = [i * dt for i in range(n + 1)]
    a = [vpk * math.pi / T * math.cos(math.pi * t / T) for t in ts]
    drop = set()
    if drop_at is not None:
        k = min(range(n - 1), key=lambda i: abs(ts[i] - drop_at))
        drop = {k, k + 1, k + 2}
    seen_t, seen_a = [], []
    gap_end = max(drop) if drop else None
    for i in range(n + 1):
        if i in drop:
            continue
        t = ts[i]
        if drop and not detected and i > gap_end:
            t -= 0.03
        seen_t.append(t)
        seen_a.append(a[i])
    v = [0.0]
    for i in range(1, len(seen_t)):
        v.append(v[-1] + 0.5 * (seen_a[i - 1] + seen_a[i]) * (seen_t[i] - seen_t[i - 1]))
    x = 0.0
    for i in range(1, len(seen_t)):
        x += 0.5 * (v[i - 1] + v[i]) * (seen_t[i] - seen_t[i - 1])
    true_rom = 2.0 * vpk * T / math.pi
    return x, max(v), true_rom, vpk, v[-1]


def timing_and_loss_budget():
    """Sample-rate / time-resolution and packet-loss contributions."""
    rows = []
    for name, T, vpk in PROFILES:
        a_pk = vpk * math.pi / T
        v_mean = 2.0 * vpk / math.pi
        for label, dt in (("100 Hz (3 samples/packet)", 0.01),
                          ("33.3 Hz (packet average)", 0.03)):
            rom, peak, true_rom, _, _ = half_sine_sim(T, vpk, dt)
            rows.append({
                "profile": name,
                "rate": label,
                "T": T,
                "v_peak": vpk,
                "v_mean": v_mean,
                "a_peak": a_pk,
                "true_rom": true_rom,
                "trapezoid_rom_err_mm": (rom - true_rom) * 1e3,
                "trapezoid_peak_err_mps": peak - vpk,
                # window start/end quantised to the nearest sample
                "mean_vel_timing_rms_mps": v_mean * (dt / math.sqrt(6.0)) / T,
                "mean_vel_timing_worst_mps": v_mean * dt / T,
                # peak and ROM extrema missed by at most dt/2
                "peak_sampling_err_mps": a_pk * dt * dt / 8.0,
                "rom_extrema_worst_mm": a_pk * dt * dt / 4.0 * 1e3,
            })
    loss_rows = []
    for name, T, vpk in PROFILES:
        for frac in (0.25, 0.5, 0.75):
            det = half_sine_sim(T, vpk, 0.01, drop_at=frac * T, detected=True)
            mis = half_sine_sim(T, vpk, 0.01, drop_at=frac * T, detected=False)
            loss_rows.append({
                "profile": name,
                "drop_at_fraction": frac,
                "detected_rom_err_mm": (det[0] - det[2]) * 1e3,
                "detected_peak_err_mps": det[1] - vpk,
                "missed_rom_err_mm": (mis[0] - mis[2]) * 1e3,
                "missed_peak_err_mps": mis[1] - vpk,
                "missed_end_velocity_mps": mis[4],
            })
    return rows, loss_rows


# --------------------------------------------------------------------------
# error budget
# --------------------------------------------------------------------------

def bias_budget():
    """Constant acceleration bias allowed by each L1 gate, for T=0.6 / 1.2 s."""
    rows = []
    specs = [
        ("ROM MAE <= 5 mm", "rom", GATES["rom_mae"]),
        ("ROM worst rep <= 10 mm", "rom", GATES["rom_worst"]),
        ("mean vel MAE <= 0.02 m/s", "mean", GATES["mean_vel_mae"]),
        ("peak vel MAE <= 0.05 m/s", "peak", GATES["peak_vel_mae"]),
    ]
    for label, mode, gate in specs:
        for T in (0.6, 1.2):
            if mode == "rom":
                b = gate / (0.5 * T * T)
            elif mode == "mean":
                b = gate / (0.5 * T)
            else:
                b = gate / T
            rows.append({
                "gate": label,
                "mode": mode,
                "T": T,
                "gate_value": gate,
                "b_max_mps2": b,
                "b_max_mg": b / G0 * 1e3,
                "b_max_nominal_lsb": b / NOMINAL_LSB_MPS2,
                "b_max_measured_lsb": None,  # filled from the session's measured |g| scale
            })
    return rows


def build_budget(scale, noise_proj, dt, interval, window_stats, reps):
    """All derived error-budget tables (quantization, noise, attitude, etc.)."""
    # 1 LSB constant bias
    quant = []
    for label, q in (("nominal 0.1 mg/LSB", NOMINAL_LSB_MPS2),
                     ("measured |g| scale", scale)):
        for T in (0.6, 1.2):
            quant.append({
                "scale": label,
                "lsb_mps2": q,
                "T": T,
                "dv_per_lsb_mps": q * T,
                "dx_per_lsb_mm": 0.5 * q * T * T * 1e3,
            })
    # required bias
    req = bias_budget()
    for row in req:
        row["b_max_measured_lsb"] = row["b_max_mps2"] / scale
        row["b_max_nominal_lsb"] = row["b_max_mps2"] / NOMINAL_LSB_MPS2
    # white-noise integration
    noise_rows = []
    for T in (0.6, 1.2):
        sv = noise_proj * math.sqrt(dt * T)
        sx = noise_proj * math.sqrt(dt * T ** 3 / 3.0)
        noise_rows.append({
            "T": T,
            "sigma_a": noise_proj,
            "sigma_v_mps": sv,
            "sigma_x_mm": sx * 1e3,
            "mean_vel_mae_mps": 0.8 * sv,
            "mean_vel_3sigma_mps": 3 * sv,
            "rom_mae_mm": 0.8 * sx * 1e3,
            "rom_3sigma_mm": 3 * sx * 1e3,
        })
    # uniform quantization noise (q/sqrt(12)), independent of bias
    quant_noise = []
    for label, q in (("nominal 0.1 mg/LSB", NOMINAL_LSB_MPS2),
                     ("measured |g| scale", scale)):
        sq = q / math.sqrt(12.0)
        for T in (0.6, 1.2):
            sx = sq * math.sqrt(dt * T ** 3 / 3.0)
            quant_noise.append({
                "scale": label,
                "sigma_q_mps2": sq,
                "T": T,
                "sigma_x_mm": sx * 1e3,
                "three_sigma_x_mm": 3 * sx * 1e3,
            })
    # low-frequency residual (0.5 s and 1.0 s block means of static residual)
    lf_rows = []
    for ws in window_stats:
        bm = ws.get("block_means")
        if not bm:
            continue
        lf_rows.append({
            "window": ws["index"],
            "t0": ws["t0"],
            "t1": ws["t1"],
            "block_0.1": bm["0.1"]["std"],
            "block_0.5": bm["0.5"]["std"],
            "block_1.0": bm["1.0"]["std"],
            "rom_err_0.5s_T0.6_mm": 0.5 * bm["0.5"]["std"] * 0.6 ** 2 * 1e3,
            "rom_err_1.0s_T1.2_mm": 0.5 * bm["1.0"]["std"] * 1.2 ** 2 * 1e3,
        })
    # attitude / tilt budget: b = g0*(1-cos(theta))
    attitude = []
    for label, mode, gate in (("ROM MAE <= 5 mm", "rom", GATES["rom_mae"]),
                               ("ROM worst rep <= 10 mm", "rom", GATES["rom_worst"])):
        for T in (0.6, 1.2):
            b = gate / (0.5 * T * T)
            theta = math.degrees(math.acos(max(-1.0, min(1.0, 1.0 - b / G0))))
            attitude.append({
                "gate": label,
                "T": T,
                "b_max_mps2": b,
                "theta_max_deg": theta,
            })
    return {
        "quantization": quant,
        "quantization_noise": quant_noise,
        "required_bias": req,
        "noise_integration": noise_rows,
        "low_frequency": lf_rows,
        "attitude": attitude,
    }


# --------------------------------------------------------------------------
# session analysis
# --------------------------------------------------------------------------

def analyse_session(path):
    path = os.path.abspath(path)
    with open(path, "r", encoding="utf-8") as f:
        session = json.load(f)
    result = {
        "path": path,
        "sha256": sha256_file(path),
        "size_bytes": os.path.getsize(path),
        "device": session.get("device"),
        "schema": session.get("schema"),
        "startedAt": session.get("startedAt"),
        "savedAt": session.get("savedAt"),
        "raw_entries": len(session.get("raw", [])),
        "reps": [],
    }
    # rep summaries (present in schema 1 and 2)
    for rep in session.get("reps", []):
        samples = rep.get("samples", [])
        rec = {
            "index": rep.get("index"),
            "distance": rep.get("distance"),
            "meanVelocity": rep.get("meanVelocity"),
            "peakVelocity": rep.get("peakVelocity"),
            "duration": rep.get("duration"),
            "sample_count": len(samples),
        }
        if len(samples) >= 3:
            span = samples[-1]["t"] - samples[0]["t"]
            rec["sample_hz"] = (len(samples) - 1) / span if span > 0 else None
            rec["mean_sample_spacing"] = span / (len(samples) - 1)
        result["reps"].append(rec)
    dists = [r["distance"] for r in result["reps"] if r["distance"] is not None]
    if dists:
        result["reps_summary"] = {
            "count": len(dists),
            "mean_distance": mean(dists),
            "std_distance": st.stdev(dists) if len(dists) > 1 else 0.0,
            "amplitude_cv": (st.stdev(dists) / mean(dists)) if len(dists) > 1 else 0.0,
            "min_distance": min(dists),
            "max_distance": max(dists),
        }
    raw = session.get("raw", [])
    if not raw:
        result["raw_note"] = "no raw packets (schema 1); raw analysis skipped"
        return result

    acc, acc_info = build_stream(raw, "a")
    gyr, gyr_info = build_stream(raw, "g")
    result["decode"] = {"accel": acc_info, "gyro": gyr_info,
                        "accel_packets": len(acc), "gyro_packets": len(gyr)}
    if not acc:
        result["raw_note"] = "raw entries contain no EA03 accelerometer packets"
        return result

    # --- counters / packet integrity
    c_acc = counter_stats(acc)
    c_gyr = counter_stats(gyr) if gyr else None
    result["counter"] = {"accel": c_acc, "gyro": c_gyr}

    # --- arrival / saved-time interval statistics
    result["intervals"] = {
        "arrival_accel": interval_stats([p["arrival"] for p in acc]),
        "arrival_gyro": interval_stats([p["arrival"] for p in gyr]) if gyr else None,
        "t_accel": interval_stats([p["t"] for p in acc]),
        "t_gyro": interval_stats([p["t"] for p in gyr]) if gyr else None,
    }
    result["t_vs_arrival"] = {
        "accel_max_abs_diff": max(abs(p["t"] - p["arrival"]) for p in acc),
        "accel_rms_diff": math.sqrt(mean((p["t"] - p["arrival"]) ** 2 for p in acc)),
        "gyro_max_abs_diff": (max(abs(p["t"] - p["arrival"]) for p in gyr) if gyr else None),
    }

    # --- static windows
    det = detect_static_windows(acc)
    windows = det["windows"]
    g_ref = mean(acc[i]["mag"] for s, e in windows for i in range(s, e + 1))
    scale = G0 / g_ref
    result["still"] = {
        "g_est_lsb": det["g_est"],
        "band_lsb": det["band"],
        "g_ref_lsb": g_ref,
        "scale_mps2_per_lsb": scale,
        "implied_mg_per_lsb": scale / G0 * 1e3,
        "nominal_mg_per_lsb": NOMINAL_MG_PER_LSB,
        "thresholds": det["thresholds"],
        "candidate_windows": det["candidates"],
    }
    early = [p for p in acc if p["t"] < 1.0]
    if early:
        result["startup"] = {
            "t_end": 1.0,
            "packets": len(early),
            "mag_min_lsb": min(p["mag"] for p in early),
            "mag_max_lsb": max(p["mag"] for p in early),
            "anomalous_packets": sum(1 for p in early
                                     if abs(p["mag"] - g_ref) > 0.15 * g_ref),
        }
    t_samp = sample_times(acc)
    gyro_map = map_gyro_to_accel(acc, gyr)
    result["gyro_align"] = {k: v for k, v in gyro_map.items() if k != "mapping"}
    wstats = window_metrics(acc, gyr, windows, gyro_map, g_ref, t_samp)
    result["windows"] = wstats
    # Slow drift inside the longest still window: 2 s chunks anchored at t0.
    if wstats:
        longest = max(range(len(wstats)), key=lambda i: wstats[i]["duration"])
        i0, i1 = windows[longest]
        u_long = unit([mean(acc[i]["mean"][k] for i in range(i0, i1 + 1)) for k in range(3)])
        chunks = []
        t_start = acc[i0]["t"]
        t_end = acc[i1]["t"]
        t0c = t_start
        while t0c + 1.0 <= t_end:
            ii = [i for i in range(i0, i1 + 1) if t0c <= acc[i]["t"] < t0c + 2.0]
            if ii:
                gv = [mean(acc[i]["mean"][k] for i in ii) for k in range(3)]
                chunks.append({
                    "t0": t0c,
                    "t1": min(t0c + 2.0, t_end),
                    "packets": len(ii),
                    "mean_mag_lsb": mean(acc[i]["mag"] for i in ii),
                    "res_own_mean": mean(dot(acc[i]["mean"], unit(gv)) * scale - G0 for i in ii),
                    "angle_to_window_deg": angle_deg(gv, u_long),
                })
            t0c += 2.0
        result["subwindow_drift"] = {"window": longest, "chunks": chunks}

    # --- clock / rate
    idx = list(range(len(acc)))
    slope_arr, _, res_arr = linear_fit(idx, [p["arrival"] for p in acc])
    slope_t, _, res_t = linear_fit(idx, [p["t"] for p in acc])
    # local slopes for window and motion segments
    segs = []
    for s, e in windows:
        segs.append({"kind": "rest", "i0": s, "i1": e})
    for s, e in motion_segments(acc, windows):
        segs.append({"kind": "motion", "i0": s, "i1": e})
    segs.sort(key=lambda x: x["i0"])
    local_slopes = []
    for si, seg in enumerate(segs):
        if seg["i1"] - seg["i0"] + 1 < 15:
            continue
        ii = list(range(seg["i0"], seg["i1"] + 1))
        s_arr, _, _ = linear_fit(ii, [acc[i]["arrival"] for i in ii])
        s_t, _, _ = linear_fit(ii, [acc[i]["t"] for i in ii])
        local_slopes.append({
            "kind": seg["kind"],
            "t0": acc[seg["i0"]]["t"],
            "t1": acc[seg["i1"]]["t"],
            "packets": len(ii),
            "arrival_slope": s_arr,
            "t_slope": s_t,
        })
    rest_arr_slopes = [x["arrival_slope"] for x in local_slopes if x["kind"] == "rest"]
    all_arr_slopes = [x["arrival_slope"] for x in local_slopes]
    ref_interval = st.median(all_arr_slopes) if all_arr_slopes else slope_arr
    for seg in local_slopes:
        seg["t_vs_ref_pct"] = (seg["t_slope"] / ref_interval - 1.0) * 100.0
        seg["arrival_vs_ref_pct"] = (seg["arrival_slope"] / ref_interval - 1.0) * 100.0
    # rep-level time scale from the archived rep waveforms
    rep_clock = []
    for rep in result["reps"]:
        sp = rep.get("mean_sample_spacing")
        if sp:
            deviation = sp / ref_interval - 1.0
            rep_clock.append({
                "index": rep["index"],
                "samples": rep["sample_count"],
                "sample_hz": rep["sample_hz"],
                "mean_spacing_s": sp,
                "dev_vs_ref_pct": deviation * 100.0,
                # A uniform time-scale error k enters twice in displacement:
                # v integrates over dt (x k) and x integrates v (another x k),
                # so ROM scales with k^2 while mean/peak velocity scale with k.
                "rom_shift_mm": ((1.0 + deviation) ** 2 - 1.0) * rep["distance"] * 1e3,
                "mean_vel_shift_mps": deviation * rep["meanVelocity"],
                "peak_vel_shift_mps": deviation * rep["peakVelocity"],
            })
    # time-scale error allowed by each gate, relative to the typical rep size
    clock_budget = None
    if result["reps"]:
        typical_dist = st.median([r["distance"] for r in result["reps"]])
        typical_mean = st.median([r["meanVelocity"] for r in result["reps"]])
        typical_peak = st.median([r["peakVelocity"] for r in result["reps"]])
        clock_budget = {
            "typical_distance_m": typical_dist,
            "typical_mean_velocity_mps": typical_mean,
            "typical_peak_velocity_mps": typical_peak,
            "rom_mae_distance_rel_pct": GATES["rom_mae"] / typical_dist * 100.0,
            "rom_worst_distance_rel_pct": GATES["rom_worst"] / typical_dist * 100.0,
            # Solve (1 + k)^2 - 1 = allowed distance relative error for k.
            "rom_mae_time_scale_pct": (math.sqrt(1.0 + GATES["rom_mae"] / typical_dist) - 1.0) * 100.0,
            "rom_worst_time_scale_pct": (math.sqrt(1.0 + GATES["rom_worst"] / typical_dist) - 1.0) * 100.0,
            "mean_vel_time_scale_pct": GATES["mean_vel_mae"] / typical_mean * 100.0,
            "peak_vel_time_scale_pct": GATES["peak_vel_mae"] / typical_peak * 100.0,
        }
    # within-packet vs between-packet step RMS: are the 3 samples consecutive?
    def step_rms(packet_indices):
        within, between = [], []
        for i in packet_indices:
            if i <= 0 or i >= len(acc) - 1:
                continue
            s0 = acc[i]["samples"]
            sm = acc[i - 1]["samples"]
            sp = acc[i + 1]["samples"]
            for ax in range(3):
                within.extend([s0[1][ax] - s0[0][ax], s0[2][ax] - s0[1][ax]])
                between.extend([s0[0][ax] - sm[2][ax], sp[0][ax] - s0[2][ax]])
        return (math.sqrt(mean(x * x for x in within)) if within else 0.0,
                math.sqrt(mean(x * x for x in between)) if between else 0.0,
                len(within))
    rest_idx = [i for s, e in windows for i in range(s, e + 1)]
    motion_idx = [i for s, e in motion_segments(acc, windows) for i in range(s, e + 1)]
    rest_steps = step_rms(rest_idx)
    motion_steps = step_rms(motion_idx)
    result["timing"] = {
        "arrival_slope": slope_arr,
        "t_slope": slope_t,
        "arrival_ols_resid_rms_ms": pstdev(res_arr) * 1e3,
        "arrival_ols_resid_max_ms": max(abs(x) for x in res_arr) * 1e3,
        "t_ols_resid_rms_ms": pstdev(res_t) * 1e3,
        "t_ols_resid_max_ms": max(abs(x) for x in res_t) * 1e3,
        "arrival_span_s": acc[-1]["arrival"] - acc[0]["arrival"],
        "t_span_s": acc[-1]["t"] - acc[0]["t"],
        "packet_rate_from_arrival_global": 1.0 / slope_arr,
        "packet_rate_from_t_global": 1.0 / slope_t,
        "sample_rate_from_arrival_global": 3.0 / slope_arr,
        "sample_rate_from_t_global": 3.0 / slope_t,
        "ref_interval_s": ref_interval,
        "packet_rate_ref": 1.0 / ref_interval,
        "sample_rate_ref": 3.0 / ref_interval,
        "ref_from_rest_slopes_s": st.median(rest_arr_slopes) if rest_arr_slopes else None,
        "ref_from_all_local_slopes_s": ref_interval,
        "segments": local_slopes,
        "rep_clock": rep_clock,
        "clock_budget": clock_budget,
        "step_rms_rest_lsb": {"within": rest_steps[0], "between": rest_steps[1], "n": rest_steps[2]},
        "step_rms_motion_lsb": {"within": motion_steps[0], "between": motion_steps[1], "n": motion_steps[2]},
    }

    # --- budget tables
    noise_proj = st.median([w["res_own_noise"] for w in wstats]) if wstats else 0.0
    dt = ref_interval / 3.0
    budget = build_budget(scale, noise_proj, dt, ref_interval, wstats, result["reps"])
    # rest-to-rest direction changes, mapped to reps when counts allow
    angles = []
    for i in range(len(wstats) - 1):
        a = [mean(acc[j]["mean"][k] for j in range(windows[i][0], windows[i][1] + 1)) for k in range(3)]
        b = [mean(acc[j]["mean"][k] for j in range(windows[i + 1][0], windows[i + 1][1] + 1)) for k in range(3)]
        angles.append({"from_window": i, "to_window": i + 1,
                       "t0": wstats[i]["t0"], "t1": wstats[i + 1]["t1"],
                       "angle_deg": angle_deg(a, b)})
    if result["reps"] and len(angles) >= len(result["reps"]):
        for rep, ang in zip(result["reps"], angles[-len(result["reps"]):]):
            ang["rep_index"] = rep["index"]
    budget["rest_to_rest_angles"] = angles
    if wstats:
        budget["gyro_summary"] = {
            "bias_min_lsb": [min(w["gyro"]["bias_lsb"][k] for w in wstats if "gyro" in w) for k in range(3)],
            "bias_max_lsb": [max(w["gyro"]["bias_lsb"][k] for w in wstats if "gyro" in w) for k in range(3)],
            "bias_drift_lsb": [
                max(w["gyro"]["bias_lsb"][k] for w in wstats if "gyro" in w)
                - min(w["gyro"]["bias_lsb"][k] for w in wstats if "gyro" in w)
                for k in range(3)],
            "noise_min_lsb": [min(w["gyro"]["sample_noise_lsb"][k] for w in wstats if "gyro" in w) for k in range(3)],
            "noise_max_lsb": [max(w["gyro"]["sample_noise_lsb"][k] for w in wstats if "gyro" in w) for k in range(3)],
            "pkt_std_min_lsb": [min(w["gyro"]["pkt_std_lsb"][k] for w in wstats if "gyro" in w) for k in range(3)],
            "pkt_std_max_lsb": [max(w["gyro"]["pkt_std_lsb"][k] for w in wstats if "gyro" in w) for k in range(3)],
            "nominal_deg_per_s_per_lsb": GYRO_NOMINAL_DEG_PER_S_LSB,
        }
    result["budget"] = budget

    # --- timing / loss synthetic checks
    t_rows, l_rows = timing_and_loss_budget()
    result["time_resolution"] = t_rows
    result["packet_loss"] = l_rows
    result["loss_observed"] = {
        "accel_gap_count": c_acc["gap_count"],
        "accel_duplicates": c_acc["duplicates"],
        "accel_out_of_order": c_acc["out_of_order"],
        "gyro_gap_count": c_gyr["gap_count"] if c_gyr else None,
        "gyro_duplicates": c_gyr["duplicates"] if c_gyr else None,
        "gyro_out_of_order": c_gyr["out_of_order"] if c_gyr else None,
    }
    return result


# --------------------------------------------------------------------------
# human-readable report
# --------------------------------------------------------------------------

def fmt_list(xs, nd=2):
    return "[" + ", ".join(f"{rnd(x, nd):+.{nd}f}" if isinstance(x, float) else str(x) for x in xs) + "]"


def render_session(res):
    lines = []
    a = lines.append
    a("=" * 78)
    a("MFX ERROR BUDGET / SENSOR ANALYSIS")
    a("=" * 78)
    a(f"file      : {res['path']}")
    a(f"sha256    : {res['sha256']}")
    a(f"size      : {res['size_bytes']} bytes")
    a(f"device    : {res.get('device')}  schema={res.get('schema')}")
    a(f"startedAt : {res.get('startedAt')}  savedAt={res.get('savedAt')}")
    a(f"raw entries: {res['raw_entries']}  reps: {len(res['reps'])}")
    if "raw_note" in res:
        a(f"NOTE: {res['raw_note']}")
        if res.get("reps_summary"):
            rs = res["reps_summary"]
            a(f"reps: n={rs['count']} mean dist={rs['mean_distance']:.4f} m "
              f"sd={rs['std_distance']:.4f} m CV={rs['amplitude_cv']*100:.2f} %")
        return "\n".join(lines) + "\n"

    # reps summary
    if res.get("reps_summary"):
        rs = res["reps_summary"]
        a(f"reps      : n={rs['count']} mean dist={rs['mean_distance']:.4f} m "
          f"sd={rs['std_distance']:.4f} m CV={rs['amplitude_cv']*100:.2f} %")
        a("  index  dist_m   mean_v   peak_v   dur_s  samples  sample_hz  mean_spacing_s")
        for rep in res["reps"]:
            a(f"  {rep['index']:>5}  {rep['distance']:.4f}  {rep['meanVelocity']:.3f}  "
              f"{rep['peakVelocity']:.3f}  {rep['duration']:.3f}  {rep['sample_count']:>7}  "
              f"{(rep.get('sample_hz') or 0):8.2f}  {(rep.get('mean_sample_spacing') or 0):.6f}")
        a("  NOTE: the archived rep waveforms are at packet rate (~33 Hz); the raw packets")
        a("        carry three consecutive ~100 Hz samples each (see section 4).")
    a("")

    # 1. packets / counters
    a("-- 1. PACKETS, COUNTERS, TIMING " + "-" * 45)
    ca, cg = res["counter"]["accel"], res["counter"]["gyro"]
    a("kind  packets  first_ctr  last_ctr  high_bytes         unique16  wraps  contig  dup  gap  ooo  16b_nonunit")
    for name, c in (("a", ca), ("g", cg)):
        if not c:
            continue
        a(f"{name:>4}  {c['packets']:>7}  {c['counter_first']:>9}  {c['counter_last']:>8}  "
          f"{str(c['high_bytes']):<17}  {c['unique_counters_16']:>8}  {c['low_byte_wraps']:>5}  "
          f"{c['contiguous_deltas']:>6}  {c['duplicates']:>3}  {c['gap_count']:>3}  "
          f"{c['out_of_order']:>3}  {c['nonunit_16_deltas']}")
    for name, c in (("a", ca), ("g", cg)):
        if not c:
            continue
        a(f"  {name}: effective counter width {c['effective_width_bits']} bit; "
          f"low-byte wraps at packet indices {c['low_byte_wrap_indices'][:10]}"
          f"{' ...' if len(c['low_byte_wrap_indices']) > 10 else ''}")
    ga = res.get("gyro_align", {})
    if ga:
        a(f"  gyro aligned by {ga.get('method')}: offset={ga.get('offset')} packet(s); "
          f"matched={ga.get('matched')}; missing at start={ga.get('missing_start')}, "
          f"end={ga.get('missing_end')}")
    a(f"  t vs arrival: accel max|t-arrival|={res['t_vs_arrival']['accel_max_abs_diff']*1e3:.1f} ms, "
      f"rms={res['t_vs_arrival']['accel_rms_diff']*1e3:.1f} ms; "
      f"gyro max|t-arrival|={(res['t_vs_arrival']['gyro_max_abs_diff'] or 0)*1e3:.4f} ms")
    a("")
    ia = res["intervals"]["arrival_accel"]
    ig = res["intervals"]["arrival_gyro"]
    a("arrival interval stats (ms):")
    a("kind   n     mean   median    p1     p5    p25    p75    p95    p99    max   <2ms%  <10ms%  >60ms%  clusters max_size")
    for name, s in (("a", ia), ("g", ig)):
        if not s:
            continue
        a(f"{name:>4}  {s['n']:>5}  {s['mean_ms']:6.2f}  {s['median_ms']:6.2f}  {s['p1_ms']:5.2f}  "
          f"{s['p5_ms']:5.2f}  {s['p25_ms']:5.2f}  {s['p75_ms']:5.2f}  {s['p95_ms']:5.2f}  "
          f"{s['p99_ms']:5.2f}  {s['max_ms']:6.2f}  {s['frac_lt_2ms']*100:5.2f}  "
          f"{s['frac_lt_10ms']*100:6.2f}  {s['frac_gt_60ms']*100:6.2f}  {s['clusters_multi']:>8}  {s['cluster_max']:>8}")
    a(f"  accel arrival gaps >60 ms: {len(ia['gaps_gt_60ms'])}; "
      f"max {ia['max_ms']:.1f} ms; clusters>1: {ia['clusters_multi']}, "
      f"packets in them: {ia['packets_in_multi_clusters']}")
    a("")
    tm = res["timing"]
    a("device clock vs BLE arrival (accel):")
    a(f"  OLS arrival slope {tm['arrival_slope']*1e3:.4f} ms/pkt -> {tm['packet_rate_from_arrival_global']:.3f} pkt/s, "
      f"{tm['sample_rate_from_arrival_global']:.2f} samp/s; resid rms={tm['arrival_ols_resid_rms_ms']:.2f} ms, "
      f"max={tm['arrival_ols_resid_max_ms']:.2f} ms")
    a(f"  OLS t slope       {tm['t_slope']*1e3:.4f} ms/pkt -> {tm['packet_rate_from_t_global']:.3f} pkt/s, "
      f"{tm['sample_rate_from_t_global']:.2f} samp/s; resid rms={tm['t_ols_resid_rms_ms']:.2f} ms, "
      f"max={tm['t_ols_resid_max_ms']:.2f} ms")
    a(f"  spans: arrival {tm['arrival_span_s']:.4f} s, t {tm['t_span_s']:.4f} s")
    a(f"  local-arrival reference interval (median of segment slopes): {tm['ref_interval_s']*1e3:.4f} ms/pkt "
      f"-> {tm['packet_rate_ref']:.3f} pkt/s, {tm['sample_rate_ref']:.2f} samp/s; "
      f"rest-only median {tm['ref_from_rest_slopes_s']*1e3:.4f} ms/pkt")
    sr = tm["step_rms_rest_lsb"]
    sm = tm["step_rms_motion_lsb"]
    a(f"  sample progression (all axes, LSB): rest within-packet step rms {sr['within']:.2f} vs between-packet "
      f"{sr['between']:.2f}; motion within {sm['within']:.2f} vs between {sm['between']:.2f}")
    a("  -> the 3 samples in a packet advance like consecutive ~10 ms samples; "
      "packet rate ~33.3 Hz, sample rate ~100 Hz")
    a("")
    a("clock scale by segment (t slope vs local-arrival reference):")
    a("  kind    t0       t1       n    t_slope(ms)  arr_slope(ms)  t_vs_ref%  arr_vs_ref%")
    for seg in tm["segments"]:
        a(f"  {seg['kind']:<6}  {seg['t0']:7.2f}  {seg['t1']:7.2f}  {seg['packets']:>4}  "
          f"{seg['t_slope']*1e3:10.4f}  {seg['arrival_slope']*1e3:12.4f}  "
          f"{seg['t_vs_ref_pct']:+8.2f}  {seg['arrival_vs_ref_pct']:+10.2f}")
    if tm["rep_clock"]:
        a("archived rep waveforms: time scale and equivalent output shift")
        a("  rep  samples  sample_hz  spacing_s  dev_vs_ref%  ROM_shift_mm  meanV_shift_mps  peakV_shift_mps")
        for rc in tm["rep_clock"]:
            a(f"  {rc['index']:>3}  {rc['samples']:>7}  {rc['sample_hz']:9.2f}  {rc['mean_spacing_s']:.6f}  "
              f"{rc['dev_vs_ref_pct']:+10.2f}  {rc['rom_shift_mm']:+12.2f}  "
              f"{rc['mean_vel_shift_mps']:+15.4f}  {rc['peak_vel_shift_mps']:+15.4f}")
    cb = tm.get("clock_budget")
    if cb:
        a(f"  allowed time-scale error for the L1 gates (typical rep {cb['typical_distance_m']:.4f} m, "
          f"{cb['typical_mean_velocity_mps']:.3f} m/s mean, {cb['typical_peak_velocity_mps']:.3f} m/s peak):")
        a(f"    ROM MAE 5 mm: time scale {cb['rom_mae_time_scale_pct']:.2f}% "
          f"(distance {cb['rom_mae_distance_rel_pct']:.2f}%) | "
          f"ROM worst 10 mm: time scale {cb['rom_worst_time_scale_pct']:.2f}% "
          f"(distance {cb['rom_worst_distance_rel_pct']:.2f}%) | "
          f"mean vel 0.02 m/s: {cb['mean_vel_time_scale_pct']:.2f}% | "
          f"peak vel 0.05 m/s: {cb['peak_vel_time_scale_pct']:.2f}%")
    a("")

    # 2. static windows
    a("-- 2. STILL WINDOWS: NOISE, BIAS, DRIFT " + "-" * 40)
    stl = res["still"]
    a(f"detector: centred +-{stl['thresholds']['half_window_s']:.2f} s window; "
      f"axis std<={stl['thresholds']['axis_std_max_lsb']:.0f} LSB, |a| std<={stl['thresholds']['mag_std_max_lsb']:.0f} LSB; "
      f"|a| band {stl['band_lsb'][0]:.0f}-{stl['band_lsb'][1]:.0f} LSB "
      f"(from candidate median {stl['g_est_lsb']:.0f} LSB, +-{stl['thresholds']['mag_band_pct']:.0f}%)")
    a(f"resting |g| (still packets): {stl['g_ref_lsb']:.2f} LSB -> scale {stl['scale_mps2_per_lsb']*1e3:.4f} (m/s^2)/LSB "
      f"= {stl['implied_mg_per_lsb']:.4f} mg/LSB (protocol nominal {stl['nominal_mg_per_lsb']:.1f} mg/LSB)")
    if res.get("startup"):
        su = res["startup"]
        a(f"startup transient: first {su['packets']} packets (t<{su['t_end']:.0f} s) |a| range "
          f"{su['mag_min_lsb']:.0f}..{su['mag_max_lsb']:.0f} LSB, "
          f"{su['anomalous_packets']} packets >15% off resting |g|; skipped by the detector")
    a("")
    a("win  t0      t1      n    mean|a|  std|a|  angW0   res_own_mean  res_own_std  res_fix_mean  res_fix_std")
    a("                                     LSB     LSB    deg      m/s^2        m/s^2        m/s^2         m/s^2")
    for w in res["windows"]:
        a(f"W{w['index']}  {w['t0']:6.2f}  {w['t1']:6.2f}  {w['packets']:>4}  {w['mean_mag_lsb']:7.1f}  {w['mag_std_lsb']:6.1f}  "
          f"{w['angle_to_w0_deg']:6.2f}  {w['res_own_mean']:+10.4f}  {w['res_own_std']:10.4f}  "
          f"{w['res_fixed_mean']:+11.4f}  {w['res_fixed_std']:11.4f}")
    a("  res_own = projected onto the window's own mean gravity direction (magnitude/scale stability);")
    a("  res_fix = projected onto W0's direction (includes attitude change).")
    a("")
    if res.get("subwindow_drift"):
        sw = res["subwindow_drift"]
        a(f"slow drift inside the longest still window W{sw['window']} (2 s chunks):")
        a("  t0      t1      n   mean|a|  res_own_mean  angle_to_window")
        for ch in sw["chunks"]:
            a(f"  {ch['t0']:6.2f}  {ch['t1']:6.2f}  {ch['packets']:>3}  {ch['mean_mag_lsb']:7.1f}  "
              f"{ch['res_own_mean']:+12.4f}  {ch['angle_to_window_deg']:14.2f}")
        a("")
    a("per-axis noise (LSB) and projected-residual noise (m/s^2):")
    a("win  axis_noise_step(x,y,z)  within_packet(x,y,z)  res_own_noise  res_own_std  |a|_std  |a|_noise")
    for w in res["windows"]:
        ax = ",".join(f"{x:5.1f}" for x in w["axis_noise_lsb"])
        wi = ",".join(f"{x:5.1f}" for x in w["within_axis_lsb"])
        a(f"W{w['index']}  [{ax}]  [{wi}]  {w['res_own_noise']:10.4f}  {w['res_own_std']:10.4f}  "
          f"{w['mag_sample_std']:7.4f}  {w['mag_noise']:7.4f}")
    if any("block_means" in w for w in res["windows"]):
        a("")
        a("low-frequency residual (std of block means of res_own):")
        a("win  t0      t1      0.1s     0.5s     1.0s    ROM_eq(0.5s,T=0.6)  ROM_eq(1.0s,T=1.2)")
        for w in res["windows"]:
            bm = w.get("block_means")
            if not bm:
                continue
            a(f"W{w['index']}  {w['t0']:6.2f}  {w['t1']:6.2f}  {bm['0.1']['std']:7.4f}  {bm['0.5']['std']:7.4f}  "
              f"{bm['1.0']['std']:7.4f}  {0.5*bm['0.5']['std']*0.36*1e3:14.2f} mm  "
              f"{0.5*bm['1.0']['std']*1.44*1e3:14.2f} mm")
    if any("gyro" in w for w in res["windows"]):
        a("")
        a("static gyro (EA04; nominal 0.0305 deg/s/LSB, scale NOT verified):")
        a("win  n    bias_LSB(x,y,z)          bias_deg/s(x,y,z)         step_noise_LSB(x,y,z)  pkt_std_LSB(x,y,z)")
        for w in res["windows"]:
            g = w.get("gyro")
            if not g:
                continue
            a(f"W{w['index']}  {g['packets']:>3}  {fmt_list(g['bias_lsb'],2)}  {fmt_list(g['bias_deg_s'],3)}  "
              f"{fmt_list(g['sample_noise_lsb'],2)}  {fmt_list(g['pkt_std_lsb'],1)}")
        gs = res["budget"].get("gyro_summary")
        if gs:
            a(f"  bias range LSB: {fmt_list(gs['bias_min_lsb'],2)} .. {fmt_list(gs['bias_max_lsb'],2)}; "
              f"drift {fmt_list(gs['bias_drift_lsb'],2)} LSB")
            a(f"  sample noise LSB: {fmt_list(gs['noise_min_lsb'],2)} .. {fmt_list(gs['noise_max_lsb'],2)}; "
              f"pkt-mean std LSB: {fmt_list(gs['pkt_std_min_lsb'],1)} .. {fmt_list(gs['pkt_std_max_lsb'],1)}")
            a(f"  drift in deg/s (x0.0305): {fmt_list([x*0.0305 for x in gs['bias_drift_lsb']],2)}")
    a("")
    angs = res["budget"]["rest_to_rest_angles"]
    if angs:
        a("gravity direction change between consecutive still windows:")
        for ang in angs:
            tag = f"  (after/before rep {ang['rep_index']})" if "rep_index" in ang else ""
            a(f"  W{ang['from_window']} -> W{ang['to_window']}  t={ang['t0']:.2f}..{ang['t1']:.2f} s: "
              f"{ang['angle_deg']:.2f} deg{tag}")
    a("")

    # 3. quantization / integration budget
    a("-- 3. QUANTIZATION & INTEGRATION BUDGET " + "-" * 39)
    b = res["budget"]
    a("1 LSB constant acceleration bias:")
    a("  scale                 q(m/s^2)  T(s)  dv(mm/s)  dx(mm)")
    for q in b["quantization"]:
        a(f"  {q['scale']:<20}  {q['lsb_mps2']:.6f}  {q['T']:>4.1f}  {q['dv_per_lsb_mps']*1e3:8.3f}  "
          f"{q['dx_per_lsb_mm']:8.3f}")
    a("")
    a("uniform quantization noise (q/sqrt(12), independent of bias):")
    a("  scale                 sigma_q(m/s^2)  T(s)  sigma_x(mm)  3sigma_x(mm)")
    for q in b["quantization_noise"]:
        a(f"  {q['scale']:<20}  {q['sigma_q_mps2']:14.6f}  {q['T']:>4.1f}  {q['sigma_x_mm']:11.4f}  "
          f"{q['three_sigma_x_mm']:11.4f}")
    a("")
    a("constant bias allowed by each L1 gate (bias-only; delta_v=bT, delta_x=0.5*bT^2, "
      "delta_meanV=0.5*bT, delta_peak=bT):")
    a("  gate                        T(s)  b_max(m/s^2)  b_max(mg)  =nominal_LSB  =measured_LSB")
    for q in b["required_bias"]:
        a(f"  {q['gate']:<26}  {q['T']:>4.1f}  {q['b_max_mps2']:12.6f}  {q['b_max_mg']:8.3f}  "
          f"{q['b_max_nominal_lsb']:12.2f}  {q['b_max_measured_lsb']:12.2f}")
    a("")
    dt = res["timing"]["ref_interval_s"] / 3.0
    a("white projected acceleration noise integrated over T (sigma_a = %.5f m/s^2, dt = %.5f s):" %
      (b["noise_integration"][0]["sigma_a"], dt))
    a("  T(s)  sigma_v(m/s)  sigma_x(mm)  meanV_MAE(0.8s)  meanV_3s  ROM_MAE(0.8s)  ROM_3s")
    for nr in b["noise_integration"]:
        a(f"  {nr['T']:>4.1f}  {nr['sigma_v_mps']:10.5f}  {nr['sigma_x_mm']:10.3f}  "
          f"{nr['mean_vel_mae_mps']:14.5f}  {nr['mean_vel_3sigma_mps']:8.4f}  "
          f"{nr['rom_mae_mm']:13.3f} mm  {nr['rom_3sigma_mm']:5.2f} mm")
    a("")
    a("tilt / attitude budget (b = g0*(1-cos(theta))):")
    a("  gate                        T(s)  b_max(m/s^2)  theta_max(deg)")
    for at in b["attitude"]:
        a(f"  {at['gate']:<26}  {at['T']:>4.1f}  {at['b_max_mps2']:12.6f}  {at['theta_max_deg']:14.2f}")
    a("")

    # 4. timing / loss
    a("-- 4. SAMPLE RATE, TIME RESOLUTION, PACKET LOSS " + "-" * 33)
    a("synthetic half-sine profiles (not measured truth; parameterised from the session/protocol):")
    a("  profile                rate                      trapezoid ROM err  peak err   meanV timing rms/worst  peak sample err  ROM extrema worst")
    for tr in res["time_resolution"]:
        a(f"  {tr['profile']:<22} {tr['rate']:<26} {tr['trapezoid_rom_err_mm']:+8.2f} mm  "
          f"{tr['trapezoid_peak_err_mps']*1e3:+7.2f} mm/s  "
          f"{tr['mean_vel_timing_rms_mps']*1e3:5.1f}/{tr['mean_vel_timing_worst_mps']*1e3:5.1f} mm/s  "
          f"{tr['peak_sampling_err_mps']*1e3:7.2f} mm/s  {tr['rom_extrema_worst_mm']:7.2f} mm")
    a("  (meanV timing = window endpoints quantised to the sample grid; peak sample = a_pk*dt^2/8; "
      "ROM extrema = a_pk*dt^2/4)")
    a("")
    a("one lost packet (3 samples = 30 ms) during the concentric phase, fast profile:")
    a("  profile                drop_at  detected: ROM/peak err     missed: ROM/peak err    missed end_v")
    for lr in res["packet_loss"]:
        a(f"  {lr['profile']:<22} {lr['drop_at_fraction']*100:5.0f}%  "
          f"{lr['detected_rom_err_mm']:+8.2f} mm / {lr['detected_peak_err_mps']*1e3:+7.2f} mm/s  "
          f"{lr['missed_rom_err_mm']:+9.2f} mm / {lr['missed_peak_err_mps']*1e3:+8.2f} mm/s  "
          f"{lr['missed_end_velocity_mps']:+8.3f} m/s")
    lo = res["loss_observed"]
    a(f"observed loss: accel gaps={lo['accel_gap_count']}, dups={lo['accel_duplicates']}, "
      f"out-of-order={lo['accel_out_of_order']}; gyro gaps={lo['gyro_gap_count']}, "
      f"dups={lo['gyro_duplicates']}, out-of-order={lo['gyro_out_of_order']}")
    a("")
    a("=" * 78)
    return "\n".join(lines) + "\n"


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def expand_sessions(paths):
    out = []
    for p in paths:
        if os.path.isdir(p):
            for name in sorted(os.listdir(p)):
                if name.startswith("mfx_") and name.endswith(".json"):
                    out.append(os.path.join(p, name))
        else:
            out.append(p)
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="MFX raw-packet sensor / error-budget analysis (stdlib only).",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    ap.add_argument("sessions", nargs="*", help="session JSON path(s) or a directory")
    ap.add_argument("--json", action="store_true", help="print JSON metrics instead of text")
    ap.add_argument("--json-out", metavar="PATH", help="also write JSON metrics to PATH")
    args = ap.parse_args(argv)

    paths = expand_sessions(args.sessions) if args.sessions else [DEFAULT_SESSION]
    results = []
    for p in paths:
        if not os.path.exists(p):
            print(f"error: session not found: {p}", file=sys.stderr)
            return 2
        results.append(analyse_session(p))

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(results if len(results) > 1 else results[0], f,
                      ensure_ascii=False, indent=2, default=lambda o: round(o, 9) if isinstance(o, float) else o)
    if args.json:
        payload = results if len(results) > 1 else results[0]
        print(json.dumps(payload, ensure_ascii=False, indent=2,
                         default=lambda o: round(o, 9) if isinstance(o, float) else o))
    else:
        for res in results:
            print(render_session(res), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())

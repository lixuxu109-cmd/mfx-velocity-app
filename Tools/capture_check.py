#!/usr/bin/env python3
"""Post-flight check for one MFX L1 capture session.

Run this **on the day**, right after the session, before the subject leaves and
before the rig comes down. It answers three questions:

1. Is the App session itself usable? (raw packets present, both streams, no
   counter gaps, reps counted as the script expected, sane rep metrics.)
2. If the video was processed: does the truth file pair with the session, is the
   tracking clean, and is the reference actually precise enough for L1?
3. Verdict: can this capture be a `tune` capture? Can it be a `validation`
   capture?

Nothing here replaces `docs/L1-DATASET-V1.md`; it automates the checks that are
cheap to get wrong and expensive to discover later.

Usage
-----
```
python3 Tools/capture_check.py \
  --session analysis/2026-12-20-l1-v1/tune/mfx_20261220_153000.json \
  --truth   bench/data/2026-12-20-l1-v1/tune/video_truth.csv \
  --truth-qa bench/data/2026-12-20-l1-v1/tune/truth_qa.json \
  --expect-reps 12
```

Exit codes: 0 = no failures (warnings allowed), 1 = at least one FAIL,
2 = the inputs are missing or unreadable.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import sys
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

PASS = "PASS"
WARN = "WARN"
FAIL = "FAIL"

# L1 reference adequacy (see bench/l1_gates.json / docs/L1-ACCEPTANCE.md).
REFERENCE_LIMITS = {
    "amplitude": (1.667, "mm", "video_u_amp_mm"),
    "meanVelocity": (0.0067, "m/s", "video_u_mean_mps"),
    "peakVelocity": (0.0167, "m/s", "video_u_peak_mps"),
}

# Engine gates from docs/MFX-PROTOCOL.md; a rep below these would have been
# discarded by the App, so seeing one in the archive means something is off.
MIN_DISTANCE_M = 0.08
MIN_PEAK_MPS = 0.12
MAX_DURATION_S = 6.0


@dataclass
class Check:
    name: str
    status: str
    detail: str

    def line(self) -> str:
        marker = {PASS: "ok  ", WARN: "warn", FAIL: "FAIL"}[self.status]
        return f"  [{marker}] {self.name}: {self.detail}"


def load_json(path: Path) -> Any:
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


def parse_iso(value: str) -> Optional[datetime]:
    try:
        text = value.replace("Z", "+00:00")
        parsed = datetime.fromisoformat(text)
    except (ValueError, AttributeError):
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed


# ---------------------------------------------------------------------------
# Session checks
# ---------------------------------------------------------------------------


def counter_deltas(counters: list[int], kind: str) -> tuple[list[int], dict[str, int]]:
    """Infer packet gaps from the counter, tolerating the 8-bit firmware wrap."""
    deltas: list[int] = []
    stats = {"duplicates": 0, "gaps": 0, "lostPackets": 0, "wraps": 0, "nonUnit": 0}
    previous: Optional[int] = None
    for counter in counters:
        if previous is None:
            previous = counter
            continue
        prior = previous
        raw = (counter - prior) & 0xFFFF
        previous = counter
        if raw == 0:
            stats["duplicates"] += 1
            continue
        if raw >= 0xFF00 and (counter >> 8) == (prior >> 8):
            low = raw & 0xFF
            delta = low if low > 0 else 1
            stats["wraps"] += 1
        elif raw > 30_000:
            delta = 1
            stats["nonUnit"] += 1
        else:
            delta = raw
        if delta > 1:
            stats["gaps"] += 1
            stats["lostPackets"] += delta - 1
        deltas.append(delta)
    return deltas, stats


def check_session(session: dict, expect_reps: int) -> tuple[list[Check], dict]:
    checks: list[Check] = []
    meta: dict[str, Any] = {}

    raw = session.get("raw")
    if not isinstance(raw, list) or not raw:
        checks.append(Check("raw packets", FAIL, "session JSON has no raw packets; the JSON sidecar is only written after a rep is saved"))
        return checks, meta

    kinds: dict[str, int] = {}
    by_kind: dict[str, list[dict]] = {}
    for entry in raw:
        kind = str(entry.get("kind", "?"))
        kinds[kind] = kinds.get(kind, 0) + 1
        by_kind.setdefault(kind, []).append(entry)
    meta["rawCounts"] = kinds

    accel = by_kind.get("a", [])
    gyro = by_kind.get("g", [])
    if accel:
        checks.append(Check("accelerometer stream", PASS, f"{len(accel)} EA03 packets"))
    else:
        checks.append(Check("accelerometer stream", FAIL, "no EA03 packets"))
    if gyro:
        checks.append(Check("gyroscope stream", PASS, f"{len(gyro)} EA04 packets (needed for the controlled-roll fit)"))
    else:
        checks.append(Check("gyroscope stream", WARN, "no EA04 packets: the roll calibration cannot be fitted offline"))

    for kind, entries in (("EA03", accel), ("EA04", gyro)):
        if not entries:
            continue
        counters = [int(entry.get("counter", 0)) for entry in entries]
        _, stats = counter_deltas(counters, kind)
        lost = stats["lostPackets"]
        if lost == 0 and stats["duplicates"] == 0:
            checks.append(Check(f"{kind} counter", PASS, f"0 gaps, 0 duplicates, {stats['wraps']} 8-bit wraps"))
        elif lost <= 3:
            checks.append(Check(f"{kind} counter", WARN, f"{stats['gaps']} gap(s), {lost} lost packet(s); counters stay consistent but a rep near a gap is suspect"))
        else:
            checks.append(Check(f"{kind} counter", FAIL, f"{stats['gaps']} gap(s), {lost} lost packet(s): the time base is not trustworthy"))
        meta[f"{kind}Counter"] = stats

        arrivals = [entry.get("arrival") for entry in entries]
        times = [entry.get("t") for entry in entries]
        if all(isinstance(value, (int, float)) for value in arrivals) and all(
            isinstance(value, (int, float)) for value in times
        ):
            diffs = [abs(a - t) for a, t in zip(arrivals, times)]
            rms = math.sqrt(sum(value * value for value in diffs) / len(diffs))
            peak = max(diffs)
            status = PASS if rms <= 0.03 else (WARN if rms <= 0.08 else FAIL)
            checks.append(Check(f"{kind} arrival vs device clock", status, f"RMS {rms * 1000:.0f} ms, max {peak * 1000:.0f} ms (arrival must not be the integration time base)"))

    # Reps.
    reps = session.get("reps")
    if not isinstance(reps, list):
        checks.append(Check("reps", FAIL, "session has no reps array"))
        return checks, meta
    meta["repCount"] = len(reps)
    if len(reps) == expect_reps:
        checks.append(Check("rep count", PASS, f"{len(reps)} reps, as scripted"))
    else:
        checks.append(Check("rep count", FAIL, f"{len(reps)} reps but the script expects {expect_reps}; the bench pairs by index, so a miss shifts everything"))

    bad: list[str] = []
    for rep in reps:
        index = rep.get("index")
        distance = float(rep.get("distance", 0) or 0)
        peak = float(rep.get("peakVelocity", 0) or 0)
        duration = float(rep.get("duration", 0) or 0)
        samples = rep.get("samples") or []
        if distance < MIN_DISTANCE_M:
            bad.append(f"rep {index}: distance {distance:.3f} m")
        if peak < MIN_PEAK_MPS:
            bad.append(f"rep {index}: peak {peak:.2f} m/s")
        if duration > MAX_DURATION_S:
            bad.append(f"rep {index}: duration {duration:.1f} s")
        if len(samples) < 20:
            bad.append(f"rep {index}: only {len(samples)} waveform samples")
    if bad:
        checks.append(Check("rep metrics", FAIL, "; ".join(bad[:6]) + (" ..." if len(bad) > 6 else "")))
    else:
        checks.append(Check("rep metrics", PASS, "every rep has a plausible distance, peak, duration and waveform"))

    if reps:
        ordered = all(
            parse_iso(a.get("start", "")) is not None
            and parse_iso(a.get("start", "")) <= parse_iso(b.get("start", ""))
            for a, b in zip(reps, reps[1:])
        )
        checks.append(
            Check("rep ordering", PASS if ordered else FAIL, "rep timestamps increase" if ordered else "rep timestamps are not monotonic")
        )
        meta["sessionSpan"] = None
        started = parse_iso(session.get("startedAt", ""))
        saved = parse_iso(session.get("savedAt", ""))
        if started and saved:
            span = (saved - started).total_seconds()
            meta["sessionSpan"] = span
            checks.append(Check("session span", PASS if 10 <= span <= 3600 else WARN, f"{span:.0f} s between startedAt and savedAt"))
        else:
            checks.append(Check("session timestamps", WARN, "startedAt/savedAt missing or unreadable"))
        meta["reps"] = [
            {
                "index": rep.get("index"),
                "start": parse_iso(rep.get("start", "")),
                "end": parse_iso(rep.get("end", "")),
                "distance": rep.get("distance"),
                "mean": rep.get("meanVelocity"),
                "peak": rep.get("peakVelocity"),
            }
            for rep in reps
        ]
        meta["startedAt"] = started
    return checks, meta


# ---------------------------------------------------------------------------
# Truth checks
# ---------------------------------------------------------------------------


def load_truth(path: Path) -> list[dict]:
    with path.open("r", encoding="utf-8-sig", newline="") as handle:
        return list(csv.DictReader(handle))


def check_truth(
    truth_path: Path,
    qa_path: Optional[Path],
    session_meta: dict,
    require_validation: bool,
) -> list[Check]:
    checks: list[Check] = []
    truth = load_truth(truth_path)
    if not truth:
        checks.append(Check("truth rows", FAIL, "truth CSV is empty"))
        return checks

    session_reps = session_meta.get("reps") or []
    if len(truth) == len(session_reps):
        checks.append(Check("truth rows", PASS, f"{len(truth)} truth rows vs {len(session_reps)} reps"))
    else:
        checks.append(Check("truth rows", FAIL, f"{len(truth)} truth rows but the session has {len(session_reps)} reps; they will not pair"))

    # Time pairing: every truth bottom->top window must sit inside its App rep.
    mismatched: list[str] = []
    for index, (row, rep) in enumerate(zip(truth, session_reps), start=1):
        try:
            bottom = float(row["video_bottom_session_s"])
            top = float(row["video_top_session_s"])
        except (KeyError, TypeError, ValueError):
            mismatched.append(f"rep {index}: missing session-time columns")
            continue
        start = session_meta.get("startedAt")
        if start is None or rep.get("start") is None or rep.get("end") is None:
            continue
        rep_start = (rep["start"] - start).total_seconds()
        rep_end = (rep["end"] - start).total_seconds()
        if not (rep_start - 0.10 <= bottom <= rep_end + 0.10 and rep_start - 0.10 <= top <= rep_end + 0.10):
            mismatched.append(
                f"rep {index}: truth {bottom:.2f}-{top:.2f} s vs App {rep_start:.2f}-{rep_end:.2f} s"
            )
    if mismatched:
        checks.append(Check("truth/app pairing", FAIL, "; ".join(mismatched[:5])))
    else:
        checks.append(Check("truth/app pairing", PASS, "every truth window falls inside its App rep (±0.10 s)"))

    # Reference adequacy.
    if qa_path is None or not qa_path.exists():
        checks.append(Check("reference budget", WARN, "no truth_qa.json: cannot judge whether the reference is precise enough"))
        return checks
    qa = load_json(qa_path)
    time_base = qa.get("timeBase")
    if qa.get("warnings"):
        checks.append(Check("truth QA warnings", WARN, "; ".join(str(w) for w in qa["warnings"][:4])))
    tracking = qa.get("tracking", {})
    quality_p05 = tracking.get("qualityP05")
    if quality_p05 is None:
        checks.append(Check("tracking quality", WARN, "truth_qa.json has no qualityP05"))
    elif quality_p05 >= 0.5:
        checks.append(Check("tracking quality", PASS, f"qualityP05 {quality_p05:.2f}"))
    else:
        checks.append(Check("tracking quality", FAIL, f"qualityP05 {quality_p05:.2f}: occlusion or a weak target"))

    dropped = qa.get("droppedFrames")
    frames_raw = qa.get("framesDecodedRaw")
    sample_fps = qa.get("sampleFps") or qa.get("sourceFps")
    if time_base == "pts+cfr" and isinstance(dropped, int) and dropped > 2:
        expected = (frames_raw + dropped) if isinstance(frames_raw, int) else None
        percent = 100.0 * dropped / expected if expected else None
        detail = f"{dropped} frames missing"
        if percent is not None:
            detail += f" ({percent:.0f}%)"
        detail += (
            f": truth is resampled on the {sample_fps:g} fps grid with duplicated frames; "
            "usable as tune data, but a frame-complete clip has lower timing uncertainty"
            if sample_fps
            else ": truth is resampled on the CFR grid with duplicated frames"
        )
        checks.append(Check("video frame completeness", WARN, detail))
    elif time_base == "pts+cfr":
        frame_label = f"{frames_raw} frames" if isinstance(frames_raw, int) else "frames"
        checks.append(
            Check(
                "video frame completeness",
                PASS,
                f"{frame_label} on the pts grid, no missing frames",
            )
        )

    slow = qa.get("slowMotionFactor")
    if slow is None:
        checks.append(Check("slow-motion factor", WARN, "not reported"))
    elif time_base == "pts+cfr":
        # With the pts+CFR time base the decoded duration already equals the
        # container duration, so the factor is ~1 by construction.
        if abs(slow - 1.0) <= 0.05:
            checks.append(
                Check(
                    "slow-motion factor",
                    PASS,
                    f"{slow:.2f}x (pts-resampled at the source rate; no slow-motion container)",
                )
            )
        else:
            checks.append(
                Check(
                    "slow-motion factor",
                    FAIL,
                    f"{slow:.2f}x with a pts time base: duration and frame pts disagree; "
                    "check --source-fps or the video export",
                )
            )
    elif abs(slow - round(slow)) <= 0.05 and round(slow) >= 2:
        checks.append(Check("slow-motion factor", PASS, f"{slow:.2f}x (integer, as expected for a slow-motion container)"))
    else:
        checks.append(Check("slow-motion factor", FAIL, f"{slow:.2f}x is not an integer: --source-fps or the video export is wrong"))

    static_sigma = tracking.get("staticSigmaPx")
    if static_sigma is None:
        checks.append(Check("static tracking noise", WARN, "not reported"))
    elif static_sigma <= 0.30:
        checks.append(Check("static tracking noise", PASS, f"{static_sigma:.2f} px"))
    elif static_sigma <= 0.60:
        checks.append(Check("static tracking noise", WARN, f"{static_sigma:.2f} px (target 0.30)"))
    else:
        checks.append(Check("static tracking noise", FAIL, f"{static_sigma:.2f} px: improve target/lighting before trusting the truth"))

    budget_failures: list[str] = []
    for family, (limit, unit, column) in REFERENCE_LIMITS.items():
        values = []
        for row in truth:
            try:
                values.append(float(row[column]))
            except (KeyError, TypeError, ValueError):
                values = []
                break
        if not values:
            checks.append(Check(f"reference {family}", WARN, f"truth CSV has no {column}"))
            continue
        worst = max(values)
        if worst <= limit + 1e-12:
            checks.append(Check(f"reference {family}", PASS, f"u = {worst:.4f} {unit} (limit {limit})"))
        else:
            budget_failures.append(f"{family} u={worst:.4g} {unit} > {limit}")
            checks.append(Check(f"reference {family}", FAIL, f"u = {worst:.4f} {unit} exceeds {limit} {unit}; this metric cannot judge L1"))

    if require_validation and budget_failures:
        checks.append(
            Check(
                "validation eligibility",
                FAIL,
                "reference not adequate for a validation capture: " + "; ".join(budget_failures),
            )
        )
    elif budget_failures:
        checks.append(
            Check(
                "validation eligibility",
                WARN,
                "adequate for tune/diagnostics only: " + "; ".join(budget_failures),
            )
        )
    else:
        checks.append(Check("validation eligibility", PASS, "reference meets the L1 one-third rule"))
    return checks


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def render(checks: list[Check], title: str) -> str:
    lines = [title]
    for check in checks:
        lines.append(check.line())
    failures = sum(1 for check in checks if check.status == FAIL)
    warnings = sum(1 for check in checks if check.status == WARN)
    lines.append("")
    if failures:
        lines.append(f"VERDICT: {failures} FAIL, {warnings} WARN — this capture cannot be used as-is.")
    elif warnings:
        lines.append(f"VERDICT: no failures, {warnings} WARN — usable, but read the warnings.")
    else:
        lines.append("VERDICT: all checks passed.")
    return "\n".join(lines)


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--session", required=True, help="App session JSON (with raw packets)")
    parser.add_argument("--truth", default=None, help="video_truth.csv from Tools/truth_extract.py")
    parser.add_argument("--truth-qa", default=None, help="truth_qa.json from Tools/truth_extract.py")
    parser.add_argument("--expect-reps", type=int, default=12, help="reps the capture script expects (default 12)")
    parser.add_argument("--require-validation", action="store_true", help="fail if the reference is not adequate for an L1 validation capture")
    parser.add_argument("--json-out", default=None, help="write the check results as JSON")
    args = parser.parse_args(argv)

    session_path = Path(args.session)
    if not session_path.exists():
        print(f"error: session not found: {session_path}", file=sys.stderr)
        return 2
    try:
        session = load_json(session_path)
    except (OSError, json.JSONDecodeError) as error:
        print(f"error: cannot read session: {error}", file=sys.stderr)
        return 2

    print(f"MFX capture check — {session_path.name}")
    device = session.get("device")
    if device:
        print(f"  device: {device}")
    checks, meta = check_session(session, args.expect_reps)

    if args.truth:
        truth_path = Path(args.truth)
        if not truth_path.exists():
            print(f"error: truth CSV not found: {truth_path}", file=sys.stderr)
            return 2
        qa_path = Path(args.truth_qa) if args.truth_qa else None
        print(f"  truth: {truth_path.name}")
        checks.extend(check_truth(truth_path, qa_path, meta, args.require_validation))

    print()
    print(render(checks, "checks:"))
    if args.json_out:
        payload = [
            {"name": check.name, "status": check.status, "detail": check.detail}
            for check in checks
        ]
        with open(args.json_out, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2)
        print(f"\nwrote {args.json_out}")

    return 1 if any(check.status == FAIL for check in checks) else 0


if __name__ == "__main__":
    sys.exit(main())

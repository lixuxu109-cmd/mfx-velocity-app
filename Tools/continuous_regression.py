#!/usr/bin/env python3
"""Real-data continuous-rep regression harness for MFXReplay.

Replays recorded MFX sessions through the built MFXReplay executable and
asserts a compact matrix of rep counts, start timestamps, and measured
metrics. Python standard library only; run from the repo root:

    swift build --product MFXReplay
    python3 Tools/continuous_regression.py
    python3 Tools/continuous_regression.py --lake-dir /path/to/raw \
        --replay-bin /path/to/MFXReplay

Cases
-----
* 2026-12-15b baseline fixture (committed, always runs):
  - default (no switch flags) and `--continuous 0`: 5 baseline reps.
  - `--continuous 1`: the continuous rollover fix is in place; expectation is
    exactly the same 5 real reps at ~23.98/28.20/32.69/36.81/41.36 s. Before
    the fix landed the engine returned 12 reps (7 setup wobble splits + the 5
    real ones); this remains a required case so a regression fails the harness.
* Local lake sessions (skipped with a clear SKIP when absent):
  - 2026-12-25 14:05:44, newest readable session JSON: production calibration
    (gyroScale .05825, gyro on, signs 1,1,1, accel gains 1.1143,1,1,
    --continuous 1 --concentric-first 1) -> 10 reps; --continuous 0 -> 5.
  - 2026-12-28 15:33:01, previous 3011-packet capture (a different capture
    from the deadlift file below, despite the same filename stem): production
    config -> 5 reps; --continuous 0 -> 5.
  - 2026-12-28 15:33:01, newer deadlift capture with more packets (5415 at
    time of writing; has a 537 s wall-clock gap): production config -> 10
    reps (5 squats + 5 deadlifts). Recorder gap recovery + engine resume are
    in place; this is a required case and selects the newest capture with
    more than 3011 packets so it never mixes with the previous 3011-packet
    case above.
  - 2026-12-28 16:13:05, 0.4.6 continuous deadlift take (1858 packets): 5 real
    touch-and-go reps at ~13.07/14.77/16.85/18.88/21.13 s. The 0.4.6 App only
    reported 2 because bar roll left integrated velocity positive at each top;
    0.4.7's quiet-top rollover recovers all 5 and rejects the 0.288 m setup at
    ~9.46 s.

Exit status: 0 when every required case passes (SKIPs allowed when local lake
data is absent), 1 when a required case fails, 2 on setup or usage errors.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_REPLAY = REPO_ROOT / ".build" / "debug" / "MFXReplay"
DEFAULT_LAKE_DIR = Path("~/Library/Application Support/mfx-lake/raw").expanduser()
DEFAULT_FIXTURE = (
    REPO_ROOT / "bench" / "data" / "2026-12-15b" / "mfx_20261215_155337.json"
)

# Rep start times (`startS` in the replay JSON) of the five real reps in the
# 2026-12-15b baseline. The pre-fix continuous-on run also emits seven setup
# wobble reps at ~17.2-22.2 s, then splits the last real reps too.
BASELINE_TIMES_S = (23.98, 28.20, 32.69, 36.81, 41.36)
DEFAULT_TIME_TOLERANCE_S = 0.20

# Positional arguments: gyroScale gyroEnabled dumpIndex gyroAxisSigns gyroOrderShift
DEFAULT_GYRO = ("0.0305", "1", "0", "1,1,1", "0")
PRODUCTION_GYRO = ("0.05825", "1", "0", "1,1,1", "0")
PRODUCTION_FLAGS = (
    "--accel-gains", "1.1143,1,1",
    "--mode", "vertical",
    "--travel-scale", "1.0",
)

PREVIOUS_1228_PACKETS = 3011
GAP_1228_MIN_PACKETS = PREVIOUS_1228_PACKETS + 1


@dataclass(frozen=True)
class Case:
    key: str
    source: str  # "fixture" or "lake"
    gyro: tuple[str, ...]
    flags: tuple[str, ...]
    expected_reps: int
    lake_timestamp: str | None = None
    packet_filter: int | None = None  # exact raw packet count (lake)
    packet_min: int | None = None  # minimum raw packet count (lake)
    expected_times: tuple[float, ...] | None = None
    required: bool = True
    note: str | None = None


CASES: tuple[Case, ...] = (
    Case(
        key="12-15b-default",
        source="fixture",
        gyro=DEFAULT_GYRO,
        flags=(),
        expected_reps=5,
        expected_times=BASELINE_TIMES_S,
        note="default engine switches (no --continuous flag) must stay on the 5-rep baseline",
    ),
    Case(
        key="12-15b-continuous-off",
        source="fixture",
        gyro=DEFAULT_GYRO,
        flags=("--continuous", "0"),
        expected_reps=5,
        expected_times=BASELINE_TIMES_S,
    ),
    Case(
        key="12-15b-continuous-on",
        source="fixture",
        gyro=DEFAULT_GYRO,
        flags=("--continuous", "1"),
        expected_reps=5,
        expected_times=BASELINE_TIMES_S,
        note=(
            "continuous rollover fix is in place: pre-fix result was 12 reps (7 setup "
            "wobble splits at ~17.2-22.2 s + the 5 real reps); expectation is exactly the 5 "
            "real reps"
        ),
    ),
    Case(
        key="12-25-production-continuous-on",
        source="lake",
        lake_timestamp="20261225_140544",
        gyro=PRODUCTION_GYRO,
        flags=PRODUCTION_FLAGS + ("--continuous", "1", "--concentric-first", "1"),
        expected_reps=10,
    ),
    Case(
        key="12-28-previous-continuous-on",
        source="lake",
        lake_timestamp="20261228_153301",
        packet_filter=PREVIOUS_1228_PACKETS,
        gyro=PRODUCTION_GYRO,
        flags=PRODUCTION_FLAGS + ("--continuous", "1", "--concentric-first", "1"),
        expected_reps=5,
        note="previous 3011-packet capture; distinct from the newer deadlift capture with the same filename stem",
    ),
    Case(
        key="12-25-continuous-off",
        source="lake",
        lake_timestamp="20261225_140544",
        gyro=PRODUCTION_GYRO,
        flags=PRODUCTION_FLAGS + ("--continuous", "0"),
        expected_reps=5,
        note="continuous-off sanity (concentric-first stays at its default off)",
    ),
    Case(
        key="12-28-previous-continuous-off",
        source="lake",
        lake_timestamp="20261228_153301",
        packet_filter=PREVIOUS_1228_PACKETS,
        gyro=PRODUCTION_GYRO,
        flags=PRODUCTION_FLAGS + ("--continuous", "0"),
        expected_reps=5,
        note="continuous-off sanity (concentric-first stays at its default off)",
    ),
    Case(
        key="12-28-gap-continuous-on",
        source="lake",
        lake_timestamp="20261228_153301",
        packet_min=GAP_1228_MIN_PACKETS,
        gyro=PRODUCTION_GYRO,
        flags=PRODUCTION_FLAGS + ("--continuous", "1", "--concentric-first", "1"),
        expected_reps=10,
        required=True,
        note=(
            "newest 12-28 15:33:01 capture with more than 3011 packets (5415 at time of "
            "writing; 537 s wall-clock gap between arrival ~45.22 and ~582.40). Recorder gap "
            "recovery + engine resume are in place; expected 10 reps = 5 squats "
            "(~19.31/23.38/27.35/31.05/35.73 s) + 5 deadlifts "
            "(~56.7/61.1/65.7/69.9/74.3 s original session time)"
        ),
    ),
    Case(
        key="12-28-1613-deadlift-continuous",
        source="lake",
        lake_timestamp="20261228_161305",
        gyro=PRODUCTION_GYRO,
        flags=PRODUCTION_FLAGS + ("--continuous", "1", "--concentric-first", "1"),
        expected_reps=5,
        expected_times=(13.07, 14.77, 16.85, 18.88, 21.13),
        note=(
            "0.4.6 真机硬拉 5 下只报 2 个：bar roll 在顶部留下正速度偏移，"
            "旧 rollover 等不到负速度；0.4.7 静置顶部切分恢复 5 个并拒绝 9.46 s "
            "的 0.288 m 起杠片段"
        ),
    ),
)


@dataclass(frozen=True)
class SessionInfo:
    path: Path
    raw_count: int
    saved_at: str | None
    mtime: float
    saved_ts: float | None


@dataclass
class Result:
    case: Case
    session: SessionInfo | None = None
    status: str = "SKIP"
    reps: list[dict[str, Any]] | None = None
    starts: list[float | None] | None = None
    problems: tuple[str, ...] = ()
    error: str | None = None
    skip_reason: str | None = None
    command: list[str] | None = None


class HarnessError(Exception):
    """Setup problem: exit 2 rather than reporting a case failure."""


def parse_saved_at(value: Any) -> float | None:
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.timestamp()


def read_session_json(path: Path) -> dict[str, Any] | None:
    try:
        with path.open("r", encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, json.JSONDecodeError, UnicodeDecodeError):
        return None
    if not isinstance(payload, dict) or not isinstance(payload.get("raw"), list):
        return None
    return payload


def session_info(path: Path, payload: dict[str, Any] | None = None) -> SessionInfo | None:
    if not path.is_file():
        return None
    if payload is None:
        payload = read_session_json(path)
    if payload is None:
        return None
    raw = payload.get("raw")
    if not isinstance(raw, list) or not raw:
        return None
    try:
        mtime = path.stat().st_mtime
    except OSError:
        return None
    saved_at = payload.get("savedAt")
    saved_at_text = saved_at if isinstance(saved_at, str) else None
    return SessionInfo(
        path=path,
        raw_count=len(raw),
        saved_at=saved_at_text,
        mtime=mtime,
        saved_ts=parse_saved_at(saved_at_text),
    )


def session_sort_key(info: SessionInfo) -> tuple[float, float, str]:
    # Prefer the archive's savedAt (a re-synced newer snapshot of the same
    # capture has a later savedAt), fall back to file mtime.
    primary = info.saved_ts if info.saved_ts is not None else info.mtime
    return (primary, info.mtime, info.path.name)


def resolve_lake_session(
    lake_dir: Path,
    case: Case,
) -> tuple[SessionInfo | None, str | None]:
    timestamp = case.lake_timestamp or ""
    if not lake_dir.is_dir():
        return None, f"lake dir not found: {lake_dir}"
    candidates: list[SessionInfo] = []
    for path in sorted(lake_dir.glob(f"*mfx_{timestamp}.json")):
        if path.name.endswith("_capture.json") or not path.is_file():
            continue
        info = session_info(path)
        if info is not None:
            candidates.append(info)
    if not candidates:
        return None, f"no readable session JSON for mfx_{timestamp}.json in {lake_dir}"

    matching = list(candidates)
    qualifier = ""
    if case.packet_filter is not None:
        matching = [c for c in candidates if c.raw_count == case.packet_filter]
        qualifier = f" with exactly {case.packet_filter} packets"
    elif case.packet_min is not None:
        matching = [c for c in candidates if c.raw_count >= case.packet_min]
        qualifier = f" with at least {case.packet_min} packets"
    if not matching:
        counts = sorted({c.raw_count for c in candidates})
        return (
            None,
            f"no mfx_{timestamp}.json{qualifier} in {lake_dir} "
            f"(available raw packet counts: {counts})",
        )
    return max(matching, key=session_sort_key), None


def num(value: Any) -> float:
    return float(value) if isinstance(value, (int, float)) else float("nan")


def fmt_starts(starts: list[float | None] | None) -> str:
    if not starts:
        return "-"
    return " ".join("?" if s is None else f"{s:.2f}" for s in starts)


def run_replay(
    replay_bin: Path,
    session: SessionInfo,
    case: Case,
) -> tuple[dict[str, Any] | None, str | None, list[str], list[dict[str, Any]]]:
    command = [
        str(replay_bin),
        str(session.path),
        *case.gyro,
        *case.flags,
        "--json",
    ]
    try:
        proc = subprocess.run(
            command,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError as exc:
        return None, f"could not launch replay: {exc}", command, []
    if proc.returncode != 0:
        detail = proc.stderr.strip() or proc.stdout.strip()
        return (
            None,
            f"replay exited {proc.returncode}: {detail[:400]}",
            command,
            [],
        )
    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        return (
            None,
            f"replay did not emit JSON: {exc}; stdout: {proc.stdout[:200]}",
            command,
            [],
        )
    if (
        not isinstance(payload, dict)
        or payload.get("schema") != 1
        or not isinstance(payload.get("reps"), list)
    ):
        return None, "unexpected replay JSON schema", command, []
    reps = [rep for rep in payload["reps"] if isinstance(rep, dict)]
    return payload, None, command, reps


def evaluate(
    case: Case,
    reps: list[dict[str, Any]],
    tolerance: float,
) -> tuple[list[dict[str, Any]], list[float | None], list[str]]:
    ordered = sorted(reps, key=lambda rep: num(rep.get("startS")))
    starts = [num(rep.get("startS")) for rep in ordered]
    problems: list[str] = []
    if len(ordered) != case.expected_reps:
        problems.append(
            f"reps {len(ordered)} != expected {case.expected_reps} "
            f"(starts: {fmt_starts(starts)})"
        )
    if case.expected_times is not None:
        expected = case.expected_times
        if len(ordered) != len(expected):
            problems.append(
                f"expected {len(expected)} rep start times "
                f"{fmt_starts(list(expected))}, got {fmt_starts(starts)}"
            )
        else:
            for index, (got, want) in enumerate(zip(starts, expected), start=1):
                if got is None or not (abs(got - want) <= tolerance):
                    got_text = "missing" if got is None else f"{got:.2f}s"
                    problems.append(
                        f"rep {index} start {got_text} outside {want:.2f}s "
                        f"± {tolerance:.2f}s"
                    )
    return ordered, starts, problems


def git_state() -> str | None:
    try:
        head = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "rev-parse", "--short", "HEAD"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if head.returncode != 0:
            return None
        status = subprocess.run(
            [
                "git", "-C", str(REPO_ROOT), "status", "--porcelain", "--",
                "Sources/MFXCore", "Sources/MFXReplay",
            ],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        dirty = ""
        if status.returncode == 0:
            changed = [line for line in status.stdout.splitlines() if line.strip()]
            if changed:
                dirty = (
                    f" (Sources/MFXCore|Sources/MFXReplay has {len(changed)} "
                    "uncommitted change(s))"
                )
        return head.stdout.strip() + dirty
    except (OSError, subprocess.TimeoutExpired):
        return None


def newest_engine_source_mtime() -> float:
    newest = 0.0
    for relative in ("Sources/MFXCore", "Sources/MFXReplay"):
        directory = REPO_ROOT / relative
        if not directory.is_dir():
            continue
        for path in directory.rglob("*.swift"):
            try:
                newest = max(newest, path.stat().st_mtime)
            except OSError:
                continue
    return newest


def display_path(path: Path) -> str:
    try:
        return str(path.resolve().relative_to(REPO_ROOT.resolve()))
    except ValueError:
        return str(path)


def print_report(
    results: list[Result],
    replay_bin: Path,
    lake_dir: Path,
    fixture: Path,
    tolerance: float,
) -> int:
    print("MFXReplay real-data continuous regression")
    print(f"  repo:       {REPO_ROOT}")
    print(f"  replay bin: {replay_bin}")
    print(
        f"  lake dir:   {lake_dir}"
        + ("" if lake_dir.is_dir() else "  (not found; lake cases will SKIP)")
    )
    print(f"  fixture:    {display_path(fixture)}")
    print(f"  tolerances: start-time tolerance ±{tolerance:.2f} s")
    state = git_state()
    if state:
        print(f"  git:        {state}")
    try:
        binary_mtime = replay_bin.stat().st_mtime
        newest_source = newest_engine_source_mtime()
        if newest_source > binary_mtime + 1.0:
            print(
                "  WARNING:    replay binary is older than Sources/MFXCore or "
                "Sources/MFXReplay; run `swift build --product MFXReplay` before trusting results"
            )
    except OSError:
        pass

    seen_paths: set[Path] = set()
    session_lines: list[str] = []
    for result in results:
        session = result.session
        if session is None or session.path in seen_paths:
            continue
        seen_paths.add(session.path)
        saved = session.saved_at or "savedAt=n/a"
        session_lines.append(
            f"  {display_path(session.path)}  packets={session.raw_count}  {saved}"
        )
    if session_lines:
        print("\nresolved sessions:")
        for line in session_lines:
            print(line)

    key_width = max([len("CASE")] + [len(result.case.key) for result in results])
    print()
    print(
        f"{'CASE':<{key_width}}  {'PKTS':>6}  {'REPS':>4}  {'EXP':>4}  "
        f"{'STATUS':<7}  START TIMES (s)"
    )
    for result in results:
        packets = str(result.session.raw_count) if result.session else "-"
        ran = result.session is not None and result.error is None and result.status != "SKIP"
        reps_text = str(len(result.reps or [])) if ran else "-"
        times = fmt_starts(result.starts) if ran else "-"
        print(
            f"{result.case.key:<{key_width}}  {packets:>6}  {reps_text:>4}  "
            f"{result.case.expected_reps:>4}  {result.status:<7}  {times}"
        )

    metric_results = [
        result
        for result in results
        if result.session is not None and result.error is None and result.status != "SKIP"
    ]
    if metric_results:
        print("\nper-rep metrics:")
        print(
            f"{'CASE':<{key_width}}  {'#':>2}  {'START':>6}  {'END':>6}  {'DUR':>5}  "
            f"{'DIST':>6}  {'MEAN':>6}  {'PEAK':>6}  {'MPV':>6}  {'PROP':>5}  {'CF':>2}"
        )
        for result in metric_results:
            for rep in result.reps or []:
                cf = "1" if rep.get("concentricFirst") else "0"
                print(
                    f"{result.case.key:<{key_width}}  {num(rep.get('index')):>2.0f}  "
                    f"{num(rep.get('startS')):>6.2f}  {num(rep.get('endS')):>6.2f}  "
                    f"{num(rep.get('durationS')):>5.2f}  {num(rep.get('distanceM')):>6.3f}  "
                    f"{num(rep.get('meanVelocityMps')):>6.3f}  "
                    f"{num(rep.get('peakVelocityMps')):>6.3f}  "
                    f"{num(rep.get('meanPropulsiveVelocityMps')):>6.3f}  "
                    f"{num(rep.get('propulsiveTimeS')):>5.2f}  {cf:>2}"
                )

    interesting = [
        result
        for result in results
        if result.skip_reason or result.error or result.problems or result.case.note
    ]
    if interesting:
        print("\ndetails:")
        for result in results:
            if result.skip_reason:
                print(f"  SKIP  {result.case.key}: {result.skip_reason}")
            if result.error:
                print(f"  ERROR {result.case.key}: {result.error}")
                if result.command:
                    print(f"        command: {' '.join(result.command)}")
            if result.problems:
                print(f"  {result.status:<5} {result.case.key}: {'; '.join(result.problems)}")
            if result.case.required and result.status == "FAIL" and result.case.note:
                print(f"        note: {result.case.note}")
            elif result.case.note:
                print(f"        note: {result.case.note}")

    failures = [
        result
        for result in results
        if result.status in ("FAIL", "ERROR")
        and (result.case.required or result.status == "ERROR")
    ]
    skipped = [result for result in results if result.status == "SKIP"]
    passed = [result for result in results if result.status == "PASS"]
    print(
        f"\nsummary: {len(passed)} passed, {len(failures)} failed, "
        f"{len(skipped)} skipped"
    )
    if failures:
        print("FAILED required case(s): " + ", ".join(r.case.key for r in failures))
        return 1
    print("All required cases passed.")
    return 0


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Replay recorded MFX sessions through MFXReplay and assert the "
            "continuous-rep regression matrix."
        )
    )
    parser.add_argument(
        "--lake-dir",
        type=Path,
        default=DEFAULT_LAKE_DIR,
        help=(
            "directory with synced mfx_<timestamp>.json sessions "
            "(default: ~/Library/Application Support/mfx-lake/raw)"
        ),
    )
    parser.add_argument(
        "--replay-bin",
        type=Path,
        default=DEFAULT_REPLAY,
        help="MFXReplay executable (default: <repo>/.build/debug/MFXReplay)",
    )
    parser.add_argument(
        "--fixture",
        type=Path,
        default=DEFAULT_FIXTURE,
        help="12-15b baseline session JSON (default: bench/data/2026-12-15b/...)",
    )
    parser.add_argument(
        "--time-tolerance",
        type=float,
        default=DEFAULT_TIME_TOLERANCE_S,
        help=(
            "allowed deviation in seconds for expected rep start times "
            f"(default: {DEFAULT_TIME_TOLERANCE_S:.2f})"
        ),
    )
    return parser.parse_args(argv)


def expand_user(path: Path) -> Path:
    return Path(os.path.expanduser(str(path)))


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    replay_bin = expand_user(args.replay_bin)
    lake_dir = expand_user(args.lake_dir)
    fixture = expand_user(args.fixture)
    tolerance = args.time_tolerance
    if not (tolerance >= 0):
        print("error: --time-tolerance must be a non-negative number", file=sys.stderr)
        return 2

    if not replay_bin.is_file() or not os.access(replay_bin, os.X_OK):
        print(
            f"error: MFXReplay binary not found or not executable: {replay_bin}\n"
            "       build it first with: swift build --product MFXReplay",
            file=sys.stderr,
        )
        return 2
    fixture_info = session_info(fixture)
    if fixture_info is None:
        print(
            f"error: 12-15b baseline fixture missing or unreadable: {fixture}",
            file=sys.stderr,
        )
        return 2

    results: list[Result] = []
    for case in CASES:
        result = Result(case=case)
        if case.source == "fixture":
            session = fixture_info
        else:
            session, skip_reason = resolve_lake_session(lake_dir, case)
            if session is None:
                result.skip_reason = skip_reason
                result.status = "SKIP"
                results.append(result)
                continue
        result.session = session
        data, error, command, reps = run_replay(replay_bin, session, case)
        result.command = command
        if error is not None or data is None:
            result.error = error or "replay produced no payload"
            result.status = "ERROR"
            results.append(result)
            continue
        ordered, starts, problems = evaluate(case, reps, tolerance)
        result.reps = ordered
        result.starts = starts
        result.problems = tuple(problems)
        result.status = "FAIL" if problems else "PASS"
        results.append(result)

    return print_report(results, replay_bin, lake_dir, fixture, tolerance)


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""L1 accuracy bench for the MFX VBT app.

The bench replays committed raw EA03/EA04 packets through the real Swift
engine, pairs the resulting reps with a video-truth CSV, and reports L1 error
metrics plus reference adequacy. It deliberately keeps development/tuning
captures separate from validation captures so parameters cannot be tuned on
the same reps that certify them.

Usage (from the repo root):

    python3 bench/accuracy_bench.py \
      --manifest bench/manifests/2026-12-15b-baseline.json \
      --out bench/reports/2026-12-15b-baseline.md \
      --json-out bench/reports/2026-12-15b-baseline.json
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import statistics
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable


REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_GATES = REPO_ROOT / "bench" / "l1_gates.json"
DEFAULT_REPLAY = REPO_ROOT / ".build" / "debug" / "MFXReplay"

STATUS_ZH = {
    "informational": "仅参考",
    "pass": "通过",
    "fail": "未通过",
    "not_evaluable": "不可评估",
}

FAMILY_ZH = {
    "amplitude": "幅度",
    "meanVelocity": "向心均速",
    "peakVelocity": "峰值速度",
}


class BenchError(RuntimeError):
    """A problem that makes the benchmark result invalid."""


# ---------------------------------------------------------------------------
# Basic IO / hashing / git provenance
# ---------------------------------------------------------------------------


def load_json(path: Path) -> Any:
    try:
        with path.open("r", encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError as exc:
        raise BenchError(f"file not found: {path}") from exc
    except json.JSONDecodeError as exc:
        raise BenchError(f"invalid JSON in {path}: {exc}") from exc


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def repo_path(value: str) -> Path:
    path = Path(value)
    return path if path.is_absolute() else REPO_ROOT / path


def rel_to_repo(path: Path) -> str:
    try:
        return str(path.resolve().relative_to(REPO_ROOT.resolve()))
    except ValueError:
        return str(path)


def git_info() -> dict[str, Any]:
    def run(*args: str) -> str | None:
        try:
            proc = subprocess.run(
                ["git", *args],
                cwd=REPO_ROOT,
                text=True,
                capture_output=True,
                check=False,
            )
        except OSError:
            return None
        return proc.stdout.strip() if proc.returncode == 0 else None

    commit = run("rev-parse", "HEAD")
    branch = run("rev-parse", "--abbrev-ref", "HEAD")
    engine_status = run(
        "status", "--porcelain", "--", "Sources/MFXCore", "Sources/MFXReplay"
    )
    bench_status = run(
        "status",
        "--porcelain",
        "--",
        "bench/accuracy_bench.py",
        "bench/l1_gates.json",
        "bench/manifests",
    )
    return {
        "commit": commit,
        "branch": branch,
        "engineDirty": bool(engine_status),
        "benchDirty": bool(bench_status),
    }


def utc_now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


# ---------------------------------------------------------------------------
# Input validation / replay
# ---------------------------------------------------------------------------


def verify_manifest_hashes(manifest: dict[str, Any]) -> None:
    for capture in manifest.get("captures", []):
        for field, hash_field in (
            ("session", "sessionSha256"),
            ("truth", "truthSha256"),
        ):
            expected = capture.get(hash_field)
            if not expected:
                continue
            path = repo_path(capture[field])
            if not path.exists():
                raise BenchError(f"{capture['id']}: {field} not found: {path}")
            actual = sha256_file(path)
            if actual != expected:
                raise BenchError(
                    f"{capture['id']}: {field} hash mismatch "
                    f"(manifest {expected}, actual {actual}) for {path}"
                )


def build_replay() -> None:
    proc = subprocess.run(
        ["swift", "build", "--product", "MFXReplay"],
        cwd=REPO_ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        tail = "\n".join((proc.stdout + "\n" + proc.stderr).splitlines()[-30:])
        raise BenchError(f"swift build --product MFXReplay failed:\n{tail}")


def session_motion_mode(session_path: Path) -> str:
    """Top-level ``motionMode`` of a session sidecar (``vertical`` when absent)."""
    try:
        with session_path.open(encoding="utf-8") as handle:
            root = json.load(handle)
    except (OSError, ValueError):
        return "vertical"
    return "horizontal" if root.get("motionMode") == "horizontal" else "vertical"


def run_replay(replay_bin: Path, session_path: Path, config: dict[str, Any]) -> dict[str, Any]:
    gyro_enabled = bool(config.get("gyroEnabled", False))
    gyro_scale = float(config.get("gyroScale", 0.0305))
    signs = config.get("gyroAxisSigns", [1, 1, 1])
    if not isinstance(signs, list) or len(signs) != 3:
        raise BenchError(f"gyroAxisSigns must be three numbers, got {signs!r}")
    order_shift = float(config.get("gyroOrderShift", 0.0))
    travel_scale = float(config.get("travelScale", 1.0))
    if travel_scale <= 0:
        raise BenchError(f"travelScale must be positive, got {travel_scale}")
    # Horizontal sessions must be replayed in horizontal mode; the session
    # sidecar records the mode, and a manifest may still override it for an
    # experiment.  Vertical stays the default so old captures need no change.
    motion_mode = config.get("motionMode")
    if motion_mode not in ("vertical", "horizontal"):
        motion_mode = session_motion_mode(session_path)
    extra_flags: list[str] = []
    for key, flag in (("continuousRepsEnabled", "--continuous"),
                      ("concentricFirstAllowed", "--concentric-first")):
        if key in config and config[key] is not None:
            extra_flags += [flag, "1" if bool(config[key]) else "0"]
    command = [
        str(replay_bin),
        str(session_path),
        f"{gyro_scale:.6g}",
        "1" if gyro_enabled else "0",
        "0",
        ",".join(f"{float(sign):g}" for sign in signs),
        f"{order_shift:g}",
        "--travel-scale",
        f"{travel_scale:g}",
        "--mode",
        motion_mode,
        *extra_flags,
        "--json",
    ]
    proc = subprocess.run(
        command,
        cwd=REPO_ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        raise BenchError(
            f"replay failed ({' '.join(command)}):\n"
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )
    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise BenchError(f"replay did not emit JSON: {exc}\n{proc.stdout[:500]}") from exc
    if payload.get("schema") != 1 or not isinstance(payload.get("reps"), list):
        raise BenchError("unexpected replay JSON schema")
    reps: list[dict[str, Any]] = []
    seen: set[int] = set()
    for raw_rep in payload["reps"]:
        try:
            rep = {
                "index": int(raw_rep["index"]),
                "distanceM": float(raw_rep["distanceM"]),
                "meanVelocityMps": float(raw_rep["meanVelocityMps"]),
                "peakVelocityMps": float(raw_rep["peakVelocityMps"]),
                "durationS": float(raw_rep["durationS"]),
                "waveformSamples": int(raw_rep["waveformSamples"]),
                "descentDriveCycles": int(raw_rep["descentDriveCycles"]),
                "startS": (
                    float(raw_rep["startS"])
                    if raw_rep.get("startS") is not None
                    else None
                ),
                "endS": (
                    float(raw_rep["endS"])
                    if raw_rep.get("endS") is not None
                    else None
                ),
            }
        except (KeyError, TypeError, ValueError) as exc:
            raise BenchError(f"malformed replay rep: {raw_rep!r}") from exc
        if rep["index"] in seen:
            raise BenchError(f"duplicate replay rep index {rep['index']}")
        seen.add(rep["index"])
        reps.append(rep)
    reps.sort(key=lambda rep: rep["index"])
    return {
        "config": payload.get("config", {}),
        "reps": reps,
        "discardReason": payload.get("discardReason"),
    }


def load_truth(path: Path, capture: dict[str, Any]) -> dict[int, dict[str, float]]:
    if not path.exists():
        raise BenchError(f"truth CSV not found: {path}")
    columns = capture.get("truthColumns", {})
    mapping = {
        "rep": "rep",
        "distanceM": "video_distance_m",
        "meanVelocityMps": "video_mean_mps",
        "peakVelocityMps": "video_peak_mps_smooth25ms",
    }
    mapping.update(
        {
            key: value
            for key, value in columns.items()
            if key in mapping
        }
    )
    time_mapping = {
        "bottomSessionS": "video_bottom_session_s",
        "topSessionS": "video_top_session_s",
    }
    time_mapping.update(
        {
            key: value
            for key, value in columns.items()
            if key in time_mapping
        }
    )
    rows: dict[int, dict[str, float]] = {}
    with path.open("r", encoding="utf-8-sig", newline="") as handle:
        reader = csv.DictReader(handle)
        if reader.fieldnames is None:
            raise BenchError(f"truth CSV has no header: {path}")
        missing_columns = [col for col in mapping.values() if col not in reader.fieldnames]
        if missing_columns:
            raise BenchError(
                f"truth CSV {path} is missing columns: {', '.join(missing_columns)} "
                f"(available: {', '.join(reader.fieldnames)})"
            )
        explicitly_mapped_times = {
            key: value for key, value in columns.items() if key in time_mapping
        }
        if explicitly_mapped_times:
            missing_time_columns = [
                value
                for value in explicitly_mapped_times.values()
                if value not in reader.fieldnames
            ]
            if missing_time_columns:
                raise BenchError(
                    f"truth CSV {path} is missing explicitly mapped session-time "
                    f"columns: {', '.join(missing_time_columns)} "
                    f"(available: {', '.join(reader.fieldnames)})"
                )
        time_columns_present = [
            column in reader.fieldnames for column in time_mapping.values()
        ]
        if any(time_columns_present) and not all(time_columns_present):
            raise BenchError(
                f"truth CSV {path} must provide both bottom and top session-time "
                f"columns, or neither (available: {', '.join(reader.fieldnames)})"
            )
        has_times = all(time_columns_present)
        for line_no, row in enumerate(reader, start=2):
            try:
                rep_index = int(float(row[mapping["rep"]]))
                parsed = {
                    "distanceM": float(row[mapping["distanceM"]]),
                    "meanVelocityMps": float(row[mapping["meanVelocityMps"]]),
                    "peakVelocityMps": float(row[mapping["peakVelocityMps"]]),
                }
                if has_times:
                    parsed["bottomS"] = float(row[time_mapping["bottomSessionS"]])
                    parsed["topS"] = float(row[time_mapping["topSessionS"]])
            except (TypeError, ValueError) as exc:
                raise BenchError(
                    f"truth CSV {path}:{line_no}: non-numeric value: {row}"
                ) from exc
            if rep_index in rows:
                raise BenchError(f"truth CSV {path}: duplicate rep {rep_index}")
            rows[rep_index] = parsed
    if not rows:
        raise BenchError(f"truth CSV is empty: {path}")
    return dict(sorted(rows.items()))


def session_info(path: Path) -> dict[str, Any]:
    data = load_json(path)
    raw = data.get("raw")
    if not isinstance(raw, list) or not raw:
        raise BenchError(f"session {path} has no raw packets")
    kinds: dict[str, int] = {}
    for entry in raw:
        kind = str(entry.get("kind", "?"))
        kinds[kind] = kinds.get(kind, 0) + 1
    return {
        "device": data.get("device"),
        "schema": data.get("schema"),
        "rawPacketCount": len(raw),
        "rawKinds": kinds,
        "storedRepCount": len(data.get("reps", [])),
    }


# ---------------------------------------------------------------------------
# Metrics
# ---------------------------------------------------------------------------


def safe_mean(values: Iterable[float]) -> float | None:
    data = list(values)
    return statistics.mean(data) if data else None


def mae(values: list[float]) -> float | None:
    return statistics.mean(abs(value) for value in values) if values else None


def rmse(values: list[float]) -> float | None:
    if not values:
        return None
    return math.sqrt(statistics.mean(value * value for value in values))


def max_abs(values: list[float]) -> float | None:
    return max(abs(value) for value in values) if values else None


def coefficient_of_variation(values: list[float]) -> float | None:
    if len(values) < 2:
        return None
    mean = statistics.mean(values)
    if abs(mean) < 1e-12:
        return None
    return statistics.stdev(values) / mean


def reference_uncertainty(
    capture: dict[str, Any],
    family: str,
    truth_rows: dict[int, dict[str, float]],
) -> dict[str, Any]:
    reference = capture.get("reference", {})
    spec = reference.get(family)
    if not isinstance(spec, dict):
        raise BenchError(
            f"{capture['id']}: reference.{family} is missing; "
            "cannot assess reference adequacy"
        )
    kind = spec.get("type")
    try:
        value = float(spec["value"])
    except (KeyError, TypeError, ValueError) as exc:
        raise BenchError(
            f"{capture['id']}: reference.{family}.value must be a number"
        ) from exc
    if not math.isfinite(value) or value <= 0:
        raise BenchError(
            f"{capture['id']}: reference.{family}.value must be finite and positive, "
            f"got {spec.get('value')!r}"
        )
    if kind == "relative":
        if family == "amplitude":
            base = statistics.mean(row["distanceM"] for row in truth_rows.values())
            absolute = value * base * 1000.0
            unit = "mm"
        elif family == "meanVelocity":
            base = statistics.mean(row["meanVelocityMps"] for row in truth_rows.values())
            absolute = value * base
            unit = "m/s"
        elif family == "peakVelocity":
            base = statistics.mean(row["peakVelocityMps"] for row in truth_rows.values())
            absolute = value * base
            unit = "m/s"
        else:
            raise BenchError(f"unknown reference family: {family}")
    elif kind == "absolute":
        if family == "amplitude":
            absolute = value * 1000.0
            unit = "mm"
        else:
            absolute = value
            unit = "m/s"
    else:
        raise BenchError(
            f"{capture['id']}: reference.{family}.type must be relative or absolute, "
            f"got {kind!r}"
        )
    return {
        "type": kind,
        "value": value,
        "absolute": absolute,
        "unit": unit,
        "notes": spec.get("notes", ""),
    }


def repeatability_result(
    capture: dict[str, Any],
    truth_rows: dict[int, dict[str, float]],
    app_reps: dict[int, dict[str, Any]],
    cv_target: float,
) -> dict[str, Any]:
    block = capture.get("repeatability")
    reasons: list[str] = []
    if not isinstance(block, dict):
        return {
            "reps": [],
            "sameAmplitude": False,
            "truthCv": None,
            "appCv": None,
            "target": cv_target,
            "valid": False,
            "reasons": ["capture has no repeatability block"],
        }
    try:
        rep_ids = [int(value) for value in block.get("reps", [])]
    except (TypeError, ValueError) as exc:
        raise BenchError(f"{capture['id']}: repeatability.reps must be integers") from exc
    same_amplitude = bool(block.get("sameAmplitude", False))
    if len(rep_ids) < 3:
        reasons.append("fewer than 3 reps in the repeatability block")
    missing = [rep for rep in rep_ids if rep not in truth_rows or rep not in app_reps]
    if missing:
        reasons.append(f"repeatability reps missing from truth or replay: {missing}")
    if not same_amplitude:
        reasons.append("repeatability block is not declared same-amplitude")
    truth_values = [truth_rows[rep]["distanceM"] for rep in rep_ids if rep in truth_rows]
    app_values = [app_reps[rep]["distanceM"] for rep in rep_ids if rep in app_reps]
    truth_cv = coefficient_of_variation(truth_values)
    app_cv = coefficient_of_variation(app_values)
    if truth_cv is None or app_cv is None:
        reasons.append("could not compute CV")
    elif truth_cv > cv_target:
        reasons.append(
            f"truth amplitude CV {truth_cv * 100:.2f}% exceeds the {cv_target * 100:.2f}% gate"
        )
    return {
        "reps": rep_ids,
        "sameAmplitude": same_amplitude,
        "truthCv": truth_cv,
        "appCv": app_cv,
        "target": cv_target,
        "valid": not reasons,
        "reasons": reasons,
    }


def pairing_result(
    matched_reps: list[int],
    truth_rows: dict[int, dict[str, float]],
    app_by_index: dict[int, dict[str, Any]],
    tolerance_s: float = 0.10,
) -> dict[str, Any]:
    """Check that each truth bottom→top window sits inside its matched App rep.

    Index-only pairing cannot detect a miss+extra offset (for example, App rep 2
    is physically the third movement while the counts still match). The truth
    CSV carries the video's bottom/top session times, and ``MFXReplay`` emits
    each rep's start/end on the same session clock, so containment is a cheap
    independent guard against that mispairing.
    """
    checks: list[dict[str, Any]] = []
    mismatches: list[int] = []
    for rep_index in matched_reps:
        app = app_by_index[rep_index]
        truth = truth_rows[rep_index]
        start_s = app.get("startS")
        end_s = app.get("endS")
        bottom_s = truth.get("bottomS")
        top_s = truth.get("topS")
        if start_s is None or end_s is None or bottom_s is None or top_s is None:
            continue
        finite = all(math.isfinite(float(value)) for value in (start_s, end_s, bottom_s, top_s))
        interval_ok = finite and end_s > start_s and top_s >= bottom_s
        contained = (
            interval_ok
            and start_s <= bottom_s + tolerance_s
            and end_s >= top_s - tolerance_s
        )
        check = {
            "rep": rep_index,
            "appStartS": start_s,
            "appEndS": end_s,
            "truthBottomS": bottom_s,
            "truthTopS": top_s,
            "startMarginS": (bottom_s - start_s) if finite else None,
            "endMarginS": (end_s - top_s) if finite else None,
            "consistent": contained,
        }
        checks.append(check)
        if not contained:
            mismatches.append(rep_index)
    return {
        "available": bool(checks),
        "checkedReps": len(checks),
        "toleranceS": tolerance_s,
        "mismatches": mismatches,
        "checks": checks,
    }


def compare(value: float, target: float, comparison: str) -> bool:
    epsilon = 1e-12
    if comparison == "<=":
        return value <= target + epsilon
    if comparison == "<":
        return value < target - epsilon
    if comparison == ">=":
        return value >= target - epsilon
    if comparison == ">":
        return value > target + epsilon
    raise BenchError(f"unsupported comparison: {comparison}")


def evaluate_gate(
    gate: dict[str, Any],
    observed_value: float | int | None,
    reference_info: dict[str, Any] | None,
    reference_ok: bool,
    reference_reason: str,
    repeatability: dict[str, Any],
    capture: dict[str, Any],
    gates_spec: dict[str, Any],
) -> dict[str, Any]:
    target = float(gate["target"])
    comparison = gate.get("comparison", "<=")
    observed_pass = (
        compare(float(observed_value), target, comparison)
        if observed_value is not None
        else None
    )
    accepted_roles = gates_spec.get("evaluation", {}).get("acceptedRoles", ["validation"])
    role = capture.get("role", "development")
    role_ok = role in accepted_roles
    gate_repeatability = bool(gate.get("repeatability", False))

    reason = ""
    if not role_ok:
        status = "informational"
        reason = f"capture role={role}; accepted roles: {', '.join(accepted_roles)}"
    elif observed_value is None:
        status = "not_evaluable"
        reason = "observed value is unavailable"
    elif gate.get("reference") and not reference_ok:
        status = "not_evaluable"
        reason = reference_reason
    elif gate_repeatability and not repeatability["valid"]:
        status = "not_evaluable"
        reason = "; ".join(repeatability["reasons"])
    elif observed_pass:
        status = "pass"
    else:
        status = "fail"

    result: dict[str, Any] = {
        "id": gate["id"],
        "label": gate.get("label", gate["id"]),
        "unit": gate.get("unit", ""),
        "target": target,
        "comparison": comparison,
        "observed": observed_value,
        "observedPass": observed_pass,
        "reference": reference_info,
        "referenceAdequate": reference_ok if gate.get("reference") else None,
        "repeatabilityValid": repeatability["valid"] if gate_repeatability else None,
        "status": status,
        "reason": reason,
    }
    return result


def evaluate_run(
    run: dict[str, Any],
    capture: dict[str, Any],
    truth_rows: dict[int, dict[str, float]],
    gates_spec: dict[str, Any],
    replay_bin: Path,
) -> dict[str, Any]:
    config = run.get("config") or {}
    replay = run_replay(replay_bin, repo_path(capture["session"]), config)
    app_list = replay["reps"]
    app_by_index = {rep["index"]: rep for rep in app_list}
    missing_reps = sorted(rep for rep in truth_rows if rep not in app_by_index)
    extra_reps = sorted(rep for rep in app_by_index if rep not in truth_rows)
    matched_reps = sorted(rep for rep in truth_rows if rep in app_by_index)

    gates = gates_spec.get("gates", [])
    targets = {gate["id"]: float(gate["target"]) for gate in gates}
    amp_target_mm = targets.get("amplitudeMaxAbsMm", 10.0)
    mean_target = targets.get("meanVelocityMaeMps", 0.02)
    peak_target = targets.get("peakVelocityMaeMps", 0.05)

    per_rep: list[dict[str, Any]] = []
    amp_errors: list[float] = []
    mean_errors: list[float] = []
    peak_errors: list[float] = []
    for rep_index in matched_reps:
        app = app_by_index[rep_index]
        truth = truth_rows[rep_index]
        dist_error_mm = (app["distanceM"] - truth["distanceM"]) * 1000.0
        mean_error = app["meanVelocityMps"] - truth["meanVelocityMps"]
        peak_error = app["peakVelocityMps"] - truth["peakVelocityMps"]
        amp_errors.append(dist_error_mm)
        mean_errors.append(mean_error)
        peak_errors.append(peak_error)
        per_rep.append(
            {
                "rep": rep_index,
                "app": {
                    "distanceM": app["distanceM"],
                    "meanVelocityMps": app["meanVelocityMps"],
                    "peakVelocityMps": app["peakVelocityMps"],
                    "durationS": app["durationS"],
                    "waveformSamples": app["waveformSamples"],
                    "startS": app.get("startS"),
                    "endS": app.get("endS"),
                },
                "truth": {
                    "distanceM": truth["distanceM"],
                    "meanVelocityMps": truth["meanVelocityMps"],
                    "peakVelocityMps": truth["peakVelocityMps"],
                    "bottomS": truth.get("bottomS"),
                    "topS": truth.get("topS"),
                },
                "errors": {
                    "amplitudeMm": dist_error_mm,
                    "meanVelocityMps": mean_error,
                    "peakVelocityMps": peak_error,
                },
                "errorsPct": {
                    "amplitude": (
                        dist_error_mm / (truth["distanceM"] * 1000.0) * 100.0
                        if truth["distanceM"]
                        else None
                    ),
                    "meanVelocity": (
                        mean_error / truth["meanVelocityMps"] * 100.0
                        if truth["meanVelocityMps"]
                        else None
                    ),
                    "peakVelocity": (
                        peak_error / truth["peakVelocityMps"] * 100.0
                        if truth["peakVelocityMps"]
                        else None
                    ),
                },
                "outsideGate": {
                    "amplitude": abs(dist_error_mm) > amp_target_mm,
                    "meanVelocity": abs(mean_error) > mean_target,
                    "peakVelocity": abs(peak_error) > peak_target,
                },
            }
        )

    metrics: dict[str, Any] = {
        "amplitudeMaeMm": mae(amp_errors),
        "amplitudeMaxAbsMm": max_abs(amp_errors),
        "amplitudeBiasMm": safe_mean(amp_errors),
        "amplitudeRmseMm": rmse(amp_errors),
        "meanVelocityMaeMps": mae(mean_errors),
        "meanVelocityMaxAbsMps": max_abs(mean_errors),
        "meanVelocityBiasMps": safe_mean(mean_errors),
        "meanVelocityRmseMps": rmse(mean_errors),
        "peakVelocityMaeMps": mae(peak_errors),
        "peakVelocityMaxAbsMps": max_abs(peak_errors),
        "peakVelocityBiasMps": safe_mean(peak_errors),
        "peakVelocityRmseMps": rmse(peak_errors),
        "missedReps": len(missing_reps),
        "extraReps": len(extra_reps),
    }

    pairing = pairing_result(matched_reps, truth_rows, app_by_index)
    metrics["pairingMismatches"] = (
        len(pairing["mismatches"]) if pairing["available"] else None
    )

    cv_gate = next((gate for gate in gates if gate.get("repeatability")), None)
    cv_target = float(cv_gate["target"]) if cv_gate else 0.03
    repeatability = repeatability_result(capture, truth_rows, app_by_index, cv_target)
    metrics["amplitudeCv"] = repeatability["appCv"]

    reference_families = sorted(
        {gate["reference"] for gate in gates if gate.get("reference")}
    )
    reference_by_family = {
        family: reference_uncertainty(capture, family, truth_rows)
        for family in reference_families
    }
    max_ratio = float(
        gates_spec.get("evaluation", {}).get(
            "maxReferenceToTargetRatio", 1.0 / 3.0
        )
    )
    gate_results: list[dict[str, Any]] = []
    for gate in gates:
        reference_info: dict[str, Any] | None = None
        reference_ok = True
        reference_reason = ""
        if gate.get("reference"):
            family = gate["reference"]
            if family not in reference_by_family:
                reference_ok = False
                reference_reason = f"reference.{family} not configured"
            else:
                ref = reference_by_family[family]
                allowed = float(gate["target"]) * max_ratio
                adequate = ref["absolute"] <= allowed + 1e-12
                reference_info = {
                    "family": family,
                    "uncertainty": ref["absolute"],
                    "unit": ref["unit"],
                    "allowed": allowed,
                    "ratio": (
                        ref["absolute"] / float(gate["target"])
                        if float(gate["target"])
                        else None
                    ),
                    "adequate": adequate,
                }
                reference_ok = adequate
                if not adequate:
                    reference_reason = (
                        f"reference uncertainty {ref['absolute']:.3g} {ref['unit']} "
                        f"exceeds allowed {allowed:.3g} {ref['unit']} "
                        f"(target {gate['target']} / 3)"
                    )
        gate_results.append(
            evaluate_gate(
                gate=gate,
                observed_value=metrics.get(gate["observed"]),
                reference_info=reference_info,
                reference_ok=reference_ok,
                reference_reason=reference_reason,
                repeatability=repeatability,
                capture=capture,
                gates_spec=gates_spec,
            )
        )

    accepted_roles = gates_spec.get("evaluation", {}).get(
        "acceptedRoles", ["validation"]
    )
    role_ok = capture.get("role") in accepted_roles
    statuses = [gate["status"] for gate in gate_results]
    if not role_ok:
        overall = "informational"
    elif "fail" in statuses:
        overall = "fail"
    elif "not_evaluable" in statuses:
        overall = "not_evaluable"
    else:
        overall = "pass"
    eligible = role_ok and all(
        gate["status"] in ("pass", "fail") for gate in gate_results
    )

    reference_checks: list[dict[str, Any]] = []
    for family in reference_families:
        family_gates = [gate for gate in gates if gate.get("reference") == family]
        strictest_target = min(float(gate["target"]) for gate in family_gates)
        allowed = strictest_target * max_ratio
        ref = reference_by_family[family]
        reference_checks.append(
            {
                "family": family,
                "label": FAMILY_ZH.get(family, family),
                "uncertainty": ref["absolute"],
                "unit": ref["unit"],
                "type": ref["type"],
                "value": ref["value"],
                "truthMean": (
                    statistics.mean(
                        row[
                            {
                                "amplitude": "distanceM",
                                "meanVelocity": "meanVelocityMps",
                                "peakVelocity": "peakVelocityMps",
                            }[family]
                        ]
                        for row in truth_rows.values()
                    )
                ),
                "strictestTarget": strictest_target,
                "allowed": allowed,
                "adequate": ref["absolute"] <= allowed + 1e-12,
                "notes": ref.get("notes", ""),
            }
        )

    return {
        "id": run["id"],
        "title": run.get("title", run["id"]),
        "primary": bool(run.get("primary", False)),
        "capture": capture["id"],
        "captureRole": capture.get("role"),
        "referenceGrade": capture.get("reference", {}).get("grade"),
        "config": config,
        "replayConfig": replay["config"],
        "discardReason": replay["discardReason"],
        "detection": {
            "truthReps": len(truth_rows),
            "appReps": len(app_list),
            "matchedReps": len(matched_reps),
            "missingReps": missing_reps,
            "extraReps": extra_reps,
        },
        "reps": per_rep,
        "metrics": metrics,
        "pairing": pairing,
        "repeatability": repeatability,
        "reference": reference_by_family,
        "referenceChecks": reference_checks,
        "gates": gate_results,
        "overall": {
            "status": overall,
            "eligible": eligible,
            "observedFailures": [
                gate["id"] for gate in gate_results if gate["observedPass"] is False
            ],
            "observedPasses": [
                gate["id"] for gate in gate_results if gate["observedPass"] is True
            ],
            "notEvaluable": [
                gate["id"] for gate in gate_results if gate["status"] == "not_evaluable"
            ],
        },
    }


def clear_signals(run: dict[str, Any]) -> list[dict[str, Any]]:
    """Per-rep errors that exceed the reference uncertainty (rough signal only)."""
    reference = run.get("reference", {})
    signals: list[dict[str, Any]] = []
    for rep in run["reps"]:
        checks = (
            ("amplitude", "amplitudeMm", "mm", 1),
            ("meanVelocity", "meanVelocityMps", "m/s", 3),
            ("peakVelocity", "peakVelocityMps", "m/s", 3),
        )
        for family, error_key, unit, digits in checks:
            ref = reference.get(family)
            if not ref:
                continue
            error = rep["errors"][error_key]
            if abs(error) > ref["absolute"]:
                signals.append(
                    {
                        "rep": rep["rep"],
                        "family": family,
                        "label": FAMILY_ZH.get(family, family),
                        "error": error,
                        "unit": unit,
                        "digits": digits,
                        "reference": ref["absolute"],
                    }
                )
    return signals


# ---------------------------------------------------------------------------
# Markdown report
# ---------------------------------------------------------------------------


def fmt_number(value: float | int | None, digits: int = 3, signed: bool = False) -> str:
    if value is None:
        return "—"
    if isinstance(value, int):
        return str(value)
    pattern = f"{{:+.{digits}f}}" if signed else f"{{:.{digits}f}}"
    return pattern.format(value)


def fmt_observed(gate: dict[str, Any]) -> str:
    observed = gate["observed"]
    unit = gate["unit"]
    if observed is None:
        return "—"
    if unit == "ratio":
        return f"{observed * 100:.2f}%"
    if unit == "mm":
        return f"{observed:.1f} mm"
    if unit == "m/s":
        return f"{observed:.3f} m/s"
    if unit == "reps":
        return f"{int(observed)} 组"
    return f"{observed}"


def fmt_target(gate: dict[str, Any]) -> str:
    target = gate["target"]
    unit = gate["unit"]
    comparison = gate["comparison"]
    if unit == "ratio":
        return f"{comparison} {target * 100:.2f}%"
    if unit == "mm":
        return f"{comparison} {target:.1f} mm"
    if unit == "m/s":
        return f"{comparison} {target:.3f} m/s"
    if unit == "reps":
        return f"{comparison} {int(target)} 组"
    return f"{comparison} {target}"


def fmt_reference(gate: dict[str, Any]) -> str:
    reference = gate.get("reference")
    if not reference:
        return "—"
    if reference["adequate"]:
        return "是"
    if reference["unit"] == "mm":
        return f"否（±{reference['uncertainty']:.1f} mm > {reference['allowed']:.2f} mm）"
    return (
        f"否（±{reference['uncertainty']:.3f} {reference['unit']} "
        f"> {reference['allowed']:.3f} {reference['unit']}）"
    )


def render_markdown(
    manifest: dict[str, Any],
    manifest_path: Path,
    manifest_sha: str,
    gates_spec: dict[str, Any],
    gates_path: Path,
    gates_sha: str,
    captures: dict[str, dict[str, Any]],
    session_meta: dict[str, dict[str, Any]],
    runs: list[dict[str, Any]],
    metadata: dict[str, Any],
) -> str:
    lines: list[str] = []
    add = lines.append
    add(f"# MFX L1 精度基准报告 — {manifest.get('dataset', manifest_path.stem)}")
    add("")
    add(f"- 数据集：{manifest.get('title', manifest.get('dataset', ''))}")
    add(f"- 生成时间（UTC）：{metadata['generatedAt']}")
    add(f"- 引擎提交：`{metadata['git'].get('commit') or 'unknown'}`"
        f"（分支 `{metadata['git'].get('branch') or 'unknown'}`，"
        f"引擎工作区有改动：{metadata['git'].get('engineDirty')}，"
        f"基准工具工作区有改动：{metadata['git'].get('benchDirty')}）")
    add(f"- 基准脚本：`bench/accuracy_bench.py`（SHA256 `{metadata['scriptSha256']}`）")
    add(f"- 清单：`{rel_to_repo(manifest_path)}`（SHA256 `{manifest_sha}`）")
    add(f"- 门限：`{gates_spec.get('name')}`（`{rel_to_repo(gates_path)}`，SHA256 `{gates_sha}`）")
    add("")
    add("> 这是工程验收报告，不是产品精度声明。只有 `role=validation` 且参考充分的数据集才能给出 L1 通过/不通过；"
        "开发集和调参集的结论一律标为「仅参考」。")
    add("")

    primary = next((run for run in runs if run["primary"]), runs[0] if runs else None)
    add("## 结论")
    add("")
    if primary is None:
        add("- 没有可评估的 run。")
    else:
        capture = captures[primary["capture"]]
        role = primary["captureRole"]
        grade = primary["referenceGrade"]
        add(f"- 主配置：`{primary['id']}`（{primary['title']}）。")
        add(f"- 数据角色：`{role}`，参考等级：`{grade}`。")
        if primary["overall"]["status"] == "informational":
            add("- **本数据集不能用于 L1 验收**：它不是 validation 集，且/或参考精度不足。以下数字仅用于定位问题和复现基线。")
        elif primary["overall"]["status"] == "not_evaluable":
            add("- **L1 判定：不可评估**：至少一项门限的参考不确定度超过目标/3 或重复性组无效。")
        elif primary["overall"]["status"] == "pass":
            add("- **L1 判定：通过**（仅适用于本验证集与声明的参考条件）。")
        else:
            add("- **L1 判定：未通过**。")
        failures = primary["overall"]["observedFailures"]
        if failures:
            labels = [gate["label"] for gate in primary["gates"] if gate["id"] in failures]
            add(f"- 观测未达标项（{len(failures)}/{len(primary['gates'])}）：{ '、'.join(labels) }。")
        else:
            add(f"- 观测未达标项：无（{len(primary['gates'])} 项全部达到数值门限）。")
        if (
            primary["repeatability"]["appCv"] is not None
            and primary["repeatability"]["truthCv"] is not None
        ):
            add(
                f"- 同幅度组幅度 CV：App {primary['repeatability']['appCv'] * 100:.2f}%"
                f"（真值 {primary['repeatability']['truthCv'] * 100:.2f}%，"
                f"门限 {primary['repeatability']['target'] * 100:.2f}%）；"
                f"重复性组{'有效' if primary['repeatability']['valid'] else '无效'}。"
            )
        elif primary["repeatability"]["appCv"] is not None:
            add(
                f"- 同幅度组幅度 CV：App {primary['repeatability']['appCv'] * 100:.2f}%，"
                "但真值 CV 无法计算；重复性组无效。"
            )
        signals = clear_signals(primary)
        if signals:
            parts = [
                f"rep {item['rep']} {item['label']} {item['error']:+.{item['digits']}f} {item['unit']}"
                f"（参考 ±{item['reference']:.{item['digits']}f} {item['unit']}）"
                for item in signals
            ]
            add("- 超过参考不确定度的明确信号：" + "；".join(parts) + "。")
        else:
            add("- 没有单组误差超过参考不确定度。")
        if len(runs) > 1:
            add("- 其他配置可见下方各 run；不要用开发集挑选参数后直接当作验证结果。")
    add("")

    add("## 数据与参考")
    add("")
    for capture_id, capture in captures.items():
        meta = session_meta.get(capture_id, {})
        add(f"### `{capture_id}`")
        add("")
        add(f"- 角色：`{capture.get('role')}`；参考等级：`{capture.get('reference', {}).get('grade')}`。")
        add(f"- 会话：`{capture['session']}`（SHA256 `{capture.get('sessionSha256') or '未声明'}`）。")
        if meta:
            kinds = "、".join(
                f"{kind} {count}" for kind, count in sorted(meta.get("rawKinds", {}).items())
            )
            add(f"- 原始包：{meta.get('rawPacketCount')} 个（{kinds}）；录像/回放前侧车中的 rep：{meta.get('storedRepCount')} 组。")
        add(f"- 真值：`{capture['truth']}`（SHA256 `{capture.get('truthSha256') or '未声明'}`）。")
        add(f"- 参考方法：{capture.get('reference', {}).get('scaleMethod', '未记录')}")
        if capture.get("reference", {}).get("notes"):
            add(f"- 参考局限：{capture['reference']['notes']}")
        add("")

    for capture_id, capture in captures.items():
        capture_runs = [run for run in runs if run["capture"] == capture_id]
        if not capture_runs:
            continue
        first = capture_runs[0]
        add(f"### 参考充分性 — `{capture_id}`")
        add("")
        add("| 参考量 | 真值均值 | 参考不确定度 | 最严门限 | 允许参考误差（门限/3） | 是否充分 |")
        add("|---|---:|---:|---:|---:|---|")
        for check in first["referenceChecks"]:
            truth_mean = check["truthMean"]
            if check["family"] == "amplitude":
                mean_text = f"{truth_mean:.4f} m"
                unc_text = f"±{check['uncertainty']:.1f} mm ({check['value'] * 100:.0f}%)"
                target_text = f"{check['strictestTarget']:.1f} mm"
                allowed_text = f"{check['allowed']:.2f} mm"
            else:
                mean_text = f"{truth_mean:.4f} m/s"
                unc_text = f"±{check['uncertainty']:.3f} m/s"
                target_text = f"{check['strictestTarget']:.3f} m/s"
                allowed_text = f"{check['allowed']:.3f} m/s"
            add(
                f"| {check['label']} | {mean_text} | {unc_text} | {target_text} | "
                f"{allowed_text} | {'是' if check['adequate'] else '否'} |"
            )
        add("")
        add("> 参考不确定度必须不超过目标的 1/3；否则该指标只作探索，不能用于 L1 验收。")
        add("")

    for run in runs:
        add(f"## Run `{run['id']}` — {run['title']}")
        add("")
        add(f"- 数据：`{run['capture']}`（角色 `{run['captureRole']}`，参考等级 `{run['referenceGrade']}`）。")
        config = run["config"]
        add(
            "- 配置："
            f"gyroEnabled={config.get('gyroEnabled')}，"
            f"gyroScale={config.get('gyroScale')}，"
            f"gyroAxisSigns={config.get('gyroAxisSigns')}，"
            f"gyroOrderShift={config.get('gyroOrderShift', 0)}，"
            f"travelScale={config.get('travelScale', 1.0)}。"
        )
        detection = run["detection"]
        add(
            f"- 组数：真值 {detection['truthReps']}，回放 {detection['appReps']}，"
            f"配对 {detection['matchedReps']}，漏抓 {len(detection['missingReps'])}，"
            f"多抓 {len(detection['extraReps'])}。"
        )
        if detection["missingReps"]:
            add(f"- 漏抓 rep：{detection['missingReps']}。")
        if detection["extraReps"]:
            add(f"- 多抓 rep：{detection['extraReps']}。")
        pairing = run["pairing"]
        if pairing["available"]:
            add(
                f"- 时间配对 QA：检查 {pairing['checkedReps']} 组，"
                f"真值 bottom→top 须落在对应 App rep 区间内（容差 ±{pairing['toleranceS']:.2f} s）；"
                f"错位/超窗 {len(pairing['mismatches'])} 组。"
            )
            if pairing["mismatches"]:
                parts = []
                for check in pairing["checks"]:
                    if not check["consistent"]:
                        parts.append(
                            f"rep {check['rep']}（App {check['appStartS']:.2f}–{check['appEndS']:.2f} s，"
                            f"真值 {check['truthBottomS']:.2f}–{check['truthTopS']:.2f} s）"
                        )
                add("- 配对异常：" + "；".join(parts) + "。")
        else:
            add(
                "- 时间配对 QA：缺少真值 bottom/top 时间列或回放 start/end，"
                "无法检测“漏抓+多抓”造成的 index 错位（validation 必须提供）。"
            )
        add("")
        add("### 逐组对比")
        add("")
        add("| 组 | 幅度 App (m) | 幅度 真值 (m) | Δ幅度 (mm) | 均速 App (m/s) | 均速 真值 (m/s) | Δ均速 (m/s) | 峰值 App (m/s) | 峰值 真值 (m/s) | Δ峰值 (m/s) |")
        add("|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        for rep in run["reps"]:
            app = rep["app"]
            truth = rep["truth"]
            errors = rep["errors"]
            flags = rep["outsideGate"]
            amp_error = f"{errors['amplitudeMm']:+.1f}"
            mean_error = f"{errors['meanVelocityMps']:+.3f}"
            peak_error = f"{errors['peakVelocityMps']:+.3f}"
            if flags["amplitude"]:
                amp_error = f"**{amp_error}**"
            if flags["meanVelocity"]:
                mean_error = f"**{mean_error}**"
            if flags["peakVelocity"]:
                peak_error = f"**{peak_error}**"
            add(
                f"| {rep['rep']} | {app['distanceM']:.3f} | {truth['distanceM']:.3f} | {amp_error} | "
                f"{app['meanVelocityMps']:.3f} | {truth['meanVelocityMps']:.3f} | {mean_error} | "
                f"{app['peakVelocityMps']:.3f} | {truth['peakVelocityMps']:.3f} | {peak_error} |"
            )
        add("")
        add("> 加粗 = 该组误差超过 L1 的单组门限（幅度 10 mm、均速 0.02 m/s、峰值 0.05 m/s）。")
        add("")

        add("### L1 门限对照")
        add("")
        add("| 指标 | 观测 | 门限 | 观测达标 | 参考充分 | 门禁状态 |")
        add("|---|---:|---:|---|---|---|")
        for gate in run["gates"]:
            observed_pass = gate["observedPass"]
            observed_text = "—" if observed_pass is None else ("是" if observed_pass else "否")
            reference_text = fmt_reference(gate)
            add(
                f"| {gate['label']} | {fmt_observed(gate)} | {fmt_target(gate)} | "
                f"{observed_text} | {reference_text} | {STATUS_ZH.get(gate['status'], gate['status'])} |"
            )
        add("")
        add(
            f"- 总体状态：**{STATUS_ZH.get(run['overall']['status'], run['overall']['status'])}**"
            f"（`{run['overall']['status']}`），可用于验收：`{run['overall']['eligible']}`。"
        )
        add("")

        add("### 误差统计")
        add("")
        metrics = run["metrics"]
        add("| 指标 | MAE | RMSE | 偏差（App − 真值） | 最大绝对误差 |")
        add("|---|---:|---:|---:|---:|")
        add(
            f"| 幅度 (mm) | {fmt_number(metrics['amplitudeMaeMm'], 1)} | "
            f"{fmt_number(metrics['amplitudeRmseMm'], 1)} | "
            f"{fmt_number(metrics['amplitudeBiasMm'], 1, signed=True)} | "
            f"{fmt_number(metrics['amplitudeMaxAbsMm'], 1)} |"
        )
        add(
            f"| 向心均速 (m/s) | {fmt_number(metrics['meanVelocityMaeMps'], 3)} | "
            f"{fmt_number(metrics['meanVelocityRmseMps'], 3)} | "
            f"{fmt_number(metrics['meanVelocityBiasMps'], 3, signed=True)} | "
            f"{fmt_number(metrics['meanVelocityMaxAbsMps'], 3)} |"
        )
        add(
            f"| 峰值速度 (m/s) | {fmt_number(metrics['peakVelocityMaeMps'], 3)} | "
            f"{fmt_number(metrics['peakVelocityRmseMps'], 3)} | "
            f"{fmt_number(metrics['peakVelocityBiasMps'], 3, signed=True)} | "
            f"{fmt_number(metrics['peakVelocityMaxAbsMps'], 3)} |"
        )
        add("")
        repeatability = run["repeatability"]
        add("### 重复性")
        add("")
        if repeatability["appCv"] is None:
            add("- 无法计算同幅度组 CV（缺少重复性分组或配对不足）。")
        else:
            add(
                f"- 重复性组：reps {repeatability['reps']}，sameAmplitude={repeatability['sameAmplitude']}。"
            )
            truth_cv_text = (
                f"{repeatability['truthCv'] * 100:.2f}%"
                if repeatability["truthCv"] is not None
                else "无法计算"
            )
            add(
                f"- App 幅度 CV：**{repeatability['appCv'] * 100:.2f}%**；"
                f"真值幅度 CV：**{truth_cv_text}**。"
            )
            add(f"- 组有效性：{'有效' if repeatability['valid'] else '无效'}"
                + (f"（{'; '.join(repeatability['reasons'])}）" if repeatability["reasons"] else "。"))
        add("")
        if run.get("discardReason"):
            add(f"- 回放最后丢弃原因：{run['discardReason']}")
            add("")

    add("## 复跑")
    add("")
    add("```bash")
    add("python3 bench/accuracy_bench.py \\")
    add(f"  --manifest {rel_to_repo(manifest_path)} \\")
    add("  --out bench/reports/<name>.md --json-out bench/reports/<name>.json")
    add("```")
    add("")
    add("## 限制")
    add("")
    add("- 报告只比较配对的 rep；不会根据视频重新做动作分段，因此“漏抓/多抓”只反映按 index 的配对结果。")
    add("- 参考不确定度按 manifest 声明；它不是从视频逐帧误差自动估计出来的。")
    add("- 单次会话、单个受试者、单种夹持的结果不能代表总体精度；跨人、跨日、跨夹持需要独立验证集。")
    add("- 本报告不把 `app_*` 列当真值；所有 App 数值都由原始包重放得到。")
    add("")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", required=True, type=Path, help="capture/run manifest JSON")
    parser.add_argument("--gates", type=Path, default=DEFAULT_GATES, help="L1 gates JSON")
    parser.add_argument("--replay-bin", type=Path, default=None, help="prebuilt MFXReplay binary")
    parser.add_argument("--no-build", action="store_true", help="do not run swift build before replay")
    parser.add_argument("--out", type=Path, default=None, help="Markdown report path")
    parser.add_argument("--json-out", type=Path, default=None, help="JSON report path")
    parser.add_argument(
        "--fail-on-gate",
        action="store_true",
        help=(
            "for an accepted validation capture, exit 1 on L1 fail and 2 on "
            "not_evaluable; development/tuning remains exit 0"
        ),
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    manifest_path = args.manifest if args.manifest.is_absolute() else REPO_ROOT / args.manifest
    gates_path = args.gates if args.gates.is_absolute() else REPO_ROOT / args.gates
    manifest = load_json(manifest_path)
    gates_spec = load_json(gates_path)
    if manifest.get("schema") != 1:
        raise BenchError(f"unsupported manifest schema: {manifest.get('schema')!r}")
    if gates_spec.get("schema") != 1:
        raise BenchError(f"unsupported gates schema: {gates_spec.get('schema')!r}")

    captures: dict[str, dict[str, Any]] = {}
    for capture in manifest.get("captures", []):
        capture_id = capture.get("id")
        if not capture_id:
            raise BenchError("capture is missing id")
        if capture_id in captures:
            raise BenchError(f"duplicate capture id: {capture_id}")
        captures[capture_id] = capture
    if not captures:
        raise BenchError("manifest has no captures")
    runs_spec = manifest.get("runs", [])
    if not runs_spec:
        raise BenchError("manifest has no runs")

    verify_manifest_hashes(manifest)
    session_meta = {
        capture_id: session_info(repo_path(capture["session"]))
        for capture_id, capture in captures.items()
    }

    replay_bin = args.replay_bin or DEFAULT_REPLAY
    if not args.no_build:
        build_replay()
    if not replay_bin.exists():
        raise BenchError(
            f"MFXReplay binary not found: {replay_bin}; run without --no-build or pass --replay-bin"
        )

    runs: list[dict[str, Any]] = []
    for run_spec in runs_spec:
        capture_id = run_spec.get("capture")
        if capture_id not in captures:
            raise BenchError(f"run {run_spec.get('id')!r} references unknown capture {capture_id!r}")
        capture = captures[capture_id]
        truth_rows = load_truth(repo_path(capture["truth"]), capture)
        run = evaluate_run(
            run=run_spec,
            capture=capture,
            truth_rows=truth_rows,
            gates_spec=gates_spec,
            replay_bin=replay_bin,
        )
        runs.append(run)

    primary_runs = [run for run in runs if run["primary"]]
    if len(primary_runs) > 1:
        raise BenchError("more than one primary run")
    if not primary_runs:
        runs[0]["primary"] = True

    metadata = {
        "generatedAt": utc_now(),
        "git": git_info(),
        "scriptSha256": sha256_file(Path(__file__).resolve()),
        "manifestPath": rel_to_repo(manifest_path),
        "manifestSha256": sha256_file(manifest_path),
        "gatesPath": rel_to_repo(gates_path),
        "gatesSha256": sha256_file(gates_path),
        "gatesName": gates_spec.get("name"),
    }
    markdown = render_markdown(
        manifest=manifest,
        manifest_path=manifest_path,
        manifest_sha=metadata["manifestSha256"],
        gates_spec=gates_spec,
        gates_path=gates_path,
        gates_sha=metadata["gatesSha256"],
        captures=captures,
        session_meta=session_meta,
        runs=runs,
        metadata=metadata,
    )

    json_report = {
        "schema": 1,
        "dataset": manifest.get("dataset"),
        "title": manifest.get("title"),
        "generatedAt": metadata["generatedAt"],
        "git": metadata["git"],
        "tool": {
            "path": "bench/accuracy_bench.py",
            "sha256": metadata["scriptSha256"],
        },
        "manifest": {
            "path": metadata["manifestPath"],
            "sha256": metadata["manifestSha256"],
        },
        "gates": {
            "name": metadata["gatesName"],
            "path": metadata["gatesPath"],
            "sha256": metadata["gatesSha256"],
            "definition": gates_spec,
        },
        "captures": captures,
        "sessionInfo": session_meta,
        "runs": runs,
    }

    if args.out:
        out_path = args.out if args.out.is_absolute() else REPO_ROOT / args.out
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(markdown, encoding="utf-8")
        print(f"wrote {rel_to_repo(out_path)}")
    if args.json_out:
        json_path = args.json_out if args.json_out.is_absolute() else REPO_ROOT / args.json_out
        json_path.parent.mkdir(parents=True, exist_ok=True)
        json_path.write_text(
            json.dumps(json_report, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        print(f"wrote {rel_to_repo(json_path)}")

    primary = next(run for run in runs if run["primary"])
    print(
        f"{primary['id']}: status={primary['overall']['status']} "
        f"eligible={primary['overall']['eligible']} "
        f"failures={primary['overall']['observedFailures']}"
    )
    if not args.out:
        print(markdown)
    if args.fail_on_gate:
        accepted_roles = gates_spec.get("evaluation", {}).get("acceptedRoles", ["validation"])
        if primary["captureRole"] in accepted_roles:
            if primary["overall"]["status"] == "fail":
                print("L1 gate failed for an accepted validation capture", file=sys.stderr)
                return 1
            if primary["overall"]["status"] == "not_evaluable":
                print("L1 verdict not_evaluable; CI treats this as non-pass", file=sys.stderr)
                return 2
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except BenchError as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(2)

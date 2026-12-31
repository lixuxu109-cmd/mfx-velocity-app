#!/usr/bin/env python3
"""L0 truth-source qualification pipeline.

This is the runnable entry point behind `docs/L0-SHOOT-CARD.md` and
`docs/PRECISION-PLAN.md` layer L0.  Given one capture config it:

1. runs `Tools/clip_audit.py` (frame count / duration / pts);
2. runs `Tools/truth_extract.py` (subpixel tracking + per-rep uncertainty);
3. optionally runs `Tools/capture_check.py` against an App session;
4. evaluates the L1 one-third reference limits and writes `l0_report.md` /
   `l0_report.json`.

Reference budget limits (standard uncertainty, k=1):

    amplitude     <= 1.667 mm
    mean velocity <= 0.0067 m/s
    peak velocity <= 0.0167 m/s

Exit codes: 0 = overall pass; 1 = fail / not_evaluable; 2 = bad config or
unusable input.  A missing-frame clip is a warning, not an automatic failure:
the pts timeline is authoritative and the measured budget decides.  A legacy
frame-index timeline, a non-240-fps source, a tracking-noise failure, a short
protocol scale, or an over-limit budget cannot pass.

Usage (run with the numpy-enabled venv):

    .venv/bin/python Tools/l0_truth_pipeline.py \
        --config bench/l0/<capture>.json \
        --out-dir analysis/l0/<capture>
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "Tools"

REFERENCE_LIMITS = (
    ("amplitude", "mm", "video_u_amp_mm", 1.667),
    ("mean velocity", "m/s", "video_u_mean_mps", 0.0067),
    ("peak velocity", "m/s", "video_u_peak_mps", 0.0167),
)

MAX_STATIC_SIGMA_PX = 0.30
NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")


class ConfigError(ValueError):
    """The capture config is missing a required value or has the wrong type."""


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _is_placeholder(value: Any) -> bool:
    return isinstance(value, str) and ("TODO" in value or "REPLACE" in value)


def _number(value: Any, name: str) -> float:
    if _is_placeholder(value) or value is None:
        raise ConfigError(f"{name} is not filled in")
    try:
        result = float(value)
    except (TypeError, ValueError) as error:
        raise ConfigError(f"{name} must be a number, got {value!r}") from error
    if not math.isfinite(result):
        raise ConfigError(f"{name} must be finite")
    return result


def _integer(value: Any, name: str, minimum: Optional[int] = None) -> int:
    number = _number(value, name)
    if abs(number - round(number)) > 1e-9:
        raise ConfigError(f"{name} must be an integer, got {value!r}")
    result = int(round(number))
    if minimum is not None and result < minimum:
        raise ConfigError(f"{name} must be >= {minimum}")
    return result


def _points(value: Any, name: str, count: int) -> list[float]:
    if _is_placeholder(value) or value is None:
        raise ConfigError(f"{name} is not filled in")
    if isinstance(value, (list, tuple)):
        parts = list(value)
    else:
        parts = [part.strip() for part in re.split(r"[,\s]+", str(value).strip()) if part.strip()]
    if len(parts) != count:
        raise ConfigError(f"{name} needs {count} comma-separated numbers")
    return [_number(part, f"{name}[{index}]") for index, part in enumerate(parts)]


def _resolve(path_text: str) -> Path:
    path = Path(path_text).expanduser()
    return path if path.is_absolute() else (ROOT / path)


def load_config(path: Path) -> dict[str, Any]:
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except OSError as error:
        raise ConfigError(f"cannot read config: {error}") from error
    except json.JSONDecodeError as error:
        raise ConfigError(f"config is not valid JSON: {error}") from error
    if not isinstance(raw, dict):
        raise ConfigError("config must be a JSON object")
    if raw.get("schema") != 1:
        raise ConfigError("config schema must be 1")

    name = raw.get("name")
    if not isinstance(name, str) or not name.strip() or _is_placeholder(name):
        raise ConfigError("name must be a filled-in string")
    if not NAME_RE.match(name):
        raise ConfigError("name may contain only letters, digits, dot, underscore and hyphen")

    video = raw.get("video")
    if not isinstance(video, str) or not video.strip() or _is_placeholder(video):
        raise ConfigError("video must be a filled-in path")

    source_fps = _number(raw.get("sourceFps", 240.0), "sourceFps")
    if source_fps <= 0:
        raise ConfigError("sourceFps must be positive")
    min_source_fps = _number(raw.get("minSourceFps", 240.0), "minSourceFps")
    if min_source_fps <= 0:
        raise ConfigError("minSourceFps must be positive")

    tracking = raw.get("tracking")
    if not isinstance(tracking, dict):
        raise ConfigError("tracking must be an object")
    tracker = tracking.get("tracker", "circle")
    if tracker not in ("circle", "template"):
        raise ConfigError("tracking.tracker must be circle or template")
    tracking_norm: dict[str, Any] = {
        "tracker": tracker,
        "search": _integer(tracking.get("search", 30), "tracking.search", 1),
    }
    if tracker == "circle":
        center = _points(tracking.get("targetCenter"), "tracking.targetCenter", 2)
        radius = _number(tracking.get("targetRadius"), "tracking.targetRadius")
        if radius <= 0:
            raise ConfigError("tracking.targetRadius must be positive")
        tracking_norm["targetCenter"] = center
        tracking_norm["targetRadius"] = radius
    else:
        template = _points(tracking.get("template"), "tracking.template", 4)
        if template[2] <= 0 or template[3] <= 0:
            raise ConfigError("tracking.template width and height must be positive")
        tracking_norm["template"] = template
        tracking_norm["templateFrame"] = _integer(
            tracking.get("templateFrame", 0), "tracking.templateFrame", 0
        )
    if tracking.get("crop") is not None:
        crop = _points(tracking.get("crop"), "tracking.crop", 4)
        if crop[2] <= 0 or crop[3] <= 0:
            raise ConfigError("tracking.crop width and height must be positive")
        tracking_norm["crop"] = crop

    scale = raw.get("scale")
    if not isinstance(scale, dict):
        raise ConfigError("scale must be an object")
    scale_points = _points(scale.get("points"), "scale.points", 4)
    span_mm = _number(scale.get("spanMm"), "scale.spanMm")
    if span_mm <= 0:
        raise ConfigError("scale.spanMm must be positive")
    edge_px = _number(scale.get("edgePx", 0.25), "scale.edgePx")
    if edge_px <= 0:
        raise ConfigError("scale.edgePx must be positive")
    depth_delta_mm = _number(scale.get("depthDeltaMm", 0.0), "scale.depthDeltaMm")
    camera_distance_mm = _number(
        scale.get("cameraDistanceMm", 0.0), "scale.cameraDistanceMm"
    )
    if camera_distance_mm < 0:
        raise ConfigError("scale.cameraDistanceMm must be >= 0")
    uniformity = None
    if scale.get("uniformity") is not None:
        uniformity = _points(scale.get("uniformity"), "scale.uniformity", 3)
        if any(value <= 0 for value in uniformity):
            raise ConfigError("scale.uniformity values must be positive")
    scale_norm: dict[str, Any] = {
        "points": scale_points,
        "spanMm": span_mm,
        "edgePx": edge_px,
        "depthDeltaMm": depth_delta_mm,
        "cameraDistanceMm": camera_distance_mm,
        "uniformity": uniformity,
    }

    timing = raw.get("timing", {}) or {}
    if not isinstance(timing, dict):
        raise ConfigError("timing must be an object")
    sg_window = _integer(timing.get("sgWindow", 13), "timing.sgWindow", 5)
    if sg_window % 2 == 0:
        raise ConfigError("timing.sgWindow must be odd")
    sg_order = _integer(timing.get("sgOrder", 2), "timing.sgOrder", 2)
    endpoint = timing.get("endpoint", "extremum")
    if endpoint not in ("extremum", "platform"):
        raise ConfigError("timing.endpoint must be extremum or platform")
    timing_norm = {
        "offset": _number(timing.get("offset", 0.0), "timing.offset"),
        "sgWindow": sg_window,
        "sgOrder": sg_order,
        "endpoint": endpoint,
    }

    extraction = raw.get("extraction", {}) or {}
    if not isinstance(extraction, dict):
        raise ConfigError("extraction must be an object")
    extraction_norm = {
        "minRest": _number(extraction.get("minRest", 0.6), "extraction.minRest"),
        "vRest": _number(extraction.get("vRest", 0.06), "extraction.vRest"),
        "aRest": _number(extraction.get("aRest", 0.6), "extraction.aRest"),
        "minDistance": _number(extraction.get("minDistance", 0.10), "extraction.minDistance"),
        "minPeak": _number(extraction.get("minPeak", 0.12), "extraction.minPeak"),
    }
    for key in ("minRest",):
        if extraction_norm[key] <= 0:
            raise ConfigError(f"extraction.{key} must be positive")
    for key in ("vRest", "aRest", "minDistance", "minPeak"):
        if extraction_norm[key] < 0:
            raise ConfigError(f"extraction.{key} must be >= 0")

    session = raw.get("session")
    if session is not None:
        if not isinstance(session, str) or not session.strip() or _is_placeholder(session):
            raise ConfigError("session must be null or a filled-in path")
    expect_reps = _integer(raw.get("expectReps", 0), "expectReps", 0)
    if session is not None and expect_reps <= 0:
        raise ConfigError("expectReps must be > 0 when an App session is supplied")

    require_protocol_scale = bool(raw.get("requireProtocolScale", True))
    min_scale_span_mm = _number(raw.get("minScaleSpanMm", 900.0), "minScaleSpanMm")
    if min_scale_span_mm <= 0:
        raise ConfigError("minScaleSpanMm must be positive")
    timeout = _number(raw.get("timeoutSeconds", 1800.0), "timeoutSeconds")
    if timeout <= 0:
        raise ConfigError("timeoutSeconds must be positive")

    return {
        "schema": 1,
        "name": name,
        "notes": raw.get("notes", ""),
        "video": video,
        "sourceFps": source_fps,
        "minSourceFps": min_source_fps,
        "requireProtocolScale": require_protocol_scale,
        "minScaleSpanMm": min_scale_span_mm,
        "requireValidation": bool(raw.get("requireValidation", False)),
        "expectReps": expect_reps,
        "session": session,
        "tracking": tracking_norm,
        "scale": scale_norm,
        "timing": timing_norm,
        "extraction": extraction_norm,
        "timeoutSeconds": timeout,
    }


def build_extract_command(cfg: dict[str, Any], video: Path, out_dir: Path) -> list[str]:
    tracking = cfg["tracking"]
    scale = cfg["scale"]
    timing = cfg["timing"]
    extraction = cfg["extraction"]
    command: list[str] = [
        sys.executable,
        str(TOOLS / "truth_extract.py"),
        "--video",
        str(video),
        "--source-fps",
        f"{cfg['sourceFps']:g}",
        "--tracker",
        tracking["tracker"],
        "--search",
        str(tracking["search"]),
    ]
    if tracking["tracker"] == "circle":
        x, y = tracking["targetCenter"]
        command += ["--target-center", f"{x:g},{y:g}", "--target-radius", f"{tracking['targetRadius']:g}"]
    else:
        x, y, width, height = tracking["template"]
        command += [
            "--template",
            f"{x:g},{y:g},{width:g},{height:g}",
            "--template-frame",
            str(tracking["templateFrame"]),
        ]
    if "crop" in tracking:
        x, y, width, height = tracking["crop"]
        command += ["--crop", f"{x:g},{y:g},{width:g},{height:g}"]

    x1, y1, x2, y2 = scale["points"]
    command += [
        "--scale-points",
        f"{x1:g},{y1:g},{x2:g},{y2:g}",
        "--scale-mm",
        f"{scale['spanMm']:g}",
        "--scale-edge-px",
        f"{scale['edgePx']:g}",
        "--depth-delta-mm",
        f"{scale['depthDeltaMm']:g}",
        "--camera-distance-mm",
        f"{scale['cameraDistanceMm']:g}",
    ]
    if scale["uniformity"] is not None:
        command += ["--uniformity", ":".join(f"{value:g}" for value in scale["uniformity"])]

    command += [
        "--offset",
        f"{timing['offset']:g}",
        "--sg-window",
        str(timing["sgWindow"]),
        "--sg-order",
        str(timing["sgOrder"]),
        "--endpoint",
        timing["endpoint"],
        "--min-rest",
        f"{extraction['minRest']:g}",
        "--v-rest",
        f"{extraction['vRest']:g}",
        "--a-rest",
        f"{extraction['aRest']:g}",
        "--min-distance",
        f"{extraction['minDistance']:g}",
        "--min-peak",
        f"{extraction['minPeak']:g}",
        "--out",
        str(out_dir / "video_truth.csv"),
        "--qa-json",
        str(out_dir / "truth_qa.json"),
        "--track-csv",
        str(out_dir / "track.csv"),
    ]
    return command


def _load_truth_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8-sig", newline="") as handle:
        return list(csv.DictReader(handle))


def evaluate_reference(
    rows: list[dict[str, str]], qa: dict[str, Any], cfg: dict[str, Any]
) -> dict[str, Any]:
    """Evaluate extracted truth against the L0 reference contract."""
    checks: list[dict[str, Any]] = []

    def add(name: str, status: str, detail: str, category: str = "structure") -> None:
        checks.append({"name": name, "status": status, "detail": detail, "category": category})

    if not rows:
        add("truth rows", "FAIL", "truth CSV has no rows")
        return {
            "verdict": "fail",
            "checks": checks,
            "worst": {},
            "warnings": list(qa.get("warnings") or []),
        }

    time_base = qa.get("timeBase")
    if time_base == "pts+cfr":
        add("time base", "PASS", "pts+cfr: frame timestamps are used and resampled onto the source grid")
    else:
        add("time base", "FAIL", f"timeBase={time_base!r}; L0 requires the pts timeline (pts+cfr)")

    source_fps = qa.get("sourceFps")
    if isinstance(source_fps, (int, float)) and source_fps >= cfg["minSourceFps"]:
        add("source fps", "PASS", f"sourceFps={source_fps:g} (min {cfg['minSourceFps']:g})")
    else:
        add(
            "source fps",
            "FAIL",
            f"sourceFps={source_fps!r} is below the required {cfg['minSourceFps']:g} fps",
        )

    tracking = qa.get("tracking") or {}
    static_sigma = tracking.get("staticSigmaPx")
    if isinstance(static_sigma, (int, float)) and static_sigma <= MAX_STATIC_SIGMA_PX:
        add("static tracking noise", "PASS", f"staticSigmaPx={static_sigma:.3f} <= {MAX_STATIC_SIGMA_PX}")
    else:
        add(
            "static tracking noise",
            "FAIL",
            f"staticSigmaPx={static_sigma!r} exceeds {MAX_STATIC_SIGMA_PX} px or is missing",
        )

    quality_p05 = tracking.get("qualityP05")
    if isinstance(quality_p05, (int, float)) and quality_p05 < 0.5:
        add("tracking quality", "WARN", f"qualityP05={quality_p05:.3f} < 0.5: inspect for occlusion / weak target")
    elif isinstance(quality_p05, (int, float)):
        add("tracking quality", "PASS", f"qualityP05={quality_p05:.3f}")

    dropped = qa.get("droppedFrames")
    if isinstance(dropped, (int, float)) and dropped > 0:
        add("frame completeness", "WARN", f"{dropped:g} frame(s) missing vs duration x sourceFps; pts timeline used")
    elif isinstance(dropped, (int, float)):
        add("frame completeness", "PASS", "no missing frames detected")

    if qa.get("tracker") != "circle":
        add("tracker", "WARN", f"tracker={qa.get('tracker')!r}; the L1 protocol expects the circle target")

    span = cfg["scale"]["spanMm"]
    if cfg["requireProtocolScale"] and span < cfg["minScaleSpanMm"]:
        add(
            "protocol scale span",
            "FAIL",
            f"scale.spanMm={span:g} < {cfg['minScaleSpanMm']:g} mm; L0 requires a 1 m / >=900 mm rigid scale",
        )
    elif cfg["requireProtocolScale"]:
        add("protocol scale span", "PASS", f"scale.spanMm={span:g} >= {cfg['minScaleSpanMm']:g} mm")
    else:
        add("protocol scale span", "WARN", f"protocol scale check disabled; span={span:g} mm")

    worst: dict[str, float] = {}
    budget_failed = False
    for family, unit, column, limit in REFERENCE_LIMITS:
        values: list[float] = []
        missing = False
        for row in rows:
            value_text = row.get(column)
            try:
                value = float(value_text) if value_text not in (None, "") else None
            except (TypeError, ValueError):
                value = None
            if value is None or not math.isfinite(value):
                missing = True
                break
            values.append(value)
        if missing or not values:
            add(f"reference {family}", "FAIL", f"truth CSV has no usable {column}", "budget")
            budget_failed = True
            continue
        worst[family] = max(values)
        if worst[family] <= limit:
            add(
                f"reference {family}",
                "PASS",
                f"u_max={worst[family]:.6g} {unit} (limit {limit:g} {unit})",
                "budget",
            )
        else:
            add(
                f"reference {family}",
                "FAIL",
                f"u_max={worst[family]:.6g} {unit} exceeds {limit:g} {unit}; this truth cannot certify the metric",
                "budget",
            )
            budget_failed = True

    structural_failed = any(
        check["status"] == "FAIL" and check["category"] != "budget" for check in checks
    )
    if structural_failed:
        verdict = "fail"
    elif budget_failed:
        verdict = "not_evaluable"
    else:
        verdict = "pass"

    warnings = list(qa.get("warnings") or [])
    warnings += [check["detail"] for check in checks if check["status"] == "WARN"]
    return {
        "verdict": verdict,
        "checks": checks,
        "worst": worst,
        "warnings": warnings,
        "repCount": len(rows),
    }


def _run_command(command: list[str], timeout: float) -> dict[str, Any]:
    started = time.monotonic()
    try:
        proc = subprocess.run(
            command,
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as error:
        return {
            "command": command,
            "returncode": 124,
            "durationSeconds": round(time.monotonic() - started, 3),
            "stdout": (error.stdout or "") if isinstance(error.stdout, str) else "",
            "stderr": f"timed out after {timeout:g} s",
        }
    except OSError as error:
        return {
            "command": command,
            "returncode": 127,
            "durationSeconds": round(time.monotonic() - started, 3),
            "stdout": "",
            "stderr": str(error),
        }
    return {
        "command": command,
        "returncode": proc.returncode,
        "durationSeconds": round(time.monotonic() - started, 3),
        "stdout": proc.stdout,
        "stderr": proc.stderr,
    }


def _git_commit() -> Optional[str]:
    try:
        proc = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return None
    return proc.stdout.strip() or None


def _render_rows_table(rows: list[dict[str, str]]) -> str:
    lines = [
        "| rep | ROM (m) | MCV (m/s) | peak (m/s) | u_amp (mm) | u_mcv (m/s) | u_peak (m/s) |",
        "|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for row in rows:
        lines.append(
            "| {rep} | {rom} | {mcv} | {peak} | {ua} | {um} | {up} |".format(
                rep=row.get("rep", ""),
                rom=row.get("video_distance_m", ""),
                mcv=row.get("video_mean_mps", ""),
                peak=row.get("video_peak_mps", ""),
                ua=row.get("video_u_amp_mm", ""),
                um=row.get("video_u_mean_mps", ""),
                up=row.get("video_u_peak_mps", ""),
            )
        )
    return "\n".join(lines)


def _render_report(report: dict[str, Any]) -> str:
    reference = report["reference"]
    overall = report["overall"]
    lines = [
        f"# L0 truth qualification — {report['name']}",
        "",
        f"- **Overall**: `{overall}`",
        f"- **Reference verdict**: `{reference.get('verdict', 'fail')}`",
        f"- **Generated**: {report['generatedAt']}",
        f"- **Video SHA256**: `{report.get('videoSha256') or 'n/a'}`",
        f"- **Tool commit**: `{report.get('commit') or 'n/a'}`",
        "",
        "## Reference checks",
        "",
        "| status | check | detail |",
        "|---|---|---|",
    ]
    for check in reference.get("checks", []):
        lines.append(f"| {check['status']} | {check['name']} | {check['detail']} |")
    lines += [
        "",
        "## Worst-case reference uncertainty",
        "",
        "| family | worst u | limit |",
        "|---|---:|---:|",
        "| amplitude | {} mm | 1.667 mm |".format(
            f"{reference.get('worst', {}).get('amplitude', float('nan')):.6g}"
            if "amplitude" in reference.get("worst", {}) else "n/a"
        ),
        "| mean velocity | {} m/s | 0.0067 m/s |".format(
            f"{reference.get('worst', {}).get('mean velocity', float('nan')):.6g}"
            if "mean velocity" in reference.get("worst", {}) else "n/a"
        ),
        "| peak velocity | {} m/s | 0.0167 m/s |".format(
            f"{reference.get('worst', {}).get('peak velocity', float('nan')):.6g}"
            if "peak velocity" in reference.get("worst", {}) else "n/a"
        ),
        "",
        "## Per-rep truth",
        "",
    ]
    rows = report.get("rows") or []
    if rows:
        lines.append(_render_rows_table(rows))
    else:
        lines.append("_No truth rows were produced._")

    session = report.get("sessionCheck")
    if session is not None:
        lines += [
            "",
            "## App capture check",
            "",
            f"- `capture_check.py` exit code: {session.get('returncode')}",
        ]
        for check in session.get("checks", []):
            lines.append(f"- **{check['status']}** {check['name']}: {check['detail']}")

    warnings = reference.get("warnings") or []
    if warnings:
        lines += ["", "## Warnings", ""]
        lines += [f"- {warning}" for warning in warnings]

    lines += [
        "",
        "## Next step",
        "",
        {
            "pass": "Reference is adequate for the declared capture. Freeze this config + tool commit, then proceed to tune/validation capture.",
            "not_evaluable": "Reference budget is over limit. Fix scale/depth/tracking/exposure and re-shoot; do not judge App accuracy with this truth and do not relax the limits.",
            "fail": "The clip/config is not usable as L0 truth (time base, source fps, tracking noise, scale span, or extraction failed). Re-shoot/fix the config.",
        }.get(overall, "Inspect the checks above."),
    ]
    return "\n".join(lines) + "\n"


def run_pipeline(cfg: dict[str, Any], config_path: Path, out_dir: Path) -> tuple[dict[str, Any], int]:
    out_dir.mkdir(parents=True, exist_ok=True)
    timeout = float(cfg["timeoutSeconds"])
    logs: dict[str, Any] = {}
    report: dict[str, Any] = {
        "schema": 1,
        "name": cfg["name"],
        "generatedAt": datetime.now(timezone.utc).isoformat(),
        "config": str(config_path.resolve()),
        "configContent": cfg,
        "commit": _git_commit(),
        "tool": "Tools/l0_truth_pipeline.py",
        "video": str(_resolve(cfg["video"]).resolve()),
        "videoSha256": None,
        "clipAudit": None,
        "truthExtract": None,
        "sessionCheck": None,
        "reference": {"verdict": "fail", "checks": [], "worst": {}, "warnings": []},
        "rows": [],
        "overall": "fail",
        "logs": logs,
    }

    video = _resolve(cfg["video"])
    if not video.is_file():
        report["error"] = f"video not found: {video}"
        report["logs"] = logs
        _write_report(report, out_dir)
        return report, 2
    report["videoSha256"] = sha256_file(video)

    audit_args = [
        sys.executable,
        str(TOOLS / "clip_audit.py"),
        "--video",
        str(video),
        "--expect-fps",
        f"{cfg['sourceFps']:g}",
        "--json-out",
        str(out_dir / "clip_audit.json"),
    ]
    audit_run = _run_command(audit_args, timeout)
    logs["clipAudit"] = {key: audit_run[key] for key in ("returncode", "durationSeconds", "stderr")}
    (out_dir / "clip_audit.log").write_text(
        audit_run["stdout"] + "\n" + audit_run["stderr"], encoding="utf-8"
    )
    if (out_dir / "clip_audit.json").is_file():
        try:
            report["clipAudit"] = json.loads((out_dir / "clip_audit.json").read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            report["clipAudit"] = None
    if audit_run["returncode"] == 2 and report["clipAudit"] is None:
        report["error"] = "clip_audit could not read the video"
        _write_report(report, out_dir)
        return report, 2

    extract_args = build_extract_command(cfg, video, out_dir)
    extract_run = _run_command(extract_args, timeout)
    logs["truthExtract"] = {key: extract_run[key] for key in ("returncode", "durationSeconds", "stderr")}
    (out_dir / "truth_extract.log").write_text(
        extract_run["stdout"] + "\n" + extract_run["stderr"], encoding="utf-8"
    )
    if extract_run["returncode"] != 0:
        report["truthExtract"] = {"returncode": extract_run["returncode"]}
        report["error"] = "truth_extract failed; see truth_extract.log"
        report["reference"] = {
            "verdict": "fail",
            "checks": [
                {
                    "name": "truth extraction",
                    "status": "FAIL",
                    "detail": f"truth_extract exited {extract_run['returncode']}",
                    "category": "structure",
                }
            ],
            "worst": {},
            "warnings": [extract_run["stderr"][-500:]],
        }
        _write_report(report, out_dir)
        return report, 1

    try:
        rows = _load_truth_rows(out_dir / "video_truth.csv")
        qa = json.loads((out_dir / "truth_qa.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        report["error"] = f"cannot read truth outputs: {error}"
        _write_report(report, out_dir)
        return report, 2

    report["truthExtract"] = {
        "returncode": extract_run["returncode"],
        "rows": len(rows),
    }
    if report["clipAudit"] and report["clipAudit"].get("verdict") == "FAIL":
        qa.setdefault("warnings", []).append(
            "clip_audit frame-rate check did NOT pass; pts timeline was used and the measured budget decides"
        )
    report["rows"] = rows
    report["truthQa"] = qa
    report["reference"] = evaluate_reference(rows, qa, cfg)

    overall = report["reference"]["verdict"]
    if cfg.get("session"):
        session_path = _resolve(cfg["session"])
        if not session_path.is_file():
            report["error"] = f"session not found: {session_path}"
            report["sessionCheck"] = {"returncode": 2, "checks": []}
            overall = "fail"
        else:
            cc_args = [
                sys.executable,
                str(TOOLS / "capture_check.py"),
                "--session",
                str(session_path),
                "--truth",
                str(out_dir / "video_truth.csv"),
                "--truth-qa",
                str(out_dir / "truth_qa.json"),
                "--expect-reps",
                str(cfg["expectReps"]),
                "--json-out",
                str(out_dir / "capture_check.json"),
            ]
            if cfg.get("requireValidation"):
                cc_args.append("--require-validation")
            cc_run = _run_command(cc_args, timeout)
            logs["captureCheck"] = {
                key: cc_run[key] for key in ("returncode", "durationSeconds", "stderr")
            }
            (out_dir / "capture_check.log").write_text(
                cc_run["stdout"] + "\n" + cc_run["stderr"], encoding="utf-8"
            )
            checks = []
            try:
                checks = json.loads((out_dir / "capture_check.json").read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                pass
            report["sessionCheck"] = {"returncode": cc_run["returncode"], "checks": checks}
            if cc_run["returncode"] != 0 and overall == "pass":
                overall = "fail"
            elif cc_run["returncode"] == 2 and overall == "pass":
                overall = "fail"
    report["overall"] = overall
    _write_report(report, out_dir)
    return report, 0 if overall == "pass" else 1


def _write_report(report: dict[str, Any], out_dir: Path) -> None:
    (out_dir / "l0_report.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    (out_dir / "l0_report.md").write_text(_render_report(report), encoding="utf-8")


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--config", required=True, help="capture config JSON (see bench/l0 template)")
    parser.add_argument("--out-dir", default=None, help="output directory (default analysis/l0/<name>)")
    args = parser.parse_args(argv)

    config_path = Path(args.config).resolve()
    try:
        cfg = load_config(config_path)
    except ConfigError as error:
        print(f"config error: {error}", file=sys.stderr)
        return 2

    out_dir = Path(args.out_dir) if args.out_dir else ROOT / "analysis" / "l0" / cfg["name"]
    if not out_dir.is_absolute():
        out_dir = ROOT / out_dir
    out_dir = out_dir.resolve()

    try:
        report, code = run_pipeline(cfg, config_path, out_dir)
    except OSError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2

    print(f"L0 truth qualification — {cfg['name']}")
    print(f"  overall: {report['overall']}  (reference: {report['reference']['verdict']})")
    for check in report["reference"]["checks"]:
        print(f"  [{check['status']:4}] {check['name']}: {check['detail']}")
    if report.get("error"):
        print(f"  error: {report['error']}")
    print(f"  report: {out_dir / 'l0_report.md'}")
    return code


if __name__ == "__main__":
    sys.exit(main())
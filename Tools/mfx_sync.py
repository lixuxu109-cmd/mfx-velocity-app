#!/usr/bin/env python3
"""MFX lake sync — pull MFX sessions from a connected iPhone into a local data lake.

Final goal this serves: "phone connected to computer -> sessions auto-upload ->
AI can analyse them."

Layout (default ``~/Documents/mfx-lake``)::

    raw/<sha256[:16]>__<original name>.json     immutable original files, content addressed
    raw/<sha256[:16]>__<original name>.csv      same for the summary CSV (if pulled)
    index/sessions.json                          one record per session (latest version wins)
    index/reps.csv                               flat one-row-per-rep table for AI / spreadsheets
    index/captures.json                          capture-only sessions (no reps detected)
    index/sync.log                               append-only sync log

Usage::

    python3 Tools/mfx_sync.py --once          # pull now, then exit
    python3 Tools/mfx_sync.py --watch         # poll every 15 s until killed
    python3 Tools/mfx_sync.py --once --lake ~/Documents/mfx-lake

`Tools/install_sync_agent.sh` installs a launchd agent that calls ``--once`` every
20 s, so a phone that comes online is picked up without any manual step.

Design rules:
  * never modify or delete what is already in ``raw/`` (append-only, content-addressed);
  * a session may be re-written by the app while it is still recording: each pull
    adds a new raw version, but the index keeps only the newest version per
    (startedAt, device) and reports ``versions``;
  * the index is derived data: safe to delete and rebuild (``--reindex``);
  * only standard library. `devicectl` is optional (only needed for the pull step).
"""
from __future__ import annotations

import argparse
import csv
import datetime as _dt
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

BUNDLE_ID = "com.mfx.velocityapp"
DEFAULT_LAKE = Path.home() / "Library" / "Application Support" / "mfx-lake"

_UDID_RE = re.compile(r"\b[0-9A-F]{8}-[0-9A-F]{16}\b")

REP_COLUMNS = [
    "session_id", "device", "started_at", "saved_at", "exercise", "load_kg",
    "athlete", "set_index", "motion_mode", "rep", "start", "end",
    "mean_velocity_mps", "peak_velocity_mps", "distance_m", "duration_s",
    "mpv_mps", "propulsive_time_s", "concentric_first",
    "measurement_profile_id", "measurement_config_id",
]


# ---------------------------------------------------------------------------
# Session helpers (pure functions, unit-tested)
# ---------------------------------------------------------------------------

def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def session_key(record: dict) -> str:
    """Identity of one training session across its successive rewrites.

    The app rewrites the same JSON after every rep; ``startedAt`` + ``device``
    stay fixed while ``savedAt`` moves. A capture-only file that later gets
    promoted to a rep file has the same startedAt/device -> one key.
    """
    started = record.get("startedAt") or "unknown-start"
    device = record.get("device") or "unknown-device"
    return f"{started}|{device}"


def _as_float(value, default=None):
    try:
        if value is None or value == "":
            return default
        return float(value)
    except (TypeError, ValueError):
        return default


def summarize_session(record: dict, sha: str, source_name: str, size: int) -> dict:
    """Compact, analysis-ready summary of a session/capture JSON."""
    is_capture = record.get("kind") == "capture" or "reps" not in record
    reps = record.get("reps") or []
    raw = record.get("raw") or []
    meta = record.get("metadata") or {}
    prov = record.get("provenance") or {}
    measurement = prov.get("measurementConfig") if isinstance(prov, dict) else None
    if not isinstance(measurement, dict):
        measurement = {}
    kinds = {}
    for packet in raw:
        if isinstance(packet, dict):
            kinds[packet.get("kind", "?")] = kinds.get(packet.get("kind", "?"), 0) + 1
    summary = {
        "session_id": sha[:16],
        "session_key": session_key(record),
        "kind": "capture" if is_capture else "session",
        "schema": record.get("schema"),
        "device": record.get("device"),
        "started_at": record.get("startedAt"),
        "saved_at": record.get("savedAt"),
        "motion_mode": record.get("motionMode") or "vertical",
        "rep_count": len(reps),
        "metadata": meta,
        "provenance": prov,
        # 1B: the explicit workout → set → rep tree (per-rep VL, gate result
        # and reasons). Absent on old archives; never synthesize it.
        "training": record.get("training"),
        # Flat, queryable aliases for the nested provenance snapshot. Missing
        # means the archive predates measurementConfig (config unknown) — never
        # backfill these from appVersion/build or the legacy flat fields.
        "measurement_profile_id": measurement.get("measurementProfileID"),
        "measurement_config_id": measurement.get("configID"),
        "raw_packets": len(raw),
        "raw_by_kind": kinds,
        "source_file": source_name,
        "sha256": sha,
        "bytes": size,
        "versions": 1,
    }
    if is_capture:
        summary["packet_count"] = record.get("packetCount", len(raw))
    return summary


def rep_rows(summary: dict, record: dict) -> list[dict]:
    """Flatten one session's reps into rows for index/reps.csv."""
    rows = []
    meta = summary.get("metadata") or {}
    for rep in record.get("reps") or []:
        rows.append({
            "session_id": summary["session_id"],
            "device": summary.get("device") or "",
            "started_at": summary.get("started_at") or "",
            "saved_at": summary.get("saved_at") or "",
            "exercise": meta.get("exercise") or "",
            "load_kg": "" if meta.get("loadKg") is None else meta.get("loadKg"),
            "athlete": meta.get("athlete") or "",
            "set_index": "" if meta.get("setIndex") is None else meta.get("setIndex"),
            "motion_mode": summary.get("motion_mode") or "vertical",
            "rep": rep.get("index"),
            "start": rep.get("start") or "",
            "end": rep.get("end") or "",
            "mean_velocity_mps": rep.get("meanVelocity"),
            "peak_velocity_mps": rep.get("peakVelocity"),
            "distance_m": rep.get("distance"),
            "duration_s": rep.get("duration"),
            "mpv_mps": rep.get("meanPropulsiveVelocity", ""),
            "propulsive_time_s": rep.get("propulsiveTime", ""),
            "concentric_first": rep.get("concentricFirst", False),
            "measurement_profile_id": summary.get("measurement_profile_id") or "",
            "measurement_config_id": summary.get("measurement_config_id") or "",
        })
    return rows


# ---------------------------------------------------------------------------
# Raw store + index
# ---------------------------------------------------------------------------

def _stored_name(sha: str, original: str) -> str:
    return f"{sha[:16]}__{original}"


def import_directory(source_dir: Path, lake: Path, source_label: str = "") -> dict:
    """Copy new files from ``source_dir`` into ``lake/raw`` (content addressed).

    Returns counters: added / skipped. Never overwrites an existing raw file.
    """
    raw_dir = lake / "raw"
    raw_dir.mkdir(parents=True, exist_ok=True)
    added = skipped = 0
    for src in sorted(Path(source_dir).iterdir()):
        if not src.is_file():
            continue
        if src.name.startswith(".") or src.name == ".DS_Store":
            continue
        data = src.read_bytes()
        sha = sha256_bytes(data)
        dest = raw_dir / _stored_name(sha, src.name)
        if dest.exists():
            skipped += 1
            continue
        tmp = dest.with_suffix(dest.suffix + ".tmp")
        tmp.write_bytes(data)
        tmp.replace(dest)
        added += 1
    return {"added": added, "skipped": skipped, "source": source_label}


def _iter_raw(lake: Path):
    raw_dir = lake / "raw"
    if not raw_dir.exists():
        return
    for path in sorted(raw_dir.glob("*.json")):
        # Only session JSONs; skip anything else (e.g. capture files are also .json).
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError, UnicodeDecodeError):
            continue
        if not isinstance(data, dict) or "startedAt" not in data:
            continue
        yield path, data


def build_index(lake: Path) -> dict:
    """Rebuild ``lake/index/*`` from ``lake/raw/*``. Purely derived data."""
    index_dir = lake / "index"
    index_dir.mkdir(parents=True, exist_ok=True)

    by_key: dict[str, dict] = {}
    seen_shas: dict[str, set[str]] = {}
    unreadable = 0
    session_files = 0
    for path, data in _iter_raw(lake):
        session_files += 1
        try:
            sha = sha256_bytes(path.read_bytes())
            source_name = path.name.split("__", 1)[-1]
            summary = summarize_session(data, sha, source_name, path.stat().st_size)
        except Exception:
            unreadable += 1
            continue
        key = summary["session_key"]
        seen_shas.setdefault(key, set()).add(sha)
        current = by_key.get(key)
        # Prefer the most recently saved version; ties go to larger raw coverage.
        rank = (summary.get("saved_at") or "", summary.get("raw_packets") or 0, summary["sha256"])
        if current is None or rank > (current.get("saved_at") or "", current.get("raw_packets") or 0, current["sha256"]):
            by_key[key] = summary

    for key, summary in by_key.items():
        summary["versions"] = len(seen_shas.get(key, {summary["sha256"]}))

    sessions = sorted(by_key.values(), key=lambda s: (s.get("started_at") or "", s.get("device") or ""))
    sessions_index = [s for s in sessions if s["kind"] == "session"]
    captures_index = [s for s in sessions if s["kind"] == "capture"]

    # Flatten only the latest version's reps into the one-row-per-rep table.
    winning_sha = {s["sha256"] for s in sessions}
    latest_reps: list[dict] = []
    for path, data in _iter_raw(lake):
        sha = sha256_bytes(path.read_bytes())
        if sha not in winning_sha:
            continue
        source_name = path.name.split("__", 1)[-1]
        summary = summarize_session(data, sha, source_name, path.stat().st_size)
        latest_reps.extend(rep_rows(summary, data))
    latest_reps.sort(key=lambda r: (r["started_at"], r["device"], _as_float(r["rep"], 0) or 0))

    (index_dir / "sessions.json").write_text(json.dumps(sessions_index, ensure_ascii=False, indent=1), encoding="utf-8")
    (index_dir / "captures.json").write_text(json.dumps(captures_index, ensure_ascii=False, indent=1), encoding="utf-8")
    with (index_dir / "reps.csv").open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=REP_COLUMNS)
        writer.writeheader()
        for row in latest_reps:
            writer.writerow({k: row.get(k, "") for k in REP_COLUMNS})

    summary = {
        "indexed_at": _now(),
        "raw_json_files": session_files,
        "unreadable_json": unreadable,
        "sessions": len(sessions_index),
        "captures": len(captures_index),
        "reps": len(latest_reps),
        "exercises": sorted({(s.get("metadata") or {}).get("exercise") for s in sessions if (s.get("metadata") or {}).get("exercise")}),
        "schema_counts": _count([s.get("schema") for s in sessions]),
    }
    (index_dir / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=1), encoding="utf-8")
    return summary


def _count(values) -> dict:
    out: dict = {}
    for v in values:
        key = str(v)
        out[key] = out.get(key, 0) + 1
    return out


def _now() -> str:
    return _dt.datetime.now().astimezone().isoformat(timespec="seconds")


# ---------------------------------------------------------------------------
# Device discovery + pull (subprocess calls to xcrun devicectl)
# ---------------------------------------------------------------------------

def parse_physical_devices(text: str) -> list[tuple[str, str]]:
    """(UDID, state) for physical-device rows of the ``devicectl list`` table.

    The table's State column is stale in practice: after an install it can say
    ``available (paired)`` while the device is reachable (devicectl device info
    details says connected). So discovery treats both ``connected`` and
    ``available`` as candidates and verifies via the details call.
    """
    out: list[tuple[str, str]] = []
    for line in text.splitlines():
        if "simulated" in line or "physical" not in line:
            continue
        if "iPhone" not in line:   # the app is iPhone-only; skip paired watches etc.
            continue
        match = _UDID_RE.search(line)
        if not match:
            continue
        state = ""
        if "connected" in line:
            state = "connected"
        elif "available" in line:
            state = "available"
        elif "unavailable" in line:
            state = "unavailable"
        out.append((match.group(0), state))
    return out


def parse_connected_devices(text: str) -> list[str]:
    """UDIDs of physical devices that are ``connected`` (from devicectl table)."""
    return [udid for udid, state in parse_physical_devices(text) if state == "connected"]


def device_is_connected(udid: str, xcrun: str = "xcrun") -> bool:
    try:
        proc = subprocess.run(
            [xcrun, "devicectl", "device", "info", "details", "--device", udid],
            capture_output=True, text=True, timeout=60,
        )
    except Exception:
        return False
    return proc.returncode == 0 and "Device State: connected" in proc.stdout


def discover_device(xcrun: str = "xcrun") -> str | None:
    try:
        proc = subprocess.run([xcrun, "devicectl", "list", "devices"],
                              capture_output=True, text=True, timeout=60)
    except Exception:
        return None
    if proc.returncode != 0:
        return None
    candidates = parse_physical_devices(proc.stdout)
    for udid, state in candidates:
        if state == "connected":
            return udid
    for udid, state in candidates:
        if state == "available" and device_is_connected(udid, xcrun):
            return udid
    return None


def pull_sessions(udid: str, destination: Path, xcrun: str = "xcrun") -> bool:
    """Copy Documents/sessions off the phone into ``destination``."""
    destination.mkdir(parents=True, exist_ok=True)
    proc = subprocess.run([
        xcrun, "devicectl", "device", "copy", "from",
        "--device", udid,
        "--domain-type", "appDataContainer",
        "--domain-identifier", BUNDLE_ID,
        "--source", "Documents/sessions",
        "--destination", str(destination),
    ], capture_output=True, text=True, timeout=600)
    return proc.returncode == 0


# ---------------------------------------------------------------------------
# Sync loop
# ---------------------------------------------------------------------------

def _log(lake: Path, message: str) -> None:
    if not lake.exists():
        lake.mkdir(parents=True, exist_ok=True)
    line = f"{_now()} {message}"
    with (lake / "index" if (lake / "index").exists() else lake).joinpath("sync.log").open("a", encoding="utf-8") as f:
        f.write(line + "\n")
    print(line, flush=True)


def sync_once(lake: Path, udid: str | None = None, xcrun: str = "xcrun", quiet: bool = False) -> dict:
    """One sync pass: discover -> pull -> import -> rebuild index."""
    lake = Path(lake).expanduser().resolve()
    lake.mkdir(parents=True, exist_ok=True)
    (lake / "raw").mkdir(exist_ok=True)
    (lake / "index").mkdir(exist_ok=True)
    lock_path = lake / "index" / ".sync.lock"
    with lock_path.open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        device = udid or discover_device(xcrun)
        result = {"at": _now(), "device": device or "", "pulled": False, "added": 0, "skipped": 0}
        if device:
            with tempfile.TemporaryDirectory(prefix="mfx-pull-") as tmp:
                ok = pull_sessions(device, Path(tmp), xcrun)
                result["pulled"] = ok
                if ok:
                    counters = import_directory(Path(tmp), lake, source_label=device)
                    result.update(counters)
        summary = build_index(lake)
        result["index"] = summary
        if not quiet:
            print(json.dumps(result, ensure_ascii=False, indent=1))
        _log(lake, f"device={device or '-'} pulled={result['pulled']} added={result['added']} "
                   f"skipped={result['skipped']} sessions={summary['sessions']} reps={summary['reps']}")
        return result


def watch(lake: Path, interval: float, udid: str | None, xcrun: str) -> None:
    while True:
        try:
            sync_once(lake, udid=udid, xcrun=xcrun, quiet=True)
        except Exception as exc:  # keep the watcher alive
            _log(Path(lake), f"error: {exc!r}")
        time.sleep(interval)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--lake", type=Path, default=DEFAULT_LAKE)
    parser.add_argument("--udid", default=None, help="device UDID (default: first connected physical iPhone)")
    parser.add_argument("--xcrun", default="xcrun")
    parser.add_argument("--once", action="store_true", help="pull once and exit (default)")
    parser.add_argument("--watch", action="store_true", help="keep polling")
    parser.add_argument("--interval", type=float, default=15.0)
    parser.add_argument("--reindex", action="store_true", help="rebuild index from raw/ only")
    parser.add_argument("--quiet", action="store_true")
    args = parser.parse_args(argv)

    if args.reindex:
        print(json.dumps(build_index(args.lake.expanduser()), ensure_ascii=False, indent=1))
        return 0
    if args.watch:
        watch(args.lake.expanduser(), args.interval, args.udid, args.xcrun)
        return 0
    result = sync_once(args.lake.expanduser(), udid=args.udid, xcrun=args.xcrun, quiet=args.quiet)
    return 0 if (result["pulled"] or not result["device"]) else 1


if __name__ == "__main__":
    sys.exit(main())

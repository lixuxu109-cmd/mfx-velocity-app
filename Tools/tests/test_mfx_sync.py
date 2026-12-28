#!/usr/bin/env python3
"""Tests for Tools/mfx_sync.py (phone -> local data lake, pure stdlib).

Run from the repository root:

    python3 -m unittest Tools.tests.test_mfx_sync -v
    python3 -m unittest discover -s Tools/tests -v
"""

from __future__ import annotations

import csv
import json
import sys
import tempfile
import unittest
from pathlib import Path


TOOLS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS_DIR))

import mfx_sync as sync  # noqa: E402


def _session(started="2026-12-24T10:00:00Z", saved="2026-12-24T10:05:00Z",
             reps=2, device="MFX-S-000001", metadata=None, schema=3):
    return {
        "schema": schema,
        "device": device,
        "startedAt": started,
        "savedAt": saved,
        "motionMode": "vertical",
        "metadata": metadata or {},
        "provenance": {"appVersion": "0.4.0", "appBuild": "3"},
        "reps": [
            {"index": i, "start": "a", "end": "b", "peakVelocity": 1.5 + i,
             "meanVelocity": 1.2 + i, "distance": 0.7 + i * 0.01, "duration": 1.0,
             "meanPropulsiveVelocity": 1.3 + i, "propulsiveTime": 0.4,
             "concentricFirst": i == 1, "samples": []}
            for i in range(1, reps + 1)
        ],
        "raw": [{"t": 0.0, "arrival": 0.0, "kind": "a", "counter": 1, "hex": "00"},
                {"t": 0.03, "arrival": 0.03, "kind": "a", "counter": 2, "hex": "01"},
                {"t": 0.0, "arrival": 0.0, "kind": "g", "counter": 1, "hex": "00"}],
    }


def _capture(started="2026-12-24T09:00:00Z", saved="2026-12-24T09:01:00Z"):
    return {
        "schema": 3, "kind": "capture", "device": "MFX-S-000001",
        "startedAt": started, "savedAt": saved, "motionMode": "vertical",
        "packetCount": 2,
        "raw": [{"t": 0.0, "arrival": 0.0, "kind": "a", "counter": 1, "hex": "00"},
                {"t": 0.03, "arrival": 0.03, "kind": "a", "counter": 2, "hex": "01"}],
    }


class SummarizeTests(unittest.TestCase):
    def test_summary_counts_and_metadata(self):
        record = _session(metadata={"exercise": "squat", "loadKg": 100.5,
                                    "athlete": "A", "setIndex": 2})
        summary = sync.summarize_session(record, "f" * 64, "mfx_x.json", 1234)
        self.assertEqual(summary["kind"], "session")
        self.assertEqual(summary["session_id"], "f" * 16)
        self.assertEqual(summary["session_key"], "2026-12-24T10:00:00Z|MFX-S-000001")
        self.assertEqual(summary["rep_count"], 2)
        self.assertEqual(summary["raw_packets"], 3)
        self.assertEqual(summary["raw_by_kind"], {"a": 2, "g": 1})
        self.assertEqual(summary["metadata"]["loadKg"], 100.5)

    def test_capture_detected_without_reps(self):
        summary = sync.summarize_session(_capture(), "a" * 64, "mfx_y.json", 10)
        self.assertEqual(summary["kind"], "capture")
        self.assertEqual(summary["rep_count"], 0)
        self.assertEqual(summary["packet_count"], 2)

    def test_rep_rows_flat_columns(self):
        record = _session(metadata={"exercise": "deadlift", "loadKg": 140, "setIndex": 1})
        summary = sync.summarize_session(record, "b" * 64, "mfx_z.json", 10)
        rows = sync.rep_rows(summary, record)
        self.assertEqual(len(rows), 2)
        first = rows[0]
        self.assertEqual(first["exercise"], "deadlift")
        self.assertEqual(first["load_kg"], 140)
        self.assertEqual(first["peak_velocity_mps"], 2.5)
        self.assertEqual(first["mpv_mps"], 2.3)
        self.assertEqual(first["concentric_first"], True)
        self.assertEqual(rows[1]["concentric_first"], False)

    def test_measurement_config_ids_are_flat_and_visible(self):
        record = _session(metadata={"exercise": "squat", "loadKg": 100})
        record["provenance"]["measurementConfig"] = {
            "schema": 1,
            "measurementProfileID": "mfx.motion-engine.v1.vertical",
            "configID": "c" * 64,
            "accelerometerAxisGains": [1.1143, 1.0, 1.0],
            "rolloverMinimumDistance": 0.30,
        }
        summary = sync.summarize_session(record, "c" * 64, "mfx_x.json", 100)
        self.assertEqual(
            summary["measurement_profile_id"], "mfx.motion-engine.v1.vertical"
        )
        self.assertEqual(summary["measurement_config_id"], "c" * 64)
        self.assertEqual(
            summary["provenance"]["measurementConfig"]["accelerometerAxisGains"],
            [1.1143, 1.0, 1.0],
        )
        rows = sync.rep_rows(summary, record)
        self.assertTrue(all(r["measurement_profile_id"] ==
                            "mfx.motion-engine.v1.vertical" for r in rows))
        self.assertTrue(all(r["measurement_config_id"] == "c" * 64 for r in rows))

    def test_legacy_session_does_not_invent_measurement_ids(self):
        record = _session()
        summary = sync.summarize_session(record, "d" * 64, "mfx_old.json", 10)
        self.assertIsNone(summary["measurement_profile_id"])
        self.assertIsNone(summary["measurement_config_id"])
        rows = sync.rep_rows(summary, record)
        self.assertTrue(all(r["measurement_profile_id"] == "" for r in rows))
        self.assertTrue(all(r["measurement_config_id"] == "" for r in rows))

    def test_summary_keeps_explicit_workout_set_rep_tree(self):
        record = _session(metadata={"exercise": "squat", "loadKg": 100})
        record["training"] = {
            "schema": 1,
            "id": "workout-1",
            "sets": [{
                "id": "set-1",
                "setIndex": 1,
                "gateReasons": [],
                "reps": [{
                    "repIndex": 1,
                    "voiceEligible": True,
                    "qualityReasons": [],
                }],
            }],
        }
        summary = sync.summarize_session(record, "f" * 64, "mfx_x.json", 10)
        self.assertEqual(summary["training"]["id"], "workout-1")
        self.assertEqual(
            summary["training"]["sets"][0]["reps"][0]["repIndex"], 1
        )
        self.assertIsNone(sync.summarize_session(
            _session(), "f" * 64, "mfx_old.json", 10
        )["training"])


class IndexTests(unittest.TestCase):
    def test_import_is_idempotent_and_content_addressed(self):
        with tempfile.TemporaryDirectory() as tmp:
            lake = Path(tmp) / "lake"
            src = Path(tmp) / "pull"
            src.mkdir(parents=True)
            (src / "mfx_a.json").write_text(json.dumps(_session()), encoding="utf-8")
            (src / "mfx_a.csv").write_text("rep,timestamp\n1,x\n", encoding="utf-8")
            first = sync.import_directory(src, lake, "dev")
            self.assertEqual(first["added"], 2)
            second = sync.import_directory(src, lake, "dev")
            self.assertEqual(second["added"], 0)
            self.assertEqual(second["skipped"], 2)
            # raw files are named by content hash + original name
            names = sorted(p.name for p in (lake / "raw").iterdir())
            self.assertEqual(len(names), 2)
            self.assertTrue(all(len(n.split("__")[0]) == 16 for n in names))

    def test_build_index_latest_version_wins(self):
        with tempfile.TemporaryDirectory() as tmp:
            lake = Path(tmp) / "lake"
            src = Path(tmp) / "pull"
            src.mkdir(parents=True)
            older = _session(saved="2026-12-24T10:01:00Z", reps=1)
            newer = _session(saved="2026-12-24T10:09:00Z", reps=3,
                             metadata={"exercise": "squat", "loadKg": 80})
            (src / "mfx_a.json").write_text(json.dumps(older), encoding="utf-8")
            sync.import_directory(src, lake)
            (src / "mfx_a.json").write_text(json.dumps(newer), encoding="utf-8")
            sync.import_directory(src, lake)
            summary = sync.build_index(lake)
            self.assertEqual(summary["sessions"], 1)
            self.assertEqual(summary["reps"], 3)
            sessions = json.loads((lake / "index" / "sessions.json").read_text())
            self.assertEqual(sessions[0]["versions"], 2)
            self.assertEqual(sessions[0]["rep_count"], 3)
            self.assertEqual(sessions[0]["metadata"]["exercise"], "squat")
            with (lake / "index" / "reps.csv").open() as fh:
                rows = list(csv.DictReader(fh))
            self.assertEqual(len(rows), 3)
            self.assertEqual(rows[0]["exercise"], "squat")
            self.assertEqual(rows[0]["load_kg"], "80")

    def test_capture_that_gains_reps_is_one_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            lake = Path(tmp) / "lake"
            src = Path(tmp) / "pull"
            src.mkdir(parents=True)
            capture = _capture(started="2026-12-24T09:00:00Z", saved="2026-12-24T09:01:00Z")
            session = _session(started="2026-12-24T09:00:00Z", saved="2026-12-24T09:05:00Z")
            (src / "mfx_a.json").write_text(json.dumps(capture), encoding="utf-8")
            sync.import_directory(src, lake)
            (src / "mfx_a.json").write_text(json.dumps(session), encoding="utf-8")
            sync.import_directory(src, lake)
            summary = sync.build_index(lake)
            self.assertEqual(summary["sessions"], 1)
            self.assertEqual(summary["captures"], 0)

    def test_empty_lake(self):
        with tempfile.TemporaryDirectory() as tmp:
            lake = Path(tmp) / "lake"
            summary = sync.build_index(lake)
            self.assertEqual(summary["sessions"], 0)
            self.assertEqual(summary["reps"], 0)
            self.assertEqual((lake / "index" / "reps.csv").read_text().strip().split(",")[0], "session_id")

    def test_index_csv_exposes_measurement_config_and_keeps_legacy_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            lake = Path(tmp) / "lake"
            src = Path(tmp) / "pull"
            src.mkdir(parents=True)
            new = _session(metadata={"exercise": "squat", "loadKg": 80})
            new["provenance"]["measurementConfig"] = {
                "measurementProfileID": "mfx.motion-engine.v1.vertical",
                "configID": "e" * 64,
            }
            old = _session(started="2026-12-23T10:00:00Z")
            (src / "mfx_new.json").write_text(json.dumps(new), encoding="utf-8")
            (src / "mfx_old.json").write_text(json.dumps(old), encoding="utf-8")
            sync.import_directory(src, lake)
            sync.build_index(lake)
            with (lake / "index" / "reps.csv").open() as fh:
                reader = csv.DictReader(fh)
                self.assertIn("measurement_profile_id", reader.fieldnames)
                self.assertIn("measurement_config_id", reader.fieldnames)
                rows = list(reader)
            new_rows = [r for r in rows if r["exercise"] == "squat"]
            old_rows = [r for r in rows if r["exercise"] == ""]
            self.assertTrue(new_rows)
            self.assertTrue(all(
                r["measurement_profile_id"] == "mfx.motion-engine.v1.vertical"
                and r["measurement_config_id"] == "e" * 64
                for r in new_rows
            ))
            self.assertTrue(old_rows)
            self.assertTrue(all(
                r["measurement_profile_id"] == "" and r["measurement_config_id"] == ""
                for r in old_rows
            ))

    def test_schema2_without_metadata_still_indexed(self):
        with tempfile.TemporaryDirectory() as tmp:
            lake = Path(tmp) / "lake"
            src = Path(tmp) / "pull"
            src.mkdir(parents=True)
            old = _session(schema=2, metadata=None)
            del old["metadata"]
            del old["provenance"]
            (src / "mfx_old.json").write_text(json.dumps(old), encoding="utf-8")
            sync.import_directory(src, lake)
            summary = sync.build_index(lake)
            self.assertEqual(summary["sessions"], 1)
            self.assertEqual(summary["schema_counts"], {"2": 1})
            self.assertEqual(summary["reps"], 2)


class DiscoveryTests(unittest.TestCase):
    TABLE = (
        "Name        Identifier                               State                Model         Reality\n"
        "iPhone 17   7D430F60-1D8B-4A78-9072-51E5154C9690 (UDID) connected            iPhone 18,3   simulated\n"
        "游侠儿 (2)   00008140-001244243CE9801C (UDID)               available (paired)   iPhone 16     physical\n"
        "Watch       00008301-C88E390A146A402E (UDID)               available (paired)   Apple Watch   physical\n"
        "Old iPhone  11111111-2222222222222222 (UDID)               unavailable          iPhone 12     physical\n"
    )

    def test_only_connected_physical_iphones(self):
        found = sync.parse_connected_devices(self.TABLE)
        self.assertEqual(found, [])

    def test_physical_iphone_rows_skip_simulator_and_watch(self):
        rows = sync.parse_physical_devices(self.TABLE)
        udids = [u for u, _ in rows]
        self.assertIn("00008140-001244243CE9801C", udids)
        self.assertNotIn("7D430F60-1D8B-4A78-9072-51E5154C9690", udids)
        self.assertNotIn("00008301-C88E390A146A402E", udids)
        by = dict(rows)
        self.assertEqual(by["00008140-001244243CE9801C"], "available")


if __name__ == "__main__":
    unittest.main()

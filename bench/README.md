# MFX L1 accuracy bench

This directory turns the ad-hoc `analysis/*.py` checks into a reproducible L1
benchmark. It replays **raw EA03/EA04 packets** through the real Swift engine,
pairs the resulting reps with a video-truth CSV, and reports:

- per-rep amplitude / concentric-mean / peak-velocity errors;
- MAE, RMSE, signed bias and max absolute error;
- missed and extra reps;
- same-amplitude repeatability CV;
- whether the reference is precise enough to judge each L1 gate;
- whether the capture is eligible for L1 acceptance at all.

The definition of the targets and the acceptance rules is in
[`docs/L1-ACCEPTANCE.md`](../docs/L1-ACCEPTANCE.md).

## Quick start

From the repo root:

```bash
# Reproduce the frozen baseline (builds MFXReplay if needed)
python3 bench/accuracy_bench.py \
  --manifest bench/manifests/2026-12-15b-baseline.json \
  --out bench/reports/2026-12-15b-baseline.md \
  --json-out bench/reports/2026-12-15b-baseline.json

# Bench unit + CLI tests (no Swift build needed)
python3 -m unittest discover -s bench/tests -v
```

The human report is written to `--out`, the machine-readable report to
`--json-out`. If neither is given, the report is printed to stdout.

Useful flags:

| Flag | Meaning |
|---|---|
| `--gates <path>` | Gate definition; defaults to `bench/l1_gates.json`. |
| `--replay-bin <path>` | Use a prebuilt `MFXReplay`; defaults to `.build/debug/MFXReplay`. |
| `--no-build` | Skip `swift build --product MFXReplay`. |
| `--fail-on-gate` | For an accepted validation capture: exit 1 on `fail`, exit 2 on `not_evaluable` (CI must treat an unjudgeable validation as non-pass). Development/tuning runs still exit 0. |

The bench verifies the SHA256 of every session and truth file declared in the
manifest. A mismatch aborts the run; update the manifest only for a deliberate
data change.

## What counts as L1

The gates are in `l1_gates.json`; the current targets are:

| Metric | Target |
|---|---|
| Amplitude MAE | <= 5 mm |
| Worst-rep absolute amplitude error | <= 10 mm |
| Concentric mean-velocity MAE | <= 0.02 m/s |
| Peak-velocity MAE | <= 0.05 m/s |
| Missed reps / extra reps | 0 / 0 |
| Pairing mismatches | 0 |
| Same-amplitude block amplitude CV | <= 3% |

Four rules matter more than the table:

1. **Only `role: "validation"` can pass or fail L1.** Development and tuning
   captures are always reported as `informational`, even if every number looks
   good. This is what prevents tuning on the acceptance set.
2. **A metric is only evaluable when its reference uncertainty is <= target/3.**
   For the amplitude gates the reference must be <= 1.67 mm (MAE) and
   <= 3.33 mm (worst rep); mean velocity <= 0.0067 m/s; peak <= 0.0167 m/s.
   If not, that gate is `not_evaluable` — the observation is still shown, but
   it cannot certify or reject L1.
3. **Repeatability is only evaluable on a declared same-amplitude block** with
   at least three paired reps and truth amplitude CV <= 3%. Mixed
   slow/normal/fast blocks must stay out of the CV block.
4. **Time pairing must be checkable.** Truth `video_bottom_session_s` /
   `video_top_session_s` must sit inside the matched App rep's `startS`–`endS`
   (tolerance 0.10 s). This catches a missed+extra index shift that equal
   counts and index-set comparison cannot see. Without those columns the
   pairing gate is `not_evaluable`, so a validation capture cannot pass.

Statuses in the report:

| Status | Meaning |
|---|---|
| `pass` / `fail` | Validation data and adequate inputs for this gate; the observed value is inside/outside the target. A `fail` is still reported when another gate is `not_evaluable` (so CI cannot ignore it). |
| `not_evaluable` | Validation data, but the reference or repeatability group is not good enough to judge that gate. |
| `informational` | Development/tuning data, or not a validation capture; shown for diagnosis only. |

`eligible` is true only when the capture role is accepted **and** every gate is
`pass` or `fail`; a single `not_evaluable` gate blocks an L1 verdict.

## Manifest

One manifest describes one dataset and its replayed configurations. The
baseline example is
[`manifests/2026-12-15b-baseline.json`](manifests/2026-12-15b-baseline.json).

Top-level fields:

| Field | Meaning |
|---|---|
| `schema` | Must be `1`. |
| `dataset`, `title`, `description` | Human identification. |
| `captures[]` | One entry per recorded session + truth pair. |
| `runs[]` | Engine configurations to replay against a capture. |

Capture fields:

| Field | Meaning |
|---|---|
| `id` | Unique within the manifest. |
| `role` | `development`, `tune`, or `validation`. |
| `session` | Path to the App session JSON containing `raw` packets. |
| `sessionSha256` | Required for frozen data. |
| `truth` | Path to the video-truth CSV. |
| `truthSha256` | Required for frozen data. |
| `truthColumns` | Optional column-name mapping; defaults below. |
| `reference` | Grade, method, and per-family uncertainty (see below). |
| `repeatability` | `reps` and `sameAmplitude` for the CV block. |
| `video` | Optional provenance for the source video; not needed to compute metrics. |
| `device`, `notes` | Optional provenance. |

Reference uncertainty supports relative and absolute values:

```json
"reference": {
  "grade": "B",
  "kind": "video",
  "amplitude": {"type": "relative", "value": 0.004},
  "meanVelocity": {"type": "relative", "value": 0.004},
  "peakVelocity": {"type": "absolute", "value": 0.01},
  "notes": "..."
}
```

For `amplitude`, relative values are multiplied by the mean truth distance and
reported in millimetres; absolute values are metres. For mean/peak velocity,
relative values use the mean truth velocity; absolute values are m/s. The
uncertainty is what the truth side can actually support, not what the sensor
can display. A 450 mm plate and 240 fps may support a few millimetres; a
bar-geometry scale without an on-plane reference does not.

Run fields:

| Field | Meaning |
|---|---|
| `id` | Unique within the manifest; appears in the report. |
| `capture` | Capture id to replay. |
| `primary` | Exactly one primary run; the headline conclusion uses it. |
| `config` | `gyroEnabled`, `gyroScale`, `gyroAxisSigns`, `gyroOrderShift`, `travelScale`, passed to `MFXReplay`. `travelScale` defaults to `1.0` (the uncalibrated core engine); set it to the frozen per-unit travel calibration when testing the production output. |

Truth CSV default columns:

| Bench field | Default column |
|---|---|
| rep | `rep` |
| distanceM | `video_distance_m` |
| meanVelocityMps | `video_mean_mps` |
| peakVelocityMps | `video_peak_mps_smooth25ms` |
| bottomSessionS | `video_bottom_session_s` |
| topSessionS | `video_top_session_s` |

Reps are paired by the integer `rep` index. Non-contiguous indices are allowed;
missing or extra indices are counted as missed/extra. The bottom/top columns are
optional for development captures; validation captures need them for the time
pairing QA. The bench never reads the `app_*` columns of a truth CSV; every app
value comes from replaying raw packets.

## Adding Dataset v1

Follow [`docs/L1-DATASET-V1.md`](../docs/L1-DATASET-V1.md) for the capture
script. Then:

1. Copy the session JSON and truth CSV into `bench/data/<dataset>/` (small
   enough to commit; keep the video out of git and record its hash).
2. Add one capture with `role: "tune"` and one with `role: "validation"`.
3. Fill in the reference block from the actual reference budget. Do not inflate
   the grade; if the reference cannot meet target/3, say so and expect
   `not_evaluable`.
4. Put only the same-amplitude normal block in `repeatability.reps`.
5. Add runs for the configurations to compare. `primary` should be the
   production configuration.
6. Run the bench, review the report, and only then decide whether L1 passed.

Do not tune a parameter on a capture marked `validation`. If a tuning change is
needed, make it on the `tune` capture, freeze the code, and re-run validation.

## Data retained here

- `bench/data/2026-12-15b/`: baseline session JSON, truth CSV, source analysis
  and provenance. Reference grade C, development role only.
- `bench/reports/2026-12-15b-baseline.{md,json}`: frozen baseline output.
- `bench/l1_gates.json`: the single source of truth for L1 targets and rules.
- `bench/tests/`: unit and CLI tests using a fake replay executable, so the
  bench itself can be tested without Swift.

The 149 MB source video stays in the local `analysis/` directory, which is not
tracked by git. Back it up separately if it is the only copy.

## Limitations

- This is a bench, not a product accuracy claim. A pass is only for the
  declared dataset, reference, device, mount and configuration.
- Reps are paired by index; the bench does not independently re-segment the
  video.
- The reference uncertainty is declared in the manifest, not estimated from
  frame-by-frame annotation by this script.
- One session, one subject, one mount cannot establish general accuracy.
- The L1 targets are intentionally modest; they are not the old 100x goal.

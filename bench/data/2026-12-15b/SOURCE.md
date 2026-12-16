# 2026-12-15b baseline data

This directory freezes the small inputs needed to reproduce the L1 baseline
without committing the 149 MB source video.

| File | Source | SHA256 |
|---|---|---|
| `mfx_20261215_155337.json` | `analysis/2026-12-15b/app_sessions/mfx_20261215_155337.json` (iPhone session, 5 reps, raw EA03/EA04) | `d782e21991741fb7233e98dcfe4fdc6fe8d84de1b54926c03a8347eed6216c4c` |
| `video_truth.csv` | `analysis/2026-12-15b/video_truth.csv` | `86b5ef9b18852f500dabe99ed7d61c2e638b3e303d1e4864fe2fa0f0c5aa80b5` |
| `source-report.md` | `analysis/2026-12-15b/report.md` | `264b7a9aa6ed063c0d2867918d3317eff54da30d22f8bad36f4be458beb4dc87` |

The source video `analysis/2026-12-15b/IMG_9630.mov` (149 MB, iPhone 13 Pro,
1080x1920, 120 fps source in a 30 fps 4x slow-motion container) is **not**
committed. Its hash is recorded in the baseline manifest:
`3bb8c92ec2e566c3b8efa5bc4bb08950efdb6c2e5d815f91493a6981cb46a96f`.

The page `source-report.md` is preserved as the contemporaneous human analysis.
It predates the 100 Hz and gyro code; absolute numbers in the bench report are
the ones to use. In particular, the `app_*` columns of `video_truth.csv` are
from the old build and are ignored by the bench.

Reference grade: **C** (120 fps, no on-plane 450 mm scale, scale inferred from
bar geometry, +/-5%). This is a development set, not an L1 validation set.

# 离线回归基线（2026-12-31）

> 用途：L1 行为验收的自动化回归基线；**不等于真机行为验收**。分支 `docs/precision-plan-l0-l2`（PR #24）工作区实测。

| 套件 | 命令 | 结果 |
|---|---|---|
| Swift 核心/引擎/录制/自动组/标注/恢复 | `swift test` | **177 tests, 0 failures**（约 112 s） |
| L1 bench 执行器/判定规则 | `python3 -m unittest discover -s bench/tests -v` | **15 tests, 0 failures** |
| 真值/帧审计/捕获检查/L0/行为验收工具 | `.venv/bin/python -m unittest discover -s Tools/tests -v` | **97 tests, 0 failures**（含本 PR 新增 L0 pipeline 12 项、行为验收 9 项） |

- `Tools/behavior_regression.py --only benchTests,toolsTests` 实测两套通过并写出 JSON；全量三套用 `--only all`（或默认）执行。
- 未执行：真机行为验收 B1–B8（需要用户配合，见 [BEHAVIOR-ACCEPTANCE.md](../../docs/BEHAVIOR-ACCEPTANCE.md)）；本 PR 无 UI/工程改动，iOS Simulator 构建/测试未重跑。
- 结论：**离线回归通过；行为验收状态仍为 pending**，不进入步骤 2（精度调参/薄验证）。

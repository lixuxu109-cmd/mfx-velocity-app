# 2026-12-28 连续组修复：准备晃动、正速度偏置、537 s 断流

> 数据：2026-12-25 深蹲连续组、2026-12-28 15:25/15:33 深蹲与硬拉开发集（数据湖
> `~/Library/Application Support/mfx-lake/raw/`）。没有视频真值，以下只判「检出/漏记」，
> **不是精度验收**。0.4.6 / build 9 修了准备晃动与断流；0.4.6 真机连续硬拉复测又暴露
> 正速度偏置（5 下只报 2 个），修复进入 **0.4.7 / build 10**。

## 0. 0.4.6 真机复测：连续硬拉 5 下只报 2 个（正速度偏置）

数据湖 `992e6130…` / `mfx_20261228_161305.json`（2026-12-28 16:13:05，0.4.6/9，
`continuousRepsEnabled=true`、`concentricFirstAllowed=true`、1858 包、27.9 s）。
App 存档 2 个：

| # | 时间 s | 幅度 m | mean | peak | cycles | cf | 判断 |
|---:|---:|---:|---:|---:|---:|---|---|
| 1 | 9.46–10.15 | 0.288 | 0.42 | 0.76 | 0 | true | 起杠/调整片段，不该算 rep |
| 2 | 13.07–15.38 | 0.659 | 0.55 | 1.63 | 1 | false | 第 1 个真硬拉 |

原始波形显示 13.0–23.4 s 实际有 5 个下降→上升循环；修复后切出：

| # | 0.4.7 时间 s | 幅度 m | mean m/s | peak m/s |
|---:|---|---:|---:|---:|
| 1 | 13.07–14.77 | 0.596 | 0.85 | 1.63 |
| 2 | 14.77–16.85 | 0.637 | 0.80 | 1.62 |
| 3 | 16.85–18.88 | 0.632 | 0.79 | 1.65 |
| 4 | 18.88–21.13 | 0.672 | 0.65 | 1.65 |
| 5 | 21.13–23.16 | 0.663 | 0.65 | 1.68 |

- **根因 1（正偏置）**：每次触地-拉起时杆绕轴滚，陀螺/重力投影在顶部留下正的速度积分
  偏置（debug 顶部约 +0.95、+1.47 m/s，随后峰 2.14、2.60）。旧 rollover 要等速度
  `≤ −0.08 m/s` 的掉头，永远等不到；capture 从 15.38 一直拖到 27.21 s `tooLong`，后面
  4 下全漏。陀螺关/改 scale/改轴符号/改 accel gain 都只报 1–2 个，不是标定单点问题。
- **根因 2（起杠片段）**：9.46 s 的 0.288 m 纯上升片段在「向心优先」下过了 0.25 m
  rollover 门限，被当成第一个 rep。
- **0.4.7 修复**：a) `rolloverMinimumDistance` 0.25→**0.30 m** 拒绝 0.288 m 起杠片段；
  b) 新增 `rolloverQuietTopTime = 0.20 s` + `rolloverQuietTopVelocityFraction = 0.7`：
  向心后出现 ≥0.20 s 安静平台、速度仍 >0.08 但已降到向心峰值的 70% 以下时，在平台前
  最后运动样本切顶并 rebase；c) 保留原负速度掉头路径（两条条件要求 v 分正负，互斥）。
  修复后该场恰好 **5 个**真 rep，9.46 s 片段以 `.tooSmall(0.288 m)` 丢弃。
- **限制**：兜底依赖顶部有短暂安静平台（本场约 0.3 s）；若完全无缝反弹且速度始终为正，
  仍可能不切。没有真值视频，不能据这些幅度/均速说精度。

## 1. 连续组：准备晃动不再被切成假 rep

`continuousRepsEnabled=true` 时，`rolloverToNextCandidate()` 在每个速度掉头点切段。
12-15b 真会话（`bench/data/2026-12-15b/mfx_20261215_155337.json`）的开杠/调整段
17.20–20.67 s 被切成 7 段：0.139–0.230 m、0.45–0.62 s、peak 0.76–1.78 m/s，
全都过了旧 `minimumDistance=0.08 m` 和 `minimumPeakVelocity=0.12 m/s`，于是
`--continuous 1` 报 **12 个 rep**（7 假 + 5 真）。

**修复**：新增 `rolloverMinimumDistance`（0.4.6 先为 0.25 m，0.4.7 对齐到 **0.30 m**），只对 rollover 切出、或从 rollover
顶部打开后走静置结算的段生效；普通 idle 起步与 `continuousRepsEnabled=false` 整条旧路径
仍用 `minimumDistance=0.08 m`。0.30 m 落在准备晃动最大 0.230 m 与真连续段 0.596–0.956 m
之间；不通过按 `.tooSmall` 丢弃，状态机继续走下一段。`rolloverConfirmTime` 仍为 0.10 s。

回放矩阵（`MFXReplay`，2026-12-28 修复后）：

| 数据 / 配置 | 修复前 | 修复后 |
|---|---:|---:|
| 12-15b，gyro off，`--continuous 1` | 12（7 假 + 5 真） | **5**（23.98/28.20/32.69/36.81/41.36 s） |
| 12-15b，gyro .05825 + gains `1.1143,1,1`，continuous on | 12 | **5**（0.687–0.833 m） |
| 12-25 `2c607b63…`（5972 包），gyro+gains，continuous on | 10 | **10**（5 正常 + 5 连续，连续起点 71.35/72.95/74.50/76.08/77.72 s） |
| 12-28 153301 旧 3011 包，gyro+gains，continuous on | 5 | **5**（19.31/23.38/27.35/31.05/35.73 s） |
| 12-15b，`--continuous 0` | 5 / 32.0 mm | **5 / 32.0 mm，JSON 逐字节不变** |

合成回归：连续硬拉 3 下 → `concentricFirst = [true,false,false]`、
`descentDriveCycles = [0,1,1]`、幅度一致；连续组关闭时 5 连蹲仍整段 `mergedCycles` 丢弃；
0.15 m 的 rollover 小段被 `.tooSmall` 拒绝且后续 0.45 m 真 rep 正常输出。

## 2. 真机硬拉 5 下为什么是 0 rep

数据湖最新 `06d8d909…` / `mfx_20261228_153301.json`（后来同步为 5415 包，app 0.4.5/8，
`exercise=deadlift`，`concentricFirstAllowed=true`，`continuousRepsEnabled=false`）：

- 文件前 3011 包是 15:33 的 5 个标准深蹲（19.31–37.53 s，0.835–0.956 m，5 rep）。
- 之后用户改选「硬拉」并录 5 下；raw 在 **arrival 45.22 s → 582.40 s 有 537 s 墙钟断流**，
  但包计数器只前进 2 个计数，设备时间 `t` 仅 45.18→45.24 s。0.4.5 的引擎只看到设备时间，
  不知道 9 分钟过去；第一包恢复时传感器已换了姿态/位置，引擎却沿用深蹲时冻结的重力方向。
- `--debug` 显示从 t=45.3 s 进入 capture 后 `v` 一路负漂：
  −0.03 → −11.0 → … → −345.7 m/s（约 −10 m/s² 投影残差），`ascentSeen` 永不成立，
  窗口既不到顶也不静置，硬拉 5 下全部漏记。App 存档只剩 5 个旧深蹲；因 metadata 被改写成
  deadlift，旧深蹲还被错误标成硬拉。
- 把断流后的 36 s 单独当新场回放（gyro .05825 + gains），5 个硬拉都在：
  11.42/15.77/20.39/24.44/28.86 s（相对新场），幅度 0.528/0.613/0.519/0.526/0.529 m，
  mean 0.65/0.78/0.68/0.65/0.68 m/s，peak 1.28/1.66/1.23/1.20/1.20 m/s。

**修复**：录制层发现任一输入包之间的墙钟间隔 >2.0 s，调用新 API
`MFXMotionEngine.resumeAfterStreamGap()`。它保存 `repCount`，清掉 gravity / calibration /
capture / candidate / settle / gyro timing 状态后再恢复 `repCount`；所有配置（连续组、
向心优先、陀螺/加速度计标定、模式、门限）不变，随后约 1.2 s 静止重新学习重力方向。
整场回放现在从 5 个恢复为 **10 个**：前 5 个深蹲 + 后 5 个硬拉
（原会话时间 56.65/61.00/65.62/69.67/74.09 s，幅度 0.519–0.613 m，mean 0.65–0.78，
peak 1.20–1.66，全部 `descentDriveCycles=1`）。`raw.arrival` 保留墙钟差，设备 `t` 仍按包
时钟压缩——离线分析找断流请用 `arrival`，不要用 `t`。

## 3. 会话生命周期与 App 接线

- `MFXSessionRecorder.setMetadata()`：已有一个**非空**动作、切换到不同动作、且当前场已有
  reps 或 raw 包时，先以**旧 metadata**归档旧场，再 `reset()` 新开一场并写入新 metadata。
  这样旧深蹲 rep 不会被改标成硬拉，新硬拉也有干净的 1.2 s 标定起点。0→首次填写动作仍原地
  补标（保留旧行为）；只改负荷/备注/组数也不换场。
- App 选「硬拉」时同时把 `concentricFirstAllowed` 与 `continuousRepsEnabled` 设为 `true`；
  其他动作恢复 `false`。硬拉连续组第一下向心优先，后续每下含下降→上升；全局连续组默认仍
  是 `false`，本开关只按动作自动打开（试验）。
- 新测试：`testChangingExerciseArchivesSessionAndStartsFresh`、
  `testLongWallGapRecalibratesAndPreservesRepNumbering`、
  `testResumeAfterStreamGapRelearnsGravityAndContinuesRepIndices`、
  `testContinuousRolloverRejectsTinySetupWobbleAndKeepsLaterReps`、
  `testContinuousDeadliftSetKeepsConcentricFirstOnlyForTheFirstRep`。

## 4. 复跑

```bash
swift build --product MFXReplay
python3 Tools/continuous_regression.py
# 2026-12-28 最新场（5 深蹲 + 5 硬拉）：
.build/debug/MFXReplay \
  "$HOME/Library/Application Support/mfx-lake/raw/06d8d909f912b9e9__mfx_20261228_153301.json" \
  0.05825 1 0 "1,1,1" 0 --accel-gains 1.1143,1,1 \
  --continuous 1 --concentric-first 1 --json
```

`MFXReplay` 的选项现在可与位置参数任意交错，不会再出现 `--accel-gains` 的值被当成
`gyroAxisSigns` 的旧解析错误（新增 `MFXReplayArgumentTests`）。

## 5. 状态 / 下一步

- **0.4.7 / build 10**：连续组误切、正速度偏置漏切、长断流漏记、跨动作换场接线已实现；
  16:13 场回放从 2 个恢复为恰 5 个；0.4.7(10) 已构建并安装到 iPhone 16。未做真机
  validation，不能宣称硬拉/连续组精度。
- 需用 0.4.7 在真机再录一组干净硬拉（选「硬拉」后静止 1.5–2 s 校准；5 下连续、顶部保持
  ≥0.2 s 短暂安静，不要长停；录完静止约 2 s）。若再做深蹲→硬拉连续测试，选动作即新开场。
- 硬拉 5 下的检出量级看起来一致（0.596–0.672 m），但没有同步视频真值，这些只是开发集回放
  的观察，不是 L1 验收。

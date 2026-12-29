# 标定失锁恢复、姿态质量提示与热身误触发收紧（2026-12-29）

## 问题

2026-12-29 16:30:12 真机场（iPhone 16，0.5.0/11）在 0–4 s 的装卸片/操作中开新
session：引擎在 1.2 s 重力标定窗中学到了被运动污染的重力方向。之后静止时
live linear 残差仍有约 −1.5k…−2.5k LSB（> quietThreshold 800），引擎永远无法
重新进入 `quiet=1`/`armed=1`，整场 332 s 产出 0 rep、0 discard，只留下
22,126 个 raw 包的 `_capture.json`。原始数据没丢，但训练页没有提示“未武装”。

## 修复（不修改测量内核 `MFXMotionEngine.swift`）

### 1. 录制层滚动重标定

`MFXSessionRecorder.updateArmingStateAndRetry` 在每个加速度包后检查：

- `isRecording`（`engine.isCapturingRep`）→ 不干预正在捕获的 rep；
- `!isCalibrated` → 显示“标定中”；
- `isCalibrated && !isArmed` → 显示“未武装”，并累计未武装时间；
- 未武装/未捕获持续 ≥ **2.5 s** 时调用既有 `engine.resumeAfterStreamGap()`：
  清空 capture/gravity/arming 状态重新学习重力（保留 `repCount` 与全部测量配置），
  同时重置水平影子引擎；之后在安静窗口完成 1.2 s 标定 + 0.6 s 武装。
- 重试递增 `calibrationRetryCount`；此前所有 raw 包一直保留在缓冲区/存档，
  武装前数据可离线回放恢复；不增加 `streamGapCount`（这不是流断流）。
- 墙钟断流 >2 s 的原有 `resumeEngineIfStreamPaused` 保留，并清理未武装计时。

修复后同一 capture 从 `0 rep` 恢复为 **15 个有效 rep**（见 §3）。

### 2. 训练页明确显示武装状态

`MFXSessionRecorder` 新增 `@Published armingState`：
`calibrating / unarmed / armed / recording`，以及 `calibrationRetryCount`、
`installationWarning`。训练页在连接/收到数据后显示醒目橙色提示：

- “标定中 · 尚未开始记录动作 — 请保持传感器静止片刻；期间原始包仍保留，可回放恢复。”
- “未武装 · 静置后自动重标定并开始记录 — 已自动重标定 N 次；此前原始包保留可回放。”

未连接/没有数据时不显示，避免误导。武装/录制后提示消失；安装/姿态质量警告单独
显示为“⚠ 姿态/装夹相对开场变化约 X°…”并在本 session 内保留。

### 3. 姿态/装夹大幅变化不再静默

- 每包比较当前重力方向与本 session 首次武装时参考；变化 ≥ **30°** 时设置
  `installationWarning` 并在训练页显示，同时写入 `provenance.installationWarning`
  （新写档带 `calibrationRetryCount`）。
- 每次开新组时比较当前重力方向与上一组 `attitudeBaseline`；变化 ≥ **15°** 时
  在该 set 的 `installationWarning` 写明确原因（新字段，旧档解码为 nil），训练页
  显示，历史/数据湖可读到；组内既有 `attitudeChangeDegrees`/`attitudeExceeded`
  质量门保持不变。
- 这些标记只说明测量可能受影响，不改变 VL 门、不删数据、不自动把 rep 当垃圾；
  是否采纳由用户标注/验收判断。

### 4. 热身水平误触发收紧

影子水平引擎候选现在必须同时满足（`handleHorizontalShadowRep` /
`considerHorizontalCandidate`）：

- 幅度 ≥ **0.20 m**、峰值 ≥ **0.20 m/s**；
- 水平优势 `shadowPeak/(shadowPeak+竖直速度)` ≥ **0.70**；
- 同窗竖直速度 ≤ `max(0.15, 0.25 × 影子峰值)`；
- **两连次确认**：第一个合格候选只放入 tentative，必须在 25 s 内出现同方向、
  同样合格的第二个水平 rep 才打开正式组（切换主引擎到水平配置并写入两个 rep）；
  单次候选永远只留在 raw，不产生正式组/不写建议。

旧 warmup 场（16:28:17，2 个 `sledPush` 小动作）回放验证不再产生正式 `sledPush` 组
（测试 `testRealWarmupSessionDoesNotCreateFormalSledPushSet`）。真实水平训练
仍可用，只是第一个 rep 延迟到第二个 rep 确认后入账。

## 5. 2026-12-29 16:30:12 capture 回归结果

样本：`bench/data/2026-12-29-mixed-workout/mfx_20261229_163012_capture.json`
（原始文件逐字节复制；详见同目录 SOURCE.md）。

修复后 `MFXReplay --recorded-config` / `MFXRecoveryRegressionTests`：

- 自动重标定触发（`calibrationRetryCount ≥ 1`），从 0 rep 恢复 **15 个有效 rep**；
- 自动关组（20 s）得到 **3 个正式组：8 / 4 / 3 次**，建议为
  `squat / squat / deadlift`，全部保持待标注（`exercise = nil`，未最终定动作）；
- 目标 5 组按用户实际顺序（深蹲快、深蹲慢+停 10s、深蹲正常、硬拉快、硬拉慢+停
  10s）的恢复程度：

| 目标组 | 原始活动窗约 | 恢复有效 rep | 原因 |
|---|---|---|---|
| 深蹲 1 快 | 86–94 s | 0 | 窗内重力方向 ~180° 翻转，only `noCompleteCycle`；姿态毁坏，不能可靠出数 |
| 深蹲 2 慢 + 约 10 s 停顿 | 98–128 s | 8（5+3） | 两段相隔 ~16 s < 20 s 关组阈值 → 同组，**未切开**；已恢复完整-ish |
| 深蹲 3 正常 | 149–155 s | 0 | 窗内 ~90° 翻转 + 陀螺尖峰，仅 `tooSmall`/不完整丢弃 |
| 硬拉 1 快 | 196–219 s | 4 | 200–208 s 4 次可测；209 s 后姿态/武装漂移漏切，目标 5–8 次不全 |
| 硬拉 2 慢 + 约 10 s 停顿 | 284–328 s | 3 | 284–305 s 姿态积分失控（velocity 冲到十几 m/s 丢弃），318–325 s 恢复 3 次；两段相隔 ~13 s < 20 s → 同组，**未切开**；目标 5–8 次不全 |

因此：**结构上能恢复 3/5 正式组、15 个有效 rep；两组因传感器/装夹大幅旋转完全
无法可靠测量，两组硬拉只恢复部分**。未恢复组不从 raw 伪造 rep；换装夹/重测或
离线人工分析是后续选项。停 10 秒的两组在时间窗上都 < 20 s 自动关组阈值，未被
切成两组。

## 6. 回归与兼容性

- `MFXMotionEngine.swift` **零改动**；`measurementProfileVersion`、
  `measurementConfigID` 的计算字段不变，旧档 `--recorded-config` 仍可回放。
- 现有 `Tools/continuous_regression.py` 9/9 保持通过（12-15b、12-25、12-28
  断流/硬拉基线不变）；新真实 capture 回归见 `MFXRecoveryRegressionTests`。
- 打开就记、20 s 自动关组、15 min/断连收尾、组内零语音、收组报次、事后待标注
  卡片、VL 门/语音默认关均未改。
- 新增可选归档字段：`provenance.installationWarning`、
  `provenance.calibrationRetryCount`、`training.sets[].installationWarning`；
  旧档解码为 nil。

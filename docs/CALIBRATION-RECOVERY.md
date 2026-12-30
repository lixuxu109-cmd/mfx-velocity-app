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

- `isRecording`（`engine.isCapturingRep`）→ 正常捕获期间不干预；
  但捕获态本身明显异常时强制中止并回退（见 §6，0.5.3 新增）；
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
显示为“⚠ 组内姿态相对基线变化约 X°…”且只在组内超限时出现。

### 3. 组内姿态超限才警告（0.5.2 修正）

- **删除以开场朝向为基准的全局 ≥30° `installationWarning`**；出杠、架内转杆、
  回杠时整根杆轴向转动是正常使用姿态，不告警、不当装夹松动。
- 每组以**首 rep 前、引擎 armed 稳定时的重力方向**作为 `attitudeBaseline`
  （`preSetStableAttitude`）；稳定姿态只在真正 re-arm（unarmed/calibrating→armed）
  时更新，避免把 rep 期间的瞬时加速度/陀螺积分当作姿态变化。
- 组内 rep 相对该基线超过现有质量门限（10°）→ 写 `attitudeExceeded` 与 set 级
  `installationWarning`（附明确度数）；低于门限不告警；新组不继承旧组/开场 warning。
- `calibrationRetryCount` 仅作 provenance 诊断，不作为失败/告警条件。
- 这些标记只说明组内测量可能受影响，不改变 VL 门、不删数据、不自动把 rep 当垃圾。

### 4. 未武装窗口 raw 补切（0.5.2）

- 录制层保留最近 **10 s** 的解码加速度+陀螺环形缓冲（200 Hz 上限 2400 样本；
  0.5.3 起从 8 s 扩到 10 s，覆盖 13:26 这类“捕获中止后静置数秒才 re-arm”的窗口；
  普通未武装补切仍只用最近 8 s，避免改变既有 12-29 回归）。
- 在已完成过至少一次 armed 后，任何 unarmed/calibrating 窗口会记录
  `unarmedRecoveryStart`；当引擎重新 armed 时，用当前稳定安静样本作为 synthetic
  quiet anchor，新建临时 `MFXMotionEngine` 配置记录配置，回放该窗口，把
  **startTime < armedAt** 的 rep 按时间戳补入当前组，并和已有 live rep 按时间窗口
  去重、只接受晚于已有最后 rep 的记录；不重复计数。
- 补切引擎仍在原配置下运行，仅该 recovery pass 把 `armingQuietTime` 设为 0，
  使短安静后重新武装、便于补切刚过去的窗口；live 测量引擎的配置/行为不变。
- 初始连接、尚未首次 armed 的装卸动作不触发补切，避免把出杠/装卸片当首 rep。
- `MFXMotionEngine.swift`、配置 ID 计算不变；回放基线 9/9 不变。
- 0.5.3 起，异常捕获中止触发的补切（`recoveryOriginWasAbnormal`）额外交代：
  用当前 re-arm 稳定姿态作为终点锚点，按同一段陀螺数据把锚点反向旋转回窗口起点
  作为 replay 起始姿态，并把安静尾部估计的陀螺偏置注入 synthetic 前缀。否则
  13:26 的窗口起点比终点早了约 10 s、杆已轴向转过约 14–20°，用终点姿态直接
  回放会让积分持续漂移，补切不到 3 次（实测 0 次）。普通未武装补切保持旧锚点
  与 8 s 窗口不变。

### 5. 2026-12-30 10:58 预检回归（1 组 3 次，无 warning）

- 预检 raw fixture：`bench/data/2026-12-30-precheck/mfx_20261230_105818.json`
  （1,448 a + 1,446 g，43.44 s）。
- 出杠转杆发生在首个 rep 前（约 5–9 s），首个 rep 12.63 s 开始；组内姿态
  `attitudeChangeDegrees` 0 / 2.4 / 5.8°；旧 0.5.1 warning 是开场基准误报。
- 0.5.2 新逻辑：开场武装后转杆触发自动重标定（`calibrationRetryCount ≥1`），
  重新 armed 后再开组，组前稳定基线生效；1 组 3 次、建议 `squat`、**无
  `installationWarning`**、无 `attitudeExceeded`、20 s 后 `inactivity` 关组、
  断开后 workout 收尾。
- 另加合成“未武装时首 rep 已经开始”样本（非 rep 扰动使引擎失武装、随后立即深蹲），
  补切后完整包含首 rep；以及组内姿态 20° 越限的 tracker 测试确保仍会警告。

### 6. 0.5.3 录制层捕获态异常强制中止（2026-12-30 13:26 预检）

**问题**：13:26:36 真机预检（0.5.2 / build 13，3,844 raw 包，0 rep / 0 set，
`calibrationRetryCount=1`）在 5.3 s 进入 capturing 后，出杠整杆轴向转动导致
冻结重力参考积分漂移，速度从 −0.4 m/s 一路增长到约 −107 m/s，并一直卡在
`isCapturingRep=true` 到 57.7 s。旧录制层对所有 `isRecording` 直接 return，
因此既不会触发安静重标定，也不会对已过的窗口做 raw 补切。

**修复（仍在录制层，`MFXMotionEngine.swift` 零改动）**：

`abnormalCaptureReason(at:)` 只在 `engine.isCapturingRep` 时检查，任一条件
持续成立即调用 `abortAbnormalCapture`：

1. **捕获过长**：捕获墙钟时长 > `maximumRepDuration + settleQuietTime + 0.5 s`
   （默认 6.0 + 1.2 + 0.5 = **7.7 s**）。引擎在结算时对测量窗
   `> maximumRepDuration` 本来就会 `tooLong` 丢弃；正常有效 rep 最晚在
   6.0 s 运动窗 + 1.2 s 稳定尾 = 7.2 s 内就已发出，7.7 s 留 0.5 s 余量，
   不会误伤 6 s 内的慢速 rep。实测正常真机捕获最长 4.35 s。
2. **速度失控**：`|engine.velocity| ≥ 5.0 m/s` 持续 ≥ **0.10 s**。真机正常
   深蹲/硬拉回放测得的捕获期峰值约 2.1–2.3 m/s（12-29 混合场最高 2.12、
   热身场 2.25），5.0 m/s 留 >2× 余量；0.10 s 确认过滤单点冲击。
3. **位移失控**：`|engine.displacement| ≥ 8.0 m` 持续 ≥ **0.10 s**。正常真机
   捕获期瞬态积分位移最大 4.90 m（12-29 混合场 319 s 段，最终去趋势后
   1.247 m，属正常 rep），8.0 m 留约 1.6× 余量；漂移 runaway 会持续增长。
4. **姿态大幅变化**：当前重力方向相对进入捕获时转过 ≥ **60°** 持续
   ≥ **0.10 s**。正常真机 rep 内最大 35°（12-29 混合场），10:58 预检最大
   25°；60° 留约 1.7× 余量，只把出杠大角度翻转/积分发散判为异常。

**回退流程**：中止时调用既有 `engine.resumeAfterStreamGap()`（清重力、捕获、
武装状态，保留 rep 编号、raw、测量配置，不增 `streamGapCount`；同步重置水平
影子引擎），递增 `calibrationRetryCount` 与新增 `captureAbortCount`，记录
`lastCaptureAbortReason`；把该异常捕获起点记为 `unarmedRecoveryStart` 并标记
`recoveryOriginWasAbnormal=true`。之后按既有 2.5 s 间隔安静重标定 + re-arm，
re-arm 后用 10 s 环形缓冲回放补切窗口（起始姿态反向锚定见 §4），与 live rep
按时间戳去重。补切在 `startTime < armedAt`、不重叠、不早于已有最后 rep 时入账。

**13:26 真机 capture 回归**（`bench/data/2026-12-30-precheck/mfx_20261230_132636_capture.json`）：

- 回放约 7.3 s 因 `attitude-change` 中止异常捕获（`captureAbortCount ≥ 1`），
  不再卡死；
- 约 19.2 s 安静 re-arm，从 10 s raw 缓冲补切 3 次深蹲（0.5.3 回放约
  0.642 / 0.698 / 0.681 m，峰值 1.12 / 0.96 / 0.58 m/s；0.5.4 静置尾守卫后
  回放约 0.843 / 0.868 / 0.825 m，峰值 2.24 / 2.78 / 3.19 m/s，仍 3 次）；
- **1 组 3 次**，建议 `squat` 待标注，无 `installationWarning`、
  无 `attitudeExceeded`，出杠（5–9 s）与回杠（15–17 s）均未计为 rep；
- 合成回归：`testSyntheticRunawayCaptureAbortsAndSessionContinues`、
  `testSyntheticSlowSquatAndDeadliftDoNotTriggerCaptureAbort`、
  `testSyntheticTenSecondPauseInsideSetDoesNotSplitOrAbort`、
  `testImmediateSquatBeforeRearmIsBackfilledWithFirstRep`、
  `testTrackerWarnsWhenAttitudeExceedsIntraSetBaseline`。

### 7. 0.5.4 录制层静置尾漂移守卫（2026-12-30 14:26 预检，回杠假 rep）

**问题**：0.5.3/14 真机重跑（14:26:43，3,240 raw 包：1,621 a + 1,619 g）实际只做
3 次深蹲，App 记录 1 组 4 次。前 3 次为正常深蹲 live rep（约 12.0–17.5 s，位移
0.915 / 0.890 / 0.784 m）；第 4 次窗口约 18.0–22.3 s：18.0 s 回杠动作开始候选，
20.1 s 被 promote 成 capturing，20 s 后杆已完全静止（raw 加速度稳定），但冻结的
capture 参考相对 live 重力残余约 +0.5 m/s²，capture 速度从 +0.03 单调漂到
+1.13 m/s，在 22.3 s 静置 1.2 s 后按 live quiet 结算成假 rep（duration 4.24 s、
峰值 1.126 m/s、均速 0.451 m/s、位移 0.830 m）。0.5.3 的四项阈值（时长 >7.7 s、
|v|≥5 m/s、|位移|≥8 m、姿态≥60°）均未触发；两次出杠异常中止（`attitude-change`，
约 2.07 s / 9.66 s）均未产生 rep，第 4 次也不是补切重复（四次全部是 live）。

**修复（仍不改 `MFXMotionEngine.swift`，不动 `minimumDistance`/`minimumPeakVelocity`）**：

1. **raw 静止判定**：录制层保存每个加速度包的 3 样本均值（不是单样本，单样本噪声
   约 700–1000 LSB），最近 **0.50 s**（实际跨度 ≥0.44 s、≥8 包）的均值向量围绕
   窗口均值最大偏差 ≤ **300 LSB** 判为 raw 静止。真机静止窗实测约 150–285 LSB，
   运动/转杆是 1000s LSB。
2. **静置尾漂移守卫**：raw 静止窗刚成立时记录当前 capture 速度作为基线；只要
   raw 持续静止且 `|velocity - baseline| ≥ 0.30 m/s`（约 0.5 m/s² × 0.6 s），
   在结算前强制中止异常捕获，原因 `quiet-tail-drift`，转安静重标定/补切。
   只要求“速度漂移量”而不是绝对速度，正常慢速 rep 的匀速coast/顶部平台不会触发；
   合成慢速深蹲与硬拉、10 s 停顿回归均保持 0 次异常中止。
3. **候选阶段纳入跟踪**：异常跟踪窗口从候选阶段（`isCandidateMotion`：已标定、
   未 armed、未 capturing 但 velocity/displacement 非零）开始，`motionStartedAt`
   跨候选→capturing 保留，姿态/速度/位移/静置尾漂移同样覆盖候选；每次 rep
   结算与捕获结束后清空，避免 stale 计时。候选/捕获的异常中止仍走
   `resumeAfterStreamGap()` + 20 s/安静 re-arm 回退。
4. **补切不复产假 rep**：异常捕获中止时 `unarmedRecoveryStart` 用 capture
   promotion 时刻（`captureStartedAt`；候选期异常用中止时刻），不把 18.0 s 回杠
   候选窗当作 10 s 补切窗口；`recoverUnarmedWindow` 仍按 10 s 缓冲 + 反向姿态
   锚定回放。14:26 回放中止后补切窗口只有静止尾，未再产 rep（见回归断言）。
   普通 non-drift 异常（出杠姿态等）保持原 0.5.3 的恢复起点语义，13:26 仍 3 次。
5. **诊断落盘**：`provenance.lastCaptureAbortReason`（可选 string）记录最近一次
   中止原因；与 `captureAbortCount` 一起写入归档。旧档解码 nil。

**14:26 真机 capture 回归**（`bench/data/2026-12-30-precheck/mfx_20261230_142643.json`）：

- 回放约 22.6 s 因 `quiet-tail-drift` 中止回杠捕获（`captureAbortCount ≥ 3`，
  前两次为出杠 `attitude-change`）；
- 恢复 **1 组 3 次**（0.915 / 0.890 / 0.784 m），出杠/回杠不计 rep，无
  `installationWarning`/`attitudeExceeded`；`set.closeReason=inactivity`；
- 合成回归 `testSyntheticRerackQuietDriftDoesNotProduceAnExtraRep`（3 次正常
  深蹲后回杠+19° 静置漂移，不产第 4 次；`quiet-tail-drift` 触发）；
- 既有回归保持：13:26 3 次、10:58 3 次、12-29 混合 18 次（8/4/6）、合成 runaway、
  慢速深蹲/硬拉、组内停 10 s、未武装首 rep 补切、组内姿态超限 warning 全部通过。

### 8. 热身水平误触发收紧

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

## 9. 2026-12-29 16:30:12 capture 回归结果

样本：`bench/data/2026-12-29-mixed-workout/mfx_20261229_163012_capture.json`
（原始文件逐字节复制；详见同目录 SOURCE.md）。

修复后 `MFXReplay --recorded-config` / `MFXRecoveryRegressionTests`：

- 0.5.2（PR #20）从 0 rep 恢复 15 个有效 rep / 3 组（8/4/3）；
  0.5.3 新增异常捕获中止 + 反向姿态锚定后，从 0 rep 恢复 **18 个有效 rep**；
- 自动关组（20 s）得到 **3 个正式组：8 / 4 / 6 次**，建议为
  `squat / squat / deadlift`，全部保持待标注（`exercise = nil`，未最终定动作）；
- 目标 5 组按用户实际顺序（深蹲快、深蹲慢+停 10s、深蹲正常、硬拉快、硬拉慢+停
  10s）的恢复程度：

| 目标组 | 原始活动窗约 | 恢复有效 rep | 原因 |
|---|---|---|---|
| 深蹲 1 快 | 86–94 s | 0 | 窗内重力方向 ~180° 翻转，only `noCompleteCycle`；姿态毁坏，不能可靠出数 |
| 深蹲 2 慢 + 约 10 s 停顿 | 98–128 s | 8（5+3） | 两段相隔 ~16 s < 20 s 关组阈值 → 同组，**未切开**；已恢复完整-ish |
| 深蹲 3 正常 | 149–155 s | 0 | 窗内 ~90° 翻转 + 陀螺尖峰，仅 `tooSmall`/不完整丢弃 |
| 硬拉 1 快 | 196–219 s | 4 | 200–208 s 4 次可测；209 s 后姿态/武装漂移漏切，目标 5–8 次不全 |
| 硬拉 2 慢 + 约 10 s 停顿 | 284–328 s | 6 | 0.5.3 异常捕获中止后补切出 299–305 s 3 次 + 318–326 s 3 次；两段相隔 ~13 s < 20 s → 同组，**未切开**；接近 5–8 次目标 |

因此：**结构上能恢复 3/5 正式组、18 个有效 rep；两组深蹲（快/正常）因传感器/
装夹大幅旋转完全无法可靠测量**。未恢复组不从 raw 伪造 rep；换装夹/重测或
离线人工分析是后续选项。停 10 秒的两组在时间窗上都 < 20 s 自动关组阈值，未被
切成两组。

## 10. 回归与兼容性

- `MFXMotionEngine.swift` **零改动**；`measurementProfileVersion`、
  `measurementConfigID` 的计算字段不变，旧档 `--recorded-config` 仍可回放。
- 现有 `Tools/continuous_regression.py` 9/9 保持通过（12-15b、12-25、12-28
  断流/硬拉基线不变）；新真实 capture 回归见 `MFXRecoveryRegressionTests`。
- 打开就记、20 s 自动关组、15 min/断连收尾、组内零语音、收组报次、事后待标注
  卡片、VL 门/语音默认关均未改。
- 新增可选归档字段：`provenance.installationWarning`、
  `provenance.calibrationRetryCount`、`provenance.captureAbortCount`（0.5.3，
  可选 int）、`provenance.lastCaptureAbortReason`（0.5.4，可选 string）、
  `training.sets[].installationWarning`；旧档解码为 nil。

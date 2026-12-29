# 动作标注流程与自动识别建议（2026-12-29 更新）

目标：**App 只负责录数据，动作由用户事后选。** 训练中不打断；workout 收尾后
（或下次打开 App 时）弹出待标注卡片，逐组列出并按范围选择动作与负荷；也可在
记录页随时标注未标注场次。自动识别只作为建议预填，不再是最终动作；未标注场次
明确标“待标注”，不进入动作维度统计。测量内核 `MFXMotionEngine.swift` 未改。

## 1. 录制时：只记录 + 建议预填

每个自动组在第一次 rep 完成时仍按首个 rep 的方向/位移生成动作建议，但只写入
`exerciseRecognition`（`status=pendingConfirmation`、`needsConfirmation=true`），
**不写最终 `exercise`**：

| 首个 rep 特征 | 建议动作 | 用于记录的分割配置（记入 set.measurementConfiguration） |
|---|---|---|
| 竖直模式；起始运动向下（先下后上），`concentricFirst=false` | `squat` | vertical + continuous=true + concentricFirst=false |
| 竖直模式；起始运动向上（先上后下），`concentricFirst=true` | `deadlift` | vertical + continuous=true + concentricFirst=true |
| 水平模式；净位移/峰值达到动作门限，且竖直引擎同窗活动很小 | `sledPush` | horizontal + continuous=false + concentricFirst=false |

规则细节与 2026-12-29 上一版相同：竖直从波形读第一个 `|v| ≥ 0.04 m/s` 的持续
方向，位移 ≥0.02 m 且持续 ≥0.08 s 且与 `concentricFirst` 一致为中置信，否则低置信；
水平由并行影子水平引擎预判，与主竖直引擎同窗活动互斥（阈值/挂起见
`MFXSessionRecorder` 与测试）。**建议动作只是预填**：录制期间
`training.sets[].exercise` 保持 `nil`，`metadata.exercise` 保持 `nil`，顶层
`metadata.exerciseRecognition` / `provenance.exerciseRecognition` 保存最新建议。

组级与 suggestion 字段（每个 set）：
`exerciseRecognition.exercise / confidence(high|medium|low) /
status(pendingConfirmation|confirmed) / needsConfirmation / basis /
initialDirection(down|up|horizontal) / initialDisplacementM / repDistanceM /
peakVelocityMps / horizontalDominance(可缺) / source(automatic|manualOverride|
postHocCorrection) / recognizedAt / ruleVersion`。旧档缺这些字段解码为 `nil`。

高级设置里的手动动作选择也只是**预填建议**（`source=manualOverride`、
`status=pendingConfirmation`），不会直接成为最终标注。

## 2. 待标注卡片（不打断训练）

- **组关闭（20 秒无新 rep）不弹任何卡片**；收组总结语音照旧只播一次。
- workout 收尾（15 分钟无动作 / 设备断开 / App 终止/后台后新开一场）后，前台
  通过 `lastClosedWorkoutArchiveURL` 弹一张 `ExerciseLabelSheet` 卡片；
  若收尾发生在后台或 App 被杀，**下次打开 App** 扫描磁盘上最新未标注场次弹出。
  App 每次运行对同一场只自动弹一次；卡片取消后仍可在记录页随时点「标注」。
- 记录页每行显示「待标注 / 待标注 · 部分」徽标，并直接有「标注 / 改标注」按钮；
  明细页的「组修正 / 动作」仍可逐组改动作并重算。
- 卡片内容：
  - 顶部汇总本场组数、总次数与标注进度（待标注 / 部分 / 已标注）；
  - **批量选范围**：选择起始组、结束组、动作、负荷 kg，点“应用到第 X–Y 组”
    一次写入该范围（例如 第 1–3 组 = 深蹲、100 kg；第 4–6 组 = 硬拉、140 kg）；
  - **逐组确认**：每组显示组号、次数、起止时间（旧档无 endedAt 用最后一次
    rep 时间兜底）、自动建议（动作、置信度、依据），动作 Picker 已按建议预填，
    负荷输入框已按 `set.loadKg ?? metadata.loadKg` 预填；
  - **一键确认全部建议并保存**：把所有组的预填建议作为选择并提交；
  - **保存标注并按所选动作重算**：保存逐组/范围选择，对发生变化的组执行重放。
- 已标注且未改动的组不会重复重算；部分组失败时卡片保持打开并列出失败原因，
  已成功组落盘，失败组保留原记录；全部已标注后卡片可关闭。

## 3. 标注后的重算 / 重分段与审计

`MFXSessionArchive.applyExerciseLabels(in:labels:)` 批量处理：
1. 每个 label 有 `setID`、所选动作 key、可选 `loadKg`；
2. 按动作族用保存的 raw 重放（复用同一份重放结果缓存），截取与该组原时间窗
   重叠的新 rep；
3. 用同一训练跟踪器按新配置重建该组（重算 MCV/推进/质量门/分段时间，仍按
   20 秒自动关组语义），把该组 rep 替换为新的重算结果；其余组保持原测量；
   最终按组序/rep 序**重排全部 rep 编号**，平铺 reps 与 CSV 同步重建；
4. 每个成功修改的组追加一条 `training.boundaryRevisions`，
   `kind=exerciseChange`，`beforeSets` 是修改前完整组树，并记录
   `previousExercise/newExercise`、`previousRecognition/newRecognition`、
   `previousMeasurementConfigID/newMeasurementConfigID`；
5. 该组 `exercise` 写入选定动作、`loadKg` 写入选定负荷，
   `exerciseRecognition` 改为 `source=postHocCorrection`、
   `status=confirmed`、`confidence=high`、`needsConfirmation=false`；
6. 顶层 `metadata`：只有全部组都已标注时 `metadata.exercise` 才写最后一组动作
   （混合动作以组级 `exercise` 为准）；`metadata.exerciseRecognition`/
   `provenance.exerciseRecognition` 跟随最后一组；`workout.exerciseLabeledAt`
   仅在全部组已标注时写入；
7. **raw 数组逐字节不变**。只有至少一组成功才写 JSON/CSV；所有组失败则文件
   不动，卡片提示失败组“保留原记录”。

重放失败（新动作在该时间窗识别不出 rep、配置未知、raw/配置不可用、组内无有效
原始 rep 时间窗等）：**该组保留原记录**（未标注则仍为待标注，已标注则保留原有
最终动作与 reps），失败原因通过 `MFXExerciseLabelingResult.failed` 返回并在卡片
提示；不影响同批其他组成功落盘。旧档缺少 `provenance.measurementConfig` 无法
重放重算；纯 capture（无 rep/组结构）仍只保留 raw，可离线重放，不在卡片里标注。

`confirmSetExercise`（历史逐组「确认当前动作」）：若该组已有最终动作则只追加
`kind=exerciseConfirm` 审计；若仍是建议/未标注则走同一 `applyExerciseLabels`
重放流程，成功后以 `exerciseChange` 审计落盘。

## 4. 配置组合与 configID 影响

自动识别不改内核，只改录制层已有开关组合；每组开始前是
`vertical + continuousRepsEnabled=true + concentricFirstAllowed=true`
双方向识别配置，首个 rep 完成后按建议族切换：

| 建议/标注动作族 | 录制配置 | 说明 |
|---|---|---|
| 深蹲族（squat/bench/press/CMJ/MJ/other） | vertical + continuous=true + concentricFirst=false | 既有标准深蹲自动记录配置 |
| 硬拉族（deadlift/highPull/highClean/highSnatch/barbellRow/pullUp） | vertical + continuous=true + concentricFirst=true | 既有硬拉配置 |
| 水平族（sledPush/sledPushShuttle/shuttle6m） | horizontal + continuous=false + concentricFirst=false | 既有水平 v1 配置 |

每组开始前回双方向识别配置，组间 configID 随动作族变化；组内不切配置。
标注/改类型时用新族配置重放，`newMeasurementConfigID` 写入审计；混合 workout
以每组 `measurementConfiguration` 为准，顶层 provenance 跟随最后一组。该组合
变化不会让 VL 获得合格身份：自动竖直组仍因 `continuousRepsEnabled` /
`concentricFirst` / 练习动作检查 fail-closed（`unsupportedConfiguration` /
`unsupportedExercise`），水平组 `unsupportedMode`；VL 语音默认关闭（仅
`-mfx-enable-vl-voice` 验证期内部试用）。组内零语音、20 秒关组总结、15 分钟
收尾、20 秒自动关组等既有行为不变。

## 5. 未标注与动作维度统计

- `set.exercise` 只有在用户标注/确认后才非空；自动建议留在
  `exerciseRecognition.exercise`。
- `MFXTrainingWorkout.exerciseLabelingStatus`：`unlabeled`（0 组已标注）、
  `partiallyLabeled`（部分）、`labeled`（全部）；`isFullyLabeled` 等价 labeled。
- `metadata.exercise` 仅在全部组已标注时写最后一组动作；未标注/部分标注场次的
  `metadata.exercise` 为 `nil`。**任何按动作维度的统计只能使用组级已确认
  `exercise`（`isExerciseLabeled=true`）；未标注场次明确排除，不进入动作维度
  统计**，只作为原始/待标注记录展示。旧档 `exercise` 若非空且无
  `exerciseRecognition`（早期手动选择）视为已标注历史记录；有
  `pendingConfirmation` 的旧自动识别记录视为待标注。
- 同族内器械不可靠区分：`bench/press/cmj/mj/other` 只会被建议为 squat，
  `barbellRow/highPull/highClean/highSnatch/pullUp` 建议为 deadlift，
  `sledPushShuttle/shuttle6m` 建议为 sledPush；用户可在卡片里按实际选择改动作，
  不以建议覆盖事实。

## 6. 真机验证清单

1. **训练中不打断**：做一组深蹲 5 次，等 20 秒；确认只播组总结、不弹卡片；
   组面板显示“建议 深蹲 · 待标注 · 中置信”，记录里该次仍未有最终动作。
2. **收尾卡片**：不再动作等 workout 收尾（或断开/后台后再开）；确认前台收尾
   或下次打开 App 时弹出「标注动作」卡片，组列表有组号、次数、时间、
   自动建议预填；记录页该场显示「待标注」。
3. **批量范围归类**：在一场多组训练上，卡片选第 1–3 组=深蹲/100 kg，点应用；
   第 4–6 组=硬拉/140 kg，点应用；保存后各组 `exercise`、`loadKg` 与
   `exerciseRecognition=confirmed/postHocCorrection` 正确；组级动作不同。
4. **一键确认全部建议**：新录一场不手动改动作，点「一键确认全部建议并保存」，
   确认全部组按建议重放成功、变为已标注；失败组应保留原记录并出现红色提示。
5. **失败保留**：对竖直数据的一组选择水平动作并保存，确认该组失败提示、原
   reps/raw 不变；同场其他组仍可成功。
6. **历史改类型**：记录页任一场「标注」或明细「组修正 / 动作」改某组动作，
   重放后检查次数/速度/时间/rep 编号、`boundaryRevisions` 中
   `beforeSets` 与旧/新动作/configID，raw 文件逐字节不变。
7. **组间换动作**：同一 workout 深蹲组结束后做硬拉组，第二组建议应变为硬拉
   （仍待标注）；卡片分别按范围标注后两组动作各自正确。
8. **VL/语音**：确认组内仍不播报 VL 建议（默认关且门 fail-closed），收组
   次数总结语音正常，静音键行为不变。
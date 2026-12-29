# 自动动作识别（2026-12-29）

目标：App 打开、设备连接后不再要求先选动作，直接做；App 用首个完整 rep
的**起始运动方向/位移特征**判断动作族，用对应既有分割配置记录，并把识别
依据、置信度和“待确认”状态写入存档。测量内核 `MFXMotionEngine.swift` 未改，
只由录制层选择已有的 `motionMode` / `continuousRepsEnabled` /
`concentricFirstAllowed` 开关。

## 1. 识别规则（逐组）

每个自动组在第一次 rep 完成时识别；组一旦打开，其动作类型与该组配置冻结，
直到组结束。20 秒无新 rep 自动关组后回到“待识别”状态；同一 workout 的下一组
重新识别。

| 首个 rep 特征 | 识别结果（最可能） | 组分割配置（记入 set.measurementConfiguration） |
|---|---|---|
| 竖直模式；起始运动向下（先下后上），`concentricFirst=false` | `squat` | `motionMode=vertical`, `continuousRepsEnabled=true`, `concentricFirstAllowed=false` |
| 竖直模式；起始运动向上（先上后下），`concentricFirst=true` | `deadlift` | `motionMode=vertical`, `continuousRepsEnabled=true`, `concentricFirstAllowed=true` |
| 水平模式；净位移/峰值达到原有动作门限，且竖直引擎同窗速度很小 | `sledPush` | `motionMode=horizontal`, `continuousRepsEnabled=false`, `concentricFirstAllowed=false` |

### 竖直：方向怎么读

从引擎 `MFXRepRecord.waveform` 读取带符号速度（+向上/向心）：找第一个
`|v| ≥ 0.04 m/s` 的持续运动，取符号决定方向；累加同方向位移直到第一次反向。
起方向位移 ≥ 0.02 m 且持续 ≥ 0.08 s 才认为方向“清晰”。与引擎的
`concentricFirst` 标记一致时置信度 `medium`；特征太弱、缺失或与标记冲突时为
`low`。从波形取不到方向时退回 `concentricFirst`（并记 low）。

识别始终是“最可能族”而不是确定的具体器械动作，因此自动结果一律
`status=pendingConfirmation`、`needsConfirmation=true`；只有人工在历史里确认
或改类型后才变为 `confirmed`（`confidence=high`）。

### 水平：影子引擎预判，不靠人切方向

录制层并行喂一个只跑 `motionMode=.horizontal` 的影子引擎（不改内核代码）。
竖直引擎照常运行。影子引擎报出 rep 时：

1. 若同一时间窗内竖直引擎已捕获/刚产出 rep，或主引擎窗内最大 |v| 达到
   `max(0.25 m/s, 0.5 × 影子峰值)`，判为竖直动作，丢弃影子候选；
2. 竖直速度在 0.15 m/s 到上述阈值之间时先挂起 0.6 s（等竖直引擎结算），
   竖直引擎产出则竖直胜出，否则按水平记录并记低置信；
3. 竖直速度 < 0.15 m/s 且无竖直活动时接受为水平；此时主引擎切换到水平配置，
   用影子引擎已经算出的那一 rep 作为本组首个 rep。之后主引擎直接以水平模式
   接收数据，影子引擎停喂。

组关闭后主引擎回到竖直、影子引擎重新校准，下一组重新识别。影子引擎只做
观察，不改变竖直引擎的输入/更新顺序；真实竖直采集不会被水平影子误标
（测试 `testShadowEngineDoesNotMislabelSquatAsHorizontal`）。

## 2. 归档字段

- 每个 set：`exercise`（该组动作 key）+ `exerciseRecognition`（对象）：
  `exercise`、`confidence`（`high|medium|low`）、`status`
  （`pendingConfirmation|confirmed`）、`needsConfirmation`、`basis`（可读依据）、
  `initialDirection`（`down|up|horizontal`）、`initialDisplacementM`、
  `repDistanceM`、`peakVelocityMps`、`horizontalDominance`（可缺）、`source`
  （`automatic|manualOverride|postHocCorrection`）、`recognizedAt`、`ruleVersion`。
- 顶层 `metadata.exercise` / `metadata.exerciseRecognition`：最新一组的动作与识别；
  `provenance.exerciseRecognition` 同快照。混合动作 workout 以 `training.sets[]`
  的组级 `exercise` / `exerciseRecognition` 为准。
- 旧档缺这些字段解码为 `nil`，不反推。

## 3. 配置组合与 configID 影响

识别不改测量内核，但会改变生效的既有开关组合，因此 `measurementConfigID`
会变化：

| 状态 | 开关组合 | 说明 |
|---|---|---|
| 自动模式下每组开始前（待识别） | vertical + continuous=true + concentricFirst=true | 双方向识别配置；竖直上升/下降 rep 都能进入候选 |
| 识别为深蹲族 | vertical + continuous=true + concentricFirst=false | 即既有“自动模式标准深蹲”记录配置 |
| 识别为硬拉族 | vertical + continuous=true + concentricFirst=true | 即既有硬拉配置（向心优先 + 连续组） |
| 识别为水平族 | horizontal + continuous=false + concentricFirst=false | 即既有水平 v1 配置 |
| 高级手动指定 | 按上表对应族的配置 | 关闭该组起的自动识别，直到改回“自动识别” |

细节：每组的首个 rep 是在双方向识别配置下被捕获的；完成后才按识别结果切换
配置并打开该组，`set.measurementConfiguration`/`measurementConfigID` 记录的是该族
配置。对向下先行的深蹲 rep，双方向配置与深蹲配置的检测路径相同（只差“允许
纯上升单独成 rep”的分支），完成 rep 的指标不变。每组开始前会恢复双方向配置，
所以**组与组之间的 configID 会随动作族变化**；同一组内不再切换，避免把配置
变化混进组内质量门。VL 门仍按既有规则 fail-closed：

- 自动深蹲/硬拉组因 `continuousRepsEnabled=true`（或 `concentricFirst=true`）保留
  `unsupportedConfiguration`，VL 值不播报/不显示为合格结果；
- 水平组触发 `unsupportedMode`，不开放 VL；
- VL 两类语音默认仍关闭（仅 `-mfx-enable-vl-voice` 验证期内部试用）。

## 4. 历史改动作类型：按新类型重算/重分段

记录明细 →「组修正 / 动作」→ 某组「动作类型」菜单选新类型，确认后：

1. 用该 JSON 里 `provenance.measurementConfig` 作为原始测量基底（缺则 fail
   closed，不改文件），叠加新动作族的配置；
2. 用 `MFXSessionRecorder`/`MFXMotionEngine` 重放保存的全部 `raw` 包，
   取与本组原时间窗（前后各 1 s 容差）重叠的新 rep；
3. 用同一训练跟踪器按新配置重建本组（重算 MCV/推进/质量门/分段时间；
   仍为 20 s 自动关组语义），替换本组 rep 并按组序/rep 序**重排全部 rep 编号**；
4. 未改的组保持原有测量；`raw` 数组逐字节不变；
5. 在 `training.boundaryRevisions` 追加 `kind=exerciseChange`：
   `beforeSets` 保存修改前完整组树，并记录 `previousExercise/newExercise`、
   `previousRecognition/newRecognition`、`previousMeasurementConfigID/newMeasurementConfigID`；
6. 更新该组 `exercise`、`exerciseRecognition`（`source=postHocCorrection`、
   `status=confirmed`、`confidence=high`），重建平铺 reps 和 CSV；顶层
   `metadata` / `provenance` 跟随最后一组；其余组各自的 `measurementConfiguration`
   仍是它们被测量时的配置。

若新类型在该时间窗重放不出 rep，抛出 `noRepsForExercise` 且**原文件不动**，
raw 继续保留。旧档缺 `provenance.measurementConfig` 或者无 `training` 树的记录
不能做类型重算（提示配置未知/无组结构）；纯 capture（没有 rep/训练树）仍只保留
原始包，可离线重放，不在历史里直接改类型。

「确认当前动作」不改 rep、不重放；它把该组标记 `confirmed/high`，并追加
`kind=exerciseConfirm` 审计。

## 5. 其他现有动作键的归类与证据边界

自动规则只能分三个方向族；同族内不同器械无法只靠单 IMU 可靠区分，自动结果
保留待确认，并可在历史里改：

| 现有动作键 | 自动归类（最可能） | 说明 |
|---|---|---|
| `squat` | `squat` | 标准深蹲；默认自动识别目标 |
| `deadlift` | `deadlift` | 向心优先 + 连续组 |
| `sledPush` | `sledPush` | 水平单向推 |
| `bench`、`press`、`cmj`、`mj`、`other` | `squat`（待确认） | 竖直向下先行族；与深蹲的信号形态重叠，不能可靠区分 |
| `barbellRow`、`highPull`、`highClean`、`highSnatch`、`pullUp` | `deadlift`（待确认） | 竖直向上先行族；与硬拉重叠 |
| `sledPushShuttle`、`shuttle6m` | `sledPush`（待确认） | 水平工具只认单向；折返切分 v1 未实现，不能主张可靠区分 |

`MFXExerciseProfile` 为历史重放提供对应族配置：没有可靠识别的动作键在重放时
沿用其最接近方向族的既有开关（见上表分组），并在组识别里保持
`source=manualOverride`/`postHocCorrection` 的高置信标记仅代表“用户确认”，
不代表传感器能自动区分。

## 6. 不变的行为

- 组内零语音；20 秒无新动作自动关组并写档成功后只播一次“第 N 组，已记录 X 次”；
  15 分钟无动作/设备断开/退后台自动收尾；手动组边界仍为高级设置默认关。
- VL 运行门与两类 VL 语音默认关闭不变；识别结果不是精度/疲劳证明。
- `continuousRepsEnabled=true` / `concentricFirstAllowed=true` 仍只用于记录，
  不改变 `docs/L1-BASELINE.md` 的默认开发基线结论。

## 7. 真机验证清单

1. 打开 App（不选动作、不看“本场信息”的动作栏）→ 连接传感器 → 等静置
   标定/武装 → 做一组 5 次标准深蹲；确认训练页显示“动作 深蹲 · 待确认 · 中置信”，
   20 s 后只播一次组总结，记录明细显示动作/依据。
2. 组间换动作：同一次打开不重启，休息后做一组硬拉 5 次；确认同一 workout 内
   第二组动作为“硬拉”、组号继续增加，而第一组仍是深蹲。
3. 体感水平单向推（传感器固定不转）做一组；确认自动出现“阻力撬·直推 ·
   待确认”（无人工切竖直/水平），且在训练页/历史明细标水平 Beta；若 20 s 内
   没有自动出现，记录该组 raw 的包和体感结果用于复核（不要把锁定屏幕状态当正常流程）。
4. 历史改动作：在记录明细某组「动作类型」把误识别类型改成实际类型 → 确认
   重算；检查次数/速度/时间是否按新类型重分段、是否出现 `exerciseChange`
   审计、raw 文件是否未变；若新类型重放不出 rep，应看到“已取消修改；raw 仍保留”
   且原记录不变。
5. 低置信/不确定：故意做一次不完整的半程动作或模糊方向；确认仍先按最可能
   类型记录并标待确认，不丢 raw，可在历史确认或改类型。
6. VL：确认自动模式下组内仍不播报 VL 建议（默认关且门 fail-closed），
   20 s 组总结语音仍正常。

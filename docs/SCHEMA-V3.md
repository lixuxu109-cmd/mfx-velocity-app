# 会话存档 schema 3

> `MFXSessionArchive.jsonSchemaVersion = 3`（本提交）。写入器与历史读取器在
> `Sources/MFXCore/Session/MFXSessionArchive.swift`；训练上下文和 provenance
> 的结构在 `Sources/MFXCore/Models/MFXSessionMetadata.swift`。
> 指标定义见 [METRIC-CONTRACT.md](METRIC-CONTRACT.md)。

## 1. 有 rep 的会话 JSON（`mfx_yyyyMMdd_HHmmss.json`）

| 字段 | 类型 | schema 3 说明 |
|---|---|---|
| `schema` | Int | 3 |
| `device` | String | 设备名（未知为 `"unknown"`） |
| `motionMode` | String? | `"vertical"` / `"horizontal"`；schema ≤2 缺省按 `vertical` |
| `startedAt` | String | ISO 8601 |
| `savedAt` | String | ISO 8601 |
| `metadata` | `MFXSessionMetadata?` | App 写入时为对象（字段可为空）；直接调 `save` 不传时为缺省 |
| `provenance` | `MFXSessionProvenance?` | 测量系统/引擎/标定状态；App 每次写档都带 |
| `training` | `MFXTrainingWorkout?` | 1B 起的 workout → set → rep 树；旧档缺失为 `nil`，见 §1.2 |
| `reps` | `[Rep]` | 每组的基础字段 + 波形 + 新指标 |
| `raw` | `[RawPacket]` | EA03/EA04 原始包（`t,arrival,kind,counter,hex`） |

`metadata`（全部可选）：

```json
{
  "athlete": "A-01",
  "exercise": "back-squat",
  "loadKg": 102.5,
  "setIndex": 3,
  "repsTarget": 5,
  "notes": "belt"
}
```

`provenance`：

| 字段 | 来源/说明 |
|---|---|
| `appVersion` | `Bundle.main` `CFBundleShortVersionString`，缺失回退 `"1.0"` |
| `appBuild` | `CFBundleVersion`，缺失回退 `"0"` |
| `appCommit` | 可选（当前从 `MFXAppCommit`/`GitCommit` 信息字典取，缺省 nil） |
| `deviceModel` / `deviceFirmware` / `deviceSerial` | 0x180A 的 2A24 / 2A26 / 2A25；可缺 |
| `travelScale` | `engine.scale`（写入时的行程标定） |
| `motionMode` | 引擎模式 rawValue |
| `gyroscopeEnabled` / `gyroscopeScale` / `gyroscopeAxisSigns` | 引擎陀螺仪状态、标度、轴符号 |
| `settleQuietTime` / `armingQuietTime` | 引擎门限 |
| `continuousRepsEnabled` / `concentricFirstAllowed` | 引擎开关（约定名；见 §4 的合并说明） |
| `recordedAt` | 本次写档时的 UTC ISO 8601 |
| `measurementConfig` | **完整生效测量配置快照**（1A 起；旧档缺失为 `nil`，配置未知）。见 §1.1 |

每个 `reps[i]` 在既有字段（`index,start,end,peakVelocity,meanVelocity,distance,
duration,descentDriveCycles,samples:[{t,v,a}]`）上新增 **可选** 字段：

| 字段 | 类型 | 含义 / 旧文件回退 |
|---|---|---|
| `meanPropulsiveVelocity` | Double? | MPV（m/s）；缺失/旧文件按 `meanVelocity` |
| `propulsiveTime` | Double? | 推进段时间（s）；缺失按 `0` |
| `concentricFirst` | Bool? | 向心优先 rep；缺失按 `false` |

### 1.1 `provenance.measurementConfig`（配置身份）

1A 起新写的 session 与 capture 都带这个对象。**它是配置身份的判据**；上面那批
旧的平铺字段继续保留，只用于旧读取器和兼容展示，不能单独重建/声明配置 ID。

```json
{
  "schema": 1,
  "measurementProfileID": "mfx.motion-engine.v1.vertical",
  "configID": "64位小写SHA-256 hex",
  "motionMode": "vertical",
  "travelScale": 1.0,
  "gyroscopeEnabled": true,
  "gyroscopeScale": 0.05825,
  "gyroscopeAxisSigns": [1, 1, 1],
  "accelerometerAxisGains": [1.1143, 1, 1],
  "gyroscopeBiasLSB": [26.18, -2.32, -0.52],
  "gyroscopeCalibrationSource": "offline-fit",
  "gyroscopeCalibrationResidualDegrees": 0.29,
  "gyroscopeCalibrationAngleDegrees": 94.76,
  "gyroscopeCalibratedAt": "2026-12-27T14:46:00Z",
  "gyroscopeCalibrationSampleCount": 180,
  "quietThreshold": 800,
  "triggerThreshold": 3000,
  "velocityTrigger": 0.08,
  "gravityTimeConstant": 0.5,
  "calibrationDuration": 1.2,
  "armingQuietTime": 0.6,
  "gravityUpdateDelay": 0.15,
  "settleQuietTime": 1.2,
  "continuousRepsEnabled": false,
  "rolloverConfirmTime": 0.1,
  "concentricFirstAllowed": false,
  "candidateQuietTimeout": 0.3,
  "biasTimeConstant": 1.0,
  "gyroscopeBiasTimeConstant": 10.0,
  "gyroscopeStillGate": 60,
  "smoothingTimeConstant": 0.01,
  "maximumRepDuration": 6.0,
  "mergeVelocityGate": 0.3,
  "minimumRepSamples": 10,
  "minimumDistance": 0.08,
  "minimumPeakVelocity": 0.12,
  "rolloverMinimumDistance": 0.30,
  "rolloverQuietTopTime": 0.20,
  "rolloverQuietTopVelocityFraction": 0.7,
  "reversalSplit": false,
  "plausibleGravityMinimum": 3000,
  "plausibleGravityMaximum": 20000,
  "gravityConstant": 9.80665,
  "horizontalAxisLearnWindow": 0.30,
  "horizontalAxisLearnTimeout": 0.60,
  "horizontalAxisLearnMinimum": 160
}
```

- `configID` 对该对象除自身外的**全部存储字段**做 SHA-256：包括生效标定参数、
  标定描述（来源/残差/时间等）、模式和每个引擎调参字段。任一实际值或算法
  profile 改变，ID 改变；只改 UI/`appVersion`/`appBuild` 不改变 ID。
- `measurementProfileID` = 引擎测量算法版本 + 模式（当前
  `mfx.motion-engine.v1.vertical` / `.horizontal`）。测量语义改变时递增
  `MFXMotionEngine.measurementProfileVersion`；旧版本 profile 的配置不能拿
  当前引擎冒充可复现。
- 旧档（schema 3 但在 1A 前写）没有这个对象：读作 `nil`，`configID` 为空。
  **不得用 `appVersion/appBuild` 或旧的平铺字段补算一个 ID。**
- 可随时用 `isConfigIDConsistent` 核对 `configID` 与内容是否一致；回放应用配置前
  会校验，不一致时拒绝。回放器 `MFXReplay --recorded-config` 只接受这个对象，
  旧档会报错退出，不退回默认值。
- session 与 capture-only 文件都写该对象；CSV 的既有 6 列不变，新字段只在 JSON。

### 1.2 `training`：workout → set → rep（1B）

1B 起新写的 session 与 capture-only 文件可在顶层带 `training`（与 `provenance`
并列）。旧档没有就是 `nil`，不能把旧的平铺 reps 猜成组边界。CSV 六列不变；
`reps[].index` 仍是训练页/旧读取器的序号，`training.sets[].reps[].repIndex`
指向同一条平铺 rep。

```json
{
  "schema": 1,
  "id": "workout UUID",
  "startedAt": "2026-12-28T09:00:00.000Z",
  "endedAt": "2026-12-28T09:30:00.000Z",
  "boundaryMode": "automatic",
  "autoSetGapSeconds": 20,
  "autoWorkoutEndGapSeconds": 900,
  "exerciseLabeledAt": "2026-12-28T09:31:00.000Z",
  "boundaryRevisions": [],
  "sets": [{
    "id": "set UUID",
    "workoutID": "workout UUID",
    "setIndex": 1,
    "startedAt": "2026-12-28T09:00:10.000Z",
    "endedAt": "2026-12-28T09:01:10.000Z",
    "boundarySource": "automatic",
    "closeReason": "inactivity",
    "closedAt": "2026-12-28T09:01:30.000Z",
    "autoCloseGapSeconds": 20,
    "exercise": "squat",
    "loadKg": 100,
    "exerciseRecognition": {
      "exercise": "squat",
      "confidence": "medium",
      "status": "confirmed",
      "needsConfirmation": false,
      "basis": "用户事后标注为 squat；按所选动作配置重放 raw 重算/重分段",
      "initialDirection": "down",
      "initialDisplacementM": -0.790,
      "repDistanceM": 0.708,
      "peakVelocityMps": 0.93,
      "source": "postHocCorrection",
      "recognizedAt": "2026-12-28T09:31:00.000Z",
      "ruleVersion": 1
    },
    "targetReps": 5,
    "policy": {
      "thresholdPercent": 20,
      "nearThresholdMarginPercent": 5,
      "maxAttitudeChangeDegrees": 10
    },
    "measurementConfigID": "64位 hex 或旧档 null",
    "measurementConfiguration": {"...": "1A 快照，可缺"},
    "streamGapCountAtStart": 0,
    "attitudeBaseline": [0, 0, 1],
    "gateReasons": [],
    "reps": [{
      "repIndex": 1,
      "completedAt": "2026-12-28T09:00:20.000Z",
      "mcv": 1.0,
      "baselineMCV": null,
      "baselineRepIndex": null,
      "velocityLossPercent": null,
      "isNewBest": false,
      "voiceEligible": true,
      "qualityReasons": [],
      "attitudeChangeDegrees": 0.2
    }],
    "bestValidMCV": 1.0,
    "bestValidRepIndex": 1,
    "nearThresholdAnnounced": false,
    "endSetSuggested": false
  }]
}
```

- **自动边界（默认）**：App 打开且设备连接后无需按开始/结束；首个有效 rep 自动开
  workout 和组。**20 秒无新 rep** 自动关组（`closeReason=inactivity`）；**15 分钟**
  无动作、设备断开、App 进后台/终止自动收尾 workout；下一动作开新 workout。
  组关闭时 `endedAt` 取该组最后一次 rep 的完成时间（休息计时从那时起算），
  `closedAt` 是检测到超时的时刻。`setIndex` 自动按可见顺序编号。达到 `targetReps`
  或 VL 阈值不结束组；时间阈值才会结束。单次组允许。热身/误触发只能事后修正。
- **高级手动模式**：`boundaryMode=manual` 时才用显式开始/结束；
  UI 默认不显示开始/结束按钮，高级设置里可切换，只影响之后新的 workout。
- **自动动作识别只是建议（2026-12-29 起）**：每个自动组的首个 rep 按方向/位移
  生成建议写入 `exerciseRecognition`（`status=pendingConfirmation`、
  `needsConfirmation=true`，`source=automatic/manualOverride`）。**标注前**
  set 的最终 `exercise` 为空、`metadata.exercise` 为空；`loadKg` 可选；
  顶层 `metadata.exerciseRecognition` 与 `provenance.exerciseRecognition` 保存
  最新建议。用户通过待标注卡片/记录页完成后，组级 `exercise`、`loadKg`、
  `exerciseRecognition` 改为 `status=confirmed`、`needsConfirmation=false`、
  `confidence=high`、`source=postHocCorrection`。`workout.exerciseLabeledAt`
  仅在全部组已标注时写入；`metadata.exercise` 也仅在全部标注后写最后一组
  动作；混合动作 workout 以组级字段为准。未标注/部分标注场次不进动作维度统计。
  规则、族映射与 configID 影响见
  [AUTO-EXERCISE-RECOGNITION.md](AUTO-EXERCISE-RECOGNITION.md)。
- **标定与姿态质量（2026-12-29 / 2026-12-30）**：`provenance.installationWarning`
  （可选 string）与 `provenance.calibrationRetryCount`（可选 int）记录滚动重标定
  次数与姿态/装夹大幅变化提示；0.5.3 新增 `provenance.captureAbortCount`
  （可选 int，异常捕获强制中止次数），0.5.4 新增
  `provenance.lastCaptureAbortReason`（可选 string，最近一次中止原因）；set 级可选
  `installationWarning` 记录
  组内 rep 相对组前稳定基线超过质量门限（默认 10°）的变化；旧档解码 nil。
  `armingState` 为录制期 UI 状态，不写档。测量内核、
  `measurementProfileVersion`、`measurementConfigID` 计算字段未变。详见
  [CALIBRATION-RECOVERY.md](CALIBRATION-RECOVERY.md)。
- **VL**：`velocityLossPercent = (baselineMCV − mcv) / baselineMCV × 100`，
  基线是本组**此前**最好的通过门限的 MCV；首个有效 rep 为 `null`。负值是新高
  （显示为“较此前最好 +x%”），不触发阈值。门限默认 20%，可在「本场信息」配
  （1–100，只影响之后新开的组）。
- **质量门 fail-closed**：组开始冻结 `measurementConfiguration`、姿态基线和
  `streamGapCountAtStart`。以下情况使该组进入暂停：`missingCalibration`、
  `unknownConfiguration`、`unsupportedExercise`、`unsupportedMode`、
  `unsupportedConfiguration`、`invalidMeasurement`、`streamGap`、
  `attitudeReferenceUnavailable`、`attitudeExceeded`、`configurationChanged`。
  首个失败原因写入 `gateReasons` 与该 rep；之后该组每个 rep 的
  `qualityReasons` 都带 `setAdviceSuspended`，且 `voiceEligible=false`。
  门限失败后基线冻结、之后不再播报 `接近阈值` / `建议结束本组`；本组不自动恢复，
  只能显式结束并开下一组。
- **组内零语音**：没有逐 rep 的「本次完成」。`nearThresholdAnnounced` 与
  `endSetSuggested` 各只从 false 变为 true 一次（各自每组最多一次）；VL 语音仍默认关。
  自动关组并且归档写入成功后，才播报一次“第N组，已记录X次”（`setSummary`）；
  保存失败不播报；新的 rep 已经出现或后台恢复不补报。不读实时瞬时速度。静音只影响
  App 播声音量，不改变这些状态。
- **人工修正与审计**：历史详情可对自动 workout 合并相邻组、在 rep 边界拆分、
  删除整组、剔除单个 rep，或确认/修改某组动作类型。改动作类型用保存的 raw 按
  新类型配置重放并重算/重分段该组（其余组保持原测量，rep 编号重排）；raw 不删。
  待标注卡片的批量 `applyExerciseLabels` 对每个成功组做同样重算，并逐组追加
  `exerciseChange` 审计；重放失败的组保留原记录并通过结果返回提示，不影响
  其他组落盘。
  修正只改训练层；top-level `reps`/CSV 按当前可见组重建
  （用于显示/导出），raw 包不删。每次修正把修正前的完整组树追加到
  `boundaryRevisions[].beforeSets`，含 `sequence/at/kind/note`；动作修正另写
  `previousExercise/newExercise/previousRecognition/newRecognition/
  previousMeasurementConfigID/newMeasurementConfigID`，`kind=exerciseChange`
  或 `exerciseConfirm`；`boundarySource` 标 `corrected`。重放不出 rep 时取消并
  不改文件。当前实现不允许清空整个训练或组内最后一条 rep；单次组保留。
- `mcv` 在水平等不产生 MCV 的路径可为 `null`；当前运行质量门只给**标准深蹲
  竖直模式**通过，其余动作仍记录/显示事实，但不开放 VL 语音建议。
- **验证门**：按既定顺序，`接近阈值`/`建议结束本组` 的 VL 语音仍要等薄验证
  判定后才正式开放；`MFXVLVoiceRelease.isVLAdviceVoiceEnabled` 默认关闭，仅
  `-mfx-enable-vl-voice` 启动参数用于验证期内部试用。收组次数总结（`setSummary`）
  不受这个证据门影响。
- 1A 的 `configID` 仍在 provenance；1B 的每个 set 也保留开始时的
  `measurementConfigID`/快照，因此同一场 workout 跨组换配置时仍能按组追溯。
  配置在组**内**变化会被质量门记为 `configurationChanged`，不会悄悄换基线。

## 2. capture-only JSON（`mfx_yyyyMMdd_HHmmss_capture.json`）

没有 rep 的会话仍然写原始包侧车，schema 3 同样自描述；1B 起它也可以带与
§1.2 相同的 `training`（进行中的组、尚未有 rep 时的门限/目标信息），旧档缺省。

```json
{
  "schema": 3,
  "kind": "capture",
  "device": "MFX-S-004666",
  "motionMode": "vertical",
  "startedAt": "2026-12-23T12:00:00Z",
  "savedAt": "2026-12-23T12:00:05Z",
  "metadata": {"athlete": "A-01"},
  "provenance": {"appVersion": "0.4.0", "appBuild": "3", "...": "..."},
  "packetCount": 123,
  "raw": []
}
```

`CaptureFile` 解码结构保留原字段，新增的 `metadata`/`provenance` 与
`motionMode` 一样是可选的；`CaptureHeader`/`DeviceHeader` 等只读摘要的
解码结构未被破坏。

## 3. CSV 不变

```text
rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s
```

- `csvHeader` 与 `historyCSVHeader`（合并导出）列**完全没有改**；新指标只在
  JSON。
- 历史只读 `csvURL` 的会话仍由 6 列重建 `RepSummary`；被重建出来的 rep
  的 `meanPropulsiveVelocity == meanVelocity`、`propulsiveTime == 0`、
  `concentricFirst == false`（默认回退，不代表曾测量过推进段）。
- JSON 有新字段时 `reps(for:)` 会读回它们；schema 1/2 的旧文件按上表回退。

## 4. 兼容性与写入器

- **schema 2 → 3**：`metadata`、`provenance` 为顶层可选，rep 的三个新字段
  为可选。旧 schema 2 JSON 没有这些键也能被 `JSONDecoder` 解码；缺失值
  按 §1 回退。`archivedSessions(in:)`、`reps(for:)`、`motionMode(for:)`、
  `deviceName(for:)` 不因缺字段失败。另提供 `metadata(for:)` /
  `provenance(for:)`，对旧文件返回 `nil`。
- **schema 1**：更早的侧车只有 reps（无 `raw`、`motionMode`、metadata、
  provenance）。历史列表和 rep 摘要通过 `SessionRepsFile`（只解码 `reps`）
  仍可读，但完整 raw 回放不可用；不要把缺 `raw` 的 schema 1 当 schema 2。
- **旧读取器读 schema 3**：Swift `Codable` 的 `JSONDecoder` 默认忽略未知
  键，schema 3 的新键不会破坏只认识旧字段的读取器；新增字段全部可选，不会
  把旧读取器需要的字段从文件里拿掉。
- **写入**：`MFXSessionArchive.save(...)` / `saveCapture(...)` 追加
  `metadata: MFXSessionMetadata? = nil, provenance: MFXSessionProvenance? = nil`，
  默认 nil，旧调用/测试不受影响；`captureData(...)` / `sessionFile(...)` 同。
  Recorder 每次写档（含 capture）都带当前 `metadata` 与按当前引擎/标定
  现场构造的 `provenance`；标定后立即重写，`travelScale` 与缩放后的 rep
  同步。
- **1A 兼容**：`measurementConfig` 是 `MFXSessionProvenance` 的可选字段；
  旧 schema 1/2/3 或没有该字段的 capture 仍按原规则解码，读取结果为 `nil`。
  存在旧平铺字段但没有 `measurementConfig` 仍是“配置未知”，不能算已知配置。
- **合并约定**：engine 的 `continuousRepsEnabled` /
  `concentricFirstAllowed` 属性与这里的约定名一致；provenance 从 engine
  当前值读取（旧引擎缺这两个属性时按 true/false 默认值兜底）。App 版本
  `project.yml` 当前 0.3.0/build 2，版本号由构建配置和 `Bundle.main` 决定，
  归档里以实际读到的为准。

## 5. 历史读取入口

| API | 用途 |
|---|---|
| `archivedSessions(in:)` | 列表（CSV/JSON/capture 三文件按 `mfx_<ts>` 分组） |
| `reps(for:)` | 详情：优先 JSON 波形，退回 CSV |
| `motionMode(for:)` / `deviceName(for:)` | 既有读取 |
| `metadata(for:)` / `provenance(for:)` | schema 3 新上下文（旧文件 nil） |
| `captureSummary(for:)` | capture 的包数/设备/开始时间 |

`prune` 仍按同一 `mfx_<ts>` 一起删 CSV/JSON/capture；保留数不变。

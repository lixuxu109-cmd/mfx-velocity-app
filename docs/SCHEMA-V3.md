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

每个 `reps[i]` 在既有字段（`index,start,end,peakVelocity,meanVelocity,distance,
duration,descentDriveCycles,samples:[{t,v,a}]`）上新增 **可选** 字段：

| 字段 | 类型 | 含义 / 旧文件回退 |
|---|---|---|
| `meanPropulsiveVelocity` | Double? | MPV（m/s）；缺失/旧文件按 `meanVelocity` |
| `propulsiveTime` | Double? | 推进段时间（s）；缺失按 `0` |
| `concentricFirst` | Bool? | 向心优先 rep；缺失按 `false` |

## 2. capture-only JSON（`mfx_yyyyMMdd_HHmmss_capture.json`）

没有 rep 的会话仍然写原始包侧车，schema 3 同样自描述：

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

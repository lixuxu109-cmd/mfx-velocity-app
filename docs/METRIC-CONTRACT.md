# 指标契约（MFX Velocity App v0.4）

> 状态：schema 3 数据层契约。实现事实以本仓库代码为准；标 **「未实现」** 的
> 指标只有定义，不能出现在验收结果或 UI 中当作已测值。
> 相关：[L1 验收门限](L1-ACCEPTANCE.md)、[误差预算](ERROR-BUDGET.md)、
> [schema 3 字段](SCHEMA-V3.md)、[统计设计](STATISTICS.md)。

## 1. 符号、单位与精度

| 量 | 内部单位 | 备注 |
|---|---|---|
| 速度、均速、峰值 | m/s | 竖直模式：正 = 向心 / 向上；负 = 离心。水平模式见下 |
| 位移 / ROM | m | 竖直模式为沿重力轴的正向行程；水平模式为沿学到的行程轴的正向标量 |
| 时间 | s | 设备时间由包计数器重建，**不是** BLE 到达时间 |
| 负荷 `loadKg` | kg | 用户填写的训练元数据，不是传感器测得 |
| 功率 | W | 仅定义，本版不计算 |

- 水平模式（`motionMode == "horizontal"`，单向雪橇推 v1）：均速 = 净行程 /
  窗口时长，峰值 = 窗口内 **|v|** 的最大值；`MFXRepRecord.direction` 给出
  净位移符号（`+1` / `−1`）。不要把水平模式的“正向”解释成竖直模式的向上。
- 内部计算全部是 `Double`，不中途舍入。JSON 保存全精度 Double。
- CSV 只保留既有的 6 列（`MFXSessionArchive.csvHeader`），数值 6 位小数；
  新指标 **不进 CSV**，只在 JSON。
- 可见精度（v0.4 UI）：速度类（实时瞬时、峰值、MCV、MPV）2 位小数；幅度/位移
  3 位小数；时长 2 位；标定系数 4 位小数。**显示位数不是准确度，也不是不确定度**。
  1B 起训练页的组面板显示 VL（1 位小数）；VL 语音提示受运行质量门与薄验证
  证据门双重约束，见 §2.3。
- 任何结论都要带设备、装夹、负荷、动作、算法/标定版本；同一场里的
  “最好一组”不是测量真值。

## 2. 每次 rep 的指标定义

设一组动作的原始设备时间轴为 `t`，对向心段应用重力投影（竖直模式）或
水平行程轴投影（水平模式）后得到速度 `v(t)`、线性加速度 `a(t)` 与位移
`x(t)`。竖直模式在动作端点做去趋势（端点连线），再找谷底（bottom）与
峰顶（summit）。

| 字段 | 含义（本版口径） | 状态 |
|---|---|---|
| **MCV** `meanVelocity` | 向心段平均速度：竖直模式为 `(x[summit] − x[bottom]) / (t[summit] − t[bottom])`（端点去趋势后的行程 / 时间）；水平模式为净行程 / 窗口时长。CSV 列仍叫 `mean_velocity_mps`。 | **已实现**（engine 现行为 `meanVelocity`） |
| **MPV** `meanPropulsiveVelocity` | 推进段平均速度：从向心段起点到**线性加速度首次 < −g 之前**（制动开始点）；即只对推进段位移 / 推进段时间取平均。线性加速度 = 投影后加速度减去重力分量。 | **已实现**（v0.4 engine）。**若没有制动段（或水平模式/旧文件），回退为 `meanVelocity`**（见 §2.1） |
| `propulsiveTime` | 推进段时长（s）；无制动/未切分时 = 整个向心段时间（旧文件缺失）。 | **已实现**，JSON schema 3 可选字段；水平模式 = 窗口时长 |
| `concentricFirst` | 该 rep 的测量窗口以向心开始、之前没有离心（例如从地面起的硬拉第一组）。只有 engine 的 `concentricFirstAllowed` 打开时才产出。 | **已实现**，JSON schema 3 可选字段；旧文件默认 false |
| **peak** `peakVelocity` | 向心段内最大瞬时速度。竖直模式：`bottom…summit` 中 `v > 0` 的最大值；水平模式：整个窗口 `|v|` 的最大值。 | **已实现**（`peakVelocity`，CSV 列 `peak_velocity_mps`） |
| **ROM** `distance` | 向心段位移 / 行程。竖直模式：端点去趋势后的 `x[summit] − x[bottom]`；水平模式：单调推的净行程并做尾部残留偏置修正，取绝对值。 | **已实现**（`distance`，CSV 列 `distance_m`） |
| `duration` | rep 窗口时长（开始到最后静止） | **已实现**（CSV 列 `duration_s`） |
| `waveform` | 每组 `{t,v,a}` 采样（s），用于回看 / 复核；不是独立指标。 | **已实现**（仅 JSON） |

### 2.1 MCV 与 MPV 的关系

- **MPV 通常大于 MCV**：制动阶段 `v` 下降且仍为正，把它算进均速会拉低平均值；
  推进段排除这段减速，所以推进段均速一般更高。
- **没有检测到制动（或水平模式 / 无推进段时）时 MPV = MCV**。实现上
  `RepSummary.init` 与 `MFXRepRecord.init` 的 `meanPropulsiveVelocity` 默认参数
  是 `nil`，内部存成 `meanVelocity`——这是兼容旧调用/旧文件的显式兜底，不是
  推定“有制动”。`propulsiveTime == 0` 或 `meanPropulsiveVelocity == meanVelocity`
  不能被单独当作“已做完推进段分析”的证据。
- **阈值 −g** 用引擎的 `gravityConstant`（9.80665 m/s²）和经标定的加速度
  单位；水平模式线性加速度由水平轴投影 + 去偏置得到。阈值和边界处理若改变，
  必须更新本文件并在 provenance/版本里可追溯；不能用绝对阈值替代“首次
  < −g”的规则。
- **不包含**：离心段速度、总时长、组间休息、动作轨迹的平滑/插值。峰值是
  采样到的最大值（当前有效采样约 100 Hz），未做亚采样峰值拟合；不要把它和
  视频 240 fps 参考的峰值口径混为一谈。

### 2.2 其他定义与本版实现状态

| 指标 | 定义 | 本版状态 |
|---|---|---|
| **VL（velocity loss）** | `VL_n = (V_best_previous_valid − MCV_n) / V_best_previous_valid × 100%`，基线是本组**此前最好**的通过质量门的 MCV（不是含当前 rep 的 best-so-far，也不是第 1 次）；首个有效 rep 无 VL，负值表示新高。 | **1B 已实现**并写入 `training.sets[].reps[]`；质量门失败后基线冻结、该组不再播报 VL。默认阈值 20%，见 §2.3。 |
| **power** | 机械功率近似 `P ≈ m · g · v̄`（W），`v̄` 是所选平均速度（建议明确 MCV；若用 MPV 要标注）；`m` 来自 `metadata.loadKg`，不是仪器测的力。 | **未实现**。需要 load；`loadKg` 缺失时不计算。**不是功率计**：忽略加速度项、制动、离心功和身体质量，不能对外宣称“功率测量”。 |
| **相对负荷** | 可选的 `loadKg / 体重` 或 %1RM | 未实现（本版无体重 / 1RM 字段） |
| **平均速度区间** | VelocityZone 是 UI 分区（见 `VelocityZone.swift`），不是统计量 | 现有，另议 |

### 2.3 组级训练状态、VL 门与语音（1B）

- **模型**：`workout → sets[] → reps[]` 存在会话 JSON 的可选 `training` 块
  （[SCHEMA-V3.md](SCHEMA-V3.md) §1.2）。默认**无需手动开始/结束**：首个有效 rep
  自动开 workout/组，20 秒无新 rep 自动关组，15 分钟无动作自动收尾；达到目标次数
  或 VL 阈值本身**不结束组**。高级手动模式保留为默认关的可选项。
  自动模式的标准深蹲在记录路径启用既有 `continuousRepsEnabled`；该配置在 VL
  运行门里仍标为未验证，VL 数字/语音不会因此获得合格身份。人工修正只改组结构、
  不重算测量；修正前组树写入 `boundaryRevisions`，raw 保留。
- **自动动作识别只是建议 / 事后标注（2026-12-29 更新）**：每个自动组首个 rep
  只把方向/位移结果写入 `exerciseRecognition`（建议族、置信度、待确认状态、
  依据），**不写最终 `exercise`、不写 `metadata.exercise`**；顶层 `metadata`/
  `provenance.exerciseRecognition` 保存最新建议。同族内器械（深蹲/卧推/推举、
  硬拉/高翻等）不硬猜。每组开始前用 vertical + continuous + concentricFirst
  双方向识别配置；首 rep 后按建议族切到对应配置，`configID` 随组合变化，组级
  `measurementConfiguration` 为准（水平族为 horizontal + continuous=false +
  concentricFirst=false）。workout 收尾后/下次打开 App 弹待标注卡片（训练中不
  打断、组关闭不弹），记录页也可随时标注；卡片按组列出并支持范围动作/负荷
  归类与一键确认建议。标注后用 raw 按所选族配置**重放重算并重分段对应组**
  （其余组保持原测量，rep 编号重排），追加 `exerciseChange` 审计并保留旧组树；
  raw 不变；重放失败的组保留原记录并提示，不影响其他组。未标注/部分标注场次
  `metadata.exercise=nil`，**不进动作维度统计**。
  详见 [AUTO-EXERCISE-RECOGNITION.md](AUTO-EXERCISE-RECOGNITION.md)。
- **VL 基线**：仅通过运行质量门的 rep 可更新本组最好 MCV；首个有效 rep 不计算
  VL。门失败后本组 VL 语音暂停、基线冻结，后续 rep 记录
  `setAdviceSuspended`，直到下一组。
- **运行质量门**（fail-closed）：缺少有效陀螺/三轴增益标定或姿态基准、未知配置、
  非标准深蹲/非竖直模式/未验证配置、无效 MCV、组内断流、组内姿态变化超限、
  组内测量配置变化都会拒绝 VL 播报；原因逐 rep 写入 `qualityReasons`，组级
  原因写入 `gateReasons`。这是明确的运行条件门，**不是通用置信度分数，也不是
  精度证明**。
- **阈值**：默认 20%（可配 1–100）；`nearThresholdMarginPercent` 默认 5 个百分点
  （阈值下沿 5pp 内算“接近”）；姿态变化门限默认 10°（临时值，待薄验证冻结）。
  `nearThresholdAnnounced` / `endSetSuggested` 每组各自最多触发一次。
- **语音**：组内零语音，没有逐 rep 的「本次完成」。自动/手动关组并成功写档后
  只播一次“第N组，已记录X次”；不读实时瞬时速度，可静音。VL 语音（`接近阈值` /
  `建议结束本组`）按既定顺序要等薄验证判定后才正式开放；默认关闭，验证期间可用
  `-mfx-enable-vl-voice` 内部试用。收组次数总结不受这个证据门影响。
  App 的语音会话采用 `.playback` + `.spokenAudio`，因此手机硬件静音键不影响 App
  语音；App 内喇叭图标是唯一静音开关。

### 2.4 数据 provenance（归档自描述）

每个由 App 写出的 JSON（有 rep 的 `mfx_<ts>.json` 和只有 raw 的
`mfx_<ts>_capture.json`）在 schema 3 带 `provenance`：
`appVersion`、`appBuild`、`appCommit`（可为空）、`deviceModel`、`deviceFirmware`、
`deviceSerial`、`travelScale`、`motionMode`、`gyroscopeEnabled`、`gyroscopeScale`、
`gyroscopeAxisSigns`、`settleQuietTime`、`armingQuietTime`、
`continuousRepsEnabled`、`concentricFirstAllowed`、`recordedAt`（ISO 8601），以及
1A 起的完整 `measurementConfig` 快照（含 `configID`、`measurementProfileID`、
`accelerometerAxisGains`、标定描述、rollover 与其他全部生效引擎参数；字段见
[SCHEMA-V3.md](SCHEMA-V3.md) §1.1）。`configID` 改变等价于任一生效测量语义/
参数/标定改变；只改 app 版本或界面不改变它。
设备身份来自标准 BLE Device Information 0x180A（Model 2A24 / Serial 2A25 /
Firmware 2A26 / Manufacturer 2A29）；字段可缺，缺了就是 `null`/省略，不能
从设备名反推固件。

旧档没有 `measurementConfig` 时，配置是**未知**，不能由 app 版本、旧平铺字段
或默认值补算 `configID`；这类历史不能进入“同配置”趋势或逐参数回放。

`metadata` 是训练上下文（`athlete`、`exercise`、`loadKg`、`setIndex`、
`repsTarget`、`notes`），与 provenance（测量系统状态）分开存。旧 schema 1/2
文件没有这两个块，读取时按“垂直模式、无 metadata/provenance、MPV = MCV”兼容。
1B 起的 `training`（workout/sets/reps、VL 与门限原因）是另一个顶层可选块，
不混入 provenance 或 metadata；旧档缺失为 `nil`。字段和语义见
[SCHEMA-V3.md](SCHEMA-V3.md) §1.2。

> **回退语义**：`MFXRepRecord` / `RepSummary` 的 `meanPropulsiveVelocity`
> 初始化参数默认是 `nil`，内部存为 `meanVelocity`；`propulsiveTime` 默认 0、
> `concentricFirst` 默认 false。这是对旧调用和“未产出推进段”的兼容兜底；
> 读到 `propulsiveTime == 0` 时不能把它当成推进段分析已完成的证据。v0.4
> engine 按 §2.1 产出这些字段，data 层只接线、落盘并随标定缩放。

## 3. L1 内部研究门限 vs 产品决策门限

### 3.1 L1 内部研究门限（不是产品承诺）

来自 [`docs/L1-ACCEPTANCE.md`](L1-ACCEPTANCE.md)，机器可读门限在
`bench/l1_gates.json`。它们只对声明的 validation 数据集、设备、装夹和配置
有效；且要求参考不确定度 ≤ 目标/3（见 L1 §2）：

| 指标 | L1 门限（对视频真值） |
|---|---|
| ROM 幅度 MAE | ≤ 5 mm |
| ROM 最差组 | ≤ 10 mm |
| 向心均速 MAE | ≤ 0.02 m/s |
| 峰值速度 MAE | ≤ 0.05 m/s |
| 漏抓 / 多抓 | 0 / 0 |
| 同幅度组 CV | ≤ 3%（只限声明的同幅度组） |

这些是**内部研究/验收线**，不是对用户的产品精度声明；开发集（例如
2026-12-15b）不能用于 pass/fail。`docs/ERROR-BUDGET.md` 给出这些门限对应的
误差预算：例如 0.6 s 动作 5 mm 允许约 0.028 m/s² 常值加速度偏置，1.2 s 只
允许约 0.0069 m/s²；时间尺度 0.32% 就吃掉 5 mm 的 MAE 预算。预算表是
分解约束，不是精度保证。

### 3.2 拟议产品门限（讨论稿，需 lead/用户确认）

以下是**候选产品口径**，尚未替代 L1 gates，也不应写进验收 JSON 的 `pass`
判定：

| 产品指标 | 拟议门限 |
|---|---|
| 向心均速 bias / 重复性 | ≤ 0.02 m/s |
| ROM 相对误差（或重复性） | ≤ 1.5% |
| 峰值速度 | ≤ 0.05 m/s |

把 L1 的幅度门限换成相对量对照：

- `5 mm / 0.78 m ≈ 0.64%`
- `0.02 m/s / 1.14 m/s ≈ 1.75%`

所以按相对变化，**L1 ROM 门限比均速门限严约 `1.75 / 0.64 ≈ 2.7×`**。
这意味着“ROM 刚刚过 1.5%”不能自动推出均速/峰值过门限，反之亦然；产品
指标要分开测、分开报告。候选的 1.5% ROM 比 L1 的 0.64% 宽，但两者定义不同
（L1 是 MAE 对视频真值；产品稿提的是 bias/重复性），**不可直接互换**。

判定建议（不是本文件新增门限）：先声明指标定义、单位和角色（development/
tune/validation）；报告点估计 + bootstrap 95% CI；不要用单个 n=5 的 CV 或
MAE 做“过/不过”的硬判。统计口径见 [STATISTICS.md](STATISTICS.md)。

## 4. 可追溯性与变更规则

- 修改 `meanVelocity`、`meanPropulsiveVelocity`、`peakVelocity`、`distance`
  的定义、端点、阈值、滤波、采样约定或标定应用方式，要同步改本文件与
  provenance（或至少让引擎语义版本可识别）；不能用同名字段静默改口径。
- `travelScale` 标定会同步缩放已有 rep 的速度（包括 MPV）与位移；时间与
  推进时间不缩放，`concentricFirst` 不变。重算后会立即重写归档及 provenance。
- JSON 中的新字段均为可选（schema 3）；读者遇到缺失字段必须按兼容规则回退，
  不能把缺失当 0 以外的另一套物理含义。

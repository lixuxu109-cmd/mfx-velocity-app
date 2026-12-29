# Rep 语义（竖直）：窗口 · 连续组切分 · 向心优先 · MCV / MPV

> 日期：2026-12-23。范围：`Sources/MFXCore/Session/MFXMotionEngine.swift` 的竖直模式。
> 水平模式只在 `finishHorizontalRep` 填三个新字段（§6），算法不动。相关：
> [HORIZONTAL-MODE.md](HORIZONTAL-MODE.md)、[L1-ACCEPTANCE.md](L1-ACCEPTANCE.md)、
> `Tests/MFXAppTests/MFXRepSegmentationTests.swift`。

## 1. rep 窗口（竖直，既有定义不变）

- **候选起点**：杠铃离开静置带（`quietThreshold` = 800 LSB）前的**最后一个静置样本**
  （`startTime`）。此时冻结 gravity / sensitivity / restBias；整个动作都用这份冻结参考积分。
- **符号**：投影到重力反方向，`integratedVelocity` 正 = 向上 = 向心，负 = 向下 = 离心。
  `repBuffer` 的 `a` 是平滑后的线性加速度，单位 **LSB**；`v` 是 m/s（未乘 `scale`）。
- **结算**：运动停止、连续静置 `settleQuietTime = 1.2 s` 后结算；窗口截到最后一个
  非静置样本（`motionEndIndex`），静置尾巴不进窗口。窗口仍要过 `maximumRepDuration = 6 s`、
  `minimumRepSamples = 10`、`minimumDistance = 0.08 m`、`minimumPeakVelocity = 0.12 m/s`；
  窗口内 ≥2 个下降→上升循环（`mergeVelocityGate = 0.3 m/s`）仍判 `mergedCycles` 丢弃。
- **向心段**：窗口内对位置曲线（速度梯形积分）按键点**去趋势**（减去两端点连线），
  取最大上升 `bottom → summit`；若 summit 之前存在已达最大上升 80% 的局部极大，取第一个
  （"首峰规则"，防止陀螺修正后的第二瓣拉长时间）。`ascentDistance = detrended[summit] −
  detrended[bottom]`，`ascentTime = t[summit] − t[bottom]`。
  `distance = ascentDistance × scale`，**`meanVelocity`（MCV）= ascentDistance/ascentTime × scale**，
  `peakVelocity` = 向心段内最大正速度 × scale。
- 只有 **先下降再上升** 的动作才会升级为 rep（竖直模式的既有规则）；纯向上不算。
  水平模式是另一套（静置分隔的净位移），见 [HORIZONTAL-MODE.md](HORIZONTAL-MODE.md)。

## 2. 连续组切分：`continuousRepsEnabled`（默认 `false`；12-24 起改为 opt-in）

旧行为把"两次 rep 之间没有 1.2 s 静置"的整段动作当一个窗口，≥2 个循环就
`mergedCycles` 丢弃。**2026-12-24 的真数据回归**：把开关默认设为 `true` 后，用
2026-12-15b 真会话回放（`bench/accuracy_bench.py`）从 5 个 rep 变成 **12 个**（多抓 7、
5 组全部配对错位、幅度 MAE 32 mm → 572 mm）；17–20 s 的准备晃动被切成多个小 rep，
真实 reps 也被从中劈开。合成半正弦剖面通过不代表真波形通过。因此**默认改回 `false`**，
2026-12-28 又修掉了这 7 个准备晃动片段（见下面第 7 步和新门限），并在 0.4.6 的
16:13 硬拉复测后补了顶部静置兜底（第 8 步）；真机 validation 仍未完成，所以全局默认
仍为 `false`，只有 App 选「硬拉」时按动作打开。开关打开时：

1. 捕获中（`repPhase == 2`）一旦见过**真正的向心上升** ——
   `integratedVelocity ≥ velocityTrigger`（0.08 m/s）或（`integratedVelocity > 0` 且
   `linear ≥ triggerThreshold`，3000 LSB）——记 `ascentSeen`。
2. 之后出现**掉头**：`integratedVelocity ≤ −velocityTrigger`，或
   （`integratedVelocity ≤ 0` 且 `linear ≤ −triggerThreshold`）。
   后者必须等速度不再为正才算：上升后半段制动时 `a_lin` 也会 < −g（< −`triggerThreshold`），
   那时还在向心段，不能切。
3. **确认**：掉头条件要连续保持 `rolloverConfirmTime`（新参数，默认 **0.10 s**，按 dt 累加；
   条件消失即清零重来）。确认期间仍在捕获、继续攒 buffer；单样本抖动不会切分。
4. 确认后在**顶部**结束当前 rep，窗口 `= buffer[0...top]`。顶部样本的取法：从首个掉头样本
   往回找最后一个 `v ≥ 0` 的样本；若越过 0 的那个样本落在一个采样间隔内、且它与下一个
   下降样本的 `v` 之和仍 > 0（即它的积分位置更高 / 更接近 v=0），就取下一个下降样本。
   取点只看位置/速度，不额外引入阈值。
5. 立即从该顶部样本开**下一段候选**：`v` 全部减去顶部样本的 v（顶部 v=0），位置从 0
   重算；窗口起点 = 顶部样本，后续的**整个下降段**（含确认期间的样本）都属于它。
6. 由 rollover 打开的候选**不凭下降直接升级**：它要等到下一次向心上升
   （`integratedVelocity ≥ velocityTrigger` 或 `integratedVelocity > 0 && linear ≥ triggerThreshold`）
   才进入捕获（不 trim，保留完整下降段）。若到顶后只是停住、没有上升（单次深蹲的积分平滑
   残余常留下 −0.10 m/s 左右的负速度），候选会在 `candidateQuietTimeout = 0.3 s` 静置后
   静默丢弃，**不产生假 rep / 假 discard**。
7. **rollover 小片段门限**：rollover 切出的段，以及从 rollover 顶部打开、后来走静置结算的
   候选段，都必须通过 `rolloverMinimumDistance`（默认 **0.30 m**）。12-15b 的开杠准备
   晃动被切成 7 个 0.139–0.230 m 的片段，旧 `minimumDistance = 0.08 m` 放过了它们；
   0.25→0.30 m 还拒绝了 2026-12-28 16:13 场 9.46–10.15 s 的 0.288 m 起杠片段
   （随后真正的 5 个硬拉是 0.596–0.672 m）。不通过按 `.tooSmall` 丢弃。非 rollover 段
   （idle 起步与 `continuousRepsEnabled=false` 整条旧路径）仍只用 0.08 m，默认基线不变。
8. **静置顶部兜底（2026-12-28 16:13 修复）**：bar roll 会留下正的速度积分偏置，真实顶部
   的 `integratedVelocity` 仍 >0（该场依次约 +0.95 / +1.47 m/s），原“负速度”掉头条件永不
   触发。现在向心已出现后，若 `repQuietSeconds ≥ rolloverQuietTopTime`（默认 **0.20 s**）、
   向心峰值 ≥ `velocityTrigger`、当前速度仍 > `velocityTrigger` 且已降到峰值的
   `rolloverQuietTopVelocityFraction`（默认 **0.7**）以下，就判为顶部，以
   `motionEndIndex`（静置平台前最后运动样本）结束当前 rep 并 rollover。顶部的短暂安静
   平台是条件；若完全无静置且 v 始终不正，仍需后续算法。正常负速度段走原掉头逻辑，
   与此兜底不重叠（兜底要求 `v > velocityTrigger`）。
9. 最后一段仍走原来的静置结算（1.2 s）。被丢弃的段（`tooLong` / `tooFewSamples` /
   `tooSmall` / `mergedCycles`）也照常 `onDiscard`；状态机已经切到下一段候选，不会卡死。

`continuousRepsEnabled = false` 完整恢复旧路径：整段一个窗口、1.2 s 静置、≥2 循环
`mergedCycles` 丢弃。

**行为变更（连续组打开时）**：连续做的一组（中间没有 1.2 s 静置）会变成 N 个 rep，而不是
0 rep + mergedCycles 丢弃；单次深蹲在顶部若平滑积分残余越过 −0.08 m/s 会在顶部提前结算
（指标与静置结算基本一致）。因此**必须在 L1 validation 上重新验证**；旧验收数字（两次
rep 之间留了 ≥1.2 s 静置）走的是未变的静置路径。`continuousRepsEnabled=false` 可用于
回退对照。2026-12-28 起 12-15b 用 `--continuous 1` 回放固定为 **5 个真 rep**（7 个准备
晃动片段被 `.tooSmall` 拒绝）；12-25 + gyro/gains 为 10（5 正常 + 5 连续），12-28 153301
为 5（增加断流修复后是 5 深蹲 + 5 硬拉 = 10）。0.4.6 的 16:13 真机连续硬拉 5 下只报
2 个（正速度偏置导致不切），0.4.7 加静置顶部兜底并对齐 0.30 m 门限后恢复 **5 个**
（13.07/14.77/16.85/18.88/21.13 s），9.46 s 的 0.288 m 起杠片段被拒绝。App 选「硬拉」
时同时打开连续组和向心优先，其他动作仍默认关闭。

## 3. 向心优先：`concentricFirstAllowed`（默认 `false`）

- 默认 `false`：纯向上（没有下降段）仍不产生 rep —— 已验证的深蹲行为不变。
- `true` 时，候选在上行也可以直接升级：`integratedVelocity ≥ velocityTrigger` 或
  `linear ≥ triggerThreshold`。窗口起点仍是**最后一个静置样本**（最低点），所以整段
  bottom → top 上升就是向心段；`MFXRepRecord.concentricFirst = true`。
- **App 接线（2026-12-28）**：选「硬拉」时同时把 `concentricFirstAllowed` 与
  `continuousRepsEnabled` 设为 `true`；选其他动作时两者恢复 `false`。连续硬拉组第一下
  `concentricFirst=true`；同一组后续每下在窗口内含下降→上升，`concentricFirst=false`。
  `testContinuousDeadliftSetKeepsConcentricFirstOnlyForTheFirstRep` 固定了 3 下合成行为。
- 这类窗口的两端是"底 → 顶"，不是深蹲的"顶 → 底 → 顶"：若仍用两端点连线去趋势，正好会把
  要测的上升清零。因此 **concentric-first 窗口不去趋势，直接用位置积分曲线**（其余窗口
  照旧去趋势）。
- 先下降再上升的深蹲即使开了这个开关也走原来的降→升升级路径，`concentricFirst = false`。
  `descentDriveCycles` 语义不变：深蹲窗口 = 1；纯上升窗口没有下降→上升循环 = 0。
- 打开开关后，"先上升再下降"的一次动作产生 1 个 `concentricFirst=true` 的 rep（顶部
  rollover 结束），随后的下降段若没有上升会被静置候选超时静默丢弃（默认 `continuousRepsEnabled`
  下）；不产生假 rep。此开关属于动作级选择（硬拉/地面起），未在 L1 验证集中启用。

## 4. MCV / MPV（`meanPropulsiveVelocity` / `propulsiveTime`）

竖直 rep 在 `finishRep` / rollover 的同一结算路径里计算：

- **MCV**：`meanVelocity = ascentDistance / ascentTime × scale`，定义与窗口不变（§1）。
- **推进段终点** `propulsiveEnd`：从 `bottom` 起在 `bottom...summit` 内找**第一个**
  `window[i].a × captureSensitivity < −gravityConstant`（即 `a_lin + g < 0`，进入制动）的样本；
  找不到则 `propulsiveEnd = summit`。`window[i].a` 是 buffer 里平滑后的 **LSB** 线性加速度
  （正 = 向上）；用动作开始时冻结的 `captureSensitivity`（m/s²/LSB）换成 m/s² 再与
  `gravityConstant = 9.80665` 比较。**不要**拿乘过 `scale` 的波形加速度 / 速度去比。
- **MPV** `= (detrended[propulsiveEnd] − detrended[bottom]) / (t[propulsiveEnd] − t[bottom]) × scale`
  （与 MCV 同一份 detrended 位置）；**`propulsiveTime = t[propulsiveEnd] − t[bottom]`**。
- **退化**：`propulsiveEnd ≤ bottom` 或时间差 ≤ 0 → `MPV = meanVelocity`、
  `propulsiveTime = ascentTime`。不额外夹紧：若噪声让 `a_lin < −g` 很早就出现（推进段 >0 但
  很短），按 formula 如实报（可能 < MCV）；只有上述退化条件才退回 MCV。
- **无制动**（a_lin 全程不 < −g）→ `propulsiveEnd = summit`，`MPV == MCV`、`propulsiveTime ==
  ascentTime`。例如半正弦深蹲 depth 0.70 / ascent 0.60：`a_peak ≈ 9.59 m/s² < g`，MPV == MCV。
- **有制动**：推进段是更快的前缀，**MPV 通常 > MCV**（不是 ≤；brief 曾写反，已确认）。
  例：depth 0.70 / descent 0.60 / ascent 0.40，`a_peak ≈ 21.6 m/s² > g` → MCV 1.717，
  MPV 1.834，`propulsiveTime ≈ 0.273 s < ascentTime`；MPV ≤ peak。制动越早/越长，MPV 越
  高于 MCV。
- 水平模式：`meanPropulsiveVelocity = abs(meanVelocity)`、`propulsiveTime = duration`、
  `concentricFirst = false`，其余字段与算法不变。
- `MFXRepRecord` 的 init 默认 `meanPropulsiveVelocity = meanVelocity`（旧调用方/旧存档
  兼容），`propulsiveTime = 0`，`concentricFirst = false`。

## 5. 默认值 / 对验证集的影响

| 参数 | 默认 | 说明 |
|---|---|---|
| `continuousRepsEnabled` | `false`；App 选「硬拉」时自动 `true` | **opt-in**：打开后连续组按顶部切成 N rep（行为变更，需重验）；2026-12-15b 回放已复核默认 5 rep / 32.0 mm 基线不变，打开后 2026-12-28 起为 5 个真 rep（12-24 的 5→12 回归见 §2）。真机 validation 仍未完成 |
| `rolloverConfirmTime` | `0.10 s` | 新增；掉头条件需持续这么久才切；不是动作门限 |
| `rolloverMinimumDistance` | `0.30 m` | 仅 rollover 切出/从顶部续上的段使用；拒绝 12-15b 的 0.139–0.230 m 准备晃动与 16:13 的 0.288 m 起杠片段。老的 `minimumDistance = 0.08 m` 对 idle 起步与连续组关闭路径不变 |
| `rolloverQuietTopTime` / `rolloverQuietTopVelocityFraction` | `0.20 s` / `0.7` | 正速度偏置下的顶部兜底：向心后安静平台持续 0.20 s，且速度仍 >`velocityTrigger` 但已降到向心峰值的 70% 以下；在静置平台前最后运动样本切分 |
| `concentricFirstAllowed` | `false` | 旧深蹲验证集不受影响；硬拉类按动作启用后再验 |
| `velocityTrigger` / `triggerThreshold` | `0.08 m/s` / `3000 LSB` | 沿用；rollover 的见顶/掉头与确认只借用这两个门限，没有新门限 |
| `settleQuietTime` / `maximumRepDuration` / 最小样本·距离·峰值 | `1.2 s` / `6 s` / 10 / 0.08 m / 0.12 m/s | 未改 |

`meanPropulsiveVelocity` / `propulsiveTime` / `concentricFirst` 只赋值，不参与检测门限，
不会改变已有 rep 的判出与否（`concentricFirstAllowed=true` 例外，是 opt-in）。

## 6. 不支持 / 已知限制

- **连续甩动 / 搬动 / 走动也可能被切成多个 rep**（幅度 > `rolloverMinimumDistance` 时）：
  当前信号上与真实连续组无法区分（测试里
  8 s、±8000 LSB 的摇晃在开关打开时切成 4 个 ~2 s、~1.14 m 的 rep，而不是 `tooLong`；默认
  `continuousRepsEnabled=false` 时回到 `tooLong`）。2026-12-15b 真会话也证实了这种误切。
  0.139–0.230 m 的准备晃动与 0.288 m 的起杠片段已由 0.30 m 门限抑制，但大摆动仍可能误切。
  引擎本身仍不判组；训练层在引擎之上管理组边界（2026-12-29 起默认自动开组、
  20 s 无新 rep 关组、人工修正并审计；高级手动模式可选显式「开始组/结束组」）
  和 VL 运行质量门（见 §8），但不会改变这里的 rep 切分语义。已在现有
  `testLongMovement...` 中锁定两种行为。
- **正速度偏置的顶部分割依赖短暂安静平台**：bar roll 后积分速度在顶部仍为正时，需要
  `rolloverQuietTopTime`（0.20 s）的安静平台才能切；若连续反弹完全没有静置且速度永不
  转负，仍可能不切。2026-12-28 16:13 场的顶部平台约 0.3 s，已可切出 5/5；这是当前
  兜底的条件限制，不是精度/覆盖率承诺。
- **水平模式不做连续切分**：仍是静置分隔的单窗口；`reversalSplit` 保持 `false`，划船机
  往返（出发再回来）不拆分；滚杆 / 传感器自转不在动作内补偿。见 HORIZONTAL-MODE.md。
- **中途停顿 / 回弹没有专门检测**：向心后的反弹/来回振荡只要速度反复越过 ±`velocityTrigger`
  且确认时间够，就会被切成额外段（每段仍过幅度门限，否则 discard）；下降中途停顿超过
  `candidateQuietTimeout` 时候选会被当 nudge 静默丢弃（同一 rep 不会接着积）；顶后停顿
  会让 rollover 候选超时静默丢弃，回到 idle 需要 `armingQuietTime`（0.6 s）静置才能再武装，
  停顿太短（<0.6 s）下一次动作可能错过起点 —— 与旧引擎的静置/武装规则相同，未为停顿做特殊处理。
- **只识别竖直的"下降→上升"模式**：没有 ecc-only rep、离心 MPV、粘滞点检测、左右侧/器械
  分类。纯向上的 rep 仅在 `concentricFirstAllowed=true` 时才存在（该模式只验合成数据，
  未上 L1 验证集）。
- **新字段的下游**：`MFXRepRecord` → `RepSummary` / 存档 / UI 的接线已完成；MPV/推进
  时间/向心优先写入 schema 3 JSON（CSV 六列不变）。1B 另加顶层 `training` 组树，
  不改变 rep 字段和 CSV。
- **未覆盖 / 后续**：L1 validation 重跑（默认连续切分是行为变更）；连续组质量模型/真值集
  （区分甩动）；顶后停顿、回弹的显式状态；`reversalSplit`（水平往返）；用真实杆数据验证
  MPV 的制动点与 a_lin 噪声；`docs/METRIC-CONTRACT.md`（`MFXRepRecord` 注释里的引用）若
  由 contract 任务补上，以本文 §4 的字段定义为准。

## 7. 长时间断流后的恢复（2026-12-28）

- 传感器停流几分钟后恢复时，包计数器可能只前进 2–3 个计数（设备时间只过 ~0.06 s），
  但墙钟 `arrival` 已经过去 537 s。录制层现在发现**任一输入包之间的墙钟间隔 > 2.0 s**
  就调用 `engine.resumeAfterStreamGap()`：保存 `repCount`、清掉 gravity / calibration /
  capture / candidate / settle / gyro timing 状态，再恢复 `repCount`；所有配置（连续组、
  向心优先、陀螺/加速度计标定、模式、门限）不变。随后约 1.2 s 静止重新学习重力方向。
- **实例**：2026-12-28 15:33 场在 0.4.5 的深蹲之后再录 5 个硬拉（同一场、9 分钟后），
  原始包在 arrival 45.22→582.40 s 有 537 s 断流，设备时间只 45.18→45.24 s。旧引擎沿用
  深蹲时冻结的重力方向，硬拉窗口速度一路积到 −345 m/s，`ascentSeen` 永不成立 → App
  存的是旧的 5 个深蹲，5 个硬拉漏记。把断流后的 36 s 单独回放可得 5 个硬拉；修复后
  整场回放 = **10 个**（5 深蹲 + 5 硬拉，硬拉起点 56.65/61.00/65.62/69.67/74.09 s）。
- 注意原始包 `t` 仍按设备包时钟压缩（不会凭空插入 537 s）；`arrival` 保留墙钟差，离线分析
  必须用 `arrival` 识别这类断流。选择不同动作时 App/Recorder 会先归档旧场再新开一场
  （实现见 `MFXSessionRecorder.setMetadata`），因此正常换动作不会再把两场混在一个
  archive 里。此修复属于数据完整性与检测门，不是精度验证。

## 8. 组边界与 VL（1B 显式组 → 12-29 自动组，在引擎之上）

- **边界**：`MFXTrainingWorkoutTracker` 在录制层管理 `workout → sets → reps`。
  默认**自动**：首个有效 rep 自动开 workout 和组；20 s 无新 rep 自动关组
  （`closeReason=inactivity`），15 min 无动作/设备断开/App 退后台自动收尾
  workout，下一动作开新 workout；单次组允许。达到 `targetReps` 或 VL 阈值只给
  提示，**不结束组**（只有时间阈值关组）。自动模式的标准深蹲在记录路径启用既有
  `continuousRepsEnabled`，见 §2。
- **手动模式**：`boundaryMode=manual` 保留显式的「开始本组」/「结束本组」，
  UI 高级设置里默认关，只影响之后新开的 workout。
- **人工修正与审计**：历史详情可合并/拆分/删除/剔除自动组；修正只改训练层，
  raw 与测量波形不删，修正前完整组树写入 `boundaryRevisions[].beforeSets`。
- **自动动作识别建议 + 事后标注（2026-12-29，在引擎之上）**：每个自动组的首个
  rep 按起始方向/位移给出深蹲族（向下先行）、硬拉族（向上先行）或水平族
  （影子水平引擎与竖直活动互斥）**建议**，只写入组级 `exerciseRecognition`
  与顶层 `metadata`/`provenance` 建议；最终 `exercise` 在用户通过待标注卡片/
  记录页标注前为空。每组开始前用双方向识别配置，首个 rep 后按建议族切到既有
  开关组合（深蹲族关 `concentricFirstAllowed`、硬拉族开，水平族
  `motionMode=horizontal`），`configID` 随组合变化；组内不再切配置。组关闭后
  回到识别状态，同一 workout 下一组可换动作。标注后用 raw 按所选族配置重放
  重算/重分段对应组并保留审计；重放失败保留原记录并提示；未标注场次不进动作
  维度统计。测量内核的 rep 语义未改；详见
  [AUTO-EXERCISE-RECOGNITION.md](AUTO-EXERCISE-RECOGNITION.md)。
- **编号**：引擎的 rep 序号仍全局递增，训练层用 `repIndex` 关联平铺 reps；
  自动组按可见顺序生成 `setIndex`。
- **不改测量**：训练层只读 `engine.gravityDirection`（只读观测）、配置快照和
  `streamGapCount`，不向引擎回写；固定回放指标应保持不变。
- **VL 门**：VL 以本组此前最好**有效** MCV 为基线；缺标定/姿态基准、断流、姿态相对
  组起点的变化超过 `maxAttitudeChangeDegrees`、组内配置变化、非标准深蹲/竖直等
  条件使本组 fail-closed：基线冻结、不播报后续 VL 建议，原因逐 rep 写入
  `qualityReasons`，直到下一组。**自动模式的标准深蹲虽然启用了连续组记录，
  但 VL 门仍按 `unsupportedConfiguration` 判当前配置未验证**，因此自动模式下
  VL 数值不显示、也不播报；手动模式的既有标准配置仍可显示 VL。门不改变引擎
  的 rep 切分或指标。
- **语音**：只在完成 rep 或状态变化时触发，不读实时速度；阈值/接近提示每组各最多
  一次。**组内零语音**：没有逐 rep 的「本次完成」；自动/手动关组并写档成功后
  只播一次“第 N 组，已记录 X 次”。VL 两类语音仍按既定顺序等薄验证后正式开放；
  训练数字和运行门本身不等于精度证明。详见 [SCHEMA-V3.md](SCHEMA-V3.md) §1.2 与
  [METRIC-CONTRACT.md](METRIC-CONTRACT.md) §2.3。

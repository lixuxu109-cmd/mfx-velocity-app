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
等连续组算法/协议在真数据上验证后再作为显式 opt-in 打开。开关打开时：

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
7. 最后一段仍走原来的静置结算（1.2 s）。被丢弃的段（`tooLong` / `tooFewSamples` /
   `tooSmall` / `mergedCycles`）也照常 `onDiscard`；状态机已经切到下一段候选，不会卡死。

`continuousRepsEnabled = false` 完整恢复旧路径：整段一个窗口、1.2 s 静置、≥2 循环
`mergedCycles` 丢弃。

**行为变更**：默认 `true` 后，连续做的一组（中间没有 1.2 s 静置）会变成 N 个 rep，而不是
0 rep + mergedCycles 丢弃；单次深蹲在顶部若平滑积分残余越过 −0.08 m/s 会在顶部提前结算
（指标与静置结算基本一致）。因此**必须在 L1 validation 上重新验证**；旧验收数字（两次
rep 之间留了 ≥1.2 s 静置）走的是未变的静置路径。`continuousRepsEnabled=false` 可用于
回退对照。

## 3. 向心优先：`concentricFirstAllowed`（默认 `false`）

- 默认 `false`：纯向上（没有下降段）仍不产生 rep —— 已验证的深蹲行为不变。
- `true` 时，候选在上行也可以直接升级：`integratedVelocity ≥ velocityTrigger` 或
  `linear ≥ triggerThreshold`。窗口起点仍是**最后一个静置样本**（最低点），所以整段
  bottom → top 上升就是向心段；`MFXRepRecord.concentricFirst = true`。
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
| `continuousRepsEnabled` | `false`（12-24 起） | **opt-in**：打开后连续组按顶部切成 N rep（行为变更，需重验）；默认 = 旧的 5 rep 基线（2026-12-15b 回放已复核）。打开前必须读 §2 的 12-24 回归说明 |
| `rolloverConfirmTime` | `0.10 s` | 新增；掉头条件需持续这么久才切；不是动作门限 |
| `concentricFirstAllowed` | `false` | 旧深蹲验证集不受影响；硬拉类按动作启用后再验 |
| `velocityTrigger` / `triggerThreshold` | `0.08 m/s` / `3000 LSB` | 沿用；rollover 的见顶/掉头与确认只借用这两个门限，没有新门限 |
| `settleQuietTime` / `maximumRepDuration` / 最小样本·距离·峰值 | `1.2 s` / `6 s` / 10 / 0.08 m / 0.12 m/s | 未改 |

`meanPropulsiveVelocity` / `propulsiveTime` / `concentricFirst` 只赋值，不参与检测门限，
不会改变已有 rep 的判出与否（`concentricFirstAllowed=true` 例外，是 opt-in）。

## 6. 不支持 / 已知限制

- **连续甩动 / 搬动 / 走动也可能被切成多个 rep**：当前信号上与真实连续组无法区分（测试里
  8 s、±8000 LSB 的摇晃在开关打开时切成 4 个 ~2 s、~1.14 m 的 rep，而不是 `tooLong`；默认
  `continuousRepsEnabled=false` 时回到 `tooLong`）。2026-12-15b 真会话也证实了这种误切。
  引擎没有"开始组/结束组"边界或质量
  模型；需要用户分组 / 后续质量模型来约束。已在现有 `testLongMovement...` 中锁定两种行为。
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
- **新字段的下游**：`MFXRepRecord` → `RepSummary` / 存档 / CSV / UI 的接线由 data 子任务
  负责（本任务不动 `Readings.swift`、`MFXSessionArchive.swift`、`MFXSessionRecorder.swift`、
  `MFXApp/**`）；本文件只保证引擎侧赋值。`MFXSessionArchive` 目前不序列化新字段。
- **未覆盖 / 后续**：L1 validation 重跑（默认连续切分是行为变更）；连续组质量模型/真值集
  （区分甩动）；顶后停顿、回弹的显式状态；`reversalSplit`（水平往返）；用真实杆数据验证
  MPV 的制动点与 a_lin 噪声；`docs/METRIC-CONTRACT.md`（`MFXRepRecord` 注释里的引用）若
  由 contract 任务补上，以本文 §4 的字段定义为准。

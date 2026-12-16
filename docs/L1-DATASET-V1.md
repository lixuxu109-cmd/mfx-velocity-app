# L1 数据集 v1 采集协议（L1-DATASET-V1）

> 状态：采集执行协议（v1，2026-12-16）。目标：为 [L1-ACCEPTANCE.md](L1-ACCEPTANCE.md)
> 定义的门限采集**两场**数据（`tune` + `validation`），并让真值、参考不确定度、
> 元数据和哈希足够完整，使 [bench/accuracy_bench.py](../bench/accuracy_bench.py) 能给出
> 可复跑的 `pass` / `fail` / `not_evaluable`。
>
> 配套文档：
> [L1-ACCEPTANCE.md](L1-ACCEPTANCE.md)（门限与判定规则，**唯一口径**）、
> [L1-BASELINE.md](L1-BASELINE.md)（2026-12-15b 基线）、
> [ERROR-BUDGET.md](ERROR-BUDGET.md)（传感器/采样侧误差预算，**不是参考预算**）、
> [bench/README.md](../bench/README.md)（manifest 与真值 CSV 格式）、
> [GYRO-CALIBRATION.md](GYRO-CALIBRATION.md)（受控滚动标定的背景）、
> [VIDEO-CALIBRATION.md](VIDEO-CALIBRATION.md)（旧版通用拍摄标准，**不是 L1 验收协议**）。
>
> 本文只写 L1 数据集 v1 的采集与真值提取。与 `VIDEO-CALIBRATION.md` 冲突之处，
> 做 L1 验收时以本文和 `L1-ACCEPTANCE.md` 为准；旧文保留作一般性参考。
> bench、App、`Sources/`、README 的改动不在本文范围内。

---

## 0. 一分钟版

| 项 | 要求 |
| --- | --- |
| 数据角色 | 两场独立采集：`tune`（调参）与 `validation`（验收）。**validation 只跑一次，冻结后不改任何参数、不删 rep、不改真值算法。** 最好不同日；重新装夹要按标记复位，装夹状态写进记录。 |
| 帧率/镜头 | 原生 **240 fps**（不是 30 fps 播放容器，也不是 120 fps 升格）；手机主摄 **1×**；横屏 1080p（或支持 240 fps 的 4K）；三脚架固定，**镜头光轴水平且垂直于运动平面**（纯侧视），机距 2.5–3 m，镜头高度=行程中点。 |
| 曝光/对焦 | 长按锁定 AE/AF；快门 ≥ **1/1000 s**；关 HDR、关防抖/电影效果、关自动夜景；固定白平衡；背景干净、均匀顺光。 |
| 参考尺 | 运动平面内、**与追踪目标同深度**的刚性标尺：**优先 1 m 行程尺/两条 450 mm 杠铃片叠放（900 mm）**；最低 450 mm 杠铃片（A3 硬板只有在预算通过时才算）。**不能**把挂在杆端的杠铃片、贴墙 A3、或杆几何当成传感器平面的尺。 |
| 追踪目标 | 贴在传感器盒正对镜头一面、直径 **40–60 mm** 的哑光黑白圆标；圆心即目标；自动亚像素跟踪 + 人工抽查。 |
| 采集顺序 | `5 s 静止` → `3 次 4–6 cm 对齐小跳` → `3 s 静止` → `受控滚动段（水平 2 s→30° 1.5–2 s→保持 2 s→回 0→水平 2 s；可选反向/45°）` → `2 s 静止` → `1 次正常速度 guard rep（触发原始包存档）` → `3 慢` → `5 正常` → `3 快` → `5 s 静止`。共 **12 组**：guard 1 + slow 3 + normal 5 + fast 3。 |
| 动作要求 | 12 组（含 guard）同目标幅度（用触箱/限位销等深度提示）；**最低点不停顿**（turnaround ≤0.2 s）；每组之间静置 **≥2 s，建议 3 s**；全程不要把杆放回架上、不要按“清空本次训练”。 |
| 真值 | 240 fps 原生帧 + 亚像素圆标轨迹；最低/最高点用局部二次拟合做**亚帧**定位；均速=升段位移/升段时长；峰值用**固定 SG 导数窗口**（默认 n=13 帧、2 阶、240 fps），不用旧 25 ms/120 Hz 口径。 |
| 参考充分性 | 每个指标族参考不确定度 ≤ 目标/3（见 §2）。幅度 MAE 门限要求 **u_amp ≤1.67 mm**（最差组 ≤3.33 mm）；均速 **≤0.0067 m/s**；峰值 **≤0.0167 m/s**。不满足 → 该项 `not_evaluable`，整体不能宣布 L1 通过。 |
| 交付 | 原始 `.mov`（不转码/不剪辑）+ App `sessions/mfx_*.json`/`.csv` + `video_truth.csv` + `capture_record.json` + `bench/manifests/<dataset>.json`；全部 SHA-256；视频不入 git，另备份。 |

---

## 1. 目的、范围、非目标与旧文档的关系

### 1.1 目的与范围

- 采集一个**参考充分**、**调参与验证分离**的小数据集，回答 L1 的三个问题：
  1. App 的幅度（ROM）、向心均速、峰值速度相对视频真值的误差是否达到
     [L1-ACCEPTANCE.md](L1-ACCEPTANCE.md) 的门限；
  2. 漏抓/多抓是否为 0，同幅度组 CV 是否 ≤3%；
  3. 受控滚动段的陀螺仪标度/符号/零偏是否足以支撑冻结配置（作为调参输入；
     validation 只做独立验证，不用 validation 拟合）。
- 数据范围（v1）：**一名受试者、一个动作（深蹲）、一个负荷、一个装夹位置/方向、
  一个目标幅度、三档速度（慢/正常/快）+ 受控滚动段**；两场（tune/validation）。
- L1 是**内部工程验收线**，不是对外精度声明；通过只对本数据集、本参考、
  本设备/装夹/配置有效。跨人、跨负荷、跨幅度、跨装夹的泛化不在 v1 的单场结论内。

### 1.2 非目标

- 不做 L2/L3（拉线/激光/Vicon/计量级参考），不追 100×；
- 不做多受试者、多负荷、多动作的总体精度研究（后续数据集）；
- 不改 App UI/算法/bench 代码；不修改其他文档；
- 不用视频真值反向拟合陀螺仪 scale 或 App 参数，再在同一场报“验证通过”；
- 不把“显示精度”“CSV 小数位”当作参考不确定度。

### 1.3 与 `VIDEO-CALIBRATION.md` 的关系

旧文是**通用拍摄/标点指南**，在以下方面**不能**直接用于 L1 验收：

| 旧文/旧数据 | L1 v1 的处理 |
| --- | --- |
| 120 fps 也可接受；旧数据是 120 fps 源 | **必须 240 fps 原生**；120 fps 的帧时刻/峰值不确定度不满足 `u_peak ≤0.0167 m/s`。 |
| “450 mm 杠铃片/A3 与杆同平面”；旧数据实际用 2200 mm 奥杆几何反推比例尺（±5%） | 参考尺必须**在运动平面内、与追踪目标同深度**；杆几何、杆端杠铃片、贴墙 A3 都不能直接当传感器平面的尺（§3.2）。 |
| 标尺误差估计按“450 mm/1200 px、人工 ±1–2 px → ±0.7–1.5 mm” | 在 1080p、2.5–3 m、1× 主摄下，450 mm 实际只有约 **215–260 px**；人工 ±1–2 px 已不够；必须亚像素拟合 + 深度/均匀性校验（§3.3、§6）。 |
| 峰值真值用 120 Hz 轨迹 + 25 ms 高斯平滑（±0.05 m/s） | 改用 240 fps + 预注册的 SG 导数窗口；旧口径的峰值误差本身超过 L1 参考预算（§6.5）。 |
| 验收写的是幅度 SEE/偏差、均速 SEE、5 组 CV | 以 `L1-ACCEPTANCE.md` 的 MAE、最差组、峰值 MAE、漏/多抓、同幅度组 CV 为准；旧数字不可与 L1 报告相减当“改进”。 |
| “App 被杀也不丢” | 原始包只在**至少保存一组 rep 后**才写入 JSON 侧车；受控滚动段后必须先做 guard rep，且要确认“已自动存档”（§4.6）。 |
| 对齐信号 5–10 cm 小跳 | 引擎最小动作幅度 0.08 m；5–10 cm 的小跳有被计成 rep 的风险。v1 用 **4–6 cm、3 次**，并在第一次 rep 前确认 App 仍为 0 组（§4.3）。 |
| 单机方案（App 切后台拍视频） | 当前 `Support/Info.plist` 有 `bluetooth-central` 后台模式，可作为单机兜底；L1 优先**两台设备**（一台拍视频、一台跑 App 并保持前台），避免后台挂起/丢包（§3.1）。 |
| 旧文引用 `mfx-web/calib.html`、`bench_compare.py`、`lab-benchmark-verification.md` | 这些工具不在当前仓库；v1 的真值是外部生成的 `video_truth.csv`，格式见 §6.7；bench 只负责回放与判定（§8）。 |

**一句话：旧文可以告诉你“怎么拍慢动作”，但不能告诉你“这把尺是否够准”。**
L1 v1 的核心是参考尺的平面/深度/像素和真值口径，不是帧率一个参数。

---

## 2. L1 门限、参考充分性与调参/验证分离

### 2.1 门限（与 `bench/l1_gates.json` 一致）

| 指标 | 定义 | 门限 |
| --- | --- | --- |
| 幅度 MAE | 每组 `abs(App 幅度 − 视频幅度)` 的平均 | ≤ 5 mm |
| 幅度最差组 | 各组幅度绝对误差的最大值 | ≤ 10 mm |
| 向心均速 MAE | 每组 `abs(App 向心均速 − 视频向心均速)` 的平均 | ≤ 0.02 m/s |
| 峰值速度 MAE | 每组 `abs(App 峰值 − 视频峰值)` 的平均 | ≤ 0.05 m/s |
| 漏抓 / 多抓 | 按 rep index 配对后缺失 / 多出的组数 | 0 / 0 |
| 时间配对错位 | 真值 bottom→top 时间窗未落在对应 App rep start–end 内（容差 ±0.1 s）的组数 | 0 |
| 同幅度组幅度 CV | `stdev / mean`（样本标准差，n−1），仅限 manifest 声明的 `sameAmplitude` 组 | ≤ 3% |

**bench 的 App 数值来自原始包回放，不读 live 会话 CSV 的汇总列，也不读旧 `app_*` 列。**
`role` 不是 `validation` 的采集，所有门限状态恒为 `informational`；只有
`role=validation`、参考充分、重复性组有效，且所有门限都为 `pass/fail` 时，
`eligible=true`。任一项 `not_evaluable` 都不能宣布 L1 通过。

### 2.2 参考充分性

每个指标族必须满足：

```
参考不确定度（标准不确定度，k=1） ≤ 该门限目标 / 3
```

| 指标族 | 门限目标 | 参考不确定度上限 | 说明 |
| --- | ---: | ---: | --- |
| 幅度（MAE） | 5 mm | **1.667 mm** | 要让 MAE 门限可评估，`u_amp` 必须 ≤1.667 mm。 |
| 幅度（最差组） | 10 mm | 3.333 mm | 若 `u_amp` 在 (1.667, 3.333] mm，最差组可评估但 MAE 为 `not_evaluable`，整体仍不可通过。 |
| 向心均速 | 0.02 m/s | **0.0067 m/s** | 绝对值；按每个 rep 的均值/时长计算后取最大。 |
| 峰值速度 | 0.05 m/s | **0.0167 m/s** | 绝对值；按每个 rep 的峰值计算后取最大。 |

- 参考不确定度是**真值侧的实际误差**：比例尺、离面/深度、镜头畸变/透视、标尺
  拟合、目标跟踪、帧时刻、亚帧端点、峰值平滑、滚动快门等，不是传感器显示精度。
- Manifest 里每个族只填**一个**数：默认填**所有 rep 中最大的合成标准不确定度**；
  逐 rep 数值与分项写在 `capture_record.json` 和真值 CSV 的可选列里。
- **先算参考预算，再看 App 误差。** 预算不达标时不能“先看结果再决定是否报参考不足”；
  应在采集后、对比 App 前把预算填进 manifest，并由 bench 给出 `not_evaluable`。
- 参考预算的计算、参数与算例见 §6.6。

**参考等级（建议口径，bench 不强制，但 manifest 必须如实填）：**

| 等级 | 含义 |
| --- | --- |
| **A** | 240 fps 原生、运动平面内且与目标同深度的刚性标尺、自动亚像素跟踪；三个指标族的 `u` 都 ≤ 目标/3。**v1 的参考目标为 A；最终以参考不确定度数值判定，grade 只是来源标签。** |
| **B** | 240 fps/同平面尺基本满足，但至少一个族 `u` 在 (目标/3, 目标/2]，或真值只做了部分人工/半自动校验；可用于调参/诊断。 |
| **C** | <240 fps、无同平面尺（杆几何/墙面）、仅人工端点、峰值口径不稳定（如旧 25 ms/120 Hz）；只能作 development。 |

2026-12-15b 是 **C**（120 fps、无同平面尺、±5% 杆几何、25 ms 峰值），只能用于
复现基线/暴露问题；**不能**作 L1 验收，也不要用它来拟合 v1 的参考口径。

### 2.3 调参（tune）与验证（validation）分离

| 角色 | 用途 | 能判 L1？ |
| --- | --- | --- |
| `tune` | 拟合/比较陀螺仪 scale、零偏、符号、行程 scale、算法窗口/阈值/峰值处理；选择冻结配置 | 否（`informational`） |
| `validation` | 冻结代码与配置后的独立采集；只跑一次预注册分析 | 是（前提：参考充分、CV 组有效） |

硬性规则：

1. **两场独立 session**：`tune` 与 `validation` 各一个 JSON 会话文件；最好不同日。
   重新装夹必须按标记/方向复位并记录；若装夹位置/方向变了，validation 同时是
   装夹迁移测试，仍只能用 tune 冻结的配置，**不能用 validation 重新标定/拟合**。
2. **先冻结，后 validation**：冻结项至少包括 App 构建/commit、陀螺仪
   `enabled/scale/signs`、行程 scale（若在测试范围内）、真值提取工具/版本、
   SG 窗口/端点规则、峰值口径、重复性组、排除规则（默认不排除）。
   冻结记录写进 manifest/capture record；validation 采集开始后不再改动。
3. **validation 上不允许**：调参、换窗口、改阈值、改真值算法、删除/重编号 rep、
   因结果不好而重跑同一场。失败就保留数据，回到新的 `tune` 场，再拍新的
   `validation`（V2）。
4. **tune 场上不要用 validation 的真值调参**；调参集自己的真值也应按本协议
   提取（参考等级尽量 A/B），但结论只作诊断。
5. **陀螺仪**：tune 的滚动段可用于拟合 scale/零偏/符号；validation 的滚动段
   **只做独立验证**。validation 主配置的 `gyroScale` 必须来自 tune 冻结值，
   与 App 实际启用值一致（§8.2）。
6. **真值算法**：真值提取（跟踪、SG 窗口、端点、滚动快门处理）在 `tune` 与
   `validation` 使用同一版本；不能在 validation 上看过 App 误差后再改真值口径。

### 2.4 重复性组（CV）

- **声明组 = 正式 normal 块 5 组**（本协议 rep index **5–9**，见 §4.1），
  在 manifest 中写 `repeatability: {reps: [5,6,7,8,9], sameAmplitude: true,
  truthAmplitudeCv: <算出的值>}`。
- 只对声明组计算 App 幅度 CV；bench 同时要求：
  - 组内 ≥3 组（本协议 5 组）；
  - `sameAmplitude` 必须为 `true`；
  - 真值幅度 CV ≤3%，否则该组无效（`not_evaluable`），不能拿 App 的 CV 背锅。
- **慢/正常/快混合的整场 CV 没有意义**，不能作为 L1 指标；guard rep（post-roll
  存档触发组）也不放进 CV 组。慢/快块仍要配对，并计入 MAE/最差组/漏多抓。
- CV 公式：样本标准差 `stdev`（n−1）除以均值；bench 用 App 回放幅度；
  真值 CV 由 bench 从真值 CSV 的 `video_distance_m` 重算，manifest 里的
  `truthAmplitudeCv` 只作人工核对。
- 所有 12 组应使用**同一目标幅度**（同一站姿高度、同一最低点深度提示），
  这样慢/快的速度对比才干净；若受试者在 slow/fast 无法保持同幅度，record 真值
  并报告；normal 5 组仍必须满足真值 CV ≤3%。

### 2.5 两场在 manifest 里的位置

- 一个 `bench/manifests/<dataset>.json`（schema 1）里放两个 capture：
  `role: "tune"` 与 `role: "validation"`；validation 捕获的 production 配置是
  **唯一 primary run**；tune 可带若干非 primary 的对比 run。
- 每个 capture 的 `reference`、`repeatability`、`video`、`truth`、哈希都要填；
  tune 的参考也按实际填（不能因为“只是调参”就虚报 A）。
- 具体字段与样例见 §5；bench 的判定规则见 [bench/README.md](../bench/README.md)。

---

## 3. 机位、参考尺与追踪目标（几何是成败关键）

### 3.1 坐标与“纯侧视”

设：

- **X** = 杠铃长轴（从杠铃中心指向远离受试者的一侧；相机在 X 轴一侧）；
- **Y** = 受试者前后方向（侧视画面里的水平方向）；
- **Z** = 竖直方向（画面里的垂直方向）。

纯侧视 = 相机在 X 轴上，光轴沿 X（水平、垂直于矢状面），图像平面 ≈ Y-Z；
杠铃中心/传感器目标的运动平面是矢状面（Y-Z 平面，x ≈ x_target）。
这样：

- 目标的竖直运动在图像平面内，**深度基本不变**；
- 相机水平（不俯仰）时，竖直比例尺在上下方向恒定；
- 相机偏航 α 对“目标自身竖直运动”的比例尺影响很小（目标 Y 不变、深度不变），
  但会让**水平错开的标尺**产生深度差 `Δz ≈ ΔY·sinα`；所以必须用激光/卷尺
  实测“目标面—标尺面”的深度差，而不是假设“都在同一侧视画面里就同平面”。

**不要用斜机位 + 杆几何反推比例尺**（2026-12-15b 的做法）。斜机位会同时引入
Y 方向的深度变化、杆两端不同比例和杆倾斜耦合；L1 的 1/3 参考预算下不可用。

### 3.2 三个最常见的“假同平面”

| 做法 | 问题 | 结论 |
| --- | --- | --- |
| 把 450 mm 杠铃片挂在**近端**杆上，跟踪**杆中心**传感器，用片直径当比例尺 | 近片比传感器近约 0.5–0.7 m；在 D=2.8 m 时，片的像素比例比传感器平面大约 0.65/2.8 ≈ **23%**。用片尺直接算 ROM 会系统性偏小约 20–25%（不是 5%）。而且近片会挡住杆中心/传感器。 | **禁止**。要么把尺放到目标同深度（独立支架）；要么按 §3.6 配置 B，把传感器也放到近端、用同平面目标并做深度修正；杆中心传感器 + 近片尺不成立。 |
| 把 A3 打印纸**贴在墙上**，认为“背景平面就是运动平面” | 墙在受试者身后（Y 方向或更深），不在矢状面；侧视时与运动平面不同深度/不同朝向；透视误差可达 5–20%。 | **禁止**。A3 必须固定在刚性板上、放在运动平面内、与目标同深度；否则不用。 |
| 把 450 mm 片挂在**远端**或杆两端，用杆几何（2200 mm）反推 | 远端更远；杆两端不同深度；杆倾斜/透视未知；旧数据整体 ±5%。 | 只能作**交叉检查**（与平面尺相差应在 ~1% 内）；不能作 L1 真值。 |

**正确的参考尺位置：** 在目标所在的矢状面内、与目标**同深度**（激光实测差 ≤3 mm，
或按实测深度修正），放在目标轨迹的**前方或后方**（Y 方向偏移约 0.4–0.7 m，即画面
里在受试者旁边，不遮挡目标/杠铃），高度中心 = 行程中点。这样它和目标是同一平面、
同一深度，且在画面中央区域；不需要把尺挂到杆上。**它不必是受试者正在举的那块片**；
它是一把独立的、可见的、刚性的尺（450 mm 标准片 / 1 m 行程尺 / A3 硬板均可）。

### 3.3 参考尺选型与分辨率

1080p、1× 主摄（等效焦距约 26 mm；按旧数据反推 `f_px ≈ 1440 px`；实际以画面实测为准）：

| 距离 D | 450 mm 片竖直像素 N | 1 px 约 | 1 m 尺竖直像素 N | 1 px 约 |
| ---: | ---: | ---: | ---: | ---: |
| 2.5 m | ~259 px | 1.74 mm | ~576 px | 0.78 mm |
| 2.8 m | ~231 px | 1.95 mm | ~514 px | 0.97 mm |
| 3.0 m | ~216 px | 2.08 mm | ~480 px | 1.04 mm |

- **最低配置**：450 mm 标准片（或 400 mm 印刷 A3 硬板）在 1080p/2.5–3 m。450 mm
  只有 ~230 px；边缘拟合每边 ±0.25 px 时，比例尺相对不确定度约 0.15%；加上深度/
  均匀性/端点和滚动快门，**刚好卡在 u_amp ≈1.67 mm 的边界**（§6.6 场景 A/B）。
  任何“人工 ±1–2 px 点边缘”的做法都不够。
- **稳健配置（推荐）**：**1 m 刚性行程尺**（或两条 450 mm 片叠放成 900 mm 跨度，
  固定在同一刚性板上）放在运动平面内、与目标同深；竖直跨距 ≥900 mm。1080p 下
  比例尺误差约减半，预算到 u_amp ≈0.8–1.2 mm，给跟踪/端点留余量。
- **4K/240 fps**（若相机支持）也能把 N 翻倍，效果接近 1 m 尺；但 iPhone 13 Pro 等
  机型的 240 fps 是 1080p，不要用 4K/120 冒充 240 fps。
- **A3 打印板不是首选**：400 mm 印刷跨度在 1080p/2.8 m 只有 ~206 px，比 450 mm
  片还差；只有“1 m 尺/4K 不可得”且 A3 为刚性板、在平面内、亚像素拟合时才考虑。
  贴在墙上的 A3 直接判不合格。
- 标尺材质：哑光、高对比、无褶皱/反光；450 mm 片用标准片；1 m 尺可用钢尺/铝型材尺/
  打印后贴刚性板（打印跨度要有校准/实测）；A3 必须整张裱在硬板上。

### 3.4 标尺测量方法（决定比例尺）

1. **放置**：尺面竖直、正对镜头（法线与光轴平行；不倾斜/不旋转）；尺中心高度 =
   行程中点；尺面与目标面深度差用激光测距/卷尺实测记录。
2. **深度校验**：用激光测距仪（或卷尺 + 基准点）测“相机到目标面”和“相机到尺面”
   的距离 `D_target`、`D_scale`（沿近似光轴方向），记录 `Δz = D_scale − D_target`。
   目标：`|Δz| ≤3 mm`。若 `|Δz|` 更大，按 `s_target = s_scale · (D_target/D_scale)`
   修正（注意方向：尺更远则尺的 mm/px 更大，乘数 <1；用垂直直径）；记录修正与
   残余不确定度。
   超过 ~10 mm 或无法可靠测量 → 换位置/重拍；不要硬用。
3. **竖直直径**：因为被测运动是竖直的，且偏航只会压缩水平方向，**用竖直跨距**
   （450 mm 片的竖直直径，或 1 m 尺/ A3 上两个标记的竖直距离）定比例尺。
   尺面不竖直/相机俯仰才会压缩竖直方向；用水平仪/画面中竖直线（门框、立柱）检查
   画面竖直，并确认镜头高度在行程中点、无俯仰。
4. **像素测量**：在静止段取 ≥5 帧（建议 30–120 帧平均），用亚像素圆/椭圆拟合或
   双边缘拟合测得 `N_px`；计算 `s = span_mm / N_px`（mm/px）。记录：
   `N_px`、帧数、拟合残差（px）、半径/长轴/短轴、水平与竖直直径比
   （应 ≈1.00；>1.5% 说明尺面倾斜或镜头畸变/偏航，需排查）、每边边缘不确定度
   `u_edge_px`（目标 ≤0.25 px；≥0.5 px 则 450 mm/1080p 基本超预算）。
5. **均匀性检查（强烈建议；450 mm/1080p 必做）**：在开拍前，把尺先后放在
   **站姿高度、行程中点、最低点高度** 各静置 ≥2 s（或直接用 1 m 尺覆盖行程），
   分别测 `px/mm`；三者差异应 ≤0.2%（或按实测做高度修正）。这一步同时覆盖
   镜头畸变、俯仰透视和竖直比例尺随高度的变化。把结果写进 `capture_record`。
6. **人工复核**：至少一次用十字光标/圆拟合叠加确认竖直直径两端；记录人工与自动
   的差；人工只作复核，不替代亚像素拟合。

> 比例尺误差是幅度误差的乘法项；深度误差在 D=2.8 m 时 3 mm ≈0.11%、10 mm ≈0.36%。
> 对 750 mm 行程，0.1% 就是 0.75 mm。**不要把“差不多同平面”写进记录。**

### 3.5 追踪目标

- **推荐**：直径 40–60 mm 的**哑光黑白圆标**（黑圆 + 白底/白环；或白圆 + 黑底），
  贴在传感器盒**正对镜头的一面**，圆心尽量接近加速度计/盒中心；刚性、不翘边、
  不反光。圆标图案绕其圆心旋转时圆心不变（不会像 logo/边沿那样因滚转产生视觉
  质心漂移）；但盒子本身绕杆轴的公转是传感器真实运动的一部分，应被跟踪（见下）。
- **为什么不是“跟踪盒子的轮廓/logo”**：盒体随杆滚动时，logo/边沿会转动，视觉
  质心会漂；旧报告已观察到“白色标识从顶面转到侧面”。圆标中心更稳定。若只能跟
  盒体，必须用对称中心并人工抽查；不要跟一个不对称的图案/角点。
- **目标平面**：圆标所在平面（传感器盒正面）就是“目标面”；参考尺面要与它同深度。
  盒子绕杆轴滚动时，正对镜头点的 X 深度基本不变（绕 X 轴旋转），但 Y/Z 会变；
  圆标轨迹就是传感器盒的真实轨迹，作为 App 的对比真值是正确的（App 测的正是
  传感器处的运动，包括滚动带来的分量）。
- **不要**在杆端/杠铃片上贴目标来替代传感器目标，除非传感器也装在同一近端区域；
  否则杆倾斜（两端高度差）会使“端部轨迹 ≠ 传感器轨迹”：1° 杆倾角在 0.65 m
  半杆长上就是 ~11 mm，远超 L1 预算。
- **可见性**：若受试者加载的近端杠铃片挡住传感器/圆标，见 §3.6 的处理；不要
  让目标只露出半个或时有时无。
- **预检**：在 5 s 静止段对圆标做自动跟踪，要求逐帧圆心 `σ_y ≤0.30 px`（约
  0.5–0.6 mm；这是峰值预算的关键）且无跳点；跟踪叠加图人工抽查。若不达标，
  换更大/更高对比圆标、改善布光/对焦、避免反光或遮挡，再重来。

### 3.6 负荷、遮挡与装夹的决定（需 bench/user 确认）

纯侧视 + 杆中心传感器 + 近端 450 mm 杠铃片 = **近片会挡住传感器**；如果再把近片
当尺，还会引入 ~20–25% 的深度比例错误。v1 必须选一种自洽配置：

- **配置 A（推荐，几何最干净）**：用**空杆 20 kg**（或与 bench 约定的轻负荷，
  且**相机侧不装片**；不建议单侧加载），传感器按平时方式夹在杆中心，圆标可见；
  参考尺用独立支架放在运动平面内、目标同深度（450 mm 片或 1 m 尺）。**v1 的
  L1 结论限定在该负荷/装夹条件下**；在 manifest 里记录 `load_kg`、`plates`、
  `mount`。
- **配置 B（必须加载时的折中）**：把传感器装到**近端**（近片外侧/相机侧，或
  近片上方等能保证圆标可见的位置），圆标仍在传感器盒正面；参考尺用近片竖直
  直径（与目标深度差实测/修正）或同深度独立尺。杆倾斜对传感器与近片近似共同
  （都在近端）；但杆滚动时盒体绕轴轨迹与片中心不完全相同，且传感器与片仍有
  小段距离，因此必须记录装夹位置/深度修正，并在 **tune 重新做陀螺仪标定**；
  validation 用冻结配置。该结论只适用于该近端装夹，不能直接外推到杆中心装夹。
- **配置 C（杆中心传感器 + 必须加载 + 近片在相机侧）**：近片遮挡传感器，且
  杆中心与近片的杆倾斜不共模、深度差 ~20–25%，参考不合格，**不能用于 L1
  验收**；只能调参/开发。斜机位绕遮挡或杆几何反推都不解决 1/3 预算问题。

> 操作上最省事的是配置 A：把近端片卸掉、用空杆/轻杆做 v1 的滚动+速度块；如果
> 团队坚持加载，请先决定配置 B 并写进 manifest。**不要**在未决定时直接开拍，
> 否则可能整场真值作废。

### 3.7 相机与拍摄设置

| 项 | 要求 | 检查方式 |
| --- | --- | --- |
| 帧率 | **240 fps 原生**（源帧率，不是 30/60 fps 播放容器） | 拍完/开拍前用相机设置确认；导出后核对源帧数与真实时长（§6.1） |
| 镜头 | 主摄 **1×**；不用 0.5× 超广角，不用数码变焦 | 相机 UI 显示 1×；不要捏合变焦 |
| 分辨率/方向 | 1080p（或支持 240 fps 的 4K）；**横屏**优先（给尺的横向偏移留空间） | 画面同时容纳整个行程 + 尺 + 目标；参考 §3.3 |
| 机位 | 三脚架/固定支架；**纯侧视**，光轴水平且垂直于运动平面；机距 2.5–3 m；镜头高度 = 行程中点 | 用手机水平仪/三脚架水平泡；拍前用激光测距/画面检查；全程不碰三脚架 |
| 构图 | 站姿到最低点全在画面内；轨迹靠近画面中心 1/2；左右/上下留 ≥10% 边距；参考尺在旁不遮挡；背景干净、无移动的人/物 | 试拍 5 s 回看；确保圆标与尺都完整可见 |
| 曝光/对焦 | 长按锁定 AE/AF（对在圆标/杆上）；固定白平衡；避免逆光/频闪；均匀照明 | 拍前锁；录制中不重新对焦/不点屏幕 |
| 快门 | ≥1/1000 s（若相机可调；慢动作模式常自动，至少确认无拖影） | 看 240 fps 单帧圆标边缘是否锐利 |
| 关闭 | HDR、自动防抖/电影效果/运动模式、自动夜景、美颜/滤镜；不要用会变焦的“电影效果” | 相机设置逐项关；用“原片”/兼容性最佳格式（若可选） |
| 存储/电量 | 干净存储（240 fps 约 0.5 GB/min；本场 ≈2 min）；电量 >50%；关闭通知/低电量模式；散热 | 开拍前检查 |
| 设备数 | **优先两台**：一台拍视频，一台跑 App（前台）；App 手机不要切后台。单机兜底仅在 `bluetooth-central` 后台模式下验证过且录完 raw 完整时可用 | 记录 `video_device` 与 `app_device` |

**曝光/快门的实操说明（重要）：** iPhone 原生“慢动作”模式通常由系统自动决定曝光，
**没有独立的 1/1000 s 快门设置**，AE/AF 也不一定能像普通视频那样长按锁定。
若用原生相机，先确认能否锁 AE/AF；达不到 1/1000 s 时，**记录实际曝光/快门**
（从 EXIF/相机 App 读取），并把运动模糊计入跟踪误差：2 m/s × 1/240 s ≈ 8.3 mm
（对 40–60 mm 圆标仍可亚像素拟合，但比 1/1000 s 的 2 mm 差），实测静态/运动
跟踪噪声不达标就不要把它当 validation。要严格满足“240 fps + 锁 AE/AF +
快门 ≥1/1000 s”，应使用支持手动曝光的相机/第三方拍摄 App（并确认其 240 fps
是原生帧率），或改用可手动设快门/增益的相机。**不要**在记录里把 1/240 s 写成
1/1000 s；快门/曝光时间是参考预算的一部分。

**为什么 240 fps 是硬要求：** 240 fps 的帧间隔 4.17 ms；用亚帧端点拟合后，
端点时刻不确定度约 0.1–0.2 帧；在最快组（均速 ~1.8 m/s、升段 ~0.42 s）时，
均速的计时相对误差可压到 ~0.2–0.3%。120 fps 的帧间隔 8.33 ms，同样的亚帧精度
计时误差翻倍，叠加上滚动快门/比例尺后很容易超过 0.0067 m/s 的参考上限。
**不要用 30 fps 播放容器冒充 240 fps 源**（iOS 慢动作文件是 30 fps 容器 + 8×
慢放标记；必须提取原生 240 fps 帧，见 §6.1）。

### 3.8 滚动快门（iPhone CMOS）

手机 240 fps 是卷帘快门：同一帧内目标所在行越靠下，采样时刻越晚。若帧读出
1080 行/4.17 ms，行时间约 3.86 µs/行；目标从最低到最高跨 ~385 px 时，
时间间隔会偏 ~1.5 ms（在 0.42 s 升段上约 0.36%），且峰值速度会受时间弯曲影响
（约 0.3–0.5%）。处理方式二选一，必须在真值方案里预注册：

1. **校正**：记录每帧目标行坐标，按 `t_corr = t_pts + (row − row_ref) · τ_line`
   修正（读出方向/行时间需查相机或实测；不确定时不要臆造）；残余按 ~0.05% 计。
2. **不校正**：把滚动快门作为保守项计入预算：`u_rs_dt ≈ Δrow·τ_line`，
   `u_rs_peak ≈ 0.5%·v_peak`（240 fps/1080p 的保守值）；若预算因此超限，
   优先改校正，而不是把项删掉。

全局快门相机此项为 0；若用相机（非手机），记录型号/快门类型。**旧 120 fps 数据
没有单独处理滚动快门，这也是旧峰值不确定度 ±0.05 m/s 的来源之一。**

---

## 4. 采集脚本（精确顺序）

### 4.1 脚本总览

- 12 组：`guard` 1（正常速度，滚动段后触发原始包存档）+ `slow` 3 + `normal` 5 +
  `fast` 3。
- 推荐顺序（与 bench 的 rep index 对齐）：

| rep index | block | 说明 |
| ---: | --- | --- |
| 1 | `guard` | 滚动段后第一次正常速度动作；**触发原始包存档**；不计入 normal CV 组 |
| 2–4 | `slow` | 慢速 3 组 |
| 5–9 | `normal` | 正常速度 5 组；**重复性/CV 组**（manifest `repeatability.reps=[5,6,7,8,9]`） |
| 10–12 | `fast` | 快速 3 组 |

- 所有 12 组同一目标幅度（同一站姿高度、同一最低点深度提示），最低点不停顿；
  组间静置 ≥2 s（建议 3 s）。慢/正常/快仅节奏/速度不同。
- 这样安排同时满足：滚动段后先做正常 rep 触发存档（任务要求）、慢/正常/快块
  顺序、`normal` 块正好是 5 组连续 rep、bench 的重复性组只需填 `[5,6,7,8,9]`。
- 若团队坚持先 slow 再 normal，必须保证 roll 后先有一个正常 rep 作 `guard`；
  rep 编号/重复性组按实际改，manifest 写清楚；**不要在没有 guard 的情况下让
  roll 后的第一组变成慢速组**（否则 raw 要等到慢速第一组才存档，且第一组处于
  滚动恢复期，诊断价值差）。

### 4.2 时间线（以视频开始为 t≈0；App 会话从 5 s 静止前开始；各项可 ±1–2 s）

| 阶段 | 时间（约） | 动作 | App/检查 |
| --- | --- | --- | --- |
| 准备 | 拍前 | 架三脚架、装尺、装传感器、连接 App、锁 AE/AF、开 240 fps | 试拍 5 s 回看；确认圆标/尺可见、无遮挡；电池/存储 |
| 开场 | 0 s | **开始录视频**；受试者扛杆站在站姿位；App 手机保持前台、已连接并实时出数 | 视频开始后不要停；App 已有帧流 |
| 清零 | 约 1–2 s | 在 App 点**清空本次训练**（重置会话；保留设备标定/行程标定） | 确认只有本次会话数据；记下开始墙钟时间 |
| 静止/比例尺 | 2–7 s | **5 s 静止**：扛杆站姿，目标/尺不动 | App 重力学习 ≥1.2 s；视频测比例尺/静态跟踪噪声 |
| 对齐信号 | 7–10 s | **3 次小跳**（垂直 4–6 cm，约 1 s 一次；也可 3 次快速小幅提踵/下蹲回弹，幅度明显但 <8 cm） | 小跳要同时出现在视频和 App 波形里；**不要做成完整深蹲** |
| 静止 | 10–13 s | 3 s 静止 | **确认 App 仍为 0 组**；若小跳被计成 rep → 中止重拍 |
| 受控滚动 | 13–31 s | 1) 水平静止 2 s；2) 绕杆长轴**缓慢**滚到约 +30°（1.5–2 s）；3) 保持 2 s；4) 缓慢回 0（1.5–2 s）；5) 水平静止 2 s；6) 可选：反向到 −30°（或 +45°）保持 2 s，再回 0，水平静止 2 s | 保持杆高度/位置不动；**不要按“开始 5 秒标定”**；App 仍应为 0 组；记录各段大致时刻 |
| 恢复静止 | 31–33 s | 2 s 静止 | 确认 App 仍为 0 组；确认没有多抓 |
| guard | 33–37 s | **1 次正常速度深蹲**（连续下→上，最低点不停顿，回到站姿） | **确认 App 第 1 组出现、记录页显示“已自动存档 · mfx_…csv”（同名 `.json` 侧车）**；若没有 → 中止重拍（不要继续） |
| 慢块 | 37–60 s | 3 次慢速深蹲；每次后静置 3 s（≥2 s） | 每次看 rep 计数递增；节奏：升段约 1.2–1.6 s |
| 正常块 | 60–92 s | 5 次正常速度深蹲；每次后静置 3 s | rep 5–9；保持同幅度；CV 组 |
| 快块 | 92–108 s | 3 次快速深蹲；每次后静置 3 s | 升段约 0.35–0.5 s；保持同幅度；不要做成跳/甩 |
| 收尾 | 108–113 s | 5 s 静止（扛杆站姿） | 确认 App 总组数 = **12**（1 guard + 3 slow + 5 normal + 3 fast）；无多抓/漏抓 |
| 结束 | 约 113 s | **停止录视频**；App 手机回前台确认已存档；取回 JSON/CSV | 若组数不是 12 → 本场失败；保留数据、不要重编号，重拍 |

> 时间可随受试者调整；关键是**顺序、`guard`、静置、组数、不中途中止**。
> 视频要覆盖从 5 s 静止（至少包含比例尺/目标）到收尾静止的完整窗口；**不剪辑**。
> App 会话可以在视频开始后 1–2 s 再清零开始，对齐偏移由小跳算出（§6.4）。

### 4.3 对齐小跳

- 目的：给“视频时间 ↔ App 会话时间”一个清晰的共同事件，用于配对/QA 和
  把滚动段窗口映射到视频；**均速/峰值本身各自在视频/App 内计算，不依赖绝对偏移**。
- 做法：扛杆站姿，做 **3 次**快速小跳/快速提踵-回落，垂直幅度 **4–6 cm**；每次
  间隔约 1 s；落地后静止 3 s。幅度要**低于引擎最小动作幅度 0.08 m**（
  `minimumDistance`）且不要做成完整深蹲；若被计成 rep 则中止重拍。
- 视频里应能看到杆/传感器/圆标的 3 个竖直小峰；App 原始包 `a` 里应有对应
  加速度尖峰。用两条竖直加速度/速度序列做互相关，拟合 `offset` 与相关系数；
  残余建议 ≤1 帧（4.17 ms），至少做到配对无歧义。旧报告用连续小跳得到
  `offset=15.40 s`、r=0.98；v1 用 3 次清晰小跳即可。
- 如果小跳时圆标被身体/杆遮挡，换角度/减少幅度；不要省略对齐信号。

### 4.4 受控滚动段（陀螺仪标定/验证）

- **目的**：为 tune 拟合 EA04 陀螺仪 `scale`/零偏/符号（以及与加速度计重力方向
  的一致性），为 validation 独立验证冻结结果；不是测 ROM 的 rep。
- **位置/姿态**：扛杆站姿（不要中途上架/下架）；杆尽量水平、中心位置/高度不动；
  受试者双手/前臂缓慢旋转杆，**绕杆长轴**滚到 ~30° 并保持；有保护者更好。
  负荷要允许安全滚动（空杆或轻负荷；见 §3.6 的配置决定）。
- **时序**（建议）：水平静止 2 s → 慢滚到 +30°（1.5–2 s，匀速）→ 保持 2 s →
  慢回 0（1.5–2 s）→ 水平静止 2 s；**可选**：反向滚到 −30°（或 +45°）保持 2 s，
  再回 0，水平静止 2 s。总时长 12–22 s。
- **为什么加“回 0/反向”**：当前 App 的 5 秒标定只拟合“水平→+30°”一个正向倾斜，
  符号固定 `[1,1,1]`；回程/反向数据能暴露符号、轴间耦合、零偏漂移和迟滞，
  也给离线拟合多一个约束。旧 `GYRO-CALIBRATION.md` 说“保持 30° 不转回去是真正
  用到的一段”；v1 的离线拟合应使用**多段静止窗 + 双向**，不要只用单程。
- **不要按 App 的“开始 5 秒标定”按钮**（在采集会话中）：那会按固定 5 s 窗口
  拟合并自动启用/改变 `gyroscopeEnabled`，属于**调参/状态变更**；validation 中
  尤其禁止。若团队决定生产路径就是该 5 s 标定，请在**采集前**单独完成并记录
  结果（scale/residual/angle），再冻结（§8.2）。
- **App 行为检查**：滚动段不应产生 rep（慢滚/保持/回程的竖直位移与速度都远低于
  0.08 m / 0.12 m/s 门限；但滚动时盒体绕轴转动可能带来小的竖直分量）；若 App
  仍为 0 组，继续；若出现 rep，记录并中止重拍。
- **记录**：各段大致墙钟/会话时刻（±1 s 即可；bench/离线可用原始 `g`/`a` 与
  视频再精化）；`roll windows` 与拟合结果写进 capture record；若做视频滚转角
  校验（可选，盒面有非对称标记），记录角度/残差。
- **离线拟合**：取水平保持窗与倾斜保持窗（各取稳定段 ≥1 s，避开过渡），用
  加速度计重力方向夹角作角度参考、陀螺仪积分拟合 scale；零偏取水平窗；
  检查残差（App 判据 ≤2°，建议更严并记录）、正反向残差、符号一致性；
  具体工具/参数由 bench/离线方案确定并冻结。**validation 的滚动段只验证，
  不用于更新 scale。**

### 4.5 动作块

- **共同要求**：
  - 同一站姿高度、同一最低点深度；用**深度提示**（轻触箱子/凳子、架子限位销、
    地面标记/绳）让 12 组幅度一致；触箱要“触后即起”，**最低点不停顿**。
  - 连续下降→向心上升；**最低点 turnaround ≤0.2 s**；最低点/最高点的平台不要
    超过 ~0.1 s；若出现明显停顿，该组标记 `bottom_pause`，mean 口径会受影响。
  - 每组之间在站姿静置 **≥2 s，建议 3 s**（引擎：settle 1.2 s + arming 0.6 s）；
    不要说话/碰杆/调整站位；不要中途上架/下架（上架/下架会被当 rep）。
  - 保持相同站距/脚位；不要甩杆/弹杆；快速组不要离地跳。
  - 受试者状态/疲劳/疼痛/失误记录在 capture record；不要为了“过门限”重做单组。
- **三档节奏**（参考；实际以视频真值为准，不设硬性速度门限）：
  - **slow**：升段约 1.2–1.6 s，均速约 0.45–0.65 m/s；
  - **normal**：升段约 0.65–0.9 s，均速约 0.9–1.3 m/s（与旧数据 ~1.14 接近）；
  - **fast**：升段约 0.35–0.5 s，均速约 1.5–2.2 m/s；
  - 三档要**明显可区分**，但幅度/轨迹/站姿尽量一致；如果 fast 的峰值超过
    2.4 m/s 或 240 fps 下拖影明显，降低速度（参考预算会变差）。
- **计数核对**：guard 后应为 1 组；慢块后 4 组；正常块后 9 组；快块后 12 组。
  任何一次不对，当场记录；若最终不是 12 组，本场失败（不要删除/重编号）。
- **一次通过**：不中途 reset；不中途改陀螺仪/行程标定/夹持；不中途调相机。

### 4.6 App 原始包存档：必须知道的机制

当前 App（`MFXSessionArchive` / `MFXSessionRecorder`，2026-12-16 代码）：

- 会话 JSON 侧车 `schema=2`，保存在 App 的 `Documents/sessions/`，文件名
  `mfx_yyyyMMdd_HHmmss.json`（本地时间）；同目录有 CSV 汇总。保留最近 **30** 场，
  超出自动删旧；原始包上限 **60,000** 包（EA03+EA04 约 66–70 包/s，本场 ≈2 min
  约 8,000 包，够用；不要在一场里录 >10 min）。
- **只有至少保存了一组 rep 才会写文件**（`save` 在 `reps` 为空时直接返回）。
  写入时机（前提：`reps` 非空）：**每组 rep 结算后**、App 进入后台/终止时；
  `raw` 是**从会话开始累积**的，不是每组重开。也就是说：滚动段在 guard 之前，
  但 guard 结算时会把从会话开始到此刻的所有 `raw`（含滚动段）一起写入。
- 包率/时间基：EA03/EA04 实测约 **33.33 包/s**、每包 3 个连续样本（≈100 Hz）；
  设备计数器有效位宽为 **8 位**（高字节固定），当前代码已含 8 位回绕处理；
  `raw.t` 由包计数器重建。取回后用包计数器 + `arrival` 互验无丢包/长缺口；
  不要假设计数器是 16 位。
- **因此**：
  1. 滚动段后必须做 guard rep，并确认 UI 出现“已自动存档 · mfx_…csv”
     （记录页显示的是 CSV 名；同名 `.json` 侧车才是含 `raw` 的会话文件）；
     若没有 → 不要继续，重拍。
  2. 在 guard 之前不要按“清空本次训练”、不要让 App 被杀；否则滚动段 raw 丢失。
  3. 若在 guard 之前 App 被切后台，`archiveSession` 因 `reps` 为空不会写文件；
     raw 仍在内存，但被杀就丢；所以用第二台手机拍视频、App 保持前台。
  4. 中途 reset 会清空 `raw` 和 `reps`；整场只能开头 reset 一次。
  5. 取回后检查：`schema=2`；`reps` 数量 = 12；`raw` 含 `kind:"a"` 与 `"g"`；
     `raw` 覆盖从会话开始到最后一组之后；`startedAt`/`savedAt`/`device` 合理。
- `raw` 的 `t` 是**设备包计数器时钟**（EA03/EA04 各自计数器对齐到加速度计时间基），
  `arrival` 是**墙钟到达时间**（含 BLE 抖动/成簇）。做对齐/分段用 `t`；
  `arrival` 只作诊断。`reps[].start/end` 是墙钟 ISO；相对会话开始的 rep 时间
  与 `t` 同一时间基（`start − startedAt`）。这一点在旧文档里没有写清。
- `raw` 的 `t`/`arrival` 是相对会话起点；文件名用本地时间、`startedAt` 用
  ISO8601（UTC）——记录时写清时区，避免把文件名当成 UTC。
- 旧文档说“App 被杀也不丢”：**只对已经结算并触发过存档的会话成立**；
  guard 之前不成立。单机切相机拍视频时，App 进后台会调用一次存档（若已有 rep），
  但后台 BLE 可能被系统挂起/丢包；L1 不依赖单机方案。

**会话 JSON（schema 2）关键字段与核对：**

| 字段 | 含义 / 取回后检查 |
| --- | --- |
| `schema` | 必须为 `2`；含 `raw` 侧车。 |
| `device` | 传感器名称（`MFX-S-…`）；与 manifest `device`、capture record 一致。 |
| `startedAt` / `savedAt` | ISO8601（UTC）；`savedAt` 应晚于最后一组；记录时区与文件名。 |
| `reps[]` | `index` 1..12；`start`/`end`（ISO）、`peakVelocity`、`meanVelocity`、`distance`、`duration`、`descentDriveCycles`、`samples[{t,v,a}]`。**数值是 App 实时的（可能含行程标定）；bench 不用它们判定，而是回放 `raw`。** |
| `raw[]` | `{t, arrival, kind, counter, hex}`；`kind:"a"`=EA03，`"g"`=EA04；`t`=设备包计数器时钟，`arrival`=墙钟到达；检查两类都有、覆盖从会话开始到最后一组、无异常长缺口/重复。 |
| 文件名 | `mfx_yyyyMMdd_HHmmss.json`（本地时间）；与 `.csv` 同名；记录页“已自动存档”显示的是 `.csv` 名。 |

### 4.7 开始/停止与取回

1. **开始**：先确认视频设置与 App 连接；**先开视频**，再在 App 点“清空本次训练”
   开始本次会话；记录墙钟开始时间。App 手机保持前台。
2. **结束**：完成收尾 5 s 静止后停止视频；App 回前台，确认“已自动存档”和
   总组数 12；不要按 reset。
3. **取回**：按上一轮方式从设备容器取回 `Documents/sessions/mfx_*.json` 与
   `.csv`（Xcode → Devices and Simulators → Download Container；或 `devicectl`
   容器复制；App 未提供 Files 共享入口时不要指望在“文件”App 里看到）。取回后
   立刻复制到数据集目录并计算 SHA-256；**不要**在设备上留唯一副本（30 场保留
   会滚动删除）。
4. **视频**：用“存储为慢动作”/AirDrop/`devicectl` 取原文件；**不要**用相册
   编辑导出、不要裁剪/变速/转码/加水印；原始 `.mov` 的 SHA-256 写入 manifest。
   如果要做帧提取，从原始文件提取，保留原文件。
5. **备份**：原始视频（未入库，大）至少两份本地副本；JSON/CSV/truth/capture
   record/manifest 入库（bench/data/、bench/manifests/），并记录哈希。

---

## 5. 元数据、manifest 与文件保存

### 5.1 文件布局（Dataset v1）

建议：

```
analysis/<dataset>/<capture>/<原始视频>.mov            # 不入 git，本地备份 + hash
bench/data/<dataset>/<capture>/mfx_*.json              # App 会话（含 raw）
bench/data/<dataset>/<capture>/mfx_*.csv               # App 汇总（保留，不用于门限）
bench/data/<dataset>/<capture>/video_truth.csv         # 真值（§6.7）
bench/data/<dataset>/<capture>/capture_record.json     # 采集/几何/滚动/对齐/预算（§5.3）
bench/data/<dataset>/<capture>/truth_overlay/...       # 可选：抽查帧/叠加图
bench/manifests/<dataset>.json                         # bench manifest schema 1（§5.2）
bench/reports/<dataset>-*.{md,json}                    # bench 输出
```

- 视频不入 git（旧 149 MB 已是先例）；**必须记录它的路径、大小、SHA-256、是否入库**。
- JSON/truth/capture_record/manifest 体量小，可入库；路径写相对仓库根路径，与
  `bench/accuracy_bench.py --manifest` 的解析方式一致。
- 不要把原始视频转码后当原件；不要覆盖已冻结的 session/truth/manifest；
  任何更正都要新版本/新文件并说明。

### 5.2 bench manifest（`schema: 1`）

以 [bench/README.md](../bench/README.md) 为准；Dataset v1 的 capture 至少包含：

| 字段 | v1 要求 |
| --- | --- |
| `schema` | `1` |
| `dataset` / `title` / `description` | 数据集标识；description 写清“tune + validation、1 人/1 负荷/1 装夹/1 幅度、参考等级、是否可判 L1” |
| `captures[]` | 两个：`role: "tune"` 与 `role: "validation"`；各自 `id`、`session`、`sessionSha256`、`truth`、`truthSha256`、`truthColumns`、`reference`、`repeatability`、`video`、`device`、`notes` |
| `captures[].truthColumns` | 必须显式映射峰值列和时间列：`{"rep":"rep","distanceM":"video_distance_m","meanVelocityMps":"video_mean_mps","peakVelocityMps":"video_peak_mps","bottomSessionS":"video_bottom_session_s","topSessionS":"video_top_session_s"}`（默认值里的 `video_peak_mps_smooth25ms` 是旧口径，v1 不要用；缺时间列会使配对门限 `not_evaluable`） |
| `captures[].reference` | `grade`（A/B/C，如实）、`kind:"video"`、`fps:240`、`scaleMethod`、`amplitude` / `meanVelocity` / `peakVelocity` 的**合成标准不确定度**；推荐 `type:"absolute"`（幅度用 m，速度用 m/s），值取所有 rep 的最大；`notes` 写分项/逐 rep 范围 |
| `captures[].repeatability` | `reps:[5,6,7,8,9]`、`sameAmplitude:true`、`truthAmplitudeCv`（人工核对）、`notes` 说明 guard 不在 CV 组 |
| `captures[].video` | `path`（原始 `.mov` 路径）、`sha256`、`fps:240`、`resolution`、`lens:"1x main"`、`committed:false`、`notes`（容器/慢动作、提取方式、设备） |
| `runs[]` | `validation` 的 production 配置为唯一 `primary:true`；`config` 支持 `gyroEnabled`/`gyroScale`/`gyroAxisSigns`/`gyroOrderShift`/`travelScale`（默认 1.0=未加行程标定的核心引擎；若生产使用每台设备的行程标定，填冻结值）；tune 的诊断 run 可加，`primary:false` |

**提交示例（模板；`<...>` 为占位）：**

```json
{
  "schema": 1,
  "dataset": "2026-12-20-l1-v1",
  "title": "L1 Dataset v1: tune + validation, 240 fps, on-plane 1 m scale",
  "description": "Two captures (tune, validation), one subject/load/mount/amplitude, slow/normal/fast + controlled roll. Only the validation capture can pass or fail L1. Reference grade must be judged from the declared uncertainty, not this string.",
  "captures": [
    {
      "id": "v1-tune",
      "title": "Tune capture: roll fit + algorithm comparison",
      "role": "tune",
      "session": "bench/data/2026-12-20-l1-v1/tune/mfx_20261220_153000.json",
      "sessionSha256": "<sha256>",
      "truth": "bench/data/2026-12-20-l1-v1/tune/video_truth.csv",
      "truthSha256": "<sha256>",
      "truthColumns": {
        "rep": "rep",
        "distanceM": "video_distance_m",
        "meanVelocityMps": "video_mean_mps",
        "peakVelocityMps": "video_peak_mps",
        "bottomSessionS": "video_bottom_session_s",
        "topSessionS": "video_top_session_s"
      },
      "device": "MFX-S-004666",
      "video": {
        "path": "analysis/2026-12-20-l1-v1/tune/IMG_0001.mov",
        "sha256": "<sha256>",
        "fps": 240,
        "resolution": "1920x1080",
        "lens": "1x main",
        "committed": false,
        "notes": "240 fps source, extracted natively; 30 fps playback container not used."
      },
      "reference": {
        "grade": "A",
        "kind": "video",
        "fps": 240,
        "scaleMethod": "1 m rigid scale in the sagittal plane at target depth; vertical span; subpixel edge fit; laser depth delta; SG(13,2) peak; rolling shutter corrected",
        "amplitude": {"type": "absolute", "value": 0.0012},
        "meanVelocity": {"type": "absolute", "value": 0.0050},
        "peakVelocity": {"type": "absolute", "value": 0.0130},
        "notes": "Values are max per-rep combined standard uncertainty (k=1). Per-rep terms in capture_record.json."
      },
      "repeatability": {
        "reps": [5, 6, 7, 8, 9],
        "sameAmplitude": true,
        "truthAmplitudeCv": 0.0133,
        "notes": "Normal block only; guard rep 1 and slow/fast blocks are excluded from CV."
      },
      "notes": "Tune only; not eligible for L1."
    },
    {
      "id": "v1-validation",
      "title": "Validation capture: frozen production config",
      "role": "validation",
      "session": "bench/data/2026-12-20-l1-v1/validation/mfx_20261221_103000.json",
      "sessionSha256": "<sha256>",
      "truth": "bench/data/2026-12-20-l1-v1/validation/video_truth.csv",
      "truthSha256": "<sha256>",
      "truthColumns": {
        "rep": "rep",
        "distanceM": "video_distance_m",
        "meanVelocityMps": "video_mean_mps",
        "peakVelocityMps": "video_peak_mps",
        "bottomSessionS": "video_bottom_session_s",
        "topSessionS": "video_top_session_s"
      },
      "device": "MFX-S-004666",
      "video": {
        "path": "analysis/2026-12-20-l1-v1/validation/IMG_0002.mov",
        "sha256": "<sha256>",
        "fps": 240,
        "resolution": "1920x1080",
        "lens": "1x main",
        "committed": false,
        "notes": "240 fps source; different day from tune; mount checked against mark."
      },
      "reference": {
        "grade": "A",
        "kind": "video",
        "fps": 240,
        "scaleMethod": "same as tune",
        "amplitude": {"type": "absolute", "value": 0.0012},
        "meanVelocity": {"type": "absolute", "value": 0.0050},
        "peakVelocity": {"type": "absolute", "value": 0.0130},
        "notes": "Reference budget computed on this capture, before looking at app errors."
      },
      "repeatability": {
        "reps": [5, 6, 7, 8, 9],
        "sameAmplitude": true,
        "truthAmplitudeCv": 0.0133,
        "notes": "Normal block only; truth CV computed by bench from this truth CSV."
      },
      "notes": "Frozen config from tune; no tuning on this capture."
    }
  ],
  "runs": [
    {
      "id": "production",
      "title": "Validation primary run: frozen production config",
      "capture": "v1-validation",
      "primary": true,
      "config": {
        "gyroEnabled": true,
        "gyroScale": 0.0305,
        "gyroAxisSigns": [1, 1, 1],
        "gyroOrderShift": 0.0,
        "travelScale": 1.0
      }
    },
    {
      "id": "tune-compare-a",
      "title": "Tune comparison run (informational)",
      "capture": "v1-tune",
      "primary": false,
      "config": {
        "gyroEnabled": true,
        "gyroScale": 0.0305,
        "gyroAxisSigns": [1, 1, 1],
        "gyroOrderShift": 0.0,
        "travelScale": 1.0
      }
    }
  ]
}
```

> 例中 `amplitude.value` 的单位是 **m**（0.0012 m = 1.2 mm）；bench 的 `absolute`
> 幅度会乘 1000 转成 mm。`meanVelocity` 与 `peakVelocity` 为 m/s。若用 `relative`，
> bench 会用真值均值换算；为避免“相对值在快组低估绝对误差”，v1 推荐 absolute，
> 取逐 rep 最大值。
>
> `travelScale`：默认 `1.0`（未加行程标定的核心引擎）。**session JSON 不记录
> App 的 live 行程标定**；若生产 App 启用了每台设备的行程标定（记录页“行程标定”），
> 把冻结值填入 `travelScale` 并在 capture record 写 `travel_scale`；否则填 `1.0`
> 并在 manifest notes 说明“核心引擎、未含行程标定”。**不要拿 live App 的
> 标定后数值/travel-calibrated CSV 与 bench 回放结果直接对比。**

### 5.3 `capture_record.json`（bench manifest 之外的采集记录）

bench manifest 只消费判定字段；以下信息不会被 bench 自动校验，但**必须记录**，
否则无法复核参考预算/几何/滚动段/冻结状态。每个 capture 一份：

| 组 | 必填字段（建议） |
| --- | --- |
| 标识 | `schema:1`、`dataset`、`capture_id`、`role`（tune/validation）、`operator`、`subject_id`、`captured_at`（含时区）、`app_commit`、`app_build`、`truth_tool_version` |
| App 配置 | `app_device`/`ios`、`gyro_enabled`、`gyro_scale`、`gyro_residual_deg`、`gyro_angle_deg`、`gyro_source`（app-5s/offline-roll-fit/none）、`gyro_axis_signs`、`travel_scale`、`config_frozen_at`、`frozen_from_capture`（tune 的 id） |
| 传感器 | `device_name`、`firmware`、`hardware`、`mount_position`（如 bar-center / near-sleeve）、`mount_orientation`、`mount_mark`、`remounted_since_tune`、`target_location` |
| 动作 | `exercise`、`bar_kg`、`plates`、`load_kg`、`depth_cue`、`amplitudes_target_m`、`block_map`（rep→guard/slow/normal/fast） |
| 视频/几何 | `video_file`、`video_sha256`、`source_fps`、`container`、`resolution`、`lens`、`tripod`、`camera_distance_m`、`camera_height_m`、`level`、`ae_af_locked`、`shutter`、`hdr`、`stabilization`、`target_type`/`target_size_mm`、`target_depth_m`、`scale_type`、`scale_span_mm`、`scale_px`、`scale_px_per_mm`、`scale_fit_residual_px`、`scale_edge_u_px`、`scale_depth_m`、`depth_delta_mm`、`scale_tilt`、`uniformity_top_mid_bottom`、`occlusion_notes` |
| 对齐/分段 | `alignment_method`、`alignment_offset_s`（符号约定：`session_time = video_time + offset` 或反之）、`alignment_residual_frames`、`alignment_correlation`、各段/各 rep 的会话时间窗（`segments`）、`roll_windows`/`roll_fit`（scale/residual/angle/bias/sign check） |
| 真值 | `truth_file`、`truth_sha256`、`tracker`、`endpoint_method`、`sg_window_frames`、`sg_order`、`sg_window_ms`、`sg_sensitivity_mps`、`rolling_shutter`（corrected/uncorrected + 参数）、`first_peak_rule`、`manual_check`（谁/帧/偏差）、`per_rep_uncertainty`（amp/mean/peak 分项） |
| 冻结 | `frozen_config_sha256`、`frozen_plan_sha256`、`freeze_notes`、`exclusions`（默认空；任何排除必须提前声明并说明） |
| 异常 | `notes`（滑倒、相机碰、丢包、漏抓、多抓、rep 未达标、受试者失误等；**不要删数据**） |

`capture_record.json` 可包含 `reference_budget` 的完整计算表（每个 rep 的
`u_scale`、`u_end`、`u_dt`、`u_track_peak`、`u_smooth`、`u_rs` 与合成值），
manifest 的 `reference` 取其中最大合成值。**bench 不校验这个计算；它是人工可审计
的依据，必须保留。**

最小骨架（字段可按需增补；键名与上表一致）：

```json
{
  "schema": 1,
  "dataset": "2026-12-20-l1-v1",
  "capture_id": "v1-tune",
  "role": "tune",
  "operator": "<name>",
  "subject_id": "S01",
  "captured_at": "2026-12-20T15:30:00+08:00",
  "app_commit": "<git-sha>",
  "app_build": "0.2.0 (<n>)",
  "app_device": "iPhone 13 Pro",
  "ios": "iOS 17.x",
  "gyro_enabled": true,
  "gyro_scale": 0.0305,
  "gyro_residual_deg": 1.2,
  "gyro_angle_deg": 30.0,
  "gyro_source": "offline-roll-fit",
  "gyro_axis_signs": [1, 1, 1],
  "travel_scale": 1.0,
  "device_name": "MFX-S-004666",
  "firmware": "<fw>",
  "hardware": "<hw>",
  "mount_position": "bar-center",
  "mount_orientation": "<...>",
  "mount_mark": "<...>",
  "remounted_since_tune": false,
  "exercise": "squat",
  "bar_kg": 20.0,
  "plates_kg": [],
  "load_kg": 20.0,
  "depth_cue": "touch box at <height>",
  "amplitudes_target_m": 0.76,
  "block_map": {"guard": [1], "slow": [2, 3, 4], "normal": [5, 6, 7, 8, 9], "fast": [10, 11, 12]},
  "video_file": "analysis/2026-12-20-l1-v1/tune/IMG_0001.mov",
  "video_sha256": "<sha256>",
  "source_fps": 240,
  "container": "30 fps playback / 240 fps source",
  "resolution": "1920x1080",
  "lens": "1x main",
  "tripod": true,
  "camera_distance_m": 2.80,
  "camera_height_m": 1.20,
  "ae_af_locked": true,
  "shutter": "1/1000",
  "hdr": false,
  "stabilization": false,
  "target_type": "50 mm matte black circle on white card",
  "target_size_mm": 50,
  "target_depth_m": 2.80,
  "scale_type": "1 m rigid scale",
  "scale_span_mm": 1000,
  "scale_px": 514.3,
  "scale_px_per_mm": 0.5143,
  "scale_fit_residual_px": 0.12,
  "scale_edge_u_px": 0.25,
  "scale_depth_m": 2.801,
  "depth_delta_mm": 1.0,
  "scale_tilt": "<deg>",
  "uniformity_top_mid_bottom": [0.0, 0.0, 0.0],
  "occlusion_notes": "none",
  "alignment_method": "hop cross-correlation",
  "alignment_offset_s": 15.40,
  "alignment_offset_convention": "session_time = video_time + offset",
  "alignment_residual_frames": 0.4,
  "alignment_correlation": 0.98,
  "segments": {"static_scale": [2.0, 7.0], "hops": [7.0, 10.0], "roll": [13.0, 31.0], "guard": [33.0, 37.0]},
  "roll_windows": {"level_pre": [13.0, 15.0], "tilt_hold": [17.0, 19.0], "level_post": [21.0, 23.0]},
  "roll_fit": {"scale": 0.0305, "residual_deg": 1.2, "angle_deg": 30.0, "bias_lsb": [0, 0, 0], "sign_check": "pass"},
  "truth_file": "bench/data/2026-12-20-l1-v1/tune/video_truth.csv",
  "truth_sha256": "<sha256>",
  "tracker": "<tool/version>",
  "endpoint_method": "quadratic extremum over ±3 frames",
  "sg_window_frames": 13,
  "sg_order": 2,
  "sg_window_ms": 50.0,
  "sg_sensitivity_mps": 0.003,
  "rolling_shutter": {"corrected": true, "line_us": 3.86},
  "first_peak_rule": "first local maximum with rise >= 80% of max rise",
  "manual_check": "2 frames/rep; max auto-manual delta <= 1 frame / 1 px",
  "per_rep_uncertainty": {"note": "see truth CSV / budget worksheet"},
  "reference_budget": {"amplitude_mm": 1.2, "mean_mps": 0.0050, "peak_mps": 0.0130, "grade": "A", "pass": true},
  "frozen_at": "2026-12-20T18:00:00+08:00",
  "frozen_config_sha256": "<sha256>",
  "frozen_from_capture": "v1-tune",
  "exclusions": [],
  "notes": []
}
```

### 5.4 哈希与命名

- 每个 capture 记录：原始视频、session JSON、truth CSV、capture_record 的
  SHA-256（`shasum -a 256`）。manifest 的 `sessionSha256`/`truthSha256` 必须与
  文件一致；bench 会校验并在不一致时中止。
- 命名：`<dataset>` 如 `2026-12-20-l1-v1`；capture id 如 `v1-tune` /
  `v1-validation`；会话文件名沿用 App 的 `mfx_yyyyMMdd_HHmmss`；truth 文件名
  `video_truth.csv`。同一场不要覆盖；失败场保留并标 `failed`/notes，另拍新场。
- 冻结后任何文件变更都是新版本；不要“顺手修一下”validation 的 truth/manifest。

---

## 6. 真值提取（视频 → `video_truth.csv`）

> 本节由 `Tools/truth_extract.py` 实现（见 [TRUTH-EXTRACT.md](TRUTH-EXTRACT.md)）：
> 原生帧解码、圆标亚像素跟踪、亚帧端点、SG 峰值、参考预算，直接输出本节的
> `video_truth.csv` 与 `truth_qa.json`。bench 只读取 4 个数值列和 bottom/top
> 时间列（时间配对 QA），不做视频分割、跟踪或预算计算。**真值工具版本、参数、
> `truth_qa.json` 必须随 capture record 一起归档**；bench 无法替你发现跟踪错误。

### 6.1 视频帧：原生 240 fps、PTS、帧数

- 从**原始 `.mov`** 提取原生 240 fps 源帧；**不要**用 30 fps 播放容器、不要用
  “导出为 30 fps/快放/慢放”的文件。iPhone 慢动作通常是 30 fps 容器 + 源帧标记；
  用能读取源帧率/时间戳的工具（如 ffmpeg rawvideo/逐帧读取；`ffprobe` 查看源流），
  以实际源帧时间戳为准。
- 开机检查：`源帧率 = 240`、`帧数 ≈ 真实时长 × 240`（±1–2 帧）、分辨率/像素
  宽高比与录制一致；若工具给出 30/60 fps 或帧数=时长×30，说明你读到的是播放
  容器，**停止并换提取方式**。
- 每帧时间：优先用**原始帧 PTS**（秒）；若 PTS 不可得/非均匀，记录并评估；
  至少用 `frame_index / 240` 并验证没有丢帧/重复帧（例如用相邻帧差分/已知事件
  核对）。**不要**把容器播放时间当源时间。
- 时间基准：定义 `video_time`（源帧时间，秒，从视频开始）与 `session_time`
  （App 会话相对时间，`raw.t` 时间基）；用对齐信号拟合 `session_time =
  video_time + offset`（或反向，写清符号）。真值 CSV 里的 `video_bottom_s`/
  `video_top_s` 可用 `video_time`，但**必须**另写 `video_bottom_session_s`/
  `video_top_session_s`；配对以 rep index 为主，session 时间用于 bench 的配对
  QA 门限与分段/诊断。
- 记录：原始视频 SHA-256、源帧率、容器、分辨率、帧数、PTS 来源/工具版本；
  manifest 的 `video` 块 + capture record。

### 6.2 比例尺（从静止段到 mm/px）

- 用 §3.4 的方法：取 5 s 静止段中 ≥5 帧（建议 30 帧）对尺的**竖直跨距**做
  亚像素拟合，得到 `N_px`；`s_mm_per_px = span_mm / N_px`；记录拟合残差、
  边缘不确定度 `u_edge_px`、水平/竖直直径比、深度距离与修正、均匀性检查。
- 若尺与目标有实测深度差 `Δz`，按 `s_target = s_scale · (D_target/D_scale)`
  修正（尺比目标远时，尺的 mm/px 更大、乘数 <1；用垂直跨距）。记录修正前后与
  残余 `u_depth`；残余 >3 mm 当量时计入预算，不要忽略。
- 标尺位置/姿态检查：尺面竖直、正对镜头、无倾斜；用画面竖直参考（门框/立柱）
  检查相机无滚转；用水平仪/水平参考检查镜头无俯仰；镜头高度≈行程中点。
- 若做均匀性检查：用站姿/中点/最低点三处（或 1 m 尺覆盖）的 `px/mm` 拟合
  高度修正或给出 `u_uniformity`；记录三点值。
- **不要用人工点两个边缘作为最终比例尺**：在 1080p/450 mm 下，人工 ±1–2 px
  会让比例尺不确定度到 0.8–1.7%，幅度参考直接超 1.67 mm；人工只用于复核。

### 6.3 目标跟踪（自动 + 人工抽查）

- 跟踪 §3.5 的圆标：每帧对圆标做亚像素圆心拟合（圆/椭圆拟合、质心+边缘拟合
  均可；方法/参数固定并记录）。输出 `y_px(frame)`（图像坐标，向下为正）、
  每帧拟合残差/半径；剔除明显跳点（遮挡、反光）并记录；**不要静默插值/平滑
  掉运动段**（除了预注册的 SG 用于峰值，位置轨迹本身不应被重滤波）。
- 用源 PTS；记录每帧 `frame_index`、`t_video`、`y_px`、`row_px`、拟合质量。
- **静态噪声**：5 s 静止段内 `y_px` 的标准差 `σ_y ≤0.30 px`（约 0.5–0.6 mm；
  1080p、2.8 m 下）；同时检查有无慢漂移（静态段趋势）。不达标 → 改进目标/
  布光/对焦，或换 1 m/4K 配置；不要带病进入验收。
- **运动段残差**：对位置轨迹做局部平滑，计算 `RMS(y − y_smooth)`；若 >0.6 mm
  （约 0.3 px），峰值预算中的 `u_track_peak` 会超；需记录并重新评估预算。
- **人工抽查**：每组至少抽查 bottom、mid、top 各 1 帧（可叠加到图上）：
  圆心是否在圆标中心、有无被遮挡/跟到杆/背景、bottom/top 是否在正确的物理帧；
  人工点 bottom/top 与自动端点比较：帧差 ≤1 帧、位置差 ≤1 px（约 2 mm）为通过；
  若自动明显偏，修跟踪后重跑真值（这是真值 bug 修复，不是调 App 参数）。
- **手动-only 的定位**：在 1080p/2.5–3 m 下，人工端点 ±1–2 px ≈ ±2–4 mm，
  幅度参考就 >1.67 mm；**手动-only 真值不能用于 L1 通过**（最多 B/C，调参/诊断）。
  自动跟踪 + 人工复核是验收的最低要求；若自动跟踪不可实现，用 1 m/4K 提高像素
  并用亚像素，否则接受 `not_evaluable`。

### 6.4 最低点/最高点与亚帧端点

- 先定位每个 rep 的下降→向心→站姿区间（可用平滑后的位置/速度；与视频动作对应）。
  对每个 rep 先粗找到最低点与最高点（位置极小/极大）。
- **端点定义**（与 App 的“向心段=谷→峰”对齐）：
  - 最低点 `t_bottom`：下降结束、向心开始处的局部极小；最低点**不停顿**时，
    它就是上升段起点。用最低点附近 ±3 帧（240 fps 下 ±12.5 ms）的二次拟合
    `y(t)=a+bt+ct²`（`c>0`）顶点：`t* = -b/(2c)`，`y* = a - b²/(4c)`。
  - 最高点 `t_top`：向心上升结束、第一次到达顶部的局部极大（`c<0`）；同样
    二次拟合顶点。若顶部有“第二段/沉降尾”，按 App 的首峰规则：取**从 bottom
    起、达到最大升幅 ≥80% 的第一个局部极大**作为 top（与引擎 `summit` 截断
    一致）；记录规则；若第二段 >5 cm 或有明显回弹，标 `second_lobe`。
- 若最低点有停顿：`t_bottom` 的定义会改变 mean；本协议要求**不停顿**
  （turnaround ≤0.2 s）；停顿 >0.1 s 的组标 `bottom_pause`，该组 mean/ROM
  的诊断需单独说明，建议重拍；不要把停顿组当正常组混入门限。
- **与 `L1-ACCEPTANCE.md` §4 “底部平台→顶部平台”的口径对齐**：v1 默认无停顿，
  没有平台，端点取局部极值/首峰（与 App 的 valley→summit 一致）；若受试者
  在最低点停顿，App 的 valley 取第一个最低点、summit 取第一个峰，mean 的分母
  会含停顿。这类组标 `bottom_pause`，单独诊断/建议重拍，不混入正常门限；
  若 bench 希望保留平台口径，需要在预注册里明确端点时刻/平台平均规则。
- `ROM = y_top − y_bottom`（mm，向上为正）；`Δt = t_top − t_bottom`（s）；
  `mean = ROM / Δt`（m/s）。与 App 口径一致：**向心段升幅/升段时间**，不是整组
  来回。
- **亚帧是必须的**：用最近帧（±0.5 帧）直接取端点，在 fast 组（Δt≈0.42 s）
  会带来 ~0.5–1% 计时误差，均速参考超 0.0067 m/s；用二次拟合/零交叉插值后
  端点时刻不确定度可到 ~0.1–0.2 帧。零交叉（SG 速度从负到正/正到负）可作为
  二次拟合的交叉检查；两者 Δt 差 >1 帧或 ROM 差 >0.5 mm 时排查。
- **对齐/配对**：用小跳算 `offset`；按 rep index 配对（bench 规则）；用
  `bottom/top` 的 session 时刻做 QA（必须落在 App 对应 rep 的 start–end 内，
  容差 ±0.1 s；bench 的 `pairingMismatches` 门限）。真值 CSV 的 `rep` 必须与
  实际脚本 rep 一致（1–12）；任何漏抓/多抓都会让 index 配对错位，**本场失败**，
  不要重编号；用时间信息人工诊断。

### 6.5 峰值速度（预注册的 SG 口径）

- 旧口径：120 Hz 轨迹 + 25 ms 高斯平滑，峰值随窗口 ±0.05 m/s → **超过
  u_peak ≤0.0167 m/s**；v1 不使用旧口径，也不复用旧真值 CSV 的峰值列。
- **默认估计器（预注册；bench 的 `truthColumns` 映射到 `video_peak_mps`）**：
  1. 用 240 fps 位置轨迹（PTS）做 Savitzky–Golay 导数：**窗口 n=13 帧（≈50 ms）、
     多项式 2 阶、导数 1 阶**；对窗口中心 i，`v_i = (1/Δt) Σ_{k=-6}^{6} c_k y_{i+k}`，
     其中 `c_k = k / Σ_{j=-6}^{6} j² = k/182`（等间隔；非均匀 PTS 用对应的
     加权最小二乘/插值到均匀网格，记录）。
  2. 在 `[t_bottom, t_top]` 内取 `max(v_i)`；可在峰值附近对 `v` 做 5 点二次
     拟合取顶点值（可选，记录）；也可直接用最大样本，但需在方案中固定。
  3. **消融/敏感性**：同一轨迹用 n=9 与 n=17 各算一次，记录
     `video_peak_sensitivity_mps = |peak_n9 − peak_n17|`（或与默认的差）；
     若 >0.01 m/s，把该差异计入 `u_smooth` 或报告不稳定；若 >0.02 m/s，
     峰值定义对该动作过敏感，需重看窗口/动作速度，不能只报一个漂亮数字。
  4. **平滑偏差**：n=13 对半正弦速度剖面的峰值衰减：T=0.45 s 约 0.3%，
     T=0.7 s 约 0.1%（T 为向心时长）。默认把它作为 `u_smooth ≈ 0.003·v_peak`
     计入（保守；若用局部参数拟合做偏差校正，需预注册并记录残余）。不要
     为了“让 App 通过”而增大窗口——窗口越大峰值越低，会系统性掩盖 App 峰值。
  5. **首峰**：只在 `[t_bottom, t_top]`（第一个向心升段）内取峰值；杆顶后的
     第二段/沉降尾不算（与 App 首峰分段一致）。旧报告里 gyro-on 的第 3–5 组
     多出正速度尾段，属于分段错误，真值不能把它算进峰值/ROM。
- **记录**：`video_peak_mps`、`sg_window_frames`、`sg_order`、`sg_window_ms`、
  `video_peak_frame`、`video_peak_sensitivity_mps`、是否做滚动快门校正/参数、
  是否做消融；写进 capture record。**tune 与 validation 用同一版本/参数。**

> 设计理由：n=13/2 阶在 240 fps 下对最快组（T≈0.45 s）的峰值偏差约 0.3%，
> 同时把 ±0.3 px（≈0.58 mm）位置噪声引起的峰值噪声压到约 0.010 m/s；
> 若用 n=9，噪声约翻倍（~0.018 m/s）；若用 n=17，偏差增大（T=0.45 s 约 0.6%）。
> n=13 是噪声与偏差的折中；**窗口必须固定并披露**，不能按组挑。

### 6.6 不确定度预算（公式、算例、判定）

**标准不确定度（k=1），合成用 RSS。** 记 `s = mm/px`，`u_s/s` 为比例尺相对
不确定度；`D` 为机距（mm）；`u_edge` 为每边边缘拟合不确定度（px）；`N` 为
标尺竖直像素跨距；`u_depth` 为深度残余（mm，已修正后）；`u_tilt` 为标尺/相机
倾斜影响（相对）；`u_uni` 为高度均匀性/畸变残余（相对，来自三处实测或保守
假设）；`u_dist` 为未覆盖的畸变/透视残余（相对；若做三处均匀性检查，可设小值；
否则保守 0.1–0.3%）。`u_end` 为端点定位（mm，含静态/动态跟踪与拟合）；
`u_t` 为单端点时刻不确定度（s）；`u_dt` 为升段时长不确定度；`u_rs` 为滚动
快门项；`u_track_peak` 为峰值跟踪噪声；`u_smooth` 为峰值平滑偏差/敏感性。

```
u_s/s = sqrt( (√2·u_edge / N)^2 + (u_depth/D)^2 + u_tilt^2 + u_uni^2 + u_dist^2 )

u_amp = sqrt( (ROM · u_s/s)^2 + u_end^2 )                      [mm]

u_dt  = sqrt( u_t_bottom^2 + u_t_top^2 + u_rs_dt^2 )           [s]
u_mean = |v_mean| · sqrt( (u_s/s)^2 + (u_dt / Δt)^2 + u_def^2 ) [m/s]
  （u_def = 端点定义/停顿/首峰等相对项；无停顿时可 0 或保守 0.1–0.2%）

u_peak = sqrt( (v_peak · u_s/s)^2 + u_track_peak^2 + u_smooth^2
               + u_rs_peak^2 + u_other^2 )                     [m/s]
```

- `u_rs_dt ≈ Δrow_px · τ_line`（未校正；`τ_line = 帧周期 / 读出总行数`，1080p@240
  约 3.86 µs/行；按实际读出/方向）；`u_rs_peak ≈ 0.005·v_peak`（未校正保守），
  校正后 ~0.05%·v_peak。全局快门为 0。
- `u_track_peak`：n=13/2 阶 SG 的噪声系数为 `sqrt(Σc_k²)/Δt = 0.0741·240 ≈
  17.8 /s`，即每 mm 位置噪声 → 0.0178 m/s；`σ_y` 以 mm 计。
- `u_smooth`：n=13 的半正弦峰值偏差；保守 `0.003·v_peak`（T≈0.45 s），或按实测
  半正弦/敏感性估计；若做偏差校正，写清方法/残余。
- **每个 rep 单独算**，取三个族各自的最大值填 manifest；逐 rep 写
  capture record / truth CSV 可选列。幅度两个门限的参考上限分别是 1.667/3.333 mm；
  要**两项都评估**，必须 `u_amp ≤1.667 mm`。
- **参考预算在对比 App 前完成并冻结**；不达标就如实填，让 bench 判
  `not_evaluable`；不能把不达标项删掉或换成“典型值”。

**算例（说明量级，不是可直接抄的数；以实际测量替换）：**

共同参数：1080p/1×、D=2.8 m；`f_px≈1440`；快速组均值 1.8 m/s、升段 Δt≈0.417 s
（ROM=750 mm）、峰值 2.1 m/s；`u_end=0.5 mm`；端点时刻 `u_t=0.15 帧=0.625 ms`；
`σ_y=0.30 px`（0.58 mm）；SG n=13；`u_tilt=0.02%`；`u_def=0`。

| 配置 | 标尺/深度/均匀性 | u_amp | u_mean | u_peak | 判定（对照 1.67 / 0.0067 / 0.0167） |
| --- | --- | ---: | ---: | ---: | --- |
| A：450 mm 片，滚动快门**未校正** | N≈231；edge 0.25 px；depth 3 mm；uni 0.10% | 1.67 mm | **0.0084** | 0.0167 | 均值超限；幅度/峰值卡边 → 不合格 |
| B：450 mm 片，滚动快门**已校正** | 同上 | 1.67 mm | 0.0054 | 0.0130 | 全部 ≤ 上限，但幅度在边界；edge 变差即超 |
| C：**1 m 尺**，滚动快门已校正；`σ_y=0.25 px` | N≈514；edge 0.25 px；depth 1 mm；uni 0.05% | **0.81 mm** | **0.0042** | **0.0109** | 稳健通过（推荐） |
| D：A3 400 mm 印刷板，未校正 | N≈206；edge 0.25 px；depth 3 mm；uni 0.10% | **1.77 mm** | 0.0085 | 0.0167 | 幅度/均值超限，峰值卡边 → 不合格 |

> 读法：**450 mm/1080p 不是“拍清楚就行”**；它需要亚像素边缘（≤0.25 px）、
> 深度 ≤3 mm、均匀性 ≤0.1%、滚动快门处理、跟踪 ≤0.30 px，才刚好卡在 1.67 mm；
> 任何一项放松就超。**1 m 尺（或 4K/240）是推荐的稳健解**；如果只有 450 mm
> 片/1080p，请在采集前按 §3.4 的检查逐项量，预算不过就不要把它当 validation。
> A3 贴墙/印刷板在 1080p 下更差；不要因为它“便宜”就跳过预算。

### 6.7 真值 CSV 格式（v1）

bench 读取 4 个数值列和 2 个 session 时间列；额外列用于复核（会被忽略）。
**不要写 `app_*` 列**；App 数值由 bench 从 raw 回放。示例：

```csv
rep,video_distance_m,video_mean_mps,video_peak_mps,video_bottom_frame,video_top_frame,video_bottom_s,video_top_s,video_peak_frame,video_peak_window_frames,video_peak_window_ms,video_peak_sensitivity_mps,video_u_amp_mm,video_u_mean_mps,video_u_peak_mps,video_notes,video_bottom_session_s,video_top_session_s
1,0.7620,1.143,1.902,8160,8320,34.0000,34.6667,8216,13,50.0,0.003,1.2,0.0042,0.0110,guard,49.4000,50.0667
2,0.7590,0.512,0.860,9120,9476,38.0000,39.4833,9270,13,50.0,0.001,1.2,0.0016,0.0055,slow-1,53.4000,54.8833
3,0.7610,0.507,0.855,10200,10560,42.5000,44.0000,10380,13,50.0,0.001,1.2,0.0016,0.0055,slow-2,57.9000,59.4000
4,0.7600,0.515,0.862,11400,11754,47.5000,48.9750,11580,13,50.0,0.001,1.2,0.0016,0.0055,slow-3,62.9000,64.3750
5,0.7500,1.139,1.880,14520,14678,60.5000,61.1583,14600,13,50.0,0.003,1.2,0.0042,0.0110,normal-1,75.9000,76.5583
6,0.7700,1.155,1.890,15600,15760,65.0000,65.6667,15700,13,50.0,0.003,1.2,0.0042,0.0110,normal-2,80.4000,81.0667
7,0.7600,1.147,1.885,16680,16839,69.5000,70.1625,16760,13,50.0,0.003,1.2,0.0042,0.0110,normal-3,84.9000,85.5625
8,0.7480,1.122,1.880,17760,17920,74.0000,74.6667,17840,13,50.0,0.003,1.2,0.0042,0.0110,normal-4,89.4000,90.0667
9,0.7680,1.152,1.895,18840,19000,78.5000,79.1667,18920,13,50.0,0.003,1.2,0.0042,0.0110,normal-5,93.9000,94.5667
10,0.7570,1.799,2.100,22200,22301,92.5000,92.9208,22250,13,50.0,0.005,1.2,0.0050,0.0130,fast-1,107.9000,108.3208
11,0.7580,1.819,2.110,23040,23140,96.0000,96.4167,23090,13,50.0,0.005,1.2,0.0050,0.0130,fast-2,111.4000,111.8167
12,0.7590,1.804,2.090,23880,23981,99.5000,99.9208,23930,13,50.0,0.005,1.2,0.0050,0.0130,fast-3,114.9000,115.3208
```

- 列：`rep`（整数 1–12）；`video_distance_m`（m）；`video_mean_mps`；
  `video_peak_mps`（m/s）；`video_bottom_session_s`/`video_top_session_s`
  （与 App 同一 session 时间基，用于配对 QA；示例取 offset=+15.40 s）；其余为
  QA/溯源（帧号/秒/窗口/敏感性/逐 rep 不确定度）。
- 若采用不同帧号/时间基准，记录在 capture record；bench 按 `rep` 配对，并用
  `video_bottom_session_s`/`video_top_session_s` 做时间包含性 QA。
- `video_distance_m` 用米、保留 4–6 位；`video_peak_mps` 用 m/s、保留 3–4 位；
  不要把单位写成 mm/cm。
- manifest 的 `truthColumns` 必须映射到实际列名（特别是 `peakVelocityMps` →
  `video_peak_mps`）。
- 真值 CSV 的行数 = 脚本 rep 数 = 12；缺失/多出会被 bench 计为漏/多抓；
  **不要为了对齐 App 而删掉真值行**。

---

## 7. 验收流程

### 7.1 预注册（采集前/冻结时）

写进 capture record 的 `frozen_plan` / manifest notes：

- 门限与判定规则：引用 `L1-ACCEPTANCE.md` 与 `bench/l1_gates.json`；
- 真值方案版本：帧提取、跟踪、比例尺、端点、SG 参数、滚动快门处理、首峰规则；
- 重复性组：`[5,6,7,8,9]`，`sameAmplitude:true`，truth CV ≤3%；
- 排除规则：默认**不排除**任何 rep；仅允许预先声明的安全中止/数据丢失，
  且必须在看 App 误差前写明；不得因结果删组/重编号；
- 冻结配置：App build/commit、gyro enabled/scale/signs、travel scale（若在范围）、
  `gyroOrderShift`、真值工具版本；记录 `frozen_at` 与配置哈希；
- 分析顺序：先参考充分性（标尺/深度/跟踪/预算）→ 再配对/漏多抓 → 再 MAE/
  最差/CV → 最后结论；不先看 App 误差再改口径。

### 7.2 执行顺序

1. 采集 `tune`：按 §4；完成真值提取与参考预算；用 tune 拟合/比较陀螺仪与算法；
   选择配置并冻结（写 freeze 记录）。
2. 采集 `validation`：按 §4，使用冻结配置；**不调任何参数**；最好不同日/
   重新按标记装夹；采集前再确认 App 配置与冻结值一致；采集后不再改。
3. 先验证参考：
   - 视频原生 240 fps/帧数/PTS 无丢帧；
   - 标尺/深度/均匀性/跟踪静态噪声/人工抽查；
   - 预算 `u_amp/u_mean/u_peak` 与上限（1.667 / 0.0067 / 0.0167）；
   - 不达标 → 该族 `not_evaluable`，整体不能通过；不得用观测值“近似通过”。
4. 配对与漏/多抓：真值 12 行 ↔ App 回放 12 组；按 index 配对；检查时间/波形；
   `missed=0`、`extra=0`、`pairingMismatches=0`。若 App 漏抓/多抓或 index 错位，
   本场失败；不要重编号。
5. 计算指标：逐 rep `error = App − video`（幅度/均速/峰值）；MAE、最差组
   （幅度）、bias/RMSE（诊断）；CV（normal 5 组；真值 CV 同时由 bench 重算）；
   参考充分性/等级。
6. 判定：按 `L1-ACCEPTANCE.md`：
   - role ≠ validation → `informational`；
   - 参考不足/CV 组无效 → `not_evaluable`；
   - 全部可评估且全部 ≤ 门限 → `pass`；任一观测 > 门限 → `fail`（`fail` 优先）；
   - `eligible = validation ∧ 无 not_evaluable`。
7. 写报告：逐 rep 表（App/video/Δ/参考不确定度）、汇总（MAE/worst/bias/RMSE/
   CV/漏多抓）、参考预算/等级/方法、配置/哈希、结论、局限；bench 输出放
   `bench/reports/`。
8. 保存/备份：原始视频 + session JSON/CSV + truth + capture record + manifest +
   报告；SHA-256；失败场也保留并标注；不要覆盖。
9. **当场自检**：`python3 Tools/capture_check.py --session <json> --truth <csv>
   --truth-qa <json> --expect-reps 12 [--require-validation]`；有 FAIL 就当场重拍，
   不要等回到电脑前才发现。

### 7.3 指标失败时怎么做

| 现象 | 先查参考侧 | 再查 App 侧 | 处理 |
| --- | --- | --- | --- |
| 幅度 MAE/最差超限 | 比例尺、深度、均匀性、标尺是否被遮挡、端点是否跟错 | 行程 scale、陀螺仪 scale/符号/零偏、重力/姿态、积分/窗口/首峰分段、夹持松动 | 参考不足 → 重拍；参考充分 → 回 tune 修，冻结后新 validation |
| 向心均速超限 | 端点是否含停顿、亚帧、帧时刻/PTS、滚动快门、对齐/配对 | 动作分段（bottom/top）、窗口/静置尾、时间基/丢包、延迟/平滑 | 同上；先确认不是端点/配对问题 |
| 峰值超限 | 峰值口径/SG 窗口/敏感性、滚动快门、跟踪噪声、24 fps 源是否真的 240 | 采样率/三采样、平滑/窗口、峰值是否被首峰截断、陀螺仪残差 | 同上；不要为了通过扩大真值平滑窗口 |
| 漏抓/多抓 | 小跳被计成 rep、滚动段/上架/下架、休息太短合并、目标/传感器被挡 | 检测门限、首峰分段、app 状态 | 本场失败；重拍；不要重编号 |
| 同幅度组 CV | 真值 CV 是否 >3%（受试者幅度不稳/深度提示失效） | App 幅度噪声/rep 窗口/标定 | 真值 CV 高 → 组无效；App CV 高 → 回 tune |
| 参考不足 | 按 §6.6 分项找最大项；升级 1 m/4K、改进边缘/深度/跟踪/滚动快门 | — | 该族 `not_evaluable`；本场不能用于 L1 通过；重拍 validation |

- **不要在 validation 上通过“调参/删组/改窗口”救结果**；一切失败保留为记录，
  回到 tune（T2）冻结后拍新的 validation（V2）。
- 失败场不要丢；在 manifest/capture record 标 `failed`/原因，供复盘；不要把
  失败场重新标成 tune 来“合法调参”（角色在采集前确定）。
- 若只是**真值跟踪 bug**（例如跟丢/遮挡），且不涉及 App/口径变化，可在不看
  App 误差的前提下修复并重跑真值，记录版本变更；若已看过 App 结果再改真值口径，
  视为调参，需新 validation。**审计上最安全：采集后先用参考侧数据冻结真值，
  再打开 App 结果。**

### 7.4 原始数据与哈希

- 原始视频、原始 session JSON（含 raw）、CSV、truth、capture record、manifest、
  报告全部保留；记录 SHA-256、大小、路径、采集时间/时区、操作者。
- 原始包是唯一可回放来源：bench 用 raw 回放 App 数值；不要删 raw、不要只留
  CSV 汇总、不要转码/裁剪视频。App 只保留最近 30 场，取回后立即备份；原始视频
  至少两份本地副本。
- 不要覆盖已冻结文件；修订用新文件/新版本并在 manifest 说明。
- 对外/对团队汇报时写清：参考等级、角色、设备/装夹/负荷/幅度范围、局限；
  L1 通过仅对本数据集有效。

---

## 8. 与现有文档/bench 的矛盾、缺口与需对齐项

### 8.1 已发现的矛盾/缺口

| # | 现有文档/代码 | 问题 | v1 决定/建议 |
| ---: | --- | --- | --- |
| 1 | `VIDEO-CALIBRATION.md`： “450 mm 片挂在杆上、与杆同平面”；“A3 贴墙/架子，与杆同平面”；旧报告实际无片、用杆几何 ±5% | 侧视时杆端近片比传感器近 ~0.65 m（~23% 比例误差）且遮挡传感器；墙/架不在运动平面；旧误差预算按 450 mm/1200 px，但 1080p/2.5–3 m 只有 ~215–260 px | 尺放运动平面、目标同深度（独立支架）；杆端片/墙 A3 不作 L1 尺；按 §3.4/§6.6 实测并预算；1 m 尺/4K 推荐 |
| 2 | `VIDEO-CALIBRATION.md` §7：幅度 SEE/偏差、均速 SEE、5 组 CV；`L1-ACCEPTANCE.md`：MAE、最差组、峰值 MAE、漏/多抓、同幅度组 CV | 旧文没有峰值门限；术语/组数不同；旧报告峰值 25 ms/120 Hz | 以 `L1-ACCEPTANCE.md` + `l1_gates.json` 为准；旧文不再用于 L1 验收 |
| 3 | 旧文对齐小跳 5–10 cm；引擎 `minimumDistance=0.08 m` | 5–10 cm 小跳可能被计成 rep（多抓） | v1 用 4–6 cm、3 次；第一次 rep 前确认 App=0 组；否则中止重拍 |
| 4 | 旧文“同场 5 组 CV”；新脚本有慢/正常/快 | 混速整场 CV 无意义；重复性组口径未定 | 用 bench 的声明式 `sameAmplitude` 组：仅 normal 5 组 `[5..9]`；慢/快/guard 不计 CV；真值 CV >3% 组无效 |
| 5 | 旧文“App 被杀也不丢”；App 代码 `save` 仅在 `reps` 非空时写文件 | guard 前或未触发存档时 raw 不在磁盘；rolling-only 会丢；reset 清空 raw；保留 30 场/60k 包上限 | roll 后先 guard；确认“已自动存档”；不中途 reset；取回后立即备份；`raw` 含 a/g/覆盖滚动段 |
| 6 | `GYRO-CALIBRATION.md` 5 s 引导倾斜（水平 2 s→30° 保持 3 s）；App `MFXGyroCalibrator` 固定窗口、只正向、符号固定、自动启用；旧报告/PRECISION 中 gyro scale 取值不一（0.023–0.030、0.0305、0.1 实验） | 只单程拟合一个 scalar，不验证回程/反向/符号/零偏；按按钮会中途改状态；离线拟合与 App 5 s 路径需区分 | v1 采双向滚动段；tune 可离线拟合；validation 用冻结配置；**采集时不按 5 s 按钮**；记录 deployed 路径与 scale/residual/angle/signs；见 §8.2 |
| 7 | 原 `L1-ACCEPTANCE.md` §3 要求 validation 覆盖不同速度、幅度、夹持方式；v1 任务脚本只有三档速度、同一幅度/装夹 | v1 单场无法代表总体；不同幅度/装夹覆盖不足 | 已对齐：`L1-ACCEPTANCE.md` 改为 v1 至少覆盖慢/正常/快三档；v1 声明为“单条件验证”（1 人/1 负荷/1 装夹/1 幅度/3 速）；幅度/装夹/跨人泛化留待后续数据集 |
| 8 | `VIDEO-CALIBRATION.md` 的单机方案；`Support/Info.plist` 已有 `bluetooth-central` | 单机后台 BLE 可工作但可能挂起/丢包；旧文说“需要时再开后台模式”已过时 | L1 优先两台设备；单机仅兜底并验证 raw 完整；App 手机保持前台 |
| 9 | 旧文引用 `mfx-web/calib.html`、`bench_compare.py`、`lab-benchmark-verification.md`；当前仓库无这些文件 | 旧标定/对比工具不可用；bench 不含视频跟踪/分割 | 真值由外部工具生成 `video_truth.csv`（§6.7）；工具版本/参数记录；bench 只回放/判定 |
| 10 | 旧文“峰值 25 ms 高斯平滑，窗口不同 ±0.05 m/s”；bench 真值默认列 `video_peak_mps_smooth25ms` | 旧峰值口径超过 `u_peak≤0.0167`；默认列名会误导 Dataset v1 | v1 用 SG n=13/2 阶、240 fps；truth CSV 用 `video_peak_mps`；manifest 显式 `truthColumns` 映射；记录窗口/敏感性/消融 |
| 11 | 旧报告/文档未区分 `raw.t`（包计数器时钟）与 `raw.arrival`（墙钟到达）；`startedAt` ISO UTC 与文件名本地时间 | 对齐/分段/复跑用错时间基；时区歧义 | 对齐/分段用 `t`；`arrival` 仅诊断；capture record 写时区与偏移符号；`rep.start − startedAt` 与 `t` 同基 |
| 12 | 原 `L1-ACCEPTANCE.md` 说“最好不同日/不同夹持”；任务要求“两场，理想不同日/装夹” | 装夹变化会使 gyro 标定/几何耦合变化；validation 又不许重标定 | 已对齐：默认同装夹（按标记复位）+不同日；若换装夹，作为迁移测试，仍用冻结配置并单独报告；不得用 validation 重新标定 |
| 13 | `MFXPacketClock` 用 6 s 到达率 EMA 估包间隔；`ERROR-BUDGET.md` §2.4 | 2026-12-15b rep 1 被投递空洞带偏约 +0.43%；时间尺度在位移中进入两次（k²），等效 **+6.4 mm** 幅度（约 5 mm 预算的 128%） | **已修（2026-12-16）**：改为成对斜率中位数 + 短窗引导，rep 1 偏差降到约 0.00%；Dataset v1 的 validation 仍需复核长会话下的 `raw.t`/局部包率，尤其 guard/rep1 |
| 14 | 引擎 `quietThreshold=800`、`triggerThreshold=3000` 直接按 LSB 比较；`ERROR-BUDGET.md` §1/§6 | 本机静止 \|g\|≈7386 LSB，不是 10000；实际阈值约 1.06/3.98 m/s²，而非注释的 0.08 g/0.3 g。慢速 0.5 m/1.2 s 峰值加速度仅 ~1.7 m/s² | 先与固件/厂商确认真实量程并统一 LSB 阈值/注释；在 Dataset v1 的 slow 块验证漏抓/提前静置。未确认前不要用旧“0.3 g”假设解释慢速结果 |

### 8.2 bench 必须对齐/确认的点

1. **行程 scale（`engine.scale`）是否在 L1 范围内**：bench 与 `MFXReplay`
   现已支持 `travelScale`（默认 `1.0`=未加行程标定的核心引擎；`MFXReplay`
   对应 `--travel-scale` / 配置字段；root 已加入支持）。**但 session JSON 不记录 App 的 live
   行程标定**；必须决定 L1 验收的是“核心引擎（`travelScale=1.0`）”还是“生产
   App 的最终输出（填冻结的每台设备行程 scale）”。若选后者，manifest 的
   primary run 填冻结值，capture record 写 `travel_scale` 与来源；若选前者，
   manifest notes 明确“未含行程标定”。**不要**拿 live App 标定后的数值与
   `travelScale=1.0` 的回放结果对比；也不要同一个数据集里 tune 用 1.0、
   validation 用标定值而不说明。
2. **Gyro 配置/部署路径**：manifest 的 run config 是**回放配置**，不一定等于
   App 实际启用值（标定结果存 UserDefaults，不在 session JSON）。validation 的
   primary run 必须等于 App 冻结配置（enabled/scale/signs，以及 `gyroOrderShift`
   若 App 有等价实现）；把 App 侧读数（标定页显示的 scale/residual/angle/来源、
   是否启用、导入时间）写进 capture record。
   **离线路径已打通**（2026-12-16）：`Tools/gyro_calibrate.py --json-out` 生成
   `gyro_calibration.json`，放进 App 的 Documents 后重启即导入（校验 scale/倾角/
   残差/符号，失败会改名不生效），App 会把导入的 `axisSigns` 传给引擎；导出的 JSON
   内容与 `source` 字段一并归档。validation 要验证的是**导入后的冻结配置**，
   不是 tune 场的拟合过程。
3. **真值列映射**：v1 用 `video_peak_mps`（SG n=13/2 阶），manifest 必须显式
   `truthColumns` 映射；旧默认 `video_peak_mps_smooth25ms` 不要用。
4. **重复性组**：`repeatability.reps=[5,6,7,8,9]`、`sameAmplitude:true`；guard 1
   和 slow 2–4 / fast 10–12 不进入 CV；truth CV 由 bench 从 truth CSV 重算；
   manifest 的 `truthAmplitudeCv` 填人工值。
5. **配对/漏多抓**：bench 按 `rep` index 配对，并用真值 bottom/top 与回放
   start/end 做包含性 QA（容差 ±0.1 s），可发现“漏抓+多抓但总数仍相等”的
   index 错位；缺 bottom/top 列时该门限 `not_evaluable`，validation 不能通过。
   协议仍要求 guard 后确认 rep=1、最终 rep=12；任何漏/多抓 → 本场失败、
   不重编号。时间列必须按 §6.7 写（`video_bottom_session_s` /
   `video_top_session_s`），且与回放同一会话时间基。
6. **参考充分性**：bench 只比较 manifest 声明的 `reference.*` 与 target/3，
   不验证预算计算；capture record 的分项表是唯一审计依据。v1 的 `reference`
   推荐 `absolute`（幅度 m、速度 m/s）、取逐 rep 最大值；幅度要让 MAE 可评估
   必须 ≤0.001667 m（1.667 mm）；若只 ≤0.003333 m，MAE 仍 `not_evaluable`。
7. **真值提取不在 bench 内**：bench 不分割视频、不跟踪、不算参考预算。工具已就绪：
   `Tools/truth_extract.py` + `docs/TRUTH-EXTRACT.md`，带单元测试和合成 240 fps
   端到端测试（幅度误差 0.05 mm）。冻结时记录工具 commit/参数与 `truth_qa.json`；
   手动-only 仍不足以让 L1 通过。
8. **`video` 块**：bench 目前可选；v1 要求必填（原始视频路径/SHA-256/源帧率/
   分辨率/镜头/是否入库），用于审计；bench 可只展示不校验。
9. **`gyroOrderShift`**：当前是回放侧参数；若在 tune 上调它而 App 没有等价
   参数，则不能作为 production 配置。validation 的 primary run 要么 0.0，要么
   与 App 实现对齐后冻结；记录。
10. **grade 与 eligible**：bench 不会因 `grade` 字符串拒绝；eligibility 由
    `role` + 各 `reference` 数值 + CV 组 + 时间配对 QA 决定。不要把 grade 写成 A 但数值超限；
    反之 grade 是人工标签，数值才是判定。
11. **原始数据**：bench 校验 session/truth 的 SHA-256；原始视频不入库但必须
    记录 hash；失败场也要保留；manifest 应记录 dataset 的 `tune` 与
    `validation` 关系及冻结信息（可放 capture `notes` 或 capture_record）。

### 8.3 需 user/lead 决定的点

1. **负荷/装夹配置**：选 §3.6 配置 A（空杆/近端无片，最干净）还是配置 B
   （传感器移到近端、加载）；是否必须在加载下验收。未决定前不要开拍。
2. **参考尺配置**：是否采购/制作 1 m 刚性行程尺（或两条 450 mm 片叠放）/
   4K240 相机；若只用 450 mm 片 + iPhone 1080p/240，需接受“预算卡边、任何
   一项放松即 `not_evaluable`”的风险，并在报告里声明。
3. **行程标定是否在 L1 范围内**：bench 已支持 `travelScale`；若在，填冻结的
   每台设备值并写进 capture record；若不在，manifest 写明“核心引擎、
   travelScale=1.0”，避免与生产 App 数值混淆。**session JSON 没有该字段，必须
   人工记录。**
4. **陀螺仪部署路径**：生产继续用 App 5 s 单程标定，还是改为离线多段/双向
   拟合后写入（需 App 支持加载）；validation 要验证哪条路径。
5. **验证覆盖**：v1 只做“单条件”（1 人/1 负荷/1 装夹/1 幅度/3 速）；是否
   接受这个有限声明，还是追加幅度/装夹块（需要更多场次/更复杂 CV 组）。
6. **滚动快门**：是否要求真值工具做滚动快门校正（推荐；否则预算可能卡边/
   超限），以及如何得到行时间/读出方向（相机型号、实测或保守项）。
7. **1 m 尺/4K 上的参考等级 A**：是否把“预算 ≤1/3”作为硬门槛（当前
   `l1_gates.json` 是），若硬件只能到 450 mm/1080p，是否需要先做预研/升级再
   拍 validation，而不是带病验收。
8. **拍摄相机/App**：240 fps + 锁 AE/AF + 快门 ≥1/1000 s 是否可用（iPhone 原生
   慢动作通常不能单独锁快门）；若只能用原生相机，实际曝光/运动模糊是否仍能
   满足跟踪噪声与参考预算，需在预检里实测确认。

---

## 9. 一页检查清单

### 9.1 拍前（Pre-flight）

**设备与环境**
- [ ] 两台设备：视频手机（240 fps 原生、1× 主摄、锁 AE/AF、快门 ≥1/1000、
      关 HDR/防抖/电影效果）；App 手机（已连接、前台、电量/存储足够）。
- [ ] 三脚架固定、水平；机距 2.5–3 m；镜头高度=行程中点；纯侧视（光轴垂直
      运动平面）；画面能容纳整个行程 + 尺 + 目标，边距 ≥10%。
- [ ] 背景干净、顺光均匀、无频闪/逆光/行人；圆标无遮挡/无眩光。
- [ ] 原始视频存储空间足够（~0.5 GB/min）；通知关闭；散热良好。

**几何/参考**
- [ ] 负荷/装夹配置已决定（§3.6）：空杆/轻杆或近端装夹；传感器/圆标可见。
- [ ] 参考尺（1 m 尺优先/450 mm 片/刚硬 A3）在**运动平面内、与目标同深度**，
      尺面竖直正对镜头，位于行程中点、画面旁侧不遮挡。
- [ ] 激光/卷尺实测 `D_target`、`D_scale`、`Δz`（目标 ≤3 mm；否则按比例修正
      并记录）；镜头无俯仰/滚转；画面竖直线竖直。
- [ ] 圆标 40–60 mm 哑光黑白，贴传感器盒正面、中心近加速度计；静态跟踪
      `σ_y≤0.30 px`；无跳点；已试拍 5 s 回看。
- [ ] 比例尺试测：`N_px`、`mm/px`、边缘拟合残差、水平/竖直直径比、三处均匀性
      （450 mm/1080p 必做）；预算 `u_amp≤1.67 mm`（否则考虑 1 m/4K 或接受
      not_evaluable）。

**App/配置**
- [ ] 已按冻结配置准备好 App（build/commit、gyro enabled/scale/signs、行程
      scale）；记录读数；validation 前确认与 tune 冻结值一致。
- [ ] 知道如何取回 `Documents/sessions/mfx_*.json`；记录开始时间/时区。
- [ ] 深度提示已设（触箱/限位销/标记）；目标幅度一致；受试者已热身/知晓
      “最低点不停顿、组间静置 3 s、不甩杆”。
- [ ] 对齐小跳 4–6 cm、3 次，已约定；知道“小跳/滚动若被计 rep 就中止”。
- [ ] 预注册/冻结记录已写（角色、配置、真值方案、CV 组、无排除）。

### 9.2 拍摄中（Run）

- [ ] 先开视频 → App 点“清空本次训练”（仅一次）→ 5 s 静止（比例尺/静态噪声）。
- [ ] 3 次 4–6 cm 对齐小跳 → 3 s 静止 → **确认 App=0 组**。
- [ ] 受控滚动：2 s 水平→慢滚 +30°→保持 2 s→回 0→2 s 水平；可选反向/−30°
      或 +45°；保持杆高度/位置不动；不按“开始 5 秒标定”；**App 仍=0 组**。
- [ ] 2 s 静止 → guard 正常 rep → **确认 App=1 组 + “已自动存档 · mfx_…csv”**
      （同名 `.json` 侧车含 raw）；
      否则中止重拍。
- [ ] 慢 3 组（rep 2–4）→ 正常 5 组（rep 5–9）→ 快 3 组（rep 10–12）；每组
      最低点不停顿、组间静置 ≥2 s（建议 3 s）、同幅度；计数 1/4/9/12 核对。
- [ ] 收尾 5 s 静止 → 停止视频；确认总组数=12、无多抓/漏抓；不 reset、不删组。

### 9.3 拍后（Post-flight）

- [ ] 原始视频不剪辑/不转码；取回 session JSON/CSV；立即复制并算 SHA-256。
- [ ] 检查 JSON：`schema=2`、`reps=12`、`raw` 含 `a` 与 `g`、覆盖滚动段到收尾；
      记录文件名/开始时间/时区。
- [ ] 视频：原生 240 fps、帧数≈时长×240、PTS 正确、无丢/重帧；记录源帧率/
      容器/提取方式。
- [ ] 真值：比例尺/深度/均匀性/跟踪静态噪声/人工抽查；端点 bottom/top 亚帧；
      SG n=13/2 阶峰值 + 敏感性；滚动快门处理；`video_truth.csv` 12 行、
      单位正确、无 `app_*`、`rep` 1–12。
- [ ] 预算：逐 rep/逐族 `u_amp/u_mean/u_peak`；最大值填 manifest；与 1.67/
      0.0067/0.0167 对比；参考等级如实填；**先冻结参考，再看 App 误差**。
- [ ] Manifest：两个 capture（tune/validation）、role、truthColumns、reference、
      repeatability [5..9]/sameAmplitude、video、hashes、runs（validation 唯一
      primary）；tune 仅 informational；capture_record 完整（§5.3）。
- [ ] 跑 `python3 bench/accuracy_bench.py --manifest ... --out ... --json-out ...`；
      检查 SHA 校验、role、参考充分性、漏/多抓、CV 组、逐 rep 表；保存报告。
- [ ] 通过/失败结论按 `L1-ACCEPTANCE.md`；失败保留数据、回 tune 新拍 validation；
      **不在 validation 上调参/删组/改口径**。
- [ ] 备份：原始视频两份；session/truth/manifest/report 入库；记录全部哈希。

---

## 10. 常见失败模式

| 症状 | 可能原因 | 预防/处理 |
| --- | --- | --- |
| 真值 ROM 整体偏大/偏小 ~20–25% | 用杆端近片/远片/墙面/杆几何作尺，与传感器不同深度 | 尺放运动平面、目标同深度；激光测 `Δz`；重拍 |
| 真值 ROM 偏 ~1–5% | 尺面倾斜/相机偏航/深度差 10–50 mm/镜头畸变；尺在画面边缘 | 尺竖直正对、靠近轨迹、激光校验、三处均匀性；必要时重拍 |
| 逐帧跟踪抖动大、峰值噪声大 | 圆标太小/反光/快门慢/运动模糊/背景杂 | 40–60 mm 哑光圆标、均匀顺光、锁 AE/AF、≥1/1000、关 HDR/防抖；预检 `σ_y≤0.30 px` |
| 峰值偏高/偏低随窗口变 | 误用 25 ms/120 Hz 或窗口不固定/未做敏感性 | 固定 SG n=13/2 阶；n=9/17 消融；记录；不按组挑窗口 |
| 峰值真值比 App 高很多 | 跟踪到了盒体边缘/logo 随滚动漂移；或真值平滑过重 | 跟圆标中心；抽查叠加；峰值用 SG 不额外重滤 |
| 均速差 0.01+ 但幅度对 | 最低点停顿/端点定义不一致/未做亚帧/帧时刻用了 30 fps 容器 | 最低点不停顿；二次拟合/零交叉；确认原生 240 fps/PTS；滚动快门处理 |
| 慢/快组幅度与正常组明显不同 | 没有深度提示/受试者节奏导致深度变化 | 触箱/限位销；训练节奏；真值 CV 诊断；必要时重拍 |
| App 多抓 1 组 | 对齐小跳被计 rep / 上架下架 / 滚动段被计 rep / 休息太短合并 | 小跳 4–6 cm 并确认 App=0；全程不上架；滚动慢；休息 ≥2–3 s；多抓即失败重拍 |
| App 漏抓 1 组 | 休息/动作太小/首峰分段/传感器丢包/陀螺仪残差 | 看 raw 波形/`lastDiscardMessage`；调参在 tune；validation 失败不修 |
| 第一组没存档、取回 JSON 无 raw | roll 后没做 guard；App 被切后台/被杀；中途 reset；未触发存档 | guard 后确认“已自动存档”；App 前台；不中途 reset；取回检查 `raw` |
| 取回的 JSON 只有 11 组/多 1 组 | 中途漏/多抓；或删了 guard；或 index 错位 | 不删/不重编号；本场失败；重拍；bench 按 index 配对 + bottom/top 时间 QA |
| 视频只有 30/60 fps | 用了相册导出/播放容器/慢动作未取原生帧 | 用原始 `.mov` 原生 240 fps 提取；核对帧数/源帧率 |
| 参数在 validation 前又改了 | 没冻结/冻结记录缺失/临时调参 | 冻结后只跑一次；改参数回 tune，新拍 validation；保留失败场 |
| 参考预算不达标却报 pass | 用人工/杆几何/默认列；预算没算/没填；grade 虚填 | 按 §6.6 逐项算并填 manifest；bench 会 `not_evaluable`；不达标不验收 |
| 视频/JSON 打不开或哈希不一致 | 转码/编辑/覆盖/取错文件 | 原始文件只读；SHA-256；冻结后不改；失败场另存 |

---

## 11. 交付物清单（Dataset v1）

- [ ] `analysis/<dataset>/<capture>/<原始视频>.mov`（未转码；不入 git；SHA-256 记录）
- [ ] `bench/data/<dataset>/<capture>/mfx_*.json`（schema 2，含 raw EA03/EA04）
- [ ] `bench/data/<dataset>/<capture>/mfx_*.csv`（汇总；保留）
- [ ] `bench/data/<dataset>/<capture>/video_truth.csv`（12 行；§6.7）
- [ ] `bench/data/<dataset>/<capture>/capture_record.json`（§5.3，含预算/滚动/对齐）
- [ ] `bench/manifests/<dataset>.json`（schema 1；tune + validation；truthColumns/
      reference/repeatability/runs/哈希）
- [ ] `bench/reports/<dataset>-*.md` / `.json`（bench 输出）
- [ ] 冻结记录（commit/build/配置/真值工具/预注册）；失败场记录（如有）
- [ ] 原始视频备份 + 全部哈希清单

> **最后一句：** 这一轮不是“再拍一段视频”，而是“用一把能自证的尺，在一个可控的
> 几何里，拍两场互不污染的数据”。参考预算是入场券；没有它，App 数字再漂亮也只是
> 观测值，不是 L1 结论。

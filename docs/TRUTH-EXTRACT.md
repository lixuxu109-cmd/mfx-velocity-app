# 真值提取工具（video → `video_truth.csv`）

> 2026-12-16。`Tools/truth_extract.py`。这是 L1 验收的**裁判**：把 240 fps 原始视频变成
> `bench/accuracy_bench.py` 能直接读取的真值 CSV，并给出参考不确定度预算。
>
> 依赖：Python 3 + `numpy` + 系统 `ffmpeg`（不需要 OpenCV）。
> 参考标准：[L1-DATASET-V1.md](L1-DATASET-V1.md) §6、[L1-ACCEPTANCE.md](L1-ACCEPTANCE.md)。

## 0. 一分钟版

```bash
# 只装一次（仓库根目录）
python3 -m venv .venv
.venv/bin/pip install -r Tools/requirements.txt

# 新拍摄（50 mm 圆标 + 同平面 1 m 刚性尺）
# 先做帧审计：0 = 合格，1 = 缺帧/不合格，2 = 读不了
python3 Tools/clip_audit.py --video analysis/2026-12-20-l1-v1/tune/IMG_0001.mov \
  --expect-fps 240

.venv/bin/python Tools/truth_extract.py \
  --video analysis/2026-12-20-l1-v1/tune/IMG_0001.mov \
  --source-fps 240 \
  --tracker circle --target-center 800,900 --target-radius 35 \
  --scale-points 120,300,120,815 --scale-mm 1000 \
  --offset 12.35 \
  --out bench/data/2026-12-20-l1-v1/tune/video_truth.csv \
  --qa-json bench/data/2026-12-20-l1-v1/tune/truth_qa.json

# 跑测试（单元 + 端到端合成视频）
.venv/bin/python -m unittest discover -s Tools/tests -v
```

打印物料：

- [`assets/tracking-target.pdf`](assets/tracking-target.pdf) — **直接用这个**。A4、真实尺寸、
  50 mm 圆标 + 80×80 mm 裁切框 + 100 mm 打印比例校验条；PDF 里所有坐标都是物理单位，
  用预览/AirPrint 打印不会像网页那样被悄悄缩放。生成脚本
  [`Tools/make_tracking_target.py`](../Tools/make_tracking_target.py)。
- [`assets/tracking-target.svg`](assets/tracking-target.svg) — 同样的版式，用于改尺寸/文字。

打印后用直尺核验 100 mm 条（不是 100 mm 就说明打印机缩放了，改成 100%/实际尺寸）。
**圆标本体不必精确 50 mm**，只有画面里的 1 m 刚性尺必须是真的。1 m 尺按协议用现成尺
或两条 450 mm 片叠放，不建议打印拼接（接缝破坏比例尺精度）。

产物：

| 文件 | 用途 |
|---|---|
| `video_truth.csv` | 逐组 `distance/mean/peak` + 帧号/时间 + `u_*` 预算；列名匹配 bench 的 `truthColumns` |
| `truth_qa.json` | 帧数、慢动作倍率、跟踪质量、静态噪声、尺度来源、预算分项、被过滤/排除的动作 |

## 1. 它怎么工作

### 1.1 帧与时间基（最容易搞错的一步）

**iPhone 的“240 fps”是名义值。** 最近三条素材（IMG_8831 / 8816 / 8826）的容器虽然标
240 fps，实际只有 **214.4 / 215.3 / 215.3 fps**：帧 pts 仍在 240 网格（4.167 ms）上，
但每隔约 10 帧缺一帧，间隔变成 8.333 ms。若仍用 `i / 240` 数帧，15.11 s 的片子会被
压成 13.50 s，速度高估 ~12%（现有 `slowMotionFactor` 会算出 1.12 并警告，但 CSV 已经错了）。

工具现在一次解码同时拿两样东西：

1. 在 crop 之后、`fps` 重采样之前放 `showinfo`，用后台线程读 stderr、按解码顺序
   收集每帧真实 `pts_time`（不阻塞管道；帧读完就 close/wait）。
2. 输出侧用 `fps=<source_fps>` 显式重采样到 CFR 网格（配合 `-fps_mode cfr`）。
   缺帧处补**重复帧**，所以输出第 *i* 帧的时间仍是 **`i / source_fps`**，下游的
   均匀 dt、SG 求导、分段和端点数学都不用改。输出帧数 ≈ `容器时长 × source_fps`
   （允许 ±2 帧；末尾常少 1–2 帧）。

`--source-fps` 语义未变：填**源帧率**（v1 协议 240；2026-12-15b 旧素材 120）。QA JSON 新增：

| 字段 | 含义 |
|---|---|
| `timeBase` | `pts+cfr`（正常）或 `legacy`（回退） |
| `framesDecodedRaw` | 容器里实际解出的帧数（`showinfo` 计数） |
| `framesOut` | 重采样后交给跟踪的帧数（≈ `containerDurationS × sourceFps`） |
| `containerDurationS` | 容器时长（秒） |
| `effectiveFps` | `framesDecodedRaw / containerDurationS` |
| `sampleFps` | 重采样网格（= `--source-fps`） |
| `droppedFrames` | `round(containerDurationS × sourceFps) − framesDecodedRaw` |

当 `|effectiveFps − sourceFps| / sourceFps > 0.02` 时，`warnings` 里会写
“素材缺帧 11% … 已按 pts 重采样到 240 网格”，**但不会拒绝出 CSV**：时间轴是对的，
只是缺帧处是重复帧。注意重复帧会在 SG 速度里留下小纹波（合成测试里峰值约 +1–2%），
判断 L1 时把它当作该条素材的额外不确定度，别把缺帧片当首选 validation。

`slowMotionFactor = 容器时长 / (framesOut / source_fps)` 仍然写进 QA：在 `pts+cfr`
模式下它约等于 1（解码时长已等于容器时长）；旧式“30 fps 容器 + 4×/8× 慢动作”
素材仍是 4.0 / 8.0。不是整数（±0.05）仍会警告。

**回退**：`showinfo` 没有 pts 或解析失败时，退回旧的 `-vsync 0` + `帧号/source_fps`，
QA 写 `timeBase: "legacy"` 并附 warning；若容器本身就是慢动作播放容器（帧 pts 间隔
明显大于 `1/source_fps`，例如 30 fps 容器承载 120 fps 源），也保留旧时间轴，避免把
慢动作再重采样成 4 倍长。

### 1.2 跟踪

| 模式 | 适用 | 方法 |
|---|---|---|
| `circle`（L1 默认） | 白卡上的 50 mm 哑光黑圆标 | 阈值分割 → 连通域选“面积最接近圆标、中心最接近预测”的暗块 → 对**该块边界**做代数圆拟合（Kasa）得到亚像素圆心 |
| `template` | 没有专用圆标的旧素材 | 全帧 NCC（模板来自 `--template-frame`），峰值周围抛物线插值；置信度高时把匹配块混入模板（自适应） |

要点：

- 选连通域而不是“暗度加权质心”：传感器盒旁边就是暗色的杆、片、人；
  合成测试里下方 30 px 处一条暗带曾把质心拉偏 8 px。
- 搜索半径 `--search` 默认 30 px。240 fps 下 2 m/s ≈ 8 mm/帧 ≈ 4 px，
  足够；不要为了“保险”调到很大，否则会锁到邻近的暗边。
- 跟踪质量（0–1）逐帧记录；QA 里给出 `qualityMin/Mean/P05`，
  P05 < 0.5 会警告遮挡/圆标对比度不足。
- 静态噪声 `staticSigmaPx` 由休息段的位置标准差估计，直接进入预算。

### 1.3 分段与端点

1. 位置（向上为正，mm）做 5 帧平滑，用 SG(9,2) 求速度和加速度。
2. **静置段**：`|v| ≤ --v-rest`（0.06 m/s）且 `|a| ≤ --a-rest`（0.6 m/s²）
   持续 `--min-rest`（0.6 s）。两个静置段之间就是一个动作。
3. **底部**：速度由负转正（下降→向心）的位置；用逐帧位移的符号变化 + 线性插值到
   亚帧。没有用平滑速度，因为 SG 平滑会让终点晚 1–2 帧。
4. **顶部**：默认取向心段的位置最大值的亚帧交叉点；若检测到明显**过冲**
   （最大值比第一个局部峰高 > 2 mm），按协议取**首峰**，并把其时间不确定度
   记为 1 帧。
5. `ROM = top − bottom`；`mean = ROM / (t_top − t_bottom)`；`peak` = 区间内
   SG(13,2) 速度的最大值（抛物线亚帧插值）。

### 1.4 尺度

两种入口：

- **`--scale-points x1,y1,x2,y2 --scale-mm 1000`**（推荐）：在静止段某帧上量
  同平面刚性尺两端的像素坐标。比例尺 = 像素跨距 / 真实长度；
  端点各 0.25 px（`--scale-edge-px`）→ 相对不确定度 `√2·0.25/span`。
- `--scale-px-per-mm 0.5128`：直接给比例尺（旧素材复核用，预算里没有尺度项）。

可选修正项（都进入预算）：

| 参数 | 作用 |
|---|---|
| `--depth-delta-mm` + `--camera-distance-mm` | 标尺与目标不在同一深度的透视修正：相对误差 = Δz / D |
| `--uniformity a,b,c` | 画面上/中/下三处测得 px/mm，取极差/均值作为不均匀度 |

**不要**用杆几何或杆端杠铃片反推比例尺当 L1 真值（见 L1-DATASET-V1 §3.2）。

## 2. 不确定度预算

每个 rep 输出三个合成值，分项在 QA JSON：

| 输出列 | 含义 |
|---|---|
| `video_u_amp_mm` | 幅度标准不确定度（k=1） |
| `video_u_mean_mps` | 向心均速标准不确定度 |
| `video_u_peak_mps` | 峰值速度标准不确定度 |

分项：

- **幅度**：`scale`（√2·u_edge/span × ROM）、`depth`、`uniformity`、
  `tracking`（静态噪声 × mm/px × √2）、`endpoint`（上下端点位置拟合残差）。
- **均速**：`scale`、`tracking`（换算到时间）、`time`（端点时间不确定度 × 均速 / 升段时间）。
- **峰值**：`smoothing`（把 SG 窗口换成 ±4 帧后峰值变化的中位数）、`tracking`
  （静态噪声经导数放大）、`scale`。

这些数与 `bench` 的参考充分性规则直接对接：幅度 ≤1.67 mm、均速 ≤0.0067 m/s、
峰值 ≤0.0167 m/s 才可判定 L1。数值会随尺度跨距和 240 fps 的端点精度变化；
**先看预算，再看 App 误差**。

## 3. 验证

### 3.1 合成端到端（自动测试）

`Tools/tests/test_truth_extract_e2e.py` 用 numpy 渲染一段 240 fps 视频
（50 mm 圆标 + 每 10 mm 一格的标尺 + 一条 30 px 外的暗带干扰），
解析轨迹为已知半正弦深蹲（0.30 m / 0.50 s 下降 + 0.50 s 上升），
经 ffmpeg 编码后跑完整工具链。实测：

| 指标 | 真值 | 提取值 | 误差 |
|---|---:|---:|---:|
| 幅度 | 0.3000 m | 0.299946 m | **−0.05 mm** |
| 向心均速 | 0.6000 m/s | 0.5974 m/s | **−0.0026 m/s** |
| 峰值 | 0.9425 m/s | 0.9375 m/s | **−0.0050 m/s** |
| 底部时间 | 1.3000 s | 1.2979 s | −0.2 帧 |
| 顶部时间 | 1.8000 s | 1.8000 s | 0 帧 |
| 预算 | — | u_amp 0.45 mm / u_mean 0.0036 / u_peak 0.0029 | — |

这条测试覆盖：容器/源帧率换算、尺度、圆标跟踪（含邻近暗带干扰）、
分段、亚帧端点、SG 峰值、预算与 CSV 列。**它是新拍摄路径的主要验证依据。**

### 3.2 2026-12-15b 旧素材交叉核对（非 L1 素材）

旧素材 120 fps、没有专用圆标、只有传感器盒可跟，用 `template` 模式：

```bash
.venv/bin/python Tools/truth_extract.py \
  --video analysis/2026-12-15b/IMG_9630.mov --source-fps 120 \
  --tracker template --crop 400,780,220,640 \
  --template 65,62,62,40 --template-frame 360 --search 24 \
  --scale-px-per-mm 0.5128 --offset 15.40 --exclude 1 \
  --endpoint platform \
  --out /tmp/old_truth.csv
```

结果（`--endpoint platform`，尽量对齐旧人工真值的“平台中心”口径）：

| 指标 | 差异 |
|---|---|
| 5 组全部检出，首尾时间 | 底部时刻与旧真值差 0.00–0.15 s；顶部差 0.00–0.06 s |
| 幅度 | 与旧真值 MAE ≈ 23 mm（旧真值自身 ±5% ≈ ±39 mm） |
| 追踪轨迹 vs 旧人工轨迹 | 无跳变，逐帧差 std ≈ 4 px（旧轨迹是整数像素） |
| 峰值 | 比旧真值高 0.06–0.08 m/s（旧口径是 120 Hz + 25 ms 高斯平滑，定义不同） |
| 均速 | 比旧真值高约 0.10 m/s（旧真值的平台中心定义与协议的极值定义不同，**不可直接比**） |

结论：工具在旧素材上能稳定复现同一动作与量级，差异可归因于**端点口径**和旧参考的
自身极限，而不是跟踪失败。旧素材仍是 C 级参考，不能用于 L1 验收。

## 4. 局限与待改进

- **端点时间**：240 fps 下亚帧端点不确定度按 0.5 帧计入预算；合成测试实际约
  0.2 帧。若要进一步压低均速的参考不确定度，需要按解析形状（半正弦）做模型拟合，
  而不是通用二次拟合。
- **峰值预算**：合成测试实际误差 0.005 m/s 略高于报告的 0.0029，说明
  `smoothing` 分项偏乐观；conservative 的做法是把 `u_peak` 取 max(预算, 0.5×平滑差)。
- **圆形目标**：依赖白卡黑圆的高对比度。逆光、反光、圆标部分出画都会让质量下降；
  QA 的 `qualityP05` 和 `warnings` 用来发现。
- **滚动快门**：当前不做校正（iPhone 240 fps 行时间 ~3.9 µs，0.4 m 行程约 1.5 ms，
  对均速约 0.3%）。协议允许把它计入预算；若实测超预算，需要在工具里加
  `--rolling-shutter-lines/--rolling-shutter-readout-ms` 做时间重映射。
- **手动窗口**：`--windows "bottom:top;..."` 可绕过自动分段；validation 场建议
  先自动跑一遍，再用 App 的 rep 时间核对，确认 12 组一一对应。
- 工具不做视频分割之外的“真值审计”；写进 manifest 的 `reference` 数值仍要人工核对。

## 5. 与其他文档的关系

- 拍摄与真值口径的唯一标准：[L1-DATASET-V1.md](L1-DATASET-V1.md)（本工具实现 §6）。
- 判定规则：[L1-ACCEPTANCE.md](L1-ACCEPTANCE.md)。
- 基准台：[bench/README.md](../bench/README.md)（本工具的 CSV 直接喂它）。
- 旧拍摄指南：[VIDEO-CALIBRATION.md](VIDEO-CALIBRATION.md)（仅供背景，不作 L1 依据）。
## 6. 拍完当场自检（`Tools/capture_check.py`）

视频处理完、人还没走之前跑一遍，避免整场因为漏抓/丢包/参考不足作废：

```bash
python3 Tools/capture_check.py \
  --session analysis/2026-12-20-l1-v1/tune/mfx_20261220_153000.json \
  --truth   bench/data/2026-12-20-l1-v1/tune/video_truth.csv \
  --truth-qa bench/data/2026-12-20-l1-v1/tune/truth_qa.json \
  --expect-reps 12 --require-validation
```

它检查：

| 组 | 检查 |
|---|---|
| 视频前置 | 每条片先跑 `Tools/clip_audit.py --video <mov>`（退出码 0 合格 / 1 缺帧 / 2 读不了）；`truth_qa.json` 的 `droppedFrames > 2` 或 `effectiveFps` 偏离 >2% 只记 **WARN**，不 FAIL |
| App 会话 | raw 包存在、EA03/EA04 双流、计数器丢包/重复（8 位回绕正确识别）、到达时间 vs 设备时钟、组数是否符合脚本、每组幅度/峰值/时长/波形是否合理、组时间顺序 |
| 真值 | 行数与组数一致、每组真值窗口是否落在对应 App rep 区间（±0.10 s）、`truth_qa.json` 的跟踪质量/静态噪声/慢动作倍率/时间基（`pts+cfr` 时倍率应为 ~1） |
| 参考 | 三项预算是否 ≤ L1 门限/3；`--require-validation` 时不足即 FAIL，否则只 WARN（可作 tune） |

退出码：0 无失败、1 有失败、2 输入缺失。**FAIL 不要试图“后面再修”**——重拍比事后
补救便宜；WARN 记进 capture record。

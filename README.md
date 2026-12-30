# MFX Velocity App

iOS 客户端：连接 **Move FactorX (MFX)** VBT 设备，实时提取**速度**与**位移**数据，支持实时反馈与 CSV 导出。

> 最近更新：项目已经在 **Xcode 里跑起来**。除了补齐 BLE 连接层与模拟数据回放，还把两页界面按设计三选一落地——**训练页用「仪器盘」、记录页用「训练日志」**（见下文「界面设计」），并加入 VBT 速度分区。

![训练页](docs/screenshots/training.png)
![记录页](docs/screenshots/session.png)
![单组回看](docs/screenshots/rep-detail.png)

## 在 Xcode 里运行

```bash
open MFXApp.xcodeproj
# 选 iPhone 模拟器 → ⌘R
```

- **模拟器演示**：在 Scheme 的 Run → Arguments 里加 `-mfx-demo`，或者进 App 后打开「模拟数据」开关；前者会自动开始播放合成深蹲流。
- **打开记录页**：Run 参数再加 `-mfx-tab-session`（截图/演示用）；再加 `-mfx-show-archive-detail` 会直接打开最新一场历史明细。
- **真机**：连上 iPhone，签名后运行；首次扫描前需允许蓝牙权限（Info.plist 已声明 `NSBluetoothAlwaysUsageDescription`）。

**硬件连接流程**：连接设备 → 设备列表选 MFX（名称匹配的排最前并标 `MFX`）→ 握手 → 订阅 `9949EA03` →
若 2.5 s 内没有数据帧，自动向 `9949EA01`/`9949EA02` 写 `0x01` 启动推流 → **数据流已开**。
状态下方 **GATT 诊断** 会显示每个特征各自的帧数与最近字节，`EA03 数据帧` 这一行是“能不能做动作捕捉”的唯一判据；
断开后支持免扫描「重连上次设备」。协议细节见 [docs/MFX-PROTOCOL.md](docs/MFX-PROTOCOL.md)。

工程由 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 从 `project.yml` 生成（`brew install xcodegen && xcodegen generate`）。生成结果已提交，日常改代码不需要重新生成；改了 target / 文件目录结构后再跑一次即可。

## 功能

- 扫描并连接 MFX 设备（列表选择 + 下次免扫描重连，按名称识别排前）
- 连接后 **GATT 诊断**：逐个特征的帧数 + 最近字节、启动命令次数，并可在面板里「重新激活数据流」
- 实时速度读数（m/s，区分**向心 / 离心**）与位移（m）＋ 实时速度波形
- 从 `9949EA03` 的 20 字节 IMU 包实时积分出速度/位移（逐包 3 个连续样本，约 66–100 Hz），自动动作（rep）检测：峰值速度、平均向心速度、动作幅度（ROM）、时长；EA04 陀螺仪流已接入引擎的姿态传播，默认关闭、待受控转动标定
- **自动组录制 + 事后动作标注**：打开且设备连接即可，不用选动作；每组首个 rep 按方向/位移自动给出深蹲族/硬拉族/水平族**建议预填**，同 workout 组间换动作会重新给建议。20 秒无新动作自动关组并播报一次“第 N 组已记录 X 次”，15 分钟无动作/设备断开/App 退后台自动收尾。训练中不弹卡片；workout 收尾后（或下次打开 App）弹「标注动作」卡片，按组列出组号/次数/时间/建议，支持范围归类（如 1–3 组=深蹲+负荷、4–6 组=硬拉+负荷）、逐组选动作/负荷、一键确认全部建议；记录页随时可「标注」并显示待标注徽标。标注后按所选动作配置用 raw 重放重算/重分段对应组（其余组保持原测量、rep 编号重排），成功组写 confirmed + `exerciseChange` 审计，raw 不变；重放失败保留原记录并提示；未标注场次不进动作维度统计。组内零语音（无逐次“本次完成”），App 内可静音；动作选择/方向条降为高级设置默认不显示。VL 语音仍默认关闭。流程与配置影响见 [docs/AUTO-EXERCISE-RECOGNITION.md](docs/AUTO-EXERCISE-RECOGNITION.md)。
- **标定失锁恢复、首 rep 补切与组内姿态提示**：开局/出杠被运动污染时不再整场作废——未武装/未捕获持续 2.5 s 自动滚动重标定（raw 保留），训练页醒目标出「标定中 / 未武装」；录制层保留约 8 s raw 环形缓冲，rearm 后以稳定朝向补切武装前开始的首 rep 并去重。warning 不再以开场朝向为基准：每组以首 rep 前稳定 armed 朝向为基线，只对组内超限（10°）写 `attitudeExceeded`/组级 warning，组前/回杠整杆轴向转动不告警；`calibrationRetryCount` 只作诊断。水平影子建议需两连次确认、小动作不产生正式 `sledPush` 组。详见 [docs/CALIBRATION-RECOVERY.md](docs/CALIBRATION-RECOVERY.md)。
- 训练记录页从 `Documents/sessions/` 读取**全部历史场次**（重启/重装后仍在），没有 rep 的采集也会以「原始记录」列出；右上角「导出数据」可导出**合并 CSV**或**整目录 ZIP**，单场可单独分享 CSV/JSON。**每完成一次自动存档**（`…csv` 汇总 + `…json` 逐帧波形 + 原始包），App 被杀也不丢
- **单次回看**：点记录页任意一次 → 速度曲线、峰值点、最低点（离心→向心转折），并显示「下降→上升循环」次数，一眼分辨“一次猛蹲”和“两次被合并”
- 向心段 = 位置曲线最大抬升（谷→峰）：幅度 = 上升段位移，均速 = 上升段位移/时间，峰值 = 上升段最大速度；符号为**向上/向心为正**（旧版符号相反，曾把离心段当向心）
- 精度修复（2026-12-15，对照标准奥杆慢动作视频）：窗口从动作起点开始（不再等 0.3 g 阈值，基线慢速 1.71 m/s² 也能抓全）；包计数器重建均匀时钟；测量用冻结的重力/偏置快照；去掉高通与动作期 ZUPT；灵敏度修正 1.9%；解析真值误差 ≤2%
- **精度**：梯形积分；CSV 6 位小数、JSON 全精度、界面 3 位小数；JSON 侧车新增 `raw`（EA03/EA04 原始包 + 到达时间），可离线复跑引擎做视频真值对比
- **陀螺仪标定**：App 内 5 秒引导倾斜（快速路径）；或用 `Tools/gyro_calibrate.py` 多段受控滚动离线拟合 scale/逐轴符号/零偏，生成 `gyro_calibration.json` 放进 App 的 Documents 后重启自动导入（校验失败不生效）。见 [docs/GYRO-CALIBRATION.md](docs/GYRO-CALIBRATION.md)
- **行程标定**：用卷尺量一次真实行程，按 `真值/实测` 生成每台设备自己的比例系数（速度与幅度同时生效），并显示标定后残差；见记录页「行程标定」
- **精度验证（L1 内部验收）**：门限、参考充分性和验收规则见 [docs/L1-ACCEPTANCE.md](docs/L1-ACCEPTANCE.md)；当前基线见 [docs/L1-BASELINE.md](docs/L1-BASELINE.md)。只有 `validation` 数据且参考不确定度 ≤ 目标/3 才能判定通过/不通过；开发集只用于定位问题。**不要把这套指标当成 100× 精度承诺。**
- **L1 基准台**：`bench/accuracy_bench.py` 从 session JSON 的原始包重放真实 Swift 引擎，对比视频真值并输出逐组/汇总误差、漏抓多抓、重复性 CV 和参考充分性；`MFXReplay --json` 提供机器可读回放。当前 2026-12-15b 基线是参考等级 C 的开发集，不能用于验收；拍摄标准见 [docs/L1-DATASET-V1.md](docs/L1-DATASET-V1.md)
- **误差预算**：现有硬件的噪声/慢漂、姿态、采样与丢包预算见 [docs/ERROR-BUDGET.md](docs/ERROR-BUDGET.md)。2026-12-16 复核与修复：(a) 该固件包计数器为低 8 位循环、高字节固定，跨回绕丢包被压缩的盲区已修；(b) 包间隔估计改为成对斜率中位数，去掉了一次投递停顿造成的 +0.43% 时钟偏差（相当于 6.4 mm 幅度）；(c) 静止 \|g\| 与标称 0.1 mg/LSB 不一致，App 自标定后绝对量不受影响，但按 LSB 写死的阈值仍需在 Dataset v1 上复核；(d) 1.2 s 慢速动作的 5 mm 门限受静止慢漂限制很紧，需 Dataset v1 验证。
- **真值工具**：`Tools/truth_extract.py` 把 240 fps 原始视频（iPhone 慢动作容器）转成 `video_truth.csv`+预算 QA：原生帧/PTS、50 mm 圆标亚像素跟踪、亚帧端点、SG 峰值、参考不确定度；带单元测试与合成 240 fps 端到端测试（幅度误差 0.05 mm）。用法见 [docs/TRUTH-EXTRACT.md](docs/TRUTH-EXTRACT.md)；拍完用 `Tools/capture_check.py` 当场自检（组数、丢包、真值配对、参考是否够格）
- **模拟数据回放**：无硬件时用同格式的合成 IMU 包驱动整条管线（`-mfx-demo` 或界面开关）

## 界面设计

三版方向初稿在 [design-demos/](design-demos/)（HTML + 截图，选定记录见 `direction-approved.md`），最终采用 **A 训练页 + B 记录页**：

- **训练页 · 仪器盘（A）**：深炭黑 + 单一青柠信号色；巨型速度读数、五段**速度分区刻度**（游标指当前位置）、位移行程条、实时速度波形与最近动作。等宽数字，面向训练中「一瞥即读」。
- **记录页 · 训练日志（B）**：暖纸 + 墨黑 + 朱红批注；衬线数字（Georgia / 宋体）与账簿式逐次表格，强度分区堆叠条写在页脚，结尾是按本次数据生成的小结。历史记录按场次列出（次数/峰值/幅度），点开看整场明细；顶部「导出数据」提供合并 CSV / ZIP。两页分别用深/浅色方案，切换 tab 时状态栏自动适配。
- **单次回看（记录页点开）**：同一套纸面语言画一条速度曲线——零线、正向填充、峰值红点、最低点虚线，下面用一句话说明循环次数与判定规则。
- **共用领域模型**：`VelocityZone`（力量 / 加速力量 / 力量速度 / 速度力量 / 速度，阈值 0.50 / 0.75 / 1.00 / 1.30 m/s，Bryan Mann · GymAware 常用表，属训练处方参考而非生理硬边界）。

## v0.4 界面 / 声明变更

（上文「界面设计」里的训练页实时五段速度分区条与记录页小结，v0.4 起按以下口径调整。）

- **训练页**巨型读数改为「实时 · 瞬时速度」并标明「非最终 rep 成绩」；实时速度统一 2 位小数（CSV/JSON 仍全精度）。实时刻度只画**速度绝对值**的 m/s 刻度，不再把离心或水平瞬时速度套进力量/速度分区；新增「最近完成」的均速/峰值一瞥值。
- **记录页**删除「注意疲劳」「可以继续加 2.5–5 kg」等无依据建议，只陈述已记录数据（峰值差注明「不等同于疲劳证据」）。速度分区仅用于**竖直完成次均速**；水平 Beta 不显示分区，详情显示 MPV（与 MCV 差 ≥0.005 m/s 时）、「向心优先」标签。
- **本场信息**入口为原生 `.sheet` 表单：负荷 kg、运动员、目标次数、备注、VL 阈值 → `MFXSessionMetadata`；动作选择降为「高级（默认不显示）」里的**预填建议**，不是最终动作（最终动作由待标注卡片/记录页标注决定）；默认自动组/自动建议，手动组边界也在高级设置里、默认关。
- **水平模式**在训练页、记录页与单次回看标「Beta」：已接线，尚未 validation，不承诺精度；不支持往返/滚杆。
- 对外口径见 [docs/PRODUCT-STATUS.md](docs/PRODUCT-STATUS.md)，待 owner 决定见 [docs/OPEN-DECISIONS.md](docs/OPEN-DECISIONS.md)，分发与隐私见 [docs/DISTRIBUTION.md](docs/DISTRIBUTION.md)，指标定义见 [docs/METRIC-CONTRACT.md](docs/METRIC-CONTRACT.md)。

## 架构

```
MFXBLEClient ──(uuid, Data)──▶ MFXProtocol.decode ──▶ MFXMotionEngine ──▶ MFXSessionRecorder ──▶ UI / CSV
 (CoreBluetooth)               (20B IMU 包)          (重力/积分/rep 检测)   (会话状态+导出)
        ▲                                                      ▲
        └──────────── MFXDemoPlayback（同格式合成包，走同一条管线）┘
```

- `MFXBLEClient`：懒加载 `CBCentralManager` → 扫描 → 连接 → 遍历 GATT → **顺序订阅**实时流特征（`EA03`/`EA04`，先加速度后陀螺）→ 无帧时写启动命令；暴露 `state` / `frameCounts` / `lastFrameHex` / `dataStreamIsLive` 给界面。
- `MFXProtocol`：真机帧格式（20 字节 = 2B 计数器 + 3×XYZ int16，0.1 mg/LSB）与厂商 UUID；解码失败返回 nil（包头/残帧直接丢弃）。
- `MFXMotionEngine`：重力 EMA + 方向投影 + 冻结测量快照 + 动作起点窗口 + 梯形积分 + 端点去趋势结算 ROM/向心均速，含四条丢弃规则（见 [docs/MFX-PROTOCOL.md](docs/MFX-PROTOCOL.md)）。
- `MFXPacketClock`：用包计数器重建均匀采样时钟；包间隔取成对斜率中位数（约 1–3 s 的配对），单次 BLE 投递停顿不会把整窗速率带偏（BLE 到达时间成簇且会成段延迟）。
- `MFXSessionRecorder`：把引擎输出接到会话状态（日期映射、峰值、rep 列表、CSV）；时钟可注入，测试/回放按真实采样率驱动；1B 起管理 workout→set→rep、VL 运行门和语音事件，2026-12-29 起默认自动开/并/收组、超时收尾、组间总结，并以影子水平引擎+首 rep 方向/位移做自动动作识别（组级写入、组间重识别）；每次完成与退到后台时自动存档。
- `MFXSessionArchive`：`Documents/sessions/` 下的会话文件——CSV 汇总（Excel 友好）+ JSON 侧车（含每组 `t/v/a` 逐帧波形、循环次数、设备名），保留最近 30 场，删旧时成对删除。
- `MFXDemoPlayback`：25 Hz 合成 IMU 包（2 s 静置 + 3 s 深蹲动作 + 1.2 s 收尾），与真机同格式，因此模拟数据走的是**和生产完全相同的**解码与动作检测路径。
- UI：训练页（大号速度读数 + 位移 + 波形 + 动作流）、记录页（历史卡片 + 汇总 + 分享导出）。

**Target 划分**：`MFXCore`（framework：BLE 客户端、协议、运动引擎、录制器、模型，只依赖 Foundation + CoreBluetooth）；`MFXApp`（iOS App：SwiftUI）；`MFXAppTests`（XCTest，覆盖协议解码、真实抓包回放、运动引擎、模拟回放、CSV）。

## 测试

```bash
# Xcode / 模拟器
xcodebuild -project MFXApp.xcodeproj -scheme MFXApp \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test

# 没有 Xcode 时（纯 Swift 工具链）
swift run VerifyCore

# L1 精度基准：复跑基线 + 基准台自测
python3 bench/accuracy_bench.py \
  --manifest bench/manifests/2026-12-15b-baseline.json \
  --out bench/reports/2026-12-15b-baseline.md \
  --json-out bench/reports/2026-12-15b-baseline.json
python3 -m unittest discover -s bench/tests -v
# 真值工具测试（需要 numpy + ffmpeg；见 docs/TRUTH-EXTRACT.md）
.venv/bin/python -m unittest discover -s Tools/tests -v
```

140 个 XCTest / 51 条 VerifyCore 断言全部通过：协议解码（真实帧）、包计数器时钟（成簇/丢包/回绕、8 位回绕跨丢包、回退重启、16 位回绕丢包、投递停顿不抬升间隔、真实突发抓包匹配总速率）、**解析真值恢复（正常/慢速/浅蹲，距离/均速/峰值误差 ≤2%）**、真实抓包回放（1 条完整离心→向心 rep）、静止噪声不触发、长动作丢弃、两次动作分别计数、单次波形与循环次数、自动存档（命名/追加/保留/JSON 波形 + 原始包、历史分组、合并 CSV、ZIP、capture 尾部强制落盘）、行程标定（比例/重算/持久化/CSV 精度）、帧流接线、CSV、设备名匹配与 GATT 模型、速度分区边界与刻度映射。另有 15 个 L1 基准台测试（指标、参考充分性、调参/验证隔离、漏抓、配对错位、CV 有效性、负参考拒绝、时间映射校验、`travelScale` 传递、`--fail-on-gate`、CLI 报告）。

> 注意：解析真值/合成回放与 XCTest 全绿只证明算法实现和边界处理正确，不等于精度达标。真实视频真值的结果以 `bench/reports/` 为准。

## 硬件联调（macOS CLI 探针）

`MFXScanTool` 是最小可用的 BLE 探针（仅 macOS），用于连接真机做协议逆向的数据采集：扫描外设 → 连接 → 枚举全部 GATT 服务与特征 → 订阅所有 notify 特征 → 十六进制打印并把原始通知帧落盘为 `.bin`。

```bash
swift build --target MFXScanTool
.build/out/Products/Debug/MFXScanTool --connect MFX --duration 60 --out cap.bin
```

协议已确认（[docs/MFX-PROTOCOL.md](docs/MFX-PROTOCOL.md)），探针现在主要用于复核固件差异：换固件/换单元时先看
`EA03` 是否推帧、帧长是否仍为 20 字节。注意：CLI 进程由宿主拉起时，TCC 蓝牙权限归属于宿主 App。

## 状态

- ✅ Xcode 工程 + iOS App：训练页 / 记录页 / CSV 导出 / 模拟回放，模拟器与真机可运行
- ✅ Core 层 BLE 连接、设备选择、逐特征 GATT 诊断、推流启动命令、上次设备重连、动作检测、导出（XCTest 覆盖）
- ✅ 传感器路线已定：**MFX 硬件优先**；Push Band 无公开 SDK/协议、没有可复用现成方案，暂不引入（见 [docs/SENSOR-BACKENDS.md](docs/SENSOR-BACKENDS.md)）
- ✅ 真机协议已打通：`9949EA03` 20 字节 IMU 包 → 速度/位移/rep（协议与证据见 [docs/MFX-PROTOCOL.md](docs/MFX-PROTOCOL.md)）
历史决策材料见 [DECISION_CARDS.md](DECISION_CARDS.md)、[DECISION_CARD_FINAL.md](DECISION_CARD_FINAL.md)。

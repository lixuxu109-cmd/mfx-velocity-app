# MFX Velocity App

iOS 客户端：连接 **Move FactorX (MFX)** VBT 设备，实时提取**速度**与**位移**数据，支持实时反馈与 CSV 导出。

> 本轮更新：项目已经在 **Xcode 里跑起来**。新增 `MFXApp.xcodeproj`（由 `project.yml` 经 XcodeGen 生成），补齐了原先缺失的 BLE 连接层、动作记录器与两页 SwiftUI 界面，并加入**模拟数据回放**，没有硬件也能在模拟器上完整演示「连接 → 实时读数 → 动作检测 → 记录 → 导出 CSV」全链路。

![训练页](docs/screenshots/training.png)
![记录页](docs/screenshots/session.png)

## 在 Xcode 里运行

```bash
open MFXApp.xcodeproj
# 选 iPhone 模拟器 → ⌘R
```

- **模拟器演示**：在 Scheme 的 Run → Arguments 里加 `-mfx-demo`，或者进 App 后打开「模拟数据」开关；前者会自动开始播放合成深蹲流。
- **打开记录页**：Run 参数再加 `-mfx-tab-session`（截图/演示用）。
- **真机**：连上 iPhone，签名后运行；首次扫描前需允许蓝牙权限（Info.plist 已声明 `NSBluetoothAlwaysUsageDescription`）。

**硬件连接流程**：连接设备 → 设备列表选 MFX（名称匹配的排最前并标 `MFX`）→ 握手/订阅 → 已连接；
状态下方 **GATT 诊断** 可查看服务树（服务/可订阅特征/厂商服务/已收帧数）。传感器不推数据时，
先在设备上开始一次测量再重连；断开后支持免扫描「重连上次设备」。详见 [docs/SENSOR-BACKENDS.md](docs/SENSOR-BACKENDS.md)。

工程由 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 从 `project.yml` 生成（`brew install xcodegen && xcodegen generate`）。生成结果已提交，日常改代码不需要重新生成；改了 target / 文件目录结构后再跑一次即可。

## 功能

- 扫描并连接 MFX 设备（列表选择 + 下次免扫描重连，按名称识别排前）
- 连接后 **GATT 诊断**：服务/可订阅特征/厂商服务/已收帧数，判断设备是否进入推流状态
- 实时速度读数（m/s，区分**向心 / 离心**）与位移（m）＋ 实时速度波形
- 自动动作（rep）检测：峰值速度、平均向心速度、动作幅度（ROM）、时长
- 训练记录列表 + CSV 导出（系统分享面板）
- **模拟数据回放**：无硬件时用合成深蹲流驱动整条管线（`-mfx-demo` 或界面开关）

## 架构

```
MFXBLEClient ──raw Data──▶ MFXDataParser ──▶ MFXSessionRecorder ──▶ SwiftUI UI / CSV
 (CoreBluetooth)        (协议接缝)       (动作检测+导出)         (实时反馈)
        ▲
  MFXDemoPlayback（合成帧，走同一条管线）
```

- `MFXBLEClient`：懒加载 `CBCentralManager` → 扫描 → 连接 → 遍历 GATT → 订阅**所有** notify 特征，把原始字节交给上层；同时暴露 `state` / `devices` / `frameCount` 给界面。协议无关。
- `MFXDataParser`：**唯一需要逆向后修改的接缝**。`MFXPlaceholderParser` 是占位实现（16 字节帧 = 两个 little-endian double：速度、位移），拿到真机帧格式后整体替换。
- `MFXSessionRecorder`：动作检测（位移离开静止带 → 开始；回到静止带并连续 5 帧/0.2 s → 结束）、峰值/平均向心速度、幅度（ROM）、CSV 导出。
- `MFXDemoPlayback`：60 Hz 合成深蹲动力学（3 s 一个循环：静止 → 下蹲 → 站起 → 静止），编码成与占位解析器一致的字节帧，因此模拟数据走的是**和生产完全相同的**解析与动作检测路径。
- UI：训练页（大号速度读数 + 位移 + 波形 + 动作流）、记录页（历史卡片 + 汇总 + 分享导出）。

**Target 划分**：`MFXCore`（framework：BLE 客户端、解析器、录制器、模型，只依赖 Foundation + CoreBluetooth）；`MFXApp`（iOS App：SwiftUI）；`MFXAppTests`（XCTest，覆盖解析器、动作检测、模拟回放、CSV）。

## 测试

```bash
# Xcode / 模拟器
xcodebuild -project MFXApp.xcodeproj -scheme MFXApp \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test

# 没有 Xcode 时（纯 Swift 工具链）
swift run VerifyCore
```

17 个 XCTest / 22 条 VerifyCore 断言全部通过：解析、单次/多次动作、静止噪声不触发、静止停留判定、速度尖峰过滤、模拟回放两整组、CSV 表头与行数、设备名匹配与 GATT 模型。

## 硬件联调（macOS CLI 探针）

`MFXScanTool` 是最小可用的 BLE 探针（仅 macOS），用于连接真机做协议逆向的数据采集：扫描外设 → 连接 → 枚举全部 GATT 服务与特征 → 订阅所有 notify 特征 → 十六进制打印并把原始通知帧落盘为 `.bin`。

```bash
swift build --target MFXScanTool
.build/out/Products/Debug/MFXScanTool --connect MFX --duration 60 --out cap.bin
```

抓到帧后按 [REVERSE_ENGINEERING.md](REVERSE_ENGINEERING.md) 替换 `MFXDataParser` 即可，UI 与录制逻辑不用动。注意：CLI 进程由宿主拉起时，TCC 蓝牙权限归属于宿主 App。

## 状态

- ✅ Xcode 工程 + iOS App：训练页 / 记录页 / CSV 导出 / 模拟回放，模拟器与真机可运行
- ✅ Core 层 BLE 连接、设备选择、GATT 诊断、上次设备重连、动作检测、导出（XCTest 覆盖）
- ✅ 传感器路线已定：**MFX 硬件优先**；Push Band 无公开 SDK/协议、没有可复用现成方案，暂不引入（见 [docs/SENSOR-BACKENDS.md](docs/SENSOR-BACKENDS.md)）
- ⏳ 待真机：MFX BLE 厂商服务与帧格式（现有结论：只暴露 Apple 标准 GATT，需在设备上触发测量后复测；见 REVERSE_ENGINEERING.md）
历史决策材料见 [DECISION_CARDS.md](DECISION_CARDS.md)、[DECISION_CARD_FINAL.md](DECISION_CARD_FINAL.md)。

# MFX Velocity App

iOS 客户端：连接 **Move FactorX (MFX)** VBT 设备，实时提取**速度**与**距离**数据，支持实时反馈与 CSV 导出。

官方 MFX-Sport app 没有公开 SDK 或 BLE 协议文档。本项目的核心设计是**可插拔协议层**：BLE 连接、订阅、UI、导出全部与具体字节格式解耦；拿到真机后做逆向（见 [REVERSE_ENGINEERING.md](REVERSE_ENGINEERING.md)），只需替换 `MFXDataParser` 一个实现即可。

## 功能

- 扫描并连接 MFX 设备（自动按名称匹配，回退到首个外设）
- 实时速度读数（m/s）与位移（m）
- 自动动作（rep）检测：峰值速度、平均速度、距离、时长
- 训练记录列表 + CSV 导出（rep 级汇总）

## 架构

```
MFXBLEClient ──raw Data──▶ MFXDataParser ──▶ MFXSessionRecorder ──▶ SwiftUI UI / CSV
 (CoreBluetooth)      (协议接缝)     (动作检测+导出)      (实时反馈)
```

- `MFXBLEClient`：扫描 → 连接 → 发现服务 → 订阅通知。协议无关的字节流出口。
- `MFXDataParser`：**唯一需要逆向后修改的接缝**。`MFXPlaceholderParser` 是占位实现（16 字节帧 = 两个 little-endian double），拿到真机帧格式后整体替换。
- `MFXSessionRecorder`：动作检测（位移回到起点即完成一组）、峰值/均值统计、CSV 导出。
- UI：训练页（大号等宽速度读数 + 位移 + 最近动作流）、记录页（历史 + 导出）。

**Target 划分**：`MFXCore`（library：BLE 客户端、解析器、录制器、模型，仅 Foundation +
CoreBluetooth，无 Xcode 也可编译测试）；`MFXApp`（executable：SwiftUI UI 层，依赖
`MFXCore`）。

## 构建

**命令行（CI / 核心层验证）：**

核心层（BLE 客户端、解析器、动作检测、CSV 导出）拆为独立的 `MFXCore` library target，
只依赖 Foundation + CoreBluetooth，在无 Xcode 的 Swift 工具链上即可编译验证：

```bash
swift build --target MFXCore
```

UI 层（SwiftUI）依赖 `@State` 宏插件，仅完整版 Xcode 可编译，故整包构建走 Xcode 侧。

**硬件联调（macOS CLI 探针）：**

`MFXScanTool` 是最小可用的 BLE 探针（仅 macOS，Foundation + CoreBluetooth），用于连接
真机做协议逆向的数据采集：扫描外设 → 连接 → 枚举全部 GATT 服务与特征 → 订阅所有 notify
特征 → 十六进制打印并把原始通知帧落盘为 `.bin`。

```bash
swift build --target MFXScanTool
.build/out/Products/Debug/MFXScanTool                  # 扫描 8 秒，打印设备表
.build/out/Products/Debug/MFXScanTool --connect 0     # 连接表中 0 号设备，抓帧 30 秒
.build/out/Products/Debug/MFXScanTool --connect MFX --duration 60 --out cap.bin
```

抓到帧后按 [REVERSE_ENGINEERING.md](REVERSE_ENGINEERING.md) 步骤 5 做协议逆向。注意：CLI
进程由宿主（Harness）拉起时，TCC 蓝牙权限归属于宿主 App，需先在
**系统设置 > 隐私与安全性 > 蓝牙** 中允许宿主进程，否则扫描会卡在未授权状态。

**Xcode（iOS 真机/模拟器）：**

```bash
brew install xcodegen
xcodegen generate   # 生成 MFXApp.xcodeproj
open MFXApp.xcodeproj
```

## 测试

XCTest 测试位于 `Tests/MFXAppTests`（依赖 `MFXCore`），在 Xcode 中运行 `swift test` 或
⌘U。本机无 Xcode 时，核心层逻辑改用独立可执行程序跑相同断言验证。

## 状态

- ✅ 骨架完成：连接流、占位解析器、动作检测、UI、CSV、测试
- ⏳ 待真机：BLE GATT 服务/特征 UUID 与帧格式逆向（见 REVERSE_ENGINEERING.md）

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

## 构建

**命令行（CI / 快速验证）：**

```bash
swift build
swift test
```

**Xcode（iOS 真机/模拟器）：**

```bash
brew install xcodegen
xcodegen generate   # 生成 MFXApp.xcodeproj
open MFXApp.xcodeproj
```

## 测试

```bash
swift test
```

覆盖：解析器（占位帧格式、头部帧过滤、零值）、动作检测（单组/多组索引/距离累计）、CSV 往返。

## 状态

- ✅ 骨架完成：连接流、占位解析器、动作检测、UI、CSV、测试
- ⏳ 待真机：BLE GATT 服务/特征 UUID 与帧格式逆向（见 REVERSE_ENGINEERING.md）

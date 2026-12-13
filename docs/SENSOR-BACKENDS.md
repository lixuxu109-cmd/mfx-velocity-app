# 传感器接入方案：MFX 优先，Push Band 评估结论

> 决策日期：2026-12-13 · 对应 PR：Xcode 实现 + 硬件连接层

## 结论

**用 MFX 硬件连接，不引入 Push Band。**

理由：

1. **MFX 硬件在手**：Move FactorX（MFX）VBT 传感器已购，零采购成本，且是当前唯一可立即联调的设备。
2. **Push Band 没有可直接复用的现成接入方案**：公开渠道检索不到 Push Band 的 BLE 协议文档、官方 SDK 或第三方可复用实现；其数据只在官方 App 内闭环。要接入只能自己做逆向（与 MFX 逆向同等工作量）或走厂商商务合作，因此不满足「现成方案」这个条件。
3. 架构已经把「传感器」做成可替换层，将来拿到 Push Band / GymAware 的协议或 SDK，只需替换 `MFXBLEClient` + `MFXDataParser`，UI、动作检测、导出全部不动。

> 注：Push Band 的精度优势（IMU VBT 与力板基准 ±0.02 m/s 级别）是**测量精度**上的优势，不等于**接入方案**现成。等 MFX 链路跑通、确实需要更高精度时再评估采购。

## 数据链路与接缝

```
MFXBLEClient（BLE 连接/订阅，协议无关）
        │ raw Data
        ▼
MFXDataParser  ← 唯一需要按真实帧格式替换的接缝
        │
        ▼
MFXSessionRecorder（动作检测 / 统计 / CSV）
        │
        ▼
SwiftUI（训练页 / 记录页）
```

- 换传感器 = 换 `MFXBLEClient`（如果 BLE 流程不同）+ 换 `MFXDataParser`（帧格式）。
- 新增传感器只需保证产出同样的 `Data` 帧并注入 `onRawData`，动作检测与界面无需改动。

## MFX 硬件联调步骤（App 内）

1. App →「连接设备」→ 设备列表里选 MFX（名称含 `MFX` / `Move Factor` / `VBT` 的会排在最前并标 `MFX` 标签）。
2. 连接后状态依次为：连接中 → 握手/枚举服务 → 订阅数据流 → 已连接。
3. 点下方 **GATT 诊断** 条查看：服务数、可订阅特征数、厂商服务数、已收到帧数。
   - 只有 Apple 标准服务（`0x1800/0x1801/0x180A/0x180F`）且 0 帧 → 设备还没进入推流状态。
   - 出现厂商服务 + 可订阅特征但 0 帧 → 需要在设备上按开始测量/装好传感器开始动作。
   - 有帧 → 用 `REVERSE_ENGINEERING.md` 里的方法对照官方 App 数值反推字段，替换 `MFXPlaceholderParser`。
4. 断开后再次连接可直接「重连上次设备」，免扫描。

## 已知限制

- iOS 蓝牙权限：首次扫描需允许（Info.plist 已声明）。
- 部分厂商设备需要配对（bonding）或先写一个「开始」命令才会推流；当前客户端只做扫描/连接/订阅，写命令的触发方式需拿到协议后补。
- 模拟器没有真实 BLE 外设，列表为空属正常；用 `-mfx-demo` 演示数据链路。
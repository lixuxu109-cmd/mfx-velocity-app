# 逆向工程计划：MFX BLE 协议

> **状态：已完成（2026-12-13）。** 结论写在 [docs/MFX-PROTOCOL.md](docs/MFX-PROTOCOL.md)：
> 厂商服务是 `9949E900` / `9949EA00` / `9949EB00`，动作数据走高 notify 的 `9949EA03`，
> 20 字节一帧（2B 计数器 + 3×XYZ int16，0.1 mg/LSB）；固件需要先收到 `0x01` 启动命令才推流。
> 下面保留的是当初的作业方法，供换固件/换单元时复用。

官方 app（MFX-Sport）无公开协议文档。本文件是拿到真机后的操作手册。

## 目标

确定三件事：

1. **GATT 树**：数据服务 UUID、特征 UUID、哪个特征在 notify
2. **帧格式**：帧头/长度、字段布局（velocity 在哪几个字节、distance 在哪几个、符号/单位/缩放）
3. **时序**：采样率、帧间隔、有无头部帧/心跳帧

## 工具

- **nRF Connect for Mobile**（iOS/Android）：手动浏览 GATT 树，手动订阅特征，看通知 payload
- **nRF Sniffer**（nRF Sniffer for Bluetooth LE，Wireshark 插件）：抓完整链路层流量，录 .pcapng 供离线分析
- 备选：LightBlue、nRF Toolbox

## 步骤

1. 手机装 nRF Connect，打开 MFX-Sport app 保持连接（保持官方 app 连着设备）
2. nRF Connect 里扫描，看能否同时看到设备（注意：部分设备连接后对其他 central 隐藏，先断开官方 app 再连）
3. 浏览 GATT 服务表，记录所有 service/characteristic 的 UUID 和属性（Read / Notify / Write）
4. 订阅可疑特征，做一次动作（杠铃/壶铃），记录 payload hex dump
5. 对照官方 app 显示的数值（速度、距离）反推字段：
   - 找 payload 中随速度单调变化的字节
   - double 试探：8 字节 little-endian 直读 vs 定点数（scale = 100/1000）
   - distance 可能是累计位移或相对 rep 起点
6. 抓 30 秒空闲 + 30 秒连续动作的 sniffer 流量，确认采样率与帧结构
7. 把结论写回 `MFXServiceUUIDs`（`Sources/MFXCore/Bluetooth/MFXBLEClient.swift`）和新的 `MFXDataParser` 实现，替换占位解析器

## 步骤 0：本仓库探针（可选，macOS）

`MFXScanTool`（`Sources/MFXScanTool`）是本仓库自带的采集探针：扫描 → 连接 → 枚举 GATT →
订阅全部 notify 特征 → hex 打印并把原始帧落盘 `.bin`。用它先拿到 GATT 树和原始帧，
再决定是否需要 nRF Sniffer 抓链路层：

```bash
swift build --target MFXScanTool
.build/out/Products/Debug/MFXScanTool --connect MFX --duration 60 --out cap.bin
```

注意：CLI 由宿主进程拉起时蓝牙 TCC 权限归属宿主，需先在
**系统设置 > 隐私与安全性 > 蓝牙** 放行。

## 已知线索

- 官方 app 更新日志提到 "Improve BLE module discovery and connection"（v4.12+），确认走标准 BLE GATT
- MFX 是商用 VBT 设备，数据大概率是自定义 vendor service（0xFxxxFFF0 风格的 128-bit UUID 或 16-bit 自定义），不是标准 SIG 服务
- 帧里同时含速度与位移是合理猜测：VBT 设备内部积分速度得位移，一帧带两个量省电

## 交付标准

- [ ] GATT 服务/特征 UUID 填入 `MFXServiceUUIDs`
- [ ] 新解析器通过 `MFXDataParserTests`（真实帧样本测试）
- [ ] 真机端到端：实时读数与官方 app 显示误差 < 5%
- [ ] CSV 导出字段与真实动作吻合

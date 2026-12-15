# MFX 品牌与图标上下文

## 产品事实

- 产品：MFX，iOS VBT（Velocity Based Training）速度训练 App + 杆上传感器 MFX-S-004666（BLE，20 字节 EA03 加速度 / EA04 陀螺仪包，约 33 包/秒）。
- App 名称：项目 target 为 `MFX`（bundle `com.mfx.velocityapp`）。
- 现有仓库里没有 App icon、logo 或 `.xcassets` 资产；本次是第一个图标。没有外部品牌 logo 可取。

## 已有视觉资产

- 训练页（用户选定，方向 A「仪器盘」）：深炭黑 `#0B0D0F` / 青柠 `#B4E33D`；速度分区刻度、等宽数字、仪器感。来源：`design-demos/direction-A-instrument.html`、`direction-approved.md`。
- 记录页（方向 B「训练日志」）：暖纸 `#F2E8D5`–`#EEE3CE` / 墨黑 `#17150F` / 朱红 `#B3351E`；账簿表格、衬线数字、分区条。来源：`direction-B-log.html`。
- 字体：训练页 SF Pro / SF Mono / PingFang SC；记录页衬线数字 + 汉字。图标本身不放文字。
- 产品实物：银灰杠铃 + 深色传感器盒（带青柠/白色小标）。视频和截图里可见。

## 图标原则

- 1024×1024 不透明方形，不烘圆角（iOS 自行裁切），不放 alpha。
- 60 px 下必须能读出主形；装饰线不承载信息。
- 三方向分别继承：A 仪器盘、B 训练日志、C 品牌 X，不把训练页和记录页拼成一张图。


## 最终图标（2026-12-15 选定）

- 方向 C「MFX 的 X」：深色底 `#0B0E0D`（径向过渡到 `#060807`），象牙白斜杠铃 + 青柠 `#B4E33D` 速度线，交叉处是 MFX 传感器盒。
- 源文件：`design-demos/app-icon/final/AppIcon-C.svg` / `AppIcon-C.png`（1024）。
- iOS 资产：`Sources/MFXApp/Assets.xcassets/AppIcon.appiconset/`，`ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon`。

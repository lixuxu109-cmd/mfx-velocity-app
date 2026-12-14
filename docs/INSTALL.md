# 装到 iPhone 上（iPhone 16 · 免费 Apple ID 可行）

现在的状态（本机检查结果）：Mac 上**没有已连接的真机、也没有代码签名证书** —— 说明还没在 Xcode 里登录过 Apple ID。装真机只需要一次性配置，之后 ⌘R 就能一直装。

## 0. iPhone 16 准备

1. 用 USB‑C 线连接 Mac 和 iPhone。
2. iPhone 弹「要信任此电脑吗？」→ 信任，输入锁屏密码。
3. iPhone：设置 → 隐私与安全性 → **开发者模式** → 打开 → 按提示重启（iPhone 16 默认 iOS 18，入口在「隐私与安全性」最底部）。
4. （可选，无线调试）Xcode → Window → Devices and Simulators → 选中 iPhone → 勾 Connect via network。首次仍需 USB。

## 1. Xcode 登录 Apple ID

Xcode → Settings（⌘,）→ **Accounts** → 左下 **+** → Apple ID → 登录。
免费个人 Apple ID 就能装真机，不需要付费开发者账号。

## 2. 工程签名（一次性）

1. `open MFXApp.xcodeproj`
2. 左侧选 **MFXApp** target → **Signing & Capabilities**
3. 勾选 **Automatically manage signing**
4. **Team** 选「你的名字 (Personal Team)」
5. **Bundle Identifier** 改成全局唯一，例如 `com.lixuxu.mfx`
   - 免费账号要求唯一的 bundle id；冲突时 Xcode 会报 *Failed to register bundle identifier*，换一个即可。
   - 如果直接改在 Xcode 里，下次 `xcodegen generate` 会被 `project.yml` 覆盖；想固定就同时改 `project.yml` 里的 `PRODUCT_BUNDLE_IDENTIFIER`。
6. 顶部运行目标下拉里选 **你的 iPhone 16**（不是模拟器）→ **⌘R**

## 3. 首次启动

- 若提示「不受信任的开发者」：iPhone → 设置 → 通用 → **VPN 与设备管理** → 开发者 App → 信任你的 Apple ID。
- 首次运行允许**蓝牙**权限；没弹窗就去 设置 → 隐私与安全性 → 蓝牙 → 打开 MFX。

## 4. 签名有效期

| 方式 | 有效期 | 说明 |
|---|---|---|
| 免费 Apple ID（上面这套） | **7 天** | 到期后 App 打不开，重新 ⌘R 覆盖安装即可；最多 3 个自签 App |
| Apple Developer Program（$99/年） | **1 年** | 可 TestFlight 发给别人、Ad Hoc 分发 |
| AltStore / SideStore | 7 天自动续签 | 第三方工具，需要电脑/手机配合，非官方 |

## 常见报错

- **No devices found**：开发者模式没开 / 没信任电脑 / 线是充电线；看 Xcode → Devices and Simulators 里设备是否出现。
- **Failed to register bundle identifier**：bundle id 被占用，换 `com.<你的名字>.mfx`。
- **Unable to install … application-identifier**：Team 没选对或 bundle id 与描述文件不匹配，重新选 Team。
- **Untrusted Developer**：设置 → 通用 → VPN 与设备管理 → 信任。
- **蓝牙扫不到设备**：确认 App 有蓝牙权限；MFX 传感器开机并进入推流（设备上开始测量）；用 App 内「GATT 诊断」看服务树。

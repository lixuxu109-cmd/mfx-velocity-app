# 分发与数据流转（当前状态）

> 更新：2026-12-23 · 适用：MFX Velocity App v0.4 开发分支
> 相关：[INSTALL.md](INSTALL.md)（真机一次性配置）· [PRODUCT-STATUS.md](PRODUCT-STATUS.md) ·
> [OPEN-DECISIONS.md](OPEN-DECISIONS.md) · [AGENTS.md](../AGENTS.md) §3–§4

## 1. 现在怎么装到手机上

当前只有一条分发路径：**Xcode 构建 / 命令行重签后直接装到已连接的 iPhone**。
本仓库**没有** TestFlight 构建、App Store 配置、企业证书、签名脚本以外的分发渠道，
也没有任何 Apple 账号、Team 凭据或 App Store Connect 记录——不要假设它们存在。

- 首次配置见 [INSTALL.md](INSTALL.md)：Xcode 登录 Apple ID、选 Team、设备信任、开发者模式、
  允许蓝牙。
- 免费个人 Apple ID 的签名只有 **7 天**；到期后 App 打不开（图标变灰 /「无法验证 App」），
  重新签名覆盖安装即可，`Documents/sessions/` 里的数据不丢。
- 续签：`Tools/renew_install.sh [UDID]`（见 [Tools/renew_install.sh](../Tools/renew_install.sh)）。
  脚本会找当前连着的 iPhone，用 Xcode 的 `-allowProvisioningUpdates` 重新签名并
  `devicectl install`。前提是 Xcode → Settings → Accounts 已登录 Apple ID、iPhone 已连接
  解锁。脚本不会改 bundle id 或 Team；Team 可以从本机证书读取，也可用 `DEVELOPMENT_TEAM`
  环境变量指定。
- 命令行构建参数见 [AGENTS.md](../AGENTS.md) §3；本仓库的工程里没有固定 Team，
  构建时要显式提供 `DEVELOPMENT_TEAM`（**不**把 Team ID 写成产品配置）。
- 模拟器演示：Run 参数 `-mfx-demo`、`-mfx-tab-session`、`-mfx-show-archive-detail`；
  模拟流是合成的竖直深蹲，不能替代水平真机。

> 免费签名的 7 天限制意味着：**当前 App 不能作为给别人长期使用的产品分发**。
> 要长期使用或发测试版，需要 Apple Developer Program，见 §2 与 [OPEN-DECISIONS.md](OPEN-DECISIONS.md) D3。

## 2. TestFlight / App Store 还需要什么

当前都**没有**配置。要走商店分发，至少需要（由 owner 决策并准备）：

1. **Apple Developer Program** 会员（$99/年；免费个人 Team 不支持 TestFlight / 商店）。
2. 在 App Store Connect 建 App 记录：Bundle ID、名称、SKU、平台版本、构建上传。
3. **隐私政策 URL** 与 App Privacy 问卷：说明是否收集运动员姓名、训练数据、是否上传云端、
   是否与第三方共享、保留多久。当前数据只在本机（见 §3），但分发前仍要写出正式政策。
4. **App 审核**所需材料：截图、描述、支持 URL、年龄分级、出口合规（加密）声明、
   测试账号（如有）。TestFlight 外部测试还需要 Beta App Review。
5. 版本/构建号管理、崩溃/反馈渠道、客服与漏洞响应负责人。
6. **产品声明**要符合 [PRODUCT-STATUS.md](PRODUCT-STATUS.md)：未通过 L1 前不能写精度达标
   或医疗用途；水平模式只能标 Beta。
7. **品牌/法务**：MFX / Move FactorX 名称与第三方协议逆向的合规审查（[OPEN-DECISIONS.md](OPEN-DECISIONS.md) D1–D2）。

本仓库没有以上账号、证书、政策文件或审核状态；**不要声称已有 TestFlight/App Store 版本**。

## 3. 隐私与数据流

- 训练会话写入 App 自己的 `Documents/sessions/`（CSV 汇总 + 含原始包的 JSON sidecar）；
  无 rep 的采集写 `*_capture.json`。默认保留最近 30 场。
- `Support/Info.plist` 打开了 `UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`：
  iPhone「文件」App 和 Finder 可以看到这些文件。App 不联网上传、不做云同步。
- 数据取数两条路：
  1. App 内导出：记录页「导出数据」→ 合并 CSV 或整目录 ZIP（写到 `Documents/exports/`），
     单场可分享 CSV/JSON；
  2. `Tools/pull_sessions.sh [UDID] [目标目录]` 通过 `devicectl` 把
     `Documents/sessions` 复制到电脑（默认 `~/Documents/mfx-pull/`），见
     [Tools/pull_sessions.sh](../Tools/pull_sessions.sh)。
- **导出会离开设备**：CSV/JSON/ZIP 里包含逐帧速度/加速度、原始包、动作/负荷，
  v0.4 起还会包含「本场信息」里的**运动员姓名、组序号、目标次数、备注**。通过系统分享
  sheet 发给微信/邮件/云盘后，App 无法控制接收方。分享前应确认接收者与用途。
- 运动员姓名、备注属于个人数据。建议使用化名/缩写，不在截图、demo 数据或公开报告里写真实
  姓名；需要对外分发或加云端功能前，先按 [OPEN-DECISIONS.md](OPEN-DECISIONS.md) D4 补
  隐私政策与同意流程。
- 当前没有加密存储、访问控制或远程擦除；设备解锁即可访问 App 文稿。丢失设备时按本机
  数据泄露处理。

## 4. 不能写的内容

- 不要写不存在的 Apple 账号、Team、TestFlight 群组、审核状态、证书有效期或下载链接。
- 不要把「7 天免费签名 + Xcode 安装」描述成正式分发，也不要暗示 App Store 可下载。
- 不要在公开材料里写运动员真实姓名或可识别训练记录。
# 图标方向选定

- 日期：2026-12-15
- 展示的三版：A 仪器盘 / B 训练日志 / C MFX 的 X（见 `direction-board.png`、各方向 PNG）
- 用户选择原话：**「C · MFX 的 X」**（来自方向选择问答）
- 选定理由（设计侧记录）：品牌名里的 X 就是主形，杠铃与速度线各占一画；60 px 下仍能读出 X，和深色训练页 + 青柠信号色连续性最好。
- 落地：正式版在 `final/AppIcon-C.png`，iOS 图标集在 `Sources/MFXApp/Assets.xcassets/AppIcon.appiconset/`，已接入 `MFXApp.xcodeproj` 并构建通过（`AppIcon60x60@2x.png` 已进包）。

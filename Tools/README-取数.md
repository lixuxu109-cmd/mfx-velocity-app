# 取数：从手机直接读 MFX 的 session

## 现在怎么做（已可用）

```bash
# 插上 iPhone、信任这台电脑，然后：
~/.dsh/bots/workspace/mfx-velocity-app/Tools/pull_sessions.sh
# →  ~/Documents/mfx-pull/  里就是 app 的 Documents/sessions/
```

脚本会自动找第一台 `connected` 的真机；也可以显式给 UDID：

```bash
./Tools/pull_sessions.sh 00008140-001244243CE9801C ~/Documents/mfx-pull
```

原理：app 把每次会话写进自己的 `Documents/sessions/`，Info.plist 已开
`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`，所以 `devicectl`（以及 Finder
的文件共享面板）都能直接读，不需要在手机上点导出。

## 为什么 12-21 那条没有

`MFXSessionRecorder.archiveSession()` 原来是：

```swift
guard !reps.isEmpty else { return }   // 没识别出 rep → 什么都不写
```

引擎没判出一组完整动作（或中途丢了包），整条素材就不落盘——视频还在，传感器侧空白。
12-21 14:44 那条就是这么没的，救不回来。

## 已改（构建已装回手机；版本号仍是 0.2.0，未动）

1. **没有 rep 也落盘**：`MFXSessionArchive.saveCapture()` 写
   `mfx_<yyyyMMdd_HHmmss>_capture.json`，内容是本次会话的全部原始包（EA03/EA04，含
   `t / arrival / counter / hex`），可以直接用离线引擎重放。
2. **节流 5 s 重写一次**（`captureArchiveInterval`），每 32 个包触发一次检查；不会卡。
3. 有 rep 时行为不变（CSV + JSON sidecar）。

以 `_capture.json` 结尾的文件 = 没判出 rep 的原始记录；`mfx_*.json`（无后缀）= 正常会话。

## 对 AI 的意义

- 插线后一条命令，AI 就能读到刚录的那条，直接和视频对齐（T01/T02…）。
- 数据按 `startedAt` 命名，和视频文件的时间戳只差手机时钟与拍摄时刻，靠拍杆那一下对齐。
- 手机不在身边时，旧文件仍可用 `--source Documents/sessions` 拉；或让手机连 Wi-Fi 后
  用 Xcode → Devices 的「Download Container」。
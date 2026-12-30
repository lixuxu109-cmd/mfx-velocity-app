# 2026-12-30 10:58:18 预检 session（真实回归样本）

来源：iPhone 16，App 0.5.1 / build 12；从 `Documents/sessions/` 只读复制。

- 文件：`mfx_20261230_105818.json`（1 组 3 次，无最终动作）
- raw：2,894 包（加速度 1,448 / 陀螺 1,446），arrival 0–43.44 s
- 组：1 组，rep 1/2/3 分别 0.785 / 0.757 / 0.712 m，峰值 1.741 / 1.795 / 1.966 m/s
- 建议：`squat` 中置信待标注；`exerciseLabeledAt = null`
- 事件：出杠前 0–4 s 被操作；杠在架内轴向转约 90°（约 5–9 s，正常使用姿态），
  首个 rep 12.63 s 开始，组内姿态变化 0/2.4/5.8°；20 s 后 `inactivity` 关组；
  ~25 s 断开收尾；`calibrationRetryCount=1`。
- **0.5.1 的 `installationWarning`（相对开场 88°/99°）是错误基准的误报**。
  0.5.2 回归 `testRealPrecheckSessionIsOneSetThreeSquatRepsWithoutWarning`
  期望：1 组 3 次、建议 squat、无 installationWarning、无 attitudeExceeded。

# 2026-12-30 13:26:36 预检 capture（真实回归样本）

来源：iPhone 16，App 0.5.2 / build 13；`mfx_20261230_132636_capture.json`
（3,844 个 raw 包：1,923 加速度 + 1,921 陀螺，0–57.72 s；保存于 05:28:43Z）。
原始文件从数据湖 `~/Library/Application Support/mfx-lake/raw/` 逐字节复制
（4 份增量重写中取 `savedAt` 最新的 3,844 包完整版；raw 与 05:27:34Z 版逐项一致）。
现场流程：绑传感器连接 → 正常出杠、整杆轴向转动、不刻意控制朝上 → 立刻快速连蹲
3 次 → 回杠 → 静置约 25 s 断开。

## 故障时间线（0.5.2 / 13 回放）

- 约 4.8 s armed，5.0 s candidate，6.1 s 进入 capturing；
- 出杠转杆期间重力方向大幅变化，冻结参考积分漂移，速度持续负向增长到约 −107 m/s；
- `isCapturingRep=true` 一直持续到 57.7 s，旧录制层跳过“未武装重标定/raw 补切”，
  整场 0 rep / 0 set，`calibrationRetryCount=1`。

## 0.5.3 修复后离线回放

见 `MFXRecoveryRegressionTests.testRealPrecheck1326RecoversThreeSquatsAfterCaptureAbort`：
录制层检测到异常捕获（约 7.3 s 姿态变化超限）强制中止 → 安静重标定/raw 补切 →
恢复 1 组 3 次（约 0.642 / 0.698 / 0.681 m，峰值 1.12 / 0.96 / 0.58 m/s），
建议 squat 待标注，无 installationWarning / attitudeExceeded，出杠回杠不计为 rep。

# 2026-12-30 14:26:43 预检 session（0.5.3/14 重跑，回杠假 rep 回归）

来源：iPhone 16，App 0.5.3 / build 14；`mfx_20261230_142643.json`
（3,240 raw 包：1,621 加速度 + 1,619 陀螺，arrival 0–48.632 s；savedAt 06:27:31Z）。
只读拉取自手机 `Documents/sessions/`（数据湖同场副本一致）。
现场：绑传感器连接 → 出杠整杆轴向转动 → 快速连蹲 3 次 → 回杠静置约 25 s 断开。

0.5.3/14 实测问题：1 组 4 次（`captureAbortCount=2`，两次出杠姿态中止；
第 4 次为回杠动作 18.0–22.3 s 被截获、并在 20 s 后静置尾以 +0.5 m/s² 冻结参考漂移
放大为 live rep）。0.5.4 修复后回放：约 22.6 s 因 `quiet-tail-drift` 中止异常捕获，
不产生回杠假 rep；1 组 3 次（约 0.915 / 0.890 / 0.784 m），无 warning。

## 0.5.4 复核（13:26 fixture）

13:26 capture 在 0.5.4 静置尾守卫下仍为 1 组 3 次（约 0.843 / 0.868 / 0.825 m，
峰值 2.24 / 2.78 / 3.19 m/s），无 warning；区别仅是 0.5.3 的补切锚定/中止时刻在
静置尾守卫扩展后回放起点略变，次数与无 warning 结论不变。

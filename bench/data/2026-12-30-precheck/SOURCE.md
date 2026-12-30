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

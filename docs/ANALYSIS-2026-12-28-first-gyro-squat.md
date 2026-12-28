# 2026-12-28 第一场「陀螺已启用」的深蹲数据：0 rep 的根因与修复

数据：数据湖 `mfx_20261228_151121_capture.json`，schema 3 / **app 0.4.3(6)** / `exercise=squat`、`loadKg=20`
/ provenance **`gyroscopeEnabled=true, gyroscopeScale=0.05825`**。有 4 个版本，最新 4626 包、69.4 s。
App 存的是 **capture（0 rep）**。

## 现象

用 0.4.3 标定后的设置回放（gyro 0.05825），`MFXReplay` 也是 0 rep、无 discard。逐秒 debug：

- t=15.8 s：开始一个 candidate（phase=1）
- t=16.21 s：`candidate-timeout v=-0.078` → 回到 idle
- 16.3 s 之后：`quiet=0` **一直持续到整场结束**，`armed=0`，再没有候选
- idle 的 `linear` 常年是 **−900 LSB 左右**（约 −1.0 m/s²），高于 quietThreshold(800) → 永远判不静置

## 根因：加速度计 x 轴灵敏度比 z 轴低 ~11%

0.4.3 的 `gravity` 用陀螺正确跟到了滚转后的姿态，但加速度计本身三个轴的灵敏度不一致：
12-27 标定里静止 |a| 在 z 朝上时 8789 LSB，滚到 x 朝上时只有 7900 LSB（−10.1%）。
陀螺把重力向量转过去后，和 x 轴的实测值差 ~900 LSB → 投影残差恒定 → 静置检测永远不过 →
引擎不再 arm。**所以 gyro 让重力方向对了，却暴露了轴增益不一致。**

## 修复：从同一份标定数据拟合 per-axis 加速度增益

`Tools/gyro_calibrate.py` 新增 `fit_accel_axis_gains`：用静止保持窗的原始向量，假设 y=z 同一参考
（只做了绕 y 的滚转，解不开 ky），解 kx 使各姿态 |K·a| 相同：

- 结果 **kx = 1.1143**（y=z=1），各保持窗 |K·a| 离散 0.06%（≈完全一致）
- 新增 `accelerometerAxisGains` 字段写到 `gyro_calibration.json`
- 引擎新增 `accelerometerAxisGains`（默认 [1,1,1]；在 ingest 入口乘上去，再学重力/积分）
- `MFXGyroCalibrationResult` 新字段（可选，旧文件用单位增益）；`isValid` 接受 0.5–2.0 的三轴增益
- recorder `apply(calibration)` 把增益设到 engine；设备无标定时重置为 [1,1,1]

**回放验证（`--accel-gains 1.1143,1,1 --gyro 0.05825`）**

- 12-28 这场：**7 个 rep 全部识别**（24.5 / 30.3 / 36.1 / 41.1 / 46.1 / 51.8 / 57.6 s；
  0.86–1.06 m，mean 0.85–1.17，peak 2.01–2.60）；仅一个 0.010 m 小片段被 tooSmall 丢弃。
  ⚠️ 数据里这 7 个完整下蹲（间隔约 5–6 s）都在 24.5–59.3 s，可能实际做了 7 个，不是 5 个。
- 12-25 场：7 个 rep（5 个正常 + 之前没有的 38.5 s 0.56 m 一个 + 小 0.14 m）
- 12-15b（参考 C）：gyro 关 32.0 mm → gyro 0.058 无增益 45.1 mm → **+增益 40.6 mm**（仍比关差）

结论：增益修复了「陀螺启用后 0 rep」；精度仍需按新配置重跑 tune/validation，不能宣称过关。

## App / 标定更新

- 版本 **0.4.4 / build 7**，已构建、安装到 iPhone 16（`devicectl info apps` 确认）
- 新的 `gyro_calibration.json`（scale 0.05825、angle 94.76、gains [1.1143,1,1]）已 push 到
  App Documents 并启动导入；`gyro_calibration.imported.json` 已出现，
  UserDefaults `com.mfx.gyrocalibration.MFX-S-004666` 已含 `accelerometerAxisGains=[1.1143,1,1]`

## 需要用户再做一次

用 0.4.4 再录一组「**明确 5 个**正常深蹲（顶部停 2–3 s）」验证 App 端是否 5/5。若数据里仍是
7 个就说明是实际做的次数；若 0 rep 则还有下一个问题（先看 provenance 的 gains 是否存在）。
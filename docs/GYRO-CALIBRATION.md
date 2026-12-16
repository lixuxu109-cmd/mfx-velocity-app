# EA04 陀螺仪标定与姿态融合

## 为什么需要一次受控转动

陀螺仪的固件没有公布满量程。现有 2026-12-15 5 组会话的静止窗口拟合给出约 **0.023–0.030 °/s/LSB**（不同窗口有差异），它与「±1000 °/s、16 位」对应的 0.0305 接近，但还不足以作为最终标度。受控转动可以直接用重力方向的前后变化量出角度，再用同期陀螺仪积分反推标度。

## 操作（一次即可）

1. 传感器按平时方式夹在杆上；App 连上，开始一场会话。
2. 杆水平静止 2 s（标定前的静止窗）。
3. 绕杆的长轴缓慢滚到约 **30°**，保持 2 s **不要转回去**（这是这次标定真正用到的一段）。
4. 再缓慢滚回水平，保持 2 s（可选，第二组标定数据）。
5. 做一组正常深蹲（让 App 按现有逻辑自动存档；存档需要一组 rep）。
6. 导出/取回 `sessions/mfx_*.json`，记住各段在会话里的时间（秒）。

## App 内标定（推荐）

行程标定页（CalibrationSheet）底部新增「陀螺仪姿态标定」：
1. 点「开始 5 秒标定」，前 2 秒保持杠铃水平；
2. 听到/看到第 2 步提示后，把杆绕长轴缓慢滚到约 30°，保持到 5 秒结束；
3. 标定通过后自动把 `gyroscopeScale` 保存到本设备并启用 `gyroscopeEnabled`；失败会显示残差并要求重来。

## 命令行拟合（可选）

```bash
python3 Tools/gyro_calibrate.py mfx_xxx.json \
  --pre 2 4 --post 6 8
```

- `--pre` = 水平静止窗，`--post` = 30° 倾斜静止窗（会话时间，秒）。
- 脚本用两段重力方向求夹角，再用同段陀螺仪积分拟合 `deg/s/LSB`；输出 `best scale` 和 `residual`。
- 残差 > 2° 会警告：检查杆是否真的静止、转动是否基本绕单轴、有没有平移/偏航。

## 离线拟合（v2，推荐用于 tune）

2026-12-16 起 `Tools/gyro_calibrate.py` 支持**多段静止窗**拟合，并同时解出
**scale、逐轴符号、零偏**：

```bash
python3 Tools/gyro_calibrate.py analysis/2026-12-20-l1-v1/tune/mfx_20261220_153000.json \
  --segment 2.0,4.0,17.0,19.0 \
  --segment 21.0,23.0,36.0,38.0 \
  --json-out gyro_calibration.json
```

- `--segment PRE_A,PRE_B,POST_A,POST_B`：一次「保持 → 转动 → 保持」，可重复。
  **至少两段**（回程或反向）——单段无法把 scale 和符号错误分开。
- 旧的 `--pre/--post`（单段、固定符号）仍可用，但只建议诊断。
- 拟合在 8 种轴符号组合 × scale 网格上搜索，再用更细网格收敛；残差按段平均，
  每段 >2° 会警告。
- 旧采集的 EA04 `t` 曾等于到达时间，工具会自动识别并改用到达时间配对；
  新采集用设备时钟。

### 把结果导入 App

`--json-out` 写出的文件是 App 的导入信封：

```json
{ "device": "MFX-S-004666",
  "result": { "scale": 0.0291, "axisSigns": [1, -1, 1], "biasLSB": [...],
              "residualDegrees": 0.7, "angleDegrees": 29.6,
              "calibratedAt": 800000000.0, "sampleCount": 180, "source": "offline-fit" } }
```

1. 把手机用数据线连电脑，或用「文件」App / AirDrop 把文件放进 App 的
   **Documents** 目录；文件名必须是 `gyro_calibration.json`（`UIFileSharingEnabled`
   已开启）。
2. 重启 App：`MFXGyroCalibrationStore.importFromDocuments()` 会校验（scale 范围、
   倾角 5–60°、残差 ≤2°、符号必须是 3 个），通过后写入该设备的标定并启用陀螺仪；
   文件会被改名为 `gyro_calibration.imported.json`，避免重复应用。
3. 校验不通过的文件同样会被改名，不会生效——**不会静默套用一个坏标定**。

App 现在会把导入的 `axisSigns` 传给引擎（`MFXSessionRecorder.apply(_:)`），
`gyroscopeEnabled` 随标定一起打开；App 内 5 秒标定仍保留作为快速路径，其
`source` 记为 `app-5s`。

## 引擎中的使用

- `MFXMotionEngine.ingestGyro(axes:at:)`：动作中用 EA04 传播重力方向（`gravity = rotate(gravity, -ω·dt)`），静止时用加速度计校正。
- `gyroscopeEnabled` 默认 **false**；`gyroscopeScale` 默认 0.0305、`gyroscopeAxisSigns` 默认 `[1,1,1]`。标定完成、验证通过后再打开。
- `MFXSessionRecorder` 用独立的 16 位包计数器时钟接收 EA04，逐包 3 个样本、约 66–100 Hz；原始包仍写进 JSON 侧车。

## 当前验证结果（2026-12-15 第二轮视频，5 组）

| | 关陀螺仪（100 Hz） | 开陀螺仪（0.0305） | 视频真值 |
|---|---|---|---|
| 幅度 | 0.745 / 0.660 / 0.788 / 0.801 / 0.789 | 0.773 / 0.728 / 0.847 / 0.842 / 0.823 | 0.757 / 0.782 / 0.785 / 0.801 / 0.779 |
| 峰值 m/s | 1.47 / 1.19 / 1.92 / 1.89 / 1.84 | 1.75 / 1.50 / 2.14 / 2.05 / 1.98 | 1.87 / 1.81 / 1.92 / 1.88 / 1.88 |
| 均速 m/s | 1.14 / 1.02 / 1.18 / 1.21 / 1.18 | 1.18 / 1.09 / 0.86 / 0.95 / 0.93 | 1.15 / 1.12 / 1.14 / 1.20 / 1.11 |

结论：陀螺仪把第 1–2 组拉近了，但第 3–5 组在杆顶后出现一段多余的正速度尾段，导致幅度偏高、均速偏低。先解决分段（在第 1 个到达顶点处截断），再做受控转动标定，才把 `gyroscopeEnabled` 打开。

## 复跑

```bash
swift run MFXReplay analysis/2026-12-15b/app_sessions/mfx_20261215_155337.json 0.0305 1
swift run MFXReplay ... 0.0305 0    # 关闭陀螺仪对照
```

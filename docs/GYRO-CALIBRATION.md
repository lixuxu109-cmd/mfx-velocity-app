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

## 2026-12-27 受控滚动标定实测（90° 来回，scale 改为 ~0.058）

背景：12-25 深蹲场（`docs/ANALYSIS-2026-12-25-squat-set.md`）发现传感器夹在杆上、夹子不转，
但杆在动作中绕长轴滚了约 66°，固定重力参考失效（integratedVelocity 漂到 −129 m/s）。
owner 于 12-27 14:46 按「静止 → 绕杆长轴滚约 90° → 停 → 转回 0 → 停，来回」做了一组
（数据湖 `mfx_20261227_154636_capture.json`，schema 3 / app 0.4.2(5)，26.9 s，897 a + 895 g）。

用静止窗 `2–6 s`、`12–15 s`、`23–26 s` 两段拟合：

```
.venv/bin/python Tools/gyro_calibrate.py "$CAPTURE" \
  --segment 2,6,12,15 --segment 12,15,23,26 \
  --json-out gyro_calibration.json
→ best scale 0.0582 deg/s/LSB, signs (1,1,1), residual 0.58° total
→ angleDegrees 94.76, residualDegrees 0.2886, biasLSB [26.18, -2.32, -0.52], source offline-fit
```

- **陀螺真实标度约 0.058 °/s/LSB，不是之前拟合的 0.0305**（0.0305 会少转一半：
  94° 的重力方向变化只积出 47°）。bias ≈ [26.2, −2.3, −0.5] LSB。
- 回程（12–15 s → 23–26 s）角 95.63°，回到起始姿态 1.7°（重复性好）。
- 加速度计还有一个副产品：|a| 在 z 轴朝上时 ~8789 LSB，滚到 x 轴朝上时 ~7900 LSB
  （x 轴灵敏度约低 10%）。这会让「|a| 求灵敏度」随姿态变化，是后续要处理的误差项。

**回放验证（`MFXReplay … --gyro 1`）**

| 数据 / 配置 | 结果 |
|---|---|
| 12-25，gyro 关（默认） | 2 rep（正常组 5 个丢失） |
| 12-25，gyro 开 0.0305 | 0 rep |
| **12-25，gyro 开 0.058** | **5 个正常深蹲全部恢复**（47.4/51.0/55.0/59.2/63.2 s，0.80–0.86 m，peak 1.76–1.98）+ 1 个 0.12 m 小动作；连续组 8.0 s 仍过长 |
| 12-25，gyro 0.058 + continuous | 9 rep（5 正常 + 连续段 4 个；末个把两个并了，peak 3.29 异常） |
| 12-15b，gyro 关 | 5 rep，幅度 MAE 32.0 mm |
| 12-15b，gyro 开 0.0305 | 5 rep，37.1 mm |
| 12-15b，gyro 开 0.058 | 5 rep，**45.0 mm**（rep3–5 过冲 +5–8 cm） |

**所以**：0.058 的标定修好了「大滚转下整场丢失」的 12-25 正常组，但让 12-15b 的少数
rep 更差，而且连续组 + gyro 还不正确 → 需要重新跑 tune/validation；**当前不能声称精度**。

**App 侧**：0.4.3 / build 6 把 `isValid` 的 angleDegrees 上限从 60° 放宽到 120°（90° 滚转
才是更好的标定姿态）；`gyro_calibration.json` 已用 `devicectl device copy to` 放进
iPhone 的 `Documents/` 且 App 启动后已自动导入（文件被改名为 `gyro_calibration.imported.json`，
按设备 `MFX-S-004666` 保存 scale=0.05825 / signs=[1,1,1] / bias 等）。下次连接设备后
`loadCalibrationIfNeeded` 会 `apply` → `gyroscopeEnabled=true`。

### 2026-12-28 追加：per-axis 加速度增益（`accelerometerAxisGains`）

0.4.3 启用 gyro 0.05825 后第一场（12-28）仍是 0 rep：陀螺把重力方向转对了，但加速度计
三个轴灵敏度不同（x 轴比 z 低 ~11%，z 朝上 8789 LSB / x 朝上 7900 LSB），投影残差恒定 ~900 LSB，
静置永远不成立 → 不再 arm。`Tools/gyro_calibrate.py` 现在还会用静止窗拟合 `accelerometerAxisGains`
（本次 `[1.1143, 1, 1]`，各姿态 |K·a| 离散 0.06%），并写进 `gyro_calibration.json`；
App 0.4.4 起 `MFXGyroCalibrationResult`/recorder/engine 会把它应用。

回放：12-28 场 + 增益 → 7 个 rep（24.5–59.3 s，0.86–1.06 m）；12-15b 从 45.1 降到 40.6 mm
（gyro 关 32.0 mm）。详见 `docs/ANALYSIS-2026-12-28-first-gyro-squat.md`。

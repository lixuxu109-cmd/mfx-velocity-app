# 2026-12-28 第二场深蹲（0.4.4 + accel gains）：7 个 rep 里 1 个是碎片

数据湖：`mfx_20261228_152548.json`（session，不是 capture），schema 3、**app 0.4.4(7)**、
`gyroscopeEnabled=true, gyroscopeScale=0.05825`、`exercise=squat, loadKg=20`，
raw 3995 包（a 1998 / g 1997），~100 s。

## App 存档的 7 个 rep（`reps.csv` / JSON）

| # | 时间（会话时钟） | 幅度 m | mean m/s | peak m/s | cycles | 判断 |
|---:|---:|---:|---:|---:|---:|---|
| 1 | 16.3–18.4 | 0.209 | 0.22 | 0.29 | 0 | **碎片**（起杠/调整），不该算 rep |
| 2 | 22.2–24.1 | 0.808 | 0.80 | 1.90 | 1 | 深蹲 |
| 3 | 27.5–29.4 | 0.820 | 0.79 | 1.98 | 1 | 深蹲 |
| 4 | 32.6–34.4 | 0.786 | 0.77 | 1.92 | 1 | 深蹲 |
| 5 | 38.1–39.9 | 0.793 | 0.78 | 1.88 | 1 | 深蹲 |
| 6 | 43.5–45.3 | 0.778 | 0.76 | 1.84 | 1 | 深蹲 |
| 7 | 48.4–50.2 | 0.741 | 1.07 | 1.75 | 1 | 看起来是完整的第 6 个深蹲 |

- 0.4.4 的陀螺 + accel gains 生效：**5 个标准深蹲（#2–6）全部检出**；
  但 #1（0.209 m / 0.29 m/s，`descentDriveCycles=0`）过了 0.08 m / 0.12 m/s 门限，被误当成 rep。
- #7（0.741 m，mean 1.07）是另一个完整深蹲（比前 5 个快）。**请问是做了 6 个吗？**

## 修复：非同心优先的竖直 rep 必须有 ≥1 个下降→上升循环

`MFXMotionEngine.emitVerticalRep` 新增：`if !concentricFirst, mergeCycles == 0 →
onDiscard(.noCompleteCycle)`（新 discard 原因）。`mergeCycles` 沿用 0.3 m/s 的
descent→drive gate（v ≤ −0.3 后 v ≥ +0.3）。

回放验证（`--accel-gains 1.1143,1,1 --gyro 0.05825`）：

| 数据 | 过滤前 | 过滤后 |
|---|---:|---:|
| 12-28 (0.4.4) | 7 | **6**（#1 被 `.noCompleteCycle` 丢弃）|
| 12-25（增益+陀螺） | 7 | **5**（47.4/51.0/55.0/59.2/63.2 s）|
| 12-15b，gyro 关（原基线） | 5 | 5（32.0 mm 不变）|

`swift test` 109 通过（新增 `testFragmentWithoutCompleteDriveCycleIsRejected`）。

## 版本

- **0.4.5 / build 8** 已构建并安装到 iPhone 16（`devicectl` 确认）；accel gains 标定仍在。
- 请用 0.4.5 再录一组 **5 个** 深蹲：这次应得到 **恰好 5 个 rep**，没有起杠碎片。

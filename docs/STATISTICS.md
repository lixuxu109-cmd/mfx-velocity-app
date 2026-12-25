# 统计设计：小样本、误差分解与 Gauge R&R

> 配套工具：[`Tools/metric_stats.py`](../Tools/metric_stats.py)（纯 Python 标准库）与
> [`Tools/tests/test_metric_stats.py`](../Tools/tests/test_metric_stats.py)。
> 指标定义见 [METRIC-CONTRACT.md](METRIC-CONTRACT.md)，门限见
> [L1-ACCEPTANCE.md](L1-ACCEPTANCE.md) 和 [ERROR-BUDGET.md](ERROR-BUDGET.md)。
> 本文件中的数字是抽样误差的数量级论证，不是新的验收门限。

## 1. 为什么 n=5 的 CV 和 n=12 的 MAE 不能当精确真值

### 1.1 CV 的抽样标准误

对近似正态、独立同分布的一组幅度样本，`CV = s / x̄` 的 delta 法近似为

```
SE(CV) ≈ CV / sqrt(2(n − 1))
```

`n = 5` 时 `sqrt(2×4) = sqrt(8) ≈ 2.83`，相对标准误约 **35%**。例如观测
`CV = 8.07%`（2026-12-15b 的 5 组开发集），其一倍 SE 约 2.85 个百分点；
正态近似 95% CI 约 **[2.5%, 13.7%]**。即使真实 CV 是 5%，n=5 的一次样本
也可能看到约 3.2–6.8%（±35%）——所以“5 组 CV 恰好 ≤3%”不代表总体 CV 达标，
更不能用它做 pass/fail。CV 分布本身右偏，小样本 bootstrap 也可能很宽。

结论：先用 bootstrap/置信区间报告；L1 的同幅度 CV 门限需要在预先声明
同幅度组的条件下，用足够多的重复和独立 session 来评估，不能拿 n=5 的
一个点估计作硬判。

### 1.2 n=12 的 MAE 抽样标准误

若残差 `e = app − truth` 近似均值为 0、方差为 σ² 的正态分布，则

```
E[MAE] = σ·sqrt(2/π) ≈ 0.798σ
SE(MAE) = σ·sqrt((1 − 2/π)/n) ≈ 0.603σ / sqrt(n)
相对 SE(MAE) ≈ 0.755 / sqrt(n)
```

`n = 12` 时相对标准误约 **21.8%**，正态近似的 95% CI 半宽约为点估计的
**±43%**。如果观测 MAE 是 0.02 m/s，粗略 95% CI 可从约 0.011 到 0.029 m/s：
点估计刚好落在门限上并不等于“通过”。真实误差若含偏置、重尾或相关性，
上述公式只给量级，**以配对 bootstrap 的 95% CI 为准**。n=12 是一个能开始
估计的样本量，不是“12 次就稳定”的保证。

### 1.3 同一幅度不能分离常数误差与比例误差

设 app 相对 truth 的误差可写为

```
app ≈ a + (1 + b)·truth     或   e(x) = a + b·x
```

`a` 是常数偏移（截距），`b` 是比例误差（斜率−1）。只在**一个**幅度 x0
测量，无论重复多少次，只能得到 `e(x0)` 的一个估计和它的重复性——`a` 与
`b` 对同一观测完全可交换：`a = e(x0) − b·x0`。再多的同幅度重复都不能把
二者分开。**必须改变幅度**：至少 2 个幅度才有 2 个方程，实际建议 **≥3 个
拉开距离的幅度**（覆盖常见 ROM，例如 0.35 / 0.55 / 0.75 m 左右，按实际
动作设定），每个幅度 **≥10 次重复**，并在同设备/装夹/动作/负荷下采集。
这样既能估 `a`、`b`（Deming 回归），也能检查线性/异方差/离群和水平点内
重复性。若只做单幅度大样本，最多能报告“该幅度下的 bias + 重复性”，不能
外推为全 ROM 的精度。

### 1.4 为什么用 Deming 回归、Bland–Altman 和 bootstrap

- **Deming 回归**：truth（视频/尺）和 app 都有测量误差，普通最小二乘只把
  error 放在 y 上会低估斜率。Deming 正交最小二乘把两边的误差都算进去；
  `--lambda` 是 `Var(truth error) / Var(app error)`。斜率 = 比例误差（1 为
  无比例误差），截距 = 常数偏移（单位同 y）。要同时报告 `lambda` 和样本量；
  协方差近 0、方差退化时工具返回 `null` 并注明 degenerate，而不是编造
  一个有限斜率。
- **Bland–Altman**：直接看差值的 bias 和 1.96 SD 一致性界限（LoA），比
  相关系数更贴近“两组测量能否互换/偏差多大”。它假设差值的均值和 SD 有意
  义；若误差随幅度增大，应对差值做趋势检查/分层，别把总 LoA 当全范围结论。
- **配对 bootstrap 95% CI**：对 `(app, truth)` 成对重采样，保留二者相关；
  不依赖正态和对称，适合小 n、偏态/离群；`--seed` 固定后完全可复现。
  它给出 bias 和 MAE 的区间，而不是只有点估计；n<3 直接报错，避免产生
  看似精确的 CI。

## 2. Gauge R&R：最小实验与判定

目标是把“测量系统本身”的变差从“被测对象（单元/动作）的变差”里分出来。
本工具用平衡设计的两因素随机效应 ANOVA：`part/unit` 与 `condition`（可把
`mount`、`day`、`operator` 等列合成一个条件因素）；每个 part×condition
单元内重复给 repeatability。需要平衡（每格重复数相同、无缺格）。

### 2.1 最小实验

```
3 个单元 × 3 次装夹 × 3 天 × 2 个操作者，网格 54 个条件
每个 part × (mount×day×operator) 单元至少重复 2 次
⇒ 共 3 × 3 × 3 × 2 × 2 = 108 次测量
```

- **重复性**（repeatability）：同一单元、同一装夹、同一天、同一操作者内
  的重复测量方差（within cell）。没有每格 ≥2 次重复就无法估计。
- **再现性**（reproducibility）：装夹、天、操作者（条件）之间的系统差和
  “单元×条件”交互。工具把它们合为一个 condition 因素；若想单独归因，可
  只传 `--repro-cols operator`（或 `mount`、`day`）分别跑，但不要在同一
  数据上反复试到满意。
- 平衡设计才可用标准 ANOVA 方差分量公式；缺格/重复数不等等输入会明确报错。
  负的方差分量按 0 截断（ANOVA 估计的常规处理），报告里保留 MS/SS 便于复核。

### 2.2 判定（拟议，需 lead/用户确认）

| %GRR（study variation，√GRR / √总变差） | 解释 |
|---:|---|
| `< 10%` | 可接受，测量系统适合当前用途 |
| `10–30%` | 视用途；若用于严格的精度验收/调参，应改进夹具或流程后再用于判定 |
| `> 30%` | 不可接受，先改测量系统，不要用这组数据评精度 |

- 工具用 `ndc = floor(1.41 × σ_part / σ_GRR)`；`ndc ≥ 5` 是常见要求，太小
  说明分辨不出足够的单元等级。
- **均值差 > 0.02 m/s 先改夹具**：如果装夹/天之间的均值差超过 0.02 m/s，这
  已经达到 L1 向心均速门限本身，继续加重复只会把系统差估得更准，不会
  把它变小；先检查夹具、靠尺/传感器固定和操作流程，再重跑。
- 这些是测量系统判定的工业界经验阈值（AIAG 一类），**不是 L1 的验收门限**，
  也不替代 L1 的参考充分性要求；首轮使用前请 lead/用户确认写入门限文件。

### 2.3 Gauge R&R 的读法

- 先看 `%GRR` 是否可接受，再看 `% contribution`（方差占比）和 ndc；两者
  单位不同，不要混。
- 用条件均值列表找是装夹/天/操作者哪一层带来系统差；工具只把 `mount`,
  `day`, `operator` 合并为一个 condition，具体归因要么分列重跑，要么查看
  `condition_means`。
- 如果单元间方差很小（例如同一负载、同一动作的重复单元），总变差会被
  GRR 主导，%GRR 容易大——这表示“在这种单元选择下分辨不出”，不代表
  传感器一定坏了；要在实验设计里拉开单元差异并记录。

## 3. 工具用法

输入都是 UTF-8 CSV；列名可配置；脚本纯标准库（不需要 numpy / .venv）。

### 3.1 成对一致性（默认模式）

```bash
python3 Tools/metric_stats.py pairs.csv
# 或：显式输出、固定随机种子、按 mm/s 显示、指定列名
python3 Tools/metric_stats.py pairs.csv \
  --app-col app --truth-col truth --group-col group \
  --lambda 1.0 --boot 2000 --seed 7 --unit mm/s \
  --out report.md --json-out report.json
```

`pairs.csv` 至少含 `app,truth`（可选 `group`）。工具输出：

- bias = mean(app−truth)、MAE、RMSE；
- Bland–Altman bias、差值 SD、`1.96 SD` 的 LoA；
- Deming slope（比例误差）与 intercept（常数偏移）；
- bias、MAE 的 percentile bootstrap 95% CI；
- 有 `group` 时每个组的同样统计量（组内 n<3 会报错）。

`--unit` 可为 `m` / `m/s`（不换算）或 `mm` / `mm/s`（×1000；速度数据即
mm/s，ROM 数据即 mm）。`--boot` 默认 2000，`--seed` 固定可复现。`n<3`、
缺列、非数值、非有限值、退化回归都会给出明确错误信息。

### 3.2 Gauge R&R

```bash
# 长表列示例：unit,mount,day,rep,value（还可有 operator）
python3 Tools/metric_stats.py study.csv --gauge-rr \
  --part-col unit --repro-cols mount,day,operator --value-col value \
  --out gauge.md --json-out gauge.json
```

`--repro-cols` 不传时，自动使用 CSV 中存在的 `operator`/`person`/`appraiser`/
`mount`/`day` 列；也可以只传一个列，或传空字符串表示单一条件（只算重复性）。
`--rep-col` 用于检查同格内 `rep` 标签不重复（可选）。`--unit` 同样作用于
表的数值和显示单位。`--json-out` 给出方差分量、SD、%GRR、%contribution、
ndc、条件均值等机器可读结果。

### 3.3 报告纪律

1. 先写清角色：development / tune / validation；不要把调参集数值当验收。
2. 同时报点估计与 95% CI；报告 `lambda`、seed、boot 次数、单位和 n。
3. 同时看 bias 与 MAE、slope 与 intercept；不要只用相关系数或一个 CV。
4. 对多幅度设计，先看每个幅度内的重复性，再看跨幅度的斜率/截距。
5. 原始 CSV、脚本版本、JSON 报告和种子都保留；结论只对同设备/装夹/动作/
   负荷/参考等级有效。

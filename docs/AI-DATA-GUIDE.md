# 数据湖与 AI 读取指南（mfx-lake）

> 2026-12-24 · 对应 `Tools/mfx_sync.py`、`Tools/install_sync_agent.sh`。
> 目的：手机连上电脑 → 自动把 `Documents/sessions/` 拉进数据湖 → AI 直接读索引做分析。

## 1. 位置与自动同步

默认数据湖（**不是** `~/Documents`：LaunchAgent 里的 python 会被 macOS TCC 挡在
Documents 外，实测 `Operation not permitted`，所以放 Library）：

```
~/Library/Application Support/mfx-lake/
```

- 安装：`Tools/install_sync_agent.sh install`（已装：`~/Library/LaunchAgents/com.mfx.lake.sync.plist`，
  `StartInterval=20`，登录也跑一次）。
- 状态：`Tools/install_sync_agent.sh status`；卸载：`… uninstall`。
- 手动一次：`python3 Tools/mfx_sync.py --once`（可 `--lake <dir>`；`--reindex` 只重建索引）。
- 循环：`python3 Tools/mfx_sync.py --watch --interval 15`。
- 设备发现：`xcrun devicectl list devices` 里 `physical`+`iPhone` 行。注意该表的 State 列会
  过时（一次安装后显示 `available (paired)` 但仍能拉），所以脚本用
  `devicectl device info details` 的 `Device State: connected` 复核。
- 不会自动「上传云端」——这是到**本机电脑**的同步；云/上传是以后的事。

## 2. 目录

```
raw/<sha256前16位>__<原文件名>.json     不可变、内容寻址、只增不改（同一文件再次拉到就跳过）
raw/<sha256前16位>__<原文件名>.csv
index/sessions.json      每个 (startedAt, device) 一条；保留最新版本，versions 是版本数
index/captures.json      没判出 rep 的 _capture 采集（有 raw、无 reps）
index/reps.csv           一行一个 rep 的扁平表（AI/表格首选）
index/summary.json       计数、schema 分布、出现过的 exercise
index/sync.log           同步日志（每次一行）
```

同一场训练 App 会每完成一组就重写 JSON（`savedAt` 变、reps 变多）。拉取会得到多个版本，
都在 `raw/`；**索引只取 `savedAt` 最新的一份**（`versions` 标出看到了几个版本）。

## 3. `index/reps.csv` 列

| 列 | 含义 |
|---|---|
| `session_id` | JSON 内容 sha256 前 16 位 |
| `device` | 设备名（`MFX-S-…`，来自 JSON `device`） |
| `started_at` / `saved_at` | ISO8601 时间（**注意：文件名是本地时间；JSON 里是 ISO/UTC 口径，以 JSON 为准**） |
| `exercise` | `metadata.exercise`（用户在本场信息里选的，可能空） |
| `load_kg` | 用户填的负荷，不是传感器测的 |
| `athlete` / `set_index` | 用户填的运动员 / 旧手动组序号（可能空）；1B 的自动组号在 `training.sets[]` |
| `motion_mode` | `vertical` 或 `horizontal`（缺省 vertical） |
| `rep` | 组内序号（1 起） |
| `start` / `end` | rep 起止时间（ISO8601，与 JSON `reps[].start/end` 同口径） |
| `mean_velocity_mps` | MCV（竖直=向心段位移/时间；水平=净位移/时长） |
| `peak_velocity_mps` | 向心段最大速度（水平=窗口内最大 |v|） |
| `distance_m` | ROM / 净位移 |
| `duration_s` | rep 窗口时长 |
| `mpv_mps` | 平均推进速度（schema 3 起；旧文件为空） |
| `propulsive_time_s` | 推进段时长 |
| `concentric_first` | 向心优先（硬拉从地面起）为 true |
| `measurement_profile_id` | 测量算法 profile（如 `mfx.motion-engine.v1.vertical`）；旧档为空 |
| `measurement_config_id` | 生效测量配置的 SHA-256 ID；旧档为空=配置未知，不是默认配置 |

`index/sessions.json` 每条还有：`schema`、`metadata`（全套）、`provenance`（app 版本/构建、
设备型号/固件/序列号、travelScale、motionMode、gyro 开关/scale/signs、引擎参数、recordedAt；
1A 起还有完整 `measurementConfig` 快照）、`measurement_profile_id`、`measurement_config_id`、
`training`（1B 的 `workout → set → rep` 树：组边界/目标/冻结策略、逐 rep MCV/VL、
质量门 `voiceEligible` 与 `qualityReasons` 等；12-29 起另有 `boundaryMode`
（缺省按 `manual` 读）、`autoSetGapSeconds`、`autoWorkoutEndGapSeconds`、set 的
`boundarySource/closedAt/closeReason`，以及人工修正审计 `boundaryRevisions[]`；
自动模式下竖直组的 VL 门仍是 `unsupportedConfiguration`、水平组是
`unsupportedMode`，VL 值不可用；2026-12-29 起每个 set 还有 `exercise` 与
`exerciseRecognition`（`confidence/status/needsConfirmation/basis/
initialDirection/source`），顶层 `metadata.exerciseRecognition` /
`provenance.exerciseRecognition` 跟随最新组；`boundaryRevisions[]` 的新
`kind=exerciseChange/exerciseConfirm` 带旧/新动作、识别与 configID；
**自动识别只是建议预填**：标注前 set.`exercise` 与 `metadata.exercise` 为空，
`exerciseRecognition.status=pendingConfirmation`；用户经待标注卡片/记录页标注后
才写最终 `exercise`、可选 set.`loadKg`、`exerciseRecognition=confirmed`，
全部标注才写 `workout.exerciseLabeledAt` 与 `metadata.exercise`。改类型/标注会用
raw 按所选族配置重算/重分段该组并重排 rep 编号；raw 不变；重放失败的组保留原
记录并在结果里报告）、
`raw_packets`、`raw_by_kind`、
`session_key`、`versions`、`source_file`、`sha256`。`reps.csv` 仍是旧的平铺
rep 表，暂不含 VL/门限列；需要这些字段时从本字段读取或后续再扁平化。

## 4. AI 读取时必须遵守的规则

1. **App 数字不是真值**。`reps.csv` 是 App（算法 + 标定）输出；真值只在
   `bench/**/video_truth.csv` 或外部器材里。**任何精度结论都必须先有参考（reference）
   及其不确定度，且 ≤ 目标/3**（见 `docs/L1-ACCEPTANCE.md`、`docs/STATISTICS.md`）。
2. **当前没有 validation 通过的任何动作**。2026-12-15b 是 development、参考 C 级，只能定位问题。
   跨设备/跨装夹/跨人/跨温度都没有数据。
   **1B 的 VL 是组内相对提示，不是精度/疲劳验证结论；VL 语音默认关闭待薄验证。**
3. **看 `provenance.measurementConfig`**：`configID`、`measurementProfileID`、
   `accelerometerAxisGains`、标定描述、rollover 等参数记录了这组数是怎么来的。
   做跨场统计/对比时先按 `measurement_config_id`（可再按设备/装夹）分组；
   不要拿 `appVersion/build` 代替配置 ID。
   旧文件（schema 1/2，或 1A 前的 schema 3）没有 `measurementConfig`，两个 ID
   为空 = **配置未知**；不要用默认值或旧平铺字段补一个身份，也不要把它和
   已知配置的场次混算。
   - 注意：schema 3 的 provenance 里 `continuousRepsEnabled` 默认是 false（12-24 起）；
     **v0.4 有短片时段默认 true**，若看到 `continuousRepsEnabled: true` 的旧记录，
     要当心它的 rep 可能被错误切分（2026-12-15b 回放 5→12）。
4. **`exercise` 为空 = 未标注/不知道是什么动作**；不要把同一 session 的 reps 当成
   统一动作分析。12-29 起自动识别只是**建议预填**，`exerciseRecognition.exercise`
   不是最终动作；**动作维度统计只使用组级已确认 `exercise`（`isExerciseLabeled`），
   未标注/部分标注场次必须排除**。`exercise=squat` 也不代表已区分卧推/推举，
   `deadlift` 也不代表已区分高翻/高拉/划船/引体；跨动作统计前看组级
   `exercise`/`loadKg`/`exerciseRecognition.status=confirmed` 与 `exerciseLabeledAt`，
   混合 workout 不要用顶层单一 `metadata.exercise` 覆盖所有组。配置按组级
   `measurementConfiguration`/`measurementConfigID` 分组，自动识别会随建议族
   改变 `configID`（双方向识别→深蹲/硬拉/水平族配置）。
5. **`concentricFirst`/`mpv` 只看有值的行**；旧文件这些列是空的，不要当 0。
6. **不要重编号/删组**；漏抓多抓按 index 报（见 L1 验收）。
7. **统计**：n=5 的 CV 抽样误差 ~35%；用 `Tools/metric_stats.py` 做 bias/MAE/Deming/Bland–Altman/
   bootstrap CI（`docs/STATISTICS.md`）。不要用「相关系数」冒充满意精度。
8. **导出文件路径**：`raw/…json` 里 `raw` 是全分辨率包（未转义）；`waveform` 是 rep 波形。
9. **数据许可**：`athlete` 等是个人数据，仅本机；分享给外部 AI/人时先去掉姓名
   （`docs/DISTRIBUTION.md`）。

## 5. 它现在能回答 / 还不能回答

能：
- 「最近一场是什么动作、多少组、MCV/peak/ROM 是多少、带了什么负荷？」
- 「这 10 组的均速趋势、组内速度损失（自己按定义算）？」
- 「这几场的 provenance 是否一致（固件/标定/版本）？」
- 「哪一场没有判出 rep（captures.json），抽 raw 包离线重放？」

还不能：
- 「App 测得准不准」→ 需要真值 + validation（见 ROADMAP P2 起）。
- 「50 m 冲刺速度」→ 数据里没有这个字段（也没有这个模块）。
- 「自动识别动作」→ exercise 是人填的；没填就是空。

## 6. 例子（python / shell）

```bash
# 看索引
python3 - <<'EOF'
import json, os, csv
root = os.path.expanduser("~/Library/Application Support/mfx-lake")
sessions = json.load(open(os.path.join(root, "index/sessions.json")))
print(len(sessions), "sessions;", sum(s["rep_count"] for s in sessions), "reps")
for s in sessions[-3:]:
    m = s.get("metadata") or {}
    print(s["started_at"], s.get("device"), m.get("exercise"), m.get("loadKg"), s["rep_count"])
EOF

# 看 CSV 前几行
head -3 "$HOME/Library/Application Support/mfx-lake/index/reps.csv"
```

若要 AI 做跨场统计：读 `reps.csv`（pandas 即可）按 `exercise, load_kg` 分组；
先检查 `exercise` 空值比例；再谈结论。

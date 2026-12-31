# L1 行为验收清单与回归入口（0.5.4 / build 15）

> 状态：**待执行（需要真机与用户配合）**。本清单是 [PRECISION-PLAN.md](PRECISION-PLAN.md) 的 L1 层；
> 规则：**行为验收通过之前不改测量内核；阻断项不通过就不进入精度调参/薄验证。**
>
> 记录模板：[bench/behavior-acceptance-template.json](../bench/behavior-acceptance-template.json)；
> 回归入口：`Tools/behavior_regression.py`；记录校验：`Tools/behavior_acceptance.py`。

## 1. 范围与阻断规则

- **目标版本**：App **0.5.4 / build 15**；用真机 + 真实 MFX 传感器；设置保持默认（自动组边界、自动动作识别建议、VL 关闭、语音只保留收组总结）。
- **阻断范围（B1–B8）**：正常/慢速深蹲、回杠/静置、组内短暂停、小幅热身动作、自动关组/存档/语音、事后标注卡、断开/后台收尾。全部为 `pass` 才通过行为验收。
- **非阻断范围（N1–N3）**：硬拉连续组、水平雪橇推、历史组修正/导出等；本次不阻断薄验证，但必须**回归不退化**并登记。
- **证据**：每个用例至少保留（1）App session JSON/CSV（原始 raw）；（2）另一台手机录的普通视频（只用于人工数次数，不要求 240 fps/真值精度）；（3）异常现象备注。多组用例可以在一次训练里连续做，但顺序按 §3。

## 2. 阻断用例

| ID | 用例 | 用户/测试动作 | 通过标准（全部满足） | 证据 |
|---|---|---|---|---|
| **B1-open-and-count** | 开机即录、正常深蹲计数、自动开组 | App 连接并打开训练页（不必按开始）；做 3 次正常速度深蹲，每次幅度一致、最低点不停顿，回到站姿 | 无需按开始/结束；App 自动开 workout+1 组；计数=3、与实际一致；无漏记/多记；App 保持前台 | session JSON/CSV、数次数视频 |
| **B2-auto-close-archive** | 20 s 自动关组、存档、收组语音 | 接 B1：最后一次回站姿后扛杠静置 **≥25 s**（不要做新动作） | 20 s 无新 rep 自动关组并落盘 JSON/CSV；收组语音说“第 N 组，已记录 3 次”一次；不新增 rep | session JSON、视频、必要时截图/录音 |
| **B3-rerack-no-false-rep** | 回杠/静置不产生假 rep（0.5.4 守卫） | 新的一组：做 3 次正常深蹲后**立刻回杠**并静置 ≥25 s（回杠动作尽量自然） | 总计数仍=3，无第 4 次；若捕获态异常被中止，provenance 有 `captureAbortCount`/`lastCaptureAbortReason`（如 `quiet-tail-drift`）只作诊断，不产生假 rep；组正常关闭 | session JSON + provenance、视频 |
| **B4-pause-10s** | 组内停 10 s 不切组 | 新一组（建议空杆/轻负荷）：rep1 → 站立停 10 s → rep2 → 站立停 10 s → rep3；之后静置 ≥25 s | 10 s 间隔不切组：共 1 组 3 次；关组发生在最后一次后 20 s 左右；无多记/漏记 | session JSON、数次数视频 |
| **B5-warmup-small-moves** | 4–6 cm 热身小动作不误报；随后正常动作计数 | 新开 workout、0 组时：做 3 次 4–6 cm 小跳/快速小幅提踵（约 1 s 一次），停 3 s；然后做 1 次正常深蹲 | 小动作后仍 0 rep（或至少不产生正式组）；随后 1 次被计入；总 rep=1、组=1 | session JSON、视频 |
| **B6-slow-squat** | 慢速深蹲可计数 | 新一组：3 次慢速深蹲，升段约 1.2–1.6 s，同幅度；每次之间静置 ≥2 s（建议 3 s），最后静置 ≥25 s | 计数=3、1 组完整关闭；无漏记/多记；速度明显低于 B1 也不被吞 | session JSON、视频 |
| **B7-labeling-card** | 待标注卡出现、标注保存、raw 重放重算 | 一组或多组结束后（或下次打开 App）查看待标注卡片：按组列出组号/次数/建议；确认建议或范围标注为“深蹲+负荷”；保存 | 卡片出现且列全组；保存后该组 `exercise`/`loadKg` 写入、`confirmed` 状态正确；该组按 raw 重放重算成功、边界与次数不变；全部标注后 `metadata.exercise`/`workout.exerciseLabeledAt` 合理；无组丢失 | 截图、session JSON（标注前后）、重放结果 |
| **B8-auto-finalize** | 断开/后台自动收尾；下一动作新 workout | 做 2 次深蹲（至少形成 1 组）后：切 App 到后台（或断开传感器连接/蓝牙）；再回到 App/重连，做 1 次深蹲 | 后台/连接丢失时已把 open set/workout 收尾归档（JSON/CSV 存在）；重连后下一 rep 开新 workout；旧组次数不变，无数据丢失 | session JSON、视频/操作记录 |

> B1–B8 在**同一台设备、同一版本**上按 §3 顺序做；任一阻断项 fail 或 pending 都不能宣布行为验收通过。已知真机样本（如 12-29 混合场、12-30 的 capture 回归）可作辅助证据，但不能替代本清单的当次执行与记录。

### 非阻断回归（N1–N3）

| ID | 用例 | 通过标准 | 处置 |
|---|---|---|---|
| N1-deadlift-continuous | 硬拉 5 次连续组（按高级设置选择硬拉/连续组） | 计数=5、组边界合理、建议待标注，不修改最终 `exercise` | 失败记录，不阻断薄验证；修好后回归 |
| N2-horizontal-sled-push | 水平雪橇推：两连次确认、首个 tentative、正式组 `sledPush` 待标注 | 不发生竖直/水平互串；两次同向才开正式组 | 失败记录，不阻断薄验证 |
| N3-manual-set-corrections | 历史详情：合并/拆分/删除/剔除 + 审计 | 操作生效、raw 不删、`boundaryRevisions` 保留原组树；未标注场次不进动作统计 | 失败记录，不阻断薄验证 |

## 3. 建议顺序（约 45–60 分钟，分 3 次）

1. **Session A（约 15–20 min）**：B5（3 次小跳 + 停 3 s）→ B1（3 次正常深蹲）→ B2（静置 25 s，等关组/语音）→ 新组 B3（3 次正常深蹲 + 立刻回杠静置 25 s）→ B7（处理待标注卡/标注）→ 采数。全程另一台手机录视频（30 fps 即可，只数次数）。
2. **Session B（约 15–20 min）**：B4（两组各 3 次、组内两次停 10 s）→ B6（3 次慢速深蹲）→ 等自动关组 → 采数。视频同前。
3. **Session C（约 10–15 min；可与 L2 长时静置合并）**：B8（2 次深蹲→后台/断开→回来/重连→1 次深蹲），确认归档与新 workout；视频可选。若时间允许，另做一次 15 min 无动作收尾（可放 L2 静置期间）。

**采数/交付**：`Tools/pull_sessions.sh` 拉 `Documents/sessions/`，或记录页导出/分享整场 JSON；把当次 JSON/CSV 与普通视频放在一起，告知每个用例对应哪一场。

## 4. 自动化回归（不依赖用户，先跑）

在仓库根目录：

```bash
# 一键跑三套离线回归并写 JSON
.venv/bin/python Tools/behavior_regression.py --out /tmp/mfx-behavior-regression.json

# 等价分项：
swift test
python3 -m unittest discover -s bench/tests -v
.venv/bin/python -m unittest discover -s Tools/tests -v
```

- `swift test`：引擎/会话录制/自动组边界/自动识别/标注/恢复守卫（含 0.5.3/0.5.4 捕获中止、静置尾漂移守卫）等单元回归。
- `bench/tests`：L1 基准执行器与判定规则回归。
- `Tools/tests`：真值提取、帧审计、捕获检查、L0 pipeline、行为验收校验等。
- 若改过 UI/工程文件，另按 [AGENTS.md](../AGENTS.md) §11 跑 iOS Simulator build/test，结果记入行为验收记录（`iosSimulatorBuild`/`iosSimulatorTests`，非默认阻断，但改 UI 时必做）。
- 回归只证明离线逻辑没退化；真机行为仍以 B1–B8 为准。

## 5. 验收记录与判定

1. 复制 `bench/behavior-acceptance-template.json` 为 `bench/behavior-acceptance-YYYYMMDD.json`（或 `analysis/behavior/...`，不入库也行）。
2. 把每个用例的 `status` 改为 `pass`/`fail`/`pending`，填 `observed`、`evidence`；填版本/commit/设备/传感器；把 `Tools/behavior_regression.py` 的 JSON 结果或分项状态填到 `regression`（`swiftTest`/`toolsTests`/`benchTests` 均为 `pass`/`fail`/`pending`）。
3. 校验：

```bash
python3 Tools/behavior_acceptance.py \
  --record bench/behavior-acceptance-YYYYMMDD.json \
  --json-out /tmp/mfx-behavior-acceptance.json
```

- 退出码：`0`=整体 pass；`1`=fail（任一阻断用例或必需回归 fail，或记录非法）；`2`=pending（阻断用例/必需回归未完成）。
- 只有 **8 个阻断用例全部 pass + 3 套自动回归全部 pass + 元数据填全** 才是 `pass`；任何非阻断项 fail 只在报告中列出警告，不改变结论。
- `pass` 后把 App build/commit 冻入后续调参；任何影响计数/切组/标注的改动都要重新跑本清单。

## 6. 需用户配合的动作（清单，可转达）

1. 确认手机上装的是 **0.5.4 / build 15**，连上 MFX 传感器；设置默认（自动组边界、自动识别建议、VL 关闭）。
2. 准备第二台手机/相机录普通视频（30 fps 即可，只为人工数次数）；或至少每场有可核对的实际次数记录。
3. 按 §3 做 Session A/B/C（约 45–60 min，分 3 次；用空杆/轻负荷，安全第一，组间休息可拉长）。
4. 把 session JSON/CSV（`Tools/pull_sessions.sh` 或 App 导出/分享）和视频放到一起，告诉我们路径与用例对应；异常（假 rep、漏记、语音/标注异常）用截图/时间点标出。
5. B8 后台/断开测试可与 L2 台架的 15 min 静置合并；不做也没关系，单独约 10–15 min。

**止损**：阻断项 3 轮真机或 4 人日仍不过 → 停精度线，先修行为；只非阻断项（硬拉/水平等）不过时，登记排除范围，不拖住深蹲薄验证。
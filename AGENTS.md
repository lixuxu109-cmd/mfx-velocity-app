# AGENTS.md · MFX Velocity App

> 这份文件是新对话的**入口**。先读它，再读它指向的专项文档；不要凭印象改代码。
> 最后核对：2026-12-30。

## 1. 这是什么

iPhone 客户端（SwiftUI）+ iOS 框架 `MFXCore`：连 **Move FactorX（MFX）** VBT 传感器，
从 BLE 包实时积分出**速度 / 位移**，做动作（rep）检测、存档、导出；配套一套**视频真值**工具，
用来判定 App 的精度（L1 验收）。

- Bundle：`com.mfx.velocityapp`（Display `MFX`）
- 工程：`MFXApp.xcodeproj`（由 `project.yml` + XcodeGen 生成；改了目录/target 才需要 `xcodegen generate`）
- 位置：`~/.dsh/bots/workspace/mfx-velocity-app`
- 最低 iOS 17；SwiftPM 包 `Package.swift` 供 `MFXCore` 的 CLI/测试在 macOS 上跑

## 2. 目录

```
Sources/MFXCore/        BLE 客户端、协议解析、运动引擎、会话存档（跨端共用）
  Session/MFXSessionArchive.swift    CSV + JSON sidecar + capture sidecar、保留 30 条
  Session/MFXSessionRecorder.swift   会话生命周期、rep 回调、自动存档
Sources/MFXApp/         SwiftUI 界面（训练盘 / 训练日志 / 单组回看）
Support/Info.plist      UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace（真机取数靠它）
Tools/                  truth_extract.py（视频→真值）、capture_check.py、accuracy_bench.py、
                        gyro_calibrate.py、make_tracking_target.py、pull_sessions.sh、renew_install.sh
docs/                   PROTOCOL / TRUTH-EXTRACT / VIDEO-CALIBRATION / L1-ACCEPTANCE /
                        L1-DATASET-V1 / ERROR-BUDGET / GYRO-CALIBRATION / INSTALL / PRECISION-100X /
                        HORIZONTAL-MODE
bench/                  精度台：从 session JSON 的 raw 包重放真实 Swift 引擎
```

**深文档优先级**：协议 → `docs/MFX-PROTOCOL.md`；真值 → `docs/TRUTH-EXTRACT.md`；
拍摄 → `docs/VIDEO-CALIBRATION.md`；验收 → `docs/L1-ACCEPTANCE.md` + `L1-DATASET-V1.md`；
精度预算 → `docs/ERROR-BUDGET.md`。本文件只写"最容易踩的"和"最近发生了什么"。

## 3. 构建 / 安装 / 续签

```bash
# 命令行构建（必须显式给 TEAM；工程里没有写 DEVELOPMENT_TEAM 时会报
# "Signing for MFXApp requires a development team"）
xcodebuild -project MFXApp.xcodeproj -scheme MFXApp -configuration Debug \
  -destination 'id=<UDID>' -derivedDataPath /tmp/mfx-dd \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=37ZHPDH28U CODE_SIGN_STYLE=Automatic build

xcrun devicectl device install app --device <UDID> /tmp/mfx-dd/Build/Products/Debug-iphoneos/MFX.app

# 免费个人 Team 的签名只有 7 天：到期图标变灰，跑这个覆盖安装（数据不丢）
Tools/renew_install.sh [UDID]
```

- 找设备：`xcrun devicectl list devices`（找 `connected` + `physical` 那行）。
- 覆盖安装**保留** `Documents/sessions/`；但重装前若能取数，先取。
- 模拟器演示：Run 参数 `-mfx-demo`（自动播合成深蹲流）、`-mfx-tab-session`（直接进记录页）、
  `-mfx-show-archive-detail`（再自动打开最新一场历史明细，截图用）。

## 4. 取数（AI / 人都不用手点导出）

```bash
Tools/pull_sessions.sh                 # 自动挑连着的 iPhone → ~/Documents/mfx-pull/
Tools/pull_sessions.sh <UDID> <目录>    # 指定设备 / 目录

# 自动数据湖（已装 LaunchAgent com.mfx.lake.sync，每 20 s 检查；手机连上就拉）
python3 Tools/mfx_sync.py --once       # → ~/Library/Application Support/mfx-lake/
Tools/install_sync_agent.sh status     # install | status | uninstall
# 读取：index/sessions.json、index/reps.csv（一行一个 rep）、index/captures.json、summary.json
# 为什么在 Library 而不在 Documents：launchd 的 python 被 TCC 挡 Documents（Operation not permitted）。
# AI 读取规则见 docs/AI-DATA-GUIDE.md；全局规划见 docs/MASTER-PLAN.md。
```

原理：App 把每次会话写进自己的 `Documents/sessions/`，Info.plist 已开文件共享，
`devicectl device copy from --domain-type appDataContainer --domain-identifier com.mfx.velocityapp
--source Documents/sessions` 就能拉。Finder 的设备页也能看到。

**没有 rep 也要落盘**（2026-12-21 起）：`archiveSession()` 不再 `guard !reps.isEmpty`，
没有 rep 时写 `mfx_<yyyyMMdd_HHmmss>_capture.json`（全部原始包，5 s 节流重写）。
之所以加这条：12-21 有一条视频在、传感器侧全空——引擎没判出 rep，旧代码什么都不写，整条丢失。
**见到 `_capture.json` = 引擎没判出 rep 的原始记录**，可直接离线重放。

## 5. 数据格式

- `mfx_<ts>.csv`：`rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s`（6 位小数）
  ——**列不变**，新指标只进 JSON
- `mfx_<ts>.json`：`schema:3` + 顶层可选 `motionMode`（`"vertical"|"horizontal"`，旧文件缺省=竖直）
  + `metadata`（athlete/exercise/loadKg/setIndex/repsTarget/notes）与 `provenance`（app 版本/构建、
  设备型号/固件/序列号、travelScale、陀螺/引擎参数、recordedAt）均可选（旧文件缺省）；
  **1A 起** `provenance.measurementConfig` 是完整生效配置快照（含 `configID`、
  `measurementProfileID`、`accelerometerAxisGains`、标定描述、rollover 与全部引擎参数），
  缺失=配置未知，不能用版本/旧字段补算；0.5.3 起 `provenance.captureAbortCount`
  （可选 int）记录捕获态异常强制中止次数，0.5.4 起同时写
  `provenance.lastCaptureAbortReason`（可选 string，最近一次中止原因：
  `capture-too-long`/`velocity-runaway`/`displacement-runaway`/`attitude-change`/
  `quiet-tail-drift`）；旧档/未写为 nil，与 `installationWarning`/
  `calibrationRetryCount` 一样只作诊断
  + **1B 起**顶层可选 `training`：`workout → sets[] → reps[]`（显式组边界/目标/冻结
  VL 策略、逐 rep MCV/VL、质量门原因与 `voiceEligible`）；旧档缺失为 `nil`。CSV 六列不变。
  自动切组（默认）另写 `boundaryMode=automatic`、`autoSetGapSeconds=20`、
  `autoWorkoutEndGapSeconds=900`、set 的 `boundarySource/closedAt/closeReason/autoCloseGapSeconds`，
  以及人工修正的 `boundaryRevisions[].kind/beforeSets`；旧档缺字段按手动/未知读
  + **2026-12-29 自动动作识别**：每个 set 写 `exercise` + `exerciseRecognition`
  （confidence/status/needsConfirmation/basis/initialDirection/source）；顶层
  `metadata.exerciseRecognition` 与 `provenance.exerciseRecognition` 跟随最新组。
  自动结果一律只是 `pendingConfirmation` 的**建议预填**：标注前 set 的最终
  `exercise` 为空、`metadata.exercise` 为空；每个 set 可选 `loadKg`；workout 有
  `exerciseLabeledAt`。训练收尾后/下次打开 App 弹待标注卡片（按组列出并可范围
  标注/一键确认建议），记录页随时可「标注」。标注后按 raw 重放重算/重分段该组，
  `boundaryRevisions` 追加 `kind=exerciseChange/exerciseConfirm` 及
  `previousExercise/newExercise/previousRecognition/newRecognition/
  previousMeasurementConfigID/newMeasurementConfigID`。单组失败保留原记录并提示；
  未全部标注时 `metadata.exercise` 为 nil，未标注场次不进动作维度统计。详见
  `docs/AUTO-EXERCISE-RECOGNITION.md`
  + `device/startedAt/savedAt/reps[{samples:{t,v,a}, meanPropulsiveVelocity?, propulsiveTime?, concentricFirst?}]/raw[]`
- `mfx_<ts>_capture.json`：`schema:3`、`kind:"capture"` + `packetCount` + `raw[]` + 可选
  `motionMode`/`metadata`/`provenance`/`training`（没有 reps；1B 的进行中组也会随原始包落盘）
- `raw` 每项：`t`（设备时间，秒，自首个加速度包）、`arrival`（会话开始后的墙钟秒）、`kind`（`a`=EA03 / `g`=EA04）、`counter`（16 bit）、`hex`（20 字节原包）
- schema 3 字段、旧 schema 1/2 读取规则见 `docs/SCHEMA-V3.md`；指标定义见
  `docs/METRIC-CONTRACT.md`，统计工具见 `docs/STATISTICS.md` / `Tools/metric_stats.py`；
  设备身份用标准 0x180A（型号 2A24 / 序列号 2A25 / 固件 2A26 / 厂商 2A29）。

## 6. 协议要点（详见 docs/MFX-PROTOCOL.md）

- 特征：`9949EA03` 加速度（20 B/包，**包内 3 个连续样本**，约 66–100 Hz）、`9949EA04` 陀螺（同样 20 B / 3 样本）
- 订阅后 2.5 s 无帧 → 向 `EA01/EA02` 写 `0x01` 启动推流
- 包计数器是**低 8 位循环、高字节固定**：跨回绕的丢包盲区已修，别再按 16 位全量算
- 时间：包计数器重建均匀时钟（成对斜率中位数估包间隔）

## 7. 视频真值（精度判定）

**正式标准**：`docs/VIDEO-CALIBRATION.md` + `docs/L1-DATASET-V1.md`
（240 fps、1× 主摄、2.5–3 m、光轴垂直运动平面、锁 AE/AF、尺与杆**同一平面**、对齐信号、5 次同幅度）。

**工具链**：

```bash
.venv/bin/python Tools/truth_extract.py --video <mov> --source-fps 240 \
  --tracker circle --target-center X,Y --target-radius R \
  --scale-points x1,y1,x2,y2 --scale-mm 1000 --offset <对齐时刻> \
  --out bench/data/<场次>/video_truth.csv --qa-json .../truth_qa.json
.venv/bin/python Tools/capture_check.py ...     # 拍完当场自检
.venv/bin/python bench/accuracy_bench.py ...    # 真值 vs 引擎
```

**本周试片（2026-12-18→21）的简化口径**，记录在 `~/Documents/deepseek-harness/default-workspace/tracking-storyboard/`：
`试片-拍摄要求.md`（动作：横向 0.6–0.8 m / 6–8 s，头尾各 1 s 静止）、`film/试片-实拍-A0x-*.md`
（每条实拍的判定）、`film/A09-位置真值.*`（240 fps 亚像素真值 CSV）、`film/CAL-*`（定标帧）。

**横向滚只验视频链（竖直模式下），验不了 app**：竖直模式只把加速度投影到重力方向
（`up = g/|g|`），水平运动投影恒 0。竖直设备线必须**纵向**（深蹲/推举），拍法见
`tracking-storyboard/tune-场次表.md` §2 + `film/纵向-拍摄卡.md`；水平模式（单向推）另拍，
见 `film/水平-拍摄卡.md` + `docs/HORIZONTAL-MODE.md`。

## 8. 拍摄 / 判读的硬性口径（吃了很多次亏换来）

1. **帧率**：交**原始 240 fps `.mov`**。慢动作导出（30 fps）也能用来看，但时间轴是变速斜坡，**不能拿它算速度**。
   判是不是原片：`ffprobe` 里 video 流是不是 ~240 fps。
2. **尺度源**：画面里的 1 m 尺，**必须和靶同一平面**。本周有一次尺放在前景三脚架上（比杆近 27%），
   直接把位移算小了四分之一。
3. **靶大小**：圆盘（Ø60）在画面里 **≥ 45 px**（1080p）。不够就 2× 或靠近，别数码变焦。
4. **定标**：卡片 80 mm / 圆盘 60 mm / 尺 1000 mm 三源互校；暗光下小目标边缘虚 2–3 px，
   1% 的判据在小目标上做不到——尺度**只认尺**（±0.2%），圆盘只做交叉参考（≤3%）。
5. **对齐点**：不是空中击掌——**拍一下杆/台面**，让视频（手+1–2 px 微动）、音频（瞬态）、IMU（冲击尖峰）三处都有事件。

## 9. 当前状态（2026-12-30 最新）

**v0.4（2026-12-23，10 个盲点修复）**

- **2026-12-30 回杠假 rep 修复：静置尾漂移守卫（0.5.4 / build 15，已实现，待真机复测）**：
  0.5.3/14 重跑 14:26:43 预检（3,240 raw 包）实际 3 次深蹲却记 4 次：前 3 次正常，
  第 4 次是回杠动作 18.0–22.3 s 被截获，20 s 后杆已完全静止但冻结参考残余
  +0.5 m/s² 持续漂到 +1.1 m/s，旧阈值（>7.7 s、≥5 m/s、≥8 m、≥60°）均未触发，
  最终作为 live rep 结算。0.5.4 仍不改 `MFXMotionEngine.swift`：
  录制层保留 packet 平均 raw 加速度，最近 0.50 s（跨度 ≥0.44 s）向量围绕均值
  最大偏差 ≤300 LSB 判为“raw 静止”；静止窗基线速度到当前捕获速度漂移
  ≥0.30 m/s（约 0.5 m/s² 持续 0.6 s）→ 结算前中止异常捕获
  （`quiet-tail-drift`），走安静重标定/补切；异常中止的补切起点用 capture
  promotion 时间（候选期异常用中止时刻），不把回杠候选窗重新补成 rep。
  异常跟踪从候选阶段开始（`motionStartedAt` 含候选→capturing），每 rep 结算
  后清空；`provenance.lastCaptureAbortReason` 落盘。14:26 真机 capture 回归：
  3 次深蹲（0.915/0.890/0.784 m），约 22.6 s 因 `quiet-tail-drift` 中止回杠捕获，
  无第 4 次、无 warning；13:26 仍 3 次（0.843/0.868/0.825 m），10:58 3 次，
  12-29 混合场 18 次，合成 runaway、慢速深蹲/硬拉、组内停 10 s、未武装首 rep、
  组内姿态超限 warning、回杠+静置漂移合成回归均通过。详见
  `docs/CALIBRATION-RECOVERY.md` §7。

- **2026-12-30 捕获态异常强制中止（0.5.3 / build 14，已实现，待真机复测）**：
  13:26:36 真机预检 capture（3,844 raw 包，0 rep，`calibrationRetryCount=1`）在
  5.3 s 进入 capturing 后因出杠整杆轴向转动，冻结参考积分漂移、速度一路到
  −107 m/s 并卡到 57.7 s；旧录制层在 `isCapturingRep=true` 时跳过滚动重标定
  /补切。0.5.3 录制层新增捕获态异常检测（仍不改 `MFXMotionEngine.swift`）：
  捕获墙钟 > `maximumRepDuration + settleQuietTime + 0.5 s`（默认 7.7 s）、
  `|velocity| ≥ 5.0 m/s` / `|displacement| ≥ 8.0 m` / 姿态相对进入捕获时
  转动 ≥ 60°，后三者需持续 ≥ 0.10 s；命中即调用既有
  `resumeAfterStreamGap()` 强制中止，记 `captureAbortCount` /
  `lastCaptureAbortReason`，转入安静重标定 + 10 s raw 环形缓冲补切；异常补切
  用 re-arm 稳定姿态作为终点锚点，按同段陀螺把起始姿态反向旋转并注入安静
  尾部估计的陀螺偏置（普通未武装补切仍走原 8 s 窗口/旧锚点）。13:26 capture
  回归：约 7.3 s 中止、19.2 s re-arm、补切 1 组 3 次（0.642/0.698/0.681 m，
  峰值 1.12/0.96/0.58 m/s），建议 squat 待标注，无 installationWarning /
  attitudeExceeded，出杠/回杠不计 rep；合成回归覆盖 runaway、慢速深蹲/硬拉、
  组内停 10 s、未武装首 rep 补切、组内姿态超限 warning。详见
  `docs/CALIBRATION-RECOVERY.md` §6。

- **2026-12-29 标定失锁恢复/姿态提示/热身误触发收紧（已实现，待真机复测）**：
  16:30:12 真机 capture 因开局 0–4 s 运动污染 1.2 s 重力标定，额外残差 >800 LSB
  使引擎整场 never quiet/never armed → 0 rep、0 discard、只有 capture raw。修复在
  录制层（内核 `MFXMotionEngine.swift` 未改）：未武装/未捕获持续 ≥2.5 s 自动调用
  既有 `resumeAfterStreamGap()` 重启标定（保留 repCount/配置/raw，不增 streamGap），
  并同步重置水平影子引擎；`armingState=calibrating/unarmed/armed/recording` 与
  `calibrationRetryCount` 训练页醒目标出“标定中/未武装”，不再让用户误以为在记。
  **0.5.2 起 warning 不再以开场朝向为基准**：每场在首 rep 前、引擎 armed/稳定时的
  重力方向作为 set 基线；组内 rep 稳定姿态相对基线超限才写 `attitudeExceeded` /
  set `installationWarning`；组前/出杠/回杠整杆轴向转动不告警，新组不继承旧
  warning；`calibrationRetryCount` 只作 provenance 诊断。录制层保留最近 8 s 解码
  加速度/陀螺环形缓冲，未武装窗口后重新 armed 时用稳定朝向锚定回放该窗口，把
  武装前开始的首 rep 按时间戳补入并与 live rep 去重；补切引擎仅在 recovery pass
  将 armingQuietTime 设 0，测量内核/配置ID 不变。水平影子候选收紧：幅度/峰值 ≥0.20、水平优势 ≥0.70、竖直速度受限，并要求
  **两连次确认**（首个仅 tentative，25 s 内同方向第二个才开正式 sledPush 组；
  热身 16:28 场小动作不再产生正式组）。真实 16:30 capture 回归样本在
  `bench/data/2026-12-29-mixed-workout/`：0.5.3 恢复 18 个有效 rep，自动关组 3 个
  正式组（8/4/6，全部待标注建议）；目标 5 组中深蹲快/正常 0（重力方向
  ~180°/90° 翻转毁坏信号）、深蹲慢+10 s 停顿 8（16 s 间隔 <20 s 未切组）、
  硬拉快 4、硬拉慢+停顿 6（299–305 s 3 次 + 318–326 s 3 次，~13 s 间隔 <20 s
  未切组），恢复不全原因见 `docs/CALIBRATION-RECOVERY.md`。既有
  12-15b/12-25/12-28 回放 9/9 保持。

- **2026-12-29 自动动作识别 → 事后标注流程 + 标定恢复/补切（0.5.2 / build 13，已实现，待真机验收）**：App 只负责
  录数据；默认不再训练中选动作/不打断。每个自动组首个 rep 仍按方向/位移生成
  深蹲族/硬拉族/水平族**建议**（影子水平引擎 + 竖直活动互斥），只写
  `exerciseRecognition`（pending/待标注）与 metadata/provenance 建议；
  `set.exercise` 标注前为空。workout 收尾后（或下次打开 App）弹待标注卡片：
  按组列出组号/次数/时间/建议，支持范围归类（如 1–3 组=深蹲+负荷、4–6 组=硬拉+
  负荷）、逐组选动作/负荷、一键确认全部建议；记录页随时可标注并显示待标注徽标。
  保存后按所选动作配置用 raw 重放重算/重分段对应组（其余组保持原测量，rep 编号
  重排）；成功组写 `exercise`/`loadKg` 与 confirmed，追加 `exerciseChange` 审计
  （旧组树入 `boundaryRevisions`），raw 不变；重放失败的组保留原记录并提示，
  不影响其他组落盘。未标注/部分标注场次 `metadata.exercise=nil`，不进动作维度
  统计；全部标注后写 `workout.exerciseLabeledAt`。同 workout 组间可换动作，
  组关闭后回双方向识别。高级设置动作只作预填建议/手动方向；训练页默认不显示
  选择/方向条。自动每组开始前是 vertical+continuous+concentricFirst 双方向
  识别配置，首 rep 后按建议族切换（深蹲族 concentricFirst=false、硬拉族 true、
  水平族 horizontal+continuous=false），`configID` 随组合变化；VL 门/语音仍默认
  关、组内零语音、20 s/15 min 自动边界不变。测量内核源码未改。无法只靠单 IMU
  区分的动作（卧推/推举/CMJ/MJ/其他 vs 深蹲；高拉/高翻/高抓/划船/引体 vs
  硬拉；折返/6m 折返 vs 水平直推）只按最近族给建议，最终以用户标注为准。
  详见 `docs/AUTO-EXERCISE-RECOGNITION.md`。

- **2026-12-29 自动组录制（已实现，待真机验收）**：App 打开且设备连接后无需开始/结束；
  首个有效动作自动开 workout+set；**20 秒无新 rep** 自动关组并保存后播报一次
  “第 N 组，已记录 X 次”；**15 分钟**无动作、设备断开、App 进后台/终止自动收尾归档 workout，
  下一动作开新 workout。自动模式标准深蹲只在记录路径启用既有 `continuousRepsEnabled`
  （`configID` 变、VL 门仍标未验证/默认关）；组内零语音，只有收组总结。历史详情提供
  「组修正」：合并/拆分/删除/剔除；raw 不删，`boundaryRevisions` 保存修正前完整组树。
  手动组边界为高级设置默认关，自动模式不显示开始/结束按钮；单次组允许；锁屏不承诺。

- **2026-12-28 1B（训练组模型、VL 与语音）**：`training` 记录
  `workout → sets → reps`；1B 起训练页显式「开始本组/结束本组」（12-29 起默认改为
  自动开/关组，手动组边界降为高级设置，见上一条）、组间休息计时、目标次数
  视觉提示；VL 用此前最好有效 MCV 为基线（默认阈值 20%、可配），组内质量门
  fail-closed 并逐 rep 记录原因；组内默认静默，收组写档成功后一次“第N组已记录X次”总结；
  VL 语音（接近阈值/建议结束本组）按此前共识默认关闭，等薄验证判定；
  `-mfx-enable-vl-voice` 只用于验证期内部试用；语音走 `.playback` 音频会话，手机硬件
  静音键不压掉 App 语音，App 内喇叭按钮是唯一静音开关。未做功率/目标处方/自动停组/通用置信度。

- **2026-12-28 1A（配置自描述）**：`provenance.measurementConfig` 写入实际三轴增益、
  陀螺标定描述、rollover/全部门限、模式与 `configID`（SHA-256，配置变化即变；不含
  app 版本/界面）；`measurementProfileID` 标识算法语义。session 与 capture 都写；
  旧档缺该对象时读取为 `nil`，不能反推。数据湖 `reps.csv` 增
  `measurement_profile_id`/`measurement_config_id`；`MFXReplay --recorded-config`
  按记录配置回放（旧档缺配置时 fail closed）。schema 仍 3，未 bump 版本号。

- **2026-12-28 最新（0.4.7 / build 10）**：
  标准 5 次深蹲（顶部停 2–3 s）在 0.4.5/8 真机达成 5/5（12-28 15:33 场，无视频真值）。
  同一场随后改选「硬拉」录 5 下时，0.4.5 漏记 0 个硬拉：原始包有 537 s 墙钟断流
  （arrival 45.22→582.40 s，设备时间只 45.18→45.24 s），引擎仍用深蹲时冻结的重力方向。
  **0.4.6 修复**：录层任一包墙钟间隔 >2 s 调 `engine.resumeAfterStreamGap()` 重新校准重力
  并保留 rep 序号/配置；整场回放由 5 个深蹲恢复为 5 深蹲 + 5 硬拉 = 10 个（硬拉 56.65–
  74.09 s，幅度 0.519–0.613 m）。同时 `rolloverMinimumDistance = 0.30 m` 拒绝连续组
  把 12-15b 开杠准备晃动切成 7 个假 rep（continuous on 12→5 个真 rep；12-25 仍 10、
  12-28 仍 5）；连续组全局默认仍 false，App 选「硬拉」时同时打开向心优先 + 连续组（试验）。
  **0.4.6 真机连续硬拉复测（16:13 场，1858 包）只报 2 个**（9.46 s 的 0.288 m 起杠片段 +
  第 1 个真硬拉）；根因是杆滚动留下顶部正速度偏置，旧“负速度掉头”永不触发（后续 4 个漏）。
  **0.4.7 修复**：`rolloverQuietTopTime = 0.20 s` + 峰值 70% 以下 + 顶部安静平台，
  在平台前最后运动样本切顶并 rebase；该场回放恢复 5 个真 rep（13.07–23.16 s，幅度
  0.596–0.672 m），0.288 m 起杠片段被 0.30 m 门限拒绝。兜底需要顶部约 ≥0.2 s 安静平台。
  切换已填写的动作会归档旧场并新开一场，避免旧深蹲 rep 被改标成硬拉。详见
  `docs/REP-SEMANTICS.md` §2/§7、`docs/ANALYSIS-2026-12-28-continuous-gap-deadlift.md`。
  **没有真机 validation / 视频真值，硬拉与连续组的精度仍不能宣称。**

- **12-24 追加**：`docs/MASTER-PLAN.md`（全动作采集的全局规划：16 类动作 × 六个能力层 × 阶段）、
  `docs/AI-DATA-GUIDE.md`；`Tools/mfx_sync.py` + `install_sync_agent.sh`（手机连上电脑自动同步
  到 `~/Library/Application Support/mfx-lake`，已装并验证）；0.4.2 / build 5。

- App：**0.5.4 / build 15**（录制层静置尾漂移守卫 + 候选阶段跟踪 + 回杠假 rep 回归；此前 0.5.3/14 捕获态异常强制中止 + 10 s 异常窗口补切 + 反向姿态锚定；此前 0.5.2/13 warning 基准改为组前稳定朝向、未武装窗口 raw 补切；此前 0.5.1/12 标定恢复/姿态提示/热身误触发收紧；此前 0.5.0/11 对应 12-29 自动组/自动识别建议/事后标注流程；此前 0.4.7/10 是 12-28 连续组静置顶部兜底/断流修复；0.4.6/9 首版连续组/断流修复并装机；0.4.5/8 是标准深蹲 5/5 回归版；0.4.2/5 是 12-24 回归修复版；0.4.0/3 是连续组默认开的错版）。schema 3（`metadata` + `provenance`，逐 rep 可选 MPV/推进时间/
  `concentricFirst`）；记录/训练页「本场信息」sheet（负荷/运动员/目标次数/备注；
  动作选择降为高级设置默认不显示，由首个 rep 自动识别；
  1B 起组号自动生成（默认随首个有效 rep 开组；手动模式由「开始本组」生成），
  手动组序号入口移除，旧档字段仍可读）；
  0x180A 读型号/固件/序列号。CSV 列不变，新字段只在 JSON。
- 引擎：`continuousRepsEnabled=false`（全局 opt-in；选「硬拉」时 App 自动打开）；`rolloverMinimumDistance=0.30 m` 修准备晃动/起杠片段误切；`rolloverQuietTopTime=0.20 s` + `rolloverQuietTopVelocityFraction=0.7` 在正速度偏置下按顶部安静平台兜底切分；墙钟断流 >2 s 时重新校准重力并保留 rep 序号；`concentricFirstAllowed=false`（选「硬拉」时 UI 打开）。竖直 rep 计算 MPV（推进段：向心起点到线性加速度首次 < −g）。见 `docs/REP-SEMANTICS.md`。**连续组/硬拉只有合成/单元测试与开发集回放，没有真机 validation；默认下 12-15b 5 rep / 32.0 mm 基线不变。**
- 界面：主读数标「实时 · 瞬时速度（非最终成绩）」、速度 2 位小数；删除「加 2.5–5 kg」
  「注意疲劳」等无依据建议；速度分区只对竖直完成次均速显示；水平标 Beta。见
  `docs/PRODUCT-STATUS.md`、`docs/OPEN-DECISIONS.md`、`docs/DISTRIBUTION.md`。
- 统计/口径：`docs/METRIC-CONTRACT.md`、`docs/STATISTICS.md`、`docs/SCHEMA-V3.md`、
  `docs/DEVICE-REGISTERS.md`；`Tools/metric_stats.py`（bias/MAE/Deming/Bland–Altman/bootstrap，
  `--gauge-rr` 做装夹 R&R）。10 个盲点的逐条状态见 `docs/AUDIT-2026-12-23.md`。
- 没修的（需要物理实验或 owner 决定）：真机装夹 R&R、拉线编码器 L2 参考、滚动快门、
  EB00 寄存器、TestFlight/法务、power；VL 已有组级提示但薄验证/语音开放待做。
  见 `docs/AUDIT-2026-12-23.md` 与 `docs/OPEN-DECISIONS.md`。

- App 0.3.0 起：记录页读 `Documents/sessions/` 的全部存档。
  记录页现在列出每场训练（含只有 `_capture.json` 的无动作采集），右上「导出数据」导出合并 CSV
  （`session,kind,rep,…`）或整目录 ZIP（写到 `Documents/exports/`）；单场点开可单独分享 CSV/JSON。
  退出后台、断连、按 ↺、停止模拟都会强制补写 capture 尾部（不再受 5 s 节流影响）。
- 精度：`docs/L1-BASELINE.md` 里的 2026-12-15b 是**开发集、参考等级 C，不能用于验收**。
- 本周视频侧：A01–A09 方向已收敛（A09：0.75 m / 6.4 s / 117 mm/s，位置真值已成 CSV）；
  T01（12-21）视频侧 0.83 m / 5.2 s / 160 mm/s（按 Ø60 盘定尺度），**设备侧丢失**。
  T01 重拍（12-22 15:45，`IMG_8831.MOV`）视频侧 **0.747 m / 6.90 s / 108 mm/s**（尺度三路互校 ≤1.5%，
  陀螺滚动互校 0.7%）；设备侧仍是 **0 rep**：传感器随滚杆自转（陀螺 3.3 rad/s、重力方向扫 170°），
  引擎按固定姿态积分只能看到"重力在转"；且 0.110 m/s 低于引擎 0.12 m/s 峰值门限。
  判读：`tracking-storyboard/film/T01-实拍-检查-1222.md`。再拍要把传感器装到**不转**的轴座/滑车上。
- tune 计划已拆两条线（`tracking-storyboard/tune-场次表.md`）：**光学线** T00/T04–T07/T12
  （横向滚，只验视频，不开设备）；**设备线** V1–V6（纵向深蹲，才判残差/相位/scale）。
  本轮先只拍设备线，光学线按需再补。
- 设备线数据拿到后：按敲杆尖峰对齐 → 残差 / RMS / 相位差 / scale，再谈验收。
- **动作方向入口（2026-12-22）**：训练页顶部「竖直 / 水平」分段，持久化在
  `@AppStorage("mfx.motionMode")`，默认竖直；本组进行中不切轴，选择排队到本组结束；
  切方向会新开一场（旧组先按旧模式归档）。**2026-12-29 起自动识别默认运行，训练页
  方向条隐藏**；高级设置/历史修正可手动指定动作，水平由影子引擎自动识别。
  记录页对 JSON 里 `motionMode=horizontal` 的会话加「水平」标签，旧会话按竖直（不显示）。
  **水平模式 v1 = 雪橇推单向**：引擎侧 `MFXMotionMode.horizontal` + 水平轴学习已落地，
  App 侧已接线，**尚未跑水平 validation**（旧 12-15b 是竖直集，不能判定）。
  不支持：**划船机往返**（净位移≈0，`reversalSplit` v1 保持 false）、**滚杆 / 传感器自转**
  （动作内姿态按固定处理，轴会被转摆）。口径见 `docs/HORIZONTAL-MODE.md`，
  拍法见 `tracking-storyboard/film/水平-拍摄卡.md`。

## 10. 坑清单

- **慢放导出 ≠ 原片**：5.85× 或 8× 的 30 fps 文件，速度会被算错 5–8 倍；音频也被拉慢。
- **竖直模式下横向动作测不到**：竖直模式只投影重力方向，水平位移/速度在数学上恒为 0——
  换速度、换门限、开陀螺都没用。2026-12-29 起 App 自动识别会用影子水平引擎切换；
  手动/离线重放仍要显式选**水平模式**（单向推）；不开设备只拍横向片时，也只验视频。
- **划船机往返不能用水平 v1**：一次来回净位移 ≈0，v1 只认「静置分隔的一段运动 + 净位移」，
  往返会被抵成 0（`tooSmall`）或被并成一段；v1 不做折返点切分（`reversalSplit` 是 v1.1 的钩子）。
  滚杆 / 自转同理：传感器在转，动作内固定的行程轴失效。划船等往返版本；拍水平片要把传感器
  绑在**不转**的车体上。
- **iPhone 的“240 fps”是名义值**：最近三条实测 214.4 / 215.3 / 215.3 fps（容器里缺 ~11% 帧）。
  真值按帧 pts 计时间，别用 `帧号/240`；每条片先跑 `Tools/clip_audit.py`。
- **`guard !reps.isEmpty`**：没判出 rep 的会话以前直接丢——已改为写 capture sidecar。
- **实心圆靶**：读不出朝向，滚动时姿态信号断；用 L1v2（环+十字+45° 缺口）。
- **devicectl 复制**：`~/Documents` 顶层被 TCC 挡（`ls` 会报 Operation not permitted），但子目录可读；
  Spotlight（`mdfind`）看不到工程里的 `.xcodeproj`——找工程靠 DerivedData 的 `MFXApp-*` 或 `strings`。
- **签名**：命令行 `xcodebuild` 必须显式 `DEVELOPMENT_TEAM=37ZHPDH28U`；7 天后用 `renew_install.sh`。
- **别把 `bench/` 的开发集数字当验收**：只有 `validation` 数据 + 参考不确定度 ≤ 目标/3 才能判定。

## 11. 改完代码先跑什么

```bash
swift test                                   # MFXCore 单元测试（macOS）
xcodebuild -project MFXApp.xcodeproj -scheme MFXApp -destination 'generic/platform=iOS Simulator' build
                                             # App 侧编译：swift build 不覆盖 SwiftUI，改 UI 必须跑这条
xcodebuild -project MFXApp.xcodeproj -scheme MFXApp -destination 'platform=iOS Simulator,name=iPhone 17' test
.venv/bin/python -m unittest discover -s Tools/tests -v   # 真值工具
```

**改引擎/协议/存档格式**时，必须同时更新：`docs/MFX-PROTOCOL.md`（如涉及）、`docs/TRUTH-EXTRACT.md`
（如涉及真值格式）、以及本文件第 5 节的格式说明。

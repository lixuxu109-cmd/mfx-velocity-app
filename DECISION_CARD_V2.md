# MFX 速度 App —— 技术路线决策卡片

> 工件：mfx-velocity-app | 负责人：Builder | 日期 2026-12-08
> 调研背景：MFX (Move FactorX) 商用 VBT 设备，设备实测 0 运动数据，0 帧流可读

---

## 现状卡（不可继续）

| 缺口 | 实际真相 |
|---|---|
| MFX BLE 协议未知 | BLE 仅有 Apple 标准 GATT（9949EA2B/C 等），无 vendor 服务，0 帧可读 |
| 解析器按假设编 | 假设 LE double 16 字节，与真实帧结构不符 |
| 测试全是合成 | 17 断言全过但全是模拟数据，无真实参照 |
| 用户核心诉求 | 完美 + 每次精准捕获 + 最低后台占用 |

**结论**：不再做 MFX BLE 逆向（沉没成本已失控）。转向公开协议的数据源。

---

## 四张决策卡

### 卡片 A · 逆向 MFX BLE（⚠️ 不推荐）
- 风险：vendor 服务可能根本不在可枚举范围，需 nRF Sniffer 抓链路层
- 投入：5–10 天
- 回收率：<15%
- 文档：`REVERSE_ENGINEERING.md`（未完成）

### 卡片 B · 更换为 Push Band / GymAware（⭐ 首选）
- 优势：公开协议、实验室基准交叉验证（Cross 2019、Stickland 2016、Chrisinger 2018）
- 精度：速度 ±0.02 m/s
- 时间：2–4 周开发 + 3–5 天测试
- 适用：频次 ≥5 次/周/人
- 代表物：Push Band (~¥4k)、GymAware Rental (~¥500/月)

### 卡片 C · 力板 + Vicon 金标准（⭐⭐ 中）
- 适用：研究产出优先、需关节级分析
- 配置：Kistler/AMTI 力板 + OptiTrack 动捕 960Hz
- 精度：±0.1°，位姿 ±0.5°
- 投入：6–12 周 + ¥15–30 万
- 角色：长期科研校准参照系

### 卡片 D · 足底压力板（⭐ 中新兴）
- 适用：重心/姿态分析、无需绑杠
- 代表物：Q-SPAT (~¥2–3 万)、MegaSensor、Indus
- 参考：2D 方差 <2.3% SEM
- 注意：受体重/鞋具影响，速度瞬时表征弱

---

## 推荐顺序

1. **立即试点**：选卡片 B 换 Push Band（公开协议 + 有实验室基线 + 3 天可接入）
2. 副产出增强：补卡片 D 足底压力板做重心/姿态
3. 长期方向：自建双力板 + Vicon 做金标准校准验证

## 下一步行动

```
一、定义通用 SensorBackend 协议（替换 MFXBLEClient）
二、用 Push Band 公开协议对接
三、合成回放测试 → 真实帧验证
四、UI 重做（保持苹果风 + 提高可读性）
五、完整流程回归：连接 → 抓帧 → 解析 → 展示 → CSV 导出
```

---

## 关键引用

- Cross et al. 2019, Stickland et al. 2016, Chrisinger 2018（IMU VBT vs 力板基准验证）
- Czajkowska et al. 2025，"Vicon + 低成本 VR accessory 与高端动捕同级别精度"
- Lamontagne 2009; Ng 2015（力板 3D 分析标准文献）
- Salford Repository 2025（2D 视频方差 <2.3% SEM）
- MFX 官方 (jpbatswebsite.jpbatswebsite.jp) 2025.10.17 公告：走 VBT 营销叙事，公开性不足

---

请回复选择哪张卡片（A/B/C/D），我将按上述顺序立即开工。
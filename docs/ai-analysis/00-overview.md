# FingerEmpire AI 架构完整分析

> 分析对象：`scripts/ai/` 全部代码（8 个 .gd，约 12,700 行）+ AI 的实例化/难度/确定性集成点。
> 分析时间：2026-10-30 · 基线：当前工作区 HEAD · 结论均带行号，可逐条回查。

## 总览

---

### 0. 一句话结论

这不是"一个 AI 脚本"，而是一套**挂在服务端战斗管理器子节点上、以玩家同款指令 API 下命令的、按帧切片执行的分层决策系统**：
`AIController`（主控，6.2k 行）负责"想什么"，四个专案子模块（防御/渡水/爬梯/城墙施工）负责"怎么落地"，`RTSBattleManager` 负责"世界真值 + 资源扣减 + 实体生成"。AI 与真人玩家在协议层**没有特权通道**——它用的仍然是 `spawn_entity`、`assign_builders`、`request_repair`、`tribute_resources` 这些公共接口。

---

### 1. 文件构成与职责边界

| 文件 | 行数 | 职责 | 被谁驱动 |
|------|------|------|----------|
| `AI.gd`（`AIController`） | 6,179 | 主控：状态机、经济、生产、指挥、外交、侦察、调试面板 | 自身 `_process` / `_physics_process`（AI.gd:1846/1851） |
| `AIDefense.gd` | 3,721 | 防御：威胁评估、防线/塔圈规划、守军调度、资源前哨 | `AIController._run_decide_step(8)`（AI.gd:2329） |
| `AIWaterCrossing.gd` | 1,708 | 渡水：搭桥 / 船坞运载船 / 护航，跨水进攻 | `_run_decide_step(14)`（AI.gd:2374，按决策轮次而非帧推进） |
| `AIWorkerDirector.gd` | 367 | 农民角色账本（第 1 阶段只读，不改命令） | `_ai_simulation_tick`（AI.gd:1935） |
| `AILadderSiege.gd` | 266 | 爬梯翻墙：梯子建造/冷却/上限 | 阶段状态机内 tick（如 AI.gd:2208-2209） |
| `AIWallPlanner.gd` | 143 | 城墙施工**顺序**排序（只排队，不改墙线） | `_run_decide_step(12)`（AI.gd:2362） |
| `defense/DefenseThreatModel.gd` | 250 | 威胁模型：平滑、主城掉血、扇区快照 | AIDefense 内部 |
| `defense/DefenseContext.gd` | 135 | 敌我判定口径统一 + 共享上下文 | AIDefense 内部 |

设计取向很明确：**主控不膨胀到不可读，但也没做彻底拆分**——`AI.gd` 仍是 6.2k 行的"上帝对象"，防御与渡水这两个最复杂的专项被抽走，其余（经济/生产/指挥/外交/侦察/UI）继续留在主控内。这是"沿最痛处拆分"的实用主义结果，不是干净的分层架构。

---

### 2. 逻辑分层

```
┌──────────────────────────────────────────────────────────────┐
│ 决策层  AIController.decide —— 15 个 step（0–14），7ms/帧预算切片         │
│   step 0  刷新上限/人口      step 7  资源泄压 + 外交决策        │
│   step 1  失效目标清理        step 8  AIDefense.tick（防御）    │
│   step 2  刷新可见性/迷雾     step 9  守墙部署 + 塔内驻军       │
│   step 3  侦察推进            step 10 生产/发展/进攻 状态机     │
│   step 4  解析主敌            step 11 DEVELOPMENT→ASSAULT 判定  │
│   step 5  资源压力+配额       step 12 AIWallPlanner.tick        │
│   step 6  时代/科研兜底       step 13 前线闲兵补派              │
│                               step 14 AIWaterCrossing.tick      │
├──────────────────────────────────────────────────────────────┤
│ 战术层  Phase{PRODUCTION,DEVELOPMENT,ASSAULT} + LateTactic      │
│         {HARASS,OVERWHELM,RAID,DEFEND} + AIDefense 防线/守军     │
├──────────────────────────────────────────────────────────────┤
│ 执行层  生产队列 / 建造 / 升级 / 攻击移动 / 驻军 / 渡水 / 爬梯    │
├──────────────────────────────────────────────────────────────┤
│ 接口层  RTSBattleManager 公共 API（spawn_entity、assign_builders │
│         request_repair、tribute_resources、update_player_limits…）│
└──────────────────────────────────────────────────────────────┘
```

接口层是硬约束：AI 对 `battle` 的引用中，`battle.entities` 73 次、`battle.game_time` 46 次、`battle.diplomacy` 35 次，共涉及约 90 个不同方法/字段。也就是说 **AI 的世界模型不是自己维护的，而是每次都回读战斗管理器**——AI 侧只缓存"摘要"（可见敌人列表、收入速率、资源快照、角色租约）。

---

### 3. 运行节奏：一切皆节流

AI 没有"每帧全量思考"，而是四层节流叠加（AI.gd:1856-1958）：

| 层 | 机制 | 参数 |
|----|------|------|
| 难度基频 | `think_interval`，仅首帧按难度设定一次 | EASY 2.0s / NORMAL 1.75s / HARD 1.5s / HELL 1.0s（AI.gd:1865-1868） |
| 规模降频 | 实体数越多，决策间隔越长 | >180 ×1.4 …>450 ×4.2 …>700 ×6 …>1000 ×12（AI.gd:1900-1915） |
| 帧内切片 | 一轮 decide 拆 15 段，每帧最多 7ms | `DECIDE_BUDGET_USEC=7000`、`DECIDE_LAST_STEP=14`（AI.gd:27-28） |
| 成本自适应 | 整轮耗时超标则下一轮整体拉长 | 60/120/250ms 三档，倍率上限 5/6/8（AI.gd:2262-2269） |

另有**多 AI 互斥**：`battle.acquire_ai_decide_slot(peer_id)`，抢不到就顺延 0.1s（AI.gd:1916-1919），保证同一帧只有一个 AI 在做全量扫描。
**相位错峰**：多 AI 开局同帧 0 计时器会让扫描叠在一起，用 `(peer*7 + instance) % 17 / 17` 把 timer/农民分配/海军巡逻/修理/进贡全部错开（AI.gd:1869-1877）。
**独立节流器**与 decide 解耦：农民分配 3s、修理扫描 2.5s、海军巡逻、石头共享 5s、补派闲兵、侦察——各自带 `_late_game_scale()` 降频（AI.gd:1926-1958）。

---

### 4. 难度到底改了什么

难度不是"更聪明"，而是"**更勤 + 更准**"：`think_interval`（1.0~2.0s）决定反应速度；`GameSettings.AIDifficulty` 还会经 `red_ai_difficulty`/`blue_ai_difficulty` 在联机里按阵营分别取值（AI.gd:1863-1864）。难度不影响经济系数、不 cheating、不读隐藏信息——AI 走 `_refresh_visibility()` 的视野判定（AI.gd:831），遵守与玩家相同的战争迷雾。

---

### 5. 双轨运行与确定性

`GameSettings.deterministic_sim` 为真（指令回放/录像）时，AI 从 `_process` 切到 `_physics_process` 固定步长驱动，随机源改走 `SimRandom`，并跳过所有 `Time.get_ticks_usec()` 预算切片（AI.gd:1846-1854、2248）——保证回放逐帧可复现。代价是回放场景 AI 会一次性跑完整个 decide。

---

### 6. 实例化：谁在什么时候造 AI

- 单机 2v2/3v3、FFA、训练营：`RTSBattleManager` 里 `AIController.new()` + 设 `my_peer_id/my_team` + `add_child`（RTSBattleManager.gd:1754、1870、2021、2167）。
- 单机 1v1 / 战役：场景里预置名为 `AIController` 的静态节点（`get_node_or_null("AIController")`，RTSBattleManager.gd:1581 等），`my_peer_id = -1` 表示"按 team 记账"。
- 联机：`OnlineBattleManager.gd:676` 为缺席槽位补 AI。
- 创建后 AI 立刻接管：`ai_players[pid]`、`ai_resources`、`ai_population`、`ai_limits` 由战斗管理器分账，AI 通过 `battle.get_resources_for(pid)` 这类方法读写自己那一份。

细节见第 3 章 §6「集成入口」。

---

### 7. 可观测性

`update_debug_label()`（AI.gd:5686）+ `_create_debug_panel()`（AI.gd:5993）给每个 AI 一块 540×400 面板（手机端不建，AI.gd:1829），暴露 phase、战术、资源收支、兵力、目标、科研、防御状态；`_log_decide_profile()` 在单轮 >80ms 时把 15 个阶段耗时写进 `user://ai_decide.log`（AI.gd:2277-2289），是性能回归的第一手证据。`StatsOverviewScreen` 在手机端读取同一批 AI 字段。

---

### 8. 阅读路线建议

- 想改**决策优先级/节奏** → 第 1 章 §4（14 阶段）§5（三阶段）
- 想改**经济/建造** → 第 1 章 §7
- 想改**防御/城墙** → 第 2 章（AIDefense）+ 第 3 章 §3（WallPlanner）
- 想改**跨水/爬梯** → 第 3 章 §2、§4
- 想改**难度/性能** → 第 1 章 §4.3、§5 与本文 §3-§4
- 想做**重构** → 第 4 章（跨模块风险与改进路线）

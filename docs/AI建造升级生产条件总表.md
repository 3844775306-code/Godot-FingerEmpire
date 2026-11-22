# AI 建造 / 升级 / 生产 —— 全量逻辑与执行条件

> 说明：测试原始数据（CSV/JSON/图表）已于 2026-11-23 清理，不再随仓库分发；本文保留结论文档。

> 基线：v4.2.9（2026-11-19）。行号对应当前 `scripts/ai/AI.gd`（7288 行）、`scripts/ai/AIDefense.gd`（3881 行）、`scripts/ai/AIWorkerDirector.gd`、`scripts/ai/AILadderSiege.gd`、`scripts/ai/AIWaterCrossing.gd`。
> 本文只写代码里真实存在的判断。标注 **（已核实）** 的条目本人逐行读过；标注 **（子代理复核）** 的条目为并行只读分析结果，未逐行复核。
> 相关：[AI架构总设计.md](AI架构总设计.md)（分层与硬规则）、[AI架构分析.md](AI架构分析.md)。

---

## 0. 总览：三个唯一漏斗

```
决策阶段 / AIClock / 战术 / 防御模块 / 渡水模块 / 攻城模块
                      │
        ┌─────────────┼──────────────────────────────┐
        ▼             ▼                              ▼
  build_building   upgrade_building             produce_unit
   (AI.gd:1752)      (AI.gd:2034)                 (AI.gd:1387)
        │             │                              │
        ▼             ▼                              ▼
  _build_building_impl  entity.perform_upgrade   _produce_unit_impl
   (AI.gd:1790)          (Building.gd:1150)       (AI.gd:1442)
        │                                            │
        ▼                                            ▼
  battle.spawn_entity                       Building.try_produce
  + start_construction(5.0)                 → GameEntity.try_produce
  + battle.assign_builders                    (production_queue.append)
```

- 执行层唯一写出口：[ports/AIPorts.gd](ports/AIPorts.gd) `BuildPort.build`:54 / `.upgrade`:63 / `.spawn`:44、`RecruitPort.produce`:97
- **注意**：`RTSBattleManager.build_building/upgrade_building/produce_unit`（RTSBattleManager.gd:6715/6708 一带）是**玩家指令路径**，AI 从不走。

---

## 1. 触发层

### 1.1 15 个决策阶段（AI.gd:270 `DECIDE_STAGE_NAMES`）

| step | 阶段 | 建造/升级/生产关系 |
|---|---|---|
| 0 | limits | 刷新资源/人口上限（所有 affordability 的前提） |
| 1 | clear_targets | — |
| 2 | visibility | 建造点视野校验前提 |
| 3 | scout | 侦察兵生产入口 |
| 4 | primary_enemy | 目标选择 |
| 5 | pressure_house_military | **资源压力 + 兵营/攻城车间/箭塔/民居配额兜底**（AI.gd:2888） |
| 6 | age_upgrade | **升时代兜底建筑 + 尝试升时代**（`age_build` 30s，AI.gd:2953） |
| 7 | relieve_diplo | **泄压**：补房/多排兵/任意升级（AI.gd:2963） |
| 8 | defense | `AIDefense.tick`：**防御建造 + 防御升级**（AI.gd:2970） |
| 9 | wall_garrison | 上墙/驻军（调兵） |
| 10 | phase_state | PRODUCTION/DEVELOPMENT/ASSAULT 主逻辑，**绝大多数建造与生产入口**（AI.gd:2992） |
| 11 | phase_transition | DEVELOPMENT→ASSAULT |
| 12 | wall_planner | 城墙施工顺序 |
| 13 | retask_idle | 闲兵补派 + 岸边卡死回收 |
| 14 | situation_naval | 快照刷新 + 渡海推进 |

### 1.2 AIClock 节拍（AI.gd `_ready`，约 :2105 起）

| key | 间隔 | 首轮 | 用途 |
|---|---|---|---|
| `retask` | 2.0s | 0 | stage 13 闲兵补派 |
| `age_build` | 30.0s | 1 轮 | stage 6 升时代条件建筑 + 升时代 |
| `wall_deploy` | 10.0s | 0 | stage 9 远程上墙 |
| `garrison` | 4.0s | 0 | stage 9 塔/主城驻军 |
| `defense_gap` | 120.0s（`DEFENSE_CHECK_INTERVAL`） | 0 | `_queue_defense_gaps` |
| `income` | 10.0s | 0 | 经济统计 → 间接影响泄压 |
| `stone_share` | 5.0s | 0 | 石头 ≥80% 升墙/贴墙，≥95% 分队友 |
| `hunt` | 15.0s | 0 | 打猎（食物） |
| `upgrade_cycle` | 20.0s | 0 | **空转**：消费者 `_should_skip_for_upgrade_cycle`（AI.gd:5021）全库只有定义、无调用（已核实） |
| `defense_gap` | 120.0s | 0 | **空转**：消费者 `_manage_defense`（AI.gd:4543）全库只有定义、无调用（已核实）；真正补缺口是 AIDefense 的 25s 计时器 |

其它节流（函数内自管）：
- 在建并行上限 `_build_parallel_limit()`（AI.gd:1739）：<300s 时 3，之后 4
- 建造失败退避：同建筑 ID **3 秒**（AI.gd:1710/1725）
- 防御施工：`DEFENSE_BUILD_STEP_INTERVAL = 0.25s`、每 tick 最多 `DEFENSE_BUILD_MAX_PER_TICK = 3`（AIDefense.gd:42/44）、单项失败重试 3 秒、累计 4 次出队（AIDefense.gd:2892-2896）
- 反应塔冷却 22~28 秒（AIDefense.gd:2951/2983）；外塔 `OUTPOST_INTERVAL = 24s`（:85）
- 防御升级节拍 `DEFENSE_UPGRADE_INTERVAL = 9.0s`（:47），首轮延迟 4 个间隔

### 1.3 AIConfig 里的阈值目前不生效（已核实）

`AIConfig.gd` 中的 `THINK_*`、`think_interval()`、`desired_worker_count()` 在 `AI.gd` 内**没有任何引用**（grep 计数为 0），实际数值写死在 AI.gd:2184-2187（think_interval）、AI.gd:3430 与 AIWorkerDirector.gd:616-620（农民目标）。**改 AIConfig 不会改变 AI 行为**，这是一个真实的坑。

### 1.4 难度 / 模式的影响（重要更正）

- AI 难度改变决策频率（AI.gd:2179-2187）：EASY 2.0s / NORMAL 1.75s / HARD 1.5s / HELL 1.0s
- **HELL 难度下 AI 的建筑建造与升级速度 ×1.2**（Building.gd:74、:1170、:1198、:1372）（已核实）
- 快速模式 `fast_mode`：泄压阈值 -0.10 并夹到 0.70~0.90（AI.gd:419-423）、人口缺口转化上限 10→24（:460）、泄压批量 +1（:5379）
- 战役模式：敌方 AI 建筑软上限 `CAMPAIGN_AI_BUILDING_CAP = 50`（AI.gd:70/1758）

---

## 2. 建造

### 2.1 唯一漏斗 `_build_building_impl` 的门槛顺序（AI.gd:1790，已核实）

| # | 检查 | 位置 | 失败结果 |
|---|---|---|---|
| 1 | 同建筑 ID 失败退避（3s） | AI.gd:1710 | false，不记日志 |
| 2 | 梯子(8) → `build_ladder` 独立流程 | AI.gd:1746 | 见 §2.6 |
| 3 | 在建数 < `_build_parallel_limit()`（3/4） | AI.gd:1748 | `在建建筑已达上限，先完成现有` |
| 4 | 配置存在 | AI.gd:1752 | false |
| 5 | `_ai_can_build(id)`：城堡等级 / 科研解锁 | AI.gd:1754 / 1182 | `建筑未解锁` |
| 6 | 战役 AI 建筑总量 ≤50（8/27/64 豁免） | AI.gd:1758 | `战役建筑数量已达上限` |
| 7 | 桥木材预留（非桥建筑花完不得低于桥价） | AI.gd:1765 | `木材被桥预留` |
| 8 | 数量上限 | AI.gd:1775 | `建筑数量已达上限` |
| 9 | 建造点 10m 内无敌作战部队 | AI.gd:1784 / 1472 | `建造点附近有敌军`；**21/28 且基地挨打时豁免** |
| 10 | 建造点在己方视野内 | AI.gd:1789 | `建造点不在视野内`；桥按 ≤3m 邻桥或 ≤20m 己方实体；**船坞 23 完全跳过视野校验** |
| 11 | `_can_place_ai_building` 落位 | AI.gd:1820 / 1522 | `没有合法建造位置` |
| 12 | 取建造农民（WorkerDirector） | AI.gd:1824 | `已排队等待建筑农民` / `没有可用建造农民` |
| 13 | 农民到点有陆路，否则先规划桥 | AI.gd:1844 | false（并 `plan_bridge_to`） |
| 14 | 资源够（`_missing_cost_text`） | AI.gd:1850 | `资源不足：<缺项>` |
| 15 | 升时代预算预留不被打穿 | AI.gd:1857 | `资源被升级/科技预留` |
| 16 | `_deduct_resources` 实扣 | AI.gd:1863 | `资源不足` |
| 17 | `spawn_entity` → `start_construction(5.0)` → `assign_builders` | AI.gd:1877-1889 | spawn 失败只释放农民，**不退款** |

要点：
- 资源只在第 16 步扣，前 15 步失败不扣钱。
- 地基固定 5 秒（`start_construction(5.0, cfg)`），朝向只对箭塔 25/炮塔 26 生效（AI.gd:1880）。
- 同 ID 多座建筑去重按 ID + 位置：`_pos_has_building` 1.0m 阈值（AIDefense 队列）与 `_build_retry_at_by_id`（按 ID 全局 3s）两套口径并存。

### 2.2 数量上限（第 8 步）

| 建筑 | 上限 | 来源 |
|---|---|---|
| 城墙 27 | `WALL_BUILD_CAP_AI = 420` | AI.gd:230 |
| 民居 28 | `_effective_house_target()`（基准 8，可到 12） | AI.gd:501 |
| 墙顶炮台 64 | `WALL_COUNT_MAX = 160` | AI.gd:227 |
| 其它 | 10（硬编码） | AI.gd:1775 |

`_effective_house_target()`：
- 非溢出：人口 `current ≥ max-2` 且资源压力 ≥0.60 → `max(target_house_count, 12)`；否则 `target_house_count`（默认 8）
- 溢出：人口未到 `max-2` → 8；否则 12

`_required_house_count()`（AI.gd:5871）：`min(当前分钟 + 1, 8)`，用于"按分钟提前造房"。

### 2.3 落位校验 `_can_place_ai_building`（AI.gd:1522，已核实）

1. 中心格在地图内
2. 建筑边缘不出界（`body_radius`；服务端放大 2 倍，**27 城墙例外可贴边**）
3. 桥(7)：`is_valid_bridge_position` 必须通过
4. 地形必须陆地（`terrain != 2`）
5. 船坞(23)：必须邻接 ≥1 格水面
6. 非船坞：`_is_terrain_flat(pos, r)` 必须平坦
7. 墙顶炮台(64)：必须压在己方已建成城墙(27)上
8. 与所有建筑/资源点体积相交检测；墙↔墙 0.9m，墙↔建筑 1.6m

### 2.4 建造者获取（WorkerDirector）

`_worker_director.acquire_builder(pos, priority, 60.0, "build_<id>")`（AI.gd:1826）：
- `priority = (id in [21,28]) or _base_under_attack()`
- 拿不到 → `request_build(...)` 入队（:1835），由 Director 每 3 秒的 `allocate()` 处理；请求 TTL 30s、最多 3 次、优先级 兵营 0 / 民居 1 / 其它 2 / 塔墙 3（子代理复核）
- 建造农民并发上限：`clamp(ceil(农民数 × 0.25), 2, 6)`（时间 <480s）或上限 4（AIWorkerDirector.gd:217-219，子代理复核）
- 成功 → `on_builder_assigned(builder, b, "build")`

### 2.5 配额兜底（stage 5，每轮决策）

| 函数 | 位置 | 条件 | 目标 |
|---|---|---|---|
| `_ensure_military_producer_quota` | AI.gd:5901 | 兵营 <2；首座只要裸资源（绕过预留） | 2 座兵营 |
| `_ensure_siege_workshop` | AI.gd:2923 | 无 24、城堡 ≥3、资源够 | 1 座 |
| `_ensure_early_tower_quota` | AI.gd:2936 | 非缺兵营、城堡 ≥2、25+26 <2 | 各 1 座 |
| `_ensure_house_quota` | AI.gd:5879 | 有兵营或 <20s；`count(28) < max(_required_house_count, effective)`；裸资源够 | 民居 |
| `_process_line_3` | AI.gd:5821 | PRODUCTION/DEVELOPMENT 阶段同上 | 民居（备用入口） |
| `consider_warehouse_near_farmer` | AI.gd:3842 | `count(22) < WAREHOUSE_MAX_COUNT=5`；评分 ≥2.0 或资源溢出；溢出时绕过预留 | 仓库 |
| `_ensure_shipyard_for_oil` | AI.gd:5968 | 无船坞、地图有油田、城堡 ≥2、资源够 | 1 座船坞 |
| `_manage_shipyards` | AI.gd:4856 | 船坞 <2 补建；无油则拆重建（子代理复核） | 船坞 |

### 2.6 特殊建造

**桥(7)**：走普通漏斗 + 专属规则（必须 `is_valid_bridge_position`；视野放宽到 20m/邻桥 3m；规划桥位可直接开工；不占自身木材预留）。`AIWaterCrossing` 也直接经 Port 建桥（AIWaterCrossing.gd:846 一带，子代理复核）。

**梯子(8)** `build_ladder`（AI.gd:1615，已核实）：
1. 配置存在 + `_ai_can_build(8)` + `is_training_building_allowed(8)`
2. 场上梯子 <2
3. `can_afford_building(8)`
4. `is_valid_ladder_position(pos, my_team)`（只允许贴裸露敌墙）
5. 22m 内己方野战单位 ≥4
6. 取建造者（`acquire_builder(..., "ladder")`，失败则 `request_build(8,...)`）
7. `can_builder_reach` 陆路可达
8. 扣资源 → `spawn_entity` → 绑定农民

梯子的**战术触发**在 `AILadderSiege`：每 2 秒 tick，要求 phase∈{DEVELOPMENT, ASSAULT}、时间 ≥120s、非防守、非 DEFEND 战术、重试冷却、`can_afford_building(8)`、敌方有墙（子代理复核）。

**城墙泄压补建** `_spend_surplus_stone_on_walls`（AI.gd:5260，已核实）：
- 石头占比 ≥0.80 才动
- 先尝试升级现有城墙（消耗升级费）
- 再沿墙外法线 2.6m 补新墙，单轮 ≤8 段，石头降到 0.65 停手
- 最后贴墙补炮台 64

**外塔/瞭望塔**：`_maybe_build_outpost`（AIDefense.gd:3678）24s 冷却、瞭望塔总数 <`WATCHTOWER_CAP=6`、资源区塔 <2、`_can_spend_building(41, 0.4)`（子代理复核）。

**战役预置圈**：`prebuild_campaign_castle_ring`（AIDefense.gd:1000）由 `CampaignDirector` 调用，经 `BuildPort.spawn` 直接落建筑，**跳过 can_place、资源、农民**（AI.gd:1112 `prebuild_campaign_defense`）（子代理复核）。

### 2.7 防御建造（AIDefense）

`AIDefense.tick`（AIDefense.gd:1）→ `_manage_defense`（:507）→ `_build_defense_step`（:2823）。

`_build_defense_step` 条件（已核实）：
1. 队列非空；`now ≥ _defense_retry_at` 且 `≥ _next_build_step`（0.25s）
2. `_pos_has_building` 去重 → 否则移出队列
3. 数量上限：墙 `WALL_BUILD_CAP=420`，其它 10（AIDefense 侧）
4. 墙：塔 <`MIN_TOWERS=6` 时要求石头 ≥80 且木材 ≥110（先攒塔钱）
5. 墙：`wall_positions ≥ _ring_wall_budget()` 时跳过
6. `_build_port.can_build(id)` → **失败 break 整轮**（不是跳过）
7. `_can_spend_building(id, reserve)`：塔只留 5%，其它 `_defense_reserve()` → break
8. `_ctx.has_available_builder(pos)` → break（**不移出队列**）
9. `_build_port.build(...)`；每 tick ≤3 个；失败 tries+1，达 4 次出队

塔保底与反应塔：
- `_ensure_min_towers`（:2941）：只算已建成塔；`now ≥150s`；22s 冷却；8 方向 ×5 半径找位补到 6 座
- `_maybe_reactive_tower`（:2977）：`threat_level ≥1`、28s 冷却、主城朝敌 7.8m 补塔
- `_maybe_plan_outer_ring`（:2639）、`_plan_wall_ring/_plan_castle_ring/_plan_terrain_ring`：按主城等级与地形规划圈数，失败 20s 重试

### 2.8 城墙施工顺序（AIWallPlanner）

`AIWallPlanner.tick`（stage 12）**不改墙线**，只调整 AIDefense 生成的 `wall_positions` 施工顺序与重试；落地仍走 AIDefense 的 `_build_defense_step` → `BuildPort.build`。

### 2.9 修理

`_tick_building_repair`（AI.gd:1914）：扫描 2.5s、同时 ≤2 个工程、每轮最多开工 1 个、开局 60s 不修、损伤 <10% 不修。

---

## 3. 升级

### 3.1 唯一漏斗 `upgrade_building(building_id)`（AI.gd:1892，已核实）

1. 遍历己方该类建筑，`health > 0`
2. `entity.can_upgrade()`：**满级的跳过，继续找下一座**（修复过"第一座满级导致同类永不升级"）
3. 升时代预留不满足 → 继续找下一座
4. `entity.perform_upgrade(battle)` 成功 → 记日志并 return
5. 全都失败 → `log_ai_failed_command("升级", "资源不足或已满级")`

**不检查**：是否有农民/视野/敌军（升级由建筑自己扣费开工）。

最终落地：`Building.perform_upgrade`（Building.gd:1150）——扣费、`upgrade_timer`、同类互斥 `_other_same_type_is_upgrading`。

### 3.2 资源可用性 `can_afford_upgrade`（AI.gd:1363）

1. 存在同类建筑且 `can_upgrade()`
2. **非主城建筑**：`upgrade_level < castle.upgrade_level`（不能超过主城等级）
3. 资源逐项够
4. 升时代预留
5. 投石机预留
6. 重装科技预留（除 29 和 20）

### 3.3 升级优先级

**主城节奏升级**（AI.gd:2471-2479，已核实）：`_castle_rush_done[3]` 一次性标记，3/6/10 分钟分别尝试把主城升到 3/4/5 级，成功即标记该档完成（失败下轮再试，因为标记只在成功后置位）。

**`_priority_upgrade`**（AI.gd:5096，已核实）：

| 顺序 | 条件 | 动作 |
|---|---|---|
| 1 | `_boom_tech_needed()`（<480s 且陆军 <20）+ `_boom_tech_upgrade()` | 主城→3，再兵营 2→3 |
| 2 | `_ensure_heavy_siege_tech()` | 29 推到 4 级（解锁 59）；**城堡等级 ≤29 等级时先升主城**；升 29 走 `entity.perform_upgrade` **绕过 can_afford_upgrade** |
| 3 | `_trebuchet_reserve_active()` | 暂停普通消费 |
| 4 | `_early_barracks_needed()`（≥15s 且无兵营） | 不许升级抢资源 |
| 5 | [21,23,24,29,54] 等级 <4 | 先升主城满足等级差，再升该建筑 |

**通用升级循环 `_process_line_upgrade`**（AI.gd:5121）：按 `wanted_buildings = [20,21,29,23,42,54,24,52,53]`（AI.gd:52）顺序，`_should_build_or_upgrade` + `can_afford_upgrade` → `upgrade_building`。

`_should_build_or_upgrade`（AI.gd:3810）关键否决：
- 箭塔 25 已有 5 座 → 否决
- 主城 20 在重装科技攒钱期 → 否决
- 重装厂 29 已 4 级且投石机还没造 → 先不升 5 级
- 数量为 0 时视为"该建"

**泄压升级 `_upgrade_any_affordable_building`**（AI.gd:5421）：资源溢出时把所有可升级建筑升一遍；仓库 22 只在溢出时升；缺兵营时跳过主城。

### 3.4 升时代（科研模式）

- `_try_start_age_upgrade`（AI.gd:2344）：`age_build` 30s；科研模式、无进行中研究、age<3、`can_research_age(peer, team).ok` → `research_start_age`
- 条件建筑兜底 `_ensure_age_upgrade_buildings`（:547）→ `_ensure_age1/2/3_required_buildings`（:567/:595/:624）→ `_try_build_age_requirement`（:690）：
  - 只统计**已完成**建筑（`build_timer <= 0`）
  - 已有地基 → `_ensure_age_pending_builders`（:680）补派农民后返回
  - `_ai_can_build` + `can_afford_building` + 位置（41 瞭望塔走 `AIDefense.find_watchtower_build_position`，受 `WATCHTOWER_CAP=6` 限制）
- 攒钱预留 `_compute_research_age_reserve`（:2316）：
  - 仅科研模式；age ≥3 不预留
  - `can_research_age` 为 ok，**或**错误恰为"资源不足"才预留（缺人口/建筑不囤钱）
  - 防守时仍攒，只有主城血量 <30% 才放弃
  - 预留额 = `TechTreeData.get_age(target).cost`

### 3.5 防御升级 `_manage_defense_upgrades`（AIDefense.gd:3007）

- 节拍 `defense_upgrade` 9s，首轮延迟 ≈4 个间隔
- 威胁 0 且时间 <240s → 直接返回
- 只升箭塔 25 / 炮塔 26；要求 `upgrade_level < castle.upgrade_level`、血量 >45%、`_can_spend(cost, 0.2/0.42)` → `entity.perform_upgrade`（子代理复核）

### 3.6 其它升级出口

- `AIDefense._manage_early_defense`（:482）：城堡 <2、`threat_level ≥1`、`can_upgrade` → `_build_port.upgrade(20)`
- `AIWaterCrossing`（:1674 一带）：过河前 `_ports.build.upgrade(20)`（子代理复核）

---

## 4. 生产

### 4.1 唯一漏斗 `produce_unit(unit_id, trace_rule)`（AI.gd:1387，已核实）

| # | 检查 | 位置 | 拒绝码 | 面板文案 |
|---|---|---|---|---|
| 1 | `target_type > 0` 的军事单位，单兵种 ≥`MAX_MILITARY_PER_TYPE=10`（含队列） | :1390 | `type_cap` | 已达单兵种上限10 |
| 2 | 科研模式 `is_unit_unlocked` | :1444 | `locked` | 兵种/建筑未解锁 |
| 3 | `can_afford`（含三类预留）；裸资源不够 → `no_cost`，被预留 → `reserved` | :1448 | `no_cost`/`reserved` | 资源不足 / 被升级（科技）预留 |
| 4 | 贸易车 33 ≥2 台 | :1452 | `cap` | （资源不足或条件不满足） |
| 5 | 贸易车数 ≥ 商人数 | :1455 | `no_merchant` | 没有商人可跟 |
| 6 | 遍历己方**已完工**建筑 `try_produce`，**只排 1 个** | :1460 | `no_queue` | 没有可用生产队列 |

- 成功：累计军费 `_econ_metric_military_spent` + `log_ai_command`
- 追踪：`AITraceScript.command("recruit","produce_unit",{unit, rule})` → `result(seq, ok, reason)`（五跳中的端口与结果两跳）
- 失败文案映射：`_produce_reject_text`（:1410）只覆盖 `type_cap/locked/no_food/population/no_queue`，其它显示"资源不足：<code>"

### 4.2 人口闸门

人口上限公式（RTSBattleManager.gd:1594-1611，已核实）：`20 × 已完成主城 + 10 × 已完成民居 + 国家加成 + 科研加成`，只统计 `health>0 且 build_timer<=0` 的 `pop_buildings`。

- `_can_train_unit()`（:382）：`battle.can_train_unit(team)` 或在线 `can_player_train(peer)` / `can_train_for(peer)`
- `_can_train_unit_with_queue()`（:400）：`current_pop + 全建筑队列总数 < max_pop`（`_queued_unit_count` :393）
- 多数入口用 `with_queue`；**船只、商人/官员/僧侣、59、突袭特色兵、legacy 农民只用 `_can_train_unit`**（子代理复核）

### 4.3 生产入口全表

| 入口（位置） | 触发条件 | 兵种 | 目标 |
|---|---|---|---|
| `AIWorkerDirector._try_train_worker`（AIWorkerDirector.gd:120） | total（存活+队列）< 目标 15（发展期）/8；< floor 4/6/8 时无视食物/满仓保底；冷却 1.5s；`can_afford(10)`、非食物紧急、采集未满、人口未满 | 农民 10 | 8 / 15（phase≥1） |
| `AI._state_production`（:2419） | PRODUCTION 阶段、`production_step==0`、WorkerDirector 为空 | 农民 10 | `desired_worker_count`（8，发展期 15） |
| `AI._state_production`（:2446） | `production_step==1`、有船坞、14 <3 | 渔船 14 | 3 |
| `AI._legacy_allocate_workers`（:3447） | 每 3s、workers < desired、非食物紧急 | 农民 10 | desired |
| `_process_line_military`（:5551） | 每轮决策（PRODUCTION/DEVELOPMENT/ASSAULT 都调） | 见 §4.4 | — |
| `_train_overflow_units`（:5375） | `_resource_overflow()` + 可训练 | 克制优先级列表 | `_effective_army_target`；批量 2（快速 3） |
| `_try_produce_emergency_defender`（:5544） | `_emergency_army_stalled()`：有兵营、军队 <10、资源压力 ≥0.75、队列未满 | 11→12→35→15 取首个可产可付 | 1 个即止 |
| `_try_produce_trebuchet`（:1293） | 59 已解锁（29 号厂 4 级）、`count(59) < 1`、可训练、`can_afford(59)` | 59 | 1 |
| `_try_produce_scout`（:5483） | 时间 ≥60s、冷却 15s、`count(19) <1`、`_can_produce_unit`、可训练（含队列）、资源够；**失败也设冷却** | 侦察 19 | 1 |
| `_try_produce_merchants_or_officials`（:5443） | 集市 52 完工且等级 ≥{51:1, 44:3, 45:4, 43:5}；书院 42 >0 时按等级产官员；需 `is_unit_unlocked`、`count<1`、`_official_has_slot` | 43/44/45/51、46-50 | 每种 1 |
| `_try_produce_monks`（:5476） | 修道院 54 >0、每种 <2、可付可训（**未查 is_unit_unlocked**） | 55/56/57 | 每种 ≤2 |
| `execute_raid`（:4404） | 突袭战术 | 国家特色兵 | 补到 `RAID_MIN_SPECIAL_TROOPS=3`，最多试 10 次 |
| `_process_line_5`（:6012） | 船坞完工；军事水域；每坞 <2 且全局 <`_effective_army_target` | 战船 13 / 炮艇 39 | ≤ 军队目标 |
| `_process_line_5`（:6048） | 每坞渔船配额（默认 1，投石机未解锁且油 <400 时 2）；**`sy.try_produce(14)` 绕过漏斗** | 渔船 14 | 每坞 1~2 |
| `AIWaterCrossing._ensure_transport_fleet`（:1682） | 两岸陆路不通、非防守、STATE_IDLE、专用运输船坞 Lv≥3；波次目标 4+step ≤8 | 运载船 9 | 按波次 |
| `AIWaterCrossing._ensure_escort_ships`（:1712） | 同上 | 护航 13/39/40 | 按波次 |

### 4.4 目标数量算法

- 基线 `target_army_count = 7`（AI.gd:54）
- `_effective_army_target()`（:453）：
  - 人口空余 >2 且（≥120s 或资源压力 ≥0.60）→ `target + min(free-2, 10；快速模式 24)`
  - 资源溢出 → `target + 4`；临界溢出再 +4；且不低于人口上限 50%
- `_field_army_target_for(u_id)`（:491）：陆军战斗单位 `max(有效目标, ceil(50 / 可产兵种数))`
- 单兵种硬上限 10（含队列）
- `_process_line_military` 每轮一般补 1 个，`_resource_critical` 时 2 个（:5571）

### 4.5 攒钱 / 预留（会阻断普通生产与建造）

| 模式 | 触发 | 效果 | 位置 |
|---|---|---|---|
| 升时代预留 | 科研模式、可升或只差资源、主城血量 ≥30% | 支付后仍要能付时代成本 | AI.gd:2316、1857、1355 |
| 投石机预留 | 59 已解锁未造满、不防守、可训练；>90s 自动放弃 | 其他消费须保证仍能买 59 | :1225、1357 |
| 重装科技预留 | 29 未到 4 级、需升主城/厂；>180s 放弃 | 除 29/20 外都要留科技钱 | :1308、1359 |

三层预留会**叠加**：`can_afford_building/upgrade` 依次检查；`_process_line_1`/`_process_line_upgrade` 在投石机预留期直接 return。

### 4.6 泄压（满载主动花钱）

- 触发 `_resource_overflow()`：高水位 ≥10s 且最高资源比 ≥阈值（默认 0.85，快速模式 -0.10，夹在 0.70~0.90）
- `_resource_critical()` ≥0.97 → 批量排兵
- 顺序（`_relieve_resource_pressure`，:5339）：补民居（+4）→ 多排兵（+4）→ 任意建筑升级 → 首圈墙优先（`AIDefense.first_ring_needs_priority`）→ 仓库就近（`consider_warehouse_near_farmer`）

---

## 5. 常量总表

| 常量 | 值 | 位置 | 用途 |
|---|---|---|---|
| `HOUSE_TARGET_MAX` | 8 | AI.gd:67 | 民居基准 |
| `HOUSE_BUILD_LEAD_MINUTES` | 1 | :68 | 提前一分钟造房 |
| `CAMPAIGN_AI_BUILDING_CAP` | 50 | :70 | 战役 AI 建筑上限 |
| `RESOURCE_PRESSURE_RATIO` | 0.85 | :85 | 泄压阈值 |
| `RESOURCE_PRESSURE_GRACE` | 10.0s | :86 | 高水位持续 |
| `RESOURCE_CRITICAL_RATIO` | 0.97 | :87 | 临界泄压 |
| `RESOURCE_PRESSURE_EXTRA_ARMY/HOUSES` | 4 / 4 | :88/:89 | 泄压加兵/加房 |
| `RESOURCE_PRESSURE_TRAIN_BURST` | 2 | :90 | 批量排兵 |
| `MILITARY_PRODUCER_TARGETS` | {21:3, 24:2, 29:1} | :199 | 生产建筑目标 |
| `TREBUCHET_TARGET_COUNT` | 1 | :202 | 投石机 |
| `TREBUCHET_SAVE_TIMEOUT` | 90s | :203 | 攒钱放弃 |
| `HEAVY_SIEGE_TECH_SAVE_TIMEOUT` | 180s | :204 | 科技攒钱放弃 |
| `WALL_BUILD_CAP_AI` | 420 | :230 | AI 城墙上限 |
| `WALL_COUNT_MAX` | 160 | :227 | 墙顶炮台上限 |
| `WALL_STEP` | 1.5 | :232 | 墙段中心距 |
| `MAX_MILITARY_PER_TYPE` | 10 | :1385 | 单兵种上限 |
| `TARGET_FIELD_ARMY_TOTAL` | 50 | :57 | 野战军总目标 |
| `BUILD_ENEMY_ARMY_SAFE_RADIUS` | 10.0 | :295 | 建造禁敌半径 |
| `RETASK_IDLE_INTERVAL` | 2.0 | :238 | 闲兵补派 |
| `AGE_BUILDING_CHECK_INTERVAL` | 30.0 | :355 | 升时代检查 |
| `DEFENSE_CHECK_INTERVAL` | 120.0 | :96 | AI 侧缺口节拍 |
| `DEFENSE_GAP_INTERVAL` | 25.0 | AIDefense.gd:41 | 防御侧缺口节拍 |
| `DEFENSE_BUILD_STEP_INTERVAL` | 0.25 | AIDefense.gd:44 | 防御施工步进 |
| `DEFENSE_BUILD_MAX_PER_TICK` | 3 | AIDefense.gd:42 | 每 tick 最多 |
| `MIN_TOWERS` | 6 | AIDefense.gd:64 | 保底塔数 |
| `WALL_BUILD_CAP` | 420 | AIDefense.gd:80 | 防御侧墙上限 |
| `WATCHTOWER_CAP` | 6 | AIDefense.gd:116 | 瞭望塔上限 |
| `DEFENSE_UPGRADE_INTERVAL` | 9.0 | AIDefense.gd:47 | 防御升级节拍 |
| `OUTPOST_INTERVAL` | 24.0 | AIDefense.gd:85 | 外塔节拍 |
| `WAREHOUSE_MAX_COUNT` | 5 | AI.gd:194 | 仓库上限 |
| `SCOUT_START_DELAY` | 60.0 | :160 | 侦察兵最早时间 |
| `RAID_MIN_SPECIAL_TROOPS` | 3 | :218 | 突袭特色兵 |
| `REPAIR_*` | 2.5s/2/1/60s/0.10 | :328-332 | 修理参数 |
| `LAND_REACH_TTL` | 20.0 | :2519 | 陆地可达缓存 |
| 在建并行上限 | 3（<300s）/4 | :1739 | 同时施工 |
| 其它建筑上限 | 10 | :1775 | 硬编码 |
| HELL 建造/升级速度 | ×1.2 | Building.gd:74/1170/1198/1372 | 难度加成 |

---

## 6. 失败处理与可观测性

| 机制 | 位置 | 说明 |
|---|---|---|
| 建造失败退避 | AI.gd:1722-1726 | `_last_build_reject_by_id[id]` + 3s 冷却 |
| 生产拒绝码 | :1410 | `type_cap/locked/no_cost/reserved/cap/no_merchant/no_queue` |
| 失败指令面板 | `battle.log_ai_failed_command`（:1420） | 玩家能看到"为什么没做" |
| 指令日志 | `battle.log_ai_command`（:1424） | 成功也记 |
| 追踪五跳 | [core/AITrace.gd](core/AITrace.gd) | `--trace` 输出 JSONL：意图→规则→端口→落地→结果 |
| 阶段耗时 | [core/AITickPipeline.gd](core/AITickPipeline.gd) | 每阶段 µs、`slowest()` |
| 防御队列 | AIDefense.gd:155 `_defense_queue` | 每项含 id/pos/priority/tries |

---

## 7. 口径不一致 / 风险点

### 已核实

1. **资源扣了但建筑没落地不退款**：`_build_building_impl` 在 :1863 扣费、:1877 `spawn_entity`，若返回 null 只释放农民（:1888-1890），已扣资源不回滚。
2. **`_force_house_builder` 是假门面**（AI.gd:5829 一带）：只要 `_worker_director != null` 就 `return true`，调用方误以为"有工人"，真实失败推到 `acquire_builder`。
3. **`can_build` 失败 break 整条防线队列**（AIDefense.gd:2861-2862）：若队列前面是尚未解锁的 26 号炮塔（需城堡 2 级），后面的墙本轮全部停建。
4. **两处缺口节拍不一致**：AI 侧 `DEFENSE_CHECK_INTERVAL=120s`（`defense_gap`），AIDefense 内部 `_defense_check_timer` 用 25s，两条补缺口路径并存。
5. **命名误导**：`_state_production` 里渔船(14) 的规则名写成 `"military.opening_infantry"`（AI.gd:2446）。
6. **建筑数量上限硬编码 10** 与 `MILITARY_PRODUCER_TARGETS`（21:3/24:2/29:1）是两套口径，实际受目标数先约束。
7. **在建并行上限与难度无关**，但 HELL 决策更频繁（1.0s）且建筑速度 ×1.2，实际铺开更快。
8. **`_defense_check_timer` 在 `_manage_early_defense` 与后期路径各递减一次**，但两条路径互斥（前者 `_wall_ring_target<=0` 时 return 分支），**不是双重递减**（此前文档记录失准）。

### 已核实（第二轮交叉检查补充）

18. **`upgrade_cycle`(20s) 与 `defense_gap`(120s) 是空转定时器**：消费者函数在 AI.gd 里只有定义、无调用点；真正补防线缺口的是 AIDefense 自己的 25s 计时器。
19. **AIConfig 阈值不生效**（见 §1.3）。
20. **`TARGET_FIELD_ARMY_TOTAL=50` 与单兵种上限 10 会顶死**：4 种兵时目标 `ceil(50/4)=13 > 10`，实际永远补不到，多出来的目标数被上限吃掉。
21. **三层储备的判定顺序不一致**：`can_afford`（单位）命中投石机储备后直接 return（AI.gd:1343），不再看重装科技储备；`can_afford_upgrade` 的顺序相反（:1377-1380）。同一份资源在"造兵"和"升级"下可用性可能不同。
22. **石头有三套水位**：泄压 0.85（AI.gd:85）、升墙 0.80（:5261）、分队友 0.95（:5138，且要求 `ai_mode>=2`）。
23. **角色枚举三套并存**：`AI.UnitRole`（AI.gd:5641）、`AIDefense` 的 `ROLE_HOME_GUARD=4 / ROLE_RESOURCE_GUARD=5`（AIDefense.gd:234-235）、农民 `ROLE_*`（AIWorkerDirector.gd:8-15）；前两者靠数值对齐，枚举插入新项就会静默错位。
24. **民居人口粒度**：`near_cap` 用 `current ≥ max-2`（AI.gd:505），但每座民居 +10 人口——1 座民居时 8/10 就开始继续堆房，早期木材被民居吃掉而不是兵营。

### 子代理复核（未逐行验证）

9. `AI.gd` 中 `build_defense_line` / `check_defense_line` / `upgrade_defense_to_max` 等旧防线函数疑似**无调用点**（与 AIDefense 同名逻辑并存，门槛不同，易改错文件）；`rebuild_defense_line` 有一个内部调用。
10. `_ensure_heavy_siege_tech`（:1308）升 29 时直接 `entity.perform_upgrade`，**绕过 `can_afford_upgrade`**（我已在 :1329 看到该直调，确认绕过成立）。
11. `produce_unit` 无建筑白名单：任何带 `production_list` 的完工建筑都可能接单；`_can_produce_unit`（:2053）只认"列表里有"，不看等级解锁。
12. `sy.try_produce(14/9/13)` 绕过漏斗：不记 trace、不受单兵种上限、不受预留约束。
13. `_can_train_unit_with_queue` 把"全建筑队列总数"计入人口，跨建筑可能重复计数（偏保守，不会超编）。
14. `GameEntity.try_produce` 本身不校验人口，只有 AI 侧校验。
15. `MAX_MILITARY_PER_TYPE=10` 与 `ceil(50/兵种数)` 在 5 种兵时正好都是 10，兵种更多时总数上不去。
16. 僧侣 55/56/57 未查 `is_unit_unlocked`；若训练营不允许，AI 会反复重试。
17. `_process_line_5` 每个船坞都补到 2 艘，多船坞叠加可能突破总目标。

---

## 附：查代码最短路径

| 想知道 | 看哪里 |
|---|---|
| 为什么没建 | `_last_build_reject_by_id[id]`（失败指令面板） |
| 为什么没生产 | `_last_produce_reject` + `_produce_reject_text` |
| 谁下的令 | `battle.log_ai_command` / `AITrace` 的 `rule` 字段 |
| 决策哪段慢 | `AITickPipeline.format_stages()` / `slowest()` |
| 防御为什么不建 | `_defense_queue`（tries）、`_defense_retry_at`、`_can_spend_building`、`has_available_builder` |

---

## 11. 代码结构：三块逻辑已改为「门槛链」（v4.3.0）

原来的漏斗是一个几百行的函数，所有判断按 `if` 顺序堆在函数体里；现在拆成**一张有序门槛表 + 每道门一个函数**，改顺序只改数组，报错原因就是函数返回值。

### 11.1 建造：`_build_building_impl`（AI.gd:1790）

```gdscript
func _build_building_impl(building_id, pos, facing) -> bool:
	if building_id == 8: return build_ladder(pos)          # 梯子独立流程
	var cfg = EntityDatabase.get_config(building_id)
	if not cfg: return false
	var c = {"id", "pos", "facing", "cfg", "cost", "builder"}
	var reason: String = _run_build_gates(c)               # ← 顺序由 BUILD_GATE_ORDER 决定
	if reason != "":
		if reason != GATE_SILENT: _last_build_reject = reason
		return false
	return _commit_build(c)                                 # 扣费 + spawn + 绑定农民
```

`BUILD_GATE_ORDER`（AI.gd:1817 一带）：

| 序 | 门槛名 | 函数 | 失败原因 |
|---|---|---|---|
| 1 | `parallel` | `_build_gate_parallel` | 在建建筑已达上限，先完成现有 |
| 2 | `unlock` | `_build_gate_unlock` | 建筑未解锁 |
| 3 | `campaign_cap` | `_build_gate_campaign_cap` | 战役建筑数量已达上限 |
| 4 | `bridge_wood` | `_build_gate_bridge_wood` | 木材被桥预留 |
| 5 | `count_cap` | `_build_gate_count_cap` | 建筑数量已达上限 |
| 6 | `enemy_near` | `_build_gate_enemy_near` | 建造点附近有敌军 |
| 7 | `vision` | `_build_gate_vision` / `_build_gate_bridge_vision` | 建造点不在视野内 / 桥建造点不在视野·规划内 |
| 8 | `placement` | `_build_gate_placement` | 没有合法建造位置 |
| 9 | `builder` | `_build_gate_builder` | 已排队等待建筑农民 / 没有可用建造农民 |
| 10 | `path` | `_build_gate_path` | 静默失败（已规划桥） |
| 11 | `cost` | `_build_gate_cost` | 资源不足：<缺项> |
| 12 | `reserve` | `_build_gate_reserve` | 资源被升级/科技预留 |
| 13 | `deduct` | `_build_gate_deduct` | 资源不足 |

约定：
- 门槛函数只做判断与必要的副作用（占用/释放农民），返回**失败原因字符串**，空串表示通过；
- 失败路径统一走 `_release_build_builder(c, why)` 归还农民，不再各处手写 `release_builder`；
- 真正落地集中在 `_commit_build`，只有走到这里才会 `_deduct_resources` + `spawn_entity`；
- `GATE_SILENT` 用于"故意静默失败"（例如没有陆路已改规划桥），外层不覆盖具体原因。

### 11.2 生产：`_produce_unit_impl`（AI.gd:1442）

```gdscript
var reason: String = _run_produce_gates(unit_id, cfg)   # PRODUCE_GATE_ORDER
if reason != "": _last_produce_reject = reason; return false
return _enqueue_production(unit_id)                      # 只排 1 个，失败才 no_queue
```

| 序 | 门槛名 | 拒绝码 |
|---|---|---|
| 1 | `unlock` | `locked` |
| 2 | `cost` | `no_cost` / `reserved` |
| 3 | `cart_cap` | `cap` |
| 4 | `merchant` | `no_merchant` |

`type_cap`（单兵种上限 10）保留在 `produce_unit` 外层，因为它要在追踪 `AITrace.command` 之前就拦掉，避免刷无效追踪。

### 11.3 升级：`upgrade_building`（AI.gd:2034）

拆成「选目标 → 落地」两步：
- `_find_upgrade_target(building_id)`：遍历己方同类建筑，跳过满级、跳过被升时代预留挡住的，返回第一座可升级的；
- `_commit_upgrade(entity, building_id)`：`perform_upgrade` 成功后记指令日志；
- 找不到目标才记失败"资源不足或已满级"。

### 11.4 这次改动的验证

- Godot 头无脚本错误：4 分钟 3v3 NORMAL fast（seed 777，time-scale 16）→ `front 82.6% / idle 5.4% / engage 44.6%`，`SCRIPT ERROR = 0`；
- 改动前同配置基线：`front 84.9% / idle 5.7% / engage 40.6%`（差异在单局噪声范围内）；
- 架构门禁 `tools/ai_check_gate.ps1`：R1=R2=R3=R4=0 通过。

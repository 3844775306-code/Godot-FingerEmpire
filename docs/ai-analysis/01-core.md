## 1. 总览：AIController 的定位与规模

- `class_name AIController` / `extends Node`（AI.gd:3-4），每个 AI 玩家一个实例，挂在战斗管理器（battle）之下，通过 `@onready var battle = get_parent()` 反向引用父节点（AI.gd:18）。文件实际 **6179 行**（任务书写的 6166 略有偏差）。
- 单文件承担了「AI 全部决策」：经济/建造/生产/军事指挥/防线/海军/外交/调试面板。真正的算法细节被外移到 5 个子模块脚本，主类只做调度与状态持有：`AIDefense`、`AIWaterCrossing`、`AIWallPlanner`、`AILadderSiege`、`AIWorkerDirector`（AI.gd:9-13）。
- 双模式兼容：`my_peer_id != -1` 走在线/多人（读 `OnlineBattleManager` 的 per-player 资源表），`my_peer_id == -1` 走单机「敌方 AI」（读 `battle.enemy_resources`）。这一分歧被 4 个包装函数收敛：`_get_resources/_get_limits/_get_population/_can_train_unit`（AI.gd:286-316），是理解全文的第一把钥匙。

## 2. 类结构：常量与成员分组

### 2.1 顶层枚举

- `enum Phase { PRODUCTION, DEVELOPMENT, ASSAULT }`（AI.gd:15）：三阶段主状态机。
- `enum LateTactic { NONE, HARASS, OVERWHELM, RAID, DEFEND }`（AI.gd:16）：后期战术模式，与 Phase 正交（DEVELOPMENT/ASSAULT 里都会 `update_tactic`）。
- `enum UnitRole`（AI.gd:4878）：15 种部队角色，供 Director 账本使用，是全文第二套「状态」体系。

### 2.2 常量分区（按注释分隔线可读）

| 区块 | 代表常量 | 行号 |
|---|---|---|
| decide 分帧预算 | `DECIDE_BUDGET_USEC=7000`、`DECIDE_LAST_STEP=14` | 27-28 |
| 兵种/建筑目标 | `wanted_buildings`、`wanted_units`、`TARGET_FIELD_ARMY_TOTAL=50`、`SUPPORT_UNIT_IDS` | 41-52 |
| 民居/建筑上限 | `HOUSE_TARGET_MAX=8`、`CAMPAIGN_AI_BUILDING_CAP=50` | 55-58 |
| 资源压力 | `RESOURCE_PRESSURE_RATIO=.85`、`RESOURCE_CRITICAL_RATIO=.97`、`RESOURCE_PRESSURE_TRAIN_BURST=2` | 74-79 |
| 侦察 | `SCOUT_ID=19`、`SCOUT_START_DELAY=60`、`SCOUT_RETARGET_SEC=14` | 120-133 |
| 外交 | `DIPLO_DECIDE_INTERVAL=12`、`PROPOSE_WAIT_MAX=45`、`ACCEPT_VALUE_MIN=.4`、`TOP_DOMINATE_RATIO=.8` | 2481-2491 |
| 防线/守墙 | `WALL_DEPLOY_INTERVAL=10`、`WALL_BUILD_CAP_AI=420`、`WALL_GUARD_*_META` | 185-208 |
| 修理 | `REPAIR_SCAN_INTERVAL=2.5`、`REPAIR_MAX_CONCURRENT=2`、`REPAIR_WEIGHT` | 255-275 |
| Director | `DIRECTOR_INTERVAL=0.5`、`DIRECTOR_FIELD_LEASE=30`、`DIRECTOR_STANDBY_LEASE=25` | 4880-4885 |
| 面板 | `PANEL_WIDTH/HEIGHT`、`PANEL_REFRESH_INTERVAL_OPEN=1.0` | 5872-5876 |

### 2.3 关键成员状态

- 节奏：`think_interval`（难度决定）、`_decide_cost_scale`（自适应倍率）、`_decide_cursor/_decide_running/_decide_step_usec`（分帧游标与热点计时）（AI.gd:22-33）。
- 经济：`desired_worker_count=8`、`_resource_pressure_time`、`_last_spend_block`（泄压阻塞原因诊断）、`_ai_income_rate`（10 秒窗口收入估计）（AI.gd:60-64、105-109）。
- 模块句柄全部惰性/`_ready` 创建：`_defense/_wall_planner/_water_crossing/_ladder_siege/_worker_director`（AI.gd:88-92）。
- 战术：`current_tactic`、`_harass_ids`、`_harass_until`、`last_tactic_time`（AI.gd:93-101）。
- 部队账本：`_roles: Dictionary`（instance_id → {role, since, until}）（AI.gd:4887）。
- 外交：`_diplo_propose_target/_diplo_last_propose_time/_diplo_propose_history`（AI.gd:140-145）。
- 调试：`debug_panel` 及其 20+ 个控件引用（AI.gd:5817-5867）。

## 3. 生命周期与驱动

### 3.1 `_ready()`（AI.gd:1822）

1. `process_mode = PAUSABLE`：battle 是 `ALWAYS`，AI 必须显式可暂停，否则暂停时仍出兵（AI.gd:1824-1825）。
2. `_add_nation_special_unit()`：把所选国家的特色兵种追加进 `wanted_units`（AI.gd:653-666）。
3. 非移动端才 `_create_debug_panel()`（`InputSource.use_mobile_ui()` 判断，覆盖 Web 移动端）（AI.gd:1832）。
4. 依次 `new()` 4 个模块；`_worker_director` 额外 `setup(self)`（AI.gd:1834-1838）。
5. 注意：`_wall_planner` **不在** `_ready` 创建，而是在 decide step 12 懒加载（AI.gd:2362-2364）。

### 3.2 双轨 tick

- `_process` 只在 `not GameSettings.deterministic_sim` 时驱动，`_physics_process` 反之（AI.gd:1849-1857）。二者都调用 `_ai_simulation_tick(delta)`（AI.gd:1859），保证确定性模拟下 AI 跑在物理帧上。
- `_ai_simulation_tick` 是全文件唯一的常驻循环，职责：难度初始化、收入采样、decide 触发/推进、以及一批固定节流器的独立调度（AI.gd:1859-1978）。

### 3.3 首帧初始化与相位错峰

- 难度 → `think_interval`：EASY 2.0 / NORMAL 1.75 / HARD 1.5 / HELL 1.0；在线模式按红/蓝 AI 难度分别取（AI.gd:1863-1871）。
- 用 `seed_id = my_peer_id 或 my_team` 计算 `phase ∈ [0,1)`，把 `timer/worker_allocate_timer/_naval_patrol_timer/_repair_scan_timer/_tribute_to_human_timer` 全部错开初始化（AI.gd:1872-1880）。这是多 AI 同帧不齐步卡顿的关键手段。
- 收入估计：每 tick 用「快照差值只累加增量」的方式统计（避免支出把增量算负），每 10 秒折算成 `_ai_income_rate`（AI.gd:1883-1893）。

### 3.4 独立节流器一览（与 decide 解耦）

| 逻辑 | 间隔 | 行号 |
|---|---|---|
| `allocate_workers()` | 3.0s × late_scale | 1932-1935 |
| WorkerDirector 只读账本 tick | 每帧 | 1937-1938 |
| `_patrol_navy_around_water`（≥DEVELOPMENT） | 15s × late_scale | 1939-1943 |
| `_retarget_attacked_siege_units` | 1s | 1945-1948 |
| `_tick_building_repair` | 2.5s | 1951-1954 |
| `_spend_surplus_stone_on_walls`+`_share_surplus_stone_with_ally` | 5s | 1957-1960 |
| `_tribute_to_human_teammate` | 20s | 1962-1966 |
| `update_debug_label`（debug build 且面板存在） | 1s/5s | 1969-1974 |
| `_tick_director` | 0.5s | 1978 |

## 4. 决策调度：14 阶段分帧（核心机制）

### 4.1 为什么要拆

类注释直接说明：整段 decide 在 600+ 实体时实测 200~500ms，是玩家感知的「隔几秒一顿」（AI.gd:24-26）。方案是把十几个 O(实体数) 阶段拆开，每帧只跑固定预算。

### 4.2 四段式接口

- `decide(delta)`：兼容入口，一次性跑完 step 0..14（AI.gd:2226-2230）。**已无外部调用点**（全项目 grep 仅定义处），属于调试/回滚路径。
- `_begin_decide(interval,d)`：置 running、cursor=0、记录起始 usec、重置 `_decide_step_usec`（AI.gd:2232-2240）。
- `_pump_decide()`：单帧 while 循环推进 step，累计各步耗时；非确定性模拟下超 `DECIDE_BUDGET_USEC=7000` 即 break；跑完调 `_finish_decide`（AI.gd:2244-2254）。
- `_finish_decide()`：重置状态、`timer = _decide_interval * _decide_cost_scale`，按整轮耗时做倍率调整，>80ms 时写 `user://ai_decide.log` 分步剖析（AI.gd:2256-2292）。

### 4.3 自适应倍率 `_decide_cost_scale`

>250ms ×1.5（上限 8）；>120ms ×1.35（上限 6）；>60ms ×1.3（上限 5）；<25ms ×0.97（下限 1.0）（AI.gd:2265-2272）。即「慢就降频、快就缓慢恢复」，无需手调配置。

### 4.4 15 个 step（0–14）的职责（AI.gd:2294-2377）

| step | 内容 |
|---|---|
| 0 | 刷新资源上限/人口（在线走 `update_player_*`，单机走 `update_resource_limits/update_population_limits`）（2299-2304） |
| 1 | `clear_invalid_targets()` 清理悬空目标（2306） |
| 2 | `_refresh_visibility()` 重建可见敌军缓存（2308；实现见 831） |
| 3 | `_process_scout_recon()` 侦察探图（2310；实现 1034） |
| 4 | `_refresh_primary_enemy()` 解析 FFA 主敌（2312） |
| 5 | 资源压力计时 + 民居/兵营配额兜底（2314-2316） |
| 6 | 每 30s 检查升时代建筑、并尝试直接开升（2320-2324） |
| 7 | `_relieve_resource_pressure()` + `_diplo_decide()`（2326-2328） |
| 8 | `_defense.tick()`（2329-2332） |
| 9 | 守墙 `_deploy_ranged_units_to_walls`（10s）→ 塔内驻军 `_ai_garrison_soldiers`（4s）（2337-2347）。顺序被注释强调：先守墙再驻军，否则新兵会被集结/主攻先抢走（2334-2336、2342-2344） |
| 10 | 三阶段分派 `_state_production/_state_development/_state_assault`（2348-2352） |
| 11 | DEVELOPMENT→ASSAULT 判定：`count_field_military >= 30`（2355-2360） |
| 12 | `_wall_planner.tick()`（懒创建，2362-2365） |
| 13 | `_retask_idle_front_units()` 前线闲兵补派（2s）（2368-2372） |
| 14 | `_water_crossing.tick(_decide_interval)`——传的是「决策轮次间隔」而非帧 delta（2374-2377） |

### 4.5 多 AI 互斥与二次降频

- 触发 decide 前先算实体规模倍率：>1000 ×12、>850 ×9、>700 ×6、>550 ×5、>450 ×4.2、>360 ×3.2、>260 ×2.2、>180 ×1.4（AI.gd:1903-1918）。
- `battle.acquire_ai_decide_slot(my_peer_id)` 抢占本帧决策权，失败则 `timer=0.1` 顺延（AI.gd:1919-1922）。这是「帧级令牌」而非锁，避免多个 AI 同帧跑 decide。

## 5. 三阶段状态机

- 阶段推进条件：`_state_setup` 校验主城存在否则 `queue_free()`（AI.gd:2100-2104）；PRODUCTION 内按 `production_step` 0→1，step1 结束时若农民已满或 `game_time>=120` 则转 DEVELOPMENT（AI.gd:2148-2149）；DEVELOPMENT 由 step 11 的野战军阈值（30）转 ASSAULT（AI.gd:2355-2360）。ASSAULT **不会回退**。
- `_state_production`（2107-2156）：先补农民（优先 WorkerDirector.ensure_worker_count，退化才直接 produce）→ 升主城 → 船坞/渔船/仓库 → `_process_line_military`；被压家时额外跑三线（2152-2155）。
- `_state_development`（2158-2202）：城堡 rush（3/6/10 分钟 → Lv3/4/5，`_castle_rush_done` 一次性标记，2158-2167）→ 防守时先军后建 → 升级线交替 → 生产/商贸/僧侣/船坞/渡水/集结点/狩猎/官员驻派 → `update_tactic`。
- `_state_assault`（2203-2223）：与 DEVELOPMENT 后半段高度重复（升级+补兵+4 线+船坞+集结+狩猎+tactic），差别主要是少了防守分支与 castle rush。**这是明显的冗余点，可抽公共尾段**。
- `_priority_upgrade()`（4372）优先把 21/23/24/29/54 推到 4 级，必要时先升主城（城堡等级是子建筑上限）。

## 6. 后期战术 LateTactic

`update_tactic`（AI.gd:3505-3565）判定顺序严格：

1. `threat_level >= 2`（AIDefense 提供）→ 强制 DEFEND + 清空骚扰队（3515-3525）。
2. 已是 DEFEND：只有 threat 回落到 <2 且 `my_mil>=12 且 player_mil<=my_mil*1.35` 才解除（3529-3536）。
3. `player_mil > my_mil*1.5` → 直接放弃进攻（3538）。
4. `my_mil >= 20` 且当前为 HARASS/RAID/NONE 且过冷却 → **OVERWHELM**（3543-3548）。
5. 冷却闸门（`TACTIC_COOLDOWN=25`）后按兵力优势选：`my_mil > player_mil*1.1 且 >10` → OVERWHELM；否则 `my_mil>=4` 时 65% 概率 HARASS，10 人以上才可能 RAID（3552-3565）。
- 军力口径：`my_mil = count_field_military`（排除守军/守墙/驻军/骚扰/海军/运输，757-781），`player_mil = _visible_enemy_military()`（只数可见，2459-2472）。

### 6.1 三种战术算法

- **HARASS**（3568-3588）：`_find_harass_target` 打分选敌方农民/商队/推车（离敌主城<12 的跳过，`score = min(d_enemy,60)*0.6 - d_us*0.02`，农民 +2），无经济单位则退而打 22/23 建筑；`_pick_harass_squad` 取最近 3 个速度≥1.7 的机动兵（排除 16/17/18/40/58/59）；打 `ai_harass` meta + Director HARASS 租约 32s，`_harass_until = game_time+32`（3578-3588），到期由 `_cleanup_harass_squad` 撤标签（3665-3672）。
- **OVERWHELM**（3674-3711）：两波式——先全军 `attack_move` 到敌城前 5 米集结点，`await 10s` 后若威胁 <2 再压上敌城；全程跳过已有命令/交战中的单位（3691-3692），避免清空前线目标。注意其内部 `await` 使该函数为协程，调用方（update_tactic）不等待。
- **RAID**（3713-3768）：要求己方主城 `level>=3`；不足 3 个国家特色兵（或无特色则 15 骑兵）就先补产；绕侧翼 `flank=28~46`、随机侧向，若航点 22 米内有敌塔则换另一侧并 +12；部队分两批间隔 1.8s 出发（`move_to` waypoint），等 `RAID_WAIT_TIME=5s` 后统一 `attack_move` 敌城，上限 10 人。

## 7. 经济系统

### 7.1 水位与泄压

- 比率/阈值：`_resource_pressure_ratio` 取五资源最大值（340-344）；快速模式阈值 -0.10 并 clamp 到 [0.70,0.90]（347-351）；`_resource_overflow` 要求连续高水位 ≥10s（353-355），`_resource_critical` 用 0.97（357-359）。
- `_food_emergency`：食物 <120 且比率 <0.25（363-367）——食物是唯一同时卡农民与战斗兵的资源。
- 泄压流程 `_relieve_resource_pressure`（4607-4625）：溢出才动 → 若首圈墙需优先则直接返回 → `_spend_surplus_stone_on_walls`（石头转墙/炮台，4528）→ 仍不满足则 `consider_warehouse_near_farmer` → `_process_line_3`（民居）→ `_upgrade_any_affordable_building` → 临界时 `_train_overflow_units` → `_process_line_1`。
- 配套目标放大：`_effective_army_target` 按人口缺口/溢出抬高目标（快速模式 free_cap=24，381-397）；`_field_army_target_for = max(base, ceil(50/可生产兵种数))`（419-424）；`_effective_house_target` 人口临满且资源>60% 时抬到 `8+4`（429-440）。
- 预算保留（重要耦合面）：`can_afford/_can_afford_building/_can_afford_upgrade` 三层都串接「升时代预留 → 投石机预留 → 重装科技预留」（1249-1296、4665-4680）。任何绕过 `can_afford` 的直接扣费都会破坏攒钱逻辑，注释已明示（1303-1304）。

### 7.2 农民分配

- `allocate_workers()` 只是门面：有 `_worker_director` 就全权交给它 `allocate()`，否则回退 `_legacy_allocate_workers()`（2737-2745）。**当前生产路径默认走 WorkerDirector**，旧实现（2744-2857）保留为回滚路径。
- 旧实现的核心思路（读作设计意图）：目标农民数 8（PRODUCTION）/15（DEVELOPMENT）（2751）；`_force_food_workers` 食物告急时把 50%（clamp 4~8）农民改采食物，4 秒节流（2860-2895）；`_emergency_rebalance_workers` 满仓资源↔见底资源互换，最多改 2~4 人（2900-2949）；每 11 次分配才做一次按稀缺度的配额重排（2812-2855）。
- 权重：`_get_phase_weights` 按阶段+建造完成度分档（PRODUCTION 农民<8 时 food=5.0；DEVELOPMENT 按 build_pct<0.4/0.75 给 wood/stone 高权重，2964-2988）；食物告急额外 food≥7~10 且 wood/stone ×0.45；**oil 永不进农民权重**（农民不能采油，2995-2998 注释）。
- `_worker_resource_weights` 再剔除已达压力阈值的资源（2993-3002），形成「不往已满的池子送」闭环。
- 选矿评分：`priority - 距离*0.01 - 威胁惩罚`，威胁惩罚上限仅 2.5（刻意不否决），并按资源点缓存避免 O(农民×资源)（3019-3069）。
- 建造/修复统一走 `find_nearest_idle_builder`；民居和兵营有 `_force_house_builder` 强制抽农民（5049-5082），解决「没房→人口满→没兵→永远没房」。

### 7.3 建造配额与选址

- 选址三级兜底：`find_valid_build_position`（围绕主城 9 个距离 × 12 角度采样，2636-2667）→ `_find_build_position_near_own`（主城失败则绕外围建筑，2700-2726）→ 被压家时 `_find_rebuild_position` 优先建在威胁反方向（2668 附近）。
- 落位校验 `_can_place_ai_building`（1364-1447）是全项目最严格的 AI 规则：地图边界（建筑半径×2 放大补偿）、地形/平坦度、船坞需邻水、桥走 battle 校验、墙顶炮台必须压在己方墙上、与所有建筑/资源做体积相交（墙-墙 0.9、墙-其他 1.6）。
- `build_building`（1537-1641）串行门槛：城堡等级 → 战役总建筑软上限 50 → 桥木保留 → 数量 cap（墙 420 / 民居 effective / 炮台 160 / 其他 10）→ 10 米内无敌军（民居/兵营在挨打时例外）→ 视野内 → 落位合法 → 有农民可达（被水隔断则委托 `_water_crossing.plan_bridge_to`）→ 预留检查 → 扣费 → spawn + `start_construction(5.0)` + 派工。
- 升时代条件兜底：`_ensure_age_upgrade_buildings`（475-495）每 30s 按 age1/2/3 缺口补建并给停工地基补派农民（608-619），且只统计 **已完成** 建筑（581-598），避免「把地基算成就绪」的假满足。

### 7.4 时代/科研/修理/贸易

- 升时代：`_compute_research_age_reserve` 只在本轮「条件已齐、仅差资源」或「现在能点」时锁预算（2004-2029）；主城血量 <30% 时放弃预留保命（2007-2014）。`_try_start_age_upgrade` 每 30s 由 step 6 触发（2032-2043）。
- 科技：`RESEARCH_PRIORITY` 40 项固定顺序（1981-1986），先把升时代必需科技插队，再通用表，最后国家特色科技；攒时代资源时**暂停普通科技**（2059-2096）。
- 修理 `_tick_building_repair`（1659-1702）：开局 60s 内不修、已损 <10% 不修、同时最多 2 座、每轮最多开工 1 座；排序分 = `REPAIR_WEIGHT × (0.4+0.6×损伤比)`（1706-1712），城墙额外按相邻墙数加权 1.5/1.15（1714-1733）；`_repair_reserve` 按阶段给不同储备（PRODUCTION 最高、ASSAULT 最低、防守时 ×0.6，1737-1748）。
- 贸易：`_ensure_merchants` 按集市等级≥3/4/5 往 `production_list` 追加 44/45/43 与固定 cooldown（5223-5238）；商人过河由 `_manage_merchant_bridges` 交给渡水模块。

## 8. 军事生产

- 主函数 `_process_line_military`（4795-4829）：① `_emergency_army_stalled`（兵营>0、军队<10、资源压力>0.75）→ 强制造最便宜兵；② `_try_produce_trebuchet`（1207）优先；③ 投石机攒钱期直接 return；④ 人口不可训练则先补民居；⑤ 主城 2 级后补 1 个侦察兵（4730-4750，60s 后、死亡 15s 重试）；⑥ 按 `get_counter_priority()` 逐兵种补到 `_field_army_target_for`，正常每轮 1 个、资源临界时 `RESOURCE_PRESSURE_TRAIN_BURST=2` 个。
- 克制矩阵：`COUNTER_MATRIX` 静态表（1770-1776）；`get_counter_priority` 统计**可见**敌军构成打分排序，再过滤「没有生产建筑能造」的兵种（1801-1819）。
- 巨型投石机专线：`_trebuchet_pending/_unlocked/_reserve_active`（1126-1160）+ `_heavy_siege_tech_reserve_cost`（1174-1192）+ `_ensure_heavy_siege_tech`（1222-1250）构成「先城堡4级 → 29 到4级 → 暂停普通消费攒钱 → 优先排 59」的完整链路，超时 90s/180s 自动放弃，避免永久锁死经济。
- 人口安全：`_queued_unit_count` 把「存活+已排队」一起算进人口上限（321-332），防止泄压爆发时超编。
- 海军生产在 `_process_line_5`（5173-5214）：先判断船坞所在连通水域是否有军事价值（`_shipyard_has_military_water` 4111 附近，BFS 上限 6000 格、8s 缓存），有价值才补战船 13/炮艇 39，并保证每船坞至少 1~2 条渔船。

## 9. 部队指挥：AIDefense + ArmyDirector 双轨

- **AIDefense（外部模块）**：防线规划/威胁分级/守军/资源守卫全在 `scripts/ai/AIDefense.gd`；AI.gd 只保留 `_defense.tick()`（step 8）和 `_is_defending()`（3786，threat≥2 或 tactic==DEFEND）。
- **旧防线代码已死**：`build_defense_line`（3797）、`check_defense_line`（3820）、`rebuild_defense_line`（3829）、`upgrade_defense_to_max`（3841）、`_manage_defense`（3852）在 AI.gd 内**无任何调用点**（grep 证实），属 AIDefense 取代后的遗留，建议后续清理。
- **ArmyDirector 租约系统**（4887-5039）：`_roles` 记录 instance_id → `{role, since, until}`；`_tick_director` 每 0.5s `_director_prune` 清理死亡/超期/非己方，然后收集「非陆地战斗单位、无角色、`_director_is_busy()` 为假」的闲兵（4891-4916）。
- `_director_dispatch`（5001-5026）三级派单：40 米内有敌 → ≤25m 直接 `attack_target`、否则 `attack_move`，租 FIELD 30s；否则若可野战（有敌城且 phase≠PRODUCTION）→ 全军 `attack_move` 敌城；兜底回主城集结点（>10m 才下命令），租 STANDBY 25s。
- `_director_release_role`（4979-4999）按角色回滚 meta（WALL→清 `ai_wall_guard`/hold_position；HOME_GUARD→清 `ai_home_guard`+garrison_point；GARRISON→清 `_garrison_target_id`；RESOURCE_GUARD→清 meta），保证租约到期不留脏状态。
- 与旧调度器的共存方式：旧调度器在派单时 `_director_claim(...)` 登记角色（如 `attack_move` 3081-3112、`_rally_land_army_to_castle` 5242-5277、`_assign_wall_guard` 5322），Director 的兜底因此不会抢走它们。

### 9.1 各专项指挥

- **集结点**：`_rally_land_army_to_castle`（5242-5277）在敌来向 12 米处集结，落点在水上会做 6 方向偏移修正；跳过已有 `_roles` 的角色单位（5265）。
- **前线闲兵补派**：`_retask_idle_front_units`（4832-4873）1~2s 一次、每轮最多 10 人；40 米内找敌（≤25m 锁敌、否则 attack_move），或对带 `ai_stalled_attack`（20s 内）的单位重新压向敌城；threat≥3 时整体不做（4835）。
- **守墙**：`_deploy_ranged_units_to_walls`（5386-5508）按墙格占用、`ai_wall_guard` 有效性、`_is_ranged_wall_candidate` 三重过滤，每面墙独立选「炮台 / 1 个远程 / 2~3 个小体积远程」，槽位偏移用城墙**格中心**为基准（避免偏移过半格丢墙顶免疫，5351-5356）；炮台只给按拐角/墙端/正对敌方向评分最高的墙段，总量 wall×30% clamp 2~24（5554-5623）。
- **驻军**：`_ai_garrison_soldiers`（3296-3405）只往 25/26/53 塞，远程优先、和平期 cap 6 人、防守期 cap 12 人。
- **海军**：`_patrol_navy_around_water`（5626-5688）跳过渔船 14/运载船 9/爆破船 40；先按「全图鱼数 - 5 保留量」派船猎鱼，剩余船去最近船坞周围找水面巡逻点。
- **御兽狩猎**：`_ai_hunt_animals`（3420-3506）每 8s 补齐，农民>15 才分人（`HUNT_MIN_PEASANTS`），固定 5 猎人围一只动物，沙漠图搜索半径 60（其他 30），`_check_hunt_cleanup` 猎人<2 时释放。
- **官员**：`_ai_garrison_officials`（3226-3292）按 46/47/48/49/50 分别找仓库/塔/生产建筑/城堡/最热门建筑，处理目标被拆、寻路失败（3s 退避）、无空位时退回主城。

## 10. 外交（仅乱斗 FFA）

- 开关：`_diplo_enabled()` 要求 `battle.diplomacy.active and my_peer_id != -1`（2495-2497）；单机/1v1 整块禁用，行为与旧版一致。
- 节流：开局 90s 不外交（`DIPLO_EARLY_START`），之后每 12s（`DIPLO_DECIDE_INTERVAL`）一次（2500-2505）。
- `_diplo_decide`（2500-2514）：有盟 → `_diplo_maintain`；无盟 → 先响应来件、仍无盟再主动提案。
- 战力估值 `_diplo_strength = count_military(owner) + 城堡等级×2`（2517-2521）；盟友价值 `_diplo_ally_value = 邻近0.35 + 军力匹配0.45 + 抗独裁0.2`（2543-2561）。
- 接受门槛 `ACCEPT_VALUE_MIN=0.40`，主动提案门槛 `TARGET_VALUE_MIN=0.35`，被拒/超时进入 90s 冷却（`PROPOSE_COOLDOWN_SECONDS`）（2564-2608）；提案等待 45s 超时自动取消（2585-2591）。
- 续盟：只在剩余<60s、仍需要盟、盟友军力≥我方 35% 且距上次进贡≥40s 时送 500 资源续期（2610-2620）；`_diplo_send_tribute` 取余额最多且扣完仍高于时代预留的资源（2623-2634）。设计原则注释明确：「一旦结盟便守约到自然到期，永不公开决裂」（2478-2480）。
- 另有面向**真人队友**的进贡（2v2/3v3）：`_tribute_to_human_teammate` 每 20s 一次，给资源压力最低的队友送 100~300，AI 源比例≥70%、目标比例<65% 才触发，走 `battle.tribute_resources`（含 20% 税）（4456-4515）。FFA 下直接返回 false（4461-4463）。

## 11. 主敌解析与敌我判定

- `_refresh_primary_enemy`：仅在 diplomacy 激活时，从「存活 + 敌对」国家里选**城堡最远**者为主敌（2401-2416）——注释说明 FFA 中 `1-my_team` 会解析到空队导致永不进攻。
- `_primary_enemy_team` 非乱斗回退红蓝对位（2418-2422），`_get_attack_target_castle`（2426-2450）优先取**最近**的敌方主城，再退主敌/对位队伍城堡。
- `_entity_is_enemy`（2453-2459）：有外交管理器时按 owner + `is_hostile` 判定，否则退化为纯队伍比较且资源点永不为敌。

## 12. 侦察与视野

- AI **不读玩家** `explored_grid`，而是维护自己的 `_scout_explored` 掩码，由 `battle.get_team_visible_mask` 每轮累积（909-931）。
- `_process_scout_recon`（1034-1092）每 think 执行：清理过期黑名单 → 血量 <35% 或 9 米内有敌则撤退 8s → 到达/超时 14s/卡住 3s 才换目标；只有「卡住」才拉黑 45s，避免大地图远点被误判（1080-1083）。
- `_pick_scout_target`（约 963-1001）以 4 格步长扫前沿未探索格，评分 = 距侦察兵² + 距主城²×0.05 + 9 米内可见敌军的 4000 惩罚，全图探完走 `_scout_fallback_target` 当移动视野。
- `_refresh_visibility`（831-902）是性能重点：视野源按 12×12 格去重 + 上限 64 抽样 + 侦察兵补回，然后用 `battle.get_nearby_enemies` 做空间查询去重，避免「己方单位×全图敌人」双循环。

## 13. 调试面板

- 仅 `OS.is_debug_build()` 且非移动端创建（1822-1832、6120-6121）；挂在 battle 的 `UI` CanvasLayer 下而非 AI 子节点，因此 `_exit_tree` 必须显式 `queue_free`（5822-5825）。
- 默认折叠为 44px 标题条（6115），折叠时不刷新主体（5704）；展开后 1s 刷新、折叠 5s（5876-5879、1969-1974）。
- 展示字段（`update_debug_label` 5696-5815）：标题（敌我 tag + 国家名/色）、国家特性、科研时代与在研进度、主城血量、人口条、五资源「数值 + 采集人数 + +x.x/s」（收入来自 `_ai_income_rate`）、经济单位清单、军队清单（30 种）、建筑清单（含最高等级）、狩猎/修理状态、AIDefense 状态文本。**单次遍历实体**聚合所有统计（5709-5735），避免每字段全表扫描。
- 面板位置：在线按 `(team*2+slot)*340` 纵向排；单机按更小 peer_id 的 AI 数量排行，最后由 `battle.layout_ai_debug_panels()` 统一排布（6012-6019、6118-6119）。

## 14. 设计模式、耦合点与风险

### 14.1 值得肯定的模式

- **分帧预算 + 自适应降频**：`_run_decide_step` + `_pump_decide` + `_decide_cost_scale` + 规模倍率 + `acquire_ai_decide_slot` 五层防护，是 6k 行脚本仍能跑多 AI 的核心。
- **角色租约（Director）**：用 `_roles` + meta 双写、按角色回滚，渐进式替换旧调度器而不破坏兼容（4871-4884 注释明确「第 1 步：安全网」）。
- **预算预留链**：升时代/投石机/重装科技三种预留统一挂到 `can_afford*` 出口，避免散落扣费点各写一遍。
- **包装函数收敛双模式**：资源/人口/训练判定只有 4 个入口（286-316），是单机与在线共存的关键。

### 14.2 耦合点

- 强依赖 battle 的内部字段与方法：`_all_entities`、`_armies`、`_buildings`、`entities.get_children()`、`_wall_entity_grid`、`get_nearby_entities/get_nearby_enemies`、`player_resources/player_limits_dict/player_population`、`_is_terrain_flat`、`assign_builders`、`request_repair`、`tribute_resources`。任一改名都会静默失效（多数调用用 `has_method` 兜底，反而容易掩盖错误）。
- 强依赖 `GameSettings`（难度、fast_mode、campaign_mode、ai_mode、deterministic_sim、map_id）与 `SimTime/SimRandom`：AI 的随机性全部走 `SimRandom`，`deterministic_sim` 下同时切换 tick 轨道与预算 break（2247-2248、2259-2260），确定性/非确定性两条路径行为不完全等价。
- 大量**约定式 meta**：`ai_home_guard/ai_resource_guard/ai_wall_guard/ai_harass/ai_transporting/ai_escorting/ai_stalled_attack/ai_scout_target/ai_role/ai_ladder/ai_transport_shipyard` 等，跨 AI/Army/AIDefense/AIWaterCrossing 共享，没有统一常量表（仅守墙 5 个 meta 定义成常量 202-206），容易拼写漂移。

### 14.3 明显风险与冗余

1. **死代码/重复实现**：`decide()`（2226）无调用点；旧防线 5 个函数（3797-3869）被 AIDefense 取代但仍在文件里；`_legacy_allocate_workers`（2744-2857）与 `_worker_resource_weights` 类逻辑并存两条农民分配路径。
2. **状态双写不一致风险**：Phase / `current_tactic` / `UnitRole` 三套状态互相约束（如 `_is_defending()` 同时看 tactic 与 threat），但更新点分散在 `update_tactic`、step 11、AIDefense 三处，容易出现「账面 DEFEND 但野战军在推进」的中态。
3. **协程副作用**：`execute_overwhelm`（含 `await 10s`）与 `execute_raid`（含多次 `await`）由 `update_tactic` 同步调用但不等待，期间战术可能被 `update_tactic` 新一轮改写，出现「刚集结完又换目标」的竞态。
4. **O(实体数) 调用仍散落**：`count_unit/count_building` 每次全量扫描，且被 `_get_build_completion`、`_process_line_1` 的嵌套循环反复调用（如 4358-4366 对 9 个建筑 ID 各扫一遍 count），大后期仍是主要开销来源之一。
5. **硬编码数值密集**：兵种 ID、建筑 ID、距离阈值、比例常量遍布全文（如 `[5,6,9,10,14,33,43..51]` 这类排除表在 20+ 处重复出现），新增兵种时需要多点同步修改，容易漏改。
6. **文件职责过载**：单文件同时是「经济/军事/外交/UI」四套系统，虽有子模块但主类仍 6179 行；`_state_development` 与 `_state_assault`、`_process_line_1/3/4/5` 之间存在明显可合并的重复段落，是后续拆分（建议按 economy / military / diplomacy / ui 四个 partial 或子节点）的首要候选。

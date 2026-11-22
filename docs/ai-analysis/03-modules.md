## 0. 阅读范围与结论摘要

本文件拆解 AI 的 4 个附属模块（渡水、城墙排序、梯子攻城、农民调度）以及它们在单机 1v1/2v2/3v3/FFA、联机、战役/训练营中的创建入口。所有结论均来自当前工作区代码。

- 4 个模块都是 `RefCounted`（无节点生命周期），由 `AIController._ready()` 统一 new 出来 (AI.gd:1834-1838)，在 AI 的决策轮次 / 独立节流器里被 tick。
- `AIWaterCrossing` 是目前唯一有完整"规划→建造→装船→出航→卸载→冷却"状态机的模块，且自带失败退避 (AIWaterCrossing.gd:124-203)。
- `AIWallPlanner` 严格只改 `AIDefense._defense_queue` 的优先级排序，不改墙位集合 (AIWallPlanner.gd:2/76-80)。
- `AILadderSiege` 只做"选梯位 + `ai.build_ladder()` + 号召破墙"，被拆后 10 秒冷却重试 (AILadderSiege.gd:59/112-133)。
- `AIWorkerDirector` 的设计文档仍写"第 1 阶段只读账本"，但代码已进入第 2 阶段并接管补农/采集分配 (AIWorkerDirector.gd:2-4, AI.gd:2737-2744)，注释与实现存在版本漂移。
- 难度枚举 `EASY/NORMAL/HARD/HELL` 在 AI 侧只有 2 个真实读取点：思考间隔和 AI 资源交付倍率；其余行为并不随难度变化。

## 1. 模块总览

| 文件 | 行数 | 类型 | 职责 | 接入位置 |
|---|---|---|---|---|
| AIWaterCrossing.gd | 1708 | `class_name` + RefCounted | 搭桥 / 运载船渡海 / 船坞与护航协同 | AI.gd:1835，tick 在 AI.gd:2374-2377 |
| AIWallPlanner.gd | 143 | RefCounted | 仅重排 AIDefense 墙位优先级 | AI.gd:2361-2365（懒创建） |
| AILadderSiege.gd | 266 | `class_name` + RefCounted | 贴敌墙造梯子并号召部队穿墙 | AI.gd:1836，tick 在 AI.gd:2185-2186/2211-2212 |
| AIWorkerDirector.gd | 367 | `class_name` + RefCounted | 农民账本 / 补农 / 采集与重排 | AI.gd:1837-1838、1937-1938、2737-2740 |

四个模块的构造签名：渡水/梯子只传 `self`，墙规划器传 `(self, _defense)`，农民调度器分两步 `new()` + `setup(self)` (AI.gd:1834-1838, AIWallPlanner.gd:23-25, AIWorkerDirector.gd:29-32)。

## 2. AIWaterCrossing：渡水规划与执行

### 2.1 触发判定（每 6 秒一次规划）

`tick()` 先递减 `_plan_timer`，到期后调用 `_refresh_plan()`，然后按 `mode` 分派 `_tick_bridge` 或 `_tick_transport` (AIWaterCrossing.gd:124-134)。规划间隔 `PLAN_INTERVAL = 6.0` (AIWaterCrossing.gd:25)。

`_refresh_plan()` 的判定顺序 (AIWaterCrossing.gd:138-203)：

1. 搭桥中途不重算，避免丢掉建了一半的桥段 (AIWaterCrossing.gd:140-141)；
2. 运载船队已集结/出航时冻结两岸，只有超过 `SHORES_REFRESH_SEC=60s` 才强制换登陆场 (AIWaterCrossing.gd:146-149, 85)；
3. 取己方主城与"当前进攻目标城堡"，任一无效则 `_stop_all()` (AIWaterCrossing.gd:150-154)；
4. 以主城格为起点做陆地 BFS（桥梁视为可通行） (AIWaterCrossing.gd:155-159)；若目标格已可达，说明陆军能走过去，只尝试"资源短桥" (AIWaterCrossing.gd:160-166, 346-360)；
5. 连续 3 次搭桥失败后进入 45 秒退避，退避期间跳过搭桥计划 (AIWaterCrossing.gd:169-177, 836-840)；
6. 桥计划为空则尝试资源桥，再失败才切运载船：`_find_transport_shores()` 找到两岸停泊/登陆点即 `mode = MODE_TRANSPORT`，否则 `_stop_all()` (AIWaterCrossing.gd:189-203)。

桥梁选择算法：从己方岸沿 4 个方向直扫，跨度上限 `MAX_BRIDGE_SPAN=10`，整局桥数上限 `MAX_BRIDGES=10`，评分 `桥长*8 + 已建桥数惩罚`，取最小分 (AIWaterCrossing.gd:13-18, 298-344)。资源桥更短更保守：跨度 ≤7、目标资源半径 3、整局最多 3 座 (AIWaterCrossing.gd:21-24, 460-548)。

### 2.2 桥梁执行

`_tick_bridge()` 只处理计划队首 (AIWaterCrossing.gd:766-834)：

- 施工中的桥段不会被弹出计划，只有 `build_timer<=0` 才算已建 (AIWaterCrossing.gd:774-785)；
- 若桥段停工/农民阵亡/`awaiting_builder`，按施工倒计时是否推进判断卡死，停 8 秒就 `_release_builders()` 后重派 (AIWaterCrossing.gd:786-805)；
- 木材不够时累计 `BRIDGE_AFFORD_TIMEOUT=30s` 后放弃本段并记一次失败 (AIWaterCrossing.gd:806-814, 50)；
- 桥位被占/地形变化由 `battle.is_valid_bridge_position()` 否决 (AIWaterCrossing.gd:816-821)；
- 真正落地统一走 `ai.build_building(BRIDGE_ID, pos)`（ID 7） (AIWaterCrossing.gd:13, 822)；
- 桥全部建成后对全军 `recalculate_path()` 并立刻 `ai.allocate_workers()` 重新分配农民 (AIWaterCrossing.gd:827-850)。

### 2.3 船坞 / 运载船 / 护航协同

运载船分支的核心参数：运载船 ID=9、船坞 ID=23、船坞需 3 级、单船载 8 人、基础一波 4 船/30 兵/4 护航，每 240 秒成长一档，上限 8 船/8 护航/每次 +8 兵 (AIWaterCrossing.gd:13-36, 855-890)。

- 船坞选址：优先在己方登陆岸 16m 内找现有船坞，否则用 `_find_shore_shipyard_pos()` 在岸边新建 (AIWaterCrossing.gd:1531-1620)；
- 船坞水域连通性：用 BFS 检查船坞旁水域能否开到出发岸，结果按"船坞实例+岸格"缓存，避免内陆水塘船坞 (AIWaterCrossing.gd:81-83, 1475-1530)；
- 科技：强制把"渡水专用"船坞升到 3 级，绕开 `ai.upgrade_building(23)` 会选到内陆船坞的问题 (AIWaterCrossing.gd:1639-1656)；
- 造运载船：只统计已下水数量（不算生产队列），并把运载船插到生产队列索引 1，避免排在十几艘船后面 (AIWaterCrossing.gd:1658-1686)；
- 护航舰 ID 取 `[13, 39, 40]`，需船坞 2 级以上，同样插队 (AIWaterCrossing.gd:39, 1688-1708)；
- 登陆点：在敌岸候选里按防御分（敌军/防御塔距离加权）挑安全点，若最近点过强则在 28m 内换点，允许绕行不超过 10% (AIWaterCrossing.gd:89-94, 641-713)；
- 编队凑不齐时 `FLEET_ASSEMBLY_TIMEOUT=45s` 后按现有船只降级出发，避免海峡图永远不登陆 (AIWaterCrossing.gd:44-47, 947-964)。

### 2.4 状态机与超时

渡水是双层状态机：`mode`（NONE/BRIDGE/TRANSPORT）+ `_transport_state`（IDLE/GATHER/SAIL/COOLDOWN） (AIWaterCrossing.gd:55-62, 96)。

| 状态 | 行为 | 超时/出口 |
|---|---|---|
| STATE_IDLE | 等船坞/等船、集结岸边停泊位 | 45s 降级出发 (AIWaterCrossing.gd:960-962)、90s 判定卡住换岸点 (AIWaterCrossing.gd:52, 1009-1013) |
| STATE_GATHER | 农民/陆军上船 | 50s `BOARD_WAIT_TIMEOUT` 或达配额即开船 (AIWaterCrossing.gd:43, 1145-1215) |
| STATE_SAIL | 舰队驶向敌岸、卸载 | 180s `FLEET_SAIL_TIMEOUT` (AIWaterCrossing.gd:53, 1217-1270) |
| STATE_COOLDOWN | 5 秒后船回己岸、重置波次规模 | 5s (AIWaterCrossing.gd:976-991) |

防守时直接 `_abort_transport()` 释放海军，不让渡水锁住防守兵力 (AIWaterCrossing.gd:938-941)；中止时把所有已登船单位就近卸载，避免单位永久藏在船里 (AIWaterCrossing.gd:214-241)。

### 2.5 与 AI.gd 的接口

模块对 AI 是"鸭子类型 + 私有成员直连"，没有抽象接口：

- 被 AI 调用：`has_pending_bridge()` → 桥梁木材预留 (AIWaterCrossing.gd:362, AI.gd:1446-1452)；`can_builder_reach()` → 建造/搭梯可达性 (AIWaterCrossing.gd:367-409, AI.gd:1482/1614-1616)；`is_planned_bridge_position()` (AIWaterCrossing.gd:455, AI.gd:1592)；`plan_bridge_to()` (AIWaterCrossing.gd:411-453, AI.gd:1616/4214)。
- 反向调用 AI：`ai.build_building` (AIWaterCrossing.gd:822)、`ai.can_afford_building`、`ai.upgrade_building`、`ai.count_building`、`ai.get_peer_castle`、`ai._get_attack_target_castle`（私有）、`ai._is_defending`（私有） (AIWaterCrossing.gd:150-151, 806, 938, 1649-1656)。
- 对战场：`battle.world_to_grid/grid_to_world/get_terrain_at_grid/is_valid_bridge_position/assign_builders/entities` (AIWaterCrossing.gd:155-157, 774-802, 816)。
- tick 传入的是 AI 的决策间隔 `_decide_interval` 而非帧 delta，否则船队计时会慢几十倍 (AI.gd:2374-2377)。

## 3. AIWallPlanner：只排队、不改墙线

模块头部注明"只调整 AIDefense 已经规划好的墙位顺序，不改墙线本身" (AIWallPlanner.gd:2)，这是硬约束：它只遍历 `defense._defense_queue` 中 `id==27`（城墙）的项，改写 `item["priority"]` 后原地排序 (AIWallPlanner.gd:47-80)。

- 节流：`RANK_INTERVAL=0.8s`，且必须等 `defense.defense_initialized` 为真才工作 (AIWallPlanner.gd:7, 27-35)；
- 缓存基准优先级：按位置字符串 `"%.2f:%.2f"` 记住 AIDefense 给的原始 priority，>768 条清空防膨胀 (AIWallPlanner.gd:16, 51-61, 95-96)；
- 排序修正：锚点 `-2.8`、已连接已建墙 `-1.1`、孤立墙段 `+3.5`、朝敌方向再 `- front_score*0.8`，最终 priority 越小越先建 (AIWallPlanner.gd:9-11, 62-76)；
- 锚点定义：墙格 8 邻域贴地图边缘、贴悬崖 `is_cliff_tile`、或贴山体（terrain==2 且 overlay!=3，浅滩不算屏障） (AIWallPlanner.gd:99-124)；结果按格缓存 (AIWallPlanner.gd:17, 101-103)；
- 连接判定：`LINK_RADIUS=2.35` 内存在己方已建城墙即算"已连接" (AIWallPlanner.gd:8, 82-93, 126-136)；
- 消费者：`AIDefense._build_defense_step` 按数组顺序取，所以排序即建造顺序 (AIWallPlanner.gd:77)。

## 4. AILadderSiege：造梯翻墙

触发条件 `_can_try()` (AILadderSiege.gd:112-133)：处于 DEVELOPMENT/ASSAULT 阶段、对局 ≥120 秒、自身不在防守、非 DEFEND 战术、训练关允许该建筑、距上次重试 ≥10 秒、连续失败 <8 次（达到后冷却变 3 倍）。梯子 ID=8，同波次最多 2 把 (AILadderSiege.gd:11, 17, 22-23)。

选点流程 (AILadderSiege.gd:80-110)：目标城堡有效 → 找到最近的己方野战军位置 (`_main_army_position`，排除水军/农民/守墙/骚扰/运输中单位) (AILadderSiege.gd:145-165) → 战场单位 ≥8 → 资源够 → 已有梯子 <2 → 枚举敌墙。

- 候选墙：敌方的、已完工的城墙，距目标城堡 ≤30m；评分 `-距野战军*1.2 - |距城堡-12|*0.8 - 墙顶炮数*6`，取前 8 (AILadderSiege.gd:19, 24, 167-187, 189-200)；
- 梯位：先只试"朝城堡外侧"的 4 个相邻格，不满足再放宽到四侧；`battle.is_valid_ladder_position()` 校验，评分 `距野战军 - 墙顶炮数*4` (AILadderSiege.gd:202-233)；
- 实际建造委托给 `ai.build_ladder(spot)` (AILadderSiege.gd:103)，该方法在 AI.gd:1457-1500，额外要求：同波 ≤2 把、可负担、`is_valid_ladder_position`、墙边 22m 内己方野战单位 ≥4、有空闲农民、农民能经桥/船到达 (AI.gd:1461-1483)；成功后 `spawn_entity` 并旋转梯面垂直墙面 (AI.gd:1494-1499)。
- 完工后 `_send_breach()` 对梯子 26m 内己方野战军下 `force_attack_move_to(目标城堡)`，每 7 秒重发一次 (AILadderSiege.gd:20-21, 74-78, 247-266)；
- 兜底：梯子被拆/墙先破/农民死亡时清空计划并 10 秒冷却；`awaiting_builder` 时自动补派空闲农民 (AILadderSiege.gd:44-78)。

## 5. AIWorkerDirector：账本与第 2 阶段

文件头声明"第 2 阶段：接管补农 + 基础采集分配；建造/修理/逃跑仍由旧逻辑负责" (AIWorkerDirector.gd:2-4)，角色枚举 8 种（IDLE/GATHER/HAULER/BUILDER/REPAIRER/FLEE/GARRISON/HUNT） (AIWorkerDirector.gd:8-17)。

- 账本：每 1 秒 `_sync_roster()` 只读扫描全部农民，记录角色/当前命令/目标/位置到 `_workers`，同时同步 `ai.desired_worker_count` (AIWorkerDirector.gd:18, 34-45, 122-143)；
- 分配：AI 的 `allocate_workers()` 已改路由到本模块，旧实现 `_legacy_allocate_workers()` 保留作回滚路径 (AI.gd:2737-2744)；每约 3 秒调用 `allocate()`，内部依次清威胁缓存、食物救急、紧急再平衡、补农、空闲分配、满仓改派、周期重排 (AIWorkerDirector.gd:47-64, AI.gd:1932-1938)；
- 补农：阶段目标 8/12/15，保底 4/6/8；保底补农不受食物告急/资源满仓限制；训练冷却 1.5s (AIWorkerDirector.gd:66-110, 198-210)；
- 满仓改派：资源占比 ≥ `ai._pressure_threshold()` 时把农民转去未满资源 (AIWorkerDirector.gd:229-252)；
- 周期重排：每 11 次分配（≈33 秒）按 `(1-库存比)*阶段权重` 计算缺口并重排，同时触发仓库远近检查 (AIWorkerDirector.gd:254-317)；
- 日志：仅 debug 构建每 5 秒一行 `[WORKER]`，含 live/queued/target/floor/角色分布/训练阻塞原因 (AIWorkerDirector.gd:19, 336-357)。

注意版本漂移：AI.gd:1936 注释仍写"第 1 阶段：只读账本，不改农民命令"，但该模块实际会 `produce_unit(10)`、`gather_at()` 并接管 `allocate_workers()`，设计文档 `docs/AI_WORKER_DIRECTOR_DESIGN.md` 也仍记录"第 1 阶段已接入"。

## 6. 集成入口：AI 实例在哪创建

### 6.1 单机 1v1 / 战役：场景静态 AIController

1v1 不 `new()`，而是复用 `rts_battle.tscn` 里预置的 `AIController` 子节点：`_ready()` 里随机红蓝后重写 `static_ai.my_team = enemy_team` (RTSBattleManager.gd:1570-1583)；开局生成阶段再兜底一次 (RTSBattleManager.gd:2933-2937)。战役同样复用该静态节点，只改 team (RTSBattleManager.gd:1592-1594)，再由 `CampaignDirector._setup_ai()` 决定保留/销毁并写 `nation` (CampaignDirector.gd:252-263)，必要时调用 `ai.prebuild_campaign_defense()` 预置要塞 (CampaignDirector.gd:268-276, AI.gd:1026)。

### 6.2 单机 2v2 / 3v3：`_init_multi_single`

固定 4 或 6 个席位，setup 数组写死 `peer_id 1..N + team + slot`，AI 国家用 `SimRandom.randi() % Nation.size()` 随机 (RTSBattleManager.gd:1825-1832)。AI 实例在 1870-1874 创建：只赋 `my_peer_id`、`my_team`、`name`，然后 `add_child`；资源/人口/上限在此前按 pid 写入 `ai_resources`/`ai_population`/`ai_limits` (RTSBattleManager.gd:1866-1868)，3v3 同构 (RTSBattleManager.gd:1988-2025)。创建后立即销毁场景静态 AI，避免多跑一个红队 (RTSBattleManager.gd:2027-2032)。

### 6.3 单机 FFA（3~5 国）

`_init_ffa_single()` 给每个 AI 独立段：`pid = 3000 + index`、`team = 3 + index`（避开 RED=0/NEUTRAL=2/BLUE=1）、国家从国家池 `SimRandom.shuffle` 去重抽取 (RTSBattleManager.gd:1668-1694, 1722-1726)。AI 控制器创建于 1754-1758，同样只写 peer_id/team；城堡、外交注册、3 个初始农民在此前后完成 (RTSBattleManager.gd:1736-1752)。

### 6.4 联机：`OnlineBattleManager`

`_create_ai_player(peer_id, team, slot)` 先写 `player_info[peer_id]`（`is_ai=true`、nation、color、alive）、`player_resources`（各 100）、`player_population`（3/30）、`team_nations`，再 `AIController.new()` 并赋 `my_peer_id/my_team` (OnlineBattleManager.gd:657-679)。调用点是按 `NetworkManager.red_ai_count/blue_ai_count` 补齐红蓝槽位 (OnlineBattleManager.gd:571-586)。AI 淘汰清理由 `_clear_eliminated_player_entities/_team_entities` 按 `AIController.my_peer_id` 或 `my_team` 停进程并 `queue_free` (OnlineBattleManager.gd:1575-1620)。

### 6.5 训练营多 AI

`_create_training_ai(pid, team, nation)` 是唯一显式写 `ai.nation` 的创建入口 (RTSBattleManager.gd:2166-2172)；训练营强制三处难度为 EASY (RTSBattleManager.gd:2077-2079)，盟友 pid=1000、敌人 pid=2000+i (RTSBattleManager.gd:2090-2118)。

### 6.6 AIController ↔ RTSBattleManager 接口面

- 生成：`battle.spawn_entity(cfg, team, pos, level)`，AI 建造统一走 `ai.build_building()`/`ai.build_ladder()` → battle 校验 → spawn (AI.gd:1484-1494)；
- 查询：`battle._ensure_cache_fresh()` + `_all_entities/_armies/_buildings/_cached_buildings()`，模块直接读这些数组 (AILadderSiege.gd:42, 148, 169; AIWallPlanner.gd:85)；
- 命令/建造：`battle.find_nearest_idle_builder()`、`battle.assign_builders()`、`battle.is_valid_ladder_position()`、`battle.is_training_building_allowed()`、`battle.is_valid_bridge_position()` (AILadderSiege.gd:63-68, 122-124; AIWaterCrossing.gd:799-802, 816)；
- 资源账本：单机 `ai_resources/ai_population/ai_limits` 按 owner 索引，AI 侧 `_get_resources()/_get_limits()` 映射到它们；联机则是 `player_resources/player_population/player_limits_dict` 按 peer_id 索引 (RTSBattleManager.gd:1866-1868, OnlineBattleManager.gd:667-670)。这是两套账本，模块通过 AI 的封装函数才不感知差异。

## 7. GameSettings 难度枚举与实际读取点

枚举定义 `enum AIDifficulty { EASY, NORMAL, HARD, HELL }`，三个字段：`ai_difficulty`、`blue_ai_difficulty`、`red_ai_difficulty`（2v2 分色） (GameSettings.gd:2, 12, 14-15)。实际读取点只有：

| 读取点 | 作用 | 行号 |
|---|---|---|
| AIController 初始化 | 思考间隔 EASY 2.0 / NORMAL 1.75 / HARD 1.5 / HELL 1.0 秒 | AI.gd:1865-1871 |
| 单机资源交付 | NORMAL ×2、HARD 及以上 ×3 | RTSBattleManager.gd:2557-2559、3763-3764 |
| 联机资源交付 | 按 `red/blue_ai_difficulty` 同样 ×2/×3 | OnlineBattleManager.gd:313-317 |
| 结算面板文案 | `diff_names[clampi(ai_difficulty,0,3)]` | RTSBattleManager.gd:5522 |

也就是说难度目前只影响"AI 反应速度 + 采集效率倍率"，不影响兵力规模、战术选择、渡水/梯子触发阈值。

## 8. SimRandom / SimTime 用法

`SimRandom` 是确定性随机源（每次取数 `_draws++`）(SimRandom.gd:3-44)；`SimTime.now_ms()` 在 `GameSettings.deterministic_sim` 为真时用物理帧换算，否则返回墙钟 (SimTime.gd:16-22)。随机源在 `RTSBattleManager._enter_tree()` 一次性播种，指令回放会强制 `deterministic_sim` 并复用 `sim_seed` 作为地图种子 (RTSBattleManager.gd:1528-1543)。

| 文件 | SimRandom 调用 | SimTime 调用 | 典型场景 |
|---|---|---|---|
| AI.gd | 13 | 12 | 出生点抖动/阵型偏移、随机选兵种、概率分支、SIM 日志帧号、各种冷却时间戳 (AI.gd:2643, 3188-3190, 3556, 3736-3737, 4318, 5478, 5535, 5684; 1994, 3233, 3265, 4757, 4838) |
| AIWaterCrossing.gd | 0 | 6 | 上岸点 60s 刷新、搭桥退避 45s、失败判定 (AIWaterCrossing.gd:147, 172, 200, 419, 840) |
| AILadderSiege.gd | 0 | 5 | 重试/破墙重发冷却 (AILadderSiege.gd:59, 74, 110, 125) |
| AIWallPlanner.gd | 0 | 0 | 纯几何排序，无计时/随机 |
| AIWorkerDirector.gd | 0 | 0 | 用 `battle.game_time` 与 1s tick (AIWorkerDirector.gd:97, 34-40) |
| AIDefense.gd | 0 | 5 | 环形防线规划预算 (AIDefense.gd:1823-1831, 1955-1961) |

确定性相关：AI 在 `deterministic_sim` 下把 `_process` 切到 `_physics_process` 驱动 (AI.gd:1849-1857)，相位错开中的 `get_instance_id()` 在确定性模式下被置 0 (AI.gd:1872-1873)。风险点：联机 AI 国家和建造位置仍用全局随机——`_pick_ai_nation()` 用 `randi()` (OnlineBattleManager.gd:655)，`find_valid_build_position()` 用 `randf_range()` (OnlineBattleManager.gd:706-708)，若未来开放联机回放，这两处不进入 SimRandom 序列，会导致重演分叉。

## 9. 依赖关系图（文字版）

```
rts_battle.tscn 静态节点 AIController ──(1v1/战役/训练营复用, 改 team)
RTSBattleManager._init_ffa_single/_init_multi_single/_create_training_ai
OnlineBattleManager._create_ai_player
        │ add_child(AIController)
        ▼
AIController (AI.gd)
 ├─ preload：AIWaterCrossing / AIWallPlanner / AILadderSiege / AIWorkerDirector (AI.gd:10-13)
 ├─ _defense = AIDefense.new(self) (AI.gd:1834)
 ├─ _water_crossing = new(self)           ── 读 ai.*、battle.*；反向 ai.build_building / ai.allocate_workers
 ├─ _ladder_siege = new(self)             ── 读 battle._armies/_buildings；调 ai.build_ladder
 ├─ _worker_director = new()+setup(self)  ── 读 ai._cached_armies；写 ai.desired_worker_count；
 │                                          调 ai.produce_unit / ai.find_best_resource_for_worker / ai.consider_warehouse_near_farmer
 └─ _wall_planner = new(self, _defense)   ── 读写 defense._defense_queue 与 ai.battle.*
        │
        ▼
RTSBattleManager（实体缓存 / spawn_entity / 建造校验 / 资源账本 / 树障与地形查询）
        │
        ├─ SimRandom（确定性随机，_enter_tree 播种）
        ├─ SimTime（回放时钟）
        └─ GameSettings（难度枚举/种子/模式）

模块间横向调用：AIWaterCrossing → ai.allocate_workers() → AIWorkerDirector.allocate()（跨模块单向下行）；
AI.build_ladder() → AIWaterCrossing.can_builder_reach()（AI 作为中介形成 A→B→A 的间接回路）。
AIDefense._defense_queue 是 AIWallPlanner 的唯一输入，AIDefense 不反向依赖墙规划器（无预加载环）。
```

## 10. 风险清单

1. **私有成员耦合**：4 个模块大量直接调用 `ai._get_attack_target_castle/_is_defending/_cached_armies/_cached_buildings/_get_enemy_army_direction/_worker_resource_weights` 等私有方法与字段 (AIWaterCrossing.gd:151/938, AIWallPlanner.gd:40/85, AILadderSiege.gd:83/143, AIWorkerDirector.gd:128)。任何私有成员改名都会在运行时才暴露，而非编译期。
2. **注释与实现漂移**：WorkerDirector 已是第 2 阶段（接管补农/采集），但 AI.gd:1936 与设计文档仍写"第 1 阶段只读账本"，容易误判回滚范围。
3. **难度只影响 2 个维度**：见第 7 节，EASY 与 HELL 的 AI 战术行为完全一致，仅思考频率与资源倍率不同。
4. **确定性地雷**：联机 AI 国家/建造点使用全局 RNG (OnlineBattleManager.gd:655/706-708)，与 SimRandom 体系并存。
5. **两套资源账本**：单机按 `ai_resources[pid]`、联机按 `player_resources[peer_id]`，模块必须经 AI 封装访问；若新模块直接读 battle 字段，会在另一种模式静默取空。
6. **每帧/每轮全量扫描**：梯子模块每 2 秒遍历 `_armies` 两次、墙规划每 0.8 秒遍历全部己方建筑（AIWallPlanner.gd:82-93, AILadderSiege.gd:145-187）。靠 AI.gd `_late_game_scale()` 降频的是农民/海军/修理，墙规划与梯子仍按固定间隔跑，600+ 实体时是潜在热点 (AI.gd:1840-1847, 2361-2365)。

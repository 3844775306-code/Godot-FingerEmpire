# 防御架构分析：AIDefense / DefenseThreatModel / DefenseContext

> 分析对象：`scripts/ai/AIDefense.gd`（3721 行）、`scripts/ai/defense/DefenseContext.gd`（135 行）、`scripts/ai/defense/DefenseThreatModel.gd`（250 行）、`scripts/ai/AIWallPlanner.gd`（仅接口衔接部分）。
> 结论均来自源码，行号格式为 `文件:行`。

## 一、模块职责与边界

`AIDefense` 是 `RefCounted`、**刻意不带 `class_name`**，通过 `preload` 挂到 `AI.gd`，避免全局类缓存不同步（AIDefense.gd:11-15）。它同时承担 6 件事：威胁感知镜像、城墙圈/隘口/弧线三套防线规划、分批建造与补建、主城守军调度、建筑受袭反击、资源区守卫与瞭望塔。

真实职责已经下沉到两个新文件，但只完成第 1 阶段：`DefenseThreatModel` 接管威胁计算（AIDefense.gd:297-312），`DefenseContext` 作为只读上下文/命令适配层（DefenseContext.gd:1-5）。防线规划、建造、守军仍然直接读写 `ai.battle` 与 `ai.*`（例如 AIDefense.gd:3663 直接调 `ai.battle.get_nearby_entities`），迁移尚未覆盖。

## 二、模块分层与数据流总览

```
AI.gd (AIController)
  ├─ _ready / think#8 ── new + tick(delta) ──────────────► AIDefense
  │                                                        ├─ _threat_model: DefenseThreatModel
  │                                                        │     └─ context: DefenseContext ─► ai.battle
  │                                                        ├─ _defense_queue / _defense_slots / wall_positions
  │                                                        ├─ _home_guard_ids / _resource_guard_ids
  │                                                        └─ _building_health（掉血差分表）
  ├─ think#9  ── _deploy_ranged_units_to_walls / _ai_garrison_soldiers（读 threat_level 决定是否增派）
  ├─ think#12 ── AIWallPlanner.tick（只改写 _defense_queue 的 priority）
  └─ update_tactic ── threat>=2 时 start_defense()，主攻前 release_guards_for_attack()
```

数据流是**单向**的：`battle 实体 + _visible_enemies` → DefenseContext → DefenseThreatModel → 快照/镜像字段 → 规划与调度 → `ai.build_building` / `unit.set_garrison` / `attack_target` 等命令出口。唯一的回写是 AIWallPlanner 对队列优先级的重排。

## 三、在 AI.gd 中的实例化与调用时序

- 正常开局：`_ready` 里 `_defense = AIDefenseScript.new(self)`（AI.gd:1834）。
- 惰性兜底：`prebuild_campaign_defense()` 内 `new`（AI.gd:1029-1031）、think 状态机第 8 步前判空再 `new`（AI.gd:2330-2331）。
- 每帧（决策帧）主调用：`_defense.tick(_last_delta)`（AI.gd:2332）。同帧顺序：第 8 步防御 tick → 第 9 步守墙/塔内驻军（AI.gd:2333-2347）→ 第 12 步 `_wall_planner.tick`（AI.gd:2361-2365）→ 第 14 步渡水。防御先于驻军与城墙调度，保证“已有目标”的单位优先被标成守军，后续逻辑不会二次抢人。
- AI 侧读取的对外 API：`threat_level`（AI.gd:3299/3302、3515、3696、3757、3762、3789、4835、4999、5124）、`start_defense()`（AI.gd:3791-3795）、`release_guards_for_attack()`（AI.gd:5137/5144/5158）、`first_ring_needs_priority()`（AI.gd:4611-4612，抑制溢出泄压）、`find_watchtower_build_position()`（AI.gd:627-628）、`prebuild_campaign_castle_ring()`（AI.gd:1031）、`get_status_text()`（AI.gd:5745）。
- 战役进攻关预置：`prebuild_campaign_castle_ring` 直接 `spawn_entity` 落墙、不扣资源不等农民（AIDefense.gd:889-934），并用 `ai.set_meta("campaign_prebuilt_ring", true)`（AIDefense.gd:933）反查 `_required_wall_ring_count` 只返回 1 圈（AIDefense.gd:361-363）。

## 四、旧公开字段镜像 vs `_threat_model.snapshot`

`AIDefense.gd:124` 明确写着「暂时保留旧公开字段做镜像，后续模块逐步改读 `_threat_model.snapshot`」。落地方式：`_evaluate_threat()` 变成纯搬运，逐字段从模型复制 8 个值（AIDefense.gd:303-312）：`threat_level/score/enemy_count/dir/center` 加上 `smoothed`、`castle_damage_until`、`last_castle_id/health`。节奏不变：仍由 `THREAT_INTERVAL = 2.5s` 触发（AIDefense.gd:20、231-234），无主城时 `_threat_model.reset()` 并清零镜像（AIDefense.gd:222-230）。

新接口 `get_threat_snapshot()` / `get_primary_threat_sector()`（AIDefense.gd:315-323）已具备，但全仓 `grep` 结果显示**除 AIDefense 自身外没有任何消费者**：`tracks` 与 8 扇区数据目前只产出不消费，属于第 2 阶段的预留接口。调试面板走的是 `get_status_text()`（AIDefense.gd:279-291），仍未展示扇区。

## 五、DefenseThreatModel：威胁评估数据流

输入 → 打分 → 平滑 → 分级 → 输出快照：

1. **输入**只取 `context.get_visible_enemies()`（DefenseThreatModel.gd:82），即 AI 视野内的敌军，不做全图侦测；先过 `context.is_combat_enemy()`（85）。
2. **距离门限**：`THREAT_OUTER_RADIUS = 26.0` 硬截断（11-12、89-90）；15 米内全权重，15~26 米乘 0.45（94-95）。
3. **单位权重**：`1 + prox*3.5`，攻击力 ≥30 +0.6，攻城器械（`SIEGE_IDS`）+0.8，18 米内再 +1.0（92-101）。
4. **方向/中心**：按 `w = 0.25 + prox` 对来向（三维归一）与位置做加权平均（103-113）；无敌人时退回敌方主城方向（167-168），保证防线朝向不抖。
5. **扇区**：8 个扇区各累计压力/敌军数/来向（115-120、232-250），`_sector_index` 用 `atan2(z,x)` 映射（218-223）；`get_primary_sector()` 返回压力最大扇区（208-216）。
6. **轨迹**：每敌一条 `{unit_id, entity_id, sector, pos, dir, distance, pressure, kind}`，`kind` 分 siege/approach/assault（121-130、225-230）。
7. **主城掉血**：只在“已有可见近敌”时加 4 分，单独掉血不触发威胁（132-140）。
8. **平滑**：无敌人立即归零（143-144）；上升用 `lerp 0.7`、下降用 `0.45`，形成快速拉高、缓慢回落的迟滞（147-150）。
9. **分级阈值**：`>=12` 危急、`>=6` 防守、`>=2` 警戒（154-161）。注释说明“单个远处侦察兵不应让 AI 全员回防”。
10. **输出**：`_snapshot` 含 level/score/enemy_count/dir/center/tracks/sectors/updated_at（175-184），`get_snapshot()` 深拷贝（187-199）。

## 六、DefenseContext：口径统一与共享上下文

只有 135 行，但统一了两件容易分叉的事：敌我判定与战场事实读取。

- `is_combat_enemy()` 与旧 `AIDefense._is_combat_enemy()` **同口径**：必须是 `Army`、血量 >0、非 NEUTRAL、是敌人、且有 `target_type>0` 或 `attack>0`（DefenseContext.gd:41-52 对应 AIDefense.gd:340-348）。中文动物/中立单位永远不会触发防守。
- 事实读取封装：可见敌人、己方建筑/部队缓存、资源、上限、时代、网格换算、找一个空闲农民（DefenseContext.gd:26-135）。
- 命令适配（`can_build/build/assign_builders`，DefenseContext.gd:114-122）目前**无人调用**——AIDefense 仍直接调 `ai.build_building`（如 AIDefense.gd:2773、2882、3590），Cmd 通道是预留。
- 注意 `battle` 在 `_init` 里一次性捕获（DefenseContext.gd:11-13），若同一 AIController 跨局复用而 `ai.battle` 被替换，上下文会指向旧战斗。

## 七、tick 调度节奏（AIDefense.gd:212-246）

| 子步骤 | 周期常量 | 作用 |
|---|---|---|
| 威胁重算 | 2.5s（:20） | 调威胁模型并镜像字段 |
| 建筑掉血检测 | 0.5s（:98-100） | 遍历全部建筑，掉血即派兵反击 |
| `_manage_defense` | 每 tick | 圈数达标→规划/补缺口/分批建造/保底塔 |
| `_manage_home_guard` | 60s（:75） | 完整守军审计（数量、超编释放） |
| `_quick_fill_home_guard` | 2s（:76） | 家门口 35 米内轻量补员 |
| `_manage_resource_security` | 1.5s/12s（:77-78） | 农民避险 + 资源区卫队 + 瞭望塔 |
| `_manage_defense_upgrades` | 9s（:41） | 塔升级（朝威胁方向优先） |

## 八、防线规划：三套方案与失败降级链

圈数由进度决定：经典模式 `城堡等级-2`，科研模式按时代，战役预置恒为 1（AIDefense.gd:354-367）。

**单方案制**（AIDefense.gd:396-406）：一旦 `_wall_ring_target > 0`，就不再叠加独立的隘口/前线防线——注释记录过两套方案并行会导致墙半径离散 5~7 米、角度覆盖仅 17~38%。只有未到触发等级时才走 `_ensure_chokepoint`（战略隘口）或 `_manage_early_defense`（地形墙线，开局 150 秒后无条件尝试，AIDefense.gd:386-394）。

`_plan_wall_ring`（AIDefense.gd:476-551）是核心，降级链为：

1. 期望半径 `_wall_ring_desired_radius`：取己方建筑距离的 **90 分位 + 体半径 + 1.8**，首圈不低于 14 米（`NORMAL_RING_MIN_RADIUS`、`CAMPAIGN_RING_MIN_RADIUS`），外圈比内圈至少 +3（AIDefense.gd:442-472）。
2. `_pick_ring_radius_best` → A* 环（`_ring_build_path`）→ 逐格兜底（`_ring_build_spot_fallback`）→ BFS 闭合验收，不闭合则 `_ring_fill_gaps` 补墙（AIDefense.gd:1664-1997、1979-1982）。
3. 墙数不足（首圈需 ≥ max(8, 计划的 55%)，AIDefense.gd:503）则回滚三张表后尝试 **贴地形环** `_plan_terrain_ring`（AIDefense.gd:520、578-687）。
4. 仍失败则半径内收重试 `[r-3, r-6, r+2]`（AIDefense.gd:524-529）。
5. 最后降级为 **朝敌半圆墙 + 2 座箭塔** `_plan_fallback_wall_arc`（AIDefense.gd:531、854-884）。

**闭合判据**是本模块最值得注意的设计：`_ring_is_sealed` 从主城泛洪，8 连通、禁止斜穿墙角，能走到地图边界即判漏风（AIDefense.gd:2400-2454）；贴边基地走远侧边界的变体（AIDefense.gd:2459-2524）。地形环另外用“已封点角度间隙弧长 >1.6 米即失败 + 落墙覆盖率 <80% 即失败”双重判据（AIDefense.gd:653-673），注释记录过“洪泛封闭”漏判导致 t+11s 有 8/14 敌人走进环内。

**性能护栏**：`RING_PLAN_BUDGET_MS = 55` 毫秒硬限时，且只对第一个候选半径必算、之后超时即用近似圈（AIDefense.gd:64、1955-1963）；`_ring_blocked_base` 把全图地形 + 建筑/资源占地缓存成一张字典，供所有候选半径复用（AIDefense.gd:2372-2396）；`_ring_exact_ok_cache` 同理（AIDefense.gd:167-168、1559-1592）。

## 九、建造节流、缺口队列与补建

- `_build_defense_step`：0.25 秒一次，每次最多 3 项（AIDefense.gd:36-38、2716-2721）。
- 队列顺序即建造顺序（降序优先级，`priority` 小的先建，AIDefense.gd:550、686）。
- 经济闸门：墙在塔不足 `MIN_TOWERS=6` 且石头 <80 / 木材 <110 时**跳过**（AIDefense.gd:2734-2742）；墙总数另有周长预算 `ceil(TAU*r/1.1)+8`（AIDefense.gd:849-850、2743-2748）；总上限 `WALL_BUILD_CAP=420`、塔类 10 座（AIDefense.gd:74、2728-2731）。
- 保留金：塔只留 5%（`reserve=0.05`），墙/其他走 `_defense_reserve()`（AIDefense.gd:2752-2756）——注释记录过“墙花光钱后塔永远等不到石头”。
- 不消耗队列项的三种“等待”：无空闲农民（AIDefense.gd:2759-2763）、目标点附近有敌军（2766-2768）、当前无己方视野（2769-2771）。失败累计 `tries>=4` 才丢弃（2777-2780）。
- 补建：每 `DEFENSE_GAP_INTERVAL=25s` 扫 `_defense_slots`，缺什么补什么，压入 `priority=0.0`（AIDefense.gd:35、2786-2795），因此补建项永远排在最前。
- 保底火力：`_ensure_min_towers` 只认**已建成**的塔（避免“队列里 8 座塔却一块石头没花”），150 秒后每 22 秒沿圈补塔（AIDefense.gd:2827-2861）；`_maybe_reactive_tower` 在威胁方向 7.8 米处应急加塔/炮（2863-2883）。

## 十、选址评分与升级优先级

- **塔圈塔位**：8 个方向，先试墙外 +2 米（射程 6~7 米正好覆盖墙线），再试墙线、墙内 -2.8 米（AIDefense.gd:2036-2049）；不足 3 座时在墙外 +3 米补 4 个角度（2052-2058）；炮塔固定朝敌两侧 ±0.55 弧度、每侧至少一座（2059-2074）。
- **隘口防线**：`_find_pass_anchor` 用地图 `_pass_centers` 数据（12~48 米、对齐度 ≥0.15、宽度 2~9 格），评分含对齐度 ×30、宽度偏差 -1.5/格、横向偏移 -0.55、距主城 28 米最优、可放墙段数 ×2.5（AIDefense.gd:1115-1248）。塔退到墙后 4.5 米、并且先铺瞭望塔链保证视野（1360-1402）。
- **瞭望塔**：按“新增视野收益”打分，用队伍可见掩码 + 2 格采样 + 已规划塔去重，收益 <18 直接否决（AIDefense.gd:110-119、2153-2192）；暴露在 12 米内敌军视野会重罚（2201-2211）。上限 6 座：基地 2、隘口链 4、资源区 2（AIDefense.gd:110-113、2269-2332、3558-3591）。
- **升级**：只升塔，等级不超过主城、血量 ≥45%、按到 `threat_center` 距离排序、每次 tick 只升 1 座，保留比例 0.2（威胁 ≥2）/0.42（AIDefense.gd:2893-2929）。

## 十一、守军调度与主攻部队的边界

- **规模**：平静/警戒 5 人；防守 `max(6, 敌数*2+2)`；危急全部（AIDefense.gd:3093-3108）。家门口正有目标的单位直接算“有效防守力量”并从名单移除，不重复抽兵（3110-3119）。超编时释放**离主城最远**的（3158-3170）。
- **快补**：2 秒一次，只在家门 35 米内挑人，上限 `min(5+敌数*2, 18)`（AIDefense.gd:86-90、3199-3220）。
- **集结点**：主城朝威胁方向 5.5 米，落点非平地则退到 +3,+3（AIDefense.gd:3272-3286）。
- **不抢人的硬规则**：`_unit_has_existing_task` 判定有目标/攻击移动/采集/排队/已驻扎即跳过（AIDefense.gd:3359-3368）；`_land_combat_units` 排除农民/经济单位、侦察兵（19）、水上单位、`ai_transporting`、`ai_wall_guard`、`_boarded_on`、`_soldier_garrison_building`（AIDefense.gd:3326-3355）。这就是“登船/驻扎单位不被拉走”的实现；AI 侧对称地在 `attack_move` 里跳过 `ai_home_guard / ai_resource_guard / ai_harass / ai_transporting / ai_escorting / ai_wall_guard` 以及有 `garrison_point`、`_garrison_target_id`、局部防守标记的单位（AI.gd:3077-3095）。
- **反抢**：`_assign_guard` 打 `ai_home_guard` + `set_garrison()`，并向导演账本申报 `UnitRole.HOME_GUARD` 60 秒（AIDefense.gd:3288-3298）；`release_guards_for_attack` 解除全部守军并设 20 秒 `_guard_block_until` 静默期，防止 2 秒快补立刻把人抓回（AIDefense.gd:3222-3231，AI.gd:5136-5137）。
- **建筑受袭反击**：0.5 秒轮询血量差，`_last_damager` 不合法时在 15/35 米内找最近可战斗敌军兜底（AIDefense.gd:2953-2957）；优先级主城 > 军事建筑 > 经济建筑（2961-2980）；单建筑最多 5 人、主城 8 人（:95-96、2987-2989）；给单位打 `ai_building_defense_until` 15 秒标记并记录回防锚点，避免被守军调度同帧拉回（AIDefense.gd:3021-3028）。
- **资源区**：每 12 秒聚类农民正在采的矿，取前 3 片（距离 ≤62 米，金/石 +0.6，远矿 +1.0，AIDefense.gd:3386-3433）；农民 8 米内有敌才躲，带货运回、空手反向挪 6 米，最长 9 秒（3444-3472）；最危险资源区派 1~3 人（3492-3526），45 米外且离家 >25 米的不动，守护 9 秒后撤回（3493、3511-3513、3533-3543）。

## 十二、资源预留：防守不能吃光补兵预算

`_defense_reserve()` 返回必须留存的资源比例：平静 0.35、警戒 0.2、防守及以上 0.22（AIDefense.gd:3693-3700）。注释直指历史 bug：AIDefense 在 AI 生产流程之前把资源花光，导致“进入防守后不再生产军队”。`_can_spend` 对每项资源要求 `余额 - 该项成本 >= 上限 × reserve_ratio`（AIDefense.gd:3681-3691）。该保留金被早期城堡升级（:375）、应急塔（:2879）、城防建造（:2754）、塔升级（:2921）共用；只有箭塔/炮塔被允许绕过（0.05），因为“塔跟不上就永远没有火力”。

## 十三、与 AIWallPlanner 的衔接

分工是**几何 vs 顺序**的切分：AIDefense 决定墙位坐标并压入 `_defense_queue`（含初始 `priority`），`AIWallPlanner` 只改优先级、不改墙线（AIWallPlanner.gd:1-4）。

- 挂载：`AIWallPlannerScript.new(self, _defense)`（AI.gd:2363-2364），每 0.8 秒 tick（AIWallPlanner.gd:7、30-33）。
- 前置条件：必须 `defense.defense_initialized` 为真（AIWallPlanner.gd:34-35）。
- 排序规则：以“天然屏障端头”为根先落地（-2.8），已咬合已建墙的次之（-1.1），孤立墙段罚 +3.5，朝敌方向再 -0.8×对齐度（AIWallPlanner.gd:62-76）；`_base_priority` 缓存原始优先级，避免每轮叠加（:54-61、:52-53 上限 768 条）。
- 结果直接写回 `defense._defense_queue` 的 `item["priority"]` 并重排（AIWallPlanner.gd:76-80），`_build_defense_step` 按数组顺序取用。**因此最终建造顺序由 AIWallPlanner 决定，AIDefense 只提供基准值。**

## 十四、设计模式

- **适配器/门面**：DefenseContext 把 `AI` 的内部字段包成只读 API，威胁模型不感知 AI 结构（DefenseContext.gd:26-52）。
- **镜像过渡（Strangler Fig）**：新模型接管计算，旧字段保留兼容，调用方逐个迁移（AIDefense.gd:124、297-312）。
- **多级降级**：闭合环 → 贴地形环 → 半径内收 → 半圈墙，每级都可完整回滚三张表再试（AIDefense.gd:512-533）。
- **预算/节流**：毫秒级时间预算 + 空间缓存 + 分帧批量（AIDefense.gd:36-41、64、167-168、2372-2396）。
- **角色标签 + 中央账本**：meta 标记 (`ai_home_guard/ai_wall_guard/ai_resource_guard/ai_transporting`) 与 `_director_claim` 双轨，防止各模块互抢单位（AIDefense.gd:3293、3036-3039、3326-3355）。

## 十五、复杂度热点

1. `_is_valid_defense_ground` 每个候选点都遍历全部实体 + 全部可见敌军（AIDefense.gd:3597-3643）；素数级候选（隘口搜索 8×15 格、半径 6~28）时是主要成本。
2. `_ring_blocked_base` 一次 10000 格 + 全实体占地标记（AIDefense.gd:2372-2396），虽有缓存但缓存按“一次规划”清空（:2002-2003）。
3. `_ring_is_sealed` / `_ring_sealed` 每个候选半径跑一次全 BFS，`_ring_fill_gaps` 内最多再跑 6 次（AIDefense.gd:1824-1832）。
4. `_ring_gap_deg` 180 分箱 × 全部 `wall_positions`（AIDefense.gd:756-804），`_cell_obstructed` 逐段遍历全部实体（:690-698）。
5. `_watchtower_visible_gain` 每候选约 600 次采样 × `_watchtower_cell_weight`（AIDefense.gd:2153-2184）。

## 十六、风险与改进建议

1. **旧公开字段与快照双写，没有一致性约束**。`sectors/tracks` 全仓无消费者，迁移停在半途（AIDefense.gd:315-323）。建议：先在调试面板消费 `get_primary_threat_sector()`，再把墙段/塔位优先级改成按扇区加权，最后删掉镜像字段。
2. **注释与实现自相矛盾**：AIDefense.gd:549 说“首圈墙排在塔和外圈之前”，但首圈墙 `prio_base=4.0`（:493），箭塔 0.6、炮塔 0.5（:2049、:2070）——升序队列里塔实际先建；:474-475 与 :2047-2049 也给出了相反描述。建议统一口径（现状是“塔优先”，与 :2734-2742 的经济闸门一致），并修正注释。
3. **AI.gd 残留整套旧防御实现**：`defense_check_timer/defense_initialized/_defense_queue`（AI.gd:83-85）与 `_manage_defense` / `_build_defense_step` / `_queue_defense_gaps`（AI.gd:3852-3874、3971、4002）已无调用点（grep 仅命中定义）。建议删除，避免后人误改死代码。
4. **DefenseContext 的适配方法未接入**：`build/assign_builders` 无人调用，`battle` 只捕获一次（DefenseContext.gd:11-13）。建议让 AIDefense 全部改走 context，并做成 `get_battle()` 动态取。
5. **递归重试缺时间预算**：`_plan_wall_ring` 在 `force_radius<=0` 时递归 3 次（:524-529），每次重跑 A* + BFS，而 `RING_PLAN_BUDGET_MS` 只在半径循环里检查（:1955-1963）。极端地形下仍可能一次性卡住主线程，建议把预算计时器下传到递归层。
6. **威胁只看可见单位，无“记忆”**：敌军走出视野瞬间压力归零（DefenseThreatModel.gd:89、143-144），只有 `castle_damage_until` 有 8 秒记忆（:137）。可考虑对 `tracks` 做短期衰减记忆，复用现成轨迹结构。
7. **阈值硬编码**：12/6/2（DefenseThreatModel.gd:154-161）与难度无关，HELL 与 EASY 用同一套防线触发节奏，可作为难度参数外置。
8. **`_ring_wall_budget(null, max_rr)` 传 null castle**（AIDefense.gd:2747）依赖函数当前不读 castle 参数（:849-850），属于隐式契约，建议改成显式 `ring_r` 参数。

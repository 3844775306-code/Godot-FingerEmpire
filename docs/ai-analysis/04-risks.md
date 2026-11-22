## 第 4 章 · 跨模块风险登记与改进路线

> 本章不重复各章细节，只做**跨模块归并**：同一根因在多个模块出现时合并为一条，并给出优先级与改法。
> 行号引用来自前 3 章同一基线。

### 4.1 风险分级总表

| 级别 | 风险 | 证据（跨模块） | 影响 |
|------|------|----------------|------|
| **P0** | 联机 AI 用全局 RNG | `OnlineBattleManager.gd:655`、`:706-708`（AI 国家/建造点用 `randi/randf_range`），而 AI 内部全走 `SimRandom` | 指令回放（`deterministic_sim`）在联机 AI 局必然不同步，回放失效 |
| **P0** | 战术函数内 `await` 与同步调用竞态 | `execute_overwhelm` 含 `await 10s`、`execute_raid` 多次 `await`，由 `update_tactic` 同步调用不等待（AI.gd:3505-3768） | 集结/骚扰途中被下一轮战术改写，出现"刚集合又换目标"的中态 |
| **P0** | 两套资源账本 + 模块直读 AI 私有成员 | 单机 `ai_resources[pid]` / 联机 `player_resources[peer]`；4 个模块直接调 `ai._cached_armies`、`ai._is_defending` 等（AIWaterCrossing.gd:151/938、AIWallPlanner.gd:40/85、AILadderSiege.gd:83/143、AIWorkerDirector.gd:128） | 新模块若直接读 battle 字段，在另一种模式下**静默取空**；改名只在运行时炸 |
| **P0** | 确定性/非确定性两条路径不等价 | `_process` vs `_physics_process` 双轨（AI.gd:1846-1854）、预算 break 在确定性下关闭（:2248）、`_decide_cost_scale` 被强制 1.0（:2257-2258） | 回放局与实战局 AI 行为不同，录像不能作为 bug 复现依据 |
| **P1** | `AI.gd` 上帝对象 6.2k 行 | 经济/军事/外交/UI 四套系统同文件；`_state_development`/`_state_assault` 尾段重复（AI.gd:2158-2223） | 改动易互相踩踏，评审成本高 |
| **P1** | 死代码与双实现并存 | `decide()` 无调用点（:2226）、旧防线 5 函数（:3797-3869）未删、`_legacy_allocate_workers`（:2744）与 WorkerDirector 双路径 | 后人误改死代码；grep 噪声大 |
| **P1** | O(实体数) 全量扫描散落且部分未降频 | `count_unit/count_building` 每次全扫；`_get_build_completion` 对 9 个 ID 各扫一遍（AI.gd:4358-4366）；`AIDefense._is_valid_defense_ground` 每候选遍历全实体+全敌军（AIDefense.gd:3597-3643）；`AIWallPlanner` 0.8s、`AILadderSiege` 2s 是固定间隔，**不受 `_late_game_scale()` 影响** | 600+ 实体后期是主要卡顿源 |
| **P1** | 硬编码 ID/阈值 20+ 处重复 | 兵种排除表 `[5,6,9,10,14,33,43..51]` 等在 20+ 处重复（AI.gd 全文）；`DefenseThreatModel` 阈值 12/6/2（:154-161） | 新增兵种/调平衡需多点同步，必漏改 |
| **P2** | 难度只影响 2 个维度 | 仅 `think_interval`（AI.gd:1865-1868）与资源交付倍率（RTSBattleManager.gd:2557-2559 / OnlineBattleManager.gd:313-317）；防线触发阈值与战术选择与难度无关 | EASY 与 HELL 战术同构，"更高难度"= 反应更快而非更聪明 |
| **P2** | 威胁无记忆 | 敌军离开视野压力立即归零（DefenseThreatModel.gd:89、:143-144），仅主城掉血有 8s 记忆（:137） | 诱敌/骚扰可把防线拉空；`tracks` 结构已具备但未用于衰减记忆 |
| **P2** | 注释与实现漂移 | `AI.gd:1936` 写"第 1 阶段只读账本"但 WorkerDirector 已接管补农/采集；`AIDefense.gd:549` 说墙先于塔但 `prio` 实际塔先（:493/:2049） | 误判回滚范围与优先级 |
| **P2** | 约定式 meta 无常量表 | `ai_home_guard/ai_wall_guard/ai_resource_guard/ai_harass/ai_transporting/ai_escorting/ai_role/ai_ladder…` 跨 5 个文件共享，仅守墙 5 个定义为常量（AI.gd:202-206） | 拼写漂移静默失效 |
| **P2** | 半途的预留接口 | `DefenseThreatModel.sectors/tracks` 全仓无消费者（DefenseThreatModel.gd:315-323）；`DefenseContext.build/assign_builders` 无人调用（DefenseContext.gd:11-13） | 增加理解成本，迁移停滞 |

### 4.2 改进路线（按投入产出排序）

**阶段 A：低成本清理（约 1~2 天，零行为变更）**

1. 删除死代码：`decide()`、旧防线 5 函数、`_legacy_allocate_workers`；同步清理 `AI.gd:83-85` 的孤儿字段。
2. 修正 3 处反向注释（AI.gd:1936、AIDefense.gd:549/474）。
3. 建 `AIMetaDefs` 常量表，替换 20+ 处重复兵种/建筑排除表。
4. 给 `AIWallPlanner` / `AILadderSiege` 接上 `_late_game_scale()` 降频（改动点小、后期收益直接）。
5. 联机 AI 的 `randi/randf_range` 全部换成 `SimRandom`，让指令回放在联机 AI 局成立。

**阶段 B：结构拆分（约 1 周，需回归验证）**

6. `AI.gd` 按职责拆为 `AIEconomy / AIMilitary / AICommand / AIDiplomacy / AIDebugPanel` 五个子模块（与现有 5 个专案模块同构，`RefCounted` + `setup(self)`），主类只保留 decide 调度与状态持有。
7. 把"预算预留链"（升时代/投石机/重装科技三种 reserve 挂在 `can_afford*` 出口，AI.gd:1249-1296）显式化为 `ReserveBudget` 对象，杜绝绕过。
8. 抽出 `_state_development` / `_state_assault` 的公共尾段为 `_common_late_tick()`。
9. 私有成员访问改为显式接口（模块只依赖 `AIController` 的公共方法），把运行时错误提前到静态检查。

**阶段 C：行为深化（约 1~2 周）**

10. 难度外置为参数表：思考间隔、防线触发阈值（12/6/2）、侦察频率、战术触发条件、资源倍率都进表，让 HELL 真正"更聪明"而不只是"更快"。
11. 威胁记忆化：用现有 `tracks` 做 5~10s 衰减记忆，避免被诱敌拉空防线。
12. 战术执行改为"意图 → 选择 → 执行"三段：`update_tactic` 只产生意图，执行器带取消/超时，消除 `await` 竞态。

**阶段 D：验证体系（与 A 并行即可启动）**

13. 固定种子自对弈回归：N 局 × 固定地图/种子，比对建造序列、首攻时间、胜负分布，作为行为回归基线。
14. 决策耗时基线：聚合 `user://ai_decide.log` 的 15 段耗时，设阈值告警（现在只有 >80ms 才记一条，无趋势）。
15. 面板字段快照测试：`update_debug_label` 输出的关键状态做断言，防止重构时静默改行为。

### 4.3 总体评价

- **工程化程度高于同类项目**：多层节流（难度基频 / 规模倍率 / 7ms 帧切片 / 成本自适应 / 帧级令牌）、确定性双轨、`ai_decide.log` 剖析、随局调试面板，说明作者是"按线上卡顿数据改 AI"而非拍脑袋。
- **行为覆盖面罕见**：经济（采集/贸易/仓储/修理）、军事（克制/攻城武器/爬梯/渡水/海军/登城守墙）、防御（三套防线方案 + 四级降级）、外交（FFA 结盟/进贡/背叛）、侦察迷雾全部有实现，且都遵守玩家同款规则（无作弊视野、无资源作弊）。
- **主要债务集中在三处**：① 6.2k 行上帝对象 + 死代码；② 硬编码表与约定式 meta 缺少单一事实源；③ 确定性双轨与联机 AI 的 RNG 不一致，导致回放不可信。
- 结论：**架构方向正确、局部实现过度耦合**。按阶段 A→B 推进可在两周内把可维护性提升一个档次，且不改变现有 AI 行为；阶段 C 才是"让 AI 更强"的真正入口。

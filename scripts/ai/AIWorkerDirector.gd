# scripts/ai/AIWorkerDirector.gd
# WorkerDirector：统一补农、采集、建造/修理、逃跑与打猎的农民调度。
# 当前阶段：补农、基础采集、建造者租约、逃跑接管；打猎仍由旧入口派单。
class_name AIWorkerDirector
extends RefCounted
const AIClockScript = preload("res://scripts/ai/core/AIClock.gd")

const ROLE_IDLE: int = 0
const ROLE_GATHER: int = 1
const ROLE_HAULER: int = 2
const ROLE_BUILDER: int = 3
const ROLE_REPAIRER: int = 4
const ROLE_FLEE: int = 5
const ROLE_GARRISON: int = 6
const ROLE_HUNT: int = 7

const ROLE_NAMES: Array = ["IDLE", "GATHER", "HAULER", "BUILDER", "REPAIRER", "FLEE", "GARRISON", "HUNT"]
const TICK_INTERVAL: float = 1.0
const LOG_INTERVAL: float = 5.0
const TRAIN_COOLDOWN: float = 1.5
const BUILDER_LEASE: float = 90.0
const BUILDER_ASSIGN_GRACE: float = 8.0

var ai = null
# P3.3：模块内计时器统一用 AIClock（按帧推进，不再自己维护浮点计时）。
var _clock = null
var _workers: Dictionary = {}   # uid -> snapshot + unit
var _last_train_at: float = -999.0
var _last_train_block: String = ""
var _rebalance_count: int = 0
var _last_rebalance_at: float = -1.0
var _last_rebalance_moved: int = 0
var _last_gather_quota: Dictionary = {}
var _last_gather_current: Dictionary = {}
var _no_path_streak: Dictionary = {}
var _stationary_work_streak: Dictionary = {}
var _last_no_path_workers: int = 0
# uid -> 逃跑前的资源点；危险解除后优先回到原资源点。
var _flee_resume: Dictionary = {}
# uid -> {unit, building, kind, source, created_at, assigned_at, expires_at}
var _builder_reservations: Dictionary = {}
# 建造请求：在没有空闲建造者时先记账，避免每个调用点各自重试。
var _build_requests: Dictionary = {}
var _processing_build_request: bool = false
const BUILD_REQUEST_TTL: float = 30.0
const BUILD_REQUEST_TRIES: int = 3
# 每次重排最多改派 2 人：一次把 10 个农民全部换资源会导致现场像“集体抖动”，
# 而且下个采样点库存变化后配额又会反向跳。
const REBALANCE_MOVES_PER_TICK: int = 2

func setup(controller) -> void:
	ai = controller
	_clock = AIClockScript.new()
	_clock.add("tick", TICK_INTERVAL)
	_clock.add("log", LOG_INTERVAL)

func tick(delta: float) -> void:
	if ai == null:
		return
	if _clock == null:
		return
	_clock.advance(delta)
	if not _clock.due("tick"):
		return
	_sync_roster()
	_release_finished_builders()
	_ensure_dedicated_builders()
	_update_flee()
	if _clock.due("log"):
		_log_metrics()

# 每 3 秒由 AI.gd 的 allocate_workers() 调用。
# 这里接管补农、空闲农民分配、满仓资源改派和周期性配额重排。
func allocate() -> void:
	if ai == null or ai.battle == null:
		return
	ai._worker_threat_cache.clear()
	_sync_roster()
	var workers: Array = _live_workers()
	ai.desired_worker_count = _worker_target_count()
	_recover_stuck_gatherers(workers)
	_recover_stationary_workers(workers)
	_trim_excess_builders(workers)

	# 食物/稀缺资源救急仍然复用旧实现，第 3 阶段再收编。
	_ports.worker.force_food_workers(workers)
	_ports.worker.emergency_rebalance(workers)

	ensure_worker_count(workers)
	_assign_idle(workers)
	_reassign_full(workers)
	_periodic_rebalance(workers)
	_process_build_requests()

# 补农唯一入口：先保底，再补到阶段目标。
# 返回是否成功排入一个农民。
func ensure_worker_count(workers: Array = []) -> bool:
	if ai == null or ai.battle == null:
		return false
	if workers.is_empty():
		_sync_roster()
		workers = _live_workers()
	var live: int = workers.size()
	var queued: int = _count_queued_workers()
	var total: int = live + queued
	var floor_count: int = _worker_floor_count()
	var target: int = _worker_total_target()

	if total >= target:
		_last_train_block = "at_target"
		return false
	if total < floor_count:
		# 保底优先：不受食物告急、资源满仓、建造预留限制。
		return _try_train_worker("floor")
	if _ctx.food_emergency():
		_last_train_block = "food_crisis"
		return false
	# 资源满仓时不再加农民是常规经济策略；但测试模式（上限被钉到百万）下
	# 资源永远"满仓"，这条会把农民卡死在 4 个，必须跳过。
	if _ctx.all_gather_resources_full() and not _ctx.test_mode_rich():
		_last_train_block = "all_full"
		return false
	return _try_train_worker("target")

func _try_train_worker(reason: String) -> bool:
	if ai == null or ai.battle == null:
		return false
	var now: float = float(_ctx.game_time())
	if now - _last_train_at < TRAIN_COOLDOWN:
		_last_train_block = "cooldown"
		return false
	if not _ctx.can_afford(10):
		_last_train_block = "no_food"
		return false
	if not _ports.recruit.can_train_with_queue():
		_last_train_block = "population"
		return false
	_ports.recruit.produce(10, "worker.train_peasant")
	_last_train_at = now
	_last_train_block = "trained_" + reason
	return true

func _count_build_orders() -> int:
	var n: int = 0
	for uid in _workers:
		var w = _workers[uid].get("unit")
		if w != null and is_instance_valid(w) and String(w.current_order) == "build":
			n += 1
	return n

# 建造者不得超过总农民的 35%（至少留 2 个，最多 5 个），
# 否则容易出现“10/12 个农民都在建造、采集人数为 0”的经济停摆。
# 农民显示“采集中”但既没有有效资源目标、也没有 A* 路径时，连续两轮
# （约 6 秒）恢复为空闲，让 _assign_idle 重新派单；否则会永久站着。
func _recover_stuck_gatherers(workers: Array) -> void:
	var no_path := 0
	for w in workers:
		if not is_instance_valid(w) or w.health <= 0:
			continue
		if String(w.current_order) != "gather":
			_no_path_streak.erase(w.get_instance_id())
			continue
		var uid: int = w.get_instance_id()
		var tgt = w.current_target
		var valid_target: bool = tgt != null and is_instance_valid(tgt) and tgt is WorldResource
		var mv = w.get("_movement")
		var no_route := false
		if mv != null:
			no_route = mv.astar_path.is_empty() and not bool(mv._pending_path) \
					and not bool(mv.move_path_failed)
		if not valid_target or (no_route and w.global_position.distance_to(tgt.global_position) > 2.0 \
				and (not w.has_method("_combat_edge_distance") or w._combat_edge_distance(tgt) > 2.0)):
			no_path += 1
			_no_path_streak[uid] = int(_no_path_streak.get(uid, 0)) + 1
			if int(_no_path_streak[uid]) >= 2:
				_no_path_streak.erase(uid)
				w.current_order = ""
				w.current_target = null
				if mv != null:
					mv.stop()
		else:
			_no_path_streak.erase(uid)
	_last_no_path_workers = no_path

# 有任务但原地不动：路径可能没报错，但单位卡在障碍/岸边。连续 2 个分配周期
# （约 6 秒）没有接近目标就释放任务，下一轮会重新找资源/工地。
func _recover_stationary_workers(workers: Array) -> void:
	for w in workers:
		if not is_instance_valid(w) or w.health <= 0:
			continue
		var uid: int = w.get_instance_id()
		var order := String(w.current_order)
		if order == "" or order == "idle" or order == "deliver":
			_stationary_work_streak.erase(uid)
			continue
		var tgt = w.current_target
		if (tgt == null or not is_instance_valid(tgt)) and int(w.get("_work_target_id")) != -1:
			tgt = instance_from_id(int(w.get("_work_target_id")))
		if tgt == null or not is_instance_valid(tgt):
			_stationary_work_streak.erase(uid)
			continue
		var d: float = w._combat_edge_distance(tgt) if w.has_method("_combat_edge_distance") \
				else w.global_position.distance_to(tgt.global_position)
		var active: bool = false
		if order == "gather" and tgt is WorldResource:
			active = d <= 1.35
		elif order in ["build", "repair"] and tgt is Building:
			active = d <= 2.8 and (tgt.build_timer > 0.0 or tgt.health < tgt.max_health)
		var mv = w.get("_movement")
		# 正在排队等 A* 不是“卡住”；如果这时释放任务，会立刻重发新寻路请求，
		# 形成 path_pending → 重派 → 更多 pending 的恶性循环。
		if mv != null and bool(mv._pending_path):
			_stationary_work_streak.erase(uid)
			continue
		var speed: float = w.velocity.length() if w is CharacterBody3D else 0.0
		if active or speed >= 0.2:
			_stationary_work_streak.erase(uid)
			continue
		_stationary_work_streak[uid] = int(_stationary_work_streak.get(uid, 0)) + 1
		if int(_stationary_work_streak[uid]) < 2:
			continue
		_stationary_work_streak.erase(uid)
		if order == "build" and _builder_reservations.has(uid):
			_builder_reservations.erase(uid)
			if w.has_method("_finish_work"):
				w._finish_work()
		else:
			w.current_order = ""
			w.current_target = null
			w._work_target_id = -1
			if mv != null:
				mv.stop()

func _trim_excess_builders(workers: Array) -> void:
	var early_boom: bool = _ctx != null and float(_ctx.game_time()) < 480.0
	# 与 acquire_builder 的 40% 上限保持一致，否则刚借出去的建造农民会被这里立刻收回。
	var cap: int = clampi(int(ceil(float(workers.size()) * 0.4)), 3, 10 if early_boom else 8)
	var building_workers: Array = []
	for w in workers:
		if not is_instance_valid(w) or w.health <= 0:
			continue
		var tgt = w.current_target
		# 目标可能已经被释放（建筑被拆/单位死亡），先判有效再判类型，
		# 否则会报 "Left operand of 'is' is a previously freed instance"。
		var on_build_target: bool = tgt != null and is_instance_valid(tgt) and tgt is Building and tgt.build_timer > 0.0
		if String(w.current_order) == "build" or on_build_target:
			building_workers.append(w)
	if building_workers.size() <= cap:
		return
	building_workers.sort_custom(func(a, b):
		return _builder_reservations.has(a.get_instance_id()) and not _builder_reservations.has(b.get_instance_id())
	)
	for i in range(cap, building_workers.size()):
		var w = building_workers[i]
		var uid: int = w.get_instance_id()
		_builder_reservations.erase(uid)
		if w.has_method("_finish_work"):
			w._finish_work()
		else:
			w.current_order = ""
			w.current_target = null
			w._work_target_id = -1

# 建造/修理统一从这里领取农民。
# critical=true 时允许从正在采集的农民里抽 1 个，用于民居/兵营紧急重建。
func acquire_builder(pos: Vector3, critical: bool = false, max_dist: float = 60.0,
		source: String = "build") -> Army:
	if ai == null or ai.battle == null:
		return null
	_sync_roster()
	_release_finished_builders()
	var build_workers: int = maxi(_count_build_orders(), _builder_reservations.size())
	var early_boom: bool = _ctx != null and float(_ctx.game_time()) < 480.0
	# 建造者上限 40%（原来 25%）：8 个农民时只能派 2 人，5 个工地根本不够，
	# 实测出现 255 次"想救停工工地但拿不到农民"。最少 3 人、最多 8 人（前期）。
	# 建造者上限 = 40%（约等于 15 采集 : 10 建造 的 3:2 比例），硬顶 10，
	# 保证 5~6 个工地同时在建时每个工地都有农民。
	var builder_cap: int = clampi(int(ceil(float(_workers.size()) * 0.4)), 3, 10 if early_boom else 8)
	# 资源富余时把更多农民转成建造者：钱花不出去时，采集的边际收益是 0，
	# 把一半农民压到工地才能把资源换成建筑（硬顶 12，保留一半采集）。
	if _ctx != null and _ctx.rich_throughput():
		builder_cap = maxi(builder_cap, clampi(int(ceil(float(_workers.size()) * 0.5)), 4, 12))
		if _ctx.test_mode_rich():
			builder_cap = maxi(builder_cap, clampi(int(ceil(float(_workers.size()) * 0.6)), 6, 14))
	if build_workers >= builder_cap and (not critical or build_workers >= builder_cap + 2):
		return null
	var now: float = float(_ctx.game_time())
	var best = null
	var best_priority: int = 99
	var best_dist: float = INF
	var best_score: float = INF
	var max_dist_sq: float = max_dist * max_dist
	for uid in _workers:
		if _builder_reservations.has(uid):
			continue
		var rec: Dictionary = _workers[uid]
		var w = rec.get("unit")
		if w == null or not is_instance_valid(w) or w.health <= 0 or not w.can_move:
			continue
		if _ctx.worker_is_fleeing(w) or _is_garrisoned(w):
			continue
		if String(w.current_order) == "build":
			continue
		if _ports.command.has_claim(w):
			# 农民自己的采集/建造占用不是敌对占用，允许建造请求临时接管。
			if String(_ports.command.source_of(w)) != "worker":
				continue
		var order: String = String(w.current_order)
		var work_id: int = int(w.get("_work_target_id"))
		var priority: int = 99
		if w.has_meta("ai_dedicated_builder"):
			priority = -1
		elif order == "" or order == "idle":
			priority = 0
		elif order == "gather" and work_id == -1:
			priority = 1
		elif critical and order == "gather":
			priority = 2
		if priority > 2:
			continue
		if priority == 2 and not critical:
			continue
		var d: float = w.global_position.distance_squared_to(pos)
		if d > max_dist_sq:
			continue
		# 抽正在采集的农民时，优先抽自“库存充足”的资源，别把低库存资源的
		# 最后几个采集者抽走；紧张度是 1 - 资源比例，按优先级分组内比较。
		var tension: float = 0.0
		if priority > 0:
			var rk: String = _worker_gather_type(w)
			if rk != "":
				tension = clampf(1.0 - float(_ctx.resource_ratio(rk)), 0.0, 1.0)
		var score: float = float(priority) * 1000.0 + sqrt(d) * 0.01 + tension * 4.0
		if best == null or score < best_score:
			best = w
			best_priority = priority
			best_dist = d
			best_score = score
	if best == null:
		return null
	# 关键建造可以打断“正在采集”的农民；普通建造只拿空闲/未锁定目标的农民。
	if best_priority >= 2:
		if best.has_method("_detach_from_building"):
			best._detach_from_building()
		if best.has_method("stop_movement"):
			best.stop_movement()
		best.current_order = ""
		best.current_target = null
		best._work_target_id = -1
	var uid: int = best.get_instance_id()
	_builder_reservations[uid] = {
		"unit": best,
		"building": null,
		"kind": "repair" if source.begins_with("repair") else "build",
		"source": source,
		"created_at": now,
		"assigned_at": -1.0,
		"expires_at": now + BUILDER_LEASE,
	}
	return best

# 只查询、不占租约；供 AIDefense 建墙前判断是否值得发起建造。
func has_available_builder(pos: Vector3, critical: bool = false, max_dist: float = 60.0) -> bool:
	if ai == null:
		return false
	_sync_roster()
	var max_sq: float = max_dist * max_dist
	for uid in _workers:
		if _builder_reservations.has(uid):
			continue
		var w = _workers[uid].get("unit")
		if w == null or not is_instance_valid(w) or w.health <= 0 or not w.can_move:
			continue
		if _ctx.worker_is_fleeing(w) or _is_garrisoned(w):
			continue
		var order: String = String(w.current_order)
		if order == "build":
			continue
		if not critical and order == "gather" and int(w.get("_work_target_id")) != -1:
			continue
		if w.global_position.distance_squared_to(pos) <= max_sq:
			return true
	return false

func request_build(building_id: int, pos: Vector3, facing: Vector3, critical: bool, source: String) -> void:
	if ai == null:
		return
	var key: String = "%d:%d:%d" % [building_id, roundi(pos.x), roundi(pos.z)]
	if _build_requests.has(key):
		return
	var now: float = float(_ctx.game_time()) if ai.battle != null else 0.0
	_build_requests[key] = {
		"building_id": building_id,
		"pos": pos,
		"facing": facing,
		"critical": critical,
		"source": source,
		"created_at": now,
		"tries": 0,
	}

func is_processing_build_request() -> bool:
	return _processing_build_request

func _build_request_priority(req: Dictionary) -> int:
	var bid: int = int(req.get("building_id", -1))
	if bid == 21: return 0      # 兵营
	if bid == 28: return 1      # 民居
	if bid in [25, 26, 27]: return 3  # 塔/墙
	return 2

func _process_build_requests() -> void:
	if _processing_build_request or _build_requests.is_empty() or ai == null or ai.battle == null:
		return
	var now: float = float(_ctx.game_time())
	var keys: Array = _build_requests.keys()
	# 兵营优先于民居/城墙；否则大量低优先级请求会把 3 次重试机会吃光。
	keys.sort_custom(func(a, b):
		return _build_request_priority(_build_requests[a]) < _build_request_priority(_build_requests[b])
	)
	for key in keys:
		if not _build_requests.has(key):
			continue
		var req: Dictionary = _build_requests[key]
		if now - float(req.created_at) > BUILD_REQUEST_TTL or int(req.tries) >= BUILD_REQUEST_TRIES:
			_build_requests.erase(key)
			continue
		if not has_available_builder(req.pos, bool(req.critical), 60.0):
			continue
		_processing_build_request = true
		var ok: bool = _ports.build.build(int(req.building_id), req.pos, req.facing)
		_processing_build_request = false
		if ok:
			_build_requests.erase(key)
		else:
			req.tries = int(req.tries) + 1
			_build_requests[key] = req

func on_builder_assigned(builder, building, kind: String = "") -> void:
	if builder == null or not is_instance_valid(builder):
		return
	var uid: int = builder.get_instance_id()
	if not _builder_reservations.has(uid):
		return
	var rec: Dictionary = _builder_reservations[uid]
	rec["building"] = building
	if kind != "":
		rec["kind"] = kind
	rec["assigned_at"] = float(_ctx.game_time()) if ai != null and ai.battle != null else 0.0
	_builder_reservations[uid] = rec

func release_builder(builder, reason: String = "") -> void:
	if builder == null:
		return
	_builder_reservations.erase(builder.get_instance_id())

func _release_finished_builders() -> void:
	if _builder_reservations.is_empty():
		return
	var now: float = float(_ctx.game_time()) if ai != null and ai.battle != null else 0.0
	for uid in _builder_reservations.keys():
		var rec: Dictionary = _builder_reservations[uid]
		var w = rec.get("unit")
		if w == null or not is_instance_valid(w) or w.health <= 0:
			_builder_reservations.erase(uid)
			continue
		var b = rec.get("building")
		if b != null:
			if not is_instance_valid(b) or b.health <= 0:
				_builder_reservations.erase(uid)
				continue
			var working: bool = b.build_timer > 0.0 or (b.has_method("is_under_repair") and b.is_under_repair())
			if not working and now - float(rec.get("assigned_at", -1.0)) > BUILDER_ASSIGN_GRACE:
				_builder_reservations.erase(uid)
				if String(w.current_order) == "build" and w.has_method("_finish_work"):
					w._finish_work()
				continue
			# 已指派但农民没有真正进入施工/修理（寻路失败、命令被覆盖），释放租约。
			if now - float(rec.get("assigned_at", -1.0)) > BUILDER_ASSIGN_GRACE:
				var kind: String = String(rec.get("kind", "build"))
				if kind == "build" and String(w.current_order) != "build":
					_builder_reservations.erase(uid)
					continue
				if kind == "repair" and not (b.has_method("is_under_repair") and b.is_under_repair()):
					_builder_reservations.erase(uid)
					continue
		elif now - float(rec.get("created_at", now)) > BUILDER_ASSIGN_GRACE:
			# 拿到农民但建造没落地（资源/校验失败），尽快释放，避免锁死。
			_builder_reservations.erase(uid)
			continue
		if now > float(rec.get("expires_at", now + BUILDER_LEASE)):
			# 农民确实还在施工/修理时续租，不能把仍在干活的建造者从账本里丢掉：
			# 丢租约后 WorkerDirector 会认为他空闲，但他 current_order 仍是 build，
			# 最终出现“12 个农民里 10 个角色是 BUILDER、采集人数为 0”。
			if b != null and is_instance_valid(b) \
					and (b.build_timer > 0.0 or (b.has_method("is_under_repair") and b.is_under_repair())) \
					and String(w.current_order) == "build":
				rec["expires_at"] = now + BUILDER_LEASE
				_builder_reservations[uid] = rec
			else:
				_builder_reservations.erase(uid)
				if String(w.current_order) == "build" and w.has_method("_finish_work"):
					w._finish_work()

func has_builder_reservation(builder) -> bool:
	return builder != null and _builder_reservations.has(builder.get_instance_id())

# 测试模式专用：固定一批「专职建造者」。
# 普通农民建完一处会被派回资源点，下一处工地又要走几十米，实测单座建筑
# 从开工到完成平均 40 秒以上，大半时间在赶路。专职建造者建完就待在主城附近，
# 下一处工地几步就到，能把建造速度直接拉起来。
func _ensure_dedicated_builders() -> void:
	if _ctx == null or not _ctx.test_mode_rich():
		return
	var want: int = 6
	var have: int = _count_dedicated_builders()
	if have >= want:
		return
	var castle = _ctx.castle()
	var home: Vector3 = castle.global_position + Vector3(0, 0, -4) if castle != null and is_instance_valid(castle) else Vector3.ZERO
	for w in _live_workers():
		if have >= want:
			break
		if w == null or not is_instance_valid(w) or w.health <= 0:
			continue
		if w.has_meta("ai_dedicated_builder"):
			continue
		if String(w.current_order) == "build":
			continue
		w.set_meta("ai_dedicated_builder", true)
		have += 1
		if home != Vector3.ZERO and w.global_position.distance_to(home) > 12.0:
			if w.has_method("move_to"):
				w.move_to(home)

func _live_workers() -> Array:
	var result: Array = []
	for uid in _workers:
		var rec: Dictionary = _workers[uid]
		var unit = rec.get("unit")
		if unit != null and is_instance_valid(unit) and unit.health > 0:
			result.append(unit)
	return result

# 只读扫描角色；同时同步 desired_worker_count。
func _sync_roster() -> void:
	var now: float = 0.0
	if ai.battle != null:
		now = float(_ctx.game_time())
	ai.desired_worker_count = _worker_target_count()
	var seen: Dictionary = {}
	for entity in _ctx.cached_armies():
		if not is_instance_valid(entity) or not (entity is Army) or entity.health <= 0:
			continue
		if int(entity.entity_id) != 10:
			continue
		if not _belongs(entity):
			continue
		var uid: int = entity.get_instance_id()
		# 交给 WorkerDirector 管理的农民不再自己“就近找资源”。否则农民放弃远处石矿后
		# 会立刻被身边的木头吸走，绕过配额重排，看起来就是刚派去石头又马上跑回木头。
		entity.set_meta("ai_managed_worker", true)
		seen[uid] = {
			"unit": entity,
			"role": _classify(entity, now),
			"order": String(entity.current_order),
			"target": _target_desc(entity.current_target),
			"pos": entity.global_position,
		}
	_workers = seen

func _classify(worker, now: float) -> int:
	if worker.has_meta("ai_flee_until") and now < float(worker.get_meta("ai_flee_until")):
		return ROLE_FLEE
	if _is_garrisoned(worker):
		return ROLE_GARRISON
	if worker.has_meta("ai_dedicated_builder"):
		return ROLE_BUILDER
	var order: String = String(worker.current_order)
	# 空任务但残留 current_target 的农民以前会被误算成采集/建造，
	# 玩家点开看到“空闲”，统计里却不算空闲。空 order 一律先按空闲处理。
	if order == "" or order == "idle":
		if _builder_reservations.has(worker.get_instance_id()):
			return ROLE_BUILDER
		return ROLE_IDLE
	var tgt = worker.current_target
	if String(worker.current_order) == "build":
		return ROLE_BUILDER
	if String(worker.current_order) == "deliver":
		return ROLE_HAULER
	if tgt != null and is_instance_valid(tgt):
		if tgt is WorldResource:
			return ROLE_GATHER
		if tgt is Building and tgt.health > 0 and tgt.build_timer > 0.0:
			return ROLE_BUILDER
		if tgt is Army and _is_animal_target(tgt):
			return ROLE_HUNT
	return ROLE_IDLE

# 第 4 阶段：逃跑由 Director 统一接管。
# 危险靠近时先记录原资源点，再按“有货交付、无货远离”处理；危险解除后回原资源点。
func _update_flee() -> void:
	if ai == null or ai.battle == null:
		return
	var now: float = float(_ctx.game_time())
	for uid in _workers.keys():
		var rec: Dictionary = _workers[uid]
		var w = rec.get("unit")
		if w == null or not is_instance_valid(w) or w.health <= 0:
			_flee_resume.erase(uid)
			continue
		if _is_garrisoned(w):
			continue
		var danger = _nearest_enemy(w.global_position, 8.0)
		if danger != null:
			if w.has_meta("ai_flee_until") and now < float(w.get_meta("ai_flee_until")):
				continue
			var tgt = w.current_target
			if is_instance_valid(tgt) and tgt is WorldResource:
				_flee_resume[uid] = tgt
			elif not _flee_resume.has(uid):
				_flee_resume[uid] = null
			w.set_meta("ai_flee_until", now + 9.0)
			var has_cargo: bool = false
			for rk in ["gold", "wood", "stone", "food", "oil"]:
				if int(w.cargo.get(rk, 0)) > 0:
					has_cargo = true
					break
			if has_cargo:
				if w.current_order != "deliver" and w.current_order != "move" and w.has_method("_return_to_deliver"):
					w.call("_return_to_deliver")
			elif String(w.current_order) != "move":
				var away: Vector3 = w.global_position - danger.global_position
				away.y = 0.0
				if away.length_squared() < 0.01:
					away = Vector3.RIGHT
				var flee_pos: Vector3 = w.global_position + away.normalized() * 6.0
				var half_limit: float = RTSConfig.MAP_SIZE / 2.0 - 3.0
				flee_pos.x = clampf(flee_pos.x, -half_limit, half_limit)
				flee_pos.z = clampf(flee_pos.z, -half_limit, half_limit)
				w.move_to(flee_pos)
		elif w.has_meta("ai_flee_until") and now >= float(w.get_meta("ai_flee_until")):
			w.remove_meta("ai_flee_until")
			var resume = _flee_resume.get(uid)
			if is_instance_valid(resume) and resume is WorldResource:
				var rk: String = String(resume.resource_type)
				if _ctx.resource_ratio(rk) < _ctx.pressure_threshold():
					w.gather_at(resume)
			_flee_resume.erase(uid)

func _nearest_enemy(pos: Vector3, radius: float):
	if ai == null or ai.battle == null or not _ctx.battle_has_method("get_nearby_enemies"):
		return null
	var w = null
	for e in _ctx.nearby_enemies(pos, radius, ai.my_team, ai.my_peer_id, true):
		if not (e is Army) or e.health <= 0:
			continue
		if _is_animal_target(e):
			continue
		if _belongs(e):
			continue
		w = e
		break
	return w

func _is_garrisoned(worker) -> bool:
	var gb = worker.get("_garrison_building")
	if gb != null and gb.get_ref() != null:
		return true
	var sgb = worker.get("_soldier_garrison_building")
	return sgb != null and sgb.get_ref() != null

func _is_animal_target(target) -> bool:
	var at = target.get("_animal_type")
	return at != null and str(at) != ""

func _target_desc(target) -> String:
	if target == null or not is_instance_valid(target):
		return "-"
	if target is WorldResource:
		return "res:" + String(target.resource_type)
	if target is Building:
		return "b:%d" % int(target.entity_id)
	if target is Army:
		return "u:%d" % int(target.entity_id)
	return "?"

func _count_queued_workers() -> int:
	var total: int = 0
	for entity in _ctx.cached_buildings():
		if not is_instance_valid(entity) or not (entity is Building) or entity.health <= 0:
			continue
		if not _belongs(entity):
			continue
		for pid in entity.production_queue:
			if int(pid) == 10:
				total += 1
	return total

func _worker_total_target() -> int:
	return _worker_target_count()

func _count_dedicated_builders(workers: Array = []) -> int:
	var arr: Array = workers if not workers.is_empty() else _live_workers()
	var n: int = 0
	for w in arr:
		if w != null and is_instance_valid(w) and w.has_meta("ai_dedicated_builder"):
			n += 1
	return n

func _worker_target_count() -> int:
	# 农民目标 25 = 15 采集 + 10 建造（3:2）。建造者上限同步放宽到 10（40%），
	# 这样 5~6 个工地同时在建时也不会全部等农民（实测"在建上限"477 次拒绝）。
	if _ctx != null and _ctx.test_mode_rich():
		return 25
	if _phase_v() >= 1:
		return 25
	return 12

func _worker_floor_count() -> int:
	if _phase_v() >= 2:
		return 8
	if _phase_v() == 1:
		return 6
	return 4

# 空闲农民必须有采集目标；已经采着的农民不重排，避免每 3 秒目标抖动。
func _assign_idle(workers: Array) -> void:
	# 每轮最多派 4 个空闲农民，避免所有农民同一帧集中请求 A* 打爆寻路队列。
	var assigned: int = 0
	for w in workers:
		if assigned >= 4:
			break
		if not is_instance_valid(w) or w.health <= 0:
			continue
		if w.has_meta("ai_dedicated_builder"):
			continue
		if _ctx.worker_is_fleeing(w):
			continue
		if w.has_meta("ai_flee_until"):
			w.remove_meta("ai_flee_until")
		if String(w.current_order) == "" or String(w.current_order) == "idle":
			# 有些空闲农民会残留 current_target；直接重新找资源，让它真正动起来。
			if w.current_target != null:
				w.current_target = null
				w._work_target_id = -1
			var weights: Dictionary = _ctx.worker_resource_weights()
			if weights.is_empty():
				continue
			# 有配额时先补缺口最大的资源，避免空闲农民又一次被最近木头吸走。
			var target = _pick_quota_resource(w)
			if target == null:
				target = _ctx.find_best_resource_for_worker(w, weights)
			if target != null:
				w.gather_at(target)
				assigned += 1

func _pick_quota_resource(worker) -> WorldResource:
	if _last_gather_quota.is_empty() or worker == null:
		return null
	var current: Dictionary = _gather_target_counts()
	var best_rk: String = ""
	var best_gap: float = -1.0
	for rk in _last_gather_quota:
		var gap: float = float(_last_gather_quota[rk]) - float(current.get(rk, 0))
		if gap > best_gap:
			best_gap = gap
			best_rk = String(rk)
	if best_rk == "" or best_gap < 0.5:
		return null
	return _ctx.find_best_resource_for_worker(worker, {best_rk: 100})

# 已满仓资源接近满仓时，不再让农民继续往这个池子里送。
func _reassign_full(workers: Array) -> void:
	var full_types: Array = []
	for rk in ["gold", "wood", "stone", "food"]:
		if _ctx.resource_ratio(rk) >= _ctx.pressure_threshold():
			full_types.append(rk)
	if full_types.is_empty():
		return
	var alt_weights: Dictionary = _ctx.worker_resource_weights()
	if alt_weights.is_empty():
		return
	for w in workers:
		if not is_instance_valid(w) or w.health <= 0:
			continue
		if w.has_meta("ai_dedicated_builder"):
			continue
		if _ctx.worker_is_fleeing(w) or String(w.current_order) == "deliver":
			continue
		var tgt = w.current_target
		if not (is_instance_valid(tgt) and tgt is WorldResource):
			continue
		if not (String(tgt.resource_type) in full_types):
			continue
		var alt = _ctx.find_best_resource_for_worker(w, alt_weights)
		if alt != null and not (String(alt.resource_type) in full_types):
			w.gather_at(alt)

# 每 5 次分配（约 15 秒）按资源缺口做一次小幅配额重排。
func _periodic_rebalance(workers: Array) -> void:
	ai.allocate_timers += 1
	if ai.allocate_timers <= 5:
		return
	_ports.worker.consider_warehouse_near_farmer()
	ai.allocate_timers = 0
	var res: Dictionary = _ctx.resources()
	var limits: Dictionary = _ctx.limits()
	var phase_weights: Dictionary = _ctx.worker_resource_weights()
	var scarcity: Dictionary = {}
	var total_weight: float = 0.0
	for rk in ["gold", "wood", "stone", "food"]:
		var pct: float = float(res.get(rk, 0)) / maxf(float(limits.get(rk, 500)), 1.0)
		var base: float = maxf(0.05, 1.0 - pct) if pct <= 0.9 else 0.0
		scarcity[rk] = base * float(phase_weights.get(rk, 1.0))
		total_weight += float(scarcity[rk])
	if total_weight <= 0.0:
		return
	var gather_workforce: float = float(maxi(1, workers.size() - _count_build_orders() - _count_dedicated_builders(workers)))
	var new_quota: Dictionary = {}
	for rk in scarcity:
		new_quota[rk] = float(scarcity[rk]) / total_weight * gather_workforce
	# 指数平滑：资源库存会随采集来回波动，配额如果跟着瞬间跳，
	# 农民会被一会儿全派去石头、一会儿全派去木头。平滑后只做小幅修正。
	if not _last_gather_quota.is_empty():
		for rk in new_quota:
			new_quota[rk] = lerpf(float(_last_gather_quota.get(rk, new_quota[rk])),
					float(new_quota[rk]), 0.5)
	# 每种未满资源至少保留 1 个采集者，避免“最缺的资源没人采”。
	for rk in new_quota:
		if int(_ctx.resource_ratio(rk) * 100.0) < 90 and float(new_quota[rk]) < 1.0:
			new_quota[rk] = 1.0
	var quota_sum: float = 0.0
	for rk in new_quota:
		quota_sum += float(new_quota[rk])
	if quota_sum > 0.0:
		for rk in new_quota:
			new_quota[rk] = float(new_quota[rk]) / quota_sum * gather_workforce
	if new_quota.is_empty():
		return
	var scarcity2 = new_quota # 兼容旧调试字段名
	_rebalance_count += 1
	_last_rebalance_at = float(_ctx.game_time())
	_last_gather_quota = scarcity2.duplicate()
	var moved: int = 0
	var current: Dictionary = {"gold": 0, "wood": 0, "stone": 0, "food": 0}
	var idle: Array = []
	for w in workers:
		if not is_instance_valid(w) or w.health <= 0:
			continue
		if w.has_meta("ai_dedicated_builder"):
			continue
		if _ctx.worker_is_fleeing(w) or _is_garrisoned(w) or String(w.current_order) == "build" \
				or _builder_reservations.has(w.get_instance_id()):
			continue
		var tgt = w.current_target
		if is_instance_valid(tgt) and tgt is WorldResource:
			var t: String = String(tgt.resource_type)
			if t in current:
				current[t] = int(current[t]) + 1
				if int(current[t]) > int(ceil(float(new_quota.get(t, 2.0)))):
					idle.append(w)
			else:
				idle.append(w)
		else:
			idle.append(w)
	for w in workers:
		if not is_instance_valid(w) or w.health <= 0 or _ctx.worker_is_fleeing(w):
			continue
		if String(w.current_order) != "deliver":
			continue
		for rk in ["gold", "wood", "stone", "food"]:
			if int(w.cargo.get(rk, 0)) > 0:
				current[rk] = int(current.get(rk, 0)) + 1
				if int(current[rk]) > int(ceil(float(new_quota.get(rk, 2.0)))):
					idle.append(w)
				break
	for w in idle:
		if not is_instance_valid(w) or w.health <= 0 or _ctx.worker_is_fleeing(w):
			continue
		var best_rk: String = ""
		var best_gap: float = -1.0
		for rk in new_quota:
			var gap: float = float(new_quota[rk]) - float(current.get(rk, 0))
			if gap > best_gap:
				best_gap = gap
				best_rk = String(rk)
		if best_rk == "":
			continue
		var target = _ctx.find_best_resource_for_worker(w, {best_rk: 100})
		if target != null:
			w.gather_at(target)
			current[best_rk] = int(current.get(best_rk, 0)) + 1
			moved += 1
			if moved >= REBALANCE_MOVES_PER_TICK:
				break
	_last_rebalance_moved = moved
	_last_gather_current = current.duplicate()

func _role_counts() -> Dictionary:
	var counts: Dictionary = {}
	for uid in _workers:
		var role: int = int(_workers[uid].get("role", ROLE_IDLE))
		counts[role] = int(counts.get(role, 0)) + 1
	return counts

func _format_role_counts(counts: Dictionary) -> String:
	var parts: Array = []
	for role in [ROLE_GATHER, ROLE_HAULER, ROLE_BUILDER, ROLE_REPAIRER, ROLE_FLEE, ROLE_GARRISON, ROLE_HUNT, ROLE_IDLE]:
		var n: int = int(counts.get(role, 0))
		if n > 0:
			parts.append("%s=%d" % [ROLE_NAMES[role], n])
	if parts.is_empty():
		return "-"
	return ",".join(parts)

func _log_metrics() -> void:
	if ai == null or ai.battle == null:
		return
	# 发布版不打印：6 个 AI 每 5 秒各一行，调试够用，正式局不需要这个开销。
	if not OS.is_debug_build():
		return
	var live: int = _workers.size()
	var queued: int = _count_queued_workers()
	var counts: Dictionary = _role_counts()
	var idle: int = int(counts.get(ROLE_IDLE, 0))
	var flee: int = int(counts.get(ROLE_FLEE, 0))
	var mode: String = "NORMAL"
	if live + queued <= _worker_floor_count():
		mode = "WORKER_CRISIS"
	elif _ctx.food_emergency():
		mode = "FOOD_CRISIS"
	elif _threat_level() >= 2:
		mode = "BASE_ALERT"
	print("[WORKER] t=%d pid=%d mode=%s live=%d queued=%d target=%d floor=%d idle=%d flee=%d builders=%d roles=%s train=%s block=%s" % [
		int(_ctx.game_time()), int(ai.my_peer_id), mode, live, queued,
		_worker_target_count(), _worker_floor_count(), idle, flee,
		_builder_reservations.size(), _format_role_counts(counts), _last_train_block,
		String(ai._last_spend_block)])

# P3.1 第四步：把农民当前角色以 uid→role 的形式交给 AI 登记进统一账本。
# 只上报"正在干活"的角色（IDLE 视为空闲、不占用），避免账本被无效占用塞满。
func worker_claims() -> Dictionary:
	var out: Dictionary = {}
	for uid in _workers.keys():
		var role: int = int(_workers[uid].get("role", ROLE_IDLE))
		if role == ROLE_IDLE:
			continue
		out[int(uid)] = role
	return out

func _worker_gather_type(w) -> String:
	var tgt = w.get("current_target")
	if tgt != null and is_instance_valid(tgt) and tgt is WorldResource:
		return String(tgt.resource_type)
	var cargo = w.get("cargo")
	if cargo is Dictionary:
		for rk in ["gold", "wood", "stone", "food", "oil"]:
			if int(cargo.get(rk, 0)) > 0:
				return rk
	var last = w.get("last_resource_target")
	if last != null and is_instance_valid(last) and last is WorldResource:
		return String(last.resource_type)
	return ""

func _gather_target_counts() -> Dictionary:
	var counts: Dictionary = {"gold": 0, "wood": 0, "stone": 0, "food": 0}
	for uid in _workers:
		var w = _workers[uid].get("unit")
		if w == null or not is_instance_valid(w) or w.health <= 0:
			continue
		var tgt = w.current_target
		if tgt != null and is_instance_valid(tgt) and tgt is WorldResource:
			var rk: String = String(tgt.resource_type)
			if rk in counts:
				counts[rk] = int(counts[rk]) + 1
	return counts

func debug_snapshot() -> Dictionary:
	return {
		"live": _workers.size(),
		"queued": _count_queued_workers(),
		"target": _worker_total_target(),
		"gather_target": _worker_target_count(),
		"dedicated_builders": _count_dedicated_builders(),
		"floor": _worker_floor_count(),
		"roles": _role_counts(),
		"builders": _builder_reservations.size(),
		"train_block": _last_train_block,
		"gather_targets": _gather_target_counts(),
		"rebalance_count": _rebalance_count,
		"rebalance_at": _last_rebalance_at,
		"rebalance_moved": _last_rebalance_moved,
		"no_path_workers": _last_no_path_workers,
		"gather_quota": _last_gather_quota,
		"gather_current": _last_gather_current,
	}
# A4：只读上下文（未绑定时回落控制器）。
var _ctx = null
var _ports = null

func set_context(c) -> void:
	_ctx = c

func _belongs(e) -> bool:
	return _ctx.belongs_to_me(e)

func _phase_v() -> int:
	return _ctx.phase()

func _threat_level() -> int:
	return _ctx.defense_threat_level()
func _now() -> float:
	return _ctx.game_time() if _ctx != null else float(_ctx.game_time())

func set_ports(p) -> void:
	_ports = p






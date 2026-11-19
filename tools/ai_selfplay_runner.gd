extends Node

# AI 架构 v2 · P0 基线：AI 无头自对弈回归脚本
#
# 目的：给每次重构提供可自动对比的行为基线（同一 seed / 同一配置 / 同一指标口径）。
# 口径沿用 _diag_part.gd：交战中 / 推进中 / 完全待命 / 空走 / 其他，保证与历史实测可比。
#
# 用法（项目根目录，Godot 4.7）：
#   <Godot.exe> --headless --path . tools/ai_selfplay.tscn -- \
#       --seeds=24680,12345 --minutes=10 --sample=60 --mode=3v3 --diff=HELL \
#       --time-scale=8 --immortal=1 --prog=research
#
# 输出（自动打印绝对路径）：
#   user://ai_selfplay/<时间戳>/seed_<id>_samples.csv   全局帧耗时/实体数
#   user://ai_selfplay/<时间戳>/seed_<id>_peers.csv     每个 AI 的兵力/农民/防御/角色
#   user://ai_selfplay/<时间戳>/summary.json            各 seed 汇总 + 配置

const BATTLE_SCENE: String = "res://scenes/rts_battle.tscn"
const WALL_CAP_SEC: float = 420.0
const OUT_ROOT: String = "res://docs/ai-analysis/selfplay"

var _seeds: Array = [24680]
var _minutes: float = 10.0
var _sample_interval: float = 60.0
var _mode: String = "3v3"
var _diff: String = "HELL"
var _time_scale: float = 8.0
var _immortal: bool = true
var _progression: String = "research"
var _fast_mode: bool = false
var _out_root: String = OUT_ROOT
var _rich_resources: int = 0
var _test_mode: bool = false

var _battle: Node = null
var _frame_us: Array = []
var _last_usec: int = 0
var _t_start: int = 0
var _summaries: Array = []

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	Engine.max_fps = 0
	_parse_args()
	_ensure_out_dir()
	_last_usec = Time.get_ticks_usec()
	print("[SELFPLAY] config seeds=%s minutes=%.0f mode=%s diff=%s scale=%.0f immortal=%s prog=%s fast=%s" % [
		str(_seeds), _minutes, _mode, _diff, _time_scale, str(_immortal), _progression, str(_fast_mode)])
	print("[SELFPLAY] out=", ProjectSettings.globalize_path(_out_root))
	# GameManager 在启动下一帧会切主菜单；先让它完成，避免自对弈切到战斗后又被
	# 主菜单/加载场景抢走 current_scene（表现为启动 1 秒后 scene lost）。
	await get_tree().create_timer(0.35).timeout
	for s in _seeds:
		await _run_seed(int(s))
	_write_summary()
	print("[SELFPLAY] ALL DONE out=", ProjectSettings.globalize_path(_out_root))
	get_tree().quit()

func _process(_delta: float) -> void:
	var now: int = Time.get_ticks_usec()
	var dt: int = now - _last_usec
	_last_usec = now
	# 只记录正常帧间隔；切场景/等待的大跳变不计入耗时统计。
	if dt > 0 and dt < 2000000:
		_frame_us.append(dt)

# ───────────────────────── 参数与环境 ─────────────────────────

func _parse_args() -> void:
	for a in OS.get_cmdline_user_args():
		if not a.begins_with("--"):
			continue
		var kv: PackedStringArray = a.substr(2).split("=", true, 1)
		var k: String = kv[0]
		var v: String = kv[1] if kv.size() > 1 else "1"
		match k:
			"seeds":
				_seeds.clear()
				for part in v.split(",", false):
					if part.strip_edges() != "":
						_seeds.append(int(part))
			"minutes":
				_minutes = maxf(0.5, float(v))
			"sample":
				_sample_interval = maxf(5.0, float(v))
			"mode":
				_mode = v.to_lower()
			"diff":
				_diff = v.to_upper()
			"time-scale", "time_scale", "scale":
				_time_scale = clampf(float(v), 1.0, 16.0)
			"immortal":
				_immortal = v != "0" and v.to_lower() != "false"
			"prog":
				_progression = v.to_lower()
			"fast":
				_fast_mode = v != "0" and v.to_lower() != "false"
			"out":
				_out_root = v
			"rich", "ai-res", "ai_res":
				_rich_resources = maxi(0, int(v))
			"testmode", "test-mode", "test_mode":
				_test_mode = v != "0" and v.to_lower() != "false"
	if _seeds.is_empty():
		_seeds = [24680]

func _ensure_out_dir() -> void:
	if not _out_root.begins_with("user://") and not _out_root.begins_with("res://"):
		# 允许传绝对路径
		DirAccess.make_dir_recursive_absolute(_out_root)
		return
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(_out_root))

func _difficulty_value() -> int:
	match _diff:
		"EASY": return GameSettings.AIDifficulty.EASY
		"NORMAL": return GameSettings.AIDifficulty.NORMAL
		"HARD": return GameSettings.AIDifficulty.HARD
		_: return GameSettings.AIDifficulty.HELL

func _apply_settings(seed_id: int) -> void:
	# 固定随机：全局 RNG（旧代码仍用）+ 模拟随机种子，保证同一 seed 可复现。
	seed(seed_id)
	GameSettings.sim_seed = seed_id
	GameSettings.map_seed = seed_id
	GameSettings.map_id = "classic"
	GameSettings.ai_difficulty = _difficulty_value()
	GameSettings.blue_ai_difficulty = _difficulty_value()
	GameSettings.red_ai_difficulty = _difficulty_value()
	GameSettings.progression_mode = GameSettings.ProgressionMode.RESEARCH \
			if _progression.begins_with("research") else GameSettings.ProgressionMode.CLASSIC
	GameSettings.fast_mode = _fast_mode
	# 富资源/测试模式：把 AI 资源上限钉在指定值，否则 update_player_limits 会把它打回 500。
	if _rich_resources > 0 or _test_mode:
		GameSettings.test_mode_ai_takeover = true
		GameSettings.test_mode_rich_amount = _rich_resources if _rich_resources > 0 else 1000000
	GameSettings.is_ffa = false
	match _mode:
		"1v1":
			GameSettings.ai_mode = 1
		"2v2":
			GameSettings.ai_mode = 2
		"ffa3", "ffa4", "ffa5":
			GameSettings.is_ffa = true
			GameSettings.ai_mode = 1
			GameSettings.ffa_nation_count = int(_mode.substr(3))
		_:
			GameSettings.ai_mode = 3

# ───────────────────────── 单局 ─────────────────────────

func _apply_rich_ai_resources(amount: int) -> void:
	if _battle == null:
		return
	var rich := {"gold": amount, "wood": amount, "stone": amount, "food": amount, "oil": amount}
	var rich_lim := {"gold": amount, "wood": amount, "stone": amount, "food": amount, "oil": amount}
	for pid in _battle.ai_players.keys():
		_battle.ai_resources[pid] = rich.duplicate()
		_battle.ai_limits[pid] = rich_lim.duplicate()
	# 1v1 单机 AI 使用 enemy_resources。
	if _battle.ai_players.has(-1):
		_battle.enemy_resources = rich.duplicate()
		_battle.enemy_resource_limits = rich_lim.duplicate()

func _run_seed(seed_id: int) -> void:
	_apply_settings(seed_id)
	_frame_us.clear()
	_t_start = Time.get_ticks_msec()
	# 启动阶段 GameManager/主菜单可能把 current_scene 抢到 LoadingScreen，
	# 这里最多重试 3 次，等加载界面把 rts_battle 真正安装成当前场景。
	for _attempt in range(3):
		get_tree().change_scene_to_file(BATTLE_SCENE)
		while get_tree().current_scene == null or not get_tree().current_scene.has_method("simulation_checksum"):
			await get_tree().process_frame
		_battle = get_tree().current_scene
		await get_tree().create_timer(1.0).timeout
		if is_instance_valid(_battle) and get_tree().current_scene == _battle:
			break
	if not is_instance_valid(_battle):
		var cs = get_tree().current_scene
		print("[SELFPLAY] seed=%d scene lost current=%s state=%s" % [seed_id,
			(cs.name if cs != null else "<null>"), str(GameManager.current_state)])
		return
	var ais: Array = []
	for c in _battle.get_children():
		if c is AIController and is_instance_valid(c):
			ais.append(c)
	if _rich_resources > 0:
		_apply_rich_ai_resources(_rich_resources)
	if _immortal:
		# 基线只关心 AI 行为指标，不希望 12 分钟后城堡被打掉中断采样。
		for b in _battle._buildings:
			if is_instance_valid(b) and int(b.entity_id) == 20:
				b.health = 99999999.0
	Engine.time_scale = _time_scale
	var next_t: float = _sample_interval
	var rows: Array = []
	var end_reason: String = "time"
	print("[SELFPLAY] seed=%d start ais=%d t_scale=%.0f" % [seed_id, ais.size(), _time_scale])
	while is_instance_valid(_battle) and get_tree().current_scene == _battle:
		await get_tree().process_frame
		if not is_instance_valid(_battle) or get_tree().current_scene != _battle:
			end_reason = "scene"
			break
		var gt: float = float(_battle.game_time)
		if gt >= next_t:
			next_t += _sample_interval
			rows.append(_sample(gt, ais))
			_frame_us.clear()
		if gt >= _minutes * 60.0:
			end_reason = "time"
			break
		if bool(_battle.get("game_over")):
			end_reason = "game_over"
			break
		if Time.get_ticks_msec() - _t_start > int(WALL_CAP_SEC * 1000.0):
			end_reason = "wall_cap"
			break
	Engine.time_scale = 1.0
	_write_seed_csv(seed_id, rows)
	_dump_buildings(seed_id)
	_dump_armies(seed_id, ais)
	_dump_build_stats(seed_id, ais)
	_dump_spend(seed_id, ais)
	var summary: Dictionary = _summarize(seed_id, rows, end_reason, ais.size())
	_summaries.append(summary)
	print("[SELFPLAY] seed=%d done reason=%s samples=%d wall=%.1fs" % [
		seed_id, end_reason, rows.size(), float(Time.get_ticks_msec() - _t_start) / 1000.0])

# ───────────────────────── 采样 ─────────────────────────

func _frame_pct(p: float) -> float:
	if _frame_us.is_empty():
		return 0.0
	var arr: Array = _frame_us.duplicate()
	arr.sort()
	var idx: int = clampi(int(float(arr.size() - 1) * p), 0, arr.size() - 1)
	return float(arr[idx]) / 1000.0

func _sample(gt: float, ais: Array) -> Dictionary:
	var cls: Dictionary = {"engage": 0, "push": 0, "idle": 0, "move": 0, "other": 0}
	var ai_peers: Dictionary = {}
	for a in ais:
		if is_instance_valid(a):
			ai_peers[int(a.my_peer_id)] = true
	for u in _battle._armies:
		if not is_instance_valid(u) or u.health <= 0:
			continue
		if int(u.entity_id) == 10 or int(u.attack) <= 0:
			continue
		var owner: int = int(u.owner_peer_id)
		if not ai_peers.has(owner):
			continue
		var order: String = str(u.current_order)
		var tgt = u.current_target
		if order == "attack" and tgt != null and is_instance_valid(tgt):
			cls["engage"] = int(cls["engage"]) + 1
		elif order == "attack_move":
			cls["push"] = int(cls["push"]) + 1
		elif order in ["", "idle"]:
			cls["idle"] = int(cls["idle"]) + 1
		elif order == "move":
			cls["move"] = int(cls["move"]) + 1
		else:
			cls["other"] = int(cls["other"]) + 1
	var peers: Array = []
	for a in ais:
		if not is_instance_valid(a):
			continue
		peers.append(_peer_row(a))
	var checksum: Dictionary = {}
	if _battle.has_method("simulation_checksum"):
		checksum = _battle.simulation_checksum()
	return {
		"t": gt,
		"entities": _battle._all_entities.size() if _battle.get("_all_entities") != null else 0,
		"armies": _battle._armies.size(),
		"p50": _frame_pct(0.50),
		"p95": _frame_pct(0.95),
		"class": cls,
		"peers": peers,
		"checksum": int(checksum.get("hash", 0)) if checksum is Dictionary else 0,
	}

func _peer_row(ai) -> Dictionary:
	var peer: int = int(ai.my_peer_id)
	var key: int = peer if peer != -1 else int(ai.my_team)
	var row: Dictionary = {"peer": peer, "team": int(ai.my_team), "phase": int(ai.phase),
		"wg": 0, "wwo": 0, "ws": 0, "wf": 0, "hunters": 0,
		"idle_workers": 0, "role_gather": 0, "role_builder": 0, "role_hunt": 0, "role_hauler": 0,
		"reb_count": 0, "reb_moved": 0, "qg": 0, "qwo": 0, "qs": 0, "qf": 0,
		"cg": 0, "cwo": 0, "cs": 0, "cf": 0,
		"econ_overflow": 0, "econ_tension": 0.0, "econ_conv": 0.0, "econ_gather": 0.0,
		"econ_army_conv": 0.0, "econ_civil_conv": 0.0,
		"oil": 0, "boats": 0, "fail_counts": "",
		"first_infantry": -1.0, "castle3": -1.0, "first_siege": -1.0, "first_oil": -1.0,
		"army20": -1.0, "army40": -1.0, "army60": -1.0, "comp": "", "castle_lv": 0, "barracks_lv": 0,
		"we_idle": 0.0, "we_work": 0.0, "we_stuck": 0.0, "we_travel": 0.0, "we_stuck_detail": "", "stone_income": 0.0, "stone_nodes": 0, "stone_health": 0, "stone_valid_targets": 0}
	row["land"] = int(ai.count_land_army()) if ai.has_method("count_land_army") else -1
	var comp_parts: Array = []
	for cuid in [11, 12, 15, 16, 17, 18, 35, 36, 37, 38, 39, 40, 58, 59, 13, 33]:
		var cn: int = int(ai.count_unit(cuid))
		if cn > 0:
			comp_parts.append("%d:%d" % [cuid, cn])
	row["comp"] = ";".join(comp_parts)
	var _c = ai.get_peer_castle(ai.my_peer_id)
	row["castle_lv"] = int(_c.upgrade_level) if _c != null else 0
	var _ps: Dictionary = ai.produce_stats() if ai.has_method("produce_stats") else {}
	row["pm_calls"] = int(_ps.get("pm_calls", 0))
	row["pm_attempts"] = int(_ps.get("pm_attempts", 0))
	var _pms: Dictionary = _ps.get("pm_skip", {})
	row["pm_pop_full"] = int(_pms.get("pop_full", 0))
	row["pm_at_target"] = int(_pms.get("at_target", 0))
	row["pm_no_cost"] = int(_pms.get("no_cost", 0))
	row["prod_calls"] = int(_ps.get("calls", 0))
	row["prod_ok"] = int(_ps.get("ok", 0))
	var _pf: Dictionary = _ps.get("fail", {})
	for _code in ["type_cap", "locked", "no_cost", "reserved", "cap", "no_merchant", "no_queue", "unknown"]:
		row["pr_" + _code] = int(_pf.get(_code, 0))
	var _pop: Dictionary = ai._get_population() if ai.has_method("_get_population") else {}
	row["pop_cur"] = int(_pop.get("current", 0))
	row["pop_max"] = int(_pop.get("max", 0))
	var _bs: Dictionary = ai.place_stats() if ai.has_method("place_stats") else {}
	row["place_calls"] = int(_bs.get("place_calls", 0))
	row["place_found"] = int(_bs.get("place_found", 0))
	row["foundations"] = int(_bs.get("foundations", 0))
	var _bf: Dictionary = _bs.get("fail", {})
	row["pf_map"] = int(_bf.get("map", 0))
	row["pf_terrain"] = int(_bf.get("terrain", 0))
	row["pf_space"] = int(_bf.get("space", 0))
	row["pf_vision"] = int(_bf.get("vision", 0))
	row["pf_overlap"] = int(_bf.get("overlap", 0))
	row["pf_scan"] = int(_bf.get("scan", 0))
	var _bl = 0
	for _b in _battle._buildings:
		if is_instance_valid(_b) and int(_b.entity_id) == 21 and ai.entity_belongs_to_me(_b):
			_bl = maxi(_bl, int(_b.upgrade_level))
	row["barracks_lv"] = _bl
	row["field"] = int(ai.count_field_military(key)) if ai.has_method("count_field_military") else -1
	row["workers"] = -1
	row["queued_workers"] = -1
	row["builders"] = -1
	row["train_block"] = ""
	var wd = ai.get("_worker_director")
	if wd != null and wd.has_method("debug_snapshot"):
		var snap: Dictionary = wd.debug_snapshot()
		row["workers"] = int(snap.get("live", -1))
		row["queued_workers"] = int(snap.get("queued", -1))
		row["builders"] = int(snap.get("builders", -1))
		row["train_block"] = String(snap.get("train_block", ""))
		var roles: Dictionary = snap.get("roles", {})
		row["role_gather"] = int(roles.get(1, 0))
		row["role_builder"] = int(roles.get(3, 0))
		row["role_hunt"] = int(roles.get(7, 0))
		row["role_hauler"] = int(roles.get(2, 0))
		row["idle_workers"] = int(roles.get(0, 0))
		row["reb_count"] = int(snap.get("rebalance_count", 0))
		row["reb_moved"] = int(snap.get("rebalance_moved", 0))
		var q: Dictionary = snap.get("gather_quota", {})
		var cur: Dictionary = snap.get("gather_current", {})
		row["qg"] = int(q.get("gold", 0)); row["qwo"] = int(q.get("wood", 0))
		row["qs"] = int(q.get("stone", 0)); row["qf"] = int(q.get("food", 0))
		row["cg"] = int(cur.get("gold", 0)); row["cwo"] = int(cur.get("wood", 0))
		row["cs"] = int(cur.get("stone", 0)); row["cf"] = int(cur.get("food", 0))
	if ai.has_method("get_economy_metrics"):
		var em: Dictionary = ai.get_economy_metrics()
		row["econ_overflow"] = int(em.get("overflow", 0))
		row["econ_tension"] = float(em.get("tension_rate", 0.0))
		row["econ_conv"] = float(em.get("conversion_rate", 0.0))
		row["econ_gather"] = float(em.get("gather_rate", 0.0))
		row["econ_army_conv"] = float(em.get("army_conversion_rate", 0.0))
		row["econ_civil_conv"] = float(em.get("civil_conversion_rate", 0.0))
		var fparts: Array = []
		var fc: Dictionary = em.get("failure_counts", {})
		for fk in fc.keys():
			fparts.append("%s:%d" % [String(fk), int(fc[fk])])
		row["fail_counts"] = "|".join(fparts)
		var kpi: Dictionary = em.get("kpi", {})
		row["first_infantry"] = float(kpi.get("first_infantry", -1.0))
		row["castle3"] = float(kpi.get("castle3", -1.0))
		row["first_siege"] = float(kpi.get("first_siege", -1.0))
		row["first_oil"] = float(kpi.get("first_oil", -1.0))
		row["army20"] = float(kpi.get("army20", -1.0))
		row["army40"] = float(kpi.get("army40", -1.0))
		row["army60"] = float(kpi.get("army60", -1.0))
		var eff: Dictionary = em.get("worker_efficiency", {})
		row["we_idle"] = float(eff.get("idle_rate", 0.0))
		row["we_work"] = float(eff.get("work_efficiency", 0.0))
		row["we_stuck"] = float(eff.get("stuck_rate", 0.0))
		row["we_travel"] = float(eff.get("travel_rate", 0.0))
		var sb: Dictionary = eff.get("stuck_breakdown", {})
		var sp: Array = []
		for sk in sb.keys():
			sp.append("%s:%.1f" % [String(sk), float(sb[sk])])
		row["we_stuck_detail"] = ";".join(sp)
		row["stone_income"] = float(ai._ai_income_rate.get("stone", 0.0))
	for se in _battle.entities.get_children():
		if se is WorldResource and se.health > 0 and String(se.resource_type) == "stone":
			row["stone_nodes"] = int(row["stone_nodes"]) + 1
			row["stone_health"] = int(row["stone_health"]) + int(se.health)
	for se2 in _battle.entities.get_children():
		if se2 is Army and se2.health > 0 and int(se2.entity_id) == 10 and ai.entity_belongs_to_me(se2):
			var st = se2.current_target
			if st != null and is_instance_valid(st) and st is WorldResource and String(st.resource_type) == "stone" and st.health > 0:
				row["stone_valid_targets"] = int(row["stone_valid_targets"]) + 1
	if _battle != null and _battle.get("entities") != null:
		for e in _battle.entities.get_children():
			if not (e is Army) or e.health <= 0 or int(e.entity_id) != 10:
				continue
			if not ai.entity_belongs_to_me(e):
				continue
			var tgt = e.current_target
			if tgt != null and is_instance_valid(tgt) and tgt is WorldResource:
				var rt: String = String(tgt.resource_type)
				if rt == "gold": row["wg"] = int(row["wg"]) + 1
				elif rt == "wood": row["wwo"] = int(row["wwo"]) + 1
				elif rt == "stone": row["ws"] = int(row["ws"]) + 1
				elif rt == "food": row["wf"] = int(row["wf"]) + 1
			if tgt != null and is_instance_valid(tgt) and tgt is Army:
				var tat = tgt.get("_animal_type")
				if tat != null and String(tat) != "":
					row["hunters"] = int(row["hunters"]) + 1
		for e in _battle.entities.get_children():
			if e is Army and e.health > 0 and int(e.entity_id) == 14 and ai.entity_belongs_to_me(e):
				row["boats"] = int(row["boats"]) + 1
	row["src_usec"] = -1.0
	row["src_mismatch"] = -1
	row["threat"] = -1
	row["posture"] = -1
	row["ring"] = -1
	row["gold"] = 0
	row["wood"] = 0
	row["stone"] = 0
	row["food"] = 0
	row["buildings"] = 0
	row["buildings_under"] = 0
	row["queued_units"] = 0
	row["houses"] = 0
	row["barracks"] = 0
	row["walls"] = 0
	row["towers"] = 0
	row["queued_army"] = 0
	if ai.has_method("_get_resources"):
		var res: Dictionary = ai._get_resources()
		row["gold"] = int(res.get("gold", 0))
		row["wood"] = int(res.get("wood", 0))
		row["stone"] = int(res.get("stone", 0))
		row["food"] = int(res.get("food", 0))
		row["oil"] = int(res.get("oil", 0))
	if _battle != null and _battle.get("_buildings") != null:
		for b in _battle._buildings:
			if not is_instance_valid(b) or int(b.owner_peer_id) != peer:
				continue
			if int(b.health) <= 0:
				continue
			if float(b.get("build_timer")) > 0.0:
				row["buildings_under"] = int(row["buildings_under"]) + 1
			else:
				row["buildings"] = int(row["buildings"]) + 1
			match int(b.entity_id):
				28: row["houses"] = int(row["houses"]) + 1
				21: row["barracks"] = int(row["barracks"]) + 1
				27: row["walls"] = int(row["walls"]) + 1
				25, 26: row["towers"] = int(row["towers"]) + 1
			var q = b.get("production_queue")
			if q is Array:
				row["queued_units"] = int(row["queued_units"]) + q.size()
				for uid in q:
					var cfg: Dictionary = EntityDatabase.get_config(int(uid))
					if int(cfg.get("target_type", 0)) > 0:
						row["queued_army"] = int(row["queued_army"]) + 1
	var d = ai.get("_defense")
	if ai.has_method("get_situation_summary"):
		var ss: Dictionary = ai.get_situation_summary()
		row["src_usec"] = float(ss.get("usec_ema", -1.0))
		row["src_mismatch"] = int(ss.get("mismatch_total", -1))
	if d != null:
		row["threat"] = int(d.threat_level)
		if d.has_method("get_defense_posture"):
			row["posture"] = int(d.get_defense_posture())
		if d.has_method("get_defense_plan"):
			var plan: Dictionary = d.get_defense_plan()
			row["ring"] = (plan.get("rings", []) as Array).size()
	return row

# ───────────────────────── 输出 ─────────────────────────

func _write_seed_csv(seed_id: int, rows: Array) -> String:
	var samples_path: String = "%s/seed_%d_samples.csv" % [_out_root, seed_id]
	var peers_path: String = "%s/seed_%d_peers.csv" % [_out_root, seed_id]
	var f: FileAccess = FileAccess.open(samples_path, FileAccess.WRITE)
	if f != null:
		f.store_line("seed,t,entities,armies,frame_p50_ms,frame_p95_ms,engage,push,idle,move,other,checksum")
		for r in rows:
			var c: Dictionary = r["class"]
			f.store_line("%d,%.0f,%d,%d,%.2f,%.2f,%d,%d,%d,%d,%d,%d" % [
				seed_id, float(r["t"]), int(r["entities"]), int(r["armies"]),
				float(r["p50"]), float(r["p95"]),
				int(c["engage"]), int(c["push"]), int(c["idle"]), int(c["move"]), int(c["other"]),
				int(r["checksum"])])
		f.close()
	var p: FileAccess = FileAccess.open(peers_path, FileAccess.WRITE)
	if p != null:
		p.store_line("seed,t,peer,team,phase,land,field,workers,queued_workers,builders,train_block,threat,posture,rings,src_usec,src_mismatch,gold,wood,stone,food,buildings,buildings_under,queued_units,houses,barracks,walls,towers,queued_army,wg,wwo,ws,wf,idle_workers,hunters,role_gather,role_builder,role_hunt,role_hauler,reb_count,reb_moved,qg,qwo,qs,qf,cg,cwo,cs,cf,econ_overflow,econ_tension,econ_conv,econ_gather,econ_army_conv,econ_civil_conv,oil,boats,fail_counts,first_infantry,castle3,first_siege,first_oil,army20,army40,army60,comp,castle_lv,barracks_lv,we_idle,we_work,we_stuck,we_travel,we_stuck_detail,stone_income,stone_nodes,stone_health,stone_valid_targets,place_calls,place_found,foundations,pf_map,pf_terrain,pf_space,pf_vision,pf_overlap,pf_scan,pm_calls,pm_attempts,pm_pop_full,pm_at_target,pm_no_cost,prod_calls,prod_ok,pr_type_cap,pr_locked,pr_no_cost,pr_reserved,pr_cap,pr_no_merchant,pr_no_queue,pr_unknown,pop_cur,pop_max")
		for r in rows:
			for pr in r["peers"]:
				var vals: Array = [
					seed_id, int(r["t"]), int(pr["peer"]), int(pr["team"]), int(pr["phase"]),
					int(pr["land"]), int(pr["field"]), int(pr["workers"]), int(pr["queued_workers"]),
					int(pr["builders"]), String(pr["train_block"]),
					int(pr["threat"]), int(pr["posture"]), int(pr["ring"]),
					"%.3f" % float(pr["src_usec"]), int(pr["src_mismatch"]),
					int(pr["gold"]), int(pr["wood"]), int(pr["stone"]), int(pr["food"]),
					int(pr["buildings"]), int(pr["buildings_under"]), int(pr["queued_units"]),
					int(pr["houses"]), int(pr["barracks"]), int(pr["walls"]), int(pr["towers"]),
					int(pr["queued_army"]), int(pr["wg"]), int(pr["wwo"]), int(pr["ws"]),
					int(pr["wf"]), int(pr["idle_workers"]), int(pr["hunters"]),
					int(pr["role_gather"]), int(pr["role_builder"]), int(pr["role_hunt"]),
					int(pr["role_hauler"]), int(pr["reb_count"]), int(pr["reb_moved"]),
					int(pr["qg"]), int(pr["qwo"]), int(pr["qs"]), int(pr["qf"]),
					int(pr["cg"]), int(pr["cwo"]), int(pr["cs"]), int(pr["cf"]), int(pr["econ_overflow"]), "%.3f" % float(pr["econ_tension"]), "%.3f" % float(pr["econ_conv"]), "%.3f" % float(pr["econ_gather"]), "%.3f" % float(pr["econ_army_conv"]), "%.3f" % float(pr["econ_civil_conv"]), int(pr["oil"]), int(pr["boats"]), String(pr["fail_counts"]), "%.1f" % float(pr["first_infantry"]), "%.1f" % float(pr["castle3"]), "%.1f" % float(pr["first_siege"]), "%.1f" % float(pr["first_oil"]), "%.1f" % float(pr["army20"]), "%.1f" % float(pr["army40"]), "%.1f" % float(pr["army60"]), String(pr["comp"]), int(pr["castle_lv"]), int(pr["barracks_lv"]), "%.3f" % float(pr["we_idle"]), "%.3f" % float(pr["we_work"]), "%.3f" % float(pr["we_stuck"]), "%.3f" % float(pr["we_travel"]), String(pr["we_stuck_detail"]), "%.2f" % float(pr["stone_income"]), int(pr["stone_nodes"]), int(pr["stone_health"]), int(pr["stone_valid_targets"]),
					int(pr["place_calls"]), int(pr["place_found"]), int(pr["foundations"]),
					int(pr["pf_map"]), int(pr["pf_terrain"]), int(pr["pf_space"]), int(pr["pf_vision"]), int(pr["pf_overlap"]), int(pr["pf_scan"]),
					int(pr["pm_calls"]), int(pr["pm_attempts"]), int(pr["pm_pop_full"]), int(pr["pm_at_target"]), int(pr["pm_no_cost"]),
					int(pr["prod_calls"]), int(pr["prod_ok"]),
					int(pr["pr_type_cap"]), int(pr["pr_locked"]), int(pr["pr_no_cost"]), int(pr["pr_reserved"]), int(pr["pr_cap"]), int(pr["pr_no_merchant"]), int(pr["pr_no_queue"]), int(pr["pr_unknown"]),
					int(pr["pop_cur"]), int(pr["pop_max"]),
				]
				var parts := PackedStringArray()
				for v in vals:
					parts.append(str(v))
				p.store_line(",".join(parts))
		p.close()
	return samples_path

func _dump_spend(seed_id: int, ais: Array) -> void:
	var out: Array = []
	for ai in ais:
		if not is_instance_valid(ai):
			continue
		out.append({
			"seed": seed_id, "peer": int(ai.my_peer_id), "t": float(_battle.game_time),
			"spend": ai.spend_stats() if ai.has_method("spend_stats") else {},
			"resources": ai._get_resources() if ai.has_method("_get_resources") else {},
			"castle_lv": int(ai.get_peer_castle(ai.my_peer_id).upgrade_level) if ai.get_peer_castle(ai.my_peer_id) != null else 0,
		})
	var path: String = "%s/spend_seed_%d.json" % [_out_root, seed_id]
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify({"seed": seed_id, "peers": out}, "  "))
		f.close()

func _dump_build_stats(seed_id: int, ais: Array) -> void:
	# 每 AI 每类建筑的「尝试/成功/失败原因/首次尝试与成功时间/升级次数」。
	var out: Array = []
	for ai in ais:
		if not is_instance_valid(ai):
			continue
		var st: Dictionary = ai.build_stats() if ai.has_method("build_stats") else {}
		var stall: Dictionary = ai.stall_stats() if ai.has_method("stall_stats") else {}
		out.append({"seed": seed_id, "peer": int(ai.my_peer_id), "t": float(_battle.game_time), "stats": st, "stall": stall})
	var path: String = "%s/build_stats_seed_%d.json" % [_out_root, seed_id]
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify({"seed": seed_id, "peers": out}, "  "))
		f.close()

func _dump_armies(seed_id: int, ais: Array) -> void:
	# 对账用：每个 AI 每种兵的「累计产出 / 当前存活 / 队列中 / 首次出现」。
	var ids: Array = [10, 11, 12, 13, 14, 15, 16, 17, 18, 35, 36, 37, 38, 43, 44, 45, 51, 55, 58, 59]
	var out: Array = []
	for ai in ais:
		if not is_instance_valid(ai):
			continue
		var st: Dictionary = ai.army_stats() if ai.has_method("army_stats") else {}
		var produced: Dictionary = st.get("produced", {})
		var first_seen: Dictionary = st.get("first_seen", {})
		var alive: Dictionary = {}
		var queued: Dictionary = {}
		for uid in ids:
			alive[str(uid)] = int(ai.count_unit(int(uid)))
			queued[str(uid)] = 0
		for b in _battle._buildings:
			if not is_instance_valid(b) or not ai.entity_belongs_to_me(b):
				continue
			for q in b.production_queue:
				var key: String = str(int(q))
				queued[key] = int(queued.get(key, 0)) + 1
		var produced_str: Dictionary = {}
		for k in produced.keys():
			produced_str[str(int(k))] = int(produced[k])
		var first_str: Dictionary = {}
		for k in first_seen.keys():
			first_str[str(int(k))] = float(first_seen[k])
		out.append({
			"seed": seed_id, "peer": int(ai.my_peer_id),
			"produced": produced_str, "alive": alive, "queued": queued, "first_seen": first_str,
			"pop": ai._get_population() if ai.has_method("_get_population") else {},
			"land": int(ai.count_land_army()) if ai.has_method("count_land_army") else -1,
			"t": float(_battle.game_time),
		})
	var path: String = "%s/army_seed_%d.json" % [_out_root, seed_id]
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify({"seed": seed_id, "peers": out}, "  "))
		f.close()

func _dump_buildings(seed_id: int) -> void:
	# 5 分钟结束时的建筑清单：谁、什么建筑、等级、是否在建。
	var out: Array = []
	if _battle != null:
		for b in _battle._buildings:
			if not is_instance_valid(b) or b.health <= 0:
				continue
			var owner: int = int(b.get("owner_peer_id")) if "owner_peer_id" in b else -1
			out.append({
				"owner": owner,
				"team": int(b.team),
				"id": int(b.entity_id),
				"x": snappedf(float(b.global_position.x), 0.1),
				"z": snappedf(float(b.global_position.z), 0.1),
				"lv": int(b.get("upgrade_level")) if "upgrade_level" in b else 0,
				"under": float(b.get("build_timer")) > 0.0,
			})
	var path: String = "%s/buildings_seed_%d.json" % [_out_root, seed_id]
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify({"seed": seed_id, "t": _battle.game_time if _battle else 0.0, "buildings": out}, "  "))
		f.close()

func _summarize(seed_id: int, rows: Array, end_reason: String, ai_count: int) -> Dictionary:
	var tot: Dictionary = {"engage": 0, "push": 0, "idle": 0, "move": 0, "other": 0}
	var p95: float = 0.0
	var workers: float = 0.0
	var land: float = 0.0
	var n: int = 0
	for r in rows:
		var c: Dictionary = r["class"]
		for k in tot:
			tot[k] = int(tot[k]) + int(c[k])
		p95 = maxf(p95, float(r["p95"]))
		for pr in r["peers"]:
			workers += float(pr["workers"])
			land += float(pr["land"])
			n += 1
	var sum_units: float = maxf(1.0, float(tot["engage"] + tot["push"] + tot["idle"] + tot["move"] + tot["other"]))
	var out: Dictionary = {
		"seed": seed_id,
		"end_reason": end_reason,
		"samples": rows.size(),
		"ai_count": ai_count,
		"last_t": float(rows[-1]["t"]) if not rows.is_empty() else 0.0,
		"engage_pct": float(tot["engage"]) / sum_units * 100.0,
		"push_pct": float(tot["push"]) / sum_units * 100.0,
		"idle_pct": float(tot["idle"]) / sum_units * 100.0,
		"front_pct": float(tot["engage"] + tot["push"]) / sum_units * 100.0,
		"frame_p95_ms_max": p95,
		"workers_avg": workers / maxf(1.0, float(n)),
		"land_avg": land / maxf(1.0, float(n)),
	}
	print("[SELFPLAY] seed=%d engage=%.1f%% push=%.1f%% idle=%.1f%% front=%.1f%% p95max=%.1fms workers=%.1f land=%.1f" % [
		seed_id, float(out["engage_pct"]), float(out["push_pct"]), float(out["idle_pct"]),
		float(out["front_pct"]), p95, float(out["workers_avg"]), float(out["land_avg"])])
	return out

func _write_summary() -> void:
	var path: String = "%s/summary.json" % _out_root
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return
	var data: Dictionary = {
		"generated_at": Time.get_datetime_string_from_system(),
		"config": {
			"seeds": _seeds, "minutes": _minutes, "sample": _sample_interval,
			"mode": _mode, "difficulty": _diff, "time_scale": _time_scale,
			"immortal": _immortal, "progression": _progression, "fast_mode": _fast_mode,
		},
		"seeds": _summaries,
	}
	f.store_string(JSON.stringify(data, "  "))
	f.close()


















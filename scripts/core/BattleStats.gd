class_name BattleStats
extends RefCounted

const BattleEvaluation = preload("res://scripts/core/BattleEvaluation.gd")
const AppVersion = preload("res://scripts/core/AppVersion.gd")
const HISTORY_DIR: String = "user://battle_evaluations"

# 战斗统计：累计指标在事件发生时累加，实时指标每 5 秒采样一次。
# 结算面板按“国家”或“阵营”聚合，并提供全部 8 条曲线。
# 性能曲线（帧率 / 总单位数）使用同一批采样点，随联机结算 payload 一起下发。

const SAMPLE_INTERVAL: float = 5.0

const METRICS: Array = [
	{ "id": "gathered", "label": "资源累计获取", "short": "资源累计", "unit": "资源", "cumulative": true },
	{ "id": "produced", "label": "军队生产累计", "short": "生产累计", "unit": "单位", "cumulative": true },
	{ "id": "kills", "label": "歼敌累计", "short": "歼敌累计", "unit": "个", "cumulative": true },
	{ "id": "damage", "label": "造成伤害累计", "short": "伤害累计", "unit": "伤害", "cumulative": true },
	{ "id": "buildings", "label": "建筑实时总量", "short": "建筑实时", "unit": "座", "cumulative": false },
	{ "id": "resources", "label": "资源实时总量", "short": "资源实时", "unit": "资源", "cumulative": false },
	{ "id": "army", "label": "军队实时总量", "short": "军队实时", "unit": "人", "cumulative": false },
	{ "id": "vision", "label": "视野面积实时总量", "short": "视野实时", "unit": "格", "cumulative": false },
]

const NATION_NAMES: Array = ["维京", "英格兰", "法兰西", "中国", "匈牙利", "日本", "拜占庭", "蒙古", "波斯", "西班牙"]

var battle = null
var samples: Array = []
var duration: float = 0.0
# A* 全局统计（总调用/预算分配/峰值/平均），由战斗管理器提供，联机结算时随 payload 下发
var astar_stats: Dictionary = {}
var evaluation: Dictionary = {}

var _totals: Dictionary = {}      # key -> { gathered, produced, kills, damage }
var _metas: Dictionary = {}       # key -> { owner, team, nation }
var _timer: float = 0.0
var _finalized: bool = false
var _fps_sum: float = 0.0         # 一个采样周期内的逐帧 FPS 累加
var _fps_frames: int = 0

func _init(p_battle = null) -> void:
	battle = p_battle

func tick(delta: float) -> void:
	if _finalized or battle == null:
		return
	# 逐帧累积真实帧率，采样时取周期均值，避免只看采样瞬间的 FPS
	if delta > 0.0:
		_fps_sum += minf(1.0 / delta, 500.0)
		_fps_frames += 1
	if samples.is_empty():
		sample_now()
		_timer = 0.0
		return
	_timer += delta
	if _timer >= SAMPLE_INTERVAL:
		_timer = 0.0
		sample_now()

func finalize() -> void:
	var was_finalized := _finalized
	_finalized = true
	if battle:
		duration = float(battle.game_time)
		_capture_astar_stats()
		if not was_finalized:
			save_evaluation()
			save_evaluation_history()

func _capture_astar_stats() -> void:
	if battle and battle.has_method("get_astar_stats"):
		astar_stats = battle.get_astar_stats()

func get_astar_stats() -> Dictionary:
	if astar_stats.is_empty():
		_capture_astar_stats()
	return astar_stats

func _owner_key(owner: int, team: int) -> String:
	if owner != -1:
		return "o:%d" % owner
	return "t:%d" % team

func _ensure_meta(owner: int, team: int) -> String:
	var key := _owner_key(owner, team)
	if not _metas.has(key):
		_metas[key] = { "owner": owner, "team": team, "nation": -1 }
	else:
		var meta: Dictionary = _metas[key]
		if team >= 0:
			meta["team"] = team
	return key

func _team_for_owner(owner: int) -> int:
	if owner == -1 or battle == null:
		return -1
	if battle.ai_players.has(owner):
		return int(battle.ai_players[owner].get("team", -1))
	var pinfo = battle.get("player_info")
	if pinfo is Dictionary and pinfo.has(owner):
		return int(pinfo[owner].get("team", -1))
	var pteams = battle.get("player_teams")
	if pteams is Dictionary and pteams.has(owner):
		return int(pteams[owner])
	return -1

func _nation_for_owner(owner: int, team: int) -> int:
	if battle == null:
		return -1
	if owner != -1:
		var info: Dictionary = battle.ai_players.get(owner, {})
		if info.has("nation"):
			return int(info.get("nation", -1))
		var pinfo = battle.get("player_info")
		if pinfo is Dictionary and pinfo.has(owner):
			return int(pinfo[owner].get("nation", -1))
		if owner == int(battle.player_owner_id):
			return int(GameSettings.player_nation)
	if team >= 0:
		return int(battle.get_team_nation(team))
	return -1

func _refresh_meta(key: String) -> Dictionary:
	var meta: Dictionary = _metas.get(key, {})
	if meta.is_empty():
		return meta
	var owner := int(meta.get("owner", -1))
	var team := int(meta.get("team", -1))
	if owner != -1 and team < 0:
		team = _team_for_owner(owner)
		meta["team"] = team
	meta["nation"] = _nation_for_owner(owner, team)
	return meta

func _record(owner: int, team: int, field: String, amount: float) -> void:
	if amount <= 0.0:
		return
	var key := _ensure_meta(owner, team)
	if not _totals.has(key):
		_totals[key] = { "gathered": 0.0, "produced": 0.0, "kills": 0.0, "damage": 0.0,
			"spent": 0.0, "damage_taken": 0.0, "deaths": 0.0, "lost_value": 0.0 }
	_totals[key][field] = float(_totals[key].get(field, 0.0)) + amount

func record_spent(owner: int, team: int, amount: float) -> void:
	_record(owner, team, "spent", amount)

# 只读汇总：AI 经济指标需要按 owner 读取累计采集/消费。
func get_owner_totals(owner: int, team: int) -> Dictionary:
	var key := _owner_key(owner, team)
	return (_totals.get(key, {}) as Dictionary).duplicate()

func record_damage_taken(owner: int, team: int, amount: float) -> void:
	_record(owner, team, "damage_taken", amount)

# value 用单位/建筑造价的资源总量，方便评估战损。
func record_death(owner: int, team: int, value: float = 0.0) -> void:
	_record(owner, team, "deaths", 1.0)
	_record(owner, team, "lost_value", value)

func record_gathered(owner: int, team: int, amount: float) -> void:
	_record(owner, team, "gathered", amount)

func record_produced(owner: int, team: int, amount: int = 1) -> void:
	_record(owner, team, "produced", float(amount))

# 军队生产累计只统计作战单位：农民、商队、官员、采集船等 target_type=0 不计入
func record_produced_unit(owner: int, team: int, unit_id: int) -> void:
	var cfg: Dictionary = EntityDatabase.get_config(unit_id)
	if cfg.is_empty():
		return
	if int(cfg.get("target_type", 0)) <= 0:
		return
	_record(owner, team, "produced", 1.0)

func record_kill(owner: int, team: int, amount: int = 1) -> void:
	_record(owner, team, "kills", float(amount))

func record_damage(owner: int, team: int, amount: float) -> void:
	_record(owner, team, "damage", amount)

func _resources_for(owner: int, team: int) -> Dictionary:
	if battle == null:
		return {}
	if owner != -1 and battle.has_method("get_resources_for"):
		return battle.get_resources_for(owner)
	if team == RTSConfig.Team.BLUE:
		return battle.player_resources
	if team == RTSConfig.Team.RED:
		return battle.enemy_resources
	return {}

func _resource_sum(owner: int, team: int) -> int:
	var total := 0
	for v in _resources_for(owner, team).values():
		total += int(v)
	return total

func _team_label(team: int) -> String:
	match team:
		RTSConfig.Team.BLUE: return "蓝方"
		RTSConfig.Team.RED: return "红方"
		RTSConfig.Team.NEUTRAL: return "中立"
	return "阵营 %d" % team

func _team_color(team: int) -> Color:
	if team == RTSConfig.Team.BLUE:
		return Color(0.24, 0.64, 1.0)
	if team == RTSConfig.Team.RED:
		return Color(1.0, 0.33, 0.26)
	var pool: Array = RTSConfig.COLOR_POOL
	return pool[posmod(team, pool.size())]

func _nation_color(nation: int) -> Color:
	return RTSConfig.get_nation_color(nation)

func _nation_label(nation: int) -> String:
	if battle and battle.has_method("get_nation_name"):
		return battle.get_nation_name(nation)
	if nation >= 0 and nation < NATION_NAMES.size():
		return String(NATION_NAMES[nation])
	return "未知"

func _collect_participants(metas: Dictionary) -> void:
	if battle == null:
		return
	for pid in battle.ai_players.keys():
		var team := int(battle.ai_players[pid].get("team", -1))
		metas[_owner_key(int(pid), team)] = { "owner": int(pid), "team": team }
	var pinfo = battle.get("player_info")
	if pinfo is Dictionary:
		for pid in pinfo.keys():
			var team := int(pinfo[pid].get("team", -1))
			metas[_owner_key(int(pid), team)] = { "owner": int(pid), "team": team }
	var pteams = battle.get("player_teams")
	if pteams is Dictionary:
		for pid in pteams.keys():
			var team := int(pteams[pid])
			metas[_owner_key(int(pid), team)] = { "owner": int(pid), "team": team }

	var entities = battle.get_tree().get_nodes_in_group("entities")
	for e in entities:
		if not (e is GameEntity) or e.health <= 0 or e.team == RTSConfig.Team.NEUTRAL:
			continue
		var owner := int(e.owner_peer_id)
		var team := int(e.team)
		metas[_owner_key(owner, team)] = { "owner": owner, "team": team }

	if metas.is_empty():
		for team in [RTSConfig.Team.BLUE, RTSConfig.Team.RED]:
			metas[_owner_key(-1, team)] = { "owner": -1, "team": team }

func _ensure_vision(sets: Dictionary, key: String) -> Dictionary:
	if not sets.has(key):
		sets[key] = {}
	return sets[key]

func sample_now() -> void:
	if battle == null:
		return
	var duration_now := float(battle.game_time)
	var metas: Dictionary = {}
	_collect_participants(metas)
	for key in _totals.keys():
		if not metas.has(key):
			var m: Dictionary = _metas.get(key, {})
			metas[key] = { "owner": int(m.get("owner", -1)), "team": int(m.get("team", -1)) }

	var owner_data: Dictionary = {}
	for key in metas.keys():
		owner_data[key] = { "buildings": 0, "army": 0, "resources": 0, "vision": 0 }

	# 实时数量：建筑、非动物军队、资源库存
	for e in battle.get_tree().get_nodes_in_group("entities"):
		if not (e is GameEntity) or e.health <= 0 or e.team == RTSConfig.Team.NEUTRAL:
			continue
		var owner := int(e.owner_peer_id)
		var team := int(e.team)
		var key := _owner_key(owner, team)
		if not owner_data.has(key):
			owner_data[key] = { "buildings": 0, "army": 0, "resources": 0, "vision": 0 }
			metas[key] = { "owner": owner, "team": team }
		if e is Building:
			owner_data[key]["buildings"] += 1
		elif e is Army and int(e.entity_id) < 60:
			owner_data[key]["army"] += 1

	# 视野：每个 owner / 阵营 / 国家各维护一份格子集合，阵营与国家取并集
	var owner_vision: Dictionary = {}
	var team_vision: Dictionary = {}
	var nation_vision: Dictionary = {}
	var nation_team_vision: Dictionary = {}
	var map_size: int = int(RTSConfig.MAP_SIZE)
	for e in battle.get_tree().get_nodes_in_group("vision_providers"):
		if not (e is GameEntity) or e.health <= 0 or e.team == RTSConfig.Team.NEUTRAL:
			continue
		if not (e is Army or e is Building):
			continue
		var vr := float(e.vision_range)
		if vr <= 0.0:
			continue
		var owner := int(e.owner_peer_id)
		var team := int(e.team)
		var key := _owner_key(owner, team)
		var nation := _nation_for_owner(owner, team)
		var oset := _ensure_vision(owner_vision, key)
		var tset := _ensure_vision(team_vision, "t:%d" % team)
		var nset := _ensure_vision(nation_vision, "n:%d" % nation)
		var ntset := _ensure_vision(nation_team_vision, "n:%d:t:%d" % [nation, team])
		var g: Vector2i = battle.world_to_grid(e.global_position)
		var radius := int(ceil(vr))
		for dx in range(-radius, radius + 1):
			for dz in range(-radius, radius + 1):
				if dx * dx + dz * dz > vr * vr:
					continue
				var gx := g.x + dx
				var gz := g.y + dz
				if gx < 0 or gx >= map_size or gz < 0 or gz >= map_size:
					continue
				var idx := gx * map_size + gz
				oset[idx] = true
				tset[idx] = true
				nset[idx] = true
				ntset[idx] = true

	for key in owner_data.keys():
		var meta: Dictionary = metas.get(key, {})
		var owner := int(meta.get("owner", -1))
		var team := int(meta.get("team", -1))
		owner_data[key]["resources"] = _resource_sum(owner, team)
		owner_data[key]["vision"] = owner_vision.get(key, {}).size()

	# 性能采样：全场存活军队 + 建筑总数；帧率取本周期逐帧均值
	var total_units: int = 0
	for key in owner_data.keys():
		total_units += int(owner_data[key].get("buildings", 0)) + int(owner_data[key].get("army", 0))
	var avg_fps: float = _consume_average_fps()

	var sample := {
		"time": duration_now,
		"fps": avg_fps,
		"units": total_units,
		"owners": {},
		"team_vision": {},
		"nation_vision": {},
		"nation_team_vision": {},
	}
	for key in owner_data.keys():
		var meta: Dictionary = metas.get(key, {})
		var owner := int(meta.get("owner", -1))
		var team := int(meta.get("team", -1))
		if owner != -1 and team < 0:
			team = _team_for_owner(owner)
		var nation := _nation_for_owner(owner, team)
		meta["team"] = team
		meta["nation"] = nation
		_metas[key] = meta
		var totals: Dictionary = _totals.get(key, {})
		sample["owners"][key] = {
			"owner": owner,
			"team": team,
			"nation": nation,
			"gathered": float(totals.get("gathered", 0.0)),
			"produced": float(totals.get("produced", 0.0)),
			"kills": float(totals.get("kills", 0.0)),
			"damage": float(totals.get("damage", 0.0)),
			"spent": float(totals.get("spent", 0.0)),
			"damage_taken": float(totals.get("damage_taken", 0.0)),
			"deaths": float(totals.get("deaths", 0.0)),
			"lost_value": float(totals.get("lost_value", 0.0)),
			"buildings": int(owner_data[key].get("buildings", 0)),
			"resources": int(owner_data[key].get("resources", 0)),
			"army": int(owner_data[key].get("army", 0)),
			"vision": int(owner_data[key].get("vision", 0)),
		}
	for team_key in team_vision.keys():
		sample["team_vision"][String(team_key).trim_prefix("t:")] = team_vision[team_key].size()
	for nation_key in nation_vision.keys():
		sample["nation_vision"][String(nation_key).trim_prefix("n:")] = nation_vision[nation_key].size()
	for nt_key in nation_team_vision.keys():
		sample["nation_team_vision"][nt_key] = nation_team_vision[nt_key].size()

	if not samples.is_empty() and absf(float(samples[-1].get("time", -999.0)) - duration_now) < 0.01:
		samples[-1] = sample
	else:
		samples.append(sample)
	duration = duration_now

func _consume_average_fps() -> float:
	var value: float = 0.0
	if _fps_frames > 0:
		value = _fps_sum / float(_fps_frames)
	else:
		value = float(Engine.get_frames_per_second())
	_fps_sum = 0.0
	_fps_frames = 0
	return clampf(value, 0.0, 1000.0)

# 性能曲线：帧率与总单位数都是全局指标，不按国家/阵营拆分
func get_performance_series(field: String) -> Array:
	var points: Array = []
	for s in samples:
		var value: float = float(s.get(field, 0.0))
		# 首帧 Engine FPS 可能为 0，跳过，避免性能图最低值被启动瞬间拉到 0
		if field == "fps" and value <= 0.0:
			continue
		points.append({ "x": float(s.get("time", 0.0)), "y": value })
	if points.is_empty():
		return []
	var color: Color = Color(0.42, 0.92, 0.58) if field == "fps" else Color(0.32, 0.78, 0.98)
	var title: String = "帧率" if field == "fps" else "总单位数"
	return [{
		"key": field,
		"name": title,
		"color": color,
		"points": points,
		"final": float(points[-1]["y"]),
	}]

func get_metric(metric_id: String) -> Dictionary:
	for m in METRICS:
		if m["id"] == metric_id:
			return m
	return METRICS[0]

func get_series(metric_id: String, mode: String) -> Array:
	var groups: Dictionary = {}
	var group_order: Array = []
	for s in samples:
		for key in s["owners"].keys():
			var o: Dictionary = s["owners"][key]
			var gkey: String
			var name: String
			var color: Color
			if mode == "nation":
				var nation := int(o.get("nation", -1))
				var team := int(o.get("team", -1))
				gkey = "n:%d:t:%d" % [nation, team]
				name = _nation_label(nation)
				if team >= 0:
					name += " · " + _team_label(team)
				color = _nation_color(nation)
			else:
				var team := int(o.get("team", -1))
				gkey = "t:%d" % team
				name = _team_label(team)
				color = _team_color(team)
			if not groups.has(gkey):
				groups[gkey] = {
					"key": gkey, "name": name, "color": color,
					"points": [], "final": 0.0, "nation": o.get("nation", -1), "team": o.get("team", -1),
					"team_label": _team_label(int(o.get("team", -1))) if int(o.get("team", -1)) >= 0 else "",
				}
				group_order.append(gkey)

	for gkey in group_order:
		var group: Dictionary = groups[gkey]
		for s in samples:
			var value := 0.0
			var vision_key := ""
			if mode == "nation":
				var nation := int(group["nation"])
				var team := int(group["team"])
				for key in s["owners"].keys():
					var o: Dictionary = s["owners"][key]
					if int(o.get("nation", -1)) == nation and int(o.get("team", -1)) == team:
						value += float(o.get(metric_id, 0))
				if metric_id == "vision":
					var nt_map: Dictionary = s.get("nation_team_vision", {})
					var nt_key := "n:%d:t:%d" % [nation, team]
					if nt_map.has(nt_key):
						value = float(nt_map[nt_key])
					else:
						value = float(s["nation_vision"].get(str(nation), 0))
			else:
				var team := int(group["team"])
				vision_key = str(team)
				for key in s["owners"].keys():
					var o: Dictionary = s["owners"][key]
					if int(o.get("team", -1)) == team:
						value += float(o.get(metric_id, 0))
				if metric_id == "vision":
					value = float(s["team_vision"].get(vision_key, 0))
			group["points"].append({ "x": float(s["time"]), "y": value })
			group["final"] = value
	# 最终值高的排前面，图例更好读
	group_order.sort_custom(func(a, b): return float(groups[a]["final"]) > float(groups[b]["final"]))
	var result: Array = []
	for gkey in group_order:
		result.append(groups[gkey])
	return result

func format_value(metric_id: String, value: float) -> String:
	if metric_id in ["gathered", "produced", "kills", "damage", "resources", "buildings", "army", "vision", "units"]:
		return "%d" % int(round(value))
	if metric_id == "fps":
		return "%.1f" % value
	return "%.1f" % value

# 联机结算：只传采样结果，客户端不需要拥有战斗实体也能绘制曲线
func export_payload() -> Dictionary:
	_capture_astar_stats()
	var eval_data := get_evaluation()
	return {
		"duration": duration,
		"samples": samples,
		"astar_stats": astar_stats,
		"evaluation": eval_data,
	}

func load_payload(payload: Dictionary) -> void:
	duration = float(payload.get("duration", 0.0))
	samples = payload.get("samples", [])
	astar_stats = payload.get("astar_stats", {})
	evaluation = payload.get("evaluation", {})
	_finalized = true

func get_evaluation() -> Dictionary:
	if not evaluation.is_empty():
		return evaluation.duplicate(true)
	evaluation = BattleEvaluation.evaluate(self, battle)
	return evaluation.duplicate(true)

# 把评分导出到 user://，便于版本对比和外部脚本分析。
func save_evaluation(path: String = "user://battle_evaluation.json") -> bool:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(JSON.stringify(get_evaluation(), "  "))
	file.close()
	return true

# 每局单独存档，并维护一份 index.json 方便按时间对比。
func save_evaluation_history() -> String:
	var ev := get_evaluation()
	if ev.is_empty():
		return ""
	DirAccess.make_dir_recursive_absolute(HISTORY_DIR)
	var stamp := Time.get_datetime_string_from_system().replace(":", "-")
	var file_name := "battle_%s.json" % stamp
	var path := "%s/%s" % [HISTORY_DIR, file_name]
	var suffix := 1
	while FileAccess.file_exists(path):
		file_name = "battle_%s_%d.json" % [stamp, suffix]
		path = "%s/%s" % [HISTORY_DIR, file_name]
		suffix += 1
	var data := ev.duplicate(true)
	data["saved_at"] = Time.get_datetime_string_from_system()
	data["app_version"] = AppVersion.version()
	data["map_id"] = String(GameSettings.map_id)
	data["mode"] = int(NetworkManager.selected_mode)
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return ""
	file.store_string(JSON.stringify(data, "  "))
	file.close()
	_update_history_index(file_name, data)
	return path

func _update_history_index(file_name: String, data: Dictionary) -> void:
	var index_path := "%s/index.json" % HISTORY_DIR
	var entries: Array = []
	if FileAccess.file_exists(index_path):
		var old := FileAccess.open(index_path, FileAccess.READ)
		if old:
			var parsed = JSON.parse_string(old.get_as_text())
			old.close()
			if parsed is Array:
				entries = parsed
	var summary := {
		"file": file_name,
		"saved_at": data.get("saved_at", ""),
		"app_version": data.get("app_version", ""),
		"map_id": data.get("map_id", ""),
		"duration": float(data.get("duration", 0.0)),
		"ranking": data.get("ranking", []),
	}
	entries.append(summary)
	if entries.size() > 300:
		entries = entries.slice(entries.size() - 300)
	var out := FileAccess.open(index_path, FileAccess.WRITE)
	if out:
		out.store_string(JSON.stringify(entries, "  "))
		out.close()


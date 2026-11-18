class_name BattleEvaluation
extends RefCounted

# 统一评价 AI 与玩家：输入 BattleStats 的采样，输出 0~100 分项 + 综合分。
# 评分口径只使用服务端已经记录的数据；缺失的指标不会偷偷按 0 分处理。

const WEIGHTS := {
	"result": 20.0,
	"economy": 20.0,
	"military": 25.0,
	"development": 15.0,
	"map": 10.0,
	"execution": 10.0,
}

const DIMENSION_LABELS := {
	"result": "结果",
	"economy": "经济",
	"military": "军事",
	"development": "发展",
	"map": "地图",
	"execution": "执行",
}

static func evaluate(stats, battle = null) -> Dictionary:
	var samples: Array = stats.get("samples") if stats != null else []
	if samples.is_empty():
		return {
			"schema": 1,
			"duration": 0.0,
			"participants": [],
			"ranking": [],
			"weights": WEIGHTS,
			"dimension_labels": DIMENSION_LABELS,
			"note": "没有采样数据，无法评分",
		}

	var duration := maxf(float(stats.get("duration")), 0.1)
	var minutes := maxf(duration / 60.0, 0.1)
	var last: Dictionary = samples[-1]
	var last_owners: Dictionary = last.get("owners", {})
	var participants: Array = []

	for key in last_owners.keys():
		var o: Dictionary = last_owners[key]
		var owner := int(o.get("owner", -1))
		var team := int(o.get("team", -1))
		var nation := int(o.get("nation", -1))
		var rec := _build_raw(key, o, owner, team, nation, samples, minutes, battle)
		participants.append(rec)

	if participants.is_empty():
		return {
			"schema": 1,
			"duration": duration,
			"participants": [],
			"ranking": [],
			"weights": WEIGHTS,
			"dimension_labels": DIMENSION_LABELS,
			"note": "没有参与者数据，无法评分",
		}

	# 相对归一化：同场对手/队友之间比较，避免版本更新后绝对数值漂移。
	var fields := [
		"gather_pm", "damage_pm", "produced_pm", "kd", "trade",
		"buildings_peak", "vision_avg", "vision_peak",
		"damage_per_spent", "kills_per_produced", "spend_pm",
	]
	for field in fields:
		var vals: Array = []
		for rec in participants:
			vals.append(float(rec["raw"].get(field, 0.0)))
		for rec in participants:
			rec["relative"][field] = _relative(float(rec["raw"].get(field, 0.0)), vals)

	for rec in participants:
		var raw: Dictionary = rec["raw"]
		var rel: Dictionary = rec["relative"]
		var spend_ratio: float = clampf(float(raw.get("spend_ratio", 0.0)), 0.0, 1.0) * 100.0
		var scores := {
			"result": _round_score(_result_score(rec, battle)),
			"economy": _round_score(0.55 * float(rel.get("gather_pm", 50.0)) + 0.45 * spend_ratio),
			"military": _round_score(
				0.28 * float(rel.get("damage_pm", 50.0))
				+ 0.24 * float(rel.get("kd", 50.0))
				+ 0.24 * float(rel.get("trade", 50.0))
				+ 0.24 * float(rel.get("produced_pm", 50.0))),
			"development": _round_score(
				0.55 * float(rel.get("buildings_peak", 50.0))
				+ 0.45 * spend_ratio),
			"map": _round_score(
				0.50 * float(rel.get("vision_avg", 50.0))
				+ 0.50 * float(rel.get("vision_peak", 50.0))),
			"execution": _round_score(
				0.50 * float(rel.get("damage_per_spent", 50.0))
				+ 0.50 * float(rel.get("kills_per_produced", 50.0))),
		}
		var overall := 0.0
		for dimension in WEIGHTS.keys():
			overall += float(scores.get(dimension, 0.0)) * float(WEIGHTS[dimension]) / 100.0
		rec["scores"] = scores
		rec["overall"] = _round_score(overall)

	participants.sort_custom(func(a, b): return float(a["overall"]) > float(b["overall"]))
	var ranking: Array = []
	for i in range(participants.size()):
		var rec: Dictionary = participants[i]
		ranking.append({
			"rank": i + 1,
			"name": rec["name"],
			"team": rec["team"],
			"is_ai": rec["is_ai"],
			"overall": rec["overall"],
		})

	var performance := {
		"fps_avg": _sample_avg(samples, "fps"),
		"units_peak": _sample_peak(samples, "units"),
		"astar": stats.get("astar_stats") if stats != null else {},
	}

	return {
		"schema": 1,
		"duration": duration,
		"weights": WEIGHTS,
		"dimension_labels": DIMENSION_LABELS,
		"winner_team": _winner_team(battle),
		"participants": participants,
		"ranking": ranking,
		"performance": performance,
	}

static func _build_raw(key: String, o: Dictionary, owner: int, team: int, nation: int,
		samples: Array, minutes: float, battle) -> Dictionary:
	var gathered := float(o.get("gathered", 0.0))
	var produced := float(o.get("produced", 0.0))
	var kills := float(o.get("kills", 0.0))
	var damage := float(o.get("damage", 0.0))
	var spent := float(o.get("spent", 0.0))
	var taken := float(o.get("damage_taken", 0.0))
	var deaths := float(o.get("deaths", 0.0))
	var lost_value := float(o.get("lost_value", 0.0))
	var army_sum := 0.0
	var army_peak := 0.0
	var building_sum := 0.0
	var building_peak := 0.0
	var vision_sum := 0.0
	var vision_peak := 0.0
	var resource_sum := 0.0
	var sample_count := 0
	for s in samples:
		var owners: Dictionary = s.get("owners", {})
		if not owners.has(key):
			continue
		var so: Dictionary = owners[key]
		var army := float(so.get("army", 0.0))
		var buildings := float(so.get("buildings", 0.0))
		var vision := float(so.get("vision", 0.0))
		var resources := float(so.get("resources", 0.0))
		army_sum += army
		army_peak = maxf(army_peak, army)
		building_sum += buildings
		building_peak = maxf(building_peak, buildings)
		vision_sum += vision
		vision_peak = maxf(vision_peak, vision)
		resource_sum += resources
		sample_count += 1
	var inv := 1.0 / maxf(float(sample_count), 1.0)
	var map_cells := float(RTSConfig.MAP_SIZE * RTSConfig.MAP_SIZE)
	var raw := {
		"gathered": gathered,
		"produced": produced,
		"kills": kills,
		"damage": damage,
		"spent": spent,
		"damage_taken": taken,
		"deaths": deaths,
		"lost_value": lost_value,
		"gather_pm": gathered / minutes,
		"produced_pm": produced / minutes,
		"kills_pm": kills / minutes,
		"damage_pm": damage / minutes,
		"spend_pm": spent / minutes,
		"spend_ratio": clampf(spent / maxf(gathered, 1.0), 0.0, 1.0),
		"kd": kills / maxf(deaths, 1.0),
		"trade": damage / maxf(taken, 1.0),
		"damage_per_spent": damage / maxf(spent, 1.0),
		"kills_per_produced": kills / maxf(produced, 1.0),
		"army_avg": army_sum * inv,
		"army_peak": army_peak,
		"buildings_avg": building_sum * inv,
		"buildings_peak": building_peak,
		"vision_avg": vision_sum * inv,
		"vision_peak": vision_peak,
		"vision_pct": clampf(vision_sum * inv / maxf(map_cells, 1.0), 0.0, 1.0) * 100.0,
		"resources_avg": resource_sum * inv,
	}
	return {
		"key": key,
		"owner": owner,
		"team": team,
		"nation": nation,
		"name": _participant_name(owner, team, nation, battle),
		"is_ai": _is_ai(owner, battle),
		"raw": raw,
		"relative": {},
	}

static func _relative(value: float, values: Array) -> float:
	var max_value := 0.0
	for v in values:
		max_value = maxf(max_value, float(v))
	if max_value <= 0.0001:
		return 50.0
	return clampf(value / max_value * 100.0, 0.0, 100.0)

static func _result_score(rec: Dictionary, battle) -> float:
	var winner := _winner_team(battle)
	if winner < 0:
		return 50.0
	return 100.0 if int(rec.get("team", -1)) == winner else 0.0

static func _winner_team(battle) -> int:
	if battle == null:
		return -1
	var value = battle.get("winner_team")
	return int(value) if value != null else -1

static func _is_ai(owner: int, battle) -> bool:
	if battle == null or owner < 0:
		return false
	var ai_players = battle.get("ai_players")
	if ai_players is Dictionary and ai_players.has(owner):
		return true
	var pinfo = battle.get("player_info")
	if pinfo is Dictionary and pinfo.has(owner):
		return bool(pinfo[owner].get("is_ai", false))
	return false

static func _participant_name(owner: int, team: int, nation: int, battle) -> String:
	var nation_name := ""
	if battle != null and battle.has_method("get_nation_name"):
		nation_name = String(battle.get_nation_name(nation))
	if nation_name == "":
		nation_name = "未知"
	var kind := "AI" if _is_ai(owner, battle) else "玩家"
	return "%s %d · %s" % [kind, owner if owner >= 0 else team, nation_name]

static func _sample_avg(samples: Array, field: String) -> float:
	var total := 0.0
	var count := 0
	for s in samples:
		var v := float(s.get(field, 0.0))
		if field == "fps" and v <= 0.0:
			continue
		total += v
		count += 1
	return total / maxf(float(count), 1.0)

static func _sample_peak(samples: Array, field: String) -> float:
	var peak := 0.0
	for s in samples:
		peak = maxf(peak, float(s.get(field, 0.0)))
	return peak

static func _round_score(value: float) -> int:
	return int(round(clampf(value, 0.0, 100.0)))

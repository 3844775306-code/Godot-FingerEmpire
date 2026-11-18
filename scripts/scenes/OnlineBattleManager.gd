class_name OnlineBattleManager
extends RTSBattleManager

# ==================== 模式与玩家管理 ====================
var game_mode: int = NetworkManager.GameMode.ONEvONE

# Compact entity array indices (no string keys = faster + smaller)
enum E { ID=0, EID, TYPE, TEAM, X, Y, Z, HEALTH, MAX_HEALTH, ATTACK, ATTACK_SPEED, MELEE_ARMOR, SHIELD_ARMOR, SPEED, VISION, BODY_R, TARGET_TYPE, OWNER, LEVEL, ORDER, HOLD, NAME, ENTITY_ID, WAYPOINTS, ROT_Y, ASTAR_PATH, GARRISONED, NATION, IN_ACTION_RANGE, ATTACK_SEQ, UNIT_EXTRA }
enum EB { UPGRADE=0, MAX_UPGRADE, CAN_UPGRADE, BUILD_TIMER, MAX_BUILD, PROD_CURRENT, PROD_PROGRESS, PROD_QSIZE, UPGRADE_TIMER, MAX_UPGRADE_TIME, GARRISON_COUNT, REPAIR_TIMER, MAX_REPAIR, CAN_REPAIR, REPAIR_PENDING, BUILDER_COUNT, AWAITING_BUILDER, GARRISON_UNITS }
const SNAP_VERSION = 9  # 9 = 建筑施工/修理增加农民登记状态（等待农民/赶路中）

# 1v1 专用
var player_teams: Dictionary = {}         # peer_id -> team
var auto_attack_teams: Dictionary = {}    # 1v1: team -> bool
var auto_attack_peers: Dictionary = {}    # 2v2/3v3: peer_id -> bool
var quartermaster_teams: Dictionary = {}  # 1v1: team -> bool
var quartermaster_peers: Dictionary = {}  # 2v2/3v3: peer_id -> bool
# 智能军队官：开关与阈值都由客户端命令上报，服务端按玩家存下来
var army_officer_teams: Dictionary = {}   # 1v1: team -> bool
var army_officer_peers: Dictionary = {}   # 2v2/3v3: peer_id -> bool
var army_officer_team_thresholds: Dictionary = {}  # 1v1: team -> {unit_id: int}
var army_officer_peer_thresholds: Dictionary = {}  # 2v2/3v3: peer_id -> {unit_id: int}

# 2v2 专用
var player_info: Dictionary = {}          # peer_id -> { "team": int, "slot": int, "alive": bool, "color": Color, "nation": int }
var player_castles: Dictionary = {}       # peer_id -> Building
var player_population: Dictionary = {}    # peer_id -> { "current": int, "max": int }
# 删除原来的：var player_resource_limits: Dictionary = {}
# 新增
var player_limits_dict: Dictionary = {}   # 用于 2v2，key = peer_id  # peer_id -> { "gold": int, ... }
# 国家选择暂存
var pending_nations: Dictionary = {}      # peer_id -> nation

# 游戏状态
var has_game_started: bool = false
var snapshot_seq = 0
var player_last_snapshot_ids: Dictionary = {}   # peer_id -> Array[int]  # peer_id -> Array[int]
var player_all_visible_ids: Dictionary = {}     # peer_id -> Dictionary (所有可见实体ID，用于死亡检测)
# 快照系统
var snapshot_timer: float = 0.0
const SNAPSHOT_INTERVAL: float = 0.04
var broadcast_enabled: bool = false

# 联机只有主机跑战斗逻辑；客户端（broadcast_enabled=false）不生成/结算中立废墟
func is_battle_authority() -> bool:
	return broadcast_enabled
var _snap_sent: int = 0
var _snap_sent_rate: int = 0
var _snap_sent_timer: float = 0.0
var last_snapshot_cache: Dictionary = {}
var team_explored_resources: Dictionary = {}
var _mp_shift_held: bool = false
var _bullet_cache: Array = []       # cached bullet list, refreshed once per snap
var _map_send_seq: int = 0          # 地图分块传输 ID，客户端据此重置重组缓冲

# ==================== 警报系统（服务器→客户端） ====================
# 警报是一次性事件：主通道是可靠 RPC 直发给该阵营的每个玩家；
# 同时把最近几秒的警报塞进快照做兜底——快照虽然走 unreliable，但会连续重发多帧，
# 只要 RPC 路径出问题（例如组队模式没建 player_teams）客户端仍能看到播报。
const ALERT_SNAPSHOT_TTL_MS: int = 3000
var _recent_alerts: Dictionary = {}   # team -> Array[{id,msg,color,until}]
var _alert_seq: int = 0

# 兼容 1v1（只填 player_teams）和 2v2/3v3（只填 player_info）两套队伍表。
func _alert_team_of_peer(pid: int) -> int:
	if player_info.has(pid):
		return int(player_info[pid].get("team", -1))
	if player_teams.has(pid):
		return int(player_teams[pid])
	return -1

func _record_recent_alert(target_team: int, msg: String, color: Color, teams: Array = [], alert_kind: int = 0, is_castle: bool = false, nations: Array = [], alert_pos: Vector3 = Vector3.ZERO, source_owner: int = -1) -> int:
	_alert_seq += 1
	var alert_id: int = _alert_seq
	var now: int = Time.get_ticks_msec()
	var arr: Array = _recent_alerts.get(target_team, [])
	for i in range(arr.size() - 1, -1, -1):
		if int(arr[i].get("until", 0)) < now:
			arr.remove_at(i)
	arr.append({
		"id": alert_id, "msg": msg, "color": color, "teams": teams.duplicate(),
		"kind": alert_kind, "castle": is_castle, "nations": nations.duplicate(),
		"pos": alert_pos, "owner": source_owner,
		"until": now + ALERT_SNAPSHOT_TTL_MS,
	})
	_recent_alerts[target_team] = arr
	return alert_id

func _alerts_for_team(team: int) -> Array:
	var out: Array = []
	var now: int = Time.get_ticks_msec()
	for alert in _recent_alerts.get(team, []):
		if int(alert.get("until", 0)) >= now:
			out.append({
				"id": int(alert["id"]),
				"msg": alert["msg"],
				"color": alert["color"],
				"teams": alert.get("teams", []),
				"kind": int(alert.get("kind", 0)),
				"castle": bool(alert.get("castle", false)),
				"nations": alert.get("nations", []),
				"pos": alert.get("pos", Vector3.ZERO),
				"owner": int(alert.get("owner", -1)),
			})
	return out

# 该 peer 是否是真实在线客户端：跳过房主自己、AI 占位 peer、未连接 peer。
# 组队模式里 player_teams 是空的（队伍信息只在 player_info），所以这里两份表都查。
func _is_alert_client(pid: int, peers: PackedInt32Array) -> bool:
	if int(pid) == 1 or not peers.has(int(pid)):
		return false
	return not is_ai_peer(int(pid))

func _queue_client_alert(target_key, msg: String, color: Color = Color(1.0, 0.2, 0.1), teams: Array = [], alert_kind: int = 0, is_castle: bool = false, nations: Array = [], alert_pos: Vector3 = Vector3.ZERO, source_owner: int = -1):
	var target_team: int = int(target_key)
	var alert_id: int = _record_recent_alert(target_team, msg, color, teams, alert_kind, is_castle, nations, alert_pos, source_owner)
	if multiplayer.multiplayer_peer == null:
		return
	var peers: PackedInt32Array = multiplayer.get_peers()
	var sent: Dictionary = {}
	for pid in player_info.keys():
		if not _is_alert_client(int(pid), peers) or sent.has(int(pid)):
			continue
		if _alert_team_of_peer(int(pid)) != target_team:
			continue
		sent[int(pid)] = true
		NetworkManager._client_receive_alert.rpc_id(int(pid), msg, color, alert_id, teams, alert_kind, is_castle, nations, alert_pos, source_owner)
	# 1v1 的客户端只登记在 player_teams 里，player_info 只有房主；补扫一遍。
	for pid in player_teams.keys():
		if not _is_alert_client(int(pid), peers) or sent.has(int(pid)):
			continue
		if _alert_team_of_peer(int(pid)) != target_team:
			continue
		sent[int(pid)] = true
		NetworkManager._client_receive_alert.rpc_id(int(pid), msg, color, alert_id, teams, alert_kind, is_castle, nations, alert_pos, source_owner)

# Override: queue alerts for clients in online mode
# source_teams 是战报涉及的国家队伍（可以是单个 int，也可以是数组），
# 只用于客户端着色与显示国家名；target_team 决定推给哪一方：
# -1 表示双方都发（城堡被毁、游戏结束这类全局事件）。
func _show_hud_alert(msg: String, color: Color = Color(1.0, 0.2, 0.1), source_teams = -1, target_team: int = -1, alert_kind: int = 0, is_castle: bool = false, nations: Array = [], alert_pos: Vector3 = Vector3.ZERO, source_owner: int = -1):
	var team_list: Array = _alert_team_list(source_teams)
	if target_team < 0:
		# 全局警报：双方都发，房主本地也显示
		super._show_hud_alert(msg, color, team_list, -1, alert_kind, is_castle, nations, alert_pos, source_owner)
		_queue_client_alert(RTSConfig.Team.BLUE, msg, color, team_list, alert_kind, is_castle, nations, alert_pos, source_owner)
		_queue_client_alert(RTSConfig.Team.RED, msg, color, team_list, alert_kind, is_castle, nations, alert_pos, source_owner)
	else:
		# 阵营事件：只发给该阵营；房主仅在本方阵营事件时本地显示，避免看到敌方播报
		if target_team == _host_player_team():
			super._show_hud_alert(msg, color, team_list, -1, alert_kind, is_castle, nations, alert_pos, source_owner)
		_queue_client_alert(target_team, msg, color, team_list, alert_kind, is_castle, nations, alert_pos, source_owner)

# 该队伍里是否有真人玩家：AI 队友（合成 peer）的战报要生成给同队的真人，
# 但敌方 AI 的战报同样只在敌方队伍里有真人时才生成（推送也只发给该队）。
func team_has_human_player(team: int) -> bool:
	if team < 0:
		return false
	for pid in player_info.keys():
		if int(player_info[pid].get("team", -1)) == team and not is_ai_peer(int(pid)):
			return true
	for pid in player_teams.keys():
		if int(player_teams[pid]) == team and not is_ai_peer(int(pid)):
			return true
	return false

# 房主（peer 1）所在队伍：用于过滤服务器本地 HUD 上的播报
func is_ai_peer(peer_id: int) -> bool:
	if peer_id < 0:
		return true
	return bool(player_info.get(peer_id, {}).get("is_ai", false))

func _host_player_team() -> int:
	if player_info.has(1):
		return int(player_info[1].team)
	if player_teams.has(1):
		return int(player_teams[1])
	return RTSConfig.Team.BLUE

# 统计面板：联机本地玩家是房主 peer 1
func get_local_owner_id() -> int:
	return 1

func get_local_team() -> int:
	return _host_player_team()

# ==================== 采集统计（服务器端统一计算） ====================
var team_gather_counts: Dictionary = {}     # team 或 peer_id -> {"gold":0, "wood":0, ...}
var team_res_snapshots: Dictionary = {}     # 用于计算收入速率的资源快照
var team_income_rates: Dictionary = {}      # team 或 peer_id -> {"gold":0.0, ...}
var _gather_stat_timer: float = 0.0
var _income_calc_timer: float = 0.0

func get_mp_shift() -> bool:
	return _mp_shift_held

# 组队模式的人类玩家表只存在 player_info 里，基类按 ai_players 会查不到。
func get_team_of_owner(owner: int) -> int:
	if player_info.has(owner):
		return int(player_info[owner].get("team", -1))
	if player_teams.has(owner):
		return int(player_teams[owner])
	return super.get_team_of_owner(owner)

func get_human_owners() -> Array:
	var out: Array = []
	for pid in player_info.keys():
		if not bool(player_info[pid].get("is_ai", false)) and bool(player_info[pid].get("alive", true)):
			out.append(int(pid))
	for pid in player_teams.keys():
		if not out.has(int(pid)):
			out.append(int(pid))
	return out

func get_player_roster() -> Dictionary:
	var out: Dictionary = {}
	for pid in player_info.keys():
		var info: Dictionary = player_info[pid]
		out[int(pid)] = {
			"team": int(info.get("team", -1)),
			"slot": int(info.get("slot", 0)),
			"nation": int(info.get("nation", -1)),
			"alive": bool(info.get("alive", true)),
			"is_ai": bool(info.get("is_ai", false)),
		}
	for pid in player_teams.keys():
		if not out.has(int(pid)):
			out[int(pid)] = {
				"team": int(player_teams[pid]), "slot": 0, "nation": -1,
				"alive": true, "is_ai": false,
			}
	return out

func get_resources_for(owner_id: int) -> Dictionary:
	if player_resources.has(owner_id):
		return player_resources[owner_id]
	if owner_id == -1:
		return enemy_resources
	if player_teams.has(owner_id):
		var team = player_teams[owner_id]
		if team == RTSConfig.Team.BLUE:
			return player_resources.get(1, {})
		return enemy_resources
	if player_info.has(owner_id):
		return player_resources.get(owner_id, {})
	return {}

# HUD/建造 桥接：在线模式返回房主(peer_id=1)数据
func get_host_resources() -> Dictionary:
	return player_resources.get(1, {"gold":0, "wood":0, "stone":0, "food":0, "oil":0})
func get_host_pop() -> int:
	return player_population.get(1, {}).get("current", 0)
func get_host_max_pop() -> int:
	return player_population.get(1, {}).get("max", 20)
func get_host_limits() -> Dictionary:
	return player_limits_dict.get(1, {"gold":500, "wood":500, "stone":500, "food":500, "oil":0})

func get_limits_for(owner_id: int) -> Dictionary:
	if player_limits_dict.has(owner_id):
		return player_limits_dict[owner_id]
	return super.get_limits_for(owner_id)
func get_host_team() -> int:
	if player_info.has(1): return player_info[1].team
	if player_teams.has(1): return player_teams[1]
	return RTSConfig.Team.BLUE

func deduct_resources_for(owner_id: int, cost: Dictionary) -> bool:
	var res = get_resources_for(owner_id)
	if res.is_empty(): return false
	for k in cost:
		if res.get(k, 0) < cost[k]: return false
	for k in cost:
		res[k] -= cost[k]
	if battle_stats:
		var spent := 0.0
		for v in cost.values():
			spent += float(v)
		battle_stats.record_spent(owner_id, int(player_info.get(owner_id, {}).get("team", -1)), spent)
	return true

func add_resource_for(owner_id: int, type: String, amount: int):
	var res = get_resources_for(owner_id)
	if res.has(type):
		var lim = 99999
		if player_limits_dict.has(owner_id):
			lim = player_limits_dict[owner_id].get(type, 99999)
		res[type] = min(res[type] + amount, lim)

func update_player_limits(peer_id: int):
	if not player_limits_dict.has(peer_id):
		player_limits_dict[peer_id] = {"gold":500, "wood":500, "stone":500, "food":500, "oil":0}
	var limits = player_limits_dict[peer_id]
	var castle = 0
	var warehouse_bonus = 0
	var shipyard = 0
	for entity in get_tree().get_nodes_in_group("storage_buildings"):
		if entity.health > 0 and entity.owner_peer_id == peer_id and entity.team == player_info[peer_id].team:
			if entity.entity_id == 20: castle += 1
			elif entity.entity_id == 22 and entity.build_timer <= 0: warehouse_bonus += entity.building_data.get("storage_bonus", 0)
			elif entity.entity_id == 23: shipyard += 1
	limits["gold"] = 500 + castle*300 + warehouse_bonus
	limits["wood"] = 500 + castle*300 + warehouse_bonus
	limits["stone"] = 500 + castle*300 + warehouse_bonus
	limits["food"] = 500 + castle*300 + warehouse_bonus
	limits["oil"] = shipyard * 700
# 增加指定玩家的资源
func add_player_resource(peer_id: int, type: String, amount: int):
	if not player_resources.has(peer_id):
		player_resources[peer_id] = {"gold":100, "wood":100, "stone":100, "food":100, "oil":0}
	var res = player_resources[peer_id]
	var limits = player_limits_dict.get(peer_id, {})
	if res.has(type):
		res[type] = min(res[type] + amount, limits.get(type, 99999))

# 交付资源（玩家农民返回城堡/仓库时调用）
func deliver_player_resources(peer_id: int, cargo: Dictionary):
	var mult = 1.0
	if player_info.get(peer_id, {}).get("is_ai", false):
		var pinfo = player_info.get(peer_id, {})
		var diff = int(pinfo.get("difficulty",
			GameSettings.red_ai_difficulty if pinfo.get("team", -1) == RTSConfig.Team.RED else GameSettings.blue_ai_difficulty))
		if diff == GameSettings.AIDifficulty.NORMAL: mult = 2.0
		elif diff >= GameSettings.AIDifficulty.HARD: mult = 3.0
	for type in cargo:
		var amount = int(cargo[type] * mult)
		if battle_stats:
			battle_stats.record_gathered(peer_id, int(player_info.get(peer_id, {}).get("team", -1)), amount)
		add_player_resource(peer_id, type, amount)

# 减少玩家资源
func deduct_player_resources(peer_id: int, cost: Dictionary) -> bool:

	if not player_resources.has(peer_id): return false

	var res = player_resources[peer_id]

	# Check all resources are sufficient first to prevent negative values
	for type in cost:
		if res.get(type, 0) < cost[type]:
			return false

	# All sufficient, deduct
	for type in cost:
		res[type] -= cost[type]
	if battle_stats:
		var spent := 0.0
		for v in cost.values():
			spent += float(v)
		battle_stats.record_spent(peer_id, int(player_info.get(peer_id, {}).get("team", -1)), spent)
	return true

# 增加指定玩家人口
func increase_player_population(peer_id: int, amount: int = 1):
	if player_population.has(peer_id):
		player_population[peer_id]["current"] += amount

# 减少指定玩家人口
func decrease_player_population(peer_id: int, amount: int = 1):
	if player_population.has(peer_id):
		player_population[peer_id]["current"] = max(0, player_population[peer_id]["current"] - amount)

# 检查该玩家是否可以训练单位（人口未满）
func can_player_train(peer_id: int) -> bool:
	if not player_population.has(peer_id): return false
	var pop = player_population[peer_id]
	return pop["current"] < pop["max"]*2
func update_player_population(peer_id: int):
	if not player_population.has(peer_id):
		player_population[peer_id] = {"current": 0, "max": 20}
	var max_pop = 0
	var info = player_info[peer_id]
	for entity in get_tree().get_nodes_in_group("pop_buildings"):
		if entity.owner_peer_id == peer_id and entity.health > 0:
			if entity.entity_id == 20: max_pop += 20
			elif entity.entity_id == 28: max_pop += 10
	if info:
		max_pop += NationBonuses.get_population_bonus(int(info.get("nation", team_nations.get(info.team, -1))))
	if is_research_mode():
		max_pop += research_pop_bonus(peer_id, int(info.get("team", team_nations.get(peer_id, -1))) if info else -1)
	player_population[peer_id]["max"] = max_pop

# ==================== 生命周期 ====================
func _ready():
	game_mode = NetworkManager.selected_mode

	if game_mode == NetworkManager.GameMode.ONEvONE:
		RTSConfig.MAP_SIZE = 100
		
	else:
		RTSConfig.MAP_SIZE = 150
	
	is_online = true
	super._ready()                         # 父类 _ready 因 is_online=true 不会生成实体
	# 客户端画面同步前先冻结服务器：避免客户端还在等地图时，服务器已经跑了一段游戏逻辑。
	set_process(false)
	set_physics_process(false)
	if multiplayer.get_peers().size() > 0:
		NetworkManager.show_battle_loading("正在等待所有玩家加载…")
	add_to_group("online_battle_manager")
	if not NetworkManager.player_left.is_connected(_on_battle_player_left):
		NetworkManager.player_left.connect(_on_battle_player_left)
	#set_process_input(false)

	game_mode = NetworkManager.selected_mode
	if game_mode == NetworkManager.GameMode.ONEvONE:
		RTSConfig.MAP_SIZE = 100
		await _init_1v1()
	else:
		RTSConfig.MAP_SIZE = 150
		await _init_team_mode()

func _finish_loading(peers: Array) -> void:
	for pid in peers:
		NetworkManager.notify_battle_started.rpc_id(pid)
	NetworkManager.hide_battle_loading()

# 联机对局中玩家掉线：保留他的资源、城堡与单位，立即交给同席位难度的 AI 托管。
func _on_battle_player_left(peer_id: int) -> void:
	if not has_game_started or game_over:
		return
	for c in get_children():
		if c is AIController and int(c.my_peer_id) == peer_id:
			return
	var team := -1
	var slot := 0
	var nation := -1
	var color := Color.WHITE
	if player_info.has(peer_id):
		var info: Dictionary = player_info[peer_id]
		if bool(info.get("is_ai", false)):
			return
		team = int(info.get("team", -1))
		slot = int(info.get("slot", 0))
		nation = int(info.get("nation", -1))
		color = info.get("color", Color.WHITE)
		info["is_ai"] = true
		info["difficulty"] = NetworkManager.get_seat_difficulty(team, slot)
	elif player_teams.has(peer_id):
		# 1v1 的远程玩家只在 player_teams 里；补一份 player_info 给 AI 查资源/国家。
		team = int(player_teams[peer_id])
		nation = int(team_nations.get(team, -1))
		color = RTSConfig.COLOR_POOL[team] if team >= 0 and team < RTSConfig.COLOR_POOL.size() else Color.WHITE
		var seat := NetworkManager.get_peer_seat(peer_id)
		slot = int(seat.get("index", 0))
		player_info[peer_id] = {
			"team": team, "slot": slot, "alive": true, "is_ai": true,
			"color": color, "nation": nation,
			"difficulty": NetworkManager.get_seat_difficulty(team, slot),
		}
	else:
		return
	var difficulty := int(player_info[peer_id].get("difficulty",
		NetworkManager.get_seat_difficulty(team, slot)))
	var controller := AIController.new()
	controller.my_peer_id = peer_id
	controller.my_team = team
	controller.difficulty_override = difficulty
	add_child(controller)
	_show_hud_alert("玩家 %d 掉线，已由 AI 托管" % peer_id,
		Color(1.0, 0.72, 0.25), -1, team)

# ---------- 1v1 初始化 ----------
func _init_1v1():
	# 席位在开局前已经由大厅确定：房主坐哪边、远程玩家坐哪边都按席位表来，
	# 不再用“房主一定蓝、远程一定红”的旧假设。
	var host_seat := NetworkManager.get_peer_seat(1)
	var host_team: int = int(host_seat.get("team", RTSConfig.Team.BLUE))
	if host_team != RTSConfig.Team.BLUE and host_team != RTSConfig.Team.RED:
		host_team = RTSConfig.Team.BLUE
	var enemy_team: int = RTSConfig.Team.RED if host_team == RTSConfig.Team.BLUE else RTSConfig.Team.BLUE

	var peers: Array = []
	for pid in multiplayer.get_peers():
		if int(NetworkManager.get_peer_seat_team(int(pid))) == enemy_team:
			peers.append(int(pid))
	peers.sort()

	# 房主
	player_teams[1] = host_team
	var host_nation: int = int(NetworkManager.pending_nations.get(1, GameSettings.player_nation))
	player_info[1] = {
		"team": host_team, "slot": 0, "alive": true, "is_ai": false,
		"color": RTSConfig.COLOR_POOL[host_team], "nation": host_nation,
		"difficulty": NetworkManager.get_seat_difficulty(host_team, 0),
	}
	player_resources[1] = {"gold":100, "wood":100, "stone":100, "food":100, "oil":0}
	player_population[1] = {"current": 3, "max": 20}
	team_nations[host_team] = host_nation

	# 对面席位：有人就等他的国家选择；空席位由 AI 托管。
	var enemy_row: Array = NetworkManager.lobby_seats.get(enemy_team, [])
	var enemy_occupant: int = int(enemy_row[0]) if not enemy_row.is_empty() else NetworkManager.LOBBY_AI_SEAT
	if enemy_occupant >= 1 and not multiplayer.get_peers().has(enemy_occupant):
		enemy_occupant = NetworkManager.LOBBY_AI_SEAT
	var enemy_nation := -1
	var enemy_ai_id := -1
	if enemy_occupant >= 1:
		player_teams[enemy_occupant] = enemy_team
		player_resources[enemy_occupant] = {"gold":100, "wood":100, "stone":100, "food":100, "oil":0}
		player_population[enemy_occupant] = {"current": 3, "max": 20}
		while not NetworkManager.pending_nations.has(enemy_occupant):
			await get_tree().process_frame
		enemy_nation = int(NetworkManager.pending_nations[enemy_occupant])
	else:
		# 1v1 空席位由真 AI 接管，而不是只放一个不会动的木桩。
		var ai_id := _generate_ai_id(enemy_team, 0)
		_create_ai_player(ai_id, enemy_team, 0)
		player_teams[ai_id] = enemy_team
		enemy_ai_id = ai_id
		enemy_nation = int(team_nations.get(enemy_team, -1))
	team_nations[enemy_team] = enemy_nation

	# 等客户端把战斗场景加载完再发地图：数据早到会被丢弃，客户端就会黑屏
	await NetworkManager.wait_clients_scene_ready(peers)
	_send_map_data(peers)
	await NetworkManager.wait_clients_map_ready(peers)
	for pid in peers:
		NetworkManager._notify_team.rpc_id(pid, player_teams[pid])

	has_game_started = true
	_init_entities_deferred()   # 父类实体生成会使用已经确定的 team_nations
	if enemy_ai_id >= 0:
		# 父类给敌方初始农民留了 owner=-1，交给 1v1 AI 后才能被它调度。
		for e in $Entities.get_children():
			if e is GameEntity and e.team == enemy_team and e.owner_peer_id == -1:
				e.owner_peer_id = enemy_ai_id
	for pid in player_teams.keys():
		var team = player_teams[pid]
		var castle = get_castle_by_team(team)
		if castle: castle.owner_peer_id = pid
		_owner_nations[int(pid)] = int(team_nations.get(team, -1))
	_player_colors.clear()
	for pid in player_teams.keys():
		_player_colors[pid] = RTSConfig.COLOR_POOL[player_teams[pid]]
	# 先发初始资源/人口/主城位置，等客户端确认收到后再解除暂停
	await get_tree().process_frame
	for pid in peers:
		var team = player_teams[pid]
		var castle = get_castle_by_team(team)
		var cpos = castle.global_position if castle else Vector3.ZERO
		NetworkManager.notify_initial_state.rpc_id(pid, player_resources.get(pid, {}), player_population.get(pid, {}), cpos)
	await NetworkManager.wait_clients_initial_ready(peers)
	_finish_loading(peers)
	set_process(true)
	set_physics_process(true)
	broadcast_enabled = true

# 随机一个不与指定国家重复的 AI 国家。
func _pick_random_nation_excluding(exclude: int) -> int:
	var pool: Array = []
	for n in range(RTSConfig.Nation.size()):
		if n != exclude:
			pool.append(n)
	if pool.is_empty():
		return RTSConfig.Nation.VIKING
	return int(pool[SimRandom.randi() % pool.size()])

# ---- 颜色调试 ----
var _color_debug_done: bool = false
func _debug_print_colors():
	if _color_debug_done: return
	_color_debug_done = true
	print("[ColorDebug] ===== 玩家颜色分配 =====")
	for pid in player_info.keys():
		var info = player_info[pid]
		print("[ColorDebug] peer=%d team=%s slot=%d color=%s" % [pid, "BLUE" if info.team == RTSConfig.Team.BLUE else "RED", info.slot, str(info.color)])
	#print("[ColorDebug] all_player_colors dict: ", all_player_colors if "all_player_colors" in locals() else "(not built yet)")
	print("[ColorDebug] =========================")

# ---------- 组队模式初始化（2v2 / 3v3 共用） ----------
func _init_team_mode():

	RTSConfig.MAP_SIZE = 150

	# 完全重新生成地图（不依赖旧的 Map 节点状态）
	# 立即移除旧地图节点（避免引用残留）
	var old_map = $Map
	if old_map:
		remove_child(old_map)
		old_map.queue_free() # 删除旧地图
	var map_node = load("res://scripts/map/Ground.gd").new()
	map_node.name = "Map"
	add_child(map_node)
	# P4：地图种子记到 GameSettings.map_seed，回放/复现时同一张图；
	# 随机源改走 SimRandom，避免联机对局的状态随机来自不可复现的全局 RNG。
	if int(GameSettings.map_seed) == 0:
		GameSettings.map_seed = int(SimRandom.randi() & 0x7fffffff)
	map_node.custom_seed = int(GameSettings.map_seed)
	# 手动调用 _ready 来生成地形、城堡、资源
	map_node._ready()
	# 确保 terrain_grid 已经填充
	print("[服务器] 组队地图已重建，尺寸:", RTSConfig.MAP_SIZE, " 地形网格大小:", map_node.terrain_grid.size())

	NetworkManager.refresh_mode_from_lobby()
	var blue_row: Array = NetworkManager.lobby_seats.get(RTSConfig.Team.BLUE, [])
	var red_row: Array = NetworkManager.lobby_seats.get(RTSConfig.Team.RED, [])
	# 先建所有真人，AI 国家选择时才能避开真人已选国家。
	var real_pids: Array = []
	for team in [RTSConfig.Team.RED, RTSConfig.Team.BLUE]:
		var row: Array = red_row if team == RTSConfig.Team.RED else blue_row
		for slot in range(row.size()):
			var occupant: int = int(row[slot])
			if occupant < 1:
				continue
			# 远程玩家必须等到他的国家选择；房主用本地缓存/设置兜底。
			var nation: int = 0
			if occupant == 1:
				nation = int(NetworkManager.pending_nations.get(1, GameSettings.player_nation))
			else:
				while not NetworkManager.pending_nations.has(occupant):
					await get_tree().process_frame
				nation = int(NetworkManager.pending_nations[occupant])
			player_info[occupant] = {
				"team": team, "slot": slot, "alive": true,
				"color": _pick_player_color(team, slot),
				"nation": nation, "is_ai": false,
				"difficulty": NetworkManager.get_seat_difficulty(team, slot),
			}
			player_resources[occupant] = { "gold": 100, "wood": 100, "stone": 100, "food": 100, "oil": 0 }
			player_population[occupant] = { "current": 3, "max": 20 }
			if occupant != 1:
				real_pids.append(occupant)
			print("[组队] 玩家 ", occupant, " 进驻队伍 ", "红" if team == RTSConfig.Team.RED else "蓝", " 席位 ", slot)

	# 再按席位补 AI：空席位默认由 AI 托管。
	for team in [RTSConfig.Team.RED, RTSConfig.Team.BLUE]:
		var row: Array = red_row if team == RTSConfig.Team.RED else blue_row
		for slot in range(row.size()):
			if int(row[slot]) >= 1:
				continue
			var ai_id := _generate_ai_id(team, slot)
			_create_ai_player(ai_id, team, slot)
			print("[组队] 空席位改由 AI 托管, peer_id=", ai_id, " slot=", slot)

	# team_nations 只做无 owner 实体的兜底：优先取该队第一个真人的国家。
	for team in [RTSConfig.Team.RED, RTSConfig.Team.BLUE]:
		for pid in player_info.keys():
			var info: Dictionary = player_info[pid]
			if int(info.get("team", -1)) == team and not bool(info.get("is_ai", false)):
				team_nations[team] = int(info.get("nation", -1))
				break
	print("[组队] 最终分配: 红方", red_row.size(), "席位, 蓝方", blue_row.size(), "席位, 远程真人", real_pids.size())

	# 广播颜色、地图、队伍信息等（保持不变）
	var all_player_colors = {}
	# 只向真实远程客户端发送（跳过 AI 合成 peer_id 与房主自己）
	await NetworkManager.wait_clients_scene_ready(real_pids)
	for pid in player_info.keys():
		all_player_colors[pid] = player_info[pid].color
	_player_colors.clear()
	for pid in player_info.keys():
		_player_colors[pid] = player_info[pid].color
	for pid in player_info.keys():
		NetworkManager.notify_all_player_colors.rpc_id(pid, all_player_colors)

	_send_map_data(real_pids)
	await NetworkManager.wait_clients_map_ready(real_pids)
	for pid in real_pids:
		var info = player_info[pid]
		NetworkManager.notify_team_info.rpc_id(pid, pid, info.team, info.slot, info.color)

	has_game_started = true
	

	_init_all_castles_team()
	_debug_print_colors()
	# 等客户端收齐初始资源/人口/主城位置后再开始跑逻辑
	await get_tree().process_frame
	for pid in real_pids:
		var castle = player_castles.get(pid)
		var cpos = castle.global_position if castle else Vector3.ZERO
		NetworkManager.notify_initial_state.rpc_id(pid, player_resources.get(pid, {}), player_population.get(pid, {}), cpos)
	await NetworkManager.wait_clients_initial_ready(real_pids)
	_finish_loading(real_pids)
	set_process(true)
	set_physics_process(true)
	broadcast_enabled = true
# 辅助函数
func _count_human_players(team: int) -> int:
	var count = 0
	for pid in player_teams.keys():
		if player_teams[pid] == team:
			count += 1
	return count

func _generate_ai_id(team: int, index: int) -> int:
	return 1000 + team * 10 + index

# 每个 AI 独立随机国家，排除玩家国家并尽量不重复
func _pick_ai_nation() -> int:
	var used: Dictionary = {}
	for info in player_info.values():
		used[int(info.get("nation", -1))] = true
	for pid in pending_nations.keys():
		used[int(pending_nations[pid])] = true
	var pool: Array = []
	for n in range(RTSConfig.Nation.size()):
		if n != GameSettings.player_nation and not used.has(n):
			pool.append(n)
	if pool.is_empty():
		for n in range(RTSConfig.Nation.size()):
			if n != GameSettings.player_nation:
				pool.append(n)
	return pool[SimRandom.randi() % pool.size()]

func _create_ai_player(peer_id: int, team: int, slot: int):
	var ai_nation = _pick_ai_nation()
	var difficulty := NetworkManager.get_seat_difficulty(team, slot)
	player_info[peer_id] = {
		"team": team,
		"slot": slot,
		"alive": true,
		"is_ai": true,
		"color": _get_ai_color(team, slot),
		"nation": ai_nation,
		"difficulty": difficulty,
	}
	player_resources[peer_id] = {
		"gold": 100, "wood": 100, "stone": 100, "food": 100, "oil": 0
	}
	player_population[peer_id] = {"current": 3, "max": 30}
	team_nations[team] = ai_nation

	

	# 附加 AI 控制器
	var ai_controller = AIController.new()
	ai_controller.my_peer_id = peer_id
	ai_controller.my_team = team
	ai_controller.difficulty_override = difficulty
	add_child(ai_controller)
# 玩家/AI 颜色统一按队伍色系分配（蓝队蓝色系、红队红色系，槽位只影响明暗），
# 避免同队出现一红一蓝的血条与单位颜色
func _pick_player_color(team: int, slot: int) -> Color:
	return RTSConfig.get_team_member_color(team, slot, NetworkManager.get_team_size())

func _get_ai_color(team: int, slot: int) -> Color:
	return RTSConfig.get_team_member_color(team, slot, NetworkManager.get_team_size())
func _get_ai_castle_pos(team: int, slot: int) -> Vector3:
	var map = $Map
	if not map: return Vector3.ZERO

	# 根据队伍使用预设的基准位置
	var base_pos = map.player_castle_pos if team == RTSConfig.Team.BLUE else map.enemy_castle_pos
	# 槽位偏移：槽0在基准左上方，槽1在基准右下方
	var offset = Vector3(0, 0, 0)
	if slot == 0:
		offset = Vector3(-10, 0, -5)
	elif slot == 1:
		offset = Vector3(10, 0, 5)

	var pos = base_pos + offset
	# 确保位置在平原且没有建筑重叠
	return find_valid_build_position(pos, 20)
func find_valid_build_position(near_pos: Vector3, building_id: int) -> Vector3:
	var cfg = EntityDatabase.get_config(building_id)
	var radius = cfg.get("body_radius", 1.0)
	for _try in range(20):
		var angle = SimRandom.randf_range(0, TAU)
		var dist = SimRandom.randf_range(3.0, 10.0)
		var test_pos = near_pos + Vector3(cos(angle) * dist, 0, sin(angle) * dist)
		# 地形检查：必须为平原（0）
		if get_terrain_at(test_pos) != 0:
			continue
		# 高度调整
		var map = $Map
		if map and map.has_method("get_height_at"):
			test_pos.y = map.get_height_at(test_pos)
		# 重叠检测
		var overlap = false
		for entity in entities.get_children():
			if not (entity is GameEntity) or entity.health <= 0: continue
			var d = test_pos.distance_to(entity.global_position) - (radius + entity.body_radius)
			if d < 1.0:
				overlap = true
				break
		if not overlap:
			return test_pos
	# 回退：返回原始位置，但至少在地形上可放置
	near_pos.y = 0
	return near_pos  # 20 是城堡的 ID
func _wait_for_nations_2v2():
	while true:
		var all_ok = true
		for pid in player_info.keys():
			if player_info[pid].nation < 0:
				all_ok = false
				break
		if all_ok: return
		await get_tree().process_frame

# ---------- 地图发送 ----------
func _send_map_data(peers: Array):
	var terrain_copy = $Map.terrain_grid.duplicate(true)
	var height_copy = $Map.height_grid.duplicate(true)
	var res_data = []
	for r in $Map.resource_positions:
		res_data.append({
			"x": r["pos"].x, "y": r["pos"].y, "z": r["pos"].z,
			"type": r["type"]
		})
	var size: int = terrain_copy.size()
	# 地形预设 ID 与覆盖层一起下发：客户端据此还原地形修正与配色
	var map_id := "classic"
	if $Map.map_preset is Dictionary:
		map_id = String($Map.map_preset.get("id", "classic"))
	var overlay := PackedByteArray()
	overlay.resize(size * size)
	var oi := 0
	for x in range(size):
		for y in range(size):
			overlay[oi] = $Map.get_overlay(x, y)
			oi += 1
	var overlay_zip := overlay.compress(FileAccess.COMPRESSION_ZSTD)
	var payload := {
		"terrain": terrain_copy,
		"height": height_copy,
		"resources": res_data,
		"map_id": map_id,
		"overlay_zip": overlay_zip,
	}
	var raw := var_to_bytes(payload)
	var packed := raw.compress(FileAccess.COMPRESSION_ZSTD)
	_map_send_seq += 1
	var transfer_id := _map_send_seq
	const CHUNK_SIZE := 16384
	for pid in peers:
		var total := int(ceil(float(packed.size()) / float(CHUNK_SIZE)))
		for i in range(total):
			var begin := i * CHUNK_SIZE
			var end := mini(begin + CHUNK_SIZE, packed.size())
			NetworkManager.receive_map_data_chunk.rpc_id(
				pid, transfer_id, i, total, raw.size(), packed.slice(begin, end)
			)
	print("[NetworkManager] 地图分块发送完成: peer(s)=", peers, " 原始=", raw.size(), " 压缩=", packed.size())

# ---------- 组队模式城堡生成（2v2 / 3v3 共用） ----------
func _init_all_castles_team():
	_debug_print_colors()
	var map = $Map
	if not map: return

	var team_size = NetworkManager.get_team_size()
	# 2v2: [blue1, blue2, red1, red2]；3v3: [blue1, blue2, blue3, red1, red2, red3]
	var positions: Array
	if team_size == 3:
		positions = map.get_six_castle_positions()
	else:
		positions = map.get_four_castle_positions()

	# 给每位玩家分配城堡
	for pid in player_info.keys():
		var info = player_info[pid]
		var pos: Vector3
		if info.team == RTSConfig.Team.BLUE:
			pos = positions[info.slot]
		else:
			pos = positions[team_size + info.slot]

		_player_colors[pid] = info.color  # 确保城堡创建时颜色可用
		_create_player_castle(pid, info.team, pos)

		# 生成3个初始农民
		var peasant_cfg = EntityDatabase.get_config(10)
		peasant_cfg["team"] = info.team
		for i in range(3):
			var spawn_pos = pos + Vector3(SimRandom.randf_range(-4,4), 0, SimRandom.randf_range(-4,4))
			var cfg = peasant_cfg.duplicate()
			cfg["owner_peer_id"] = pid
			spawn_entity(cfg, info.team, spawn_pos, 1)

	# 资源点生成
	for res in map.resource_positions:
		var cfg = EntityDatabase.get_config(res.type)
		if cfg: spawn_entity(cfg, RTSConfig.Team.NEUTRAL, res.pos)

	_init_fog_grid()
	
func _create_player_castle(peer_id: int, team: int, pos: Vector3):
	# 组队模式同一队可以有不同国家；按 owner 登记，避免城堡/初始单位
	# 颜色和科技按 team_nations（队里最后一个国家）取错。
	var info: Dictionary = player_info.get(peer_id, {})
	_owner_nations[int(peer_id)] = int(info.get("nation", team_nations.get(team, -1)))
	var cfg = EntityDatabase.get_config(20)
	cfg["team"] = team
	cfg["produces"] = [{"unit_id": 10, "cooldown": 3.0, "queue_limit": 10}, {"unit_id": 19, "cooldown": 4.0, "queue_limit": 5}]
	cfg["owner_peer_id"] = peer_id
	var castle = spawn_entity(cfg, team, pos, 1)   # 移除了多余的 peer_id 参数
	castle.owner_peer_id = peer_id
	if castle:
		castle.died.connect(_on_castle_died_team.bind(peer_id))
		player_castles[peer_id] = castle

func _get_team_players(team: int) -> Array:
	var arr = []
	for pid in player_info.keys():
		if player_info[pid].team == team and player_info[pid].alive:
			arr.append(pid)
	return arr
# ---------- 全局命令实现 ----------

func _rally(team: int, x: float, y: float, z: float):
	var pos = Vector3(x, y, z)
	for entity in entities.get_children():
		if entity is Army and entity.team == team and entity.health > 0:
			if entity.entity_id == 10 or entity.entity_id == 14: continue
			entity.move_to(pos)

func _global_attack(team: int):
	var target_team = RTSConfig.Team.RED if team == RTSConfig.Team.BLUE else RTSConfig.Team.BLUE
	var target = get_castle_by_team(target_team)
	if not target: return
	for entity in entities.get_children():
		if entity is Army and entity.team == team and entity.target_type > 0:
			entity.attack_move_to(target.global_position)

func _global_retreat(team: int):
	var home = get_castle_by_team(team)
	if not home: return
	for entity in entities.get_children():
		if entity is Army and entity.team == team and entity.target_type > 0:
			entity.move_to(home.global_position + Vector3(SimRandom.randf_range(-3,3), 0, SimRandom.randf_range(-3,3)))

# ---------- 命令处理（兼容两种模式） ----------
func process_command(peer_id: int, data: Dictionary):
	# 联机客户端的指令都是玩家主动命令：施工中的农民可以被重新指派。
	_begin_player_command()
	# 服务端兜底：剔除任何不属于该玩家的选中实体，禁止操控队友单位
	if data.has("selected_ids"):
		data["selected_ids"] = _owned_selected_ids(peer_id, data["selected_ids"])
	if game_mode == NetworkManager.GameMode.ONEvONE:
		_process_1v1_command(peer_id, data)
	else:
		_process_2v2_command(peer_id, data)
	_end_player_command()

func _owned_selected_ids(peer_id: int, ids: Array) -> Array:
	var team = player_teams.get(peer_id, -1)
	if player_info.has(peer_id):
		team = player_info[peer_id].team
	var out: Array = []
	for id in ids:
		var e = _find_entity_by_id(id)
		if not e: continue
		if game_mode == NetworkManager.GameMode.ONEvONE:
			if e.team == team: out.append(id)
		elif e.owner_peer_id == peer_id:
			out.append(id)
	return out

func _process_1v1_command(peer_id: int, data: Dictionary):
	var team = player_teams.get(peer_id, -1)
	if team == -1: return
	match data["action"]:
		"right_click":   _1v1_right_click(team, data)
		"build":         _1v1_build(team, data)
		"upgrade":       _1v1_upgrade(team, data)
		"produce":       _1v1_produce(team, data)
		"global_attack": _global_attack(team)
		"global_retreat": _global_retreat(team)
		"rally":         _rally(team, data["pos_x"], data["pos_y"], data["pos_z"])
		"set_group":     _1v1_set_group(team, data)
		"recall_group":  _1v1_recall_group(team, data)
		"demolish":      _1v1_demolish(team, data)
		"set_garrison":  _set_garrison_for_team(team, data)
		"clear_garrison": _clear_garrison_for_team(team, data)
		"ungarrison_soldiers": _ungarrison_soldiers_1v1(team, data)
		"toggle_auto_attack": _1v1_set_auto_attack(team, bool(data.get("enabled", false)))
		"toggle_quartermaster": _1v1_set_quartermaster(team, bool(data.get("enabled", false)))
		"toggle_army_officer": _1v1_set_army_officer(team, bool(data.get("enabled", false)), data.get("thresholds", {}))
		"repair": _1v1_repair(team, data)
		"assign_builder": _1v1_assign_builder(team, data)
		"cancel_construction": _1v1_cancel_construction(team, data)
		"research": _research_cmd(peer_id, team, String(data.get("tech_id", "")))
		"research_age": _research_cmd(peer_id, team, "AGE")
		"cancel_research": research_cancel(peer_id, team)
		"research_auto": _research_auto_cmd(peer_id, team, data.get("auto", {}))

func _process_2v2_command(peer_id: int, data: Dictionary):
	if not player_info.has(peer_id) or not player_info[peer_id].alive: return
	match data["action"]:
		"right_click":   _2v2_right_click(peer_id, data)
		"build":         _2v2_build(peer_id, data)
		"upgrade":       _2v2_upgrade(peer_id, data)
		"produce":       _2v2_produce(peer_id, data)
		"global_attack": _2v2_global_attack(peer_id)
		"global_retreat": _2v2_global_retreat(peer_id)
		"rally":         _2v2_rally(peer_id, data["pos_x"], data["pos_y"], data["pos_z"])
		"set_group":     _2v2_set_group(peer_id, data)
		"demolish":      _2v2_demolish(peer_id, data)
		"recall_group":  _2v2_recall_group(peer_id, data)
		"set_garrison":  _2v2_set_garrison(peer_id, data)
		"clear_garrison": _2v2_clear_garrison(peer_id, data)
		"ungarrison_soldiers": _ungarrison_soldiers_2v2(peer_id, data)
		"toggle_auto_attack": _2v2_set_auto_attack(peer_id, bool(data.get("enabled", false)))
		"toggle_quartermaster": _2v2_set_quartermaster(peer_id, bool(data.get("enabled", false)))
		"toggle_army_officer": _2v2_set_army_officer(peer_id, bool(data.get("enabled", false)), data.get("thresholds", {}))
		"repair": _2v2_repair(peer_id, data)
		"assign_builder": _2v2_assign_builder(peer_id, data)
		"cancel_construction": _2v2_cancel_construction(peer_id, data)
		"research": _research_cmd(peer_id, player_info[peer_id].team, String(data.get("tech_id", "")))
		"research_age": _research_cmd(peer_id, player_info[peer_id].team, "AGE")
		"cancel_research": research_cancel(peer_id, player_info[peer_id].team)
		"research_auto": _research_auto_cmd(peer_id, player_info[peer_id].team, data.get("auto", {}))
		"tribute":      _2v2_tribute(peer_id, data)

func _2v2_tribute(peer_id: int, data: Dictionary) -> void:
	var target: int = int(data.get("target_peer", -1))
	var rk: String = String(data.get("resource", ""))
	var amount: int = int(data.get("amount", 0))
	var result: Dictionary = tribute_resources(peer_id, target, rk, amount)
	var team: int = int(player_info.get(peer_id, {}).get("team", -1))
	if not bool(result.get("ok", false)):
		_show_hud_alert("进贡失败：%s" % String(result.get("reason", "未知原因")),
			Color(1.0, 0.8, 0.1), [team], team, 0, false, [], Vector3.ZERO, peer_id)

func _research_cmd(owner_peer_id: int, team: int, tid: String) -> Dictionary:
	if tid == "AGE":
		return research_start_age(owner_peer_id, team)
	return research_start(owner_peer_id, team, tid)

func _research_auto_cmd(owner_peer_id: int, team: int, config) -> Dictionary:
	return research_set_auto(owner_peer_id, team, config)

# 1v1 的实体带 owner_peer_id（房主=1、远程=真实 peer、补位 AI=合成 peer），
# 科研状态必须按同一个 owner 建，不能再用 -1/队伍号，否则快照和实体状态对不上。
func _research_owner_for_team(team: int) -> int:
	for pid in player_info:
		if int(player_info[pid].get("team", -1)) == team:
			return int(pid)
	for pid in player_teams:
		if int(player_teams[pid]) == team:
			return int(pid)
	return -1

func research_resources(owner_peer_id: int, team: int) -> Dictionary:
	if owner_peer_id >= 0:
		return get_resources_for(owner_peer_id)
	return super.research_resources(owner_peer_id, team)

func research_nation(owner_peer_id: int, team: int) -> int:
	if owner_peer_id >= 0 and player_info.has(owner_peer_id):
		var n := int(player_info[owner_peer_id].get("nation", -1))
		if n >= 0:
			return n
	return super.research_nation(owner_peer_id, team)

func research_pop(owner_peer_id: int, team: int) -> int:
	if owner_peer_id >= 0 and player_population.has(owner_peer_id):
		return int(player_population[owner_peer_id].get("current", 0))
	return super.research_pop(owner_peer_id, team)

# ---------- 1v1 命令实现 ----------
func _1v1_right_click(team: int, data: Dictionary):
	#print("[Server] right_click from team ", team, " targets: ", data.get("selected_ids", []).size(), " pos: ", data.get("pos_x", 0))
	var target_id = data.get("target_id", -1)
	var pos = Vector3(data.get("pos_x",0), data.get("pos_y",0), data.get("pos_z",0))
	var selected_ids = data.get("selected_ids", [])
	var shift_held = data.get("shift_held", false)
	var mode: String = str(data.get("mode", ""))
	var target: GameEntity = _find_entity_by_id(target_id) if target_id != -1 else null
	var offsets = data.get("formation_offsets", [])

	var fi = 0
	for entity in entities.get_children():
		if entity is Army and entity.team == team and entity.get_instance_id() in selected_ids:
			if not is_instance_valid(entity): continue
			# 与单机右键保持一致：先解除上墙/自动上船安排，
			# 否则墙顶守军会继续按 _think_wall_guard 打旧目标，无视玩家新命令。
			_clear_wall_guard_assignment(entity)
			if not shift_held:
				entity._clear_command_queue()
			entity._force_queue_next = shift_held
			# A/M 一次性下令：mode=attack 强制攻击/攻击移动，mode=move 纯移动。
			if mode == "move":
				var move_dest: Vector3 = pos
				if target != null:
					move_dest = target.global_position
				elif offsets.size() > fi:
					var move_off = offsets[fi]
					move_dest = pos + Vector3(move_off.x, move_off.y, move_off.z)
				entity.move_to(find_legal_formation_pos(entity, move_dest))
				fi += 1
				continue
			if mode == "attack":
				if target is WorldResource:
					entity.attack_move_to(target.global_position)
				elif target != null:
					if entity.has_method("_can_attack_target") and entity._can_attack_target(target):
						entity.attack_target(target, true)
					else:
						entity.attack_move_to(target.global_position)
				else:
					var attack_dest: Vector3 = pos
					if offsets.size() > fi:
						var attack_off = offsets[fi]
						attack_dest = pos + Vector3(attack_off.x, attack_off.y, attack_off.z)
					entity.attack_move_to(find_legal_formation_pos(entity, attack_dest))
				fi += 1
				continue
			if target:
				if target is WorldResource:
					entity.gather_at(target)
				elif target.team != entity.team:
					# 攻击过滤：不可攻击目标（如桥）改为移动；平民不响应攻击指令
					if entity.has_method("_can_attack_target") and entity._can_attack_target(target):
						entity.attack_target(target, true)
					elif int(entity.target_type) > 0 and not (entity.has_method("_is_naval_chase_target_blocked") and entity._is_naval_chase_target_blocked(target)):
						entity.move_to(target.global_position)
				elif entity.entity_id >= 46 and entity.entity_id <= 50 and target is Building:
					entity.command_garrison(target)
				elif entity.has_method("can_soldier_garrison") and entity.can_soldier_garrison(target):
					if _can_assign_garrison(entity, target):
						entity._garrison_target_id = target.get_instance_id()
						entity.move_to(target.global_position)
					else:
						# 名额已被前面的单位预约/占满：只移动，不写入进驻目标。
						entity.move_to(target.global_position)
				else:
					entity.move_to(target.global_position)
			else:
				# 点到空地：移动到目标坐标（多单位按编队偏移散开）。
				# 服务端权威校验每个落点，避免陆军被编队送到水里/山上。
				var fp: Vector3 = pos
				if offsets.size() > fi:
					var off = offsets[fi]
					fp = pos + Vector3(off.x, off.y, off.z)
				entity.move_to(find_legal_formation_pos(entity, fp))
			fi += 1

func _1v1_build(team: int, data: Dictionary):
	var building_id = data["building_id"]
	var pos = Vector3(data["pos_x"], data["pos_y"], data["pos_z"])
	var cfg = EntityDatabase.get_config(building_id)
	if cfg.is_empty(): return
	if not is_building_unlocked(building_id, _research_owner_for_team(team), team): return
	# 桥：必须邻接陆地或已建成的桥，且不能与其他实体重叠
	if building_id == 7 and not is_valid_bridge_position(pos): return
	var res = get_resources_for(1) if team == RTSConfig.Team.BLUE else enemy_resources
	var cost = cfg.get("cost", {})
	for r in cost.keys():
		if res[r] < cost[r]: return

	for r in cost.keys():
		res[r] -= cost[r]
	if building_id == 64:
		for e in entities.get_children():
			if e is Building and e.entity_id == 27 and e.team == team and e.health > 0:
				if Vector2(e.global_position.x - pos.x, e.global_position.z - pos.z).length() < (e.body_radius + 1.0):
					pos.y = e.global_position.y + 4.0
					break
	var b = spawn_entity(cfg, team, pos)
	if b:
		b.start_construction(5.0, cfg)
		request_construction(b, data.get("builder_ids", []))

func _1v1_assign_builder(team: int, data: Dictionary):
	var building_id = int(data.get("building_id", -1))
	var ids: Array = data.get("builder_ids", [])
	var b: Building = null
	for entity in entities.get_children():
		if entity is Building and entity.team == team and entity.get_instance_id() == building_id:
			b = entity
			break
	if b == null:
		return
	if b.build_timer > 0.0:
		request_construction(b, ids)
	elif b.repair_pending or b.repair_timer > 0.0:
		assign_builders(b, ids)
	elif b.can_repair():
		request_repair(b, ids)

func _1v1_cancel_construction(team: int, data: Dictionary):
	var building_id = int(data.get("building_id", -1))
	for entity in entities.get_children():
		if entity is Building and entity.team == team and entity.get_instance_id() == building_id:
			cancel_construction(entity)
			break

func _1v1_upgrade(team: int, data: Dictionary):
	var building_id = data["building_id"]
	var n = 999 if data.get("shift_held", false) else 1
	# 升级已全局生效，只需升级目标建筑
	for entity in entities.get_children():
		if entity is Building and entity.team == team and entity.get_instance_id() == building_id:
			for _i in range(n):
				if not entity.can_upgrade() or not entity.perform_upgrade(self): break
			break

func _1v1_repair(team: int, data: Dictionary):
	var building_id = data["building_id"]
	var n = 999 if data.get("shift_held", false) else 1
	# 修理是按单座建筑走的，shift 可以一次给附近几座受损建筑排上（每座各自扣费）
	for entity in entities.get_children():
		if entity is Building and entity.team == team and entity.get_instance_id() == building_id:
			for _i in range(n):
				if not entity.can_repair() or not request_repair(entity, data.get("builder_ids", [])): break
			break

func _1v1_produce(team: int, data: Dictionary):
	var building_id = data["building_id"]
	var unit_id = data["unit_id"]
	var n = 5 if data.get("shift_held", false) else 1
	var tid = -1
	for entity in entities.get_children():
		if entity is Building and entity.team == team and entity.get_instance_id() == building_id:
			tid = entity.entity_id; break
	if data.get("ctrl_held", false) and tid != -1:
		for entity in entities.get_children():
			if entity is Building and entity.team == team and entity.entity_id == tid:
				for _i in range(n):
					if not entity.try_produce(unit_id): break
	else:
		for entity in entities.get_children():
			if entity is Building and entity.team == team and entity.get_instance_id() == building_id:
				for _i in range(n): entity.try_produce(unit_id); break

# ---------- 2v2 命令实现 ----------
func _2v2_right_click(peer_id: int, data: Dictionary):
	var selected_ids = data.get("selected_ids", [])
	var target_id = data.get("target_id", -1)
	var pos = Vector3(data.get("pos_x",0), data.get("pos_y",0), data.get("pos_z",0))
	var shift_held = data.get("shift_held", false)
	var mode: String = str(data.get("mode", ""))
	var target: GameEntity = _find_entity_by_id(target_id) if target_id != -1 else null
	var offsets = data.get("formation_offsets", [])

	var fi = 0
	for entity in entities.get_children():
		if entity is Army and entity.get("owner_peer_id") == peer_id and entity.get_instance_id() in selected_ids:
			if not is_instance_valid(entity): continue
			# 同 1v1：玩家命令优先，解除墙顶守军/自动上船安排。
			_clear_wall_guard_assignment(entity)
			if not shift_held:
				entity._clear_command_queue()
			entity._force_queue_next = shift_held
			# A/M 一次性下令：mode=attack 强制攻击/攻击移动，mode=move 纯移动。
			if mode == "move":
				var move_dest: Vector3 = pos
				if target != null:
					move_dest = target.global_position
				elif offsets.size() > fi:
					var move_off = offsets[fi]
					move_dest = pos + Vector3(move_off.x, move_off.y, move_off.z)
				entity.move_to(find_legal_formation_pos(entity, move_dest))
				fi += 1
				continue
			if mode == "attack":
				if target is WorldResource:
					entity.attack_move_to(target.global_position)
				elif target != null:
					if entity.has_method("_can_attack_target") and entity._can_attack_target(target):
						entity.attack_target(target, true)
					else:
						entity.attack_move_to(target.global_position)
				else:
					var attack_dest: Vector3 = pos
					if offsets.size() > fi:
						var attack_off = offsets[fi]
						attack_dest = pos + Vector3(attack_off.x, attack_off.y, attack_off.z)
					entity.attack_move_to(find_legal_formation_pos(entity, attack_dest))
				fi += 1
				continue
			if target:
				if target is WorldResource:
					entity.gather_at(target)
				elif target.get("team") != entity.team:
					# 攻击过滤：不可攻击目标（如桥）改为移动；平民不响应攻击指令
					if entity.has_method("_can_attack_target") and entity._can_attack_target(target):
						entity.attack_target(target, true)
					elif int(entity.target_type) > 0 and not (entity.has_method("_is_naval_chase_target_blocked") and entity._is_naval_chase_target_blocked(target)):
						entity.move_to(target.global_position)
				elif entity.entity_id >= 46 and entity.entity_id <= 50 and target is Building:
					entity.command_garrison(target)
				elif entity.has_method("can_soldier_garrison") and entity.can_soldier_garrison(target):
					if _can_assign_garrison(entity, target):
						entity._garrison_target_id = target.get_instance_id()
						entity.move_to(target.global_position)
					else:
						# 名额已被前面的单位预约/占满：只移动，不写入进驻目标。
						entity.move_to(target.global_position)
				else:
					entity.move_to(target.global_position)
			else:
				# 点到空地：移动到目标坐标（多单位按编队偏移散开）。
				# 服务端权威校验每个落点，避免陆军被编队送到水里/山上。
				var fp: Vector3 = pos
				if offsets.size() > fi:
					var off = offsets[fi]
					fp = pos + Vector3(off.x, off.y, off.z)
				entity.move_to(find_legal_formation_pos(entity, fp))
			fi += 1

func _2v2_build(peer_id: int, data: Dictionary):
	
	
	var building_id = data["building_id"]
	var pos = Vector3(data["pos_x"], data["pos_y"], data["pos_z"])
	var cfg = EntityDatabase.get_config(building_id)
	if cfg.is_empty(): return
	if not is_building_unlocked(building_id, peer_id, player_info[peer_id].team): return
	var req_lv = get_building_required_castle_level(building_id)
	if req_lv > 1 and not is_research_mode():
			var castle = player_castles.get(peer_id)
			if not castle or castle.upgrade_level < req_lv: return
	var cost = cfg.get("cost", {})
	# 桥：必须邻接陆地或已建成的桥，且不能与其他实体重叠
	if building_id == 7 and not is_valid_bridge_position(pos): return
	# 人口检查（防御塔）
	var is_defense = (building_id == 25 or building_id == 26)
	if is_defense and not can_player_train(peer_id):
		return

	# 扣除个人资源
	if not deduct_player_resources(peer_id, cost): return
	cfg["owner_peer_id"] = peer_id
	if building_id == 64:
		for e in entities.get_children():
			if e is Building and e.entity_id == 27 and e.team == player_info[peer_id].team and e.health > 0:
				if Vector2(e.global_position.x - pos.x, e.global_position.z - pos.z).length() < (e.body_radius + 1.0):
					pos.y = e.global_position.y + 4.0
					break
	var b = spawn_entity(cfg, player_info[peer_id].team, pos, 1)
	if b:
		b.start_construction(5.0, cfg)
		request_construction(b, data.get("builder_ids", []))
		if is_defense:
			increase_player_population(peer_id, 1)
		update_player_limits(peer_id)
		update_player_population(peer_id)

func _2v2_assign_builder(peer_id: int, data: Dictionary):
	var building_id = int(data.get("building_id", -1))
	var ids: Array = data.get("builder_ids", [])
	var b: Building = null
	for entity in entities.get_children():
		if entity is Building and entity.owner_peer_id == peer_id and entity.get_instance_id() == building_id:
			b = entity
			break
	if b == null:
		return
	if b.build_timer > 0.0:
		request_construction(b, ids)
	elif b.repair_pending or b.repair_timer > 0.0:
		assign_builders(b, ids)
	elif b.can_repair():
		request_repair(b, ids)

func _2v2_cancel_construction(peer_id: int, data: Dictionary):
	var building_id = int(data.get("building_id", -1))
	for entity in entities.get_children():
		if entity is Building and entity.owner_peer_id == peer_id and entity.get_instance_id() == building_id:
			cancel_construction(entity)
			break

func _2v2_repair(peer_id: int, data: Dictionary):
	var building_id = data["building_id"]
	for entity in entities.get_children():
		if entity is Building and entity.get_instance_id() == building_id and entity.owner_peer_id == peer_id:
			request_repair(entity, data.get("builder_ids", []))
			break

func _2v2_upgrade(peer_id: int, data: Dictionary):
	var building_id = data["building_id"]
	var n = 999 if data.get("shift_held", false) else 1
	# 升级已全局生效（2v2 按 peer_id 隔离），只需升级目标建筑
	for entity in entities.get_children():
		if entity is Building and entity.get_instance_id() == building_id and entity.owner_peer_id == peer_id:
			for _i in range(n):
				if not entity.can_upgrade() or not entity.perform_upgrade(self): break
			break
	update_player_limits(peer_id)
	update_player_population(peer_id)

func _2v2_produce(peer_id: int, data: Dictionary):
	var building_id = data["building_id"]
	var unit_id = data["unit_id"]
	var n = 5 if data.get("shift_held", false) else 1
	var tid = -1
	for entity in entities.get_children():
		if entity is Building and entity.owner_peer_id == peer_id and entity.get_instance_id() == building_id:
			tid = entity.entity_id; break
	if data.get("ctrl_held", false) and tid != -1:
		for entity in entities.get_children():
			if entity is Building and entity.owner_peer_id == peer_id and entity.entity_id == tid:
				for _i in range(n):
					if not entity.try_produce(unit_id): break
	else:
		for entity in entities.get_children():
			if entity is Building and entity.owner_peer_id == peer_id and entity.get_instance_id() == building_id:
				for _i in range(n): entity.try_produce(unit_id); break

func _2v2_global_attack(peer_id: int):
	var team = player_info[peer_id].team
	var enemy_team = RTSConfig.Team.BLUE if team == RTSConfig.Team.RED else RTSConfig.Team.RED
	var target = _get_first_alive_castle(enemy_team)
	if not target: return
	for entity in entities.get_children():
		if entity is Army and entity.get("owner_peer_id") == peer_id and entity.target_type > 0:
			entity.attack_move_to(target.global_position)

func _2v2_global_retreat(peer_id: int):
	var castle = player_castles.get(peer_id)
	if not castle: return
	for entity in entities.get_children():
		if entity is Army and entity.get("owner_peer_id") == peer_id and entity.target_type > 0:
			entity.move_to(castle.global_position + Vector3(SimRandom.randf_range(-3,3), 0, SimRandom.randf_range(-3,3)))

func _2v2_rally(peer_id: int, x: float, y: float, z: float):
	var pos = Vector3(x, y, z)
	for entity in entities.get_children():
		if entity is Army and entity.get("owner_peer_id") == peer_id and entity.entity_id not in [10,14]:
			entity.move_to(pos)

# ==================== 自动进攻开关（服务端权威） ====================
func _is_auto_attack_enabled_for(owner: int, team: int) -> bool:
	if game_mode == NetworkManager.GameMode.ONEvONE:
		return auto_attack_teams.get(team, false)
	if owner != -1:
		return auto_attack_peers.get(owner, false)
	return auto_attack_teams.get(team, false)

# 挑选自动进攻目标：所有存活敌方主城里距离 from_pos 最近的那个。
# 多国混战中这条决定「就近开战」，而不是全军扑向同一个固定主城。
func _get_auto_attack_target(owner: int, team: int, from_pos: Vector3 = Vector3.ZERO) -> Building:
	var origin: Vector3 = from_pos
	if origin == Vector3.ZERO:
		# 没给起点时用己方主城位置，让「最近的敌方主城」有意义
		for e in entities.get_children():
			if e is Building and int(e.entity_id) == 20 and e.health > 0 and e.team == team:
				origin = e.global_position
				break
	var best: Building = null
	var best_d: float = INF
	for e in entities.get_children():
		if not (e is Building) or int(e.entity_id) != 20 or e.health <= 0:
			continue
		if e.team == team:
			continue
		if owner >= 0 and int(e.owner_peer_id) == owner:
			continue
		var d: float = origin.distance_squared_to(e.global_position)
		if d < best_d:
			best_d = d
			best = e
	return best

func _1v1_set_auto_attack(team: int, enabled: bool) -> void:
	auto_attack_teams[team] = enabled
	for entity in entities.get_children():
		if not (entity is Army) or entity.team != team or entity.health <= 0: continue
		if not entity._is_military() or entity.entity_id in AUTO_ATTACK_EXCLUDE_IDS: continue
		if enabled:
			if entity.current_target != null: continue
			# 每支军队各自挑最近的敌方主城
			var target = _get_auto_attack_target(-1, team, entity.global_position)
			if target:
				entity._clear_command_queue()
				entity.attack_move_to(target.global_position)
		else:
			if _has_attack_move_order(entity) and entity.current_target == null:
				entity.stop_movement()
				entity._clear_command_queue()

func _2v2_set_auto_attack(peer_id: int, enabled: bool) -> void:
	auto_attack_peers[peer_id] = enabled
	if not player_info.has(peer_id): return
	var team = player_info[peer_id].team
	for entity in entities.get_children():
		if not (entity is Army) or entity.get("owner_peer_id") != peer_id or entity.health <= 0: continue
		if not entity._is_military() or entity.entity_id in AUTO_ATTACK_EXCLUDE_IDS: continue
		if enabled:
			if entity.current_target != null: continue
			var target = _get_auto_attack_target(peer_id, team, entity.global_position)
			if target:
				entity._clear_command_queue()
				entity.attack_move_to(target.global_position)
		else:
			if _has_attack_move_order(entity) and entity.current_target == null:
				entity.stop_movement()
				entity._clear_command_queue()

# ---------- 智能军需官（服务端权威） ----------
func _quartermaster_owner_ids() -> Array:
	if game_mode == NetworkManager.GameMode.ONEvONE:
		return player_teams.keys()
	var out: Array = []
	for pid in player_info.keys():
		if not is_ai_peer(int(pid)):
			out.append(int(pid))
	return out

func _quartermaster_team_for(owner_id: int) -> int:
	return _alert_team_of_peer(owner_id)

func is_quartermaster_enabled_for(owner_id: int, team: int) -> bool:
	if game_mode == NetworkManager.GameMode.ONEvONE:
		return bool(quartermaster_teams.get(team, false))
	if owner_id != -1:
		return bool(quartermaster_peers.get(owner_id, false))
	return bool(quartermaster_teams.get(team, false))

func _1v1_set_quartermaster(team: int, enabled: bool) -> void:
	quartermaster_teams[team] = enabled

func _2v2_set_quartermaster(peer_id: int, enabled: bool) -> void:
	quartermaster_peers[peer_id] = enabled

# ---------- 智能军队官（服务端权威） ----------
func _army_officer_owner_ids() -> Array:
	if game_mode == NetworkManager.GameMode.ONEvONE:
		return player_teams.keys()
	var out: Array = []
	for pid in player_info.keys():
		if not is_ai_peer(int(pid)):
			out.append(int(pid))
	return out

func is_army_officer_enabled_for(owner_id: int, team: int) -> bool:
	if game_mode == NetworkManager.GameMode.ONEvONE:
		return bool(army_officer_teams.get(team, false))
	if owner_id != -1:
		return bool(army_officer_peers.get(owner_id, false))
	return bool(army_officer_teams.get(team, false))

func get_army_officer_thresholds_for(owner_id: int, team: int = -1) -> Dictionary:
	if game_mode == NetworkManager.GameMode.ONEvONE:
		var th1 = army_officer_team_thresholds.get(team, null)
		return th1 if th1 is Dictionary else {}
	var th2 = army_officer_peer_thresholds.get(owner_id, null)
	return th2 if th2 is Dictionary else {}

func _1v1_set_army_officer(team: int, enabled: bool, thresholds: Dictionary) -> void:
	army_officer_teams[team] = enabled
	var clean := {}
	for k in thresholds.keys():
		clean[int(k)] = clampi(int(thresholds[k]), 0, GameSettings.ARMY_OFFICER_THRESHOLD_MAX)
	army_officer_team_thresholds[team] = clean

func _2v2_set_army_officer(peer_id: int, enabled: bool, thresholds: Dictionary) -> void:
	army_officer_peers[peer_id] = enabled
	var clean := {}
	for k in thresholds.keys():
		clean[int(k)] = clampi(int(thresholds[k]), 0, GameSettings.ARMY_OFFICER_THRESHOLD_MAX)
	army_officer_peer_thresholds[peer_id] = clean

# 军队官自动补默认阈值时按队/按玩家存下来（不写服务端的本地玩家状态）
func _apply_army_officer_thresholds(owner_id: int, team: int, th: Dictionary) -> void:
	if game_mode == NetworkManager.GameMode.ONEvONE:
		army_officer_team_thresholds[team] = th.duplicate()
	else:
		army_officer_peer_thresholds[owner_id] = th.duplicate()

# ---------- 通用工具 ----------
func _find_entity_by_id(id: int) -> GameEntity:
	for entity in entities.get_children():
		if entity.get_instance_id() == id:
			return entity
	return null

func get_castle_by_team(team: int) -> Building:
	for entity in entities.get_children():
		if entity is Building and entity.entity_id == 20 and entity.team == team:
			return entity
	return null

func _get_first_alive_castle(team: int) -> Building:
	for pid in player_castles.keys():
		if player_info[pid].team == team and player_info[pid].alive:
			return player_castles[pid]
	return null

func get_team_nation(team: int) -> int:
	return team_nations.get(team, -1)

# ---------- 国家分配 RPC ----------
func assign_nation(peer_id: int, nation: int):
	if game_mode == NetworkManager.GameMode.ONEvONE:
		if player_teams.has(peer_id):
			team_nations[player_teams[peer_id]] = nation
		else:
			pending_nations[peer_id] = nation
	else:
		if player_info.has(peer_id):
			player_info[peer_id].nation = nation
			team_nations[player_info[peer_id].team] = nation
		else:
			pending_nations[peer_id] = nation

# ---------- 游戏结束 ----------

	# 1v1 联机：重写父类 _on_castle_died，发送RPC通知客户端
func _on_castle_died(team: int):
	if game_over: return
	game_over = true
	var winner = RTSConfig.Team.BLUE if team == RTSConfig.Team.RED else RTSConfig.Team.RED
	winner_team = winner
	print("[GameOver-1v1] Castle died: team=%d, winner=%d, notifying..." % [team, winner])
	_show_host_game_over(winner)
	var stats_payload: Dictionary = battle_stats.export_payload() if battle_stats else {}
	for pid in multiplayer.get_peers():
		NetworkManager.notify_game_over.rpc_id(pid, winner, stats_payload)
	# 结算面板已经生成，再清掉失败方残余单位；1v1 初始单位不一定带
	# owner_peer_id，所以这里按队伍清，不能只按玩家 owner 清。
	_clear_eliminated_team_entities(team)

# 房主也是玩家：RPC 只发给远程客户端，本地必须自己显示结算面板
func _show_host_game_over(winner_team: int) -> void:
	var host_team := RTSConfig.Team.BLUE
	if player_info.has(1):
		host_team = player_info[1].team
	elif player_teams.has(1):
		host_team = player_teams[1]
	var host_won := winner_team == host_team
	AudioManager.play_music("victory" if host_won else "defeat")
	hide_all_stat_panels()
	if game_over_label:
		game_over_label.text = "你赢了！" if host_won else "你输了！"
		game_over_label.add_theme_color_override("font_color", Color.GREEN if host_won else Color.RED)
	if game_over_panel:
		if battle_stats:
			battle_stats.sample_now()
			battle_stats.finalize()
		if game_over_panel.has_method("show_stats"):
			game_over_panel.show_stats(battle_stats)
		game_over_panel.visible = true

# 玩家主城被摧毁 = 该玩家淘汰。组队模式下队伍可能还有队友，不能直接结束整局，
# 但必须清空这个玩家名下的全部残余单位、建筑，并停掉他的 AI 控制器，
# 否则他的部队会继续参与战斗，造成“主城没了还在打”的异常。
func _clear_eliminated_player_entities(peer_id: int) -> void:
	var to_free: Array = []
	for e in entities.get_children():
		if e is GameEntity and int(e.owner_peer_id) == peer_id and e.health > 0:
			to_free.append(e)
	for e in to_free:
		if is_instance_valid(e):
			e.queue_free()
	print("[GameOver-组队] Cleared %d remaining entities of peer %d" % [to_free.size(), peer_id])
	for c in get_children():
		if c is AIController and int(c.my_peer_id) == peer_id:
			c.set_process(false)
			c.set_physics_process(false)
			if is_instance_valid(c.debug_panel):
				c.debug_panel.queue_free()
				c.debug_panel = null
			c.queue_free()
	# 城堡引用可以移除；但 player_resources / player_population / player_limits_dict
	# 仍会被发给该玩家的快照直接索引，不能在这里 erase，否则下一帧快照会报 key 不存在的错。
	player_castles.erase(peer_id)
	if player_population.has(peer_id):
		player_population[peer_id]["current"] = 0
	ai_players.erase(peer_id)
	ai_resources.erase(peer_id)
	ai_population.erase(peer_id)
	ai_limits.erase(peer_id)

# 1v1 联机失败方的初始单位历史上按队伍归属，owner_peer_id 可能为 -1，
# 因此除了按 owner 清场外，还需要一个按队伍清场的入口。
func _clear_eliminated_team_entities(team: int) -> void:
	var to_free: Array = []
	for e in entities.get_children():
		if e is GameEntity and int(e.team) == team and e.health > 0:
			to_free.append(e)
	for e in to_free:
		if is_instance_valid(e):
			e.queue_free()
	print("[GameOver-1v1] Cleared %d remaining entities of team %d" % [to_free.size(), team])
	for c in get_children():
		if c is AIController and int(c.my_team) == team:
			c.set_process(false)
			c.set_physics_process(false)
			if is_instance_valid(c.debug_panel):
				c.debug_panel.queue_free()
				c.debug_panel = null
			c.queue_free()
	for pid in player_teams.keys():
		if int(player_teams[pid]) == team:
			player_castles.erase(int(pid))
			if player_population.has(int(pid)):
				player_population[int(pid)]["current"] = 0
	for pid in player_info.keys():
		if int(player_info[pid].get("team", -1)) == team:
			player_castles.erase(int(pid))
			if player_population.has(int(pid)):
				player_population[int(pid)]["current"] = 0

func _on_castle_died_team(peer_id: int):
	if not player_info.has(peer_id): return
	player_info[peer_id].alive = false
	# 组队模式里单个玩家被淘汰后队伍可能继续作战。如果只把 alive 置 false，
	# 该玩家剩下的部队/建筑仍会留在战场上，继续攻击、采集和占人口。
	# 必须在服务端立即清空这些实体，客户端再通过快照的 dead_ids 同步删除。
	_clear_eliminated_player_entities(peer_id)
	var team = player_info[peer_id].team
	print("[GameOver-组队] Castle died: peer=%d team=%d, checking team..." % [peer_id, team])
	var _alive_count = 0
	for _pid in player_info.keys():
		if player_info[_pid].team == team and player_info[_pid].alive:
			_alive_count += 1
	print("[GameOver-组队] Team %d alive players: %d" % [team, _alive_count])

	# 整队检查
	for pid in player_info.keys():
		if player_info[pid].team == team and player_info[pid].alive:
			return   # 还有存活，不结束
	# 全队阵亡
	game_over = true
	print("[GameOver-组队] GAME OVER! Winner team=%d, notifying players..." % [RTSConfig.Team.BLUE if team == RTSConfig.Team.RED else RTSConfig.Team.RED])
	var winner = RTSConfig.Team.BLUE if team == RTSConfig.Team.RED else RTSConfig.Team.RED
	winner_team = winner
	_show_host_game_over(winner)
	var stats_payload: Dictionary = battle_stats.export_payload() if battle_stats else {}
	for pid in player_info.keys():
		if int(pid) == 1: continue   # 房主已本地结算
		# 客户端 peer_id 是随机大整数（实测见过 385949886），不能再用 pid >= 1000 判 AI，
		# 否则真实客户端会被当成 AI 跳过、永远收不到结算
		if player_info[pid].get("is_ai", false): continue
		NetworkManager.notify_game_over.rpc_id(int(pid), winner, stats_payload)

# 1v1 的城堡死亡已在 RTSBattleManager 中通过 _on_castle_died 处理（游戏结束通知玩家）

# ---------- 快照广播 ----------

# ==================== 增量快照（Delta Compression） ====================
# 每个玩家的实体状态哈希表，只发送变化的实体，大幅减少网络流量
var _entity_state_hashes: Dictionary = {}   # key -> {entity_id: hash}
var _full_snapshot_counters: Dictionary = {} # key -> counter
const FULL_SNAPSHOT_EVERY: int = 30          # 每 30 个 delta (~3秒) 发一次全量基线

# 快照走 unreliable 通道（见 NetworkManager._client_receive_snapshot），丢包不会重传。
# 只发一次的"死亡 ID"和"状态变化"一旦丢包，客户端就会永久停留在错误状态
# （残留尸体 / 建造进度条走到底却仍显示"建造中"），所以这里做有限次重发兜底。
const FORCE_RESEND_EVERY: int = 25           # 每个实体至少每 25 次广播(~1秒)重发一次
const DEAD_ID_RESEND_SNAPSHOTS: int = 50     # 死亡 ID 在 ~2 秒内每次广播都重发
const DEAD_ID_MAX: int = 64                  # 单次快照最多携带的死亡 ID 数
var _snap_tick: int = 0                      # 单调递增的广播序号（_snap_sent 每秒会清零，不能当钟用）
var _entity_last_sent: Dictionary = {}       # key -> {entity_id: 最后一次发送时的广播序号}
var _recent_dead_ids: Dictionary = {}        # key -> {entity_id: 过期广播序号}
# 主城被摧毁会一次性清掉几十上百个单位，超过单次 DEAD_ID_MAX 时不能直接丢弃，
# 否则客户端永远收不到剩余单位的 dead_ids，会残留“幽灵部队”。
var _dead_id_backlog: Dictionary = {}        # key -> Array[int] 等待首次下发的死亡 ID
# 建造/升级完工后的"粘性重发"：完工只产生一次状态变化，丢包会让进度条永久卡住
var _build_phase: Dictionary = {}            # entity_id -> {build: bool, upgrade: bool}
var _sticky_resend_until: Dictionary = {}    # entity_id -> 过期广播序号
const STICKY_RESEND_TICKS: int = 25          # 完工后 ~2.5 秒内每次广播都重发
# A* 路径字符串很长（20 个点的字典编码约 1.3KB/单位），而路径只在改道/走到下一个
# 路点时变化。缓存每个单位上次下发的路径签名，未变化时发 null，客户端保留旧路径。
var _snap_path_sig: Dictionary = {}          # snapshot_key -> { entity_id -> 路径签名 }

# ==================== 快照视野网格（复用，仅分配一次） ====================
var _snap_vis_grid: PackedByteArray = []  # flat byte grid (contiguous memory, faster)
var _snap_vis_version: int = 0       # monotonically increasing version counter
var _vis_offsets: Dictionary = {}    # vision_range -> PackedVector2Array (precomputed circle offsets)

func _get_vis_offsets(r: int) -> PackedVector2Array:
	if _vis_offsets.has(r):
		return _vis_offsets[r]
	var arr = PackedVector2Array()
	for dx in range(-r, r + 1):
		for dy in range(-r, r + 1):
			if dx * dx + dy * dy <= r * r:
				arr.append(Vector2(dx, dy))
	_vis_offsets[r] = arr
	return arr

func _init_snap_vis_grid():
	var ms = RTSConfig.MAP_SIZE
	var total = ms * ms
	_snap_vis_grid.resize(total)
	var fill_bytes = PackedByteArray()
	fill_bytes.resize(total)
	_snap_vis_grid = fill_bytes

func _compute_entity_hash(entity: GameEntity) -> int:
	# Integer-only hash — avoids string allocation and .hash() call
	var h: int = int(entity.global_position.x * 100)
	h = ((h << 5) ^ (h >> 27)) ^ int(entity.global_position.z * 100)
	h = ((h << 5) ^ (h >> 27)) ^ int(entity.health)
	h = ((h << 5) ^ (h >> 27)) ^ int(entity.max_health)
	h = ((h << 5) ^ (h >> 27)) ^ entity.level
	h = ((h << 5) ^ (h >> 27)) ^ int(entity.attack)
	h = ((h << 5) ^ (h >> 27)) ^ hash(entity.current_order)
	h = ((h << 5) ^ (h >> 27)) ^ (1 if entity.hold_position else 0)
	h = ((h << 5) ^ (h >> 27)) ^ int(entity.owner_peer_id)
	# 朝向也要进哈希：单位站定攻击、位置不变但目标绕后时，只有 rotation.y
	# 变化；不哈希的话增量快照不会把新朝向发给客户端。
	h = ((h << 5) ^ (h >> 27)) ^ int(entity.rotation.y * 100.0)
	# 队伍也要进哈希：中立废墟被占领时 team 会变（NEUTRAL→BLUE/RED），
	# 不算进哈希的话增量快照会认为"没变化"，客户端永远停留在中立灰色。
	h = ((h << 5) ^ (h >> 27)) ^ int(entity.team)
	h = ((h << 5) ^ (h >> 27)) ^ int(get_entity_nation(entity))
	if entity is Building:
		h = ((h << 5) ^ (h >> 27)) ^ entity.upgrade_level
		h = ((h << 5) ^ (h >> 27)) ^ entity.production_queue.size()
		h = ((h << 5) ^ (h >> 27)) ^ int(entity.build_timer * 100)
		h = ((h << 5) ^ (h >> 27)) ^ int(entity.production_timer * 100)
		h = ((h << 5) ^ (h >> 27)) ^ int(entity.upgrade_timer * 100)
		h = ((h << 5) ^ (h >> 27)) ^ entity.get_garrison_count()
		for gid in entity.get_garrison_unit_ids():
			h = ((h << 5) ^ (h >> 27)) ^ int(gid)
	if entity.current_target and is_instance_valid(entity.current_target):
		h = ((h << 5) ^ (h >> 27)) ^ entity.current_target.get_instance_id()
	# 进驻状态
	if entity is Army:
		h = ((h << 5) ^ (h >> 27)) ^ (1 if entity._soldier_garrison_building and entity._soldier_garrison_building.get_ref() else 0)
		# 是否已进入出手距离：进入/离开攻击范围时动画要从走路切到攻击，
		# 必须让增量快照感知到这个变化。
		h = ((h << 5) ^ (h >> 27)) ^ (1 if _is_entity_in_action_range(entity as Army) else 0)
		# 攻击序号变化必须立即触发一次增量，客户端才能一次攻击播一次动画
		h = ((h << 5) ^ (h >> 27)) ^ entity.attack_seq
		# 农民背包 / 商人货物变化必须进入哈希，否则选中面板不会刷新
		if entity.entity_id == 10:
			for rk in ["gold", "wood", "stone", "food", "oil"]:
				h = ((h << 5) ^ (h >> 27)) ^ int(entity.cargo.get(rk, 0))
			h = ((h << 5) ^ (h >> 27)) ^ int(entity.max_cargo)
		elif MerchantMarker.is_merchant(entity.entity_id):
			h = ((h << 5) ^ (h >> 27)) ^ hash(str(entity._merchant_resource))
			h = ((h << 5) ^ (h >> 27)) ^ int(entity._merchant_trade_volume)
			h = ((h << 5) ^ (h >> 27)) ^ int(entity._merchant_state)
	return h & 0x7FFFFFFF

# 建造/升级是"一次性状态切换"：完工瞬间只产生一条增量，丢包/跳帧会让客户端
# 一直停在"建造中"。检测状态切换，并在随后若干次广播内强制重发该实体。
func _track_transition_state(entity: GameEntity) -> bool:
	var id = entity.get_instance_id()
	if not (entity is Building):
		if _build_phase.has(id):
			_build_phase.erase(id)
		return false
	var now_build: bool = entity.build_timer > 0.0
	var now_upgrade: bool = entity.upgrade_timer > 0.0
	var prev = _build_phase.get(id, null)
	if prev != null:
		if (prev["build"] and not now_build) or (prev["upgrade"] and not now_upgrade):
			_sticky_resend_until[id] = _snap_tick + STICKY_RESEND_TICKS
	_build_phase[id] = {"build": now_build, "upgrade": now_upgrade}
	var until: int = int(_sticky_resend_until.get(id, -1))
	if until > _snap_tick:
		return true
	if until != -1:
		_sticky_resend_until.erase(id)
	return false

func _should_include_in_delta(snapshot_key, entity_id: int, new_hash: int, force_resend: bool = false) -> bool:
	if not _entity_state_hashes.has(snapshot_key):
		_entity_state_hashes[snapshot_key] = {}
	var hashes = _entity_state_hashes[snapshot_key]
	if not _entity_last_sent.has(snapshot_key):
		_entity_last_sent[snapshot_key] = {}
	var last_sent = _entity_last_sent[snapshot_key]
	if not hashes.has(entity_id):
		hashes[entity_id] = new_hash
		last_sent[entity_id] = _snap_tick
		return true  # 新实体，必须发送
	# 完工后的粘性重发：即使哈希不变也连续发送若干次，防止单条增量丢失导致客户端卡在"建造中"
	if force_resend:
		hashes[entity_id] = new_hash
		last_sent[entity_id] = _snap_tick
		return true
	# 超时强制重发：delta 只发一次，丢包后客户端状态会永久卡死（例如建筑完工后
	# 一直显示"建造中"）。用 entity_id 取模错开相位，避免同一帧集中重发一大批实体。
	if _snap_tick % FORCE_RESEND_EVERY == entity_id % FORCE_RESEND_EVERY and _snap_tick != int(last_sent.get(entity_id, -1)):
		hashes[entity_id] = new_hash
		last_sent[entity_id] = _snap_tick
		return true
	if hashes[entity_id] != new_hash:
		hashes[entity_id] = new_hash
		last_sent[entity_id] = _snap_tick
		return true  # 状态变化，需要发送
	return false  # 无变化，跳过

# 汇总本次要下发的死亡实体 ID：本次新死亡的 + 仍在重发窗口内的历史死亡 ID。
# 客户端删除是幂等的（节点已不存在就跳过），重复下发没有副作用；
# 这样单次快照丢包也不会让客户端留下"尸体"节点。
func _collect_dead_ids(snapshot_key, dead: Array) -> Array:
	if not _recent_dead_ids.has(snapshot_key):
		_recent_dead_ids[snapshot_key] = {}
	if not _dead_id_backlog.has(snapshot_key):
		_dead_id_backlog[snapshot_key] = []
	var recent = _recent_dead_ids[snapshot_key]
	var backlog: Array = _dead_id_backlog[snapshot_key]
	for id in dead:
		_build_phase.erase(id)
		_sticky_resend_until.erase(id)
		# 新死亡 ID 先进入待首发队列；超过单次上限的 ID 留到后续快照继续发，
		# 不能像旧逻辑那样直接丢弃。
		if not backlog.has(id):
			backlog.append(id)
	var expire_at = _snap_tick + DEAD_ID_RESEND_SNAPSHOTS
	for id in dead:
		recent[id] = expire_at
	var expired = []
	for id in recent.keys():
		if int(recent[id]) <= _snap_tick:
			expired.append(id)
	for id in expired:
		recent.erase(id)
	# 先保证队列里每个死亡 ID 至少下发一次；再补重发窗口内的历史 ID。
	var out: Array = []
	var remaining: Array = []
	for id in backlog:
		if out.size() < DEAD_ID_MAX:
			out.append(id)
		else:
			remaining.append(id)
	_dead_id_backlog[snapshot_key] = remaining
	for id in recent.keys():
		if out.size() >= DEAD_ID_MAX:
			break
		if not out.has(id):
			out.append(id)
	if out.is_empty():
		return dead
	return out

func _is_full_snapshot(snapshot_key) -> bool:
	# 第一次快照一定是全量的（客户端还没有任何实体）
	if not _full_snapshot_counters.has(snapshot_key):
		_full_snapshot_counters[snapshot_key] = 0
		return true
	# 每 FULL_SNAPSHOT_EVERY 次返回 true，触发一次全量快照
	_full_snapshot_counters[snapshot_key] += 1
	if _full_snapshot_counters[snapshot_key] >= FULL_SNAPSHOT_EVERY:
		_full_snapshot_counters[snapshot_key] = 0
		return true
	return false

func _cleanup_dead_entity_hashes(snapshot_key, alive_ids: Dictionary):
	if not _entity_state_hashes.has(snapshot_key):
		return
	var hashes = _entity_state_hashes[snapshot_key]
	var to_erase = []
	for eid in hashes.keys():
		if not alive_ids.has(eid):
			to_erase.append(eid)
	for eid in to_erase:
		hashes.erase(eid)
	# 同步清理"最后发送序号"，避免实体 ID 复用时残留旧时间戳
	if _entity_last_sent.has(snapshot_key):
		var last_sent = _entity_last_sent[snapshot_key]
		for eid in to_erase:
			last_sent.erase(eid)

func _update_gather_stats(delta: float):
	_gather_stat_timer -= delta
	_income_calc_timer -= delta

	if _gather_stat_timer <= 0:
		_gather_stat_timer = 1.0
		var keys_to_track: Array = []
		if game_mode == NetworkManager.GameMode.ONEvONE:
			keys_to_track = [RTSConfig.Team.BLUE, RTSConfig.Team.RED]
		else:
			keys_to_track = player_info.keys()

		for key in keys_to_track:
			var counts = {"gold": 0, "wood": 0, "stone": 0, "food": 0, "oil": 0}
			for entity in entities.get_children():
				if not (entity is Army): continue
				if entity.health <= 0: continue
				if entity.entity_id not in [10, 14]: continue
				if entity.current_order not in ["gather", "deliver"]: continue

				var belongs = false
				if game_mode == NetworkManager.GameMode.ONEvONE:
					belongs = (entity.team == key)
				else:
					belongs = (entity.owner_peer_id == key)
				if not belongs: continue

				var tgt = entity.current_target
				if is_instance_valid(tgt) and tgt is WorldResource:
					var rt = tgt.resource_type
					if rt in counts:
						counts[rt] += 1

			team_gather_counts[key] = counts

		if _income_calc_timer <= 0:
			_income_calc_timer = 10.0
			if game_mode == NetworkManager.GameMode.ONEvONE:
				var team_keys = [
					{"key": RTSConfig.Team.BLUE, "res": player_resources},
					{"key": RTSConfig.Team.RED, "res": enemy_resources},
				]
				for tk in team_keys:
					var key = tk["key"]
					var res = tk["res"]
					if not team_res_snapshots.has(key):
						team_res_snapshots[key] = res.duplicate()
						team_income_rates[key] = {"gold": 0.0, "wood": 0.0, "stone": 0.0, "food": 0.0, "oil": 0.0}
					else:
						var rates = {}
						var prev = team_res_snapshots[key]
						for rk in ["gold", "wood", "stone", "food", "oil"]:
							var cur = res.get(rk, 0)
							var old = prev.get(rk, cur)
							if cur > old:
								rates[rk] = float(cur - old) / 10.0
							else:
								rates[rk] = 0.0
							prev[rk] = cur
						team_income_rates[key] = rates
			else:
				for key in player_info.keys():
					var res = get_resources_for(key)
					if not team_res_snapshots.has(key):
						team_res_snapshots[key] = res.duplicate()
						team_income_rates[key] = {"gold": 0.0, "wood": 0.0, "stone": 0.0, "food": 0.0, "oil": 0.0}
					else:
						var rates = {}
						var prev = team_res_snapshots[key]
						for rk in ["gold", "wood", "stone", "food", "oil"]:
							var cur = res.get(rk, 0)
							var old = prev.get(rk, cur)
							if cur > old:
								rates[rk] = float(cur - old) / 10.0
							else:
								rates[rk] = 0.0
							prev[rk] = cur
						team_income_rates[key] = rates

func _process(delta):
	super._process(delta)    # 始终执行父类更新（迷雾、小地图、资源限制等）
	if not broadcast_enabled: return
	_update_gather_stats(delta)
	# snapshot rate tracking
	_snap_sent_timer += delta
	if _snap_sent_timer >= 1.0:
		_snap_sent_rate = _snap_sent
		_snap_sent = 0
		_snap_sent_timer = 0.0

	snapshot_timer -= delta
	if snapshot_timer <= 0:
		snapshot_timer = SNAPSHOT_INTERVAL
		broadcast_snapshot()

func broadcast_snapshot():
	_snap_sent += 1
	_snap_tick += 1
	# Ensure entity cache is fresh for this snap
	_ensure_cache_fresh()
	# Lazy-init the reusable vis_grid
	if _snap_vis_grid.size() == 0:
		_init_snap_vis_grid()
	# Collect bullets ONCE for all players (before timing)
	_bullet_cache.clear()
	for bullet in get_tree().get_nodes_in_group("bullets"):
		if bullet is Bullet:
			_bullet_cache.append(bullet)
	# Time only the actual broadcast work
	var _pt = Time.get_ticks_usec()
	if game_mode == NetworkManager.GameMode.ONEvONE:
		_broadcast_1v1()
	else:
		_broadcast_2v2()
	var _elapsed_snap = (Time.get_ticks_usec() - _pt) / 1000.0
	if _elapsed_snap > 5.0: print("[Profile-Snap] %.1fms" % _elapsed_snap)

# Build bullet data for one receiver. Enemy projectiles are only sent when
# their position is inside that team's visibility mask.
func _build_bullets_data(vis_mask: PackedByteArray = PackedByteArray(), team: int = -1) -> Array:
	var bullets_data = []
	var ms: int = RTSConfig.MAP_SIZE
	var has_mask: bool = vis_mask.size() >= ms * ms
	for bullet in _bullet_cache:
		if is_instance_valid(bullet) and bullet.visible and not bullet.hit:
			if has_mask and int(bullet.team) != team:
				var g = world_to_grid(bullet.global_position)
				var idx: int = g.x * ms + g.y
				if idx < 0 or idx >= vis_mask.size() or vis_mask[idx] == 0:
					continue
			# entity_id 供客户端判断弹丸模型（箭/炮弹/巨石），damage_radius 区分范围弹
			bullets_data.append({
				"id": bullet.get_instance_id(),
				"x": bullet.global_position.x,
				"y": bullet.global_position.y,
				"z": bullet.global_position.z,
				"team": bullet.team,
				"entity_id": bullet.source_entity_id,
				"damage_radius": bullet.damage_radius,
				# 客户端创建弹丸时先用这个方向摆正模型，避免第一帧箭头朝反方向。
				"dx": bullet.flight_dir.x,
				"dy": bullet.flight_dir.y,
				"dz": bullet.flight_dir.z,
			})
	return bullets_data

# 1v1 视野裁剪快照 — optimized: entity cache + version-grid + typed iteration
func build_snapshot_for_team(team: int) -> Dictionary:
	var snapshot_key = "team_%d" % team
	var is_full = _is_full_snapshot(snapshot_key)

	# 视野裁剪与客户端迷雾/AI 共用同一套高度+地形+森林视线判定
	var vis_mask: PackedByteArray = get_team_visible_mask(team)
	var _ms = RTSConfig.MAP_SIZE
	if vis_mask.size() < _ms * _ms:
		vis_mask.resize(_ms * _ms)

	var current_entities = {}
	var delta = []
	var dead = []

	# --- Own-team entities: delta check (from typed cache) ---
	for entity in _entities_by_team.get(team, []):
		if not is_instance_valid(entity): continue
		if entity.health <= 0:
			dead.append(entity.get_instance_id())
			_erase_path_sig(entity.get_instance_id())
			continue
		var id = entity.get_instance_id()
		current_entities[id] = true
		var force_resend = _track_transition_state(entity) or _path_changed(entity, snapshot_key)
		if is_full:
			delta.append(_serialize_entity_compact(entity, snapshot_key))
		else:
			var h = _compute_entity_hash(entity)
			if _should_include_in_delta(snapshot_key, id, h, force_resend):
				delta.append(_serialize_entity_compact(entity, snapshot_key))

	# --- Enemy/neutral team entities: visibility grid check ---
	var enemy_team = RTSConfig.Team.RED if team == RTSConfig.Team.BLUE else RTSConfig.Team.BLUE
	for entity in _entities_by_team.get(enemy_team, []):
		if not is_instance_valid(entity): continue
		if entity.health <= 0:
			dead.append(entity.get_instance_id())
			_erase_path_sig(entity.get_instance_id())
			continue
		var id = entity.get_instance_id()
		current_entities[id] = true
		var g = world_to_grid(entity.global_position)
		if vis_mask[g.x * _ms + g.y] == 1:
			# 视野内也只发变化：静止单位靠每 25 次(~1s)强制重发兜底
			var h_foe := _compute_entity_hash(entity)
			var force_foe := _track_transition_state(entity) or _path_changed(entity, snapshot_key)
			if not is_full and not _should_include_in_delta(snapshot_key, id, h_foe, force_foe):
				continue
			delta.append(_serialize_entity_compact(entity, snapshot_key))

	# --- Neutral entities (from _entities_by_team[NEUTRAL]): only if visible or explored ---
	# 静态资源不再每帧重发：400 个木点每次快照就多 60KB+，25Hz 下 3MB/s 足以把
	# ENet/Steam 中继塞满（客户端表现为秒级延迟）。改为状态哈希增量 + 每 1 秒强制重发
	# + 每 3 秒全量兜底，视觉效果不变。
	var explored_budget := 60   # 单次快照最多补发 60 个新探索资源，避免一次塞爆整包
	for entity in _entities_by_team.get(RTSConfig.Team.NEUTRAL, []):
		if not is_instance_valid(entity): continue
		if entity.health <= 0:
			dead.append(entity.get_instance_id())
			_erase_path_sig(entity.get_instance_id())
			continue
		var id = entity.get_instance_id()
		var g = world_to_grid(entity.global_position)
		var idx = g.x * _ms + g.y
		var in_vision: bool = vis_mask[idx] == 1 			or (g.x > 0 and vis_mask[idx - _ms] == 1) 			or (g.x < _ms - 1 and vis_mask[idx + _ms] == 1) 			or (g.y > 0 and vis_mask[idx - 1] == 1) 			or (g.y < _ms - 1 and vis_mask[idx + 1] == 1)
		if in_vision:
			current_entities[id] = true
			var h_vis := _compute_entity_hash(entity)
			var force_vis := _track_transition_state(entity) or _path_changed(entity, snapshot_key)
			if not is_full and not _should_include_in_delta(snapshot_key, id, h_vis, force_vis):
				continue
			delta.append(_serialize_entity_compact(entity, snapshot_key))
		elif entity is WorldResource:
			if not team_explored_resources.has(team):
				team_explored_resources[team] = {}
			var explored: bool = team_explored_resources[team].has(id)
			if not explored and explored_budget <= 0:
				continue   # 补发预算用完，留到下一次广播，避免一次塞进几百个资源
			var h_exp := _compute_entity_hash(entity)
			current_entities[id] = true
			if not explored:
				explored_budget -= 1
				team_explored_resources[team][id] = true
				# 登记哈希，否则下一次广播会把它当"新实体"重复全量下发
				_should_include_in_delta(snapshot_key, id, h_exp, false)
				delta.append(_serialize_entity_compact(entity, snapshot_key))
			elif _should_include_in_delta(snapshot_key, id, h_exp, false):
				delta.append(_serialize_entity_compact(entity, snapshot_key))
		else:
			# 非资源类中立实体（桥等）：看不见也保活，避免被"消失检测"误判成阵亡
			current_entities[id] = true
		# 从未进入过视野的资源不下发（保持原视野语义）

	# --- Disappeared entities (in last snapshot but not current) ---
	var last_cache = last_snapshot_cache.get(team, {})
	for id in last_cache.keys():
		if not current_entities.has(id):
			dead.append(id)
	last_snapshot_cache[team] = current_entities

	# --- Cleanup stale hashes ---
	_cleanup_dead_entity_hashes(snapshot_key, current_entities)

	var e = (_snap_sent % 10 == 0)  # 资源数据1Hz降频
	var r = {"delta": delta, "dead_ids": _collect_dead_ids(snapshot_key, dead), "full": is_full, "game_time": game_time}
	if e or is_full:
		r["resources"] = {"player": player_resources, "enemy": enemy_resources}
		r["limits"] = {"player": player_resource_limits, "enemy": enemy_resource_limits}
		r["population"] = {"current": player_pop if team == RTSConfig.Team.BLUE else enemy_pop, "max": player_max_pop if team == RTSConfig.Team.BLUE else enemy_max_pop}
		r["nation"] = team_nations.get(team, -1)
		r["enemy_nation"] = team_nations.get(RTSConfig.Team.RED if team == RTSConfig.Team.BLUE else RTSConfig.Team.BLUE, -1)
		r["gather_counts"] = team_gather_counts.get(team, {"gold":0, "wood":0, "stone":0, "food":0, "oil":0})
		r["income_rate"] = team_income_rates.get(team, {"gold":0.0, "wood":0.0, "stone":0.0, "food":0.0, "oil":0.0})
	# 研究状态每帧携带：面板进度条需要平滑推进，数据量很小。
	r["progression_mode"] = int(GameSettings.progression_mode)
	r["nation_colors"] = RTSConfig.get_nation_colors()
	if is_research_mode():
		r["research"] = _serialize_research(_research_owner_for_team(team), team)
	# 警报兜底：连续多帧携带最近警报，客户端按 id 去重；RPC 主通道丢包也能补上。
	r["alerts"] = _alerts_for_team(team)
	# 弹丸也按接收者视野裁剪，避免隔着迷雾看到敌方箭矢/炮弹。
	r["bullets"] = _build_bullets_data(vis_mask, team)
	return r

func _serialize_research(owner_peer_id: int, team: int) -> Dictionary:
	var st := get_research_state(owner_peer_id, team)
	if st.is_empty():
		return {}
	var cur: Dictionary = st.get("current", {})
	return {
		"age": int(st.get("age", 0)),
		"bits": int(st.get("bits", 0)),
		"nation_bits": int(st.get("nation_bits", 0)),
		"nation": int(st.get("nation", -1)),
		"current": cur.duplicate(true),
		"auto": ResearchAdvisor.normalize_config(st.get("auto", {})),
	}

func _broadcast_1v1():
	for pid in player_teams.keys():
		if int(pid) == 1: continue  # 主机自己就是服务器，不能把快照 RPC 发给自己
		var team = player_teams[pid]
		var _pt_build = Time.get_ticks_usec()
		var data = build_snapshot_for_team(team)
		data["seq"] = snapshot_seq
		snapshot_seq += 1
		NetworkManager._client_receive_snapshot.rpc_id(pid, data)
		var _elapsed_p = (Time.get_ticks_usec() - _pt_build) / 1000.0
		if _elapsed_p > 3.0: print("[Profile-Player] pid=%d %.1fms" % [pid, _elapsed_p])

func _serialize_entity_compact(entity: GameEntity, snapshot_key: String) -> Array:
	var a = []
	a.resize(E.size())
	a[E.ID] = entity.get_instance_id()
	a[E.EID] = entity.entity_id
	a[E.TYPE] = entity.entity_type
	a[E.TEAM] = entity.team
	a[E.X] = entity.global_position.x
	a[E.Y] = entity.global_position.y
	a[E.Z] = entity.global_position.z
	a[E.HEALTH] = entity.health
	a[E.MAX_HEALTH] = entity.max_health
	a[E.ATTACK] = entity.attack
	a[E.ATTACK_SPEED] = entity.attack_speed
	a[E.MELEE_ARMOR] = entity.melee_armor
	a[E.SHIELD_ARMOR] = entity.shield_armor
	a[E.SPEED] = entity.speed
	a[E.VISION] = entity.vision_range
	a[E.BODY_R] = entity.body_radius
	a[E.TARGET_TYPE] = entity.target_type
	a[E.OWNER] = entity.owner_peer_id
	a[E.LEVEL] = entity.level
	a[E.ORDER] = entity.current_order if entity.current_order != "" else "idle"
	a[E.HOLD] = entity.hold_position
	a[E.NAME] = entity.get_display_name() if entity.has_method("get_display_name") else entity.display_name
	a[E.ENTITY_ID] = entity.entity_id
	a[E.WAYPOINTS] = _serialize_waypoints(entity)
	a[E.ROT_Y] = entity.rotation.y
	a[E.ASTAR_PATH] = _serialize_astar_path_delta(entity, snapshot_key)
	# 进驻状态
	var _is_garrisoned = false
	if entity is Army and entity._soldier_garrison_building and entity._soldier_garrison_building.get_ref():
		_is_garrisoned = true
	a[E.GARRISONED] = _is_garrisoned
	# 所属国家（客户端血条文字需要「中国」这类国家前缀；owner/队伍都相同的
	# 混编队伍里只能靠这个字段区分）
	a[E.NATION] = get_entity_nation(entity)
	# 是否已进入攻击/采集距离：客户端据此区分“追击途中走路”和“站定出手”
	a[E.IN_ACTION_RANGE] = 1 if (entity is Army and _is_entity_in_action_range(entity as Army)) else 0
	# 每次真实出手递增；客户端只在序号变化时播放一次攻击动画
	a[E.ATTACK_SEQ] = entity.attack_seq
	# 农民背包 / 商人货物：只在对应兵种上附带字典，避免所有单位增加带宽
	var unit_extra = null
	if entity is Army:
		if entity.entity_id == 10:
			unit_extra = {"cargo": entity.cargo.duplicate(), "max_cargo": entity.max_cargo,
				"cart_id": int(entity.get_meta("_has_cart", 0))}
		elif MerchantMarker.is_merchant(entity.entity_id):
			unit_extra = {
				"merchant_resource": entity._merchant_resource,
				"merchant_volume": entity._merchant_trade_volume,
				"merchant_state": entity._merchant_state,
				"cart_id": int(entity.get_meta("_has_cart", 0)),
			}
		elif entity.entity_id in [5, 6]:
			# 车和主人的配对 + 车斗货物：客户端据此生成牵引杆和货物。
			unit_extra = {"cart_owner_id": entity.get_cart_owner_id()}
			unit_extra.merge(entity.get_cart_cargo_payload(), true)
	a[E.UNIT_EXTRA] = unit_extra
	# Building extra
	if entity is Building:
		var ba = []
		ba.resize(EB.size())
		ba[EB.UPGRADE] = entity.upgrade_level
		ba[EB.MAX_UPGRADE] = entity.max_upgrade_level
		ba[EB.CAN_UPGRADE] = entity.can_upgrade()
		ba[EB.BUILD_TIMER] = entity.build_timer
		ba[EB.MAX_BUILD] = entity.max_build_time
		if entity.production_queue.size() > 0:
			ba[EB.PROD_CURRENT] = entity.production_queue[0]
			var cd = entity.get_prod_cooldown(entity.production_queue[0])
			ba[EB.PROD_PROGRESS] = 1.0 - (entity.production_timer / cd) if cd > 0 else 0.0
			ba[EB.PROD_QSIZE] = entity.production_queue.size()
		ba[EB.UPGRADE_TIMER] = entity.upgrade_timer
		ba[EB.MAX_UPGRADE_TIME] = entity.max_upgrade_time
		ba[EB.GARRISON_COUNT] = entity.get_garrison_count()
		ba[EB.GARRISON_UNITS] = entity.get_garrison_unit_ids()
		# 修理状态：客户端据此画修理进度条 + 施工外观
		ba[EB.REPAIR_TIMER] = entity.repair_timer
		ba[EB.MAX_REPAIR] = entity.max_repair_time
		ba[EB.CAN_REPAIR] = 1 if can_repair_building(entity) else 0
		ba[EB.REPAIR_PENDING] = 1 if entity.repair_pending else 0
		ba[EB.BUILDER_COUNT] = entity.builder_count()
		ba[EB.AWAITING_BUILDER] = 1 if entity.awaiting_builder else 0
		a.append(ba)
	else:
		a.append([])
	return a

func _serialize_entity(entity: GameEntity) -> Dictionary:
	var data = {
		"id": entity.get_instance_id(),
		"type": entity.entity_type,
		"team": entity.team,
		"name": entity.get_display_name() if entity.has_method("get_display_name") else entity.display_name,
		"level": entity.level,
		"x": entity.global_position.x,
		"y": entity.global_position.y,
		"z": entity.global_position.z,
		"health": entity.health,
		"max_health": entity.max_health,
		"attack": entity.attack,
		"attack_speed": entity.attack_speed,
		"attack_seq": entity.attack_seq,
		"attack_range": entity.attack_range,
			"melee_armor": entity.melee_armor,
			"shield_armor": entity.shield_armor,
		"speed": entity.speed,
		"vision_range": entity.vision_range,
		"target_type": entity.target_type,
		"body_radius": entity.body_radius,
		"damage_radius": entity.damage_radius,
		"entity_id": entity.entity_id,
		"order": entity.current_order if entity.current_order != "" else "idle",
		"hold_position": entity.hold_position,
		"owner_peer_id": entity.owner_peer_id,
		"waypoints": _serialize_waypoints(entity),
	"astar_path": _serialize_astar_path(entity)
	}

	# 建筑额外信息
	if entity is Building:
		data["upgrade_level"] = entity.upgrade_level
		data["max_upgrade_level"] = entity.max_upgrade_level
		data["can_upgrade"] = entity.can_upgrade()
		data["get_upgrade_cost"] = entity.get_upgrade_cost()

		var prods = []
		for prod in entity.production_list:
			var unit_cfg = EntityDatabase.get_config(prod.unit_id)
			var base_cost = unit_cfg.get("cost", {})
			var scaled = {}
			for res in base_cost.keys():
				scaled[res] = int(base_cost[res] * (1.0 + (entity.upgrade_level - 1) * 0.2))
			prods.append({
				"unit_id": prod.unit_id,
				"cooldown": prod.cooldown,
				"queue_limit": prod.queue_limit,
				"current_cost": scaled
			})
		data["production_list"] = prods

		# 建造进度
		if entity.build_timer > 0:
			data["build_timer"] = entity.build_timer
			data["max_build_time"] = entity.max_build_time
		else:
			data["build_timer"] = 0
			data["max_build_time"] = 0

		# Upgrade progress
		if entity.upgrade_timer > 0:
			data["upgrade_timer"] = entity.upgrade_timer
			data["max_upgrade_time"] = entity.max_upgrade_time
		else:
			data["upgrade_timer"] = 0
			data["max_upgrade_time"] = 0

		# 生产进度
		if entity.production_queue.size() > 0:
			data["production_current_unit"] = entity.production_queue[0]
			var cd = entity.get_prod_cooldown(entity.production_queue[0])
			data["production_progress"] = 1.0 - (entity.production_timer / cd) if cd > 0 else 0.0
			data["production_queue_size"] = entity.production_queue.size()
		else:
			data["production_current_unit"] = -1
			data["production_progress"] = 0.0
			data["production_queue_size"] = 0

		# 修理进度
		if entity.repair_timer > 0:
			data["repair_timer"] = entity.repair_timer
			data["max_repair_time"] = entity.max_repair_time
		else:
			data["repair_timer"] = 0
			data["max_repair_time"] = 0
		data["can_repair"] = 1 if can_repair_building(entity) else 0
		data["repair_pending"] = 1 if entity.repair_pending else 0
		data["builder_count"] = entity.builder_count()
		data["awaiting_builder"] = 1 if entity.awaiting_builder else 0

	return data

func _serialize_waypoints(entity: GameEntity) -> Array:
	var wps = []
	if entity is Army and entity.has_method("get_waypoint_positions"):
		wps = entity.get_waypoint_positions()
	var result = []
	for wp in wps:
		if wp is Dictionary:
			result.append(wp.duplicate())
		else:
			result.append({"x": wp.x, "y": wp.y, "z": wp.z, "is_loop": false})
	return result

func _serialize_astar_path(entity: GameEntity) -> Array:
	var path = []
	if entity is Army and entity.get("_movement") != null and entity._movement:
		path = entity._movement.astar_path
	var result = []
	for wp in path:
		if wp is Vector3:
			result.append({"x": wp.x, "y": wp.y, "z": wp.z})
	return result

# 增量路径：未变化返回 null（客户端沿用上次路径），变化时用 [x,y,z] 紧凑数组
# （比 {"x","y","z"} 字典省一半包体）。路径不变或单位停止时都不再重发。
func _path_signature(entity: GameEntity) -> int:
	var path: Array = []
	if entity is Army and entity.get("_movement") != null and entity._movement:
		path = entity._movement.astar_path
	var sig := path.size()
	for wp in path:
		if wp is Vector3:
			sig = ((sig << 5) ^ (sig >> 27)) ^ (int(wp.x * 10.0) * 31 + int(wp.z * 10.0))
	return sig

# 路径签名按快照接收者隔离：1v1 每个 team、2v2/3v3 每个 player 各自维护，
# 否则先构建的快照会“消费”掉路径变化，后面的玩家收到 null → 选中单位看不到 A* 路径球。
func _path_sig_store(snapshot_key: String) -> Dictionary:
	if not _snap_path_sig.has(snapshot_key):
		_snap_path_sig[snapshot_key] = {}
	return _snap_path_sig[snapshot_key]

# 路径变化时实体必须进本次增量，否则客户端路径标记会停在上一次
func _path_changed(entity: GameEntity, snapshot_key: String) -> bool:
	return _path_signature(entity) != int(_path_sig_store(snapshot_key).get(entity.get_instance_id(), -1))

func _serialize_astar_path_delta(entity: GameEntity, snapshot_key: String) -> Variant:
	var path: Array = []
	if entity is Army and entity.get("_movement") != null and entity._movement:
		path = entity._movement.astar_path
	var sig := _path_signature(entity)
	var id := entity.get_instance_id()
	var store := _path_sig_store(snapshot_key)
	if int(store.get(id, -1)) == sig:
		return null
	store[id] = sig
	var result := []
	for wp in path:
		if wp is Vector3:
			result.append([wp.x, wp.y, wp.z])
	return result

# 实体死亡时清掉所有接收者快照里的路径签名，避免 instance_id 复用时误判
func _erase_path_sig(id: int):
	for key in _snap_path_sig.keys():
		_snap_path_sig[key].erase(id)

func _serialize_castles() -> Dictionary:
	var dict = {}
	for pid in player_castles.keys():
		var castle = player_castles[pid]
		if castle and is_instance_valid(castle):
			dict[pid] = {
				"health": castle.health,
				"max_health": castle.max_health,
				"x": castle.global_position.x,
				"y": castle.global_position.y,
				"z": castle.global_position.z
			}
	return dict

func _broadcast_2v2():
	for pid in player_info.keys():
		if int(pid) == 1: continue  # 主机自己就是服务器，不能把快照 RPC 发给自己
		if player_info[pid].get("is_ai", false): continue  # 跳过 AI，无客户端
		var _pt_build = Time.get_ticks_usec()
		var data = build_snapshot_for_player(pid)
		data["seq"] = snapshot_seq
		
		snapshot_seq += 1
		NetworkManager._client_receive_snapshot.rpc_id(pid, data)
		var _elapsed_p = (Time.get_ticks_usec() - _pt_build) / 1000.0
		if _elapsed_p > 3.0: print("[Profile-Player] pid=%d %.1fms" % [pid, _elapsed_p])

func build_snapshot_for_player(peer_id: int) -> Dictionary:
	var team = player_info[peer_id].team
	var snapshot_key = "player_%d" % peer_id
	var is_full = _is_full_snapshot(snapshot_key)
	var _t0 = Time.get_ticks_usec()

	# 视野裁剪与客户端迷雾/AI 共用同一套高度+地形+森林视线判定
	var vis_mask: PackedByteArray = get_team_visible_mask(team)
	var _ms = RTSConfig.MAP_SIZE
	if vis_mask.size() < _ms * _ms:
		vis_mask.resize(_ms * _ms)
	var _t_vis = (Time.get_ticks_usec() - _t0) / 1000.0

	var delta = []
	var current_all_ids = {}
	var dead = []

	# --- Own entities: delta check ---
	var own_team_arr = _entities_by_team.get(team, [])
	for entity in own_team_arr:
		if not is_instance_valid(entity): continue
		if entity.health <= 0:
			dead.append(entity.get_instance_id())
			_erase_path_sig(entity.get_instance_id())
			continue
		var id = entity.get_instance_id()
		current_all_ids[id] = true
		# Same-team entities (own + teammate) all get delta compression
		var force_resend = _track_transition_state(entity) or _path_changed(entity, snapshot_key)
		if not is_full:
			var h = _compute_entity_hash(entity)
			if not _should_include_in_delta(snapshot_key, id, h, force_resend):
				continue
		delta.append(_serialize_entity_compact(entity, snapshot_key))
	var _t_own = (Time.get_ticks_usec() - _t0) / 1000.0

	# --- Enemy team entities: visibility grid check ---
	var enemy_team = RTSConfig.Team.RED if team == RTSConfig.Team.BLUE else RTSConfig.Team.BLUE
	for entity in _entities_by_team.get(enemy_team, []):
		if not is_instance_valid(entity): continue
		if entity.health <= 0:
			dead.append(entity.get_instance_id())
			_erase_path_sig(entity.get_instance_id())
			continue
		var id = entity.get_instance_id()
		current_all_ids[id] = true
		var g = world_to_grid(entity.global_position)
		if vis_mask[g.x * _ms + g.y] == 1:
			delta.append(_serialize_entity_compact(entity, snapshot_key))
	var _t_enemy = (Time.get_ticks_usec() - _t0) / 1000.0

	# --- Neutral entities: visible or explored ---
	for entity in _entities_by_team.get(RTSConfig.Team.NEUTRAL, []):
		if not entity:continue
		if not is_instance_valid(entity): continue
		if entity.health <= 0:
			dead.append(entity.get_instance_id())
			_erase_path_sig(entity.get_instance_id())
			continue
		var id = entity.get_instance_id()
		current_all_ids[id] = true
		var g = world_to_grid(entity.global_position)
		var idx = g.x * _ms + g.y
		if vis_mask[idx] == 1 			or (g.x > 0 and vis_mask[idx - _ms] == 1) 			or (g.x < _ms - 1 and vis_mask[idx + _ms] == 1) 			or (g.y > 0 and vis_mask[idx - 1] == 1) 			or (g.y < _ms - 1 and vis_mask[idx + 1] == 1):
			delta.append(_serialize_entity_compact(entity, snapshot_key))
		elif entity is WorldResource:
			if not team_explored_resources.has(team):
				team_explored_resources[team] = {}
			if team_explored_resources[team].has(id):
				delta.append(_serialize_entity_compact(entity, snapshot_key))
			else:
				team_explored_resources[team][id] = true
				delta.append(_serialize_entity_compact(entity, snapshot_key))
	var _t_neutral = (Time.get_ticks_usec() - _t0) / 1000.0

	# --- Disappeared entities ---
	var last_ids = player_last_snapshot_ids.get(peer_id, [])
	for lid in last_ids:
		if not current_all_ids.has(lid):
			dead.append(lid)
	player_last_snapshot_ids[peer_id] = current_all_ids.keys()

	_cleanup_dead_entity_hashes(snapshot_key, current_all_ids)

	var e2 = (_snap_sent % 10 == 0)  # 资源数据1Hz降频
	var result = {
		"delta": delta,
		"dead_ids": _collect_dead_ids(snapshot_key, dead),
		"full": is_full,
		"game_time": game_time,
	}
	if e2 or is_full:
		result["player_resources"] = { peer_id: player_resources[peer_id] }
		result["player_limits"] = { peer_id: player_limits_dict.get(peer_id, {}) }
		result["player_population"] = { peer_id: player_population[peer_id] }
		result["gather_counts"] = {peer_id: team_gather_counts.get(peer_id, {"gold":0, "wood":0, "stone":0, "food":0, "oil":0})}
		result["income_rate"] = {peer_id: team_income_rates.get(peer_id, {"gold":0.0, "wood":0.0, "stone":0.0, "food":0.0, "oil":0.0})}
	if is_full:
		result["team_nations"] = team_nations
		result["player_info"] = player_info
	result["progression_mode"] = int(GameSettings.progression_mode)
	if is_research_mode():
		result["research"] = _serialize_research(peer_id, team)
	result["nation_colors"] = RTSConfig.get_nation_colors()
	result["player_castles"] = _serialize_castles()
	# 警报兜底：组队模式 RPC 的 peer→team 映射历史上不可靠，快照多帧重发保证送达。
	result["alerts"] = _alerts_for_team(team)
	# 弹丸也按接收者视野裁剪，避免隔着迷雾看到敌方箭矢/炮弹。
	result["bullets"] = _build_bullets_data(vis_mask, team)

	# Granular profiling: only print when total > 2.5ms
	var _t_total = (Time.get_ticks_usec() - _t0) / 1000.0
	

	return result
func _1v1_set_group
(team: int, data: Dictionary):
	var sel = selection as SelectionManager
	if not sel: return
	var g = data.get("group", 0)
	var ids = data.get("selected_ids", [])
	# Populate selection from client's selected_ids
	sel.selected_entities.clear()
	for e in entities.get_children():
		if e is GameEntity and e.team == team and e.get_instance_id() in ids:
			sel.selected_entities.append(e)
	if g == 0:
		sel._clear_control_groups_for_selected()

	else:
		sel._set_control_group(g)

func _1v1_demolish(team: int, data: Dictionary):
	var building_id = data.get("building_id", -1)
	if building_id == -1: return
	for e in entities.get_children():
		if e is Building and e.get_instance_id() == building_id and e.team == team and e.entity_id != 20:
			var base_cfg = EntityDatabase.get_config(e.entity_id)
			if not base_cfg.is_empty():
				var cost = base_cfg.get("cost", {})
				var res_dict = get_resources_for(1) if team == RTSConfig.Team.BLUE else enemy_resources
				for res in cost:
					res_dict[res] += int(cost[res] * 0.5)
			e.queue_free()
			update_resource_limits(team)
			update_population_limits()
			return

func _clear_garrison_for_team(team: int, _data: Dictionary):
	for eid in _data.get("selected_ids", []):
		for e in entities.get_children():
			if e.get_instance_id() == eid and e.team == team:
				if e is Army and e.has_method("_clear_garrison"):
					e._clear_garrison()
				elif e is Building:
					e.garrison_point = Vector3.ZERO

func _set_garrison_for_team(team: int, data: Dictionary):
	var pos = Vector3(data.get("pos_x", 0), data.get("pos_y", 0), data.get("pos_z", 0))
	for eid in data.get("selected_ids", []):
		for e in entities.get_children():
			if e.get_instance_id() == eid and e.team == team:
				if e is Army and e.has_method("_is_military") and e._is_military():
					e.set_garrison(pos)
				elif e is Building:
					e.garrison_point = pos

func _2v2_demolish(peer_id: int, data: Dictionary):
	var building_id = data.get("building_id", -1)
	if building_id == -1: return
	for e in entities.get_children():
		if e is Building and e.get_instance_id() == building_id and e.owner_peer_id == peer_id and e.entity_id != 20:
			var base_cfg = EntityDatabase.get_config(e.entity_id)
			if not base_cfg.is_empty():
				var cost = base_cfg.get("cost", {})
				for res in cost:
					add_player_resource(peer_id, res, int(cost[res] * 0.5))
			e.queue_free()
			update_player_limits(peer_id)
			return

func _2v2_clear_garrison(peer_id: int, _data: Dictionary):
	for eid in _data.get("selected_ids", []):
		for e in entities.get_children():
			if e.get_instance_id() == eid and e.owner_peer_id == peer_id:
				if e is Army and e.has_method("_clear_garrison"):
					e._clear_garrison()
				elif e is Building:
					e.garrison_point = Vector3.ZERO

func _2v2_set_garrison(peer_id: int, data: Dictionary):
	var pos = Vector3(data.get("pos_x", 0), data.get("pos_y", 0), data.get("pos_z", 0))
	for eid in data.get("selected_ids", []):
		for e in entities.get_children():
			if e.get_instance_id() == eid and e.owner_peer_id == peer_id:
				if e is Army and e.has_method("_is_military") and e._is_military():
					e.set_garrison(pos)
				elif e is Building:
					e.garrison_point = pos

# ---------- 释放进驻单位 ----------
func _ungarrison_soldiers_1v1(team: int, data: Dictionary):
	for eid in data.get("selected_ids", []):
		for e in entities.get_children():
			if e.get_instance_id() == eid and e.team == team:
				if e is Building and e.garrisoned_soldiers.size() > 0:
					e.release_all_garrisoned()
				elif e is Army and e.entity_id == 18 and e._ram_garrisoned_soldiers.size() > 0:
					for uid in e._ram_garrisoned_soldiers.duplicate():
						var unit = instance_from_id(uid)
						if unit and is_instance_valid(unit):
							unit._exit_soldier_garrison()
				break

func _ungarrison_soldiers_2v2(peer_id: int, data: Dictionary):
	for eid in data.get("selected_ids", []):
		for e in entities.get_children():
			if e.get_instance_id() == eid and e.owner_peer_id == peer_id:
				if e is Building and e.garrisoned_soldiers.size() > 0:
					e.release_all_garrisoned()
				elif e is Army and e.entity_id == 18 and e._ram_garrisoned_soldiers.size() > 0:
					for uid in e._ram_garrisoned_soldiers.duplicate():
						var unit = instance_from_id(uid)
						if unit and is_instance_valid(unit):
							unit._exit_soldier_garrison()
				break

func _1v1_recall_group(_t: int, data: Dictionary):
	var sel = selection as SelectionManager
	if sel:
		sel._recall_control_group(data.get("group", 0))

func _2v2_set_group(peer_id: int, data: Dictionary):
	var sel = selection as SelectionManager
	if not sel: return
	var ids = data.get("selected_ids", [])
	sel.selected_entities.clear()
	for e in entities.get_children():
		if e is Army and e.owner_peer_id == peer_id and e.get_instance_id() in ids:
			sel.selected_entities.append(e)
	var g = data.get("group", 0)
	if g == 0:
		sel._clear_control_groups_for_selected()

	else:
		sel._set_control_group(g)

func _2v2_recall_group(_peer_id: int, data: Dictionary):
	var sel = selection as SelectionManager
	if sel:
		sel._recall_control_group(data.get("group", 0))

# Override: 联机模式跳过每帧O(n^2)可见性检查（服务端不需要渲染）
func _update_visibility():
	super._update_visibility()    # 调用父类迷雾遮罩逻辑，隐藏视野外单位

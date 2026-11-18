# scripts/core/NetworkManager.gd
extends Node

static var red_ai_count: int = 0
static var blue_ai_count: int = 0
# 联机大厅席位：红蓝两排，每个席位要么是 -1（AI 托管），要么是玩家 peer_id。
# 服务器是唯一权威，客户端通过 _client_sync_lobby_seats 收到完整副本。
const LOBBY_TEAM_RED: int = 0
const LOBBY_TEAM_BLUE: int = 1
const LOBBY_AI_SEAT: int = -1
const LOBBY_MAX_SEATS_PER_TEAM: int = 3
var lobby_seats: Dictionary = {
	LOBBY_TEAM_RED: [LOBBY_AI_SEAT],
	LOBBY_TEAM_BLUE: [1],
}
# 每个席位独立的托管 AI 难度，key = "team:index"，避免把席位改成复杂字典。
var lobby_seat_difficulty: Dictionary = {}
var lobby_seats_synced: bool = false
signal lobby_seats_changed()
enum Mode { NONE, SERVER, CLIENT }
var mode: int = Mode.NONE
# Variant：Steam 传输需要动态实例化 GDExtension 类，Web 构建中该类不存在。
var peer: Variant = ENetMultiplayerPeer.new()
var ws_peer: WebSocketMultiplayerPeer = null
const PORT = 9000
const WS_PORT = 8080
# WebSocketPeer 默认 outbound_buffer_size 只有 64KB，完整地图 RPC 约几百 KB，
# 会在浏览器端触发 ERR_OUT_OF_MEMORY 并丢包，表现为客户端一片黑。这里统一放大。
const WS_BUFFER_SIZE: int = 4 * 1024 * 1024

# Web 页面为 HTTPS 时，浏览器禁止 ws://，必须使用 WSS 反向代理。
func _web_page_is_https() -> bool:
	if not OS.has_feature("web"):
		return false
	var js = Engine.get_singleton("JavaScriptBridge")
	if js == null:
		return false
	return String(js.eval("location.protocol")) == "https:"

func normalize_ws_url(url: String) -> String:
	var u := url.strip_edges()
	if u == "":
		return u
	if u.begins_with("https://"):
		u = "wss://" + u.substr(8)
	elif u.begins_with("http://"):
		u = "ws://" + u.substr(7)
	elif not u.begins_with("ws://") and not u.begins_with("wss://"):
		u = ("wss://" if _web_page_is_https() else "ws://") + u
	if _web_page_is_https() and u.begins_with("ws://"):
		u = "wss://" + u.substr(5)
	return u

enum GameMode { ONEvONE, TWOVTWO, THREEvTHREE }
static var selected_mode: int = GameMode.ONEvONE

# 每队人数（1v1 无队伍概念，沿用 2 作为 AI 上限参考）
static func get_team_size() -> int:
	return 3 if selected_mode == GameMode.THREEvTHREE else 2

# 总槽位数：1v1=2，2v2=4，3v3=6
static func get_total_slots() -> int:
	return 2 if selected_mode == GameMode.ONEvONE else get_team_size() * 2

# 需要的人类玩家数（总槽位 - AI 数量）
static func get_max_players() -> int:
	return get_total_slots() - red_ai_count - blue_ai_count

# ---------- 联机大厅席位 ----------
func _reset_lobby_seats() -> void:
	lobby_seats = {
		LOBBY_TEAM_RED: [LOBBY_AI_SEAT],
		LOBBY_TEAM_BLUE: [1],
	}
	lobby_seat_difficulty.clear()
	for team in [LOBBY_TEAM_RED, LOBBY_TEAM_BLUE]:
		for i in range((lobby_seats[team] as Array).size()):
			lobby_seat_difficulty[_seat_key(team, i)] = GameSettings.AIDifficulty.NORMAL
	lobby_seats_synced = true
	_sync_lobby_ai_counts()
	lobby_seats_changed.emit()

func _seat_key(team: int, index: int) -> String:
	return "%d:%d" % [team, index]

func get_seat_difficulty(team: int, index: int) -> int:
	return int(lobby_seat_difficulty.get(_seat_key(team, index), GameSettings.AIDifficulty.NORMAL))

func set_seat_difficulty(team: int, index: int, difficulty: int) -> bool:
	if mode != Mode.SERVER:
		return false
	if team != LOBBY_TEAM_RED and team != LOBBY_TEAM_BLUE:
		return false
	var arr: Array = lobby_seats.get(team, [])
	if index < 0 or index >= arr.size():
		return false
	lobby_seat_difficulty[_seat_key(team, index)] = clampi(difficulty,
		GameSettings.AIDifficulty.EASY, GameSettings.AIDifficulty.HELL)
	_after_lobby_seat_change()
	return true

func _sync_lobby_ai_counts() -> void:
	red_ai_count = 0
	blue_ai_count = 0
	for v in lobby_seats.get(LOBBY_TEAM_RED, []):
		if int(v) == LOBBY_AI_SEAT:
			red_ai_count += 1
	for v in lobby_seats.get(LOBBY_TEAM_BLUE, []):
		if int(v) == LOBBY_AI_SEAT:
			blue_ai_count += 1

func get_lobby_team_size(team: int) -> int:
	return (lobby_seats.get(team, []) as Array).size()

func get_lobby_slot_count() -> int:
	return get_lobby_team_size(LOBBY_TEAM_RED) + get_lobby_team_size(LOBBY_TEAM_BLUE)

# 席位数量决定实际模式：每队 1/2/3 个席位，对应 1v1/2v2/3v3。
func refresh_mode_from_lobby() -> void:
	var max_side: int = maxi(get_lobby_team_size(LOBBY_TEAM_RED), get_lobby_team_size(LOBBY_TEAM_BLUE))
	if max_side <= 1:
		selected_mode = GameMode.ONEvONE
	elif max_side == 2:
		selected_mode = GameMode.TWOVTWO
	else:
		selected_mode = GameMode.THREEvTHREE

func get_seat_occupant(team: int, index: int) -> int:
	var arr: Array = lobby_seats.get(team, [])
	if index < 0 or index >= arr.size():
		return -2
	return int(arr[index])

func get_peer_seat(peer_id: int) -> Dictionary:
	for team in [LOBBY_TEAM_RED, LOBBY_TEAM_BLUE]:
		var arr: Array = lobby_seats.get(team, [])
		for i in range(arr.size()):
			if int(arr[i]) == peer_id:
				return {"team": team, "index": i}
	return {}

func get_peer_seat_team(peer_id: int) -> int:
	var seat := get_peer_seat(peer_id)
	if seat.is_empty():
		return -1
	return int(seat.get("team", -1))

func get_local_peer_id() -> int:
	if multiplayer.multiplayer_peer == null:
		return 1
	return multiplayer.get_unique_id()

func get_seated_peer_ids() -> Array:
	var out: Array = []
	for team in [LOBBY_TEAM_RED, LOBBY_TEAM_BLUE]:
		for v in lobby_seats.get(team, []):
			if int(v) >= 1 and not out.has(int(v)):
				out.append(int(v))
	return out

# 大厅里所有已连接的真人（房主 + 远程客户端）是否都有席位。
func get_unseated_peers() -> Array:
	var out: Array = []
	var seated := {}
	for pid in get_seated_peer_ids():
		seated[pid] = true
	if not seated.has(1):
		out.append(1)
	for pid in multiplayer.get_peers():
		if not seated.has(int(pid)):
			out.append(int(pid))
	return out

func all_humans_seated() -> bool:
	return get_unseated_peers().is_empty()

func add_lobby_seat(team: int) -> bool:
	if mode != Mode.SERVER:
		return false
	if team != LOBBY_TEAM_RED and team != LOBBY_TEAM_BLUE:
		return false
	var arr: Array = lobby_seats.get(team, [])
	if arr.size() >= LOBBY_MAX_SEATS_PER_TEAM:
		return false
	arr.append(LOBBY_AI_SEAT)
	lobby_seat_difficulty[_seat_key(team, arr.size() - 1)] = GameSettings.AIDifficulty.NORMAL
	_after_lobby_seat_change()
	return true

func remove_lobby_seat(team: int) -> bool:
	if mode != Mode.SERVER:
		return false
	if team != LOBBY_TEAM_RED and team != LOBBY_TEAM_BLUE:
		return false
	var arr: Array = lobby_seats.get(team, [])
	if arr.size() <= 1:
		return false
	# 只允许移除末尾的空席位；有人进驻的席位不能直接删掉。
	if int(arr[arr.size() - 1]) != LOBBY_AI_SEAT:
		return false
	lobby_seat_difficulty.erase(_seat_key(team, arr.size() - 1))
	arr.pop_back()
	_after_lobby_seat_change()
	return true

# 房主在大厅里调整某队席位数（模式按钮预设也走这里）。
func set_lobby_seat_count(team: int, count: int) -> void:
	if mode != Mode.NONE and mode != Mode.SERVER:
		return
	if team != LOBBY_TEAM_RED and team != LOBBY_TEAM_BLUE:
		return
	count = clampi(count, 1, LOBBY_MAX_SEATS_PER_TEAM)
	var arr: Array = lobby_seats.get(team, [])
	while arr.size() < count:
		arr.append(LOBBY_AI_SEAT)
		lobby_seat_difficulty[_seat_key(team, arr.size() - 1)] = GameSettings.AIDifficulty.NORMAL
	while arr.size() > count:
		if int(arr[arr.size() - 1]) != LOBBY_AI_SEAT:
			break
		lobby_seat_difficulty.erase(_seat_key(team, arr.size() - 1))
		arr.pop_back()
	_after_lobby_seat_change()

func take_lobby_seat(peer_id: int, team: int, index: int) -> bool:
	if mode != Mode.SERVER:
		return false
	if team != LOBBY_TEAM_RED and team != LOBBY_TEAM_BLUE:
		return false
	var arr: Array = lobby_seats.get(team, [])
	if index < 0 or index >= arr.size():
		return false
	var occupant := int(arr[index])
	if occupant != LOBBY_AI_SEAT and occupant != peer_id:
		return false
	# 一个玩家只能占一个席位；换席位时把旧席位退回 AI。
	for t in [LOBBY_TEAM_RED, LOBBY_TEAM_BLUE]:
		var row: Array = lobby_seats.get(t, [])
		for i in range(row.size()):
			if int(row[i]) == peer_id:
				row[i] = LOBBY_AI_SEAT
	arr[index] = peer_id
	_after_lobby_seat_change()
	return true

func _free_lobby_peer(peer_id: int) -> void:
	var changed := false
	for t in [LOBBY_TEAM_RED, LOBBY_TEAM_BLUE]:
		var row: Array = lobby_seats.get(t, [])
		for i in range(row.size()):
			if int(row[i]) == peer_id:
				row[i] = LOBBY_AI_SEAT
				changed = true
	if changed:
		_after_lobby_seat_change()

func _after_lobby_seat_change() -> void:
	_sync_lobby_ai_counts()
	refresh_mode_from_lobby()
	lobby_seats_changed.emit()
	_broadcast_lobby_seats()

func _broadcast_lobby_seats() -> void:
	if mode != Mode.SERVER:
		return
	for pid in multiplayer.get_peers():
		_client_sync_lobby_seats.rpc_id(int(pid), lobby_seats.duplicate(true), lobby_seat_difficulty.duplicate(true))
static var use_steam: bool = false
enum TransportMode { ENET, WEBSOCKET }
static var use_websocket: bool = false
static var pending_nations: Dictionary = {}  # 缓存场景加载前的国家选择
var game_started: bool = false
var max_players: int = 2   # 默认按 1v1 计算；开局前由 start_server/start_client 按所选模式刷新
signal connection_success()
signal connection_failed(reason: String)
signal player_joined(peer_id: int)
signal player_left(peer_id: int)
signal player_count_updated()
signal upnp_ready(public_ip: String)
signal upnp_failed(reason: String)

# UPnP
var _upnp: UPNP = null
var _public_ip: String = ""
var _upnp_mapped: bool = false
var _steam_retry: bool = false

# 缓存的节点引用 — 避免每次 RPC 都遍历场景树
var _cached_renderer = null
var _cached_battle = null
var _cached_map = null

# 开局握手：客户端战斗场景就绪后才发地图/队伍，避免数据早到被丢弃（表现为客户端黑屏）
var _scene_ready_peers: Dictionary = {}
var _map_ready_peers: Dictionary = {}
var _initial_ready_peers: Dictionary = {}
var pending_map_data: Dictionary = {}   # 场景未就绪时暂存的地图数据
var map_data_applied: bool = false      # 本次战斗的地图是否已应用到客户端
var initial_state_received: bool = false # 初始资源/人口/城堡位置是否已收到
# 地图分块接收：一次性 RPC 会超过 WebSocket 默认 64KB 缓冲，拆成 16KB 小块。
var _map_chunk_transfer: int = -1
var _map_chunk_total: int = 0
var _map_chunk_raw_size: int = 0
var _map_chunks: Array = []

var _battle_loading: CanvasLayer = null
var _battle_loading_tip: Label = null

func _ready():
	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	multiplayer.connection_failed.connect(_on_connection_failed)
	multiplayer.connected_to_server.connect(_on_connected_to_server)
	multiplayer.server_disconnected.connect(_on_server_disconnected)

# 联机开局同步遮罩：服务器/客户端都显示，等双方都收到地图和初始状态后一起消失。
func show_battle_loading(message: String = "正在同步战场…") -> void:
	if _battle_loading == null:
		_build_battle_loading()
	if _battle_loading == null:
		return
	_battle_loading.visible = true
	if is_instance_valid(_battle_loading_tip):
		_battle_loading_tip.text = message

func hide_battle_loading() -> void:
	if _battle_loading:
		_battle_loading.visible = false

func _build_battle_loading() -> void:
	_battle_loading = CanvasLayer.new()
	_battle_loading.layer = 200
	add_child(_battle_loading)
	var root := Control.new()
	root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	root.mouse_filter = Control.MOUSE_FILTER_STOP
	_battle_loading.add_child(root)
	var bg := TextureRect.new()
	bg.texture = load("res://map_previews/loading_battle.png")
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	bg.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	bg.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	root.add_child(bg)
	var shade := ColorRect.new()
	shade.color = Color(0.02, 0.02, 0.03, 0.68)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	root.add_child(shade)
	var title := Label.new()
	title.text = "FINGER EMPIRE"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 64)
	title.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	title.offset_left = -500
	title.offset_right = 500
	title.offset_top = -180
	title.offset_bottom = -80
	root.add_child(title)
	var sub := Label.new()
	sub.text = "正在进入战场…"
	sub.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	sub.add_theme_font_size_override("font_size", 24)
	sub.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	sub.offset_left = -300
	sub.offset_right = 300
	sub.offset_top = -60
	sub.offset_bottom = -10
	root.add_child(sub)
	_battle_loading_tip = Label.new()
	_battle_loading_tip.text = "正在同步战场…"
	_battle_loading_tip.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_battle_loading_tip.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_battle_loading_tip.add_theme_font_size_override("font_size", 20)
	_battle_loading_tip.add_theme_color_override("font_color", Color(0.94, 0.9, 0.82))
	_battle_loading_tip.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
	_battle_loading_tip.offset_left = -600
	_battle_loading_tip.offset_right = 600
	_battle_loading_tip.offset_top = -120
	_battle_loading_tip.offset_bottom = -40
	root.add_child(_battle_loading_tip)
	_battle_loading.visible = false

func _get_renderer():
	if not is_instance_valid(_cached_renderer):
		_cached_renderer = get_tree().get_first_node_in_group("client_renderer")
	return _cached_renderer

func _get_battle():
	if not is_instance_valid(_cached_battle):
		_cached_battle = get_tree().get_first_node_in_group("online_battle_manager")
	return _cached_battle

func _get_map():
	if not is_instance_valid(_cached_map):
		_cached_map = get_tree().get_first_node_in_group("client_map")
	return _cached_map

func _invalidate_cache():
	_cached_renderer = null
	_cached_battle = null
	_cached_map = null

# 动态创建 SteamMultiplayerPeer：Web 导出不加载 GDExtension，直接引用类名会解析失败。
func _new_steam_peer():
	if not ClassDB.class_exists("SteamMultiplayerPeer"):
		return null
	return ClassDB.instantiate("SteamMultiplayerPeer")

func _configure_steam_low_latency():
	# SteamMultiplayerPeer 默认 no_delay/no_nagle 都是 false：小包会被 Steam
	# Sockets 合并/延迟发送。指令是低频小包，默认配置下客户端点击后可能要等
	# 一次批处理周期才能到服务器，表现为稳定的“约 2 秒才响应”。
	# 这两个开关只影响发送时机，不改变可靠性/顺序，对本游戏的低频指令是安全的。
	if peer != null and peer.get_class() == "SteamMultiplayerPeer":
		peer.no_delay = true
		peer.no_nagle = true
		print("[Steam] transport low-latency enabled: no_delay=", peer.no_delay, " no_nagle=", peer.no_nagle)

func start_steam_server():
	use_steam = true
	# 连接上限按最多 3v3 席位给足，房主之后增删席位不需要重开服务器。
	max_players = RTSConfig.MAX_PLAYERS
	var impl = SteamManager.get_implementation_info()
	print("[Steam] Starting P2P server, impl=", impl)
	peer = _new_steam_peer()
	if peer == null:
		emit_signal("connection_failed", "SteamMultiplayerPeer 不可用（Web 版不支持 Steam 联机）")
		return
	print("[Steam] Host SteamMultiplayerPeer instance class: ", peer.get_class())
	_configure_steam_low_latency()
	var err = peer.create_host(0)
	if err != OK:
		print("[Steam] P2P create_host FAILED: err=", err)
		emit_signal("connection_failed", "Steam server failed (err=%d): unable to create listen socket" % err)
		return
	_configure_steam_low_latency()
	multiplayer.multiplayer_peer = peer
	mode = Mode.SERVER
	game_started = false
	_reset_lobby_seats()
	print("[Steam] P2P server started, Steam ID: ", SteamManager.get_my_steam_id(), " peers=", multiplayer.get_peers())

func start_client_steam(host_steam_id: int = 0):
	use_steam = true
	lobby_seats_synced = false
	var impl = SteamManager.get_implementation_info()
	print("[Steam] P2P client connecting to host: ", host_steam_id)
	print("[Steam] Using: ", impl)
	_steam_connect_with_retry(host_steam_id, 0)

func _steam_connect_with_retry(host_id: int, attempt: int):
	peer = _new_steam_peer()
	if peer == null:
		emit_signal("connection_failed", "SteamMultiplayerPeer 不可用（Web 版不支持 Steam 联机）")
		return
	# 检测实例类名
	print("[Steam] SteamMultiplayerPeer instance class: ", peer.get_class())
	_configure_steam_low_latency()
	var err = peer.create_client(host_id, 0)
	if err != OK:
		if attempt < 8:
			print("[Steam] P2P retry ", attempt+1, "/8, err=", err, " class=", peer.get_class())
			await get_tree().create_timer(2.0).timeout
			_steam_connect_with_retry(host_id, attempt + 1)
			return
		print("[Steam] P2P create_client failed after 8 retries: err=", err, " class=", peer.get_class())
		# 尝试诊断
		_print_steam_connection_diag(host_id, err)
		emit_signal("connection_failed", "Steam P2P failed (err=%d): unable to reach host. Ensure both players are online and Steam relay is working." % err)
		return
	_configure_steam_low_latency()
	multiplayer.multiplayer_peer = peer
	mode = Mode.CLIENT
	print("[Steam] P2P connected to host Steam ID: ", host_id)

func _print_steam_connection_diag(host_id: int, err: int):
	print("[Steam] ═══ P2P Connection Diagnostic ═══")
	print("[Steam] Target host Steam ID: ", host_id)
	print("[Steam] My Steam ID: ", SteamManager.get_my_steam_id())
	print("[Steam] Error code: ", err, " (", _p2p_error_string(err), ")")
	print("[Steam] SteamMultiplayerPeer impl: ", SteamManager.get_implementation_info())
	print("[Steam] Lobby members: ", SteamManager.lobby_members)
	print("[Steam] Common causes:")
	print("[Steam]   1. Both players must be online in Steam")
	print("[Steam]   2. Steam relay network may be blocked (firewall/ISP)")
	print("[Steam]   3. SteamMultiplayerPeer class conflict (check logs above)")
	print("[Steam]   4. Virtual port mismatch or host not listening")
	print("[Steam] ════════════════════════════════════")

func _p2p_error_string(err: int) -> String:
	# Steam k_EResult codes
	match err:
		20: return "k_EResultNoConnection"
		2: return "k_EResultFail"
		9: return "k_EResultInvalidParam"
		11: return "k_EResultBusy"
		15: return "k_EResultAccessDenied"
		16: return "k_EResultLimitExceeded"
		_: return "unknown"

func start_server():
	if OS.has_feature("web"):
		emit_signal("connection_failed", "浏览器版不能创建服务器，请使用 PC 或专用服务器")
		return
	max_players = RTSConfig.MAX_PLAYERS - 1
	var err = peer.create_server(PORT, max_players)
	if err != OK:
		emit_signal("connection_failed", "创建服务器失败: " + str(err))
		return
	multiplayer.multiplayer_peer = peer
	mode = Mode.SERVER
	game_started = false
	_reset_lobby_seats()
	print("服务器已启动，等待连接...")
	_upnp_setup()

func _configure_ws_peer(peer: WebSocketMultiplayerPeer) -> void:
	# 地图数据远大于默认 64KB 缓冲；必须在 create_server/create_client 前设置，
	# WebSocketMultiplayerPeer 会把它应用到每个底层 WebSocketPeer。
	peer.outbound_buffer_size = WS_BUFFER_SIZE
	peer.inbound_buffer_size = WS_BUFFER_SIZE

func start_ws_server(enable_upnp: bool = true) -> bool:
	if OS.has_feature("web"):
		emit_signal("connection_failed", "浏览器版不能创建服务器，请使用 PC 或专用服务器")
		return false
	use_websocket = true
	max_players = RTSConfig.MAX_PLAYERS
	ws_peer = WebSocketMultiplayerPeer.new()
	_configure_ws_peer(ws_peer)
	var err = ws_peer.create_server(WS_PORT)
	if err != OK:
		emit_signal("connection_failed", "WS服务器创建失败: " + str(err))
		return false
	multiplayer.multiplayer_peer = ws_peer
	mode = Mode.SERVER
	game_started = false
	_reset_lobby_seats()
	print("WebSocket 服务器已启动，端口: ", WS_PORT)
	if enable_upnp:
		_upnp_setup()
	return true

func start_ws_client(url: String = "ws://127.0.0.1:8080"):
	use_websocket = true
	lobby_seats_synced = false
	if url.strip_edges() == "":
		emit_signal("connection_failed", "请填写 WebSocket 服务器地址")
		return
	url = normalize_ws_url(url)
	print("[NetworkManager] WebSocket 客户端连接: ", url)
	ws_peer = WebSocketMultiplayerPeer.new()
	_configure_ws_peer(ws_peer)
	var err = ws_peer.create_client(url)
	if err != OK:
		emit_signal("connection_failed", "WS连接失败: " + str(err))
		return
	multiplayer.multiplayer_peer = ws_peer
	mode = Mode.CLIENT
	print("正在连接 WebSocket 服务器...")

func stop_server():
	if _upnp_mapped:
		var _port = WS_PORT if use_websocket else PORT
		_upnp.remove_port_mapping(_port)
		_upnp_mapped = false
	if multiplayer.multiplayer_peer:
		multiplayer.multiplayer_peer.close()
		multiplayer.multiplayer_peer = null
	peer = ENetMultiplayerPeer.new()
	ws_peer = null
	use_websocket = false
	mode = Mode.NONE
	game_started = false

func get_public_ip() -> String:
	return _public_ip

func _upnp_setup():
	_upnp = UPNP.new()
	var discover_err = _upnp.discover()
	if discover_err != OK:
		emit_signal("upnp_failed", "UPnP not found")
		return
	var elapsed = 0.0
	while _upnp.get_gateway() == null and elapsed < 3.0:
		await get_tree().process_frame
		elapsed += get_process_delta_time()
	var gateway = _upnp.get_gateway()
	if gateway == null or not gateway.is_valid_gateway():
		emit_signal("upnp_failed", "No UPnP gateway")
		return
	var _port = WS_PORT if use_websocket else PORT
	var _proto = "TCP" if use_websocket else "UDP"
	var map_err = _upnp.add_port_mapping(_port, 0, "", _proto, 0)
	if map_err != OK:
		emit_signal("upnp_failed", "Port mapping failed")
		return
	_upnp_mapped = true
	_public_ip = _upnp.query_external_address()
	print("[UPnP] OK, public IP: ", _public_ip, " port: ", _port, " proto: ", _proto)
	emit_signal("upnp_ready", _public_ip)

func start_client(address: String = "127.0.0.1"):
	lobby_seats_synced = false
	if OS.has_feature("web"):
		emit_signal("connection_failed", "Web 版不支持 ENet，请选择 WebSocket")
		return
	print("[NetworkManager] start_client connecting to ", address, ":", PORT)
	var err = peer.create_client(address, PORT)
	if err != OK:
		emit_signal("connection_failed", "连接失败: " + str(err))
		return
	multiplayer.multiplayer_peer = peer
	mode = Mode.CLIENT
	print("正在连接服务器...")

func _on_peer_connected(id):
	print("玩家已连接: ", id)
	if mode == Mode.SERVER:
		emit_signal("player_joined", id)
		player_count_updated.emit()
		# 新客户端进入房间后立即收到完整席位表，才能看到并点击空席位。
		_client_sync_lobby_seats.rpc_id(int(id), lobby_seats.duplicate(true), lobby_seat_difficulty.duplicate(true))
	if mode == Mode.CLIENT:
		send_nation_choice.rpc_id(1, GameSettings.player_nation)
		print("已发送国家选择: ", GameSettings.player_nation)

func _on_peer_disconnected(id):
	print("玩家已断开: ", id)
	if mode == Mode.SERVER:
		# 先发掉线事件，让战斗端还能读到该 peer 的席位难度；随后再释放席位。
		emit_signal("player_left", id)
		_free_lobby_peer(int(id))
		player_count_updated.emit()

func _on_connection_failed():
	print("[NetworkManager] Connection FAILED")
	emit_signal("connection_failed", "Connection failed")
	print("[NetworkManager] ENet connection FAILED")
	emit_signal("connection_failed", "ENet connection failed - check firewall / port 9000")

func _on_connected_to_server():
	print("[NetworkManager] ENet connected to server OK!")
	emit_signal("connection_success")
	# 与服务器广播形成双保险：客户端主动拉一次当前席位表。
	request_lobby_sync.rpc_id(1)

func _on_server_disconnected():
	print("[NetworkManager] ENet server disconnected")

# 主动退出联机对局：断开连接、清掉模式，供对局内设置面板的"退出对局"调用
func leave_game() -> void:
	print("[NetworkManager] leave_game 主动退出联机")
	if multiplayer.multiplayer_peer != null:
		multiplayer.multiplayer_peer.close()
		multiplayer.multiplayer_peer = null
	mode = Mode.NONE
	game_started = false
	_scene_ready_peers.clear()
	_reset_lobby_seats()

func can_start_game() -> bool:
	if not mode == Mode.SERVER:
		return false
	if game_started:
		return false
	# 所有已连接真人都必须已经占好席位；空席位由 AI 托管。
	if not all_humans_seated():
		return false
	if use_steam:
		# 有远程玩家时必须有 P2P 连接，避免 Steam 大厅人数到位但 P2P 未连上。
		var lobby_count = SteamManager.lobby_members.size()
		if lobby_count > 1 and multiplayer.get_peers().is_empty():
			return false
	return true

func get_connected_count() -> int:
	return (multiplayer.get_peers().size() + 1) if mode == Mode.SERVER else 0

func get_max_humans() -> int:
	# 兼容旧调用：大厅总席位就是可进驻人数上限。
	return get_lobby_slot_count()

func get_block_reason() -> String:
	if not mode == Mode.SERVER:
		return "Not the server host"
	if game_started:
		return "Game already started"
	var missing := get_unseated_peers()
	if not missing.is_empty():
		return "等待所有玩家进驻（还有 %d 人未选择席位）" % missing.size()
	if use_steam:
		var lobby_count = SteamManager.lobby_members.size()
		if lobby_count > 1 and multiplayer.get_peers().is_empty():
			return "P2P not connected — check Steam network"
	return ""  # 可以开始

# 团队模式地图更大：必须在场景加载前设定——Ground 在自己 _ready（子节点先于场景根）里就按当时尺寸生成
func _apply_map_size_for_mode() -> void:
	RTSConfig.MAP_SIZE = 100 if selected_mode == GameMode.ONEvONE else 150

func start_game():
	var reason = get_block_reason()
	if reason != "":
		print("[NetworkManager] start_game blocked: ", reason)
		return reason  # 返回阻止原因给调用方
	game_started = true
	_scene_ready_peers.clear()
	_map_ready_peers.clear()
	_initial_ready_peers.clear()
	refresh_mode_from_lobby()
	_sync_lobby_ai_counts()
	max_players = get_lobby_slot_count()
	_apply_map_size_for_mode()
	print("[NetworkManager] Starting game, use_steam=", use_steam, " peers=", multiplayer.get_peers().size())
	if use_steam:
		SteamManager.set_lobby_data("game_status", "starting")
	for peer_id in multiplayer.get_peers():
		rpc_id(peer_id, "_load_battle_scene", GameSettings.progression_mode)
	# 房主也停在加载界面，等所有客户端把战斗场景加载完再一起进场。
	var gate := func() -> bool:
		for pid in multiplayer.get_peers():
			if not _scene_ready_peers.has(pid):
				return false
		return true
	LoadingScreen.goto_scene_when("res://scenes/rts_battle_online_server.tscn", gate, 12.0)
	return ""  # 成功

@rpc("any_peer", "call_remote", "reliable")
func send_command(data: Dictionary):
	if mode == Mode.SERVER:
		var sender = multiplayer.get_remote_sender_id()
		if sender == 0: sender = 1  # 房主本地调用 → 映射为 peer_id=1
		var battle = _get_battle()
		if battle:
			battle.process_command(sender, data)
		else:
			print("错误：未找到 online_battle_manager！")

@rpc("authority", "call_remote", "unreliable", 1)
func _client_receive_snapshot(data: Dictionary):
	if mode == Mode.CLIENT:
		var renderer = _get_renderer()
		if renderer and renderer.has_method("apply_snapshot"):
			renderer.apply_snapshot(data)
		else:
			print("[NetworkManager] 警告: ClientRenderer 未就绪，快照被丢弃")

@rpc("authority", "call_remote", "reliable")
func notify_all_player_colors(colors: Dictionary):
	if mode == Mode.CLIENT:
		var renderer = _get_renderer()
		if renderer: renderer.set_all_player_colors(colors)

# 服务器 → 客户端警报：可靠通道直发。警报是一次性事件，
# 塞进 unreliable 快照里一旦丢包就永久丢失，客户端会完全收不到播报
# alert_id 用于让客户端对“RPC 已收到 + 快照兜底重发”的同一条警报去重。
# teams 是这条战况涉及的国家队伍列表，客户端据此显示多个国家名并逐一着色。
# alert_kind / is_castle 用于客户端的战报接收筛选（队友建造/升级/生产默认不显示）。
signal client_alert_received(msg: String, color: Color, alert_id: int, teams: Array, alert_kind: int, is_castle: bool, nations: Array, alert_pos: Vector3, source_owner: int)

@rpc("authority", "call_remote", "reliable")
func _client_receive_alert(msg: String, color: Color, alert_id: int = 0, teams: Array = [], alert_kind: int = 0, is_castle: bool = false, nations: Array = [], alert_pos: Vector3 = Vector3.ZERO, source_owner: int = -1):
	if mode == Mode.CLIENT:
		client_alert_received.emit(msg, color, alert_id, teams, alert_kind, is_castle, nations, alert_pos, source_owner)

@rpc("authority", "call_remote", "reliable")
func _notify_team(team: int):
	if mode == Mode.CLIENT:
		var renderer = _get_renderer()
		if renderer: renderer.set_player_team(team)

@rpc("authority", "call_remote", "reliable")
func notify_team_info(peer_id: int, team: int, slot: int, color: Color):
	if mode == Mode.CLIENT:
		var renderer = _get_renderer()
		if renderer: renderer.set_player_info(peer_id, team, slot, color)

@rpc("authority", "call_remote", "reliable")
func _load_battle_scene(progression_mode: int = 0):
	if mode == Mode.CLIENT:
		# 主机权威：客户端在切场景前同步发展模式，保证进局 UI 与规则一致。
		GameSettings.progression_mode = progression_mode
		_invalidate_cache()
		pending_map_data = {}
		map_data_applied = false
		initial_state_received = false
		_map_chunk_transfer = -1
		_map_chunk_total = 0
		_map_chunk_raw_size = 0
		_map_chunks.clear()
		_apply_map_size_for_mode()
		LoadingScreen.goto_scene("res://scenes/rts_battle_client.tscn")

# 客户端战斗场景进树后主动上报；主机收到后再下发地图/队伍，避免地图数据早到被丢弃
@rpc("any_peer", "call_remote", "reliable")
func client_scene_ready():
	if mode == Mode.SERVER:
		var sender := multiplayer.get_remote_sender_id()
		if sender == 0: sender = 1
		_scene_ready_peers[sender] = true

# 主机等待所有真实客户端场景就绪（带超时兜底，避免旧客户端卡死开局）
func wait_clients_scene_ready(peers: Array, timeout_sec: float = 8.0) -> void:
	var deadline := Time.get_ticks_msec() + int(timeout_sec * 1000.0)
	var pending: Array = peers.duplicate()
	while not pending.is_empty() and Time.get_ticks_msec() < deadline:
		pending = pending.filter(func(pid): return not _scene_ready_peers.has(pid))
		if pending.is_empty():
			break
		await get_tree().create_timer(0.05).timeout
	if not pending.is_empty():
		print("[NetworkManager] 等待客户端场景就绪超时，仍继续开局: ", str(pending))

# 客户端地图真正应用完成后的确认：服务器等到所有客户端画面就绪再开始跑逻辑
@rpc("any_peer", "call_remote", "reliable")
func client_map_ready():
	if mode == Mode.SERVER:
		var sender := multiplayer.get_remote_sender_id()
		if sender == 0: sender = 1
		_map_ready_peers[sender] = true

func notify_map_ready() -> void:
	if mode != Mode.CLIENT:
		return
	var peer = multiplayer.multiplayer_peer
	if peer == null or peer is OfflineMultiplayerPeer:
		return
	if peer.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED:
		return
	client_map_ready.rpc_id(1)

func wait_clients_map_ready(peers: Array, timeout_sec: float = 15.0) -> void:
	var deadline := Time.get_ticks_msec() + int(timeout_sec * 1000.0)
	var pending: Array = peers.duplicate()
	while not pending.is_empty() and Time.get_ticks_msec() < deadline:
		pending = pending.filter(func(pid): return not _map_ready_peers.has(pid))
		if pending.is_empty():
			break
		await get_tree().create_timer(0.05).timeout
	if not pending.is_empty():
		print("[NetworkManager] 等待客户端地图就绪超时，仍继续开局: ", str(pending))

@rpc("any_peer", "call_remote", "reliable")
func client_initial_ready():
	if mode == Mode.SERVER:
		var sender := multiplayer.get_remote_sender_id()
		if sender == 0: sender = 1
		_initial_ready_peers[sender] = true

func wait_clients_initial_ready(peers: Array, timeout_sec: float = 10.0) -> void:
	var deadline := Time.get_ticks_msec() + int(timeout_sec * 1000.0)
	var pending: Array = peers.duplicate()
	while not pending.is_empty() and Time.get_ticks_msec() < deadline:
		pending = pending.filter(func(pid): return not _initial_ready_peers.has(pid))
		if pending.is_empty():
			break
		await get_tree().create_timer(0.05).timeout
	if not pending.is_empty():
		print("[NetworkManager] 等待客户端初始状态超时，仍继续开局: ", str(pending))

# 客户端场景就绪后的兜底：先吃暂存地图，迟一点还没收到就主动补请（最多 3 次）
func _client_map_ready() -> void:
	if mode != Mode.CLIENT:
		return
	if consume_pending_map():
		return
	for attempt in range(3):
		for _i in range(20):
			await get_tree().create_timer(0.1).timeout
			if mode != Mode.CLIENT or map_data_applied:
				return
			if consume_pending_map():
				return
		print("[NetworkManager] 客户端未收到地图数据，请求补发（第 %d 次）" % (attempt + 1))
		request_map_data()

@rpc("any_peer", "call_remote", "reliable")
func _request_map_data():
	if mode == Mode.SERVER:
		var sender := multiplayer.get_remote_sender_id()
		if sender == 0: sender = 1
		var battle = _get_battle()
		if battle and battle.has_method("_send_map_data"):
			print("[NetworkManager] 客户端请求补发地图: ", sender)
			battle._send_map_data([sender])

func request_map_data() -> void:
	if mode != Mode.CLIENT:
		return
	var peer = multiplayer.multiplayer_peer
	if peer == null or peer is OfflineMultiplayerPeer:
		return
	if peer.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED:
		return
	rpc_id(1, "_request_map_data")

@rpc("any_peer", "call_remote", "reliable")
func receive_map_data(terrain: Array, height_data: Array, resources: Array, map_id: String, overlay_zip: PackedByteArray):
	if mode != Mode.CLIENT:
		return
	_handle_map_payload({
		"terrain": terrain, "height": height_data, "resources": resources,
		"map_id": map_id, "overlay_zip": overlay_zip,
	})

# 地图分块接收：服务端把 var_to_bytes 后的完整地图压缩并切成 16KB 小块，
# 避免单个 WebSocket 帧超过默认 64KB 导致 ERR_OUT_OF_MEMORY / 客户端黑屏。
@rpc("authority", "call_remote", "reliable")
func receive_map_data_chunk(transfer_id: int, index: int, total: int, raw_size: int, chunk: PackedByteArray):
	if mode != Mode.CLIENT:
		return
	if transfer_id != _map_chunk_transfer:
		_map_chunk_transfer = transfer_id
		_map_chunk_total = total
		_map_chunk_raw_size = raw_size
		_map_chunks.clear()
		_map_chunks.resize(total)
	if index < 0 or index >= _map_chunks.size():
		return
	_map_chunks[index] = chunk
	for part in _map_chunks:
		if part == null or part.is_empty():
			return
	var packed := PackedByteArray()
	for part in _map_chunks:
		packed.append_array(part)
	if packed.size() == 0 or _map_chunk_raw_size <= 0:
		return
	var raw := packed.decompress(_map_chunk_raw_size, FileAccess.COMPRESSION_ZSTD)
	var payload = bytes_to_var(raw)
	if payload is Dictionary:
		_handle_map_payload(payload)
		print("[NetworkManager] 客户端地图分块接收完成: %d 块, %d 字节" % [_map_chunk_total, raw.size()])

func _handle_map_payload(payload: Dictionary) -> void:
	var terrain_arr: Array = payload.get("terrain", [])
	RTSConfig.MAP_SIZE = terrain_arr.size()
	GameSettings.map_id = String(payload.get("map_id", "classic"))
	# 客户端场景可能还没加载完（Ground 还没进树）：先暂存，等场景就绪后再应用
	if _get_map() == null or _get_renderer() == null:
		pending_map_data = payload
		print("[NetworkManager] 地图数据早到，暂存待客户端场景就绪后应用")
		return
	_apply_received_map_data(payload)

func has_pending_map() -> bool:
	return not pending_map_data.is_empty()

func consume_pending_map() -> bool:
	if pending_map_data.is_empty():
		return false
	if _get_map() == null or _get_renderer() == null:
		return false
	var payload: Dictionary = pending_map_data
	pending_map_data = {}
	_apply_received_map_data(payload)
	return true

func _apply_received_map_data(payload: Dictionary) -> void:
	var terrain: Array = payload.get("terrain", [])
	var height_data: Array = payload.get("height", [])
	var resources: Array = payload.get("resources", [])
	var map_id: String = String(payload.get("map_id", "classic"))
	var overlay_zip: PackedByteArray = payload.get("overlay_zip", PackedByteArray())
	var size: int = terrain.size()
	if size <= 0:
		return
	# 覆盖层随地图下发（压缩字节流）；缺失时按全 0 处理，兼容旧格式
	var overlay := PackedByteArray()
	if overlay_zip.size() > 0:
		overlay = overlay_zip.decompress(size * size, FileAccess.COMPRESSION_ZSTD)
	var map = _get_map()
	if map == null:
		pending_map_data = payload
		return
	map.apply_received_map(terrain, height_data, resources, overlay, map_id)
	map_data_applied = true
	notify_map_ready()
	var renderer = _get_renderer()
	if renderer and renderer.has_method("_add_water_box"):
		var fog_tex = null
		if map.has_method("get_terrain_texture"):
			fog_tex = map.get_terrain_texture()
		renderer._add_water_box(size, fog_tex)
	if renderer:
		# 客户端迷雾与主机同口径：地图倍率/高地/森林修正
		if map.map_preset is Dictionary:
			renderer.map_modifiers = map.map_preset.get("modifiers", {})
		renderer.on_map_size_changed()
		renderer._init_fog_grids()
	print("[NetworkManager] 客户端地图已应用: %s %dx%d" % [map_id, size, size])




@rpc("authority", "call_remote", "reliable")
func show_results(history: Array, player_is_blue: bool):
	if mode == Mode.CLIENT:
		GameSettings.post_game_data = {"history": history, "is_blue": player_is_blue}
		var _t = get_tree(); if _t: _t.change_scene_to_file("res://scenes/main_menu.tscn")

@rpc("authority", "call_remote", "reliable")
func notify_game_over(winner_team: int, stats_payload: Dictionary = {}):
	if mode == Mode.CLIENT:
		var renderer = _get_renderer()
		if renderer: renderer.show_game_over(winner_team, stats_payload)

@rpc("authority", "call_remote", "reliable")
func notify_castle_pos(pos: Vector3):
	if mode == Mode.CLIENT:
		var renderer = _get_renderer()
		if renderer: renderer.set_castle_pos(pos)

# 开局同步包：初始资源、人口和主城位置；客户端收齐后再确认，服务器才解除暂停。
@rpc("authority", "call_remote", "reliable")
func notify_initial_state(resources: Dictionary, population: Dictionary, castle_pos: Vector3):
	if mode != Mode.CLIENT:
		return
	var renderer = _get_renderer()
	if renderer and renderer.has_method("apply_initial_state"):
		renderer.apply_initial_state(resources, population, castle_pos)
	initial_state_received = true
	client_initial_ready.rpc_id(1)

@rpc("authority", "call_remote", "reliable")
func notify_battle_started():
	if mode == Mode.CLIENT:
		hide_battle_loading()
@rpc("any_peer", "call_remote", "reliable")
func ping_server(client_time: int):
	pong_client.rpc_id(multiplayer.get_remote_sender_id(), client_time)

@rpc("authority", "call_remote", "reliable")
func pong_client(client_time: int):
	var hud = get_tree().get_first_node_in_group("client_hud")
	if hud: hud._ping_rtt = Time.get_ticks_msec() - client_time


@rpc("any_peer", "call_remote", "reliable")
func send_nation_choice(nation: int):
	if mode == Mode.SERVER:
		var peer_id = multiplayer.get_remote_sender_id()
		if peer_id == 0: peer_id = 1  # 房主本地调用 → 映射为 peer_id=1
		pending_nations[peer_id] = nation  # 始终缓存（场景可能尚未加载）
		var battle = _get_battle()
		if battle: battle.assign_nation(peer_id, nation)

# ---------- 联机大厅席位 RPC ----------
@rpc("authority", "call_remote", "reliable")
func _client_sync_lobby_seats(seats: Dictionary, difficulties: Dictionary = {}):
	if mode != Mode.CLIENT:
		return
	lobby_seats = seats.duplicate(true)
	lobby_seat_difficulty = difficulties.duplicate(true)
	lobby_seats_synced = true
	_sync_lobby_ai_counts()
	refresh_mode_from_lobby()
	lobby_seats_changed.emit()

@rpc("any_peer", "call_remote", "reliable")
func request_lobby_seat(team: int, index: int):
	if mode != Mode.SERVER:
		return
	var peer_id := multiplayer.get_remote_sender_id()
	if peer_id == 0:
		peer_id = 1
	take_lobby_seat(peer_id, team, index)

@rpc("any_peer", "call_remote", "reliable")
func request_lobby_sync():
	if mode != Mode.SERVER:
		return
	var peer_id := multiplayer.get_remote_sender_id()
	if peer_id <= 0:
		return
	_client_sync_lobby_seats.rpc_id(peer_id, lobby_seats.duplicate(true), lobby_seat_difficulty.duplicate(true))

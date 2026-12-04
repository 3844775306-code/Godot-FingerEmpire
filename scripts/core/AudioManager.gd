# AudioManager.gd — 全局音频管理 (Autoload)
extends Node

const SFX_POOL_SIZE = 20
const ALERT_COOLDOWN_MS: int = 15000

var _music_player: AudioStreamPlayer
var _sfx_pool: Array[AudioStreamPlayer] = []
var _sfx_index: int = 0
var _last_alert_msec: int = -ALERT_COOLDOWN_MS
	# Network audio sync
var _cooldowns: Dictionary = {}  # per-key frame cooldown
var _sfx_cache: Dictionary = {}   # key -> AudioStream，避免每次播放都做 exists/load
var _music_volume: float = 0.7
var _sfx_volume: float = 0.8
var _current_music: String = ""
var _music_tween: Tween
var _ui_last_msec: Dictionary = {}   # UI 音效按毫秒限流（不同音效各自独立）
var _ui_sfx_players: Array[AudioStreamPlayer] = []
# UI 音效不跟战斗音效抢同一条 5 帧限流：点按钮和远处射箭互不影响。
const UI_POOL_SIZE = 4

# 音效路径映射
const SFX = {
	arrow_shoot   = "res://resources/audio/sound/arrow-shoot.wav",
	arrow_hit     = "res://resources/audio/sound/arrow_damage.wav",
	sword_swing   = "res://resources/audio/sound/basic-melee-swing.wav",
	heavy_swing   = "res://resources/audio/sound/strong-melee-swing.wav",
	sword_hit     = "res://resources/audio/sound/sword-hit.wav",
	cannon_fire   = "res://resources/audio/sound/cannon-fire.wav",
	cannon_hit    = "res://resources/audio/sound/cannon-on-hit.wav",
	treb_fire     = "res://resources/audio/sound/trebuchet_fire.wav",
	treb_hit      = "res://resources/audio/sound/trebuchet_hit.wav",
	unit_die      = "res://resources/audio/sound/die.wav",
	build_place   = "res://resources/audio/sound/place_build.wav",
	build_loop    = "res://resources/audio/sound/build-loop.wav",
	build_done    = "res://resources/audio/sound/build-finish.wav",
	produce       = "res://resources/audio/sound/build-finish.wav",
	upgrade_done  = "res://resources/audio/sound/upgrade-finish.wav",
	walk          = "res://resources/audio/sound/walk.wav",
	water_step    = "res://resources/audio/sound/step-into-water-puddle-wade.wav",
	swim          = "res://resources/audio/sound/swim.mp3",
	sail          = "res://resources/audio/sound/sail.mp3",
	ui_click      = "res://resources/audio/sound/ui_click.wav",
	alert         = "res://resources/audio/sound/alert.wav",
	building_collapse = "res://resources/audio/sound/building-collapse.wav",
	gather        = "res://resources/audio/sound/walk.wav",  # placeholder
	# —— 补充音效（tools/gen_sfx.py 程序化生成）——
	ui_hover      = "res://resources/audio/sound/ui_hover.wav",
	ui_deny       = "res://resources/audio/sound/ui_deny.wav",
	ui_notify     = "res://resources/audio/sound/ui_notify.wav",
	research_done = "res://resources/audio/sound/research_done.wav",
	age_up        = "res://resources/audio/sound/age_up.wav",
	chop_wood     = "res://resources/audio/sound/chop_wood.wav",
	mine_stone    = "res://resources/audio/sound/mine_stone.wav",
	gather_food   = "res://resources/audio/sound/gather_food.wav",
	coin          = "res://resources/audio/sound/coin.wav",
	unit_select   = "res://resources/audio/sound/unit_select.wav",
	# 兵种差异化应答 / 攻城上弦 / 面板开合
	unit_select_archer   = "res://resources/audio/sound/unit_select_archer.wav",
	unit_select_cavalry  = "res://resources/audio/sound/unit_select_cavalry.wav",
	unit_select_worker   = "res://resources/audio/sound/unit_select_worker.wav",
	unit_select_siege    = "res://resources/audio/sound/unit_select_siege.wav",
	unit_select_building = "res://resources/audio/sound/unit_select_building.wav",
	siege_windup  = "res://resources/audio/sound/siege_windup.wav",
	panel_open    = "res://resources/audio/sound/panel_open.wav",
	panel_close   = "res://resources/audio/sound/panel_close.wav",
}
const MUSIC = {
	menu    = "res://resources/audio/music/menu-music.wav",
	battle  = "res://resources/audio/music/epic_battle_music_1.mp3",
	victory = "res://resources/audio/music/victory-fanfare-8-bit-thunder-4.wav",
	defeat  = "res://resources/audio/music/defeat.wav",
}

# 逐个音效的响度配平（线性倍数）。战场音效原来按同一个音量基准播放，
# 弓箭手海一多，"walk" 和 "build_loop" 这类循环声会把战斗音盖掉。
const SFX_TRIM := {
	walk = 0.55,
	water_step = 0.7,
	swim = 0.65,
	sail = 0.6,
	build_loop = 0.55,
	build_done = 0.9,
	produce = 0.75,
	ui_click = 0.75,
	ui_hover = 0.35,
	ui_deny = 0.7,
	ui_notify = 0.75,
	alert = 0.72,
	gather = 0.6,
	chop_wood = 0.75,
	mine_stone = 0.75,
	gather_food = 0.7,
	coin = 0.55,
	unit_select = 0.45,
	unit_select_archer = 0.40,
	unit_select_cavalry = 0.42,
	unit_select_worker = 0.34,
	unit_select_siege = 0.44,
	unit_select_building = 0.38,
	siege_windup = 0.55,
	panel_open = 0.60,
	panel_close = 0.58,
	research_done = 0.85,
	age_up = 0.9,
	sword_hit = 0.9,
	cannon_hit = 0.92,
	treb_hit = 0.9,
}

# 这些音效每次播放时音高随机抖动，避免同一段采样连播变成机关枪
const PITCH_JITTER := {
	"sword_swing": 0.07, "heavy_swing": 0.06, "sword_hit": 0.06,
	"arrow_shoot": 0.05, "arrow_hit": 0.07, "cannon_fire": 0.05,
	"cannon_hit": 0.06, "treb_fire": 0.04, "treb_hit": 0.05,
	"unit_die": 0.09, "build_place": 0.04, "gathering": 0.08,
	"chop_wood": 0.08, "mine_stone": 0.09, "gather_food": 0.07,
	"unit_select": 0.05, "ui_click": 0.03,
}

# UI 音效的毫秒级限流：框选单位、拖过一排按钮时不会变成连发
const UI_COOLDOWN_MS := {
	ui_click = 70, ui_hover = 90, ui_deny = 260,
	ui_notify = 500, unit_select = 150, coin = 160, research_done = 800, age_up = 1200,
	unit_select_archer = 150, unit_select_cavalry = 150, unit_select_worker = 150,
	unit_select_siege = 150, unit_select_building = 150,
	panel_open = 200, panel_close = 200, siege_windup = 600,
}

func _ready():
	process_mode = Node.PROCESS_MODE_ALWAYS
	_ensure_pools()
	# 全局按钮音：任何 BaseButton 进树时自动挂钩，
	# 这样新增/动态创建的按钮不用逐个手写 AudioManager.play_sfx("ui_click")。
	get_tree().node_added.connect(_bind_button_sound)

# 音源池惰性初始化：即使某些代码在 Autoload 的 _ready 之前就调用了播放接口，
# 也能正常出声，而不是在空数组上索引越界。
func _ensure_pools() -> void:
	if _music_player == null:
		_music_player = AudioStreamPlayer.new()
		_music_player.bus = "Music" if AudioServer.get_bus_index("Music") != -1 else "Master"
		add_child(_music_player)
		_music_player.finished.connect(_on_music_finished)
	if _sfx_pool.is_empty():
		for i in SFX_POOL_SIZE:
			var p = AudioStreamPlayer.new()
			p.bus = "SFX" if AudioServer.get_bus_index("SFX") != -1 else "Master"
			add_child(p)
			_sfx_pool.append(p)
	if _ui_sfx_players.is_empty():
		for i in UI_POOL_SIZE:
			var up = AudioStreamPlayer.new()
			up.bus = "SFX" if AudioServer.get_bus_index("SFX") != -1 else "Master"
			add_child(up)
			_ui_sfx_players.append(up)

func _bind_button_sound(node) -> void:
	if not (node is BaseButton) or node.has_meta("audio_bound"):
		return
	node.set_meta("audio_bound", true)
	node.pressed.connect(_on_ui_button_pressed, CONNECT_DEFERRED)
	node.mouse_entered.connect(_on_ui_button_hovered)

func _on_ui_button_pressed() -> void:
	play_ui("ui_click")

func _on_ui_button_hovered() -> void:
	# 悬停只在 PC 上有意义，移动端触屏靠 pressed 就够
	if DisplayServer.is_touchscreen_available():
		return
	play_ui("ui_hover")

func play_music(key: String):
	_ensure_pools()
	if key == _current_music: return
	var path: String = MUSIC.get(key, "")
	if path == "": return
	var stream = load(path)
	if not stream: return
	_current_music = key
	if _music_tween and _music_tween.is_valid():
		_music_tween.kill()
	if _music_player.playing:
		# 交叉淡出：旧曲 0.3 秒退到静音再换曲，避免硬切爆音
		_music_tween = create_tween()
		_music_tween.tween_property(_music_player, "volume_db", -40.0, 0.3)
		_music_tween.tween_callback(_swap_music_stream.bind(stream))
	else:
		_swap_music_stream(stream)

func _swap_music_stream(stream: AudioStream) -> void:
	_music_player.stream = stream
	_music_player.volume_db = -40.0
	_music_player.play()
	if _music_tween and _music_tween.is_valid():
		_music_tween.kill()
	_music_tween = create_tween()
	_music_tween.tween_property(_music_player, "volume_db", _music_db(), 0.5)

func _music_db() -> float:
	return linear_to_db(maxf(_music_volume, 0.001))

func _on_music_finished() -> void:
	# 循环播放：曲子播完继续下一遍（当前曲目被清空时不再续播）
	if _current_music != "" and _music_player.stream != null:
		_music_player.play()

func stop_music(fade: float = 0.3):
	_ensure_pools()
	_current_music = ""
	if _music_tween and _music_tween.is_valid():
		_music_tween.kill()
	if not _music_player.playing:
		return
	_music_tween = create_tween()
	_music_tween.tween_property(_music_player, "volume_db", -40.0, fade)
	_music_tween.tween_callback(_music_player.stop)

func play_sfx(key: String, volume_scale: float = 1.0):
	_ensure_pools()
	var frame = Engine.get_process_frames()
	if _cooldowns.get(key, -99) + 5 > frame: return  # 5-frame cooldown
	_cooldowns[key] = frame
	var stream = _get_sfx_stream(key)
	if stream == null: return
	var p = _sfx_pool[_sfx_index]
	_sfx_index = (_sfx_index + 1) % SFX_POOL_SIZE
	p.stream = stream
	var vol := _sfx_volume * clampf(volume_scale, 0.0, 1.0) * float(SFX_TRIM.get(key, 1.0))
	p.volume_db = linear_to_db(maxf(vol, 0.001))
	p.pitch_scale = 1.0 + _jitter(key)
	p.play()

# 战事警报单独限流：15 秒内最多播放一次。
# 单机、联机主机和联机客户端都走这里，避免建筑/单位连续受击时警报声刷屏。
func play_alert() -> bool:
	var now := Time.get_ticks_msec()
	if now - _last_alert_msec < ALERT_COOLDOWN_MS:
		return false
	_last_alert_msec = now
	play_sfx("alert", 0.72)
	return true

# UI 音效统一入口：按毫秒限流，走独立的 UI 音源池。
# 使用 key 如 "ui_click" / "ui_hover" / "ui_deny" / "ui_notify" / "unit_select" / "coin"。
func play_ui(key: String, volume_scale: float = 1.0) -> bool:
	_ensure_pools()
	var now := Time.get_ticks_msec()
	var cd: int = int(UI_COOLDOWN_MS.get(key, 120))
	if now - int(_ui_last_msec.get(key, -99999)) < cd:
		return false
	_ui_last_msec[key] = now
	var stream := _get_sfx_stream(key)
	if stream == null:
		return false
	# 轮转取一条空闲音源，UI 音效不会互相掐断
	var p: AudioStreamPlayer = null
	for player in _ui_sfx_players:
		if not player.playing:
			p = player
			break
	if p == null:
		p = _ui_sfx_players[0]
	p.stream = stream
	var vol := _sfx_volume * clampf(volume_scale, 0.0, 1.0) * float(SFX_TRIM.get(key, 1.0))
	p.volume_db = linear_to_db(maxf(vol, 0.001))
	p.pitch_scale = 1.0 + _jitter(key)
	p.play()
	return true

# 玩家操作被拒绝（资源不足、位置不合法、人口满等）时的统一短提示。
# 比 alert 战报音克制得多，不会和真正的「基地被攻击」抢注意力。
func play_deny() -> void:
	play_ui("ui_deny")

func play_notify() -> void:
	play_ui("ui_notify")

# 面板开合：open=true 上扬气流声，false 下行收束。UI 面板统一走这里。
func play_panel(open: bool) -> void:
	play_ui("panel_open" if open else "panel_close")

func _jitter(key: String) -> float:
	var amt: float = float(PITCH_JITTER.get(key, 0.0))
	if amt <= 0.0:
		return 0.0
	return randf_range(-amt, amt)

# 音效资源按 key 懒缓存。后期混战时 play_sfx_3d 每秒会被调用很多次，
# 每次都 ResourceLoader.exists + load 会造成不必要的资源系统开销。
func _get_sfx_stream(key: String) -> AudioStream:
	if _sfx_cache.has(key):
		return _sfx_cache[key]
	var path: String = SFX.get(key, "")
	if path == "" or not ResourceLoader.exists(path):
		_sfx_cache[key] = null
		return null
	var stream = load(path) as AudioStream
	_sfx_cache[key] = stream
	return stream

func play_sfx_quiet(key: String):
	_ensure_pools()
	var stream = _get_sfx_stream(key)
	if stream == null: return
	var p = _sfx_pool[_sfx_index]
	_sfx_index = (_sfx_index + 1) % SFX_POOL_SIZE
	p.stream = stream
	p.volume_db = linear_to_db(maxf(_sfx_volume * 0.3 * float(SFX_TRIM.get(key, 1.0)), 0.001))
	p.pitch_scale = 1.0 + _jitter(key)
	p.play()

func play_sfx_3d(key: String, pos: Vector3, cam_pos: Vector3, pitch_scale: float = 1.0):
	_ensure_pools()
	var frame = Engine.get_process_frames()
	if _cooldowns.get(key, -99) + 10 > frame: return  # 10-frame cooldown
	_cooldowns[key] = frame
	# 距离衰减
	var dist = cam_pos.distance_to(pos)
	if dist > 50: return
	var path = SFX.get(key, "")
	if path == "": return
	var stream = _get_sfx_stream(key)
	if stream == null: return
	var p = _sfx_pool[_sfx_index]
	_sfx_index = (_sfx_index + 1) % SFX_POOL_SIZE
	p.stream = stream
	var vol = _sfx_volume * clamp(1.0 - dist / 50.0, 0.1, 1.0) * float(SFX_TRIM.get(key, 1.0))
	p.volume_db = linear_to_db(maxf(vol, 0.001))
	# 调用方显式指定音高（如死亡时的变调）时保留，否则加一点随机抖动
	var final_pitch: float = pitch_scale
	if is_equal_approx(pitch_scale, 1.0):
		final_pitch = 1.0 + _jitter(key)
	p.pitch_scale = clampf(final_pitch, 0.5, 2.0)
	p.play()
		# Queue for network clients

func set_music_volume(v: float):
	_music_volume = clamp(v, 0, 1)
	if _music_player:
		if _music_tween and _music_tween.is_valid():
			_music_tween.kill()
		_music_player.volume_db = _music_db()

func set_sfx_volume(v: float):
	_sfx_volume = clamp(v, 0, 1)

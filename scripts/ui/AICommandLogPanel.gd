class_name AICommandLogPanel
extends PanelContainer

# 对局内 AI 指令记录面板：按 Q 显示/隐藏，记录 AI 已成功下发的
# 生产 / 建造 / 升级指令，以及对应的游戏时间。

var _bm: Node = null
var _rows: VBoxContainer = null
var _scroll: ScrollContainer = null
var _count_label: Label = null
var _timer: float = 0.0
var _last_count: int = -1
var _last_bm: Node = null
var _fail_box: VBoxContainer = null
var _fail_title: Label = null
var _fail_rows: VBoxContainer = null
var _fail_timer: float = 3.0

func _init() -> void:
	name = "AICommandLogPanel"
	visible = false
	custom_minimum_size = Vector2(500, 420)
	mouse_filter = Control.MOUSE_FILTER_STOP
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.025, 0.04, 0.075, 0.96)
	style.set_corner_radius_all(10)
	style.set_border_width_all(2)
	style.border_color = Color(0.82, 0.62, 0.26, 0.85)
	style.shadow_color = Color(0, 0, 0, 0.55)
	style.shadow_size = 16
	add_theme_stylebox_override("panel", style)

	var root := VBoxContainer.new()
	root.add_theme_constant_override("separation", 6)
	add_child(root)

	var head := HBoxContainer.new()
	head.add_theme_constant_override("separation", 8)
	root.add_child(head)
	var title := Label.new()
	title.text = "📜 AI 指令记录"
	title.add_theme_font_size_override("font_size", 20)
	title.add_theme_color_override("font_color", Color(1.0, 0.84, 0.46))
	head.add_child(title)
	_count_label = Label.new()
	_count_label.text = "0 条"
	_count_label.add_theme_font_size_override("font_size", 14)
	_count_label.add_theme_color_override("font_color", Color(0.72, 0.75, 0.82))
	head.add_child(_count_label)
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	head.add_child(spacer)
	var close_btn := Button.new()
	close_btn.text = "×"
	close_btn.custom_minimum_size = Vector2(30, 28)
	close_btn.add_theme_font_size_override("font_size", 18)
	UITheme.apply_muted_button(close_btn, 16)
	close_btn.pressed.connect(func(): visible = false)
	head.add_child(close_btn)

	var hint := Label.new()
	hint.text = "成功指令时间线 · 连续3秒无成功时显示近5条失败，资源不足优先；已过滤未解锁/无队列失败 · Q 关闭"
	hint.add_theme_font_size_override("font_size", 13)
	hint.add_theme_color_override("font_color", Color(0.68, 0.70, 0.78))
	root.add_child(hint)

	var sep := HSeparator.new()
	sep.add_theme_color_override("color", Color(0.82, 0.62, 0.26, 0.28))
	root.add_child(sep)

	# 失败指令区：仅在连续 3 秒无成功指令时出现，每 3 秒刷新最近 5 条。
	_fail_box = VBoxContainer.new()
	_fail_box.add_theme_constant_override("separation", 2)
	_fail_box.visible = false
	root.add_child(_fail_box)
	_fail_title = Label.new()
	_fail_title.text = "⚠ 最近未成功指令（资源不足优先）"
	_fail_title.add_theme_font_size_override("font_size", 14)
	_fail_title.add_theme_color_override("font_color", Color(1.0, 0.58, 0.42))
	_fail_box.add_child(_fail_title)
	_fail_rows = VBoxContainer.new()
	_fail_rows.add_theme_constant_override("separation", 1)
	_fail_box.add_child(_fail_rows)
	var fail_sep := HSeparator.new()
	fail_sep.add_theme_color_override("color", Color(0.82, 0.42, 0.30, 0.25))
	_fail_box.add_child(fail_sep)

	_scroll = ScrollContainer.new()
	_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	root.add_child(_scroll)
	_rows = VBoxContainer.new()
	_rows.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_rows.add_theme_constant_override("separation", 2)
	_scroll.add_child(_rows)

func setup(bm: Node) -> void:
	_bm = bm
	refresh(true)

func toggle() -> void:
	visible = not visible
	if visible:
		refresh(true)
	else:
		_timer = 0.0

func _process(delta: float) -> void:
	if not visible:
		return
	_fail_timer -= delta
	if _fail_timer <= 0.0:
		_fail_timer = 3.0
		_refresh_failures()
	_timer -= delta
	if _timer > 0.0:
		return
	_timer = 0.35
	refresh(false)

func _refresh_failures() -> void:
	if _fail_box == null or _fail_rows == null:
		return
	if _bm == null or not is_instance_valid(_bm) or not _bm.has_method("get_ai_failed_commands"):
		_fail_box.visible = false
		return
	var gt: float = float(_bm.get("game_time")) if _bm.get("game_time") != null else 0.0
	var last_ok: float = float(_bm.get_last_ai_command_time()) \
			if _bm.has_method("get_last_ai_command_time") else 0.0
	if gt - last_ok < 3.0:
		_fail_box.visible = false
		return
	_fail_box.visible = true
	for child in _fail_rows.get_children():
		child.queue_free()
	var fails: Array = _bm.get_ai_failed_commands()
	var resource_fails: Array = []
	var other_fails: Array = []
	for i in range(fails.size() - 1, -1, -1):
		var e: Dictionary = fails[i]
		if float(e.get("time", 0.0)) < last_ok:
			continue
		# 未解锁、没有生产队列属于“还没到时候”，不是经济异常，面板不展示。
		if _is_ignored_failure(e):
			continue
		if _is_resource_failure(e):
			resource_fails.append(e)
		else:
			other_fails.append(e)
	# 资源不足造成的失败优先展示；不足 5 条时再用其它失败补满。
	var chosen: Array = []
	for e in resource_fails:
		if chosen.size() >= 5:
			break
		chosen.append(e)
	for e in other_fails:
		if chosen.size() >= 5:
			break
		chosen.append(e)
	for e in chosen:
		_add_fail_row(e)
	if chosen.is_empty():
		var l := Label.new()
		l.text = "3秒内无成功指令，暂无失败记录"
		l.add_theme_font_size_override("font_size", 12)
		l.add_theme_color_override("font_color", Color(0.62, 0.56, 0.55))
		_fail_rows.add_child(l)

func _is_resource_failure(e: Dictionary) -> bool:
	var reason := String(e.get("reason", ""))
	return reason.contains("资源") or reason.contains("食物") or reason.contains("木材") \
			or reason.contains("石料") or reason.contains("金")

func _is_ignored_failure(e: Dictionary) -> bool:
	var reason := String(e.get("reason", ""))
	return reason.contains("未解锁") or reason.contains("解锁") \
			or reason.contains("生产队列") or reason.contains("no_queue")

func _add_fail_row(e: Dictionary) -> void:
	var t: float = float(e.get("time", 0.0))
	var mm: int = int(t) / 60
	var ss: int = int(t) % 60
	var peer: int = int(e.get("peer", -1))
	var who := "AI" if peer < 0 else "P%d" % peer
	var is_resource := _is_resource_failure(e)
	var l := Label.new()
	l.text = "%02d:%02d %s【%s】%s ✖ %s" % [mm, ss, who,
		String(e.get("kind", "")), String(e.get("label", "")), String(e.get("reason", ""))]
	if is_resource:
		l.text = "⚠ " + l.text
	l.add_theme_font_size_override("font_size", 12)
	l.add_theme_color_override("font_color", Color(1.0, 0.62, 0.50) if not is_resource else Color(1.0, 0.42, 0.30))
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_fail_rows.add_child(l)

func refresh(force: bool = false) -> void:
	if _rows == null:
		return
	if _bm == null or not is_instance_valid(_bm) or not _bm.has_method("get_ai_command_log"):
		if _last_bm != null or force:
			_clear_rows()
			_add_empty("本局暂无 AI 指令记录")
			_last_bm = null
		return
	_last_bm = _bm
	var entries: Array = _bm.get_ai_command_log()
	if not force and entries.size() == _last_count:
		return
	_last_count = entries.size()
	_clear_rows()
	if entries.is_empty():
		_add_empty("等待 AI 下发第一条指令…")
		if _count_label != null:
			_count_label.text = "0 条"
		return
	if _count_label != null:
		_count_label.text = "%d 条" % entries.size()
	# 最多显示最近 120 条，避免面板节点过多。
	var start: int = maxi(0, entries.size() - 120)
	for i in range(start, entries.size()):
		var e: Dictionary = entries[i]
		_add_row(e)
	await get_tree().process_frame
	if _scroll != null:
		_scroll.scroll_vertical = int(_scroll.get_v_scroll_bar().max_value)

func _clear_rows() -> void:
	for child in _rows.get_children():
		child.queue_free()

func _add_empty(text: String) -> void:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", 14)
	l.add_theme_color_override("font_color", Color(0.60, 0.64, 0.72))
	_rows.add_child(l)

func _add_row(e: Dictionary) -> void:
	var kind: String = String(e.get("kind", ""))
	var color := Color(0.92, 0.88, 0.76)
	match kind:
		"生产": color = Color(1.0, 0.80, 0.42)
		"建造": color = Color(0.62, 0.82, 1.0)
		"升级": color = Color(0.60, 1.0, 0.70)
	var t: float = float(e.get("time", 0.0))
	var mm: int = int(t) / 60
	var ss: int = int(t) % 60
	var peer: int = int(e.get("peer", -1))
	var who := "AI" if peer < 0 else "P%d" % peer
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	var tl := Label.new()
	tl.text = "%02d:%02d" % [mm, ss]
	tl.custom_minimum_size = Vector2(48, 0)
	tl.add_theme_font_size_override("font_size", 14)
	tl.add_theme_color_override("font_color", Color(0.64, 0.68, 0.76))
	row.add_child(tl)
	var wl := Label.new()
	wl.text = who
	wl.custom_minimum_size = Vector2(36, 0)
	wl.add_theme_font_size_override("font_size", 14)
	wl.add_theme_color_override("font_color", Color(0.64, 0.68, 0.76))
	row.add_child(wl)
	var kl := Label.new()
	kl.text = "【%s】" % kind
	kl.custom_minimum_size = Vector2(58, 0)
	kl.add_theme_font_size_override("font_size", 14)
	kl.add_theme_color_override("font_color", color)
	row.add_child(kl)
	var ll := Label.new()
	ll.text = String(e.get("label", ""))
	ll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	ll.add_theme_font_size_override("font_size", 15)
	ll.add_theme_color_override("font_color", color)
	row.add_child(ll)
	_rows.add_child(row)

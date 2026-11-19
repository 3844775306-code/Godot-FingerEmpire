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
var _last_sig: String = ""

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
	hint.text = "AI 决策表：全部建筑 · 上一次指令成功时间或失败原因 · 悬浮格子查看完整内容 · Q 关闭"
	hint.add_theme_font_size_override("font_size", 13)
	hint.add_theme_color_override("font_color", Color(0.68, 0.70, 0.78))
	root.add_child(hint)

	var sep := HSeparator.new()
	sep.add_theme_color_override("color", Color(0.82, 0.62, 0.26, 0.28))
	root.add_child(sep)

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
	_timer -= delta
	if _timer > 0.0:
		return
	_timer = 0.35
	refresh(false)

func refresh(force: bool = false) -> void:
	if _rows == null:
		return
	var ai: Node = _find_ai()
	if ai == null:
		if force or _last_bm != _bm:
			_clear_rows()
			_add_empty("等待 AI 控制器…")
		_last_bm = _bm
		return
	var table: Dictionary = ai.get_command_table()
	var sig: String = str(table)
	if not force and sig == _last_sig:
		return
	_last_sig = sig
	_last_bm = _bm
	_clear_rows()
	var peer: int = int(table.get("peer", -1))
	if _count_label != null:
		_count_label.text = "AI" if peer < 0 else "P%d" % peer
	var max_prod: int = maxi(1, int(table.get("max_production", 1)))
	var headers: Array = ["建筑指令", "建造", "升级"]
	for i in range(max_prod):
		headers.append("生产%d" % (i + 1))
	var grid := GridContainer.new()
	grid.columns = 3 + max_prod
	grid.add_theme_constant_override("h_separation", 2)
	grid.add_theme_constant_override("v_separation", 2)
	grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_rows.add_child(grid)
	for h in headers:
		var hl := Label.new()
		hl.text = h
		hl.custom_minimum_size = Vector2(92, 0) if h != "建筑指令" else Vector2(104, 0)
		hl.add_theme_font_size_override("font_size", 12)
		hl.add_theme_color_override("font_color", Color(1.0, 0.84, 0.50))
		hl.add_theme_stylebox_override("normal", _cell_style(Color(0.10, 0.14, 0.22, 0.95), Color(0.7, 0.55, 0.25, 0.4)))
		hl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		grid.add_child(hl)
	for row in table.get("rows", []):
		_add_table_cell(grid, String(row.get("name", "")), true)
		_add_table_cell(grid, String(row.get("build", "")), false)
		_add_table_cell(grid, String(row.get("upgrade", "")), false)
		var prods: Array = row.get("produce", [])
		for i in range(max_prod):
			_add_table_cell(grid, String(prods[i]) if i < prods.size() else "—", false)
	await get_tree().process_frame
	if _scroll != null:
		_scroll.scroll_vertical = 0

func _find_ai() -> Node:
	if _bm == null or not is_instance_valid(_bm):
		return null
	for child in _bm.get_children():
		if child.has_method("get_command_table"):
			return child
	return null

func _cell_style(bg: Color, border: Color) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = bg
	s.border_color = border
	s.set_border_width_all(1)
	s.set_corner_radius_all(3)
	s.content_margin_left = 3
	s.content_margin_right = 3
	s.content_margin_top = 2
	s.content_margin_bottom = 2
	return s

func _add_table_cell(grid: GridContainer, text: String, is_header: bool) -> void:
	var l := Label.new()
	l.text = text
	l.custom_minimum_size = Vector2(104 if is_header else 92, 24)
	l.add_theme_font_size_override("font_size", 12 if not is_header else 13)
	var col := Color(0.88, 0.86, 0.78)
	if text.contains("资源") or text.contains("不足"):
		col = Color(1.0, 0.48, 0.36)
	elif text.contains("未解锁") or text.contains("未调用"):
		col = Color(0.58, 0.62, 0.70)
	elif text.contains("已达上限") or text.contains("已建造") or text.contains("已满级"):
		col = Color(0.55, 0.88, 0.58)
	elif text.contains("正在") or text.contains("中"):
		col = Color(1.0, 0.78, 0.38)
	l.add_theme_color_override("font_color", col)
	l.add_theme_stylebox_override("normal", _cell_style(
		Color(0.06, 0.09, 0.15, 0.96) if not is_header else Color(0.10, 0.14, 0.22, 0.96),
		Color(0.55, 0.48, 0.30, 0.28)))
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	l.clip_text = true
	l.tooltip_text = text
	l.mouse_filter = Control.MOUSE_FILTER_PASS
	grid.add_child(l)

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


# 主菜单「王座大厅」背景：纯 UI 绘制的皇家蓝丝绒、金色圣光、垂幔和地砖透视线。
extends Control

const GOLD := Color(0.84, 0.69, 0.32)
const BLUE := Color(0.12, 0.28, 0.60)

var _time: float = 0.0

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE

func _process(delta: float) -> void:
	_time += delta
	queue_redraw()

func _draw() -> void:
	var w := size.x
	var h := size.y
	if w <= 1.0 or h <= 1.0:
		return

	# 纵向丝绒渐变
	for i in range(32):
		var t := float(i) / 31.0
		var c := Color(0.018, 0.030, 0.075).lerp(Color(0.045, 0.080, 0.155), t)
		draw_rect(Rect2(0, h * t, w, h / 31.0 + 2.0), c)
	var cx := w * 0.5
	var cy := h * 0.43
	for i in range(7):
		draw_circle(Vector2(cx, cy), 150.0 + i * 120.0, Color(GOLD, 0.012))

	# 两侧垂幔
	for side in range(2):
		var x := 0.0 if side == 0 else w
		for i in range(5):
			var offset := (i + 1) * 42.0
			var color := Color(0.07, 0.11, 0.20, 0.24 - i * 0.025)
			var pts := PackedVector2Array()
			for k in range(12):
				var t := float(k) / 11.0
				var px := x - offset * (1.0 - t) if side == 0 else x + offset * (1.0 - t)
				px += sin(t * 5.0 + i + _time * 0.35) * 14.0
				pts.append(Vector2(px, h * t))
			draw_polyline(pts, color, 16.0, true)

	# 地面透视线
	for i in range(7):
		var t := float(i) / 6.0
		var x_bottom := w * (0.08 + t * 0.84)
		draw_line(Vector2(cx, h * 0.72), Vector2(x_bottom, h), Color(GOLD, 0.035), 2.0)
	for i in range(5):
		var y := h * (0.76 + i * 0.055)
		draw_line(Vector2(0, y), Vector2(w, y), Color(GOLD, 0.028), 1.0)

	# 顶部圣光
	for i in range(5):
		var pts := PackedVector2Array([
			Vector2(cx - 22 - i * 8, 0),
			Vector2(cx + 22 + i * 8, 0),
			Vector2(cx + 120 + i * 60, h * 0.58),
			Vector2(cx - 120 - i * 60, h * 0.58),
		])
		draw_colored_polygon(pts, Color(GOLD, 0.018))

	# 金色细脚线
	draw_line(Vector2(w * 0.04, h * 0.94), Vector2(w * 0.96, h * 0.94), Color(GOLD, 0.14), 1.0)

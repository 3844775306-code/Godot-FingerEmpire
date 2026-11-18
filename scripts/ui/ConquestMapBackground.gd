# 主菜单「征服地图」背景：纯 UI 绘制的抽象帝国疆域图，不依赖全屏战场截图。
# 深蓝底 + 金色等高线 + 河流 + 连接城池的行军路线，节点位置按 0~1 屏幕比例传入。
extends Control

const GOLD := Color(0.82, 0.68, 0.32)
const BLUE := Color(0.22, 0.55, 0.95)
const RIVER := Color(0.20, 0.62, 0.78)

var node_points: Array[Vector2] = []
var _time: float = 0.0
var _contours: Array[PackedVector2Array] = []

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	_build_contours()

func _process(delta: float) -> void:
	_time += delta
	queue_redraw()

func _build_contours() -> void:
	# 几组不规则同心等高线，模拟古地图山脊。
	for ring in range(9):
		var pts := PackedVector2Array()
		var radius := 0.10 + ring * 0.055
		for i in range(48):
			var a := TAU * float(i) / 47.0
			var wobble := sin(a * 3.0 + ring * 0.7) * 0.018 + sin(a * 7.0 - ring) * 0.008
			pts.append(Vector2(0.44 + cos(a) * (radius + wobble), 0.43 + sin(a) * (radius * 0.72 + wobble)))
		_contours.append(pts)

func _draw() -> void:
	var w := size.x
	var h := size.y
	if w <= 1.0 or h <= 1.0:
		return

	# 深浅两层底色，中部更亮，像被烛光照亮的作战桌。
	for i in range(28):
		var t := float(i) / 27.0
		var c := Color(0.012, 0.025, 0.065).lerp(Color(0.035, 0.065, 0.125), t)
		draw_rect(Rect2(0, h * t, w, h / 27.0 + 2.0), c)
	var center := Vector2(w * 0.47, h * 0.44)
	for i in range(6):
		draw_circle(center, 150.0 + i * 120.0, Color(GOLD, 0.012))

	# 等高线
	for ring in range(_contours.size()):
		var pts := PackedVector2Array()
		for p in _contours[ring]:
			pts.append(Vector2(p.x * w, p.y * h))
		draw_polyline(pts, Color(GOLD, 0.045 + ring * 0.006), 1.5, true)

	# 两条河
	for river in range(2):
		var pts := PackedVector2Array()
		for i in range(28):
			var t := float(i) / 27.0
			var x := w * (0.06 + t * 0.88)
			var y := h * (0.82 - t * 0.52 + sin(t * 7.0 + river * 2.1) * 0.045)
			pts.append(Vector2(x, y))
		draw_polyline(pts, Color(RIVER, 0.13), 3.0, true)

	# 城池之间的金色行军路线
	for i in range(node_points.size()):
		for j in range(i + 1, node_points.size()):
			var a := node_points[i] * Vector2(w, h)
			var b := node_points[j] * Vector2(w, h)
			var mid := (a + b) * 0.5 + Vector2(0, -34)
			var pts := PackedVector2Array()
			for k in range(13):
				var t := float(k) / 12.0
				pts.append(a.lerp(mid, t).lerp(mid.lerp(b, t), t))
			draw_polyline(pts, Color(GOLD, 0.14), 3.0, true)
			var flow := fmod(_time * 0.22 + float(i + j) * 0.17, 1.0)
			var dot := a.lerp(b, flow)
			draw_circle(dot, 4.0 + sin(_time * 3.0 + i) * 1.2, Color(GOLD, 0.55))

	# 城池光环
	for i in range(node_points.size()):
		var p := node_points[i] * Vector2(w, h)
		var pulse := 0.5 + 0.5 * sin(_time * 1.6 + i * 1.7)
		draw_circle(p, 96.0 + pulse * 14.0, Color(GOLD, 0.018))
		draw_arc(p, 74.0 + pulse * 8.0, 0, TAU, 48, Color(GOLD, 0.14 + pulse * 0.10), 2.0, true)
		draw_arc(p, 60.0, 0, TAU, 40, Color(BLUE, 0.10), 1.0, true)

	# 左上角坐标刻度，增强“作战地图”气质。
	for i in range(8):
		var y := h * (0.18 + i * 0.08)
		draw_line(Vector2(26, y), Vector2(42, y), Color(GOLD, 0.18), 1.0)
	for i in range(10):
		var x := w * (0.06 + i * 0.045)
		draw_line(Vector2(x, h - 40), Vector2(x, h - 26), Color(GOLD, 0.12), 1.0)

	# 指北针
	var compass := Vector2(w - 96, h - 96)
	draw_circle(compass, 34, Color(0.02, 0.03, 0.07, 0.55))
	draw_arc(compass, 34, 0, TAU, 40, Color(GOLD, 0.32), 1.5, true)
	draw_line(compass + Vector2(0, 24), compass + Vector2(0, -24), Color(GOLD, 0.55), 2.0)
	draw_line(compass + Vector2(-18, 8), compass + Vector2(0, -24), Color(GOLD, 0.45), 1.5)
	draw_line(compass + Vector2(18, 8), compass + Vector2(0, -24), Color(GOLD, 0.45), 1.5)

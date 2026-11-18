# 王座大厅中央圣徽：缓慢旋转的金色圆环、八芒星、王冠和符文刻度。
extends Control

const GOLD := Color(0.88, 0.72, 0.34)
const BLUE := Color(0.35, 0.65, 1.0)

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
	var c := Vector2(w * 0.5, h * 0.48)
	var r := minf(w, h) * 0.32

	for i in range(6):
		draw_circle(c, r * (0.62 + i * 0.22), Color(GOLD, 0.010))
	draw_circle(c, r * 0.82, Color(0.03, 0.055, 0.12, 0.42))

	# 旋转外环和刻度
	draw_arc(c, r * 1.26, _time * 0.18, _time * 0.18 + TAU * 0.72, 96, Color(GOLD, 0.30), 2.0, true)
	draw_arc(c, r * 1.13, -_time * 0.12, -_time * 0.12 + TAU * 0.62, 80, Color(BLUE, 0.16), 1.5, true)
	for i in range(24):
		var a := TAU * float(i) / 24.0 + _time * 0.06
		var p1 := c + Vector2(cos(a), sin(a)) * r * 1.32
		var p2 := c + Vector2(cos(a), sin(a)) * r * (1.40 if i % 3 == 0 else 1.36)
		draw_line(p1, p2, Color(GOLD, 0.28 if i % 3 == 0 else 0.14), 1.5)

	# 八芒星
	for i in range(8):
		var a := TAU * float(i) / 8.0
		var outer := c + Vector2(cos(a), sin(a)) * r * 1.02
		var left := c + Vector2(cos(a + 0.22), sin(a + 0.22)) * r * 0.46
		var right := c + Vector2(cos(a - 0.22), sin(a - 0.22)) * r * 0.46
		draw_colored_polygon(PackedVector2Array([left, outer, right, c]), Color(GOLD, 0.16))
		draw_line(left, outer, Color(GOLD, 0.35), 1.2)
		draw_line(right, outer, Color(GOLD, 0.25), 1.0)

	# 中央王冠
	var top := c + Vector2(0, -r * 0.52)
	var crown := PackedVector2Array([
		top + Vector2(-r * 0.30, r * 0.16),
		top + Vector2(-r * 0.24, -r * 0.10),
		top + Vector2(-r * 0.10, r * 0.05),
		top + Vector2(0, -r * 0.24),
		top + Vector2(r * 0.10, r * 0.05),
		top + Vector2(r * 0.24, -r * 0.10),
		top + Vector2(r * 0.30, r * 0.16),
		top + Vector2(0, r * 0.48),
	])
	draw_colored_polygon(crown, Color(0.13, 0.09, 0.03, 0.95))
	var outline := crown.duplicate()
	outline.append(crown[0])
	draw_polyline(outline, Color(GOLD, 0.85), 3.0, true)
	for p in [crown[0], crown[3], crown[6]]:
		draw_circle(p, 4.0, Color(GOLD.lightened(0.35), 0.95))
	draw_circle(c + Vector2(0, r * 0.12), 5.0, Color(BLUE.lightened(0.4), 0.8))

	# 中心呼吸光
	var pulse := 0.5 + 0.5 * sin(_time * 1.8)
	draw_circle(c, r * (0.16 + pulse * 0.035), Color(GOLD, 0.06 + pulse * 0.035))
	draw_arc(c, r * 0.90, 0, TAU, 64, Color(GOLD, 0.16 + pulse * 0.10), 1.0, true)

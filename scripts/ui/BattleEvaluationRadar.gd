class_name BattleEvaluationRadar
extends Control

# 结算面板六维雷达：把 BattleEvaluation 的 AI/玩家分项分数画在同一张图上。
# 维度顺序固定，方便跨局比较。

const DIMENSIONS: Array[String] = ["result", "economy", "military", "development", "map", "execution"]
const LABELS: Array[String] = ["结果", "经济", "军事", "发展", "地图", "执行"]
const PALETTE: Array[Color] = [
	Color(1.0, 0.84, 0.38),
	Color(0.32, 0.78, 1.0),
	Color(1.0, 0.42, 0.34),
	Color(0.42, 0.92, 0.58),
]

var evaluation: Dictionary = {}

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

func set_data(ev: Dictionary) -> void:
	evaluation = ev
	queue_redraw()

func _draw() -> void:
	var w := size.x
	var h := size.y
	if w < 120.0 or h < 120.0:
		return
	var center := Vector2(w * 0.5, h * 0.53)
	var radius := minf(w, h) * 0.34
	var parts: Array = evaluation.get("participants", [])

	# 背景同心六边形
	for ring in range(1, 5):
		var rr := radius * float(ring) / 4.0
		var pts := PackedVector2Array()
		for i in range(DIMENSIONS.size()):
			var a := -PI * 0.5 + TAU * float(i) / float(DIMENSIONS.size())
			pts.append(center + Vector2(cos(a), sin(a)) * rr)
		var outline := pts.duplicate()
		outline.append(pts[0])
		draw_polyline(outline, Color(0.35, 0.55, 0.78, 0.22), 1.0, true)

	# 轴线与标签
	var font := get_theme_default_font()
	for i in range(DIMENSIONS.size()):
		var a := -PI * 0.5 + TAU * float(i) / float(DIMENSIONS.size())
		var end := center + Vector2(cos(a), sin(a)) * radius
		draw_line(center, end, Color(0.35, 0.55, 0.78, 0.20), 1.0)
		var lp := center + Vector2(cos(a), sin(a)) * (radius + 34.0)
		var text: String = LABELS[i]
		var text_size := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, 17)
		draw_string(font, lp - text_size * 0.5, text, HORIZONTAL_ALIGNMENT_LEFT, -1, 17,
			Color(0.82, 0.90, 1.0, 0.92))

	# 参与者多边形
	for pi in range(parts.size()):
		var part: Dictionary = parts[pi]
		var scores: Dictionary = part.get("scores", {})
		var color: Color = PALETTE[pi % PALETTE.size()]
		var pts := PackedVector2Array()
		for i in range(DIMENSIONS.size()):
			var a := -PI * 0.5 + TAU * float(i) / float(DIMENSIONS.size())
			var value := clampf(float(scores.get(DIMENSIONS[i], 0.0)) / 100.0, 0.0, 1.0)
			pts.append(center + Vector2(cos(a), sin(a)) * radius * value)
		if pts.size() >= 3:
			draw_colored_polygon(pts, Color(color, 0.16))
			var outline2 := pts.duplicate()
			outline2.append(pts[0])
			draw_polyline(outline2, Color(color, 0.95), 2.5, true)
			for p in pts:
				draw_circle(p, 4.0, color)

	# 中心分数：综合分最高者
	if not parts.is_empty():
		var top: Dictionary = parts[0]
		var title := String(top.get("name", ""))
		var score := int(top.get("overall", 0))
		var font2 := get_theme_default_font()
		var s := "%s  %d" % [title, score]
		var ts := font2.get_string_size(s, HORIZONTAL_ALIGNMENT_LEFT, -1, 22)
		draw_string(font2, center - Vector2(ts.x * 0.5, -radius * 0.28), s,
			HORIZONTAL_ALIGNMENT_LEFT, -1, 22, Color(1.0, 0.88, 0.45, 0.95))


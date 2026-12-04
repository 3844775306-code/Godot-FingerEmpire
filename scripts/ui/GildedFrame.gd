# scripts/ui/GildedFrame.gd
# ============================================================
# 鎏金框 — 给任意面板叠一层「内层象牙细线 + 四角 L 形金饰」
#
# 为什么单独做成一个节点：StyleBoxFlat 只有统一的一个 border_color，
# 画不出双线（外层金 + 内层象牙）。所以把第二层线和角饰交给一个
# 只画线、不挡鼠标、不参与布局的轻量 Control，作为面板子节点挂上去。
#
# 用法（不要在 .tscn 里手摆，直接用代码挂）：
#   UITheme.gild(panel)                       # 默认 7px 内缩、12px 圆角
#   UITheme.gild(panel, 10.0, 6.0, 26.0)       # 自定义 圆角 / 内缩 / 角饰长度
#
# 注意：挂在 PanelContainer 上时，容器会把这个子节点排到内容区，
# 因此实际绘制会比面板边缘内缩一个边框宽度（2px 左右），视觉上更收敛。
# ============================================================

extends Control

## 角饰 L 形的臂长（像素）
@export var corner_len: float = 20.0
## 内层象牙线离面板边缘的距离（像素）
@export var inset: float = 7.0
## 内层线跟随面板的圆角
@export var radius: float = 12.0
## 内层象牙线颜色（低透明度，只做"第二层"的暗示）
@export var line_color: Color = Color(0.831, 0.773, 0.663, 0.30)
## 四角金饰颜色
@export var ornament_color: Color = Color(0.788, 0.659, 0.298, 0.62)
## 四角金饰离面板边缘的距离（默认与内层线对齐，形成"角上的括号"）
@export var ornament_inset: float = 7.0

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	focus_mode = Control.FOCUS_NONE
	resized.connect(queue_redraw)

func _draw() -> void:
	if size.x < 28.0 or size.y < 28.0:
		return

	# ── 内层象牙细线（圆角矩形描边）──
	var inner := Rect2(Vector2(inset, inset), size - Vector2(inset * 2.0, inset * 2.0))
	if inner.size.x > 8.0 and inner.size.y > 8.0:
		var r: float = minf(radius - inset * 0.5, minf(inner.size.x, inner.size.y) * 0.5)
		draw_polyline(_rounded_rect_points(inner, maxf(r, 2.0)), line_color, 1.0, true)

	# ── 四角 L 形金饰 ──
	var o: float = ornament_inset
	var l: float = minf(corner_len, minf(size.x * 0.22, size.y * 0.22))
	var w := _w()
	_draw_l(Vector2(o, o), Vector2(1, 1), l, w)                       # 左上
	_draw_l(Vector2(size.x - o, o), Vector2(-1, 1), l, w)             # 右上
	_draw_l(Vector2(size.x - o, size.y - o), Vector2(-1, -1), l, w)   # 右下
	_draw_l(Vector2(o, size.y - o), Vector2(1, -1), l, w)             # 左下

func _w() -> float:
	return 2.0

## 画一个 L 形角：dir 指向面板内部（x/y 各 ±1）
func _draw_l(origin: Vector2, dir: Vector2, arm: float, width: float) -> void:
	draw_polyline(
		PackedVector2Array([
			origin + Vector2(0, dir.y * arm),
			origin,
			origin + Vector2(dir.x * arm, 0),
		]),
		ornament_color, width, true
	)

## 生成圆角矩形的顶点序列（四角各 5 个采样点，顺序闭合）
func _rounded_rect_points(r: Rect2, rad: float) -> PackedVector2Array:
	var pts := PackedVector2Array()
	var arcs := [
		[Vector2(r.position.x + rad, r.position.y + rad), PI, PI * 1.5],        # 左上
		[Vector2(r.end.x - rad, r.position.y + rad), PI * 1.5, TAU],            # 右上
		[Vector2(r.end.x - rad, r.end.y - rad), 0.0, PI * 0.5],                 # 右下
		[Vector2(r.position.x + rad, r.end.y - rad), PI * 0.5, PI],             # 左下
	]
	for a in arcs:
		var center: Vector2 = a[0]
		var from: float = a[1]
		var to: float = a[2]
		for i in range(5):
			var ang: float = from + (to - from) * (float(i) / 4.0)
			pts.append(center + Vector2(cos(ang), sin(ang)) * rad)
	pts.append(pts[0])
	return pts

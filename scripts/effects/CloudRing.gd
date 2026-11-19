class_name CloudRing
extends Node3D

# 战场外围的 3D 云海：用 MultiMesh 一次性绘制几百个低模云球，
# 分成“贴着地图边缘的低云”和“远景高云”两层。
# 云只在地图可玩范围外，不参与碰撞、寻路或建造。

const CLOUD_SHADER = preload("res://resources/cloud_puff.gdshader")
const LOW_CLUSTERS := 120
const HIGH_CLUSTERS := 36

var _built := false

func setup(map_size: int) -> void:
	if _built:
		return
	_built = true
	var half: float = float(map_size) * 0.5
	var transforms: Array[Transform3D] = []
	# 地图下沿的云海：让战场看起来像浮在云上，同时遮住没有地形侧裙后的边缘。
	for i in range(90):
		var sea_ang: float = TAU * float(i) / 90.0
		var sea_jitter := _rand01(i * 157 + 29)
		var sea_dir := Vector2(cos(sea_ang), sin(sea_ang))
		var sea_edge: float = half / maxf(maxf(absf(sea_dir.x), absf(sea_dir.y)), 0.001)
		var sea_radius: float = sea_edge + 2.0 + sea_jitter * 16.0
		var sea_center := Vector3(sea_dir.x * sea_radius, -2.5 + sea_jitter * 3.0, sea_dir.y * sea_radius)
		_add_cluster(transforms, sea_center, 9 + int(_rand01(i * 19 + 11) * 5.0), 1.8 + sea_jitter * 1.5)
	# 飘在地图边缘上方的云：允许少量云团压进地图边界内侧，
	# 从基地附近看过去才有“云从战场边缘飘过”的感觉。
	for i in range(48):
		var over_ang: float = TAU * float(i) / 48.0
		var over_jitter := _rand01(i * 211 + 37)
		var over_dir := Vector2(cos(over_ang), sin(over_ang))
		var over_edge: float = half / maxf(maxf(absf(over_dir.x), absf(over_dir.y)), 0.001)
		var over_radius: float = over_edge - 2.0 - over_jitter * 9.0
		var over_center := Vector3(over_dir.x * over_radius, 8.0 + over_jitter * 6.0, over_dir.y * over_radius)
		_add_cluster(transforms, over_center, 5 + int(_rand01(i * 23 + 13) * 4.0), 2.2 + over_jitter * 1.8)
	# 低云：地图外侧一圈，云顶大约与地面同高，遮住地图边缘外的空背景。
	for i in range(LOW_CLUSTERS):
		var ang: float = TAU * float(i) / float(LOW_CLUSTERS)
		var jitter := _rand01(i * 131 + 7)
		var dir := Vector2(cos(ang), sin(ang))
		var edge_radius: float = half / maxf(maxf(absf(dir.x), absf(dir.y)), 0.001)
		var radius: float = edge_radius + 2.0 + jitter * 14.0
		# 按方形地图边界向外扩，而不是按圆形半径；否则四个角的云会落在地图内部。
		var center := Vector3(dir.x * radius, 3.0 + jitter * 4.5, dir.y * radius)
		_add_cluster(transforms, center, 10 + int(_rand01(i * 17 + 3) * 6.0), 1.9 + jitter * 1.4)
	# 高云：更远、更大，形成地平线附近的云墙。
	for i in range(HIGH_CLUSTERS):
		var ang: float = TAU * float(i) / float(HIGH_CLUSTERS) + 0.07
		var jitter := _rand01(i * 313 + 19)
		var dir2 := Vector2(cos(ang), sin(ang))
		var edge2: float = half / maxf(maxf(absf(dir2.x), absf(dir2.y)), 0.001)
		var radius: float = edge2 + 20.0 + jitter * 44.0
		var center := Vector3(dir2.x * radius, 10.0 + jitter * 12.0, dir2.y * radius)
		_add_cluster(transforms, center, 7 + int(_rand01(i * 29 + 5) * 4.0), 5.0 + jitter * 3.5)
	if transforms.is_empty():
		return
	var sphere := SphereMesh.new()
	sphere.radius = 1.0
	sphere.height = 2.0
	sphere.radial_segments = 6
	sphere.rings = 3
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.mesh = sphere
	mm.instance_count = transforms.size()
	for i in range(transforms.size()):
		mm.set_instance_transform(i, transforms[i])
	var mmi := MultiMeshInstance3D.new()
	mmi.name = "CloudPuffs"
	mmi.multimesh = mm
	mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var mat := ShaderMaterial.new()
	mat.shader = CLOUD_SHADER
	mmi.material_override = mat
	add_child(mmi)

func _add_cluster(out: Array[Transform3D], center: Vector3, count: int, base_scale: float) -> void:
	for j in range(count):
		var ox := (_rand01(int(center.x * 7.0) + j * 97 + 11) - 0.5) * base_scale * 1.8
		var oz := (_rand01(int(center.z * 7.0) + j * 53 + 23) - 0.5) * base_scale * 1.8
		var oy := (_rand01(j * 41 + 13) - 0.5) * base_scale * 0.35
		var s := base_scale * (0.65 + _rand01(j * 71 + int(center.x)) * 0.55)
		var basis := Basis.IDENTITY.scaled(Vector3(s, s * 0.58, s))
		out.append(Transform3D(basis, center + Vector3(ox, oy, oz)))

func _rand01(seed_value: int) -> float:
	return float(absi(hash(seed_value)) % 10000) / 10000.0

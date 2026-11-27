class_name BuildingLevelVisual
extends RefCounted

# 建筑等级外观：不依赖新的 GLB，用程序化旗帜、底座色环和满级光效区分 Lv.1～Lv.5。
# 单机服务端和联机客户端共用同一套生成逻辑，避免两边看起来不一致。
#
# 设计约束：
# - 只挂在建筑实体下，不挂到 GLB 根节点下，避免被 _apply_team_tint 递归染色；
# - 城墙、桥、梯子、墙顶炮台不挂装饰，否则每段墙都插旗会很乱，也会干扰拼接；
# - 升级时整组重建，节点名固定，方便服务端和客户端反复刷新。

const WindmillAnimatorScript = preload("res://scripts/effects/WindmillAnimator.gd")
const FlagFlutterScript = preload("res://scripts/effects/FlagFlutter.gd")

const NODE_NAME := "LevelVisual"
# 城墙(27)、墙顶炮台(64)、桥(7)、梯子(8)：构件太多或与地形拼接，不显示等级装饰。
const EXCLUDE_IDS := [7, 8, 27, 64]

# 五个等级的主色：石灰、青铜、白银、黄金、紫金。
const TIER_COLORS := [
	Color(0.62, 0.60, 0.54),
	Color(0.76, 0.48, 0.27),
	Color(0.78, 0.84, 0.90),
	Color(0.96, 0.73, 0.24),
	Color(0.68, 0.42, 0.96),
]

# 每级旗帜位置（以建筑中心为原点，按模型水平半径比例缩放）。
# 数量严格等于等级：Lv.1 一面、Lv.2 两面……Lv.5 五面。
const FLAG_SLOTS := [
	[Vector2(0.0, 1.0)],
	[Vector2(-0.78, 0.62), Vector2(0.78, 0.62)],
	[Vector2(0.0, 1.0), Vector2(-0.78, 0.62), Vector2(0.78, 0.62)],
	[Vector2(0.0, 1.0), Vector2(-0.78, 0.62), Vector2(0.78, 0.62), Vector2(-0.92, -0.42)],
	[Vector2(0.0, 1.0), Vector2(-0.78, 0.62), Vector2(0.78, 0.62), Vector2(-0.92, -0.42), Vector2(0.92, -0.42)],
]

# 等级材质：Lv.1 原色 → Lv.2 修整 → Lv.3 白银 → Lv.4 黄金 → Lv.5 紫金。
# bright 整体提亮，tint 是叠加到非阵营材质上的色调，rough/metal 是叠加到材质参数上的增量。
# 阵营色材质（team_* 屋顶/旗帜）只提亮不偏色，保证屋顶阵营主色始终可辨。
const TIER_MATERIAL := [
	{"bright": 1.00, "tint": Color(1.00, 1.00, 1.00), "rough": 0.00, "metal": 0.00},
	{"bright": 1.05, "tint": Color(1.10, 0.97, 0.84), "rough": -0.06, "metal": 0.03},
	{"bright": 1.12, "tint": Color(0.98, 1.06, 1.14), "rough": -0.12, "metal": 0.06},
	{"bright": 1.20, "tint": Color(1.28, 1.10, 0.76), "rough": -0.20, "metal": 0.13},
	{"bright": 1.28, "tint": Color(1.14, 0.92, 1.28), "rough": -0.28, "metal": 0.22},
]
const TEAM_TEXTURE_HINT := "team_"

const FLAG_CLOTH_SIZE := Vector2(0.40, 0.25)
const FLAG_POLE_RADIUS := 0.035
const FLAG_ROOT_NAME := "FlagRoot"
const FLAG_PIVOT_NAME := "FlagPolePivot"
# 旗杆顶端只比屋顶高出一小段：之前 top+0.9 在低矮建筑上像一根长杆，
# 压低到 0.45 后旗面仍然完整露出屋顶，但整体不会显得头重脚轻。
const FLAG_TOP_MARGIN := 0.45
const FLAG_POLE_MIN := 1.35
const FLAG_POLE_MAX := 6.0
# 旗杆露出屋顶的可见段再缩短为原来的 2/3；杆脚仍在底座色环上，
# 旗面随杆顶下降，但仍保留足够高度露出屋顶。
const FLAG_EXPOSED_SCALE := 2.0 / 3.0
static var _MATERIAL_CACHE: Dictionary = {}

static func apply(building: Node3D, level: int, fallback_radius: float = 0.0, team_color: Color = Color.WHITE, visible: bool = true) -> void:
	if building == null or not is_instance_valid(building):
		return
	var eid := _entity_id_of(building)
	if eid in EXCLUDE_IDS:
		return
	level = clampi(level, 1, 5)

	# 先移除旧装饰。queue_free 同帧不会立即释放，直接 remove_child 更稳，
	# 否则新节点会和旧节点重名，Godot 自动改名成 LevelVisual2。
	var old := building.get_node_or_null(NODE_NAME)
	if old != null:
		building.remove_child(old)
		old.queue_free()

	# 仓库（22）的 unit-mill 模型带一个 rotate-x 叶片节点，挂上持续旋转的纯视觉动画。
	# 放在等级外观刷新里，服务端、联机客户端和建造完成后的重建都会走到这里。
	if eid == 22:
		var mill_model = building.get_meta("_model_instance", null)
		if mill_model is Node3D:
			WindmillAnimatorScript.attach(mill_model as Node3D)

	var bounds := _visual_bounds(building)
	var radius := fallback_radius
	if bounds.size.x > 0.01 and bounds.size.z > 0.01:
		radius = maxf(radius, maxf(bounds.size.x, bounds.size.z) * 0.5)
	radius = clampf(radius, 0.55, 24.0)
	var top := bounds.end.y
	if top < 0.2:
		top = 1.8

	var color: Color = TIER_COLORS[level - 1]
	var root := Node3D.new()
	root.name = NODE_NAME
	root.visible = visible
	building.add_child(root)

	_add_base_ring(root, radius, color, level)
	_add_flags(root, radius, top, team_color, level)
	if level >= 5:
		_add_max_level_glow(root, radius, color)
	# 材质随等级变化：亮度和色调逐级提升（青铜/白银/黄金/紫金），阵营材质只提亮
	_apply_material_tier(building, level)

	building.set_meta("_level_visual_level", level)


# 逐级调整模型材质：不改几何，只调 albedo 亮度/色调、粗糙度和金属度。
# 首次应用时缓存原始材质参数；升级时从缓存重算，避免多次乘算导致越升越亮。
# 如果模型被外部重新染过队伍色（表面材质没有本函数的标记），则重新采集基准值。
static func _apply_material_tier(building: Node3D, level: int) -> void:
	if not building.has_meta("_model_instance"):
		return
	var model = building.get_meta("_model_instance")
	if not is_instance_valid(model) or not (model is Node3D):
		return
	var style: Dictionary = TIER_MATERIAL[clampi(level, 1, 5) - 1]
	_walk_material_tier(model as Node3D, style)


static func _walk_material_tier(node: Node, style: Dictionary) -> void:
	if node is MeshInstance3D and (node as MeshInstance3D).mesh != null:
		var mi := node as MeshInstance3D
		var surface_count := mi.mesh.get_surface_count()
		var bases: Array = mi.get_meta("_tier_bases", [])
		var previous: Material = mi.get_surface_override_material(0) if surface_count > 0 else null
		var ours: bool = previous != null and previous.has_meta("_level_tier")
		if not ours or bases.size() != surface_count:
			bases = []
			for si in range(surface_count):
				var src := mi.get_active_material(si)
				if src == null:
					bases.append(null)
					continue
				bases.append({
					"albedo": src.albedo_color if "albedo_color" in src else Color.WHITE,
					"rough": src.roughness if "roughness" in src else 0.8,
					"metal": src.metallic if "metallic" in src else 0.0,
					"team": _is_team_material(src),
				})
			mi.set_meta("_tier_bases", bases)
		for si in range(surface_count):
			if si >= bases.size():
				break
			var base = bases[si]
			if base == null:
				continue
			var src2 := mi.get_active_material(si)
			if src2 == null:
				continue
			var mat := src2.duplicate()
			if "albedo_color" in mat:
				var col: Color = base["albedo"]
				var t: Color = style["tint"]
				if bool(base["team"]):
					mat.albedo_color = Color(
						clampf(col.r * style["bright"], 0.0, 1.0),
						clampf(col.g * style["bright"], 0.0, 1.0),
						clampf(col.b * style["bright"], 0.0, 1.0))
				else:
					mat.albedo_color = Color(
						clampf(col.r * t.r * style["bright"], 0.0, 1.0),
						clampf(col.g * t.g * style["bright"], 0.0, 1.0),
						clampf(col.b * t.b * style["bright"], 0.0, 1.0))
			if "roughness" in mat:
				mat.roughness = clampf(float(base["rough"]) + float(style["rough"]), 0.05, 1.0)
			if "metallic" in mat:
				mat.metallic = clampf(float(base["metal"]) + float(style["metal"]), 0.0, 1.0)
			mat.set_meta("_level_tier", true)
			mi.set_surface_override_material(si, mat)
	for child in node.get_children():
		_walk_material_tier(child, style)


static func _is_team_material(mat: Material) -> bool:
	if mat == null:
		return false
	if mat.resource_name.to_lower().contains(TEAM_TEXTURE_HINT):
		return true
	if "albedo_texture" in mat and mat.albedo_texture != null:
		return mat.albedo_texture.resource_path.to_lower().contains(TEAM_TEXTURE_HINT)
	return false

static func set_visible(building: Node3D, visible: bool) -> void:
	if building == null or not is_instance_valid(building):
		return
	var node := building.get_node_or_null(NODE_NAME)
	if node is Node3D:
		(node as Node3D).visible = visible

static func remove(building: Node3D) -> void:
	if building == null or not is_instance_valid(building):
		return
	var node := building.get_node_or_null(NODE_NAME)
	if node != null:
		building.remove_child(node)
		node.queue_free()

static func _entity_id_of(building: Node3D) -> int:
	var prop = building.get("entity_id")
	if prop != null:
		return int(prop)
	return int(building.get_meta("_entity_id", -1))

# 计算模型在建筑实体局部空间中的 AABB。不能用 global_transform：
# 联机客户端在 _create_entity_node 里调用时，节点还没加入场景树。
static func _visual_bounds(building: Node3D) -> AABB:
	var model = building.get_meta("_model_instance", null) if building.has_meta("_model_instance") else null
	if is_instance_valid(model) and model is Node3D:
		var bounds := _collect_bounds(model as Node3D, Transform3D.IDENTITY, AABB(Vector3.ZERO, Vector3.ZERO))
		if bounds.size.x >= 0.0 and bounds.size.y >= 0.0 and bounds.size.z >= 0.0:
			return bounds
	return AABB(Vector3.ZERO, Vector3.ZERO)

static func _collect_bounds(node: Node3D, parent_xf: Transform3D, box: AABB) -> AABB:
	var xf := parent_xf * node.transform
	var out := box
	if node is MeshInstance3D:
		var mesh_instance := node as MeshInstance3D
		if mesh_instance.mesh != null:
			var mesh_aabb := mesh_instance.mesh.get_aabb()
			for i in range(8):
				out = out.expand(xf * mesh_aabb.get_endpoint(i))
	for child in node.get_children():
		if child is Node3D:
			out = _collect_bounds(child as Node3D, xf, out)
	return out

static func _add_flags(root: Node3D, radius: float, top: float, team_color: Color, level: int) -> void:
	var slots: Array = FLAG_SLOTS[level - 1]
	# 旗杆必须真正插在底座色环上：底座色环的半径就是这里的 radius，
	# 旗杆底部 y 与环面平齐；杆顶只需越过屋顶一小段，旗帜就能被看到。
	var flag_base_y := 0.10
	var pole_h := clampf(top + FLAG_TOP_MARGIN, FLAG_POLE_MIN, FLAG_POLE_MAX)
	# 只压缩屋顶以上的可见段：若直接乘总高度，旗面会埋进建筑内部。
	# 极端高建筑本来就被 FLAG_POLE_MAX 截断，保持原高度，避免反而把杆子拉长。
	if pole_h > top:
		pole_h = top + (pole_h - top) * FLAG_EXPOSED_SCALE
	var cloth_color := team_color.lerp(Color.WHITE, 0.12)
	var pole_mat := _mat("level_flag_pole", Color(0.25, 0.19, 0.13), 0.0, 0.6)
	var cloth_mat := _mat("level_flag_cloth_%s" % cloth_color.to_html(), cloth_color, 0.0, 0.75)
	# 旗帜如果固定朝外，侧面和背面看过去会变成一条线，数不出数量；
	# 布料改成正对相机、双面不剔除，旗杆仍保持立体。
	cloth_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	cloth_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	cloth_mat.cull_mode = BaseMaterial3D.CULL_DISABLED

	for slot_index in range(slots.size()):
		var slot: Vector2 = slots[slot_index]
		var xz := Vector2(slot.x * radius, slot.y * radius)
		var flag_root := Node3D.new()
		flag_root.name = "%s%d" % [FLAG_ROOT_NAME, slot_index + 1]
		flag_root.position = Vector3(xz.x, flag_base_y, xz.y)
		# 让旗帜的 +X 方向朝外，避免旗帜穿进建筑主体。
		flag_root.rotation.y = atan2(-xz.y, xz.x)
		root.add_child(flag_root)

		# 旗杆脚座：把杆子和色环的接触面做实，避免看起来悬空。
		var foot := MeshInstance3D.new()
		var foot_mesh := CylinderMesh.new()
		foot_mesh.top_radius = 0.10
		foot_mesh.bottom_radius = 0.13
		foot_mesh.height = 0.05
		foot_mesh.radial_segments = 8
		foot.mesh = foot_mesh
		foot.position.y = 0.025
		foot.material_override = pole_mat
		foot.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		flag_root.add_child(foot)

		# 杆身和旗面放在同一个枢轴上：倒伏时绕杆脚旋转，脚座仍留在色环上。
		var pole_pivot := Node3D.new()
		pole_pivot.name = FLAG_PIVOT_NAME
		flag_root.add_child(pole_pivot)

		var pole := MeshInstance3D.new()
		var pole_mesh := CylinderMesh.new()
		pole_mesh.top_radius = FLAG_POLE_RADIUS
		pole_mesh.bottom_radius = FLAG_POLE_RADIUS * 1.25
		pole_mesh.height = pole_h
		pole_mesh.radial_segments = 6
		pole_mesh.rings = 1
		pole.mesh = pole_mesh
		pole.position.y = pole_h * 0.5
		pole.material_override = pole_mat
		pole.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		pole_pivot.add_child(pole)

		var cloth := MeshInstance3D.new()
		cloth.name = "FlagCloth"
		var cloth_mesh := QuadMesh.new()
		cloth_mesh.size = FLAG_CLOTH_SIZE
		cloth_mesh.orientation = PlaneMesh.FACE_Z
		cloth.mesh = cloth_mesh
		cloth.position = Vector3(FLAG_CLOTH_SIZE.x * 0.5 + 0.02, pole_h - FLAG_CLOTH_SIZE.y * 0.55, 0.0)
		cloth.material_override = cloth_mat
		cloth.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		pole_pivot.add_child(cloth)

	# 所有等级旗共用一个飘动控制器：旗面 billboard 只靠旋转看不出风，
	# 这里额外做杆头摆动和布面横向伸缩。
	root.add_child(FlagFlutterScript.create())

# 建筑倒塌时让每根旗杆朝建筑外侧倒伏。杆脚位置不动，只旋转杆身枢轴；
# 延迟逐根增加，避免所有旗帜像一块板一样同时拍下去。
static func play_collapse(building: Node3D, duration: float) -> void:
	if building == null or not is_instance_valid(building):
		return
	var level_root := building.get_node_or_null(NODE_NAME) as Node3D
	if level_root == null:
		return
	# 倒塌 tween 会直接写 pivot.rotation；先停掉随风摆动，避免两套动画抢同一个属性。
	var flutter := level_root.get_node_or_null(FlagFlutterScript.NODE_NAME)
	if flutter != null:
		level_root.remove_child(flutter)
		flutter.queue_free()
	var fall_time := maxf(duration, 0.2) * 0.72
	var flag_index := 0
	for child in level_root.get_children():
		if not (child is Node3D):
			continue
		if not String(child.name).begins_with(FLAG_ROOT_NAME):
			continue
		var pivot := child.get_node_or_null(FLAG_PIVOT_NAME) as Node3D
		if pivot == null:
			continue
		var target_rot := pivot.rotation
		# 本地 +X 是建筑外侧；绕本地 Z 负向旋转，杆顶就会向外倒下。
		target_rot.z -= deg_to_rad(randf_range(72.0, 88.0))
		target_rot.x += deg_to_rad(randf_range(-8.0, 8.0))
		var tween := pivot.create_tween()
		tween.tween_interval(0.035 * flag_index + randf_range(0.0, 0.05))
		var fall_tw := tween.tween_property(pivot, "rotation", target_rot, fall_time)
		fall_tw.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
		flag_index += 1

static func _add_base_ring(root: Node3D, radius: float, color: Color, level: int) -> void:
	var ring := MeshInstance3D.new()
	ring.name = "LevelRing"
	var torus := TorusMesh.new()
	torus.inner_radius = maxf(radius * 0.98, 0.38)
	torus.outer_radius = torus.inner_radius + clampf(radius * 0.055, 0.045, 0.12)
	torus.rings = 32
	torus.ring_segments = 4
	ring.mesh = torus
	ring.position.y = 0.07
	ring.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var ring_mat := _mat("level_ring_%d" % level, color.darkened(0.08), 0.0, 0.45)
	ring.material_override = ring_mat
	root.add_child(ring)

static func _add_max_level_glow(root: Node3D, radius: float, color: Color) -> void:
	var glow := MeshInstance3D.new()
	glow.name = "MaxLevelGlow"
	var torus := TorusMesh.new()
	torus.inner_radius = maxf(radius * 1.12, 0.45)
	torus.outer_radius = torus.inner_radius + 0.035
	torus.rings = 32
	torus.ring_segments = 4
	glow.mesh = torus
	glow.position.y = 0.09
	glow.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.emission_enabled = true
	mat.emission = color
	mat.emission_energy_multiplier = 0.9
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	glow.material_override = mat
	root.add_child(glow)

static func _mat(key: String, color: Color, emission: float, roughness: float) -> StandardMaterial3D:
	if _MATERIAL_CACHE.has(key):
		return _MATERIAL_CACHE[key]
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = roughness
	if emission > 0.0:
		mat.emission_enabled = true
		mat.emission = color
		mat.emission_energy_multiplier = emission
	_MATERIAL_CACHE[key] = mat
	return mat

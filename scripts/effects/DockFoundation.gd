class_name DockFoundation
extends RefCounted

# 船坞脚下的薄石台：船坞已经按 footprint 最高陆地格抬到安全高度，
# 这里只补一块很薄的基座遮住岸坡接缝，不再把整座码头垫高成大平台。
const NODE_NAME := "DockFoundation"
const FOUNDATION_HEIGHT := 0.12
const FOUNDATION_MARGIN := 0.10

static func attach(entity: Node3D, body_radius: float) -> void:
	if entity == null or not is_instance_valid(entity):
		return
	if entity.get_node_or_null(NODE_NAME) != null:
		return
	var radius: float = maxf(body_radius, 1.0)
	var half: float = radius + FOUNDATION_MARGIN
	var mesh := BoxMesh.new()
	mesh.size = Vector3(half * 2.0, FOUNDATION_HEIGHT, half * 2.0)
	var mi := MeshInstance3D.new()
	mi.name = NODE_NAME
	mi.mesh = mesh
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.30, 0.27, 0.21)
	mat.roughness = 1.0
	mi.material_override = mat
	mi.position.y = -FOUNDATION_HEIGHT * 0.5
	entity.add_child(mi)

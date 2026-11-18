class_name MenuDiorama
extends Node3D

# 王座大厅主菜单的 3D 背景叠层：城堡剪影、两列单位、旗帜、资源堆和循环飞行的金色弹丸。
# 透明背景，直接叠在 2D 大厅底纹上，UI 永远保持在最上层。

const CHARACTERS := [
	"res://models/characters/character-male-a.glb",
	"res://models/characters/character-female-a.glb",
	"res://models/characters/character-male-b.glb",
	"res://models/characters/character-female-b.glb",
]
const NORMAL_MODELS := {
	"castle": "res://models/hexagon/castle.glb",
	"tree": "res://models/town/tree-high.glb",
	"rock": "res://models/survival/rocks-sand-a.glb",
	"flag": "res://models/castle/flag.glb",
}

var _time: float = 0.0
var _camera: Camera3D = null
var _units: Array[Node3D] = []
var _unit_base_y: Array[float] = []
var _projectiles: Array[Node3D] = []
var _projectile_offsets: Array[float] = []

func _ready() -> void:
	_build_environment()
	_build_floor()
	_build_backdrop()
	_build_units()
	_build_resources()
	_build_projectiles()

func _build_environment() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_CLEAR_COLOR
	env.background_color = Color(0, 0, 0, 0)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.36, 0.48, 0.72)
	env.ambient_light_energy = 0.75
	env.glow_enabled = true
	env.glow_intensity = 0.65
	env.glow_bloom = 0.18
	env.glow_blend_mode = Environment.GLOW_BLEND_MODE_ADDITIVE
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.tonemap_exposure = 1.05
	var world_env := WorldEnvironment.new()
	world_env.environment = env
	add_child(world_env)

	var key := DirectionalLight3D.new()
	key.rotation_degrees = Vector3(-52, -32, 0)
	key.light_color = Color(1.0, 0.78, 0.46)
	key.light_energy = 2.4
	key.shadow_enabled = true
	add_child(key)
	var rim := OmniLight3D.new()
	rim.position = Vector3(-4.0, 3.0, 2.0)
	rim.light_color = Color(0.32, 0.58, 1.0)
	rim.light_energy = 2.0
	rim.omni_range = 9.0
	add_child(rim)
	var throne_light := OmniLight3D.new()
	throne_light.position = Vector3(0, 4.0, -1.0)
	throne_light.light_color = Color(1.0, 0.66, 0.28)
	throne_light.light_energy = 4.5
	throne_light.omni_range = 10.0
	add_child(throne_light)

	_camera = Camera3D.new()
	_camera.position = Vector3(0, 3.4, 9.8)
	_camera.fov = 38.0
	_camera.look_at_from_position(_camera.position, Vector3(0, 1.25, 0), Vector3.UP)
	add_child(_camera)
	_camera.current = true

func _build_floor() -> void:
	var marble := StandardMaterial3D.new()
	marble.albedo_color = Color(0.055, 0.075, 0.13)
	marble.metallic = 0.15
	marble.roughness = 0.72
	var base := MeshInstance3D.new()
	var disc := CylinderMesh.new()
	disc.top_radius = 5.8
	disc.bottom_radius = 5.8
	disc.height = 0.28
	base.mesh = disc
	base.material_override = marble
	base.position = Vector3(0, -0.15, 0)
	add_child(base)

	var rim := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = 5.52
	torus.outer_radius = 5.78
	torus.rings = 64
	torus.ring_segments = 8
	rim.mesh = torus
	var gold := StandardMaterial3D.new()
	gold.albedo_color = Color(0.82, 0.58, 0.20)
	gold.metallic = 0.85
	gold.roughness = 0.28
	gold.emission_enabled = true
	gold.emission = Color(0.45, 0.22, 0.04)
	gold.emission_energy_multiplier = 0.45
	rim.material_override = gold
	rim.position = Vector3(0, 0.02, 0)
	add_child(rim)

	# 内圈金线
	var inner := MeshInstance3D.new()
	var torus2 := TorusMesh.new()
	torus2.inner_radius = 3.7
	torus2.outer_radius = 3.82
	torus2.rings = 48
	torus2.ring_segments = 6
	inner.mesh = torus2
	inner.material_override = gold
	inner.position = Vector3(0, 0.025, 0)
	add_child(inner)

func _build_backdrop() -> void:
	# 中央城堡：放在圣徽后方，只露出塔尖和轮廓。
	var castle := _add_model(NORMAL_MODELS["castle"], Vector3(0, 0.02, -2.6), 0.72, PI)
	if castle:
		castle.scale = Vector3(1.1, 1.0, 1.1)

	# 两根旗杆上的旗帜
	for i in range(2):
		var x := -5.7 + i * 11.4
		_add_model(NORMAL_MODELS["flag"], Vector3(x, 0.1, -1.6), 0.9, PI * 0.5 if i == 0 else -PI * 0.5)
		var pole := MeshInstance3D.new()
		var cyl := CylinderMesh.new()
		cyl.top_radius = 0.08
		cyl.bottom_radius = 0.1
		cyl.height = 4.6
		pole.mesh = cyl
		var wood := StandardMaterial3D.new()
		wood.albedo_color = Color(0.28, 0.15, 0.07)
		wood.roughness = 0.8
		pole.material_override = wood
		pole.position = Vector3(x, 2.25, -1.8)
		add_child(pole)

func _build_units() -> void:
	var positions := [
		Vector3(-2.3, 0.1, 2.5), Vector3(2.3, 0.1, 2.5),
		Vector3(-1.4, 0.1, 0.6), Vector3(1.4, 0.1, 0.6),
	]
	for i in range(positions.size()):
		var unit := _add_model(CHARACTERS[i % CHARACTERS.size()], positions[i], 0.9, 0.0)
		if unit:
			unit.rotation.y = -0.25 if positions[i].x < 0 else 0.25
			_units.append(unit)
			_unit_base_y.append(unit.position.y)
			_play_idle(unit)

func _build_resources() -> void:
	_add_model(NORMAL_MODELS["tree"], Vector3(-5.5, 0.0, 2.9), 0.7, 0.0)
	_add_model(NORMAL_MODELS["tree"], Vector3(5.5, 0.0, 3.0), 0.62, 0.0)
	_add_model(NORMAL_MODELS["tree"], Vector3(-3.2, 0.0, 3.2), 0.45, 0.0)
	_add_model(NORMAL_MODELS["rock"], Vector3(-4.8, 0.05, 3.4), 0.55, 0.8)
	_add_model(NORMAL_MODELS["rock"], Vector3(4.8, 0.05, 3.3), 0.48, -0.6)
	_add_model(NORMAL_MODELS["rock"], Vector3(3.1, 0.05, 3.4), 0.38, -0.3)

	# 金币堆：用金色小圆柱替代，和资源模型一起形成经济感。
	var coin_mat := StandardMaterial3D.new()
	coin_mat.albedo_color = Color(1.0, 0.72, 0.18)
	coin_mat.metallic = 0.9
	coin_mat.roughness = 0.22
	coin_mat.emission_enabled = true
	coin_mat.emission = Color(0.7, 0.36, 0.03)
	coin_mat.emission_energy_multiplier = 0.8
	for i in range(7):
		var coin := MeshInstance3D.new()
		var cm := CylinderMesh.new()
		cm.top_radius = 0.12
		cm.bottom_radius = 0.12
		cm.height = 0.035
		coin.mesh = cm
		coin.material_override = coin_mat
		var a := TAU * float(i) / 7.0
		coin.position = Vector3(3.4 + cos(a) * 0.42, 0.10 + (i % 3) * 0.06, 3.5 + sin(a) * 0.35)
		coin.rotation = Vector3(0.25 if i % 2 == 0 else -0.1, a, 0.15)
		add_child(coin)

func _build_projectiles() -> void:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(1.0, 0.74, 0.26)
	mat.emission_enabled = true
	mat.emission = Color(1.0, 0.52, 0.10)
	mat.emission_energy_multiplier = 2.6
	for i in range(6):
		var bolt := MeshInstance3D.new()
		var sphere := SphereMesh.new()
		sphere.radius = 0.075
		sphere.height = 0.15
		bolt.mesh = sphere
		bolt.material_override = mat
		var trail := MeshInstance3D.new()
		var trail_mesh := CylinderMesh.new()
		trail_mesh.top_radius = 0.012
		trail_mesh.bottom_radius = 0.035
		trail_mesh.height = 0.7
		trail.mesh = trail_mesh
		trail.material_override = mat
		trail.rotation = Vector3(PI * 0.5, 0, 0)
		trail.position = Vector3(0, 0, 0.35)
		bolt.add_child(trail)
		add_child(bolt)
		_projectiles.append(bolt)
		_projectile_offsets.append(float(i) / 6.0)

func _add_model(path: String, pos: Vector3, scale_value: float, rot_y: float) -> Node3D:
	if not ResourceLoader.exists(path):
		return null
	var packed = load(path)
	if packed == null:
		return null
	var node: Node3D = packed.instantiate()
	node.position = pos
	node.scale = Vector3.ONE * scale_value
	node.rotation.y = rot_y
	add_child(node)
	return node

func _play_idle(root: Node3D) -> void:
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var node = stack.pop_back()
		if node is AnimationPlayer:
			var ap: AnimationPlayer = node
			for name in ["idle", "Idle", "IDLE", "walk", "Walk"]:
				if ap.has_animation(name):
					ap.play(name)
					return
		for child in node.get_children():
			stack.append(child)

func _process(delta: float) -> void:
	_time += delta
	if _camera:
		var x := sin(_time * 0.22) * 0.28
		_camera.position.x = x
		_camera.look_at_from_position(_camera.position, Vector3(x * 0.25, 1.25, 0), Vector3.UP)
	for i in range(_units.size()):
		var u := _units[i]
		if is_instance_valid(u):
			u.position.y = _unit_base_y[i] + sin(_time * 1.6 + i * 1.3) * 0.04
	# 金色弹丸沿弧线循环飞行
	for i in range(_projectiles.size()):
		var p := _projectiles[i]
		if not is_instance_valid(p):
			continue
		var t := fmod(_time * 0.22 + _projectile_offsets[i], 1.0)
		var start := Vector3(-5.2, 1.4, 1.8)
		var end := Vector3(5.2, 1.7, 1.8)
		var mid := Vector3(0, 4.5 + (i % 2) * 0.8, 1.0)
		var a := start.lerp(mid, t)
		var b := mid.lerp(end, t)
		var pos := a.lerp(b, t)
		p.position = pos
		var look := (b - a).normalized()
		if look.length_squared() > 0.001:
			p.look_at(pos + look, Vector3.UP)

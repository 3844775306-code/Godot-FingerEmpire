class_name WindmillAnimator
extends Node3D

# 建筑风车叶片旋转（纯视觉，不影响任何数值）：
# - 旧仓库模型 unit-mill.glb 的叶片节点叫 rotate-x，绕 X 轴转；
# - 新的中世纪仓库 仓库_Lv*.glb 里叶片是一个以轮毂为原点的子节点 windmill-rotor*，
#   叶片平面法线是 Godot 的 Z 轴，所以绕 Z 轴转。
# 建筑不走单位 AnimationPlayer 的播放流程，这里直接程序化旋转叶片节点；
# 服务端、联机客户端和升级换模型后共用，重复挂载不会叠加。

const NODE_NAME := "WindmillAnimator"
const BLADE_PATTERN_X := "rotate-x*"
const BLADE_PATTERN_Z := "windmill-rotor*"
# 约 8 秒转一圈：常速缓慢旋转，不做阵风变速。
const SPIN_SPEED: float = 0.785

var _blades: Node3D = null
var _base_rotation: Vector3 = Vector3.ZERO
var _axis_z: bool = false
var _angle: float = 0.0

# 给建筑模型挂上风车动画；重复调用不会叠加。
static func attach(model_root: Node3D) -> void:
	if model_root == null or not is_instance_valid(model_root):
		return
	if model_root.get_node_or_null(NODE_NAME) != null:
		return
	var animator := WindmillAnimator.new()
	animator.name = NODE_NAME
	animator.setup(model_root)
	model_root.add_child(animator)

func setup(model_root: Node3D) -> void:
	if model_root == null:
		return
	_blades = model_root.find_child(BLADE_PATTERN_X, true, false) as Node3D
	_axis_z = false
	if _blades == null:
		# 中世纪仓库：叶片子节点以轮毂为原点，绕 Z 轴旋转
		_blades = model_root.find_child(BLADE_PATTERN_Z, true, false) as Node3D
		_axis_z = true
	if _blades == null:
		# 模型结构变化时不要让整个场景报错，静默退化成无动画。
		set_process(false)
		return
	_base_rotation = _blades.rotation
	set_process(true)

func _process(delta: float) -> void:
	if _blades == null or not is_instance_valid(_blades):
		return
	# 常速缓慢旋转，不再叠加阵风起伏。
	_angle = fposmod(_angle + SPIN_SPEED * delta, TAU)
	if _axis_z:
		_blades.rotation.z = _base_rotation.z + _angle
	else:
		_blades.rotation.x = _base_rotation.x + _angle

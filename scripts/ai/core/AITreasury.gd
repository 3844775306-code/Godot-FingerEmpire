# AI 唯一收银台：所有 AI 支出都必须经过这里（预算分桶 + 焦点任务预留）。
# 预算比例：建筑/升级 60%，军事 30%，固定支出（修理/薪水/外交）10%。
extends RefCounted

const RATIOS: Dictionary = {"build": 0.6, "army": 0.3, "fixed": 0.1}
const RES_KEYS: Array = ["gold", "wood", "stone", "food", "oil"]

var _bal: Dictionary = {}          # kind -> {resource: 余额}
var _focus_cost: Dictionary = {}   # 焦点任务成本（非焦点支出必须留下它）
var _focus_kind: String = ""
var _initialized: bool = false

func _split(res: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	for kind in RATIOS.keys():
		var d: Dictionary = {}
		for k in RES_KEYS:
			d[k] = float(int(res.get(k, 0))) * float(RATIOS[kind])
		out[kind] = d
	return out

func init_from(res: Dictionary) -> void:
	_bal = _split(res)
	_initialized = true

func add_income(res: Dictionary) -> void:
	if not _initialized:
		init_from(res)
		return
	for kind in RATIOS.keys():
		var d: Dictionary = _bal[kind]
		for k in RES_KEYS:
			d[k] = float(d.get(k, 0.0)) + float(int(res.get(k, 0))) * float(RATIOS[kind])

func set_focus(kind: String, cost: Dictionary) -> void:
	_focus_kind = kind
	_focus_cost = {}
	for k in RES_KEYS:
		_focus_cost[k] = int(cost.get(k, 0))

func clear_focus() -> void:
	_focus_kind = ""
	_focus_cost = {}

func has_focus() -> bool:
	return _focus_kind != ""

func focus_kind() -> String:
	return _focus_kind

func focus_cost() -> Dictionary:
	return _focus_cost.duplicate()

# 只判断预算桶是否有钱（不看真实资源）
func bucket_can_afford(kind: String, cost: Dictionary) -> bool:
	if not _bal.has(kind):
		return false
	var b: Dictionary = _bal[kind]
	for k in cost.keys():
		if float(b.get(k, 0.0)) < float(int(cost[k])):
			return false
	return true

# 判断"真实资源 + 焦点预留"是否允许（不看桶）
func reserve_allows(kind: String, cost: Dictionary, real_res: Dictionary) -> bool:
	# 只保护"同类"任务的钱：焦点是升级时，不应冻结军队/固定支出的预算。
	if _focus_kind == "" or kind != _focus_kind:
		return true
	for k in _focus_cost.keys():
		if int(_focus_cost[k]) <= 0:
			continue
		# 只检查"这笔支出真正会消耗的资源"：买农民花 0 金时，不应因为要留 300 金
		# 升主城而被拒绝（那会把经济活活饿死，实测农民掉到 5 个）。
		if int(cost.get(k, 0)) <= 0:
			continue
		if int(real_res.get(k, 0)) - int(cost.get(k, 0)) < int(_focus_cost[k]):
			return false
	return true

func commit(kind: String, cost: Dictionary) -> void:
	if not _bal.has(kind):
		return
	var b: Dictionary = _bal[kind]
	for k in cost.keys():
		b[k] = float(b.get(k, 0.0)) - float(int(cost[k]))

func release_ratio() -> Dictionary:
	var out: Dictionary = {}
	for kind in RATIOS.keys():
		out[kind] = RATIOS[kind]
	return out

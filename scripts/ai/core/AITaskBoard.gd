# AI 任务板：把建造/升级/训练/修理统一成"任务"，按收益/成本排序并选焦点。
# 纯数据 + 排序，不直接访问战斗管理器（由控制器执行）。
extends RefCounted

var tasks: Array = []   # {kind, target, cost, weight, gain, score}

func clear() -> void:
	tasks.clear()

func add(kind: String, target: int, cost: Dictionary, weight: float, gain: float) -> void:
	var total: float = 0.0
	for k in cost.keys():
		total += float(int(cost[k]))
	if total <= 0.0:
		total = 1.0
	# 优先按"建筑优先级权重"排序（主城 100 > 军事生产 80 > 民居 70 > 防御 40 >
	# 集市/书院 35），同权重内再按 收益/成本。原来纯 收益/成本 会让兵营升级
	# 永远排在主城前面，导致主城长期停在 2 级。
	tasks.append({
		"kind": kind, "target": target, "cost": cost,
		"weight": weight, "gain": gain,
		"score": weight * 10000.0 + gain * 100.0 / total,
	})

func sorted_tasks() -> Array:
	var arr: Array = tasks.duplicate()
	arr.sort_custom(func(a, b): return float(a["score"]) > float(b["score"]))
	return arr

func best(kind_filter: Array = []) -> Dictionary:
	var arr: Array = sorted_tasks()
	for t in arr:
		if kind_filter.is_empty() or String(t["kind"]) in kind_filter:
			return t
	return {}

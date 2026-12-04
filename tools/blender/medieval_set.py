"""FingerEmpire 中世纪建筑程序化建模脚本（Blender 4.4，无头运行）

默认输出"手绘风"版本：每个材质一张无缝贴图 + 顶点色（AO/假光照/每面笔触差异）。
加 --flat 则输出最初的纯色 PBR 版本。

用法：
    python tools/blender/make_textures.py --out models/medieval/textures
    blender.exe -b --factory-startup -P tools/blender/medieval_set.py -- ^
        --out "models/medieval" --preview "models/medieval"

生成： castle-keep / arrow-tower / wall-straight / wall-corner / house-timber
     + medieval-set.blend + preview-workbench-*.png

约定（和项目现有 UnityGLTF 低模资产保持一致）：
  * 每个模型单独导出一个 GLB，原点在底面中心，Z 轴向上（Blender），导出后 Godot 里 Y 轴向上
  * 单位：米。模型尺寸会被 RTSConfig.get_model_scale() 按 body_radius 再缩放，所以不用强行对齐旧模型
  * 手绘模式下 UV 按世界坐标平铺（一个 256px 贴图 = 1.7 米），所以大墙和垛口的砖块比例一致
  * 顶点色 Col 与贴图相乘；ClientRenderer._apply_model_tint() 的 albedo 染色仍然可用
"""

import math
import os
import sys
import traceback

import bpy
from mathutils import Matrix, Vector

# 手绘模式：每个材质一张无缝贴图 + 顶点色（AO / 假光照 / 每面随机明暗）
TEXTURES = {"enabled": False, "dir": "", "mats": {}}
TIER = 3  # 当前生成的建筑等级（1~5），由 main() 循环设置
# 带庭院的建筑：等级结构件按整体包围盒布置，但跳过正面门廊，避免门廊落到院墙上
COMPOUND_BUILDINGS = {'兵营', '民居', '攻城车间', '书院', '修道院'}
UV_METERS = 1.7  # 一张 256px 贴图铺多少米，决定砖块/木纹的物理尺寸
SHADOW_TINT = (0.76, 0.74, 0.83)  # 顶点色里的阴影色（偏冷，手绘习惯）

# ---------------------------------------------------------------- 调色板

def _srgb_to_linear(c):
    return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4


PALETTE = {
    # 石头（带一点暖灰，避免纯白塑料感）
    "stone_light": (0.62, 0.59, 0.53),
    "stone_mid": (0.50, 0.47, 0.42),
    "stone_dark": (0.38, 0.35, 0.31),
    "stone_alt": (0.56, 0.52, 0.46),
    # 木作
    "wood": (0.38, 0.24, 0.13),
    "wood_dark": (0.22, 0.14, 0.08),
    # 屋面
    "roof_slate": (0.23, 0.28, 0.35),
    "roof_red": (0.50, 0.18, 0.14),
    "thatch": (0.56, 0.43, 0.22),
    # 墙面 / 装饰
    "plaster": (0.80, 0.75, 0.64),
    "window": (0.04, 0.05, 0.07),
    "metal": (0.30, 0.31, 0.34),
    "brick": (0.52, 0.28, 0.22),
    "soil": (0.34, 0.24, 0.16),
    "crop": (0.55, 0.62, 0.26),
    "team_shingle": (0.88, 0.88, 0.86),
    "team_cloth": (0.90, 0.90, 0.88),
    "white_stone": (0.76, 0.75, 0.71),
    "marble": (0.86, 0.85, 0.82),
    "team_thatch": (0.90, 0.86, 0.78),
    "leaf": (0.30, 0.50, 0.22),
    "gold": (0.78, 0.58, 0.17),
    "banner_red": (0.58, 0.11, 0.10),
    "ground": (0.26, 0.27, 0.26),
}

ROUGH = {
    "stone_light": 0.85, "stone_mid": 0.85, "stone_dark": 0.9, "stone_alt": 0.85,
    "wood": 0.8, "wood_dark": 0.8,
    "roof_slate": 0.6, "roof_red": 0.65, "thatch": 0.95,
    "plaster": 0.8, "window": 0.25, "metal": 0.35, "brick": 0.85, "soil": 0.95, "crop": 0.95,
    "team_shingle": 0.75, "team_cloth": 0.9,
    "white_stone": 0.8, "marble": 0.7, "team_thatch": 0.9, "leaf": 0.95, "gold": 0.3,
    "banner_red": 0.9, "ground": 0.95,
}

METAL = {"metal": 0.7, "gold": 0.9}

_mats = {}

# 每个等级的建筑材料：Lv1 木构茅草 → Lv2 木石混构 → Lv3 石砌 → Lv4 精石 → Lv5 大理石+金饰。
# 值只替换"建筑材料"，队伍色材质 team_* 一律不动，保证阵营主色不丢。
TIER_MATERIAL_MAP = {
    1: {
        "stone_light": "wood", "stone_mid": "wood_dark", "stone_dark": "wood_dark",
        "stone_alt": "wood", "stone_warm": "wood_dark", "plaster": "wood",
        "brick": "wood_dark", "team_shingle": "team_thatch", "metal": "wood_dark",
    },
    2: {
        "stone_light": "plaster", "stone_mid": "stone_dark", "stone_dark": "wood_dark",
        "brick": "brick", "plaster": "plaster",
    },
    3: {},
    4: {
        "stone_light": "white_stone", "stone_mid": "white_stone",
        "stone_dark": "stone_mid", "plaster": "stone_alt",
        "stone_alt": "white_stone", "stone_warm": "white_stone",
    },
    5: {
        "stone_light": "marble", "stone_mid": "marble", "stone_dark": "white_stone",
        "plaster": "marble", "stone_alt": "marble", "stone_warm": "marble",
        "wood": "wood_dark",
    },
}


def _tier_material(name):
    return TIER_MATERIAL_MAP.get(TIER, {}).get(name, name)


def get_mat(name):
    name = _tier_material(name)
    if TEXTURES["enabled"]:
        return _textured_mat(name)
    if name in _mats:
        return _mats[name]
    linear = tuple(_srgb_to_linear(c) for c in PALETTE[name]) + (1.0,)
    mat = bpy.data.materials.get(name)
    if mat is None:
        mat = bpy.data.materials.new(name)
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes.get("Principled BSDF")
    bsdf.inputs["Base Color"].default_value = linear
    bsdf.inputs["Roughness"].default_value = ROUGH.get(name, 0.8)
    bsdf.inputs["Metallic"].default_value = METAL.get(name, 0.0)
    mat.diffuse_color = linear
    _mats[name] = mat
    return mat


# ---------------------------------------------------------------- 几何工具

def _bevel(obj, width):
    if width <= 0:
        return
    mod = obj.modifiers.new("Bevel", "BEVEL")
    mod.width = width
    mod.segments = 1
    mod.limit_method = "ANGLE"
    mod.angle_limit = math.radians(30.0)
    mod.use_clamp_overlap = True
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.modifier_apply(modifier=mod.name)


def _assign(obj, matname, bevel):
    obj.data.materials.append(get_mat(matname))
    _bevel(obj, bevel)
    if TEXTURES["enabled"]:
        assign_world_uv(obj)
    return obj


def box(name, loc, size, matname, rot=(0.0, 0.0, 0.0), bevel=0.02):
    bpy.ops.mesh.primitive_cube_add(size=1.0, location=loc, rotation=rot)
    obj = bpy.context.object
    obj.name = name
    obj.scale = size
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=True)
    return _assign(obj, matname, bevel)


def cyl(name, loc, radius, depth, matname, verts=12, rot=(0.0, 0.0, 0.0), bevel=0.0):
    bpy.ops.mesh.primitive_cylinder_add(
        vertices=verts, radius=radius, depth=depth, location=loc, rotation=rot
    )
    obj = bpy.context.object
    obj.name = name
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=True)
    return _assign(obj, matname, bevel)


def cone(name, loc, radius, depth, matname, verts=12, rot=(0.0, 0.0, 0.0)):
    bpy.ops.mesh.primitive_cone_add(
        vertices=verts, radius1=radius, radius2=0.0, depth=depth,
        location=loc, rotation=rot, end_fill_type="NGON",
    )
    obj = bpy.context.object
    obj.name = name
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=True)
    return _assign(obj, matname, 0.0)


def extrude_yz(name, x0, x1, points, matname, bevel=0.02):
    """把 YZ 平面上的多边形沿 X 轴挤出成实体（用于三角山墙等）。"""
    verts = [(x0, y, z) for (y, z) in points] + [(x1, y, z) for (y, z) in points]
    n = len(points)
    faces = [tuple(range(n - 1, -1, -1)), tuple(range(n, 2 * n))]
    for i in range(n):
        j = (i + 1) % n
        faces.append((i, j, n + j, n + i))
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(verts, [], faces)
    mesh.validate()
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(obj)
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.select_all(action="DESELECT")
    obj.select_set(True)
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.ops.mesh.select_all(action="SELECT")
    bpy.ops.mesh.normals_make_consistent(inside=False)
    bpy.ops.object.mode_set(mode="OBJECT")
    return _assign(obj, matname, bevel)


def merlon_line(prefix, axis, start, end, fixed, z, mw, gap, thick, height,
                matname, bevel=0.012):
    """沿一条直线排一串城垛。axis='x' 时垛口沿 X 分布，fixed 是 Y 坐标。"""
    length = abs(end - start)
    lo = min(start, end)
    n = max(1, int(round((length + gap) / (mw + gap))))
    span = n * mw + (n - 1) * gap
    off = (length - span) / 2.0
    out = []
    for i in range(n):
        c = lo + off + i * (mw + gap) + mw / 2.0
        if axis == "x":
            loc, size = (c, fixed, z + height / 2.0), (mw, thick, height)
        else:
            loc, size = (fixed, c, z + height / 2.0), (thick, mw, height)
        out.append(box("%s_%02d" % (prefix, i), loc, size, matname, bevel=bevel))
    return out


def merlon_ring(prefix, center, radius, count, z, mw, thick, height, matname,
                phase=0.0, bevel=0.01):
    """圆形/多边形塔顶的一圈城垛。"""
    out = []
    for i in range(count):
        a = phase + 2.0 * math.pi * i / count
        loc = (center[0] + math.cos(a) * radius, center[1] + math.sin(a) * radius,
               z + height / 2.0)
        out.append(box("%s_%02d" % (prefix, i), loc, (mw, thick, height), matname,
                       rot=(0.0, 0.0, a + math.pi / 2.0), bevel=bevel))
    return out


def _rotate_world_z(obj, deg):
    """绕世界 Z 轴旋转并应用（用于对齐游戏里城墙的朝向约定）。"""
    obj.rotation_euler[2] = math.radians(deg)
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.select_all(action="DESELECT")
    obj.select_set(True)
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=True)
    return obj


def join(parts, name):
    bpy.ops.object.select_all(action="DESELECT")
    for p in parts:
        p.select_set(True)
    bpy.context.view_layer.objects.active = parts[0]
    bpy.ops.object.join()
    obj = bpy.context.object
    obj.name = name
    obj.data.name = name
    bpy.context.scene.cursor.location = (0.0, 0.0, 0.0)
    bpy.ops.object.origin_set(type="ORIGIN_CURSOR")
    return obj


# ---------------------------------------------------------------- 手绘化：贴图材质 / 世界尺度 UV / 顶点色

def _textured_mat(name):
    """每个材质：无缝贴图 × 顶点色（Col）。"""
    if name in TEXTURES["mats"]:
        return TEXTURES["mats"][name]
    path = os.path.join(TEXTURES["dir"], name + ".jpg")
    if not os.path.exists(path):
        path = os.path.join(TEXTURES["dir"], name + ".png")
    if not os.path.exists(path):
        print("[medieval] 缺少贴图 %s，用纯色兜底" % path)
        return get_mat(name) if not TEXTURES["enabled"] else _fallback_mat(name)
    mat = bpy.data.materials.new("hp_" + name)
    mat.use_nodes = True
    nt = mat.node_tree
    bsdf = nt.nodes.get("Principled BSDF")
    image = bpy.data.images.load(path, check_existing=True)
    image.pack()

    tex = nt.nodes.new("ShaderNodeTexImage")
    tex.image = image
    tex.interpolation = "Linear"
    tex.extension = "REPEAT"
    tex.location = (-600, 200)
    uvn = nt.nodes.new("ShaderNodeUVMap")
    uvn.uv_map = "UVMap"
    uvn.location = (-820, 200)
    nt.links.new(uvn.outputs["UV"], tex.inputs["Vector"])

    vcol = nt.nodes.new("ShaderNodeVertexColor")
    vcol.layer_name = "Col"
    vcol.location = (-600, -60)

    mul = nt.nodes.new("ShaderNodeMixRGB")
    mul.blend_type = "MULTIPLY"
    mul.inputs["Fac"].default_value = 1.0
    mul.location = (-360, 80)
    nt.links.new(tex.outputs["Color"], mul.inputs["Color1"])
    nt.links.new(vcol.outputs["Color"], mul.inputs["Color2"])
    nt.links.new(mul.outputs["Color"], bsdf.inputs["Base Color"])
    bsdf.inputs["Roughness"].default_value = ROUGH.get(name, 0.78)
    bsdf.inputs["Metallic"].default_value = 0.0
    bsdf.inputs["Base Color"].default_value = (1.0, 1.0, 1.0, 1.0)
    mat.diffuse_color = (1.0, 1.0, 1.0, 1.0)
    TEXTURES["mats"][name] = mat
    return mat


def _fallback_mat(name):
    """贴图缺失时的纯色兜底材质。"""
    key = "__fb_" + name
    if key in _mats:
        return _mats[key]
    linear = tuple(_srgb_to_linear(c) for c in PALETTE[name]) + (1.0,)
    mat = bpy.data.materials.new(key)
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes.get("Principled BSDF")
    bsdf.inputs["Base Color"].default_value = linear
    bsdf.inputs["Roughness"].default_value = ROUGH.get(name, 0.8)
    mat.diffuse_color = linear
    _mats[key] = mat
    return mat


def assign_world_uv(obj):
    """按面法线做主平面投影，世界坐标 / UV_METERS 直接作为 UV（不取模，靠 REPEAT 平铺）。

    关键点：大面（5 米墙）和垛口的 UV 都按真实米数算，砖块大小才会一致；
    之前逐顶点取模会把大于贴图尺寸的面压缩，砖纹直接消失。
    """
    mesh = obj.data
    uv_layer = mesh.uv_layers.get("UVMap")
    if uv_layer is None:
        uv_layer = mesh.uv_layers.new(name="UVMap")
    matrix = obj.matrix_world
    rot = matrix.to_3x3()
    axes = ((1, 2), (0, 2), (0, 1))
    verts = mesh.vertices
    inv = 1.0 / UV_METERS
    for poly in mesh.polygons:
        n = rot @ poly.normal
        ax = max(range(3), key=lambda i: abs(n[i]))
        ua, va = axes[ax]
        for li in poly.loop_indices:
            co = matrix @ verts[mesh.loops[li].vertex_index].co
            uv_layer.data[li].uv = (co[ua] * inv, co[va] * inv)


def _hemisphere_dirs(count):
    """顶点法线空间里的半球采样方向（fibonacci 分布）。"""
    dirs = []
    golden = math.pi * (3.0 - math.sqrt(5.0))
    for i in range(count):
        z = 1.0 - (i + 0.5) / count
        r = math.sqrt(max(0.0, 1.0 - z * z))
        theta = golden * i
        dirs.append(Vector((math.cos(theta) * r, math.sin(theta) * r, z)))
    return dirs


def compute_vertex_ao(mesh, ray_count=16, distance=0.9):
    """用 BVH 从每个顶点半球方向打射线，估算顶点 AO（0=全黑，1=无遮挡）。"""
    from mathutils.bvhtree import BVHTree

    coords = [v.co.copy() for v in mesh.vertices]
    polys = [tuple(p.vertices) for p in mesh.polygons]
    bvh = BVHTree.FromPolygons(coords, polys)
    hemi = _hemisphere_dirs(ray_count)
    ao = []
    for vert in mesh.vertices:
        n = vert.normal
        if n.length < 1e-8:
            ao.append(1.0)
            continue
        n = n.normalized()
        helper = Vector((0.0, 0.0, 1.0)) if abs(n.z) < 0.9 else Vector((1.0, 0.0, 0.0))
        tangent = n.cross(helper).normalized()
        bitangent = n.cross(tangent).normalized()
        origin = vert.co + n * 0.006
        hits = 0
        for d in hemi:
            world_d = tangent * d.x + bitangent * d.y + n * d.z
            if bvh.ray_cast(origin, world_d, distance)[0] is not None:
                hits += 1
        ao.append(1.0 - hits / float(len(hemi)))
    return ao


def finish_handpainted_colors(obj):
    """把 AO + 每面随机明暗 + 法线假光照写进顶点色 Col（与贴图相乘）。"""
    mesh = obj.data
    ao = compute_vertex_ao(mesh)
    attr = mesh.color_attributes.new(name="Col", type="FLOAT_COLOR", domain="CORNER")
    verts = mesh.vertices
    loops = mesh.loops
    for poly in mesh.polygons:
        n = poly.normal
        # 每面一个稳定的随机亮度 + 冷暖偏移，模拟手绘上色时的笔触不均匀
        h = (poly.index * 2654435761) % 1000
        face_mul = 0.90 + 0.17 * (h / 999.0)
        warmth = ((poly.index * 1103515245) % 1000) / 999.0 - 0.5
        # 画出来的定向光（左上偏前），让模型即使平光也有手绘光照层次
        dir_light = 1.0 + 0.07 * (n.x * 0.42 - n.y * 0.55 + n.z * 0.72)
        for li in poly.loop_indices:
            vi = loops[li].vertex_index
            a = ao[vi]
            # AO 拉一点对比，让接缝和凹陷更明显
            a = min(1.0, max(0.0, (a - 0.22) / 0.78))
            nz = verts[vi].normal.z
            light = 1.0 + 0.10 * nz  # 假光照：朝上的面更亮，底面更暗
            # 逐顶点的小抖动：手绘上色时同一块面也会有深浅笔触
            vnoise = ((vi * 2246822519) % 1000) / 999.0
            vmul = 0.975 + 0.05 * vnoise
            shade = []
            for k in range(3):
                c = SHADOW_TINT[k] + (1.0 - SHADOW_TINT[k]) * a
                shade.append(c * face_mul * light * vmul * dir_light)
            shade[0] *= 1.0 + warmth * 0.05
            shade[2] *= 1.0 - warmth * 0.05
            attr.data[li].color = (
                min(1.0, max(0.0, shade[0])),
                min(1.0, max(0.0, shade[1])),
                min(1.0, max(0.0, shade[2])),
                1.0,
            )
    mesh.color_attributes.active_color_index = len(mesh.color_attributes) - 1
    mesh.color_attributes.render_color_index = len(mesh.color_attributes) - 1
    print("[medieval]   vertex colors: %d loops, ao avg=%.2f" % (len(mesh.loops), sum(ao) / len(ao)))


def apply_tier_style(obj):
    """按等级叠加结构件，让升级不只是换材质：
    Lv2 木构斜撑；Lv3 石基座 + 大转角扶壁 + 正面门廊；
    Lv4 四角塔楼；Lv5 塔楼加高 + 金色塔尖/饰带。"""
    if TIER < 2:
        return obj
    lo = Vector([min((obj.matrix_world @ Vector(c))[i] for c in obj.bound_box) for i in range(3)])
    hi = Vector([max((obj.matrix_world @ Vector(c))[i] for c in obj.bound_box) for i in range(3)])
    center = (lo + hi) / 2.0
    size = hi - lo
    prefix = obj.name + "_等级"
    is_compound = any(obj.name.startswith(n) for n in COMPOUND_BUILDINGS)
    parts = []
    if TIER >= 2 and not is_compound:
        # 木构斜撑：贴在四面墙上的 X 形支撑
        brace_len = size.y * 0.46
        # 前后墙的斜撑要在墙面（XZ 平面）内倾斜，绕 Y 轴转；侧墙绕 X 轴转
        for sy in (-1, 1):
            for sgn in (-1, 1):
                parts.append(box(prefix + "_斜撑_%d%d" % (sy, sgn),
                                 (center.x, center.y + size.z / 2.0 * 0.985 * sy, lo.z + size.y * 0.34),
                                 (0.10, 0.14, brace_len), "wood_dark",
                                 rot=(0.0, math.radians(32.0 * sgn), 0.0), bevel=0.0))
        for sx in (-1, 1):
            for sgn in (-1, 1):
                parts.append(box(prefix + "_侧斜撑_%d%d" % (sx, sgn),
                                 (center.x + size.x / 2.0 * 0.985 * sx, center.y, lo.z + size.y * 0.34),
                                 (0.14, 0.10, brace_len), "wood_dark",
                                 rot=(math.radians(32.0 * sgn), 0.0, 0.0), bevel=0.0))
    if TIER >= 3:
        parts.append(box(prefix + "_石基座", (center.x, center.y, lo.z + 0.12),
                         (size.x * 1.05, size.z * 1.05, 0.24), "stone_dark", bevel=0.02))
        for sx in (-1, 1):
            for sy in (-1, 1):
                parts.append(box(prefix + "_扶壁_%d%d" % (sx, sy),
                                 (center.x + size.x * 0.455 * sx,
                                  center.y + size.z * 0.455 * sy,
                                  lo.z + size.y * 0.30),
                                 (0.30, 0.30, size.y * 0.70), "stone_mid", bevel=0.02))
        # 正面门廊：四根石柱 + 斜雨棚（带庭院的建筑跳过，避免门廊落到院墙上）
        porch_y = center.y - size.z / 2.0 * 0.94
        if is_compound:
            porch_y = None
        if porch_y is not None:
            for sx in (-1.5, -0.5, 0.5, 1.5):
                parts.append(box(prefix + "_门廊柱_%.1f" % sx,
                                 (center.x + sx * size.x * 0.16, porch_y, lo.z + size.y * 0.26),
                                 (0.24, 0.24, size.y * 0.52), "stone_mid", bevel=0.015))
            parts.append(box(prefix + "_门廊顶", (center.x, porch_y - 0.35, lo.z + size.y * 0.55),
                             (size.x * 0.72, 1.30, 0.16), "team_shingle",
                             rot=(math.radians(18.0), 0.0, 0.0), bevel=0.02))
    if TIER >= 4:
        tower_h = size.y * (0.80 if TIER == 4 else 0.92)
        tower_r = 0.30 if TIER == 4 else 0.36
        for sx in (-1, 1):
            for sy in (-1, 1):
                tx = center.x + size.x * 0.42 * sx
                ty = center.y + size.z * 0.42 * sy
                parts.append(cyl(prefix + "_角塔_%d%d" % (sx, sy),
                                 (tx, ty, lo.z + tower_h * 0.5), tower_r, tower_h,
                                 "stone_light", verts=8))
                parts.append(cone(prefix + "_塔顶_%d%d" % (sx, sy),
                                  (tx, ty, lo.z + tower_h + 0.34), tower_r + 0.12, 0.72,
                                  "team_shingle", verts=8))
                if TIER >= 5:
                    parts.append(box(prefix + "_塔尖_%d%d" % (sx, sy),
                                     (tx, ty, lo.z + tower_h + 0.78), (0.12, 0.12, 0.22),
                                     "gold", bevel=0.0))
    if TIER >= 5 and not is_compound:
        for frac in (0.14,):
            bz = lo.z + size.y * frac
            parts.append(box(prefix + "_金带前", (center.x, center.y + size.z / 2.0 * 0.985,
                                                  bz), (size.x * 1.04, 0.07, 0.10), "gold",
                             bevel=0.0))
            parts.append(box(prefix + "_金带后", (center.x, center.y - size.z / 2.0 * 0.985,
                                                  bz), (size.x * 1.04, 0.07, 0.10), "gold",
                             bevel=0.0))
            parts.append(box(prefix + "_金带侧", (center.x + size.x / 2.0 * 0.985,
                                                  center.y, bz), (0.07, size.z * 1.04, 0.10),
                             "gold", bevel=0.0))
            parts.append(box(prefix + "_金带侧2", (center.x - size.x / 2.0 * 0.985,
                                                   center.y, bz), (0.07, size.z * 1.04, 0.10),
                             "gold", bevel=0.0))
    if not parts:
        return obj
    bpy.ops.object.select_all(action="DESELECT")
    obj.select_set(True)
    for part in parts:
        part.select_set(True)
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.join()
    bpy.context.scene.cursor.location = (0.0, 0.0, 0.0)
    bpy.ops.object.origin_set(type="ORIGIN_CURSOR")
    return bpy.context.object


def _make_rotor(parts, name, pivot):
    """把风车叶片等零件合成一个以轮毂为原点的子节点，供 Godot 运行时旋转。"""
    if not parts:
        return None
    obj = join(parts, name)
    bpy.context.scene.cursor.location = pivot
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.origin_set(type="ORIGIN_CURSOR")
    bpy.context.scene.cursor.location = (0.0, 0.0, 0.0)
    obj.name = name
    obj.data.name = name
    return obj


def _recenter_model(obj):
    """把模型原点移到"建筑+庭院"整体包围盒的中心（X/Y），底面保持 z=0。
    游戏里的实体原点、底环、血条都按模型原点算，这样庭院不会再跑到环外。"""
    meshes = [obj] + [c for c in obj.children_recursive if c.type == "MESH"]
    lo = Vector((1e9, 1e9, 1e9))
    hi = Vector((-1e9, -1e9, -1e9))
    for m in meshes:
        for corner in m.bound_box:
            w = m.matrix_world @ Vector(corner)
            for i in range(3):
                lo[i] = min(lo[i], w[i])
                hi[i] = max(hi[i], w[i])
    delta = Vector(((lo.x + hi.x) / 2.0, (lo.y + hi.y) / 2.0, lo.z))
    for m in meshes:
        m.data.transform(Matrix.Translation(-delta))


def export_glb(obj, path):
    """导出 GLB；如果新内容和旧文件完全一样，就不覆盖（保持 mtime，Godot 不会重导）"""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp_path = path + ".tmp.glb"
    bpy.ops.object.select_all(action="DESELECT")
    obj.select_set(True)
    # 可旋转子节点（仓库风车叶片）也要一起导出
    for child in obj.children_recursive:
        child.select_set(True)
    bpy.context.view_layer.objects.active = obj
    kwargs = dict(
        filepath=tmp_path,
        export_format="GLB",
        use_selection=True,
        export_apply=True,
        export_yup=True,
        export_cameras=False,
        export_lights=False,
        export_extras=False,
    )
    if TEXTURES["enabled"]:
        kwargs.update(
            # 贴图源本身就是 JPEG，AUTO 会直接内嵌原始字节，避免重编码
            export_image_format="AUTO",
            export_vertex_color="ACTIVE",
            export_all_vertex_colors=False,
        )
    try:
        bpy.ops.export_scene.gltf(**kwargs)
    except TypeError:
        kwargs.pop("export_all_vertex_colors", None)
        bpy.ops.export_scene.gltf(**kwargs)
    if os.path.exists(path):
        with open(tmp_path, "rb") as f_new, open(path, "rb") as f_old:
            unchanged = f_new.read() == f_old.read()
        if unchanged:
            os.remove(tmp_path)
            return False
    os.replace(tmp_path, path)
    print("[medieval] exported %s (%d verts)" % (path, len(obj.data.vertices)))
    return True


# ---------------------------------------------------------------- 模型：主堡

def build_castle_keep():
    p = []
    # 台基 + 主楼
    p.append(box("keep_plinth", (0, 0, 0.30), (5.60, 5.60, 0.60), "stone_dark", bevel=0.05))
    p.append(box("keep_body", (0, 0, 2.70), (4.80, 4.80, 4.20), "stone_light", bevel=0.04))
    p.append(box("keep_band1", (0, 0, 4.50), (5.10, 5.10, 0.30), "stone_mid", bevel=0.03))
    p.append(box("keep_upper", (0, 0, 6.50), (4.00, 4.00, 3.40), "stone_light", bevel=0.04))
    p.append(box("keep_band2", (0, 0, 8.20), (4.36, 4.36, 0.32), "stone_mid", bevel=0.03))
    # 主楼顶部城垛（整块厚度，读起来更像石砌女墙）
    half = 2.18
    for tag, axis, fixed in (("f", "x", -half), ("b", "x", half),
                             ("l", "y", -half), ("r", "y", half)):
        p += merlon_line("keep_mn_" + tag, axis, -half, half, fixed, 8.36,
                         0.70, 0.55, 0.50, 0.62, "stone_light", bevel=0.015)

    # 四角圆塔
    for sx in (-1, 1):
        for sy in (-1, 1):
            cx, cy = 2.15 * sx, 2.15 * sy
            tag = "%s%s" % ("l" if sx < 0 else "r", "b" if sy < 0 else "f")
            p.append(cyl("turret_" + tag, (cx, cy, 3.50), 0.62, 7.00, "stone_light", verts=12))
            p.append(cyl("turret_ring_a_" + tag, (cx, cy, 2.55), 0.68, 0.16, "stone_mid", verts=12))
            p.append(cyl("turret_ring_b_" + tag, (cx, cy, 5.05), 0.68, 0.16, "stone_mid", verts=12))
            p.append(cyl("turret_eave_" + tag, (cx, cy, 7.05), 0.80, 0.18, "wood_dark", verts=12))
            p.append(cone("turret_roof_" + tag, (cx, cy, 7.90), 0.88, 1.70, "team_shingle", verts=12))
            p.append(box("turret_finial_" + tag, (cx, cy, 8.82), (0.14, 0.14, 0.22), "gold", bevel=0.0))

    # 正门（-Y）：石框 + 木门 + 台阶
    p.append(box("door_frame", (0, -2.44, 1.85), (1.80, 0.34, 2.55), "stone_mid", bevel=0.03))
    p.append(box("door_wood", (0, -2.58, 1.62), (1.16, 0.22, 2.10), "wood_dark", bevel=0.02))
    p.append(box("door_iron_a", (0, -2.71, 1.30), (1.10, 0.06, 0.12), "metal", bevel=0.0))
    p.append(box("door_iron_b", (0, -2.71, 2.10), (1.10, 0.06, 0.12), "metal", bevel=0.0))
    p.append(box("step_a", (0, -3.05, 0.32), (1.90, 0.60, 0.64), "stone_mid", bevel=0.03))
    p.append(box("step_b", (0, -3.45, 0.16), (2.30, 0.55, 0.32), "stone_dark", bevel=0.03))

    # 窗（黑窗洞 + 石窗框）；normal 指向墙外，玻璃沿法线外移避免被石框包住
    def window(tag, loc, size, normal):
        p.append(box("win_frame_" + tag, loc,
                     (size[0] + 0.22, size[1] + 0.22, size[2] + 0.22),
                     "stone_mid", bevel=0.02))
        glass = tuple(loc[i] + normal[i] * 0.12 for i in range(3))
        p.append(box("win_glass_" + tag, glass, size, "window", bevel=0.0))

    window("f1", (-1.35, -2.40, 3.35), (0.46, 0.12, 1.05), (0.0, -1.0, 0.0))
    window("f2", (1.35, -2.40, 3.35), (0.46, 0.12, 1.05), (0.0, -1.0, 0.0))
    window("b1", (0.0, 2.40, 3.35), (0.46, 0.12, 1.05), (0.0, 1.0, 0.0))
    window("l1", (-2.40, 0.0, 3.35), (0.12, 0.46, 1.05), (-1.0, 0.0, 0.0))
    window("r1", (2.40, 0.0, 3.35), (0.12, 0.46, 1.05), (1.0, 0.0, 0.0))
    window("u1", (-1.15, -2.02, 6.70), (0.40, 0.12, 0.90), (0.0, -1.0, 0.0))
    window("u2", (1.15, -2.02, 6.70), (0.40, 0.12, 0.90), (0.0, -1.0, 0.0))
    window("u3", (0.0, 2.02, 6.70), (0.40, 0.12, 0.90), (0.0, 1.0, 0.0))

    # 旗杆 + 旗
    p.append(cyl("banner_pole", (1.10, 0.0, 9.55), 0.055, 1.90, "wood_dark", verts=8))
    p.append(box("banner_cloth", (1.68, 0.0, 10.05), (1.05, 0.06, 0.62), "team_cloth", bevel=0.0))
    p.append(box("banner_tip", (1.10, 0.0, 10.55), (0.12, 0.12, 0.16), "gold", bevel=0.0))

    return join(p, "主城")


# ---------------------------------------------------------------- 模型：箭塔

def build_arrow_tower():
    p = []
    p.append(cyl("tower_foot", (0, 0, 0.25), 1.48, 0.50, "stone_dark", verts=8))
    p.append(cyl("tower_shaft", (0, 0, 3.40), 1.25, 6.30, "stone_light", verts=8))
    p.append(cyl("tower_ring_a", (0, 0, 2.25), 1.32, 0.18, "stone_mid", verts=8))
    p.append(cyl("tower_ring_b", (0, 0, 4.55), 1.32, 0.18, "stone_mid", verts=8))
    p.append(cyl("tower_ring_c", (0, 0, 6.60), 1.32, 0.18, "stone_mid", verts=8))

    # 箭孔（八面各一处，两层）
    for i in range(8):
        a = 2.0 * math.pi * i / 8.0
        for k, zz in enumerate((3.1, 5.2)):
            p.append(box("slit_%d_%d" % (i, k),
                         (math.cos(a) * 1.27, math.sin(a) * 1.27, zz),
                         (0.17, 0.13, 0.80), "window",
                         rot=(0.0, 0.0, a + math.pi / 2.0), bevel=0.0))

    # 木挑台 + 栏杆
    p.append(cyl("balcony", (0, 0, 6.55), 1.80, 0.24, "wood_dark", verts=12))
    for i in range(10):
        a = 2.0 * math.pi * i / 10.0
        p.append(box("rail_post_%d" % i,
                     (math.cos(a) * 1.70, math.sin(a) * 1.70, 6.98),
                     (0.10, 0.10, 0.62), "wood", bevel=0.0))
    p.append(cyl("rail_top", (0, 0, 7.30), 1.72, 0.10, "wood", verts=12))

    # 上层箭室石台（屋顶直接盖在上面，不再塞一圈垛口，避免和挑台打架）
    p.append(cyl("deck", (0, 0, 7.00), 1.34, 0.95, "stone_light", verts=8))
    p.append(cyl("deck_band", (0, 0, 7.50), 1.42, 0.14, "stone_mid", verts=8))

    # 屋顶
    p.append(cyl("roof_eave", (0, 0, 7.60), 1.56, 0.16, "wood_dark", verts=8))
    p.append(cone("roof", (0, 0, 8.60), 1.52, 1.90, "team_shingle", verts=8))
    p.append(cyl("finial_pole", (0, 0, 9.85), 0.05, 0.55, "wood_dark", verts=8))
    p.append(box("finial_tip", (0, 0, 10.16), (0.13, 0.13, 0.18), "gold", bevel=0.0))

    # 门（-Y 面）
    p.append(box("tower_door_frame", (0, -1.26, 1.05), (1.05, 0.30, 1.75), "stone_mid", bevel=0.02))
    p.append(box("tower_door", (0, -1.36, 1.00), (0.66, 0.20, 1.45), "wood_dark", bevel=0.02))

    return join(p, "箭塔")


# ---------------------------------------------------------------- 模型：城墙

WALL_LEN = 2.00
WALL_THICK = 1.25  # 城墙加宽：炮台放在墙顶时才不会像悬空的大平台
WALL_BODY_TOP = 1.90
WALL_MERLON_H = 0.55


def _wall_run(prefix, length, thick, merlon_mw=0.46, merlon_gap=0.26):
    """沿 X 轴的墙段，原点在墙段中心底面。垛口是一整块厚度的单排女墙。"""
    p = []
    p.append(box(prefix + "_plinth", (0, 0, 0.20), (length + 0.04, thick + 0.30, 0.40),
                 "stone_dark", bevel=0.03))
    p.append(box(prefix + "_body", (0, 0, 1.15), (length, thick, 1.50), "stone_light",
                 bevel=0.03))
    p.append(box(prefix + "_cap", (0, 0, 1.97), (length, thick + 0.14, 0.14),
                 "team_cloth", bevel=0.02))
    p += merlon_line(prefix + "_mn", "x", -length / 2.0, length / 2.0, 0.0,
                     WALL_BODY_TOP + 0.07, merlon_mw, merlon_gap, thick,
                     WALL_MERLON_H, "stone_light", bevel=0.015)
    # 外墙箭孔（内外各一处，做出厚度感）
    for x in (-length * 0.30, length * 0.30):
        for side in (-1, 1):
            p.append(box("%s_slit_%.2f_%d" % (prefix, x, side),
                         (x, side * (thick / 2.0 + 0.02), 1.15),
                         (0.16, 0.12, 0.58), "window", bevel=0.0))
    # 阵营标识：墙顶压顶梁用阵营色，两侧挂阵营旗（不抬高包围盒，避免墙体被缩放变矮）
    for sy in (-1, 1):
        p.append(box(prefix + "_挂旗_%d" % sy, (0.0, sy * (thick / 2.0 + 0.04), 1.35),
                     (1.15, 0.06, 0.72), "team_cloth", bevel=0.0))
    return p


def build_wall_straight():
    p = _wall_run("wall", WALL_LEN, WALL_THICK)
    # 游戏里直墙默认沿 Z 轴摆放（未连接 X 方向邻居时 rotation.y=0），
    # 所以把模型长边从 Blender X 转到 Y（导出后即 Godot 的 -Z）。
    return _rotate_world_z(join(p, "城墙直段"), 90.0)


def build_wall_corner():
    """L 形拐角：方形角柱 + 两段短墙（沿 +X 与 +Y），墙顶垛口与直墙模块同高。"""
    p = []
    # 角柱（与短墙同高，避免出现阶梯状垛口）
    p.append(box("corner_plinth", (0, 0, 0.20), (1.30, 1.30, 0.40), "stone_dark", bevel=0.03))
    p.append(box("corner_body", (0, 0, 1.15), (0.96, 0.96, 1.50), "stone_light", bevel=0.03))
    p.append(box("corner_cap", (0, 0, 1.97), (1.12, 1.12, 0.14), "team_cloth", bevel=0.02))
    for sx in (-1, 1):
        p += merlon_line("corner_mx_%d" % sx, "x", -0.20, 0.20, sx * 0.45, 2.04,
                         0.52, 0.20, 0.22, WALL_MERLON_H, "stone_light", bevel=0.012)
    for sy in (-1, 1):
        p += merlon_line("corner_my_%d" % sy, "y", -0.20, 0.20, sy * 0.45, 2.04,
                         0.52, 0.20, 0.22, WALL_MERLON_H, "stone_light", bevel=0.012)

    # +X 方向短墙（从角柱体外沿向外）
    arm = 1.10
    inner = 0.48
    cx = inner + arm / 2.0
    p.append(box("armx_plinth", (cx, 0, 0.20), (arm + 0.02, WALL_THICK + 0.30, 0.40),
                 "stone_dark", bevel=0.03))
    p.append(box("armx_body", (cx, 0, 1.15), (arm, WALL_THICK, 1.50), "stone_light", bevel=0.03))
    p.append(box("armx_cap", (cx, 0, 1.97), (arm, WALL_THICK + 0.14, 0.14),
                 "stone_mid", bevel=0.02))
    p += merlon_line("armx_mn", "x", cx - arm / 2.0, cx + arm / 2.0, 0.0,
                     WALL_BODY_TOP + 0.07, 0.42, 0.26, WALL_THICK, WALL_MERLON_H,
                     "stone_light", bevel=0.012)

    # +Y 方向短墙
    cy = inner + arm / 2.0
    p.append(box("army_plinth", (0, cy, 0.20), (WALL_THICK + 0.30, arm + 0.02, 0.40),
                 "stone_dark", bevel=0.03))
    p.append(box("army_body", (0, cy, 1.15), (WALL_THICK, arm, 1.50), "stone_light", bevel=0.03))
    p.append(box("army_cap", (0, cy, 1.97), (WALL_THICK + 0.14, arm, 0.14),
                 "stone_mid", bevel=0.02))
    p += merlon_line("army_mn", "y", cy - arm / 2.0, cy + arm / 2.0, 0.0,
                     WALL_BODY_TOP + 0.07, 0.42, 0.26, WALL_THICK, WALL_MERLON_H,
                     "stone_light", bevel=0.012)

    # 阵营标识：压顶 + 两面挂旗（与直墙一致）
    p.append(box("城角_挂旗_x", (0.0, -0.52, 1.35), (1.00, 0.06, 0.72), "team_cloth", bevel=0.0))
    p.append(box("城角_挂旗_y", (-0.52, 0.0, 1.35), (0.06, 1.00, 0.72), "team_cloth", bevel=0.0))
    return _rotate_world_z(join(p, "城墙拐角"), -90.0)


# ---------------------------------------------------------------- 模型：民房

def build_house():
    p = []
    # 石基 + 灰泥墙
    p.append(box("house_base", (0, 0, 0.22), (4.20, 3.20, 0.44), "stone_dark", bevel=0.04))
    p.append(box("house_wall", (0, 0, 1.60), (3.80, 2.90, 2.32), "plaster", bevel=0.03))

    # 木构框架：角柱 + 横梁
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("post_%d%d" % (sx, sy), (1.78 * sx, 1.33 * sy, 1.60),
                         (0.20, 0.20, 2.32), "wood_dark", bevel=0.015))
    p.append(box("beam_front_top", (0, -1.40, 2.66), (3.86, 0.18, 0.20), "wood_dark", bevel=0.015))
    p.append(box("beam_back_top", (0, 1.40, 2.66), (3.86, 0.18, 0.20), "wood_dark", bevel=0.015))
    p.append(box("beam_left_top", (-1.86, 0, 2.66), (0.18, 3.00, 0.20), "wood_dark", bevel=0.015))
    p.append(box("beam_right_top", (1.86, 0, 2.66), (0.18, 3.00, 0.20), "wood_dark", bevel=0.015))
    p.append(box("beam_front_mid", (0, -1.40, 1.30), (3.86, 0.16, 0.16), "wood_dark", bevel=0.012))
    # 正面木构斜撑（半木结构的辨识特征）
    for sx in (-1, 1):
        p.append(box("brace_front_%d" % sx, (1.12 * sx, -1.44, 1.98), (0.11, 0.14, 1.30),
                     "wood_dark", rot=(0.0, math.radians(38.0 * sx), 0.0), bevel=0.0))

    # 三角山墙（±X）
    gable = [(-1.45, 2.72), (1.45, 2.72), (0.0, 3.92)]
    p.append(extrude_yz("gable_l", -1.90, -1.72, gable, "plaster"))
    p.append(extrude_yz("gable_r", 1.72, 1.90, gable, "plaster"))
    # 双坡茅草屋顶（脊沿 X），山墙只用斜撑装饰，不做外露斜撑避免穿透屋面

    # 双坡茅草屋顶（脊沿 X）
    ridge_z, eave_z, eave_y = 3.98, 2.72, 1.62
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        cy = sy * eave_y / 2.0
        cz = (ridge_z + eave_z) / 2.0
        # 沿板厚方向抬一点，避免和墙体穿插
        p.append(box("roof_%d" % sy, (0, cy, cz + 0.07),
                     (4.34, slope, 0.16), "team_shingle",
                     rot=(math.radians(-math.degrees(ang)) if sy > 0 else math.radians(math.degrees(ang)),
                          0.0, 0.0), bevel=0.02))
    p.append(box("ridge_beam", (0, 0, 4.02), (4.40, 0.22, 0.20), "wood_dark", bevel=0.02))

    # 烟囱
    p.append(box("chimney", (1.05, 0.30, 3.70), (0.58, 0.58, 2.60), "stone_mid", bevel=0.03))
    p.append(box("chimney_cap", (1.05, 0.30, 5.06), (0.72, 0.72, 0.16), "stone_dark", bevel=0.02))

    # 门 + 石阶
    p.append(box("house_door_frame", (0, -1.48, 1.30), (1.14, 0.18, 1.96), "wood_dark", bevel=0.02))
    p.append(box("house_door", (0, -1.56, 1.26), (0.86, 0.10, 1.72), "wood", bevel=0.015))
    p.append(box("house_step", (0, -1.90, 0.16), (1.40, 0.55, 0.32), "stone_mid", bevel=0.02))

    # 窗（正面两扇，带窗框和窗板）
    for sx in (-1, 1):
        x = 1.05 * sx
        p.append(box("hwin_frame_%d" % sx, (x, -1.46, 1.85), (0.68, 0.14, 0.80),
                     "wood_dark", bevel=0.015))
        p.append(box("hwin_glass_%d" % sx, (x, -1.54, 1.85), (0.52, 0.08, 0.64),
                     "window", bevel=0.0))
        p.append(box("hwin_shutter_%d" % sx, (x + 0.42 * sx, -1.47, 1.85),
                     (0.22, 0.10, 0.76), "wood", bevel=0.012))
    # 侧窗
    for sy in (-1, 1):
        p.append(box("hwin_side_%d" % sy, (-1.90, 0.55 * sy, 1.90), (0.12, 0.62, 0.70),
                     "wood_dark", bevel=0.012))
        p.append(box("hwin_side_g_%d" % sy, (-1.98, 0.55 * sy, 1.90), (0.06, 0.46, 0.54),
                     "window", bevel=0.0))

    # 小院：木栅栏 + 菜圃 + 柴堆，让民房更容易和仓库区分
    yard_front = -4.15
    yard_back = -1.55
    yard_mid = (yard_front + yard_back) / 2.0
    yard_depth = yard_back - yard_front
    p.append(box("民居_院地", (0, yard_mid, 0.08), (4.30, yard_depth, 0.16), "soil",
                 bevel=0.02))
    for sx in (-1, 1):
        for i in range(3):
            y = yard_front + 0.3 + i * (yard_depth - 0.6) / 2.0
            p.append(box("民居_栅柱_%d_%d" % (sx, i), (2.05 * sx, y, 0.55),
                         (0.12, 0.12, 0.90), "wood_dark", bevel=0.0))
        p.append(box("民居_栅杆_%d" % sx, (2.05 * sx, yard_mid, 0.85), (0.09, yard_depth, 0.09),
                     "wood", bevel=0.0))
    p.append(box("民居_菜圃土", (0.90, yard_mid, 0.18), (1.70, yard_depth - 0.3, 0.20),
                 "soil", bevel=0.02))
    for i in range(4):
        xx = 0.30 + i * 0.40
        p.append(box("民居_菜苗_%d" % i, (xx, yard_mid, 0.32), (0.24, yard_depth - 0.4, 0.20),
                     "crop", bevel=0.03))
    # 柴堆
    for i in range(4):
        p.append(cyl("民居_柴_%d" % i, (-1.55, yard_mid + 0.30 - i * 0.18, 0.16 + (i % 2) * 0.16),
                     0.09, 0.90, "wood", verts=6, rot=(0.0, math.pi / 2.0, 0.0)))
    p.append(cyl("民居_院水桶", (-1.50, yard_front + 0.45, 0.42), 0.22, 0.55, "wood", verts=10))
    return join(p, "民居")


# ---------------------------------------------------------------- 模型：兵营

def build_barracks():
    p = []
    p.append(box("bar_plinth", (0, 0, 0.20), (7.20, 4.80, 0.40), "stone_dark", bevel=0.04))
    p.append(box("bar_body", (0, 0, 1.90), (6.80, 4.40, 3.00), "plaster", bevel=0.03))
    # 石砌转角
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("bar_quoin_%d%d" % (sx, sy), (3.30 * sx, 2.10 * sy, 1.90),
                         (0.52, 0.52, 3.00), "stone_light", bevel=0.02))
    # 木构框架
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("bar_post_%d%d" % (sx, sy), (3.30 * sx, 2.10 * sy, 1.90),
                         (0.22, 0.22, 3.10), "wood_dark", bevel=0.012))
    for sy in (-1, 1):
        p.append(box("bar_beam_%d" % sy, (0, 2.24 * sy, 3.34), (6.90, 0.20, 0.22),
                     "wood_dark", bevel=0.012))
        p.append(box("bar_beam_mid_%d" % sy, (0, 2.24 * sy, 2.05), (6.90, 0.18, 0.18),
                     "wood_dark", bevel=0.012))
    for sx in (-1, 1):
        p.append(box("bar_beam_side_%d" % sx, (3.44 * sx, 0, 3.34), (0.20, 4.50, 0.22),
                     "wood_dark", bevel=0.012))
        # 前脸斜撑
        p.append(box("bar_brace_%d" % sx, (0.95 * sx, -2.28, 2.72), (0.12, 0.14, 1.25),
                     "wood_dark", rot=(0.0, math.radians(-38.0 * sx), 0.0), bevel=0.0))
    # 山墙 + 石板屋顶
    gable = [(-2.20, 3.40), (2.20, 3.40), (0.0, 4.95)]
    p.append(extrude_yz("bar_gable_l", -3.40, -3.20, gable, "plaster", bevel=0.02))
    p.append(extrude_yz("bar_gable_r", 3.20, 3.40, gable, "plaster", bevel=0.02))
    ridge_z, eave_z, eave_y = 5.05, 3.40, 1.95
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        p.append(box("bar_roof_%d" % sy, (0, sy * eave_y / 2.0,
                                          (ridge_z + eave_z) / 2.0 + 0.06),
                     (7.55, slope, 0.16), "team_shingle",
                     rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.02))
    p.append(box("bar_ridge", (0, 0, ridge_z), (7.62, 0.24, 0.18), "wood_dark", bevel=0.02))
    p += roof_hatch("兵营_天窗L", -1.75, 0.0, ridge_z - 0.20)
    p += roof_hatch("兵营_天窗R", 1.75, 0.0, ridge_z - 0.20)
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("兵营_钟柱_%d%d" % (sx, sy), (0.36 * sx, 0.36 * sy, 5.65),
                         (0.10, 0.10, 0.90), "wood_dark", bevel=0.0))
    p.append(cone("兵营_钟顶", (0, 0, 6.30), 0.78, 0.70, "team_shingle", verts=4,
                  rot=(0.0, 0.0, math.pi / 4.0)))
    p.append(cyl("兵营_铜钟", (0, 0, 5.85), 0.20, 0.32, "gold", verts=8))

    # 双开木门
    p.append(box("bar_door_frame", (0, -2.34, 1.65), (1.95, 0.22, 2.60), "wood_dark", bevel=0.02))
    for sx in (-1, 1):
        p.append(box("bar_door_%d" % sx, (0.44 * sx, -2.42, 1.55), (0.80, 0.14, 2.30),
                     "wood", bevel=0.015))
        p.append(box("bar_door_iron_%d" % sx, (0.44 * sx, -2.50, 1.10), (0.74, 0.06, 0.10),
                     "metal", bevel=0.0))
    # 正面窗
    for sx in (-1, 1):
        for sy in (-1, 1):
            x = 2.55 * sx
            p.append(box("bar_win_frame_%d%d" % (sx, sy), (x, 2.24 * sy, 2.35),
                         (0.62, 0.16, 0.82), "wood_dark", bevel=0.012))
            p.append(box("bar_win_glass_%d%d" % (sx, sy), (x, 2.34 * sy, 2.35),
                         (0.46, 0.06, 0.66), "window", bevel=0.0))
    # 侧窗
    for sx in (-1, 1):
        p.append(box("bar_swin_frame_%d" % sx, (3.46 * sx, 0.0, 2.35), (0.14, 0.66, 0.82),
                     "wood_dark", bevel=0.012))
        p.append(box("bar_swin_glass_%d" % sx, (3.55 * sx, 0.0, 2.35), (0.06, 0.48, 0.66),
                     "window", bevel=0.0))
    # 门旁旗帜 + 墙上的盾
    for sx in (-1, 1):
        p.append(cyl("bar_pole_%d" % sx, (2.95 * sx, -2.62, 1.75), 0.055, 3.20, "wood_dark", verts=8))
        p.append(box("bar_flag_%d" % sx, (2.95 * sx + 0.44, -2.62, 3.05),
                     (0.82, 0.06, 0.52), "team_cloth", bevel=0.0))
        p.append(box("bar_shield_%d" % sx, (1.55 * sx, -2.32, 2.30),
                     (0.40, 0.10, 0.52), "metal", bevel=0.02))
    # 庭院：前场围墙 + 操练道具，整体占地接近正方形，远看更容易辨认
    yard_front = -4.70
    yard_back = -2.45
    yard_mid = (yard_front + yard_back) / 2.0
    yard_depth = yard_back - yard_front
    p.append(box("兵营_庭院地面", (0, yard_mid, 0.10), (7.20, yard_depth, 0.20),
                 "stone_mid", bevel=0.02))
    for sx in (-1, 1):
        p.append(box("兵营_院墙侧_%d" % sx, (3.42 * sx, yard_mid, 0.58),
                     (0.36, yard_depth, 1.16), "stone_light", bevel=0.02))
        p += merlon_line("兵营_院垛侧_%d" % sx, "y", yard_front + 0.30, yard_back - 0.30,
                         3.42 * sx, 1.16, 0.46, 0.30, 0.26, 0.40, "stone_light")
    for sx in (-1, 1):
        p.append(box("兵营_院墙前_%d" % sx, (2.10 * sx, yard_front, 0.58),
                     (3.00, 0.36, 1.16), "stone_light", bevel=0.02))
        p += merlon_line("兵营_院垛前_%d" % sx, "x", 0.62 * sx, 3.58 * sx, yard_front,
                         1.16, 0.46, 0.30, 0.26, 0.40, "stone_light")
    for sx in (-1, 1):
        p.append(box("兵营_院门柱_%d" % sx, (0.55 * sx, yard_front, 0.80),
                     (0.30, 0.44, 1.60), "stone_mid", bevel=0.02))
    p.append(box("兵营_院门梁", (0, yard_front, 1.62), (1.60, 0.40, 0.26),
                 "wood_dark", bevel=0.0))
    # 兵器架（长枪/剑）
    for sx in (-1, 1):
        p.append(box("兵营_兵器架柱_%d" % sx, (-2.30 + 1.10 * sx, yard_front + 1.35, 0.75),
                     (0.14, 0.14, 1.50), "wood_dark", bevel=0.0))
    p.append(box("兵营_兵器架横", (-1.75, yard_front + 1.35, 1.42), (2.60, 0.12, 0.12),
                 "wood", bevel=0.0))
    for i in range(5):
        x = -2.80 + i * 0.53
        p.append(box("兵营_长枪_%d" % i, (x, yard_front + 1.35, 1.95),
                     (0.07, 0.07, 1.60), "wood", bevel=0.0))
        p.append(box("兵营_枪头_%d" % i, (x, yard_front + 1.35, 2.82),
                     (0.11, 0.11, 0.28), "metal", bevel=0.0))
    # 训练木桩
    p.append(box("兵营_木桩", (2.30, yard_front + 1.45, 0.95), (0.20, 0.20, 1.70),
                 "wood_dark", bevel=0.0))
    p.append(box("兵营_木桩横臂", (2.30, yard_front + 1.45, 1.55), (1.30, 0.16, 0.16),
                 "wood", bevel=0.0))
    p.append(box("兵营_木桩草身", (2.30, yard_front + 1.45, 1.05), (0.52, 0.42, 0.62),
                 "thatch", bevel=0.04))
    # 耙子（靠在侧面院墙上）
    p.append(cyl("兵营_耙子柄", (3.10, yard_front + 0.55, 0.85), 0.045, 1.70, "wood_dark",
                 verts=6, rot=(math.radians(-16.0), 0.0, 0.0)))
    p.append(box("兵营_耙子横梁", (3.10, yard_front + 0.78, 0.10), (0.95, 0.09, 0.09),
                 "wood", bevel=0.0))
    for i in range(6):
        p.append(box("兵营_耙齿_%d" % i, (2.68 + i * 0.165, yard_front + 0.78, 0.035),
                     (0.05, 0.05, 0.20), "metal", bevel=0.0))
    # 草垛与水桶
    for i, x in enumerate((-3.05, -2.55)):
        p.append(box("兵营_草垛_%d" % i, (x, yard_front + 0.62, 0.48), (0.70, 0.60, 0.62),
                     "thatch", bevel=0.04))
    p.append(cyl("兵营_水桶", (-0.45, yard_front + 0.55, 0.55), 0.28, 0.70, "wood", verts=10))
    return join(p, "兵营")


# ---------------------------------------------------------------- 模型：磨坊

def frustum(name, loc, r1, r2, depth, matname, verts=8, rot=(0.0, 0.0, 0.0)):
    bpy.ops.mesh.primitive_cone_add(
        vertices=verts, radius1=r1, radius2=r2, depth=depth,
        location=loc, rotation=rot, end_fill_type="NGON",
    )
    obj = bpy.context.object
    obj.name = name
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=True)
    return _assign(obj, matname, 0.0)


def build_windmill():
    p = []
    p.append(cyl("mill_base", (0, 0, 0.40), 2.10, 0.80, "stone_dark", verts=8))
    p.append(frustum("mill_tower", (0, 0, 3.70), 1.85, 1.45, 5.80, "stone_light", verts=8))
    for i, z in enumerate((2.30, 4.30, 6.10)):
        r = 1.80 if z < 4.0 else 1.64
        p.append(cyl("mill_ring_%d" % i, (0, 0, z), r, 0.16, "stone_mid", verts=8))
    # 挑台 + 栏杆
    p.append(cyl("mill_gallery", (0, 0, 5.10), 2.05, 0.18, "wood_dark", verts=12))
    for i in range(10):
        a = 2.0 * math.pi * i / 10.0
        p.append(box("mill_rail_%d" % i, (math.cos(a) * 1.95, math.sin(a) * 1.95, 5.50),
                     (0.10, 0.10, 0.62), "wood", bevel=0.0))
    p.append(cyl("mill_rail_top", (0, 0, 5.82), 1.97, 0.10, "wood", verts=12))
    # 顶帽
    p.append(box("mill_cap_band", (0, 0, 6.68), (3.10, 3.10, 0.24), "wood_dark", bevel=0.02))
    p.append(cone("mill_cap", (0, 0, 7.56), 2.10, 1.60, "team_shingle", verts=8))
    p.append(cyl("mill_finial", (0, 0, 8.50), 0.06, 0.55, "gold", verts=8))
    # 门 + 小窗
    p.append(box("mill_door_frame", (0, -1.90, 1.30), (1.20, 0.30, 2.00), "stone_mid", bevel=0.02))
    p.append(box("mill_door", (0, -2.00, 1.26), (0.90, 0.18, 1.70), "wood_dark", bevel=0.02))
    for i in range(4):
        a = math.pi * 0.25 + math.pi * 0.5 * i
        p.append(box("mill_win_%d" % i, (math.cos(a) * 1.62, math.sin(a) * 1.62, 3.90),
                     (0.22, 0.14, 0.52), "window",
                     rot=(0.0, 0.0, a + math.pi / 2.0), bevel=0.0))
    # 叶轮（面向 -Y）
    hub = Vector((0.0, -1.95, 6.90))
    p.append(cyl("mill_hub", (hub.x, hub.y, hub.z), 0.24, 0.62, "wood_dark", verts=8,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("mill_axle", (0, -1.70, 6.90), 0.10, 0.70, "metal", verts=8,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    for k in range(4):
        a = math.pi * 0.25 + math.pi * 0.5 * k
        d = Vector((math.sin(a), 0.0, math.cos(a)))
        c = hub + d * 1.55
        p.append(box("mill_spar_%d" % k, (c.x, hub.y, c.z), (0.16, 0.10, 3.20),
                     "wood_dark", rot=(0.0, a, 0.0), bevel=0.0))
        sail_c = c + Vector((math.cos(a) * 0.52, 0.0, -math.sin(a) * 0.52))
        p.append(box("mill_sail_%d" % k, (sail_c.x, hub.y + 0.05, sail_c.z),
                     (0.92, 0.06, 2.40), "plaster", rot=(0.0, a, 0.0), bevel=0.0))
    return join(p, "风车磨坊")


# ---------------------------------------------------------------- 模型：市场

def build_market():
    p = []
    p.append(box("mkt_plinth", (0, 0, 0.14), (5.90, 4.90, 0.28), "stone_mid", bevel=0.03))
    for x in (-2.30, 0.0, 2.30):
        for y in (-1.95, 1.95):
            p.append(box("mkt_post_%d_%d" % (int(x * 10), int(y * 10)), (x, y, 1.60),
                         (0.22, 0.22, 2.90), "wood", bevel=0.012))
    # 背墙 + 货台
    p.append(box("mkt_back", (0, 1.95, 1.35), (5.00, 0.18, 2.50), "wood", bevel=0.02))
    p.append(box("mkt_counter", (0, -0.95, 0.72), (4.60, 0.64, 1.05), "wood", bevel=0.02))
    p.append(box("mkt_counter_top", (0, -0.95, 1.30), (4.72, 0.78, 0.12), "wood_dark", bevel=0.012))
    for sx in (-1, 1):
        p.append(box("mkt_counter_side_%d" % sx, (2.30 * sx, -0.95, 0.72),
                     (0.22, 0.64, 1.05), "wood_dark", bevel=0.012))
    # 条纹雨棚（两坡，红布 / 麻布交替）
    ridge_z, eave_z, eave_y = 3.45, 2.85, 2.10
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    n_strip = 8
    strip_w = 5.90 / n_strip
    for sy in (-1, 1):
        for i in range(n_strip):
            x = -5.90 / 2.0 + strip_w / 2.0 + i * strip_w
            p.append(box("mkt_awn_%d_%d" % (sy, i), (x, sy * eave_y / 2.0,
                                                     (ridge_z + eave_z) / 2.0 + 0.04),
                         (strip_w + 0.02, slope, 0.07),
                         "team_cloth" if i % 2 == 0 else "plaster",
                         rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.0))
    p.append(box("mkt_ridge", (0, 0, ridge_z), (5.98, 0.20, 0.16), "wood_dark", bevel=0.012))
    # 货物：木箱 / 桶 / 麻袋
    p.append(box("mkt_crate_a", (-1.70, 0.35, 0.62), (0.85, 0.80, 0.80), "wood", bevel=0.02))
    p.append(box("mkt_crate_b", (-0.75, 0.40, 0.55), (0.70, 0.70, 0.65), "wood", bevel=0.02))
    p.append(box("mkt_crate_c", (-1.70, 0.35, 1.20), (0.70, 0.70, 0.55), "wood_dark", bevel=0.02))
    for i, x in enumerate((0.55, 1.25)):
        p.append(cyl("mkt_barrel_%d" % i, (x, 1.25, 0.55), 0.34, 0.85, "wood", verts=10))
        p.append(cyl("mkt_barrel_ring_%d_%d" % (i, 0), (x, 1.25, 0.75), 0.355, 0.07, "metal", verts=10))
        p.append(cyl("mkt_barrel_ring_%d_%d" % (i, 1), (x, 1.25, 0.35), 0.355, 0.07, "metal", verts=10))
    for i, x in enumerate((1.70, 2.10)):
        p.append(box("mkt_sack_%d" % i, (x, 0.45, 0.62), (0.48, 0.42, 0.60), "plaster", bevel=0.03))
    # 摊位招牌
    p.append(box("mkt_sign_board", (-2.30, -1.70, 2.20), (0.10, 0.80, 0.55),
                 "banner_red", bevel=0.0))
    p.append(box("mkt_sign_arm", (-2.30, -1.35, 2.52), (0.10, 0.70, 0.08), "wood_dark", bevel=0.0))
    return join(p, "集市")


# ---------------------------------------------------------------- 模型：教堂

def build_chapel():
    p = []
    # 中殿（山墙在 ±X，屋脊沿 X）
    p.append(box("chap_plinth", (0.35, 0, 0.20), (6.10, 4.60, 0.40), "stone_dark", bevel=0.04))
    p.append(box("chap_body", (0.35, 0, 2.10), (5.60, 4.00, 3.40), "stone_light", bevel=0.03))
    p.append(box("chap_band", (0.35, 0, 3.80), (5.70, 4.10, 0.20), "stone_mid", bevel=0.02))
    # 扶壁
    for x in (-1.85, 0.55, 2.55):
        for sy in (-1, 1):
            p.append(box("chap_butt_%.2f_%d" % (x, sy), (x, 2.10 * sy, 1.90),
                         (0.40, 0.55, 3.00), "stone_mid", bevel=0.02))
    # 山墙 + 石板双坡屋顶
    gable = [(-2.10, 3.90), (2.10, 3.90), (0.0, 5.40)]
    p.append(extrude_yz("chap_gable_l", -2.45, -2.28, gable, "stone_light", bevel=0.02))
    p.append(extrude_yz("chap_gable_r", 2.98, 3.15, gable, "stone_light", bevel=0.02))
    ridge_z, eave_z, eave_y = 5.52, 3.90, 2.15
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        p.append(box("chap_roof_%d" % sy, (0.35, sy * eave_y / 2.0,
                                           (ridge_z + eave_z) / 2.0 + 0.06),
                     (6.40, slope, 0.16), "team_shingle",
                     rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.02))
    p.append(box("chap_ridge", (0.35, 0, ridge_z), (6.46, 0.22, 0.18), "wood_dark", bevel=0.02))

    # 钟塔（-X 端）
    tx = -2.30
    p.append(box("chap_tower_plinth", (tx, 0, 0.20), (2.55, 2.55, 0.40), "stone_dark", bevel=0.03))
    p.append(box("chap_tower", (tx, 0, 4.30), (2.10, 2.10, 7.80), "stone_light", bevel=0.03))
    for z in (2.60, 5.10, 7.30):
        p.append(box("chap_tower_band_%d" % int(z * 10), (tx, 0, z), (2.26, 2.26, 0.20),
                     "stone_mid", bevel=0.02))
    # 钟塔窗（四面）
    for i in range(4):
        a = math.pi * 0.5 * i
        nx, ny = math.cos(a), math.sin(a)
        p.append(box("chap_belfry_%d" % i, (tx + nx * 1.06, ny * 1.06, 8.05),
                     (0.44 if abs(nx) < 0.5 else 0.14, 0.44 if abs(ny) < 0.5 else 0.14, 1.05),
                     "window", rot=(0.0, 0.0, a), bevel=0.0))
    # 尖顶 + 十字
    p.append(cone("chap_spire", (tx, 0, 9.85), 1.72, 2.70, "team_shingle", verts=4,
                  rot=(0.0, 0.0, math.pi / 4.0)))
    p.append(cyl("chap_finial", (tx, 0, 11.35), 0.05, 0.55, "gold", verts=8))
    p.append(box("chap_cross_v", (tx, 0, 11.80), (0.10, 0.10, 0.55), "gold", bevel=0.0))
    p.append(box("chap_cross_h", (tx, 0, 11.88), (0.42, 0.10, 0.10), "gold", bevel=0.0))
    # 玫瑰窗
    p.append(cyl("chap_rose_ring", (tx, -1.10, 5.40), 0.60, 0.16, "gold", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("chap_rose_glass", (tx, -1.18, 5.40), 0.46, 0.10, "window", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    # 大门（+X 端山墙下的拱门）
    p.append(box("chap_door_frame", (3.02, 0, 1.75), (0.30, 1.60, 2.90), "stone_mid", bevel=0.02))
    p.append(box("chap_door", (3.10, 0, 1.55), (0.20, 1.15, 2.40), "wood_dark", bevel=0.02))
    p.append(cyl("chap_door_arch", (3.08, 0, 2.85), 0.58, 0.28, "stone_mid", verts=12,
                 rot=(0.0, math.pi / 2.0, 0.0)))
    for sy in (-1, 1):
        p.append(box("chap_door_iron_%d" % sy, (3.13, 0.35 * sy, 1.40),
                     (0.06, 0.42, 0.12), "metal", bevel=0.0))
    # 侧窗（高窄）
    for x in (-0.60, 1.45):
        for sy in (-1, 1):
            p.append(box("chap_win_frame_%.2f_%d" % (x, sy), (x, 2.14 * sy, 2.55),
                         (0.52, 0.18, 1.35), "stone_mid", bevel=0.012))
            p.append(box("chap_win_glass_%.2f_%d" % (x, sy), (x, 2.24 * sy, 2.55),
                         (0.34, 0.06, 1.15), "window", bevel=0.0))
    return join(p, "礼拜堂")


# ---------------------------------------------------------------- 模型：城门

def build_gatehouse():
    p = []
    p.append(box("gate_plinth", (0, 0, 0.20), (7.60, 2.30, 0.40), "stone_dark", bevel=0.04))
    # 两侧塔楼
    for sx in (-1, 1):
        cx = 3.05 * sx
        p.append(box("gate_tower_%d" % sx, (cx, 0, 2.90), (1.90, 1.90, 5.40),
                     "stone_light", bevel=0.04))
        p.append(box("gate_tower_band_%d" % sx, (cx, 0, 4.30), (2.06, 2.06, 0.24),
                     "stone_mid", bevel=0.02))
        for sy in (-1, 1):
            p += merlon_line("gate_mnx_%d%d" % (sx, sy), "x", cx - 0.88, cx + 0.88,
                             0.88 * sy, 5.62, 0.56, 0.34, 0.28, 0.58, "stone_light")
            p += merlon_line("gate_mny_%d%d" % (sx, sy), "y", -0.88, 0.88,
                             cx + 0.88 * sy, 5.62, 0.56, 0.34, 0.28, 0.58, "stone_light")
        # 塔上箭孔
        for z in (2.20, 3.60):
            p.append(box("gate_slit_%d_%d" % (sx, int(z * 10)), (cx, -0.96, z),
                         (0.18, 0.12, 0.62), "window", bevel=0.0))
    # 中间门楼：两侧门垛 + 过梁
    for sx in (-1, 1):
        p.append(box("gate_pier_%d" % sx, (1.55 * sx, 0, 2.45), (1.10, 1.70, 4.50),
                     "stone_light", bevel=0.03))
    p.append(box("gate_lintel", (0, 0, 4.20), (2.20, 1.70, 1.20), "stone_light", bevel=0.03))
    p.append(box("gate_walk", (0, 0, 4.86), (4.60, 1.90, 0.16), "stone_mid", bevel=0.02))
    for sy in (-1, 1):
        p += merlon_line("gate_mnc_%d" % sy, "x", -2.10, 2.10, 0.80 * sy,
                         4.96, 0.55, 0.36, 0.26, 0.56, "stone_light")
    # 门洞内部压暗
    p.append(box("gate_tunnel", (0, 0.82, 1.95), (2.20, 0.16, 3.30), "window", bevel=0.0))
    # 吊闸（铁栅）
    for i in range(6):
        x = -1.00 + i * 0.40
        p.append(box("gate_bar_%d" % i, (x, -0.72, 1.95), (0.09, 0.12, 3.30), "metal", bevel=0.0))
    for i, z in enumerate((0.65, 1.95, 3.25)):
        p.append(box("gate_bar_h_%d" % i, (0, -0.72, z), (2.10, 0.12, 0.10), "metal", bevel=0.0))
    # 两扇开启的城门
    for sx in (-1, 1):
        p.append(box("gate_door_%d" % sx, (1.12 * sx, -1.05, 1.55), (0.92, 0.14, 2.70),
                     "wood_dark", rot=(0.0, 0.0, math.radians(28.0 * sx)), bevel=0.02))
        p.append(box("gate_door_iron_%d" % sx, (1.12 * sx, -1.12, 1.10),
                     (0.84, 0.06, 0.10), "metal", rot=(0.0, 0.0, math.radians(28.0 * sx)),
                     bevel=0.0))
    # 门前石路
    p.append(box("gate_path", (0, -1.65, 0.14), (4.20, 1.70, 0.28), "stone_mid", bevel=0.02))
    return join(p, "城门楼")


# ---------------------------------------------------------------- 模型：水井

def walled_yard(prefix, half_w, front, back, mat="stone_light", wall_h=1.05,
                floor_mat="stone_mid"):
    """前院：地面 + 三面矮墙 + 城垛 + 院门，院门朝 -Y。"""
    parts = []
    depth = back - front
    mid = (front + back) / 2.0
    parts.append(box(prefix + "_地面", (0, mid, 0.08), (half_w * 2.0, depth, 0.16),
                     floor_mat, bevel=0.02))
    for sx in (-1, 1):
        parts.append(box(prefix + "_侧墙_%d" % sx, (half_w * sx, mid, wall_h / 2.0 + 0.08),
                         (0.34, depth, wall_h), mat, bevel=0.02))
        parts += merlon_line(prefix + "_侧垛_%d" % sx, "y", front + 0.30, back - 0.30,
                             half_w * sx, wall_h + 0.08, 0.42, 0.28, 0.26, 0.36, mat)
    gate_w = 1.10
    seg = max(0.4, half_w - gate_w)
    for sx in (-1, 1):
        cx = (gate_w + seg / 2.0) * sx
        parts.append(box(prefix + "_前墙_%d" % sx, (cx, front, wall_h / 2.0 + 0.08),
                         (seg, 0.34, wall_h), mat, bevel=0.02))
        parts += merlon_line(prefix + "_前垛_%d" % sx, "x", gate_w * sx,
                             (gate_w + seg) * sx, front, wall_h + 0.08,
                             0.42, 0.28, 0.26, 0.36, mat)
        parts.append(box(prefix + "_门柱_%d" % sx, (gate_w * sx, front, 0.90),
                         (0.30, 0.40, 1.62), "stone_mid", bevel=0.02))
    parts.append(box(prefix + "_门梁", (0, front, 1.64), (gate_w * 2.0 + 0.4, 0.38, 0.24),
                     "wood_dark", bevel=0.0))
    parts.append(box(prefix + "_门旗", (0, front - 0.04, 1.10),
                     (gate_w * 1.7, 0.05, 0.72), "team_cloth", bevel=0.0))
    return parts


def build_well():
    p = []
    p.append(cyl("well_base", (0, 0, 0.12), 1.16, 0.24, "stone_dark", verts=12))
    p.append(cyl("well_ring", (0, 0, 0.58), 0.96, 0.92, "stone_mid", verts=12))
    p.append(cyl("well_water", (0, 0, 0.99), 0.66, 0.06, "window", verts=12))
    for sx in (-1, 1):
        p.append(box("well_post_%d" % sx, (1.05 * sx, 0, 1.55), (0.18, 0.18, 1.90),
                     "wood_dark", bevel=0.012))
    p.append(cyl("well_axle", (0, 0, 2.32), 0.09, 2.20, "wood", verts=8,
                 rot=(0.0, math.pi / 2.0, 0.0)))
    # 小屋顶
    for sy in (-1, 1):
        p.append(box("well_roof_%d" % sy, (0, sy * 0.58, 2.80), (2.55, 1.42, 0.09),
                     "team_shingle", rot=(-math.radians(28.0) if sy > 0 else math.radians(28.0),
                                        0.0, 0.0), bevel=0.0))
    p.append(box("well_ridge", (0, 0, 3.06), (2.60, 0.16, 0.13), "wood_dark", bevel=0.0))
    # 吊桶 + 绳
    p.append(cyl("well_bucket", (0, 0, 1.58), 0.21, 0.34, "wood", verts=8))
    p.append(box("well_rope", (0, 0, 1.98), (0.045, 0.045, 0.48), "wood_dark", bevel=0.0))
    return join(p, "水井")


# ---------------------------------------------------------------- 模型：铁匠铺

def build_forge():
    p = []
    p.append(box("铁匠铺_台基", (0, 0, 0.20), (5.80, 4.50, 0.40), "stone_dark", bevel=0.04))
    # 后墙 + 两侧石墙，正面开敞
    p.append(box("铁匠铺_后墙", (0, 1.75, 1.70), (5.20, 0.50, 2.60), "stone_light", bevel=0.03))
    for sx in (-1, 1):
        p.append(box("铁匠铺_侧墙_%d" % sx, (2.35 * sx, 0, 1.70), (0.50, 4.00, 2.60),
                     "stone_light", bevel=0.03))
    p.append(box("铁匠铺_前梁", (0, -1.90, 3.10), (5.30, 0.30, 0.38), "wood_dark", bevel=0.02))
    # 山墙 + 石板屋顶
    gable = [(-2.00, 3.05), (2.00, 3.05), (0.0, 4.25)]
    p.append(extrude_yz("铁匠铺_山墙_l", -2.60, -2.42, gable, "plaster", bevel=0.02))
    p.append(extrude_yz("铁匠铺_山墙_r", 2.42, 2.60, gable, "plaster", bevel=0.02))
    ridge_z, eave_z, eave_y = 4.37, 3.05, 2.05
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        p.append(box("铁匠铺_屋面_%d" % sy, (0, sy * eave_y / 2.0,
                                             (ridge_z + eave_z) / 2.0 + 0.05),
                     (5.45, slope, 0.16), "team_shingle",
                     rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.02))
    p.append(box("铁匠铺_屋脊", (0, 0, ridge_z), (5.50, 0.22, 0.17), "wood_dark", bevel=0.015))
    # 砖砌炉膛 + 烟囱
    p.append(box("铁匠铺_炉膛", (1.55, 1.30, 1.35), (1.40, 1.30, 1.90), "brick", bevel=0.03))
    p.append(box("铁匠铺_炉口", (1.55, 0.62, 1.22), (0.72, 0.14, 0.82), "window", bevel=0.0))
    p.append(box("铁匠铺_炉口拱", (1.55, 0.58, 1.72), (0.94, 0.16, 0.22), "brick", bevel=0.0))
    p.append(box("铁匠铺_烟囱", (1.55, 1.35, 4.05), (0.80, 0.80, 3.10), "brick", bevel=0.03))
    p.append(box("铁匠铺_烟囱帽", (1.55, 1.35, 5.68), (0.96, 0.96, 0.18), "stone_dark", bevel=0.02))
    # 铁砧
    p.append(box("铁匠铺_砧座", (-0.55, 0.05, 0.72), (0.62, 0.62, 0.90), "wood_dark", bevel=0.02))
    p.append(box("铁匠铺_铁砧", (-0.55, 0.05, 1.22), (1.02, 0.42, 0.28), "metal", bevel=0.02))
    p.append(box("铁匠铺_砧角", (-1.08, 0.05, 1.22), (0.22, 0.22, 0.16), "metal", bevel=0.0))
    # 淬火桶
    p.append(cyl("铁匠铺_淬火桶", (-1.75, -0.95, 0.62), 0.34, 0.86, "wood", verts=10))
    p.append(cyl("铁匠铺_桶箍上", (-1.75, -0.95, 0.90), 0.355, 0.07, "metal", verts=10))
    p.append(cyl("铁匠铺_桶箍下", (-1.75, -0.95, 0.38), 0.355, 0.07, "metal", verts=10))
    # 工作台
    p.append(box("铁匠铺_工作台", (0.25, -1.50, 0.92), (1.60, 0.62, 0.14), "wood", bevel=0.015))
    for sx in (-1, 1):
        p.append(box("铁匠铺_台腿_%d" % sx, (0.25 + 0.62 * sx, -1.50, 0.60),
                     (0.16, 0.55, 0.62), "wood_dark", bevel=0.0))
    # 武器架（三把待修的剑）
    p.append(box("铁匠铺_武器架下", (-2.05, -1.62, 0.90), (0.20, 0.30, 0.14), "wood_dark", bevel=0.0))
    p.append(box("铁匠铺_武器架上", (-2.05, -1.62, 2.05), (0.14, 0.24, 0.12), "wood_dark", bevel=0.0))
    for i, x in enumerate((-2.18, -2.05, -1.92)):
        p.append(box("铁匠铺_剑_%d" % i, (x, -1.62, 1.55), (0.05, 0.10, 1.05), "metal", bevel=0.0))
        p.append(box("铁匠铺_剑柄_%d" % i, (x, -1.62, 2.10), (0.12, 0.14, 0.22), "wood", bevel=0.0))
    # 煤堆 + 招牌
    p.append(box("铁匠铺_煤堆_a", (1.00, -1.62, 0.62), (0.60, 0.55, 0.45), "stone_dark", bevel=0.04))
    p.append(box("铁匠铺_煤堆_b", (1.45, -1.58, 0.55), (0.45, 0.42, 0.35), "stone_dark", bevel=0.04))
    p.append(box("铁匠铺_招牌支架", (2.55, -2.00, 3.30), (0.80, 0.10, 0.10), "wood_dark", bevel=0.0))
    p.append(box("铁匠铺_招牌", (2.80, -2.00, 2.85), (0.70, 0.08, 0.60), "wood", bevel=0.015))
    p.append(cyl("铁匠铺_马蹄铁", (2.80, -2.06, 2.88), 0.16, 0.05, "metal", verts=10,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    return join(p, "铁匠铺")


# ---------------------------------------------------------------- 模型：马厩

def build_stable():
    p = []
    p.append(box("马厩_台基", (0, 0, 0.15), (7.70, 4.70, 0.30), "stone_dark", bevel=0.03))
    # 木板后墙 + 侧墙
    p.append(box("马厩_后墙", (0, 1.95, 1.60), (7.20, 0.26, 2.70), "wood", bevel=0.02))
    for sx in (-1, 1):
        p.append(box("马厩_侧墙_%d" % sx, (3.35 * sx, 0, 1.60), (0.28, 4.20, 2.70),
                     "wood", bevel=0.02))
    # 立柱 + 前梁
    for x in (-3.35, -1.10, 1.10, 3.35):
        for y in (-1.95, 1.95):
            p.append(box("马厩_柱_%d_%d" % (int(x * 100), int(y * 100)), (x, y, 1.60),
                         (0.24, 0.24, 2.80), "wood_dark", bevel=0.012))
    p.append(box("马厩_前梁", (0, -1.95, 2.88), (7.30, 0.26, 0.26), "wood_dark", bevel=0.012))
    p.append(box("马厩_后梁", (0, 1.95, 2.88), (7.30, 0.26, 0.26), "wood_dark", bevel=0.012))
    # 马栏隔板
    for x in (-2.25, 0.0, 2.25):
        p.append(box("马厩_隔板_%d" % int(x * 100), (x, -1.62, 1.35), (0.18, 0.82, 2.30),
                     "wood", bevel=0.012))
    # 草料层 + 茅草屋顶
    p.append(box("马厩_草料层", (0, 0.15, 3.02), (7.10, 3.90, 0.16), "wood", bevel=0.02))
    gable = [(-2.30, 3.12), (2.30, 3.12), (0.0, 4.30)]
    p.append(extrude_yz("马厩_山墙_l", -3.48, -3.30, gable, "wood", bevel=0.02))
    p.append(extrude_yz("马厩_山墙_r", 3.30, 3.48, gable, "wood", bevel=0.02))
    ridge_z, eave_z, eave_y = 4.42, 3.12, 2.10
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        p.append(box("马厩_屋面_%d" % sy, (0, sy * eave_y / 2.0,
                                           (ridge_z + eave_z) / 2.0 + 0.05),
                     (7.65, slope, 0.16), "team_shingle",
                     rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.02))
    p.append(box("马厩_屋脊", (0, 0, ridge_z), (7.70, 0.24, 0.18), "wood_dark", bevel=0.015))
    p += roof_hatch("马厩_草料口", 0.80, 0.20, ridge_z - 0.22)
    # 正面水槽
    p.append(box("马厩_水槽", (1.95, -2.55, 0.45), (2.20, 0.70, 0.55), "wood", bevel=0.02))
    p.append(box("马厩_水面", (1.95, -2.55, 0.70), (1.94, 0.50, 0.08), "window", bevel=0.0))
    # 干草捆
    for i, (x, y, z) in enumerate(((-1.75, -2.40, 0.48), (-1.18, -2.40, 0.48),
                                   (-1.75, -2.40, 1.18), (-1.18, -2.40, 1.18))):
        p.append(box("马厩_草捆_%d" % i, (x, y, z), (0.84, 0.74, 0.66), "thatch", bevel=0.05))
    # 拴马杆
    for sx in (-1, 1):
        p.append(box("马厩_拴马桩_%d" % sx, (0.20 + 1.65 * sx, -2.95, 0.65),
                     (0.16, 0.16, 1.30), "wood_dark", bevel=0.0))
    p.append(box("马厩_拴马横杆", (0.20, -2.95, 1.25), (3.60, 0.14, 0.14), "wood", bevel=0.0))
    return join(p, "马厩")


# ---------------------------------------------------------------- 模型：粮仓

def build_granary():
    p = []
    # 石墩架空（防潮防鼠）
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(cyl("粮仓_石墩_%d%d" % (sx, sy), (1.55 * sx, 1.55 * sy, 0.60),
                         0.30, 1.20, "stone_dark", verts=8))
            p.append(cyl("粮仓_防鼠盘_%d%d" % (sx, sy), (1.55 * sx, 1.55 * sy, 1.24),
                         0.56, 0.10, "stone_mid", verts=8))
        p.append(cyl("粮仓_石墩中_%d" % sx, (0, 1.55 * sx, 0.60), 0.28, 1.20,
                     "stone_dark", verts=8))
        p.append(cyl("粮仓_防鼠盘中_%d" % sx, (0, 1.55 * sx, 1.24), 0.52, 0.10,
                     "stone_mid", verts=8))
    # 木地板 + 仓体
    p.append(box("粮仓_木地板", (0, 0, 1.34), (4.44, 4.44, 0.24), "wood", bevel=0.02))
    p.append(box("粮仓_仓体", (0, 0, 2.80), (4.00, 4.00, 2.70), "wood", bevel=0.03))
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("粮仓_角柱_%d%d" % (sx, sy), (1.94 * sx, 1.94 * sy, 2.80),
                         (0.20, 0.20, 2.80), "wood_dark", bevel=0.012))
    for sy in (-1, 1):
        p.append(box("粮仓_横梁上_%d" % sy, (0, 1.97 * sy, 3.95), (4.10, 0.18, 0.20),
                     "wood_dark", bevel=0.012))
        p.append(box("粮仓_横梁中_%d" % sy, (0, 1.97 * sy, 2.55), (4.10, 0.16, 0.16),
                     "wood_dark", bevel=0.012))
    for sx in (-1, 1):
        p.append(box("粮仓_横梁侧_%d" % sx, (1.97 * sx, 0, 3.95), (0.18, 4.10, 0.20),
                     "wood_dark", bevel=0.012))
    # 门 + 梯子
    p.append(box("粮仓_门框", (0, -2.02, 2.55), (1.30, 0.24, 1.90), "wood_dark", bevel=0.02))
    p.append(box("粮仓_门", (0, -2.12, 2.48), (1.00, 0.14, 1.60), "wood_dark", bevel=0.02))
    for sx in (-1, 1):
        p.append(box("粮仓_梯梁_%d" % sx, (0.52 * sx, -2.70, 1.20),
                     (0.10, 0.10, 2.30), "wood_dark",
                     rot=(math.radians(16.0), 0.0, 0.0), bevel=0.0))
    for i in range(5):
        z = 0.42 + i * 0.42
        y = -2.86 + (z / 2.30) * 0.28
        p.append(box("粮仓_梯阶_%d" % i, (0, y, z), (1.02, 0.10, 0.08), "wood", bevel=0.0))
    # 四坡茅草顶
    p.append(cone("粮仓_屋顶", (0, 0, 4.90), 3.25, 1.80, "team_shingle", verts=4,
                  rot=(0.0, 0.0, math.pi / 4.0)))
    p.append(box("粮仓_屋脊木", (0, 0, 5.78), (0.24, 0.24, 0.40), "wood_dark", bevel=0.0))
    # 四周粮袋
    for i, (x, y) in enumerate(((1.95, -2.05), (2.45, -1.55), (-2.15, -2.10), (2.10, 2.05))):
        p.append(box("粮仓_粮袋_%d" % i, (x, y, 0.42), (0.62, 0.55, 0.75), "plaster",
                     bevel=0.05))
    return join(p, "粮仓")


# ---------------------------------------------------------------- 模型：酒馆

def build_tavern():
    p = []
    p.append(box("酒馆_台基", (0, 0, 0.20), (6.40, 4.80, 0.40), "stone_dark", bevel=0.04))
    # 一层石砌
    p.append(box("酒馆_一层", (0, 0, 1.60), (6.00, 4.40, 2.40), "stone_light", bevel=0.03))
    p.append(box("酒馆_腰线", (0, 0, 2.86), (6.46, 4.86, 0.22), "wood_dark", bevel=0.02))
    # 二层木构（略出挑）
    p.append(box("酒馆_二层", (0, 0, 4.05), (6.30, 4.70, 2.30), "plaster", bevel=0.03))
    for sy in (-1, 1):
        p.append(box("酒馆_二层梁下_%d" % sy, (0, 2.38 * sy, 3.05), (6.40, 0.18, 0.22),
                     "wood_dark", bevel=0.012))
        p.append(box("酒馆_二层梁上_%d" % sy, (0, 2.38 * sy, 5.10), (6.40, 0.18, 0.22),
                     "wood_dark", bevel=0.012))
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("酒馆_角柱_%d%d" % (sx, sy), (3.10 * sx, 2.30 * sy, 4.05),
                         (0.20, 0.20, 2.40), "wood_dark", bevel=0.012))
        p.append(box("酒馆_侧梁_%d" % sx, (3.20 * sx, 0, 5.10), (0.18, 4.80, 0.22),
                     "wood_dark", bevel=0.012))
    # 屋顶（石板，脊沿 X）
    gable = [(-2.42, 5.20), (2.42, 5.20), (0.0, 6.60)]
    p.append(extrude_yz("酒馆_山墙_l", -3.15, -2.95, gable, "plaster", bevel=0.02))
    p.append(extrude_yz("酒馆_山墙_r", 2.95, 3.15, gable, "plaster", bevel=0.02))
    ridge_z, eave_z, eave_y = 6.72, 5.20, 2.52
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        p.append(box("酒馆_屋面_%d" % sy, (0, sy * eave_y / 2.0,
                                           (ridge_z + eave_z) / 2.0 + 0.06),
                     (6.60, slope, 0.16), "team_shingle",
                     rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.02))
    p.append(box("酒馆_屋脊", (0, 0, ridge_z), (6.66, 0.24, 0.18), "wood_dark", bevel=0.02))
    p += roof_hatch("酒馆_天窗", 1.00, 0.20, ridge_z - 0.25)
    p.append(cyl("酒馆_屋顶招牌杆", (0.0, 0.0, 7.55), 0.06, 1.80, "wood_dark", verts=6))
    p.append(box("酒馆_屋顶招牌框", (0.58, 0.02, 8.12), (1.18, 0.05, 0.74), "wood_dark", bevel=0.0))
    p.append(box("酒馆_屋顶招牌布", (0.58, -0.03, 8.12), (1.06, 0.05, 0.62), "team_cloth", bevel=0.0))
    # 砖烟囱
    p.append(box("酒馆_烟囱", (-2.30, 1.45, 5.60), (0.72, 0.72, 3.20), "brick", bevel=0.03))
    p.append(box("酒馆_烟囱帽", (-2.30, 1.45, 7.26), (0.90, 0.90, 0.18), "stone_dark", bevel=0.02))
    # 大门 + 门框
    p.append(box("酒馆_门框", (0, -2.30, 1.40), (1.70, 0.30, 2.40), "stone_mid", bevel=0.02))
    p.append(box("酒馆_大门", (0.10, -2.42, 1.35), (1.22, 0.18, 2.05), "wood_dark", bevel=0.02))
    p.append(cyl("酒馆_门环", (-0.30, -2.52, 1.55), 0.07, 0.06, "metal", verts=8,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    # 一层窗
    for sx in (-1, 1):
        p.append(box("酒馆_窗框_%d" % sx, (2.00 * sx, -2.24, 1.75), (0.66, 0.16, 0.86),
                     "wood_dark", bevel=0.012))
        p.append(box("酒馆_窗_%d" % sx, (2.00 * sx, -2.34, 1.75), (0.48, 0.06, 0.68),
                     "window", bevel=0.0))
    # 二层窗（正面三扇）
    for i, x in enumerate((-1.55, 0.0, 1.55)):
        p.append(box("酒馆_楼窗框_%d" % i, (x, -2.38, 4.15), (0.62, 0.16, 0.90),
                     "wood_dark", bevel=0.012))
        p.append(box("酒馆_楼窗_%d" % i, (x, -2.48, 4.15), (0.44, 0.06, 0.72),
                     "window", bevel=0.0))
        p.append(box("酒馆_窗板_%d" % i, (x + 0.45, -2.40, 4.15), (0.24, 0.10, 0.86),
                     "wood", bevel=0.0))
    # 招牌（挑出 + 红底金杯）
    p.append(box("酒馆_招牌支架", (2.85, -2.75, 3.35), (0.90, 0.10, 0.10), "wood_dark", bevel=0.0))
    p.append(box("酒馆_招牌板", (3.05, -2.75, 2.88), (0.78, 0.07, 0.64), "banner_red", bevel=0.0))
    p.append(cyl("酒馆_酒杯", (3.05, -2.82, 2.90), 0.16, 0.22, "gold", verts=8))
    p.append(box("酒馆_酒杯把", (3.22, -2.82, 2.90), (0.08, 0.10, 0.14), "gold", bevel=0.0))
    # 门口酒桶 + 长凳
    for i, (x, y, r, h) in enumerate(((-1.90, -2.60, 0.36, 0.95), (-2.55, -2.35, 0.32, 0.80))):
        p.append(cyl("酒馆_酒桶_%d" % i, (x, y, h / 2.0 + 0.02), r, h, "wood", verts=10))
        p.append(cyl("酒馆_桶箍_%d_上" % i, (x, y, h * 0.75), r + 0.015, 0.07, "metal", verts=10))
        p.append(cyl("酒馆_桶箍_%d_下" % i, (x, y, h * 0.28), r + 0.015, 0.07, "metal", verts=10))
    p.append(box("酒馆_长凳", (1.70, -2.62, 0.45), (1.90, 0.45, 0.16), "wood", bevel=0.015))
    for sx in (-1, 1):
        p.append(box("酒馆_凳腿_%d" % sx, (1.70 + 0.75 * sx, -2.62, 0.24),
                     (0.14, 0.40, 0.44), "wood_dark", bevel=0.0))
    return join(p, "酒馆")


# ---------------------------------------------------------------- 模型：面包房

def build_bakery():
    p = []
    p.append(box("面包房_台基", (0, 0, 0.20), (5.80, 4.50, 0.40), "stone_dark", bevel=0.04))
    p.append(box("面包房_墙体", (0, 0, 1.85), (5.20, 3.90, 2.90), "stone_light", bevel=0.03))
    p.append(box("面包房_腰线", (0, 0, 3.32), (5.32, 4.02, 0.18), "stone_mid", bevel=0.02))
    # 山墙 + 石板屋顶
    gable = [(-1.95, 3.42), (1.95, 3.42), (0.0, 4.62)]
    p.append(extrude_yz("面包房_山墙_l", -2.62, -2.44, gable, "plaster", bevel=0.02))
    p.append(extrude_yz("面包房_山墙_r", 2.44, 2.62, gable, "plaster", bevel=0.02))
    ridge_z, eave_z, eave_y = 4.74, 3.42, 2.05
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        p.append(box("面包房_屋面_%d" % sy, (0, sy * eave_y / 2.0,
                                             (ridge_z + eave_z) / 2.0 + 0.05),
                     (5.70, slope, 0.16), "team_shingle",
                     rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.02))
    p.append(box("面包房_屋脊", (0, 0, ridge_z), (5.76, 0.22, 0.17), "wood_dark", bevel=0.015))
    # 侧面砖砌圆拱烤炉 + 烟道
    p.append(cyl("面包房_烤炉", (3.30, 0.15, 0.98), 1.30, 1.60, "brick", verts=12))
    p.append(cone("面包房_炉顶", (3.30, 0.15, 2.05), 1.34, 0.95, "brick", verts=12))
    p.append(box("面包房_炉口", (3.30, -0.98, 1.00), (0.66, 0.30, 0.78), "window", bevel=0.0))
    p.append(box("面包房_炉口拱", (3.30, -1.02, 1.50), (0.92, 0.26, 0.20), "brick", bevel=0.0))
    p.append(cyl("面包房_烟道", (3.30, 1.20, 3.10), 0.24, 2.40, "brick", verts=8))
    p.append(box("面包房_烟道帽", (3.30, 1.20, 4.38), (0.42, 0.42, 0.16), "stone_dark", bevel=0.0))
    # 门 + 窗
    p.append(box("面包房_门框", (-0.75, -1.98, 1.55), (1.32, 0.26, 2.30), "stone_mid", bevel=0.02))
    p.append(box("面包房_门", (-0.75, -2.08, 1.50), (0.96, 0.16, 1.95), "wood_dark", bevel=0.02))
    p.append(box("面包房_窗框", (1.65, -1.98, 2.20), (0.72, 0.18, 0.82), "wood_dark", bevel=0.012))
    p.append(box("面包房_窗", (1.65, -2.08, 2.20), (0.54, 0.06, 0.64), "window", bevel=0.0))
    # 面包摊桌 + 面包 + 面粉袋 + 面包铲
    p.append(box("面包房_面包桌", (1.30, -2.42, 0.86), (1.55, 0.60, 0.14), "wood", bevel=0.015))
    for sx in (-1, 1):
        p.append(box("面包房_桌腿_%d" % sx, (1.30 + 0.60 * sx, -2.42, 0.55),
                     (0.14, 0.52, 0.60), "wood_dark", bevel=0.0))
    for i in range(4):
        p.append(box("面包房_面包_%d" % i, (0.95 + (i % 2) * 0.55, -2.42 + (i // 2) * 0.20, 0.99),
                     (0.30, 0.17, 0.14), "thatch", bevel=0.035))
    for i, (x, y) in enumerate(((-2.00, -2.35), (-2.45, -1.95))):
        p.append(box("面包房_面袋_%d" % i, (x, y, 0.50), (0.60, 0.52, 0.70), "plaster",
                     bevel=0.05))
    p.append(box("面包房_面包铲柄", (2.05, -1.75, 1.30), (0.07, 0.07, 1.50), "wood",
                 rot=(0.0, math.radians(18.0), 0.0), bevel=0.0))
    p.append(box("面包房_面包铲板", (2.30, -1.75, 2.05), (0.32, 0.05, 0.36), "wood", bevel=0.0))
    return join(p, "面包房")


# ---------------------------------------------------------------- 模型：织布坊

def build_weavers():
    p = []
    p.append(box("织布坊_台基", (0, 0, 0.18), (6.20, 4.40, 0.36), "stone_dark", bevel=0.03))
    p.append(box("织布坊_墙体", (0, 0, 1.75), (5.80, 4.00, 2.90), "plaster", bevel=0.03))
    # 木构框架
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("织布坊_角柱_%d%d" % (sx, sy), (2.82 * sx, 1.94 * sy, 1.75),
                         (0.20, 0.20, 2.95), "wood_dark", bevel=0.012))
    for sy in (-1, 1):
        p.append(box("织布坊_梁下_%d" % sy, (0, 2.00 * sy, 1.05), (5.90, 0.18, 0.18),
                     "wood_dark", bevel=0.012))
        p.append(box("织布坊_梁上_%d" % sy, (0, 2.00 * sy, 3.15), (5.90, 0.18, 0.22),
                     "wood_dark", bevel=0.012))
    for sx in (-1, 1):
        p.append(box("织布坊_侧梁_%d" % sx, (2.92 * sx, 0, 3.15), (0.18, 4.10, 0.22),
                     "wood_dark", bevel=0.012))
    # 正面通长窗带（采光织布）
    p.append(box("织布坊_窗框", (0.25, -2.06, 2.45), (4.90, 0.18, 1.05), "wood_dark", bevel=0.012))
    p.append(box("织布坊_窗玻璃", (0.25, -2.16, 2.45), (4.70, 0.06, 0.86), "window", bevel=0.0))
    for i in range(6):
        p.append(box("织布坊_窗棂_%d" % i, (-1.95 + i * 0.88, -2.20, 2.45),
                     (0.08, 0.06, 0.86), "wood", bevel=0.0))
    # 山墙 + 石板屋顶
    gable = [(-1.98, 3.22), (1.98, 3.22), (0.0, 4.45)]
    p.append(extrude_yz("织布坊_山墙_l", -3.00, -2.84, gable, "plaster", bevel=0.02))
    p.append(extrude_yz("织布坊_山墙_r", 2.84, 3.00, gable, "plaster", bevel=0.02))
    ridge_z, eave_z, eave_y = 4.57, 3.22, 2.08
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        p.append(box("织布坊_屋面_%d" % sy, (0, sy * eave_y / 2.0,
                                             (ridge_z + eave_z) / 2.0 + 0.05),
                     (6.30, slope, 0.16), "team_shingle",
                     rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.02))
    p.append(box("织布坊_屋脊", (0, 0, ridge_z), (6.36, 0.22, 0.17), "wood_dark", bevel=0.015))
    p += roof_hatch("织布坊_通风帽", 1.40, 0.20, ridge_z - 0.24, w=0.85)
    for sx in (-1, 1):
        p.append(box("织布坊_屋顶晾杆_%d" % sx, (1.90 * sx, 0.0, 5.35), (0.10, 0.10, 1.40),
                     "wood_dark", bevel=0.0))
    p.append(box("织布坊_屋顶晾横杆", (0, 0, 6.02), (3.95, 0.10, 0.10), "wood", bevel=0.0))
    for i, x in enumerate((-1.40, -0.50, 0.40, 1.30)):
        p.append(box("织布坊_屋顶晾布_%d" % i, (x, 0.0, 5.55), (0.72, 0.05, 0.95),
                     "plaster" if i % 2 == 0 else "team_cloth", bevel=0.0))
    # 砖烟囱（染坊加热）
    p.append(box("织布坊_烟囱", (-2.15, 1.30, 4.30), (0.62, 0.62, 2.60), "brick", bevel=0.03))
    p.append(box("织布坊_烟囱帽", (-2.15, 1.30, 5.66), (0.78, 0.78, 0.16), "stone_dark", bevel=0.0))
    # 侧门
    p.append(box("织布坊_门框", (2.94, -0.85, 1.55), (0.26, 1.24, 2.20), "wood_dark", bevel=0.012))
    p.append(box("织布坊_门", (3.04, -0.85, 1.50), (0.16, 0.92, 1.90), "wood_dark", bevel=0.012))
    # 晾布架 + 垂下的布
    for sx in (-1, 1):
        p.append(box("织布坊_晾架柱_%d" % sx, (2.15 * sx, -3.10, 1.30),
                     (0.14, 0.14, 2.60), "wood_dark", bevel=0.0))
    p.append(box("织布坊_晾架杆", (0, -3.10, 2.55), (4.45, 0.14, 0.14), "wood", bevel=0.0))
    for i, x in enumerate((-1.55, -0.55, 0.45, 1.45)):
        p.append(box("织布坊_晾布_%d" % i, (x, -3.10, 1.60), (0.82, 0.06, 1.80),
                     "plaster" if i % 2 == 0 else "team_cloth", bevel=0.0))
    # 染缸 + 布卷
    for i, (x, y) in enumerate(((1.35, -2.55), (2.05, -2.30))):
        p.append(cyl("织布坊_染缸_%d" % i, (x, y, 0.48), 0.36, 0.92, "wood", verts=10))
        p.append(cyl("织布坊_染液_%d" % i, (x, y, 0.92), 0.30, 0.06,
                     "team_cloth" if i == 0 else "window", verts=10))
    for i, (x, z) in enumerate(((-1.60, 0.55), (-1.60, 0.95), (-1.05, 0.55))):
        p.append(cyl("织布坊_布卷_%d" % i, (x, 0.95, z), 0.17, 1.10, "plaster", verts=8,
                     rot=(0.0, math.pi / 2.0, 0.0)))
    return join(p, "织布坊")


# ---------------------------------------------------------------- 通用双坡屋顶

def gable_roof(prefix, cx, cy, length, eave_y, eave_z, ridge_z, matname,
               gable_mat=None, gable_inset=0.15):
    """脊沿 X 的双坡屋顶：两块斜板 + 屋脊木 + 两端山墙。"""
    p = []
    slope = math.hypot(eave_y, ridge_z - eave_z)
    ang = math.atan2(ridge_z - eave_z, eave_y)
    for sy in (-1, 1):
        p.append(box("%s_屋面_%d" % (prefix, sy),
                     (cx, cy + sy * eave_y / 2.0, (ridge_z + eave_z) / 2.0 + 0.05),
                     (length, slope, 0.16), matname,
                     rot=(-ang if sy > 0 else ang, 0.0, 0.0), bevel=0.02))
    p.append(box("%s_屋脊" % prefix, (cx, cy, ridge_z),
                 (length + 0.04, 0.22, 0.18), "wood_dark", bevel=0.015))
    if gable_mat:
        for sx in (-1, 1):
            gx = cx + sx * (length / 2.0)
            x0 = gx - 0.10 if sx < 0 else gx
            x1 = gx if sx < 0 else gx + 0.10
            p.append(extrude_yz("%s_山墙_%d" % (prefix, sx), x0, x1,
                                [(cy - eave_y + gable_inset, eave_z),
                                 (cy + eave_y - gable_inset, eave_z),
                                 (cy, ridge_z - 0.02)], gable_mat, bevel=0.02))
    return p


def roof_hatch(prefix, x, y, z, w=0.95, d=0.85, h=0.55, material="wood_dark"):
    """屋顶天窗 / 通风帽：俯视时是个明显的屋顶突起，用来区分同色屋顶的建筑类型。"""
    p = []
    p.append(box(prefix + "_帽", (x, y, z + h / 2.0), (w, d, h), material, bevel=0.02))
    p.append(box(prefix + "_口", (x, y - d / 2.0 - 0.02, z + h * 0.58),
                 (w * 0.62, 0.06, h * 0.50), "window", bevel=0.0))
    p.append(box(prefix + "_盖", (x, y, z + h + 0.03), (w + 0.14, d + 0.14, 0.08),
                 "wood", bevel=0.0))
    return p


# ---------------------------------------------------------------- 模型：仓库

def build_warehouse():
    p = []
    p.append(box("仓库_台基", (0, 0, 0.20), (7.40, 4.80, 0.40), "stone_dark", bevel=0.04))
    p.append(box("仓库_石墙", (0, 0, 1.25), (7.00, 4.40, 1.70), "stone_light", bevel=0.03))
    p.append(box("仓库_腰线", (0, 0, 2.14), (7.16, 4.56, 0.20), "wood_dark", bevel=0.02))
    p.append(box("仓库_上层", (0, 0, 3.00), (6.80, 4.20, 1.60), "plaster", bevel=0.03))
    for sy in (-1, 1):
        p.append(box("仓库_上层梁_%d" % sy, (0, 2.14 * sy, 3.84), (6.90, 0.18, 0.22),
                     "wood_dark", bevel=0.012))
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("仓库_角柱_%d%d" % (sx, sy), (3.32 * sx, 2.06 * sy, 3.00),
                         (0.20, 0.20, 1.70), "wood_dark", bevel=0.012))
    p += gable_roof("仓库", 0.0, 0.0, 7.10, 2.20, 3.84, 5.05, "team_shingle", "plaster")
    p += roof_hatch("仓库_天窗", 1.70, 0.0, 4.85)
    # 双开大门
    p.append(box("仓库_门框", (0, -2.24, 1.35), (2.60, 0.28, 2.10), "stone_mid", bevel=0.02))
    for sx in (-1, 1):
        p.append(box("仓库_门_%d" % sx, (0.61 * sx, -2.34, 1.30), (1.18, 0.14, 1.92),
                     "wood_dark", bevel=0.015))
        p.append(box("仓库_门铁_%d" % sx, (0.61 * sx, -2.42, 1.00), (1.10, 0.06, 0.10),
                     "metal", bevel=0.0))
    # 上层窗
    for sx in (-1, 1):
        p.append(box("仓库_窗框_%d" % sx, (1.90 * sx, -2.12, 3.05), (0.66, 0.16, 0.78),
                     "wood_dark", bevel=0.012))
        p.append(box("仓库_窗_%d" % sx, (1.90 * sx, -2.22, 3.05), (0.48, 0.06, 0.60),
                     "window", bevel=0.0))
    # 山墙吊装梁 + 滑轮 + 绳
    p.append(box("仓库_吊装梁", (0, -2.45, 4.70), (0.16, 1.10, 0.16), "wood_dark", bevel=0.0))
    p.append(box("仓库_吊装斜撑", (0, -2.05, 4.35), (0.12, 0.12, 0.85), "wood_dark",
                 rot=(math.radians(38.0), 0.0, 0.0), bevel=0.0))
    p.append(cyl("仓库_滑轮", (0, -2.90, 4.55), 0.16, 0.10, "metal", verts=10,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(box("仓库_吊绳", (0, -2.90, 3.55), (0.04, 0.04, 2.00), "wood_dark", bevel=0.0))
    # 风车：仓储兼磨坊，正面墙上方装一具风车
    p.append(box("仓库_风车屋", (0, -1.95, 4.55), (1.40, 1.10, 1.10), "wood", bevel=0.02))
    p.append(box("仓库_风车梁", (0, -1.10, 4.35), (0.18, 1.80, 0.18), "wood_dark", bevel=0.0))
    p.append(cyl("仓库_风车毂", (0, -2.58, 4.60), 0.22, 0.60, "wood_dark", verts=8,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("仓库_风车轴", (0, -2.20, 4.60), 0.10, 0.60, "metal", verts=8,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    rotor_parts = []
    for k in range(4):
        a = math.pi * 0.25 + math.pi * 0.5 * k
        dx, dz = math.sin(a), math.cos(a)
        cx, cz = dx * 1.55, 4.60 + dz * 1.55
        rotor_parts.append(box("仓库_风车杆_%d" % k, (cx, -2.58, cz), (0.14, 0.08, 3.10),
                               "wood_dark", rot=(0.0, a, 0.0), bevel=0.0))
        px, pz = cx + math.cos(a) * 0.52, cz - math.sin(a) * 0.52
        rotor_parts.append(box("仓库_风车叶_%d" % k, (px, -2.62, pz), (0.92, 0.05, 2.30),
                               "plaster", rot=(0.0, a, 0.0), bevel=0.0))
    # 货物
    p.append(box("仓库_木箱_a", (2.85, -2.30, 0.62), (0.85, 0.80, 0.80), "wood", bevel=0.02))
    p.append(box("仓库_木箱_b", (2.85, -2.30, 1.28), (0.70, 0.68, 0.55), "wood_dark", bevel=0.02))
    p.append(box("仓库_木箱_c", (-3.05, -2.15, 0.55), (0.75, 0.70, 0.65), "wood", bevel=0.02))
    for i, x in enumerate((-2.35, -1.75)):
        p.append(cyl("仓库_木桶_%d" % i, (x, -2.55, 0.52), 0.33, 0.85, "wood", verts=10))
    p.append(box("仓库_麻袋_a", (3.05, 2.05, 0.55), (0.62, 0.55, 0.70), "plaster", bevel=0.05))
    p.append(box("仓库_麻袋_b", (2.45, 2.10, 0.50), (0.58, 0.52, 0.62), "plaster", bevel=0.05))
    obj = join(p, "仓库")
    rotor = _make_rotor(rotor_parts, "windmill-rotor", (0.0, -2.58, 4.60))
    if rotor is not None:
        rotor.parent = obj
    return obj


# ---------------------------------------------------------------- 模型：船坞

def build_shipyard():
    p = []
    p.append(box("船坞_石基", (0, 0, 0.16), (7.80, 4.90, 0.32), "stone_mid", bevel=0.03))
    p.append(box("船坞_木台", (0, 0, 0.42), (7.40, 4.50, 0.20), "wood", bevel=0.02))
    for x in (-3.35, -1.10, 1.10, 3.35):
        for y in (-2.05, 2.05):
            p.append(box("船坞_柱_%d_%d" % (int(x * 100), int(y * 100)), (x, y, 2.20),
                         (0.24, 0.24, 3.60), "wood_dark", bevel=0.012))
    for y in (-2.05, 2.05):
        p.append(box("船坞_梁_%d" % int(y * 100), (0, y, 4.05), (7.20, 0.24, 0.26),
                     "wood_dark", bevel=0.012))
    p += gable_roof("船坞", 0.0, 0.0, 7.70, 2.30, 4.18, 5.35, "team_shingle", "wood",
                    gable_inset=0.20)
    # 滑道两条木轨
    for sx in (-1, 1):
        p.append(box("船坞_滑道_%d" % sx, (1.15 * sx, 0.10, 0.62), (0.22, 3.60, 0.20),
                     "wood_dark", bevel=0.0))
    # 在建船体：龙骨 + 肋骨 + 外板 + 首柱
    p.append(box("船坞_龙骨", (0, 0.10, 0.86), (0.24, 3.30, 0.26), "wood_dark", bevel=0.0))
    for i in range(6):
        y = -1.45 + i * 0.58
        p.append(box("船坞_肋骨_%d" % i, (0, y, 1.32), (1.85, 0.16, 0.95), "wood", bevel=0.012))
        p.append(box("船坞_外板_%d" % i, (0, y, 1.72), (1.70, 0.14, 0.28), "wood_dark", bevel=0.0))
    p.append(box("船坞_首柱", (0, 1.82, 1.55), (0.22, 0.28, 1.70), "wood_dark", bevel=0.0))
    # 吊车
    p.append(cyl("船坞_吊柱", (-2.60, -1.30, 2.00), 0.16, 3.20, "wood_dark", verts=8))
    p.append(box("船坞_吊臂", (-2.60, -2.10, 3.35), (0.18, 1.90, 0.18), "wood",
                 rot=(math.radians(-30.0), 0.0, 0.0), bevel=0.0))
    p.append(box("船坞_吊绳", (-2.60, -2.85, 2.55), (0.04, 0.04, 1.40), "wood_dark", bevel=0.0))
    p.append(cyl("船坞_吊钩", (-2.60, -2.85, 1.82), 0.08, 0.24, "metal", verts=8))
    # 桅杆木料 / 绳圈 / 水桶
    for i, (x, z) in enumerate(((2.75, 0.70), (2.75, 1.10), (2.30, 0.90))):
        p.append(cyl("船坞_桅杆料_%d" % i, (x, 1.10, z), 0.14, 2.60, "wood", verts=8,
                     rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("船坞_绳圈", (2.60, -1.80, 0.56), 0.30, 0.10, "thatch", verts=12))
    p.append(cyl("船坞_水桶", (-1.30, -2.55, 0.62), 0.28, 0.50, "wood", verts=10))
    return join(p, "船坞")


# ---------------------------------------------------------------- 模型：攻城车间

def build_siege_workshop():
    p = []
    p.append(box("攻城车间_台基", (0, 0, 0.20), (8.20, 5.30, 0.40), "stone_dark", bevel=0.04))
    p.append(box("攻城车间_后墙", (0, 2.20, 1.90), (7.80, 0.50, 3.00), "stone_light", bevel=0.03))
    for sx in (-1, 1):
        p.append(box("攻城车间_侧墙_%d" % sx, (3.65 * sx, 0, 1.90), (0.50, 4.90, 3.00),
                     "stone_light", bevel=0.03))
    for x in (-3.40, 0.0, 3.40):
        p.append(box("攻城车间_柱_%d" % int(x * 10), (x, -2.20, 1.90), (0.26, 0.26, 3.20),
                     "wood_dark", bevel=0.012))
    p.append(box("攻城车间_前梁", (0, -2.20, 3.42), (7.80, 0.26, 0.26), "wood_dark", bevel=0.012))
    p += gable_roof("攻城车间", 0.0, 0.0, 8.20, 2.45, 3.55, 5.00, "team_shingle", "plaster")
    p += roof_hatch("攻城车间_通风L", -2.30, 0.30, 4.72, w=0.72, d=0.72, h=0.45)
    p += roof_hatch("攻城车间_通风R", 2.30, 0.30, 4.72, w=0.72, d=0.72, h=0.45)
    p.append(cyl("攻城车间_吊柱", (-3.30, 0.0, 5.60), 0.14, 2.60, "wood_dark", verts=8))
    p.append(box("攻城车间_吊臂", (-2.55, 0.0, 6.72), (2.20, 0.16, 0.16), "wood",
                 rot=(0.0, math.radians(24.0), 0.0), bevel=0.0))
    p.append(box("攻城车间_吊绳", (-1.55, 0.0, 5.95), (0.05, 0.05, 1.40), "wood_dark", bevel=0.0))
    p.append(cyl("攻城车间_吊钩", (-1.55, 0.0, 5.18), 0.08, 0.22, "metal", verts=8))
    # 投石车半成品
    for sx in (-1, 1):
        p.append(box("攻城车间_底梁_%d" % sx, (1.20 * sx, 0.30, 0.85), (0.24, 3.20, 0.28),
                     "wood_dark", bevel=0.0))
    for i, (x, y) in enumerate(((-1.55, -1.05), (1.55, -1.05), (-1.55, 1.55), (1.55, 1.55))):
        p.append(cyl("攻城车间_轮_%d" % i, (x, y, 1.05), 0.62, 0.22, "wood", verts=12,
                     rot=(0.0, math.pi / 2.0, 0.0)))
        p.append(cyl("攻城车间_轮毂_%d" % i, (x, y, 1.05), 0.18, 0.26, "wood_dark", verts=8,
                     rot=(0.0, math.pi / 2.0, 0.0)))
    p.append(box("攻城车间_抛臂", (0, 0.30, 1.85), (0.26, 3.40, 0.26), "wood_dark",
                 rot=(math.radians(28.0), 0.0, 0.0), bevel=0.0))
    p.append(box("攻城车间_配重", (0, 1.60, 1.45), (0.90, 0.80, 0.70), "stone_mid", bevel=0.03))
    # 木料 / 备轮 / 工作台 / 角落砖炉
    for i, z in enumerate((0.45, 0.80)):
        p.append(cyl("攻城车间_木料_%d" % i, (-2.85, 1.40, z), 0.16, 2.40, "wood", verts=8,
                     rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("攻城车间_备轮", (2.90, -1.85, 1.10), 0.70, 0.24, "wood", verts=12,
                 rot=(0.0, math.pi / 2.0, 0.0)))
    p.append(box("攻城车间_工作台", (-1.20, -1.70, 0.95), (1.70, 0.65, 0.15), "wood", bevel=0.015))
    for sx in (-1, 1):
        p.append(box("攻城车间_台腿_%d" % sx, (-1.20 + 0.65 * sx, -1.70, 0.60),
                     (0.16, 0.58, 0.62), "wood_dark", bevel=0.0))
    p.append(box("攻城车间_砖炉", (3.05, 1.75, 1.15), (1.00, 1.00, 1.80), "brick", bevel=0.03))
    p.append(box("攻城车间_烟囱", (3.05, 1.75, 3.80), (0.62, 0.62, 3.00), "brick", bevel=0.03))
    # 前院工场：矮墙 + 院门 + 木料/备轮/木箱
    p += walled_yard("攻城车间_院", 4.10, -5.45, -2.55)
    for i, z in enumerate((0.42, 0.76, 1.10)):
        p.append(cyl("攻城车间_院木料_%d" % i, (-2.90, -3.55, z), 0.15, 2.30, "wood",
                     verts=8, rot=(math.pi / 2.0, 0.0, 0.0)))
    for i, (bx, by) in enumerate(((-2.95, -4.55), (2.95, -3.50))):
        p.append(cyl("攻城车间_院备轮_%d" % i, (bx, by, 0.85), 0.62, 0.22, "wood",
                     verts=12, rot=(0.0, math.pi / 2.0, 0.0)))
    for i, (bx, by, bz) in enumerate(((2.55, -4.75, 0.45), (3.00, -4.45, 0.45),
                                      (2.75, -4.60, 1.05))):
        p.append(box("攻城车间_院木箱_%d" % i, (bx, by, bz), (0.62, 0.62, 0.62),
                     "wood", bevel=0.02))
    p.append(cyl("攻城车间_院水桶", (1.55, -3.10, 0.50), 0.26, 0.62, "wood", verts=10))
    return join(p, "攻城车间")


# ---------------------------------------------------------------- 模型：炮塔

def build_cannon_tower():
    p = []
    p.append(cyl("炮塔_基座", (0, 0, 0.35), 2.35, 0.70, "stone_dark", verts=8))
    p.append(frustum("炮塔_塔身", (0, 0, 4.40), 2.00, 1.72, 7.60, "stone_light", verts=8))
    for i, z in enumerate((2.20, 4.60, 6.90)):
        p.append(cyl("炮塔_环_%d" % i, (0, 0, z), 1.98 if z < 4.0 else 1.82, 0.20,
                     "stone_mid", verts=8))
    # 炮眼与炮管（正面 -Y）
    p.append(box("炮塔_炮眼框", (0, -1.72, 5.30), (2.10, 0.30, 1.35), "stone_mid", bevel=0.02))
    p.append(box("炮塔_炮眼", (0, -1.80, 5.30), (1.70, 0.16, 1.00), "window", bevel=0.0))
    p.append(cyl("炮塔_炮管", (0, -2.05, 5.30), 0.24, 1.60, "metal", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("炮塔_炮口箍", (0, -2.80, 5.30), 0.30, 0.16, "metal", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    # 顶部垛口
    p.append(cyl("炮塔_顶台", (0, 0, 8.10), 1.90, 0.24, "stone_mid", verts=8))
    p += merlon_ring("炮塔_垛", (0.0, 0.0), 1.80, 8, 8.24, 0.62, 0.30, 0.60,
                     "stone_light", phase=math.pi / 8.0)
    p.append(cyl("炮塔_旗杆", (0, 0, 9.15), 0.05, 1.35, "wood_dark", verts=6))
    p.append(box("炮塔_旗", (0.45, 0, 9.62), (0.85, 0.05, 0.48), "team_cloth", bevel=0.0))
    # 门与箭孔
    p.append(box("炮塔_门框", (0, -1.98, 1.35), (1.10, 0.30, 2.10), "stone_mid", bevel=0.02))
    p.append(box("炮塔_门", (0, -2.08, 1.30), (0.80, 0.16, 1.80), "wood_dark", bevel=0.02))
    for z in (3.20, 6.40):
        p.append(box("炮塔_箭孔_%d" % int(z * 10), (1.55, -1.05, z), (0.20, 0.16, 0.60),
                     "window", bevel=0.0))
    return join(p, "炮塔")


# ---------------------------------------------------------------- 模型：重装武器厂

def build_heavy_factory():
    p = []
    p.append(box("重装武器厂_台基", (0, 0, 0.22), (8.80, 5.80, 0.44), "stone_dark", bevel=0.04))
    p.append(box("重装武器厂_后墙", (0, 2.35, 2.05), (8.40, 0.50, 3.20), "stone_light", bevel=0.03))
    for sx in (-1, 1):
        p.append(box("重装武器厂_侧墙_%d" % sx, (3.95 * sx, 0, 2.05), (0.50, 5.30, 3.20),
                     "stone_light", bevel=0.03))
    for x in (-3.60, -1.20, 1.20, 3.60):
        p.append(box("重装武器厂_柱_%d" % int(x * 10), (x, -2.35, 2.05), (0.28, 0.28, 3.40),
                     "wood_dark", bevel=0.012))
    p.append(box("重装武器厂_前梁", (0, -2.35, 3.70), (8.40, 0.28, 0.30), "wood_dark", bevel=0.012))
    p += gable_roof("重装武器厂", 0.0, 0.0, 8.80, 2.70, 3.85, 5.45, "team_shingle", "plaster")
    # 双砖炉 + 双烟囱
    for sx in (-1, 1):
        p.append(box("重装武器厂_炉_%d" % sx, (2.75 * sx, 1.55, 1.45), (1.55, 1.40, 2.10),
                     "brick", bevel=0.03))
        p.append(box("重装武器厂_炉口_%d" % sx, (2.75 * sx, 0.78, 1.30), (0.80, 0.16, 0.90),
                     "window", bevel=0.0))
        p.append(box("重装武器厂_烟囱_%d" % sx, (2.75 * sx, 1.55, 4.30), (0.80, 0.80, 3.40),
                     "brick", bevel=0.03))
        p.append(box("重装武器厂_烟囱帽_%d" % sx, (2.75 * sx, 1.55, 6.06), (0.96, 0.96, 0.18),
                     "stone_dark", bevel=0.0))
    # 双铁砧 / 淬火槽 / 长枪架
    for sx in (-1, 1):
        p.append(box("重装武器厂_砧座_%d" % sx, (1.05 * sx, -0.15, 0.75), (0.66, 0.66, 0.95),
                     "wood_dark", bevel=0.02))
        p.append(box("重装武器厂_铁砧_%d" % sx, (1.05 * sx, -0.15, 1.30), (1.05, 0.44, 0.30),
                     "metal", bevel=0.02))
    p.append(box("重装武器厂_淬火槽", (0, -1.55, 0.72), (2.60, 0.66, 0.66), "wood", bevel=0.02))
    p.append(box("重装武器厂_槽内水", (0, -1.55, 0.94), (2.40, 0.50, 0.08), "window", bevel=0.0))
    p.append(box("重装武器厂_枪架", (0, 2.55, 1.05), (5.40, 0.16, 0.16), "wood_dark", bevel=0.0))
    for i in range(7):
        x = -2.40 + i * 0.80
        p.append(box("重装武器厂_长枪_%d" % i, (x, 2.55, 2.05), (0.08, 0.08, 2.05), "wood",
                     bevel=0.0))
        p.append(box("重装武器厂_枪头_%d" % i, (x, 2.55, 3.12), (0.12, 0.12, 0.30), "metal",
                     bevel=0.0))
    # 矿料桶 / 成品箱 / 厂旗
    for i, x in enumerate((-3.20, -2.55)):
        p.append(cyl("重装武器厂_桶_%d" % i, (x, -2.60, 0.62), 0.34, 0.95, "wood", verts=10))
    p.append(box("重装武器厂_成品箱", (3.20, -2.45, 0.60), (0.90, 0.75, 0.80), "wood_dark",
                 bevel=0.02))
    p.append(cyl("重装武器厂_旗杆", (-4.05, -2.60, 2.20), 0.06, 3.40, "wood_dark", verts=8))
    p.append(box("重装武器厂_旗", (-3.60, -2.60, 3.45), (0.85, 0.06, 0.55), "team_cloth",
                 bevel=0.0))
    return join(p, "重装武器厂")


# ---------------------------------------------------------------- 模型：瞭望塔

def build_watchtower():
    p = []
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("瞭望塔_石墩_%d%d" % (sx, sy), (1.35 * sx, 1.35 * sy, 0.22),
                         (0.70, 0.70, 0.44), "stone_dark", bevel=0.03))
            p.append(box("瞭望塔_柱_%d%d" % (sx, sy), (1.15 * sx, 1.15 * sy, 3.40),
                         (0.26, 0.26, 6.40), "wood_dark",
                         rot=(math.radians(-7.0 * sy), 0.0, math.radians(7.0 * sx)),
                         bevel=0.012))
    # 交叉斜撑
    for sy in (-1, 1):
        for s in (-1, 1):
            p.append(box("瞭望塔_斜撑_%d%d" % (sy, s), (0, 1.25 * sy, 3.30),
                         (0.16, 0.16, 4.40), "wood",
                         rot=(math.radians(24.0 * s), 0.0, 0.0), bevel=0.0))
    for sx in (-1, 1):
        for s in (-1, 1):
            p.append(box("瞭望塔_侧撑_%d%d" % (sx, s), (1.25 * sx, 0, 3.30),
                         (0.16, 0.16, 4.40), "wood",
                         rot=(0.0, 0.0, math.radians(-24.0 * s)), bevel=0.0))
    # 平台 + 护栏
    p.append(box("瞭望塔_平台", (0, 0, 6.35), (4.10, 4.10, 0.22), "wood", bevel=0.02))
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("瞭望塔_栏柱_%d%d" % (sx, sy), (1.85 * sx, 1.85 * sy, 6.85),
                         (0.14, 0.14, 1.05), "wood_dark", bevel=0.0))
    for i in range(4):
        a = math.pi * 0.5 * i
        nx, ny = math.cos(a), math.sin(a)
        p.append(box("瞭望塔_护栏_%d" % i, (nx * 1.85, ny * 1.85, 7.42),
                     (3.80 if abs(ny) > 0.5 else 0.14, 0.14 if abs(ny) > 0.5 else 3.80, 0.12),
                     "wood_dark", bevel=0.0))
    # 顶棚四柱 + 四坡顶
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("瞭望塔_顶柱_%d%d" % (sx, sy), (1.55 * sx, 1.55 * sy, 8.15),
                         (0.16, 0.16, 2.10), "wood_dark", bevel=0.0))
    p.append(cone("瞭望塔_顶", (0, 0, 9.65), 2.95, 1.10, "team_shingle", verts=4,
                  rot=(0.0, 0.0, math.pi / 4.0)))
    p.append(cyl("瞭望塔_旗杆", (0, 0, 10.35), 0.05, 1.10, "wood_dark", verts=8))
    p.append(box("瞭望塔_旗", (0.42, 0, 10.70), (0.80, 0.05, 0.45), "team_cloth", bevel=0.0))
    # 梯子
    for sx in (-1, 1):
        p.append(box("瞭望塔_梯梁_%d" % sx, (0.42 * sx, -2.42, 3.35), (0.10, 0.10, 6.60),
                     "wood_dark", rot=(math.radians(-8.0), 0.0, 0.0), bevel=0.0))
    for i in range(9):
        z = 0.55 + i * 0.68
        y = -2.62 + (z / 6.60) * 0.90
        p.append(box("瞭望塔_梯阶_%d" % i, (0, y, z), (1.00, 0.09, 0.07), "wood", bevel=0.0))
    return join(p, "瞭望塔")


# ---------------------------------------------------------------- 模型：书院

def build_academy():
    p = []
    p.append(box("书院_台基", (0, 0, 0.24), (7.60, 5.20, 0.48), "stone_dark", bevel=0.04))
    # 一层石砌 + 前廊拱券
    p.append(box("书院_一层", (0, 0, 1.90), (7.00, 4.60, 2.80), "stone_light", bevel=0.03))
    for i, x in enumerate((-2.60, -1.30, 0.0, 1.30, 2.60)):
        p.append(box("书院_拱柱_%d" % i, (x, -2.20, 1.80), (0.34, 0.42, 2.60), "stone_mid",
                     bevel=0.02))
        p.append(box("书院_拱顶_%d" % i, (x, -2.18, 3.22), (1.06, 0.40, 0.30), "stone_mid",
                     bevel=0.0))
        p.append(box("书院_拱内_%d" % i, (x, -2.24, 1.85), (0.86, 0.20, 2.40), "window",
                     bevel=0.0))
    # 二层木构 + 大窗
    p.append(box("书院_腰线", (0, 0, 3.32), (7.16, 4.76, 0.22), "wood_dark", bevel=0.02))
    p.append(box("书院_二层", (0, 0, 4.40), (6.90, 4.50, 2.00), "plaster", bevel=0.03))
    for sy in (-1, 1):
        p.append(box("书院_梁_%d" % sy, (0, 2.22 * sy, 5.34), (6.96, 0.18, 0.22),
                     "wood_dark", bevel=0.012))
    for sx in (-1, 1):
        for sy in (-1, 1):
            p.append(box("书院_角柱_%d%d" % (sx, sy), (3.36 * sx, 2.18 * sy, 4.40),
                         (0.20, 0.20, 2.10), "wood_dark", bevel=0.012))
    for i, x in enumerate((-1.45, 0.0, 1.45)):
        p.append(box("书院_窗框_%d" % i, (x, -2.30, 4.55), (0.86, 0.18, 1.10), "wood_dark",
                     bevel=0.012))
        p.append(box("书院_窗_%d" % i, (x, -2.40, 4.55), (0.64, 0.06, 0.88), "window", bevel=0.0))
    p += gable_roof("书院", 0.0, 0.0, 7.20, 2.40, 5.40, 6.70, "team_shingle", "plaster")
    p.append(box("书院_屋顶亭座", (0.60, 0.0, 6.85), (1.20, 1.20, 0.55), "stone_light", bevel=0.02))
    p.append(cyl("书院_屋顶亭身", (0.60, 0.0, 7.25), 0.52, 0.40, "plaster", verts=8))
    p.append(cone("书院_屋顶亭顶", (0.60, 0.0, 7.85), 0.95, 0.90, "team_shingle", verts=8))
    p.append(cyl("书院_屋顶亭尖", (0.60, 0.0, 8.35), 0.05, 0.40, "gold", verts=6))
    # 角塔
    p.append(box("书院_塔基", (-3.10, 2.30, 0.24), (2.00, 2.00, 0.48), "stone_dark", bevel=0.03))
    p.append(box("书院_塔身", (-3.10, 2.30, 3.60), (1.60, 1.60, 6.20), "stone_light", bevel=0.03))
    for i, z in enumerate((2.00, 4.20, 6.00)):
        p.append(box("书院_塔环_%d" % i, (-3.10, 2.30, z), (1.72, 1.72, 0.18), "stone_mid",
                     bevel=0.0))
    p.append(cone("书院_塔顶", (-3.10, 2.30, 7.55), 1.45, 1.80, "team_shingle", verts=4,
                  rot=(0.0, 0.0, math.pi / 4.0)))
    p.append(cyl("书院_塔尖", (-3.10, 2.30, 8.65), 0.06, 0.60, "gold", verts=8))
    # 台阶 + 旗
    p.append(box("书院_台阶", (0, -2.80, 0.30), (2.60, 1.40, 0.60), "stone_mid", bevel=0.03))
    p.append(cyl("书院_旗杆", (3.55, -2.55, 2.20), 0.06, 3.60, "wood_dark", verts=8))
    p.append(box("书院_旗", (3.95, -2.55, 3.55), (0.85, 0.06, 0.55), "team_cloth", bevel=0.0))
    # 前院书园：矮墙 + 石径 + 长凳 + 花坛 + 石灯
    p += walled_yard("书院_院", 4.05, -6.10, -3.05)
    p.append(box("书院_院石径", (0, -4.60, 0.18), (1.60, 2.60, 0.12), "stone_alt",
                 bevel=0.02))
    for i, x in enumerate((-2.55, 2.40)):
        p.append(box("书院_院长凳_%d" % i, (x, -4.55, 0.52), (1.30, 0.55, 0.16),
                     "wood", bevel=0.02))
        for sx in (-1, 1):
            p.append(box("书院_院长凳腿_%d_%d" % (i, sx), (x + 0.48 * sx, -4.55, 0.28),
                         (0.16, 0.45, 0.34), "wood_dark", bevel=0.0))
    for i, x in enumerate((-3.05, 3.05)):
        p.append(box("书院_院花坛_%d" % i, (x, -3.75, 0.24), (1.30, 1.00, 0.30),
                     "stone_mid", bevel=0.02))
        p.append(box("书院_院花土_%d" % i, (x, -3.75, 0.42), (1.16, 0.86, 0.14),
                     "soil", bevel=0.0))
        p.append(box("书院_院花草_%d" % i, (x, -3.75, 0.54), (1.06, 0.76, 0.18),
                     "crop", bevel=0.02))
    for i, x in enumerate((-1.35, 1.35)):
        p.append(cyl("书院_院石灯柱_%d" % i, (x, -5.35, 0.80), 0.14, 1.50,
                     "stone_light", verts=8))
        p.append(box("书院_院石灯罩_%d" % i, (x, -5.35, 1.62), (0.46, 0.46, 0.34),
                     "stone_mid", bevel=0.02))
        p.append(box("书院_院石灯芯_%d" % i, (x, -5.35, 1.64), (0.28, 0.28, 0.20),
                     "window", bevel=0.0))
    return join(p, "书院")


# ---------------------------------------------------------------- 模型：城堡

def build_castle():
    p = []
    # 中央主楼（带双坡顶）
    p.append(box("城堡_主楼基", (0, 0, 0.25), (4.40, 4.40, 0.50), "stone_dark", bevel=0.04))
    p.append(box("城堡_主楼", (0, 0, 2.90), (3.90, 3.90, 4.80), "stone_light", bevel=0.04))
    p.append(box("城堡_主楼带", (0, 0, 5.35), (4.10, 4.10, 0.26), "stone_mid", bevel=0.02))
    p += gable_roof("城堡主楼", 0.0, 0.0, 4.30, 2.00, 5.60, 7.20, "team_shingle", "stone_light")
    # 四角塔（方塔 + 垛口 + 四坡顶）
    for sx in (-1, 1):
        for sy in (-1, 1):
            cx, cy = 3.55 * sx, 3.05 * sy
            tag = "%d%d" % (sx, sy)
            p.append(box("城堡_角塔基_%s" % tag, (cx, cy, 0.22), (2.00, 2.00, 0.44),
                         "stone_dark", bevel=0.03))
            p.append(box("城堡_角塔_%s" % tag, (cx, cy, 3.20), (1.70, 1.70, 6.00),
                         "stone_light", bevel=0.04))
            p.append(box("城堡_角塔带_%s" % tag, (cx, cy, 3.00), (1.84, 1.84, 0.20),
                         "stone_mid", bevel=0.02))
            for sy2 in (-1, 1):
                p += merlon_line("城堡_塔垛_x_%s%d" % (tag, sy2), "x", cx - 0.76, cx + 0.76,
                                 cy + 0.76 * sy2, 6.32, 0.48, 0.30, 0.24, 0.50, "stone_light")
                p += merlon_line("城堡_塔垛_y_%s%d" % (tag, sy2), "y", cy - 0.76, cy + 0.76,
                                 cx + 0.76 * sy2, 6.32, 0.48, 0.30, 0.24, 0.50, "stone_light")
            p.append(cone("城堡_塔顶_%s" % tag, (cx, cy, 7.30), 1.30, 1.35, "team_shingle",
                          verts=4, rot=(0.0, 0.0, math.pi / 4.0)))
    # 幕墙 + 垛口
    for sy in (-1, 1):
        p.append(box("城堡_幕墙_%d" % sy, (0, 3.05 * sy, 1.00), (5.40, 0.60, 2.00),
                     "stone_light", bevel=0.03))
        p += merlon_line("城堡_墙垛_%d" % sy, "x", -2.55, 2.55, 3.05 * sy, 2.00,
                         0.52, 0.40, 0.50, 0.48, "stone_light")
    for sx in (-1, 1):
        p.append(box("城堡_幕墙侧_%d" % sx, (3.55 * sx, 0, 1.00), (0.60, 5.60, 2.00),
                     "stone_light", bevel=0.03))
        p += merlon_line("城堡_墙垛侧_%d" % sx, "y", -2.55, 2.55, 3.55 * sx, 2.00,
                         0.52, 0.40, 0.50, 0.48, "stone_light")
    # 城门
    p.append(box("城堡_门廊", (0, -3.32, 1.35), (2.30, 0.24, 2.70), "stone_mid", bevel=0.02))
    p.append(box("城堡_门洞", (0, -3.45, 1.25), (1.70, 0.14, 2.30), "window", bevel=0.0))
    for sx in (-1, 1):
        p.append(box("城堡_木门_%d" % sx, (0.45 * sx, -3.52, 1.15), (0.80, 0.12, 2.20),
                     "wood_dark", rot=(0.0, 0.0, math.radians(22.0 * sx)), bevel=0.015))
    # 主楼旗
    p.append(cyl("城堡_旗杆", (0, 0, 8.10), 0.06, 2.00, "wood_dark", verts=8))
    p.append(box("城堡_旗", (0.50, 0, 8.85), (0.95, 0.06, 0.60), "team_cloth", bevel=0.0))
    return join(p, "城堡")


# ---------------------------------------------------------------- 模型：修道院

def build_monastery():
    p = []
    p.append(box("修道院_台基", (0.60, 0, 0.22), (7.60, 4.60, 0.44), "stone_dark", bevel=0.04))
    p.append(box("修道院_中殿", (0.60, 0, 2.20), (7.00, 4.10, 3.60), "stone_light", bevel=0.03))
    p.append(box("修道院_腰线", (0.60, 0, 3.98), (7.14, 4.24, 0.20), "stone_mid", bevel=0.02))
    for x in (-1.40, 1.20, 2.80):
        for sy in (-1, 1):
            p.append(box("修道院_扶壁_%d_%d" % (int(x * 10), sy), (x, 2.18 * sy, 2.00),
                         (0.42, 0.52, 3.20), "stone_mid", bevel=0.02))
    p += gable_roof("修道院", 0.60, 0.0, 7.20, 2.30, 4.06, 5.60, "team_shingle", "stone_light")
    # 钟塔
    tx = -3.30
    p.append(box("修道院_塔基", (tx, 0, 0.24), (2.60, 2.60, 0.48), "stone_dark", bevel=0.03))
    p.append(box("修道院_塔身", (tx, 0, 4.10), (2.10, 2.10, 7.40), "stone_light", bevel=0.04))
    for i, z in enumerate((2.60, 5.10, 7.20)):
        p.append(box("修道院_塔环_%d" % i, (tx, 0, z), (2.24, 2.24, 0.20), "stone_mid",
                     bevel=0.0))
    for i in range(4):
        a = math.pi * 0.5 * i
        nx, ny = math.cos(a), math.sin(a)
        p.append(box("修道院_钟窗_%d" % i, (tx + nx * 1.06, ny * 1.06, 7.55),
                     (0.44 if abs(nx) < 0.5 else 0.14, 0.44 if abs(ny) < 0.5 else 0.14, 1.05),
                     "window", rot=(0.0, 0.0, a), bevel=0.0))
    p.append(cone("修道院_塔顶", (tx, 0, 9.20), 1.70, 2.50, "team_shingle", verts=4,
                  rot=(0.0, 0.0, math.pi / 4.0)))
    p.append(cyl("修道院_十字杆", (tx, 0, 10.60), 0.05, 0.60, "gold", verts=8))
    p.append(box("修道院_十字横", (tx, 0, 10.70), (0.42, 0.10, 0.10), "gold", bevel=0.0))
    # 回廊（+Y 侧单坡）
    p.append(box("修道院_回廊台基", (1.00, 2.75, 0.22), (6.20, 1.70, 0.44), "stone_dark",
                 bevel=0.03))
    p.append(box("修道院_回廊墙", (1.00, 3.50, 1.30), (6.10, 0.40, 2.20), "stone_light",
                 bevel=0.03))
    for i, x in enumerate((-1.60, -0.40, 0.80, 2.00, 3.20)):
        p.append(box("修道院_廊柱_%d" % i, (x, 2.20, 1.20), (0.28, 0.28, 2.10), "stone_mid",
                     bevel=0.012))
    p.append(box("修道院_回廊顶", (1.00, 2.85, 2.35), (6.20, 1.90, 0.16), "team_shingle",
                 rot=(math.radians(-14.0), 0.0, 0.0), bevel=0.02))
    # 玫瑰窗 + 拱门 + 侧窗
    p.append(cyl("修道院_玫瑰窗框", (0.60, -2.10, 3.20), 0.62, 0.16, "stone_mid", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("修道院_玫瑰窗", (0.60, -2.20, 3.20), 0.46, 0.10, "window", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(box("修道院_门框", (0.60, -2.12, 1.35), (1.40, 0.26, 2.30), "stone_mid", bevel=0.02))
    p.append(box("修道院_门", (0.60, -2.22, 1.30), (1.00, 0.16, 1.95), "wood_dark", bevel=0.02))
    p.append(cyl("修道院_门拱", (0.60, -2.20, 2.55), 0.52, 0.26, "stone_mid", verts=12,
                 rot=(0.0, math.pi / 2.0, 0.0)))
    for x in (-0.40, 1.50):
        for sy in (-1, 1):
            p.append(box("修道院_侧窗_%d_%d" % (int(x * 10), sy), (x, 2.16 * sy, 3.00),
                         (0.46, 0.16, 1.00), "window", bevel=0.0))
    # 前院花园：矮墙 + 回廊柱 + 喷泉 + 花圃
    p += walled_yard("修道院_院", 4.60, -5.60, -2.70)
    # 庭院雕像
    p.append(box("修道院_院像座", (-2.95, -4.55, 0.32), (0.90, 0.90, 0.50),
                 "stone_dark", bevel=0.02))
    p.append(box("修道院_院像身", (-2.95, -4.55, 1.05), (0.42, 0.40, 0.90),
                 "plaster", bevel=0.03))
    p.append(cyl("修道院_院像头", (-2.95, -4.55, 1.62), 0.20, 0.30, "plaster", verts=8))
    p.append(cyl("修道院_院泉座", (0, -4.20, 0.38), 1.05, 0.55, "stone_mid", verts=10))
    p.append(cyl("修道院_院泉水", (0, -4.20, 0.52), 0.86, 0.12, "window", verts=10))
    p.append(cyl("修道院_院泉柱", (0, -4.20, 0.95), 0.20, 0.90, "stone_light", verts=8))
    p.append(cyl("修道院_院泉盘", (0, -4.20, 1.42), 0.42, 0.14, "stone_light", verts=8))
    for i, x in enumerate((-3.10, 3.10)):
        p.append(box("修道院_院花圃_%d" % i, (x, -3.35, 0.25), (1.40, 0.90, 0.32),
                     "stone_mid", bevel=0.02))
        p.append(box("修道院_院花土_%d" % i, (x, -3.35, 0.44), (1.24, 0.76, 0.16),
                     "soil", bevel=0.0))
        p.append(box("修道院_院花草_%d" % i, (x, -3.35, 0.56), (1.12, 0.66, 0.18),
                     "crop", bevel=0.02))
    return join(p, "修道院")


# ---------------------------------------------------------------- 模型：炮台

def build_gun_platform():
    p = []
    p.append(box("炮台_台基", (0, 0, 0.35), (5.00, 5.00, 0.70), "stone_dark", bevel=0.04))
    p.append(box("炮台_台面", (0, 0, 0.76), (4.70, 4.70, 0.22), "stone_mid", bevel=0.02))
    for sy in (-1, 1):
        p.append(box("炮台_胸墙_%d" % sy, (0.20, 2.10 * sy, 1.30), (4.20, 0.42, 0.90),
                     "stone_light", bevel=0.02))
        p += merlon_line("炮台_垛_%d" % sy, "x", -1.85, 2.25, 2.10 * sy, 1.75,
                         0.50, 0.34, 0.42, 0.44, "stone_light")
    for sx in (-1, 1):
        p.append(box("炮台_侧墙_%d" % sx, (2.05 * sx, 0, 1.30), (0.42, 4.20, 0.90),
                     "stone_light", bevel=0.02))
        p += merlon_line("炮台_侧垛_%d" % sx, "y", -1.85, 1.85, 2.05 * sx, 1.75,
                         0.50, 0.34, 0.42, 0.44, "stone_light")
    # 炮车
    p.append(box("炮台_炮架", (0, 0.10, 1.05), (1.10, 2.10, 0.30), "wood_dark", bevel=0.02))
    for sx in (-1, 1):
        p.append(cyl("炮台_轮_%d" % sx, (0.85 * sx, 0.10, 1.00), 0.55, 0.20, "wood", verts=12,
                     rot=(0.0, math.pi / 2.0, 0.0)))
        p.append(cyl("炮台_轮毂_%d" % sx, (0.85 * sx, 0.10, 1.00), 0.16, 0.24, "wood_dark",
                     verts=8, rot=(0.0, math.pi / 2.0, 0.0)))
    p.append(cyl("炮台_炮管", (0, -0.35, 1.42), 0.26, 2.60, "metal", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("炮台_炮尾", (0, 0.85, 1.42), 0.34, 0.50, "metal", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    p.append(cyl("炮台_炮口箍", (0, -1.55, 1.42), 0.32, 0.18, "metal", verts=12,
                 rot=(math.pi / 2.0, 0.0, 0.0)))
    # 炮弹堆 + 火盆 + 坡道
    for i, (x, y) in enumerate(((1.45, -1.50), (1.75, -1.45), (1.60, -1.20), (-1.45, -1.45))):
        p.append(cyl("炮台_炮弹_%d" % i, (x, y, 1.05), 0.24, 0.30, "stone_dark", verts=10))
    p.append(box("炮台_火盆", (-1.55, 1.30, 1.20), (0.60, 0.60, 0.50), "metal", bevel=0.03))
    p.append(cyl("炮台_火盆焰", (-1.55, 1.30, 1.48), 0.20, 0.14, "gold", verts=8))
    p.append(box("炮台_坡道", (0, -2.55, 0.18), (3.20, 1.30, 0.36), "stone_mid", bevel=0.03))
    p.append(cyl("炮台_旗杆", (-2.10, 2.10, 2.15), 0.04, 1.70, "wood_dark", verts=6))
    p.append(box("炮台_旗", (-1.70, 2.10, 2.75), (0.80, 0.05, 0.44), "team_cloth", bevel=0.0))
    obj = join(p, "炮台")
    # 炮台横向收窄：墙顶炮位不应比城墙宽太多
    obj.scale = (0.55, 0.55, 1.0)
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)
    return obj


# ---------------------------------------------------------------- 模型：农田

def _blob(name, loc, radius, matname, scale=(1.0, 1.0, 1.0), subdiv=1):
    bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=subdiv, radius=radius, location=loc)
    obj = bpy.context.object
    obj.name = name
    obj.scale = scale
    return _assign(obj, matname, 0.0)


def build_berry_bush():
    """野果丛：草地上几丛带红果的灌木 + 倒木/石块/果篮，作为食物资源点。"""
    p = []
    p.append(box("野果丛_地皮", (0, 0, 0.10), (5.90, 5.40, 0.20), "soil", bevel=0.04))
    for i, (x, y, r) in enumerate(((-1.55, -1.10, 0.62), (0.25, -1.65, 0.55),
                                   (1.60, -0.95, 0.58), (-1.05, 1.05, 0.66),
                                   (0.85, 1.30, 0.60), (2.05, 0.55, 0.48),
                                   (-2.10, 0.15, 0.46))):
        p.append(_blob("野果丛_灌木_%d" % i, (x, y, 0.55 + r * 0.55), r,
                       "leaf", scale=(1.15, 1.05, 0.82)))
        p.append(_blob("野果丛_灌木顶_%d" % i, (x + 0.18, y - 0.12, 0.95 + r * 0.55),
                       r * 0.62, "leaf", scale=(1.0, 0.95, 0.85)))
        # 浆果：绕灌木表面撒一圈小红球
        for k in range(5):
            a = 2.1 * k + i * 0.7
            bx = x + math.cos(a) * r * 0.85
            by = y + math.sin(a) * r * 0.85
            bz = 0.72 + r * 0.55 + 0.10 * ((k + i) % 3)
            p.append(_blob("野果丛_果_%d_%d" % (i, k), (bx, by, bz), 0.075,
                           "banner_red", subdiv=1))
    # 草丛点缀
    for i, (x, y) in enumerate(((-2.35, -1.95), (-0.35, -2.25), (1.95, -2.05),
                                (2.45, 1.75), (-2.45, 1.95), (0.05, 2.20))):
        p.append(box("野果丛_草_%d" % i, (x, y, 0.30), (0.55, 0.45, 0.30),
                     "leaf", bevel=0.03))
    # 倒木 + 石头
    p.append(cyl("野果丛_倒木", (-0.10, 0.05, 0.32), 0.20, 2.60, "wood_dark",
                 verts=8, rot=(0.0, math.radians(76.0), 0.0)))
    for i, (x, y, r) in enumerate(((-2.30, -0.60, 0.26), (2.35, -1.70, 0.22),
                                   (2.15, 1.95, 0.20))):
        p.append(_blob("野果丛_石_%d" % i, (x, y, 0.16), r, "stone_alt",
                       scale=(1.15, 0.95, 0.70)))
    # 采集果篮
    p.append(cyl("野果丛_果篮", (0.60, -2.15, 0.32), 0.34, 0.42, "wood", verts=10))
    p.append(cyl("野果丛_篮果", (0.60, -2.15, 0.54), 0.28, 0.16, "banner_red", verts=10))
    return join(p, "野果丛")


# ---------------------------------------------------------------- 导出 + 预览

def layout_and_preview(objs, outdir, suffix=""):
    """把模型摆成一排，做一组 Workbench 预览渲染，并存 .blend。"""
    scene = bpy.context.scene
    placements = [
        (objs["主城"], (-6.8, 0.4, 0.0), 0.0),
        (objs["箭塔"], (-1.6, 2.6, 0.0), 0.0),
        (objs["民居"], (4.6, 1.6, 0.0), 0.0),
        (objs["城墙直段"], (-2.4, -3.6, 0.0), 0.0),
        (objs["城墙拐角"], (0.8, -3.6, 0.0), 0.0),
        # 第二批
        (objs["兵营"], (-6.6, 10.2, 0.0), 0.0),
        (objs["风车磨坊"], (-0.4, 10.8, 0.0), 0.0),
        (objs["集市"], (5.4, 10.4, 0.0), 0.0),
        (objs["礼拜堂"], (-5.2, 17.2, 0.0), 0.0),
        (objs["城门楼"], (2.4, 17.4, 0.0), 0.0),
        (objs["水井"], (7.6, 17.0, 0.0), 0.0),
        # 第三批
        (objs["铁匠铺"], (-7.4, 24.4, 0.0), 0.0),
        (objs["马厩"], (-0.4, 24.6, 0.0), 0.0),
        (objs["粮仓"], (6.2, 24.2, 0.0), 0.0),
        (objs["酒馆"], (-5.2, 31.8, 0.0), 0.0),
        (objs["面包房"], (1.8, 32.0, 0.0), 0.0),
        (objs["织布坊"], (7.8, 31.4, 0.0), 0.0),
        # 第四批（补齐游戏建筑）
        (objs["仓库"], (-8.0, 39.0, 0.0), 0.0),
        (objs["船坞"], (-1.0, 39.4, 0.0), 0.0),
        (objs["攻城车间"], (6.0, 39.0, 0.0), 0.0),
        (objs["炮塔"], (-7.0, 47.0, 0.0), 0.0),
        (objs["重装武器厂"], (0.0, 47.4, 0.0), 0.0),
        (objs["炮台"], (6.6, 46.8, 0.0), 0.0),
        (objs["瞭望塔"], (-7.0, 55.0, 0.0), 0.0),
        (objs["书院"], (-1.0, 55.6, 0.0), 0.0),
        (objs["城堡"], (5.8, 55.0, 0.0), 0.0),
        (objs["修道院"], (-1.4, 64.4, 0.0), 0.0),
        (objs["野果丛"], (5.2, 64.0, 0.0), 0.0),
    ]
    for obj, loc, rz in placements:
        obj.location = loc
        obj.rotation_euler[2] = rz

    # 地面
    bpy.ops.mesh.primitive_plane_add(size=80.0, location=(0, 0, -0.01))
    ground = bpy.context.object
    ground.name = "preview_ground"
    ground.data.materials.append(_fallback_mat("ground") if TEXTURES["enabled"] else get_mat("ground"))

    # 灯光（Workbench 用不到，但 Cycles/EEVEE 下可直接用）
    bpy.ops.object.light_add(type="SUN", location=(6, -8, 12))
    sun = bpy.context.object
    sun.data.energy = 3.5
    sun.rotation_euler = (math.radians(48), 0, math.radians(35))

    # 相机
    bpy.ops.object.camera_add(location=(0, 0, 0))
    cam = bpy.context.object
    cam.data.lens = 52.0
    scene.camera = cam

    scene.render.engine = "BLENDER_WORKBENCH"
    scene.display.render_aa = "8"
    sh = scene.display.shading
    sh.light = "STUDIO"
    try:
        sh.studio_light = "Default"
    except Exception:
        pass
    sh.color_type = "TEXTURE" if TEXTURES["enabled"] else "MATERIAL"
    sh.show_shadows = True
    sh.shadow_intensity = 0.35
    sh.show_cavity = True
    sh.cavity_type = "BOTH"
    sh.curvature_ridge_factor = 0.8
    sh.curvature_valley_factor = 0.8
    sh.background_type = "VIEWPORT"
    sh.background_color = (0.10, 0.11, 0.13)
    scene.render.image_settings.file_format = "PNG"
    scene.render.film_transparent = False

    def frame(target, objs_included, dist_mul=1.0):
        lo = Vector((1e9, 1e9, 1e9))
        hi = Vector((-1e9, -1e9, -1e9))
        for o in objs_included:
            for corner in o.bound_box:
                w = o.matrix_world @ Vector(corner)
                lo = Vector((min(lo[i], w[i]) for i in range(3)))
                hi = Vector((max(hi[i], w[i]) for i in range(3)))
        center = (lo + hi) / 2.0
        radius = max((hi - lo).length / 2.0, 1.0)
        direction = Vector((0.62, -1.0, 0.55)).normalized()
        dist = radius * 3.4 * dist_mul
        bpy.context.view_layer.update()
        for _ in range(10):
            cam.location = center + direction * dist
            cam.rotation_euler = (center - cam.location).to_track_quat("-Z", "Y").to_euler()
            bpy.context.view_layer.update()
            inv = cam.matrix_world.inverted()
            aspect = scene.render.resolution_y / float(scene.render.resolution_x)
            extent = 0.0
            for o in objs_included:
                for corner in o.bound_box:
                    w = o.matrix_world @ Vector(corner)
                    c = inv @ w
                    if c.z >= -0.05:
                        extent = max(extent, 9.9)
                        continue
                    ndc_y = (c.y / -c.z) / math.tan(cam.data.angle_y / 2.0)
                    ndc_x = (c.x / -c.z) / (math.tan(cam.data.angle_y / 2.0) / aspect)
                    extent = max(extent, abs(ndc_x), abs(ndc_y))
            if extent <= 0.92:
                break
            dist *= extent * 1.06
        return center

    # 全景
    scene.render.resolution_x = 1600
    scene.render.resolution_y = 900
    frame(Vector((0, 0, 2)), [o for o, _, _ in placements])
    shot = os.path.join(outdir, "preview-workbench-set%s.png" % suffix)
    scene.render.filepath = shot
    bpy.ops.render.render(write_still=True)
    print("[medieval] rendered %s" % shot)

    # 主堡特写
    scene.render.resolution_x = 1100
    scene.render.resolution_y = 1100
    frame(Vector((0, 0, 3)), [objs["主城"]], dist_mul=1.15)
    shot2 = os.path.join(outdir, "preview-workbench-keep%s.png" % suffix)
    scene.render.filepath = shot2
    bpy.ops.render.render(write_still=True)
    print("[medieval] rendered %s" % shot2)

    # 保存可编辑源文件
    blend = os.path.join(outdir, "medieval-set%s.blend" % suffix)
    bpy.ops.wm.save_as_mainfile(filepath=blend)
    print("[medieval] saved %s" % blend)


def reset_scene():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    _mats.clear()
    TEXTURES["mats"].clear()


def load_textures(outdir):
    """读每个材质一张的无缝贴图；缺文件就退回纯色模式。"""
    texdir = os.path.join(outdir, "textures")
    if not os.path.isdir(texdir):
        print("[medieval] 找不到 textures/，退回纯色模式（先跑 make_textures.py）")
        return False
    pngs = [f for f in os.listdir(texdir) if f.lower().endswith((".jpg", ".png"))]
    if not pngs:
        print("[medieval] textures/ 是空的，退回纯色模式")
        return False
    TEXTURES.update(enabled=True, dir=texdir)
    print("[medieval] 手绘模式：%d 张材质贴图（%s）" % (len(pngs), texdir))
    return True


def main():
    argv = sys.argv
    args = argv[argv.index("--") + 1:] if "--" in argv else []
    outdir = os.path.abspath("models/medieval")
    if "--out" in args:
        outdir = os.path.abspath(args[args.index("--out") + 1])
    preview_dir = outdir
    if "--preview" in args:
        preview_dir = os.path.abspath(args[args.index("--preview") + 1])
    flat = "--flat" in args
    only = None
    if "--only" in args:
        raw_only = args[args.index("--only") + 1]
        only = {x.strip() for x in raw_only.split(",") if x.strip()}
    no_preview = "--no-preview" in args
    force = "--force" in args

    # 脚本/贴图/参数都没变时直接跳过，省掉整轮 Blender 构建
    def _build_signature():
        import hashlib
        h = hashlib.md5()
        h.update(open(os.path.abspath(__file__), "rb").read())
        texdir = os.path.join(outdir, "textures")
        if os.path.isdir(texdir):
            for fname in sorted(os.listdir(texdir)):
                if fname.lower().endswith((".jpg", ".png")):
                    h.update(fname.encode("utf-8"))
                    h.update(open(os.path.join(texdir, fname), "rb").read())
        h.update(("flat=%s|only=%s" % (flat, ",".join(sorted(only or [])))).encode("utf-8"))
        return h.hexdigest()

    sig_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".build_cache.json")
    signature = _build_signature()
    if not force and os.path.exists(sig_path):
        import json
        try:
            with open(sig_path, encoding="utf-8") as f:
                cached = json.load(f).get("signature")
        except Exception:
            cached = None
        if cached == signature:
            print("[medieval] 脚本和贴图都没变，跳过本轮构建（加 --force 可强制）")
            return

    os.makedirs(outdir, exist_ok=True)
    os.makedirs(preview_dir, exist_ok=True)

    reset_scene()
    if not flat:
        load_textures(outdir)

    builders = [
        ("主城", build_castle_keep),
        ("箭塔", build_arrow_tower),
        ("城墙直段", build_wall_straight),
        ("城墙拐角", build_wall_corner),
        ("民居", build_house),
        ("兵营", build_barracks),
        ("风车磨坊", build_windmill),
        ("集市", build_market),
        ("礼拜堂", build_chapel),
        ("城门楼", build_gatehouse),
        ("水井", build_well),
        # 第三批（生活/生产建筑）
        ("铁匠铺", build_forge),
        ("马厩", build_stable),
        ("粮仓", build_granary),
        ("酒馆", build_tavern),
        ("面包房", build_bakery),
        ("织布坊", build_weavers),
        # 第四批（补齐游戏内缺失的建筑，名称与 EntityDatabase 一致）
        ("仓库", build_warehouse),
        ("船坞", build_shipyard),
        ("攻城车间", build_siege_workshop),
        ("炮塔", build_cannon_tower),
        ("重装武器厂", build_heavy_factory),
        ("瞭望塔", build_watchtower),
        ("书院", build_academy),
        ("城堡", build_castle),
        ("修道院", build_monastery),
        ("炮台", build_gun_platform),
        ("野果丛", build_berry_bush),
    ]
    if only:
        builders = [b for b in builders if b[0] in only]
        if not builders:
            print("[medieval] --only 没有匹配到建筑：%s" % ",".join(sorted(only)))
            return
    objs = {}
    no_tier = {"城墙直段", "城墙拐角", "野果丛"}
    for name, fn in builders:
        default_obj = None
        tier_range = (3,) if name in no_tier else range(1, 6)
        for tier in tier_range:
            globals()["TIER"] = tier
            obj = fn()
            if name not in no_tier:
                obj = apply_tier_style(obj)
            _recenter_model(obj)
            if TEXTURES["enabled"]:
                finish_handpainted_colors(obj)
                for child in obj.children_recursive:
                    if child.type == "MESH":
                        finish_handpainted_colors(child)
            export_glb(obj, os.path.join(outdir, "%s_Lv%d.glb" % (name, tier)))
            if tier == 3:
                default_obj = obj
            else:
                # 连同风车等可旋转子节点一起删掉，避免下一级重名成 .001/.002
                for child in list(obj.children_recursive):
                    bpy.data.objects.remove(child, do_unlink=True)
                bpy.data.objects.remove(obj, do_unlink=True)
        # Lv3 变体同时导出为默认模型，供预览脚本、菜单展示等不带等级的引用使用
        if default_obj is not None:
            objs[default_obj.name] = default_obj
            export_glb(default_obj, os.path.join(outdir, name + ".glb"))

    suffix = "" if TEXTURES["enabled"] else "-flat"
    if no_preview or only:
        print("[medieval] 跳过预览渲染（--no-preview 或 --only）")
    else:
        layout_and_preview(objs, preview_dir, suffix)

    # 记录签名，下次脚本/贴图没变就可以直接跳过（--only 的局部构建不写缓存）
    if not only:
        try:
            import json
            with open(sig_path, "w", encoding="utf-8") as f:
                json.dump({"signature": signature}, f)
        except Exception as exc:
            print("[medieval] 写构建缓存失败：%s" % exc)
    print("[medieval] all done")


if __name__ == "__main__":
    try:
        main()
    except Exception:
        traceback.print_exc()
        sys.exit(3)

"""读取 models/medieval/*.glb 做产品级预览渲染（Cycles CPU），顺便验证 GLB 能否回读。

用法：
    blender.exe -b --factory-startup -P tools/blender/preview_render.py -- ^
        --glbdir "models/medieval" --out "models/medieval"

产物：
  preview-medieval-set.png   五个模型摆在一起的全景
  preview-walls.png          城墙直段 + 拐角的特写
打印每个模型的包围盒，确认 origin 在底面中心（Godot 里 y=0 落地）。
"""

import math
import os
import sys
import traceback

import bpy
from mathutils import Vector

PLACEMENTS = [
    # 第一批：主城 / 箭塔 / 民居 / 城墙
    ("主城", (-6.8, 0.4, 0.0), 0.0, "old"),
    ("箭塔", (-1.6, 2.6, 0.0), 0.0, "old"),
    ("民居", (4.6, 1.6, 0.0), 0.0, "old"),
    ("城墙直段", (-2.4, -3.6, 0.0), 0.0, "old"),
    ("城墙拐角", (0.8, -3.6, 0.0), 0.0, "old"),
    # 第二批：兵营 / 风车磨坊 / 集市 / 礼拜堂 / 城门楼 / 水井
    ("兵营", (-8.6, 20.2, 0.0), 0.0, "new"),
    ("风车磨坊", (-1.2, 21.8, 0.0), 0.0, "new"),
    ("集市", (6.8, 20.8, 0.0), 0.0, "new"),
    ("礼拜堂", (-4.2, 31.4, 0.0), 0.0, "new"),
    ("城门楼", (5.2, 30.6, 0.0), 0.0, "new"),
    ("水井", (10.4, 27.0, 0.0), 0.0, "new"),
    # 第三批：铁匠铺 / 马厩 / 粮仓 / 酒馆 / 面包房 / 织布坊
    ("铁匠铺", (-15.0, 40.0, 0.0), 0.0, "new2"),
    ("马厩", (-8.0, 40.0, 0.0), 0.0, "new2"),
    ("粮仓", (-1.8, 40.0, 0.0), 0.0, "new2"),
    ("酒馆", (5.0, 40.0, 0.0), 0.0, "new2"),
    ("面包房", (12.2, 40.0, 0.0), -0.42, "new2"),
    ("织布坊", (19.4, 40.0, 0.0), 0.0, "new2"),
    # 第四批 A：补齐游戏内缺失建筑（仓库 / 船坞 / 攻城车间 / 炮塔 / 重装武器厂 / 炮台）
    ("仓库", (-17.5, 62.0, 0.0), 0.0, "new3"),
    ("船坞", (-9.6, 62.0, 0.0), 0.0, "new3"),
    ("攻城车间", (-1.6, 62.0, 0.0), 0.0, "new3"),
    ("炮塔", (7.0, 62.0, 0.0), 0.0, "new3"),
    ("重装武器厂", (13.8, 62.0, 0.0), 0.0, "new3"),
    ("炮台", (21.2, 62.0, 0.0), 0.0, "new3"),
    # 第四批 B：瞭望塔 / 书院 / 城堡 / 修道院 / 农田
    ("瞭望塔", (-16.2, 84.0, 0.0), 0.0, "new4"),
    ("书院", (-7.6, 84.0, 0.0), 0.0, "new4"),
    ("城堡", (2.2, 84.0, 0.0), 0.0, "new4"),
    ("修道院", (12.6, 84.0, 0.0), 0.0, "new4"),
    ("野果丛", (21.8, 84.0, 0.0), 0.0, "new4"),
]


def reset():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = 48
    scene.cycles.use_denoising = True
    scene.cycles.max_bounces = 6
    scene.render.film_transparent = False
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format = "PNG"
    scene.render.image_settings.color_mode = "RGB"
    scene.view_settings.view_transform = "AgX"
    try:
        scene.view_settings.look = "AgX - Punchy"
    except Exception:
        pass
    scene.view_settings.exposure = 0.45

    world = bpy.data.worlds.new("preview_world")
    scene.world = world
    world.use_nodes = True
    bg = world.node_tree.nodes["Background"]
    bg.inputs[0].default_value = (0.035, 0.040, 0.050, 1.0)
    bg.inputs[1].default_value = 0.7


def look_at(obj, target):
    direction = Vector(target) - obj.location
    obj.rotation_euler = direction.to_track_quat("-Z", "Y").to_euler()


def area_light(name, loc, target, size, energy, color=(1.0, 0.97, 0.92)):
    bpy.ops.object.light_add(type="AREA", location=loc)
    light = bpy.context.object
    light.name = name
    light.data.shape = "SQUARE"
    light.data.size = size
    light.data.energy = energy
    light.data.color = color
    look_at(light, target)
    return light


def import_glb(path):
    objects = []
    before = set(bpy.data.objects)
    bpy.ops.import_scene.gltf(filepath=path)
    for obj in set(bpy.data.objects) - before:
        if obj.type == "MESH":
            objects.append(obj)
    return objects


TEAM_COLORS = {
    "old": (0.20, 0.58, 1.00),
    "new": (1.00, 0.30, 0.16),
    "new2": (0.25, 0.85, 0.40),
    "new3": (0.55, 0.32, 0.92),
    "new4": (1.00, 0.66, 0.10),
}


def tint_team_materials(objects, color):
    """把 team_* 材质乘上阵营色，和游戏内 ClientRenderer 的染色方式一致。"""
    col = (color[0], color[1], color[2], 1.0)
    for obj in objects:
        if obj.type != "MESH":
            continue
        for slot in obj.material_slots:
            mat = slot.material
            if mat is None or "team" not in (mat.name or "").lower():
                continue
            m = mat.copy()
            nt = m.node_tree
            bsdf = next((n for n in nt.nodes if n.type == "BSDF_PRINCIPLED"), None)
            if bsdf is None:
                continue
            sock = bsdf.inputs.get("Base Color")
            if sock is None:
                continue
            link = next((l for l in nt.links if l.to_socket == sock), None)
            if link is None:
                sock.default_value = col
            else:
                src = link.from_socket
                nt.links.remove(link)
                mix = nt.nodes.new("ShaderNodeMixRGB")
                mix.blend_type = "MULTIPLY"
                mix.inputs["Fac"].default_value = 1.0
                mix.inputs["Color2"].default_value = col
                nt.links.new(src, mix.inputs["Color1"])
                nt.links.new(mix.outputs["Color"], sock)
            slot.material = m


def world_bbox(objects):
    lo = Vector((1e9, 1e9, 1e9))
    hi = Vector((-1e9, -1e9, -1e9))
    for obj in objects:
        for corner in obj.bound_box:
            w = obj.matrix_world @ Vector(corner)
            for i in range(3):
                lo[i] = min(lo[i], w[i])
                hi[i] = max(hi[i], w[i])
    return lo, hi


def frame_camera(cam, scene, points, direction=(0.62, -1.0, 0.52), margin=1.0):
    lo = Vector((1e9, 1e9, 1e9))
    hi = Vector((-1e9, -1e9, -1e9))
    for p in points:
        for i in range(3):
            lo[i] = min(lo[i], p[i])
            hi[i] = max(hi[i], p[i])
    center = (lo + hi) / 2.0
    radius = max((hi - lo).length / 2.0, 1.0)
    d = Vector(direction).normalized()
    dist = radius * 3.0
    aspect = scene.render.resolution_x / float(scene.render.resolution_y)
    tan_v = math.tan(cam.data.angle_y / 2.0)
    for _ in range(12):
        cam.location = center + d * dist
        look_at(cam, center)
        bpy.context.view_layer.update()
        inv = cam.matrix_world.inverted()
        extent = 0.0
        for p in points:
            c = inv @ p
            if c.z >= -0.05:
                extent = max(extent, 9.0)
                continue
            ndc_y = (c.y / -c.z) / tan_v
            ndc_x = (c.x / -c.z) / (tan_v * aspect)
            extent = max(extent, abs(ndc_x), abs(ndc_y))
        if extent <= 0.90:
            break
        dist *= extent * 1.05
    # 最后按构图系数推拉镜头（>1 更宽松，<1 更紧凑）
    cam.location = center + d * dist * margin
    look_at(cam, center)
    bpy.context.view_layer.update()
    return center


def bbox_points(objects):
    pts = []
    for obj in objects:
        for corner in obj.bound_box:
            pts.append(obj.matrix_world @ Vector(corner))
    return pts


def main():
    argv = sys.argv
    args = argv[argv.index("--") + 1:] if "--" in argv else []
    glbdir = os.path.abspath("models/medieval")
    outdir = glbdir
    group_filter = None
    for i, a in enumerate(args):
        if a == "--glbdir":
            glbdir = os.path.abspath(args[i + 1])
        elif a == "--out":
            outdir = os.path.abspath(args[i + 1])
        elif a == "--group":
            group_filter = args[i + 1]
    os.makedirs(outdir, exist_ok=True)

    reset()
    scene = bpy.context.scene

    # 地面
    bpy.ops.mesh.primitive_plane_add(size=90.0, location=(0, 0, 0))
    ground = bpy.context.object
    mat = bpy.data.materials.new("ground")
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes["Principled BSDF"]
    bsdf.inputs["Base Color"].default_value = (0.070, 0.073, 0.070, 1.0)
    bsdf.inputs["Roughness"].default_value = 0.9
    ground.data.materials.append(mat)

    loaded = []
    group_objs = {}
    for entry in PLACEMENTS:
        name, loc, rz, group = entry
        if group_filter and group != group_filter:
            continue
        path = os.path.join(glbdir, name + ".glb")
        if not os.path.exists(path):
            print("[preview] MISSING %s" % path)
            continue
        objs = import_glb(path)
        root = bpy.data.objects.new("root_" + name, None)
        bpy.context.collection.objects.link(root)
        root.location = loc
        root.rotation_euler[2] = rz
        for obj in objs:
            obj.parent = root
        bpy.context.view_layer.update()
        lo, hi = world_bbox(objs)
        print("[preview] %-14s bbox min=(%.2f, %.2f, %.2f) max=(%.2f, %.2f, %.2f) size=(%.2f, %.2f, %.2f)"
              % (name, lo.x, lo.y, lo.z, hi.x, hi.y, hi.z,
                 hi.x - lo.x, hi.y - lo.y, hi.z - lo.z))
        loaded.extend(objs)
        group_objs.setdefault(group, []).extend(objs)

    def hide_only(objs):
        keep = set(objs)
        for o in loaded:
            o.hide_render = o not in keep

    bpy.ops.object.camera_add(location=(0, 0, 0))
    cam = bpy.context.object
    cam.data.lens = 58.0
    scene.camera = cam

    # 三点布光（默认对准第一批的位置）
    light_target = Vector((0.0, 0.0, 3.0))
    lights = [
        area_light("key", (9.0, -15.0, 17.0), light_target, 12.0, 5200.0, (1.0, 0.96, 0.88)),
        area_light("fill", (-16.0, -8.0, 9.0), light_target, 14.0, 1500.0, (0.78, 0.86, 1.0)),
        area_light("rim", (2.0, 14.0, 11.0), light_target, 10.0, 2600.0, (1.0, 0.90, 0.78)),
    ]

    # 第一批合影
    old_objs = group_objs.get("old", [])
    if old_objs:
        tint_team_materials(old_objs, TEAM_COLORS["old"])
        hide_only(old_objs)
        scene.render.resolution_x = 1680
        scene.render.resolution_y = 960
        cam.data.lens = 58.0
        frame_camera(cam, scene, bbox_points(old_objs))
        out1 = os.path.join(outdir, "preview-medieval-set.png")
        scene.render.filepath = out1
        bpy.ops.render.render(write_still=True)
        print("[preview] rendered %s" % out1)

    # 城墙特写
    wall_objs = [o for o in loaded if o.name.startswith(("城墙直段", "城墙拐角"))]
    if not wall_objs:
        print("[preview] 本组没有城墙模块，跳过城墙特写")
    else:
        hide_only(wall_objs)
        scene.render.resolution_x = 1500
        scene.render.resolution_y = 900
        cam.data.lens = 85.0
        frame_camera(cam, scene, bbox_points(wall_objs), direction=(0.40, -1.0, 0.38), margin=1.30)
        out2 = os.path.join(outdir, "preview-walls.png")
        scene.render.filepath = out2
        bpy.ops.render.render(write_still=True)
        print("[preview] rendered %s" % out2)

    # 主城特写
    keep_objs = [o for o in loaded if o.name.startswith("主城")]
    if keep_objs:
        hide_only(keep_objs)
        scene.render.resolution_x = 1100
        scene.render.resolution_y = 1100
        cam.data.lens = 68.0
        frame_camera(cam, scene, bbox_points(keep_objs), direction=(0.55, -1.0, 0.42), margin=0.92)
        out3 = os.path.join(outdir, "preview-castle-keep.png")
        scene.render.filepath = out3
        bpy.ops.render.render(write_still=True)
        print("[preview] rendered %s" % out3)

    # 各组合影：把灯搬到该组中心再拍
    def render_group(group, filename, direction=(0.62, -1.0, 0.48), margin=1.0, lens=62.0,
                     height=2.6):
        nonlocal light_target
        objs = group_objs.get(group, [])
        if not objs:
            return
        tint_team_materials(objs, TEAM_COLORS.get(group, (0.20, 0.58, 1.00)))
        pts = bbox_points(objs)
        lo = Vector([min(p[i] for p in pts) for i in range(3)])
        hi = Vector([max(p[i] for p in pts) for i in range(3)])
        target = Vector(((lo.x + hi.x) / 2.0, (lo.y + hi.y) / 2.0, height))
        delta = target - light_target
        for light in lights:
            light.location = light.location + delta
            look_at(light, target)
        light_target = target
        hide_only(objs)
        scene.render.resolution_x = 1680
        scene.render.resolution_y = 960
        cam.data.lens = lens
        frame_camera(cam, scene, pts, direction=direction, margin=margin)
        path = os.path.join(outdir, filename)
        scene.render.filepath = path
        bpy.ops.render.render(write_still=True)
        print("[preview] rendered %s" % path)

    render_group("new", "preview-medieval-new.png")
    render_group("new2", "preview-medieval-new2.png",
                 direction=(0.45, -1.0, 0.40), margin=1.08, lens=78.0, height=2.4)
    render_group("new3", "preview-medieval-new3.png",
                 direction=(0.45, -1.0, 0.42), margin=1.10, lens=76.0)
    render_group("new4", "preview-medieval-new4.png",
                 direction=(0.45, -1.0, 0.40), margin=1.10, lens=70.0)

    # 阵营主色对比图：同一栋兵营 × 6 种阵营色
    demo_colors = [
        (1.00, 0.20, 0.10), (0.20, 0.60, 1.00), (1.00, 0.65, 0.00),
        (0.50, 0.30, 0.90), (0.20, 0.85, 0.40), (0.00, 0.85, 0.85),
    ]
    demo_glb = os.path.join(glbdir, "兵营_Lv1.glb")
    if group_filter is None and os.path.exists(demo_glb):
        hide_only([])
        demo_objs = []
        for i, col in enumerate(demo_colors):
            objs = import_glb(demo_glb)
            root = bpy.data.objects.new("team_demo_%d" % i, None)
            bpy.context.collection.objects.link(root)
            root.location = ((i - 2.5) * 9.5, 30.0, 0.0)
            for ob in objs:
                ob.parent = root
            bpy.context.view_layer.update()
            tint_team_materials(objs, col)
            demo_objs.extend(objs)
        pts = bbox_points(demo_objs)
        lo = Vector([min(q[i] for q in pts) for i in range(3)])
        hi = Vector([max(q[i] for q in pts) for i in range(3)])
        target = Vector(((lo.x + hi.x) / 2.0, (lo.y + hi.y) / 2.0, 2.4))
        delta = target - light_target
        for light in lights:
            light.location = light.location + delta
            look_at(light, target)
        scene.render.resolution_x = 1680
        scene.render.resolution_y = 800
        cam.data.lens = 58.0
        frame_camera(cam, scene, pts, direction=(0.30, -1.0, 0.32), margin=1.08)
        demo_path = os.path.join(outdir, "preview-team-colors.png")
        scene.render.filepath = demo_path
        bpy.ops.render.render(write_still=True)
        print("[preview] rendered %s" % demo_path)

    for o in loaded:
        o.hide_render = False

    blend = os.path.join(outdir, "previews.blend")
    bpy.ops.wm.save_as_mainfile(filepath=blend)
    print("[preview] done")


if __name__ == "__main__":
    try:
        main()
    except Exception:
        traceback.print_exc()
        sys.exit(3)

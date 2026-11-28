"""建筑等级变体对比渲染（Blender 无头）。

读取 models/medieval/<名称>_Lv1..Lv5.glb，两行（主城 / 兵营）并排渲染，
用来检查"木构茅草 → 木石混构 → 石砌 → 精石+角楼 → 大理石+金饰"的样式差异。

用法：
    blender.exe -b --factory-startup -P tools/blender/preview_levels.py -- ^
        --glbdir models/medieval --out models/medieval
"""

import math
import os
import sys
import traceback

import bpy
from mathutils import Vector

ROW_SPACING = 4.0
COL_SPACING = 8.0


def reset():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = 48
    scene.cycles.use_denoising = True
    scene.render.image_settings.file_format = "PNG"
    scene.render.resolution_x = 1680
    scene.render.resolution_y = 820
    scene.view_settings.view_transform = "AgX"
    try:
        scene.view_settings.look = "AgX - Punchy"
    except Exception:
        pass
    scene.view_settings.exposure = 0.45
    world = bpy.data.worlds.new("w")
    scene.world = world
    world.use_nodes = True
    bg = world.node_tree.nodes["Background"]
    bg.inputs[0].default_value = (0.035, 0.040, 0.050, 1.0)
    bg.inputs[1].default_value = 0.7


def look_at(obj, target):
    direction = Vector(target) - obj.location
    obj.rotation_euler = direction.to_track_quat("-Z", "Y").to_euler()


def area_light(name, loc, target, size, energy, color):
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
    before = set(bpy.data.objects)
    bpy.ops.import_scene.gltf(filepath=path)
    return [o for o in set(bpy.data.objects) - before if o.type == "MESH"]


def add_label(text, x, y, z):
    bpy.ops.object.text_add(location=(x, y, z), rotation=(math.radians(90.0), 0.0, 0.0))
    obj = bpy.context.object
    obj.data.body = text
    obj.data.align_x = "CENTER"
    obj.data.size = 0.72
    mat = bpy.data.materials.new("label_" + text)
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes["Principled BSDF"]
    bsdf.inputs["Base Color"].default_value = (0.9, 0.9, 0.85, 1.0)
    bsdf.inputs["Emission Color"].default_value = (1.0, 0.95, 0.85, 1.0)
    bsdf.inputs["Emission Strength"].default_value = 0.6
    obj.data.materials.append(mat)
    return obj


def frame_camera(cam, scene, points, direction=(0.30, -1.0, 0.46), margin=1.35):
    lo = Vector([min(p[i] for p in points) for i in range(3)])
    hi = Vector([max(p[i] for p in points) for i in range(3)])
    center = (lo + hi) / 2.0
    radius = max((hi - lo).length / 2.0, 1.0)
    d = Vector(direction).normalized()
    dist = radius * 3.0
    aspect = scene.render.resolution_x / float(scene.render.resolution_y)
    tan_v = math.tan(cam.data.angle_y / 2.0)
    for _ in range(14):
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
    cam.location = center + d * dist * margin
    look_at(cam, center)
    bpy.context.view_layer.update()


def main():
    args = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    glbdir = os.path.abspath("models/medieval")
    outdir = glbdir
    rows = ["主城"]
    suffix = ""
    for i, a in enumerate(args):
        if a == "--glbdir":
            glbdir = os.path.abspath(args[i + 1])
        elif a == "--out":
            outdir = os.path.abspath(args[i + 1])
        elif a == "--rows":
            rows = [r for r in args[i + 1].split(",") if r]
        elif a == "--suffix":
            suffix = args[i + 1]
    os.makedirs(outdir, exist_ok=True)

    reset()
    scene = bpy.context.scene

    bpy.ops.mesh.primitive_plane_add(size=220.0, location=(0, 0, 0))
    ground = bpy.context.object
    mat = bpy.data.materials.new("ground")
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes["Principled BSDF"]
    bsdf.inputs["Base Color"].default_value = (0.07, 0.073, 0.07, 1.0)
    bsdf.inputs["Roughness"].default_value = 0.9
    ground.data.materials.append(mat)

    points = []
    row_count = len(rows)
    for row_index, name in enumerate(rows):
        for tier in range(1, 6):
            path = os.path.join(glbdir, "%s_Lv%d.glb" % (name, tier))
            if not os.path.exists(path):
                print("[levels] MISSING %s" % path)
                continue
            objs = import_glb(path)
            root = bpy.data.objects.new("root_%s_%d" % (name, tier), None)
            bpy.context.collection.objects.link(root)
            root.location = ((tier - 3) * COL_SPACING,
                             (row_index - (row_count - 1) / 2.0) * ROW_SPACING, 0.0)
            for ob in objs:
                ob.parent = root
            bpy.context.view_layer.update()
            for ob in objs:
                for corner in ob.bound_box:
                    points.append(ob.matrix_world @ Vector(corner))
            if row_index == 0:
                label_y = -6.4
                add_label("Lv.%d" % tier, (tier - 3) * COL_SPACING, label_y, 0.15)
                points.append(Vector(((tier - 3) * COL_SPACING, label_y, 0.15)))

    bpy.ops.object.camera_add(location=(0, 0, 0))
    cam = bpy.context.object
    cam.data.lens = 62.0
    scene.camera = cam

    center = Vector((0.0, 0.0, 2.0))
    area_light("key", (10.0, -18.0, 19.0), center, 14.0, 7200.0, (1.0, 0.96, 0.88))
    area_light("fill", (-18.0, -9.0, 10.0), center, 16.0, 2000.0, (0.78, 0.86, 1.0))
    area_light("rim", (2.0, 18.0, 13.0), center, 12.0, 3200.0, (1.0, 0.90, 0.78))

    frame_camera(cam, scene, points)
    path = os.path.join(outdir, "preview-level-tiers%s.png" % suffix)
    scene.render.filepath = path
    bpy.ops.render.render(write_still=True)
    print("[levels] rendered %s" % path)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        traceback.print_exc()
        sys.exit(3)

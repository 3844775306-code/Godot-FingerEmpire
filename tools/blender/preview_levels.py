"""建筑等级材质对比渲染（Blender 无头）。

读 models/medieval/主城.glb 五次，按 BuildingLevelVisual.TIER_MATERIAL 的同一套
亮度/色调/粗糙度/金属度规则模拟 Lv.1~Lv.5，用来检查等级材质变化是否够明显。

用法：
    blender.exe -b --factory-startup -P tools/blender/preview_levels.py -- ^
        --glb models/medieval/主城.glb --out models/medieval
"""

import math
import os
import sys
import traceback

import bpy
from mathutils import Vector

# 与 scripts/effects/BuildingLevelVisual.gd 的 TIER_MATERIAL 保持一致
LEVELS = [
    (1.00, (1.00, 1.00, 1.00), 0.00, 0.00),
    (1.05, (1.10, 0.97, 0.84), -0.06, 0.03),
    (1.12, (0.98, 1.06, 1.14), -0.12, 0.06),
    (1.20, (1.28, 1.10, 0.76), -0.20, 0.13),
    (1.28, (1.14, 0.92, 1.28), -0.28, 0.22),
]


def reset():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = 48
    scene.cycles.use_denoising = True
    scene.render.image_settings.file_format = "PNG"
    scene.render.resolution_x = 1680
    scene.render.resolution_y = 800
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


def apply_level(objs, level_index):
    bright, tint, rough_add, metal_add = LEVELS[level_index]
    for obj in objs:
        for slot in obj.material_slots:
            mat = slot.material
            if mat is None:
                continue
            is_team = "team" in (mat.name or "").lower()
            m = mat.copy()
            nt = m.node_tree
            bsdf = next((n for n in nt.nodes if n.type == "BSDF_PRINCIPLED"), None)
            if bsdf is None:
                continue
            col = tint if not is_team else (1.0, 1.0, 1.0)
            factor = (col[0] * bright, col[1] * bright, col[2] * bright, 1.0)
            base = bsdf.inputs["Base Color"]
            link = next((l for l in nt.links if l.to_socket == base), None)
            if link is None:
                old = base.default_value
                base.default_value = (old[0] * factor[0], old[1] * factor[1], old[2] * factor[2], 1.0)
            else:
                src = link.from_socket
                nt.links.remove(link)
                mix = nt.nodes.new("ShaderNodeMixRGB")
                mix.blend_type = "MULTIPLY"
                mix.inputs["Fac"].default_value = 1.0
                mix.inputs["Color1"].default_value = factor
                nt.links.new(src, mix.inputs["Color2"])
                nt.links.new(mix.outputs["Color"], base)
            if not bsdf.inputs["Roughness"].is_linked:
                bsdf.inputs["Roughness"].default_value = max(
                    0.05, min(1.0, bsdf.inputs["Roughness"].default_value + rough_add))
            if not bsdf.inputs["Metallic"].is_linked:
                bsdf.inputs["Metallic"].default_value = max(
                    0.0, min(1.0, bsdf.inputs["Metallic"].default_value + metal_add))
            slot.material = m


def add_label(text, x, y, z):
    bpy.ops.object.text_add(location=(x, y, z), rotation=(math.radians(90.0), 0.0, 0.0))
    obj = bpy.context.object
    obj.data.body = text
    obj.data.align_x = "CENTER"
    obj.data.size = 0.7
    mat = bpy.data.materials.new("label_" + text)
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes["Principled BSDF"]
    bsdf.inputs["Base Color"].default_value = (0.9, 0.9, 0.85, 1.0)
    bsdf.inputs["Emission Color"].default_value = (1.0, 0.95, 0.85, 1.0)
    bsdf.inputs["Emission Strength"].default_value = 0.6
    obj.data.materials.append(mat)
    return obj


def frame_camera(cam, scene, points, direction=(0.35, -1.0, 0.35), margin=1.0):
    lo = Vector([min(p[i] for p in points) for i in range(3)])
    hi = Vector([max(p[i] for p in points) for i in range(3)])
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
    cam.location = center + d * dist * margin
    look_at(cam, center)
    bpy.context.view_layer.update()


def main():
    args = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    glb = os.path.abspath("models/medieval/主城.glb")
    outdir = os.path.abspath("models/medieval")
    for i, a in enumerate(args):
        if a == "--glb":
            glb = os.path.abspath(args[i + 1])
        elif a == "--out":
            outdir = os.path.abspath(args[i + 1])
    os.makedirs(outdir, exist_ok=True)

    reset()
    scene = bpy.context.scene

    bpy.ops.mesh.primitive_plane_add(size=160.0, location=(0, 0, 0))
    ground = bpy.context.object
    mat = bpy.data.materials.new("ground")
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes["Principled BSDF"]
    bsdf.inputs["Base Color"].default_value = (0.07, 0.073, 0.07, 1.0)
    bsdf.inputs["Roughness"].default_value = 0.9
    ground.data.materials.append(mat)

    all_objs = []
    all_points = []
    spacing = 8.2
    for i in range(len(LEVELS)):
        objs = import_glb(glb)
        root = bpy.data.objects.new("lv_root_%d" % (i + 1), None)
        bpy.context.collection.objects.link(root)
        root.location = ((i - 2) * spacing, 0.0, 0.0)
        for ob in objs:
            ob.parent = root
        bpy.context.view_layer.update()
        apply_level(objs, i)
        add_label("Lv.%d" % (i + 1), (i - 2) * spacing, -6.0, 0.15)
        for ob in objs:
            for corner in ob.bound_box:
                all_points.append(ob.matrix_world @ Vector(corner))
        all_points.append(Vector(((i - 2) * spacing, -6.0, 0.15)))
        all_objs.extend(objs)

    bpy.ops.object.camera_add(location=(0, 0, 0))
    cam = bpy.context.object
    cam.data.lens = 62.0
    scene.camera = cam

    center = Vector((0.0, 0.0, 2.0))
    area_light("key", (8.0, -14.0, 15.0), center, 12.0, 5200.0, (1.0, 0.96, 0.88))
    area_light("fill", (-15.0, -7.0, 8.0), center, 14.0, 1500.0, (0.78, 0.86, 1.0))
    area_light("rim", (2.0, 14.0, 10.0), center, 10.0, 2600.0, (1.0, 0.90, 0.78))

    frame_camera(cam, scene, all_points, direction=(0.18, -1.0, 0.26), margin=1.16)
    path = os.path.join(outdir, "preview-level-tiers.png")
    scene.render.filepath = path
    bpy.ops.render.render(write_still=True)
    print("[levels] rendered %s" % path)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        traceback.print_exc()
        sys.exit(3)

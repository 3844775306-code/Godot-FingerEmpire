"""按 models/medieval 的手绘风管线生成中世纪兵种模型（Q 版比例，对齐 KayKit 角色）。

比例基准来自游戏现役模型 character-male-a.glb：
    总高 0.671、头高 0.328（占 49%）、身体 0.368、脚底 z=0、正面朝 -Y。
复用的材质 / 世界坐标 UV / 顶点色 AO / GLB 导出全部来自 medieval_set.py，
所以贴图、UV 密度、顶点色、导出参数与建筑一致。

用法：
    blender.exe -b --factory-startup -P tools/blender/medieval_units.py -- ^
        --out models/characters --tex models/medieval
"""

import math
import os
import sys

import bpy
from mathutils import Vector

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import medieval_set as M  # noqa: E402

H = 0.671          # 总高，与 KayKit 角色一致
KNEE_Z = 0.195
SH_Z = 0.350


# ---------------------------------------------------------------- 本地几何工具

def limb(name, p1, p2, r1, r2, matname, verts=8):
    p1, p2 = Vector(p1), Vector(p2)
    d = p2 - p1
    bpy.ops.mesh.primitive_cone_add(
        vertices=verts, radius1=r1, radius2=r2, depth=d.length,
        location=(p1 + p2) / 2, end_fill_type="NGON",
    )
    obj = bpy.context.object
    obj.name = name
    obj.rotation_mode = "QUATERNION"
    obj.rotation_quaternion = d.to_track_quat("Z", "Y")
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=False)
    return M._assign(obj, matname, 0.0)


def poly_solid(name, outline, x0, x1, matname, bevel=0.01, rot_z=0.0, loc=(0, 0, 0)):
    obj = M.extrude_yz(name, x0, x1, outline, matname, bevel=bevel)
    if rot_z:
        obj.rotation_euler = (0.0, 0.0, math.radians(rot_z))
    obj.location = Vector(loc)
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.transform_apply(location=True, rotation=True, scale=False)
    if M.TEXTURES["enabled"]:
        M.assign_world_uv(obj)
    return obj


# ---------------------------------------------------------------- 骑士（Q 版）

def build_swordsman():
    p = []
    # ---- 腿：短粗 ----
    for sx, tag in ((1, "r"), (-1, "l")):
        p.append(limb("knight_thigh_" + tag, (sx * 0.088, 0.004, KNEE_Z + 0.02),
                      (sx * 0.090, 0.006, 0.100), 0.062, 0.056, "wood_dark"))
        p.append(M.box("knight_knee_" + tag, (sx * 0.090, -0.028, KNEE_Z),
                       (0.105, 0.085, 0.085), "metal", bevel=0.018))
        p.append(M.box("knight_boot_" + tag, (sx * 0.090, -0.040, 0.045),
                       (0.140, 0.190, 0.090), "wood_dark", bevel=0.018))

    # ---- 下摆（阵营色）+ 前后罩袍 ----
    p.append(M.cyl("knight_skirt", (0, 0, 0.240), 0.152, 0.150, "team_cloth", verts=12))
    p.append(M.cone("knight_skirt_hem", (0, 0, 0.180), 0.178, 0.110, "team_cloth", verts=12))
    p.append(M.box("knight_surcoat_front", (0, -0.126, 0.262), (0.190, 0.018, 0.190),
                   "team_cloth", bevel=0.008))
    p.append(M.box("knight_surcoat_back", (0, 0.126, 0.262), (0.190, 0.018, 0.190),
                   "team_cloth", bevel=0.008))
    for sx in (1, -1):
        p.append(M.box("knight_tasset_" + str(sx), (sx * 0.125, -0.005, 0.245),
                       (0.105, 0.165, 0.140), "metal", bevel=0.018))

    # ---- 胸甲：短宽 ----
    p.append(M.box("knight_cuirass", (0, -0.005, 0.335), (0.330, 0.235, 0.195),
                   "metal", bevel=0.030))
    p.append(M.box("knight_plackart", (0, -0.122, 0.298), (0.245, 0.030, 0.085),
                   "metal", bevel=0.016))
    p.append(M.box("knight_belt", (0, -0.005, 0.246), (0.300, 0.245, 0.042),
                   "wood_dark", bevel=0.008))
    p.append(M.box("knight_buckle", (0, -0.128, 0.246), (0.062, 0.026, 0.046),
                   "gold", bevel=0.007))

    # ---- 肩甲 / 手臂 ----
    for sx, tag in ((1, "r"), (-1, "l")):
        p.append(M.box("knight_pauldron_" + tag, (sx * 0.198, 0, SH_Z + 0.018),
                       (0.122, 0.140, 0.098), "metal", bevel=0.022,
                       rot=(0.0, math.radians(-6.0 * sx), math.radians(16.0 * sx))))
        p.append(limb("knight_upperarm_" + tag, (sx * 0.170, 0, SH_Z - 0.020),
                      (sx * 0.216, -0.030, 0.244), 0.050, 0.044, "wood_dark"))
        p.append(limb("knight_forearm_" + tag, (sx * 0.214, -0.028, 0.248),
                      (sx * 0.234, -0.098, 0.186), 0.045, 0.040, "metal"))
        p.append(M.box("knight_gauntlet_" + tag, (sx * 0.238, -0.112, 0.172),
                       (0.088, 0.090, 0.092), "metal", bevel=0.016))

    # ---- 头盔：大头 ----
    p.append(M.cyl("knight_gorget", (0, 0, 0.398), 0.086, 0.052, "metal", verts=12))
    p.append(M.cyl("knight_helm", (0, 0, 0.492), 0.155, 0.172, "metal", verts=14))
    p.append(M.cone("knight_helm_top", (0, 0, 0.580), 0.150, 0.170, "metal", verts=14))
    p.append(M.box("knight_visor", (0, -0.152, 0.482), (0.176, 0.018, 0.070), "metal",
                   bevel=0.014, rot=(math.radians(-8), 0, 0)))
    p.append(M.box("knight_slit", (0, -0.166, 0.488), (0.160, 0.014, 0.020),
                   "window", bevel=0.004))
    p.append(M.box("knight_nose", (0, -0.163, 0.462), (0.026, 0.020, 0.078),
                   "window", bevel=0.003))
    p.append(M.box("knight_plume", (0, 0.070, 0.622), (0.040, 0.140, 0.105), "banner_red",
                   bevel=0.012, rot=(math.radians(-16), 0, 0)))
    p.append(M.box("knight_plume_2", (0, 0.135, 0.560), (0.036, 0.130, 0.090), "banner_red",
                   bevel=0.012, rot=(math.radians(-40), 0, 0)))

    # ---- 盾牌（风筝形，按 Q 版缩小）----
    s = 0.47
    outline = [(-0.245, 0.300), (0.245, 0.300), (0.275, 0.120), (0.215, -0.080),
               (0.105, -0.240), (0.0, -0.330), (-0.105, -0.240), (-0.215, -0.080),
               (-0.275, 0.120)]
    outline = [(y * s, z * s) for (y, z) in outline]
    shield = poly_solid("knight_shield", outline, -0.015, 0.015, "wood", bevel=0.010,
                        rot_z=90.0, loc=(-0.268, -0.196, 0.232))
    p.append(shield)
    p.append(M.box("knight_shield_rim", (-0.276, -0.192, 0.240), (0.272, 0.024, 0.022),
                   "metal", bevel=0.006))
    p.append(M.box("knight_shield_boss", (-0.276, -0.212, 0.240), (0.056, 0.032, 0.056),
                   "gold", bevel=0.010))
    p.append(M.box("knight_shield_crossv", (-0.276, -0.212, 0.230), (0.032, 0.024, 0.158),
                   "gold", bevel=0.007))
    p.append(M.box("knight_shield_crossh", (-0.276, -0.212, 0.256), (0.106, 0.024, 0.032),
                   "gold", bevel=0.007))

    # ---- 剑：短剑，剑尖着地 ----
    blade_outline = [(-0.032, 0.168), (0.032, 0.168), (0.024, 0.062),
                     (0.0, 0.014), (-0.024, 0.062)]
    p.append(poly_solid("knight_blade", blade_outline, -0.008, 0.008, "metal",
                        bevel=0.005, rot_z=90.0, loc=(0.268, -0.126, 0.0)))
    p.append(M.box("knight_guard", (0.270, -0.120, 0.170), (0.128, 0.030, 0.026),
                   "gold", bevel=0.008))
    p.append(M.cyl("knight_grip", (0.270, -0.114, 0.196), 0.022, 0.052, "wood_dark", verts=8))
    p.append(M.cyl("knight_pommel", (0.270, -0.110, 0.226), 0.028, 0.022, "gold", verts=8))

    obj = M.join(p, "剑士")
    M.finish_handpainted_colors(obj)
    return obj


# ---------------------------------------------------------------- 长矛兵（Q 版）

def build_spearman():
    p = []
    for sx, tag in ((1, "r"), (-1, "l")):
        p.append(limb("sp_thigh_" + tag, (sx * 0.084, 0.004, KNEE_Z + 0.02),
                      (sx * 0.086, 0.006, 0.096), 0.058, 0.052, "wood_dark"))
        p.append(M.box("sp_boot_" + tag, (sx * 0.086, -0.036, 0.046),
                       (0.130, 0.180, 0.086), "wood_dark", bevel=0.016))
    p.append(M.cyl("sp_tunic", (0, 0, 0.300), 0.160, 0.300, "team_cloth", verts=12))
    p.append(M.cone("sp_tunic_hem", (0, 0, 0.180), 0.186, 0.120, "team_cloth", verts=12))
    p.append(M.box("sp_belt", (0, -0.004, 0.246), (0.300, 0.250, 0.044),
                   "wood_dark", bevel=0.008))
    p.append(M.box("sp_vest", (0, -0.004, 0.332), (0.290, 0.240, 0.150),
                   "wood_dark", bevel=0.024))
    for sx, tag in ((1, "r"), (-1, "l")):
        p.append(M.box("sp_shoulder_" + tag, (sx * 0.180, 0, SH_Z + 0.010),
                       (0.120, 0.150, 0.070), "team_cloth", bevel=0.014))
        p.append(limb("sp_upperarm_" + tag, (sx * 0.162, 0, SH_Z - 0.010),
                      (sx * 0.206, -0.026, 0.250), 0.046, 0.040, "team_cloth"))
        p.append(limb("sp_forearm_" + tag, (sx * 0.206, -0.026, 0.250),
                      (sx * 0.226, -0.092, 0.190), 0.041, 0.036, "wood_dark"))
        p.append(M.box("sp_hand_" + tag, (sx * 0.230, -0.104, 0.178),
                       (0.062, 0.068, 0.072), "wood_dark", bevel=0.012))
    p.append(M.cyl("sp_gorget", (0, 0, 0.396), 0.082, 0.046, "wood_dark", verts=12))
    p.append(M.cyl("sp_head", (0, -0.004, 0.468), 0.152, 0.140, "plaster", verts=14))
    p.append(M.cone("sp_helmet", (0, 0, 0.585), 0.166, 0.160, "metal", verts=14))
    p.append(M.box("sp_visor", (0, -0.122, 0.474), (0.172, 0.040, 0.086), "metal",
                   bevel=0.014, rot=(math.radians(-8), 0, 0)))
    p.append(M.box("sp_slit", (0, -0.144, 0.488), (0.152, 0.012, 0.020),
                   "window", bevel=0.004))
    # 长矛
    p.append(M.cyl("sp_shaft", (0.232, -0.108, 0.470), 0.018, 0.900, "wood", verts=6))
    p.append(M.cone("sp_spearhead", (0.232, -0.108, 0.950), 0.040, 0.130, "metal", verts=6))
    p.append(M.cone("sp_shaft_tip", (0.232, -0.108, 0.014), 0.020, 0.028, "metal", verts=6))

    obj = M.join(p, "长矛兵")
    M.finish_handpainted_colors(obj)
    return obj



# ---------------------------------------------------------------- 弓箭手（Q 版）

def build_archer():
    p = []
    # 腿脚（皮靴）
    for sx, tag in ((1, "r"), (-1, "l")):
        p.append(limb("ar_thigh_" + tag, (sx * 0.084, 0.004, KNEE_Z + 0.02),
                      (sx * 0.086, 0.006, 0.096), 0.058, 0.052, "wood_dark"))
        p.append(M.box("ar_boot_" + tag, (sx * 0.086, -0.036, 0.046),
                       (0.128, 0.176, 0.086), "wood_dark", bevel=0.016))
    # 阵营色罩袍 + 皮背心（略大一圈，包住上身）
    p.append(M.cone("ar_hem", (0, 0, 0.180), 0.180, 0.130, "team_cloth", verts=12))
    p.append(M.cyl("ar_tunic", (0, 0, 0.295), 0.156, 0.280, "team_cloth", verts=12))
    p.append(M.box("ar_belt", (0, -0.004, 0.244), (0.312, 0.290, 0.046),
                   "wood_dark", bevel=0.008))
    p.append(M.box("ar_buckle", (0, -0.152, 0.244), (0.058, 0.024, 0.046),
                   "gold", bevel=0.006))
    # 肩甲
    for sx, tag in ((1, "r"), (-1, "l")):
        p.append(M.box("ar_shoulder_" + tag, (sx * 0.170, 0, SH_Z + 0.008),
                       (0.098, 0.128, 0.058), "wood_dark", bevel=0.012))
    # 右臂自然下垂
    p.append(limb("ar_upperarm_r", (0.158, 0, SH_Z - 0.010), (0.204, -0.026, 0.250),
                  0.046, 0.040, "team_cloth"))
    p.append(limb("ar_forearm_r", (0.204, -0.026, 0.250), (0.226, -0.092, 0.192),
                  0.041, 0.036, "wood_dark"))
    p.append(M.box("ar_hand_r", (0.230, -0.104, 0.180), (0.062, 0.068, 0.072),
                   "wood_dark", bevel=0.012))
    # 左臂向侧前方压弓
    p.append(limb("ar_upperarm_l", (-0.158, 0, SH_Z - 0.010), (-0.212, -0.062, 0.268),
                  0.046, 0.040, "team_cloth"))
    p.append(limb("ar_forearm_l", (-0.212, -0.062, 0.268), (-0.252, -0.150, 0.244),
                  0.041, 0.036, "wood_dark"))
    p.append(M.box("ar_hand_l", (-0.256, -0.166, 0.238), (0.064, 0.070, 0.074),
                   "wood_dark", bevel=0.012))
    # 头：肤色脸 + 低垂皮兜帽
    p.append(M.cyl("ar_gorget", (0, 0, 0.404), 0.084, 0.050, "wood_dark", verts=12))
    p.append(M.cyl("ar_head", (0, -0.004, 0.472), 0.141, 0.116, "plaster", verts=14))
    p.append(M.cone("ar_hood", (0, 0.004, 0.602), 0.150, 0.132, "wood_dark", verts=14))
    p.append(M.cyl("ar_hood_rim", (0, -0.002, 0.530), 0.154, 0.024, "wood_dark", verts=14))
    for sx in (1, -1):
        p.append(M.box("ar_eye_" + str(sx), (sx * 0.046, -0.140, 0.484),
                       (0.030, 0.018, 0.024), "window", bevel=0.003))
    p.append(M.box("ar_mouth", (0, -0.140, 0.450), (0.056, 0.016, 0.014),
                   "wood_dark", bevel=0.003))
    # 弓（左手旁，竖向长弓）
    bow_x, bow_y, bow_z = -0.262, -0.176, 0.240
    pts = []
    for i in range(5):
        t = -1.0 + 0.5 * i
        pts.append((bow_x - 0.048 * (1.0 - t * t), bow_y - 0.012, bow_z + 0.158 * t))
    for i in range(4):
        p.append(limb("ar_bow_%d" % i, pts[i], pts[i + 1], 0.014, 0.011, "wood", verts=6))
    p.append(limb("ar_string", (pts[0][0] + 0.020, bow_y - 0.004, pts[0][2] + 0.006),
                  (pts[4][0] + 0.020, bow_y - 0.004, pts[4][2] - 0.006),
                  0.004, 0.004, "plaster", verts=4))
    # 背后斜挎箭袋
    p.append(limb("ar_quiver", (0.090, 0.130, 0.228), (-0.048, 0.152, 0.430),
                  0.056, 0.050, "wood_dark", verts=10))
    for i in range(3):
        ox = -0.098 + 0.034 * i
        p.append(limb("ar_arrow_%d" % i, (ox, 0.150, 0.414), (ox + 0.024, 0.172, 0.484),
                      0.007, 0.006, "wood", verts=5))
        p.append(M.cone("ar_arrowhead_%d" % i, (ox + 0.024, 0.172, 0.492), 0.016,
                        0.034, "metal", verts=5))

    obj = M.join(p, "弓箭手")
    M.finish_handpainted_colors(obj)
    return obj


# ---------------------------------------------------------------- 骑兵（Q 版马 + 骑手）

def build_cavalry():
    p = []
    # ---- 马身（Q 版：短腿、圆身、头向前伸）----
    p.append(M.box("cv_body", (0, 0, 0.420), (0.320, 0.660, 0.340), "wood", bevel=0.058))
    p.append(M.box("cv_chest", (0, -0.252, 0.432), (0.288, 0.240, 0.300),
                   "wood", bevel=0.048))
    p.append(M.box("cv_rump", (0, 0.256, 0.414), (0.298, 0.238, 0.312),
                   "wood", bevel=0.048))
    # 颈向前下方伸出 + 头
    p.append(limb("cv_neck", (0, -0.268, 0.522), (0, -0.400, 0.652), 0.120, 0.092, "wood"))
    p.append(M.box("cv_head", (0, -0.444, 0.682), (0.152, 0.216, 0.152),
                   "wood", bevel=0.030))
    p.append(M.box("cv_muzzle", (0, -0.552, 0.652), (0.122, 0.116, 0.118),
                   "wood", bevel=0.026))
    p.append(M.box("cv_nose", (0, -0.608, 0.654), (0.086, 0.022, 0.056),
                   "wood_dark", bevel=0.008))
    for sx in (1, -1):
        p.append(M.cone("cv_ear_" + str(sx), (sx * 0.050, -0.396, 0.770),
                        0.040, 0.096, "wood_dark", verts=6))
        p.append(M.box("cv_eye_" + str(sx), (sx * 0.064, -0.506, 0.698),
                       (0.036, 0.020, 0.034), "window", bevel=0.004))
    # 鬃毛（沿颈的小方块）
    for i in range(5):
        t = i / 4.0
        p.append(M.box("cv_mane_%d" % i,
                       (0, -0.262 - 0.122 * t, 0.524 + 0.122 * t),
                       (0.042, 0.090, 0.070), "wood_dark", bevel=0.012))
    # 尾
    p.append(limb("cv_tail", (0, 0.332, 0.492), (0, 0.492, 0.296), 0.056, 0.020,
                  "wood_dark", verts=8))
    p.append(M.box("cv_tail_tip", (0, 0.516, 0.256), (0.062, 0.092, 0.108),
                   "wood_dark", bevel=0.020, rot=(math.radians(32), 0, 0)))
    # 四腿 + 蹄
    for sx in (1, -1):
        for sy, tag in ((-1, "f"), (1, "b")):
            lx, ly = sx * 0.112, sy * 0.222
            p.append(limb("cv_leg_%s%d" % (tag, sx), (lx, ly, 0.372), (lx, ly, 0.100),
                          0.054, 0.040, "wood_dark"))
            p.append(M.box("cv_hoof_%s%d" % (tag, sx), (lx, ly - 0.012, 0.054),
                           (0.090, 0.112, 0.108), "metal", bevel=0.014))
    # 鞍布（阵营色）+ 鞍
    p.append(M.box("cv_caparison", (0, -0.016, 0.360), (0.322, 0.760, 0.286),
                   "team_cloth", bevel=0.018))
    p.append(M.box("cv_caparison_trim", (0, -0.016, 0.224), (0.330, 0.768, 0.024),
                   "gold", bevel=0.006))
    p.append(M.box("cv_saddle", (0, 0.016, 0.596), (0.238, 0.300, 0.082),
                   "wood_dark", bevel=0.024))
    p.append(M.box("cv_saddle_back", (0, 0.156, 0.638), (0.206, 0.070, 0.096),
                   "wood_dark", bevel=0.018))

    # ---- 骑手（缩小版剑士，坐姿）----
    seat_z = 0.640
    p.append(M.cyl("cv_rider_skirt", (0, 0.012, seat_z + 0.062), 0.138, 0.124,
                   "team_cloth", verts=12))
    p.append(M.box("cv_rider_torso", (0, 0.012, seat_z + 0.162), (0.286, 0.216, 0.178),
                   "metal", bevel=0.026))
    p.append(M.box("cv_rider_belt", (0, 0.012, seat_z + 0.076), (0.274, 0.220, 0.040),
                   "wood_dark", bevel=0.008))
    p.append(M.box("cv_rider_tabard", (0, -0.098, seat_z + 0.132), (0.150, 0.020, 0.140),
                   "team_cloth", bevel=0.008))
    # 腿（跨坐）
    for sx in (1, -1):
        p.append(limb("cv_rider_leg_" + str(sx), (sx * 0.122, 0.006, seat_z + 0.048),
                      (sx * 0.178, -0.128, seat_z - 0.150), 0.050, 0.042, "wood_dark"))
        p.append(M.box("cv_rider_boot_" + str(sx), (sx * 0.184, -0.166, seat_z - 0.196),
                       (0.094, 0.156, 0.080), "wood_dark", bevel=0.014))
    # 手臂 + 长枪
    for sx, tag in ((1, "r"), (-1, "l")):
        p.append(M.box("cv_pauldron_" + tag, (sx * 0.178, 0.012, seat_z + 0.230),
                       (0.112, 0.138, 0.090), "metal", bevel=0.018,
                       rot=(0.0, math.radians(-6.0 * sx), math.radians(14.0 * sx))))
        p.append(limb("cv_arm_" + tag, (sx * 0.162, 0.012, seat_z + 0.212),
                      (sx * 0.202, -0.074, seat_z + 0.062), 0.042, 0.036, "wood_dark"))
        p.append(M.box("cv_hand_" + tag, (sx * 0.206, -0.086, seat_z + 0.044),
                       (0.062, 0.068, 0.070), "metal", bevel=0.012))
    # 骑枪（向前上方）
    p.append(limb("cv_lance", (0.214, -0.094, seat_z + 0.038), (0.152, -0.268, seat_z + 0.520),
                  0.020, 0.018, "wood", verts=6))
    p.append(M.cone("cv_lance_tip", (0.148, -0.280, seat_z + 0.552), 0.036, 0.132,
                    "metal", verts=6))
    p.append(M.box("cv_lance_guard", (0.188, -0.160, seat_z + 0.230), (0.092, 0.062, 0.030),
                   "gold", bevel=0.008, rot=(math.radians(18), 0, 0)))
    # 骑手头（大头）
    p.append(M.cyl("cv_rider_gorget", (0, 0.012, seat_z + 0.262), 0.080, 0.046, "metal", verts=12))
    p.append(M.cyl("cv_rider_helm", (0, 0.012, seat_z + 0.362), 0.152, 0.162, "metal", verts=14))
    p.append(M.cone("cv_rider_helm_top", (0, 0.012, seat_z + 0.450), 0.146, 0.152,
                    "metal", verts=14))
    p.append(M.box("cv_rider_visor", (0, -0.132, seat_z + 0.352), (0.162, 0.024, 0.082),
                   "metal", bevel=0.012))
    p.append(M.box("cv_rider_slit", (0, -0.144, seat_z + 0.354), (0.146, 0.014, 0.018),
                   "window", bevel=0.003))
    p.append(M.box("cv_rider_plume", (0, 0.060, seat_z + 0.470), (0.036, 0.120, 0.090),
                   "banner_red", bevel=0.010, rot=(math.radians(-16), 0, 0)))

    obj = M.join(p, "骑兵")
    M.finish_handpainted_colors(obj)
    return obj


# ---------------------------------------------------------------- 场景 / 渲染

def reset():
    M.reset_scene()
    sc = bpy.context.scene
    sc.render.engine = "CYCLES"
    sc.cycles.device = "CPU"
    sc.cycles.samples = 64
    sc.cycles.use_denoising = True
    sc.cycles.max_bounces = 6
    sc.render.image_settings.file_format = "PNG"
    sc.view_settings.view_transform = "AgX"
    try:
        sc.view_settings.look = "AgX - Punchy"
    except Exception:
        pass
    sc.view_settings.exposure = 0.45
    world = bpy.data.worlds.new("unit_world")
    sc.world = world
    world.use_nodes = True
    bg = world.node_tree.nodes["Background"]
    bg.inputs[0].default_value = (0.55, 0.60, 0.66, 1.0)
    bg.inputs[1].default_value = 1.35


def add_ground(size=12.0):
    bpy.ops.mesh.primitive_plane_add(size=size, location=(0, 0, 0))
    obj = bpy.context.object
    obj.name = "ground"
    M._assign(obj, "ground", 0.0)
    return obj


def add_lights():
    sun_d = bpy.data.lights.new("Sun", type="SUN")
    sun_d.energy = 2.4
    sun_d.angle = math.radians(12)
    sun = bpy.data.objects.new("Sun", sun_d)
    bpy.context.collection.objects.link(sun)
    sun.rotation_euler = (math.radians(48), math.radians(6), math.radians(38))


def add_camera(loc, target, lens=70.0, res=(1100, 1400)):
    cam_d = bpy.data.cameras.new("Cam")
    cam_d.lens = lens
    cam = bpy.data.objects.new("Cam", cam_d)
    bpy.context.collection.objects.link(cam)
    cam.location = Vector(loc)
    cam.rotation_euler = (Vector(target) - Vector(loc)).to_track_quat("-Z", "Y").to_euler()
    bpy.context.scene.camera = cam
    sc = bpy.context.scene
    sc.render.resolution_x, sc.render.resolution_y = res
    return cam


def tint_team(name="hp_team_cloth", color=(0.72, 0.13, 0.12, 1.0)):
    """预览用：给阵营色材质乘一个颜色，模拟 ClientRenderer 的运行时染色。"""
    mat = bpy.data.materials.get(name)
    if not mat or not mat.use_nodes:
        return
    nt = mat.node_tree
    bsdf = nt.nodes.get("Principled BSDF")
    if bsdf is None:
        return
    for node in list(nt.nodes):
        if node.type == "MIX_RGB" and node.blend_type == "MULTIPLY":
            tint = nt.nodes.new("ShaderNodeMixRGB")
            tint.blend_type = "MULTIPLY"
            tint.inputs["Fac"].default_value = 1.0
            tint.inputs["Color2"].default_value = color
            tint.location = (node.location.x + 180, node.location.y - 120)
            nt.links.new(node.outputs["Color"], tint.inputs["Color1"])
            nt.links.new(tint.outputs["Color"], bsdf.inputs["Base Color"])
            print("[units] team_cloth tinted for preview")
            return


def measure(obj):
    mn = Vector((1e9, 1e9, 1e9))
    mx = Vector((-1e9, -1e9, -1e9))
    for c in obj.bound_box:
        w = obj.matrix_world @ Vector(c)
        mn = Vector((min(mn[i], w[i]) for i in range(3)))
        mx = Vector((max(mx[i], w[i]) for i in range(3)))
    print("[units] %s height=%.3f width=%.3f depth=%.3f (z0=%.3f)"
          % (obj.name, mx.z - mn.z, mx.x - mn.x, mx.y - mn.y, mn.z))


def render_to(path):
    sc = bpy.context.scene
    sc.render.filepath = path
    bpy.ops.render.render(write_still=True)
    print("[units] rendered %s" % path)


def main():
    argv = sys.argv
    args = argv[argv.index("--") + 1:] if "--" in argv else []
    outdir = os.path.abspath("models/characters")
    texdir = os.path.abspath("models/medieval")
    for a in ("--out", "--tex"):
        if a in args:
            v = os.path.abspath(args[args.index(a) + 1])
            if a == "--out":
                outdir = v
            else:
                texdir = v
    os.makedirs(outdir, exist_ok=True)

    reset()
    if not M.load_textures(texdir):
        print("[units] 没有贴图，纯色兜底")
    M.UV_METERS = 0.30

    sword = build_swordsman()
    spear = build_spearman()
    archer = build_archer()
    cavalry = build_cavalry()
    for o in (sword, spear, archer, cavalry):
        measure(o)

    places = [(sword, (-0.46, 0.06, 0.0), 0),
              (spear, (0.04, 0.08, 0.0), -8),
              (archer, (0.50, 0.06, 0.0), 32),
              (cavalry, (0.98, 0.16, 0.0), 30)]
    for o, loc, rz in places:
        o.location = loc
        o.rotation_euler = (0, 0, math.radians(rz))

    kaykit_path = os.path.join(outdir, "character-male-a.glb")
    kaykit_names = ("body-mesh", "head-mesh", "Icosphere")
    if os.path.exists(kaykit_path):
        bpy.ops.import_scene.gltf(filepath=kaykit_path)
        root = [o for o in bpy.context.selected_objects if o.parent is None]
        for o in root:
            o.location = (-1.05, 0.05, 0.0)
        print("[units] kaykit imported for scale reference")

    add_ground(size=16.0)
    add_lights()

    for o, name in ((sword, "剑士"), (spear, "长矛兵"), (archer, "弓箭手"), (cavalry, "骑兵")):
        M.export_glb(o, os.path.join(outdir, name + ".glb"))

    bpy.ops.wm.save_as_mainfile(filepath=os.path.join(outdir, "units_work.blend"))

    tint_team()

    kaykit_hidden = [o for o in bpy.data.objects if o.type == "MESH" and o.name in kaykit_names]

    shots = [
        ("preview-swordsman.png", sword, (0.0, 0.0, 0.34), (1.05, -1.58, 0.26), 48.0),
        ("preview-spearman.png", spear, (0.0, 0.0, 0.52), (1.05, -1.85, 0.28), 48.0),
        ("preview-archer.png", archer, (0.0, 0.0, 0.33), (1.00, -1.55, 0.28), 48.0),
        ("preview-cavalry.png", cavalry, (0.02, 0.10, 0.56), (0.62, -3.15, 0.46), 55.0),
    ]
    for fname, unit, tgt, off, lens in shots:
        for o in (sword, spear, archer, cavalry):
            o.hide_render = (o is not unit)
        for o in kaykit_hidden:
            o.hide_render = True
        base = unit.location
        add_camera((base.x + off[0], base.y + off[1], off[2]),
                   (base.x + tgt[0], base.y + tgt[1], tgt[2]),
                   lens=lens, res=(1000, 1300))
        render_to(os.path.join(outdir, fname))

    for o in (sword, spear, archer, cavalry):
        o.hide_render = False
    for o in kaykit_hidden:
        o.hide_render = False

    add_camera((0.05, -4.05, 0.60), (0.05, 0, 0.46), lens=42.0, res=(1800, 1000))
    render_to(os.path.join(outdir, "preview-units-lineup.png"))

    print("[units] done")


if __name__ == "__main__":
    main()

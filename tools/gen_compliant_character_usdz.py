#!/usr/bin/env python3
"""Generate the original, royalty-free DeskIsle AR companion USDZ.

替代早期仅限自用的第三方 MMD 派生资产，作为 App 默认角色随包分发。
所有几何、材质、骨架与动画均由本脚本程序化生成，不依赖任何第三方模型、
贴图或动作数据，可自由商用与再分发。

与 iOS 端 CharacterController 对齐的硬性约束：
  * 30 fps、单条 UsdSkelAnimation，共 676 帧（时间码 1..676 / 30）：
      1..83    走路循环
      84..573  舞蹈循环
      574..618 右手挥手打招呼
      619..676 仰面躺平姿势
  * 24 根关节（hips/spine/chest/neck/head/hair/...），Y-up、1 米、面朝 +Z、脚底 y=0；
  * 捆绑骨架使用 classicLinear 线性混合蒙皮，skel:skeleton 指向 Skeleton prim。

运行（pxr 可用即可）：
  Blender 自带 Python:
    "C:/Program Files/Blender Foundation/Blender 5.3/5.3/python/bin/python.exe" \
      tools/gen_compliant_character_usdz.py --out ios/DeskIsleAR/DeskIsleAR/Content/desk_companion.usdz
  或 pip install usd-core 后直接 python tools/gen_compliant_character_usdz.py
"""

import argparse
import math
import os
import sys
import tempfile

from pxr import Gf, Sdf, Usd, UsdGeom, UsdShade, UsdSkel, UsdUtils, Vt

HEIGHT = 1.72          # 站立高度（米），iOS 端按包围盒缩到 0.24 m
FPS = 30.0
FRAMES = 676
H = HEIGHT

# 关节名 -> (父关节, 起点, 终点)，Y-up 比例坐标：x=左右，y=高度，z=朝前
BONE_SPEC = [
    ("hips",      None,       (0, 0.52, 0),        (0, 0.60, 0)),
    ("spine",     "hips",     (0, 0.60, 0),        (0, 0.70, 0)),
    ("chest",     "spine",    (0, 0.70, 0),        (0, 0.80, 0)),
    ("neck",      "chest",    (0, 0.80, 0),        (0, 0.855, 0)),
    ("head",      "neck",     (0, 0.855, 0),       (0, 0.985, 0)),
    ("hair",      "head",     (0, 0.86, -0.05),    (0, 0.62, -0.075)),
    ("lidL",      "head",     (-0.0175, 0.935, 0.0465), (-0.0175, 0.918, 0.0465)),
    ("lidR",      "head",     (0.0175, 0.935, 0.0465),  (0.0175, 0.918, 0.0465)),
    ("shoulderL", "chest",    (-0.035, 0.785, 0),  (-0.085, 0.78, 0)),
    ("upperArmL", "shoulderL",(-0.085, 0.78, 0),   (-0.26, 0.78, 0)),
    ("foreArmL",  "upperArmL",(-0.26, 0.78, 0),    (-0.42, 0.78, 0)),
    ("handL",     "foreArmL", (-0.42, 0.78, 0),    (-0.48, 0.78, 0)),
    ("shoulderR", "chest",    (0.035, 0.785, 0),   (0.085, 0.78, 0)),
    ("upperArmR", "shoulderR",(0.085, 0.78, 0),    (0.26, 0.78, 0)),
    ("foreArmR",  "upperArmR",(0.26, 0.78, 0),     (0.42, 0.78, 0)),
    ("handR",     "foreArmR", (0.42, 0.78, 0),     (0.48, 0.78, 0)),
    ("skirt",     "hips",     (0, 0.52, 0),        (0, 0.18, 0)),
    ("skirtTip",  "skirt",    (0, 0.18, 0),        (0, 0.02, 0.01)),
    ("thighL",    "hips",     (-0.035, 0.52, 0),   (-0.04, 0.28, 0.005)),
    ("shinL",     "thighL",   (-0.04, 0.28, 0.005),(-0.042, 0.05, 0.01)),
    ("footL",     "shinL",    (-0.042, 0.05, 0.01),(-0.042, 0.015, 0.06)),
    ("thighR",    "hips",     (0.035, 0.52, 0),    (0.04, 0.28, 0.005)),
    ("shinR",     "thighR",   (0.04, 0.28, 0.005), (0.042, 0.05, 0.01)),
    ("footR",     "shinR",    (0.042, 0.05, 0.01), (0.042, 0.015, 0.06)),
]
BONE_NAMES = [b[0] for b in BONE_SPEC]
BONE_INDEX = {name: i for i, name in enumerate(BONE_NAMES)}
# UsdSkel 用关节 token 里的 "/" 表达父子层级；只写裸名字会让 24 根骨
# 全部变成顶层兄弟，动画时各关节只按自己的局部平移摆放、整副骨架散架。
JOINT_PATHS = []
for _name, _parent, _a, _b in BONE_SPEC:
    JOINT_PATHS.append(_name if _parent is None
                       else f"{JOINT_PATHS[BONE_INDEX[_parent]]}/{_name}")


def scale_point(p):
    return (p[0] * H, p[1] * H, p[2] * H)


def normalize(v):
    n = math.sqrt(sum(c * c for c in v)) or 1.0
    return tuple(c / n for c in v)


# ---------------------------------------------------------------- 几何原语

def ellipsoid(rx, ry, rz, center=(0, 0, 0), segments=22, rings=12):
    verts, normals, faces = [], [], []
    for j in range(rings + 1):
        phi = math.pi * j / rings
        sy, sr = math.cos(phi), math.sin(phi)
        for i in range(segments):
            theta = 2 * math.pi * i / segments
            dx, dz = sr * math.cos(theta), sr * math.sin(theta)
            verts.append((center[0] + dx * rx, center[1] + sy * ry, center[2] + dz * rz))
            normals.append(normalize((dx / rx, sy / ry, dz / rz)))
    for j in range(rings):
        for i in range(segments):
            a = j * segments + i
            b = j * segments + (i + 1) % segments
            c = (j + 1) * segments + (i + 1) % segments
            d = (j + 1) * segments + i
            faces.append((a, b, c, d))
    return verts, faces, normals


def tube_y(r_bottom, r_top, height, center=(0, 0, 0), segments=24,
           squash=(1.0, 1.0), wave=0.0, wave_count=6, cap_bottom=False, cap_top=False):
    verts, normals, faces = [], [], []
    y0, y1 = center[1] - height / 2.0, center[1] + height / 2.0
    slope = (r_bottom - r_top) / max(height, 1e-6)
    nx, nz = squash
    for i in range(segments):
        theta = 2 * math.pi * i / segments
        radius = r_bottom * (1.0 + wave * math.sin(theta * wave_count))
        y = y0 - abs(wave) * 0.6 * math.cos(theta * wave_count) * r_bottom
        verts.append((center[0] + math.cos(theta) * radius * nx, y,
                      center[2] + math.sin(theta) * radius * nz))
        normals.append(normalize((math.cos(theta), slope, math.sin(theta))))
    for i in range(segments):
        theta = 2 * math.pi * i / segments
        verts.append((center[0] + math.cos(theta) * r_top * nx, y1,
                      center[2] + math.sin(theta) * r_top * nz))
        normals.append(normalize((math.cos(theta), slope, math.sin(theta))))
    for i in range(segments):
        a, b = i, (i + 1) % segments
        # 绕序与法线一致：底环 i → 顶环 i → 顶环 i+1 → 底环 i+1，外法线朝外。
        faces.append((a, segments + a, segments + b, b))
    if cap_bottom:
        idx = len(verts)
        verts.append((center[0], y0, center[2]))
        normals.append((0.0, -1.0, 0.0))
        for i in range(segments):
            faces.append((i, (i + 1) % segments, idx))
    if cap_top:
        idx = len(verts)
        verts.append((center[0], y1, center[2]))
        normals.append((0.0, 1.0, 0.0))
        for i in range(segments):
            faces.append((segments + i, idx, segments + (i + 1) % segments))
    return verts, faces, normals


def tube_x(r_inner, r_outer, x0, x1, y, segments=18, squash=(1.0, 1.0)):
    """沿 X 轴的广袖（T-pose），x0 靠肩、x1 靠腕。"""
    verts, normals, faces = [], [], []
    ny, nz = squash
    for i in range(segments):
        theta = 2 * math.pi * i / segments
        verts.append((x0, y + math.cos(theta) * r_inner * ny, math.sin(theta) * r_inner * nz))
        normals.append(normalize((0.15, math.cos(theta), math.sin(theta))))
    for i in range(segments):
        theta = 2 * math.pi * i / segments
        verts.append((x1, y + math.cos(theta) * r_outer * ny, math.sin(theta) * r_outer * nz))
        normals.append(normalize((0.15, math.cos(theta), math.sin(theta))))
    for i in range(segments):
        a, b = i, (i + 1) % segments
        faces.append((a, segments + a, segments + b, b) if x0 > x1
                     else (a, b, segments + b, segments + a))
    return verts, faces, normals


def box(w, h, d, center=(0, 0, 0)):
    cx, cy, cz = center
    hx, hy, hz = w / 2, h / 2, d / 2
    corners = [
        (cx - hx, cy - hy, cz - hz), (cx + hx, cy - hy, cz - hz),
        (cx + hx, cy - hy, cz + hz), (cx - hx, cy - hy, cz + hz),
        (cx - hx, cy + hy, cz - hz), (cx + hx, cy + hy, cz - hz),
        (cx + hx, cy + hy, cz + hz), (cx - hx, cy + hy, cz + hz),
    ]
    # 绕序与 n_list 的外法线一致；原来六面全部反了，盒子会被背面剔除。
    faces = [(0, 1, 2, 3), (4, 7, 6, 5), (0, 4, 5, 1),
             (3, 2, 6, 7), (0, 3, 7, 4), (1, 5, 6, 2)]
    n_list = [(0, -1, 0), (0, 1, 0), (0, 0, -1),
              (0, 0, 1), (-1, 0, 0), (1, 0, 0)]
    out_v, out_n = [], []
    for f, n in zip(faces, n_list):
        for i in f:
            out_v.append(corners[i])
            out_n.append(n)
    # 每个面 4 个独立顶点，面索引必须按 4 个一组输出；
    # 之前误写成每顶点一个 1 顶点面，faceVertexCounts 出现 1，RealityKit 直接拒绝资产。
    out_f = [(i * 4, i * 4 + 1, i * 4 + 2, i * 4 + 3) for i in range(len(faces))]
    return out_v, out_f, out_n


def merge_primitives(primitives):
    verts, faces, normals = [], [], []
    for pv, pf, pn in primitives:
        offset = len(verts)
        verts.extend(pv)
        faces.extend([tuple(offset + i for i in f) for f in pf])
        if len(pn) == len(pv):
            normals.extend(pn)
        else:
            normals.extend([(0, 1, 0)] * len(pv))
    return verts, faces, normals


# ---------------------------------------------------------------- 权重

def weight_for_vertex(part, p):
    """按部件与比例高度分配最多 4 根骨骼的蒙皮权重。"""
    y, x, z = p[1] / H, abs(p[0]) / H, p[2] / H
    side = "L" if p[0] < 0 else "R"

    if part == "Skin":
        if y >= 0.86:
            return {"head": 0.85, "neck": 0.15}
        if y >= 0.78:
            return {"neck": 0.55, "chest": 0.45}
        if y >= 0.62:
            return {"chest": 0.7, "spine": 0.3}
        return {"spine": 0.6, "hips": 0.4}

    if part == "Hair":
        if y > 0.88:
            return {"head": 0.9, "hair": 0.1}
        if y > 0.72:
            return {"hair": 0.6, "head": 0.4}
        return {"hair": 0.85, "chest": 0.15}

    if part == "Dress":
        # 广袖：T-pose 下靠 |x| 判断属于上臂还是前臂
        if x > 0.24:
            return {f"hand{side}": 0.35, f"foreArm{side}": 0.65}
        if x > 0.12 and y > 0.68:
            return {f"foreArm{side}": 0.55, f"upperArm{side}": 0.45}
        if x > 0.075 and y > 0.68:
            return {f"upperArm{side}": 0.75, f"shoulder{side}": 0.25}
        if y > 0.70:
            return {"chest": 0.8, "spine": 0.2}
        if y > 0.52:
            return {"spine": 0.6, "hips": 0.4}
        if y > 0.22:
            return {"skirt": 0.75, "skirtTip": 0.25}
        return {"skirtTip": 0.85, "skirt": 0.15}

    if part == "Sash":
        if y > 0.70:
            return {"chest": 1.0}
        return {"hips": 0.7, "spine": 0.3}

    if part == "Eye":
        return {"head": 1.0}

    if part == "Boot":
        if y > 0.22:
            return {f"shin{side}": 0.8, f"thigh{side}": 0.2}
        if y > 0.07:
            return {f"shin{side}": 0.6, f"foot{side}": 0.4}
        return {f"foot{side}": 1.0}

    return {"hips": 1.0}


def bind_weights(part, verts):
    indices, weights = [], []
    for v in verts:
        w = weight_for_vertex(part, v)
        top = sorted(w.items(), key=lambda kv: -kv[1])[:4]
        total = sum(val for _, val in top) or 1.0
        slots = [(BONE_INDEX[name], val / total) for name, val in top]
        while len(slots) < 4:
            slots.append((0, 0.0))
        indices.extend(i for i, _ in slots)
        weights.extend(val for _, val in slots)
    return indices, weights


# ---------------------------------------------------------------- 材质 / 网格

MATERIALS = {
    "Dress": ((0.96, 0.96, 0.98), 0.58, 0.0),
    "Hair":  ((0.90, 0.93, 0.98), 0.30, 0.10),
    "Skin":  ((0.97, 0.88, 0.84), 0.62, 0.0),
    "Sash":  ((0.42, 0.72, 0.80), 0.42, 0.04),
    "Eye":   ((0.28, 0.50, 0.78), 0.12, 0.25),
    "Boot":  ((0.74, 0.78, 0.84), 0.45, 0.0),
}


def make_material(stage, path, color, roughness, metallic):
    path = Sdf.Path(path)
    mat = UsdShade.Material.Define(stage, path)
    shader = UsdShade.Shader.Define(stage, path.AppendChild("PreviewSurface"))
    shader.CreateIdAttr("UsdPreviewSurface")
    shader.CreateInput("diffuseColor", Sdf.ValueTypeNames.Color3f).Set(Gf.Vec3f(*color))
    shader.CreateInput("roughness", Sdf.ValueTypeNames.Float).Set(roughness)
    shader.CreateInput("metallic", Sdf.ValueTypeNames.Float).Set(metallic)
    mat.CreateSurfaceOutput().ConnectToSource(shader.ConnectableAPI(), "surface")
    return mat


def add_mesh(stage, parent_path, name, material, verts, faces, normals,
             skeleton_rel, animation_rel):
    path = Sdf.Path(parent_path).AppendChild(name)
    mesh = UsdGeom.Mesh.Define(stage, path)
    mesh.CreatePointsAttr(Vt.Vec3fArray([Gf.Vec3f(*v) for v in verts]))
    mesh.CreateFaceVertexCountsAttr(Vt.IntArray([len(f) for f in faces]))
    mesh.CreateFaceVertexIndicesAttr(Vt.IntArray([i for f in faces for i in f]))
    mesh.CreateNormalsAttr(Vt.Vec3fArray([Gf.Vec3f(*n) for n in normals]))
    mesh.SetNormalsInterpolation(UsdGeom.Tokens.vertex)
    mesh.CreateSubdivisionSchemeAttr(UsdGeom.Tokens.none)
    mesh.CreateExtentAttr(UsdGeom.PointBased.ComputeExtent(
        Vt.Vec3fArray([Gf.Vec3f(*v) for v in verts])))

    binding = UsdSkel.BindingAPI.Apply(mesh.GetPrim())
    binding.CreateSkeletonRel().SetTargets([skeleton_rel])
    binding.CreateAnimationSourceRel().SetTargets([animation_rel])
    binding.CreateGeomBindTransformAttr(Gf.Matrix4d(1.0))

    idx, wts = bind_weights(name, verts)
    # UsdSkel 标准写法是 int[]/float[] + elementSize=4 + vertex 插值。
    # 不能写成 int4[]：BindingAPI 内置属性是 int[]，同名 int4[] 会被遮蔽。
    pv = UsdGeom.PrimvarsAPI(mesh.GetPrim())
    ji = pv.CreatePrimvar("skel:jointIndices", Sdf.ValueTypeNames.IntArray,
                          UsdGeom.Tokens.vertex, 4)
    jw = pv.CreatePrimvar("skel:jointWeights", Sdf.ValueTypeNames.FloatArray,
                          UsdGeom.Tokens.vertex, 4)
    ji.GetAttr().Set(Vt.IntArray(idx))
    jw.GetAttr().Set(Vt.FloatArray(wts))
    UsdShade.MaterialBindingAPI.Apply(mesh.GetPrim()).Bind(material)
    return path


def build_parts():
    """原创程序化外观：月白长裙、银发、青蓝交领与腰带。"""
    p = {k: [] for k in MATERIALS}

    # 躯干、裙摆、广袖（T-pose 便于骨骼绑定）
    p["Dress"].append(tube_y(0.135 * H, 0.155 * H, 0.28 * H,
                             center=(0, 0.66 * H, 0), segments=28,
                             squash=(1.0, 0.62), cap_top=True))
    p["Dress"].append(tube_y(0.30 * H, 0.155 * H, 0.44 * H,
                             center=(0, 0.31 * H, 0), segments=36,
                             squash=(1.0, 0.78), wave=0.045, wave_count=7))
    for side in (-1, 1):
        x0, x1 = side * 0.085 * H, side * 0.425 * H
        p["Dress"].append(tube_x(0.055 * H, 0.095 * H, x0, x1, 0.78 * H,
                                 segments=18, squash=(1.0, 0.85)))
        p["Dress"].append(tube_y(0.028 * H, 0.036 * H, 0.26 * H,
                                 center=(side * 0.036 * H, 0.39 * H, 0), segments=14))
    # 交领
    for side in (-1, 1):
        p["Sash"].append(box(0.022 * H, 0.13 * H, 0.008 * H,
                             center=(side * 0.038 * H, 0.745 * H, 0.088 * H)))
    p["Sash"].append(tube_y(0.152 * H, 0.144 * H, 0.06 * H,
                            center=(0, 0.545 * H, 0), segments=24, squash=(1.0, 0.70)))
    # 颈、脸、手
    p["Skin"].append(tube_y(0.041 * H, 0.038 * H, 0.09 * H,
                            center=(0, 0.825 * H, 0), segments=16, cap_top=True))
    p["Skin"].append(ellipsoid(0.092 * H, 0.112 * H, 0.095 * H,
                               center=(0, 0.925 * H, 0), segments=24, rings=14))
    for side in (-1, 1):
        p["Skin"].append(ellipsoid(0.026 * H, 0.038 * H, 0.024 * H,
                                   center=(side * 0.45 * H, 0.78 * H, 0), segments=12, rings=8))
    # 眼睛与微笑
    for side in (-1, 1):
        p["Eye"].append(ellipsoid(0.012 * H, 0.015 * H, 0.007 * H,
                                  center=(side * 0.034 * H, 0.935 * H, 0.088 * H),
                                  segments=12, rings=8))
    # 头发：发帽 + 过腰长发 + 刘海
    p["Hair"].append(ellipsoid(0.104 * H, 0.118 * H, 0.105 * H,
                               center=(0, 0.94 * H, -0.010 * H), segments=24, rings=14))
    p["Hair"].append(ellipsoid(0.096 * H, 0.044 * H, 0.055 * H,
                               center=(0, 0.975 * H, 0.048 * H), segments=18, rings=10))
    for offset in (-0.05, 0.0, 0.05):
        p["Hair"].append(tube_y(0.045 * H, 0.014 * H, 0.42 * H,
                                center=(offset * H, 0.66 * H, -0.072 * H),
                                segments=12, squash=(1.0, 0.55)))
    # 鞋
    for side in (-1, 1):
        p["Boot"].append(box(0.058 * H, 0.05 * H, 0.13 * H,
                             center=(side * 0.042 * H, 0.025 * H, 0.015 * H)))
    return {k: merge_primitives(v) for k, v in p.items()}


# ---------------------------------------------------------------- 骨架

def build_skeleton(stage, root_path):
    skel_path = Sdf.Path(root_path).AppendChild("CompanionSkeleton")
    skel = UsdSkel.Skeleton.Define(stage, skel_path)
    joint_names = Vt.TokenArray(JOINT_PATHS)
    skel.CreateJointsAttr(joint_names)

    bind = []
    rest = []
    for name, parent, a, b in BONE_SPEC:
        m = Gf.Matrix4d(1.0)
        m.SetTranslate(Gf.Vec3d(*scale_point(a)))
        bind.append(m)
        if parent is None:
            rest.append(m)
        else:
            rest.append(bind[BONE_INDEX[parent]].GetInverse() * m)
    skel.CreateBindTransformsAttr(Vt.Matrix4dArray(bind))
    skel.CreateRestTransformsAttr(Vt.Matrix4dArray(rest))
    return skel_path, bind, rest


def quat_xyz(rx=0.0, ry=0.0, rz=0.0):
    """Y-up 世界轴欧拉角（度）合成局部四元数。"""
    def axis(name, deg):
        return Gf.Rotation(Gf.Vec3d(*name), float(deg)).GetQuat()
    q = axis((0, 0, 1), rz) * axis((0, 1, 0), ry) * axis((1, 0, 0), rx)
    return Gf.Quatf(q.GetReal(), Gf.Vec3f(q.GetImaginary()))


def smoothstep(t):
    t = max(0.0, min(1.0, t))
    return t * t * (3.0 - 2.0 * t)


def pose_for_frame(frame, name):
    """返回该关节在该帧的本地旋转（角度 rx, ry, rz）与 hips 的本地位移。"""
    t = frame / FPS
    # 双臂从 T-pose 垂到身侧的基础姿态
    base = {
        "upperArmL": (0, 0, 75.0), "upperArmR": (0, 0, -75.0),
        "foreArmL":  (12.0, 0, 0), "foreArmR":  (12.0, 0, 0),
    }
    rx = ry = rz = 0.0
    tx = ty = tz = 0.0

    if frame <= 83:
        # 1..83 走路循环：1.4 s 两步，腿前摆、手臂反向摆、髋部轻微起伏
        phase = (frame - 1) / 83.0 * 4.0 * math.pi
        s = math.sin(phase)
        if name == "hips":
            rz = 3.0 * s
            ty = -0.008 * H * (1.0 - math.cos(2.0 * phase)) / 2.0
        elif name == "spine":
            ry = -4.0 * s
        elif name == "thighL":
            rx = 20.0 * s
        elif name == "thighR":
            rx = -20.0 * s
        elif name == "shinL":
            rx = -10.0 * max(0.0, -s)
        elif name == "shinR":
            rx = -10.0 * max(0.0, s)
        elif name == "upperArmL":
            rx = -14.0 * s
        elif name == "upperArmR":
            rx = 14.0 * s
        elif name == "skirt":
            rx = 5.0 * s

    elif frame <= 573:
        # 84..573 原创舞蹈循环：2 s 一小节，摆胯、转胸、抬臂与发丝裙摆律动
        beat = (frame - 84) / 30.0 * 2.0 * math.pi
        s = math.sin(beat)
        c = math.cos(beat)
        if name == "hips":
            rz = 6.0 * s
            ry = 10.0 * math.sin(beat * 0.5)
            ty = -0.006 * H * (1.0 - c) / 2.0
        elif name == "spine":
            rz = -4.0 * s
            ry = -6.0 * math.sin(beat * 0.5)
        elif name == "chest":
            ry = 9.0 * math.sin(beat + 0.6)
            rx = 3.0 * c
        elif name == "head":
            rz = 6.0 * math.sin(beat + 0.9)
            ry = 8.0 * math.sin(beat * 0.5 + 0.4)
        elif name == "upperArmL":
            rz = 75.0 + 32.0 * s + 18.0 * math.sin(beat * 0.5)
            rx = -16.0 * c
        elif name == "upperArmR":
            rz = -75.0 - 32.0 * s - 18.0 * math.sin(beat * 0.5)
            rx = -16.0 * c
        elif name == "foreArmL":
            rx = 12.0 + 22.0 * (0.5 + 0.5 * math.sin(beat + 0.8))
        elif name == "foreArmR":
            rx = 12.0 + 22.0 * (0.5 + 0.5 * math.sin(beat + 0.8))
        elif name == "hair":
            rx = 10.0 * math.sin(beat + 1.1)
            rz = 8.0 * s
        elif name == "skirt":
            rx = 7.0 * math.sin(beat + 1.3)
            rz = 6.0 * s
        elif name == "skirtTip":
            rx = 11.0 * math.sin(beat + 1.7)
        elif name == "thighL":
            rx = 8.0 * s
        elif name == "thighR":
            rx = -8.0 * s

    elif frame <= 618:
        # 574..618 右手挥手打招呼：抬右臂 + 前臂轻摆，首尾平滑过渡
        u = (frame - 574) / 44.0
        env = smoothstep(u / 0.18) * smoothstep((1.0 - u) / 0.18)
        wave = math.sin(u * 2.0 * math.pi * 4.0)
        if name == "upperArmR":
            rz = -75.0 + 135.0 * env
            rx = -12.0 * env
        elif name == "foreArmR":
            rz = 24.0 * wave * env
            rx = 12.0 - 10.0 * env
        elif name == "head":
            rz = -5.0 * env
        elif name == "chest":
            rz = 3.0 * env

    else:
        # 619..676 仰面躺平：绕 X 轴后仰，重心下沉贴近地面
        u = smoothstep((frame - 619) / 20.0)
        if name == "hips":
            rx = -86.0 * u
            ty = -0.44 * H * u
            tz = -0.04 * H * u
        elif name == "spine":
            rx = -3.0 * u
        elif name == "head":
            rx = 10.0 * u
        elif name == "upperArmL":
            rz = 75.0 - 22.0 * u
            rx = -20.0 * u
        elif name == "upperArmR":
            rz = -75.0 + 22.0 * u
            rx = -20.0 * u
        elif name == "foreArmL":
            rx = 12.0 + 18.0 * u
        elif name == "foreArmR":
            rx = 12.0 + 18.0 * u
        elif name == "thighL":
            rx = 8.0 * u
        elif name == "thighR":
            rx = -5.0 * u
        elif name == "shinL":
            rx = -12.0 * u
        elif name == "shinR":
            rx = -8.0 * u
        elif name == "hair":
            rx = -18.0 * u

    if name in base:
        bx, by, bz = base[name]
        # 走路 / 舞蹈 / 挥手 / 躺平里已显式给出该臂角度时不再叠 base
        if frame <= 83 and name in ("upperArmL", "upperArmR"):
            rx += bx
            rz += bz
        elif 84 <= frame <= 573 and name in ("upperArmL", "upperArmR"):
            rx += bx
            rz += bz
        elif 574 <= frame <= 618 and name == "upperArmL":
            rx += bx
            rz += bz
        elif frame >= 619 and name in ("upperArmL", "upperArmR"):
            rx += bx
            rz += bz
        elif name in ("foreArmL", "foreArmR"):
            rx += bx
    return (rx, ry, rz), (tx, ty, tz)


def build_animation(stage, skel_path, rig_path, rest):
    anim_path = Sdf.Path(rig_path).AppendChild("DeskIsleAnimation")
    anim = UsdSkel.Animation.Define(stage, anim_path)
    anim.CreateJointsAttr(Vt.TokenArray(JOINT_PATHS))

    # UsdSkel 的 translations 是关节的局部平移（替换 restTransforms 里的平移），
    # 不是增量。之前所有非 hips 关节都写 0，会把整副骨架塌到父关节原点。
    rest_trans = [m.ExtractTranslation() for m in rest]
    all_trans, all_rot = [], []
    for frame in range(1, FRAMES + 1):
        frame_trans, frame_rot = [], []
        for index, name in enumerate(BONE_NAMES):
            (rx, ry, rz), (tx, ty, tz) = pose_for_frame(frame, name)
            rt = rest_trans[index]
            frame_trans.append(Gf.Vec3f(float(rt[0]) + tx,
                                        float(rt[1]) + ty,
                                        float(rt[2]) + tz))
            frame_rot.append(quat_xyz(rx, ry, rz))
        all_trans.append(Vt.Vec3fArray(frame_trans))
        all_rot.append(Vt.QuatfArray(frame_rot))

    translations = anim.CreateTranslationsAttr(all_trans[0])
    rotations = anim.CreateRotationsAttr(all_rot[0])
    scale_one = Gf.Vec3h(1.0, 1.0, 1.0)
    one_scales = Vt.Vec3hArray([scale_one] * len(BONE_NAMES))
    scales = anim.CreateScalesAttr(one_scales)
    for index, frame in enumerate(range(1, FRAMES + 1)):
        tc = Usd.TimeCode(float(frame))
        translations.Set(all_trans[index], tc)
        rotations.Set(all_rot[index], tc)
        scales.Set(one_scales, tc)

    # Skeleton 与 SkelRoot 都挂 animationSource，蒙皮网格也显式引用同一条剪辑。
    # RealityKit 从 SkelRoot 收集剪辑；只绑在 Skeleton 子节点上会被忽略。
    UsdSkel.BindingAPI.Apply(stage.GetPrimAtPath(skel_path)).CreateAnimationSourceRel().SetTargets([anim_path])
    root_binding = UsdSkel.BindingAPI.Apply(stage.GetPrimAtPath(rig_path))
    root_binding.CreateSkeletonRel().SetTargets([skel_path])
    root_binding.CreateAnimationSourceRel().SetTargets([anim_path])
    return anim_path


def export(stage, out_path):
    out_path = os.path.abspath(out_path)
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    if os.path.exists(out_path):
        os.remove(out_path)
    with tempfile.TemporaryDirectory() as td:
        # 二进制 usdc 根层比文本 usda 更贴近 Apple 工具链产物，兼容性更稳。
        usdc = os.path.join(td, "desk_companion.usdc")
        stage.GetRootLayer().Export(usdc)
        if not UsdUtils.CreateNewUsdzPackage(usdc, out_path):
            raise RuntimeError("CreateNewUsdzPackage 失败")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default="ios/DeskIsleAR/DeskIsleAR/Content/desk_companion.usdz")
    args = parser.parse_args()

    stage = Usd.Stage.CreateInMemory("desk_companion.usda")
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
    UsdGeom.SetStageMetersPerUnit(stage, 1.0)
    stage.SetFramesPerSecond(FPS)
    stage.SetTimeCodesPerSecond(FPS)
    stage.SetStartTimeCode(1.0)
    stage.SetEndTimeCode(float(FRAMES))

    # 默认根 prim 必须是 SkelRoot：RealityKit 只从 SkelRoot 下收集骨骼动画，
    # 外层再包一层普通 Xform 会导致整份资产没有 availableAnimations。
    root = UsdSkel.Root.Define(stage, "/DeskIsleCompanion")
    stage.SetDefaultPrim(root.GetPrim())
    root_path = str(root.GetPath())

    skel_path, _, rest = build_skeleton(stage, root_path)
    anim_path = build_animation(stage, skel_path, root_path, rest)

    parts = build_parts()
    for name, (color, roughness, metallic) in MATERIALS.items():
        mat = make_material(stage, f"/DeskIsleCompanion/Materials/{name}",
                            color, roughness, metallic)
        verts, faces, normals = parts[name]
        add_mesh(stage, root_path, f"Companion{name}", mat,
                 verts, faces, normals, skel_path, anim_path)

    export(stage, args.out)
    reopened = Usd.Stage.Open(args.out)
    assert reopened and reopened.GetPrimAtPath("/DeskIsleCompanion/CompanionSkeleton").IsValid()
    assert reopened.GetDefaultPrim().IsA(UsdSkel.Root), "默认根 prim 必须是 SkelRoot"
    assert reopened.GetStartTimeCode() == 1.0 and reopened.GetEndTimeCode() == FRAMES, "舞台时间范围丢失"
    skel = UsdSkel.Skeleton(reopened.GetPrimAtPath("/DeskIsleCompanion/CompanionSkeleton"))
    assert "/" in skel.GetJointsAttr().Get()[1], "关节 token 必须带父子路径"
    for prim in reopened.Traverse():
        if not prim.IsA(UsdGeom.Mesh):
            continue
        mesh = UsdGeom.Mesh(prim)
        counts = mesh.GetFaceVertexCountsAttr().Get() or []
        points = mesh.GetPointsAttr().Get() or []
        indices = mesh.GetFaceVertexIndicesAttr().Get() or []
        normals = mesh.GetNormalsAttr().Get() or []
        assert counts and min(counts) >= 3, f"{prim.GetPath()} 存在少于 3 顶点的非法面"
        cursor = 0
        for count in counts:
            face = indices[cursor:cursor + count]
            cursor += count
            a, b, c = points[face[0]], points[face[1]], points[face[2]]
            face_normal = (b - a).GetCross(c - a)
            vertex_normal = normals[face[0]] + normals[face[1]] + normals[face[2]]
            if face_normal.GetLength() > 1e-12:
                assert face_normal.GetDot(vertex_normal) >= 0, f"{prim.GetPath()} 面绕序与法线相反"
    print(f"generated {args.out} ({os.path.getsize(args.out) / 1024:.1f} KB), {FRAMES} frames @ {FPS:g} fps")


if __name__ == "__main__":
    sys.exit(main())

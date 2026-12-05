#!/usr/bin/env python3
"""程序化生成银月（凡人修仙传参考）的 USDZ 代理模型。

为什么用脚本而不是手工建模：
- 资产要能进 CI，在 macOS runner 上每次构建都重新生成，避免二进制资产无法追溯；
- 体块化的代理模型足以在 24 cm 的桌面尺度上给出正确剪影，真精细化建模不该由代码硬扛。

关键约束（和 iOS 端的动画层对齐）：
- 部件 prim 名必须是 head / hair / torso / skirt / sleeveL / sleeveR，
  CharacterAnimator 按名字模糊匹配来驱动呼吸、发梢、广袖；
- 单位 1 米、Y 轴向上、角色面朝 +Z、脚底在 y=0，
  CharacterController 会按包围盒把模型缩到 YinYueProfile.realWorldHeight；
- 不写任何动画轨道：一旦有剪辑，动画层会退化成只做位移，反而丢掉程序化的小动作。

运行：python3 tools/gen_yinyue_usdz.py --out ios/DeskIsleAR/DeskIsleAR/Content/yinyue.usdz
"""

import argparse
import math
import os
import sys

from pxr import Gf, Sdf, Usd, UsdGeom, UsdShade, UsdUtils, Vt

# ---------------------------------------------------------------- 几何工具


def _normalize(v):
    length = math.sqrt(sum(c * c for c in v)) or 1.0
    return tuple(c / length for c in v)


def _orient_faces(verts, faces, reference):
    """按“面法线是否朝外”统一绕序。reference 取部件内部一点即可。"""
    fixed = []
    for face in faces:
        p0, p1, p2 = (Gf.Vec3d(*verts[i]) for i in face[:3])
        normal = Gf.Cross(p1 - p0, p2 - p0)
        centroid = Gf.Vec3d(0, 0, 0)
        for i in face:
            centroid += Gf.Vec3d(*verts[i])
        centroid /= float(len(face))
        if Gf.Dot(normal, centroid - Gf.Vec3d(*reference)) < 0:
            fixed.append(tuple(reversed(face)))
        else:
            fixed.append(tuple(face))
    return fixed


def ellipsoid(rx, ry, rz, center=(0.0, 0.0, 0.0), segments=28, rings=16):
    """UV 球。给头部、胸腔这类需要圆润的地方用。"""
    verts, normals, faces = [], [], []
    for j in range(rings + 1):
        phi = math.pi * j / rings
        sy, sr = math.cos(phi), math.sin(phi)
        for i in range(segments):
            theta = 2 * math.pi * i / segments
            dx, dz = sr * math.cos(theta), sr * math.sin(theta)
            verts.append((center[0] + dx * rx, center[1] + sy * ry, center[2] + dz * rz))
            normals.append(_normalize((dx / rx, sy / ry, dz / rz)))
    for j in range(rings):
        for i in range(segments):
            a = j * segments + i
            b = j * segments + (i + 1) % segments
            c = (j + 1) * segments + (i + 1) % segments
            d = (j + 1) * segments + i
            faces.append((a, b, c, d))
    return verts, _orient_faces(verts, faces, center), normals


def tube(r_bottom, r_top, height, center=(0.0, 0.0, 0.0), segments=24,
         cap_bottom=True, cap_top=True, squash=(1.0, 1.0), wave=0.0, wave_count=6):
    """沿 Y 轴的锥台。裙摆、广袖、脖子、腿都是它。

    `wave` 给底缘加正弦起伏（只作用在底环，向上衰减到 0），
    裙摆靠它从"圆锥"变成"布"。单位是半径的倍数。
    """
    verts, normals, faces = [], [], []
    y0, y1 = center[1] - height / 2.0, center[1] + height / 2.0
    slope = (r_bottom - r_top) / max(height, 1e-6)
    nx, nz = squash

    for i in range(segments):
        theta = 2 * math.pi * i / segments
        wobble = 1.0 + wave * math.sin(theta * wave_count)
        radius = r_bottom * wobble
        # 底缘跟着起伏上下一点，否则只往外鼓、像齿轮
        y = y0 - abs(wave) * 0.6 * math.cos(theta * wave_count) * r_bottom
        verts.append((center[0] + math.cos(theta) * radius * nx, y,
                      center[2] + math.sin(theta) * radius * nz))
        normals.append(_normalize((math.cos(theta), slope, math.sin(theta))))
    for i in range(segments):
        theta = 2 * math.pi * i / segments
        verts.append((center[0] + math.cos(theta) * r_top * nx, y1,
                      center[2] + math.sin(theta) * r_top * nz))
        normals.append(_normalize((math.cos(theta), slope, math.sin(theta))))

    for i in range(segments):
        a, b = i, (i + 1) % segments
        faces.append((a, b, segments + b, segments + a))

    if cap_bottom and r_bottom > 1e-6:
        idx = len(verts)
        verts.append((center[0], y0, center[2]))
        normals.append((0.0, -1.0, 0.0))
        for i in range(segments):
            faces.append((i, idx, (i + 1) % segments))
    if cap_top and r_top > 1e-6:
        idx = len(verts)
        verts.append((center[0], y1, center[2]))
        normals.append((0.0, 1.0, 0.0))
        for i in range(segments):
            faces.append((segments + i, segments + (i + 1) % segments, idx))

    return verts, _orient_faces(verts, faces, center), normals


def box(width, height, depth, center=(0.0, 0.0, 0.0)):
    """六面盒（发丝、鞋、耳根）。"""
    hx, hy, hz = width / 2.0, height / 2.0, depth / 2.0
    cx, cy, cz = center
    corners = [
        (cx - hx, cy - hy, cz - hz), (cx + hx, cy - hy, cz - hz),
        (cx + hx, cy - hy, cz + hz), (cx - hx, cy - hy, cz + hz),
        (cx - hx, cy + hy, cz - hz), (cx + hx, cy + hy, cz - hz),
        (cx + hx, cy + hy, cz + hz), (cx - hx, cy + hy, cz + hz),
    ]
    faces = [(0, 1, 2, 3), (7, 6, 5, 4), (0, 4, 5, 1),
             (3, 2, 6, 7), (0, 3, 7, 4), (1, 5, 6, 2)]
    normals = [(0, -1, 0), (0, 1, 0), (0, 0, -1),
               (0, 0, 1), (-1, 0, 0), (1, 0, 0)]
    vert_normals = []
    for face_index, face in enumerate(faces):
        for _ in face:
            vert_normals.append(normals[face_index])
    return corners, _orient_faces(corners, faces, center), vert_normals


# ---------------------------------------------------------------- USD 搭建


def make_material(stage, path, color, roughness=0.5, metallic=0.0, emissive=None):
    path = Sdf.Path(path) if isinstance(path, str) else path
    mat = UsdShade.Material.Define(stage, path)
    surface = UsdShade.Shader.Define(stage, path.AppendChild("PreviewSurface"))
    surface.CreateIdAttr("UsdPreviewSurface")
    surface.CreateInput("diffuseColor", Sdf.ValueTypeNames.Color3f).Set(Gf.Vec3f(*color))
    surface.CreateInput("roughness", Sdf.ValueTypeNames.Float).Set(roughness)
    surface.CreateInput("metallic", Sdf.ValueTypeNames.Float).Set(metallic)
    if emissive is not None:
        surface.CreateInput("emissiveColor", Sdf.ValueTypeNames.Color3f).Set(Gf.Vec3f(*emissive))
    mat.CreateSurfaceOutput().ConnectToSource(surface.ConnectableAPI(), "surface")
    return mat


def add_part(stage, parent_path, name, material, translate=(0.0, 0.0, 0.0),
             rotate_x=0.0, rotate_y=0.0, rotate_z=0.0, meshes=()):
    """一个具名 Xform 承载若干网格；旋转中心在 Xform 原点，动画层才好摆。"""
    parent_path = Sdf.Path(parent_path) if isinstance(parent_path, str) else parent_path
    part_path = parent_path.AppendChild(name)
    xform = UsdGeom.Xform.Define(stage, part_path)
    xform.AddTranslateOp().Set(Gf.Vec3f(*translate))
    if rotate_x:
        xform.AddRotateXOp().Set(rotate_x)
    if rotate_y:
        xform.AddRotateYOp().Set(rotate_y)
    if rotate_z:
        xform.AddRotateZOp().Set(rotate_z)

    for index, (verts, faces, normals) in enumerate(meshes):
        mesh_path = part_path.AppendChild(f"{name}_mesh{index}")
        mesh = UsdGeom.Mesh.Define(stage, mesh_path)
        mesh.CreatePointsAttr(Vt.Vec3fArray([Gf.Vec3f(*v) for v in verts]))
        mesh.CreateFaceVertexCountsAttr(Vt.IntArray([len(f) for f in faces]))
        mesh.CreateFaceVertexIndicesAttr(Vt.IntArray([i for f in faces for i in f]))
        mesh.CreateNormalsAttr(Vt.Vec3fArray([Gf.Vec3f(*n) for n in normals]))
        mesh.SetNormalsInterpolation(UsdGeom.Tokens.vertex)
        # 关键：默认 catmullClark 会把低模棱角磨圆、整体缩小，必须显式关掉。
        mesh.CreateSubdivisionSchemeAttr(UsdGeom.Tokens.none)
        mesh.CreateExtentAttr(UsdGeom.PointBased.ComputeExtent(
            Vt.Vec3fArray([Gf.Vec3f(*v) for v in verts])))
        UsdShade.MaterialBindingAPI.Apply(mesh.GetPrim()).Bind(material)

    return part_path


def build_stage(meters_per_unit=1.0):
    stage = Usd.Stage.CreateInMemory("yinyue.usda")
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
    UsdGeom.SetStageMetersPerUnit(stage, meters_per_unit)

    root = UsdGeom.Xform.Define(stage, "/YinYue")
    stage.SetDefaultPrim(root.GetPrim())

    materials = UsdGeom.Scope.Define(stage, "/YinYue/Materials").GetPrim()
    mat_hair = make_material(stage, "/YinYue/Materials/Hair", (0.93, 0.95, 0.99), 0.28, 0.15)
    mat_skin = make_material(stage, "/YinYue/Materials/Skin", (0.97, 0.88, 0.84), 0.62, 0.0)
    mat_dress = make_material(stage, "/YinYue/Materials/Dress", (0.96, 0.96, 0.98), 0.58, 0.0)
    mat_sash = make_material(stage, "/YinYue/Materials/Sash", (0.55, 0.79, 0.87), 0.42, 0.05)
    mat_eye = make_material(stage, "/YinYue/Materials/Eye", (0.33, 0.55, 0.82), 0.12, 0.3)
    mat_boot = make_material(stage, "/YinYue/Materials/Boot", (0.72, 0.76, 0.82), 0.45, 0.0)

    # 身高基准：脚底 y=0，头顶约 1.72 m。缩放由 iOS 端按包围盒处理。
    # ---- 躯干：肩宽、腰细的锥台 + 一点胸部体积 + 肩头
    # 单个椭球会显得像个蛋，改成"上宽下窄"的锥台，腰线才立得住。
    add_part(
        stage, "/YinYue", "torso", mat_dress, translate=(0.0, 1.235, 0.0),
        meshes=[
            tube(0.128, 0.152, 0.30, center=(0.0, 0.0, 0.0), segments=32,
                 cap_top=True, squash=(1.0, 0.62)),

        ],
    )

    # ---- 交领：两片斜带在胸前交成 V，青蓝色，给白衣一个视线落点
    for side, x in (("L", -0.042), ("R", 0.042)):
        add_part(stage, "/YinYue", f"collar{side}", mat_sash,
                 translate=(x, 1.335, 0.088), rotate_z=(-30.0 if side == "L" else 30.0),
                 meshes=[box(0.026, 0.150, 0.008, center=(0.0, 0.0, 0.0))])
    add_part(
        stage, "/YinYue", "sash", mat_sash, translate=(0.0, 1.02, 0.0),
        meshes=[tube(0.163, 0.152, 0.075, center=(0.0, 0.0, 0.0), segments=24,
                     squash=(1.0, 0.72))],
    )

    # ---- 颈：细一点、用肤色，否则从下巴到胸口会糊成一根白柱
    add_part(stage, "/YinYue", "neck", mat_skin, translate=(0.0, 1.425, 0.0),
             meshes=[tube(0.044, 0.040, 0.10, center=(0.0, 0.0, 0.0), segments=18)])
    # ---- 裙摆：A 字锥台，下缘略外扩，走起来由动画层轻摆
    add_part(
        stage, "/YinYue", "skirt", mat_dress, translate=(0.0, 0.64, 0.0),
        meshes=[tube(0.305, 0.155, 0.76, center=(0.0, 0.0, 0.0), segments=48,
                     cap_bottom=False, cap_top=False, squash=(1.0, 0.78),
                     wave=0.05, wave_count=7)],
    )

    # ---- 广袖：从肩到腕的锥台，袖口明显放大，动画层按 sleeveL/R 分相位摆
    sleeve_mesh = lambda: [tube(0.100, 0.064, 0.40, center=(0.0, -0.20, 0.0), segments=22,
                                cap_bottom=False, squash=(1.0, 0.85))]
    add_part(stage, "/YinYue", "sleeveL", mat_dress, translate=(-0.168, 1.372, 0.0),
             rotate_z=-12.0, meshes=sleeve_mesh())
    add_part(stage, "/YinYue", "sleeveR", mat_dress, translate=(0.168, 1.372, 0.0),
             rotate_z=12.0, meshes=sleeve_mesh())

    # ---- 手：袖口下露一点点，避免"没有手"
    for side, x in (("L", -0.245), ("R", 0.245)):
        add_part(stage, "/YinYue", f"hand{side}", mat_skin, translate=(x, 0.985, 0.02),
                 meshes=[ellipsoid(0.028, 0.042, 0.026, segments=14, rings=8)])

    # ---- 头：脸 + 双侧狼耳 + 眼
    add_part(
        stage, "/YinYue", "head", mat_skin, translate=(0.0, 1.565, 0.0),
        meshes=[ellipsoid(0.098, 0.118, 0.100, segments=26, rings=14)],
    )
    for side, x in (("L", -0.062), ("R", 0.062)):
        add_part(stage, "/YinYue", f"ear{side}", mat_hair, translate=(x, 1.678, -0.012),
                 rotate_z=(14.0 if side == "L" else -14.0),
                 meshes=[tube(0.030, 0.002, 0.075, center=(0.0, 0.0, 0.0), segments=12,
                              squash=(1.0, 0.5))])
    for side, x in (("L", -0.036), ("R", 0.036)):
        add_part(stage, "/YinYue", f"eye{side}", mat_eye, translate=(x, 1.572, 0.086),
                 meshes=[ellipsoid(0.013, 0.016, 0.008, segments=12, rings=8)])

    # ---- 头发：后脑主发块 + 两根过腰长发，挂在 head 之上单独成 prim 便于摆动
    # 发绺用扁圆锥体而不是薄板：薄板从侧面看就是一块灰板，锥体才有“一缕”的体积。
    strands = [
        tube(0.050, 0.012, 0.50, center=(-0.052, -0.255, -0.050), segments=12, squash=(1.0, 0.55)),
        tube(0.058, 0.014, 0.56, center=(0.0, -0.285, -0.078), segments=12, squash=(1.0, 0.52)),
        tube(0.050, 0.012, 0.50, center=(0.052, -0.255, -0.050), segments=12, squash=(1.0, 0.55)),
        # 鬓边两缕碎发：贴着脸颊垂到锁骨，正面才有"头发包脸"的关系
        tube(0.030, 0.009, 0.34, center=(-0.086, -0.145, 0.040), segments=10, squash=(1.0, 0.62)),
        tube(0.030, 0.009, 0.34, center=(0.086, -0.145, 0.040), segments=10, squash=(1.0, 0.62)),
        # 刘海：压扁的椭球盖住额头，别遮到眼睛
        ellipsoid(0.100, 0.048, 0.058, center=(0.0, 0.048, 0.052), segments=20, rings=10),
    ]
    add_part(
        stage, "/YinYue", "hair", mat_hair, translate=(0.0, 1.602, -0.012),
        meshes=[
            ellipsoid(0.112, 0.125, 0.112, center=(0.0, 0.0, -0.012), segments=24, rings=14),
        ] + strands,
    )

    # ---- 发带：低马尾的束口，青蓝色，和交领、腰带呼应
    add_part(stage, "/YinYue", "hairtie", mat_sash, translate=(0.0, 1.52, -0.095),
             rotate_x=96.0,
             meshes=[tube(0.042, 0.042, 0.026, center=(0.0, 0.0, 0.0), segments=16,
                          squash=(1.0, 0.72))])

    # ---- 腿与鞋：裙摆大半遮住，只求站立姿态成立
    for side, x in (("L", -0.055), ("R", 0.055)):
        add_part(stage, "/YinYue", f"leg{side}", mat_dress, translate=(x, 0.18, 0.0),
                 meshes=[tube(0.032, 0.042, 0.36, center=(0.0, 0.0, 0.0), segments=14)])
        add_part(stage, "/YinYue", f"boot{side}", mat_boot, translate=(x, 0.025, 0.015),
                 meshes=[box(0.062, 0.05, 0.135, center=(0.0, 0.0, 0.0))])

    return stage


def export(stage, out_path):
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    if os.path.exists(out_path):
        os.remove(out_path)

    # 内存 stage 没有真实文件路径，CreateNewUsdzPackage 无法打包匿名层，
    # 先落一份临时 usda，再从它打包。
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        usda_path = os.path.join(tmp, "yinyue.usda")
        stage.GetRootLayer().Export(usda_path)
        if not UsdUtils.CreateNewUsdzPackage(usda_path, out_path):
            raise RuntimeError("CreateNewUsdzPackage 失败")


def report(stage):
    bounds = UsdGeom.BBoxCache(Usd.TimeCode.Default(), [UsdGeom.Tokens.default_])
    box = bounds.ComputeWorldBound(stage.GetPrimAtPath("/YinYue")).ComputeAlignedRange()
    size = box.GetSize()
    print(f"包围盒: x={size[0]:.3f} y={size[1]:.3f} z={size[2]:.3f} 米")
    prims = [p.GetName() for p in stage.GetPrimAtPath("/YinYue").GetChildren()
             if p.GetTypeName() != "Scope"]
    print("部件:", ", ".join(prims))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default="ios/DeskIsleAR/DeskIsleAR/Content/yinyue.usdz")
    args = parser.parse_args()

    stage = build_stage()
    report(stage)
    export(stage, args.out)
    print(f"已生成 {args.out} ({os.path.getsize(args.out) / 1024:.1f} KB)")

    # 回读校验：能重新打开且根 prim 可解析，才说明 usdz 包结构是自洽的。
    reopened = Usd.Stage.Open(args.out)
    assert reopened and reopened.GetPrimAtPath("/YinYue").IsValid(), "usdz 回读失败"
    print("回读校验通过")


if __name__ == "__main__":
    sys.exit(main())
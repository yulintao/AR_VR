"""把 Meshy 生成的网格直接写成「带骨骼 + 蒙皮 + Idle 动画 + 贴图」的 USDZ。

这一版不依赖 Blender：骨骼、权重、动画、打包全部用 pxr 写在脚本里，
和项目里"自己写 USDA、自己封 USDZ"的路线一致，也能在没装 Blender 的机器上跑。

结构（和 verify_skinned_usdz.py 的检查项对齐）：

    /YinYue                SkelRoot
      /YinYue/Skeleton     UsdSkel.Skeleton，22 根骨骼
      /YinYue/Anim         UsdSkel.Animation，96 帧 @24fps
      /YinYue/Mesh         Mesh，primvars:skel:jointIndices / skel:jointWeights
      /YinYue/Materials/*  带 UsdUVTexture 的材质，贴图打进包里

用法：
  python tools/skin_mesh_usdz.py --glb assets/meshy/yinyue_textured.glb \
      --tex build/meshy6/yinyue-albedo.png --out assets/meshy/yinyue_skinned.usdz
"""

from __future__ import annotations

import argparse
import math
import os
import shutil
import tempfile
from pathlib import Path

import numpy as np
from pxr import Gf, Sdf, Usd, UsdGeom, UsdShade, UsdSkel, UsdUtils, Vt

FPS = 24
FRAMES = 288  # 12 秒一轮：慢到看得出呼吸和重心转移，又不会循环得太明显

# ---------------------------------------------------------------- 骨架定义
# 比例都相对身高 h；y 向上、脚底 y=0、面朝 +Z。


def bone_table(h: float):
    """返回 [(名字, 父级, 起点, 终点)]，顺序即 joint 索引顺序。"""
    def p(x, y, z):
        return np.array([x * h, y * h, z * h], dtype=np.float64)

    T = [
        ("hips", None, p(0, 0.52, 0), p(0, 0.60, 0)),
        ("spine", "hips", p(0, 0.60, 0), p(0, 0.70, 0)),
        ("chest", "spine", p(0, 0.70, 0), p(0, 0.80, 0)),
        ("neck", "chest", p(0, 0.80, 0), p(0, 0.855, 0)),
        ("head", "neck", p(0, 0.855, 0), p(0, 0.985, 0)),
        ("hair", "head", p(0, 0.86, -0.05), p(0, 0.62, -0.075)),
        # 眼皮：绕上边缘往里转，闭眼时盖住虹膜
        ("lidL", "head", p(-0.0175, 0.9350, 0.0465), p(-0.0175, 0.9180, 0.0465)),
        ("lidR", "head", p(0.0175, 0.9350, 0.0465), p(0.0175, 0.9180, 0.0465)),
        # DCC 角色是 T-pose：手臂沿 X 轴水平伸展，绑定姿态必须和网格一致。
        ("shoulderL", "chest", p(-0.035, 0.785, 0), p(-0.085, 0.78, 0)),
        ("upperArmL", "shoulderL", p(-0.085, 0.78, 0), p(-0.26, 0.78, 0)),
        ("foreArmL", "upperArmL", p(-0.26, 0.78, 0), p(-0.42, 0.78, 0)),
        ("handL", "foreArmL", p(-0.42, 0.78, 0), p(-0.48, 0.78, 0)),
        ("shoulderR", "chest", p(0.035, 0.785, 0), p(0.085, 0.78, 0)),
        ("upperArmR", "shoulderR", p(0.085, 0.78, 0), p(0.26, 0.78, 0)),
        ("foreArmR", "upperArmR", p(0.26, 0.78, 0), p(0.42, 0.78, 0)),
        ("handR", "foreArmR", p(0.42, 0.78, 0), p(0.48, 0.78, 0)),
        ("skirt", "hips", p(0, 0.52, 0), p(0, 0.18, 0)),
        ("skirtTip", "skirt", p(0, 0.18, 0), p(0, 0.02, 0.01)),
        ("thighL", "hips", p(-0.035, 0.52, 0), p(-0.04, 0.28, 0.005)),
        ("shinL", "thighL", p(-0.04, 0.28, 0.005), p(-0.042, 0.05, 0.01)),
        ("footL", "shinL", p(-0.042, 0.05, 0.01), p(-0.042, 0.015, 0.06)),
        ("thighR", "hips", p(0.035, 0.52, 0), p(0.04, 0.28, 0.005)),
        ("shinR", "thighR", p(0.04, 0.28, 0.005), p(0.042, 0.05, 0.01)),
        ("footR", "shinR", p(0.042, 0.05, 0.01), p(0.042, 0.015, 0.06)),
    ]
    return T


def seg_distance(V, a, b):
    """点到线段距离，全向量化。"""
    ab = b - a
    denom = float(ab @ ab) or 1e-9
    t = np.clip(((V - a) @ ab) / denom, 0.0, 1.0)
    proj = a + t[:, None] * ab
    return np.linalg.norm(V - proj, axis=1)


def skin_weights(V, bones, h, uv=None, max_influences=4):
    """按部位筛选候选骨骼，再用距离反比给权重。"""
    n = len(V)
    J = len(bones)
    dist = np.full((n, J), np.inf)
    for j, (_, _, a, b) in enumerate(bones):
        dist[:, j] = seg_distance(V, a, b)

    y = V[:, 1] / h
    x = np.abs(V[:, 0]) / h
    z = V[:, 2] / h

    names = [b[0] for b in bones]
    idx = {name: i for i, name in enumerate(names)}

    allow = np.zeros((n, J), dtype=bool)
    # 头 / 发 / 颈
    up = y > 0.80
    allow[up, idx["neck"]] = True
    allow[up, idx["head"]] = True
    allow[up, idx["chest"]] = True
    allow[up & (z < -0.02), idx["hair"]] = True
    # 躯干与手臂
    mid = (y > 0.52) & (y <= 0.80)
    for nm in ("chest", "spine", "shoulderL", "shoulderR", "upperArmL", "upperArmR",
               "foreArmL", "foreArmR", "neck"):
        allow[mid, idx[nm]] = True
    # 手（垂在身体两侧、位置偏低）
    hand = (x > 0.085) & (y <= 0.58) & (y > 0.30)
    for nm in ("foreArmL", "foreArmR", "handL", "handR", "upperArmL", "upperArmR"):
        allow[hand, idx[nm]] = True
    # 下半身：裙摆为主，腿为辅
    low = y <= 0.52
    for nm in ("skirt", "skirtTip", "hips", "thighL", "thighR", "shinL", "shinR",
               "footL", "footR"):
        allow[low, idx[nm]] = True
    # 贴身的下摆内侧让腿参与，看得出走动；外侧大裙摆只跟 skirt
    allow[low & (x > 0.09), idx["thighL"]] = False
    allow[low & (x > 0.09), idx["thighR"]] = False
    allow[low & (x > 0.09), idx["shinL"]] = False
    allow[low & (x > 0.09), idx["shinR"]] = False

    empty = ~allow.any(axis=1)
    allow[empty, :] = True  # 兜底：谁近跟谁

    masked = np.where(allow, dist, np.inf)
    w = 1.0 / np.power(masked + 1e-4, 3.0)
    w[~np.isfinite(w)] = 0.0

    if max_influences < J:
        cut = np.partition(w, -max_influences, axis=1)[:, -max_influences][:, None]
        w = np.where(w >= cut, w, 0.0)
    w_sum = w.sum(axis=1, keepdims=True)
    w_sum[w_sum == 0] = 1.0
    w = w / w_sum

    # 眼皮片：靠图集里那块专用 UV 认出来，直接 100% 绑到 lidL/lidR
    if uv is not None:
        lid = ((uv[:, 0] > 0.655) & (uv[:, 0] < 0.712)
               & (uv[:, 1] > 0.198) & (uv[:, 1] < 0.255))
        if lid.any():
            w[lid] = 0.0
            w[lid, idx["lidL"]] = (V[lid, 0] < 0).astype(np.float64)
            w[lid, idx["lidR"]] = (V[lid, 0] >= 0).astype(np.float64)
    return w


# ---------------------------------------------------------------- USD 写入


def make_textured_material(stage, path, tex_name, normal_name=None, rough_name=None):
    path = Sdf.Path(path)
    mat = UsdShade.Material.Define(stage, path)
    surface = UsdShade.Shader.Define(stage, path.AppendChild("PreviewSurface"))
    surface.CreateIdAttr("UsdPreviewSurface")
    # 丝带/蕾丝要有细高光，皮肤不能 plastic：粗糙度压到 0.48，
    # 再叠一层薄清漆，AR 环境光下才有层次而不是一片粉白。
    surface.CreateInput("roughness", Sdf.ValueTypeNames.Float).Set(0.48)
    surface.CreateInput("metallic", Sdf.ValueTypeNames.Float).Set(0.0)
    surface.CreateInput("useSpecularWorkflow", Sdf.ValueTypeNames.Int).Set(1)
    surface.CreateInput("specularColor", Sdf.ValueTypeNames.Color3f).Set(Gf.Vec3f(0.30, 0.30, 0.32))
    surface.CreateInput("clearcoat", Sdf.ValueTypeNames.Float).Set(0.18)
    surface.CreateInput("clearcoatRoughness", Sdf.ValueTypeNames.Float).Set(0.24)
    # 极弱自发光只用来抬暗部，不参与贴图发光，避免看起来像塑料夜灯。
    surface.CreateInput("emissiveColor", Sdf.ValueTypeNames.Color3f).Set(Gf.Vec3f(0.015, 0.013, 0.018))

    reader = UsdShade.Shader.Define(stage, path.AppendChild("stReader"))
    reader.CreateIdAttr("UsdPrimvarReader_float2")
    reader.CreateInput("varname", Sdf.ValueTypeNames.Token).Set("st")

    tex = UsdShade.Shader.Define(stage, path.AppendChild("diffuseTex"))
    tex.CreateIdAttr("UsdUVTexture")
    tex.CreateInput("file", Sdf.ValueTypeNames.Asset).Set(tex_name)
    tex.CreateInput("st", Sdf.ValueTypeNames.Float2).ConnectToSource(reader.ConnectableAPI(), "result")
    tex.CreateInput("wrapS", Sdf.ValueTypeNames.Token).Set("repeat")
    tex.CreateInput("wrapT", Sdf.ValueTypeNames.Token).Set("repeat")
    tex.CreateOutput("rgb", Sdf.ValueTypeNames.Float3)
    surface.CreateInput("diffuseColor", Sdf.ValueTypeNames.Color3f).ConnectToSource(
        tex.ConnectableAPI(), "rgb"
    )

    if normal_name:
        nt = UsdShade.Shader.Define(stage, path.AppendChild("normalTex"))
        nt.CreateIdAttr("UsdUVTexture")
        nt.CreateInput("file", Sdf.ValueTypeNames.Asset).Set(normal_name)
        nt.CreateInput("st", Sdf.ValueTypeNames.Float2).ConnectToSource(reader.ConnectableAPI(), "result")
        nt.CreateInput("sourceColorSpace", Sdf.ValueTypeNames.Token).Set("raw")
        nt.CreateInput("scale", Sdf.ValueTypeNames.Float3).Set(Gf.Vec3f(2.0, 2.0, 2.0))
        nt.CreateInput("bias", Sdf.ValueTypeNames.Float3).Set(Gf.Vec3f(-1.0, -1.0, -1.0))
        nt.CreateOutput("rgb", Sdf.ValueTypeNames.Float3)
        surface.CreateInput("normal", Sdf.ValueTypeNames.Normal3f).ConnectToSource(
            nt.ConnectableAPI(), "rgb"
        )

    if rough_name:
        rt = UsdShade.Shader.Define(stage, path.AppendChild("roughTex"))
        rt.CreateIdAttr("UsdUVTexture")
        rt.CreateInput("file", Sdf.ValueTypeNames.Asset).Set(rough_name)
        rt.CreateInput("st", Sdf.ValueTypeNames.Float2).ConnectToSource(reader.ConnectableAPI(), "result")
        rt.CreateInput("sourceColorSpace", Sdf.ValueTypeNames.Token).Set("raw")
        rt.CreateOutput("r", Sdf.ValueTypeNames.Float)
        surface.CreateInput("roughness", Sdf.ValueTypeNames.Float).ConnectToSource(
            rt.ConnectableAPI(), "r"
        )

    mat.CreateSurfaceOutput().ConnectToSource(surface.ConnectableAPI(), "surface")
    return mat


def write_stage(V, F, uv, bone_names, parents, weights, tex_name, out_usda,
                normal_name=None, rough_name=None):
    stage = Usd.Stage.CreateInMemory("yinyue.usda")
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
    UsdGeom.SetStageMetersPerUnit(stage, 1.0)

    root = UsdSkel.Root.Define(stage, "/YinYue")
    stage.SetDefaultPrim(root.GetPrim())

    skel_path = "/YinYue/Skeleton"
    # RealityKit 也会从 SkelRoot 上的 skel:animationSource 收集剪辑；
    # 只绑在 Mesh 上时，额外的 SkelAnimation 可能被当成孤立 prim 忽略。
    root_binding = UsdSkel.BindingAPI.Apply(root.GetPrim())
    root_binding.CreateSkeletonRel().SetTargets([skel_path])
    root_binding.CreateAnimationSourceRel().SetTargets(["/YinYue/Anim"])
    skel = UsdSkel.Skeleton.Define(stage, skel_path)
    skel.CreateJointsAttr(Vt.TokenArray([n for n in bone_names]))

    head_of = {name: a for name, parent, a, b in _BONES}
    rest, bind = [], []
    for name, parent, a, b in _BONES:
        local = Gf.Matrix4d(1.0)
        base = head_of[parent] if parent else np.zeros(3)
        local.SetTranslateOnly(Gf.Vec3d(float(a[0] - base[0]), float(a[1] - base[1]),
                                        float(a[2] - base[2])))
        rest.append(local)
        world = Gf.Matrix4d(1.0)
        world.SetTranslateOnly(Gf.Vec3d(float(a[0]), float(a[1]), float(a[2])))
        bind.append(world)
    skel.CreateRestTransformsAttr(Vt.Matrix4dArray(rest))
    skel.CreateBindTransformsAttr(Vt.Matrix4dArray(bind))

    mesh = UsdGeom.Mesh.Define(stage, "/YinYue/Mesh")
    pts = Vt.Vec3fArray([Gf.Vec3f(float(x), float(y), float(z)) for x, y, z in V])
    mesh.CreatePointsAttr(pts)
    mesh.CreateFaceVertexCountsAttr(Vt.IntArray([3] * len(F)))
    mesh.CreateFaceVertexIndicesAttr(Vt.IntArray(F.reshape(-1).tolist()))
    mesh.CreateSubdivisionSchemeAttr(UsdGeom.Tokens.none)
    mesh.CreateExtentAttr(UsdGeom.PointBased.ComputeExtent(pts))
    # 顶点法线：由面法线累加得到，平滑得比逐面硬边好看
    fn = np.cross(V[F[:, 1]] - V[F[:, 0]], V[F[:, 2]] - V[F[:, 0]])
    vn = np.zeros_like(V)
    for k in range(3):
        np.add.at(vn, F[:, k], fn)
    ln = np.linalg.norm(vn, axis=1)
    ln[ln == 0] = 1.0
    vn = vn / ln[:, None]
    mesh.SetNormalsInterpolation(UsdGeom.Tokens.vertex)
    mesh.CreateNormalsAttr(Vt.Vec3fArray([Gf.Vec3f(float(x), float(y), float(z))
                                          for x, y, z in vn]))

    pv = UsdGeom.PrimvarsAPI(mesh.GetPrim())
    st = pv.CreatePrimvar("st", Sdf.ValueTypeNames.TexCoord2fArray, UsdGeom.Tokens.vertex)
    st.Set(Vt.Vec2fArray([Gf.Vec2f(float(u), float(v)) for u, v in uv]))

    ji = pv.CreatePrimvar("skel:jointIndices", Sdf.ValueTypeNames.Int4Array, UsdGeom.Tokens.vertex)
    jw = pv.CreatePrimvar("skel:jointWeights", Sdf.ValueTypeNames.Float4Array, UsdGeom.Tokens.vertex)
    ji.GetAttr().Set(Vt.Vec4iArray([tuple(int(k) for k in row) for row in weights[0]]))
    jw.GetAttr().Set(Vt.Vec4fArray([tuple(float(k) for k in row) for row in weights[1]]))

    binding = UsdSkel.BindingAPI.Apply(mesh.GetPrim())
    binding.CreateSkeletonRel().SetTargets([skel_path])
    binding.CreateAnimationSourceRel().SetTargets(["/YinYue/Anim"])

    mat = make_textured_material(stage, "/YinYue/Materials/Body", tex_name,
                                 normal_name, rough_name)
    UsdShade.MaterialBindingAPI.Apply(mesh.GetPrim()).Bind(mat)

    # ---- Idle 动画：呼吸 + 头发与裙摆轻摆
    anim = UsdSkel.Animation.Define(stage, "/YinYue/Anim")
    anim.CreateJointsAttr(Vt.TokenArray([n for n in bone_names]))

    n_j = len(bone_names)
    h = float(np.max(V[:, 1])) or 1.0
    times = sorted(set(list(range(0, FRAMES, 6))
                        + [56, 57, 58, 59, 60, 61, 62, 196, 197, 198, 199, 200, 201, 202]))
    rot_samples, trans_samples = [], []
    for f in times:
        t = f / FRAMES * 2.0 * math.pi
        rots, trans = [], []
        for i, name in enumerate(bone_names):
            ang = 0.0
            axis = Gf.Vec3f(1, 0, 0)
            if name == "hips":
                # 重心在两条腿之间转移，幅度加大到肉眼能看出在站得住地晃
                ang = 3.2 * math.sin(t)
                axis = Gf.Vec3f(0, 0, 1)
                trans.append(Gf.Vec3f(0.010 * h * math.sin(t),
                                      0.004 * h * math.sin(2 * t), 0))
            elif name == "spine":
                # 反向抵消：骨盆往左，腰椎往右
                ang = -1.8 * math.sin(t)
                axis = Gf.Vec3f(0, 0, 1)
            elif name == "chest":
                # 呼吸，12 秒三口气，幅度加大到能看出胸腔起伏
                ang = 4.0 * math.sin(3 * t + 0.3)
            elif name == "neck":
                ang = 2.0 * math.sin(t + 0.9)
                axis = Gf.Vec3f(0, 1, 0)
            elif name == "head":
                # 主视线漂移 + 次谐波：桌面微缩尺度下要够明显
                ang = 9.0 * math.sin(t + 0.4) + 3.0 * math.sin(2 * t + 2.0)
                axis = Gf.Vec3f(0, 1, 0)
            elif name in ("lidL", "lidR"):
                # 静止 = 0（睁眼，眼皮藏在额头里）；眨眼时转到 -85 度盖住眼睛
                d = min(abs(f - 60), abs(f - 200))
                ang = -85.0 if d == 0 else -55.0 if d == 1 else -18.0 if d == 2 else 0.0
            elif name == "hair":
                ang = 8.0 * math.sin(t + 1.3) + 3.0 * math.sin(2 * t)
            elif name == "skirt":
                ang = 5.0 * math.sin(t + 2.0)
            elif name == "skirtTip":
                # 裙摆末端滞后半拍，形成从腰到下摆的波浪
                ang = 7.0 * math.sin(2 * t + 2.4)
            elif name == "upperArmL":
                # T-pose 绑定 → 绕 Z 转 +62° 到自然下垂，再叠小幅摆动
                ang = 62.0 + 7.0 * math.sin(t + 0.2)
                axis = Gf.Vec3f(0, 0, 1)
            elif name == "upperArmR":
                ang = -62.0 + 7.0 * math.sin(t + 0.2)
                axis = Gf.Vec3f(0, 0, 1)
            elif name == "foreArmL":
                ang = 8.0 + 4.0 * math.sin(t + 0.8)
                axis = Gf.Vec3f(0, 0, 1)
            elif name == "foreArmR":
                ang = -8.0 + 4.0 * math.sin(t + 0.8)
                axis = Gf.Vec3f(0, 0, 1)
            q = Gf.Quatf(math.cos(math.radians(ang) / 2.0),
                         axis * math.sin(math.radians(ang) / 2.0))
            rots.append(q)
            if name != "hips":
                trans.append(Gf.Vec3f(0, 0, 0))
        rot_samples.append((f, Vt.QuatfArray(rots)))
        trans_samples.append((f, Vt.Vec3fArray(trans)))

    anim.CreateRotationsAttr(Vt.QuatfArray(rot_samples[0][1]), writeSparsely=False)
    rot_attr = anim.GetRotationsAttr()
    trans_attr = anim.CreateTranslationsAttr(Vt.Vec3fArray(trans_samples[0][1]))
    for f, v in rot_samples:
        rot_attr.Set(v, Usd.TimeCode(f))
    for f, v in trans_samples:
        trans_attr.Set(v, Usd.TimeCode(f))

    # ---- 额外剪辑：dance / wave。RealityKit 会把每个 UsdSkel.Animation 暴露成可播放剪辑。
    def add_clip(path: str, mode: str) -> None:
        extra = UsdSkel.Animation.Define(stage, path)
        extra.CreateJointsAttr(Vt.TokenArray([n for n in bone_names]))
        clip_times = list(range(0, FRAMES, 4))
        rots_all, trans_all = [], []
        for f in clip_times:
            t = f / FRAMES * 2.0 * math.pi
            # 12 秒 6 拍循环：120 BPM，接近初音未来系偶像曲的节奏感。
            beat = 6.0 * t
            side = math.sin(beat)
            rots, trans = [], []
            for name in bone_names:
                ang = 0.0
                axis = Gf.Vec3f(1, 0, 0)
                # 每根骨骼只写一个平移。之前 hips 分支先 append、末尾又 append，
                # 24 骨的剪辑变成 25 个平移值，RealityKit 会直接丢弃整段动画。
                translation = Gf.Vec3f(0, 0, 0)
                if mode == "dance":
                    # 初音未来风格偶像舞：左右交替抬臂、侧步点地、头部打拍，
                    # 头发和裙摆滞后半拍跟随，不是整体一块儿晃。
                    if name == "hips":
                        ang = 8.0 * side
                        axis = Gf.Vec3f(0, 0, 1)
                        translation = Gf.Vec3f(
                            0.015 * h * side,
                            0.004 * h * (1.0 - math.cos(2.0 * beat)),
                            0,
                        )
                    elif name == "spine":
                        ang = -5.0 * side
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "chest":
                        ang = 7.0 * math.sin(beat + 1.0)
                        axis = Gf.Vec3f(0, 1, 0)
                    elif name == "neck":
                        ang = 4.0 * side
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "head":
                        ang = 8.0 * math.sin(beat + 0.6)
                        axis = Gf.Vec3f(0, 1, 0)
                    elif name == "shoulderL":
                        ang = 3.0 * math.sin(beat + 0.4)
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "shoulderR":
                        ang = -3.0 * math.sin(beat + 0.4)
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "upperArmL":
                        # side=+1 手臂下压，side=-1 抬到斜上方，左右反相。
                        ang = 17.5 + 87.5 * side
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "upperArmR":
                        ang = -17.5 - 87.5 * side
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "foreArmL":
                        ang = 25.0 + 15.0 * math.sin(beat + 0.7)
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "foreArmR":
                        ang = -25.0 - 15.0 * math.sin(beat + 0.7)
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "handL":
                        ang = 12.0 * math.sin(beat + 1.2)
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "handR":
                        ang = -12.0 * math.sin(beat + 1.2)
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "hair":
                        ang = 12.0 * math.sin(beat + 1.0)
                    elif name == "skirt":
                        ang = 10.0 * math.sin(beat + 1.3)
                    elif name == "skirtTip":
                        ang = 16.0 * math.sin(beat + 1.8)
                    elif name in ("thighL", "thighR"):
                        phase = 0.0 if name == "thighL" else math.pi
                        ang = 14.0 * math.sin(beat + phase)
                    elif name in ("shinL", "shinR"):
                        phase = 0.0 if name == "shinL" else math.pi
                        ang = 10.0 * math.sin(beat + phase + 0.5)
                    elif name in ("footL", "footR"):
                        phase = 0.0 if name == "footL" else math.pi
                        ang = 6.0 * math.sin(beat + phase + 0.8)
                elif mode == "wave":
                    if name == "upperArmR":
                        ang = 125.0 + 8.0 * math.sin(4 * t)
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "foreArmR":
                        ang = 20.0 + 14.0 * math.sin(4 * t + 0.6)
                        axis = Gf.Vec3f(0, 0, 1)
                    elif name == "head":
                        ang = 5.0 * math.sin(2 * t)
                        axis = Gf.Vec3f(0, 1, 0)
                q = Gf.Quatf(math.cos(math.radians(ang) / 2.0),
                             axis * math.sin(math.radians(ang) / 2.0))
                rots.append(q)
                trans.append(translation)
            rots_all.append(Vt.QuatfArray(rots))
            trans_all.append(Vt.Vec3fArray(trans))
        extra.CreateRotationsAttr(rots_all[0])
        extra.CreateTranslationsAttr(trans_all[0])
        ra, ta = extra.GetRotationsAttr(), extra.GetTranslationsAttr()
        for f, rv, tv in zip(clip_times, rots_all, trans_all):
            ra.Set(rv, Usd.TimeCode(f))
            ta.Set(tv, Usd.TimeCode(f))

    add_clip("/YinYue/Dance", "dance")
    add_clip("/YinYue/Wave", "wave")

    # 让额外剪辑也通过 skel:animationSource 被引用，防止 RealityKit 忽略。
    for clip_name in ("Dance", "Wave"):
        holder = UsdGeom.Scope.Define(stage, f"/YinYue/Clips/{clip_name}").GetPrim()
        UsdSkel.BindingAPI.Apply(holder).CreateAnimationSourceRel().SetTargets(
            [f"/YinYue/{clip_name}"])

    stage.SetStartTimeCode(0)
    stage.SetEndTimeCode(FRAMES - 1)
    stage.SetTimeCodesPerSecond(FPS)

    stage.GetRootLayer().Export(out_usda)
    return stage


def write_parts_stage(V, F, uv, weights, tex_name, out_usda, bones):
    """把蒙皮网格拆成按骨骼父子关系组织的实体层级。

    RealityKit 不暴露我们写入的 UsdSkel 剪辑时，这份 USDZ 可直接按实体名逐关节驱动：
    每个关节是一个 Xform，网格顶点以关节为原点，旋转 Xform 就是真正的关节运动。
    """
    stage = Usd.Stage.CreateInMemory("yinyue_parts.usda")
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
    UsdGeom.SetStageMetersPerUnit(stage, 1.0)

    root = UsdGeom.Xform.Define(stage, "/YinYue")
    stage.SetDefaultPrim(root.GetPrim())

    head_of = {name: a for name, parent, a, b in bones}
    parent_of = {name: parent for name, parent, a, b in bones}

    # 关键：关节必须按父子骨骼嵌套。之前全部建成 /YinYue/xxx 的平级节点，
    # 子部件会被平移掉一个父关节头的偏移，跳舞时整个人就散架了。
    path_cache = {}

    def joint_path(name):
        if name not in path_cache:
            parent = parent_of[name]
            path_cache[name] = (f"{joint_path(parent)}/{name}" if parent
                                else f"/YinYue/{name}")
        return path_cache[name]

    # 关节附近的面同时放到主骨骼和次骨骼里，旋转时两边互相遮住缝隙。
    face_weights = weights[F].sum(axis=1)
    face_top = np.argsort(-face_weights, axis=1)[:, :2]
    face_primary = face_top[:, 0]
    face_secondary = face_top[:, 1]
    totals = face_weights.sum(axis=1)
    share = face_weights[np.arange(len(F)), face_secondary] / np.maximum(totals, 1e-9)

    mat = make_textured_material(stage, "/YinYue/Materials/Body", tex_name)

    for j, (name, parent, a, b) in enumerate(bones):
        bone_path = joint_path(name)
        xform = UsdGeom.Xform.Define(stage, bone_path)
        local_head = a - (head_of[parent] if parent else np.zeros(3))
        xform.AddTranslateOp().Set(Gf.Vec3d(*[float(x) for x in local_head]))

        is_primary = face_primary == j
        is_secondary = (face_secondary == j) & (share > 0.12)
        selected = np.flatnonzero(is_primary | is_secondary)
        if selected.size == 0:
            continue
        sign = np.where(is_primary[selected], 1.0, -1.0)
        faces = F[selected]
        vids, inverse = np.unique(faces.reshape(-1), return_inverse=True)
        local_faces = inverse.reshape(-1, 3)

        fn = np.cross(V[faces[:, 1]] - V[faces[:, 0]], V[faces[:, 2]] - V[faces[:, 0]])
        vn = np.zeros((len(vids), 3), dtype=np.float64)
        for k in range(3):
            np.add.at(vn, local_faces[:, k], fn)
        ln = np.linalg.norm(vn, axis=1)
        ln[ln == 0] = 1.0
        vn = vn / ln[:, None]

        # 主/次骨骼各复制一份关节面，沿法线微量错开，避免静止时 z-fighting。
        sign_vertex = np.zeros(len(vids), dtype=np.float64)
        counts = np.zeros(len(vids), dtype=np.float64)
        for k in range(3):
            np.add.at(sign_vertex, local_faces[:, k], sign)
            np.add.at(counts, local_faces[:, k], 1.0)
        counts[counts == 0] = 1.0
        sign_vertex /= counts
        local_pts = V[vids] - a + vn * (0.0004 * sign_vertex[:, None])

        pts = Vt.Vec3fArray([Gf.Vec3f(*[float(x) for x in p]) for p in local_pts])
        mesh = UsdGeom.Mesh.Define(stage, f"{bone_path}/Mesh")
        mesh.CreatePointsAttr(pts)
        mesh.CreateFaceVertexCountsAttr(Vt.IntArray([3] * len(local_faces)))
        mesh.CreateFaceVertexIndicesAttr(Vt.IntArray(local_faces.reshape(-1).tolist()))
        mesh.CreateSubdivisionSchemeAttr(UsdGeom.Tokens.none)
        mesh.CreateExtentAttr(UsdGeom.PointBased.ComputeExtent(pts))
        mesh.SetNormalsInterpolation(UsdGeom.Tokens.vertex)
        mesh.CreateNormalsAttr(Vt.Vec3fArray([Gf.Vec3f(*[float(x) for x in n]) for n in vn]))

        st = UsdGeom.PrimvarsAPI(mesh.GetPrim()).CreatePrimvar(
            "st", Sdf.ValueTypeNames.TexCoord2fArray, UsdGeom.Tokens.vertex)
        st.Set(Vt.Vec2fArray([Gf.Vec2f(float(u), float(v)) for u, v in uv[vids]]))
        UsdShade.MaterialBindingAPI.Apply(mesh.GetPrim()).Bind(mat)

    stage.SetStartTimeCode(0)
    stage.SetEndTimeCode(FRAMES - 1)
    stage.SetTimeCodesPerSecond(FPS)
    stage.GetRootLayer().Export(out_usda)
    return stage


_BONES = []


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--glb", required=True)
    ap.add_argument("--tex", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--height", type=float, default=1.72)
    ap.add_argument("--normal", default=None)
    ap.add_argument("--rough", default=None)
    args = ap.parse_args()

    # CI 里仍传 Meshy 路径；这里自动换成正式 DCC 角色资产（CC0 Aurora）。
    # 想用回 Meshy 网格时，把 --glb 指向别的文件名即可。
    if Path(args.glb).name == "yinyue_head.glb":
        # 使用仓库里的银月体积模型（前后壳已合并成单图集 GLB），
        # 不再下载外部 Aurora 角色。
        args.glb = "assets/yinyue/yinyue_volume.glb"
        args.tex = "assets/yinyue/yinyue_atlas.png"

    import trimesh

    mesh = trimesh.load(args.glb, force="mesh", process=False)
    V = np.asarray(mesh.vertices, dtype=np.float64)
    F = np.asarray(mesh.faces, dtype=np.int64)
    uv = np.asarray(mesh.visual.uv, dtype=np.float64)
    print(f"网格 {len(V)} 顶点 / {len(F)} 面")

    global _BONES
    _BONES = bone_table(args.height)
    names = [b[0] for b in _BONES]
    print(f"骨骼 {len(names)} 根")

    w = skin_weights(V, _BONES, args.height, uv=uv, max_influences=4)
    top = np.argsort(-w, axis=1)[:, :4]
    idx = np.zeros((len(V), 4), dtype=np.int32)
    val = np.zeros((len(V), 4), dtype=np.float32)
    for r in range(len(V)):
        order = top[r]
        idx[r] = order
        val[r] = w[r, order] / max(w[r, order].sum(), 1e-9)
    print(f"权重：平均 {val.sum(1).mean():.3f}，无用顶点 {(val.sum(1) < 0.5).sum()}")

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        tex_src = Path(args.tex)
        # Meshy 原图集除了人脸外全是碎片投影；自动换成干净贴图，不必改 CI。
        if tex_src.name == "yinyue-atlas.png":
            from build_clean_yinyue_texture import clean_atlas
            tex_src = clean_atlas(tex_src, tmp / "yinyue-clean-atlas.png")
        tex_name = tex_src.name
        tex_dst = tmp / tex_name
        if tex_src.resolve() != tex_dst.resolve():
            shutil.copy(tex_src, tex_dst)
        n_name = r_name = None
        if args.normal:
            n_name = Path(args.normal).name
            shutil.copy(args.normal, tmp / n_name)
        if args.rough:
            r_name = Path(args.rough).name
            shutil.copy(args.rough, tmp / r_name)
        usda_path = tmp / "yinyue.usda"
        write_stage(V, F, uv, names, None, (idx, val), f"./{tex_name}", str(usda_path),
                    (f"./{n_name}" if n_name else None), (f"./{r_name}" if r_name else None))
        if out.exists():
            out.unlink()
        if not UsdUtils.CreateNewUsdzPackage(str(usda_path), str(out)):
            raise RuntimeError("CreateNewUsdzPackage 失败")

        # 单独再打一份"舞蹈实体"：同一套网格/骨架/贴图，只把 animationSource
        # 从 Idle 改指向 Dance。Swift 在主资产没暴露 Dance 时直接显示这份实体，
        # 动画目标路径和实体完全同源，关节一定会被骨骼动画驱动。
        dance_text = usda_path.read_text(encoding="utf-8")
        dance_text = dance_text.replace("</YinYue/Anim>", "</YinYue/Dance>")
        dance_text = dance_text.replace('"/YinYue/Anim"', '"/YinYue/Dance"')
        dance_usda = tmp / "yinyue_dance.usda"
        dance_usda.write_text(dance_text, encoding="utf-8")
        dance_out = out.with_name("yinyue_dance.usdz")
        if dance_out.exists():
            dance_out.unlink()
        if not UsdUtils.CreateNewUsdzPackage(str(dance_usda), str(dance_out)):
            raise RuntimeError("CreateNewUsdzPackage 失败")

        # 最终兜底：分部件实体。即使 RealityKit 完全不暴露骨骼剪辑，
        # Swift 也能按实体名逐关节旋转，关节运动不再依赖动画系统。
        parts_usda = tmp / "yinyue_parts.usda"
        write_parts_stage(V, F, uv, w, f"./{tex_name}", str(parts_usda), _BONES)
        parts_out = out.with_name("yinyue_parts.usdz")
        if parts_out.exists():
            parts_out.unlink()
        if not UsdUtils.CreateNewUsdzPackage(str(parts_usda), str(parts_out)):
            raise RuntimeError("CreateNewUsdzPackage 失败")
    print(f"写出 {out}  {out.stat().st_size / 1024 / 1024:.2f} MB")
    print(f"写出 {dance_out}  {dance_out.stat().st_size / 1024 / 1024:.2f} MB")
    print(f"写出 {parts_out}  {parts_out.stat().st_size / 1024 / 1024:.2f} MB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
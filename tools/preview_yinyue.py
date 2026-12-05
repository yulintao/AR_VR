#!/usr/bin/env python3
"""把生成的 USDZ 渲染成两张正交投影预览图，用于人工比对剪影。

这不是生产渲染，只是几何与材质的自检：正视图看比例和轮廓，
侧视图看发丝垂度、裙摆开合。颜色取自绑定材质的 diffuseColor，
叠加一个固定方向的光照，够判断"像不像"。

运行：python tools/preview_yinyue.py --out docs/preview-yinyue.png
"""

import argparse
import math
import os
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.collections import PolyCollection
from pxr import Gf, Usd, UsdGeom, UsdShade

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gen_yinyue_usdz import build_stage  # noqa: E402


def material_color(prim):
    mat = UsdShade.MaterialBindingAPI(prim).GetDirectBinding().GetMaterial()
    if mat:
        # 直接用子 prim 找 PreviewSurface，比追连接源在各版本 API 上都更稳。
        shader = UsdShade.Shader(mat.GetPrim().GetChild("PreviewSurface"))
        if shader:
            value = shader.GetInput("diffuseColor").Get()
            if value is not None:
                return (value[0], value[1], value[2])
    return (0.8, 0.8, 0.8)


def collect(stage, xform_cache):
    faces = []
    root = stage.GetPrimAtPath("/YinYue")
    for prim in Usd.PrimRange(root):
        if prim.GetTypeName() != "Mesh":
            continue
        color = material_color(prim)
        mesh = UsdGeom.Mesh(prim)
        matrix = xform_cache.GetLocalToWorldTransform(prim)
        points = [matrix.Transform(p) for p in mesh.GetPointsAttr().Get()]
        counts = mesh.GetFaceVertexCountsAttr().Get()
        indices = mesh.GetFaceVertexIndicesAttr().Get()
        cursor = 0
        for count in counts:
            idx = indices[cursor:cursor + count]
            cursor += count
            faces.append(([points[i] for i in idx], color))
    return faces


def shade(normal, color, light=(-0.35, 0.75, 0.55)):
    lambert = max(0.0, Gf.Dot(normal.GetNormalized(), Gf.Vec3d(*light))) * 0.65 + 0.45
    return tuple(min(1.0, c * lambert) for c in color)


def render(faces, axis, title, path_hint):
    """axis=('x','y','z') 表示投影保留前两个分量、用第三个排序。"""
    order = {"x": 0, "y": 1, "z": 2}
    iu, iv, idp = order[axis[0]], order[axis[1]], order[axis[2]]
    polys, colors = [], []
    for pts, color in faces:
        poly = [(p[iu], p[iv]) for p in pts]
        centroid = Gf.Vec3d(0, 0, 0)
        for p in pts:
            centroid += p
        centroid /= float(len(pts))
        normal = Gf.Cross(pts[1] - pts[0], pts[2] - pts[0])
        if normal.GetLength() < 1e-9:
            continue
        # 背面剔除：法线朝观察者才画
        view = Gf.Vec3d(0, 0, 0)
        view[idp] = 1.0 if axis[2] == "z" else 1.0
        if Gf.Dot(normal.GetNormalized(), _outward(pts, centroid, idp)) < 0:
            normal = -normal
        depth = centroid[idp]
        polys.append(poly)
        colors.append((shade(normal, color), depth))
    colors_sorted = [c for c, _ in sorted(colors, key=lambda t: t[1])]
    polys_sorted = [p for (p, c) in sorted(zip(polys, colors), key=lambda t: t[1][1])]

    fig, ax = plt.subplots(figsize=(4.4, 6.4), dpi=160)
    ax.add_collection(PolyCollection(polys_sorted, facecolors=colors_sorted,
                                     edgecolors="none", antialiased=False))
    ax.set_xlim(-0.55, 0.55)
    ax.set_ylim(-0.05, 1.85)
    ax.set_aspect("equal")
    ax.axis("off")
    ax.set_title(title, fontsize=9)
    fig.tight_layout(pad=0.2)
    fig.savefig(path_hint, transparent=False, facecolor="#f4f6f9")
    plt.close(fig)


def _outward(pts, centroid, axis_index):
    """判断朝向用的粗略方向：取部件中心到面心的方向。"""
    d = Gf.Vec3d(0, 0, 0)
    d[axis_index] = centroid[axis_index] - 0.0
    return d if d.GetLength() > 1e-9 else Gf.Vec3d(0, 0, 1)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default="docs/preview-yinyue.png")
    args = parser.parse_args()

    stage = build_stage()
    cache = UsdGeom.XformCache(Usd.TimeCode.Default())
    faces = collect(stage, cache)

    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    base, ext = os.path.splitext(args.out)
    front = f"{base}-front{ext}"
    side = f"{base}-side{ext}"
    render(faces, ("x", "y", "z"), "YinYue front (+Z toward viewer)", front)
    render(faces, ("z", "y", "x"), "YinYue side", side)
    print(f"已输出 {front} 与 {side}（面片 {len(faces)} 个）")


if __name__ == "__main__":
    sys.exit(main())
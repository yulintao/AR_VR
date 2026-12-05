"""给外壳画"瓷偶"配色：不再贴立绘照片，按三维位置分区上色。

照片投影的两个毛病都消除不掉——褶皱处把远处颜色糊到近处（竖向拖影），
以及柱面 UV 自交叠导致的色块重影。但外壳本身的剪影是准的（那就是银月的身形），
所以改成按位置定义颜色：头发银、皮肤暖白、长裙冷白、披帛薄荷，
颜色是位置的连续函数，UV 交叠写进去也是同一个颜盖，不会有重影。

用法: python tools/paint_porcelain.py <in.usdz> <out.png>
"""

from __future__ import annotations

import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image
from pxr import Usd, UsdGeom

SIZE = 1024

HAIR = np.array([0.86, 0.87, 0.91])
HAIR_DARK = np.array([0.62, 0.64, 0.72])
SKIN = np.array([0.96, 0.85, 0.78])
DRESS = np.array([0.97, 0.97, 0.99])
DRESS_SHADE = np.array([0.78, 0.81, 0.85])
MINT = np.array([0.72, 0.90, 0.84])
MINT_DEEP = np.array([0.52, 0.78, 0.72])


def smoothstep(a, b, x):
    t = np.clip((x - a) / max(b - a, 1e-6), 0.0, 1.0)
    return t * t * (3 - 2 * t)


def shade(pts: np.ndarray, height: float) -> np.ndarray:
    """pts: (N,3) 已换算成 Y-up（x, 高度, 深度），高度 0..height，正面朝 -z。

    只用"高度 + 正背面"两把尺子分区，不碰半径——半径在裙摆上会误判成四肢，
    之前整条裙子被涂成薄荷色就是这么来的。
    """
    x, y, z = pts[:, 0], pts[:, 1] / height, pts[:, 2]
    front = smoothstep(0.30, -0.30, z / max(np.abs(z).max(), 1e-6))  # 1 = 正对镜头

    base = np.tile(DRESS, (len(pts), 1))

    # 裙摆：越往下越偏冷灰，最底部一圈薄荷滚边
    skirt = smoothstep(0.55, 0.06, y)
    base = base * (1 - 0.16 * skirt[:, None]) + DRESS_SHADE * (0.16 * skirt[:, None])
    hem = smoothstep(0.075, 0.015, y)
    base = base * (1 - 0.8 * hem[:, None]) + MINT * (0.8 * hem[:, None])

    # 腰间一条薄荷色束带
    belt = smoothstep(0.545, 0.575, y) * smoothstep(0.625, 0.595, y)
    base = base * (1 - 0.85 * belt[:, None]) + MINT_DEEP * (0.85 * belt[:, None])

    # 肩颈露出的皮肤
    skin = smoothstep(0.795, 0.825, y) * smoothstep(0.885, 0.855, y)
    base = base * (1 - skin[:, None]) + SKIN * skin[:, None]

    # 头发：头顶整圈银发；身后从头顶一直披到腰
    head = smoothstep(0.875, 0.905, y)
    back_hair = (1 - front) * smoothstep(0.52, 0.60, y) * smoothstep(0.885, 0.845, y)
    hair = np.clip(np.maximum(head, back_hair), 0, 1)

    # 脸：正前方一小块留皮肤
    face = (smoothstep(0.855, 0.875, y) * smoothstep(0.925, 0.905, y)
            * smoothstep(0.15, 0.5, front))
    hair = np.clip(hair - face * 1.4, 0, 1)

    hair_col = (HAIR[None, :] * (0.6 + 0.4 * front[:, None])
                + HAIR_DARK[None, :] * (0.4 * (1 - front[:, None])))
    base = base * (1 - hair[:, None]) + hair_col * hair[:, None]
    base = base * (1 - face[:, None]) + SKIN * face[:, None]

    return np.clip(base, 0, 1)


def load(stage):
    prims = [p for p in stage.Traverse() if p.GetTypeName() == "Mesh"]
    prims.sort(key=lambda p: len(UsdGeom.Mesh(p).GetPointsAttr().Get() or []), reverse=True)
    mesh = UsdGeom.Mesh(prims[0])
    pts = np.array(mesh.GetPointsAttr().Get(), dtype=np.float64)
    counts = np.array(mesh.GetFaceVertexCountsAttr().Get())
    idx = np.array(mesh.GetFaceVertexIndicesAttr().Get())
    pv = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("st")
    st = np.array(pv.Get(), dtype=np.float64)
    print(f"网格 {prims[0].GetPath()} 顶点 {len(pts)} 角 {len(idx)} st {st.shape} {pv.GetInterpolation()}")
    return pts, counts, idx, st


def bake(pts, counts, idx, st) -> np.ndarray:
    height = pts[:, 2].max() - pts[:, 2].min()
    z0 = pts[:, 2].min()
    img = np.zeros((SIZE, SIZE, 3), dtype=np.float32)
    covered = np.zeros((SIZE, SIZE), dtype=bool)
    per_vertex = len(st) == len(pts)

    start = 0
    for c in counts:
        corner = idx[start:start + c]
        uv = st[corner] if per_vertex else st[start:start + c]
        start += c
        if len(uv) != c:
            continue
        for k in range(1, c - 1):
            tri_uv = np.array([uv[0], uv[k], uv[k + 1]])
            tri_p = pts[[corner[0], corner[k], corner[k + 1]]]
            u = tri_uv[:, 0].copy()
            if u.max() - u.min() > 0.5:
                u = np.where(u < 0.5, u + 1.0, u)
            for shift in ([0.0, -1.0] if u.max() > 1.0 else [0.0]):
                xs = (u + shift) * (SIZE - 1)
                ys = (1.0 - tri_uv[:, 1]) * (SIZE - 1)
                x0, x1 = int(max(0, math.floor(xs.min()))), int(min(SIZE - 1, math.ceil(xs.max())))
                y0, y1 = int(max(0, math.floor(ys.min()))), int(min(SIZE - 1, math.ceil(ys.max())))
                if x1 < x0 or y1 < y0:
                    continue
                d = (ys[1] - ys[2]) * (xs[0] - xs[2]) + (xs[2] - xs[1]) * (ys[0] - ys[2])
                if abs(d) < 1e-9:
                    continue
                xg, yg = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
                w0 = ((ys[1] - ys[2]) * (xg - xs[2]) + (xs[2] - xs[1]) * (yg - ys[2])) / d
                w1 = ((ys[2] - ys[0]) * (xg - xs[2]) + (xs[0] - xs[2]) * (yg - ys[2])) / d
                w2 = 1.0 - w0 - w1
                m = (w0 >= -0.05) & (w1 >= -0.05) & (w2 >= -0.05)
                if not m.any():
                    continue
                pos = (w0[m][:, None] * tri_p[0] + w1[m][:, None] * tri_p[1]
                       + w2[m][:, None] * tri_p[2])
                # 顶点是 Z-up、朝向 -Y → 换成 (x, 高度, 深度)
                q = np.stack([pos[:, 0], pos[:, 2] - z0, -pos[:, 1]], axis=1)
                img[y0:y1 + 1, x0:x1 + 1][m] = shade(q, height)
                covered[y0:y1 + 1, x0:x1 + 1][m] = True

    filled, cov = img.copy(), covered.copy()
    for _ in range(4):
        for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ri = np.roll(np.roll(filled, dy, axis=0), dx, axis=1)
            rc = np.roll(np.roll(cov, dy, axis=0), dx, axis=1)
            take = (~cov) & rc
            filled[take] = ri[take]
            cov = cov | take
    print(f"烘焙 {SIZE}×{SIZE}，覆盖 {covered.mean():.2f}")
    return (np.clip(filled, 0, 1) ** (1 / 2.2) * 255).astype(np.uint8)


def main() -> int:
    src = Path(sys.argv[1])
    dst = Path(sys.argv[2])
    stage = Usd.Stage.Open(str(src))
    pts, counts, idx, st = load(stage)
    Image.fromarray(bake(pts, counts, idx, st)).save(dst)
    print(f"写出 {dst}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
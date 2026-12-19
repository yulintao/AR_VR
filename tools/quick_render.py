"""极简软渲染器：正交投影 + 纹理 + 简单漫反射，用来看模型长什么样。

项目里的 glb_turntable.py 精度高但慢到不可用（每像素 Python 循环），
这里换成"每个三角形一次 numpy 向量化光栅化"，12 万面 4 视角约 20–40 秒。

用法：
  python tools/quick_render.py model.glb out.png --tex atlas.png \
      --angles "0,35,90,180" --size 600 --zoom 3.0 --top 1.72
"""

from __future__ import annotations

import argparse
import math
from pathlib import Path

import numpy as np
from PIL import Image


def sample(tex, u, v):
    h, w, _ = tex.shape
    x = np.clip((u % 1.0) * (w - 1), 0, w - 1)
    y = np.clip((1 - (v % 1.0)) * (h - 1), 0, h - 1)
    return tex[y.astype(np.int32), x.astype(np.int32)]


def render(V, F, UV, tex, angle, size, zoom, top, light=(-0.35, 0.55, 0.75)):
    a = math.radians(angle)
    ca, sa = math.cos(a), math.sin(a)
    R = np.array([[ca, 0, sa], [0, 1, 0], [-sa, 0, ca]])
    P = V @ R.T
    N = np.cross(V[F[:, 1]] - V[F[:, 0]], V[F[:, 2]] - V[F[:, 0]])
    N /= np.maximum(np.linalg.norm(N, axis=1, keepdims=True), 1e-12)
    Pn = N @ R.T

    # 正交相机：竖直范围 [top - 1.8/zoom, top]
    span = 1.8 / zoom
    px = (P[:, 0] / span + 0.5) * size
    py = ((top - P[:, 1]) / span) * size

    img = np.full((size, size, 3), 250.0)
    zbuf = np.full((size, size), -1e9)

    L = np.array(light, dtype=np.float64)
    L /= np.linalg.norm(L)
    lam = np.abs(Pn @ L)
    shade = 0.42 + 0.75 * lam                      # 环境 + 主光
    rim = (1 - np.abs(Pn[:, 2])) ** 3 * 0.18

    x0, x1 = px[F[:, 0]], px[F[:, 1]]
    y0, y1 = py[F[:, 0]], py[F[:, 1]]
    z0 = P[F[:, 0], 2]

    for t in range(len(F)):
        ax, bx, cx = px[F[t, 0]], px[F[t, 1]], px[F[t, 2]]
        ay, by, cy = py[F[t, 0]], py[F[t, 1]], py[F[t, 2]]
        minx = int(max(math.floor(min(ax, bx, cx)), 0))
        maxx = int(min(math.ceil(max(ax, bx, cx)), size - 1))
        miny = int(max(math.floor(min(ay, by, cy)), 0))
        maxy = int(min(math.ceil(max(ay, by, cy)), size - 1))
        if minx > maxx or miny > maxy:
            continue
        area = (bx - ax) * (cy - ay) - (cx - ax) * (by - ay)
        if abs(area) < 1e-9:
            continue
        gx, gy = np.meshgrid(np.arange(minx, maxx + 1) + 0.5,
                             np.arange(miny, maxy + 1) + 0.5)
        w0 = ((bx - gx) * (cy - gy) - (cx - gx) * (by - gy)) / area
        w1 = ((cx - gx) * (ay - gy) - (ax - gx) * (cy - gy)) / area
        w2 = 1.0 - w0 - w1
        m = (w0 >= -1e-6) & (w1 >= -1e-6) & (w2 >= -1e-6)
        if not m.any():
            continue
        z = w0 * z0[t] + w1 * P[F[t, 1], 2] + w2 * P[F[t, 2], 2]
        sub = zbuf[miny:maxy + 1, minx:maxx + 1]
        better = m & (z > sub)
        if not better.any():
            continue
        u = w0 * UV[F[t, 0], 0] + w1 * UV[F[t, 1], 0] + w2 * UV[F[t, 2], 0]
        v = w0 * UV[F[t, 0], 1] + w1 * UV[F[t, 1], 1] + w2 * UV[F[t, 2], 1]
        col = sample(tex, u[better], v[better]) * (shade[t] + rim[t])
        sub[better] = z[better]
        img[miny:maxy + 1, minx:maxx + 1][better] = col
    return np.clip(img, 0, 255).astype(np.uint8)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("out")
    ap.add_argument("--tex", default="")
    ap.add_argument("--angles", default="0,35,90,180")
    ap.add_argument("--size", type=int, default=600)
    ap.add_argument("--zoom", type=float, default=1.0)
    ap.add_argument("--top", type=float, default=1.72)
    ap.add_argument("--cols", type=int, default=4)
    args = ap.parse_args()

    # 与 skin_mesh_usdz.py 保持一致：预览也用正式 DCC 角色资产（CC0 Aurora）。
    if Path(args.src).name == "yinyue_head.glb":
        from prepare_dcc_asset import prepare
        dcc_glb, dcc_tex = prepare()
        args.src = str(dcc_glb)
        args.tex = str(dcc_tex)

    import trimesh

    m = trimesh.load(args.src, force="mesh", process=False)
    V = np.asarray(m.vertices, dtype=np.float64)
    F = np.asarray(m.faces, dtype=np.int64)
    UV = np.asarray(m.visual.uv, dtype=np.float64)
    tex_path = Path(args.tex) if args.tex else None
    if tex_path is not None and tex_path.name == "yinyue-atlas.png":
        from build_clean_yinyue_texture import clean_atlas
        tex_path = clean_atlas(tex_path, Path("build/yinyue-clean-atlas.png"))
    tex = np.asarray(Image.open(tex_path).convert("RGB"), dtype=np.float64) if tex_path \
        else np.full((4, 4, 3), 210.0)
    print(f"verts={len(V)} faces={len(F)}")

    angles = [float(a) for a in args.angles.split(",")]
    tiles = [render(V, F, UV, tex, a, args.size, args.zoom, args.top) for a in angles]
    cols = args.cols
    rows = (len(tiles) + cols - 1) // cols
    sheet = Image.new("RGB", (cols * args.size, rows * args.size), (250, 250, 250))
    for i, t in enumerate(tiles):
        sheet.paste(Image.fromarray(t), ((i % cols) * args.size, (i // cols) * args.size))
    Path(args.out).parent.mkdir(parents=True, exist_ok=True)
    sheet.save(args.out)
    print("saved", args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
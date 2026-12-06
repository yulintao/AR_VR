"""Fast vertex-splat turntable preview for .glb/.gltf (fully vectorised numpy).

This is a shape check only: every vertex is drawn as a small disc through a z-buffer.
Usage: python tools/glb_pointsheet.py <in.glb> <out.png> [--angles ...] [--size 420]
"""
from __future__ import annotations

import argparse
import math
import os

import numpy as np
from PIL import Image

from glb_turntable import load_mesh


def splat_view(V, C, yaw_deg, size, bg=244.0, N=None, radius=2, ss=2):
    """顶点泼溅渲染：可选法线明暗、超采样与直径 2*radius+1 的实心圆点。"""
    a = math.radians(yaw_deg)
    ca, sa = math.cos(a), math.sin(a)
    R = np.array([[ca, 0.0, sa], [0.0, 1.0, 0.0], [-sa, 0.0, ca]])
    P = V @ R.T
    lo, hi = P.min(0), P.max(0)
    center = (lo + hi) / 2.0
    P = P - center
    extent = float(np.max(hi - lo))
    S = size * ss
    s = (S * 0.94) / extent
    x = np.clip((P[:, 0] * s + S / 2.0).astype(np.int32), 0, S - 1)
    y = np.clip((-P[:, 1] * s + S / 2.0).astype(np.int32), 0, S - 1)
    z = P[:, 2]

    depth = np.full((S, S), np.inf)
    flat = y * S + x
    order = np.argsort(-z)
    depth.ravel()[flat[order]] = z[order]

    shade = 0.72 + 0.28 * (z - z.min()) / max(1e-6, (z.max() - z.min()))
    if N is not None:
        n = N @ R.T
        light = np.array([0.25, 0.45, 0.86])
        light = light / np.linalg.norm(light)
        lam = np.clip(np.abs(n @ light), 0.0, 1.0)
        shade = 0.82 + 0.34 * lam

    col = np.full((S, S, 3), bg)
    col.reshape(-1, 3)[flat] = np.clip(C * shade[:, None], 0, 255)

    occ = np.isfinite(depth)
    # 把颜色向邻域"抹"开，光有占位掩膜而没有颜色扩散只会得到一片背景色
    for _ in range(radius):
        for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            src = np.roll(np.roll(col, dy, 0), dx, 1)
            src_occ = np.roll(np.roll(occ, dy, 0), dx, 1)
            take = (~occ) & src_occ
            col[take] = src[take]
            occ = occ | take
    img = col
    if ss > 1:
        img = img.reshape(size, ss, size, ss, 3).mean(axis=(1, 3))
    return np.clip(img, 0, 255).astype(np.uint8)


def vertex_normals(V, F):
    fn = np.cross(V[F[:, 1]] - V[F[:, 0]], V[F[:, 2]] - V[F[:, 0]])
    vn = np.zeros_like(V)
    for k in range(3):
        np.add.at(vn, F[:, k], fn)
    ln = np.linalg.norm(vn, axis=1)
    ln[ln == 0] = 1.0
    return vn / ln[:, None]


def sample_texture(uv, tex_path, size=None):
    """Bilinear texture lookup per vertex UV, returns (n,3) float colours."""
    tex = Image.open(tex_path).convert("RGB")
    arr = np.asarray(tex, dtype=np.float64)
    h, w = arr.shape[:2]
    u = np.clip(uv[:, 0], 0, 0.999999) * (w - 1)
    v = np.clip(1.0 - uv[:, 1], 0, 0.999999) * (h - 1)
    x0 = np.floor(u).astype(int)
    y0 = np.floor(v).astype(int)
    fx = (u - x0)[:, None]
    fy = (v - y0)[:, None]
    c = ((arr[y0, x0] * (1 - fx) + arr[y0, x0 + 1] * fx) * (1 - fy)
         + (arr[y0 + 1, x0] * (1 - fx) + arr[y0 + 1, x0 + 1] * fx) * fy)
    return c


def load_textured(path, tex_path):
    import trimesh

    scene = trimesh.load(path, force="scene")
    geoms = []
    if isinstance(scene, trimesh.Trimesh):
        geoms = [scene]
    else:
        for node in scene.graph.nodes_geometry:
            transform, name = scene.graph[node]
            g = scene.geometry[name].copy()
            g.apply_transform(transform)
            geoms.append(g)
    V, F, C = [], [], []
    offset = 0
    for g in geoms:
        v = np.asarray(g.vertices, dtype=np.float64)
        f = np.asarray(g.faces, dtype=np.int64)
        uv = getattr(g.visual, "uv", None)
        col = sample_texture(np.asarray(uv, dtype=np.float64), tex_path)
        V.append(v)
        F.append(f + offset)
        C.append(col)
        offset += len(v)
    return np.concatenate(V), np.concatenate(F), np.concatenate(C)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("out")
    ap.add_argument("--angles", default="0,45,90,135,180,225,270,315")
    ap.add_argument("--size", type=int, default=420)
    ap.add_argument("--cols", type=int, default=4)
    ap.add_argument("--tex", default="", help="texture png to sample per vertex")
    args = ap.parse_args()

    if args.tex:
        V, F, C = load_textured(args.src, args.tex)
    else:
        V, F, C = load_mesh(args.src)
    print(f"verts={len(V)} faces={len(F)}")
    angles = [float(t) for t in args.angles.split(",") if t.strip()]
    tiles = [splat_view(V, C, a, args.size) for a in angles]
    cols = min(args.cols, len(tiles))
    rows = (len(tiles) + cols - 1) // cols
    sheet = np.full((rows * args.size, cols * args.size, 3), 244, dtype=np.uint8)
    for i, t in enumerate(tiles):
        r, c = divmod(i, cols)
        sheet[r * args.size:(r + 1) * args.size, c * args.size:(c + 1) * args.size] = t
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    Image.fromarray(sheet).save(args.out)
    print("saved", args.out)


if __name__ == "__main__":
    main()
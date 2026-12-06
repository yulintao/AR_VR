"""Render a turntable sheet from a .glb/.gltf asset using a pure-numpy z-buffer.

Usage:
  python tools/glb_turntable.py <input.glb> <out.png> [--angles 0,45,90,135,180,225,270,315] [--size 512]
"""
from __future__ import annotations

import argparse
import math
import os

import numpy as np
from PIL import Image


def load_mesh(path: str):
    import trimesh

    scene = trimesh.load(path, force="scene")
    geoms = []
    if isinstance(scene, trimesh.Trimesh):
        geoms = [scene]
    else:
        for node in scene.graph.nodes_geometry:
            transform, geometry_name = scene.graph[node]
            g = scene.geometry[geometry_name].copy()
            g.apply_transform(transform)
            geoms.append(g)
    verts, faces, colors = [], [], []
    offset = 0
    for g in geoms:
        v = np.asarray(g.vertices, dtype=np.float64)
        f = np.asarray(g.faces, dtype=np.int64)
        tri = g.visual
        base = np.array([200, 200, 205], dtype=np.float64)
        if hasattr(tri, "to_color"):
            try:
                rgba = tri.to_color()
                base = np.asarray(rgba[:3], dtype=np.float64)
            except Exception:
                pass
        verts.append(v)
        faces.append(f + offset)
        colors.append(np.tile(base, (len(v), 1)))
        offset += len(v)
    V = np.concatenate(verts, axis=0)
    F = np.concatenate(faces, axis=0)
    C = np.concatenate(colors, axis=0)
    return V, F, C


def render_view(V, F, C, yaw_deg, size):
    a = math.radians(yaw_deg)
    ca, sa = math.cos(a), math.sin(a)
    R = np.array([[ca, 0.0, sa], [0.0, 1.0, 0.0], [-sa, 0.0, ca]])
    P = V @ R.T
    center = (P.min(0) + P.max(0)) / 2.0
    P = P - center
    extent = float(np.max(P.max(0) - P.min(0)))
    scale = (size * 0.92) / extent
    X = P[:, 0] * scale
    Y = -P[:, 1] * scale
    Z = P[:, 2]
    sx = X + size / 2.0
    sy = Y + size / 2.0

    # face normals in view space
    v0, v1, v2 = P[F[:, 0]], P[F[:, 1]], P[F[:, 2]]
    n = np.cross(v1 - v0, v2 - v0)
    nlen = np.linalg.norm(n, axis=1)
    nlen[nlen == 0] = 1.0
    n = n / nlen[:, None]
    light = np.array([0.35, 0.55, 0.75])
    light = light / np.linalg.norm(light)
    lam = np.clip(n @ light, 0.0, 1.0)
    shade = 0.35 + 0.65 * lam
    # backface lighting fallback so the silhouette still reads
    shade = np.where(np.abs(n[:, 2]) < 0.15, np.maximum(shade, 0.45), shade)

    face_col = C[F[:, 0]] * shade[:, None]
    face_col = np.clip(face_col, 0, 255)

    img = np.zeros((size, size, 3), dtype=np.float64)
    zbuf = np.full((size, size), np.inf)

    tris = np.stack([sx[F], sy[F], Z[F]], axis=1)  # (m,3,3)
    xmin = np.floor(tris[:, :, 0].min(1)).astype(int)
    xmax = np.ceil(tris[:, :, 0].max(1)).astype(int)
    ymin = np.floor(tris[:, :, 1].min(1)).astype(int)
    ymax = np.ceil(tris[:, :, 1].max(1)).astype(int)
    xmin = np.clip(xmin, 0, size - 1)
    xmax = np.clip(xmax, 0, size - 1)
    ymin = np.clip(ymin, 0, size - 1)
    ymax = np.clip(ymax, 0, size - 1)

    for i in range(len(F)):
        w = xmax[i] - xmin[i] + 1
        h = ymax[i] - ymin[i] + 1
        if w <= 0 or h <= 0 or w * h > size * size:
            continue
        t = tris[i]
        xs = np.arange(xmin[i], xmax[i] + 1) + 0.5
        ys = np.arange(ymin[i], ymax[i] + 1) + 0.5
        gx, gy = np.meshgrid(xs, ys)
        x0, y0 = t[0, 0], t[0, 1]
        x1, y1 = t[1, 0], t[1, 1]
        x2, y2 = t[2, 0], t[2, 1]
        den = (y1 - y2) * (x0 - x2) + (x2 - x1) * (y0 - y2)
        if abs(den) < 1e-9:
            continue
        w0 = ((y1 - y2) * (gx - x2) + (x2 - x1) * (gy - y2)) / den
        w1 = ((y2 - y0) * (gx - x2) + (x0 - x2) * (gy - y2)) / den
        w2 = 1.0 - w0 - w1
        inside = (w0 >= 0) & (w1 >= 0) & (w2 >= 0)
        if not inside.any():
            continue
        z = w0 * t[0, 2] + w1 * t[1, 2] + w2 * t[2, 2]
        sub_z = zbuf[ymin[i]:ymax[i] + 1, xmin[i]:xmax[i] + 1]
        sub_img = img[ymin[i]:ymax[i] + 1, xmin[i]:xmax[i] + 1]
        mask = inside & (z < sub_z)
        if not mask.any():
            continue
        sub_z[mask] = z[mask]
        sub_img[mask] = face_col[i]
        zbuf[ymin[i]:ymax[i] + 1, xmin[i]:xmax[i] + 1] = sub_z
        img[ymin[i]:ymax[i] + 1, xmin[i]:xmax[i] + 1] = sub_img

    bg = 244.0
    mask = ~np.isfinite(np.where(zbuf < np.inf, zbuf, np.inf))
    occ = zbuf < np.inf
    out = np.where(occ[..., None], img, bg)
    return np.clip(out, 0, 255).astype(np.uint8)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("out")
    ap.add_argument("--angles", default="0,45,90,135,180,225,270,315")
    ap.add_argument("--size", type=int, default=512)
    ap.add_argument("--cols", type=int, default=4)
    ap.add_argument("--tris", type=int, default=0, help="decimate to about N triangles before rendering")
    ap.add_argument("--tex", default="", help="texture png to sample per vertex")
    args = ap.parse_args()

    if args.tex:
        from glb_pointsheet import load_textured

        V, F, C = load_textured(args.src, args.tex)
    else:
        V, F, C = load_mesh(args.src)
    print(f"verts={len(V)} faces={len(F)}")
    if args.tris and len(F) > args.tris:
        import fast_simplification

        target = args.tris / len(F)
        V2, F2 = fast_simplification.simplify(V.astype(np.float32), F.astype(np.int32), 1.0 - target, agg=7)
        # nearest-neighbour colour transfer from the dense mesh
        from scipy.spatial import cKDTree

        tree = cKDTree(V)
        _, idx = tree.query(V2)
        V, F, C = V2, F2.astype(np.int64), C[idx]
        print(f"decimated: verts={len(V)} faces={len(F)}")
    angles = [float(a) for a in args.angles.split(",") if a.strip()]
    tiles = [render_view(V, F, C, a, args.size) for a in angles]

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
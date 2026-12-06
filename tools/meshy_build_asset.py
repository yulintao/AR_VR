"""把外部图生 3D 服务（Meshy）产出的 GLB 变成可进 AR 的资产。

三段处理，全部离线、可进 CI：

1. 减面：Meshy 6 Lite 出的是 40 万面、无 UV 的扫描体，先降到 6 万面；
2. 展 UV：用 xatlas 自动参数化（GLB 本身没有 UV，没有 UV 就贴不上任何颜色）；
3. 投影上色：沿用 retexture_views 的六视角角度混合采样，在 UV 空间逐像素反算
   三维位置再取色，2048 贴图，细节不会被顶点分辨率吃掉。

坐标约定：输入 GLB 为 Y 向上、脚底 y=0、面朝 +Z；输出保持同一套，只做一次
高度归一（默认 1.72 m），iOS 端仍按包围盒缩到 realWorldHeight。

用法：
  python tools/meshy_build_asset.py assets/meshy/yinyue_meshy6lite.glb \
      assets/meshy/yinyue_textured.glb --tris 60000 --tex 2048
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))

import retexture_views as rv  # noqa: E402
from bake_projected import fill_holes  # noqa: E402


def load_glb(path: Path):
    import trimesh

    scene = trimesh.load(str(path), force="scene")
    if isinstance(scene, trimesh.Trimesh):
        mesh = scene
    else:
        parts = []
        for node in scene.graph.nodes_geometry:
            transform, name = scene.graph[node]
            g = scene.geometry[name].copy()
            g.apply_transform(transform)
            parts.append(g)
        mesh = trimesh.util.concatenate(parts)
    V = np.asarray(mesh.vertices, dtype=np.float64)
    F = np.asarray(mesh.faces, dtype=np.int64)
    return V, F


def decimate(V, F, target_tris):
    if len(F) <= target_tris:
        return V, F
    import fast_simplification

    keep = target_tris / len(F)
    V2, F2 = fast_simplification.simplify(
        V.astype(np.float32), F.astype(np.int32), 1.0 - keep, agg=7
    )
    return np.asarray(V2, dtype=np.float64), np.asarray(F2, dtype=np.int64)


def unwrap(V, F):
    import xatlas

    vmapping, indices, uvs = xatlas.parametrize(V.astype(np.float32), F.astype(np.uint32))
    V2 = V[vmapping]
    F2 = indices.reshape(-1, 3).astype(np.int64)
    return V2, F2, np.asarray(uvs, dtype=np.float64)


def bake_uv_positions(V, F, uvs, size):
    """UV 空间光栅化，返回每个贴图像素对应的三维位置。"""
    pos = np.zeros((size, size, 3), dtype=np.float64)
    weight = np.zeros((size, size), dtype=np.float64)

    for t in range(len(F)):
        tri_uv = uvs[F[t]]
        tri_p = V[F[t]]
        u = tri_uv[:, 0].copy()
        v = tri_uv[:, 1]
        if u.max() - u.min() > 0.5:  # 跨 seam 的岛
            u = np.where(u < 0.5, u + 1.0, u)
        shifts = [0.0, -1.0] if u.max() > 1.0 else [0.0]
        for shift in shifts:
            xs = (u + shift) * (size - 1)
            ys = (1.0 - v) * (size - 1)
            x0, x1 = int(max(0, np.floor(xs.min()))), int(min(size - 1, np.ceil(xs.max())))
            y0, y1 = int(max(0, np.floor(ys.min()))), int(min(size - 1, np.ceil(ys.max())))
            if x1 < x0 or y1 < y0:
                continue
            d = (ys[1] - ys[2]) * (xs[0] - xs[2]) + (xs[2] - xs[1]) * (ys[0] - ys[2])
            if abs(d) < 1e-9:
                continue
            xg, yg = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
            w0 = ((ys[1] - ys[2]) * (xg - xs[2]) + (xs[2] - xs[1]) * (yg - ys[2])) / d
            w1 = ((ys[2] - ys[0]) * (xg - xs[2]) + (xs[0] - xs[2]) * (yg - ys[2])) / d
            w2 = 1.0 - w0 - w1
            m = (w0 >= -0.02) & (w1 >= -0.02) & (w2 >= -0.02)
            if not m.any():
                continue
            p = w0[m][:, None] * tri_p[0] + w1[m][:, None] * tri_p[1] + w2[m][:, None] * tri_p[2]
            view_p = pos[y0:y1 + 1, x0:x1 + 1]
            view_w = weight[y0:y1 + 1, x0:x1 + 1]
            view_p[m] += p
            view_w[m] += 1.0

    covered = weight > 0
    pos[covered] /= weight[covered][:, None]
    print(f"  UV 光栅化 {size}×{size}，覆盖 {covered.mean():.3f}")
    return pos, covered


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("out")
    ap.add_argument("--tris", type=int, default=60000)
    ap.add_argument("--tex", type=int, default=2048)
    ap.add_argument("--height", type=float, default=1.72)
    ap.add_argument("--tex-out", default="")
    args = ap.parse_args()

    src = Path(args.src)
    out = Path(args.out)

    print("[1/5] 读取 GLB")
    V, F = load_glb(src)
    print(f"  顶点 {len(V)}  面 {len(F)}")

    print("[2/5] 减面")
    V, F = decimate(V, F, args.tris)
    print(f"  顶点 {len(V)}  面 {len(F)}")

    print("[3/5] 归一：脚底 y=0，身高 {:.2f} m".format(args.height))
    lo, hi = V.min(0), V.max(0)
    height = max(hi[1] - lo[1], 1e-6)
    scale = args.height / height
    cx = 0.5 * (lo[0] + hi[0])
    cz = 0.5 * (lo[2] + hi[2])
    V = np.stack(
        [(V[:, 0] - cx) * scale, (V[:, 1] - lo[1]) * scale, (V[:, 2] - cz) * scale], axis=1
    )

    print("[4/5] xatlas 展 UV")
    V, F, uvs = unwrap(V, F)
    print(f"  展开后顶点 {len(V)}  面 {len(F)}")

    print("[5/5] 六视角投影烘焙")
    pos_map, covered = bake_uv_positions(V, F, uvs, args.tex)
    p3 = pos_map[covered]
    h = args.height
    p_hull = np.stack([p3[:, 0] / h, p3[:, 1] / h, p3[:, 2] / h], axis=1)
    views = rv.load_views()
    colors = rv.blend_views(views, p_hull)

    img = np.full((args.tex, args.tex, 3), 255.0, dtype=np.float32)
    img[covered] = colors
    img = fill_holes(img, covered)
    tex = Image.fromarray(np.clip(img, 0, 255).astype(np.uint8))
    if args.tex_out:
        Path(args.tex_out).parent.mkdir(parents=True, exist_ok=True)
        tex.save(args.tex_out)
        print(f"  贴图 {args.tex_out}")

    import trimesh

    mesh = trimesh.Trimesh(vertices=V, faces=F, process=False)
    mesh.visual = trimesh.visual.TextureVisuals(uv=uvs, image=tex)
    out.parent.mkdir(parents=True, exist_ok=True)
    mesh.export(str(out))
    print(f"  写出 {out}  {out.stat().st_size / 1024 / 1024:.1f} MB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
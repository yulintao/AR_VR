"""在 UV 空间里逐像素投影取色，而不是逐顶点取色。

为什么必须这样做：这个模型 2 万顶点，而立绘有 2000 像素高。逐顶点采样等于把
2000 行的画压成 2 万顶点的分辨率，刺绣、金叶、发丝这些细节全在采样那一刻
就没了，剩下必然是一片白。改成"每个贴图像素反算三维位置、再回去取色"，
细节就能按贴图分辨率（2048）保留下来。

流程：
  1. 读 USDZ 的网格、UV、贴图尺寸
  2. 在 UV 空间光栅化所有三角面，得到每个贴图像素的插值三维位置
  3. 这些位置一起过六视角 conformal 采样 + 角度混合
  4. 补洞、膨胀，写 PNG（可选：直接换回 USDZ 的贴图槽）
"""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np
from PIL import Image
from pxr import Usd

sys.path.insert(0, str(Path(__file__).resolve().parent))
import retexture_usdz as rt  # noqa: E402
import retexture_views as rv  # noqa: E402

SIZE = 2048


def bake_positions(pts, tris, uvs, size: int = SIZE):
    """在 UV 空间光栅化，返回每个像素的三维位置（未覆盖处为 nan）。"""
    pos = np.zeros((size, size, 3), dtype=np.float64)
    weight = np.zeros((size, size, 1), dtype=np.float64)

    for t in range(len(tris)):
        tri_uv = uvs[t]
        tri_p = pts[tris[t]]
        u = tri_uv[:, 0].copy()
        v = tri_uv[:, 1]
        if u.max() - u.min() > 0.5:
            u = np.where(u < 0.5, u + 1.0, u)
        for shift in ([0.0, -1.0] if u.max() > 1.0 else [0.0]):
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
            p = (w0[m][:, None] * tri_p[0] + w1[m][:, None] * tri_p[1]
                 + w2[m][:, None] * tri_p[2])
            pos[y0:y1 + 1, x0:x1 + 1][m] += p
            weight[y0:y1 + 1, x0:x1 + 1][m] += 1.0

    covered = weight[..., 0] > 0
    pos[covered] /= weight[covered][:, 0][:, None]
    print(f"  UV 光栅化 {size}×{size}，覆盖 {covered.mean():.3f}")
    return pos, covered


def fill_holes(rgb: np.ndarray, covered: np.ndarray, rounds: int = 16) -> np.ndarray:
    """UV 岛边缘的缝：用邻域颜色外扩，避免真机上出现黑线。"""
    filled, cov = rgb.copy(), covered.copy()
    for _ in range(rounds):
        for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ri = np.roll(np.roll(filled, dy, axis=0), dx, axis=1)
            rc = np.roll(np.roll(cov, dy, axis=0), dx, axis=1)
            take = (~cov) & rc
            filled[take] = ri[take]
            cov = cov | take
    return filled


def main() -> int:
    src = Path(sys.argv[1])
    dst = Path(sys.argv[2])
    size = int(sys.argv[3]) if len(sys.argv) > 3 else SIZE

    stage = Usd.Stage.Open(str(src))
    pts, counts, idx, st, interp, indices = rt.load_mesh(stage)
    per_vertex = st is not None and interp == "vertex" and len(st) == len(pts)
    tris, uvs = rt.fan(counts, idx, st, per_vertex, pts, indices)
    if uvs is None:
        raise SystemExit("网格没有 st，先确认 UV 存在")

    print("[1/4] UV 空间光栅化")
    pos_map, covered = bake_positions(pts, tris, uvs, size)

    print("[2/4] 六视角投影取色")
    h = max(pts[:, 2].max() - pts[:, 2].min(), 1e-6)
    z0 = pts[:, 2].min()
    cx = 0.5 * (pts[:, 0].min() + pts[:, 0].max())
    cy = 0.5 * (pts[:, 1].min() + pts[:, 1].max())
    p3 = pos_map[covered]
    p_hull = np.stack([(p3[:, 0] - cx) / h, (p3[:, 2] - z0) / h, (p3[:, 1] - cy) / h], axis=1)

    views = rv.load_views()
    colors = rv.blend_views(views, p_hull)

    img = np.full((size, size, 3), 255.0, dtype=np.float32)
    img[covered] = colors

    print("[3/4] 补缝")
    img = fill_holes(img, covered)

    print("[4/4] 写出")
    out = np.clip(img / 255.0, 0, 1)
    # 立绘本身是 sRGB，这里不再套 gamma，否则银灰会洗成纯白
    Image.fromarray((out * 255).astype(np.uint8)).save(dst)
    print(f"  {dst}  {dst.stat().st_size / 1024:.0f} KB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
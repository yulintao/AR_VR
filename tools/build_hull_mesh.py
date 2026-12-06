"""高分辨率视觉外壳 + 六视角投影贴图（纯本地，无 GPU、无接口）。

和之前的体素外壳版（被否的那版）的区别，全在"分辨率"和"表面处理"上：

  1. 体素精度从 1.5cm 提到 3mm。轮廓由六张立绘的剪影硬约束，没有一处是猜的。
  2. 用 marching cubes 出等值面，不再是方块拼出来的台阶。
  3. 出完再做 Laplacian 平滑，把 marching cubes 的锯齿磨掉。
  4. 贴图不逐顶点取色，而是柱面 UV + 逐像素反投影，细节按 2048 分辨率保留。

坐标口径：x 右、y 是身高（0..1）、z 前（朝向镜头）。
"""

from __future__ import annotations

import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image
from skimage import measure

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bake_projected as bp  # noqa: E402
import build_yinyue_hull as hull  # noqa: E402
import retexture_views as rv  # noqa: E402

HALF_WIDTH = 0.46
TEX = 2048

# 剪影求交用的六视角。正面用不带狼耳的版本：狼耳会把"身高归一化"顶高一截，
# 一顶高，六张图的身体比例就对不上，求交出来的外壳会在肩、腰、裙摆处
# 出现一层层错的横板（那正是上一版体素壳看着像"层叠台阶"的原因之一）。
CAND = Path(__file__).resolve().parent.parent / "yinyue_candidates"
GEOM_VIEWS = [
    ("B_noears.png", 0.0),
    ("R.png", 25.0),
    ("SR.png", 90.0),
    ("B.png", 180.0),
    ("SL.png", -90.0),
    ("L.png", -25.0),
]


def load_geom_views():
    out = []
    for name, angle in GEOM_VIEWS:
        arr = np.array(Image.open(CAND / name).convert("RGBA"))
        mask = hull.segment(arr)
        nm, _ = hull.normalize(mask, arr[..., :3])
        # 形态学闭运算：把剪影边缘的毛刺和零星空洞补掉，marching cubes 才不会长小疙瘩
        nm = _close_mask(nm)
        print(f"  {name:14s} az={angle:+6.1f}°  剪影占比 {nm.mean():.3f}")
        out.append((angle, nm, None))
    return out


def _close_mask(mask: np.ndarray, radius: int = 2) -> np.ndarray:
    from scipy import ndimage
    st = np.ones((radius * 2 + 1, radius * 2 + 1), dtype=bool)
    closed = ndimage.binary_closing(mask, structure=st)
    return ndimage.binary_fill_holes(closed)


def carve(views, ny: int = 330, nxz: int = 300):
    xs = (np.arange(nxz) + 0.5) / nxz * 2 * HALF_WIDTH - HALF_WIDTH
    ys = (np.arange(ny) + 0.5) / ny
    X, Z = np.meshgrid(xs, xs, indexing="xy")     # (nxz, nxz)

    inside = np.ones((ny, nxz, nxz), dtype=bool)
    for angle, mask, _ in views:
        a = math.radians(angle)
        u = X * math.cos(a) + Z * math.sin(a)
        j = np.clip(((u + 0.5) * mask.shape[0]).astype(np.int32), 0, mask.shape[0] - 1)
        for i in range(ny):
            row = mask[int((1.0 - ys[i]) * mask.shape[0]) % mask.shape[0]]
            inside[i] &= row[j]
    print(f"  体素 {inside.shape}，实体 {inside.sum()}")
    return xs, ys, inside


def laplacian_smooth(verts, faces, iterations: int = 6, lam: float = 0.5):
    e = np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]], axis=0)
    e = np.concatenate([e, e[:, ::-1]], axis=0)
    n = len(verts)
    deg = np.bincount(e[:, 0], minlength=n).astype(np.float64)
    deg[deg == 0] = 1.0
    v = verts.copy()
    for _ in range(iterations):
        acc = np.zeros_like(v)
        np.add.at(acc, e[:, 0], v[e[:, 1]])
        v = v * (1 - lam) + (acc / deg[:, None]) * lam
    return v


def build(views, ny=330, nxz=300):
    xs, ys, inside = carve(views, ny, nxz)
    volume = np.pad(inside.astype(np.float32), 2, mode="constant")
    spacing = (2 * HALF_WIDTH / nxz, 1.0 / ny, 2 * HALF_WIDTH / nxz)
    verts, faces, normals, _ = measure.marching_cubes(volume, level=0.5, spacing=spacing)
    # marching cubes 的坐标系是 (行, 列, 层) = (y, x, z)，且带 padding 偏移
    verts = verts + np.array([0.0, 2 * spacing[0], -2 * spacing[2]])
    v = np.stack([
        verts[:, 1] - HALF_WIDTH,          # x
        verts[:, 0],                        # y（身高）
        verts[:, 2] - HALF_WIDTH,           # z
    ], axis=1)
    print(f"  等值面 {len(v)} 顶点 / {len(faces)} 三角面")
    v = laplacian_smooth(v, faces, iterations=8, lam=0.45)
    return v, faces.astype(np.int32)


def cylindrical_uv(v):
    u = (np.arctan2(v[:, 0], v[:, 2]) / (2 * math.pi)) + 0.5
    h = max(v[:, 1].max() - v[:, 1].min(), 1e-6)
    return np.stack([u, np.clip((v[:, 1] - v[:, 1].min()) / h, 0, 1)], axis=1)


def main() -> int:
    out_dir = Path(sys.argv[1] if len(sys.argv) > 1 else "build")
    out_dir.mkdir(parents=True, exist_ok=True)

    print("[1/5] 六视角剪影")
    views = load_geom_views()
    tex_views = rv.load_views()

    print("[2/5] 视觉外壳")
    verts, faces = build(views)

    print("[3/5] 柱面 UV")
    uvs = cylindrical_uv(verts)

    print("[4/5] 逐像素投影贴图")
    pos_map, covered = bp.bake_positions(
        verts.astype(np.float64), faces, uvs[faces].astype(np.float64), TEX
    )
    cx = 0.5 * (verts[:, 0].min() + verts[:, 0].max())
    h = max(verts[:, 1].max() - verts[:, 1].min(), 1e-6)
    cy = 0.5 * (verts[:, 2].min() + verts[:, 2].max())
    p3 = pos_map[covered]
    p_hull = np.stack([(p3[:, 0] - cx) / h, (p3[:, 1] - verts[:, 1].min()) / h, (p3[:, 2] - cy) / h], axis=1)
    colors = rv.blend_views(tex_views, p_hull)
    img = np.full((TEX, TEX, 3), 255.0, dtype=np.float32)
    img[covered] = colors
    img = bp.fill_holes(img, covered, rounds=24)
    Image.fromarray((np.clip(img / 255.0, 0, 1) * 255).astype(np.uint8)).save(out_dir / "hull-albedo.png")

    print("[5/5] 写出几何")
    np.savez_compressed(out_dir / "hull-mesh.npz", verts=verts, faces=faces, uvs=uvs)
    print(f"  {out_dir / 'hull-mesh.npz'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
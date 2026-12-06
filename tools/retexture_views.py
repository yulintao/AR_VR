"""用新的六视角立绘重烘贴图（实验版，只出 PNG，不写 USDZ）。

和旧版的两处关键差别：

1. 视角图换成 `yinyue_candidates/` 里同一套画风的六张（A_ears / R / SR / B / SL / L）。
   旧的六张是不同风格拼的，亮度与色温都不一样，按"最近视角"硬切换就会在
   0°/±45°/±90°/±135° 处出现一条条竖条纹。这一版改成按角度线性混合：
   两个相邻视角同时参与取色，权重随夹角线性衰减，接缝就摊平成渐变。

2. 平滑从 80 轮 / keep=0.35 收到 12 轮 / keep=0.80。80 轮扩散等价于把整件衣服
   抹成平均色，银灰发变白、淡绿变白，全在这里丢掉的。
"""

from __future__ import annotations

import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image
from pxr import Usd

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_yinyue_hull as hull  # noqa: E402
import retexture_usdz as rt  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
CAND = ROOT / "yinyue_candidates"

# (文件名, 方位角°)：0 = 正面朝镜头，正值 = 镜头绕到角色右侧
VIEWS = [
    ("A_ears.png", 0.0),
    ("R.png", 25.0),
    ("SR.png", 90.0),
    ("B.png", 180.0),
    ("SL.png", -90.0),
    ("L.png", -25.0),
]


def load_views():
    out = []
    for name, angle in VIEWS:
        arr = np.array(Image.open(CAND / name).convert("RGBA"))
        mask = hull.segment(arr)
        nm, nrgb = hull.normalize(mask, arr[..., :3])
        frac = nm.mean()
        print(f"  {name:14s} az={angle:+6.1f}°  剪影占比 {frac:.3f}")
        if frac < 0.02 or frac > 0.6:
            raise SystemExit(f"{name} 分割异常（{frac:.3f}）")
        out.append((angle, nm, nrgb))
    return out


def _row_profile(mask, rows):
    """把一张立绘按行压成 (中心, 半宽)，单位是画布相对坐标 -0.5..0.5。"""
    canvas = mask.shape[0]
    col = np.arange(canvas)
    lo = np.full(rows, np.nan)
    hi = np.full(rows, np.nan)
    for r in range(rows):
        y = int(np.clip((1.0 - (r + 0.5) / rows) * canvas, 0, canvas - 1))
        xs = col[mask[y]]
        if xs.size:
            lo[r] = (xs.min() + 0.5) / canvas - 0.5
            hi[r] = (xs.max() + 0.5) / canvas - 0.5
    ok = ~np.isnan(lo)
    if ok.sum() < 2:
        return np.zeros(rows), np.ones(rows)
    r_all = np.arange(rows)
    lo = np.interp(r_all, r_all[ok], lo[ok])
    hi = np.interp(r_all, r_all[ok], hi[ok])
    return 0.5 * (lo + hi), np.maximum(0.5 * (hi - lo), 1e-3)


def sample_view(angle, mask, rgb, pts, rows=192):
    """一个视角下每个顶点的颜色（剪影内按行贴，剪影外用邻近像素兜底）。"""
    a = math.radians(angle)
    u = pts[:, 0] * math.cos(a) + pts[:, 2] * math.sin(a)
    v = np.clip(pts[:, 1], 0.0, 1.0)

    canvas = mask.shape[0]
    a_c, a_h = _row_profile(mask, rows)
    m_c, m_h = rt._row_extents(v, u, rows)

    r = np.clip((v * rows).astype(int), 0, rows - 1)
    u_art = a_c[r] + (u - m_c[r]) / m_h[r] * a_h[r] * 0.92

    fx = np.clip((u_art + 0.5) * canvas - 0.5, 0, canvas - 1.001)
    fy = np.clip((1.0 - v) * canvas - 0.5, 0, canvas - 1.001)
    x0 = np.floor(fx).astype(int)
    y0 = np.floor(fy).astype(int)
    tx, ty = (fx - x0)[:, None], (fy - y0)[:, None]
    c = ((rgb[y0, x0] * (1 - tx) + rgb[y0, x0 + 1] * tx) * (1 - ty)
         + (rgb[y0 + 1, x0] * (1 - tx) + rgb[y0 + 1, x0 + 1] * tx) * ty).astype(np.float32)

    bad = ~mask[y0, x0]
    if bad.any():
        c[bad] = rt.hull_sample_nearest(mask, rgb, fx[bad], fy[bad])
    return c, u


def blend_views(views, pts):
    """六个视角都算一遍，按方位角线性混合。"""
    az = np.degrees(np.arctan2(pts[:, 0], pts[:, 2]))
    angles = np.array([v[0] for v in views], dtype=np.float64)

    diff = np.abs((angles[None, :] - az[:, None] + 180.0) % 360.0 - 180.0)
    # 25° 间距 + 45° 衰减，保证任意角度至少两个视角有非零权重
    w = np.clip(1.0 - diff / 45.0, 0.0, None)
    w[:, w.sum(axis=0) == 0] = 1.0
    w /= np.maximum(w.sum(axis=1, keepdims=True), 1e-6)

    acc = np.zeros((len(pts), 3), dtype=np.float32)
    for k, (angle, mask, rgb) in enumerate(views):
        sel = w[:, k] > 0.01
        if not sel.any():
            continue
        col, _ = sample_view(angle, mask, rgb, pts[sel])
        acc[sel] += col * w[sel, k][:, None]
    return acc


def main() -> int:
    src = Path(sys.argv[1])
    dst = Path(sys.argv[2])
    iterations = int(sys.argv[3]) if len(sys.argv) > 3 else 12
    keep = float(sys.argv[4]) if len(sys.argv) > 4 else 0.80

    stage = Usd.Stage.Open(str(src))
    pts, counts, idx, st, interp, indices = rt.load_mesh(stage)
    per_vertex = st is not None and interp == "vertex" and len(st) == len(pts)
    tris, uvs = rt.fan(counts, idx, st, per_vertex, pts, indices)
    if uvs is None:
        uvs = rt.cylindrical_uvs(pts)[tris]

    h = max(pts[:, 2].max() - pts[:, 2].min(), 1e-6)
    z0 = pts[:, 2].min()
    cx = 0.5 * (pts[:, 0].min() + pts[:, 0].max())
    cy = 0.5 * (pts[:, 1].min() + pts[:, 1].max())
    p_hull = np.stack([(pts[:, 0] - cx) / h, (pts[:, 2] - z0) / h, (pts[:, 1] - cy) / h], axis=1)

    views = load_views()
    raw = blend_views(views, p_hull) / 255.0
    print(f"  顶点采样 {len(pts)} 个")
    cols = rt.smooth_colors(pts, tris, raw, iterations=iterations, keep=keep)
    Image.fromarray(rt.bake(pts, tris, uvs, cols)).save(dst)
    print(f"  写出 {dst}  {dst.stat().st_size / 1024:.0f} KB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
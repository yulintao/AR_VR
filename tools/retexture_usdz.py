"""给平滑后的网格重新上色：顶点采样 → 网格上扩散平滑 → 按 UV 烘成贴图 → 重打包 USDZ。

贴图横向拖影的根因是"按方位角的最大半径反投影"：半径取的是剪影外沿，
落在褶皱、袖口、发丝上就会把远景的颜色糊到近处。改成先用真实三维点
（平滑后的网格顶点）去取色，再沿网格邻接关系扩散几十轮把采样噪声抹平，
颜色就不会横着拖，UV 接缝处也不会出现放射状收缩。
"""

from __future__ import annotations

import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image
from pxr import Usd, UsdGeom

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_yinyue_hull as hull  # noqa: E402

SIZE = 1024


def load_mesh(stage):
    prims = [p for p in stage.Traverse() if p.GetTypeName() == "Mesh"]
    # 取顶点最多的那个网格，避免误选到空网格/辅助网格
    prims.sort(key=lambda p: len(UsdGeom.Mesh(p).GetPointsAttr().Get() or []), reverse=True)
    prim = prims[0]
    mesh = UsdGeom.Mesh(prim)
    pts = np.array(mesh.GetPointsAttr().Get(), dtype=np.float64)
    counts = np.array(mesh.GetFaceVertexCountsAttr().Get())
    idx = np.array(mesh.GetFaceVertexIndicesAttr().Get())
    pv = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("st")
    st = np.array(pv.Get(), dtype=np.float64) if pv and pv.HasValue() else None
    indices = np.array(pv.GetIndices(), dtype=np.int64) if pv and pv.HasValue() and pv.GetIndices() else None
    interp = pv.GetInterpolation() if st is not None else None
    print(f"  选中 {prim.GetPath()}：顶点 {len(pts)} 角 {len(idx)} "
          f"st={None if st is None else st.shape} {interp}"
          f"{'' if indices is None else f' 索引 {len(indices)}'}")
    return pts, counts, idx, st, interp, indices


def cylindrical_uvs(pts):
    """兜底：没有可用 st 时按方位角+身高现算（旧的柱面口径）。"""
    h = max(pts[:, 2].max() - pts[:, 2].min(), 1e-6)
    az = np.arctan2(pts[:, 0], -pts[:, 1])
    return np.stack([(az + np.pi) / (2 * np.pi), np.clip((pts[:, 2] - pts[:, 2].min()) / h, 0, 1)], axis=1)


def fan(counts, idx, st=None, per_vertex=False, pts=None, indices=None):
    tris, uvs, start = [], [], 0
    corners_total = int(counts.sum())
    if st is not None and indices is None and len(st) not in (
            corners_total, len(pts) if pts is not None else -1):
        print(f"  st 数量 {len(st)} 与角 {corners_total} / 顶点 {0 if pts is None else len(pts)} 都不符，改用兜底 UV")
        st = None
    if st is not None and st.ndim != 2:
        st = st.reshape(-1, 2)

    for c in counts:
        corner = idx[start:start + c]
        uv = None
        if st is not None:
            if indices is not None:
                uv = st[indices[start:start + c]] if len(indices[start:start + c]) == c else None
            else:
                uv = st[corner] if per_vertex else st[start:start + c]
                if len(uv) != c:
                    uv = None
        start += c
        for k in range(1, c - 1):
            tris.append([corner[0], corner[k], corner[k + 1]])
            if uv is not None:
                uvs.append([uv[0], uv[k], uv[k + 1]])
    return np.array(tris), (np.array(uvs) if uvs else None)


def smooth_colors(pts, tris, colors, iterations: int = 80, keep: float = 0.35):
    """沿网格边做加权扩散。keep 越大越保留原始采样（细节），越小越平滑。"""
    e = np.concatenate([tris[:, [0, 1]], tris[:, [1, 2]], tris[:, [2, 0]]], axis=0)
    e = np.concatenate([e, e[:, ::-1]], axis=0)
    n = len(pts)
    deg = np.bincount(e[:, 0], minlength=n).astype(np.float64)
    deg[deg == 0] = 1.0
    col = colors.astype(np.float64).copy()
    for _ in range(iterations):
        acc = np.zeros_like(col)
        np.add.at(acc, e[:, 0], col[e[:, 1]])
        avg = acc / deg[:, None]
        col = col * keep + avg * (1.0 - keep)
    return col


def bake(pts, tris, uvs, cols, size: int = SIZE) -> np.ndarray:
    img = np.zeros((size, size, 3), dtype=np.float32)
    covered = np.zeros((size, size), dtype=bool)
    for t in range(len(tris)):
        p3_uv = uvs[t]
        u = p3_uv[:, 0].copy()
        v = p3_uv[:, 1]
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
            m = (w0 >= -0.05) & (w1 >= -0.05) & (w2 >= -0.05)
            if not m.any():
                continue
            c = (w0[m][:, None] * cols[tris[t][0]] + w1[m][:, None] * cols[tris[t][1]]
                 + w2[m][:, None] * cols[tris[t][2]])
            img[y0:y1 + 1, x0:x1 + 1][m] = c
            covered[y0:y1 + 1, x0:x1 + 1][m] = True

    filled, cov = img.copy(), covered.copy()
    for _ in range(8):
        for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ri = np.roll(np.roll(filled, dy, axis=0), dx, axis=1)
            rc = np.roll(np.roll(cov, dy, axis=0), dx, axis=1)
            take = (~cov) & rc
            filled[take] = ri[take]
            cov = cov | take
    print(f"  烘焙 {size}×{size}，覆盖 {covered.mean():.2f}")
    # 立绘取到的已经是 sRGB，这里再套一次 1/2.2 会把颜色洗成一片惨白（银发变白、薄绿水袖变白）
    return (np.clip(filled, 0, 1) * 255).astype(np.uint8)


def _row_extents(vals: np.ndarray, us: np.ndarray, rows: int):
    """按 v 分行求 u 的 (中心, 半宽)，空行用邻近行插值补。"""
    idx = np.clip((vals * rows).astype(int), 0, rows - 1)
    lo = np.full(rows, np.nan)
    hi = np.full(rows, np.nan)
    for r in range(rows):
        m = idx == r
        if m.any():
            lo[r], hi[r] = us[m].min(), us[m].max()
    ok = ~np.isnan(lo)
    if ok.sum() < 2:
        return np.zeros(rows), np.ones(rows)
    r_all = np.arange(rows)
    lo = np.interp(r_all, r_all[ok], lo[ok])
    hi = np.interp(r_all, r_all[ok], hi[ok])
    return 0.5 * (lo + hi), np.maximum(0.5 * (hi - lo), 1e-3)


def conformal_sample(views, pts: np.ndarray, rows: int = 128) -> np.ndarray:
    """把模型的每一行截面宽度，映射到对应视角立绘同一行的剪影宽度上再取色。

    直接按 u 采样时，模型的肩宽/头宽和立绘不是同一比例，脸会采到头发、腰会采到裙边；
    按"行内相对位置"映射后，脸对脸、发对发，颜色才对得上。
    """
    angles = np.array([v[0] for v in views], dtype=np.float64)
    az = np.degrees(np.arctan2(pts[:, 0], pts[:, 2]))
    diff = np.abs((angles[None, :] - az[:, None] + 180.0) % 360.0 - 180.0)
    pick = np.argmin(diff, axis=1)

    out = np.full((len(pts), 3), 210.0, dtype=np.float32)
    canvas = views[0][1].shape[0]
    for k, (ang, mask, rgb) in enumerate(views):
        sel = pick == k
        if not sel.any():
            continue
        a = math.radians(ang)
        q = pts[sel]
        u = q[:, 0] * math.cos(a) + q[:, 2] * math.sin(a)
        v = np.clip(q[:, 1], 0.0, 1.0)

        # 立绘这一行的剪影范围
        col = np.arange(canvas)
        a_lo = np.full(rows, np.nan)
        a_hi = np.full(rows, np.nan)
        for r in range(rows):
            y = int(np.clip((1.0 - (r + 0.5) / rows) * canvas, 0, canvas - 1))
            xs = col[mask[y]]
            if xs.size:
                a_lo[r] = (xs.min() + 0.5) / canvas - 0.5
                a_hi[r] = (xs.max() + 0.5) / canvas - 0.5
        ok = ~np.isnan(a_lo)
        if ok.sum() < 2:
            continue
        r_all = np.arange(rows)
        a_lo = np.interp(r_all, r_all[ok], a_lo[ok])
        a_hi = np.interp(r_all, r_all[ok], a_hi[ok])
        a_c, a_h = 0.5 * (a_lo + a_hi), np.maximum(0.5 * (a_hi - a_lo), 1e-3)

        m_c, m_h = _row_extents(v, u, rows)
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
            c[bad] = hull_sample_nearest(mask, rgb, fx[bad], fy[bad])
        out[sel] = c
    return out


def hull_sample_nearest(mask, rgb, fx, fy):
    """落在剪影外时，在同一行向左右找最近的有效像素。"""
    canvas = mask.shape[0]
    res = np.zeros((len(fx), 3), dtype=np.float32)
    for n, (x, y) in enumerate(zip(fx.astype(int), fy.astype(int))):
        y = int(np.clip(y, 0, canvas - 1))
        row = mask[y]
        if not row.any():
            res[n] = 214.0
            continue
        xs = np.where(row)[0]
        j = xs[np.argmin(np.abs(xs - x))]
        res[n] = rgb[y, j]
    return res


def main() -> int:
    src = Path(sys.argv[1])
    dst_png = Path(sys.argv[2])
    iterations = int(sys.argv[3]) if len(sys.argv) > 3 else 80

    stage = Usd.Stage.Open(str(src))
    pts, counts, idx, st, interp, indices = load_mesh(stage)
    per_vertex = st is not None and interp == "vertex" and len(st) == len(pts)
    tris, uvs = fan(counts, idx, st, per_vertex, pts, indices)
    if uvs is None:
        vuv = cylindrical_uvs(pts)
        uvs = vuv[tris]
        print("  使用兜底柱面 UV")

    # 顶点是 Z-up、朝向 -Y。立绘画布的口径是"身高 = 1、脚底 v = 0"，
    # 所以必须先按身高归一化，否则 1.7 米的坐标会被裁到画布底部，取色全糊。
    h = max(pts[:, 2].max() - pts[:, 2].min(), 1e-6)
    z0 = pts[:, 2].min()
    cx = 0.5 * (pts[:, 0].min() + pts[:, 0].max())
    cy = 0.5 * (pts[:, 1].min() + pts[:, 1].max())
    views = hull.load_views()
    # 方位角必须绕身体中轴算，模型的 y 通常不落在 0 上，不居中会把"正侧"取成"斜侧"。
    # 朝向：几何在 Blender 里是 -Y 朝前，而 z_hull = -y_blender，所以 hull 的 -z（正面）
    # 对应 blender 的 +y —— 这里直接用 +y，符号写反就会拿后脑勺的颜色糊到脸上。
    p_hull = np.stack([(pts[:, 0] - cx) / h, (pts[:, 2] - z0) / h,
                       (pts[:, 1] - cy) / h], axis=1)
    raw = conformal_sample(views, p_hull).astype(np.float64) / 255.0
    print(f"  顶点采样完成 {len(pts)} 个")
    cols = smooth_colors(pts, tris, raw, iterations=iterations)
    Image.fromarray(bake(pts, tris, uvs, cols)).save(dst_png)
    print(f"  写出 {dst_png.name}  {dst_png.stat().st_size/1024:.0f} KB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
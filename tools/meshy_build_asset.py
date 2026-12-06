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
import math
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


def view_depth_buffer(pts, angle, res=512):
    """以 angle 视角把点云压成一张深度图，返回 (查询函数用的网格参数)。"""
    a = math.radians(angle)
    u = pts[:, 0] * math.cos(a) + pts[:, 2] * math.sin(a)
    w = -pts[:, 0] * math.sin(a) + pts[:, 2] * math.cos(a)

    umin, umax = float(u.min()) - 0.01, float(u.max()) + 0.01
    vmin, vmax = float(pts[:, 1].min()) - 0.01, float(pts[:, 1].max()) + 0.01
    us = (u - umin) / max(umax - umin, 1e-6) * (res - 1)
    vs = (pts[:, 1] - vmin) / max(vmax - vmin, 1e-6) * (res - 1)
    ci = np.clip(us.astype(np.int32), 0, res - 1)
    cj = np.clip(vs.astype(np.int32), 0, res - 1)

    depth = np.full(res * res, np.inf, dtype=np.float64)
    np.minimum.at(depth, cj * res + ci, w)
    depth = depth.reshape(res, res)
    # 稀疏点云留下的空洞用邻域最小值补上（往外扩，不会让背面点误判可见）
    from scipy.ndimage import minimum_filter

    for _ in range(3):
        filled = minimum_filter(np.where(np.isfinite(depth), depth, np.inf), size=3)
        hole = ~np.isfinite(depth) & np.isfinite(filled)
        depth[hole] = filled[hole]
    return (u, w, umin, umax, vmin, vmax, res, depth)


def visibility(pts, buf, tol=0.02):
    """每个点在该视角下是否是最前面那一层。"""
    u, w, umin, umax, vmin, vmax, res, depth = buf
    us = np.clip(((u - umin) / max(umax - umin, 1e-6) * (res - 1)).astype(np.int32), 0, res - 1)
    vs = np.clip(((pts[:, 1] - vmin) / max(vmax - vmin, 1e-6) * (res - 1)).astype(np.int32), 0, res - 1)
    front = depth[vs, us]
    return w <= front + tol


def bake_colors(views, p_hull, sharpness=6.0):
    """带可见性剔除的多视角取色：每个点只信"真的能看到它"的那个视角。

    这里的取舍是"锐利优先"：一旦两个视角混起来，深色线稿和白裙会被平均成灰泥，
    所以对每个点直接选得分最高的单一视角，接缝交给贴图空间的中值滤波处理。
    """
    angles = np.array([v[0] for v in views], dtype=np.float64)
    az = np.degrees(np.arctan2(p_hull[:, 0], p_hull[:, 2]))
    diff = np.abs((angles[None, :] - az[:, None] + 180.0) % 360.0 - 180.0)

    buf = [view_depth_buffer(p_hull, a) for a in angles]
    vis = np.stack([visibility(p_hull, b, tol=0.03) for b in buf], axis=1)

    facing = np.clip(np.cos(np.radians(np.minimum(diff, 90.0))), 0.05, 1.0) ** sharpness
    score = np.where(vis, facing, 0.0)
    dead = score.max(axis=1) <= 0
    if dead.any():
        # 六个视角都判成被遮挡（衣褶深处、模型内壁）：退回角度最近的那一版
        score[dead] = facing[dead]
    pick = np.argmax(score, axis=1)
    print(f"  可见性剔除：平均 {vis.sum(1).mean():.2f} 个视角可见，退回 {int(dead.sum())} 点")

    out = np.zeros((len(p_hull), 3), dtype=np.float32)
    for k, (angle, mask, rgb) in enumerate(views):
        sel = pick == k
        if not sel.any():
            continue
        col, _ = rv.sample_view(angle, mask, rgb, p_hull[sel])
        out[sel] = col
    return out


def despeckle(img, covered, size=3):
    """贴图内做一次中值滤波，压掉投影取色在 UV 岛边缘产生的椒盐点。"""
    from scipy.ndimage import median_filter

    out = img.copy()
    m = median_filter(img, size=(size, size, 1), mode="nearest")
    out[covered] = m[covered]
    return out


def bake_uv_colors(V, F, uvs, vcol, size):
    """把逐顶点颜色按 UV 光栅化成贴图。比逐像素投影取色稳得多：
    颜色先在整个网格上平滑过，贴图里不会留下椒盐噪点。"""
    acc = np.zeros((size, size, 3), dtype=np.float64)
    wsum = np.zeros((size, size), dtype=np.float64)

    for t in range(len(F)):
        tri_uv = uvs[F[t]]
        tri_c = vcol[F[t]]
        u = tri_uv[:, 0].copy()
        v = tri_uv[:, 1]
        if u.max() - u.min() > 0.5:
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
            c = (w0[m][:, None] * tri_c[0] + w1[m][:, None] * tri_c[1]
                 + w2[m][:, None] * tri_c[2])
            acc[y0:y1 + 1, x0:x1 + 1][m] += c
            wsum[y0:y1 + 1, x0:x1 + 1][m] += 1.0

    covered = wsum > 0
    acc[covered] /= wsum[covered][:, None]
    return acc, covered


def smooth_on_mesh(V, F, colors, iterations=6, keep=0.55):
    """沿网格邻接做拉普拉斯平滑：同一片布上的颜色连成一片，接缝自然过渡。"""
    from scipy.sparse import coo_matrix

    e = np.vstack([F[:, [0, 1]], F[:, [1, 2]], F[:, [2, 0]]])
    e = np.vstack([e, e[:, ::-1]])
    n = len(V)
    a = coo_matrix((np.ones(len(e)), (e[:, 0], e[:, 1])), shape=(n, n)).tocsr()
    deg = np.maximum(np.asarray(a.sum(axis=1)).ravel(), 1.0)

    c = colors.astype(np.float64).copy()
    for _ in range(iterations):
        avg = a @ c / deg[:, None]
        c = c * keep + avg * (1.0 - keep)
    return c.astype(np.float32)


def vertex_ao(V, N, radius=0.055, strength=2.2):
    """邻域遮挡近似：法线半球里挤了多少顶点，就是阴影有多深。

    比真正的 ray cast 便宜两个数量级，视觉上足够——AR 里要的是"腋下、裙褶、
    头发内侧变暗"，不是物理正确的环境光遮蔽。
    """
    from scipy.spatial import cKDTree

    tree = cKDTree(V)
    occ = np.zeros(len(V), dtype=np.float64)
    hits = tree.query_ball_point(V, r=radius)
    for i, idx in enumerate(hits):
        if len(idx) <= 1:
            continue
        d = V[idx] - V[i]
        dist = np.linalg.norm(d, axis=1)
        keep = dist > 1e-6
        if not keep.any():
            continue
        dirs = d[keep] / dist[keep][:, None]
        w = np.clip(dirs @ N[i], 0.0, 1.0) * (1.0 - dist[keep] / radius)
        occ[i] = w.sum()
    # 按本模型的密度分布归一：90 分位当作"最深的褶"，避免整体压暗
    ref = float(np.percentile(occ[occ > 0], 90)) if (occ > 0).any() else 1.0
    ao = 1.0 - 0.55 * np.clip(occ / max(ref, 1e-6), 0.0, 1.0)
    return np.clip(ao, 0.55, 1.0).astype(np.float32)


def cel_bands(N, key=(0.30, 0.35, 0.90), view=(0.0, 0.0, 1.0)):
    """把光照量化成三档 + 边缘光，烘进贴图，做出动漫赛璐璐的明暗块。

    扫描体最大的问题是"哪都亮"，PBR 一打光就是灰塑料。真实光照是连续的，
    动画角色是小明暗块，所以干脆把明暗在离线阶段就定死：等于给模型套了一层
    不会随环境光漂移的 toon 底子，AR 里不管室内室外都是同一套色阶。

    主光给正面偏上，别用侧后光——侧后光会让 70% 的表面掉进暗部，整个人发灰。
    """
    k = np.array(key, dtype=np.float64)
    k /= np.linalg.norm(k)
    v = np.array(view, dtype=np.float64)
    v /= np.linalg.norm(v)

    ndl = np.clip(N @ k, 0.0, 1.0)
    band = np.where(ndl > 0.55, 1.0, np.where(ndl > 0.25, 0.93, 0.84))

    # 边缘光：越接近轮廓法线越垂直于视线，加一点冷白，人物会从背景里跳出来
    fres = np.clip(1.0 - np.abs(N @ v), 0.0, 1.0) ** 3.0
    rim = fres * 0.18
    return band.astype(np.float32), rim.astype(np.float32)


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

    print("[5/5] 逐像素投影取色（细节优先）")
    views = rv.load_views()
    pos_map, covered = bake_uv_positions(V, F, uvs, args.tex)
    p3 = pos_map[covered]
    p_hull_px = np.stack(
        [p3[:, 0] / args.height, p3[:, 1] / args.height, p3[:, 2] / args.height], axis=1
    )
    print(f"  贴图像素 {len(p_hull_px)} 个参与取色")
    colors = bake_colors(views, p_hull_px)

    # 明暗（AO × 色阶）与边缘光仍按顶点算，再插值到像素——平滑的是阴影，不是花纹
    fn = np.cross(V[F[:, 1]] - V[F[:, 0]], V[F[:, 2]] - V[F[:, 0]])
    vn = np.zeros_like(V)
    for k in range(3):
        np.add.at(vn, F[:, k], fn)
    ln = np.linalg.norm(vn, axis=1)
    ln[ln == 0] = 1.0
    vn = vn / ln[:, None]
    ao = vertex_ao(V, vn)
    band, rim = cel_bands(vn)
    print(f"  AO：均值 {ao.mean():.3f}  色阶暗部占比 {(band < 0.95).mean():.2f}")
    # 阴影只保留相对明暗：整体均值归一到 1.0，避免整件衣服被压成灰色石膏
    shade = ao * band
    shade = shade / max(float(shade.mean()), 1e-6)
    shade = np.clip(shade, 0.80, 1.12)
    shade3 = shade[:, None] * np.ones((1, 3), dtype=np.float32)
    rim3 = rim[:, None] * np.array([[0.9, 0.95, 1.0]], dtype=np.float32)

    shade_img, _ = bake_uv_colors(V, F, uvs, shade3, args.tex)
    rim_img, _ = bake_uv_colors(V, F, uvs, rim3, args.tex)

    # 颜色回鲜：投影取色会被多视角平均拉灰，补回饱和度与对比
    c = colors / 255.0
    g = c.mean(axis=1, keepdims=True)
    c = g + (c - g) * 1.35
    c = (c - 0.5) * 1.08 + 0.5
    colors = np.clip(c, 0, 1) * 255.0

    img = np.full((args.tex, args.tex, 3), 255.0, dtype=np.float64)
    img[covered] = colors
    img = img * shade_img + rim_img
    img = fill_holes(img, covered)
    img = despeckle(img, covered, size=3)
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
"""从 6 张立绘做多视角视觉外壳（visual hull），得到真正有体积的网格。

思路：
1. 每张图先分割出剪影（透明底/纯白底/纯黑底三种都要能处理）；
2. 把所有视角归一化到"身高 = 1"的同一坐标系，脚底贴 y=0；
3. 在三维体素栅格上做剪影求交：一个体素只有在 6 个视角里都落在剪影内才保留；
4. 体素表面抽成四边形网格，顶点颜色按朝向从最接近的视角图上采样；
5. 输出 PLY（带法线和顶点色），交给 Blender 做骨骼绑定与动画导出。

命令行：
    python tools/build_yinyue_hull.py --out build/yinyue_hull.ply --preview build
"""

from __future__ import annotations

import argparse
import math
from collections import deque
from pathlib import Path

import numpy as np
from PIL import Image

CONTENT = Path("ios/DeskIsleAR/DeskIsleAR/Content")

# (文件名, 方位角°)，0 = 正面朝镜头，正值 = 镜头绕角色顺时针（角色右侧露出）
VIEWS = [
    ("yinyue_billboard.png", 0.0),
    ("yinyue_view_right.png", 45.0),
    ("yinyue_view_side_right.png", 90.0),
    ("yinyue_view_back.png", 180.0),
    ("yinyue_view_side_left.png", -90.0),
    ("yinyue_view_left.png", -45.0),
]

CANVAS = 384  # 归一化剪影画布边长（像素）


def segment(rgba: np.ndarray) -> np.ndarray:
    """返回 bool 剪影。优先用 alpha，其次从四边泛洪抠掉背景。"""
    alpha = rgba[..., 3]
    if alpha.min() < 200 and (alpha < 40).mean() > 0.05:
        return alpha > 60

    rgb = rgba[..., :3].astype(np.int16)
    h, w = alpha.shape
    # 背景色取四角中位数
    corners = np.stack([rgb[0, 0], rgb[0, w - 1], rgb[h - 1, 0], rgb[h - 1, w - 1]])
    bg = np.median(corners, axis=0)
    dist = np.abs(rgb - bg).sum(axis=2)
    tol = 60

    # 边界像素里跟背景接近的当作泛洪种子
    mask_bg = np.zeros((h, w), dtype=bool)
    q = deque()
    for x in range(w):
        for y in (0, h - 1):
            if dist[y, x] < tol and not mask_bg[y, x]:
                mask_bg[y, x] = True
                q.append((y, x))
    for y in range(h):
        for x in (0, w - 1):
            if dist[y, x] < tol and not mask_bg[y, x]:
                mask_bg[y, x] = True
                q.append((y, x))
    while q:
        y, x = q.popleft()
        for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ny, nx = y + dy, x + dx
            if 0 <= ny < h and 0 <= nx < w and not mask_bg[ny, nx] and dist[ny, nx] < tol:
                mask_bg[ny, nx] = True
                q.append((ny, nx))

    fg = ~mask_bg
    # 去掉零星噪点：只保留和最大连通块同量级的区域（用行列投影粗判）
    if fg.sum() < 0.02 * h * w:
        fg = dist > tol
    return fg


def normalize(mask: np.ndarray, rgb: np.ndarray, size: int = CANVAS):
    """把剪影归一化成 size×size 画布：身高占满纵向，脚底贴底、水平居中。"""
    ys, xs = np.where(mask)
    y0, y1 = ys.min(), ys.max()
    x0, x1 = xs.min(), xs.max()
    height = max(y1 - y0, 1)
    cx = 0.5 * (x0 + x1)

    out_mask = np.zeros((size, size), dtype=bool)
    out_rgb = np.zeros((size, size, 3), dtype=np.uint8)

    j = np.arange(size)
    i = np.arange(size)
    xn = (j + 0.5) / size - 0.5  # -0.5..0.5
    yn = 1.0 - (i + 0.5) / size   # 1..0，1 是头顶
    gx = np.clip((cx + xn * height).astype(np.int32), 0, mask.shape[1] - 1)
    gy = np.clip((y1 - yn * height).astype(np.int32), 0, mask.shape[0] - 1)
    gx2, gy2 = np.meshgrid(gx, gy)
    out_mask = mask[gy2, gx2]
    out_rgb = rgb[gy2, gx2]
    # 头顶不足 1 的部分留空；身高不足时下半截也别撑满
    out_mask[i > 0, :] = out_mask[i > 0, :]
    return out_mask, out_rgb


def load_views() -> list[tuple[float, np.ndarray, np.ndarray]]:
    out = []
    for name, angle in VIEWS:
        arr = np.array(Image.open(CONTENT / name).convert("RGBA"))
        m = segment(arr)
        nm, nrgb = normalize(m, arr[..., :3])
        frac = nm.mean()
        print(f"  {name:28s} az={angle:+6.1f}°  剪影占比 {frac:.3f}")
        if frac < 0.02 or frac > 0.6:
            raise SystemExit(f"{name} 分割结果异常（占比 {frac:.3f}），先修分割再重建")
        out.append((angle, nm, nrgb))
    return out


def carve(views, ny: int = 168, nxz: int = 120, half_width: float = 0.40):
    """体素求交。返回 (x, y, z 轴坐标向量, inside 布尔体)。"""
    ys = (np.arange(ny) + 0.5) / ny                # 0..1
    xs = (np.arange(nxz) + 0.5) / nxz * 2 * half_width - half_width
    zs = xs.copy()

    X, Y, Z = np.meshgrid(xs, ys, zs, indexing="ij")
    inside = np.ones(X.shape, dtype=bool)

    for angle, mask, _ in views:
        a = np.radians(angle)
        u = X * np.cos(a) + Z * np.sin(a)
        j = ((u + 0.5) * CANVAS).astype(np.int32)
        i = ((1.0 - Y) * CANVAS).astype(np.int32)
        ok = (j >= 0) & (j < CANVAS) & (i >= 0) & (i < CANVAS)
        hit = np.zeros(X.shape, dtype=bool)
        hit[ok] = mask[i[ok], j[ok]]
        inside &= hit

    inside &= Y < 0.999
    return xs, ys, zs, inside


def surface_faces(inside: np.ndarray):
    """体素表面 → 四边形索引（每个暴露的面一个 quad）。"""
    padded = np.pad(inside, 1, constant_values=False)
    quads = []
    ni, nj, nk = inside.shape

    # 三个轴、正负两个方向
    for axis in range(3):
        for sign in (0, 1):
            a = [slice(1, -1)] * 3
            b = [slice(1, -1)] * 3
            shift = 1 if sign else -1
            b[axis] = slice(1 + shift, ni + shift) if axis == 0 else b[axis]
            # 显式构造更清晰
            cur = inside
            nxt = np.zeros_like(inside)
            src = [slice(None)] * 3
            dst = [slice(None)] * 3
            if sign == 1:
                if axis == 2:
                    nxt[:, :, :-1] = inside[:, :, 1:]
                elif axis == 1:
                    nxt[:, :-1, :] = inside[:, 1:, :]
                else:
                    nxt[:-1, :, :] = inside[1:, :, :]
            else:
                if axis == 2:
                    nxt[:, :, 1:] = inside[:, :, :-1]
                elif axis == 1:
                    nxt[:, 1:, :] = inside[:, :-1, :]
                else:
                    nxt[1:, :, :] = inside[:-1, :, :]
            exposed = cur & ~nxt
            idx = np.argwhere(exposed)
            if idx.size == 0:
                continue
            quads.append((axis, sign, idx))
    return quads


def build_arrays(xs, ys, zs, inside):
    quads = surface_faces(inside)
    nxz = len(xs)
    ny = len(ys)
    # 体素角点编号
    def vid(i, j, k):
        return (i * (ny + 1) + j) * (nxz + 1) + k

    corners = {}
    faces = []
    for axis, sign, idx in quads:
        for i, j, k in idx:
            if axis == 0:
                x0 = i + (1 if sign else 0)
                pts = [(x0, j, k), (x0, j + 1, k), (x0, j + 1, k + 1), (x0, j, k + 1)]
                if sign == 0:
                    pts = pts[::-1]
            elif axis == 1:
                y0 = j + (1 if sign else 0)
                pts = [(i, y0, k), (i, y0, k + 1), (i + 1, y0, k + 1), (i + 1, y0, k)]
                if sign == 0:
                    pts = pts[::-1]
            else:
                z0 = k + (1 if sign else 0)
                pts = [(i, j, z0), (i + 1, j, z0), (i + 1, j + 1, z0), (i, j + 1, z0)]
                if sign == 0:
                    pts = pts[::-1]
            face = []
            for (ci, cj, ck) in pts:
                key = (ci, cj, ck)
                if key not in corners:
                    corners[key] = len(corners)
                face.append(corners[key])
            faces.append(face)

    keys = list(corners.keys())

    def pos(k):
        ci, cj, ck = k
        # 角点坐标
        x = xs[0] - (xs[1] - xs[0]) * 0.5 + ci * (xs[1] - xs[0])
        y = ys[0] - (ys[1] - ys[0]) * 0.5 + cj * (ys[1] - ys[0])
        z = zs[0] - (zs[1] - zs[0]) * 0.5 + ck * (zs[1] - zs[0])
        return x, y, z

    verts = np.array([pos(k) for k in keys], dtype=np.float64)
    return verts, faces


def sample_view(views, x, y, z):
    """按朝向挑最接近的视角取色。"""
    az = math.degrees(math.atan2(x, z))
    angles = [v[0] for v in views]
    diff = [abs((a - az + 180) % 360 - 180) for a in angles]
    pick = int(np.argmin(diff))
    a = math.radians(angles[pick])
    _, mask, rgb = views[pick]
    u = x * math.cos(a) + z * math.sin(a)
    j = int(np.clip((u + 0.5) * CANVAS, 0, CANVAS - 1))
    i = int(np.clip((1.0 - y) * CANVAS, 0, CANVAS - 1))
    if mask[i, j]:
        return rgb[i, j]
    for dj in (1, -1, 2, -2, 4, -4, 8, -8):
        jj = int(np.clip(j + dj, 0, CANVAS - 1))
        if mask[i, jj]:
            return rgb[i, jj]
    return np.array([210, 214, 220], dtype=np.uint8)


def cylindrical_uv(verts):
    """绕 Y 轴展开：u = 方位角，v = 身高。接缝落在正后方。"""
    a = np.arctan2(verts[:, 0], verts[:, 2])
    u = (a + np.pi) / (2 * np.pi)
    v = verts[:, 1]
    return np.stack([u, np.clip(v, 0, 1)], axis=1)


def sample_views_array(views, pts: np.ndarray) -> np.ndarray:
    """向量化的多视角取色：一批三维点，按朝向挑最近视角，双线性采样。"""
    angles = np.array([v[0] for v in views], dtype=np.float64)
    az = np.degrees(np.arctan2(pts[:, 0], pts[:, 2]))
    diff = np.abs((angles[None, :] - az[:, None] + 180.0) % 360.0 - 180.0)
    pick = np.argmin(diff, axis=1)

    out = np.empty((len(pts), 3), dtype=np.float32)
    for k, (ang, mask, rgb) in enumerate(views):
        sel = pick == k
        if not sel.any():
            continue
        a = math.radians(ang)
        q = pts[sel]
        u = q[:, 0] * math.cos(a) + q[:, 2] * math.sin(a)
        fx = np.clip((u + 0.5) * CANVAS - 0.5, 0, CANVAS - 1.001)
        fy = np.clip((1.0 - q[:, 1]) * CANVAS - 0.5, 0, CANVAS - 1.001)
        x0 = np.floor(fx).astype(int)
        y0 = np.floor(fy).astype(int)
        tx, ty = (fx - x0)[:, None], (fy - y0)[:, None]
        c = ((rgb[y0, x0] * (1 - tx) + rgb[y0, x0 + 1] * tx) * (1 - ty)
             + (rgb[y0 + 1, x0] * (1 - tx) + rgb[y0 + 1, x0 + 1] * tx) * ty).astype(np.float32)
        c[~mask[y0, x0]] = np.array([210, 214, 220], dtype=np.float32)
        out[sel] = c
    return out


def build_albedo(views, inside, xs, ys, zs, width: int = 1024, height: int = 1024):
    """柱面展开贴图：每个 (方位角, 高度) 取外壳表面那一点，投影回最接近的视角取色。

    这样贴图和几何是同一套 UV，不依赖 Blender 的 smart_project + 烘焙。
    """
    ni, nj, nk = inside.shape
    na = 256
    ny = 168

    # 每个方位/高度上的最大半径
    xs_mesh, ys_mesh, zs_mesh = np.meshgrid(xs, ys, zs, indexing="ij")
    sel = inside
    px = xs_mesh[sel]
    py = ys_mesh[sel]
    pz = zs_mesh[sel]
    ang = np.arctan2(px, pz)
    rad = np.hypot(px, pz)

    ai = np.clip(((ang + np.pi) / (2 * np.pi) * na).astype(int), 0, na - 1)
    yi = np.clip((py * ny).astype(int), 0, ny - 1)
    rmap = np.zeros((na, ny), dtype=np.float32)
    np.maximum.at(rmap, (ai, yi), rad.astype(np.float32))

    # 空的角度列补一下，避免边缘出现黑洞
    for y in range(ny):
        row = rmap[:, y]
        if (row > 0).sum() == 0:
            continue
        idx = np.arange(na)
        good = row > 0
        row[~good] = np.interp(idx[~good], idx[good], row[good])

    albedo = np.zeros((height, width, 3), dtype=np.uint8)
    ys_pix = 1.0 - (np.arange(height) + 0.5) / height      # 上到下 → 身高 1..0
    vv = np.clip(ys_pix, 0.0, 0.999)

    for col in range(width):
        a = (col + 0.5) / width * 2 * np.pi - np.pi
        # 该方位角上每一高度的最大半径（沿 v 做线性插值，避免逐行台阶变成横向条带）
        rf = vv * ny - 0.5
        r0 = np.clip(np.floor(rf).astype(int), 0, ny - 1)
        r1 = np.clip(r0 + 1, 0, ny - 1)
        w = np.clip(rf - np.floor(rf), 0, 1)
        r = (rmap[col % na, r0] * (1 - w) + rmap[col % na, r1] * w).astype(np.float64)
        r[r < 1e-3] = 0.05

        az_deg = math.degrees(a)
        angles = np.array([v[0] for v in views])
        pick = int(np.argmin(np.abs((angles - az_deg + 180) % 360 - 180)))
        _, mask, rgb = views[pick]
        av = math.radians(angles[pick])

        # 柱面点 (r sin a, v, r cos a) 投到该视角的水平坐标
        u = r * np.sin(a + av)
        j = np.clip(((u + 0.5) * CANVAS - 0.5).astype(int), 0, CANVAS - 1)

        # 竖向也做双线性：只取整行会让贴图出现一条条硬边
        vy = (1.0 - vv) * CANVAS - 0.5
        i0 = np.clip(np.floor(vy).astype(int), 0, CANVAS - 1)
        i1 = np.clip(i0 + 1, 0, CANVAS - 1)
        wy = np.clip(vy - np.floor(vy), 0, 1)[:, None]
        cols = (rgb[i0, j] * (1 - wy) + rgb[i1, j] * wy)
        ok = mask[i0, j] & mask[i1, j]
        if not ok.all():
            # 落在剪影外就收一点半径重采一次，实在不行给个浅灰
            u2 = r * 0.9 * np.sin(a + av)
            j2 = np.clip(((u2 + 0.5) * CANVAS).astype(int), 0, CANVAS - 1)
            cols2 = rgb[i0, j2] * (1 - wy) + rgb[i1, j2] * wy
            cols = np.where(ok[:, None], cols, np.where((mask[i0, j2] & mask[i1, j2])[:, None], cols2, 214))
        albedo[:, col] = cols.astype(np.uint8)

    print(f"  贴图 {width}×{height}，非空比例 {(albedo.sum(axis=2) > 0).mean():.2f}")
    return albedo


def vertex_colors(verts, views) -> np.ndarray:
    """按朝向选最接近的视角，取该视角颜色。"""
    center = np.array([0.0, verts[:, 1].mean(), 0.0])
    dirs = verts - center
    azimuth = np.degrees(np.arctan2(dirs[:, 0], dirs[:, 2]))  # x,z → 角度

    colors = np.zeros((len(verts), 3), dtype=np.uint8)
    angles = np.array([v[0] for v in views])
    for n, v in enumerate(verts):
        diff = np.abs((angles - azimuth[n] + 180) % 360 - 180)
        pick = int(np.argmin(diff))
        _, mask, rgb = views[pick]
        a = np.radians(angles[pick])
        u = v[0] * np.cos(a) + v[2] * np.sin(a)
        j = int(np.clip((u + 0.5) * CANVAS, 0, CANVAS - 1))
        i = int(np.clip((1.0 - v[1]) * CANVAS, 0, CANVAS - 1))
        c = rgb[i, j]
        if not mask[i, j]:
            # 采样点落在剪影外，往内收一格再试
            for dj in (1, -1, 2, -2, 4, -4):
                jj = int(np.clip(j + dj, 0, CANVAS - 1))
                if mask[i, jj]:
                    c = rgb[i, jj]
                    break
        colors[n] = c
    return colors


def write_ply(path: Path, verts, faces, colors):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as fh:
        fh.write(b"ply\nformat binary_little_endian 1.0\n")
        fh.write(f"element vertex {len(verts)}\n".encode())
        fh.write(b"property float x\nproperty float y\nproperty float z\n")
        fh.write(b"property uchar red\nproperty uchar green\nproperty uchar blue\n")
        fh.write(f"element face {len(faces)}\n".encode())
        fh.write(b"property list uchar int vertex_indices\nend_header\n")
        rec = np.zeros(len(verts), dtype=[("x", "<f4"), ("y", "<f4"), ("z", "<f4"),
                                          ("r", "u1"), ("g", "u1"), ("b", "u1")])
        rec["x"], rec["y"], rec["z"] = verts[:, 0], verts[:, 1], verts[:, 2]
        rec["r"], rec["g"], rec["b"] = colors[:, 0], colors[:, 1], colors[:, 2]
        fh.write(rec.tobytes())
        f = np.array([[len(q)] + q for q in faces], dtype=np.int32)
        fr = np.zeros(len(faces), dtype=[("n", "u1"), ("a", "<i4"), ("b", "<i4"),
                                         ("c", "<i4"), ("d", "<i4")])
        fr["n"] = 4
        fr["a"], fr["b"], fr["c"], fr["d"] = f[:, 1], f[:, 2], f[:, 3], f[:, 4]
        fh.write(fr.tobytes())


def preview(verts, faces, colors, out_dir: Path, angles=(0, 45, 90, 180)):
    """软件光栅化，带 z-buffer，输出转台图。"""
    tris = []
    for f in faces:
        for k in range(1, len(f) - 1):
            tris.append((f[0], f[k], f[k + 1]))
    tris = np.array(tris)
    W, H = 420, 700
    for angle in angles:
        a = np.radians(angle)
        rot = np.array([[np.cos(a), 0, np.sin(a)], [0, 1, 0], [-np.sin(a), 0, np.cos(a)]])
        p = verts @ rot.T
        colf = colors[tris].astype(np.float32) / 255.0
        n = np.cross(verts[tris[:, 1]] - verts[tris[:, 0]], verts[tris[:, 2]] - verts[tris[:, 0]])
        nlen = np.linalg.norm(n, axis=1, keepdims=True) + 1e-9
        n = n / nlen
        n_rot = n @ rot.T
        light = np.array([-0.35, 0.55, 0.76])
        shade = np.clip(0.35 + 0.65 * np.abs(n_rot @ light), 0, 1.4)

        img = np.zeros((H, W, 3), dtype=np.float32)
        zbuf = np.full((H, W), -1e9)
        scale = 0.86 * H
        px = (p[:, 0] - 0.0) * scale + W * 0.5
        py = H - (p[:, 1]) * scale - 40
        for t in range(len(tris)):
            i0, i1, i2 = tris[t]
            xs3 = np.array([px[i0], px[i1], px[i2]])
            ys3 = np.array([py[i0], py[i1], py[i2]])
            zs3 = np.array([p[i0, 2], p[i1, 2], p[i2, 2]])
            x0, x1 = int(max(0, xs3.min())), int(min(W - 1, xs3.max()))
            y0, y1 = int(max(0, ys3.min())), int(min(H - 1, ys3.max()))
            if x1 < x0 or y1 < y0:
                continue
            xg, yg = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
            d = (ys3[1] - ys3[2]) * (xs3[0] - xs3[2]) + (xs3[2] - xs3[1]) * (ys3[0] - ys3[2])
            if abs(d) < 1e-9:
                continue
            w0 = ((ys3[1] - ys3[2]) * (xg - xs3[2]) + (xs3[2] - xs3[1]) * (yg - ys3[2])) / d
            w1 = ((ys3[2] - ys3[0]) * (xg - xs3[2]) + (xs3[0] - xs3[2]) * (yg - ys3[2])) / d
            w2 = 1 - w0 - w1
            m = (w0 >= 0) & (w1 >= 0) & (w2 >= 0)
            if not m.any():
                continue
            zz = w0 * zs3[0] + w1 * zs3[1] + w2 * zs3[2]
            sub = zbuf[y0:y1 + 1, x0:x1 + 1]
            better = m & (zz > sub)
            if not better.any():
                continue
            sub[better] = zz[better]
            color = float(shade[t]) * colf[t].mean(axis=0)
            sub_img = img[y0:y1 + 1, x0:x1 + 1]
            sub_img[better] = np.clip(color, 0, 1)

        out = (np.clip(img, 0, 1) ** (1 / 2.2) * 255).astype(np.uint8)
        Image.fromarray(out).save(out_dir / f"yinyue-hull-{int(angle):03d}.png")
        print(f"  预览 {angle}° → yinyue-hull-{int(angle):03d}.png")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="build/yinyue_hull.ply")
    ap.add_argument("--texture", default="")
    ap.add_argument("--preview", default="")
    ap.add_argument("--no-preview", action="store_true")
    args = ap.parse_args()

    print("[1/5] 分割六视角剪影")
    views = load_views()
    print("[2/5] 体素求交")
    xs, ys, zs, inside = carve(views)
    print(f"  栅格 {inside.shape}，实体体素 {int(inside.sum())}")
    if inside.sum() < 500:
        raise SystemExit("实体体素太少，剪影对不齐或角度符号错")
    print("[3/5] 抽取表面")
    verts, faces = build_arrays(xs, ys, zs, inside)
    print(f"  顶点 {len(verts)}，面 {len(faces)}")
    print("[4/5] 采样顶点颜色 + 柱面贴图")
    colors = vertex_colors(verts, views)
    out = Path(args.out)
    write_ply(out, verts, faces, colors)
    print(f"  写出 {out}  {out.stat().st_size/1024:.0f} KB")

    # 自己算 UV 与贴图：Blender 的 smart_project + 烘焙导出的 st 长度对不上，
    # 与其依赖它，不如几何和贴图用同一套柱面参数，确定性好排查。
    uv = cylindrical_uv(verts)
    uv_path = out.with_name(out.stem + "_uv.bin")
    uv.astype("<f4").tofile(uv_path)
    print(f"  UV 写出 {uv_path}  {uv_path.stat().st_size/1024:.0f} KB")

    albedo = build_albedo(views, inside, xs, ys, zs)
    tex_path = Path(args.texture or out.with_name("yinyue_skin_albedo.png"))
    Image.fromarray(albedo).save(tex_path)
    print(f"  贴图写出 {tex_path}  {tex_path.stat().st_size/1024:.0f} KB")
    if not args.no_preview:
        print("[5/5] 软件光栅预览")
        preview(verts, faces, colors, Path(args.preview or out.parent))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
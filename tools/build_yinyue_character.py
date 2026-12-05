"""按立绘正向生成银月的角色网格（人形 + 长裙 + 长发 + 披帛）。

为什么不再用体素求交：剪影只能回答"在不在里面"，回答不了"这一片是袖子还是裙裾"，
所以外壳必然是一坨、投影上色必然错位。这里改成参数化建模——
每个部件都是有向的曲面（躯干用椭圆截面放样，裙摆用带波浪的放样，头发用壳片），
比例直接按立绘画像定，配上展开 UV 与投影烘焙，才是"图片贴到骨架上"该有的样子。

输出 PLY（Y-up、身高 1、脚底 y=0、正面朝 -z），接口和 yinyue_hull.ply 一致。
用法: python tools/build_yinyue_character.py [--out build/yinyue_character.ply]
"""

from __future__ import annotations

import argparse
import math
from pathlib import Path

import numpy as np

# 关键高度（占身高比例），取自立绘正面的比例关系
Y_TOP = 1.000
Y_HEAD_C = 0.930
Y_CHIN = 0.878
Y_NECK = 0.855
Y_SHOULDER = 0.812
Y_BUST = 0.760
Y_WAIST = 0.622
Y_HIP = 0.556
Y_KNEE = 0.285
Y_ANKLE = 0.040

verts: list[np.ndarray] = []
faces: list[list[int]] = []
_VERT_BASE = 0


def add_grid(points: np.ndarray, close_u: bool = True, close_v: bool = False) -> None:
    """把 (nu, nv, 3) 的网格点接到全局面表里。"""
    global _VERT_BASE
    nu, nv, _ = points.shape
    base = _VERT_BASE
    _VERT_BASE += nu * nv
    verts.append(points.reshape(-1, 3))
    for i in range(nu - 1 + (1 if close_u else 0)):
        i2 = (i + 1) % nu
        for j in range(nv - 1 + (1 if close_v else 0)):
            j2 = (j + 1) % nv
            a = base + i * nv + j
            b = base + i2 * nv + j
            c = base + i2 * nv + j2
            d = base + i * nv + j2
            faces.append([a, b, c, d])


def ellipse_profile(y0, y1, rx0, rz0, rx1, rz1, cx=0.0, cz=0.0,
                    nu: int = 40, nv: int = 14, power: float = 2.0) -> np.ndarray:
    """两端椭圆截面之间放样，得到躯干/裙摆这类回转体。"""
    out = np.zeros((nu, nv, 3))
    for i in range(nu):
        t = i / (nu - 1)
        y = y0 + (y1 - y0) * t
        rx = rx0 + (rx1 - rx0) * t
        rz = rz0 + (rz1 - rz0) * t
        for j in range(nv):
            a = 2 * math.pi * j / nv
            ca, sa = math.cos(a), math.sin(a)
            # superellipse，让裙摆截面更方一点，避免纯圆筒感
            sx = math.copysign(abs(ca) ** (2 / power), ca)
            sz = math.copysign(abs(sa) ** (2 / power), sa)
            out[i, j] = (cx + rx * sx, y, cz + rz * sz)
    return out


def tube(path: list[tuple[float, float, float]], radii: list[float],
         nu: int = 14, nv: int = 10) -> np.ndarray:
    """沿折线扫出圆管，用于手臂和腿。"""
    path = np.array(path, dtype=float)
    out = np.zeros((nu, nv, 3))
    for i in range(nu):
        t = i / (nu - 1)
        s = t * (len(path) - 1)
        k = min(int(s), len(path) - 2)
        f = s - k
        p = path[k] * (1 - f) + path[k + 1] * f
        r = radii[k] * (1 - f) + radii[k + 1] * f
        d = path[k + 1] - path[k]
        d /= np.linalg.norm(d) + 1e-9
        up = np.array([0.0, 1.0, 0.0]) if abs(d[1]) < 0.9 else np.array([1.0, 0.0, 0.0])
        e1 = np.cross(d, up)
        e1 /= np.linalg.norm(e1) + 1e-9
        e2 = np.cross(d, e1)
        for j in range(nv):
            a = 2 * math.pi * j / nv
            out[i, j] = p + r * (math.cos(a) * e1 + math.sin(a) * e2)
    return out


def ellipsoid(cy, cz, rx, ry, rz, nu: int = 26, nv: int = 22) -> np.ndarray:
    out = np.zeros((nu, nv, 3))
    for i in range(nu):
        phi = math.pi * i / (nu - 1)
        for j in range(nv):
            th = 2 * math.pi * j / nv
            out[i, j] = (rx * math.sin(phi) * math.cos(th),
                         cy + ry * math.cos(phi),
                         cz + rz * math.sin(phi) * math.sin(th))
    return out


def draft(cy0, cy1, r_top, r_bottom, cz=0.0, nu: int = 22, nv: int = 18,
          wave: float = 0.0, lobes: int = 6) -> np.ndarray:
    """一片下垂的布（头发、披帛、袖子）：上窄下宽，边缘带波浪。"""
    out = np.zeros((nu, nv, 3))
    for i in range(nu):
        t = i / (nu - 1)
        y = cy0 + (cy1 - cy0) * t
        for j in range(nv):
            th = 2 * math.pi * j / nv
            r = r_top + (r_bottom - r_top) * t
            r *= 1.0 + wave * math.sin(lobes * th) * t
            out[i, j] = (r * math.cos(th) * 1.0, y, cz + r * math.sin(th) * 0.75)
    return out


def build() -> None:
    # 躯干
    add_grid(ellipse_profile(Y_HIP - 0.01, Y_BUST + 0.005, 0.072, 0.050, 0.086, 0.055,
                             nu=30, nv=16))
    add_grid(ellipse_profile(Y_BUST, Y_SHOULDER, 0.086, 0.055, 0.092, 0.048,
                             nu=20, nv=16))

    # 颈部 + 头 + 头发外壳
    add_grid(tube([(0, Y_SHOULDER - 0.005, 0), (0, Y_CHIN, 0)], [0.030, 0.026],
                  nu=8, nv=12))
    add_grid(ellipsoid(Y_HEAD_C, -0.004, 0.050, 0.064, 0.055))
    # 头发的壳（比头略大一圈的椭球，后面再挂一片及腰长发）
    add_grid(ellipsoid(Y_HEAD_C + 0.006, 0.004, 0.057, 0.070, 0.061,
                       nu=24, nv=20))
    # 及腰长发（背面的一片）
    add_grid(draft(Y_CHIN - 0.02, Y_WAIST - 0.02, 0.062, 0.085, cz=0.012,
                   nu=18, nv=16, wave=0.06, lobes=5))

    # 手臂
    for s in (1, -1):
        add_grid(tube([(s * 0.082, Y_SHOULDER - 0.004, 0.0),
                       (s * 0.104, Y_BUST - 0.045, 0.006),
                       (s * 0.112, Y_WAIST - 0.010, 0.010),
                       (s * 0.114, Y_WAIST - 0.075, 0.012)],
                      [0.028, 0.023, 0.020, 0.017], nu=12, nv=12))

    # 长裙：腰到地面，带超椭圆截面和波浪裙摆
    skirt = ellipse_profile(Y_WAIST, 0.012, 0.062, 0.045, 0.155, 0.120,
                            nu=40, nv=36, power=2.6)
    # 裙摆波浪
    for i in range(skirt.shape[0]):
        t = i / (skirt.shape[0] - 1)
        for j in range(skirt.shape[1]):
            a = 2 * math.pi * j / (skirt.shape[1] - 1)
            skirt[i, j, 0] *= 1.0 + 0.05 * math.sin(6 * a) * t ** 2
            skirt[i, j, 2] *= 1.0 + 0.05 * math.cos(6 * a) * t ** 2
            skirt[i, j, 1] += 0.010 * math.sin(6 * a) * t ** 3
    add_grid(skirt)

    # 披帛 / 水袖：先留空，等第一版比例确认后再加两片侧袖
    _ = (Y_SHOULDER, Y_KNEE)


def orient_faces(allv: np.ndarray, flat: list[list[int]]) -> list[list[int]]:
    """把每个连通块的面朝向统一，并整块翻成朝外。

    生成器里各个部件是独立网格，绕序并不一致；不修的话法线一半朝里，
    RealityKit 里就会出现一片亮一片暗的花斑。
    """
    from collections import defaultdict, deque

    edge_map: dict[tuple[int, int], list[tuple[int, bool]]] = defaultdict(list)
    for fi, f in enumerate(flat):
        k = len(f)
        for i in range(k):
            a, b = f[i], f[(i + 1) % k]
            edge_map[(min(a, b), max(a, b))].append((fi, a < b))

    flip = np.zeros(len(flat), dtype=bool)
    comp = np.full(len(flat), -1, dtype=np.int32)
    seen = np.zeros(len(flat), dtype=bool)
    cid = 0
    for start in range(len(flat)):
        if seen[start]:
            continue
        seen[start] = True
        comp[start] = cid
        q = deque([start])
        while q:
            f0 = q.popleft()
            f = flat[f0]
            for i in range(len(f)):
                a, b = f[i], f[(i + 1) % len(f)]
                d0 = (a < b) != bool(flip[f0])
                for f1, d1 in edge_map[(min(a, b), max(a, b))]:
                    if f1 == f0 or seen[f1]:
                        continue
                    seen[f1] = True
                    comp[f1] = cid
                    flip[f1] = (d1 == d0)
                    q.append(f1)
        cid += 1

    for c in range(cid):
        idxs = np.where(comp == c)[0]
        vs = np.unique(np.concatenate([flat[i] for i in idxs]))
        cen = allv[vs].mean(axis=0)
        score = 0.0
        for i in idxs:
            f = flat[i]
            p = allv[np.array(f)] if not flip[i] else allv[np.array(f[::-1])]
            n = np.cross(p[1] - p[0], p[2] - p[0])
            score += float(n @ (p.mean(axis=0) - cen))
        if score < 0:
            flip[idxs] = ~flip[idxs]

    out = []
    for i, f in enumerate(flat):
        out.append(list(f[::-1]) if flip[i] else list(f))
    print(f"  orient_faces：{cid} 个连通块，翻转 {int(flip.sum())}/{len(flat)} 个面")
    return out


def recenter_and_export(out: Path) -> None:
    allv = np.concatenate(verts)
    allv[:, 1] -= allv[:, 1].min()
    scale = 1.0 / allv[:, 1].max()
    allv *= scale
    allv[:, 0] -= 0.5 * (allv[:, 0].min() + allv[:, 0].max())
    allv[:, 2] -= 0.5 * (allv[:, 2].min() + allv[:, 2].max())

    flat_faces = orient_faces(allv, faces)

    colors = np.full((len(allv), 3), 200, dtype=np.uint8)
    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open("wb") as fh:
        fh.write(b"ply\nformat binary_little_endian 1.0\n")
        fh.write(f"element vertex {len(allv)}\n".encode())
        fh.write(b"property float x\nproperty float y\nproperty float z\n")
        fh.write(b"property uchar red\nproperty uchar green\nproperty uchar blue\n")
        fh.write(f"element face {len(flat_faces)}\n".encode())
        fh.write(b"property list uchar int vertex_indices\nend_header\n")
        rec = np.zeros(len(allv), dtype=[("x", "<f4"), ("y", "<f4"), ("z", "<f4"),
                                         ("r", "u1"), ("g", "u1"), ("b", "u1")])
        rec["x"], rec["y"], rec["z"] = allv[:, 0], allv[:, 1], allv[:, 2]
        rec["r"], rec["g"], rec["b"] = colors[:, 0], colors[:, 1], colors[:, 2]
        fh.write(rec.tobytes())
        quads = [f for f in flat_faces if len(f) == 4]
        arr = np.zeros(len(quads), dtype=[("n", "u1"), ("a", "<i4"), ("b", "<i4"),
                                          ("c", "<i4"), ("d", "<i4")])
        arr["n"] = 4
        for i, f in enumerate(quads):
            arr["a"][i], arr["b"][i], arr["c"][i], arr["d"][i] = f
        fh.write(arr.tobytes())
    print(f"写出 {out}：顶点 {len(allv)}，四边形 {len(quads)}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="build/yinyue_character.ply")
    args = ap.parse_args()
    build()
    recenter_and_export(Path(args.out))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
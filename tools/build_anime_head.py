"""给银月换"参数化卡通头"：脸从立绘取（正面平面投影），头发/狼耳做成真几何。

B 方案（头身分离）：
  1. Meshy 身体在颈口以上切掉，保留礼服与高领；
  2. 程序化造头：颅骨椭球（下颌收窄）+ 脖子柱 + 立绘正脸贴图；
  3. 头发不是贴纸，是有厚度的发片（刘海、鬓发、后发帘）+ 发帽，狼耳是锥体；
  4. 并进同一张图集：身体占图上半（3072 原图不缩放），头部占图最下 1024 条带；
  5. 输出 GLB，交给 skin_mesh_usdz.py 蒙皮成 USDZ。

用法：
  python tools/build_anime_head.py --atlas-out build/meshy6/yinyue-atlas.png
"""

from __future__ import annotations

import argparse
import math
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter

H = 1.72
CUT = 1.412
ATLAS = 4096
BODY_BAND = 0.75

HEAD_CY = 1.580
RX, RY, RZ = 0.0685, 0.126, 0.086
FACE_W = 0.102
FACE_TOP, FACE_BOTTOM = 1.646, 1.470

R_FACE = (0, 3072, 737, 4096)
R_HAIR = (1100, 3072, 2100, 4096)
R_SKIN = (2150, 3072, 2200, 3122)
R_EAR = (2250, 3072, 2400, 3200)
R_CLOTH = (2450, 3072, 2650, 3272)
R_LID = (2700, 3072, 2900, 3272)   # 眼皮片专用块：蒙皮脚本靠这块 UV 认出眼皮


def smoothstep(e0, e1, x):
    t = np.clip((x - e0) / (e1 - e0), 0.0, 1.0)
    return t * t * (3 - 2 * t)


def rect_uv(u, v, rect):
    """u,v ∈ [0,1]（v 向下）→ 图集 uv（glTF：v 向上）"""
    x0, y0, x1, y1 = rect
    return (x0 + u * (x1 - x0)) / ATLAS, 1.0 - (y0 + v * (y1 - y0)) / ATLAS


def head_radius(y):
    """给定高度处的头半径系数（下颌收窄）。"""
    yy = (y - HEAD_CY) / RY
    return 1.0 - 0.50 * float(smoothstep(0.05, 1.0, -yy))


# ---------------------------------------------------------------- 头骨


def build_skull(nu=80, nv=60):
    V, UV = [], []
    for j in range(nv + 1):
        phi = math.pi * j / nv
        for i in range(nu):
            th = 2 * math.pi * i / nu
            p = np.array([math.sin(phi) * math.cos(th),
                          math.cos(phi),
                          math.sin(phi) * math.sin(th)])
            yy = p[1]
            taper = 1.0 - 0.50 * smoothstep(0.05, 1.0, -yy)
            top = smoothstep(0.72, 1.0, yy)
            x = p[0] * RX * taper * (1 - 0.10 * top)
            z = p[2] * RZ * taper * (1 - 0.10 * top)
            y = HEAD_CY + yy * RY
            if p[2] < 0:
                z *= 0.95
            if yy < -0.5:
                z += 0.008 * smoothstep(-0.5, -1.0, yy)
            V.append((x, y, z))
            if (p[2] > 0.15) and abs(x) < RX * 0.98:
                u = 0.5 + x / FACE_W
                v = (FACE_TOP - y) / (FACE_TOP - FACE_BOTTOM)
                UV.append(rect_uv(np.clip(u, 0, 1), np.clip(v, 0, 1), R_FACE))
            else:
                UV.append(rect_uv(0.5, 0.5, R_SKIN))
    F = []
    for j in range(nv):
        for i in range(nu):
            a = j * nu + i
            b = j * nu + (i + 1) % nu
            c = (j + 1) * nu + i
            d = (j + 1) * nu + (i + 1) % nu
            F += [(a, c, b), (b, c, d)]
    return np.array(V), np.array(F, dtype=np.int64), np.array(UV)


def build_neck(seg=32, rows=6):
    V, UV, F = [], [], []
    y0, y1 = CUT - 0.004, HEAD_CY - RY * 0.62
    r0, r1 = 0.031, 0.027
    for j in range(rows + 1):
        t = j / rows
        y = y0 + (y1 - y0) * t
        r = r0 + (r1 - r0) * t
        for i in range(seg):
            a = 2 * math.pi * i / seg
            V.append((math.sin(a) * r, y, math.cos(a) * r - 0.006))
            UV.append(rect_uv(0.5, 0.5, R_SKIN))
    for j in range(rows):
        for i in range(seg):
            a = j * seg + i
            b = j * seg + (i + 1) % seg
            c = (j + 1) * seg + i
            d = (j + 1) * seg + (i + 1) % seg
            F += [(a, b, c), (b, d, c)]
    return np.array(V), np.array(F, dtype=np.int64), np.array(UV)


def build_collar(seg=48, rows=6):
    """高领带：盖住身体切口，顺便当立绘里的白色立领。"""
    V, UV, F = [], [], []
    y0, y1 = 1.392, 1.456
    r0, r1 = 0.062, 0.040
    for j in range(rows + 1):
        t = j / rows
        y = y0 + (y1 - y0) * t
        r = r0 + (r1 - r0) * (t ** 0.7)
        r *= 1.0 + 0.05 * math.sin(t * math.pi)
        for i in range(seg):
            a = 2 * math.pi * i / seg
            V.append((math.sin(a) * r, y, math.cos(a) * r * 0.92 - 0.004))
            UV.append(rect_uv(i / seg * 2 % 1.0, t, R_CLOTH))
    for j in range(rows):
        for i in range(seg):
            a = j * seg + i
            b = j * seg + (i + 1) % seg
            c = (j + 1) * seg + i
            d = (j + 1) * seg + (i + 1) % seg
            F += [(a, b, c), (b, d, c)]
    return np.array(V), np.array(F, dtype=np.int64), np.array(UV)


def build_cap(seg=48):
    V, UV, F = [], [], []
    r = 0.105
    V.append((0.0, CUT, -0.004))
    UV.append(rect_uv(0.5, 0.5, R_SKIN))
    for i in range(seg):
        a = 2 * math.pi * i / seg
        V.append((math.sin(a) * r, CUT, math.cos(a) * r - 0.004))
        UV.append(rect_uv(0.5, 0.5, R_SKIN))
    for i in range(seg):
        F.append((0, 1 + i, 1 + (i + 1) % seg))
    return np.array(V), np.array(F, dtype=np.int64), np.array(UV)


# ---------------------------------------------------------------- 发片


def slab(points, widths, normal, thick=0.007):
    """沿中心线生成有厚度的发片；normal 决定"宽度"铺在哪个方向。"""
    P = np.asarray(points, dtype=np.float64)
    n = len(P)
    W = np.asarray(widths, dtype=np.float64)
    N = np.asarray(normal, dtype=np.float64)
    if N.ndim == 1:
        N = np.tile(N, (n, 1))
    N = N / np.maximum(np.linalg.norm(N, axis=1, keepdims=True), 1e-9)
    tang = np.gradient(P, axis=0)
    tang /= np.maximum(np.linalg.norm(tang, axis=1, keepdims=True), 1e-9)
    side = np.cross(tang, N)
    side /= np.maximum(np.linalg.norm(side, axis=1, keepdims=True), 1e-9)

    V, UV, F = [], [], []
    for k in range(n):
        for s, u in ((-1, 0.0), (1, 1.0)):
            V.append(tuple(P[k] + side[k] * s * W[k] * 0.5 + N[k] * thick * 0.5))
            UV.append(rect_uv(u, k / (n - 1), R_HAIR))
    base = len(V)
    for k in range(n):
        for s, u in ((-1, 0.0), (1, 1.0)):
            V.append(tuple(P[k] + side[k] * s * W[k] * 0.5 - N[k] * thick * 0.5))
            UV.append(rect_uv(u, k / (n - 1), R_HAIR))
    for k in range(n - 1):
        a = 2 * k
        F += [(a, a + 2, a + 1), (a + 1, a + 2, a + 3)]
        b = base + 2 * k
        F += [(b, b + 1, b + 2), (b + 1, b + 3, b + 2)]
        F += [(a, base + a, a + 1), (a + 1, base + a, base + a + 1)]
        F += [(a + 2, a + 3, base + a + 2), (a + 3, base + a + 3, base + a + 2)]
    F += [(0, 1, base), (1, base + 1, base)]
    e = 2 * (n - 1)
    F += [(e, base + e, e + 1), (e + 1, base + e, base + e + 1)]
    return np.array(V), np.array(F, dtype=np.int64), np.array(UV)


def build_hair_cap(nu=72, nv=40):
    """发帽：盖住颅顶与后脑，前面的发际线留在额头上方。"""
    V, F, UV = [], [], []
    idx = {}
    for j in range(nv + 1):
        phi = math.pi * 0.99 * j / nv
        for i in range(nu):
            th = 2 * math.pi * i / nu
            p = np.array([math.sin(phi) * math.cos(th), math.cos(phi),
                          math.sin(phi) * math.sin(th)])
            y = HEAD_CY + p[1] * (RY + 0.010)
            keep = (p[2] < 0.32) or (y > 1.649)
            idx[(j, i)] = len(V) if keep else -1
            if keep:
                x = p[0] * (RX + 0.010)
                z = p[2] * (RZ + 0.010)
                if p[2] < 0:
                    z *= 0.97
                V.append((x, y, z))
                UV.append(rect_uv((th / (2 * math.pi)) * 2.0 % 1.0, j / nv * 0.5, R_HAIR))
    for j in range(nv):
        for i in range(nu):
            a, b = idx[(j, i)], idx[(j, (i + 1) % nu)]
            c, d = idx[(j + 1, i)], idx[(j + 1, (i + 1) % nu)]
            if min(a, b, c, d) < 0:
                continue
            F += [(a, c, b), (b, c, d)]
    return np.array(V), np.array(F, dtype=np.int64), np.array(UV)


def build_bangs():
    """刘海：11 缕贴在额头上，长度交错，中间略长。"""
    parts = []
    N = 9
    for k in range(N):
        t = (k + 0.5) / N * 2 - 1
        ang = t * 1.00
        bot = 1.632 + 0.008 * ((k * 5) % 3) / 2.0 - 0.004 * (1 - abs(t))
        pts, wid = [], []
        m = 6
        for j in range(m):
            s = j / (m - 1)
            y = 1.648 + (bot - 1.648) * s
            rf = head_radius(y)
            rf2 = 1.0 - 0.50 * float(smoothstep(0.05, 1.0, (HEAD_CY - y) / RY))
            r = 0.5 * (RX + RZ) * rf2 * 0.99 + 0.007
            x = math.sin(ang * (1 - 0.10 * s)) * r
            z = math.cos(ang * (1 - 0.10 * s)) * r + 0.006
            pts.append((x, y, z))
            wid.append(0.022 * (1 - s) ** 0.45)
        normal = (math.sin(ang) * 0.45, 0.12, 1.0)
        parts.append(slab(pts, wid, normal, thick=0.008))
    return parts


def build_side_locks():
    """鬓发：从太阳穴垂到胸前，左右各两缕。"""
    parts = []
    for sgn in (-1, 1):
        pts, wid = [], []
        n = 12
        for j in range(n):
            s = j / (n - 1)
            y = 1.638 - 0.30 * s
            x = sgn * (0.058 + 0.030 * s + 0.005 * math.sin(s * 3.0))
            z = 0.026 + 0.014 * s - 0.012 * s * s
            pts.append((x, y, z))
            wid.append(0.032 * (1 - 0.55 * s) + 0.005)
        parts.append(slab(pts, wid, (sgn * 1.0, 0.0, 0.45), thick=0.011))
        pts2, wid2 = [], []
        for j in range(10):
            s = j / 9
            y = 1.626 - 0.26 * s
            x = sgn * (0.070 + 0.018 * s)
            z = -0.014 + 0.026 * s
            pts2.append((x, y, z))
            wid2.append(0.036 * (1 - 0.50 * s))
        parts.append(slab(pts2, wid2, (sgn * 1.0, 0.0, 0.2), thick=0.011))
    return parts


def build_back_hair():
    """后发：一整片带厚度的曲面，底边按列高低起伏，垂到腰。"""
    nu, nv = 30, 18
    top = 1.666
    front, back = [], []
    for j in range(nv + 1):
        v = j / nv
        for i in range(nu + 1):
            u = i / nu * 2 - 1
            a = u * math.radians(80)
            bottom = 1.170 + 0.115 * abs(u) ** 1.4
            y = top + (bottom - top) * v
            r = 0.080 + (0.030 + 0.008 * math.cos(a * 1.5)) * v
            wob = 0.010 * math.sin(u * 5.0 + v * 4.0) * v
            x = math.sin(a) * r * (1 - 0.05 * math.cos(a))
            z = -math.cos(a) * r - 0.008 + wob
            front.append((x, y, z + 0.006))
            back.append((x * 1.02, y, z - 0.010))
    V, UV = [], []
    for p_ in front:
        V.append(p_); UV.append((0.0, 0.0))
    base = len(V)
    for p_ in back:
        V.append(p_); UV.append((0.0, 0.0))
    F = []
    for j in range(nv):
        for i in range(nu):
            a = j * (nu + 1) + i
            b, c, d = a + 1, (j + 1) * (nu + 1) + i, (j + 1) * (nu + 1) + i + 1
            F += [(a, c, b), (b, c, d)]
            F += [(base + a, base + b, base + c), (base + b, base + d, base + c)]
    for j in range(nv):
        for i in (0, nu):
            a = j * (nu + 1) + i
            c = (j + 1) * (nu + 1) + i
            F += [(a, base + a, c), (c, base + a, base + c)]
    for i in range(nu):
        a = nv * (nu + 1) + i
        F += [(a, a + 1, base + a), (a + 1, base + a + 1, base + a)]
    UV = np.array(UV)
    for j in range(nv + 1):
        for i in range(nu + 1):
            k = j * (nu + 1) + i
            uv = rect_uv((i / nu) * 0.85 % 1.0, j / nv, R_HAIR)
            UV[k] = uv
            UV[base + k] = uv
    return np.array(V), np.array(F, dtype=np.int64), UV



def fill_boundary_holes(V, F, UV):
    """把切口留下的边界环用扇形补上，避免看到网格内壁。"""
    from collections import defaultdict
    cnt = defaultdict(int)
    for tri in F:
        for k in range(3):
            a, b = int(tri[k]), int(tri[(k + 1) % 3])
            cnt[(a, b)] += 1
    boundary = [(a, b) for (a, b), c in cnt.items() if c == 1 and (b, a) not in cnt]
    if not boundary:
        return V, F, UV
    nxt = defaultdict(list)
    for a, b in boundary:
        nxt[a].append(b)
    used = set()
    V2, UV2, F2 = list(V), list(UV), list(map(tuple, F))
    for start in list(nxt.keys()):
        if start in used:
            continue
        loop, cur = [start], start
        used.add(start)
        while True:
            cand = [b for b in nxt[cur] if b not in used]
            if not cand:
                break
            cur = cand[0]
            used.add(cur)
            loop.append(cur)
        if len(loop) < 3:
            continue
        c = np.mean([V[i] for i in loop], axis=0)
        cuv = np.mean([UV[i] for i in loop], axis=0)
        ci = len(V2)
        V2.append(tuple(c))
        UV2.append(tuple(cuv))
        for k in range(len(loop)):
            a = loop[k]
            b = loop[(k + 1) % len(loop)]
            if (a, b) in cnt:
                F2.append((b, a, ci))
            else:
                F2.append((a, b, ci))
    return np.array(V2), np.array(F2, dtype=np.int64), np.array(UV2)


def build_front_strands():
    """表层细发丝：盖在后发帘外面，制造“一根根”的轮廓。"""
    parts = []
    rng = np.random.default_rng(11)
    for k in range(20):
        t = (k + 0.5) / 20 * 2 - 1
        a0 = t * math.radians(74)
        a1 = a0 + rng.uniform(-0.10, 0.10)
        bot = 1.34 - 0.16 * (1 - abs(t)) + rng.uniform(-0.05, 0.05)
        pts, wid = [], []
        n = 9
        for j in range(n):
            u = j / (n - 1)
            y = 1.655 - (1.655 - bot) * u
            a = a0 + (a1 - a0) * u
            r = 0.088 + 0.030 * u + rng.uniform(-0.002, 0.002)
            x = math.sin(a) * r * (1 - 0.05 * math.cos(a))
            z = -math.cos(a) * r - 0.012
            pts.append((x, y, z))
            wid.append(0.026 * (1 - 0.45 * u) + 0.004)
        parts.append(slab(pts, wid, (math.sin(a0), 0.05, -math.cos(a0)), thick=0.006))
    return parts



def head_surface_z(x, y):
    yy = (y - HEAD_CY) / RY
    taper = 1.0 - 0.50 * float(smoothstep(0.05, 1.0, -yy))
    k = 1.0 - (x / (RX * taper)) ** 2 - yy ** 2
    return RZ * taper * math.sqrt(max(k, 0.0))


def build_lids():
    """眼皮片：贴在眼睛上的一小块曲面，闭眼时由 lidL/lidR 两根骨转下来。

    睁开时绕上边缘往里转 85°，整片缩进颅骨内部看不见；闭合时正好盖住虹膜。
    """
    parts = []
    for sgn in (-1, 1):
        x0, x1 = sgn * 0.010, sgn * 0.048
        y0, y1 = 1.585, 1.609
        nu, nv = 6, 5
        V, UV, F = [], [], []
        for j in range(nv + 1):
            for i in range(nu + 1):
                x = x0 + (x1 - x0) * i / nu
                y = y0 + (y1 - y0) * j / nv
                z = head_surface_z(x, y) + 0.0015
                # 直接建成“睁开”状态：绕上边缘往里转 85°，藏进额头
                pivot = 1.609
                th = math.radians(85.0)
                dy, dz = y - pivot, z
                y2 = pivot + dy * math.cos(th) - dz * math.sin(th)
                z2 = dy * math.sin(th) + dz * math.cos(th)
                V.append((x, y2, z2))
                UV.append(rect_uv(i / nu, 1.0 - j / nv, R_LID))
        for j in range(nv):
            for i in range(nu):
                a = j * (nu + 1) + i
                b, c, d = a + 1, (j + 1) * (nu + 1) + i, (j + 1) * (nu + 1) + i + 1
                F += [(a, b, c), (b, d, c)]
        parts.append((np.array(V), np.array(F, dtype=np.int64), np.array(UV)))
    return parts


def build_ear(sgn):
    """狼耳：轴向锥体，正面（内耳）用粉色块，外侧用发丝图。"""
    base_c = np.array([sgn * 0.047, 1.658, -0.004])
    axis = np.array([sgn * 0.58, 1.0, -0.10])
    axis /= np.linalg.norm(axis)
    L = 0.060
    ex = np.array([1.0, 0.0, 0.0]) - axis * axis[0]
    ex /= np.linalg.norm(ex)
    ez = np.cross(axis, ex)
    seg = 16
    V, UV, F = [], [], []
    rings = [(0.0, 1.0), (0.45, 0.78), (0.80, 0.38)]
    for t, k in rings:
        c = base_c + axis * L * t
        for i in range(seg):
            a = 2 * math.pi * i / seg
            p = c + ex * math.cos(a) * 0.022 * k + ez * math.sin(a) * 0.010 * k
            V.append(tuple(p))
            front = math.sin(a) < -0.72
            UV.append(rect_uv(0.5 + 0.45 * math.cos(a), 0.08 + 0.84 * t,
                              R_EAR if front else R_HAIR))
    apex = len(V)
    V.append(tuple(base_c + axis * L))
    UV.append(rect_uv(0.5, 0.0, R_EAR))
    for r in range(len(rings) - 1):
        for i in range(seg):
            a = r * seg + i
            b = r * seg + (i + 1) % seg
            c = (r + 1) * seg + i
            d = (r + 1) * seg + (i + 1) % seg
            F += [(a, c, b), (b, c, d)]
    last = (len(rings) - 1) * seg
    for i in range(seg):
        F.append((last + i, apex, last + (i + 1) % seg))
    return np.array(V), np.array(F, dtype=np.int64), np.array(UV)


# ---------------------------------------------------------------- 贴图


def hair_texture(size=1000, seed=7):
    rng = np.random.default_rng(seed)
    yy, _ = np.mgrid[0:size, 0:size]
    t = np.arange(size) / size
    base = np.zeros((size, size))
    for k, amp in ((1, 0.5), (2, 0.3), (5, 0.2), (11, 0.12), (23, 0.08)):
        ph = rng.uniform(0, 2 * math.pi, k)
        wave = sum(np.sin(2 * math.pi * k * f * t + p) for f, p in zip(
            np.linspace(1, 4, k), ph))
        base += amp * wave[None, :] if np.ndim(wave) else amp * wave
    streak = rng.normal(0, 1, size)
    streak = np.convolve(streak, np.ones(7) / 7, mode="same")
    base += 0.30 * np.tile(streak[None, :], (size, 1))
    shade = 0.58 + 0.42 * (0.5 + 0.5 * np.tanh(base * 2.4))
    shade *= 0.9 + 0.10 * (1 - yy / size)
    col = np.stack([232 * shade + 6, 234 * shade + 8, 242 * shade + 8], axis=-1)
    return np.clip(col, 0, 255).astype(np.uint8)


def ear_texture(w=150, h=128):
    yy, xx = np.mgrid[0:h, 0:w]
    r = np.sqrt(((xx - w * 0.5) / (w * 0.5)) ** 2 + ((yy - h * 0.6) / (h * 0.6)) ** 2)
    k = np.clip(1 - r, 0, 1) ** 0.8
    outer = np.array([228, 200, 198])
    inner = np.array([222, 138, 132])
    img = outer[None, None, :] * (1 - k[..., None]) + inner[None, None, :] * k[..., None]
    return np.clip(img, 0, 255).astype(np.uint8)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default="assets/meshy/yinyue_textured.glb")
    ap.add_argument("--body-tex", default="build/meshy6/yinyue-albedo-hi.png")
    ap.add_argument("--face-src", default="yinyue_candidates/A_ears.png")
    ap.add_argument("--face-box", default="596,200,690,362")
    ap.add_argument("--out", default="assets/meshy/yinyue_head.glb")
    ap.add_argument("--atlas-out", default="build/meshy6/yinyue-atlas.png")
    ap.add_argument("--no-body", action="store_true")
    args = ap.parse_args()

    import trimesh

    parts = []
    if not args.no_body:
        body = trimesh.load(args.src, force="mesh", process=False)
        V = np.asarray(body.vertices, dtype=np.float64)
        F = np.asarray(body.faces, dtype=np.int64)
        uv = np.asarray(body.visual.uv, dtype=np.float64)
        keep = V[F][:, :, 1].mean(axis=1) < CUT
        F = F[keep]
        used = np.unique(F)
        remap = -np.ones(len(V), dtype=np.int64)
        remap[used] = np.arange(len(used))
        V, uv, F = V[used], uv[used], remap[F]
        uv = np.stack([uv[:, 0] * 0.75 + 0.125,
                       uv[:, 1] * BODY_BAND + (1.0 - BODY_BAND)], axis=1)
        V, F, uv = fill_boundary_holes(V, F, uv)
        parts.append((V, F, uv))
        print(f"身体：切到颈口，剩 {len(V)} 顶点 / {len(F)} 面")

    parts.append(build_skull())
    parts.append(build_neck())
    parts.append(build_collar())
    parts.append(build_cap())
    parts.append(build_hair_cap())
    for p in build_bangs() + build_side_locks():
        parts.append(p)
    parts.append(build_back_hair())
    for p in build_front_strands():
        parts.append(p)
    for p_ in build_lids():
        parts.append(p_)
    parts.append(build_ear(-1))
    parts.append(build_ear(1))

    Vs = np.concatenate([p[0] for p in parts])
    Fs, off = [], 0
    for V, F, uv in parts:
        Fs.append(F + off)
        off += len(V)
    F = np.concatenate(Fs)
    UV = np.concatenate([p[2] for p in parts])
    print(f"合并：{len(Vs)} 顶点 / {len(F)} 面")

    atlas = Image.new("RGB", (ATLAS, ATLAS), (246, 246, 248))
    body_tex = Image.open(args.body_tex).convert("RGB")
    atlas.paste(body_tex.resize((3072, 3072), Image.LANCZOS), (512, 0))
    x0, y0, x1, y1 = (int(v) for v in args.face_box.split(","))
    crop = Image.open(args.face_src).convert("RGBA").crop((x0, y0, x1, y1))
    bg = Image.new("RGBA", crop.size, (243, 224, 216, 255))
    bg.alpha_composite(crop)
    face = bg.convert("RGB").resize((crop.width * 4, crop.height * 4), Image.LANCZOS)
    face = face.filter(ImageFilter.UnsharpMask(radius=2.5, percent=70, threshold=2))
    face = face.resize((737, 1024), Image.LANCZOS)
    atlas.paste(face, (R_FACE[0], R_FACE[1]))
    atlas.paste(Image.fromarray(hair_texture()), (R_HAIR[0], R_HAIR[1]))
    atlas.paste(Image.new("RGB", (50, 50), (240, 220, 212)), (R_SKIN[0], R_SKIN[1]))
    lw, lh = R_LID[2] - R_LID[0], R_LID[3] - R_LID[1]
    lid = np.zeros((lh, lw, 3))
    lid[:, :, 0], lid[:, :, 1], lid[:, :, 2] = 238, 214, 206
    lid[int(lh * 0.72):, :, :] *= 0.86          # 下缘压暗，当睫毛投影
    lid[int(lh * 0.86):, :, :] *= 0.62          # 睫毛线
    atlas.paste(Image.fromarray(np.clip(lid, 0, 255).astype(np.uint8)), (R_LID[0], R_LID[1]))
    atlas.paste(Image.fromarray(ear_texture()), (R_EAR[0], R_EAR[1]))
    w, h = R_CLOTH[2] - R_CLOTH[0], R_CLOTH[3] - R_CLOTH[1]
    cloth = np.zeros((h, w, 3))
    for c, base in enumerate((246, 247, 250)):
        grad = np.linspace(1.0, 0.93, h)[:, None]
        cloth[:, :, c] = base * grad + 6 * np.sin(np.linspace(0, 9, w))[None, :]
    atlas.paste(Image.fromarray(np.clip(cloth, 0, 255).astype(np.uint8)), (R_CLOTH[0], R_CLOTH[1]))

    out = Path(args.out)
    mesh = trimesh.Trimesh(vertices=Vs, faces=F, process=False)
    mesh.visual = trimesh.visual.TextureVisuals(uv=UV, image=atlas)
    mesh.export(str(out))
    Path(args.atlas_out).parent.mkdir(parents=True, exist_ok=True)
    atlas.save(args.atlas_out)
    print(f"写出 {out}  {out.stat().st_size / 1024 / 1024:.1f} MB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
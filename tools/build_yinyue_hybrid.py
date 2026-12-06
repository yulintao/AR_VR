"""银月 = 开源人体底座（MakeHuman base.obj，CC0）+ 自己脚本叠加的裙子/长发/水袖。

手写人形永远做不出能看的脸和手，底座把"身体"这件事交给成熟网格，
我们只负责这个角色独有的部分：及腰长发、超长裙摆、披帛水袖。
输出仍是 build_yinyue_character 那套 PLY 接口（Y-up、身高 1、脚底 y=0、正面朝 -z），
后面的 Blender 绑骨、Smart UV、投影烘焙全部不用改。
"""

from __future__ import annotations

import argparse
import math
from pathlib import Path

import numpy as np

import build_yinyue_character as B

# 底座本来就是 A-pose（手已经垂到胯侧），再大角度转就会拧到身前
ARM_DROP_DEG = 12.0


def load_obj(path: Path) -> tuple[np.ndarray, list[list[int]]]:
    verts: list[list[float]] = []
    faces: list[list[int]] = []
    with path.open("r", encoding="utf-8", errors="ignore") as fh:
        for line in fh:
            if line.startswith("v "):
                verts.append([float(x) for x in line.split()[1:4]])
            elif line.startswith("f "):
                faces.append([int(p.split("/")[0]) - 1 for p in line.split()[1:]])
    return np.asarray(verts, dtype=np.float64), faces


def drop_arms(v: np.ndarray) -> np.ndarray:
    """把 T-pose 的双臂绕肩关节转到身侧，关节处做权重过渡避免撕裂。"""
    v = v.copy()
    ymid = 0.5 * (v[:, 1].min() + v[:, 1].max())
    for side in (1.0, -1.0):
        x = side * v[:, 0]
        # 肩关节：只取上半身、靠近肩宽那一圈，别把脚也算进去
        near = (x > 2.3) & (x < 3.0) & (v[:, 1] > ymid + 0.25 * (v[:, 1].max() - ymid))
        if not near.any():
            continue
        py = float(np.median(v[near, 1]))
        px = side * 2.55
        w = np.clip((x - 2.0) / 2.9, 0.0, 1.0) ** 1.2  # 越往外转得越多
        ang = math.radians(ARM_DROP_DEG) * w
        dx, dy = v[:, 0] - px, v[:, 1] - py
        ca, sa = np.cos(ang), np.sin(ang)
        # 绕 z 轴（朝向轴）旋转：+x 臂顺时针、-x 臂逆时针
        v[:, 0] = px + dx * ca + side * dy * sa
        v[:, 1] = py - side * dx * sa + dy * ca
    return v


def hair_and_skirt(faces: list[list[int]], body: np.ndarray) -> None:
    """在底座之上叠角色独有的部分：发壳、及腰长发、超长裙、水袖。"""
    # 裙子的中心与口径要跟着底座走，否则身体会从裙子前面"穿"出来。
    # 不能直接量髋部宽度——手垂在胯侧会把统计撑到手臂上，改用肩宽推算。
    band = (body[:, 1] > 0.50) & (body[:, 1] < 0.60)
    cx = float(np.median(body[band, 0]))
    cz = float(np.median(body[band, 2]))
    shoulder = float(np.abs(body[(body[:, 1] > 0.78) & (body[:, 1] < 0.82), 0]).max())
    half_x = 0.70 * shoulder
    half_z = 0.62 * shoulder
    print(f"  躯干：肩半宽 {shoulder:.3f}，髋半宽取 {half_x:.3f}")

    # 发壳：只盖住头顶到后脑，留出脸
    cap = B.ellipsoid(B.Y_HEAD_C + 0.004, 0.006, 0.056, 0.070, 0.060, nu=26, nv=22)
    cap[:, :, 2] += 0.010  # 往后挪，别糊住脸
    B.add_grid(cap)

    # 及腰长发（背面一片）
    B.add_grid(B.draft(B.Y_CHIN - 0.015, B.Y_WAIST + 0.02, 0.062, 0.094,
                       cz=cz + 0.022, nu=20, nv=18, wave=0.05, lobes=5))

    # 超长裙：腰到地面，宽度按底座髋部的实际半径放大
    skirt = B.ellipse_profile(B.Y_WAIST + 0.02, 0.010,
                              half_x * 1.35, half_z * 1.5,
                              half_x * 2.6, half_z * 2.9,
                              cx=cx, cz=cz, nu=44, nv=38, power=2.4)
    for i in range(skirt.shape[0]):
        t = i / (skirt.shape[0] - 1)
        for j in range(skirt.shape[1]):
            a = 2 * math.pi * j / (skirt.shape[1] - 1)
            skirt[i, j, 0] += (skirt[i, j, 0] - cx) * 0.045 * math.sin(6 * a) * t ** 2
            skirt[i, j, 2] += (skirt[i, j, 2] - cz) * 0.045 * math.cos(6 * a) * t ** 2
            skirt[i, j, 1] += 0.012 * math.sin(6 * a) * t ** 3
    B.add_grid(skirt)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="build/mh_base.obj")
    ap.add_argument("--out", default="build/yinyue_hybrid.ply")
    args = ap.parse_args()

    src = Path(args.base)
    if not src.exists():
        print(f"缺少底座 {src}，跳过（CI 里会先下载）")
        return 1

    v, faces = load_obj(src)
    v = drop_arms(v)

    # 归一化：身高 = 1，脚底 y = 0，水平居中
    v[:, 1] -= v[:, 1].min()
    v *= 1.0 / v[:, 1].max()
    v[:, 0] -= 0.5 * (v[:, 0].min() + v[:, 0].max())
    v[:, 2] -= 0.5 * (v[:, 2].min() + v[:, 2].max())

    # 底座的朝向：MakeHuman 默认脸朝 +z，我们要 -z
    if v[v[:, 1] > 0.85][:, 2].mean() > 0:
        v[:, 2] *= -1.0
        faces = [f[::-1] for f in faces]

    print(f"底座 {len(v)} 顶点 / {len(faces)} 面，身高归一化完成")

    B.verts.clear()
    B.faces.clear()
    B._VERT_BASE = 0
    B.verts.append(v)
    B._VERT_BASE = len(v)
    B.faces.extend(faces)
    hair_and_skirt(B.faces, v)

    B.recenter_and_export(Path(args.out))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
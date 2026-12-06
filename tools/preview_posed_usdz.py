"""用 numpy 复算一遍蒙皮，把 Idle 的几帧渲出来，验证骨骼真的带动了网格。

USDZ 能不能在 RealityKit 里播，得真机验证；但"权重是否把网格拽裂、
部件是否跟着对应骨骼走"这件事，本地就能看。

用法：python tools/preview_posed_usdz.py assets/meshy/yinyue_textured.glb out.png
"""

from __future__ import annotations

import argparse
import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))

import glb_pointsheet as gp  # noqa: E402
import skin_mesh_usdz as sk  # noqa: E402

FRAMES = 96


def bone_angles(frame, names):
    t = frame / FRAMES * 2.0 * math.pi
    out = {}
    for name in names:
        ang, axis = 0.0, (1.0, 0.0, 0.0)
        if name == "hips":
            ang, axis = 1.6 * math.sin(t + 0.2), (0.0, 0.0, 1.0)
        elif name == "spine":
            ang = 2.4 * math.sin(t)
        elif name == "chest":
            ang = 3.0 * math.sin(t + 0.4)
        elif name == "neck":
            ang = 1.2 * math.sin(t + 0.7)
        elif name == "head":
            ang, axis = 5.0 * math.sin(t * 0.5 + 0.9), (0.0, 1.0, 0.0)
        elif name == "hair":
            ang = 5.0 * math.sin(t + 1.3) + 1.6 * math.sin(t * 2.3)
        elif name == "skirt":
            ang = 2.6 * math.sin(t + 2.0)
        elif name == "skirtTip":
            ang = 4.0 * math.sin(t * 0.8 + 2.4)
        elif name in ("upperArmL", "upperArmR"):
            ang = 2.4 * math.sin(t + 0.2)
        out[name] = (ang, axis)
    return out


def rot_matrix(deg, axis):
    a = math.radians(deg)
    x, y, z = axis
    n = math.sqrt(x * x + y * y + z * z) or 1.0
    x, y, z = x / n, y / n, z / n
    c, s = math.cos(a), math.sin(a)
    C = 1 - c
    return np.array([
        [c + x * x * C, x * y * C - z * s, x * z * C + y * s],
        [y * x * C + z * s, c + y * y * C, y * z * C - x * s],
        [z * x * C - y * s, z * y * C + x * s, c + z * z * C],
    ])


def pose(V, bones, weights, frame, h):
    names = [b[0] for b in bones]
    angles = bone_angles(frame, names)
    world = {}
    bind_inv = {}
    S = np.zeros((len(bones), 4, 4))
    for i, (name, parent, a, b) in enumerate(bones):
        base = dict((bb[0], bb[2]) for bb in bones).get(parent, np.zeros(3))
        T = np.eye(4)
        T[:3, 3] = a - base
        ang, axis = angles[name]
        R = np.eye(4)
        R[:3, :3] = rot_matrix(ang, axis)
        local = T @ R
        world[name] = (world[parent] if parent else np.eye(4)) @ local
        bind = np.eye(4)
        bind[:3, 3] = a
        bind_inv[name] = np.linalg.inv(bind)
        S[i] = world[name] @ bind_inv[name]

    top = np.argsort(-weights, axis=1)[:, :4]
    out = np.zeros_like(V)
    for r in range(4):
        j = top[:, r]
        w = weights[np.arange(len(V)), j]
        M = S[j]  # (N,4,4)
        p = np.concatenate([V, np.ones((len(V), 1))], axis=1)
        moved = np.einsum("nij,nj->ni", M, p)[:, :3]
        out += w[:, None] * moved
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("glb")
    ap.add_argument("out")
    ap.add_argument("--tex", default="build/meshy6/yinyue-albedo.png")
    ap.add_argument("--height", type=float, default=1.72)
    ap.add_argument("--size", type=int, default=520)
    args = ap.parse_args()

    V, F, C = gp.load_textured(args.glb, args.tex)
    bones = sk.bone_table(args.height)
    W = sk.skin_weights(V, bones, args.height)
    print(f"顶点 {len(V)}，骨骼 {len(bones)}")

    frames = [0, 24, 48, 72]
    tiles = []
    for f in frames:
        P = pose(V, bones, W, f, args.height)
        tiles.append(gp.splat_view(P, C, 0.0, args.size, bg=38.0))
    sheet = np.concatenate(tiles, axis=1)
    Image.fromarray(sheet).save(args.out)
    print("saved", args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
"""本地快速预览：不经过 Blender/CI，直接拿外壳 PLY + UV + 贴图渲染一张。

用途是在推 CI 之前先确认贴图烘焙有没有拖影，省一轮 15 分钟的构建。
用法: python tools/preview_from_hull.py [角度 ...]
"""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))
from render_preview import render  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"


def load_ply(path: Path):
    with path.open("rb") as fh:
        header = []
        while True:
            line = fh.readline().decode("ascii").strip()
            header.append(line)
            if line == "end_header":
                break
        n_vert = int(next(l for l in header if l.startswith("element vertex")).split()[-1])
        n_face = int(next(l for l in header if l.startswith("element face")).split()[-1])
        rec = np.fromfile(fh, dtype=[("x", "<f4"), ("y", "<f4"), ("z", "<f4"),
                                     ("r", "u1"), ("g", "u1"), ("b", "u1")], count=n_vert)
        quad = np.fromfile(fh, dtype=[("n", "u1"), ("a", "<i4"), ("b", "<i4"),
                                      ("c", "<i4"), ("d", "<i4")], count=n_face)
    verts = np.stack([rec["x"], rec["y"], rec["z"]], axis=1).astype(np.float64)
    quads = np.stack([quad["a"], quad["b"], quad["c"], quad["d"]], axis=1)
    tris = np.concatenate([quads[:, [0, 1, 2]], quads[:, [0, 2, 3]]], axis=0)
    return verts, tris


def main() -> int:
    angles = [int(a) for a in sys.argv[1:]] or [0]
    verts, tris = load_ply(BUILD / "yinyue_hull.ply")
    uv = np.fromfile(BUILD / "yinyue_hull_uv.bin", dtype="<f4").reshape(-1, 2).astype(np.float64)
    tex = np.array(Image.open(BUILD / "yinyue_skin_albedo.png").convert("RGB")).astype(np.float32) / 255.0
    print(f"顶点 {len(verts)}，三角 {len(tris)}，UV {len(uv)}")
    for a in angles:
        out = BUILD / f"hull-{a:03d}.png"
        render(verts, tris, uv[tris], tex, a, W=780, H=1220).save(out)
        print(f"写出 {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
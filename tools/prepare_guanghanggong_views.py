"""把 yinyue_candidates 的六视角立绘归一化，供 Blender 投影烘焙使用。"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))

import build_yinyue_hull as hull  # noqa: E402

CAND = ROOT / "yinyue_candidates"
OUT = ROOT / "build/guanghanggong/views.npz"

# (文件名, 方位角°)：0 = 正面，正值 = 镜头绕到角色右侧
VIEWS = [
    ("A_ears.png", 0.0),
    ("R.png", 25.0),
    ("SR.png", 90.0),
    ("B.png", 180.0),
    ("SL.png", -90.0),
    ("L.png", -25.0),
]


def main() -> int:
    angles, masks, rgbs = [], [], []
    for name, angle in VIEWS:
        arr = np.array(Image.open(CAND / name).convert("RGBA"))
        mask = hull.segment(arr)
        norm_mask, norm_rgb = hull.normalize(mask, arr[..., :3])
        frac = float(norm_mask.mean())
        print(f"{name:14s} az={angle:+6.1f}  silhouette={frac:.3f}")
        if not 0.02 < frac < 0.6:
            raise SystemExit(f"{name} 分割异常：{frac:.3f}")
        angles.append(angle)
        masks.append(norm_mask)
        rgbs.append(norm_rgb)

    OUT.parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(
        OUT,
        angles=np.array(angles, dtype=np.float64),
        masks=np.stack(masks),
        rgbs=np.stack(rgbs),
    )
    print(f"已写出 {OUT}  {OUT.stat().st_size / 1024:.0f} KB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

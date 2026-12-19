"""把 Meshy 产出的混乱图集重做成可用的角色贴图。

Meshy 的 yinyue-atlas.png 里只有左下角的人脸是干净的，
其余区域是碎片化投影，直接贴到身上就是“碎石雕像”。
这里保留 UV 布局不变，只把碎片区域填成月白/银绿的干净渐变，
人脸区域原样贴回，这样不需要改网格或 UV 就能救回观感。
"""

from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np
from PIL import Image

# 人脸在 4096×4096 图集里的位置（左下角）
FACE_BOX = (0, 3050, 900, 4096)


def clean_atlas(src_path: Path | str, out_path: Path | str) -> Path:
    """生成干净贴图，返回输出路径。"""
    src = Image.open(src_path).convert("RGB")
    w, h = src.size
    if (w, h) != (4096, 4096):
        raise SystemExit(f" expecting 4096x4096 atlas, got {w}x{h}")

    # 从上到下：薄荷绿 → 月白。UV 不变，身体落在这片渐变里。
    top = np.array([168, 214, 198], dtype=np.float32)
    bottom = np.array([246, 246, 244], dtype=np.float32)
    t = np.linspace(0.0, 1.0, h, dtype=np.float32)[:, None, None]
    base = top[None, None, :] * (1.0 - t) + bottom[None, None, :] * t
    base = np.repeat(base, w, axis=1)
    out = Image.fromarray(np.clip(base, 0, 255).astype(np.uint8), "RGB")

    # 人脸原样贴回，保持头部 UV 对得上
    face = src.crop(FACE_BOX)
    out.paste(face, (FACE_BOX[0], FACE_BOX[1]))

    target = Path(out_path)
    target.parent.mkdir(parents=True, exist_ok=True)
    out.save(target)
    print(f"[texture] wrote {target} ({target.stat().st_size // 1024} KB)")
    return target


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default="assets/meshy/yinyue-atlas.png")
    ap.add_argument("--out", default="build/yinyue-clean-atlas.png")
    args = ap.parse_args()
    clean_atlas(args.src, args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

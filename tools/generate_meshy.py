"""img2three_server 的 Meshy 生成器适配器。

服务端把上传的照片写到临时目录后，用下面这条命令调用本脚本：

  python tools/generate_meshy.py --image "{image}" --out "{out}" --polycount 20000

本脚本只负责：读本地图片 -> Meshy API v2（base64 data URI）-> 下载 raw.glb。
减面、展 UV、投影贴图、绑骨骼、导出 USDZ 仍由服务端后续步骤完成，因此
不需要公网图床，也不需要 Meshy CLI。

依赖环境变量：MESHY_API_KEY
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from img2mesh_client import image_to_data_uri, run_meshy  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--image", type=Path, required=True, help="服务端上传的本地照片")
    ap.add_argument("--out", type=Path, required=True, help="输出 raw.glb")
    ap.add_argument("--polycount", type=int, default=20000)
    ap.add_argument("--ai-model", default="meshy-7.5")
    ap.add_argument("--texture-model", default="meshy-7")
    ap.add_argument("--pose-mode", choices=["a-pose", "t-pose"], default=None)
    args = ap.parse_args()

    key = os.environ.get("MESHY_API_KEY", "")
    if not key:
        raise SystemExit("缺 MESHY_API_KEY 环境变量")

    image_url = image_to_data_uri(args.image)
    print(f"[meshy] {args.image.name} -> data URI ({len(image_url)} chars)")
    run_meshy(key, image_url, args.out, args.polycount,
              args.ai_model, args.texture_model, args.pose_mode)

    if not args.out.exists():
        raise SystemExit(f"Meshy 没有产出 {args.out}")
    print(f"[meshy] 写出 {args.out}  {args.out.stat().st_size / 1024 / 1024:.1f} MB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

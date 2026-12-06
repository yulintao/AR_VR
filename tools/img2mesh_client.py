"""把立绘丢给图生 3D 服务，拿回一个带 UV 和 PBR 贴图的 glb。

支持两家：
  · Meshy  （MESHY_API_KEY）—— 接口最省事，直接吃图片 URL
  · Tripo  （TRIPO_API_KEY）—— 需要先上传文件换 token，再用 token 建任务

用法：
  python tools/img2mesh_client.py --provider meshy --image <本地png> --out assets/yinyue_source.glb
  python tools/img2mesh_client.py --provider meshy --image-url https://... --out ...
  python tools/img2mesh_client.py --provider tripo --image <png> --out ...

key 一律从环境变量读，不接受写在命令行里（会留在历史记录中）。
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.request
import uuid
from pathlib import Path

MESHY = "https://api.meshy.ai/openapi/v1"
TRIPO = "https://api.tripo3d.ai/v2/openapi"


def _request(url: str, key: str, payload=None, method: str | None = None,
             raw: bytes | None = None, content_type: str | None = None):
    headers = {"Authorization": f"Bearer {key}"}
    data = None
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"
    elif raw is not None:
        data = raw
        headers["Content-Type"] = content_type or "application/octet-stream"
    req = urllib.request.Request(url, data=data, headers=headers,
                                 method=method or ("POST" if data else "GET"))
    with urllib.request.urlopen(req, timeout=120) as resp:
        body = resp.read()
        return json.loads(body) if body else {}


def _upload_image(key: str, path: Path) -> str:
    """Tripo 的文件上传：手工拼 multipart，免掉额外依赖。"""
    boundary = uuid.uuid4().hex
    head = (f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="file"; filename="{path.name}"\r\n'
            f"Content-Type: image/png\r\n\r\n").encode()
    tail = f"\r\n--{boundary}--\r\n".encode()
    body = head + path.read_bytes() + tail
    res = _request(f"{TRIPO}/upload", key, raw=body,
                   content_type=f"multipart/form-data; boundary={boundary}")
    token = res.get("data", {}).get("image_token")
    if not token:
        raise SystemExit(f"上传失败：{res}")
    print(f"  上传完成 token={token[:12]}…")
    return token


def _download(url: str, out: Path) -> None:
    out.parent.mkdir(parents=True, exist_ok=True)
    with urllib.request.urlopen(url, timeout=600) as resp:
        data = resp.read()
    out.write_bytes(data)
    print(f"  下载 {out}  {len(data) / 1024 / 1024:.1f} MB")


def run_meshy(key: str, image_url: str, out: Path, polycount: int) -> Path:
    task = _request(f"{MESHY}/image-to-3d", key, {
        "image_url": image_url,
        "ai_model": "meshy-5",
        "topology": "triangle",
        "target_polycount": polycount,
        "should_remesh": True,
        "should_texture": True,
        "enable_pbr": True,
        "symmetry_mode": "auto",
    })
    task_id = task.get("result")
    if not task_id:
        raise SystemExit(f"建任务失败：{task}")
    print(f"  任务 {task_id}")

    while True:
        info = _request(f"{MESHY}/image-to-3d/{task_id}", key)
        status = info.get("status")
        progress = info.get("progress", 0)
        print(f"  {status} {progress}%")
        if status == "SUCCEEDED":
            urls = info.get("model_urls", {})
            glb = urls.get("glb")
            if not glb:
                raise SystemExit(f"没有 glb：{urls}")
            _download(glb, out)
            return out
        if status in {"FAILED", "CANCELED"}:
            raise SystemExit(f"任务失败：{info.get('task_error')}")
        time.sleep(10)


def run_tripo(key: str, image: Path | None, image_token: str | None,
              out: Path, polycount: int) -> Path:
    token = image_token or _upload_image(key, image)
    task = _request(f"{TRIPO}/task", key, {
        "type": "image_to_model",
        "file": {"type": "png", "file_token": token},
        "model_version": "v2.5-20250123",
        "face_limit": polycount,
        "texture": True,
        "pbr": True,
        "texture_quality": "detailed",
    })
    task_id = task.get("data", {}).get("task_id")
    if not task_id:
        raise SystemExit(f"建任务失败：{task}")
    print(f"  任务 {task_id}")

    while True:
        info = _request(f"{TRIPO}/task/{task_id}", key)
        state = info.get("data", {}).get("status")
        print(f"  {state}")
        if state == "success":
            output = info["data"]["output"]
            glb = output.get("pbr_model") or output.get("model")
            _download(glb, out)
            return out
        if state in {"failed", "cancelled", "unknown"}:
            raise SystemExit(f"任务失败：{info}")
        time.sleep(10)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--provider", choices=["meshy", "tripo"], default="meshy")
    ap.add_argument("--image", type=Path)
    ap.add_argument("--image-url")
    ap.add_argument("--image-token", help="Tripo 已上传的 file_token，可跳过上传")
    ap.add_argument("--polycount", type=int, default=20000)
    ap.add_argument("--out", type=Path, default=Path("assets/yinyue_source.glb"))
    args = ap.parse_args()

    if args.provider == "meshy":
        key = os.environ.get("MESHY_API_KEY", "")
        if not key:
            raise SystemExit("缺 MESHY_API_KEY 环境变量")
        if not args.image_url:
            raise SystemExit("Meshy 需要公网可访问的图片 URL（--image-url）")
        run_meshy(key, args.image_url, args.out, args.polycount)
    else:
        key = os.environ.get("TRIPO_API_KEY", "")
        if not key:
            raise SystemExit("缺 TRIPO_API_KEY 环境变量")
        if not args.image and not args.image_token:
            raise SystemExit("需要 --image 或 --image-token")
        run_tripo(key, args.image, args.image_token, args.out, args.polycount)
    return 0


if __name__ == "__main__":
    sys.exit(main())
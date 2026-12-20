"""把立绘丢给图生 3D 服务，拿回一个带 UV 和 PBR 贴图的 glb。

支持两家：
  · Meshy  （MESHY_API_KEY）—— API v2，可直接吃本地图片的 base64 data URI
  · Tripo  （TRIPO_API_KEY）—— 需要先上传文件换 token，再用 token 建任务

用法：
  python tools/img2mesh_client.py --provider meshy --image <本地png> --out assets/yinyue_source.glb
  python tools/img2mesh_client.py --provider meshy --image-url https://... --out ...
  python tools/img2mesh_client.py --provider tripo --image <png> --out ...

Meshy v2 的 image_url 字段接受公网 URL 或 `data:image/...;base64,...`，
所以本地图片不需要先上传到图床。这里按官方约定把本地文件编码成 data URI。

key 一律从环境变量读，不接受写在命令行里（会留在历史记录中）。
"""

from __future__ import annotations

import argparse
import base64
import json
import mimetypes
import os
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

MESHY = "https://api.meshy.ai/openapi/v2"
TRIPO = "https://api.tripo3d.ai/v2/openapi"

MAX_IMAGE_BYTES = 20 * 1024 * 1024  # Meshy 限制 20 MB


def _request(url: str, key: str, payload=None, method: str | None = None,
             raw: bytes | None = None, content_type: str | None = None):
    """返回 (响应 JSON, 响应头)。非 2xx 直接带服务端错误正文抛出。"""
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
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            body = resp.read()
            return (json.loads(body) if body else {}), dict(resp.headers)
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"HTTP {exc.code} {url}: {detail[:600]}") from exc


def image_to_data_uri(path: Path) -> str:
    """把本地图片编码成 Meshy 可直接吃的 data URI。"""
    path = Path(path)
    if not path.is_file():
        raise SystemExit(f"图片不存在：{path}")
    size = path.stat().st_size
    if size > MAX_IMAGE_BYTES:
        raise SystemExit(f"图片超过 Meshy 20 MB 限制：{path} ({size / 1024 / 1024:.1f} MB)")

    mime = mimetypes.guess_type(path.name)[0] or "image/png"
    if mime not in {"image/jpeg", "image/png", "image/webp"}:
        raise SystemExit(f"Meshy 只支持 JPG/PNG/WebP，收到 {mime}: {path}")
    encoded = base64.b64encode(path.read_bytes()).decode("ascii")
    return f"data:{mime};base64,{encoded}"


def _upload_image(key: str, path: Path) -> str:
    """Tripo 的文件上传：手工拼 multipart，免掉额外依赖。"""
    boundary = uuid.uuid4().hex
    head = (f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="file"; filename="{path.name}"\r\n'
            f"Content-Type: image/png\r\n\r\n").encode()
    tail = f"\r\n--{boundary}--\r\n".encode()
    body = head + path.read_bytes() + tail
    res, _ = _request(f"{TRIPO}/upload", key, raw=body,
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


def run_meshy(key: str, image_url: str, out: Path, polycount: int,
              ai_model: str = "meshy-7.5", texture_model: str = "meshy-7",
              pose_mode: str | None = None) -> Path:
    """Meshy API v2：建任务 -> 轮询 /tasks/{id} -> 下载 GLB。

    image_url 可以是公网 URL，也可以是 image_to_data_uri() 生成的 data URI。
    """
    payload = {
        "image_url": image_url,
        "ai_model": ai_model,
        "texture_model": texture_model,
        "should_texture": True,
        "enable_pbr": True,
        "texture_resolution": "2k",
        "target_formats": ["glb"],
        "should_remesh": True,
        "target_polycount": polycount,
        "topology": "triangle",
        "auto_size": True,
        "origin_at": "bottom",
    }
    if pose_mode:
        payload["pose_mode"] = pose_mode

    task, _ = _request(f"{MESHY}/image-to-3d", key, payload)
    task_id = task.get("id")
    if not task_id:
        raise SystemExit(f"建任务失败：{task}")
    print(f"  任务 {task_id}")

    while True:
        info, headers = _request(f"{MESHY}/tasks/{task_id}", key)
        status = info.get("status")
        progress = info.get("progress", 0)
        print(f"  {status} {progress}%")
        if status == "SUCCEEDED":
            model_urls = (info.get("output") or {}).get("model_urls") or {}
            glb = model_urls.get("glb")
            if not glb:
                raise SystemExit(f"没有 glb：{model_urls}")
            _download(glb, out)
            return out
        if status in {"FAILED", "CANCELED"}:
            task_error = info.get("task_error") or ""
            raise SystemExit(f"任务失败：{task_error or info}")
        try:
            delay = int(headers.get("Retry-After", "5") or 5)
        except ValueError:
            delay = 5
        time.sleep(min(max(delay, 1), 30))


def run_tripo(key: str, image: Path | None, image_token: str | None,
              out: Path, polycount: int) -> Path:
    token = image_token or _upload_image(key, image)
    task, _ = _request(f"{TRIPO}/task", key, {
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
        info, _ = _request(f"{TRIPO}/task/{task_id}", key)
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
    ap.add_argument("--image", type=Path, help="本地图片；Meshy 会自动编码成 data URI")
    ap.add_argument("--image-url", help="公网图片 URL（Meshy 可直接吃）")
    ap.add_argument("--image-token", help="Tripo 已上传的 file_token，可跳过上传")
    ap.add_argument("--polycount", type=int, default=20000)
    ap.add_argument("--out", type=Path, default=Path("assets/yinyue_source.glb"))
    ap.add_argument("--ai-model", default="meshy-7.5", help="Meshy 网格模型")
    ap.add_argument("--texture-model", default="meshy-7", help="Meshy 贴图模型")
    ap.add_argument("--pose-mode", choices=["a-pose", "t-pose"], default=None,
                    help="Meshy 角色姿态；不传则保持原图姿态")
    args = ap.parse_args()

    if args.provider == "meshy":
        key = os.environ.get("MESHY_API_KEY", "")
        if not key:
            raise SystemExit("缺 MESHY_API_KEY 环境变量")
        if args.image:
            image_url = image_to_data_uri(args.image)
        elif args.image_url:
            image_url = args.image_url
        else:
            raise SystemExit("Meshy 需要 --image（本地文件）或 --image-url（公网 URL）")
        run_meshy(key, image_url, args.out, args.polycount,
                  args.ai_model, args.texture_model, args.pose_mode)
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

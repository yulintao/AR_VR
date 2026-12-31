"""Vidu S3 截图聊天服务端代理（标准库实现，无第三方依赖）。

用途：
1. 保管 VIDU_API_KEY（绝不下发到 iOS App），代理创建/查询 Vidu S3-Avatar 实时会话；
2. 代理 AR 截图的多模态分析（可接自建 VLM 端点），返回场景观察与角色回复文本。

启动：
    export VIDU_API_KEY="vda_xxx"
    export VIDU_HOST="api.vidu.cn"                 # 海外环境用 api.vidu.com
    export VIDU_RTC_INFO='{"provider":"aliyun",...}' # 可选，按 Vidu 文档填写
    export SCREENSHOT_MULTIMODAL_URL="https://your-vlm/chat"  # 可选
    export SCREENSHOT_MULTIMODAL_KEY="sk-..."                 # 可选
    python server/vidu_s3_proxy.py --port 8787

iOS 端配置（Info.plist 或启动环境变量）：
    ViduS3ProxyBaseURL = http://<your-host>:8787
    ScreenshotChatEndpoint = http://<your-host>:8787/api/screenshot/chat

生产环境请加 HTTPS 反代，并设置：
    export DESKAISLE_API_TOKEN="<随机令牌>"          # 非本机访问强制 Bearer 鉴权
    export DESKAISLE_ALLOWED_ORIGINS="https://..."   # 可选 CORS 白名单，默认不跨域放行
    export DESKAISLE_MAX_UPLOAD_MB=20                # 截图请求体上限
"""

import argparse
import base64
import json
import os
import re
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import common as sec

VIDU_API_KEY = os.environ.get("VIDU_API_KEY", "")
VIDU_HOST = os.environ.get("VIDU_HOST", "api.vidu.cn").strip("/")
VIDU_RTC_INFO = os.environ.get("VIDU_RTC_INFO", "")
MULTIMODAL_URL = os.environ.get("SCREENSHOT_MULTIMODAL_URL", "")
MULTIMODAL_KEY = os.environ.get("SCREENSHOT_MULTIMODAL_KEY", "")


def vidu_request(method: str, path: str, payload: dict | None = None) -> dict:
    if not VIDU_API_KEY:
        raise RuntimeError("VIDU_API_KEY 未配置")
    url = f"https://{VIDU_HOST}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Token {VIDU_API_KEY}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8") or "{}")


def local_fallback(context: dict) -> dict:
    placed = bool(context.get("characterPlaced"))
    beach = bool(context.get("beachVisible"))
    lying = bool(context.get("beachLying"))
    question = (context.get("question") or "").strip()
    parts = ["画面中有一位 AR 角色" if placed else "画面中尚未放置 AR 角色"]
    if beach:
        parts.append("她正躺在条纹沙滩椅上" if lying else "沙滩、大海与沙滩椅已展开")
    observation = "，".join(parts) + "。"
    if lying:
        reply = "这张照片里我正躺在沙滩椅上晒太阳，海风轻轻吹过来，真舒服呀～"
    elif beach:
        reply = "我把沙滩和大海都铺开啦，想让我走到沙滩椅上躺下，还是一起看看风景？"
    elif not placed:
        reply = "这里还空着呢，点一下屏幕就能把我放进来，一起布置这座小岛吧。"
    else:
        reply = "我在这座小岛陪着你，可以让我跳舞、打招呼，或者展开沙滩一起晒太阳～"
    if question:
        reply = f"我看到你拍下了此刻的小岛：{observation}关于「{question}」，我先陪你聊聊这一幕吧。"
    return {"observation": observation, "reply": reply, "source": "本地场景理解"}


def multimodal_analysis(image_bytes: bytes, context: dict) -> dict:
    if not MULTIMODAL_URL:
        return local_fallback(context)
    boundary = "DeskIsleProxyBoundary"
    parts = []
    parts.append(
        f"--{boundary}\r\nContent-Disposition: form-data; name=\"context\"\r\n"
        "Content-Type: application/json\r\n\r\n"
        + json.dumps(context, ensure_ascii=False)
    )
    parts.append(
        f"--{boundary}\r\nContent-Disposition: form-data; name=\"image\"; filename=\"ar.jpg\"\r\n"
        "Content-Type: image/jpeg\r\n\r\n"
    )
    body = ("\r\n".join(parts)).encode("utf-8") + image_bytes + f"\r\n--{boundary}--\r\n".encode("utf-8")
    req = urllib.request.Request(MULTIMODAL_URL, data=body, method="POST")
    req.add_header("Content-Type", f"multipart/form-data; boundary={boundary}")
    if MULTIMODAL_KEY:
        req.add_header("Authorization", f"Bearer {MULTIMODAL_KEY}")
    with urllib.request.urlopen(req, timeout=25) as resp:
        result = json.loads(resp.read().decode("utf-8") or "{}")
    result.setdefault("source", "多模态服务")
    return result


def parse_multipart(body: bytes, content_type: str) -> tuple[bytes | None, dict]:
    match = re.search(r"boundary=([^;]+)", content_type)
    if not match:
        return None, {}
    boundary = match.group(1).strip().strip('"').encode("utf-8")
    chunks = body.split(b"--" + boundary)
    image = None
    context = {}
    for chunk in chunks:
        if b"\r\n\r\n" not in chunk:
            continue
        header, payload = chunk.split(b"\r\n\r\n", 1)
        payload = payload.rstrip(b"\r\n")
        if b'name="image"' in header:
            image = payload
        elif b'name="context"' in header:
            try:
                context = json.loads(payload.decode("utf-8"))
            except Exception:
                pass
    return image, context


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print("[vidu-proxy]", self.address_string(), fmt % args)

    def cors(self):
        for key, val in sec.cors_headers(self.headers.get("Origin")).items():
            self.send_header(key, val)

    def send_json(self, code: int, obj: dict):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.cors()
        self.end_headers()
        self.wfile.write(data)

    def check_access(self) -> bool:
        ok, reason = sec.authorize(
            self.headers.get("Authorization"),
            self.headers.get("X-DeskIsle-Token"),
            self.client_address[0] if self.client_address else None,
        )
        if not ok:
            self.send_json(401, {"error": reason})
        return ok

    def do_OPTIONS(self):
        self.send_response(204)
        self.cors()
        self.send_header("Access-Control-Allow-Methods", "POST, GET, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, Authorization, X-DeskIsle-Token")
        self.end_headers()

    def do_POST(self):
        if not self.check_access():
            return
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length > sec.max_upload_bytes():
            self.send_json(413, {"error": "请求体超过大小限制"})
            return
        body = self.rfile.read(length) if length else b""
        try:
            if self.path == "/api/vidu/s3/session":
                payload = json.loads(body.decode("utf-8") or "{}")
                payload["model"] = "vidu-s3"
                payload.setdefault("call_mode", "video")
                if VIDU_RTC_INFO and "rtc_info" not in payload:
                    payload["rtc_info"] = json.loads(VIDU_RTC_INFO)
                raw = vidu_request("POST", "/live/s_avatar/realtime", payload)
                live = raw.get("live") or {}
                live_id = str(live.get("id") or raw.get("live_id") or "")
                secret = str(live.get("client_secret") or raw.get("client_secret") or "")
                if not live_id or not secret:
                    raise RuntimeError("Vidu 响应缺少 live.id 或 client_secret")
                self.send_json(200, {
                    "live_id": live_id,
                    "client_secret": secret,
                    "host": VIDU_HOST,
                    "rtc": raw.get("rtc") or {},
                })
            elif self.path == "/api/vidu/s3/end":
                payload = json.loads(body.decode("utf-8") or "{}")
                live_id = str(payload.get("live_id") or "")
                if not live_id:
                    raise RuntimeError("缺少 live_id")
                status = vidu_request("GET", f"/live/v1/lives/{live_id}")
                self.send_json(200, {"status": (status.get("live") or {}).get("status", "unknown")})
            elif self.path == "/api/screenshot/chat":
                ctype = self.headers.get("Content-Type", "")
                image, context = (None, {})
                if "multipart/form-data" in ctype:
                    image, context = parse_multipart(body, ctype)
                else:
                    payload = json.loads(body.decode("utf-8") or "{}")
                    context = payload.get("context") or {}
                    b64 = payload.get("image_base64") or ""
                    image = base64.b64decode(b64) if b64 else None
                if image is None:
                    raise RuntimeError("缺少截图 image")
                self.send_json(200, multimodal_analysis(image, context))
            else:
                self.send_json(404, {"error": "not found"})
        except urllib.error.HTTPError as exc:
            self.send_json(502, {"error": f"Vidu HTTP {exc.code}", "detail": exc.read().decode("utf-8", "ignore")[:400]})
        except Exception as exc:
            self.send_json(500, {"error": str(exc)})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8787)
    args = parser.parse_args()
    print(f"Vidu S3 proxy listening on :{args.port}, host={VIDU_HOST}, key={'set' if VIDU_API_KEY else 'unset'}")
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()

"""GNM facial motion-capture server.

HTTP API (mirrors img2three_server.py so the iOS client pattern is identical):

  POST /mocap              upload a selfie video -> {"job_id": "..."}
  GET  /mocap/jobs/{id}    {"state": "running|done|failed", "progress": "...", "usdz_url": "..."}
  GET  /mocap/models/{id}.usdz   the baked mocap USDZ

Pipeline per job:
  video -> tools/gnm_predict.py -> mocap.json
        -> tools/mocap_retarget.py -> retarget.json
        -> tools/blender_bake_mocap_usdz.py -> character.usdz

GNM is heavy (Python 3.12 + ~2 GB checkpoints). The server keeps it in a
separate interpreter chosen by --gnm-python so the API stays lightweight.
For smoke tests without GNM, post with form field `demo=1` to synthesize
head motion and still exercise the full bake pipeline.

Start:
  python server/gnm_mocap_server.py --port 8001 \
      --gnm-python /path/to/gnm/env/python \
      --blender "/c/Program Files/Blender Foundation/Blender 5.3/blender.exe"

Dependencies: pip install fastapi uvicorn python-multipart

Security (see server/common.py):
  DESKAISLE_API_TOKEN       required for non-loopback clients (Bearer token)
  DESKAISLE_ALLOWED_ORIGINS optional CORS allowlist (none by default)
  DESKAISLE_JOB_TTL         job/video retention in seconds (default 3600)
  DESKAISLE_MAX_UPLOAD_MB   upload size limit (default 50)
  DELETE /mocap/jobs/{id}   delete a job and its uploaded video immediately
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse

import common as sec

ROOT = Path(__file__).resolve().parent.parent
WORK = Path(os.environ.get("GNM_MOCAP_WORK", ROOT / "server" / "jobs" / "mocap"))
WORK.mkdir(parents=True, exist_ok=True)

app = FastAPI(title="gnm-mocap")
JOBS: dict[str, dict] = {}
LOCK = threading.Lock()
LAST_PURGE = 0.0
CONFIG = {
    "gnm_python": sys.executable,
    "blender": "blender",
    "fps": 25.0,
}


def require_access(request: Request,
                   authorization: str | None = Header(default=None),
                   x_deskisle_token: str | None = Header(default=None,
                                                         alias="X-DeskIsle-Token")) -> None:
    ok, reason = sec.authorize(authorization, x_deskisle_token,
                               request.client.host if request.client else None)
    if not ok:
        raise HTTPException(status_code=401, detail=reason)


@app.middleware("http")
async def security_middleware(request: Request, call_next):
    global LAST_PURGE
    now = time.time()
    if now - LAST_PURGE > 300:
        sec.purge_expired_jobs(WORK, JOBS, LOCK)
        LAST_PURGE = now
    if request.method == "OPTIONS":
        return JSONResponse({}, status_code=204, headers=sec.cors_headers(
            request.headers.get("origin")))
    response = await call_next(request)
    response.headers.update(sec.cors_headers(request.headers.get("origin")))
    return response


def set_job(job_id: str, **fields) -> None:
    with LOCK:
        JOBS.setdefault(job_id, {})["updated"] = time.time()
        JOBS[job_id].update(fields)


def run(cmd: list[str], log: Path, timeout: int = 1800) -> None:
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    log.write_text((log.read_text(encoding="utf-8") if log.exists() else "")
                   + "\n$ " + " ".join(cmd) + "\n" + proc.stdout + "\n" + proc.stderr,
                   encoding="utf-8")
    if proc.returncode != 0:
        raise RuntimeError(f"命令失败 (code {proc.returncode}): {cmd[0]} — 见 {log.name}")


def run_pipeline(job_id: str, video: Path, demo: bool) -> None:
    jd = WORK / job_id
    jd.mkdir(parents=True, exist_ok=True)
    log = jd / "pipeline.log"
    try:
        mocap = jd / "mocap.json"
        retarget = jd / "retarget.json"
        usdz = jd / "character.usdz"

        py = CONFIG["gnm_python"]
        predict = [py, str(ROOT / "tools" / "gnm_predict.py"),
                   "--out", str(mocap), "--fps", str(CONFIG["fps"])]
        if demo:
            predict += ["--demo", "--frames", "90"]
        else:
            predict += ["--video", str(video)]

        set_job(job_id, state="running", progress="GNM 拟合头部姿态与表情")
        run(predict, log)

        set_job(job_id, progress="映射 OpenXR -> MMD 表情")
        run([sys.executable, str(ROOT / "tools" / "mocap_retarget.py"),
             "--mocap", str(mocap), "--out", str(retarget)], log)

        set_job(job_id, progress="烘焙骨骼动画与表情到 USDZ")
        run([CONFIG["blender"], "-b", "--python",
             str(ROOT / "tools" / "blender_bake_mocap_usdz.py"), "--",
             "--retarget", str(retarget), "--out", str(usdz)], log)

        if not usdz.exists():
            raise RuntimeError("USDZ 未生成")

        set_job(job_id, state="done", progress="完成",
                usdz_url=f"/mocap/models/{job_id}.usdz",
                demo=demo)
    except Exception as exc:  # noqa: BLE001
        set_job(job_id, state="failed", error=str(exc)[:400])


@app.post("/mocap", dependencies=[Depends(require_access)])
async def mocap(
    video: UploadFile = File(...),
    demo: int = Form(0),
) -> dict:
    data = await video.read()
    if len(data) > sec.max_upload_bytes():
        raise HTTPException(status_code=413, detail="视频超过大小限制")
    job_id = uuid.uuid4().hex[:12]
    jd = WORK / job_id
    jd.mkdir(parents=True, exist_ok=True)
    path = jd / "input.mp4"
    path.write_bytes(data)
    set_job(job_id, state="queued", progress="排队中", created=time.time())
    threading.Thread(target=run_pipeline, args=(job_id, path, bool(demo)), daemon=True).start()
    return {"job_id": job_id}


@app.get("/mocap/jobs/{job_id}", dependencies=[Depends(require_access)])
def status(job_id: str) -> dict:
    if not sec.valid_job_id(job_id):
        raise HTTPException(status_code=404, detail="没有这个任务")
    with LOCK:
        job = JOBS.get(job_id)
    if not job:
        raise HTTPException(status_code=404, detail="没有这个任务")
    return job


@app.delete("/mocap/jobs/{job_id}", dependencies=[Depends(require_access)])
def delete_job_endpoint(job_id: str) -> dict:
    if not sec.delete_job(WORK, JOBS, LOCK, job_id):
        raise HTTPException(status_code=404, detail="没有这个任务")
    return {"deleted": job_id}


@app.get("/mocap/models/{name}", dependencies=[Depends(require_access)])
def model(name: str):
    if not name.endswith(".usdz"):
        raise HTTPException(status_code=404, detail="模型还没生成好")
    job_id = name[:-len(".usdz")]
    if not sec.valid_job_id(job_id):
        raise HTTPException(status_code=404, detail="模型还没生成好")
    path = WORK / job_id / "character.usdz"
    if not path.exists():
        raise HTTPException(status_code=404, detail="模型还没生成好")
    return FileResponse(path, media_type="model/vnd.usdz+zip", filename=name)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8001)
    ap.add_argument("--gnm-python", default=os.environ.get("GNM_PYTHON", sys.executable),
                    help="Python interpreter with google-gnm installed")
    ap.add_argument("--blender", default=os.environ.get("BLENDER", "blender"),
                    help="path to blender.exe")
    ap.add_argument("--fps", type=float, default=25.0)
    args = ap.parse_args()
    CONFIG.update(gnm_python=args.gnm_python, blender=args.blender, fps=args.fps)
    print(f"[gnm-mocap] gnm_python={args.gnm_python} blender={args.blender}")
    import uvicorn
    uvicorn.run(app, host=args.host, port=args.port)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

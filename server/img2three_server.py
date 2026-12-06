"""拍照 → 3D 角色 的最小服务端。

职责只有四件事，跟你手机端的 UI 一一对应：

    POST /generate      收一张 jpg，返回 {"job_id": "..."}
    GET  /jobs/{id}     返回 {"state": "running|done|failed", "progress": "...", "usdz_url": "..."}
    GET  /models/x.usdz 把生成好的模型发回手机

生成那一步不写死：通过 `--generate-cmd` 交给任意能吃的生成器，模板里用
`{image}` 和 `{out}` 两个占位符，例如：

  # 本地 Hunyuan3D-2（需要 24G 显存，租卡最便宜）
  python img2three_server.py --generate-cmd "python run_hunyuan.py {image} {out}"

  # Meshy 官方 SDK / CLI
  python img2three_server.py --generate-cmd "meshy image-to-3d {image} --out {out}"

生成器只要产出一个 .glb / .obj，后面减面、展 UV、投影贴图、绑骨骼、出 USDZ
全部复用仓库里已经跑通的 tools/ 脚本，跟银月走的是同一条链路。

启动：
  python server/img2three_server.py --port 8000 --generate-cmd "python run_hunyuan.py {image} {out}"

依赖：
  pip install fastapi uvicorn python-multipart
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

from fastapi import FastAPI, File, HTTPException, UploadFile
from fastapi.responses import FileResponse

ROOT = Path(__file__).resolve().parent.parent
WORK = Path(os.environ.get("IMG2THREE_WORK", ROOT / "server" / "jobs"))
WORK.mkdir(parents=True, exist_ok=True)

app = FastAPI(title="img2three")

JOBS: dict[str, dict] = {}
LOCK = threading.Lock()
CONFIG = {"generate_cmd": "", "tris": 60000, "tex": 2048, "height": 1.72}


def set_job(job_id: str, **fields) -> None:
    with LOCK:
        JOBS.setdefault(job_id, {})["updated"] = time.time()
        JOBS[job_id].update(fields)


def run_pipeline(job_id: str, image: Path) -> None:
    job_dir = WORK / job_id
    job_dir.mkdir(parents=True, exist_ok=True)
    glb = job_dir / "raw.glb"
    try:
        if not CONFIG["generate_cmd"]:
            raise RuntimeError("没有配置生成器：用 --generate-cmd 指定")

        set_job(job_id, state="running", progress="生成网格中")
        cmd = CONFIG["generate_cmd"].format(image=str(image), out=str(glb))
        proc = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=1800)
        (job_dir / "generate.log").write_text(proc.stdout + "\n" + proc.stderr, encoding="utf-8")
        if not glb.exists():
            raise RuntimeError(f"生成器没有产出 {glb.name}（见 generate.log）")

        python = sys.executable
        set_job(job_id, progress="减面 / 展 UV / 投影贴图")
        subprocess.run(
            [python, str(ROOT / "tools" / "meshy_build_asset.py"), str(glb),
             str(job_dir / "textured.glb"), "--tris", str(CONFIG["tris"]),
             "--tex", str(CONFIG["tex"]), "--height", str(CONFIG["height"]),
             "--tex-out", str(job_dir / "albedo.png")],
            check=True, capture_output=True, text=True, timeout=1800,
        )

        set_job(job_id, progress="绑骨骼 / 烘焙 Idle / 打包 USDZ")
        subprocess.run(
            [python, str(ROOT / "tools" / "skin_mesh_usdz.py"),
             "--glb", str(job_dir / "textured.glb"),
             "--tex", str(job_dir / "albedo.png"),
             "--out", str(job_dir / "character.usdz"),
             "--height", str(CONFIG["height"])],
            check=True, capture_output=True, text=True, timeout=1800,
        )

        set_job(job_id, state="done", progress="完成",
                usdz_url=f"/models/{job_id}.usdz")
    except Exception as exc:  # noqa: BLE001
        set_job(job_id, state="failed", error=str(exc)[:300])


@app.post("/generate")
async def generate(photo: UploadFile = File(...)) -> dict:
    job_id = uuid.uuid4().hex[:12]
    job_dir = WORK / job_id
    job_dir.mkdir(parents=True, exist_ok=True)
    image = job_dir / "input.jpg"
    image.write_bytes(await photo.read())
    set_job(job_id, state="queued", progress="排队中", created=time.time())
    threading.Thread(target=run_pipeline, args=(job_id, image), daemon=True).start()
    return {"job_id": job_id}


@app.get("/jobs/{job_id}")
def job_status(job_id: str) -> dict:
    with LOCK:
        job = JOBS.get(job_id)
    if not job:
        raise HTTPException(status_code=404, detail="没有这个任务")
    return job


@app.get("/models/{name}")
def model_file(name: str):
    job_id = name.replace(".usdz", "")
    path = WORK / job_id / "character.usdz"
    if not path.exists():
        raise HTTPException(status_code=404, detail="模型还没生成好")
    return FileResponse(path, media_type="model/vnd.usdz+zip", filename=name)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8000)
    ap.add_argument("--generate-cmd", default=os.environ.get("IMG2THREE_CMD", ""))
    ap.add_argument("--tris", type=int, default=60000)
    ap.add_argument("--tex", type=int, default=2048)
    ap.add_argument("--height", type=float, default=1.72)
    args = ap.parse_args()

    CONFIG.update(generate_cmd=args.generate_cmd, tris=args.tris,
                  tex=args.tex, height=args.height)
    if not args.generate_cmd:
        print("警告：没配 --generate-cmd，/generate 会直接失败。")

    import uvicorn

    uvicorn.run(app, host=args.host, port=args.port)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
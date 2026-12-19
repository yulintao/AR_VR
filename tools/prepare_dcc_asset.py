"""下载并归一化正式 DCC 角色资产，供 skin_mesh_usdz.py 使用。

来源：WaifuAI Aurora（CC0 1.0），rigged 70k 版本，带内嵌贴图。
CI 会自动下载一次并缓存到 assets/dcc/，后续复用。
"""

from __future__ import annotations

import argparse
import urllib.request
from pathlib import Path

import numpy as np
import trimesh
from PIL import Image, ImageEnhance, ImageFilter

URL = "https://huggingface.co/datasets/WaifuAI/aurora/resolve/main/Aurora-rigged-70k.glb"
CACHE = Path("assets/dcc/aurora-rigged-70k.glb")
OUT_GLB = Path("build/dcc/aurora.glb")
OUT_TEX = Path("build/dcc/aurora.png")
TARGET_HEIGHT = 1.72


def _download() -> None:
    if CACHE.exists() and CACHE.stat().st_size > 1024 * 1024:
        return
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    print(f"[dcc] downloading {URL}")
    with urllib.request.urlopen(URL, timeout=300) as resp:
        data = resp.read()
    if len(data) < 1024 * 1024:
        raise SystemExit(f"[dcc] download too small: {len(data)} bytes")
    CACHE.write_bytes(data)
    print(f"[dcc] cached {CACHE} ({len(data) // 1024 // 1024} MB)")


def _largest_mesh(loaded) -> trimesh.Trimesh:
    if isinstance(loaded, trimesh.Scene):
        candidates = [g for g in loaded.geometry.values() if len(g.vertices) > 0]
        if not candidates:
            raise SystemExit("[dcc] scene has no mesh")
        return max(candidates, key=lambda g: len(g.vertices))
    return loaded


def prepare() -> tuple[Path, Path]:
    """返回 (归一化后的 GLB, 提取出来的贴图 PNG)。"""
    _download()
    mesh = _largest_mesh(trimesh.load(str(CACHE), force="scene"))

    material = getattr(mesh.visual, "material", None)
    tex = getattr(material, "baseColorTexture", None)
    if tex is None:
        raise SystemExit("[dcc] mesh has no baseColorTexture")
    if not isinstance(tex, Image.Image):
        tex = Image.open(tex) if hasattr(tex, "read") else Image.fromarray(np.asarray(tex))

    # 原图整体偏灰白，蕾丝和发丝细节在 AR 环境光下会被冲淡。
    # 轻度提饱和/对比再锐化，保留粉紫主色，不把皮肤推成橙色。
    tex = tex.convert("RGB")
    tex = ImageEnhance.Color(tex).enhance(1.16)
    tex = ImageEnhance.Contrast(tex).enhance(1.07)
    tex = tex.filter(ImageFilter.UnsharpMask(radius=1.2, percent=50, threshold=3))

    uv = getattr(mesh.visual, "uv", None)
    if uv is None:
        raise SystemExit("[dcc] mesh has no UV")

    # 归一化：脚底 y=0，身高 1.72 m，x/z 居中，面朝 +Z
    v = np.asarray(mesh.vertices, dtype=np.float64)
    min_y = float(v[:, 1].min())
    height = float(v[:, 1].max() - min_y) or 1.0
    v = (v - np.array([0.0, min_y, 0.0])) * (TARGET_HEIGHT / height)
    cx = (float(v[:, 0].min()) + float(v[:, 0].max())) / 2.0
    cz = (float(v[:, 2].min()) + float(v[:, 2].max())) / 2.0
    v[:, 0] -= cx
    v[:, 2] -= cz
    mesh.vertices = v

    from trimesh.visual import TextureVisuals
    from trimesh.visual.material import PBRMaterial

    mesh.visual = TextureVisuals(
        uv=uv,
        material=PBRMaterial(baseColorTexture=tex.convert("RGB")),
    )

    OUT_GLB.parent.mkdir(parents=True, exist_ok=True)
    OUT_TEX.parent.mkdir(parents=True, exist_ok=True)
    tex.save(OUT_TEX)
    mesh.export(str(OUT_GLB))
    print(f"[dcc] prepared {OUT_GLB} ({len(mesh.faces)} faces), {OUT_TEX}")
    return OUT_GLB, OUT_TEX


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.parse_args()
    prepare()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

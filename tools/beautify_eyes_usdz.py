"""唯美动人眼眸：修复目光遮挡 + 增强虹膜贴图。

根因：
  目光 材质（tex_08.png，只有菱形高光有 alpha，其余 RGB 全黑）opacity 被硬编码为 1.0，
  于是一整块不透明黑片盖住了下面的 目 虹膜（tex_07.png），眼睛看起来只剩两条黑缝和两个白点。
  把 目光.opacity 接到 tex_08.png 的 alpha 后，薄荷绿虹膜立刻显露。

增强：
  在保留银月原本「四枚银白菱形雪花 + 星点」花纹的前提下，重绘 tex_07.png：
    - 深青绿外缘（limbal ring）→ 翡翠绿 → 下部月光薄荷高光的径向渐变
    - 细腻放射状虹膜纹理 + 上眼睑投影，增加眼睛深邃感
    - 中央柔化瞳孔 + 晶莹高光，让眼眸更水润动人
  并给 目 材质加轻微自发光（emissiveColor），在暗环境/阴影下依然清亮。

用法：
  python tools/beautify_eyes_usdz.py            # 正式修改 USDZ（幂等）
  python tools/beautify_eyes_usdz.py --preview  # 只输出增强后的 tex_07 到 tex_check/
"""
from __future__ import annotations

import argparse
import shutil
import tempfile
import zipfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter
from pxr import Sdf, Usd, UsdShade

MAIN = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
TEXCHECK = Path(r"E:/code/AR_VR/ios/DeskIsleAR/tex_check")
IRIS_TEX = "tex_07.png"
HIGHLIGHT_TEX = "tex_08.png"
SIZE = 512


def enhance_iris(src: Image.Image) -> Image.Image:
    orig = np.array(src.convert("RGBA").resize((SIZE, SIZE))).astype(np.float32)
    rgb = orig[:, :, :3]
    yy, xx = np.mgrid[0:SIZE, 0:SIZE].astype(np.float32)
    u = (xx + 0.5) / SIZE * 2.0 - 1.0
    v = (yy + 0.5) / SIZE * 2.0 - 1.0  # +v downward
    r = np.sqrt(u * u + v * v)
    ang = np.arctan2(v, u)

    # 1) 提取原图的银白菱形花纹（亮度高且低饱和），保留角色辨识度
    mx = rgb.max(axis=2)
    mn = rgb.min(axis=2)
    lum = rgb.mean(axis=2)
    sat = mx - mn
    motif = np.clip((lum - 150.0) / 90.0, 0.0, 1.0) * np.clip(1.0 - sat / 90.0, 0.0, 1.0)
    motif = np.array(
        Image.fromarray((motif * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(0.6))
    ).astype(np.float32) / 255.0
    # 提取原图的青色星点（细碎高亮点）
    sparkle = np.clip((rgb[:, :, 1] - 150.0) / 90.0, 0.0, 1.0) * (r < 0.88)
    sparkle = np.array(
        Image.fromarray((sparkle * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(0.5))
    ).astype(np.float32) / 255.0

    # 2) 径向渐变底色：深青绿外缘 -> 翡翠 -> 月光薄荷
    limbal = np.clip((r - 0.74) / 0.12, 0.0, 1.0)          # 外缘暗环
    inner = np.clip(1.0 - r / 0.92, 0.0, 1.0)              # 中心亮度
    lower = np.clip((v + 0.15) / 0.9, 0.0, 1.0)            # 下部更亮（月光）
    upper_shadow = np.clip((-v - 0.05) / 0.85, 0.0, 1.0)   # 上眼睑投影

    deep = np.array([8.0, 42.0, 42.0], dtype=np.float32)
    mid = np.array([26.0, 152.0, 126.0], dtype=np.float32)
    glow = np.array([152.0, 244.0, 214.0], dtype=np.float32)

    base = deep[None, None, :] * (1.0 - inner[:, :, None]) + mid[None, None, :] * inner[:, :, None]
    base = base * (1.0 - 0.55 * lower[:, :, None]) + glow[None, None, :] * (0.55 * lower[:, :, None])
    base *= (1.0 - 0.55 * upper_shadow[:, :, None])
    base *= (1.0 - 0.78 * limbal[:, :, None])

    # 3) 放射状虹膜纤维（细密、柔和）
    fibers = 0.5 + 0.5 * np.sin(ang * 48.0 + np.sin(ang * 11.0) * 1.7)
    fibers *= 0.5 + 0.5 * np.sin(ang * 97.0 - r * 6.0)
    fiber_ring = np.clip((r - 0.16) / 0.15, 0.0, 1.0) * np.clip((0.86 - r) / 0.15, 0.0, 1.0)
    base += (fibers * fiber_ring * 22.0)[:, :, None] * np.array([0.5, 1.0, 0.85], dtype=np.float32)

    # 4) 中央柔化瞳孔（略竖长的椭圆，衬托菱形花纹）
    pr = np.sqrt((u / 0.16) ** 2 + (v / 0.20) ** 2)
    pupil = np.clip((1.0 - pr) / 0.35, 0.0, 1.0)
    base = base * (1.0 - 0.68 * pupil[:, :, None]) + np.array([4.0, 18.0, 20.0], dtype=np.float32) * (0.68 * pupil[:, :, None])

    # 5) 叠加原图银白菱形雪花 + 柔和辉光 + 星点
    motif_glow = np.array(
        Image.fromarray((motif * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(6.0))
    ).astype(np.float32) / 255.0
    base += (motif_glow * 34.0)[:, :, None] * np.array([0.75, 1.0, 0.95], dtype=np.float32)
    silver = np.array([232.0, 250.0, 255.0], dtype=np.float32)
    base = base * (1.0 - motif[:, :, None]) + silver[None, None, :] * motif[:, :, None]
    base += (sparkle * 75.0)[:, :, None] * np.array([0.8, 1.0, 1.0], dtype=np.float32)

    # 6) 主高光：左上大圆高光 + 右下小星点（水润眼眸的灵魂）
    h1 = np.exp(-(((u + 0.34) / 0.11) ** 2 + ((v + 0.30) / 0.08) ** 2))
    h2 = np.exp(-(((u - 0.36) / 0.055) ** 2 + ((v - 0.30) / 0.045) ** 2))
    hl = np.clip(h1 * 0.9 + h2 * 0.65, 0.0, 1.0)
    base = base * (1.0 - hl[:, :, None]) + np.array([255.0, 255.0, 255.0], dtype=np.float32) * hl[:, :, None]

    out = orig.copy()
    out[:, :, :3] = np.clip(base, 0, 255)
    out[:, :, 3] = 255.0
    return Image.fromarray(out.astype(np.uint8), "RGBA")


def wire_eye_materials(stage: Usd.Stage) -> None:
    for m in stage.Traverse():
        if not m.IsA(UsdShade.Material):
            continue
        name = m.GetPath().name
        bsdf = tex = None
        for sh in m.GetChildren():
            if sh.IsA(UsdShade.Shader):
                s = UsdShade.Shader(sh)
                if s.GetShaderId() == "UsdPreviewSurface":
                    bsdf = s
                elif s.GetShaderId() == "UsdUVTexture":
                    tex = s
        if not bsdf or not tex:
            continue
        if name == "目光":
            # 高光层透明化：只显示菱形高光，不再遮挡虹膜
            aout = tex.GetOutput("a") or tex.CreateOutput("a", Sdf.ValueTypeNames.Float)
            bsdf.GetInput("opacity").ConnectToSource(aout)
            print("目光.opacity -> tex_08.a")
        elif name == "目":
            # 虹膜轻微自发光：暗环境下依然清亮动人
            em = bsdf.GetInput("emissiveColor")
            if em:
                em.ConnectToSource(tex.GetOutput("rgb"))
            strength = bsdf.GetInput("emissiveStrength")
            if strength:
                strength.Set(0.45)
            bsdf.GetInput("roughness").Set(0.28)
            print("目.emissiveColor -> tex_07.rgb (0.45), roughness 0.28")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--preview", action="store_true")
    args = ap.parse_args()

    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        with zipfile.ZipFile(MAIN) as z:
            names = z.namelist()
            z.extractall(td)
        src = td / "textures" / IRIS_TEX
        enhanced = enhance_iris(Image.open(src))
        if args.preview:
            TEXCHECK.mkdir(parents=True, exist_ok=True)
            enhanced.save(TEXCHECK / "tex_07_beauty.png")
            print("preview ->", TEXCHECK / "tex_07_beauty.png")
            return
        enhanced.save(src, optimize=False)

        stage = Usd.Stage.Open(str(td / "anastasia.usdc"))
        wire_eye_materials(stage)
        stage.GetRootLayer().Save()

        out_tmp = td / "out.usdz"
        ordered = ["anastasia.usdc"] + [n for n in names if n != "anastasia.usdc"]
        with zipfile.ZipFile(out_tmp, "w", zipfile.ZIP_STORED) as z:
            for n in ordered:
                z.write(td / n, n)
        shutil.copyfile(out_tmp, MAIN)
        print("written", MAIN, MAIN.stat().st_size)


if __name__ == "__main__":
    main()

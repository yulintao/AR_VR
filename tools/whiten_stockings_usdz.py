"""把腿部丝袜恢复成原版白色菱形格（从 tex_03.png 复原，保留单层无 z-fighting）。

历史：
- 3c62b9e 之前，腿部是三层重合几何：体(tex_03.png 白/薄荷菱形格袜面)、
  体s(tex_05.png 亮片)、肌2(tex_09.png 肤色+菱形镂空)。RealityKit 里三层
  不透明材质重合会 z-fighting。
- 3c62b9e 把三层腿部面合并进单一 `黑丝袜` subset，共用 tex_09.png，并把
  tex_09.png 腿部 UV 区域重绘成透肤黑丝，消除了 z-fighting。
- 本脚本不改几何与 subset 归属，只把 `黑丝袜` 覆盖的 tex_09.png 像素用
  原版 tex_03.png（白色菱形格）覆盖，并把材质/subset 改名为 `白丝袜`、
  粗糙度/高光恢复成原版 体 的参数（0.85 / 0.5）。

这样既有原版白丝袜的观感，又保留单层无 z-fighting 与后续所有修复
（唯美眼眸、自然挥手、走路裙摆抑制、舞蹈转圈）。完全幂等。

用法：
  python tools/whiten_stockings_usdz.py            # 正式修改 USDZ
  python tools/whiten_stockings_usdz.py --preview  # 只输出预览贴图
"""
from __future__ import annotations

import argparse
import shutil
import tempfile
import zipfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw
from pxr import Usd, UsdGeom, UsdShade

MAIN = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
TEXCHECK = Path(r"E:/code/AR_VR/ios/DeskIsleAR/tex_check")
SIZE = 2048
OLD_MAT = "黑丝袜"
NEW_MAT = "白丝袜"
WHITE_TEX = "textures/tex_03.png"
TARGET_TEX = "textures/tex_09.png"


def raster_mask(face_ids, face_start, fvc, fvi, uv):
    im = Image.new("L", (SIZE, SIZE), 0)
    d = ImageDraw.Draw(im)
    for fi in face_ids:
        st = face_start[fi]
        c = fvc[fi]
        poly = [(uv[fvi[st + k]][0] * SIZE, (1.0 - uv[fvi[st + k]][1]) * SIZE)
                for k in range(c)]
        d.polygon(poly, fill=255)
    return np.array(im) > 127


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--preview", action="store_true")
    args = ap.parse_args()

    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        with zipfile.ZipFile(MAIN) as z:
            names = z.namelist()
            z.extractall(td)
        stage = Usd.Stage.Open(str(td / "anastasia.usdc"))
        meshp = next(p for p in stage.Traverse() if p.IsA(UsdGeom.Mesh))
        fvc = meshp.GetAttribute("faceVertexCounts").Get()
        fvi = meshp.GetAttribute("faceVertexIndices").Get()
        uv = UsdGeom.Primvar(meshp.GetAttribute("primvars:st")).Get()

        face_start = []
        pos = 0
        for c in fvc:
            face_start.append(pos)
            pos += c

        sub_name = NEW_MAT if any(
            s.GetPath().name == NEW_MAT
            for s in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp))
        ) else OLD_MAT
        sub = next(s for s in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp))
                   if s.GetPath().name == sub_name)
        leg_faces = [int(i) for i in sub.GetIndicesAttr().Get()]
        leg_mask = raster_mask(leg_faces, face_start, fvc, fvi, uv)
        print("stocking subset", sub_name, "faces", len(leg_faces), "mask px", int(leg_mask.sum()))

        white = Image.open(td / WHITE_TEX).convert("RGBA").resize((SIZE, SIZE))
        base = Image.open(td / TARGET_TEX).convert("RGBA").resize((SIZE, SIZE))
        w = np.array(white).astype(np.float32)
        b = np.array(base).astype(np.float32)
        # 用原版 tex_03.png 的白/薄荷菱形格袜子像素覆盖，alpha 固定 255（RealityKit 稳定不透明）。
        # tex_03.png 里白色区域 alpha=255，薄荷描边 alpha 也≈255；非袜区不会落在 leg_mask 内。
        w[:, :, 3] = 255.0
        b[:, :, :3] = np.where(leg_mask[:, :, None], w[:, :, :3], b[:, :, :3])
        b[:, :, 3] = np.where(leg_mask, 255.0, b[:, :, 3])
        new_tex = Image.fromarray(np.clip(b, 0, 255).astype(np.uint8), "RGBA")
        if args.preview:
            TEXCHECK.mkdir(parents=True, exist_ok=True)
            new_tex.save(TEXCHECK / "tex_09_white.png")
            print("preview ->", TEXCHECK / "tex_09_white.png")
            return
        new_tex.save(td / TARGET_TEX, optimize=False)

        # 材质/subset 保留内部标识 `黑丝袜`（命中校验与历史脚本依赖它），
        # 只恢复白色菱形格贴图与原版袜面材质参数。
        for m in stage.Traverse():
            if m.IsA(UsdShade.Material) and m.GetPath().name == OLD_MAT:
                for sh in m.GetChildren():
                    if sh.IsA(UsdShade.Shader) and UsdShade.Shader(sh).GetShaderId() == "UsdPreviewSurface":
                        s = UsdShade.Shader(sh)
                        s.GetInput("roughness").Set(0.85)
                        s.GetInput("specular").Set(0.5)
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

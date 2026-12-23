"""把半透明黑丝袜调淡（保留菱形暗纹与丝质光泽）。

当前 tex_09.png 的腿部区域已经由 black_stockings_usdz.py 重绘成
  out = SKIN*(1-d) + FABRIC*d + gloss
其中 FABRIC≈[9,8,12] 近黑、d≈0.7~0.95，观感偏浓黑。
本脚本从现有像素反推覆盖度 d，再按 DARKEN_FACTOR 降低 d、
把 FABRIC 提亮到烟灰紫，得到更淡、更透肤的「淡黑丝」，
并同步微调 黑丝袜 材质高光。完全幂等，可反复微调参数。

用法：
  python tools/lighten_stockings_usdz.py            # 正式修改 USDZ
  python tools/lighten_stockings_usdz.py --preview  # 只输出预览贴图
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
TEX_NAME = "tex_09.png"
STOCKING_MAT = "黑丝袜"

SKIN = np.array([255.0, 213.0, 198.0], dtype=np.float32)
FABRIC_DARK = np.array([9.0, 8.0, 12.0], dtype=np.float32)
FABRIC_LIGHT = np.array([46.0, 40.0, 52.0], dtype=np.float32)  # 烟灰紫，更淡更透肤
DARKEN_FACTOR = 0.56   # 覆盖度保留比例：越小越淡
GLOSS_KEEP = 0.85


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


def lighten(src: Image.Image, leg_mask: np.ndarray) -> Image.Image:
    a = np.array(src.convert("RGBA").resize((SIZE, SIZE))).astype(np.float32)
    rgb = a[:, :, :3]
    # 用红通道反推原覆盖度 d（SKIN.r=255, FABRIC_DARK.r=9，光泽最多 +22 已并入误差）
    d_cur = np.clip((SKIN[0] - rgb[:, :, 0]) / (SKIN[0] - FABRIC_DARK[0]), 0.0, 1.0)
    # 只处理腿部遮罩内、且确实是丝袜覆盖的像素（排除肤色与银白菱形高光）
    is_skin = np.abs(rgb[:, :, 0] - SKIN[0]) < 10
    is_silver = (rgb[:, :, 1] > 215) & (rgb[:, :, 2] > 220)
    stocking = leg_mask & (~is_skin) & (~is_silver) & (d_cur > 0.02)

    d_new = d_cur * DARKEN_FACTOR
    # 保留原丝质高光里的亮部：从原像素里减去按旧 d 预测的底色
    predicted_old = SKIN[None, None, :] * (1.0 - d_cur[:, :, None]) + FABRIC_DARK[None, None, :] * d_cur[:, :, None]
    gloss = np.clip(rgb - predicted_old, 0.0, 40.0) * GLOSS_KEEP
    out = SKIN[None, None, :] * (1.0 - d_new[:, :, None]) + FABRIC_LIGHT[None, None, :] * d_new[:, :, None] + gloss

    res = a.copy()
    res[:, :, :3] = np.where(stocking[:, :, None], np.clip(out, 0, 255), rgb)
    return Image.fromarray(np.clip(res, 0, 255).astype(np.uint8), "RGBA")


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
        mesh = UsdGeom.Mesh(meshp)
        fvc = mesh.GetFaceVertexCountsAttr().Get()
        fvi = mesh.GetFaceVertexIndicesAttr().Get()
        uv = UsdGeom.Primvar(meshp.GetAttribute("primvars:st")).Get()

        face_start = []
        pos = 0
        for c in fvc:
            face_start.append(pos)
            pos += c

        sub = next(s for s in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp))
                   if s.GetPath().name == STOCKING_MAT)
        leg_faces = [int(i) for i in sub.GetIndicesAttr().Get()]
        leg_mask = raster_mask(leg_faces, face_start, fvc, fvi, uv)
        print("stocking faces", len(leg_faces), "mask px", int(leg_mask.sum()))

        new_tex = lighten(Image.open(td / "textures" / TEX_NAME), leg_mask)
        if args.preview:
            TEXCHECK.mkdir(parents=True, exist_ok=True)
            new_tex.save(TEXCHECK / "tex_09_light.png")
            print("preview ->", TEXCHECK / "tex_09_light.png")
            return
        new_tex.save(td / "textures" / TEX_NAME, optimize=False)

        for m in stage.Traverse():
            if m.IsA(UsdShade.Material) and m.GetPath().name == STOCKING_MAT:
                for sh in m.GetChildren():
                    if sh.IsA(UsdShade.Shader) and UsdShade.Shader(sh).GetShaderId() == "UsdPreviewSurface":
                        s = UsdShade.Shader(sh)
                        s.GetInput("roughness").Set(0.62)
                        s.GetInput("specular").Set(0.45)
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

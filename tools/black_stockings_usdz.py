"""把腿部袜子替换成半透明黑丝袜。

原始 MMD 模型里腿部是三层完全重合的几何：
  体   (tex_03.png, 白/薄荷色菱形格袜面)
  体s  (tex_05.png, 亮片点缀)
  肌2  (tex_09.png, 肤色 + 袜子镂空区 + 淡紫光泽)
在 RealityKit 里三层都是不透明材质，重合面会 z-fighting，看上去是浅色袜子。

本脚本：
1. 把 tex_09.png 左侧腿部 UV 区域里的袜子镂空区重绘成「透肤黑丝」：
   肤色透出 + 黑色丝袜覆盖 + 菱形网格更黑 + 原 alpha 光泽做丝质高光，
   并把 alpha 置为 255（不透明），保证任何渲染器下都稳定显示。
2. 新建独立材质 `黑丝袜`（复用 tex_09.png），把肌2 腿部的 2126 个面移进去。
3. 删除 `体` / `体s` 上与腿部重合的那 2126 个面，消除 z-fighting 与浅色袜面。
4. 重新打包 USDZ（ZIP_STORED），动画/骨骼/形态键/其他贴图完全保留。

用法：
  python tools/black_stockings_usdz.py            # 正式修改 USDZ
  python tools/black_stockings_usdz.py --preview  # 只输出重绘贴图到 tex_check/
"""
from __future__ import annotations

import argparse
import os
import shutil
import tempfile
import zipfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter
from pxr import Gf, Sdf, Usd, UsdGeom, UsdShade, Vt

MAIN = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
TEXCHECK = Path(r"E:/code/AR_VR/ios/DeskIsleAR/tex_check")

SIZE = 2048
SKIN = np.array([255.0, 213.0, 198.0], dtype=np.float32)
FABRIC = np.array([9.0, 8.0, 12.0], dtype=np.float32)  # 近黑，略偏冷
NEW_MAT = "黑丝袜"
NEW_SUB = "黑丝袜"
SRC_MAT = "肌2"
COIN_MATS = ("体", "体s")
TEX_NAME = "tex_09.png"


def face_centers(points, fvc, fvi):
    centers = []
    pos = 0
    for c in fvc:
        x = y = z = 0.0
        for k in range(pos, pos + c):
            p = points[fvi[k]]
            x += p[0]; y += p[1]; z += p[2]
        centers.append((x / c, y / c, z / c))
        pos += c
    return centers


def key(p):
    return (round(p[0], 2), round(p[1], 2), round(p[2], 2))


def subset_map(stage, meshp):
    subs = {}
    for s in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp)):
        b = UsdShade.MaterialBindingAPI(s).ComputeBoundMaterial()
        mat = str(b[0].GetPath()).split("/")[-1] if b and b[0] else s.GetPath().name
        subs[mat] = s
    return subs


def raster_leg_mask(face_ids, face_start, fvc, fvi, uv):
    im = Image.new("L", (SIZE, SIZE), 0)
    d = ImageDraw.Draw(im)
    for fi in face_ids:
        st = face_start[fi]
        c = fvc[fi]
        poly = [(uv[fvi[st + k]][0] * SIZE, (1.0 - uv[fvi[st + k]][1]) * SIZE)
                for k in range(c)]
        d.polygon(poly, fill=255)
    return np.array(im) > 127


def repaint_stockings(src_path: Path, leg_mask: np.ndarray) -> Image.Image:
    """把 leg_mask 内袜子镂空区重绘成透肤黑丝，返回新图。"""
    im = Image.open(src_path).convert("RGBA")
    if im.size != (SIZE, SIZE):
        im = im.resize((SIZE, SIZE))
    a = np.array(im).astype(np.float32)
    rgb = a[:, :, :3]
    alpha = a[:, :, 3]

    # 袜子区域 = 腿部 UV 区域里 alpha 不是完全不透明的部分（镂空区）。
    stocking = leg_mask & (alpha < 250)
    # 细线检测：桃色像素里“细”的部分（菱形网格/花纹）vs “粗”的色块（透肤区）。
    peach = (rgb[:, :, 0] > rgb[:, :, 2] + 8.0)
    peach_img = Image.fromarray((peach * 255).astype(np.uint8))
    eroded = peach_img.filter(ImageFilter.MinFilter(9))       # 去掉细线
    thick = eroded.filter(ImageFilter.MaxFilter(9))           # 粗块恢复
    thin = peach & ~(np.array(thick) > 127)
    lavender = ~peach

    # 把粗块/透肤区边界柔化，避免原图硬边像素块在黑色底上显得像马赛克。
    thick_f = np.array(thick.filter(ImageFilter.GaussianBlur(5.0))).astype(np.float32) / 255.0
    thin_f = np.array(
        Image.fromarray((thin * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(0.8))
    ).astype(np.float32) / 255.0
    lavender_f = np.clip(1.0 - thick_f - thin_f, 0.0, 1.0)

    # 覆盖度 d：越大越黑、越不透肤。
    d = 0.88 * lavender_f + 0.70 * thick_f + 0.97 * thin_f
    d = d / np.maximum(lavender_f + thick_f + thin_f, 1e-4)

    # 原 alpha 的灰度光泽（袜子区里 alpha 0..~90）→ 丝质高光。
    sheen = np.clip(alpha / 90.0, 0.0, 1.0)
    sheen = np.array(
        Image.fromarray((sheen * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(1.0))
    ).astype(np.float32) / 255.0
    d = d - sheen * 0.14
    gloss = sheen[:, :, None] * np.array([22.0, 24.0, 32.0], dtype=np.float32)

    out = SKIN[None, None, :] * (1.0 - d[:, :, None]) + FABRIC[None, None, :] * d[:, :, None]
    out = out + gloss

    res = a.copy()
    res[:, :, :3] = np.where(stocking[:, :, None], np.clip(out, 0, 255), rgb)
    res[:, :, 3] = np.where(stocking, 255.0, alpha)
    return Image.fromarray(np.clip(res, 0, 255).astype(np.uint8), "RGBA")


def copy_material(stage, src_name: str, dst_name: str) -> str:
    """把现有材质子树整棵复制成新材质，返回新材质路径。"""
    mats = [p for p in stage.Traverse() if p.IsA(UsdShade.Material) and p.GetPath().name == src_name]
    if not mats:
        raise RuntimeError(f"missing material {src_name}")
    src_path = mats[0].GetPath()
    dst_path = src_path.GetParentPath().AppendChild(dst_name)
    if stage.GetPrimAtPath(dst_path):
        stage.RemovePrim(dst_path)
    layer = stage.GetRootLayer()
    Sdf.CopySpec(layer, src_path, layer, dst_path)
    return str(dst_path)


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
        points = mesh.GetPointsAttr().Get()
        fvc = mesh.GetFaceVertexCountsAttr().Get()
        fvi = mesh.GetFaceVertexIndicesAttr().Get()
        uv = UsdGeom.Primvar(meshp.GetAttribute("primvars:st")).Get()
        centers = face_centers(points, fvc, fvi)

        face_start = []
        pos = 0
        for c in fvc:
            face_start.append(pos)
            pos += c

        subs = subset_map(stage, meshp)
        src = subs[SRC_MAT]
        src_faces = [int(i) for i in src.GetIndicesAttr().Get()]

        # 腿部面 = 与 体 重合的那批肌2面（2126 个）
        ti_keys = {key(centers[int(i)]) for i in subs["体"].GetIndicesAttr().Get()}
        leg_faces = [fi for fi in src_faces if key(centers[fi]) in ti_keys]
        print(f"腿部重合面: {len(leg_faces)} / 肌2 总面 {len(src_faces)}")

        leg_mask = raster_leg_mask(leg_faces, face_start, fvc, fvi, uv)
        new_tex = repaint_stockings(td / "textures" / TEX_NAME, leg_mask)
        if args.preview:
            TEXCHECK.mkdir(parents=True, exist_ok=True)
            new_tex.save(TEXCHECK / "tex_09_black.png")
            Image.fromarray((leg_mask * 255).astype(np.uint8)).save(TEXCHECK / "mask_leg.png")
            print("preview ->", TEXCHECK / "tex_09_black.png")
            return
        new_tex.save(td / "textures" / TEX_NAME, optimize=False)

        # 1) 新建材质 黑丝袜（复制 肌2 的 shader 树）
        new_mat_path = copy_material(stage, SRC_MAT, NEW_MAT)
        new_mat_prim = stage.GetPrimAtPath(new_mat_path)
        # 调整袜子材质参数：更顺滑的丝质高光
        for sp in stage.Traverse():
            if sp.IsA(UsdShade.Shader) and sp.GetPath().HasPrefix(new_mat_prim.GetPath()):
                sh = UsdShade.Shader(sp)
                if sh.GetShaderId() == "UsdPreviewSurface":
                    r = sh.GetInput("roughness")
                    if r:
                        r.Set(0.55)
                    s = sh.GetInput("specular")
                    if s:
                        s.Set(0.6)

        # 2) 新建 GeomSubset 并绑定新材质
        sub_path = meshp.GetPath().AppendChild(NEW_SUB)
        new_sub = UsdGeom.Subset.Define(stage, sub_path)
        new_sub.CreateElementTypeAttr().Set("face")
        new_sub.CreateFamilyNameAttr().Set("materialBind")
        new_sub.CreateIndicesAttr().Set(Vt.IntArray(leg_faces))
        UsdShade.MaterialBindingAPI.Apply(new_sub.GetPrim()).Bind(UsdShade.Material(new_mat_prim))

        # 3) 从 肌2 移除腿部面
        leg_set = set(leg_faces)
        src.GetIndicesAttr().Set(Vt.IntArray([fi for fi in src_faces if fi not in leg_set]))
        print("肌2 保留:", len([fi for fi in src_faces if fi not in leg_set]))

        # 4) 从 体 / 体s 摘除与腿部重合的面，并并入 黑丝袜
        #    （不能留空：网格有默认材质绑定 颜，未归属任何 subset 的面会变成脸贴图；
        #     这些重合面与原腿部面 UV 完全一致，并入同材质后重合绘制结果相同，无视觉差异）
        leg_keys = {key(centers[fi]) for fi in leg_faces}
        all_stocking_faces = list(leg_faces)
        for name in COIN_MATS:
            s = subs[name]
            idx = [int(i) for i in s.GetIndicesAttr().Get()]
            keep = [i for i in idx if key(centers[i]) not in leg_keys]
            moved = [i for i in idx if key(centers[i]) in leg_keys]
            all_stocking_faces.extend(moved)
            s.GetIndicesAttr().Set(Vt.IntArray(keep))
            print(f"{name} 移出重合腿面: {len(moved)}，保留 {len(keep)}")
        new_sub.GetIndicesAttr().Set(Vt.IntArray(all_stocking_faces))
        print(f"黑丝袜 面数: {len(all_stocking_faces)}")

        # 5) 保存并重新打包 USDZ
        stage.GetRootLayer().Save()

        out_tmp = td / "out.usdz"
        # 保持原包顺序：anastasia.usdc 在最前，其余按原顺序
        ordered = ["anastasia.usdc"] + [n for n in names if n != "anastasia.usdc"]
        with zipfile.ZipFile(out_tmp, "w", zipfile.ZIP_STORED) as z:
            for n in ordered:
                z.write(td / n, n)
        shutil.copyfile(out_tmp, MAIN)
        print("written", MAIN, MAIN.stat().st_size)


if __name__ == "__main__":
    main()

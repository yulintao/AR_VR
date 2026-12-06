"""从已有 albedo 图集烘焙 normal + roughness（无外部依赖，纯图像推导）。

思路：真实法线（normal map）最好由 PBR 管线导出；这里没有，就用 albedo 的
高频亮度当作“微起伏高度场”，做成切线空间法线，只作用在布料/身体区域，
脸部和眼皮强度压到很低，避免把五官糊成浮雕。

用法：
  python tools/bake_pbr_maps.py --atlas assets/meshy/yinyue-atlas.png \
      --normal build/meshy6/atlas-normal.png --rough build/meshy6/atlas-rough.png
"""
from __future__ import annotations

import argparse

import numpy as np
from PIL import Image, ImageFilter

ATLAS = 4096
# 图集里的区块（x0, y0, x1, y1，行 0 在上）与对应的法线强度
R_FACE = (0, 3072, 737, 4096)
R_HAIR = (1100, 3072, 2100, 4096)
R_SKIN = (2150, 3072, 2200, 3122)
R_EAR = (2250, 3072, 2400, 3200)
R_CLOTH = (2450, 3072, 2650, 3272)
R_LID = (2700, 3072, 2900, 3272)

STRENGTH = {"body": 1.0, "hair": 0.42, "face": 0.06, "skin": 0.10, "ear": 0.18, "cloth": 0.55, "lid": 0.0}
ROUGH_BASE = {"body": 0.86, "hair": 0.52, "face": 0.62, "skin": 0.58, "ear": 0.60, "cloth": 0.90, "lid": 0.55}


def rect_mask(shape, rect):
    m = np.zeros(shape, np.float32)
    x0, y0, x1, y1 = rect
    m[y0:y1, x0:x1] = 1.0
    return m


def gauss(a, sigma):
    from scipy.ndimage import gaussian_filter
    return gaussian_filter(a.astype(np.float32), sigma, mode="nearest")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--atlas", default="assets/meshy/yinyue-atlas.png")
    ap.add_argument("--normal", default="build/meshy6/atlas-normal.png")
    ap.add_argument("--rough", default="build/meshy6/atlas-rough.png")
    ap.add_argument("--normal-amp", type=float, default=2.6)
    args = ap.parse_args()

    im = Image.open(args.atlas).convert("RGB").resize((ATLAS, ATLAS), Image.LANCZOS)
    rgb = np.asarray(im, dtype=np.float32) / 255.0
    lum = (0.299 * rgb[..., 0] + 0.587 * rgb[..., 1] + 0.114 * rgb[..., 2]).astype(np.float32)

    # 微起伏：亮度减去低频，只留褶皱/纹理的细节
    fine = lum - gauss(lum, 7.0)
    fine = np.clip(fine * 6.0, -1.0, 1.0)

    # 分区强度
    st = np.zeros((ATLAS, ATLAS), np.float32)
    # 身体（整图）先铺底，再按块覆盖
    st[:] = STRENGTH["body"]
    for name in ("face", "hair", "skin", "ear", "cloth", "lid"):
        rect = globals()["R_" + name.upper()]
        m = rect_mask(st.shape, rect)
        st = st * (1.0 - m) + STRENGTH[name] * m

    # 法线：dx, dy 由高度差分得到（图片 y 向下，切线空间 y 需取反）
    dx = np.zeros_like(fine)
    dy = np.zeros_like(fine)
    dx[:, 1:-1] = (fine[:, 2:] - fine[:, :-2]) * 0.5
    dy[1:-1, :] = (fine[2:, :] - fine[:-2, :]) * 0.5
    amp = args.normal_amp * st
    nx = -dx * amp
    ny = dy * amp
    nz = np.ones_like(fine)
    ln = np.sqrt(nx * nx + ny * ny + nz * nz)
    nx, ny, nz = nx / ln, ny / ln, nz / ln

    out = np.stack([nx * 0.5 + 0.5, ny * 0.5 + 0.5, nz * 0.5 + 0.5], -1)
    Image.fromarray((np.clip(out, 0, 1) * 255).astype(np.uint8), "RGB").save(args.normal)
    print("normal ->", args.normal)

    # 粗糙度：按分区基准值，再用亮度做轻微起伏（布料褶皱处更亮一点）
    rb = np.zeros((ATLAS, ATLAS), np.float32)
    rb[:] = ROUGH_BASE["body"]
    for name in ("face", "hair", "skin", "ear", "cloth", "lid"):
        rect = globals()["R_" + name.upper()]
        m = rect_mask(rb.shape, rect)
        rb = rb * (1.0 - m) + ROUGH_BASE[name] * m
    rough = np.clip(rb + (lum - 0.5) * 0.10, 0.15, 1.0)
    rg = (np.clip(rough, 0, 1) * 255).astype(np.uint8)
    Image.fromarray(np.stack([rg, rg, rg], -1), "RGB").save(args.rough)
    print("rough ->", args.rough)


if __name__ == "__main__":
    main()
"""Bake the beach/sea gradients into UV textures for RealityKit.

RealityKit's USDZ loader ignores UsdPrimvarReader(displayColor) material graphs
(they render dark gray/black in the iOS app), while UsdUVTexture works reliably.
So every gradient that used to live in vertex colors is baked into an sRGB PNG
sampled through planar UVs:

  assets/weather/sea.png        shallow turquoise -> deep blue + wave crests
  assets/weather/sand_beach.png sand.png wind ripples x wet/dry sand gradient

Run with system Python (numpy + Pillow):
  python tools/gen_weather_textures.py
"""
import math
from pathlib import Path

import numpy as np
from PIL import Image

ROOT = Path(r"E:/code/AR_VR")
OUT = ROOT / "assets" / "weather"
SAND_SRC = OUT / "sand.png"
N = 1024

ISLE = (-0.014, 0.010)
SEA_RADIUS = 0.085
SHORE_D = 0.048
DEEP_D = 0.075
SHALLOW = np.array([0.07, 0.55, 0.58], dtype=np.float32)
DEEP = np.array([0.015, 0.17, 0.45], dtype=np.float32)
CREST = np.array([0.12, 0.68, 0.70], dtype=np.float32)

BEACH_R = 0.056
SHORE_R = 0.054
BEACH_MAP_R = BEACH_R * 1.12
SAND_TILE = 5.0
WET_SAND = np.array([0.44, 0.41, 0.37], dtype=np.float32)
DRY_SAND = np.array([0.74, 0.71, 0.65], dtype=np.float32)
UNDER_SAND = np.array([0.22, 0.30, 0.30], dtype=np.float32)


def srgb_to_linear(a):
    return np.where(a <= 0.04045, a / 12.92, ((a + 0.055) / 1.055) ** 2.4)


def linear_to_srgb(a):
    a = np.clip(a, 0.0, 1.0)
    return np.where(a <= 0.0031308, a * 12.92, 1.055 * a ** (1.0 / 2.4) - 0.055)


def save_linear_rgb(path, rgb):
    img = (np.clip(linear_to_srgb(rgb), 0.0, 1.0) * 255.0 + 0.5).astype(np.uint8)
    Image.fromarray(img, "RGB").save(path, optimize=True)
    print("wrote", path, img.shape)


def uv_grid():
    """Returns (u, v) arrays matching Blender/USD UV (v=0 at bottom)."""
    c = (np.arange(N, dtype=np.float32) + 0.5) / N
    u, v = np.meshgrid(c, c[::-1])
    return u, v


def make_sea():
    u, v = uv_grid()
    x = (u - 0.5) * 2.0 * SEA_RADIUS
    y = (v - 0.5) * 2.0 * SEA_RADIUS
    rad = np.sqrt(x * x + y * y)
    d = np.sqrt((x - ISLE[0]) ** 2 + (y - ISLE[1]) ** 2)

    t = np.clip((d - SHORE_D) / (DEEP_D - SHORE_D), 0.0, 1.0)[..., None]
    col = SHALLOW * (1.0 - t) + DEEP * t

    falloff = np.clip(1.0 - (rad / SEA_RADIUS) ** 3, 0.0, 1.0)
    wave = (0.0015 * np.sin(x * 62.0 + y * 16.0)
            + 0.0009 * np.cos(y * 78.0 - x * 14.0)
            + 0.0006 * np.sin((x + y) * 105.0)) * falloff
    crest = np.clip(wave / 0.0022, 0.0, 1.0)[..., None] * 0.45
    col = col * (1.0 - crest) + CREST * crest
    save_linear_rgb(OUT / "sea.png", col)


def make_sand_beach():
    u, v = uv_grid()
    dx = (u - 0.5) * 2.0 * BEACH_MAP_R
    dy = (v - 0.5) * 2.0 * BEACH_MAP_R
    rad = np.sqrt(dx * dx + dy * dy)

    # Sample the existing fine wind-ripple sand texture at the same 5x tiling.
    src = np.asarray(Image.open(SAND_SRC).convert("RGB"), dtype=np.float32) / 255.0
    src = srgb_to_linear(src)
    sx = ((u * SAND_TILE) % 1.0 * N).astype(np.int32)
    sy = (((1.0 - v) * SAND_TILE) % 1.0 * N).astype(np.int32)
    grain = src[sy, sx]

    rel = rad / BEACH_R
    wet = (1.0 - np.clip((rel - 0.55) / 0.28, 0.0, 1.0))[..., None]
    col = DRY_SAND * (1.0 - wet) + WET_SAND * wet
    sub = (np.clip((rad - SHORE_R) / 0.006, 0.0, 1.0) * 0.75)[..., None]
    col = col * (1.0 - sub) + UNDER_SAND * sub

    save_linear_rgb(OUT / "sand_beach.png", grain * col)


def make_umbrella():
    """Red/cream alternating panels, matching the 12 sector umbrella mesh."""
    u, v = uv_grid()
    ang = np.mod(np.arctan2(v - 0.5, u - 0.5), 2.0 * math.pi)
    sector = np.floor(ang / (2.0 * math.pi / 12.0)).astype(np.int32)
    red = np.array([0.85, 0.26, 0.22], dtype=np.float32)
    cream = np.array([0.94, 0.88, 0.76], dtype=np.float32)
    col = np.where((sector % 2 == 0)[..., None], red, cream)
    save_linear_rgb(OUT / "umbrella.png", col)


if __name__ == "__main__":
    make_sea()
    make_sand_beach()
    make_umbrella()

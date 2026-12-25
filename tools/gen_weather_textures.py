"""Bake all beach/sea gradients into sRGB UV textures for RealityKit.

RealityKit's USDZ loader ignores UsdPrimvarReader(displayColor) material graphs
(they render dark gray/black in the iOS app), while UsdUVTexture works reliably.
So every gradient (sand wind ripples + wet shoreline, sea shallow-to-deep,
umbrella stripes, lounger fabric stripes) is baked into a PNG sampled through
planar UVs matching tools/build_weather_diorama.py.

Run with system Python (numpy + Pillow):
  python tools/gen_weather_textures.py
"""
import math
from pathlib import Path

import numpy as np
from PIL import Image

ROOT = Path(r"E:/code/AR_VR")
OUT = ROOT / "assets" / "weather"
N = 2048

# World-space mapping of the large beach (Blender XY, metres, Z-up).
# Sand plane spans [-EXTENT, EXTENT] in X and Y, mapped to UV [0, 1].
EXTENT = 3.2
# Shoreline curve: sea occupies y > shore_y(x) (Blender +Y).
SHORE_BASE = 1.15
SHORE_AMP = 0.22
# Sea spans y from shore_y(x) to SEA_FAR, x in [-EXTENT, EXTENT].
SEA_FAR = 3.2
SEA_DEEP_DIST = 1.45
SHALLOW = np.array([0.055, 0.52, 0.56], dtype=np.float32)
DEEP = np.array([0.012, 0.15, 0.42], dtype=np.float32)
CREST = np.array([0.11, 0.68, 0.72], dtype=np.float32)

WET_SAND = np.array([0.36, 0.33, 0.29], dtype=np.float32)
DRY_SAND = np.array([0.66, 0.61, 0.52], dtype=np.float32)
UNDER_SAND = np.array([0.18, 0.26, 0.27], dtype=np.float32)

# Lounger fabric: classic Riviera navy / crisp white nautical stripes.
FABRIC_A = np.array([0.06, 0.15, 0.38], dtype=np.float32)
FABRIC_B = np.array([0.94, 0.93, 0.88], dtype=np.float32)


def srgb_to_linear(a):
    return np.where(a <= 0.04045, a / 12.92, ((a + 0.055) / 1.055) ** 2.4)


def linear_to_srgb(a):
    a = np.clip(a, 0.0, 1.0)
    return np.where(a <= 0.0031308, a * 12.92, 1.055 * a ** (1.0 / 2.4) - 0.055)


def save_linear_rgb(path, rgb):
    img = (np.clip(linear_to_srgb(rgb), 0.0, 1.0) * 255.0 + 0.5).astype(np.uint8)
    Image.fromarray(img, "RGB").save(path, optimize=True)
    print("wrote", path.name, img.shape)


def uv_grid(n=N):
    """Matches Blender/USD UV: v=0 at bottom, u=0 at left."""
    c = (np.arange(n, dtype=np.float32) + 0.5) / n
    return np.meshgrid(c, c[::-1])


def fbm(x, y, octaves=4, seed=0):
    """Tileable-ish smooth value noise fBm (cheap vectorised)."""
    out = np.zeros_like(x, dtype=np.float32)
    amp = 0.5
    freq = 1.0
    for o in range(octaves):
        fx = x * freq + seed * 3.7 + o * 11.3
        fy = y * freq + seed * 5.1 + o * 7.9
        # smooth trig lattice, no visible grid
        v = (np.sin(fx * 1.7 + np.cos(fy * 1.3)) * 0.5
             + np.cos(fy * 2.1 - np.sin(fx * 1.1)) * 0.5)
        out += amp * v
        amp *= 0.5
        freq *= 2.07
    return out


def shore_y(x):
    return (SHORE_BASE
            + SHORE_AMP * np.sin(x * 0.95 + 0.5)
            + 0.10 * np.cos(x * 1.9 - 0.7)
            + 0.05 * np.sin(x * 3.4 + 1.2))


def make_sand():
    """Large sand plane: wind ripples + fine grain + natural wet band at shore."""
    u, v = uv_grid()
    x = (u - 0.5) * 2.0 * EXTENT
    y = (v - 0.5) * 2.0 * EXTENT

    # Warped wind ripples: fine enough to look like real sand beside a 0.24 m figure
    # (period ~0.04 m ≈ 0.28 m at human scale, instead of broad corduroy bands).
    warp = fbm(x * 1.4, y * 1.4, octaves=4, seed=2)
    phase = y * 160.0 + warp * 6.5 + np.sin(x * 2.2) * 1.4
    ripple = 0.5 + 0.5 * np.sin(phase)
    grain = fbm(x * 70.0, y * 70.0, octaves=3, seed=7)
    # Shell specks: sparse bright dots
    speck = (np.sin(x * 420.0 + y * 274.0) * np.cos(y * 386.0 - x * 302.0)) ** 12
    shade = 0.80 + 0.15 * ripple + 0.06 * grain + 0.10 * speck
    shade = np.clip(shade, 0.66, 1.05)[..., None]

    # Wet/dry transition driven by distance to the curved shoreline.
    dist = shore_y(x) - y   # >0 on dry sand, <0 underwater
    wet = np.clip((0.42 - dist) / 0.42, 0.0, 1.0)[..., None]
    col = DRY_SAND * (1.0 - wet) + WET_SAND * wet
    sub = np.clip(-dist / 0.18, 0.0, 1.0)[..., None] * 0.75
    col = col * (1.0 - sub) + UNDER_SAND * sub
    save_linear_rgb(OUT / "sand_large.png", col * shade)


def make_sea():
    """Sea rectangle mapped to UV [0,1] over x[-EXTENT,EXTENT], y[shore,SEA_FAR]."""
    u, v = uv_grid(1024)
    x = (u - 0.5) * 2.0 * EXTENT
    # The sea mesh's UV uses its own world y directly via v in [0,1] over [0, SEA_FAR],
    # so decode v back to world y = v * SEA_FAR.
    y = v * SEA_FAR
    d = np.clip(y - shore_y(x), 0.0, SEA_DEEP_DIST) / SEA_DEEP_DIST
    col = SHALLOW * (1.0 - d[..., None]) + DEEP * d[..., None]
    # Long horizontal wave crest streaks (low frequency along x, tighter along y)
    warp = fbm(x * 0.7, y * 0.7, octaves=3, seed=4)
    w = np.sin(y * 60.0 + warp * 4.0 + np.sin(x * 1.5) * 1.2)
    crest = np.clip(w, 0.0, 1.0)[..., None] * 0.10
    col = col * (1.0 - crest) + CREST * crest
    save_linear_rgb(OUT / "sea_large.png", col)


def make_umbrella():
    """12 alternating red/cream radial panels."""
    u, v = uv_grid(1024)
    ang = np.mod(np.arctan2(v - 0.5, u - 0.5), 2.0 * math.pi)
    sector = np.floor(ang / (2.0 * math.pi / 12.0)).astype(np.int32)
    red = np.array([0.85, 0.26, 0.22], dtype=np.float32)
    cream = np.array([0.94, 0.88, 0.76], dtype=np.float32)
    col = np.where((sector % 2 == 0)[..., None], red, cream)
    save_linear_rgb(OUT / "umbrella.png", col)


def make_fabric():
    """Lounger sling: turquoise/cream stripes along the length (v)."""
    u, v = uv_grid(512)
    stripe = (np.floor(v * 8.0).astype(np.int32) % 2 == 0)[..., None]
    col = np.where(stripe, FABRIC_A, FABRIC_B)
    # subtle woven grain
    weave = 0.96 + 0.04 * np.sin(u * 420.0) * np.cos(v * 420.0)
    save_linear_rgb(OUT / "chair_fabric.png", col * weave[..., None])


if __name__ == "__main__":
    make_sand()
    make_sea()
    make_umbrella()
    make_fabric()

#!/usr/bin/env python3
"""把静态立绘做成"会呼吸"的循环帧序列。

思路：不做重绘（每帧重画会导致发丝、纹样跳变），而是对同一张图做分层位移——
发丝在头部区域缓缓摆、裙摆在下方带相位地荡、整体上下轻微起伏。
因为只做重采样，人物长相、衣纹、饰物完全不变，循环时也不会闪。

帧数刻意压得很低：桌面 24 cm 尺度上看得清的是"在动"，不是"丝滑"。
帧数多一倍，包体和显存也翻一倍，不划算。

运行：python tools/make_idle_frames.py
"""

import argparse
import math
import os
import sys

import numpy as np
from PIL import Image

# 四个视角：文件名 -> 输出前缀
VIEWS = [
    ("yinyue_billboard.png", "front"),
    ("yinyue_view_left.png", "left"),
    ("yinyue_view_right.png", "right"),
    ("yinyue_view_side_left.png", "side_left"),
    ("yinyue_view_side_right.png", "side_right"),
    ("yinyue_view_back.png", "back"),
]


def warp(image: np.ndarray, phase: float) -> np.ndarray:
    """按相位做分层横向位移 + 整体纵向起伏。"""
    h, w, channels = image.shape
    out = np.zeros_like(image)

    # 整体起伏：1 像素上下，够表现呼吸，多了会像在水里漂
    bob = int(round(2.0 * math.sin(phase)))
    shifted = np.roll(image, bob, axis=0)

    ys = np.arange(h)
    # 头部/发丝带：越靠头顶摆幅越大，纵横都用相位错开
    head_height = 0.36 * h
    head_weight = np.clip((head_height - ys) / head_height, 0.0, 1.0)
    # 裙摆带：从腰下开始逐渐加幅
    skirt_start = 0.56 * h
    skirt_weight = np.clip((ys - skirt_start) / (h - skirt_start), 0.0, 1.0)

    head_shift = 4.2 * np.sin(phase + (head_height - ys) / h * 4.0) * head_weight
    skirt_shift = 3.0 * np.sin(phase * 0.8 + (ys - skirt_start) / h * 3.0) * skirt_weight
    torso_shift = 1.1 * np.sin(phase) * (1.0 - head_weight) * (1.0 - skirt_weight)

    offsets = head_shift + skirt_shift + torso_shift
    xs = np.arange(w, dtype=np.float32)

    for y in range(h):
        dx = offsets[y]
        if abs(dx) < 0.01:
            out[y] = shifted[y]
            continue
        # 采样位置往右挪 dx，等价于把该行内容往左推；边界用最近值兜住
        src = np.clip(xs - dx, 0, w - 1)
        left = np.floor(src).astype(np.int32)
        right = np.minimum(left + 1, w - 1)
        frac = (src - left)[:, None]
        row = shifted[y].astype(np.float32)
        out[y] = (row[left] * (1 - frac) + row[right] * frac).astype(np.uint8)

    return out


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--content", default="ios/DeskIsleAR/DeskIsleAR/Content")
    parser.add_argument("--frames", type=int, default=12)
    parser.add_argument("--width", type=int, default=384)
    args = parser.parse_args()

    content = args.content
    total = 0
    for source, prefix in VIEWS:
        path = os.path.join(content, source)
        if not os.path.exists(path):
            print(f"跳过（缺文件）：{source}")
            continue
        base = Image.open(path).convert("RGBA")
        height = int(args.width * base.height / base.width)
        base = base.resize((args.width, height), Image.LANCZOS)
        array = np.array(base)

        for index in range(args.frames):
            phase = 2 * math.pi * index / args.frames
            frame = warp(array, phase)
            name = f"yinyue_idle_{prefix}_{index:02d}.png"
            Image.fromarray(frame).save(os.path.join(content, name), optimize=True)
            total += os.path.getsize(os.path.join(content, name))

        print(f"{prefix}: {args.frames} 帧 {args.width}x{height}")

    print(f"帧序列总大小 {total / 1024 / 1024:.1f} MB")


if __name__ == "__main__":
    sys.exit(main())
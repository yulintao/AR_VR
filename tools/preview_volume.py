"""体积模型自检：软件光栅化，带 z-buffer，渲染结果接近真机观感。

之前的 matplotlib 版本用画家算法排序，正反两片会互相穿插，看起来有"重影"，
那是渲染方式的假象。这里老老实实做深度测试，判断"侧面是不是个柱子"才靠得住。
"""

from __future__ import annotations

import io
import sys
import zipfile
from pathlib import Path

import numpy as np
from PIL import Image
from pxr import Usd, UsdGeom, UsdShade

VIEW_W, VIEW_H = 520, 760


def load_texture(resolved: str) -> np.ndarray:
    if ".usdz[" in resolved:
        package, inner = resolved.split("[", 1)
        with zipfile.ZipFile(package) as z:
            data = z.read(inner.rstrip("]"))
        img = Image.open(io.BytesIO(data))
    else:
        img = Image.open(resolved)
    return np.array(img.convert("RGB")).astype(np.float32) / 255.0


def load(path: Path):
    stage = Usd.Stage.Open(str(path))
    pts, tris, uvs, texs = [], [], [], []
    for prim in stage.Traverse():
        if prim.GetTypeName() != "Mesh":
            continue
        mesh = UsdGeom.Mesh(prim)
        mesh_pts = np.array(mesh.GetPointsAttr().Get(), dtype=np.float64)
        counts = np.array(mesh.GetFaceVertexCountsAttr().Get())
        idx = np.array(mesh.GetFaceVertexIndicesAttr().Get())

        st_attr = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("st")
        corner_uv = np.array(st_attr.Get()) if st_attr and st_attr.HasValue() else None

        tex = np.ones((4, 4, 3), dtype=np.float32)
        mat, _ = UsdShade.MaterialBindingAPI(prim).ComputeBoundMaterial()
        if mat:
            for child in mat.GetPrim().GetChildren():
                f = UsdShade.Shader(child).GetInput("file")
                if f and f.Get():
                    tex = load_texture(f.Get().resolvedPath)

        offset = sum(len(x) for x in pts)
        pts.append(mesh_pts)
        start = 0
        for c in counts:
            corner = idx[start : start + c] + offset
            cuv = corner_uv[start : start + c] if corner_uv is not None else None
            for k in range(1, c - 1):
                tris.append((corner[0], corner[k], corner[k + 1]))
                if cuv is not None:
                    uvs.append((cuv[0], cuv[k], cuv[k + 1]))
                else:
                    uvs.append(((0.5, 0.5), (0.5, 0.5), (0.5, 0.5)))
                texs.append(tex)
            start += c
    return np.vstack(pts), np.array(tris), uvs, texs


def render(pts, tris, uvs, texs, yaw_deg: float, out: Path, title: str):
    a = np.radians(yaw_deg)
    rot = np.array([[np.cos(a), 0, np.sin(a)], [0, 1, 0], [-np.sin(a), 0, np.cos(a)]])
    p = pts @ rot.T
    light = np.array([-0.32, 0.58, 0.75])
    light /= np.linalg.norm(light)

    scale = VIEW_H / 2.05
    cx, cy = VIEW_W / 2, VIEW_H * 0.95

    color_buf = np.zeros((VIEW_H, VIEW_W, 3), dtype=np.float32)
    color_buf[:] = np.array([0.055, 0.063, 0.078])
    depth_buf = np.full((VIEW_H, VIEW_W), -1e9)

    for ti in range(len(tris)):
        i0, i1, i2 = tris[ti]
        v = p[[i0, i1, i2]]
        sx = cx + v[:, 0] * scale
        sy = cy - v[:, 1] * scale
        sz = v[:, 2]

        x0, x1 = int(np.floor(sx.min())), int(np.ceil(sx.max()))
        y0, y1 = int(np.floor(sy.min())), int(np.ceil(sy.max()))
        x0, x1 = max(0, x0), min(VIEW_W - 1, x1)
        y0, y1 = max(0, y0), min(VIEW_H - 1, y1)
        if x1 < x0 or y1 < y0:
            continue

        denom = (sy[1] - sy[2]) * (sx[0] - sx[2]) + (sx[2] - sx[1]) * (sy[0] - sy[2])
        if abs(denom) < 1e-9:
            continue

        xs, ys = np.meshgrid(np.arange(x0, x1 + 1), np.arange(y0, y1 + 1))
        w0 = ((sy[1] - sy[2]) * (xs - sx[2]) + (sx[2] - sx[1]) * (ys - sy[2])) / denom
        w1 = ((sy[2] - sy[0]) * (xs - sx[2]) + (sx[0] - sx[2]) * (ys - sy[2])) / denom
        w2 = 1.0 - w0 - w1
        inside = (w0 >= -1e-6) & (w1 >= -1e-6) & (w2 >= -1e-6)
        if not inside.any():
            continue

        z = w0 * sz[0] + w1 * sz[1] + w2 * sz[2]
        sub_depth = depth_buf[y0 : y1 + 1, x0 : x1 + 1]
        closer = inside & (z > sub_depth)
        if not closer.any():
            continue

        n = np.cross(v[1] - v[0], v[2] - v[0])
        norm = np.linalg.norm(n)
        n = n / norm if norm else np.array([0, 0, 1.0])
        shade = 0.42 + 0.58 * abs(float(n @ light))

        cuv = uvs[ti]
        tex = texs[ti]
        u = w0 * cuv[0][0] + w1 * cuv[1][0] + w2 * cuv[2][0]
        vv = w0 * cuv[0][1] + w1 * cuv[1][1] + w2 * cuv[2][1]
        th, tw = tex.shape[:2]
        tx = np.clip((u * (tw - 1)).astype(int), 0, tw - 1)
        ty = np.clip(((1 - vv) * (th - 1)).astype(int), 0, th - 1)
        sampled = tex[ty, tx] * shade

        sub_color = color_buf[y0 : y1 + 1, x0 : x1 + 1]
        sub_depth[closer] = z[closer]
        sub_color[closer] = sampled[closer]

    img = Image.fromarray((np.clip(color_buf, 0, 1) * 255).astype(np.uint8))
    out.parent.mkdir(parents=True, exist_ok=True)
    img.save(out)
    print("wrote", out, f"({title})")


def main() -> int:
    args = sys.argv[1:]
    src = Path(args[0]) if args else Path("ios/DeskIsleAR/DeskIsleAR/Content/yinyue_volume.usdz")
    outdir = Path(args[1]) if len(args) > 1 else Path("docs")
    pts, tris, uvs, texs = load(src)
    print(f"三角形 {len(tris)}")
    print("包围盒", pts.min(axis=0).round(3), pts.max(axis=0).round(3))
    for yaw, name in ((0, "front"), (40, "34"), (75, "side")):
        render(pts, tris, uvs, texs, yaw, outdir / f"preview-volume-{name}.png", f"{yaw} deg")
    return 0


if __name__ == "__main__":
    sys.exit(main())
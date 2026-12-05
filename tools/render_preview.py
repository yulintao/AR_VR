"""把骨骼 USDZ 渲染成"真能看"的图：逐像素插值 + 平滑法线 + 双线性贴图 + 超采样。

之前那版是三角形平涂（用面片中心颜色填整个三角），所以表面有一道道横棱，
那是渲染方式的假象，不是资产本身的问题。这里按像素插值 UV 与法线，
再做简单的三点光照，观感接近真机 RealityKit 的效果。
"""

from __future__ import annotations

import io
import math
import zipfile
from pathlib import Path

import numpy as np
from PIL import Image
from pxr import Usd, UsdGeom, UsdShade

SS = 2  # 超采样倍率


def resolve_texture(resolved: str) -> np.ndarray:
    if ".usdz[" in resolved:
        package, inner = resolved.split("[", 1)
        with zipfile.ZipFile(package) as z:
            data = z.read(inner.rstrip("]"))
        img = Image.open(io.BytesIO(data))
    else:
        img = Image.open(resolved)
    arr = np.array(img.convert("RGB")).astype(np.float32) / 255.0
    return arr


def load_mesh(path: Path):
    stage = Usd.Stage.Open(str(path))
    up = stage.GetMetadata("upAxis") or "Y"
    mesh_prim = next(p for p in stage.Traverse() if p.GetTypeName() == "Mesh")
    mesh = UsdGeom.Mesh(mesh_prim)

    xf = UsdGeom.Xformable(mesh_prim).ComputeLocalToWorldTransform(Usd.TimeCode.Default())
    raw = np.array(mesh.GetPointsAttr().Get(), dtype=np.float64)
    pts = np.array([[xf.Transform((x, y, z))[0],
                    xf.Transform((x, y, z))[1],
                    xf.Transform((x, y, z))[2]] for x, y, z in raw], dtype=np.float64)
    if up == "Z":
        pts = pts[:, [0, 2, 1]]

    counts = np.array(mesh.GetFaceVertexCountsAttr().Get())
    idx = np.array(mesh.GetFaceVertexIndicesAttr().Get())

    pv = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("st")
    st = np.array(pv.Get(), dtype=np.float64) if pv and pv.HasValue() else None
    interp = pv.GetInterpolation() if st is not None else None

    tris, uvs = [], []
    start = 0
    per_vertex = st is not None and interp == "vertex" and len(st) == len(pts)
    for c in counts:
        corner = idx[start:start + c]
        uv = None
        if per_vertex:
            uv = st[corner]
        elif st is not None and interp == "faceVarying" and len(st) >= start + c:
            uv = st[start:start + c]
        start += c
        for k in range(1, c - 1):
            tris.append((corner[0], corner[k], corner[k + 1]))
            if uv is not None:
                uvs.append((uv[0], uv[k], uv[k + 1]))

    tex = None
    mat, _ = UsdShade.MaterialBindingAPI(mesh_prim).ComputeBoundMaterial()
    if mat:
        for child in mat.GetPrim().GetChildren():
            f = UsdShade.Shader(child).GetInput("file")
            if f and f.Get():
                tex = resolve_texture(f.Get().resolvedPath)
    return pts, np.array(tris), (np.array(uvs) if uvs else None), tex


def vertex_normals(pts: np.ndarray, tris: np.ndarray) -> np.ndarray:
    n = np.zeros_like(pts)
    a = pts[tris[:, 0]]
    b = pts[tris[:, 1]]
    c = pts[tris[:, 2]]
    fn = np.cross(b - a, c - a)  # 长度 = 2×面积，天然按面积加权
    for k in range(3):
        np.add.at(n, tris[:, k], fn)
    ln = np.linalg.norm(n, axis=1, keepdims=True)
    ln[ln < 1e-12] = 1.0
    return n / ln


def sample_tex(tex, u, v):
    h, w = tex.shape[:2]
    x = np.mod(u, 1.0) * (w - 1)
    y = np.clip(1.0 - v, 0, 1) * (h - 1)
    x0 = np.floor(x).astype(np.int32)
    y0 = np.floor(y).astype(np.int32)
    x1 = np.clip(x0 + 1, 0, w - 1)
    y1 = np.clip(y0 + 1, 0, h - 1)
    fx = (x - x0)[..., None]
    fy = (y - y0)[..., None]
    return ((tex[y0, x0] * (1 - fx) + tex[y0, x1] * fx) * (1 - fy)
            + (tex[y1, x0] * (1 - fx) + tex[y1, x1] * fx) * fy)


def render(pts, tris, uvs, tex, angle_deg, W=760, H=1180, bg=(1.0, 1.0, 1.0)):
    a = math.radians(angle_deg)
    rot = np.array([[math.cos(a), 0, math.sin(a)],
                    [0, 1, 0],
                    [-math.sin(a), 0, math.cos(a)]])
    p = pts @ rot.T
    n = vertex_normals(pts, tris) @ rot.T

    ymin, ymax = p[:, 1].min(), p[:, 1].max()
    p[:, 1] -= ymin
    scale = 0.86 * H / (ymax - ymin)

    w, h = W * SS, H * SS
    sx = (p[:, 0] - 0.5 * (p[:, 0].min() + p[:, 0].max())) * scale * SS + w * 0.5
    sy = h - p[:, 1] * scale * SS - 0.06 * h
    depth = p[:, 2]

    color = np.tile(np.array(bg, dtype=np.float32), (h, w, 1))
    zbuf = np.full((h, w), -1e9, dtype=np.float32)

    # 三点光照：主光左上、补光右下、边缘光从后上方
    L1 = np.array([-0.45, 0.62, 0.65])
    L2 = np.array([0.55, -0.15, 0.82])
    L3 = np.array([0.15, 0.85, -0.5])
    for L in (L1, L2, L3):
        L /= np.linalg.norm(L)

    light = n @ L1
    fill = n @ L2
    rim = np.clip(-(n @ L3), 0, 1)

    for t in range(len(tris)):
        i0, i1, i2 = tris[t]
        xs = np.array([sx[i0], sx[i1], sx[i2]])
        ys = np.array([sy[i0], sy[i1], sy[i2]])
        zs = np.array([depth[i0], depth[i1], depth[i2]])
        x0 = max(0, int(math.floor(xs.min())))
        x1 = min(w - 1, int(math.ceil(xs.max())))
        y0 = max(0, int(math.floor(ys.min())))
        y1 = min(h - 1, int(math.ceil(ys.max())))
        if x1 < x0 or y1 < y0:
            continue

        denom = (ys[1] - ys[2]) * (xs[0] - xs[2]) + (xs[2] - xs[1]) * (ys[0] - ys[2])
        if abs(denom) < 1e-9:
            continue

        xg, yg = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
        w0 = ((ys[1] - ys[2]) * (xg - xs[2]) + (xs[2] - xs[1]) * (yg - ys[2])) / denom
        w1 = ((ys[2] - ys[0]) * (xg - xs[2]) + (xs[0] - xs[2]) * (yg - ys[2])) / denom
        w2 = 1.0 - w0 - w1
        inside = (w0 >= -1e-6) & (w1 >= -1e-6) & (w2 >= -1e-6)
        if not inside.any():
            continue

        zz = w0 * zs[0] + w1 * zs[1] + w2 * zs[2]
        sub_z = zbuf[y0:y1 + 1, x0:x1 + 1]
        closer = inside & (zz > sub_z)
        if not closer.any():
            continue
        sub_z[closer] = zz[closer]

        nd = (w0[..., None] * n[i0] + w1[..., None] * n[i1] + w2[..., None] * n[i2])
        nl = np.linalg.norm(nd, axis=2, keepdims=True)
        nl[nl < 1e-9] = 1.0
        nd = nd / nl
        lam = np.clip((nd @ L1 + 0.0), 0, 1) * 0.85 + np.clip(nd @ L2, 0, 1) * 0.28
        rimc = np.clip(-(nd @ L3), 0, 1) ** 2 * 0.35
        shade = 0.26 + lam + rimc

        if tex is not None and uvs is not None:
            uu = w0 * uvs[t][0][0] + w1 * uvs[t][1][0] + w2 * uvs[t][2][0]
            vv = w0 * uvs[t][0][1] + w1 * uvs[t][1][1] + w2 * uvs[t][2][1]
            base = sample_tex(tex, uu, vv)
        else:
            base = np.tile(np.array([0.86, 0.87, 0.9], dtype=np.float32),
                           (*shade.shape, 1))

        rgb = np.clip(base * shade[..., None], 0, 1)
        sub_c = color[y0:y1 + 1, x0:x1 + 1]
        sub_c[closer] = rgb[closer]

    img = np.clip(color, 0, 1) ** (1 / 2.2)
    out = (img * 255).astype(np.uint8)
    pil = Image.fromarray(out).resize((W, H), Image.LANCZOS)
    return pil


def main() -> int:
    import sys
    src = Path(sys.argv[1])
    out_dir = Path(sys.argv[2] if len(sys.argv) > 2 else "build")
    out_dir.mkdir(parents=True, exist_ok=True)

    pts, tris, uvs, tex = load_mesh(src)
    print(f"网格 {len(pts)} 顶点 / {len(tris)} 三角面，贴图 {'有' if tex is not None else '无'}")

    views = [0, 45, 90, 180, 270]
    frames = []
    for deg in views:
        img = render(pts, tris, uvs, tex, deg)
        img.save(out_dir / f"render-{deg:03d}.png")
        frames.append(img)
        print(f"  {deg}° 完成")

    # 四视角拼图
    W, H = frames[0].size
    sheet = Image.new("RGB", (W * len(frames), H), (255, 255, 255))
    for i, f in enumerate(frames):
        sheet.paste(f, (i * W, 0))
    sheet.save(out_dir / "render-turntable-sheet.png")

    # 12 帧转台动图
    gif = []
    for i in range(12):
        deg = i * 30
        gif.append(render(pts, tris, uvs, tex, deg, W=420, H=660).convert("P", palette=Image.ADAPTIVE))
    gif[0].save(out_dir / "render-turntable.gif", save_all=True, append_images=gif[1:],
                duration=140, loop=0, optimize=True)
    print(f"输出到 {out_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
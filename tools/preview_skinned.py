"""本地验收：把 CI 产出的骨骼 USDZ 拉出来看外观。

带 UV 采样贴图 + z-buffer 的软件光栅，绕一圈出四张图，
判断"是不是真立体、贴图有没有糊、比例对不对"。
"""

from __future__ import annotations

import io
import sys
import zipfile
from pathlib import Path

import numpy as np
from PIL import Image
from pxr import Usd, UsdGeom, UsdSkel, UsdShade


def resolve_texture(resolved: str) -> np.ndarray:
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
    up_axis = stage.GetMetadata("upAxis") or "Y"
    mesh_prim = None
    for prim in stage.Traverse():
        if prim.GetTypeName() == "Mesh":
            mesh_prim = prim
            break
    if mesh_prim is None:
        raise SystemExit("没有 Mesh")

    mesh = UsdGeom.Mesh(mesh_prim)
    # USDZ 常见做法：几何保持 Z-up，靠根节点 rotateX(-90) 转成 Y-up。
    # 所以必须先取世界变换，否则预览里的角色会是躺着的。
    xf = UsdGeom.Xformable(mesh_prim).ComputeLocalToWorldTransform(Usd.TimeCode.Default())
    raw = np.array(mesh.GetPointsAttr().Get(), dtype=np.float64)
    pts = np.array([list(xf.Transform((x, y, z))) for x, y, z in raw], dtype=np.float64)
    counts = np.array(mesh.GetFaceVertexCountsAttr().Get())
    idx = np.array(mesh.GetFaceVertexIndicesAttr().Get())

    st_attr = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("st")
    st = np.array(st_attr.Get()) if st_attr and st_attr.HasValue() else None
    st_interp = st_attr.GetInterpolation() if st is not None else None

    tex = None
    mat, _ = UsdShade.MaterialBindingAPI(mesh_prim).ComputeBoundMaterial()
    if mat:
        for child in mat.GetPrim().GetChildren():
            f = UsdShade.Shader(child).GetInput("file")
            if f and f.Get():
                tex = resolve_texture(f.Get().resolvedPath)

    tris = []
    uv_tris = []
    start = 0
    per_vertex_uv = st is not None and st_interp == "vertex" and len(st) == len(pts)
    for c in counts:
        corner = idx[start:start + c]
        uv = None
        if per_vertex_uv:
            uv = st[corner]
        elif st is not None and st_interp == "faceVarying" and len(st) >= start + c:
            uv = st[start:start + c]
        start += c
        for k in range(1, c - 1):
            tris.append((corner[0], corner[k], corner[k + 1]))
            if uv is not None:
                uv_tris.append((uv[0], uv[k], uv[k + 1]))
    uv_arr = np.array(uv_tris, dtype=np.float64) if uv_tris else None

    # 统一成"Y 朝上"的坐标系，方便后面按身高摆放
    if up_axis == "Z":
        pts = np.stack([pts[:, 0], pts[:, 2], pts[:, 1]], axis=1)
    print(f"  阶段 upAxis={up_axis}")
    return pts, np.array(tris), uv_arr, tex


def render(pts, tris, st, tex, angle_deg: float, out: Path, W=420, H=700):
    a = np.radians(angle_deg)
    rot = np.array([[np.cos(a), 0, np.sin(a)], [0, 1, 0], [-np.sin(a), 0, np.cos(a)]])
    p = pts @ rot.T

    zs = p[:, 1]
    zmin, zmax = zs.min(), zs.max()
    p[:, 1] = p[:, 1] - zmin
    scale = 0.84 * H / (zmax - zmin)
    px = (p[:, 0] - p[:, 0].mean()) * scale + W * 0.5
    py = H - p[:, 1] * scale - 30

    n = np.cross(pts[tris[:, 1]] - pts[tris[:, 0]], pts[tris[:, 2]] - pts[tris[:, 0]])
    n /= np.linalg.norm(n, axis=1, keepdims=True) + 1e-9
    n = n @ rot.T
    light = np.array([-0.4, 0.5, 0.75])
    shade = np.clip(0.45 + 0.55 * np.abs(n @ light), 0, 1.35)

    img = np.zeros((H, W, 3), dtype=np.float32)
    zbuf = np.full((H, W), -1e9)
    for t in range(len(tris)):
        i0, i1, i2 = tris[t]
        xs3 = np.array([px[i0], px[i1], px[i2]])
        ys3 = np.array([py[i0], py[i1], py[i2]])
        zs3 = np.array([p[i0, 2], p[i1, 2], p[i2, 2]])
        x0, x1 = int(max(0, xs3.min())), int(min(W - 1, xs3.max()))
        y0, y1 = int(max(0, ys3.min())), int(min(H - 1, ys3.max()))
        if x1 < x0 or y1 < y0:
            continue
        d = (ys3[1] - ys3[2]) * (xs3[0] - xs3[2]) + (xs3[2] - xs3[1]) * (ys3[0] - ys3[2])
        if abs(d) < 1e-9:
            continue
        xg, yg = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
        w0 = ((ys3[1] - ys3[2]) * (xg - xs3[2]) + (xs3[2] - xs3[1]) * (yg - ys3[2])) / d
        w1 = ((ys3[2] - xs3[0]) * (xg - xs3[2]) + (xs3[0] - xs3[2]) * (yg - ys3[2])) / d
        w2 = 1 - w0 - w1
        m = (w0 >= 0) & (w1 >= 0) & (w2 >= 0)
        if not m.any():
            continue
        zz = w0 * zs3[0] + w1 * zs3[1] + w2 * zs3[2]
        sub = zbuf[y0:y1 + 1, x0:x1 + 1]
        better = m & (zz > sub)
        if not better.any():
            continue
        sub[better] = zz[better]

        if tex is not None and st is not None:
            uv0, uv1, uv2 = st[t][0], st[t][1], st[t][2]
            uu = w0 * uv0[0] + w1 * uv1[0] + w2 * uv2[0]
            vv = w0 * uv0[1] + w1 * uv1[1] + w2 * uv2[1]
            th, tw = tex.shape[:2]
            ti = np.clip(((1.0 - vv) * (th - 1)).astype(int), 0, th - 1)
            tj = np.clip((uu * (tw - 1)).astype(int), 0, tw - 1)
            color = tex[ti, tj] * shade[t]
        else:
            color = np.broadcast_to(np.array([0.85, 0.85, 0.9]) * shade[t], (*better.shape, 3))

        sub_img = img[y0:y1 + 1, x0:x1 + 1]
        sub_img[better] = np.clip(color[better], 0, 1)

    out_img = (np.clip(img, 0, 1) ** (1 / 2.2) * 255).astype(np.uint8)
    Image.fromarray(out_img).save(out)
    print(f"  {angle_deg:+.0f}° → {out.name}")


def main() -> int:
    src = Path(sys.argv[1] if len(sys.argv) > 1 else "yinyue_skinned.usdz")
    out_dir = Path(sys.argv[2] if len(sys.argv) > 2 else "build")
    out_dir.mkdir(parents=True, exist_ok=True)

    stage = Usd.Stage.Open(str(src))
    print("== 结构 ==")
    for prim in stage.Traverse():
        t = prim.GetTypeName()
        if t in ("SkelRoot", "Skeleton", "SkelAnimation", "Mesh") or prim.IsA(UsdSkel.Animation):
            print(f"  {prim.GetPath()}  ({t or 'Skel'})")
    for prim in stage.Traverse():
        if prim.IsA(UsdSkel.Animation):
            for attr in prim.GetAttributes():
                ts = attr.GetTimeSamples()
                if ts:
                    print(f"  动画 {attr.GetName()} {len(ts)} 帧，{ts[0]:.2f}–{ts[-1]:.2f}s")

    pts, tris, st, tex = load(src)
    print(f"== 网格 ==\n  顶点 {len(pts)}，三角面 {len(tris)}，贴图 {'有' if tex is not None else '无'}")
    print(f"  包围盒 x {pts[:,0].min():.2f}..{pts[:,0].max():.2f} "
          f"y {pts[:,1].min():.2f}..{pts[:,1].max():.2f} "
          f"z {pts[:,2].min():.2f}..{pts[:,2].max():.2f}")

    for deg in (0, 45, 90, 180):
        render(pts, tris, st, tex, deg, out_dir / f"skinned-{deg:03d}.png")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
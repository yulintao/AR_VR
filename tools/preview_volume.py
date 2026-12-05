"""体积模型自检：按几个角度渲染带贴图的 PNG，确认厚度、轮廓与贴图对齐。

不追求真实渲染，只要能用眼睛判断"从 3/4 和正侧看是不是个实体"就行。
"""

from __future__ import annotations

import sys
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import numpy as np
from matplotlib import pyplot as plt
from matplotlib.collections import PolyCollection
from PIL import Image
from pxr import Usd, UsdGeom, UsdShade


def load_texture(resolved: str) -> np.ndarray:
    """贴图可能直接躺在磁盘上，也可能压在 usdz 里，两种都要能读。"""
    import io
    import zipfile

    if ".usdz[" in resolved:
        package, inner = resolved.split("[", 1)
        with zipfile.ZipFile(package) as z:
            data = z.read(inner.rstrip("]"))
        img = Image.open(io.BytesIO(data))
    else:
        img = Image.open(resolved)
    return np.array(img.convert("RGB")) / 255.0


def load(path: Path):
    """返回 [(顶点, 面, 每角UV, 贴图数组)]，一个 prim 一组。"""
    stage = Usd.Stage.Open(str(path))
    shells = []
    for prim in stage.Traverse():
        if prim.GetTypeName() != "Mesh":
            continue
        mesh = UsdGeom.Mesh(prim)
        pts = np.array(mesh.GetPointsAttr().Get())
        counts = np.array(mesh.GetFaceVertexCountsAttr().Get())
        idx = np.array(mesh.GetFaceVertexIndicesAttr().Get())

        st_attr = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("st")
        uvs = np.array(st_attr.Get()) if st_attr and st_attr.HasValue() else None

        tex = np.ones((4, 4, 3))
        mat, _ = UsdShade.MaterialBindingAPI(prim).ComputeBoundMaterial()
        if mat:
            for child in mat.GetPrim().GetChildren():
                f = UsdShade.Shader(child).GetInput("file")
                if f and f.Get():
                    tex = load_texture(f.Get().resolvedPath)

        faces, face_uv = [], []
        start = 0
        for c in counts:
            faces.append(idx[start : start + c])
            if uvs is not None:
                face_uv.append(uvs[start : start + c])
            start += c
        shells.append((pts, faces, face_uv, tex))
    return shells


def sample(tex: np.ndarray, uv) -> np.ndarray:
    h, w = tex.shape[:2]
    u = float(np.mean([p[0] for p in uv]))
    v = float(np.mean([p[1] for p in uv]))
    x = int(np.clip(u * (w - 1), 0, w - 1))
    y = int(np.clip((1.0 - v) * (h - 1), 0, h - 1))
    return tex[y, x]


def render(shells, yaw_deg: float, out: Path, title: str):
    a = np.radians(yaw_deg)
    rot = np.array([[np.cos(a), 0, np.sin(a)], [0, 1, 0], [-np.sin(a), 0, np.cos(a)]])
    light = np.array([-0.30, 0.55, 0.78])
    light /= np.linalg.norm(light)

    polys, colors, depth = [], [], []
    for verts, faces, face_uv, tex in shells:
        p = verts @ rot.T
        for i, f in enumerate(faces):
            tri = p[f]
            n = np.cross(tri[1] - tri[0], tri[2] - tri[0])
            norm = np.linalg.norm(n)
            n = n / norm if norm else np.array([0, 0, 1.0])
            shade = 0.40 + 0.60 * abs(float(n @ light))
            base = sample(tex, face_uv[i]) if face_uv else np.array([0.35, 0.55, 0.85])
            polys.append(tri[:, :2])
            colors.append(np.clip(base * shade, 0, 1))
            depth.append(tri[:, 2].mean())

    order = np.argsort(depth)
    fig, ax = plt.subplots(figsize=(5.2, 7.2), dpi=130)
    ax.set_facecolor("#0e1014")
    fig.patch.set_facecolor("#0e1014")
    ax.add_collection(
        PolyCollection(
            [polys[i] for i in order],
            facecolors=[colors[i] for i in order],
            edgecolors="none",
        )
    )
    ax.autoscale_view()
    ax.set_aspect("equal")
    ax.set_title(title, color="#cfd6e4", fontsize=10)
    ax.axis("off")
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out, facecolor=fig.get_facecolor())
    plt.close(fig)
    print("wrote", out)


def main() -> int:
    args = sys.argv[1:]
    src = Path(args[0]) if args else Path("ios/DeskIsleAR/DeskIsleAR/Content/yinyue_volume.usdz")
    outdir = Path(args[1]) if len(args) > 1 else Path("docs")
    shells = load(src)
    verts = shells[0][0]
    print(f"prim {len(shells)} 个，面 {sum(len(s[1]) for s in shells)}")
    print("包围盒", verts.min(axis=0).round(3), verts.max(axis=0).round(3))
    render(shells, 0, outdir / "preview-volume-front.png", "front / 0 deg")
    render(shells, 40, outdir / "preview-volume-34.png", "3/4 / 40 deg")
    render(shells, 75, outdir / "preview-volume-side.png", "near side / 75 deg")
    return 0


if __name__ == "__main__":
    sys.exit(main())
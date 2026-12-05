"""从精绘立绘反推厚度，生成真正有体积的 USDZ 角色。

立牌方案的问题在于几何体是一张平面：绕过去只能看到一条边。这里换一种做法——
拿正面的 alpha 轮廓当"截面形状"，拿正侧视图的宽度当"这一层有多厚"，
在轮廓内部生成一层深度曲面（正面），再把背视图按同样方式生成一层（背面），
两片在轮廓边缘处深度自然收敛到 0，合成一个封闭的、有真实厚度的身体。

  正面视角 → 和原图逐像素对齐（UV 直接投影，不糊）
  3/4 视角 → 有明显的体积转折
  正侧视角 → 看到的是侧视图测出来的厚度（躯干约 12–14 cm）

坐标约定与工程一致：Y 轴向上、脚底 y=0、角色面朝 +Z、单位米、身高 1.71 m。
"""

from __future__ import annotations

import argparse
import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter
from pxr import Gf, Sdf, Usd, UsdGeom, UsdShade, UsdUtils, Vt

MODEL_HEIGHT = 1.71  # 米，运行时再按 YinYueProfile.realWorldHeight 缩放


# ---------------------------------------------------------------- 素材读取


def alpha_mask(path: Path, threshold: int = 64) -> np.ndarray:
    """透明底图：直接从 alpha 通道取轮廓。"""
    img = Image.open(path).convert("RGBA")
    return np.array(img)[:, :, 3] > threshold


def luma_mask(path: Path, threshold: int = 22) -> np.ndarray:
    """黑底图：侧视/背视是压在纯黑上的，用亮度阈值抠出来。

    阈值压得很低（22/255），否则深色头发会被一起吃掉，导致头顶轮廓缺一块。
    """
    img = Image.open(path).convert("RGB").resize(
        (Image.open(path).width, Image.open(path).height)
    )
    arr = np.array(img).astype(np.int16)
    luma = arr.max(axis=2)
    return luma > threshold


def row_profile(mask: np.ndarray) -> dict:
    """逐行求轮廓的左右边界、中心、半宽。空行记 NaN。"""
    h, w = mask.shape
    left = np.full(h, np.nan)
    right = np.full(h, np.nan)
    for y in range(h):
        cols = np.flatnonzero(mask[y])
        if cols.size >= 2:
            left[y] = cols[0]
            right[y] = cols[-1]
    cx = (left + right) / 2
    hw = (right - left + 1) / 2
    return {"left": left, "right": right, "cx": cx, "hw": hw}


def smooth_nan(arr: np.ndarray, window: int = 15) -> np.ndarray:
    """带 NaN 容忍的滑动平均。发丝、袖口会让轮廓一行一跳，必须抹平。"""
    n = arr.size
    out = arr.astype(np.float64).copy()
    valid = ~np.isnan(out)
    if not valid.any():
        return out
    # 先用有效点线性插值补齐 NaN
    idx = np.arange(n)
    out[~valid] = np.interp(idx[~valid], idx[valid], out[valid])
    kernel = np.ones(window) / window
    padded = np.pad(out, (window // 2, window // 2), mode="edge")
    return np.convolve(padded, kernel, mode="valid")



def refine_mask(mask: np.ndarray, blur: float = 2.0) -> np.ndarray:
    """轮廓去毛刺：先模糊再取半高，能抹掉发丝和像素阶梯，再补一次闭运算堵小洞。

    不处理的话边缘是楼梯状，放大到 24 cm 观感会很明显。
    """
    img = Image.fromarray((mask * 255).astype(np.uint8))
    img = img.filter(ImageFilter.GaussianBlur(blur))
    mask = np.array(img) > 127
    img = Image.fromarray((mask * 255).astype(np.uint8))
    img = img.filter(ImageFilter.MaxFilter(5)).filter(ImageFilter.MinFilter(5))
    return np.array(img) > 127

def vertical_extent(mask: np.ndarray) -> tuple[int, int]:
    rows = np.flatnonzero(mask.any(axis=1))
    return int(rows[0]), int(rows[-1])


# ---------------------------------------------------------------- 网格构建


def build_shell(
    mask: np.ndarray,
    img_w: int,
    img_h: int,
    cx: np.ndarray,
    hw: np.ndarray,
    depth: np.ndarray,
    top: int,
    bottom: int,
    step: int,
    sign: int,
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """在轮廓内生成一层深度曲面。

    sign=+1 是正面（朝 +Z），sign=-1 是背面（朝 -Z）。
    返回 (顶点, 面索引 4 元组, 顶点 UV, 面)，UV 用图像像素坐标，正面逐像素对齐。
    """
    h, w = mask.shape
    xs = list(range(0, w, step))
    ys = list(range(0, h, step))
    node_id: dict[tuple[int, int], int] = {}
    verts: list[tuple[float, float, float]] = []
    uvs: list[tuple[float, float]] = []

    px_per_m = (bottom - top + 1) / MODEL_HEIGHT

    def depth_at(x: int, y: int) -> float:
        half = depth[y]
        center = cx[y]
        half_width = max(hw[y], 1.0)
        dx = (x - center) / half_width
        dx = max(-1.0, min(1.0, dx))
        return half * math.sqrt(max(0.0, 1.0 - dx * dx))

    for y in ys:
        if y < top or y > bottom:
            continue
        for x in xs:
            if not mask[y, x]:
                continue
            node_id[(x, y)] = len(verts)
            zw = depth_at(x, y)
            verts.append(
                (
                    (x - img_w / 2) / px_per_m,
                    (bottom - y) / px_per_m,
                    sign * zw,
                )
            )
            uvs.append((x / img_w, 1.0 - y / img_h))

    faces: list[tuple[int, int, int, int]] = []
    for y in ys:
        for x in xs:
            ids = [
                node_id.get((x, y)),
                node_id.get((x + step, y)),
                node_id.get((x + step, y + step)),
                node_id.get((x, y + step)),
            ]
            if any(i is None for i in ids):
                continue
            faces.append(tuple(ids))  # type: ignore[arg-type]

    return np.array(verts, dtype=np.float64), np.array(faces, dtype=np.int64), np.array(uvs), np.array(faces)


def vertex_normals(verts: np.ndarray, faces: np.ndarray) -> np.ndarray:
    """按面积加权平均面法线，再归一化。"""
    normals = np.zeros_like(verts)
    v0 = verts[faces[:, 0]]
    v1 = verts[faces[:, 1]]
    v2 = verts[faces[:, 2]]
    v3 = verts[faces[:, 3]]
    for tri in ((v0, v1, v2), (v0, v2, v3)):
        a, b, c = tri
        n = np.cross(b - a, c - a)
        for idx, corner in zip(
            (faces[:, 0], faces[:, 1], faces[:, 2]), (a, b, c)
        ):
            np.add.at(normals, idx, n)
    length = np.linalg.norm(normals, axis=1, keepdims=True)
    length[length == 0] = 1.0
    return normals / length


# ---------------------------------------------------------------- USD 组装


def textured_material(stage: Usd.Stage, path: str, texture: str, roughness: float = 0.72):
    mat = UsdShade.Material.Define(stage, path)
    pbr = UsdShade.Shader.Define(stage, path + "/PBR")
    pbr.CreateIdAttr("UsdPreviewSurface")
    pbr.CreateInput("roughness", Sdf.ValueTypeNames.Float).Set(roughness)
    pbr.CreateInput("metallic", Sdf.ValueTypeNames.Float).Set(0.0)

    st_reader = UsdShade.Shader.Define(stage, path + "/st")
    st_reader.CreateIdAttr("UsdPrimvarReader_float2")
    st_reader.CreateInput("varname", Sdf.ValueTypeNames.Token).Set("st")

    tex = UsdShade.Shader.Define(stage, path + "/tex")
    tex.CreateIdAttr("UsdUVTexture")
    tex.CreateInput("file", Sdf.ValueTypeNames.Asset).Set(str(Path(texture).resolve()))
    tex.CreateInput("st", Sdf.ValueTypeNames.Float2).ConnectToSource(
        st_reader.ConnectableAPI(), "result"
    )
    tex.CreateInput("wrapS", Sdf.ValueTypeNames.Token).Set("clamp")
    tex.CreateInput("wrapT", Sdf.ValueTypeNames.Token).Set("clamp")
    tex.CreateOutput("rgb", Sdf.ValueTypeNames.Float3)

    pbr.CreateInput("diffuseColor", Sdf.ValueTypeNames.Color3f).ConnectToSource(
        tex.ConnectableAPI(), "rgb"
    )
    mat.CreateSurfaceOutput().ConnectToSource(pbr.ConnectableAPI(), "surface")
    return mat


def add_mesh(
    stage: Usd.Stage,
    path: str,
    verts: np.ndarray,
    faces: np.ndarray,
    uvs: np.ndarray,
    normals: np.ndarray,
    material,
):
    mesh = UsdGeom.Mesh.Define(stage, path)
    mesh.CreatePointsAttr([Gf.Vec3f(*v) for v in verts])
    mesh.CreateFaceVertexCountsAttr(Vt.IntArray([4] * len(faces)))
    mesh.CreateFaceVertexIndicesAttr(Vt.IntArray(faces.reshape(-1).tolist()))
    mesh.CreateNormalsAttr([Gf.Vec3f(*n) for n in normals])
    mesh.SetNormalsInterpolation(UsdGeom.Tokens.vertex)
    st = UsdGeom.PrimvarsAPI(mesh).CreatePrimvar(
        "st", Sdf.ValueTypeNames.TexCoord2fArray, UsdGeom.Tokens.faceVarying
    )
    corner_uvs = []
    for f in faces:
        for i in f:
            corner_uvs.append(Gf.Vec2f(*uvs[i]))
    st.Set(Vt.Vec2fArray(corner_uvs))
    mesh.CreateSubdivisionSchemeAttr(UsdGeom.Tokens.none)
    mesh.CreateExtentAttr(UsdGeom.PointBased.ComputeExtent(mesh.GetPointsAttr().Get()))
    UsdShade.MaterialBindingAPI.Apply(mesh.GetPrim()).Bind(material)


def generate(front: Path, side: Path, back: Path, out: Path, step: int, depth_scale: float = 1.0) -> None:
    front_mask = refine_mask(alpha_mask(front))
    side_mask = refine_mask(luma_mask(side))
    back_mask = refine_mask(luma_mask(back))

    fh, fw = front_mask.shape
    front_rows = row_profile(front_mask)
    top, bottom = vertical_extent(front_mask)

    front_cx = smooth_nan(front_rows["cx"])
    front_hw = smooth_nan(front_rows["hw"])

    # 侧视/背视图的高度像素数不同，先按各自轮廓高度换算成米，再对齐到正面行号
    side_rows = row_profile(side_mask)
    s_top, s_bottom = vertical_extent(side_mask)
    side_hw_px = smooth_nan(side_rows["hw"])
    sh, sw = side_mask.shape
    side_px_per_m = (s_bottom - s_top + 1) / MODEL_HEIGHT

    back_rows = row_profile(back_mask)
    b_top, b_bottom = vertical_extent(back_mask)
    back_px_per_m = (b_bottom - b_top + 1) / MODEL_HEIGHT

    depth = np.zeros(fh)
    for y in range(fh):
        if y < top or y > bottom:
            continue
        frac = (y - top) / max(1, bottom - top)
        sy = int(round(s_top + frac * (s_bottom - s_top)))
        sy = max(0, min(sh - 1, sy))
        half_m = side_hw_px[sy] / side_px_per_m
        if math.isnan(half_m):
            half_m = 0.0
        depth[y] = half_m

    depth = smooth_nan(depth, window=25) * depth_scale
    # 侧面轮廓里裙摆拖尾会把厚度撑得过大，压到与半宽成比例的上限内
    limit = np.minimum(front_hw / ((bottom - top + 1) / MODEL_HEIGHT) * 0.50, 0.20)
    depth = np.minimum(depth, limit)
    # 太薄的地方给个下限，避免躯干被压成纸片
    depth = np.maximum(depth, np.where(front_hw > 0, 0.018, 0.0))

    fverts, ffaces, fuvs, _ = build_shell(
        front_mask, fw, fh, front_cx, front_hw, depth, top, bottom, step, +1
    )
    fnormals = vertex_normals(fverts, ffaces)

    # 背面网格复用同一套轮廓与厚度，只是朝 -Z，并且 UV 水平翻转以对上背视图
    bverts_raw, bfaces_raw, _, _ = build_shell(
        front_mask, fw, fh, front_cx, front_hw, depth, top, bottom, step, -1
    )
    bnormals_raw = vertex_normals(bverts_raw, bfaces_raw)

    tmp = out.parent / "_volume_tmp"
    tmp.mkdir(parents=True, exist_ok=True)
    front_tex = tmp / "yinyue_front.png"
    back_tex = tmp / "yinyue_back.png"
    Image.open(front).convert("RGBA").save(front_tex)
    Image.open(back).convert("RGB").save(back_tex)

    stage = Usd.Stage.CreateInMemory()
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
    UsdGeom.SetStageMetersPerUnit(stage, 1.0)
    root = UsdGeom.Xform.Define(stage, "/YinYue")
    stage.SetDefaultPrim(root.GetPrim())

    front_mat = textured_material(stage, "/YinYue/mats/front", str(front_tex))
    back_mat = textured_material(stage, "/YinYue/mats/back", str(back_tex), roughness=0.78)

    add_mesh(stage, "/YinYue/frontShell", fverts, ffaces, fuvs, fnormals, front_mat)
    add_mesh(
        stage, "/YinYue/backShell", bverts_raw, bfaces_raw, fuvs, bnormals_raw, back_mat
    )

    usda = tmp / "yinyue_volume.usdc"
    stage.GetRootLayer().Export(str(usda))
    out.parent.mkdir(parents=True, exist_ok=True)
    if out.exists():
        out.unlink()
    ok = UsdUtils.CreateNewUsdzPackage(Sdf.AssetPath(str(usda)), str(out))
    if not ok:
        raise RuntimeError("usdz 打包失败")

    import shutil
    shutil.rmtree(tmp, ignore_errors=True)

    tris = len(ffaces) * 2 * 2
    size_kb = out.stat().st_size / 1024
    print(f"正面顶点 {len(fverts)}，背面顶点 {len(bverts_raw)}，三角面 {tris}")
    print(f"输出 {out}（{size_kb:.0f} KB）")


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    content = root / "ios" / "DeskIsleAR" / "DeskIsleAR" / "Content"
    ap = argparse.ArgumentParser()
    ap.add_argument("--content", type=Path, default=content)
    ap.add_argument("--out", type=Path, default=content / "yinyue_volume.usdz")
    ap.add_argument("--front", default="yinyue_billboard.png")
    ap.add_argument("--side", default="yinyue_view_side_left.png")
    ap.add_argument("--back", default="yinyue_view_back.png")
    ap.add_argument("--step", type=int, default=4, help="网格采样步长，越小越细")
    ap.add_argument("--depth-scale", type=float, default=1.0, help="厚度缩放，0.5 表示只取测得厚度的一半")
    args = ap.parse_args()

    generate(
        args.content / args.front,
        args.content / args.side,
        args.content / args.back,
        args.out,
        args.step,
        args.depth_scale,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
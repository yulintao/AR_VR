"""用候选立绘投影贴图 + Aurora 蒙皮骨架，在 Blender 里制作广寒宫舞蹈并导出 USDZ。

流程：
1. MMD Tools 导入安娜丝塔夏 PMX，核对 MMD 辅助骨命名（肩P/腕捩/足D 等）；
2. 把 yinyue_candidates 的六视角立绘投影到 Aurora 网格，烘 2048 贴图；
3. 在 Aurora 的 67 根骨骼上编排广寒宫风格舞蹈（云手、袖摆、侧步、发尾/裙摆次级动作）；
4. 导出单一蒙皮 USDZ，并修正 upAxis 与根节点立起变换，供 RealityKit 直接播放。
"""
from __future__ import annotations

import math
import sys
import tempfile
import zipfile
from pathlib import Path

import bpy
import numpy as np
from mathutils import Quaternion

ROOT = Path(r"e:/code/AR_VR")
GLB = ROOT / "assets/dcc/aurora-rigged-70k.glb"
VIEWS_NPZ = ROOT / "build/guanghanggong/views.npz"
TEX_OUT = ROOT / "build/guanghanggong/yinyue_atlas.png"
PMX = ROOT / "assets/mmd/anastasia/安娜丝塔夏.pmx"
USDZ_OUT = ROOT / "ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz"

FPS = 30
FRAMES = 600
STEP = 6
TEX_SIZE = 2048
ACTION_NAME = "GuangHanGong"

HELPER_BONES = [
    "肩P.L", "肩P.R", "腕捩.L", "腕捩.R", "手捩.L", "手捩.R",
    "足D.L", "足D.R", "ひざD.L", "ひざD.R", "足首D.L", "足首D.R",
]


def import_mmd_reference() -> list[str]:
    """用 MMD Tools 导入参考骨架，返回存在的辅助骨名。"""
    try:
        bpy.ops.preferences.addon_enable(module="bl_ext.blender_org.mmd_tools")
        bpy.ops.mmd_tools.import_model(filepath=str(PMX), scale=0.08)
        arms = [o for o in bpy.data.objects if o.type == "ARMATURE" and "安娜丝塔夏" in o.name]
        if arms:
            names = set(arms[0].data.bones.keys())
            found = [n for n in HELPER_BONES if n in names]
            print(f"[MMD Tools] 参考骨架辅助骨 {len(found)}/{len(HELPER_BONES)}: {found}")
            for obj in list(bpy.data.objects):
                if obj.name.startswith("安娜丝塔夏"):
                    bpy.data.objects.remove(obj, do_unlink=True)
            return found
        print("[MMD Tools] 未找到参考骨架，继续用 Aurora 自带 67 骨骼")
    except Exception as exc:  # pragma: no cover - 插件不可用时不应中断主流程
        print(f"[MMD Tools] 导入参考骨架失败：{exc}")
    return []


# ---------------------------------------------------------------- 贴图投影

def load_views():
    data = np.load(VIEWS_NPZ)
    return [
        (float(a), data["masks"][i].astype(bool), data["rgbs"][i].astype(np.float32))
        for i, a in enumerate(data["angles"])
    ]


def row_profile(mask, rows):
    canvas = mask.shape[0]
    col = np.arange(canvas)
    lo = np.full(rows, np.nan)
    hi = np.full(rows, np.nan)
    for r in range(rows):
        y = int(np.clip((1.0 - (r + 0.5) / rows) * canvas, 0, canvas - 1))
        xs = col[mask[y]]
        if xs.size:
            lo[r] = (xs.min() + 0.5) / canvas - 0.5
            hi[r] = (xs.max() + 0.5) / canvas - 0.5
    ok = ~np.isnan(lo)
    if ok.sum() < 2:
        return np.zeros(rows), np.ones(rows)
    idx = np.arange(rows)
    lo = np.interp(idx, idx[ok], lo[ok])
    hi = np.interp(idx, idx[ok], hi[ok])
    return 0.5 * (lo + hi), np.maximum(0.5 * (hi - lo), 1e-3)


def sample_view(angle, mask, rgb, pts, rows=192):
    a = math.radians(angle)
    u = pts[:, 0] * math.cos(a) + pts[:, 2] * math.sin(a)
    v = np.clip(pts[:, 1], 0.0, 1.0)

    canvas = mask.shape[0]
    a_c, a_h = row_profile(mask, rows)
    m_c, m_h = rt_row_extents(v, u, rows)

    r = np.clip((v * rows).astype(int), 0, rows - 1)
    u_art = a_c[r] + (u - m_c[r]) / m_h[r] * a_h[r] * 0.92

    fx = np.clip((u_art + 0.5) * canvas - 0.5, 0, canvas - 1.001)
    fy = np.clip((1.0 - v) * canvas - 0.5, 0, canvas - 1.001)
    x0 = np.floor(fx).astype(int)
    y0 = np.floor(fy).astype(int)
    tx, ty = (fx - x0)[:, None], (fy - y0)[:, None]
    c = ((rgb[y0, x0] * (1 - tx) + rgb[y0, x0 + 1] * tx) * (1 - ty)
         + (rgb[y0 + 1, x0] * (1 - tx) + rgb[y0 + 1, x0 + 1] * tx) * ty).astype(np.float32)

    bad = ~mask[y0, x0]
    if bad.any():
        c[bad] = nearest_color(mask, rgb, fx[bad], fy[bad])
    return c


def rt_row_extents(vals, us, rows):
    idx = np.clip((vals * rows).astype(int), 0, rows - 1)
    lo = np.full(rows, np.nan)
    hi = np.full(rows, np.nan)
    for r in range(rows):
        m = idx == r
        if m.any():
            lo[r], hi[r] = us[m].min(), us[m].max()
    ok = ~np.isnan(lo)
    if ok.sum() < 2:
        return np.zeros(rows), np.ones(rows)
    idx_all = np.arange(rows)
    lo = np.interp(idx_all, idx_all[ok], lo[ok])
    hi = np.interp(idx_all, idx_all[ok], hi[ok])
    return 0.5 * (lo + hi), np.maximum(0.5 * (hi - lo), 1e-3)


def nearest_color(mask, rgb, fx, fy):
    """剪影外兜底：在 7×7 邻域里找最近的剪影像素。"""
    h, w = mask.shape
    x = np.clip(np.round(fx).astype(int), 0, w - 1)
    y = np.clip(np.round(fy).astype(int), 0, h - 1)
    out = np.full((len(x), 3), 225.0, dtype=np.float32)
    for dy in range(-5, 6):
        for dx in range(-5, 6):
            yy = np.clip(y + dy, 0, h - 1)
            xx = np.clip(x + dx, 0, w - 1)
            take = mask[yy, xx] & (out[:, 0] == 225.0)
            if take.any():
                out[take] = rgb[yy[take], xx[take]]
    return out


def blend_views(views, pts):
    # 多视角线性混色会把脸和裙摆的边缘揉成马赛克；这里按最近视角取色，
    # 再用网格平滑把相邻视角的接缝抹平，颜色块更干净。
    az = np.degrees(np.arctan2(pts[:, 0], pts[:, 2]))
    angles = np.array([v[0] for v in views], dtype=np.float64)
    diff = np.abs((angles[None, :] - az[:, None] + 180.0) % 360.0 - 180.0)
    pick = np.argmin(diff, axis=1)
    acc = np.zeros((len(pts), 3), dtype=np.float32)
    for k, (angle, mask, rgb) in enumerate(views):
        sel = pick == k
        if sel.any():
            acc[sel] = sample_view(angle, mask, rgb, pts[sel])
    return acc


def mesh_sample_points(obj):
    world = np.array([tuple(obj.matrix_world @ v.co) for v in obj.data.vertices], dtype=np.float64)
    z0 = world[:, 2].min()
    h = max(world[:, 2].max() - z0, 1e-6)
    # retexture_views 用 (x, 高度, 深度)，Blender 的前方是 -Y，所以深度取 -y。
    return np.column_stack([
        (world[:, 0] - 0.5 * (world[:, 0].min() + world[:, 0].max())) / h,
        (world[:, 2] - z0) / h,
        -world[:, 1] / h,
    ])


def mesh_triangles(obj):
    mesh = obj.data
    mesh.calc_loop_triangles()
    tris = np.array([tuple(t.vertices) for t in mesh.loop_triangles], dtype=np.int64)
    uv_layer = mesh.uv_layers.active
    if uv_layer is None:
        return tris, None
    uvs = np.zeros((len(tris), 3, 2), dtype=np.float64)
    for i, tri in enumerate(mesh.loop_triangles):
        for k, li in enumerate(tri.loops):
            uvs[i, k] = uv_layer.data[li].uv
    return tris, uvs


def smooth_colors(pts, tris, colors, iterations=12, keep=0.80):
    e = np.concatenate([tris[:, [0, 1]], tris[:, [1, 2]], tris[:, [2, 0]]], axis=0)
    e = np.concatenate([e, e[:, ::-1]], axis=0)
    deg = np.bincount(e[:, 0], minlength=len(pts)).astype(np.float64)
    deg[deg == 0] = 1.0
    col = colors.astype(np.float64).copy()
    for _ in range(iterations):
        acc = np.zeros_like(col)
        np.add.at(acc, e[:, 0], col[e[:, 1]])
        col = col * keep + (acc / deg[:, None]) * (1.0 - keep)
    return col


def bake_texture(pts, tris, uvs, cols, size=TEX_SIZE):
    img = np.zeros((size, size, 3), dtype=np.float32)
    covered = np.zeros((size, size), dtype=bool)
    for t in range(len(tris)):
        uv3 = uvs[t]
        u = uv3[:, 0].copy()
        v = uv3[:, 1]
        if u.max() - u.min() > 0.5:
            u = np.where(u < 0.5, u + 1.0, u)
        for shift in ([0.0, -1.0] if u.max() > 1.0 else [0.0]):
            xs = (u + shift) * (size - 1)
            ys = (1.0 - v) * (size - 1)
            x0, x1 = int(max(0, np.floor(xs.min()))), int(min(size - 1, np.ceil(xs.max())))
            y0, y1 = int(max(0, np.floor(ys.min()))), int(min(size - 1, np.ceil(ys.max())))
            if x1 < x0 or y1 < y0:
                continue
            d = ((ys[1] - ys[2]) * (xs[0] - xs[2])
                 + (xs[2] - xs[1]) * (ys[0] - ys[2]))
            if abs(d) < 1e-9:
                continue
            xg, yg = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
            w0 = ((ys[1] - ys[2]) * (xg - xs[2]) + (xs[2] - xs[1]) * (yg - ys[2])) / d
            w1 = ((ys[2] - ys[0]) * (xg - xs[2]) + (xs[0] - xs[1]) * (yg - ys[2])) / d
            w2 = 1.0 - w0 - w1
            m = (w0 >= -0.05) & (w1 >= -0.05) & (w2 >= -0.05)
            if not m.any():
                continue
            c = (w0[m][:, None] * cols[tris[t][0]]
                 + w1[m][:, None] * cols[tris[t][1]]
                 + w2[m][:, None] * cols[tris[t][2]])
            img[y0:y1 + 1, x0:x1 + 1][m] = c
            covered[y0:y1 + 1, x0:x1 + 1][m] = True
    filled, cov = img.copy(), covered.copy()
    for _ in range(48):
        for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ri = np.roll(np.roll(filled, dy, axis=0), dx, axis=1)
            rc = np.roll(np.roll(cov, dy, axis=0), dx, axis=1)
            take = (~cov) & rc
            filled[take] = ri[take]
            cov = cov | take
    # 仍未被 UV 三角覆盖的缝用已覆盖区域的中位色填，避免真机上出现黑斑。
    if covered.any():
        median = np.median(filled[covered], axis=0)
        filled[~cov] = median
    print(f"[贴图] 烘焙 {size}×{size}，覆盖 {covered.mean():.3f}")
    return np.clip(filled, 0, 255).astype(np.uint8)


def apply_texture(obj):
    pts = mesh_sample_points(obj)
    tris, uvs = mesh_triangles(obj)
    if uvs is None:
        raise RuntimeError("Aurora 网格没有 UV，无法投影候选立绘")
    views = load_views()
    raw = blend_views(views, pts)
    # 银白候选图本身对比很低，投影后再轻度拉开，避免真机环境光下糊成一片白。
    raw = np.clip((raw - 128.0) * 1.22 + 128.0, 0, 255)
    cols = smooth_colors(pts, tris, raw, iterations=24, keep=0.72)
    rgba = bake_texture(pts, tris, uvs, cols)

    # Blender 的 image.pixels 固定按 RGBA 四个通道存放，即使 alpha=False 也要喂满。
    rgba4 = np.concatenate([
        rgba[::-1].astype(np.float32) / 255.0,
        np.ones((TEX_SIZE, TEX_SIZE, 1), dtype=np.float32),
    ], axis=2)
    image = bpy.data.images.new("yinyue_guanghanggong", width=TEX_SIZE, height=TEX_SIZE, alpha=False)
    image.pixels.foreach_set(rgba4.reshape(-1))
    image.filepath_raw = str(TEX_OUT)
    image.file_format = "PNG"
    image.save()
    print(f"[贴图] 写出 {TEX_OUT}  {TEX_OUT.stat().st_size / 1024:.0f} KB")

    for mat in obj.data.materials:
        if not mat.use_nodes:
            mat.use_nodes = True
        nodes = mat.node_tree.nodes
        links = mat.node_tree.links
        bsdf = next((n for n in nodes if n.type == "BSDF_PRINCIPLED"), None)
        if bsdf is None:
            continue
        for link in list(links):
            if link.to_node == bsdf and link.to_socket.name == "Base Color":
                links.remove(link)
        tex = nodes.new("ShaderNodeTexImage")
        tex.name = "CandidateProjection"
        tex.image = image
        tex.location = (-420, 200)
        links.new(tex.outputs["Color"], bsdf.inputs["Base Color"])
        bsdf.inputs["Roughness"].default_value = 0.52
        bsdf.inputs["Metallic"].default_value = 0.0


# ---------------------------------------------------------------- 舞蹈编排

def world_delta_quat(name, arm, *rotations):
    """把世界轴旋转序列转成骨骼局部四元数。"""
    rest = arm.data.bones[name].matrix_local.to_quaternion()
    world = Quaternion()
    for axis, degree in rotations:
        world = world @ Quaternion(axis, math.radians(degree))
    return rest.inverted() @ world @ rest


def key_bone(arm, name, frame, *rotations, location=None):
    pb = arm.pose.bones.get(name)
    if pb is None:
        return
    pb.rotation_mode = "QUATERNION"
    pb.rotation_quaternion = world_delta_quat(name, arm, *rotations)
    pb.keyframe_insert(data_path="rotation_quaternion", frame=frame)
    if location is not None:
        pb.location = location
        pb.keyframe_insert(data_path="location", frame=frame)


def choreograph(arm):
    if arm.animation_data:
        arm.animation_data.action = None
    action = bpy.data.actions.new(ACTION_NAME)
    arm.animation_data_create().action = action

    for pb in arm.pose.bones:
        pb.rotation_mode = "QUATERNION"
        pb.rotation_quaternion = Quaternion()
        pb.location = (0, 0, 0)

    X = (1, 0, 0)
    Y = (0, 1, 0)
    Z = (0, 0, 1)

    for frame in range(1, FRAMES + 1, STEP):
        t = (frame - 1) / FPS
        p = 2 * math.pi * t / 10.0          # 10 秒一个云手循环
        slow = 2 * math.pi * t / 20.0       # 20 秒一个完整乐句
        s = math.sin(p)
        s2 = math.sin(p + math.pi / 2)
        ss = math.sin(slow)
        cc = math.cos(slow)

        # 重心：左右移、上下起伏、整身转向，幅度要足够在 AR 小尺度下看清
        hips_loc = (
            0.018 * math.sin(p),
            0.012 * math.sin(p + 0.8),
            0.010 * math.sin(2 * p),
        )
        key_bone(arm, "Hips", frame, (Y, 9.0 * s), (Z, 18.0 * s2), (X, 5.0 * ss), location=hips_loc)
        key_bone(arm, "Spine", frame, (Y, -6.0 * s), (Z, -9.0 * s2), (X, 4.0 * math.sin(p + 0.5)))
        key_bone(arm, "Chest", frame, (Y, -5.0 * s2), (Z, -11.0 * s), (X, 5.0 * cc))
        key_bone(arm, "Neck", frame, (Y, 5.0 * s), (X, -3.0 * math.sin(p + 0.3)))
        key_bone(arm, "Head", frame, (Y, 8.0 * s2), (Z, 10.0 * s), (X, -4.0 * cc))

        # 云手：大袖交替上扬、横扫、回收，左右反相形成明显的舞蹈轮廓
        for side, sign, phase in (("Left", 1, 0.0), ("Right", -1, math.pi)):
            q = p + phase
            raise_deg = 45.0 + 25.0 * math.sin(q)
            sweep_deg = 28.0 * math.sin(q + math.pi / 2)
            forward_deg = 26.0 * math.sin(q + 0.7)
            twist_deg = 12.0 * math.sin(q + 1.4)
            key_bone(arm, f"{side}Shoulder", frame,
                     (Y, sign * 5.0 * math.sin(q)), (Z, sign * 4.0 * math.sin(q + 0.4)))
            key_bone(arm, f"{side}UpperArm", frame,
                     (Y, sign * raise_deg), (Z, sign * (forward_deg + sweep_deg)), (X, twist_deg))
            key_bone(arm, f"{side}LowerArm", frame,
                     (Y, sign * (30.0 + 18.0 * math.sin(q + 0.9))),
                     (Z, sign * 10.0 * math.sin(q + 0.2)))
            key_bone(arm, f"{side}Hand", frame,
                     (Y, sign * 16.0 * math.sin(q + 1.2)), (Z, sign * 10.0 * math.sin(q)))
            for finger in ("Index", "Middle", "Ring", "Pinky", "Thumb"):
                for seg in (1, 2, 3):
                    key_bone(arm, f"{side}{finger}{seg}", frame,
                             (X, 6.0 * math.sin(q + 0.2 * seg)))

        # 侧步与屈膝：脚只轻微离地，但膝踝和重心要明显交替
        for side, sign, phase in (("Left", 1, 0.0), ("Right", -1, math.pi)):
            q = p + phase
            key_bone(arm, f"{side}UpperLeg", frame,
                     (Y, sign * 11.0 * math.sin(q)), (X, 7.0 * math.sin(q + 0.6)))
            key_bone(arm, f"{side}LowerLeg", frame, (X, 12.0 + 8.0 * math.sin(q + 1.0)))
            key_bone(arm, f"{side}Foot", frame, (X, -6.0 - 3.0 * math.sin(q + 1.2)))
            key_bone(arm, f"{side}Toes", frame, (X, 5.0 * math.sin(q + 1.4)))

        # 裙摆与发尾：滞后于重心，层级间逐节放大
        for part, axis, amp in (
            ("Skirt_F1", X, 8.0), ("Skirt_F2", X, 12.0),
            ("Skirt_B1", X, 7.0), ("Skirt_B2", X, 11.0),
            ("Skirt_L1", Z, 9.0), ("Skirt_L2", Z, 13.0),
            ("Skirt_R1", Z, 9.0), ("Skirt_R2", Z, 13.0),
        ):
            key_bone(arm, part, frame, (axis, amp * math.sin(p - 0.6)))

        for side, phase in (("Left", 0.0), ("Right", 0.35)):
            for i in range(1, 5):
                key_bone(arm, f"HairTail_{side}{i}", frame,
                         (Y, (4.0 + 2.4 * i) * math.sin(p - 0.25 * i + phase)),
                         (X, (2.0 + 1.2 * i) * math.sin(p - 0.35 * i + phase)))

    scene = bpy.context.scene
    scene.frame_start = 1
    scene.frame_end = FRAMES
    scene.render.fps = FPS
    print(f"[舞蹈] {ACTION_NAME}: {FRAMES} 帧 @ {FPS}fps，{FRAMES / FPS:.1f} 秒")
    return action


# ---------------------------------------------------------------- USDZ 导出

def export_usdz(arm):
    if USDZ_OUT.exists():
        USDZ_OUT.unlink()
    kwargs = dict(
        filepath=str(USDZ_OUT),
        export_animation=True,
        export_materials=True,
        export_uvmaps=True,
        export_global_up_selection="Y",
    )
    try:
        bpy.ops.wm.usd_export(export_textures=True, **kwargs)
    except TypeError:
        bpy.ops.wm.usd_export(**kwargs)

    from pxr import Usd, UsdGeom, UsdUtils

    stage = Usd.Stage.Open(str(USDZ_OUT))
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
    root = stage.GetDefaultPrim() or next(iter(stage.GetPseudoRoot().GetChildren()))
    UsdGeom.Xformable(root).AddRotateXOp().Set(-90)
    with tempfile.TemporaryDirectory() as td:
        usda = Path(td) / "yinyue_animated.usda"
        stage.GetRootLayer().Export(str(usda))
        del stage
        with zipfile.ZipFile(USDZ_OUT) as z:
            for item in z.namelist():
                if item.lower().endswith((".png", ".jpg", ".jpeg")):
                    target = Path(td) / item
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(z.read(item))
        USDZ_OUT.unlink()
        if not UsdUtils.CreateNewUsdzPackage(str(usda), str(USDZ_OUT)):
            raise RuntimeError("USDZ 重打包失败")
    print(f"[导出] {USDZ_OUT}  {USDZ_OUT.stat().st_size / 1024 / 1024:.1f} MB")


def main():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    import_mmd_reference()

    bpy.ops.import_scene.gltf(filepath=str(GLB))
    arm = next(o for o in bpy.data.objects if o.type == "ARMATURE" and "Hips" in o.data.bones)
    mesh = max((o for o in bpy.data.objects if o.type == "MESH"), key=lambda o: len(o.data.vertices))
    print(f"[模型] {mesh.name}  {len(mesh.data.vertices)} 顶点，{len(arm.data.bones)} 骨骼")

    apply_texture(mesh)
    choreograph(arm)
    export_usdz(arm)


if __name__ == "__main__":
    main()

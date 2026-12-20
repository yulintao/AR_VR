"""从 Meshy 贴图 GLB 自动绑定人形骨骼，并同时导出 Unity FBX + iOS USDZ。

流水线：
  1. 导入 GLB，合并网格，计算包围盒；
  2. 生成 24 根人形骨骼（hips/spine/.../footR），按身体区域自动分配最多 4 根骨骼权重；
  3. 动画来源二选一：
       --motion-json  IRIS OUT 烘焙数据（blender_bake_anastasia_mmd.py 产出）
       未提供时      生成一段 IRIS OUT 风格的 465 帧循环舞步，便于本地跑通链路；
  4. 导出 FBX（axis_forward=-Z, axis_up=Y，给 Unity）和 USDZ（Y-up，给 RealityKit）。

用法：
  blender -b --python tools/blender_autorig_dual_export.py -- \
      --glb assets/meshy/yinyue_textured.glb \
      --out-dir build/autorig

  # 用真实 IRIS OUT 动作：
  blender -b --python tools/blender_autorig_dual_export.py -- \
      --glb assets/meshy/yinyue_textured.glb \
      --motion-json ios/DeskIsleAR/DeskIsleAR/Content/iris_out_full_motion.json \
      --out-dir build/autorig
"""

from __future__ import annotations

import argparse
import json
import math
import sys
import tempfile
import zipfile
from pathlib import Path

import bpy
import numpy as np
from mathutils import Quaternion, Vector

# Y-up（RealityKit/MMD 常用） -> Blender Z-up
TO_RK = Quaternion((1, 0, 0), math.radians(-90))
FROM_RK = TO_RK.inverted()

# 逻辑骨骼 -> (父级, 起点, 终点)，坐标是相对身高的 Y-up 比例：
# x=左右，y=高度，z=朝前。转 Blender 时 (x, y, z) -> (x, -z, y)。
BONE_SPEC = [
    ("hips", None, (0, 0.52, 0), (0, 0.60, 0)),
    ("spine", "hips", (0, 0.60, 0), (0, 0.70, 0)),
    ("chest", "spine", (0, 0.70, 0), (0, 0.80, 0)),
    ("neck", "chest", (0, 0.80, 0), (0, 0.855, 0)),
    ("head", "neck", (0, 0.855, 0), (0, 0.985, 0)),
    ("hair", "head", (0, 0.86, -0.05), (0, 0.62, -0.075)),
    ("lidL", "head", (-0.0175, 0.935, 0.0465), (-0.0175, 0.918, 0.0465)),
    ("lidR", "head", (0.0175, 0.935, 0.0465), (0.0175, 0.918, 0.0465)),
    ("shoulderL", "chest", (-0.035, 0.785, 0), (-0.085, 0.78, 0)),
    ("upperArmL", "shoulderL", (-0.085, 0.78, 0), (-0.26, 0.78, 0)),
    ("foreArmL", "upperArmL", (-0.26, 0.78, 0), (-0.42, 0.78, 0)),
    ("handL", "foreArmL", (-0.42, 0.78, 0), (-0.48, 0.78, 0)),
    ("shoulderR", "chest", (0.035, 0.785, 0), (0.085, 0.78, 0)),
    ("upperArmR", "shoulderR", (0.085, 0.78, 0), (0.26, 0.78, 0)),
    ("foreArmR", "upperArmR", (0.26, 0.78, 0), (0.42, 0.78, 0)),
    ("handR", "foreArmR", (0.42, 0.78, 0), (0.48, 0.78, 0)),
    ("skirt", "hips", (0, 0.52, 0), (0, 0.18, 0)),
    ("skirtTip", "skirt", (0, 0.18, 0), (0, 0.02, 0.01)),
    ("thighL", "hips", (-0.035, 0.52, 0), (-0.04, 0.28, 0.005)),
    ("shinL", "thighL", (-0.04, 0.28, 0.005), (-0.042, 0.05, 0.01)),
    ("footL", "shinL", (-0.042, 0.05, 0.01), (-0.042, 0.015, 0.06)),
    ("thighR", "hips", (0.035, 0.52, 0), (0.04, 0.28, 0.005)),
    ("shinR", "thighR", (0.04, 0.28, 0.005), (0.042, 0.05, 0.01)),
    ("footR", "shinR", (0.042, 0.05, 0.01), (0.042, 0.015, 0.06)),
]
BONE_NAMES = [spec[0] for spec in BONE_SPEC]

# 运动 JSON 使用的语义名与这里一致，无需额外映射。
MOTION_MAP = {name: name for name in BONE_NAMES}


def to_blender(p, h, cx, cy, base_z) -> Vector:
    return Vector((cx + p[0] * h, cy - p[2] * h, base_z + p[1] * h))


def build_armature(h, cx, cy, base_z):
    data = bpy.data.armatures.new("AutoHumanoid")
    arm = bpy.data.objects.new("AutoHumanoidRig", data)
    bpy.context.collection.objects.link(arm)
    bpy.ops.object.select_all(action="DESELECT")
    arm.select_set(True)
    bpy.context.view_layer.objects.active = arm
    bpy.ops.object.mode_set(mode="EDIT")

    for name, parent, a, b in BONE_SPEC:
        bone = data.edit_bones.new(name)
        bone.head = to_blender(a, h, cx, cy, base_z)
        bone.tail = to_blender(b, h, cx, cy, base_z)
        bone.roll = 0
        bone.use_connect = False
        if parent:
            bone.parent = data.edit_bones[parent]

    bpy.ops.object.mode_set(mode="OBJECT")
    arm.show_in_front = True
    return arm


def seg_distance(v, a, b):
    ab = b - a
    denom = float(ab @ ab) or 1e-9
    t = np.clip(((v - a) @ ab) / denom, 0.0, 1.0)
    proj = a + t[:, None] * ab
    return np.linalg.norm(v - proj, axis=1)


def compute_auto_weights(mesh, h, cx, cy, base_z):
    """按身体区域 + 骨骼线段距离自动分配权重，最多 4 根骨骼。

    比 Blender bone-heat 稳定：Meshy 扫描体常有破面/内壁，heat 权重经常整片丢失。
    """
    world = np.array([tuple(mesh.matrix_world @ v.co) for v in mesh.data.vertices],
                     dtype=np.float64)
    # 回到 Y-up 比例坐标，与 BONE_SPEC 同一套语义
    p = np.stack([
        (world[:, 0] - cx) / h,
        (world[:, 2] - base_z) / h,
        -(world[:, 1] - cy) / h,
    ], axis=1)

    # 距离也在同一套 Y-up 比例坐标里算，和 BONE_SPEC 完全对齐
    dist = np.stack([
        seg_distance(p, np.array(a, dtype=np.float64), np.array(b, dtype=np.float64))
        for _, _, a, b in BONE_SPEC
    ], axis=1)

    idx = {name: i for i, name in enumerate(BONE_NAMES)}
    allow = np.zeros((len(p), len(BONE_NAMES)), dtype=bool)
    y, x, z = p[:, 1], np.abs(p[:, 0]), p[:, 2]

    up = y > 0.80
    for name in ("neck", "head", "chest"):
        allow[up, idx[name]] = True
    allow[up & (z < -0.02), idx["hair"]] = True

    mid = (y > 0.52) & (y <= 0.80)
    for name in ("chest", "spine", "shoulderL", "shoulderR",
                 "upperArmL", "upperArmR", "foreArmL", "foreArmR", "neck"):
        allow[mid, idx[name]] = True

    hand = (x > 0.085) & (y <= 0.58) & (y > 0.30)
    for name in ("foreArmL", "foreArmR", "handL", "handR", "upperArmL", "upperArmR"):
        allow[hand, idx[name]] = True

    low = y <= 0.52
    for name in ("skirt", "skirtTip", "hips", "thighL", "thighR",
                 "shinL", "shinR", "footL", "footR"):
        allow[low, idx[name]] = True
    # 大裙摆外侧别跟腿走，否则抬腿会把裙边撕开
    for name in ("thighL", "thighR", "shinL", "shinR"):
        allow[low & (x > 0.09), idx[name]] = False

    empty = ~allow.any(axis=1)
    allow[empty, :] = True

    masked = np.where(allow, dist, np.inf)
    w = 1.0 / np.power(masked + 1e-4, 3.0)
    w[~np.isfinite(w)] = 0.0
    top = np.argsort(-w, axis=1)[:, :4]
    keep = np.zeros_like(w)
    for r in range(len(w)):
        keep[r, top[r]] = w[r, top[r]]
    total = keep.sum(axis=1, keepdims=True)
    total[total == 0] = 1.0
    return keep / total


def bind_mesh(mesh, arm, h, cx, cy, base_z):
    weights = compute_auto_weights(mesh, h, cx, cy, base_z)
    for vg in list(mesh.vertex_groups):
        mesh.vertex_groups.remove(vg)
    groups = [mesh.vertex_groups.new(name=name) for name in BONE_NAMES]

    for i in range(len(mesh.data.vertices)):
        for j in np.flatnonzero(weights[i] > 1e-5):
            groups[j].add([i], float(weights[i, j]), "REPLACE")

    mod = mesh.modifiers.new("AutoHumanoid", "ARMATURE")
    mod.object = arm
    mod.use_vertex_groups = True
    used = int((weights > 1e-5).sum(1).min())
    print(f"[autorig] weights: vertices={len(weights)}, min influences={used}")
    return weights


def local_rotation(arm, name, q_rk: Quaternion) -> Quaternion:
    """把 Y-up 全局旋转转成这套骨骼的局部旋转。"""
    q_bl = FROM_RK @ q_rk @ TO_RK
    rest = arm.data.bones[name].matrix_local.to_quaternion()
    return rest.inverted() @ q_bl @ rest


def key_bone(arm, name, q_local, frame, location=None):
    pb = arm.pose.bones[name]
    pb.rotation_mode = "QUATERNION"
    pb.rotation_quaternion = q_local
    pb.keyframe_insert(data_path="rotation_quaternion", frame=frame, group=name)
    if location is not None:
        pb.location = location
        pb.keyframe_insert(data_path="location", frame=frame, group=name)


def apply_motion_json(arm, path: Path, frames: int):
    payload = json.loads(path.read_text(encoding="utf-8"))
    sample_step = max(1, int(payload.get("sampleStep", 2)))
    max_frame = int(payload.get("maxFrame", payload.get("max_frame", frames)))
    fps = float(payload.get("fps", 30.0))
    samples = {}
    for joint, entries in payload.get("joints", {}).items():
        bone = MOTION_MAP.get(joint)
        if not bone or bone not in arm.pose.bones:
            continue
        table = {}
        for s in entries:
            f = int(round(s[0]))
            table[f] = Quaternion((float(s[4]), float(s[1]), float(s[2]), float(s[3])))
        samples[bone] = table

    for frame in sorted({f for table in samples.values() for f in table}):
        if frame > max_frame:
            continue
        bpy.context.scene.frame_set(frame)
        for bone, table in samples.items():
            q = table.get(frame)
            if q is None:
                continue
            key_bone(arm, bone, local_rotation(arm, bone, q), frame)
    print(f"[autorig] motion json: {len(samples)} joints, {max_frame} frames @ {fps:g} fps")
    return max_frame, fps


def q_from_source(deg, axis_src):
    q = Quaternion(Vector(axis_src), math.radians(deg))
    return FROM_RK @ q @ TO_RK


def apply_procedural_dance(arm, frames: int, h: float):
    """没有 JSON 时生成一段 IRIS OUT 风格循环，确保 DCC 管线可独立验证。"""
    for frame in range(0, frames, 2):
        t = frame / max(frames, 1) * 2.0 * math.pi
        beat = 6.0 * t
        side = math.sin(beat)
        bpy.context.scene.frame_set(frame)
        for name in BONE_NAMES:
            ang, axis = 0.0, (1, 0, 0)
            loc_src = None
            if name == "hips":
                ang = 8.0 * side
                axis = (0, 0, 1)
                loc_src = (0.015 * h * side, 0.004 * h * (1.0 - math.cos(2.0 * beat)), 0.0)
            elif name == "spine":
                ang = -5.0 * side
                axis = (0, 0, 1)
            elif name == "chest":
                ang = 7.0 * math.sin(beat + 1.0)
                axis = (0, 1, 0)
            elif name == "neck":
                ang = 4.0 * side
                axis = (0, 0, 1)
            elif name == "head":
                ang = 8.0 * math.sin(beat + 0.6)
                axis = (0, 1, 0)
            elif name == "shoulderL":
                ang = 3.0 * math.sin(beat + 0.4)
                axis = (0, 0, 1)
            elif name == "shoulderR":
                ang = -3.0 * math.sin(beat + 0.4)
                axis = (0, 0, 1)
            elif name == "upperArmL":
                ang = 17.5 + 87.5 * side
                axis = (0, 0, 1)
            elif name == "upperArmR":
                ang = -17.5 - 87.5 * side
                axis = (0, 0, 1)
            elif name == "foreArmL":
                ang = 25.0 + 15.0 * math.sin(beat + 0.7)
                axis = (0, 0, 1)
            elif name == "foreArmR":
                ang = -25.0 - 15.0 * math.sin(beat + 0.7)
                axis = (0, 0, 1)
            elif name == "handL":
                ang = 12.0 * math.sin(beat + 1.2)
                axis = (0, 0, 1)
            elif name == "handR":
                ang = -12.0 * math.sin(beat + 1.2)
                axis = (0, 0, 1)
            elif name == "hair":
                ang = 12.0 * math.sin(beat + 1.0)
            elif name == "skirt":
                ang = 10.0 * math.sin(beat + 1.3)
            elif name == "skirtTip":
                ang = 16.0 * math.sin(beat + 1.8)
            elif name in ("thighL", "thighR"):
                phase = 0.0 if name == "thighL" else math.pi
                ang = 14.0 * math.sin(beat + phase)
            elif name in ("shinL", "shinR"):
                phase = 0.0 if name == "shinL" else math.pi
                ang = 10.0 * math.sin(beat + phase + 0.5)
            elif name in ("footL", "footR"):
                phase = 0.0 if name == "footL" else math.pi
                ang = 6.0 * math.sin(beat + phase + 0.8)
            elif name in ("lidL", "lidR"):
                d = min(abs(frame - 60), abs(frame - 200))
                ang = -85.0 if d == 0 else -55.0 if d == 1 else -18.0 if d == 2 else 0.0

            q = q_from_source(ang, axis)
            loc = FROM_RK @ Vector(loc_src) if loc_src else None
            key_bone(arm, name, local_rotation(arm, name, q), frame, loc)
    print(f"[autorig] procedural IRIS-OUT-style dance: {frames} frames")


def export_fbx(mesh, arm, out: Path):
    try:
        bpy.ops.export_scene.fbx
    except AttributeError:
        bpy.ops.preferences.addon_enable(module="io_scene_fbx")

    bpy.ops.object.select_all(action="DESELECT")
    mesh.select_set(True)
    arm.select_set(True)
    bpy.context.view_layer.objects.active = arm
    kwargs = dict(
        filepath=str(out),
        use_selection=True,
        object_types={"ARMATURE", "MESH"},
        bake_anim=True,
        add_leaf_bones=False,
        use_armature_deform_only=True,
        apply_unit_scale=True,
        axis_forward="-Z",
        axis_up="Y",
        path_mode="COPY",
        embed_textures=True,
    )
    try:
        bpy.ops.export_scene.fbx(**kwargs)
    except TypeError:
        kwargs.pop("embed_textures", None)
        bpy.ops.export_scene.fbx(**kwargs)


def repack_y_usdz(path: Path):
    """Blender 的 USDZ 仍可能写 Z-up；改写 upAxis 并补 rotateX(-90) 后重打包。"""
    from pxr import Usd, UsdGeom, UsdUtils

    stage = Usd.Stage.Open(str(path))
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
    root = stage.GetDefaultPrim() or next(iter(stage.GetPseudoRoot().GetChildren()))
    UsdGeom.Xformable(root).AddRotateXOp().Set(-90)

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        usda = tmp / "autorig.usda"
        stage.GetRootLayer().Export(str(usda))
        del stage
        with zipfile.ZipFile(path) as z:
            for item in z.namelist():
                if item.lower().endswith((".png", ".jpg", ".jpeg", ".exr", ".tif", ".tiff")):
                    target = tmp / item
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(z.read(item))
        path.unlink()
        if not UsdUtils.CreateNewUsdzPackage(str(usda), str(path)):
            raise RuntimeError("UsdUtils.CreateNewUsdzPackage failed")
    return UsdGeom.GetStageUpAxis(Usd.Stage.Open(str(path)))


def export_usdz(out: Path):
    kwargs = dict(
        filepath=str(out),
        export_animation=True,
        export_materials=True,
        export_uvmaps=True,
        export_normals=True,
        export_global_up_selection="Y",
        generate_preview_surface=True,
    )
    try:
        bpy.ops.wm.usd_export(export_textures_mode="NEW", **kwargs)
    except TypeError:
        bpy.ops.wm.usd_export(**kwargs)
    if not out.exists():
        raise RuntimeError(f"USDZ 未生成：{out}")
    return repack_y_usdz(out)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--glb", required=True, help="Meshy 贴图 GLB")
    ap.add_argument("--out-dir", default="build/autorig")
    ap.add_argument("--motion-json", default=None, help="IRIS OUT 烘焙 JSON；不传则用程序化舞步")
    ap.add_argument("--frames", type=int, default=465)
    ap.add_argument("--fps", type=float, default=30.0)
    ap.add_argument("--fbx-name", default="yinyue_autorig.fbx")
    ap.add_argument("--usdz-name", default="yinyue_autorig.usdz")
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else sys.argv[1:]
    args = ap.parse_args(argv)

    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.import_scene.gltf(filepath=str(Path(args.glb).resolve()))

    # 去掉 GLB 自带骨架/修改器，只保留网格；我们要重新自动绑定一套统一骨架。
    for obj in list(bpy.data.objects):
        if obj.type == "ARMATURE":
            bpy.data.objects.remove(obj, do_unlink=True)
    meshes = [o for o in bpy.data.objects if o.type == "MESH"]
    if not meshes:
        raise RuntimeError("GLB 里没有网格")
    for mesh in meshes:
        for mod in list(mesh.modifiers):
            if mod.type == "ARMATURE":
                mesh.modifiers.remove(mod)

    bpy.ops.object.select_all(action="DESELECT")
    for mesh in meshes:
        mesh.select_set(True)
    bpy.context.view_layer.objects.active = meshes[0]
    if len(meshes) > 1:
        bpy.ops.object.join()
    mesh = bpy.context.view_layer.objects.active
    bpy.ops.object.transform_apply(location=True, rotation=True, scale=True)

    world = np.array([tuple(mesh.matrix_world @ v.co) for v in mesh.data.vertices],
                     dtype=np.float64)
    lo, hi = world.min(axis=0), world.max(axis=0)
    h = float(max(hi[2] - lo[2], 1e-6))
    cx, cy, base_z = float((lo[0] + hi[0]) / 2), float((lo[1] + hi[1]) / 2), float(lo[2])
    print(f"[autorig] mesh: {len(world)} verts, height={h:.3f} m")

    arm = build_armature(h, cx, cy, base_z)
    bind_mesh(mesh, arm, h, cx, cy, base_z)

    if args.motion_json:
        frames, fps = apply_motion_json(arm, Path(args.motion_json), args.frames)
    else:
        apply_procedural_dance(arm, args.frames, h)
        frames, fps = args.frames, args.fps

    scene = bpy.context.scene
    scene.frame_start = 0
    scene.frame_end = frames
    scene.render.fps = int(round(fps))
    if arm.animation_data and arm.animation_data.action:
        arm.animation_data.action.name = "IRIS_OUT_dance"

    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    fbx = out_dir / args.fbx_name
    usdz = out_dir / args.usdz_name
    export_fbx(mesh, arm, fbx)
    up_axis = export_usdz(usdz)

    print(f"[autorig] FBX  {fbx}  {fbx.stat().st_size / 1024 / 1024:.1f} MB")
    print(f"[autorig] USDZ {usdz}  {usdz.stat().st_size / 1024 / 1024:.1f} MB  up={up_axis}")
    print(f"[autorig] bones={len(BONE_NAMES)} frames={frames} fps={fps:g}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

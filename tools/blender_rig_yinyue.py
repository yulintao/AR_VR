"""在 Blender 里把 visual hull 网格做成真正带骨骼与动画的 USDZ。

流程：
1. 导入 PLY（带顶点色），统一到 Z-up、身高 1.71 m；
2. 平滑去体素台阶；
3. Smart UV 展开 + Cycles 烘焙顶点色到贴图（RealityKit 认贴图，比 displayColor 稳）；
4. 按比例搭 19 根骨骼的骨架，用"最近两段骨骼距离"算平滑蒙皮权重；
5. 打一段 4 秒循环的待机动画（呼吸 + 摆头 + 手臂微摆）；
6. 导出 USDZ（带 UsdSkel 与 UsdSkelAnimation）。

用法：
    blender -b --factory-startup --python tools/blender_rig_yinyue.py -- \
        build/yinyue_hull.ply ios/DeskIsleAR/DeskIsleAR/Content/yinyue_skinned.usdz
"""

from __future__ import annotations

import math
import sys
from pathlib import Path

import bpy
import bmesh
import numpy as np
from mathutils import Vector

HEIGHT = 1.71  # 米，和 YinYueProfile.realWorldHeight 保持同一比例基准


def log(msg: str) -> None:
    print(f"[rig] {msg}", flush=True)


def clear_scene() -> None:
    bpy.ops.wm.read_factory_settings(use_empty=True)


def import_ply(path: Path):
    bpy.ops.wm.ply_import(filepath=str(path))
    obj = bpy.context.selected_objects[0] if bpy.context.selected_objects else bpy.context.object
    if obj is None:
        raise RuntimeError("PLY 导入后没有对象")
    log(f"导入 {obj.name}: 顶点 {len(obj.data.vertices)} 面 {len(obj.data.polygons)}")
    return obj


def orient_and_scale(obj, height: float = HEIGHT) -> None:
    """把最长轴转到 Z 轴，脚底贴 z=0，整体高度缩到 height。"""
    bpy.context.view_layer.objects.active = obj
    obj.select_set(True)
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=True)

    dims = obj.dimensions
    axis = max(range(3), key=lambda i: dims[i])
    if axis == 1:  # Y 是最长 → 绕 X 转 +90°，让 +Y 变 +Z（转 -90 会头朝下）
        obj.rotation_euler = (math.radians(90), 0, 0)
    elif axis == 0:  # X 最长 → 绕 Y 转 -90°，让 +X 变 +Z
        obj.rotation_euler = (0, math.radians(-90), 0)
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=True)

    zs = [v.co.z for v in obj.data.vertices]
    zmin, zmax = min(zs), max(zs)
    scale = height / max(zmax - zmin, 1e-6)
    obj.scale = (scale, scale, scale)
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)

    zmin = min(v.co.z for v in obj.data.vertices)
    for v in obj.data.vertices:
        v.co.z -= zmin
    obj.data.update()
    log(f"归一化：高度 {obj.dimensions.z:.3f} m，宽 {obj.dimensions.x:.3f}，厚 {obj.dimensions.y:.3f}")


def recalc_normals(obj) -> None:
    """统一绕序并朝外，避免半边朝里导致的花斑。"""
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    bm.to_mesh(obj.data)
    bm.free()
    obj.data.update()


def smooth_mesh(obj, factor: float = 0.5, iterations: int = 8) -> None:
    """两层平滑：先普通 Smooth 抹掉体素台阶，再 Laplacian（带体积保持）压掉层纹。

    只做普通 Smooth 时，每一层顶点的高度起伏还在，法线一层亮一层暗，
    渲染出来就是一圈圈横纹——预览里那些"牛仔裤纹"其实是几何，不是贴图。
    """
    mod = obj.modifiers.new("Smooth", "SMOOTH")
    mod.factor = 1.0
    mod.iterations = 24
    bpy.ops.object.modifier_apply(modifier=mod.name)

    lap = obj.modifiers.new("Laplacian", "LAPLACIANSMOOTH")
    lap.iterations = 6
    lap.lambda_factor = 0.35
    lap.use_volume_preserve = True
    lap.use_normalized = True
    bpy.ops.object.modifier_apply(modifier=lap.name)

    bpy.ops.object.mode_set(mode="OBJECT")
    for poly in obj.data.polygons:
        poly.use_smooth = True
    log(f"平滑后 顶点 {len(obj.data.vertices)} 面 {len(obj.data.polygons)}")


def remesh(obj, voxel_size: float = 0.008) -> None:
    """体素重网格：把"每层一个顶点"的方块拓扑换成均匀三角面。

    之前直接平滑，层与层之间还是台阶，贴图被拉成一道道横纹；
    重网格之后表面连续，UV 再按顶点位置重算即可，不需要保留原顶点顺序。
    """
    mod = obj.modifiers.new("Remesh", "REMESH")
    mod.mode = "VOXEL"
    mod.voxel_size = voxel_size
    mod.use_smooth_shade = True
    bpy.ops.object.modifier_apply(modifier=mod.name)
    log(f"重网格后 顶点 {len(obj.data.vertices)} 面 {len(obj.data.polygons)}")


def apply_uv_and_texture(obj, tex_path: Path, height: float = HEIGHT,
                         uv_dump: Path | None = None) -> None:
    """真正的展开 UV（Smart UV Project），并把每个面角的 UV 存成 sidecar。

    为什么不用柱面 UV：u = 方位角、v = 身高 会把不同表面映到同一 (u,v)，
    手垂在裙边、袖子贴着身体时就自交叠，贴图只能二选一，必然出重影和拖影。

    为什么还要存 sidecar：Blender 5.3 的 USD 导出会把 UV 去重成"唯一 UV 值"
    （413496 个面角只剩 127893 个值），却仍然标 faceVarying、且不带 indices，
    属于非法写法。这里把"面角 → UV"的真实对应关系另外落盘，
    由 finalize_usdz.py 按规范写回，数量严格等于面角数。
    """
    bpy.context.view_layer.objects.active = obj
    obj.select_set(True)
    # 先三角化：导出后的面角顺序就是三角形顺序，sidecar 才能一一对上
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.ops.mesh.select_all(action="SELECT")
    bpy.ops.mesh.quads_convert_to_tris(quad_method="BEAUTY", ngon_method="BEAUTY")
    bpy.ops.uv.smart_project(angle_limit=math.radians(66.0),
                             island_margin=0.004,
                             correct_aspect=True,
                             scale_to_bounds=False)
    bpy.ops.object.mode_set(mode="OBJECT")

    layer = obj.data.uv_layers.active
    # 按"三角面的三个顶点索引 + 三个 UV"落盘：不依赖 loop 顺序，导出后按顶点索引回查
    rows = []
    for poly in obj.data.polygons:
        if len(poly.loop_indices) != 3:
            continue
        vi = [obj.data.loops[li].vertex_index for li in poly.loop_indices]
        uv = [layer.data[li].uv for li in poly.loop_indices]
        rows.append(f"{vi[0]} {vi[1]} {vi[2]} "
                    f"{uv[0][0]:.6f} {uv[0][1]:.6f} "
                    f"{uv[1][0]:.6f} {uv[1][1]:.6f} "
                    f"{uv[2][0]:.6f} {uv[2][1]:.6f}")
    log(f"Smart UV：{len(obj.data.polygons)} 个面，{len(rows)} 个三角面")
    if uv_dump is not None:
        uv_dump.write_text("\n".join(rows))
        log(f"UV sidecar 写出 {uv_dump.name}（{len(rows)} 行）")

    img = bpy.data.images.load(str(tex_path), check_existing=False)
    img.pack()

    mat = bpy.data.materials.new("YinYueSkin")
    mat.use_nodes = True
    nt = mat.node_tree
    bsdf = nt.nodes.get("Principled BSDF")
    tex = nt.nodes.new("ShaderNodeTexImage")
    tex.image = img
    tex.interpolation = "Linear"
    nt.links.new(tex.outputs["Color"], bsdf.inputs["Base Color"])
    bsdf.inputs["Roughness"].default_value = 0.62
    if "Metallic" in bsdf.inputs:
        bsdf.inputs["Metallic"].default_value = 0.0
    obj.data.materials.clear()
    obj.data.materials.append(mat)
    log(f"贴图挂上：{tex_path.name}")

def dump_uv_sidecar(obj, path: Path) -> None:
    """把"面 → 三个顶点索引 + 三个 UV"落盘，导出后由 finalize_usdz.py 按规范写回。"""
    layer = obj.data.uv_layers.active
    if layer is None:
        log("警告：网格没有 UV，跳过 sidecar")
        return
    rows = []
    for poly in obj.data.polygons:
        if len(poly.loop_indices) != 3:
            continue
        vi = [obj.data.loops[li].vertex_index for li in poly.loop_indices]
        uv = [layer.data[li].uv for li in poly.loop_indices]
        rows.append(f"{vi[0]} {vi[1]} {vi[2]} "
                    f"{uv[0][0]:.6f} {uv[0][1]:.6f} "
                    f"{uv[1][0]:.6f} {uv[1][1]:.6f} "
                    f"{uv[2][0]:.6f} {uv[2][1]:.6f}")
    path.write_text("\n".join(rows))
    log(f"UV sidecar 写出 {path.name}（{len(rows)} 行）")


def import_glb(path: Path):
    """导入图生 3D 服务吐出来的 glb。它自带 UV 和 PBR 贴图，不要重投影、不要重展 UV。"""
    before = set(bpy.data.objects)
    bpy.ops.import_scene.gltf(filepath=str(path))
    new = [o for o in bpy.data.objects if o not in before and o.type == "MESH"]
    if not new:
        raise SystemExit(f"{path.name} 里没有网格")
    obj = max(new, key=lambda o: len(o.data.vertices))
    log(f"glb 导入：{obj.name} {len(obj.data.vertices)} 顶点 / {len(obj.data.polygons)} 面")

    for other in new:
        if other is not obj:
            bpy.data.objects.remove(other, do_unlink=True)

    # 三边面：导出与 sidecar 都按三角面走
    bpy.context.view_layer.objects.active = obj
    obj.select_set(True)
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.ops.mesh.select_all(action="SELECT")
    bpy.ops.mesh.quads_convert_to_tris(quad_method="BEAUTY", ngon_method="BEAUTY")
    bpy.ops.object.mode_set(mode="OBJECT")

    # glb 里的贴图是内存图像，不 pack 的话导 USDZ 会丢
    for img in bpy.data.images:
        if img.source in {"FILE", "GENERATED"} and not img.packed_file:
            try:
                img.pack()
            except RuntimeError:
                pass
    return obj


BONES = [
    # name, head, tail, parent
    ("root", (0.0, 0.0, 0.0), (0.0, 0.0, 0.10)),
    ("hips", (0.0, 0.0, 0.50), (0.0, 0.0, 0.58), "root"),
    ("spine", (0.0, 0.0, 0.58), (0.0, 0.0, 0.68), "hips"),
    ("chest", (0.0, 0.0, 0.68), (0.0, 0.0, 0.78), "spine"),
    ("neck", (0.0, 0.0, 0.78), (0.0, 0.0, 0.83), "chest"),
    ("head", (0.0, 0.0, 0.83), (0.0, 0.0, 0.98), "neck"),
    ("shoulder.L", (0.02, 0.0, 0.775), (0.075, 0.0, 0.775), "chest"),
    ("upperarm.L", (0.075, 0.0, 0.775), (0.115, 0.0, 0.64), "shoulder.L"),
    ("forearm.L", (0.115, 0.0, 0.64), (0.135, 0.0, 0.52), "upperarm.L"),
    ("hand.L", (0.135, 0.0, 0.52), (0.145, 0.0, 0.46), "forearm.L"),
    ("shoulder.R", (-0.02, 0.0, 0.775), (-0.075, 0.0, 0.775), "chest"),
    ("upperarm.R", (-0.075, 0.0, 0.775), (-0.115, 0.0, 0.64), "shoulder.R"),
    ("forearm.R", (-0.115, 0.0, 0.64), (-0.135, 0.0, 0.52), "upperarm.R"),
    ("hand.R", (-0.135, 0.0, 0.52), (-0.145, 0.0, 0.46), "forearm.R"),
    ("thigh.L", (0.035, 0.0, 0.50), (0.040, 0.0, 0.28), "hips"),
    ("shin.L", (0.040, 0.0, 0.28), (0.045, 0.0, 0.05), "thigh.L"),
    ("foot.L", (0.045, 0.0, 0.05), (0.045, -0.07, 0.02), "shin.L"),
    ("thigh.R", (-0.035, 0.0, 0.50), (-0.040, 0.0, 0.28), "hips"),
    ("shin.R", (-0.040, 0.0, 0.28), (-0.045, 0.0, 0.05), "thigh.R"),
    ("foot.R", (-0.045, 0.0, 0.05), (-0.045, -0.07, 0.02), "shin.R"),
]


def build_armature(height: float = HEIGHT):
    arm_data = bpy.data.armatures.new("YinYueArmature")
    arm = bpy.data.objects.new("YinYueRig", arm_data)
    bpy.context.collection.objects.link(arm)
    bpy.context.view_layer.objects.active = arm
    arm.select_set(True)
    bpy.ops.object.mode_set(mode="EDIT")

    created = {}
    for name, head, tail, *parent in BONES:
        b = arm_data.edit_bones.new(name)
        b.head = Vector(head) * height
        b.tail = Vector(tail) * height
        if parent:
            b.parent = created[parent[0]]
            b.use_connect = False
        created[name] = b

    bpy.ops.object.mode_set(mode="OBJECT")
    log(f"骨架 {len(arm_data.bones)} 根")
    return arm


def dist_to_segment(p: Vector, a: Vector, b: Vector) -> float:
    ab = b - a
    denom = ab.length_squared
    if denom < 1e-12:
        return (p - a).length
    t = max(0.0, min(1.0, (p - a).dot(ab) / denom))
    return (p - (a + ab * t)).length


def skin_by_distance(obj, arm, power: float = 8.0) -> None:
    """最近两段骨骼的软权重，避开热力蒙皮对非流形网格失败的坑。"""
    bones = [b for b in arm.data.bones if b.name != "root"]
    groups = {b.name: obj.vertex_groups.new(name=b.name) for b in bones}
    seg = [(b.name, b.head_local.copy(), b.tail_local.copy()) for b in bones]

    for v in obj.data.vertices:
        p = v.co.copy()
        dists = sorted(((dist_to_segment(p, a, b), name) for name, a, b in seg))[:2]
        d1, n1 = dists[0]
        if len(dists) == 1:
            groups[n1].add([v.index], 1.0, "REPLACE")
            continue
        d2, n2 = dists[1]
        eps = 1e-4
        w1 = 1.0 / (d1 + eps) ** power
        w2 = 1.0 / (d2 + eps) ** power
        total = w1 + w2
        groups[n1].add([v.index], w1 / total, "REPLACE")
        groups[n2].add([v.index], w2 / total, "REPLACE")

    mod = obj.modifiers.new("Armature", "ARMATURE")
    mod.object = arm
    obj.parent = arm
    log("蒙皮权重完成（每顶点两段骨骼）")


def add_idle_animation(arm) -> None:
    scene = bpy.context.scene
    scene.render.fps = 24
    scene.frame_start = 1
    scene.frame_end = 96

    bpy.context.view_layer.objects.active = arm
    arm.select_set(True)
    bpy.ops.object.mode_set(mode="POSE")
    for pb in arm.pose.bones:
        pb.rotation_mode = "XYZ"

    keys = [1, 25, 49, 73, 97]
    amp = {
        "chest": [(0.0, 0.0), (1.6, 0.0), (0.0, 0.0), (-1.2, 0.0), (0.0, 0.0)],
        "spine": [(0.0, 0.0), (0.9, 0.0), (0.0, 0.0), (-0.7, 0.0), (0.0, 0.0)],
        "head": [(0.0, 0.0), (-0.8, 2.8), (0.0, 0.0), (0.6, -2.6), (0.0, 0.0)],
        "upperarm.L": [(0.0, 0.0), (2.2, 0.0), (0.0, 0.0), (-1.4, 0.0), (0.0, 0.0)],
        "upperarm.R": [(0.0, 0.0), (-2.2, 0.0), (0.0, 0.0), (1.4, 0.0), (0.0, 0.0)],
        "forearm.L": [(0.0, 0.0), (1.4, 0.0), (0.0, 0.0), (-1.0, 0.0), (0.0, 0.0)],
        "forearm.R": [(0.0, 0.0), (-1.4, 0.0), (0.0, 0.0), (1.0, 0.0), (0.0, 0.0)],
    }
    for bone, frames in amp.items():
        pb = arm.pose.bones.get(bone)
        if not pb:
            continue
        for f, (rx, rz) in zip(keys, frames):
            pb.rotation_euler = (math.radians(rx), 0.0, math.radians(rz))
            pb.keyframe_insert("rotation_euler", frame=f)

    hips = arm.pose.bones.get("hips")
    if hips:
        for f, dz in zip(keys, [0.0, 0.004, 0.0, -0.003, 0.0]):
            hips.location = (0.0, 0.0, dz)
            hips.keyframe_insert("location", frame=f)

    bpy.ops.object.mode_set(mode="OBJECT")
    action = arm.animation_data.action if arm.animation_data else None
    if action:
        action.name = "Idle"
        # Blender 5.x 的 Action 改成分层结构，没有 fcurves 属性，这里只报名字与区间
        log(f"待机动画：action={action.name}，{keys[0]}–{keys[-1]} 帧")


def export_usdz(arm, out: Path) -> None:
    out.parent.mkdir(parents=True, exist_ok=True)
    wanted = {
        "filepath": str(out),
        "export_animation": True,
        "export_animations": True,
        "export_armatures": True,
        "export_skins": True,
        "export_materials": True,
        "export_textures": True,
        "export_mesh_colors": True,
        "export_uvmaps": True,
        "export_normals": True,
        "export_apply": False,
        # RealityKit / ARKit 按 Y 轴朝上放置，Z-up 的资产放上桌就是躺着的
        "convert_orientation": True,
        "meters_per_unit": 1.0,
        "use_selection": False,
        "export_animation_mode": "ACTIONS",
    }
    props = bpy.ops.wm.usd_export.get_rna_type().properties.keys()
    kwargs = {k: v for k, v in wanted.items() if k in props}
    log(f"导出参数：{sorted(kwargs.keys())}")
    bpy.ops.wm.usd_export(**kwargs)
    log(f"写出 {out}  {out.stat().st_size / 1024:.0f} KB")


def main() -> int:
    argv = sys.argv
    argv = argv[argv.index("--") + 1:] if "--" in argv else []
    if len(argv) < 3:
        print("用法: blender -b --python blender_rig_yinyue.py -- "
              "<in.ply> <albedo.png> <out.usdz>")
        return 2
    src = Path(argv[0]).resolve()
    tex_path = Path(argv[1]).resolve()
    dst = Path(argv[2]).resolve()
    uv_dump = Path(argv[3]).resolve() if len(argv) > 3 and argv[3] else dst.with_suffix(".uv.txt")
    no_remesh = len(argv) > 4 and argv[4] == "noremesh"

    clear_scene()

    if src.suffix.lower() in {".glb", ".gltf"}:
        # 图生 3D 服务出的网格：自有 UV + PBR 贴图，跳过重网格和 Smart UV
        obj = import_glb(src)
        orient_and_scale(obj)
        bpy.ops.object.mode_set(mode="OBJECT")
        for poly in obj.data.polygons:
            poly.use_smooth = True
        recalc_normals(obj)
        dump_uv_sidecar(obj, uv_dump)
        log("glb 自带材质与贴图，不替换")
    else:
        obj = import_ply(src)
        orient_and_scale(obj)
        if no_remesh:
            # 参数化生成的网格本来就没有体素台阶，重网格反而会把薄壳（裙摆、头发）揉成面团
            log("跳过重网格：输入是参数化曲面")
            bpy.ops.object.mode_set(mode="OBJECT")
            for poly in obj.data.polygons:
                poly.use_smooth = True
        else:
            remesh(obj)
            smooth_mesh(obj)
        recalc_normals(obj)
        apply_uv_and_texture(obj, tex_path, uv_dump=uv_dump)

    arm = build_armature()
    skin_by_distance(obj, arm)
    add_idle_animation(arm)
    export_usdz(arm, dst)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
"""用 MMD Tools 原生解析 VMD，再重定向到 Aurora 骨架并烘焙为 Swift 可用 JSON。"""
import json
import math
import sys
from pathlib import Path

sys.path.append(r"C:/Users/yulintao/AppData/Roaming/Python/Python313/site-packages")

import bpy
from mathutils import Quaternion

ROOT = Path(r"e:/code/AR_VR")
PMX = ROOT / "assets/mmd/GirlsFrontline LisbethSSR01 No Cape.pmx"
VMD = ROOT / "assets/mmd/IRIS OUT.vmd"
AURORA = ROOT / "assets/dcc/aurora-rigged-70k.glb"
OUT = ROOT / "ios/DeskIsleAR/DeskIsleAR/Content/iris_out_motion.json"
RENDER_OUT = ROOT / "build/views/iris_out_retarget.png"

# 逻辑关节 -> (MMD/PMX 骨名, Aurora 骨名)
BONE_MAP = {
    "hips": ("センター", "Hips"),
    "spine": ("上半身", "Spine"),
    "chest": ("上半身2", "Chest"),
    "neck": ("首", "Neck"),
    "head": ("頭", "Head"),
    "shoulderL": ("肩.L", "LeftShoulder"),
    "upperArmL": ("腕.L", "LeftUpperArm"),
    "foreArmL": ("ひじ.L", "LeftLowerArm"),
    "handL": ("手首.L", "LeftHand"),
    "shoulderR": ("肩.R", "RightShoulder"),
    "upperArmR": ("腕.R", "RightUpperArm"),
    "foreArmR": ("ひじ.R", "RightLowerArm"),
    "handR": ("手首.R", "RightHand"),
    "thighL": ("足.L", "LeftUpperLeg"),
    "shinL": ("ひざ.L", "LeftLowerLeg"),
    "footL": ("足首.L", "LeftFoot"),
    "thighR": ("足.R", "RightUpperLeg"),
    "shinR": ("ひざ.R", "RightLowerLeg"),
    "footR": ("足首.R", "RightFoot"),
}

STEP = 2
TO_RK = Quaternion((1, 0, 0), math.radians(-90))  # Blender Z-up -> RealityKit Y-up


def main():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.preferences.addon_enable(module="mmd_tools")

    bpy.ops.mmd_tools.import_model(filepath=str(PMX))
    mmd_arm = next(o for o in bpy.data.objects
                   if o.type == "ARMATURE" and "センター" in o.data.bones)
    bpy.ops.object.select_all(action="DESELECT")
    mmd_arm.select_set(True)
    bpy.context.view_layer.objects.active = mmd_arm
    bpy.ops.mmd_tools.import_vmd(filepath=str(VMD))

    bpy.ops.import_scene.gltf(filepath=str(AURORA))
    aurora_arm = next(o for o in bpy.data.objects
                      if o.type == "ARMATURE" and "Hips" in o.data.bones)
    aurora_meshes = [o for o in bpy.data.objects if o.type == "MESH" and o.name != "ProxyMesh"]
    for o in bpy.data.objects:
        if o.type == "MESH" and o not in aurora_meshes:
            o.hide_render = True

    for _, (mmd_name, aurora_name) in BONE_MAP.items():
        if mmd_name not in mmd_arm.pose.bones or aurora_name not in aurora_arm.pose.bones:
            continue
        pb = aurora_arm.pose.bones[aurora_name]
        c = pb.constraints.new("COPY_ROTATION")
        c.target = mmd_arm
        c.subtarget = mmd_name
        c.target_space = "WORLD"
        c.owner_space = "WORLD"
        c.mix_mode = "REPLACE"

    frame_end = bpy.context.scene.frame_end
    max_frame = int(frame_end)
    print("FRAME_RANGE", bpy.context.scene.frame_start, frame_end)

    # 测试渲染
    bpy.context.scene.frame_set(300)
    bpy.context.view_layer.update()
    coords = [o.matrix_world @ v.co for o in aurora_meshes for v in o.data.vertices]
    min_z = min(v.z for v in coords)
    max_z = max(v.z for v in coords)
    cx = (min(v.x for v in coords) + max(v.x for v in coords)) / 2
    height = max_z - min_z
    cam_data = bpy.data.cameras.new("Camera")
    cam = bpy.data.objects.new("Camera", cam_data)
    bpy.context.scene.collection.objects.link(cam)
    cam.location = (cx, -height * 3, (min_z + max_z) / 2)
    cam.rotation_euler = (math.radians(90), 0, 0)
    cam_data.type = "ORTHO"
    cam_data.ortho_scale = height * 1.35
    scene = bpy.context.scene
    scene.camera = cam
    scene.render.engine = "BLENDER_WORKBENCH"
    scene.render.resolution_x = 500
    scene.render.resolution_y = 700
    scene.render.filepath = str(RENDER_OUT)
    bpy.ops.render.render(write_still=True)
    print("RENDER", RENDER_OUT)

    joints = {key: [] for key in BONE_MAP}
    for frame in range(0, max_frame + 1, STEP):
        scene.frame_set(frame)
        depsgraph = bpy.context.evaluated_depsgraph_get()
        eval_arm = aurora_arm.evaluated_get(depsgraph)
        for joint, (_, aurora_name) in BONE_MAP.items():
            if aurora_name not in eval_arm.pose.bones:
                continue
            pb = eval_arm.pose.bones[aurora_name]
            # 关键：先算“相对静止姿态的世界增量”，而不是骨骼局部绝对姿态。
            # 我们的分部件 Xform 是静止时旋转为 identity 的世界轴节点，
            # 直接写骨骼局部姿态会把每个部件再转一次静止轴，导致整个人拧散。
            rest_q = aurora_arm.data.bones[aurora_name].matrix_local.to_quaternion()
            pose_q = pb.matrix.to_quaternion()
            delta_q = rest_q.inverted() @ pose_q

            if pb.parent:
                parent_name = pb.parent.name
                parent_rest_q = aurora_arm.data.bones[parent_name].matrix_local.to_quaternion()
                parent_pose_q = pb.parent.matrix.to_quaternion()
                parent_delta_q = parent_rest_q.inverted() @ parent_pose_q
                local_q = parent_delta_q.inverted() @ delta_q
            else:
                local_q = delta_q

            rk_q = TO_RK @ local_q @ TO_RK.inverted()
            joints[joint].append([
                float(frame), float(rk_q.x), float(rk_q.y), float(rk_q.z), float(rk_q.w),
                0.0, 0.0, 0.0
            ])

    payload = {
        "sourceModel": "IRIS OUT -> YinYue",
        "fps": 30.0,
        "sampleStep": float(STEP),
        "maxFrame": float(max_frame),
        "durationSeconds": max_frame / 30.0,
        "joints": joints,
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    print("BAKED", OUT, OUT.stat().st_size, "bytes", "joints", len(joints))


if __name__ == "__main__":
    main()

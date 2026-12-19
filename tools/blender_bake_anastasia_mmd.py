"""从 Anastasia 完整 MMD 骨架烘焙动作到 24 关节，合并肩P/腕捩/足D等辅助骨。"""
import json
import math
import sys
from pathlib import Path

import bpy
from mathutils import Quaternion

ROOT = Path(r"e:/code/AR_VR")
OUT = ROOT / "ios/DeskIsleAR/DeskIsleAR/Content/iris_out_full_motion.json"
RENDER_OUT = ROOT / "build/views/iris_out_full_retarget.png"
ARM_NAME = "安娜丝塔夏_arm"

# 逻辑关节 -> [(MMD骨名, 辅助骨权重), ...]
BONE_SOURCES = {
    "hips": [("センター", 1.0)],
    "spine": [("上半身", 1.0), ("上半身1", 0.35)],
    "chest": [("上半身2", 1.0), ("胸", 0.4)],
    "neck": [("首", 1.0)],
    "head": [("頭", 1.0)],
    "shoulderL": [("肩.L", 1.0), ("肩P.L", 0.5)],
    "upperArmL": [("腕.L", 1.0), ("肩C.L", 0.2)],
    "foreArmL": [("ひじ.L", 1.0), ("腕捩.L", 0.5), ("手捩.L", 0.35)],
    "handL": [("手首.L", 1.0)],
    "shoulderR": [("肩.R", 1.0), ("肩P.R", 0.5)],
    "upperArmR": [("腕.R", 1.0), ("肩C.R", 0.2)],
    "foreArmR": [("ひじ.R", 1.0), ("腕捩.R", 0.5), ("手捩.R", 0.35)],
    "handR": [("手首.R", 1.0)],
    "thighL": [("足.L", 1.0), ("足D.L", 0.35)],
    "shinL": [("ひざ.L", 1.0), ("ひざD.L", 0.35)],
    "footL": [("足首.L", 1.0), ("足首D.L", 0.3), ("足先EX.L", 0.25)],
    "thighR": [("足.R", 1.0), ("足D.R", 0.35)],
    "shinR": [("ひざ.R", 1.0), ("ひざD.R", 0.35)],
    "footR": [("足首.R", 1.0), ("足首D.R", 0.3), ("足先EX.R", 0.25)],
}

PARENT = {
    "hips": None, "spine": "hips", "chest": "spine", "neck": "chest", "head": "neck",
    "shoulderL": "chest", "upperArmL": "shoulderL", "foreArmL": "upperArmL", "handL": "foreArmL",
    "shoulderR": "chest", "upperArmR": "shoulderR", "foreArmR": "upperArmR", "handR": "foreArmR",
    "thighL": "hips", "shinL": "thighL", "footL": "shinL",
    "thighR": "hips", "shinR": "thighR", "footR": "shinR",
}

STEP = 2
TO_RK = Quaternion((1, 0, 0), math.radians(-90))


def bone_delta(arm, name):
    rest = arm.data.bones[name].matrix_local.to_quaternion()
    pose = arm.pose.bones[name].matrix.to_quaternion()
    return rest.inverted() @ pose


def combine(arm, sources):
    result = None
    for name, weight in sources:
        if name not in arm.pose.bones:
            continue
        delta = bone_delta(arm, name)
        if result is None:
            result = delta
        elif weight > 0:
            result = result.slerp(result @ delta, weight)
    return result or Quaternion()


def main():
    scene = bpy.context.scene
    arm = bpy.data.objects.get(ARM_NAME)
    if arm is None:
        raise RuntimeError(f"armature not found: {ARM_NAME}")

    for pb in arm.pose.bones:
        pb.rotation_mode = "QUATERNION"

    joints = {key: [] for key in BONE_SOURCES}
    for frame in range(scene.frame_start, scene.frame_end + 1, STEP):
        scene.frame_set(frame)
        bpy.context.view_layer.update()
        deltas = {joint: combine(arm, sources) for joint, sources in BONE_SOURCES.items()}
        for joint, delta in deltas.items():
            parent = PARENT.get(joint)
            parent_delta = deltas.get(parent, Quaternion()) if parent else Quaternion()
            local = parent_delta.inverted() @ delta
            rk = TO_RK @ local @ TO_RK.inverted()
            joints[joint].append([
                float(frame), float(rk.x), float(rk.y), float(rk.z), float(rk.w),
                0.0, 0.0, 0.0
            ])

    payload = {
        "sourceModel": "Anastasia IRIS OUT + MMD helpers",
        "fps": float(scene.render.fps),
        "sampleStep": float(STEP),
        "maxFrame": float(scene.frame_end),
        "durationSeconds": scene.frame_end / scene.render.fps,
        "joints": joints,
    }
    OUT.write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    print("BAKED", OUT, OUT.stat().st_size, "bytes", "joints", len(joints))

    # 测试帧渲染：把合并后的 MMD 增量套到 Aurora 骨架上。
    aurora = bpy.data.objects.get("Aurora_Rebuild_Rig")
    if aurora is None:
        bpy.ops.import_scene.gltf(filepath=str(ROOT / "assets/dcc/aurora-rigged-70k.glb"))
        aurora = next(o for o in bpy.data.objects if o.type == "ARMATURE" and "Hips" in o.data.bones)
    aurora_map = {
        "hips": "Hips", "spine": "Spine", "chest": "Chest", "neck": "Neck", "head": "Head",
        "shoulderL": "LeftShoulder", "upperArmL": "LeftUpperArm", "foreArmL": "LeftLowerArm", "handL": "LeftHand",
        "shoulderR": "RightShoulder", "upperArmR": "RightUpperArm", "foreArmR": "RightLowerArm", "handR": "RightHand",
        "thighL": "LeftUpperLeg", "shinL": "LeftLowerLeg", "footL": "LeftFoot",
        "thighR": "RightUpperLeg", "shinR": "RightLowerLeg", "footR": "RightFoot",
    }
    scene.frame_set(300)
    bpy.context.view_layer.update()
    deltas = {joint: combine(arm, sources) for joint, sources in BONE_SOURCES.items()}
    for joint, name in aurora_map.items():
        if name not in aurora.pose.bones or joint not in deltas:
            continue
        rest = aurora.data.bones[name].matrix_local.to_quaternion()
        aurora.pose.bones[name].rotation_mode = "QUATERNION"
        aurora.pose.bones[name].rotation_quaternion = rest.inverted() @ deltas[joint]
    bpy.context.view_layer.update()

    cam_data = bpy.data.cameras.new("Check")
    cam = bpy.data.objects.new("Check", cam_data)
    scene.collection.objects.link(cam)
    cam.location = (0, -4, 1)
    cam.rotation_euler = (math.radians(90), 0, 0)
    cam_data.type = "ORTHO"
    cam_data.ortho_scale = 2.4
    scene.camera = cam
    scene.render.engine = "BLENDER_EEVEE"
    scene.render.resolution_x = 420
    scene.render.resolution_y = 560
    scene.render.filepath = str(RENDER_OUT)
    RENDER_OUT.parent.mkdir(parents=True, exist_ok=True)
    bpy.ops.render.render(write_still=True)
    print("RENDER", RENDER_OUT)


if __name__ == "__main__":
    main()

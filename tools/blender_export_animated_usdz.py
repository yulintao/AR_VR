"""把 IRIS OUT 烘焙数据写成单一蒙皮 USDZ 的骨骼动画。"""
import json
import math
from pathlib import Path

import bpy
from mathutils import Quaternion

ROOT = Path(r"e:/code/AR_VR")
GLB = ROOT / "assets/dcc/aurora-rigged-70k.glb"
MOTION = ROOT / "ios/DeskIsleAR/DeskIsleAR/Content/iris_out_full_motion.json"
OUT = ROOT / "ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz"

TO_RK = Quaternion((1, 0, 0), math.radians(-90))
FROM_RK = TO_RK.inverted()

AURORA_MAP = {
    "hips": "Hips", "spine": "Spine", "chest": "Chest", "neck": "Neck", "head": "Head",
    "shoulderL": "LeftShoulder", "upperArmL": "LeftUpperArm", "foreArmL": "LeftLowerArm", "handL": "LeftHand",
    "shoulderR": "RightShoulder", "upperArmR": "RightUpperArm", "foreArmR": "RightLowerArm", "handR": "RightHand",
    "thighL": "LeftUpperLeg", "shinL": "LeftLowerLeg", "footL": "LeftFoot",
    "thighR": "RightUpperLeg", "shinR": "RightLowerLeg", "footR": "RightFoot",
}


def main():
    motion = json.loads(MOTION.read_text(encoding="utf-8"))
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.import_scene.gltf(filepath=str(GLB))
    arm = next(o for o in bpy.data.objects if o.type == "ARMATURE" and "Hips" in o.data.bones)

    if arm.animation_data:
        arm.animation_data.action = None
    action = bpy.data.actions.new("IRIS_OUT")
    arm.animation_data_create().action = action

    for pb in arm.pose.bones:
        pb.rotation_mode = "QUATERNION"
        pb.rotation_quaternion = Quaternion()

    max_frame = int(motion["maxFrame"])
    step = int(motion["sampleStep"])
    for frame in range(1, max_frame + 1, step):
        sample_index = min(frame // step, max(len(s) for s in motion["joints"].values()) - 1)
        bpy.context.scene.frame_set(frame)
        for joint, bone_name in AURORA_MAP.items():
            samples = motion["joints"].get(joint)
            if not samples or bone_name not in arm.pose.bones:
                continue
            s = samples[sample_index]
            q_rk = Quaternion((s[4], s[1], s[2], s[3]))
            q_bl = FROM_RK @ q_rk @ TO_RK
            rest_q = arm.data.bones[bone_name].matrix_local.to_quaternion()
            local_q = rest_q.inverted() @ q_bl @ rest_q
            pb = arm.pose.bones[bone_name]
            pb.rotation_quaternion = local_q
            pb.keyframe_insert(data_path="rotation_quaternion", frame=frame)

    bpy.context.scene.frame_start = 1
    bpy.context.scene.frame_end = max_frame
    bpy.context.scene.render.fps = int(motion["fps"])

    if OUT.exists():
        OUT.unlink()
    kwargs = dict(
        filepath=str(OUT),
        export_animation=True,
        export_materials=True,
        export_uvmaps=True,
    )
    try:
        bpy.ops.wm.usd_export(export_textures=True, **kwargs)
    except TypeError:
        bpy.ops.wm.usd_export(**kwargs)
    print("EXPORTED", OUT, OUT.stat().st_size, "bytes", "action", action.name)


if __name__ == "__main__":
    main()

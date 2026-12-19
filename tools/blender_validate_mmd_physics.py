"""按四步校验 MMD 工程：骨骼动画 -> Physics Build -> 布料 -> 全程抖动/穿模。"""
import math
import sys
from pathlib import Path

import bpy

ROOT = Path(r"e:/code/AR_VR")
SRC = Path(sys.argv[sys.argv.index("--") + 1]) if "--" in sys.argv else Path(
    r"e:/ai/安娜丝塔夏_by_原神_b681cbdcc31e696e3ec72cb772764e86/安娜丝塔夏_IRIS_OUT舞蹈_prephys.blend"
)
OUT_DIR = ROOT / "build/mmd_checks"
OUT_BLEND = OUT_DIR / "physics_built.blend"
SAMPLES = [1, 60, 120, 180, 240, 300, 360, 420, 465]


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    bpy.ops.wm.open_mainfile(filepath=str(SRC))
    scene = bpy.context.scene
    print("STEP1 frames", scene.frame_start, scene.frame_end, "actions",
          [a.name for a in bpy.data.actions])

    bpy.ops.preferences.addon_enable(module="mmd_tools")
    root = bpy.data.objects.get("安娜丝塔夏")
    if root is None:
        raise RuntimeError("MMD model root not found")
    bpy.ops.object.select_all(action="DESELECT")
    root.select_set(True)
    bpy.context.view_layer.objects.active = root

    # Step 2: MMD Tools Physics panel -> Build
    before = sum(1 for o in bpy.data.objects if getattr(o, "rigid_body", None))
    bpy.ops.mmd_tools.build_rig()
    after = sum(1 for o in bpy.data.objects if getattr(o, "rigid_body", None))
    joints = sum(1 for o in bpy.data.objects if getattr(o, "rigid_body_constraint", None))
    print("STEP2 rigid before", before, "after", after, "joints", joints)

    # Hide rigid body helper meshes from rendering
    for obj in bpy.data.objects:
        if obj.name.startswith("J.") or obj.name in {"rigidbodies", "joints"}:
            obj.hide_render = True

    # Step 3: inspect hair/clothes/skirt bodies
    cloth_keywords = ("Hair", "Sleeve", "pj", "q", "胸", "skirt", "SK")
    cloth = [o for o in bpy.data.objects
             if getattr(o, "rigid_body", None)
             and any(k in o.name for k in cloth_keywords)]
    print("STEP3 cloth rigid bodies", len(cloth))

    mesh_obj = bpy.data.objects.get("安娜丝塔夏_mesh")
    if mesh_obj is None:
        mesh_obj = next(o for o in bpy.data.objects if o.type == "MESH" and not o.hide_render)
    coords = [mesh_obj.matrix_world @ v.co for v in mesh_obj.data.vertices]
    min_z = min(v.z for v in coords)
    max_z = max(v.z for v in coords)
    cx = (min(v.x for v in coords) + max(v.x for v in coords)) / 2
    height = max_z - min_z
    cam_data = bpy.data.cameras.new("ValidateCamera")
    cam = bpy.data.objects.new("ValidateCamera", cam_data)
    scene.collection.objects.link(cam)
    cam.location = (cx, -height * 2.5, (min_z + max_z) / 2)
    cam.rotation_euler = (math.radians(90), 0, 0)
    cam_data.type = "ORTHO"
    cam_data.ortho_scale = height * 1.25
    scene.camera = cam
    scene.render.engine = "BLENDER_EEVEE"
    scene.render.resolution_x = 480
    scene.render.resolution_y = 720
    light_data = bpy.data.lights.new("ValidateLight", "AREA")
    light_data.energy = 1200
    light = bpy.data.objects.new("ValidateLight", light_data)
    scene.collection.objects.link(light)
    light.location = (cx, -height * 2, max_z + height)

    # Step 4: play from start to end, track per-frame displacement and render samples
    prev = {}
    max_jump = {}
    frame_set = []
    for frame in range(scene.frame_start, scene.frame_end + 1):
        scene.frame_set(frame)
        frame_set.append(frame)
        for obj in cloth:
            p = obj.matrix_world.translation.copy()
            if obj.name in prev:
                d = (p - prev[obj.name]).length
                if d > max_jump.get(obj.name, 0.0):
                    max_jump[obj.name] = d
            prev[obj.name] = p
        if frame in SAMPLES:
            scene.render.filepath = str(OUT_DIR / f"frame_{frame:04d}.png")
            bpy.ops.render.render(write_still=True)
            print("RENDER", frame, scene.render.filepath)

    worst = sorted(max_jump.items(), key=lambda kv: kv[1], reverse=True)[:10]
    print("STEP4 frames", len(frame_set), "worst_jumps", worst)
    bpy.ops.wm.save_as_mainfile(filepath=str(OUT_BLEND))
    print("SAVED", OUT_BLEND)


if __name__ == "__main__":
    main()

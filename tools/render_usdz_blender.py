"""用 Blender 的 EEVEE 把最终 USDZ 渲成四视角，作为"到底能不能看"的裁判。

自研的光栅预览器只看个大概（背面剔除、深度、伽马都可能是它自己不对），
真机之前先用 Blender 出一组可信的图，避免再拿错图做判断。

用法：blender -b --factory-startup --python tools/render_usdz_blender.py -- <in.usdz> <out_dir>
"""

import math
import sys
from pathlib import Path

import bpy


def clear_scene() -> None:
    bpy.ops.object.select_all(action="SELECT")
    bpy.ops.object.delete(use_global=False)


def setup_world() -> None:
    world = bpy.data.worlds.new("W")
    world.use_nodes = True
    bg = world.node_tree.nodes["Background"]
    bg.inputs[0].default_value = (0.92, 0.93, 0.95, 1.0)
    bg.inputs[1].default_value = 0.9
    bpy.context.scene.world = world


def add_lights() -> None:
    key = bpy.data.lights.new("Key", type="AREA")
    key.energy = 260
    key.size = 2.0
    ob = bpy.data.objects.new("Key", key)
    ob.location = (-1.2, -1.6, 1.8)
    ob.rotation_euler = (math.radians(52), 0, math.radians(-32))
    bpy.context.collection.objects.link(ob)

    fill = bpy.data.lights.new("Fill", type="AREA")
    fill.energy = 90
    fill.size = 3.0
    ob2 = bpy.data.objects.new("Fill", fill)
    ob2.location = (1.6, -1.2, 1.2)
    ob2.rotation_euler = (math.radians(70), 0, math.radians(55))
    bpy.context.collection.objects.link(ob2)


def frame_camera(objs) -> None:
    zs = []
    for o in objs:
        if o.type == "MESH":
            for v in o.bound_box:
                zs.append((o.matrix_world @ __import__("mathutils").Vector(v)).z)
    top = max(zs) if zs else 1.0
    bottom = min(zs) if zs else 0.0
    height = top - bottom

    cam_data = bpy.data.cameras.new("Cam")
    cam_data.lens = 85
    cam = bpy.data.objects.new("Cam", cam_data)
    bpy.context.collection.objects.link(cam)
    bpy.context.scene.camera = cam

    target = (bottom + top) / 2.0
    dist = height * 2.0
    cam.location = (0.0, -dist, target)
    cam.rotation_euler = (math.radians(90), 0, 0)
    return cam, target, dist


def main() -> int:
    argv = sys.argv[sys.argv.index("--") + 1:]
    src = Path(argv[0])
    out_dir = Path(argv[1])
    out_dir.mkdir(parents=True, exist_ok=True)

    clear_scene()
    setup_world()
    bpy.ops.wm.usd_import(filepath=str(src))
    objs = list(bpy.context.scene.objects)

    cam, target, dist = frame_camera(objs)

    scene = bpy.context.scene
    try:
        scene.render.engine = "BLENDER_EEVEE_NEXT"
    except TypeError:
        scene.render.engine = "BLENDER_EEVEE"
    scene.render.resolution_x = 640
    scene.render.resolution_y = 1040
    scene.render.film_transparent = False
    scene.view_settings.view_transform = "Standard"

    for ang in (0, 45, 90, 180):
        a = math.radians(ang)
        cam.location = (-dist * math.sin(a), -dist * math.cos(a), target)
        cam.rotation_euler = (math.radians(90), 0, -a)
        scene.render.filepath = str(out_dir / f"view-{ang:03d}.png")
        bpy.ops.render.render(write_still=True)
        print("渲染", ang, "度")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
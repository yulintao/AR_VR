"""在 Blender 里把 glTF 转成带 UsdSkel 的 USDZ。

用法（headless）：
    blender -b --python tools/convert_gltf_to_usdz.py -- in.glb out.usdz

Blender 的 glTF 导入器会保留 skin 与 animation，USD 导出器会写成 UsdSkel.Skeleton
+ UsdSkel.Animation，RealityKit 认这一套。
"""

import sys
import os

import bpy


def reset_scene():
    bpy.ops.wm.read_factory_settings(use_empty=True)


def main():
    argv = sys.argv
    args = argv[argv.index("--") + 1:] if "--" in argv else []
    if len(args) < 2:
        print("usage: convert_gltf_to_usdz.py -- <in.glb> <out.usdz>")
        sys.exit(2)

    src, dst = os.path.abspath(args[0]), os.path.abspath(args[1])
    reset_scene()

    bpy.ops.import_scene.gltf(filepath=src)
    objects = [o for o in bpy.context.scene.objects]
    print(f"[convert] 导入对象 {len(objects)} 个：{[(o.name, o.type) for o in objects]}")

    armatures = [o for o in objects if o.type == "ARMATURE"]
    print(f"[convert] 骨架 {len(armatures)} 个")

    actions = list(bpy.data.actions)
    print(f"[convert] 动作 {len(actions)} 个：{[a.name for a in actions]}")

    os.makedirs(os.path.dirname(dst), exist_ok=True)

    # Blender 各版本之间 USD 导出器的参数名一直在改（5.x 已经把 export_format 删了，
    # 格式改由扩展名决定）。所以这里按操作符真实支持的属性做过滤，认不出的键直接丢掉。
    wanted = {
        "filepath": dst,
        "export_format": "USDZ",
        # 5.x 叫 export_animation，4.x 叫 export_animations，两个都写，过滤时留有的那个
        "export_animation": True,
        "export_animations": True,
        "export_armatures": True,
        "export_skins": True,
        "export_materials": True,
        "export_textures": True,
        "export_uvmaps": True,
        "export_normals": True,
        "export_yup": True,
        "use_selection": False,
    }
    available = set(bpy.ops.wm.usd_export.get_rna_type().properties.keys())
    print(f"[convert] 导出器支持的参数：{sorted(available)}")
    kwargs = {k: v for k, v in wanted.items() if k in available}
    print(f"[convert] 实际使用：{sorted(kwargs.keys())}")
    kwargs["filepath"] = dst

    bpy.ops.wm.usd_export(**kwargs)

    size = os.path.getsize(dst)
    print(f"[convert] 输出 {dst} ({size/1024:.0f} KB)")


if __name__ == "__main__":
    main()
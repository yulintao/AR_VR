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

    # export_format 用 USDZ；Blender 4.x 直接支持，纹理与骨架一起打包
    kwargs = dict(
        filepath=dst,
        export_format="USDZ",
        export_animations=True,
        export_skins=True,
        export_yup=True,
        use_selection=False,
    )
    try:
        bpy.ops.wm.usd_export(**kwargs)
    except TypeError as error:
        # 老版本参数名不同，去掉不认识的键重试一次
        print(f"[convert] usd_export 参数不兼容（{error}），改用最小参数集")
        bpy.ops.wm.usd_export(filepath=dst, export_format="USDZ")

    size = os.path.getsize(dst)
    print(f"[convert] 输出 {dst} ({size/1024:.0f} KB)")


if __name__ == "__main__":
    main()
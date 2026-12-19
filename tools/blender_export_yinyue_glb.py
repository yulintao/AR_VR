"""把 yinyue_volume.usdz 的前后壳合并成单材质图集 GLB，供 skin_mesh_usdz.py 使用。"""
from pathlib import Path

import bpy
import numpy as np

ROOT = Path(r"e:/code/AR_VR")
USD = ROOT / "ios/DeskIsleAR/DeskIsleAR/Content/yinyue_volume.usdz"
OUT_DIR = ROOT / "assets/yinyue"
GLB = OUT_DIR / "yinyue_volume.glb"
ATLAS = OUT_DIR / "yinyue_atlas.png"


def pixels(img):
    w, h = img.size
    arr = np.empty(w * h * 4, dtype=np.float32)
    img.pixels.foreach_get(arr)
    return arr.reshape(h, w, 4)


def main():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.wm.usd_import(filepath=str(USD))
    front = bpy.data.objects["frontShell"]
    back = bpy.data.objects["backShell"]
    front_img = bpy.data.images["yinyue_front.png"]
    back_img = bpy.data.images["yinyue_back.png"]

    fw, fh = front_img.size
    bw, bh = back_img.size
    atlas_w = fw + bw
    atlas_h = max(fh, bh)

    atlas = bpy.data.images.new("yinyue_atlas", width=atlas_w, height=atlas_h, alpha=True)
    data = np.zeros((atlas_h, atlas_w, 4), dtype=np.float32)
    data[:fh, :fw] = pixels(front_img)
    data[:bh, fw:] = pixels(back_img)
    atlas.pixels.foreach_set(data.reshape(-1))
    atlas.filepath_raw = str(ATLAS)
    atlas.file_format = "PNG"
    atlas.save()

    # UV 重映射到左右两半
    for obj, offset in ((front, 0.0), (back, 0.5)):
        for uv in obj.data.uv_layers:
            for loop in obj.data.loops:
                uv.data[loop.index].uv.x = offset + uv.data[loop.index].uv.x * 0.5

    mat = bpy.data.materials.new("YinYueAtlas")
    mat.use_nodes = True
    nodes = mat.node_tree.nodes
    links = mat.node_tree.links
    bsdf = next(n for n in nodes if n.type == "BSDF_PRINCIPLED")
    tex = nodes.new("ShaderNodeTexImage")
    tex.image = atlas
    links.new(tex.outputs["Color"], bsdf.inputs["Base Color"])
    links.new(tex.outputs["Alpha"], bsdf.inputs["Alpha"])
    bsdf.inputs["Roughness"].default_value = 0.62

    for obj in (front, back):
        obj.data.materials.clear()
        obj.data.materials.append(mat)

    bpy.ops.object.select_all(action="DESELECT")
    front.select_set(True)
    back.select_set(True)
    bpy.context.view_layer.objects.active = front
    bpy.ops.export_scene.gltf(
        filepath=str(GLB),
        export_format="GLB",
        use_selection=True,
        export_image_format="AUTO",
        export_apply=True,
        export_yup=True,
    )
    print("EXPORTED", GLB, GLB.stat().st_size, "bytes")
    print("ATLAS", ATLAS, ATLAS.stat().st_size, "bytes")


if __name__ == "__main__":
    main()

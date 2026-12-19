"""用 B_noears/B/SL 三视图生成银月体积网格 GLB，并保存透明贴图。"""
from pathlib import Path
import math

import bpy
import numpy as np

ROOT = Path(r"e:/code/AR_VR")
SRC = ROOT / "assets/yinyue_silver"
OUT_GLB = SRC / "yinyue_volume.glb"
OUT_FRONT = SRC / "front_alpha.png"
OUT_BACK = SRC / "back_alpha.png"
OUT_SIDE = SRC / "side_alpha.png"
OUT_ATLAS = SRC / "yinyue_atlas.png"

HEIGHT = 1.72
STEP = 3
COLS = 48
FRONT = SRC / "B_noears.png"
BACK = SRC / "B.png"
SIDE = SRC / "SL.png"


def load_rgba(path, flip=False):
    img = bpy.data.images.load(str(path), check_existing=False)
    w, h = img.size
    arr = np.empty(w * h * 4, dtype=np.float32)
    img.pixels.foreach_get(arr)
    arr = arr.reshape(h, w, 4)
    return arr[::-1] if flip else arr, w, h


def keyout(arr):
    corner = arr[0, 0, :3]
    white = float(corner.mean()) > 0.5
    rgb = np.clip(arr[:, :, :3], 0, 1)
    if white:
        # 白底图里白裙接近背景色，阈值必须更低，否则裙摆会被吃掉。
        alpha = 1.0 - np.min(rgb, axis=2)
        floor, scale = 0.005, 0.04
    else:
        alpha = np.max(rgb, axis=2)
        floor, scale = 0.04, 0.12
    alpha = np.clip((alpha - floor) / scale, 0, 1)
    alpha = alpha * alpha * (3 - 2 * alpha)
    out = np.concatenate([rgb, alpha[:, :, None]], axis=2)
    return out, alpha > 0.12


def save_rgba(path, arr_topdown):
    h, w, _ = arr_topdown.shape
    img = bpy.data.images.new(path.stem, width=w, height=h, alpha=True)
    img.pixels.foreach_set(arr_topdown[::-1].reshape(-1))
    img.filepath_raw = str(path)
    img.file_format = "PNG"
    img.save()


def smooth_mask(mask, k=7):
    kernel = np.ones(k, dtype=np.float32) / k
    padded = np.pad(mask.astype(np.float32), ((k // 2, k // 2), (0, 0)), mode="edge")
    smoothed = np.stack(
        [np.convolve(padded[:, x], kernel, mode="same") for x in range(mask.shape[1])],
        axis=1,
    )
    return smoothed > 0.45


def row_profile(mask):
    h, w = mask.shape
    left = np.full(h, np.nan)
    right = np.full(h, np.nan)
    for y in range(h):
        cols = np.flatnonzero(mask[y])
        if cols.size > 1:
            left[y] = cols[0]
            right[y] = cols[-1]
    valid = ~np.isnan(left)
    if not valid.any():
        raise RuntimeError("mask is empty")
    idx = np.arange(h)
    left = np.interp(idx, idx[valid], left[valid])
    right = np.interp(idx, idx[valid], right[valid])
    return left, right, (left + right) / 2


def build_shell(mask, cx, side_hw, side_px_per_m, top, bottom, sign, image, name, u_offset):
    h, w = mask.shape
    px_per_m = (bottom - top + 1) / HEIGHT
    rows = list(range(top, bottom + 1, STEP))
    verts, uvs, faces = [], [], []

    for y in rows:
        sy = int((y - top) / max(1, bottom - top) * (len(side_hw) - 1))
        depth = side_hw[sy] / side_px_per_m
        for j in range(COLS):
            u = j / (COLS - 1)
            x = cx[y] + (u - 0.5) * 2 * (cx[y] * 0 + 0)  # placeholder, replaced below
            verts.append(x)
            uvs.append((u, 1 - y / h))
        # replace x row using mask width
        left, right, _ = row_profile(mask)
        for j in range(COLS):
            u = j / (COLS - 1)
            x = left[y] + u * (right[y] - left[y])
            wx = (x - cx[y]) / px_per_m
            wy = (bottom - y) / px_per_m
            wz = sign * depth * math.sin(math.pi * u)
            idx = (y - top) // STEP * COLS + j
            verts[idx] = (wx, wy, wz)
            uvs[idx] = (u_offset + u * 0.5, 1 - y / h)

    for i in range(len(rows) - 1):
        for j in range(COLS - 1):
            a = i * COLS + j
            b = a + 1
            c = (i + 1) * COLS + j + 1
            d = (i + 1) * COLS + j
            faces.append((a, b, c, d) if sign > 0 else (a, d, c, b))

    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(verts, [], faces)
    mesh.update()
    for poly in mesh.polygons:
        poly.use_smooth = True
    uv_layer = mesh.uv_layers.new(name="UVMap")
    for poly in mesh.polygons:
        for loop_index in poly.loop_indices:
            uv_layer.data[loop_index].uv = uvs[mesh.loops[loop_index].vertex_index]

    obj = bpy.data.objects.new(name, mesh)
    bpy.context.scene.collection.objects.link(obj)

    mat = bpy.data.materials.new(name + "_mat")
    mat.use_nodes = True
    nodes = mat.node_tree.nodes
    links = mat.node_tree.links
    bsdf = next(n for n in nodes if n.type == "BSDF_PRINCIPLED")
    tex = nodes.new("ShaderNodeTexImage")
    tex.image = image
    links.new(tex.outputs["Color"], bsdf.inputs["Base Color"])
    links.new(tex.outputs["Alpha"], bsdf.inputs["Alpha"])
    bsdf.inputs["Roughness"].default_value = 0.62
    obj.data.materials.append(mat)
    return obj


def main():
    bpy.ops.wm.read_factory_settings(use_empty=True)

    front_arr, fw, fh = load_rgba(FRONT, flip=True)
    back_arr, bw, bh = load_rgba(BACK, flip=True)
    side_arr, sw, sh = load_rgba(SIDE, flip=True)

    front_rgba, front_mask = keyout(front_arr)
    back_rgba, back_mask = keyout(back_arr)
    side_rgba, side_mask = keyout(side_arr)
    front_mask = smooth_mask(front_mask)
    back_mask = smooth_mask(back_mask)
    side_mask = smooth_mask(side_mask)

    save_rgba(OUT_FRONT, front_rgba)
    save_rgba(OUT_BACK, back_rgba)
    save_rgba(OUT_SIDE, side_rgba)

    top, bottom = np.flatnonzero(front_mask.any(axis=1))[[0, -1]]
    fl, fr, fc = row_profile(front_mask)
    sl, sr, _ = row_profile(side_mask)
    side_hw = (sr - sl) / 2
    # 深度剖面必须重平滑，否则侧视图的衣褶会变成一圈圈横向台阶。
    window = 41
    kernel = np.ones(window, dtype=np.float32) / window
    padded = np.pad(side_hw, (window // 2, window // 2), mode="edge")
    side_hw = np.convolve(padded, kernel, mode="valid") * 0.30
    side_px_per_m = sh / HEIGHT

    atlas_h = max(front_rgba.shape[0], back_rgba.shape[0])
    atlas_w = front_rgba.shape[1] + back_rgba.shape[1]
    atlas = np.zeros((atlas_h, atlas_w, 4), dtype=np.float32)
    atlas[:front_rgba.shape[0], :front_rgba.shape[1]] = front_rgba
    atlas[:back_rgba.shape[0], front_rgba.shape[1]:] = back_rgba
    save_rgba(OUT_ATLAS, atlas)
    atlas_img = bpy.data.images.load(str(OUT_ATLAS), check_existing=False)

    build_shell(front_mask, fc, side_hw, side_px_per_m, top, bottom, 1, atlas_img, "frontShell", 0.0)
    build_shell(front_mask, fc, side_hw, side_px_per_m, top, bottom, -1, atlas_img, "backShell", 0.5)

    bpy.ops.object.select_all(action="SELECT")
    bpy.ops.export_scene.gltf(
        filepath=str(OUT_GLB),
        export_format="GLB",
        use_selection=True,
        export_image_format="AUTO",
        export_apply=True,
        export_yup=True,
    )
    print("EXPORTED", OUT_GLB, OUT_GLB.stat().st_size, "bytes")


if __name__ == "__main__":
    main()

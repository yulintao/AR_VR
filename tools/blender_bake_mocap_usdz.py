"""Bake GNM facial mocap (head pose + MMD morphs) into an animated USDZ.

Starts from the no-head-decor Anastasia blend that already contains the
IRIS OUT body dance (action 'IRIS OUT_bone', 465 frames) and facial action
('IRIS OUT_facial'). It then:

  1. Overlays per-frame head-bone rotation from the retarget JSON on the head
     bone, leaving every other bone's dance untouched.
  2. Overlays per-frame MMD shape-key weights (blink, smile, jaw, brows...)
     on the facial action.
  3. Exports a skinned USDZ with a clip named 'MOCAP_face' that the iOS app
     can play together with the body dance.

Usage:
  blender -b --python tools/blender_bake_mocap_usdz.py -- \
    --retarget server/jobs/mocap_retarget.json \
    --out ios/DeskIsleAR/DeskIsleAR/Content/yinyue_mocap.usdz

Uses the same USDC + ASCII-texture + ZIP_STORED repack pipeline as the
proven export_anastasia_usdz.py so the result is RealityKit-compatible.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import struct
import sys
import tempfile
import zipfile
import zlib
from pathlib import Path

import bpy
from mathutils import Euler, Quaternion
from pxr import Usd, UsdGeom, UsdUtils, Sdf

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BLEND = ROOT / "assets" / "mmd" / "anastasia" / "安娜丝塔夏_IRIS_OUT舞蹈_无头饰.blend"

argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
ap = argparse.ArgumentParser()
ap.add_argument("--blend", type=Path, default=DEFAULT_BLEND)
ap.add_argument("--retarget", type=Path, required=True)
ap.add_argument("--out", type=Path, required=True)
ap.add_argument("--clip-name", default="MOCAP_face")
args = ap.parse_args(argv)

data = json.loads(args.retarget.read_text(encoding="utf-8"))
frames = int(data["frames"])
fps = float(data["fps"])
head_rot = data["head_rotation_deg"]
morph_frames = data["morphs"]

bpy.ops.wm.open_mainfile(filepath=str(args.blend))
scene = bpy.context.scene
scene.frame_start = 1
scene.frame_end = frames
scene.render.fps = int(round(fps)) if fps >= 1 else 30

arm = bpy.data.objects["安娜丝塔夏_arm"]
mesh = bpy.data.objects["安娜丝塔夏_mesh"]
keys = mesh.data.shape_keys

# Rename the action so the exported SkelAnimation clip is discoverable by the
# iOS app as a facial-mocap clip (app matches clip names containing "mocap").
if arm.animation_data and arm.animation_data.action:
    arm.animation_data.action.name = f"mocap_{args.clip_name}"

key_blocks = {kb.name: kb for kb in keys.key_blocks if kb.name != "Basis"}
required = sorted({k for m in morph_frames for k in m})
missing = [k for k in required if k not in key_blocks]
if missing:
    print(f"[mocap] WARNING morphs not in model: {missing}", flush=True)

head_bone = arm.pose.bones.get("頭")
if head_bone is None:
    raise RuntimeError("head bone '頭' not found in rig")

# Capture the dance's head rotation per frame, then add the mocap delta.
base_head_quats: list[Quaternion] = []
for f in range(1, frames + 1):
    scene.frame_set(f)
    base_head_quats.append(head_bone.rotation_quaternion.copy())

if arm.animation_data is None:
    arm.animation_data_create()
if arm.animation_data.action is None:
    arm.animation_data.action = bpy.data.actions.new("IRIS OUT_bone")
for i, f in enumerate(range(1, frames + 1)):
    e = head_rot[i] if i < len(head_rot) else [0.0, 0.0, 0.0]
    mocap_q = Euler(
        (math.radians(e[0]), math.radians(e[1]), math.radians(e[2])), "XYZ"
    ).to_quaternion()
    head_bone.rotation_quaternion = base_head_quats[i] @ mocap_q
    head_bone.keyframe_insert(data_path="rotation_quaternion", frame=f, group="頭")

if keys.animation_data is None:
    keys.animation_data_create()
if keys.animation_data.action is None:
    keys.animation_data.action = bpy.data.actions.new("IRIS OUT_facial")
used = [key_blocks[k] for k in required if k in key_blocks]
for i, f in enumerate(range(1, frames + 1)):
    weights = morph_frames[i] if i < len(morph_frames) else {}
    for kb in used:
        kb.value = float(weights.get(kb.name, 0.0))
        kb.keyframe_insert(data_path="value", frame=f)

print(f"[mocap] baked {frames} frames, {len(used)} morphs, head bone '頭'", flush=True)

# Rebuild materials as Principled + base texture (MMD node trees break USD export).
for mat in mesh.data.materials:
    if not mat:
        continue
    base_img = None
    if mat.node_tree:
        for n in mat.node_tree.nodes:
            if n.type == "TEX_IMAGE" and n.image and (
                "base" in n.name.lower() or "mmd_base" in n.name.lower()
            ):
                base_img = n.image
                break
        if base_img is None:
            for n in mat.node_tree.nodes:
                if n.type == "TEX_IMAGE" and n.image:
                    base_img = n.image
                    break
    mat.node_tree.nodes.clear()
    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    out = nodes.new("ShaderNodeOutputMaterial")
    bsdf = nodes.new("ShaderNodeBsdfPrincipled")
    bsdf.inputs["Roughness"].default_value = 0.85
    links.new(bsdf.outputs["BSDF"], out.inputs["Surface"])
    if base_img:
        tex = nodes.new("ShaderNodeTexImage")
        tex.image = base_img
        tex.interpolation = "Linear"
        links.new(tex.outputs["Color"], bsdf.inputs["Base Color"])
        try:
            tex.image.alpha_mode = "NONE"
        except Exception:  # noqa: BLE001
            pass

# Hide MMD physics bodies/joints from export.
for o in bpy.data.objects:
    if getattr(o, "mmd_type", "") in ("RIGID_BODY", "JOINT"):
        o.hide_render = True
        o.hide_set(True)

# --- Export raw USDZ ---
args.out.parent.mkdir(parents=True, exist_ok=True)
work = args.out.parent / (args.out.stem + "_work")
work.mkdir(parents=True, exist_ok=True)
raw = work / "raw.usdz"
if raw.exists():
    raw.unlink()
bpy.ops.wm.usd_export(
    filepath=str(raw),
    export_animation=True,
    export_materials=True,
    export_uvmaps=True,
    export_normals=True,
    export_shapekeys=True,
    export_global_up_selection="Y",
    generate_preview_surface=True,
    export_textures_mode="NEW",
)
print(f"[mocap] raw export {raw.stat().st_size / 1048576:.1f} MB", flush=True)

# --- Repack: Y-up + root rotateX -90, ASCII texture names, USDC, STORED zip ---
stage = Usd.Stage.Open(str(raw))
UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
root = stage.GetDefaultPrim() or next(iter(stage.GetPseudoRoot().GetChildren()))
if root:
    xf = UsdGeom.Xformable(root)
    if xf and not any(op.GetOpName() == "xformOp:rotateX" for op in xf.GetOrderedXformOps()):
        xf.AddRotateXOp().Set(-90)

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    usda = td / "scene.usda"
    stage.GetRootLayer().Export(str(usda))
    del stage
    text = usda.read_text(encoding="utf-8")
    assets = sorted(set(re.findall(r"@([^@]+)@", text)))
    tex_assets = [a for a in assets if a.lower().endswith((".png", ".jpg", ".jpeg", ".bmp", ".exr", ".tga"))]

    with zipfile.ZipFile(raw) as z:
        entries = {n: z.read(n) for n in z.namelist()}
    zip_tex = [n for n in entries if n.lower().endswith((".png", ".jpg", ".jpeg", ".bmp", ".exr", ".tga"))]

    def find_bytes(asset):
        base = asset.replace("\\", "/").split("/")[-1]
        for n in zip_tex:
            if n.split("/")[-1] == base:
                return entries[n]
        for n in zip_tex:
            try:
                if n.split("/")[-1].encode("cp437").decode("utf-8") == base:
                    return entries[n]
            except Exception:  # noqa: BLE001
                pass
        return None

    texdir = td / "textures"
    texdir.mkdir(exist_ok=True)
    name_map: dict[str, str] = {}

    def chunk(tag: bytes, payload: bytes) -> bytes:
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF)

    placeholder = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(b"\x00\x00\x00\x00\x00"))
        + chunk(b"IEND", b"")
    )
    for i, a in enumerate(tex_assets):
        payload = find_bytes(a)
        if payload is None:
            print(f"[mocap]   placeholder for {a!r}", flush=True)
            payload = placeholder
        ascii_name = "tex_%02d%s" % (i, Path(a).suffix.lower() or ".png")
        (texdir / ascii_name).write_bytes(payload)
        name_map[a] = "./textures/" + ascii_name
    text = re.sub(
        r"@([^@]+)@",
        lambda m: "@" + name_map.get(m.group(1), m.group(1)) + "@",
        text,
    )
    usda.write_text(text, encoding="utf-8")
    layer = Sdf.Layer.FindOrOpen(str(usda))
    usdc = td / "scene.usdc"
    layer.Export(str(usdc))

    packed = work / "packed.usdz"
    if packed.exists():
        packed.unlink()
    if not UsdUtils.CreateNewUsdzPackage(str(usdc), str(packed)):
        raise RuntimeError("USDZ repackage failed")

    # Ensure ZIP_STORED (pixel-in-USDZ requirement).
    stage2 = Usd.Stage.Open(str(packed))
    print("[mocap] up", UsdGeom.GetStageUpAxis(stage2), flush=True)
    del stage2
    with zipfile.ZipFile(packed) as zin, zipfile.ZipFile(args.out, "w", zipfile.ZIP_STORED) as zout:
        for n in zin.namelist():
            zout.writestr(n, zin.read(n))

print(f"[mocap] wrote {args.out} ({args.out.stat().st_size / 1048576:.1f} MB)", flush=True)

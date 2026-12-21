"""Build a smooth low-poly island diorama in Blender and export it as USDZ.

Replaces the old grid/box ocean in WeatherSceneController.
Run with:
  blender --background --python tools/build_weather_diorama.py
"""
import math
import random
from pathlib import Path

import bpy
from mathutils import Vector

ROOT = Path(r"E:/code/AR_VR")
BLEND = ROOT / "assets" / "weather" / "weather_diorama.blend"
USDZ = ROOT / "ios" / "DeskIsleAR" / "DeskIsleAR" / "Content" / "weather_diorama.usdz"

random.seed(20261221)
bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
scene.unit_settings.system = "METRIC"
scene.unit_settings.scale_length = 1.0


def material(name, color, roughness=0.7, metallic=0.0):
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    bsdf = m.node_tree.nodes.get("Principled BSDF")
    bsdf.inputs["Base Color"].default_value = (color[0], color[1], color[2], 1.0)
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic
    return m


SEA_MAT = material("sea_water", (0.035, 0.27, 0.55), 0.18, 0.06)
FOAM_MAT = material("sea_foam", (0.66, 0.84, 0.88), 0.60)
BEACH_MAT = material("warm_sand", (0.82, 0.71, 0.51), 0.94)
ISLAND_MAT = material("island_sand", (0.76, 0.65, 0.46), 0.92)
ROCK_MAT = material("soft_rock", (0.38, 0.38, 0.37), 0.90)
TRUNK_MAT = material("palm_trunk", (0.40, 0.27, 0.15), 0.92)
LEAF_MAT = material("palm_leaf", (0.13, 0.46, 0.25), 0.82)
LEAF_DARK = material("palm_leaf_dark", (0.08, 0.32, 0.17), 0.84)
COCO_MAT = material("coconut", (0.30, 0.20, 0.12), 0.90)


def mesh_object(name, verts, faces, mat):
    mesh = bpy.data.meshes.new(name + "_mesh")
    mesh.from_pydata(verts, [], faces)
    mesh.update()
    ob = bpy.data.objects.new(name, mesh)
    scene.collection.objects.link(ob)
    ob.data.materials.append(mat)
    for poly in mesh.polygons:
        poly.use_smooth = True
    return ob


def soft_cylinder(name, radius, depth, z, mat, center=(-0.018, 0.012), bevel=0.002):
    bpy.ops.mesh.primitive_cylinder_add(vertices=72, radius=radius, depth=depth,
                                        location=(center[0], center[1], z))
    ob = bpy.context.object
    ob.name = name
    ob.data.materials.append(mat)
    mod = ob.modifiers.new("soft_edge", "BEVEL")
    mod.width = bevel
    mod.segments = 3
    bpy.context.view_layer.objects.active = ob
    bpy.ops.object.modifier_apply(modifier=mod.name)
    for p in ob.data.polygons:
        p.use_smooth = True
    return ob


# ---------------------------------------------------------------- sea (round, no grid corners)
ocean_rings = 18
ocean_seg = 72
ocean_radius = 0.085
verts = [(0.0, 0.0, 0.0030)]
for ri in range(1, ocean_rings + 1):
    rad = ocean_radius * ri / ocean_rings
    for si in range(ocean_seg):
        ang = 2 * math.pi * si / ocean_seg
        x = rad * math.cos(ang)
        y = rad * math.sin(ang)
        falloff = 1.0 - (rad / ocean_radius) ** 3
        z = (0.0030
             + falloff * (0.0011 * math.sin(x * 70.0 + y * 18.0)
                          + 0.0007 * math.cos(y * 85.0 - x * 12.0)))
        verts.append((x, y, z))
faces = []
for si in range(ocean_seg):
    faces.append((0, 1 + si, 1 + (si + 1) % ocean_seg))
for ri in range(2, ocean_rings + 1):
    prev = 1 + (ri - 2) * ocean_seg
    cur = 1 + (ri - 1) * ocean_seg
    for si in range(ocean_seg):
        sj = (si + 1) % ocean_seg
        faces.append((prev + si, cur + si, cur + sj, prev + sj))
sea = mesh_object("weather_sea", verts, faces, SEA_MAT)

# ---------------------------------------------------------------- beach + island
beach = soft_cylinder("weather_beach", 0.050, 0.004, 0.0038, BEACH_MAT)
island = soft_cylinder("weather_island", 0.033, 0.006, 0.0058, ISLAND_MAT,
                       bevel=0.0025)

bpy.ops.mesh.primitive_torus_add(major_radius=0.0505, minor_radius=0.0009,
                                 major_segments=72, minor_segments=8,
                                 location=(-0.018, 0.012, 0.0037))
foam = bpy.context.object
foam.name = "weather_foam"
foam.data.materials.append(FOAM_MAT)
for p in foam.data.polygons:
    p.use_smooth = True

# ---------------------------------------------------------------- rocks
for i in range(6):
    ang = math.radians(200 + i * 26 + random.uniform(-6, 6))
    rad = random.uniform(0.038, 0.047)
    x = -0.018 + math.cos(ang) * rad
    y = 0.012 + math.sin(ang) * rad
    bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=2, radius=1.0,
                                          location=(x, y, 0.006))
    rock = bpy.context.object
    rock.name = "weather_rock_%d" % i
    rock.scale = (random.uniform(0.004, 0.0065),
                  random.uniform(0.003, 0.0045),
                  random.uniform(0.0025, 0.004))
    rock.rotation_euler = (random.uniform(-0.2, 0.2),
                           random.uniform(-0.2, 0.2),
                           random.uniform(0, math.pi))
    rock.data.materials.append(ROCK_MAT)
    for p in rock.data.polygons:
        p.use_smooth = True

# ---------------------------------------------------------------- palm trees
def palm_tree(index, base, height, seed):
    rnd = random.Random(seed)
    curve = bpy.data.curves.new("trunk_%d" % index, "CURVE")
    curve.dimensions = "3D"
    curve.resolution_u = 16
    curve.bevel_depth = 0.0016
    curve.bevel_resolution = 5
    spline = curve.splines.new("BEZIER")
    spline.bezier_points.add(2)
    pts = [
        Vector((base[0], base[1], 0.008)),
        Vector((base[0] + 0.003, base[1] + 0.002, 0.008 + height * 0.55)),
        Vector((base[0] + 0.009, base[1] + 0.004, 0.008 + height)),
    ]
    for bp, co in zip(spline.bezier_points, pts):
        bp.co = co
        bp.handle_left_type = "AUTO"
        bp.handle_right_type = "AUTO"
    trunk = bpy.data.objects.new("weather_palm_trunk_%d" % index, curve)
    scene.collection.objects.link(trunk)
    bpy.context.view_layer.objects.active = trunk
    trunk.select_set(True)
    bpy.ops.object.convert(target="MESH")
    trunk = bpy.context.object
    trunk.name = "weather_palm_trunk_%d" % index
    trunk.data.materials.append(TRUNK_MAT)
    for p in trunk.data.polygons:
        p.use_smooth = True
    trunk.select_set(False)

    top = pts[-1]
    for leaf_i in range(7):
        ang = leaf_i * (2 * math.pi / 7) + rnd.uniform(-0.18, 0.18)
        dx, dy = math.cos(ang), math.sin(ang)
        px, py = -dy, dx
        length = rnd.uniform(0.018, 0.024)
        v = []
        nseg = 10
        for s in range(nseg + 1):
            t = s / nseg
            cx = top.x + dx * length * t
            cy = top.y + dy * length * t
            cz = top.z + 0.0035 * math.sin(math.pi * t) - 0.010 * t * t
            w = 0.0050 * math.sin(math.pi * t) * (1.0 - 0.35 * t)
            v.append((cx + px * w, cy + py * w, cz))
            v.append((cx - px * w, cy - py * w, cz))
        f = []
        for s in range(nseg):
            k = s * 2
            f.append((k, k + 1, k + 3, k + 2))
        mat = LEAF_MAT if leaf_i % 2 == 0 else LEAF_DARK
        mesh_object("weather_palm_leaf_%d_%d" % (index, leaf_i), v, f, mat)

    for c in range(3):
        ang = c * 2 * math.pi / 3
        bpy.ops.mesh.primitive_uv_sphere_add(segments=12, ring_count=8, radius=0.0020,
                                             location=(top.x + math.cos(ang) * 0.0020,
                                                       top.y + math.sin(ang) * 0.0020,
                                                       top.z - 0.002))
        nut = bpy.context.object
        nut.name = "weather_coconut_%d_%d" % (index, c)
        nut.data.materials.append(COCO_MAT)


palm_tree(0, (-0.028, 0.006), 0.031, 11)
palm_tree(1, (-0.010, 0.020), 0.024, 29)

# ---------------------------------------------------------------- save + export
BLEND.parent.mkdir(parents=True, exist_ok=True)
bpy.ops.wm.save_as_mainfile(filepath=str(BLEND))
USDZ.parent.mkdir(parents=True, exist_ok=True)
bpy.ops.wm.usd_export(
    filepath=str(USDZ),
    export_materials=True,
    generate_preview_surface=True,
    export_cameras=False,
    export_lights=False,
    export_animation=False,
    convert_orientation=True,
    export_global_forward_selection="NEGATIVE_Z",
    export_global_up_selection="Y",
    relative_paths=False,
)
print("BLEND", BLEND)
print("USDZ", USDZ, USDZ.stat().st_size)

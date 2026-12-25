"""Build a full-scale, immersive beach environment + sun lounger in Blender and export USDZ.

The character is 0.24 m tall in AR; this beach is ~6.4 m across so the user can
be surrounded by sand and sea (置身其中) while the character walks at full scale
onto a wooden sun lounger and reclines on it naturally.

Coordinate convention: Blender Z-up metres; USD export converts to Y-up so
Blender (x, y, z) -> USD world (x, z, -y).  The character's lying segment
(frames 619-676 of yinyue_animated.usdz) lies along Blender +Y with head at
+Y, feet at -Y, body median z ~= 0.066 m.  The lounger is aligned along Y
with a 20° incline (low foot end, raised headrest) and centred at
CHAIR = (0.26, 0.0); CharacterController pitches the character +20° about
its pivot while lying so the whole body rests naturally on the inclined sling.

All gradients are baked into UV textures by tools/gen_weather_textures.py
(RealityKit ignores UsdPrimvarReader(displayColor) material graphs).

Run with:
  blender --background --python tools/build_weather_diorama.py
"""
import math
import random
from pathlib import Path

import bpy
from mathutils import Vector

ROOT = Path(r"E:/code/AR_VR")
WTEX = ROOT / "assets" / "weather"
BLEND = WTEX / "weather_diorama.blend"
USDZ = ROOT / "ios" / "DeskIsleAR" / "DeskIsleAR" / "Content" / "weather_diorama.usdz"

SAND_TEX = WTEX / "sand_large.png"
SEA_TEX = WTEX / "sea_large.png"
UMBRELLA_TEX = WTEX / "umbrella.png"
FABRIC_TEX = WTEX / "chair_fabric.png"

random.seed(20261225)
bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
scene.unit_settings.system = "METRIC"
scene.unit_settings.scale_length = 1.0

EXTENT = 3.2
SEA_FAR = 3.2
SEA_LEVEL = -0.012
CHAIR = (0.26, 0.0)
# Reclining beach lounger: continuous ~20° incline from the low foot end to
# the raised headrest, matching the character's flat baked pose pitched +20°
# about its pivot (feet down, head up).  Character height is 0.24 m, so a
# 0.30 m lounger and 0.34 m umbrella keep human-scale proportions.
CHAIR_SLOPE = math.radians(20.0)
CHAIR_SURFACE_Z = 0.066


def material(name, color, roughness=0.8, metallic=0.0):
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    bsdf = m.node_tree.nodes.get("Principled BSDF")
    bsdf.inputs["Base Color"].default_value = (color[0], color[1], color[2], 1.0)
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic
    return m


def textured_material(name, image_path, roughness=0.9, metallic=0.0):
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    nt = m.node_tree
    bsdf = nt.nodes.get("Principled BSDF")
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic
    tex = nt.nodes.new("ShaderNodeTexImage")
    tex.image = bpy.data.images.load(str(image_path), check_existing=True)
    tex.interpolation = "Smart"
    tex.extension = "EXTEND"
    nt.links.new(tex.outputs["Color"], bsdf.inputs["Base Color"])
    return m


SAND_MAT = textured_material("warm_sand", SAND_TEX, roughness=0.95)
SEA_MAT = textured_material("sea_water", SEA_TEX, roughness=0.18, metallic=0.10)
FOAM_MAT = material("sea_foam", (0.76, 0.90, 0.92), 0.55)
WOOD_MAT = material("chair_wood", (0.42, 0.27, 0.14), 0.85)
FABRIC_MAT = textured_material("chair_fabric", FABRIC_TEX, roughness=0.90)
PILLOW_MAT = material("pillow_cream", (0.92, 0.89, 0.80), 0.92)
TOWEL_MAT = material("beach_towel", (0.86, 0.35, 0.28), 0.95)
TRUNK_MAT = material("palm_trunk", (0.40, 0.27, 0.15), 0.90)
LEAF_MAT = material("palm_leaf", (0.13, 0.46, 0.25), 0.78)
COCO_MAT = material("coconut", (0.25, 0.16, 0.09), 0.90)
UMBRELLA_MAT = textured_material("umbrella", UMBRELLA_TEX, roughness=0.72)
POLE_MAT = material("umbrella_pole", (0.55, 0.44, 0.30), 0.85)
ROCK_MAT = material("soft_rock", (0.34, 0.33, 0.31), 0.88)
STAR_MAT = material("starfish", (0.82, 0.34, 0.16), 0.80)
SHELL_MAT = material("seashell", (0.90, 0.80, 0.66), 0.70)


def mesh_object(name, verts, faces, mat, smooth=True, uv_by_vertex=None):
    mesh = bpy.data.meshes.new(name + "_mesh")
    mesh.from_pydata(verts, [], faces)
    mesh.update()
    ob = bpy.data.objects.new(name, mesh)
    scene.collection.objects.link(ob)
    ob.data.materials.append(mat)
    if smooth:
        for poly in mesh.polygons:
            poly.use_smooth = True
    if uv_by_vertex is not None:
        layer = mesh.uv_layers.new(name="UVMap")
        for poly in mesh.polygons:
            for li in poly.loop_indices:
                vi = mesh.loops[li].vertex_index
                layer.data[li].uv = uv_by_vertex[vi]
    return ob


def box_object(name, center, size, mat, rot_z=0.0, rot_x=0.0):
    bpy.ops.mesh.primitive_cube_add(size=1.0, location=center)
    ob = bpy.context.object
    ob.name = name
    ob.scale = size
    ob.rotation_euler = (rot_x, 0, rot_z)
    ob.data.materials.append(mat)
    return ob


def shore_y(x):
    """Curved shoreline: sea occupies y > shore_y(x) (Blender +Y)."""
    return (1.15
            + 0.22 * math.sin(x * 0.95 + 0.5)
            + 0.10 * math.cos(x * 1.9 - 0.7)
            + 0.05 * math.sin(x * 3.4 + 1.2))


def smoothstep(a, b, x):
    t = min(max((x - a) / (b - a), 0.0), 1.0)
    return t * t * (3.0 - 2.0 * t)


def sand_height(x, y):
    """Gentle dunes, flat around the chair/character, sloping under the water at shore."""
    d = shore_y(x) - y   # >0 inland, <0 seaward
    if d >= 0.0:
        base = SEA_LEVEL + 0.012 * min(d / 0.85, 1.0)
    else:
        base = SEA_LEVEL + 0.055 * d
    # Dune undulations fade out near the chair so the frame sits level on sand,
    # and also fade at the waterline so inland sand never dips below sea level.
    flat = smoothstep(0.28, 0.85, math.hypot(x - CHAIR[0], y - CHAIR[1]))
    shore_flat = smoothstep(0.0, 0.45, d)
    dunes = (0.014 * math.sin(x * 1.25 + 0.4) * math.cos(y * 0.95)
             + 0.007 * math.sin(x * 2.6 - y * 1.7)
             + 0.003 * math.sin(x * 5.2 + y * 3.1)) * flat * shore_flat
    # Subtle fine sand ripples in geometry (additional to the texture)
    ripples = 0.0006 * math.sin(y * 160.0 + math.sin(x * 2.2) * 1.4) * flat * shore_flat
    return base + dunes + ripples


# ---------------------------------------------------------------- sand terrain
N_GRID = 110
sverts, sfaces, suvs = [], [], []
for iy in range(N_GRID + 1):
    y = -EXTENT + 2.0 * EXTENT * iy / N_GRID
    for ix in range(N_GRID + 1):
        x = -EXTENT + 2.0 * EXTENT * ix / N_GRID
        sverts.append((x, y, sand_height(x, y)))
        suvs.append(((x + EXTENT) / (2.0 * EXTENT), (y + EXTENT) / (2.0 * EXTENT)))
for iy in range(N_GRID):
    for ix in range(N_GRID):
        a = iy * (N_GRID + 1) + ix
        sfaces.append((a, a + 1, a + N_GRID + 2, a + N_GRID + 1))
mesh_object("weather_beach", sverts, sfaces, SAND_MAT, uv_by_vertex=suvs)

# ---------------------------------------------------------------- sea plane
SEANX, SEANY = 64, 48
vverts, vfaces, vuvs = [], [], []
for iy in range(SEANY + 1):
    ty = iy / SEANY
    for ix in range(SEANX + 1):
        x = -EXTENT + 2.0 * EXTENT * ix / SEANX
        # Sea starts just seaward of the curved shoreline; inland dunes can never
        # be punctured by scattered water patches.
        y0 = shore_y(x) - 0.10
        y = y0 + (SEA_FAR - y0) * ty
        # Calm water right at the shoreline so the sand/sea intersection is clean
        calm = smoothstep(0.0, 0.35, y - shore_y(x))
        wave = calm * (0.0022 * math.sin(x * 6.0 + y * 2.0)
                       + 0.0014 * math.cos(y * 9.0 - x * 3.0))
        vverts.append((x, y, SEA_LEVEL + wave))
        vuvs.append(((x + EXTENT) / (2.0 * EXTENT), y / SEA_FAR))
for iy in range(SEANY):
    for ix in range(SEANX):
        a = iy * (SEANX + 1) + ix
        vfaces.append((a, a + 1, a + SEANX + 2, a + SEANX + 1))
mesh_object("weather_sea", vverts, vfaces, SEA_MAT, uv_by_vertex=vuvs)

# ---------------------------------------------------------------- shoreline foam ribbon
FOAM_SEG = 160
fverts, ffaces = [], []
for i in range(FOAM_SEG + 1):
    x = -EXTENT + 2.0 * EXTENT * i / FOAM_SEG
    sy = shore_y(x)
    wobble = 0.012 * math.sin(x * 2.3 + 0.7)
    for off in (-0.022, 0.026):
        yy = sy + wobble + off
        fverts.append((x, yy, SEA_LEVEL + 0.0035))
for i in range(FOAM_SEG):
    a = i * 2
    ffaces.append((a, a + 2, a + 3, a + 1))
mesh_object("weather_foam", fverts, ffaces, FOAM_MAT, smooth=False)

# ---------------------------------------------------------------- reclining wooden beach lounger
CX, CY = CHAIR
cz = sand_height(CX, CY)
HALF_W = 0.058
SLOPE = CHAIR_SLOPE


def chair_surface_z(y):
    """Inclined lounging surface: low at the foot end, raised at the headrest."""
    return cz + CHAIR_SURFACE_Z + (y - CY) * math.tan(SLOPE)


# Two long side rails following the 20° incline
for side in (-1, 1):
    box_object("weather_chair_rail_%d" % side,
               (CX + side * HALF_W, CY, chair_surface_z(CY) - 0.007),
               (0.012, 0.30, 0.014), WOOD_MAT, rot_x=SLOPE)
# Four legs: short at the foot end, tall at the head end
for side in (-1, 1):
    for end, yoff in (("foot", -0.115), ("head", 0.115)):
        x = CX + side * (HALF_W + 0.004)
        y = CY + yoff
        leg_top = chair_surface_z(y) - 0.007
        leg_h = max(0.012, leg_top - sand_height(x, y))
        box_object("weather_chair_leg_%d_%s" % (side, end),
                   (x, y, sand_height(x, y) + leg_h * 0.5),
                   (0.011, 0.011, leg_h), WOOD_MAT)
# Crossbars / slats under the fabric
for yoff in (-0.115, 0.0, 0.115):
    box_object("weather_chair_cross_%+.2f" % yoff,
               (CX, CY + yoff, chair_surface_z(CY + yoff) - 0.006),
               (HALF_W * 2, 0.010, 0.008), WOOD_MAT, rot_x=SLOPE)
# Headboard and foot bar, both perpendicular to the inclined rails
box_object("weather_chair_headboard",
           (CX, CY + 0.148, chair_surface_z(CY + 0.148) + 0.017),
           (HALF_W * 2 + 0.012, 0.012, 0.038), WOOD_MAT, rot_x=SLOPE)
box_object("weather_chair_footbar",
           (CX, CY - 0.148, chair_surface_z(CY - 0.148) + 0.008),
           (HALF_W * 2 + 0.012, 0.012, 0.022), WOOD_MAT, rot_x=SLOPE)
# Side armrests + posts: unmistakably a lounging chair, not a flat bed
for side in (-1, 1):
    ax = CX + side * (HALF_W + 0.010)
    box_object("weather_chair_arm_%d" % side,
               (ax, CY + 0.02, chair_surface_z(CY + 0.02) + 0.026),
               (0.014, 0.16, 0.010), WOOD_MAT, rot_x=SLOPE)
    for end, yoff in (("foot", -0.055), ("head", 0.095)):
        y = CY + yoff
        box_object("weather_chair_armpost_%d_%s" % (side, end),
                   (ax, y, chair_surface_z(y) + 0.0095),
                   (0.009, 0.009, 0.033), WOOD_MAT)
# Striped fabric sling on the inclined surface
sv, sf, suv = [], [], []
for iy, yy in enumerate((-0.138, 0.138)):
    for ix, xx in enumerate((-0.050, 0.050)):
        sv.append((CX + xx, CY + yy, chair_surface_z(CY + yy)))
        suv.append((float(ix), float(iy)))
sf.append((0, 1, 3, 2))
mesh_object("weather_chair_sling", sv, sf, FABRIC_MAT, smooth=False, uv_by_vertex=suv)
# Cream pillow at the raised head end
box_object("weather_chair_pillow",
           (CX, CY + 0.105, chair_surface_z(CY + 0.105) + 0.008),
           (0.088, 0.044, 0.014), PILLOW_MAT, rot_x=SLOPE)

# Folded beach towel beside the lounger
box_object("weather_towel",
           (CX - 0.20, CY + 0.05, sand_height(CX - 0.20, CY + 0.05) + 0.003),
           (0.085, 0.125, 0.004), TOWEL_MAT, rot_z=0.18)

# ---------------------------------------------------------------- beach umbrella
UX, UY = CX + 0.30, CY + 0.16
UZ = sand_height(UX, UY)
bpy.ops.mesh.primitive_cylinder_add(vertices=12, radius=0.004, depth=0.34,
                                    location=(UX, UY, UZ + 0.17))
pole = bpy.context.object
pole.name = "weather_umbrella_pole"
pole.rotation_euler = (0.06, -0.05, 0)
pole.data.materials.append(POLE_MAT)

UMB_SEG = 12
uv, uf, uuv = [(UX + 0.02, UY - 0.01, UZ + 0.34)], [], [(0.5, 0.5)]
for si in range(UMB_SEG):
    a = 2 * math.pi * si / UMB_SEG
    uv.append((UX + 0.02 + 0.15 * math.cos(a),
               UY - 0.01 + 0.15 * math.sin(a),
               UZ + 0.34 - 0.030))
    uuv.append((0.5 + 0.5 * math.cos(a), 0.5 + 0.5 * math.sin(a)))
for si in range(UMB_SEG):
    uf.append((0, 1 + si, 1 + (si + 1) % UMB_SEG))
mesh_object("weather_umbrella", uv, uf, UMBRELLA_MAT, smooth=False, uv_by_vertex=uuv)

# ---------------------------------------------------------------- palm trees
def palm_tree(index, base, height, seed):
    rnd = random.Random(seed)
    segs, rings = 18, 8
    tv, tf = [], []
    base_z = sand_height(base[0], base[1]) - 0.005
    for s in range(segs + 1):
        t = s / segs
        cx = base[0] + 0.09 * t * t
        cy = base[1] + 0.035 * t * t
        cz = base_z + height * t
        rad = 0.018 * (1.0 - 0.45 * t)
        for k in range(rings):
            a = 2 * math.pi * k / rings
            tv.append((cx + rad * math.cos(a), cy + rad * math.sin(a), cz))
    for s in range(segs):
        for k in range(rings):
            kn = (k + 1) % rings
            a = s * rings + k
            tf.append((a, s * rings + kn, (s + 1) * rings + kn, (s + 1) * rings + k))
    mesh_object("weather_palm_trunk_%d" % index, tv, tf, TRUNK_MAT)

    top = Vector((base[0] + 0.09, base[1] + 0.035, base_z + height))
    for leaf_i in range(9):
        ang = leaf_i * (2 * math.pi / 9) + rnd.uniform(-0.14, 0.14)
        dx, dy = math.cos(ang), math.sin(ang)
        px, py = -dy, dx
        length = rnd.uniform(0.20, 0.27)
        nseg = 12
        lv, lf = [], []
        for s in range(nseg + 1):
            t = s / nseg
            cx = top.x + dx * length * t
            cy = top.y + dy * length * t
            cz = top.z + 0.04 * math.sin(math.pi * t) - 0.11 * t * t
            w = 0.040 * math.sin(math.pi * t) * (1.0 - 0.3 * t)
            lv.append((cx + px * w, cy + py * w, cz + 0.005))
            lv.append((cx, cy, cz))
            lv.append((cx - px * w, cy - py * w, cz + 0.005))
        for s in range(nseg):
            k = s * 3
            lf.append((k, k + 3, k + 4, k + 1))
            lf.append((k + 1, k + 4, k + 5, k + 2))
        mesh_object("weather_palm_leaf_%d_%d" % (index, leaf_i), lv, lf, LEAF_MAT)

    for c in range(3):
        ang = c * 2 * math.pi / 3
        bpy.ops.mesh.primitive_uv_sphere_add(segments=12, ring_count=8, radius=0.014,
                                             location=(top.x + math.cos(ang) * 0.016,
                                                       top.y + math.sin(ang) * 0.016,
                                                       top.z - 0.016))
        nut = bpy.context.object
        nut.name = "weather_coconut_%d_%d" % (index, c)
        nut.data.materials.append(COCO_MAT)


palm_tree(0, (-1.35, 0.35), 0.76, 11)
palm_tree(1, (1.35, -0.65), 0.66, 29)
palm_tree(2, (-0.75, -1.45), 0.72, 47)

# ---------------------------------------------------------------- small natural props
for i, (rx, ry, s) in enumerate([(-0.75, 0.45, 0.034), (0.95, 0.55, 0.028),
                                  (-0.35, -0.85, 0.030), (1.15, -0.25, 0.025)]):
    bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=2, radius=1.0,
                                          location=(rx, ry, sand_height(rx, ry) + s * 0.3))
    rock = bpy.context.object
    rock.name = "weather_rock_%d" % i
    rock.scale = (s, s * random.uniform(0.7, 1.0), s * random.uniform(0.45, 0.7))
    rock.rotation_euler = (random.uniform(-0.2, 0.2), random.uniform(-0.2, 0.2),
                           random.uniform(0, math.pi))
    rock.data.materials.append(ROCK_MAT)
    for p in rock.data.polygons:
        p.use_smooth = True

# Starfish near the towel
SX, SY = CX - 0.34, CY - 0.12
SZ = sand_height(SX, SY) + 0.004
stv = [(SX, SY, SZ)]
for i in range(10):
    ang = i * math.pi / 5
    r = 0.022 if i % 2 == 0 else 0.010
    px, py = SX + r * math.cos(ang), SY + r * math.sin(ang)
    stv.append((px, py, sand_height(px, py) + 0.004))
stf = [(0, 1 + i, 1 + (i + 1) % 10) for i in range(10)]
mesh_object("weather_starfish", stv, stf, STAR_MAT, smooth=False)

# Seashells
for i, (sx, sy, rot) in enumerate([(CX - 0.18, CY + 0.28, 0.4), (CX + 0.15, CY - 0.26, -0.7)]):
    bpy.ops.mesh.primitive_uv_sphere_add(segments=12, ring_count=6, radius=0.010,
                                         location=(sx, sy, sand_height(sx, sy) + 0.003))
    sh = bpy.context.object
    sh.name = "weather_shell_%d" % i
    sh.scale = (1.0, 0.75, 0.45)
    sh.rotation_euler = (0, 0, rot)
    sh.data.materials.append(SHELL_MAT)
    for p in sh.data.polygons:
        p.use_smooth = True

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

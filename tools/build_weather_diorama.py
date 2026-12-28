"""Build a full-scale, immersive beach environment + sun lounger in Blender and export USDZ.

The character is 0.24 m tall in AR; this beach is ~6.4 m across so the user can
be surrounded by sand and sea (置身其中) while the character walks at full scale
onto a wooden sun lounger and reclines on it naturally.

Coordinate convention: Blender Z-up metres; USD export converts to Y-up so
Blender (x, y, z) -> USD world (x, z, -y).  The character's lying segment
(frames 619-676 of yinyue_animated.usdz) has a flat lower body along Blender
+Y (feet at -Y) and an upper torso raised ~45° onto the backrest.  A folding
teak deck chair with a flat seat and 44° raised backrest is centred at
CHAIR = (0.36, -0.42) (front-right ~0.55 m from the character's feet, so she
visibly walks to the chair instead of it sliding under her), no extra pitch is
applied by CharacterController.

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
CHAIR = (0.36, -0.42)
# Folding teak deck chair: flat seat + 44° raised backrest, matching the
# character's baked reclined pose (flat legs, raised upper torso).  Character
# height is 0.24 m, so a ~0.30 m lounger and 0.34 m umbrella keep human scale.
CHAIR_BACK_ANGLE = math.radians(44.0)
CHAIR_SEAT_Z = 0.054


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
WOOD_MAT = material("chair_frame", (0.91, 0.89, 0.83), 0.62)
FABRIC_MAT = textured_material("chair_fabric", FABRIC_TEX, roughness=0.90)
PILLOW_MAT = material("pillow_cream", (0.96, 0.90, 0.78), 0.92)
BRASS_MAT = material("chair_brass", (0.76, 0.60, 0.30), 0.45, 0.15)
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


def cushion_object(name, center, size, mat, rot_x=0.0, bevel=0.004):
    """Flat rounded-rectangle cushion (beveled box)."""
    bpy.ops.mesh.primitive_cube_add(size=1.0, location=center)
    ob = bpy.context.object
    ob.name = name
    ob.scale = size
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)
    mod = ob.modifiers.new("bevel", "BEVEL")
    mod.width = bevel
    mod.segments = 3
    bpy.ops.object.modifier_apply(modifier=mod.name)
    ob.rotation_euler = (rot_x, 0, 0)
    ob.data.materials.append(mat)
    for poly in ob.data.polygons:
        poly.use_smooth = True
    return ob


def rod_object(name, p0, p1, radius, mat, vertices=12):
    """Rounded wooden rod between two 3D points (cross dowels / pins)."""
    a, b = Vector(p0), Vector(p1)
    d = b - a
    bpy.ops.mesh.primitive_cylinder_add(vertices=vertices, radius=radius,
                                        depth=d.length, location=(a + b) * 0.5)
    ob = bpy.context.object
    ob.name = name
    ob.rotation_euler = d.to_track_quat("Z", "Y").to_euler()
    ob.data.materials.append(mat)
    return ob


def rounded_rect_profile(width, thickness, seg=4):
    """2D rounded-rectangle outline (u along X, v along path normal), CCW."""
    hw, ht = width * 0.5, thickness * 0.5
    r = min(hw, ht) * 0.72
    corners = [
        ( hw - r,  ht - r, 0.0),
        (-hw + r,  ht - r, math.pi * 0.5),
        (-hw + r, -ht + r, math.pi),
        ( hw - r, -ht + r, math.pi * 1.5),
    ]
    pts = []
    for cx, cy, a0 in corners:
        for k in range(seg + 1):
            a = a0 + math.pi * 0.5 * k / seg
            pts.append((cx + r * math.cos(a), cy + r * math.sin(a)))
    return pts


def sweep_object(name, path, width, thickness, mat, taper=0.45):
    """Sweep a rounded-rectangle wooden section along a 3D path in the YZ plane.

    Used for flat ergonomic armrests, curved armrest elbows and slatted folding
    legs, replacing the plain cylindrical rods.  Ends taper smoothly into a
    rounded nose so every joint reads as a finished piece of furniture.
    """
    pts = [Vector(p) for p in path]
    n = len(pts)
    tangents = []
    for i in range(n):
        if i == 0:
            d = pts[1] - pts[0]
        elif i == n - 1:
            d = pts[-1] - pts[-2]
        else:
            d = pts[i + 1] - pts[i - 1]
        if d.length < 1e-8:
            d = Vector((0, 1, 0))
        tangents.append(d.normalized())
    # In-plane normal: +Z for a path travelling toward +Y.
    normals = [Vector((0.0, -t.z, t.y)) for t in tangents]

    verts, faces = [], []
    for i, p in enumerate(pts):
        s = 1.0
        if taper > 0:
            e = min(i, n - 1 - i)
            if e == 0:
                s = 1.0 - taper
            elif e == 1:
                s = 1.0 - taper * 0.42
        profile = rounded_rect_profile(width * s, thickness * s)
        m = len(profile)
        for u, v in profile:
            verts.append((p.x + u,
                          p.y + normals[i].y * v,
                          p.z + normals[i].z * v))
    m = len(rounded_rect_profile(1.0, 1.0))
    for i in range(n - 1):
        for j in range(m):
            j2 = (j + 1) % m
            faces.append((i * m + j, i * m + j2, (i + 1) * m + j2, (i + 1) * m + j))
    # Fan caps keep the swept solid watertight.
    c0 = len(verts); verts.append(tuple(pts[0]))
    c1 = len(verts); verts.append(tuple(pts[-1]))
    for j in range(m):
        j2 = (j + 1) % m
        faces.append((c0, j2, j))
        faces.append((c1, (n - 1) * m + j, (n - 1) * m + j2))
    return mesh_object(name, verts, faces, mat, smooth=True)


def bezier_path(p0, p1, p2, p3, steps=10):
    """Smooth cubic Bezier samples for curved armrest elbows."""
    a, b, c, d = Vector(p0), Vector(p1), Vector(p2), Vector(p3)
    out = []
    for i in range(steps):
        t = i / (steps - 1)
        u = 1.0 - t
        out.append(tuple(u**3 * a + 3 * u*u*t * b + 3 * u*t*t * c + t**3 * d))
    return out


def bowed_path(p0, p1, bow=0.003, steps=7):
    """Gently bowed beam between two points, giving legs a streamlined silhouette."""
    a, b = Vector(p0), Vector(p1)
    d = b - a
    n = Vector((0.0, -d.z, d.y)).normalized()
    return [tuple(a.lerp(b, i / (steps - 1)) + n * (bow * 4 * u * (1 - u)))
            for i, u in enumerate(i / (steps - 1) for i in range(steps))]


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

# ------------------------------------------- classic folding Riviera deck chair
# A real beach lounger silhouette: flat seat + distinctly raised 44° backrest,
# X-crossed folding legs, rounded wooden rails, curved armrests, striped canvas
# sling and a soft head cushion.  The character's reclined lie pose (frames
# 619-676 with upper_bend=55) lies along the flat seat with the torso raised on
# the backrest, so no extra pivot pitch is needed in CharacterController.
CX, CY = CHAIR
cz = sand_height(CX, CY)
# Explicit world landmark exported as a USD Xform so RealityKit reads the real
# chair centre instead of guessing a hardcoded offset from the beach container.
anchor = bpy.data.objects.new("weather_chair_anchor", None)
anchor.location = (CX, CY, cz)
bpy.context.collection.objects.link(anchor)
HALF_W = 0.060
SEAT_Z = cz + CHAIR_SEAT_Z
Y_FOOT = CY - 0.142
Y_HINGE = CY + 0.032
BACK_ANGLE = CHAIR_BACK_ANGLE
BACK_LEN = 0.128
CA, SA = math.cos(BACK_ANGLE), math.sin(BACK_ANGLE)
TOP_Y = Y_HINGE + BACK_LEN * CA
TOP_Z = SEAT_Z + BACK_LEN * SA
RAIL_Z = SEAT_Z - 0.006


def back_point(s, lift=0.0):
    """Point at arc distance s up the backrest; lift is along the front normal."""
    return (CX, Y_HINGE + s * CA - lift * SA, SEAT_Z + s * SA + lift * CA)


# Side seat rails + raised backrest rails: flat-oval teak beams, not round rods
for side in (-1, 1):
    x = CX + side * HALF_W
    sweep_object("weather_chair_seatrail_%d" % side,
                 bowed_path((x, Y_FOOT, RAIL_Z), (x, Y_HINGE, RAIL_Z), bow=0.0015),
                 0.011, 0.007, WOOD_MAT, taper=0.2)
    sweep_object("weather_chair_backrail_%d" % side,
                 bowed_path((x, Y_HINGE, RAIL_Z),
                            (x, TOP_Y, TOP_Z - 0.006), bow=0.0015),
                 0.011, 0.007, WOOD_MAT, taper=0.2)

# Folding X-frame legs on each side, plus a rear prop strut for the backrest
for side in (-1, 1):
    x = CX + side * (HALF_W + 0.004)
    gf = sand_height(x, Y_FOOT + 0.022) + 0.004
    gr = sand_height(x, Y_HINGE + 0.118) + 0.004
    # Diagonal A: foot-end ground -> seat hinge
    a0, a1 = (x, Y_FOOT + 0.022, gf), (x, Y_HINGE + 0.006, RAIL_Z)
    # Diagonal B: rear ground -> front seat corner (crosses A into an X)
    b0, b1 = (x, Y_HINGE + 0.118, gr), (x, Y_FOOT + 0.032, RAIL_Z)
    sweep_object("weather_chair_xleg_a_%d" % side,
                 bowed_path(a0, a1, bow=0.003), 0.011, 0.007, WOOD_MAT, taper=0.3)
    sweep_object("weather_chair_xleg_b_%d" % side,
                 bowed_path(b0, b1, bow=-0.003), 0.011, 0.007, WOOD_MAT, taper=0.3)
    # Rear prop strut supporting the raised backrest
    _, py, pz = back_point(0.072, -0.007)
    sweep_object("weather_chair_prop_%d" % side,
                 bowed_path((x, Y_HINGE + 0.118, gr), (x, py, pz), bow=0.002),
                 0.009, 0.006, WOOD_MAT, taper=0.3)
    # Brass pivot pin at the X crossing (solve intersection in the YZ plane)
    ay, az = a0[1], a0[2]; dy_a, dz_a = a1[1] - ay, a1[2] - az
    by, bz = b0[1], b0[2]; dy_b, dz_b = b1[1] - by, b1[2] - bz
    det = dy_a * (-dz_b) - (-dy_b) * dz_a
    ta = ((by - ay) * (-dz_b) - (-dy_b) * (bz - az)) / det
    iy, iz = ay + dy_a * ta, az + dz_a * ta
    bpy.ops.mesh.primitive_uv_sphere_add(segments=10, ring_count=6, radius=0.0042,
                                         location=(x, iy, iz))
    pin = bpy.context.object
    pin.name = "weather_chair_pin_%d" % side
    pin.data.materials.append(BRASS_MAT)

# Cross dowels under the canvas (foot, mid-seat, hinge, backrest top)
rod_object("weather_chair_dowel_foot",
           (CX - HALF_W, Y_FOOT + 0.006, RAIL_Z),
           (CX + HALF_W, Y_FOOT + 0.006, RAIL_Z), 0.004, WOOD_MAT)
rod_object("weather_chair_dowel_mid",
           (CX - HALF_W, CY - 0.055, RAIL_Z),
           (CX + HALF_W, CY - 0.055, RAIL_Z), 0.0038, WOOD_MAT)
rod_object("weather_chair_dowel_hinge",
           (CX - HALF_W, Y_HINGE, RAIL_Z),
           (CX + HALF_W, Y_HINGE, RAIL_Z), 0.0045, WOOD_MAT)
rod_object("weather_chair_dowel_top",
           (CX - HALF_W, TOP_Y, TOP_Z - 0.006),
           (CX + HALF_W, TOP_Y, TOP_Z - 0.006), 0.004, WOOD_MAT)

# Ergonomic flat armrests: a single continuous sweeping wood rail from the
# rounded front nose, level over the seat, curving smoothly through a Bezier
# elbow into the 44° backrest slope — no angular cylinder joint.  Slender
# bowed flat-oval posts carry the armrest down to the seat and backrest rails.
ARM_H = 0.040
for side in (-1, 1):
    ax = CX + side * (HALF_W + 0.011)
    arm_path = [
        (ax, CY - 0.108, SEAT_Z + ARM_H - 0.002),
        (ax, CY - 0.092, SEAT_Z + ARM_H),
        (ax, CY - 0.058, SEAT_Z + ARM_H + 0.001),
        (ax, CY - 0.022, SEAT_Z + ARM_H + 0.001),
        (ax, Y_HINGE - 0.012, SEAT_Z + ARM_H),
    ]
    arm_path += bezier_path(
        (ax, Y_HINGE - 0.012, SEAT_Z + ARM_H),
        (ax, Y_HINGE, SEAT_Z + ARM_H),
        (ax, Y_HINGE + 0.002, SEAT_Z + ARM_H + 0.016),
        (ax, *back_point(0.052, ARM_H)[1:]),
        steps=10,
    )[1:]
    arm_path += [(ax, *back_point(s, ARM_H)[1:]) for s in (0.076, 0.098)]
    sweep_object("weather_chair_arm_%d" % side, arm_path,
                 0.014, 0.0075, WOOD_MAT, taper=0.42)

    # Streamlined supports (flat-oval, gently bowed) instead of round cylinders
    for tag, y in (("front", CY - 0.088), ("hinge", Y_HINGE - 0.012)):
        sweep_object("weather_chair_armpost_%d_%s" % (side, tag),
                     bowed_path((ax, y, RAIL_Z - 0.003),
                                (ax, y, SEAT_Z + ARM_H - 0.003), bow=0.0025),
                     0.010, 0.006, WOOD_MAT, taper=0.25)
    _, by_, bz_ = back_point(0.080, -0.004)
    _, ty_, tz_ = back_point(0.080, ARM_H - 0.004)
    sweep_object("weather_chair_armpost_%d_back" % side,
                 bowed_path((ax, by_, bz_), (ax, ty_, tz_), bow=0.002),
                 0.010, 0.006, WOOD_MAT, taper=0.25)

# Continuous striped canvas sling bent at the seat/backrest hinge
sv, sf, suv = [], [], []
SW = 0.051
seat_len = Y_HINGE - Y_FOOT
total_len = seat_len + BACK_LEN
for ix, xx in enumerate((-SW, SW)):
    sv.append((CX + xx, Y_FOOT, SEAT_Z))
    suv.append((float(ix), 0.0))
for ix, xx in enumerate((-SW, SW)):
    sv.append((CX + xx, Y_HINGE, SEAT_Z))
    suv.append((float(ix), seat_len / total_len))
for ix, xx in enumerate((-SW, SW)):
    sv.append((CX + xx, TOP_Y, TOP_Z))
    suv.append((float(ix), 1.0))
sf.append((0, 1, 3, 2))
sf.append((2, 3, 5, 4))
mesh_object("weather_chair_sling", sv, sf, FABRIC_MAT, smooth=False, uv_by_vertex=suv)

# Flat rounded-rectangle head cushion on the backrest
_, py, pz = back_point(0.058, 0.007)
cushion_object("weather_chair_pillow", (CX, py, pz),
               (0.088, 0.036, 0.012), PILLOW_MAT, rot_x=BACK_ANGLE, bevel=0.004)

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

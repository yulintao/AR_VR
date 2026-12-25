"""Build a polished low-poly tropical island diorama in Blender and export as USDZ.

视觉重做（相对旧版）：
- 海面用顶点色做「浅滩青绿 → 深海湛蓝」平滑渐变，叠加清晰的行波起伏；
- 沙滩改成有坡度的圆丘 + 湿沙/干沙渐变，去掉旧版过曝发白；
- 岸线泡沫改用起伏不规则的浪花环 + 两道离岸浪纹，不再是呆板圆环；
- 棕榈树做弯曲锥度树干（树皮环纹）、9 片带中脉的垂坠羽叶与椰果；
- 增加海星、贝壳与一把小遮阳伞，提升微缩场景的层次与辨识度；
- 保留 weather_sea / weather_beach 等命名，兼容 WeatherSceneController 动画与天气切换。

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

random.seed(20261224)
bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
scene.unit_settings.system = "METRIC"
scene.unit_settings.scale_length = 1.0

# 岛/沙滩中心相对海圆心的偏移（小岛略偏一侧，留出更宽的深海面）
ISLE = (-0.014, 0.010)


def material(name, color, roughness=0.7, metallic=0.0, vertex_color=False):
    """Principled BSDF；vertex_color=True 时把顶点色接到 Base Color（USD 导出为 displayColor）。"""
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    bsdf = m.node_tree.nodes.get("Principled BSDF")
    bsdf.inputs["Base Color"].default_value = (color[0], color[1], color[2], 1.0)
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic
    if vertex_color:
        attr = m.node_tree.nodes.new("ShaderNodeAttribute")
        attr.attribute_name = "displayColor"
        m.node_tree.links.new(attr.outputs["Color"], bsdf.inputs["Base Color"])
    return m


def textured_material(name, image_path, scale, roughness=0.95, metallic=0.0,
                      tint=(1.0, 1.0, 1.0), vertex_color=False):
    """贴图材质（可选乘顶点色，仅用于 Blender 预览）。

    RealityKit 的 USDZ 加载器不解析 UsdPrimvarReader(displayColor) 材质图，
    会把它渲染成深灰/黑色；因此凡是需要在 iOS 上看到的渐变（海水深浅、
    湿沙/干沙、遮阳伞条纹），全部由 tools/gen_weather_textures.py 烘进
    sRGB UV 贴图，经 UsdUVTexture 采样。
    """
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    nt = m.node_tree
    bsdf = nt.nodes.get("Principled BSDF")
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic

    tex = nt.nodes.new("ShaderNodeTexImage")
    tex.image = bpy.data.images.load(str(image_path), check_existing=True)
    tex.interpolation = "Smart"
    tex.extension = "REPEAT"
    mapping = nt.nodes.new("ShaderNodeMapping")
    mapping.inputs["Scale"].default_value = (scale, scale, scale)
    coord = nt.nodes.new("ShaderNodeTexCoord")
    nt.links.new(coord.outputs["UV"], mapping.inputs["Vector"])
    nt.links.new(mapping.outputs["Vector"], tex.inputs["Vector"])

    tint_node = nt.nodes.new("ShaderNodeMixRGB")
    tint_node.blend_type = "MULTIPLY"
    tint_node.inputs["Fac"].default_value = 1.0
    tint_node.inputs["Color1"].default_value = (tint[0], tint[1], tint[2], 1.0)
    nt.links.new(tex.outputs["Color"], tint_node.inputs["Color2"])

    if vertex_color:
        attr = nt.nodes.new("ShaderNodeAttribute")
        attr.attribute_name = "displayColor"
        mix = nt.nodes.new("ShaderNodeMixRGB")
        mix.blend_type = "MULTIPLY"
        mix.inputs["Fac"].default_value = 1.0
        nt.links.new(tint_node.outputs["Color"], mix.inputs["Color1"])
        nt.links.new(attr.outputs["Color"], mix.inputs["Color2"])
        nt.links.new(mix.outputs["Color"], bsdf.inputs["Base Color"])
    else:
        nt.links.new(tint_node.outputs["Color"], bsdf.inputs["Base Color"])
    return m


WTEX = ROOT / "assets" / "weather"
SEA_TEX = WTEX / "sea.png"
SAND_BEACH_TEX = WTEX / "sand_beach.png"
UMBRELLA_TEX = WTEX / "umbrella.png"


# 线性空间配色刻意压深，避免 AR 强光下过曝发白；所有渐变都烘进 UV 贴图。
SEA_MAT = textured_material("sea_water", SEA_TEX, scale=1.0,
                            roughness=0.16, metallic=0.10)
FOAM_MAT = material("sea_foam", (0.72, 0.88, 0.90), 0.55)
SAND_MAT = textured_material("warm_sand", SAND_BEACH_TEX, scale=1.0, roughness=0.95)
GRASS_MAT = material("island_grass", (0.12, 0.28, 0.14), 0.94)
ROCK_MAT = material("soft_rock", (0.24, 0.23, 0.22), 0.88)
TRUNK_MAT = material("palm_trunk", (0.40, 0.27, 0.15), 0.90)
LEAF_MAT = material("palm_leaf", (0.13, 0.46, 0.25), 0.78)
COCO_MAT = material("coconut", (0.25, 0.16, 0.09), 0.90)
STAR_MAT = material("starfish", (0.78, 0.32, 0.16), 0.80)
SHELL_MAT = material("seashell", (0.88, 0.76, 0.62), 0.70)
UMBRELLA_MAT = textured_material("umbrella", UMBRELLA_TEX, scale=1.0, roughness=0.72)
POLE_MAT = material("umbrella_pole", (0.55, 0.44, 0.30), 0.85)


def mesh_object(name, verts, faces, mat, colors=None, smooth=True):
    mesh = bpy.data.meshes.new(name + "_mesh")
    mesh.from_pydata(verts, [], faces)
    mesh.update()
    ob = bpy.data.objects.new(name, mesh)
    scene.collection.objects.link(ob)
    ob.data.materials.append(mat)
    if smooth:
        for poly in mesh.polygons:
            poly.use_smooth = True
    if colors is not None:
        ca = mesh.color_attributes.new(name="displayColor", type="FLOAT_COLOR", domain="CORNER")
        for poly in mesh.polygons:
            for li in poly.loop_indices:
                vi = mesh.loops[li].vertex_index
                ca.data[li].color = colors[vi]
    return ob


def lerp_color(a, b, t):
    t = min(max(t, 0.0), 1.0)
    return tuple(a[i] + (b[i] - a[i]) * t for i in range(3)) + (1.0,)


def set_uv(ob, uv_by_vertex):
    """按顶点写 UV 通道（USD 导出为 primvars:st）。"""
    mesh = ob.data
    layer = mesh.uv_layers.new(name="UVMap")
    for poly in mesh.polygons:
        for li in poly.loop_indices:
            vi = mesh.loops[li].vertex_index
            layer.data[li].uv = uv_by_vertex[vi]
    return layer


# ---------------------------------------------------------------- sea: radial shallow→deep gradient + waves
SEA_RINGS = 22
SEA_SEG = 80
SEA_RADIUS = 0.085
verts = [(0.0, 0.0, 0.0032)]
colors = []
SHALLOW = (0.07, 0.55, 0.58)
DEEP = (0.015, 0.17, 0.45)
CREST = (0.12, 0.68, 0.70)

# 水深梯度：浅滩青绿只占岸外很窄一条，之后迅速压成湛蓝。
# 之前 0.047→0.117 的跨度太长，整片浅滩铺满海面，看起来像「沙滩漂在泻湖上」，
# 而不是「沙岸伸进海里」。现在 0.048→0.075 就压到深蓝。
SHORE_D = 0.048
DEEP_D = 0.075


def wave_z(x, y, rad):
    falloff = 1.0 - (rad / SEA_RADIUS) ** 3
    w1 = 0.0015 * math.sin(x * 62.0 + y * 16.0)
    w2 = 0.0009 * math.cos(y * 78.0 - x * 14.0)
    w3 = 0.0006 * math.sin((x + y) * 105.0)
    return 0.0032 + falloff * (w1 + w2 + w3), (w1 + w2 + w3)


z0, _ = wave_z(0.0, 0.0, 0.0)
verts[0] = (0.0, 0.0, z0)
d0 = math.hypot(-ISLE[0], -ISLE[1])
colors.append(lerp_color(SHALLOW, DEEP, (d0 - SHORE_D) / (DEEP_D - SHORE_D)))
for ri in range(1, SEA_RINGS + 1):
    rad = SEA_RADIUS * ri / SEA_RINGS
    for si in range(SEA_SEG):
        ang = 2 * math.pi * si / SEA_SEG
        x = rad * math.cos(ang)
        y = rad * math.sin(ang)
        z, wave = wave_z(x, y, rad)
        verts.append((x, y, z))
        # 离岛越近越浅（青绿），越远越深（湛蓝）；浪峰提亮一档
        d = math.hypot(x - ISLE[0], y - ISLE[1])
        t = (d - SHORE_D) / (DEEP_D - SHORE_D)
        col = lerp_color(SHALLOW, DEEP, t)
        crest_t = min(max(wave / 0.0022, -0.5), 1.0)
        if crest_t > 0:
            col = lerp_color(col, CREST, crest_t * 0.45)
        colors.append(col)
faces = []
for si in range(SEA_SEG):
    faces.append((0, 1 + si, 1 + (si + 1) % SEA_SEG))
for ri in range(2, SEA_RINGS + 1):
    prev = 1 + (ri - 2) * SEA_SEG
    cur = 1 + (ri - 1) * SEA_SEG
    for si in range(SEA_SEG):
        sj = (si + 1) % SEA_SEG
        faces.append((prev + si, cur + si, cur + sj, prev + sj))
sea = mesh_object("weather_sea", verts, faces, SEA_MAT, colors=colors)
# 平面 UV 与 sea.png 一一对应：浅滩青绿→深海湛蓝真实出现在 RealityKit 里。
set_uv(sea, [(0.5 + v[0] / (2.0 * SEA_RADIUS),
              0.5 + v[1] / (2.0 * SEA_RADIUS)) for v in verts])

# ---------------------------------------------------------------- beach: domed disc with wet/dry sand gradient
# 沙滩要「有沙的感觉」：平缓沙丘 + 贴图风纹 + 潮线湿沙渐变 + 沙丘起伏，
# 而不是一块发白的圆盘。BEACH_R 是干沙外缘半径，潮线在 BEACH_R*0.82 附近。
BEACH_R = 0.056
# 沙滩 UV 映射半径（留出潮线外水下裙边，与 gen_weather_textures.py 一致）
BEACH_MAP_R = BEACH_R * 1.12
# 沙滩一直铺到海面之下（最外圈 r ≈ BEACH_R*1.05），沙面「滑进水里」，
# 不是在岸边断成一圈土墙。
BEACH_RINGS = 26
BEACH_SEG = 96
WET_SAND = (0.44, 0.41, 0.37)
DRY_SAND = (0.74, 0.71, 0.65)

# 水线半径：沙面在这个半径处正好等于海面高度，水就从这里开始盖住沙。
# 海面基准高度 0.0032（wave_z 的常量项），叠加行波起伏 ±0.003。
# 0.054 是实测的交点半径（沙面 z == 0.0032），泡沫环和湿沙都按它对齐。
SHORE_R = 0.054
SEA_LEVEL = 0.0032


def beach_height(rad, ang):
    """沙丘剖面：中心高、向外缓降，叠加低频起伏让沙面不平整。

    剖面是 S 形的：从沙丘顶缓降到潮线（r≈SHORE_R，沙面≈海面高度），
    再顺着湿润的浅滩滑到水面之下，形成「干沙 → 湿沙 → 水线 → 浅滩」
    的自然过渡，而不是一圈垂直的土墙。
    """
    t = max(rad / BEACH_R, 0.0)
    tx = min(t, 1.0)
    # 平缓的沙丘顶：中心 ~0.0074，到干沙外缘降到 ~0.0036
    h = 0.0022 + 0.0052 * (1.0 - tx ** 2) ** 0.75
    # 潮线附近轻微凹槽，湿沙边缘才不会被拉成一条硬棱
    h -= 0.00030 * math.exp(-((t - 0.82) / 0.10) ** 2)
    # 大尺度沙丘起伏 + 细碎沙纹起伏（外缘逐渐收敛，避免把水下裙边顶起来）
    envelope = max(0.0, 1.0 - t * t)
    h += 0.00055 * math.sin(ang * 2.0 + 1.1) * (1.0 - t * 0.25) * envelope ** 0.25
    h += 0.00022 * math.sin(rad * 320.0 + ang * 3.0) * (0.35 + 0.65 * min(t, 1.0))
    # 越过水线之后是没入水下的浅滩：继续往下沉，让沙面真正消失在海水里
    if rad > SHORE_R:
        s = min((rad - SHORE_R) / 0.010, 1.0)
        h -= 0.0026 * s * s
    # 边缘略微起伏：有的地方多伸出去一点，像被潮水冲出来的沙舌
    h += 0.00035 * math.sin(ang * 4.0 + 0.7) * max(0.0, 1.0 - abs(t - 0.95) / 0.25) * (0.3 + 0.7 * (t > 0.6))
    return h


def beach_edge(ang):
    """海岸线半径：轻微不规则，避免机械圆盘。"""
    return (1.0 + 0.055 * math.sin(ang * 3.0 + 0.6)
            + 0.032 * math.cos(ang * 5.0 + 1.3)
            + 0.018 * math.sin(ang * 8.0))


bverts = [(ISLE[0], ISLE[1], beach_height(0.0, 0.0))]
bcolors = [DRY_SAND + (1.0,)]
buvs = [(0.5, 0.5)]
for ri in range(1, BEACH_RINGS + 1):
    t = ri / BEACH_RINGS
    for si in range(BEACH_SEG):
        ang = 2 * math.pi * si / BEACH_SEG
        rad = BEACH_R * t * beach_edge(ang)
        x = ISLE[0] + rad * math.cos(ang)
        y = ISLE[1] + rad * math.sin(ang)
        bverts.append((x, y, beach_height(rad, ang)))
        # 湿沙（靠海）→ 干沙（靠岛心）：水线在 SHORE_R，
        # 越靠近水线越湿，水下部分被海水染成深青灰。
        rel = rad / BEACH_R
        wet = 1.0 - min(max((rel - 0.55) / 0.28, 0.0), 1.0)
        col = lerp_color(DRY_SAND, WET_SAND, wet)
        if rad > SHORE_R:
            col = lerp_color(col, (0.22, 0.30, 0.30),
                             min((rad - SHORE_R) / 0.006, 1.0) * 0.75)
        bcolors.append(col)
        # 平面 UV 与 sand_beach.png 对齐：风纹 + 湿沙/干沙渐变都不会被拉伸成放射状
        buvs.append((0.5 + (x - ISLE[0]) / (2.0 * BEACH_MAP_R),
                     0.5 + (y - ISLE[1]) / (2.0 * BEACH_MAP_R)))
bfaces = []
for si in range(BEACH_SEG):
    bfaces.append((0, 1 + si, 1 + (si + 1) % BEACH_SEG))
for ri in range(2, BEACH_RINGS + 1):
    prev = 1 + (ri - 2) * BEACH_SEG
    cur = 1 + (ri - 1) * BEACH_SEG
    for si in range(BEACH_SEG):
        sj = (si + 1) % BEACH_SEG
        bfaces.append((prev + si, cur + si, cur + sj, prev + sj))
beach = mesh_object("weather_beach", bverts, bfaces, SAND_MAT, colors=bcolors)
set_uv(beach, buvs)

# ---------------------------------------------------------------- shoreline foam: wavy scalloped ring
# 泡沫环必须贴着「真正的水线」走：水线在 SHORE_R（沙面高度 == 海面高度处），
# 而不是沙滩几何外缘。之前泡沫按 beach_edge 排布，落在干沙上，
# 看上去像沙滩漂在泻湖里。现在内缘退到水线内侧一点，正好压在湿沙上。
FOAM_SEG = 200
foam_verts = []
foam_faces = []
for si in range(FOAM_SEG):
    ang = 2 * math.pi * si / FOAM_SEG
    # 水线本身随海岸线形状轻微起伏
    edge = SHORE_R * (1.0 + 0.035 * math.sin(ang * 3.0 + 0.6)
                      + 0.020 * math.cos(ang * 5.0 + 1.3))
    # 低频（2~3 次）起伏的潮位波动：泡沫线有时涌上沙、有时退开一点
    tide = 0.0011 * math.sin(ang * 2.0 + 0.9) + 0.0006 * math.cos(ang * 3.0 + 2.1)
    inner = edge - 0.0013 + tide
    # 泡沫宽度平滑变化（同样低频），保持一整圈连续的白色浪线
    width = 0.0016 + 0.0009 * (0.5 + 0.5 * math.sin(ang * 2.0 + 1.7))
    for r in (inner, inner + width):
        foam_verts.append((ISLE[0] + r * math.cos(ang),
                           ISLE[1] + r * math.sin(ang), SEA_LEVEL + 0.0004))
for si in range(FOAM_SEG):
    sj = (si + 1) % FOAM_SEG
    a, b = si * 2, sj * 2
    foam_faces.append((a, b, b + 1, a + 1))
mesh_object("weather_foam", foam_verts, foam_faces, FOAM_MAT)

# 两道离岸浪花弧，增加海面层次（弧线也沿不规则海岸线偏移，避免与沙滩脱节）
for arc_i, (r_off, a0, span) in enumerate([(0.016, 0.7, 1.6), (0.028, 3.6, 1.3)]):
    av, af = [], []
    seg = 40
    for si in range(seg + 1):
        ang = a0 + span * si / seg
        taper = math.sin(math.pi * si / seg)
        w = 0.0014 * taper + 0.0004
        base_r = SHORE_R * beach_edge(ang) + r_off
        for r in (base_r - w, base_r + w):
            av.append((ISLE[0] + r * math.cos(ang),
                       ISLE[1] + r * math.sin(ang), SEA_LEVEL + 0.0011))
    for si in range(seg):
        a = si * 2
        af.append((a, a + 2, a + 3, a + 1))
    mesh_object("weather_wave_arc_%d" % arc_i, av, af, FOAM_MAT)

# ---------------------------------------------------------------- soft organic grass patch on island top
# 草地贴在沙丘顶上：采样沙面高度 + 微小偏移，避免草地悬空或陷进沙里。
def sand_z(dx, dy):
    """给定相对岛心的偏移，返回该处沙面高度（与 beach_height 一致）。"""
    rad = math.hypot(dx, dy)
    ang = math.atan2(dy, dx)
    return beach_height(rad, ang)


G_SEG = 48
GX, GY = ISLE[0] + 0.002, ISLE[1] + 0.001
gverts = [(GX, GY, sand_z(GX - ISLE[0], GY - ISLE[1]) + 0.0004)]
gfaces = []
for si in range(G_SEG):
    a = 2 * math.pi * si / G_SEG
    r = 0.0095 * (1.0 + 0.14 * math.sin(a * 4 + 0.5) + 0.08 * math.cos(a * 7))
    gx = GX + r * math.cos(a)
    gy = GY + r * math.sin(a)
    gverts.append((gx, gy, sand_z(gx - ISLE[0], gy - ISLE[1]) + 0.0004))
for si in range(G_SEG):
    gfaces.append((0, 1 + si, 1 + (si + 1) % G_SEG))
mesh_object("weather_grass", gverts, gfaces, GRASS_MAT)

# ---------------------------------------------------------------- rocks (weathered, clustered near shore)
for i in range(8):
    ang = math.radians(195 + i * 22 + random.uniform(-7, 7))
    rad = random.uniform(0.038, 0.048)
    x = ISLE[0] + math.cos(ang) * rad
    y = ISLE[1] + math.sin(ang) * rad
    bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=2, radius=1.0,
                                          location=(x, y, sand_z(x - ISLE[0], y - ISLE[1]) - 0.0012))
    rock = bpy.context.object
    rock.name = "weather_rock_%d" % i
    s = random.uniform(0.0032, 0.0058)
    rock.scale = (s, s * random.uniform(0.7, 1.0), s * random.uniform(0.55, 0.8))
    rock.rotation_euler = (random.uniform(-0.2, 0.2), random.uniform(-0.2, 0.2),
                           random.uniform(0, math.pi))
    rock.data.materials.append(ROCK_MAT)
    for p in rock.data.polygons:
        p.use_smooth = True

# ---------------------------------------------------------------- palm trees (tapered curved trunk + feathered fronds)
def palm_tree(index, base, height, seed):
    rnd = random.Random(seed)
    segs = 18
    trunk_verts, trunk_faces, trunk_cols = [], [], []
    BARK_A = (0.36, 0.24, 0.13)
    BARK_B = (0.24, 0.15, 0.08)
    rings = 8
    # 树干从真实沙面高度起立，根部不会悬空或半截陷进沙里。
    base_z = sand_z(base[0] - ISLE[0], base[1] - ISLE[1]) - 0.0004
    for s in range(segs + 1):
        t = s / segs
        cx = base[0] + 0.010 * t * t
        cy = base[1] + 0.004 * t * t
        cz = base_z + height * t
        rad = 0.0022 * (1.0 - 0.45 * t)
        col = BARK_A if (int(t * rings * 2) % 2 == 0) else BARK_B
        for k in range(rings):
            a = 2 * math.pi * k / rings
            trunk_verts.append((cx + rad * math.cos(a), cy + rad * math.sin(a), cz))
            trunk_cols.append(col + (1.0,))
    for s in range(segs):
        for k in range(rings):
            kn = (k + 1) % rings
            a = s * rings + k
            b = s * rings + kn
            c = (s + 1) * rings + kn
            d = (s + 1) * rings + k
            trunk_faces.append((a, b, c, d))
    mesh_object("weather_palm_trunk_%d" % index, trunk_verts, trunk_faces,
                TRUNK_MAT, colors=trunk_cols)

    top = Vector((base[0] + 0.010, base[1] + 0.004, base_z + height))
    LEAF_BASE = (0.06, 0.26, 0.11)
    LEAF_TIP = (0.13, 0.48, 0.18)
    for leaf_i in range(9):
        ang = leaf_i * (2 * math.pi / 9) + rnd.uniform(-0.14, 0.14)
        dx, dy = math.cos(ang), math.sin(ang)
        px, py = -dy, dx
        length = rnd.uniform(0.019, 0.025)
        nseg = 12
        lv, lf, lc = [], [], []
        for s in range(nseg + 1):
            t = s / nseg
            cx = top.x + dx * length * t
            cy = top.y + dy * length * t
            cz = top.z + 0.0045 * math.sin(math.pi * t) - 0.012 * t * t
            w = 0.0048 * math.sin(math.pi * t) * (1.0 - 0.3 * t)
            # 羽叶带中脉：左右边缘各自抬高一点，形成 V 形叶面
            lv.append((cx + px * w, cy + py * w, cz + 0.0006))
            lv.append((cx, cy, cz))
            lv.append((cx - px * w, cy - py * w, cz + 0.0006))
            col = lerp_color(LEAF_BASE, LEAF_TIP, t)
            lc.extend([col, col, col])
        for s in range(nseg):
            k = s * 3
            lf.append((k, k + 3, k + 4, k + 1))
            lf.append((k + 1, k + 4, k + 5, k + 2))
        mesh_object("weather_palm_leaf_%d_%d" % (index, leaf_i), lv, lf,
                    LEAF_MAT, colors=lc)

    for c in range(3):
        ang = c * 2 * math.pi / 3
        bpy.ops.mesh.primitive_uv_sphere_add(segments=12, ring_count=8, radius=0.0020,
                                             location=(top.x + math.cos(ang) * 0.0018,
                                                       top.y + math.sin(ang) * 0.0018,
                                                       top.z - 0.0018))
        nut = bpy.context.object
        nut.name = "weather_coconut_%d_%d" % (index, c)
        nut.data.materials.append(COCO_MAT)


palm_tree(0, (ISLE[0] - 0.011, ISLE[1] - 0.004), 0.032, 11)
palm_tree(1, (ISLE[0] + 0.008, ISLE[1] + 0.009), 0.025, 29)

# ---------------------------------------------------------------- starfish on sand
STAR_ARMS = 5
STAR_X, STAR_Y = ISLE[0] + 0.014, ISLE[1] - 0.010
STAR_Z = sand_z(STAR_X - ISLE[0], STAR_Y - ISLE[1]) + 0.0004
sverts = [(STAR_X, STAR_Y, STAR_Z)]
scolors = [(0.85, 0.36, 0.18, 1.0)]
for i in range(STAR_ARMS * 2):
    ang = i * math.pi / STAR_ARMS
    r = 0.0042 if i % 2 == 0 else 0.0018
    px = STAR_X + r * math.cos(ang)
    py = STAR_Y + r * math.sin(ang)
    sverts.append((px, py, sand_z(px - ISLE[0], py - ISLE[1]) + 0.0004))
    scolors.append((0.85, 0.36, 0.18, 1.0))
sfaces = [(0, 1 + i, 1 + (i + 1) % (STAR_ARMS * 2)) for i in range(STAR_ARMS * 2)]
mesh_object("weather_starfish", sverts, sfaces, STAR_MAT, colors=scolors, smooth=False)

# ---------------------------------------------------------------- seashells
for i, (sx, sy, rot) in enumerate([(ISLE[0] - 0.016, ISLE[1] + 0.011, 0.4),
                                    (ISLE[0] + 0.018, ISLE[1] - 0.008, -0.7)]):
    bpy.ops.mesh.primitive_uv_sphere_add(segments=12, ring_count=6, radius=0.0022,
                                         location=(sx, sy, sand_z(sx - ISLE[0], sy - ISLE[1]) + 0.0006))
    sh = bpy.context.object
    sh.name = "weather_shell_%d" % i
    sh.scale = (1.0, 0.75, 0.45)
    sh.rotation_euler = (0, 0, rot)
    sh.data.materials.append(SHELL_MAT)
    for p in sh.data.polygons:
        p.use_smooth = True

# ---------------------------------------------------------------- small striped beach umbrella
UX, UY = ISLE[0] + 0.026, ISLE[1] - 0.014
UZ = sand_z(UX - ISLE[0], UY - ISLE[1])
bpy.ops.mesh.primitive_cylinder_add(vertices=10, radius=0.0005, depth=0.017,
                                    location=(UX, UY, UZ + 0.0085))
pole = bpy.context.object
pole.name = "weather_umbrella_pole"
pole.data.materials.append(POLE_MAT)
UMB_SEG = 12
uv, uf, uc = [(UX, UY, UZ + 0.0170)], [], [(0.95, 0.34, 0.28, 1.0)]
RED = (0.85, 0.26, 0.22)
CREAM = (0.94, 0.88, 0.76)
for si in range(UMB_SEG):
    a = 2 * math.pi * si / UMB_SEG
    uv.append((UX + 0.011 * math.cos(a), UY + 0.011 * math.sin(a), UZ + 0.0172))
    uc.append((RED if si % 2 == 0 else CREAM) + (1.0,))
for si in range(UMB_SEG):
    uf.append((0, 1 + si, 1 + (si + 1) % UMB_SEG))
umbrella = mesh_object("weather_umbrella", uv, uf, UMBRELLA_MAT, colors=uc, smooth=False)
# 红白相间的伞面条纹由 umbrella.png 按角度扇区提供，RealityKit 可正常渲染。
set_uv(umbrella,
       [(0.5, 0.5)] + [(0.5 + 0.5 * math.cos(2 * math.pi * si / UMB_SEG),
                        0.5 + 0.5 * math.sin(2 * math.pi * si / UMB_SEG))
                       for si in range(UMB_SEG)])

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

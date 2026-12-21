"""Shorten the stiff long hair ribbon in the Anastasia USDZ.

The back view of the current asset shows a long flat green ribbon hanging from
the hair knot down to mid-calf with a blunt cut end. It belongs to the 髪饰
(hair ornament) material, not the skirt ornaments. This tool shortens only
that specific geometry:

  * faces are selected by their rest-pose geographic region;
  * only vertices used exclusively by those faces are moved, so neighbouring
    ribbons / clothing that share vertices are untouched;
  * vertices are pulled toward the hair-knot attachment point.

The 573-frame animation, skinning, blendshapes and textures are preserved.
The original USDZ is never overwritten; write to a separate output path.
"""
import sys
import tempfile
import zipfile
from pathlib import Path

from pxr import Usd, UsdGeom, UsdShade, Vt

MAIN = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
OUT = Path(r"C:/Users/yulintao/WorkBuddy AI/2026-12-19-20-29-55/frames/yinyue_tamed_ribbon.usdz")

MAT = "髮饰"   # hair ornament: the bow plus two long flat ribbon tails
# Rest-pose region of the stiff ribbon tails (everything below the bow).
# Coordinates are in the model's original Z-up local space (see open_chest_usdz.py).
REGIONS = (
    lambda x, y, z: z < 17.2 and y > 0.9,
)
# The two tails attach on opposite sides of the hair knot; collapsing each tail
# toward its own attachment avoids dragging one ribbon across the other.
PIVOT_LEFT = (-0.45, 1.10, 19.30)
PIVOT_RIGHT = (0.45, 1.10, 19.30)
SCALE = 0.0                    # 1.0 = unchanged, 0.0 = collapsed into the bow


def set_scale(value):
    global SCALE
    SCALE = value


def face_center(points, fvi, start, count):
    x = y = z = 0.0
    for k in range(start, start + count):
        p = points[fvi[k]]
        x += p[0]
        y += p[1]
        z += p[2]
    return x / count, y / count, z / count


def process(stage, label):
    meshp = next(p for p in stage.Traverse() if p.IsA(UsdGeom.Mesh))
    mesh = UsdGeom.Mesh(meshp)
    points = list(mesh.GetPointsAttr().Get())
    fvc = mesh.GetFaceVertexCountsAttr().Get()
    fvi = mesh.GetFaceVertexIndicesAttr().Get()

    subset = next(
        (s for s in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp))
         if s.GetPath().name == MAT),
        None,
    )
    if subset is None:
        raise RuntimeError(f"missing material subset {MAT}")
    selected = {int(i) for i in subset.GetIndicesAttr().Get()}

    # face centers
    centers = []
    pos = 0
    for count in fvc:
        centers.append(face_center(points, fvi, pos, count))
        pos += count

    # selected faces whose centroid falls in the hair-ribbon regions
    ribbon_faces = {
        fi for fi in selected
        if any(region(*centers[fi]) for region in REGIONS)
    }
    print(label, "selected faces", len(ribbon_faces), "of", len(selected))

    # vertices used by the selected faces
    ribbon_vertices = set()
    pos = 0
    for fi, count in enumerate(fvc):
        if fi in ribbon_faces:
            ribbon_vertices.update(int(v) for v in fvi[pos:pos + count])
        pos += count

    # only move vertices that no other face uses, otherwise a shared edge would
    # deform the neighbouring green ribbons we want to keep.
    vertex_faces = {}
    pos = 0
    for fi, count in enumerate(fvc):
        for v in fvi[pos:pos + count]:
            vertex_faces.setdefault(int(v), []).append(fi)
        pos += count

    exclusive = {
        v for v in ribbon_vertices
        if all(fi in ribbon_faces for fi in vertex_faces.get(v, []))
    }
    print(label, "exclusive vertices", len(exclusive), "of", len(ribbon_vertices))

    moved = 0
    for v in exclusive:
        p = points[v]
        pivot = PIVOT_LEFT if p[0] < 0 else PIVOT_RIGHT
        points[v] = (
            pivot[0] + (p[0] - pivot[0]) * SCALE,
            pivot[1] + (p[1] - pivot[1]) * SCALE,
            pivot[2] + (p[2] - pivot[2]) * SCALE,
        )
        moved += 1
    mesh.GetPointsAttr().Set(Vt.Vec3fArray(points))
    print(label, "moved", moved)


def main():
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    if argv:
        global OUT
        OUT = Path(argv[0])
    if len(argv) > 1:
        set_scale(float(argv[1]))

    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        with zipfile.ZipFile(MAIN) as z:
            names = z.namelist()
            usdname = next(n for n in names if n.lower().endswith((".usdc", ".usda", ".usd")))
            z.extract(usdname, td)
            textures = {n: z.read(n) for n in names
                        if n.lower().endswith((".png", ".exr", ".jpg", ".jpeg"))}
        usd = td / usdname
        stage = Usd.Stage.Open(str(usd))
        process(stage, "RIBBON")
        stage.GetRootLayer().Save()

        usdc = td / "anastasia.usdc"
        stage.GetRootLayer().Export(str(usdc))
        del stage

        if OUT.exists():
            OUT.unlink()
        with zipfile.ZipFile(OUT, "w", compression=zipfile.ZIP_STORED) as zout:
            zout.write(usdc, "anastasia.usdc")
            for name, data in textures.items():
                zout.writestr(name, data)

    print("OUTPUT", OUT, OUT.stat().st_size)


if __name__ == "__main__":
    main()

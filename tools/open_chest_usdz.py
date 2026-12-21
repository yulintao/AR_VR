"""Expose the skin on the chest/collar by reassigning the white bib faces to the skin material.

The necklace (体饰2/体饰3) and all other geometry/animation/textures are untouched.
Works directly on the USDZ mesh subsets, so the 573-frame combined animation,
skinning, blendshapes and textures are preserved exactly.
"""
import tempfile
import zipfile
from pathlib import Path
from pxr import Usd, UsdGeom, UsdShade, Vt

MAIN = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
WALK = Path(r"C:/Users/yulintao/WorkBuddy AI/2026-12-19-20-29-55/frames/walk-fbx-retarget.usda")
OUT = Path(r"C:/Users/yulintao/WorkBuddy AI/2026-12-19-20-29-55/frames/yinyue_open_chest.usdz")

# Chest/collar region in the model's local (Z-up) space.
Z0, Z1 = 16.4, 19.55
XMAX = 1.65
YFRONT = 0.0
SRC_MATS = ("体", "体s", "肌")   # white bib + gray chest skin
DST_MAT = "肌2"                  # peach skin tone


def face_center(points, fvi, start, count):
    x = y = z = 0.0
    for k in range(start, start + count):
        p = points[fvi[k]]
        x += p[0]; y += p[1]; z += p[2]
    return (x / count, y / count, z / count)


def region(cx, cy, cz):
    return (Z0 <= cz <= Z1) and (abs(cx) <= XMAX) and (cy <= YFRONT)


def process(stage, label):
    meshp = next(p for p in stage.Traverse() if p.IsA(UsdGeom.Mesh))
    mesh = UsdGeom.Mesh(meshp)
    points = mesh.GetPointsAttr().Get()
    fvc = mesh.GetFaceVertexCountsAttr().Get()
    fvi = mesh.GetFaceVertexIndicesAttr().Get()

    subsets = {}
    for sub in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp)):
        binding = UsdShade.MaterialBindingAPI(sub).ComputeBoundMaterial()
        mat = str(binding[0].GetPath()).split("/")[-1] if binding and binding[0] else sub.GetPath().name
        subsets[mat] = sub
    print(label, "subsets", sorted(subsets.keys()))

    # Precompute centroids once.
    centers = []
    pos = 0
    for count in fvc:
        centers.append(face_center(points, fvi, pos, count))
        pos += count

    moved = {}
    for name in SRC_MATS:
        if name not in subsets:
            print(label, "MISSING SRC", name)
            continue
        sub = subsets[name]
        keep = []
        take = []
        for fi in sub.GetIndicesAttr().Get():
            fi = int(fi)
            if region(*centers[fi]):
                take.append(fi)
            else:
                keep.append(fi)
        sub.GetIndicesAttr().Set(Vt.IntArray(keep))
        moved[name] = take
        print(label, name, "moved", len(take), "kept", len(keep))

    if DST_MAT not in subsets:
        raise RuntimeError(f"missing destination material {DST_MAT}")
    dst = subsets[DST_MAT]
    existing = [int(i) for i in dst.GetIndicesAttr().Get()]
    added = 0
    for name in SRC_MATS:
        for fi in moved.get(name, []):
            if fi not in set(existing):
                existing.append(fi)
                added += 1
    existing.sort()
    dst.GetIndicesAttr().Set(Vt.IntArray(existing))
    print(label, DST_MAT, "now", len(existing), "added", added)


def main():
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
        process(stage, "MAIN")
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

    check = Usd.Stage.Open(str(OUT))
    meshp = next(p for p in check.Traverse() if p.IsA(UsdGeom.Mesh))
    for sub in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp)):
        if sub.GetPath().name in SRC_MATS + (DST_MAT,):
            print("VERIFY", sub.GetPath().name, len(sub.GetIndicesAttr().Get()))
    anims = [p for p in check.Traverse() if p.IsA(UsdSkel.Animation)] if False else []
    print("OUTPUT", OUT, OUT.stat().st_size)


if __name__ == "__main__":
    main()

"""Make the entrance/idle frames show a gentle smile with smiling eyes.

Works directly on the installed USDZ SkelAnimation blend-shape weights.
Frames 1-83 are the walk/idle segment; dance frames 84-573 are untouched.
"""
import os
import tempfile
import zipfile
from pathlib import Path

from pxr import Usd, UsdSkel

USDZ = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
IDLE_FRAMES = 83
VALUES = {
    "まばたき": 0.0,      # eyes open on entry
    "にこり": 0.45,       # eye-corner lift
    "笑い": 0.35,         # soft smiling eyes + mouth
    "口角上げ": 0.25,     # gentle mouth-corner lift
}


def main():
    stage = Usd.Stage.Open(str(USDZ))
    anim = next(p for p in stage.Traverse() if p.IsA(UsdSkel.Animation))
    shapes = [str(x) for x in (anim.GetAttribute("blendShapes").Get() or [])]
    weights = anim.GetAttribute("blendShapeWeights")
    times = sorted(weights.GetTimeSamples())
    print("SHAPES", len(shapes), "TIMES", len(times))

    indices = {}
    for name, value in VALUES.items():
        if name not in shapes:
            print("MISSING", name)
            continue
        indices[shapes.index(name)] = value
    print("INDICES", indices)

    for t in times[:IDLE_FRAMES]:
        row = list(weights.Get(t))
        for idx, value in indices.items():
            row[idx] = value
        weights.Set(row, t)

    first = weights.Get(times[0])
    print("FRAME1", {name: first[shapes.index(name)] for name in VALUES})
    print("FRAME84", "にこり", weights.Get(times[IDLE_FRAMES])[shapes.index("にこり")])

    # 临时文件必须和目标在同一盘符，否则 Windows 上 os.replace 会跨卷失败。
    with tempfile.TemporaryDirectory(dir=str(USDZ.parent)) as td:
        td = Path(td)
        usdc = td / "anastasia.usdc"
        stage.GetRootLayer().Export(str(usdc))
        del stage
        with zipfile.ZipFile(USDZ) as zin:
            textures = {n: zin.read(n) for n in zin.namelist()
                        if n.lower().endswith((".png", ".exr", ".jpg", ".jpeg"))}
        out = td / "yinyue_animated.usdz"
        with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_STORED) as zout:
            zout.write(usdc, "anastasia.usdc")
            for name, data in textures.items():
                zout.writestr(name, data)
        os.replace(out, USDZ)

    check = Usd.Stage.Open(str(USDZ))
    a = next(p for p in check.Traverse() if p.IsA(UsdSkel.Animation))
    w = a.GetAttribute("blendShapeWeights")
    print("INSTALLED", USDZ.stat().st_size, "samples", len(w.GetTimeSamples()))


if __name__ == "__main__":
    main()

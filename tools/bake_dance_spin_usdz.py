"""在 IRIS OUT 舞蹈段（帧 84-573）烘焙一次完整的 360° 转身。

做法：只给根骨骼 `全ての親`（索引 0）在 SPIN_START..SPIN_END 帧叠加一个
绕 USD 竖直轴 (0,1,0) 的平滑 0°→360° 旋转，起止角速度为 0（smoothstep），
使角色跳到副歌时自然旋转一圈后回到原朝向。其余骨骼、其余帧、材质、
贴图、裙摆抑制与挥手段全部保持不变。

根骨骼在整条时间轴上的原始旋转是恒定的 90° X（MMD→USD 坐标转换），
因此每次都从帧 1 的原始旋转重算，完全幂等，可反复调整窗口/时长。

用法：
  python tools/bake_dance_spin_usdz.py [start_frame] [end_frame]
  python tools/bake_dance_spin_usdz.py --check
"""
from __future__ import annotations

import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

from pxr import Gf, Usd, UsdGeom, UsdShade, UsdSkel, Vt

MAIN = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
DEFAULT_START = 260     # 约舞蹈开始 5.9s
DEFAULT_END = 320       # 2.0s 转完一圈（30fps）


def qmat(q):
    m = Gf.Matrix4d(1.0)
    m.SetRotate(Gf.Rotation(Gf.Quatd(q.real, *q.imaginary)))
    return m


def delta(axis, deg):
    m = Gf.Matrix4d(1.0)
    m.SetRotate(Gf.Rotation(Gf.Vec3d(*axis), deg))
    return m


def mat_to_quatf(m):
    q = m.ExtractRotation().GetQuat()
    return Gf.Quatf(float(q.real), float(q.imaginary[0]),
                    float(q.imaginary[1]), float(q.imaginary[2]))


def smoothstep(x: float) -> float:
    x = min(max(x, 0.0), 1.0)
    return x * x * (3.0 - 2.0 * x)


def integrity(usdz: Path):
    with zipfile.ZipFile(usdz) as z:
        names = z.namelist()
        assert names[0] == "anastasia.usdc"
        assert all(i.compress_type == zipfile.ZIP_STORED for i in z.infolist())
    with tempfile.TemporaryDirectory() as td:
        with zipfile.ZipFile(usdz) as z:
            z.extract("anastasia.usdc", td)
        st = Usd.Stage.Open(str(Path(td) / "anastasia.usdc"))
        ap = next(p for p in st.Traverse() if p.IsA(UsdSkel.Animation))
        ra = ap.GetAttribute("rotations")
        ts = ra.GetTimeSamples()
        assert len(ts) == 618 and int(ts[0]) == 1 and int(ts[-1]) == 618
        meshp = next(p for p in st.Traverse() if p.IsA(UsdGeom.Mesh))
        subs = {}
        for s in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp)):
            b = UsdShade.MaterialBindingAPI(s).ComputeBoundMaterial()
            mat = str(b[0].GetPath()).split("/")[-1] if b and b[0] else s.GetPath().name
            subs[mat] = len(s.GetIndicesAttr().Get())
        print("entries", len(names), "first", names[0], "frames", len(ts),
              "faces", len(meshp.GetAttribute("faceVertexCounts").Get()),
              "subsets", len(subs), "黑丝袜", subs.get("黑丝袜"), "目", subs.get("目"))


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    start = int(args[0]) if len(args) > 0 else DEFAULT_START
    end = int(args[1]) if len(args) > 1 else DEFAULT_END
    if "--check" in sys.argv:
        integrity(MAIN)
        return
    assert 84 < start < end < 573, "spin must lie within dance frames 84-573"

    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        with zipfile.ZipFile(MAIN) as z:
            names = z.namelist()
            z.extractall(td)
        stage = Usd.Stage.Open(str(td / "anastasia.usdc"))
        anim = next(p for p in stage.Traverse() if p.IsA(UsdSkel.Animation))
        ra = anim.GetAttribute("rotations")
        base_root = ra.Get(1)[0]
        n = len(ra.Get(1))
        for f in range(start, end + 1):
            t = (f - start) / (end - start)
            angle = 360.0 * smoothstep(t)
            q = list(ra.Get(f))
            q[0] = mat_to_quatf(delta((0, 1, 0), angle) * qmat(base_root))
            # 与 base_root 保持同一半球（360° 与 0° 等价），避免某些引擎在
            # 320→321 帧对 -q / +q 做线性插值时经过零四元数。
            dot = (q[0].real * base_root.real
                   + sum(q[0].imaginary[k] * base_root.imaginary[k] for k in range(3)))
            if dot < 0:
                q[0] = Gf.Quatf(-q[0].real, -q[0].imaginary[0],
                                -q[0].imaginary[1], -q[0].imaginary[2])
            ra.Set(Vt.QuatfArray(q), f)
        stage.GetRootLayer().Save()

        out_tmp = td / "out.usdz"
        ordered = ["anastasia.usdc"] + [n for n in names if n != "anastasia.usdc"]
        with zipfile.ZipFile(out_tmp, "w", zipfile.ZIP_STORED) as z:
            for n in ordered:
                z.write(td / n, n)
        shutil.copyfile(out_tmp, MAIN)
    print("baked dance spin frames", start, "-", end, "->", MAIN, MAIN.stat().st_size)
    integrity(MAIN)


if __name__ == "__main__":
    main()

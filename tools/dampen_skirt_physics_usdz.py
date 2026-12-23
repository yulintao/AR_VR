"""抑制走路片段（帧 1-83）裙摆物理骨骼的摆幅，防止大腿/臀部穿出裙子。

根因：走路片段里腿部骨骼（足_L/R、ひざ_L/R）基本静止，裸露的大腿/臀部几何
（黑丝袜 subset）由腿骨驱动；而裙摆（裙1/裙2/裙2内/裙3）主要由 下半身 下的
q_* 物理骨骼（旋转 + 位移）驱动。原 VMD 烘焙的裙摆物理摆动过大（帧 40-50 相对
静止帧可达 ~38° 与 ~1cm 位移），侧后方裙片外翻露出臀部/大腿上部，转身时可见。
轻薄透肤黑丝袜比原先近黑丝袜更显肤色，使该穿模更明显。

做法：仅对帧 1-83 的 q_* 物理骨骼的旋转与位移做「朝静止帧（帧 1）收敛」的
线性插值，系数 FACTOR（0.18 保留轻微裙摆动态，同时完全遮盖臀部）；帧 84-618
（跳舞/挥手）、其余骨骼、材质/subset/贴图全部保持不变。

幂等：每次都从干净基线 commit 106e1a7 的 USDZ 读取帧 1-83 的原始 q_* 动画，
再从当前 USDZ 保留其余一切，因此可重复运行。

用法：
  python tools/dampen_skirt_physics_usdz.py [factor]
  python tools/dampen_skirt_physics_usdz.py 0.18 --check   # 只做完整性检查
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

import numpy as np
from pxr import Gf, Usd, UsdGeom, UsdShade, UsdSkel, Vt

REPO = Path(__file__).resolve().parents[1]
MAIN = REPO / "ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz"
BASE_COMMIT = "106e1a7"
BASE_REL = "ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz"
# Windows 上 git show 的二进制输出经 Python 管道会被文本转换破坏，故用 shell 重定向到文件再读。
BASE_USDC_FILE = Path(r"C:/Users/yulintao/AppData/Local/Temp/base_commit_anastasia.usdc")
WALK_LAST_FRAME = 83
DEFAULT_FACTOR = 0.18


def qarr(q):
    return np.array([q.real, q.imaginary[0], q.imaginary[1], q.imaginary[2]], dtype=np.float64)


def varr(v):
    return np.array([v[0], v[1], v[2]], dtype=np.float64)


def open_stage(usdc_bytes: bytes, td: Path, name: str):
    p = td / name
    p.write_bytes(usdc_bytes)
    stage = Usd.Stage.Open(str(p))
    ap = next(x for x in stage.Traverse() if x.IsA(UsdSkel.Animation))
    sk = next(UsdSkel.Skeleton(x) for x in stage.Traverse() if x.IsA(UsdSkel.Skeleton))
    return stage, ap, [str(n) for n in sk.GetJointsAttr().Get()]


def base_usdc() -> bytes:
    """取基线 commit 的原始 anastasia.usdc（保证幂等）。"""
    if not BASE_USDC_FILE.exists():
        raise RuntimeError(
            f"缺少基线文件 {BASE_USDC_FILE}；请先运行：\n"
            f'  git show {BASE_COMMIT}:{BASE_REL} > /tmp/base_commit.usdz\n'
            f"  再解压其中的 anastasia.usdc 到 {BASE_USDC_FILE}"
        )
    return BASE_USDC_FILE.read_bytes()


def integrity(usdz: Path):
    with zipfile.ZipFile(usdz) as z:
        names = z.namelist()
        assert names[0] == "anastasia.usdc", "anastasia.usdc must be first entry"
        assert all(i.compress_type == zipfile.ZIP_STORED for i in z.infolist()), "must be ZIP_STORED"
        usdc = z.read("anastasia.usdc")
    with tempfile.TemporaryDirectory() as td:
        stage, ap, jnames = open_stage(usdc, Path(td), "check.usdc")
        ra = ap.GetAttribute("rotations")
        times = ra.GetTimeSamples()
        assert len(jnames) == 828 and len(times) == 618
        assert int(times[0]) == 1 and int(times[-1]) == 618
        meshp = next(x for x in stage.Traverse() if x.IsA(UsdGeom.Mesh))
        subs = {}
        for s in UsdGeom.Subset.GetGeomSubsets(UsdGeom.Imageable(meshp)):
            b = UsdShade.MaterialBindingAPI(s).ComputeBoundMaterial()
            mat = str(b[0].GetPath()).split("/")[-1] if b and b[0] else s.GetPath().name
            subs[mat] = len(s.GetIndicesAttr().Get())
        print("entries", len(names), "first", names[0], "joints", len(jnames), "frames", len(times))
        print("faces", len(meshp.GetAttribute("faceVertexCounts").Get()), "subsets", len(subs),
              "黑丝袜", subs.get("黑丝袜"), "目", subs.get("目"))


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    factor = float(args[0]) if args else DEFAULT_FACTOR
    if "--check" in sys.argv:
        integrity(MAIN)
        return
    assert 0.0 <= factor <= 1.0, "factor must be in [0,1]"
    with zipfile.ZipFile(MAIN) as z:
        names = z.namelist()
        blobs = {n: z.read(n) for n in names}
    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        cur_stage, cur_ap, jnames = open_stage(blobs["anastasia.usdc"], td, "cur.usdc")
        base_stage, base_ap, base_jnames = open_stage(base_usdc(), td, "base.usdc")
        assert jnames == base_jnames, "joint order changed vs base commit"
        qidx = [i for i, n in enumerate(jnames) if "/q_" in n]
        print("q_ physics bones:", len(qidx), "factor:", factor)
        cur_ra, base_ra = cur_ap.GetAttribute("rotations"), base_ap.GetAttribute("rotations")
        cur_ta, base_ta = cur_ap.GetAttribute("translations"), base_ap.GetAttribute("translations")
        rest_r = {i: qarr(base_ra.Get(1)[i]) for i in qidx}
        rest_t = {i: varr(base_ta.Get(1)[i]) for i in qidx}
        for f in range(1, WALK_LAST_FRAME + 1):
            fq = [tuple(qarr(x)) for x in cur_ra.Get(f)]
            bq = base_ra.Get(f)
            for i in qidx:
                r, b = rest_r[i], qarr(bq[i])
                if np.dot(r, b) < 0:
                    b = -b
                v = r + factor * (b - r)
                v /= np.linalg.norm(v)
                fq[i] = tuple(v)
            cur_ra.Set(Vt.QuatfArray([Gf.Quatf(*x) for x in fq]), f)
            ft = [tuple(varr(x)) for x in cur_ta.Get(f)]
            bt = base_ta.Get(f)
            for i in qidx:
                ft[i] = tuple(rest_t[i] + factor * (varr(bt[i]) - rest_t[i]))
            cur_ta.Set(Vt.Vec3fArray([Gf.Vec3f(*x) for x in ft]), f)
        cur_stage.GetRootLayer().Save()
        blobs["anastasia.usdc"] = (td / "cur.usdc").read_bytes()
    with zipfile.ZipFile(MAIN, "w", zipfile.ZIP_STORED) as z:
        for n in names:
            z.writestr(n, blobs[n])
    print("written", MAIN, MAIN.stat().st_size)
    integrity(MAIN)


if __name__ == "__main__":
    main()

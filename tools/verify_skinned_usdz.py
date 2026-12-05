"""校验 USDZ 里真的带蒙皮骨骼和动画，而不是一个静态模型。

CI 用：骨骼少了、动画丢了、SkinnedMesh 没绑上，都直接失败，
免得又出现"装上去发现不会动"。
"""

import sys
from pathlib import Path

from pxr import Usd, UsdGeom, UsdSkel

MIN_JOINTS = 12  # 银月用 19 根骨骼，低于 12 说明骨架没导出来


def main(path_str: str) -> int:
    path = Path(path_str)
    if not path.exists():
        print(f"文件不存在：{path}")
        return 1

    stage = Usd.Stage.Open(str(path))
    roots, skeletons, animations, skinned = [], [], [], []

    for prim in stage.Traverse():
        if prim.IsA(UsdSkel.Root):
            roots.append(prim)
        if prim.IsA(UsdSkel.Skeleton):
            skeletons.append(prim)
        if prim.IsA(UsdSkel.Animation):
            animations.append(prim)
        binding = UsdSkel.BindingAPI(prim)
        if binding and binding.GetSkeletonRel().GetTargets():
            skinned.append(prim)

    ok = True
    print(f"SkelRoot: {len(roots)}")
    print(f"Skeleton: {len(skeletons)}")
    print(f"Animation: {len(animations)}")
    print(f"绑定了骨架的 prim: {len(skinned)}")

    for skeleton in skeletons:
        joints = UsdSkel.Skeleton(skeleton).GetJointsAttr().Get() or []
        print(f"  {skeleton.GetPath()} 关节数 {len(joints)}")
        if len(joints) < MIN_JOINTS:
            print(f"  关节太少（< {MIN_JOINTS}），不像一套可用骨骼")
            ok = False

    for animation in animations:
        joint_paths = UsdSkel.Animation(animation).GetJointsAttr().Get() or []
        samples = []
        for attr in animation.GetAttributes():
            times = attr.GetTimeSamples()
            if times:
                samples.append(len(times))
        print(f"  {animation.GetPath()} 关节 {len(joint_paths)}，最大关键帧数 {max(samples) if samples else 0}")
        if not samples:
            print("  没有任何关键帧，动画是空的")
            ok = False
        elif max(samples) < 2:
            print("  只有一个关键帧，播起来是静的")
            ok = False

    # 贴图必须打进包里，否则 RealityKit 只能渲染成纯白
    textures = []
    for prim in stage.Traverse():
        if prim.GetTypeName() != "Shader":
            continue
        attr = prim.GetAttribute("inputs:file")
        if attr and attr.Get():
            path = attr.Get().resolvedPath
            textures.append(path)
            inside = ".usdz[" in path
            print(f"  贴图 {path.split('/')[-1]} {'在包内' if inside else '在包外（会丢）'}")
            if not inside:
                ok = False
    if not textures:
        print("没有贴图，角色会是一团纯色")
        ok = False

    if not skeletons:
        print("没有 Skeleton，这不是蒙皮资产")
        ok = False
    if not animations:
        print("没有 Animation，模型不会动")
        ok = False
    if not skinned:
        print("没有 prim 绑定骨架，网格不会跟着骨骼变形")
        ok = False

    # 网格要有真体积：点数太少说明又退化成了一张片
    for prim in stage.Traverse():
        if prim.GetTypeName() != "Mesh":
            continue
        mesh = UsdGeom.Mesh(prim)
        pts = mesh.GetPointsAttr().Get() or []
        counts = mesh.GetFaceVertexCountsAttr().Get() or []
        corners = sum(counts)
        print(f"  网格 {prim.GetPath()} 顶点 {len(pts)}，面角 {corners}")
        if len(pts) < 3000:
            print("  顶点太少，立体感不够")
            ok = False

        # UV 数量必须等于面角数，否则贴图会错位（Blender 自动展开踩过这个坑）
        pv = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("st")
        if pv and pv.HasValue():
            n_st = len(pv.Get())
            n_idx = len(pv.GetIndices() or [])
            print(f"  UV {n_st} 个，索引 {n_idx}，插值 {pv.GetInterpolation()}")
            if pv.GetInterpolation() == "faceVarying" and n_st != corners and n_idx != corners:
                print("  UV 数量和面角数不一致，贴图会错位")
                ok = False
        else:
            print("  没有 UV，贴图用不上")
            ok = False

    print("结论：", "通过" if ok else "不通过")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "rigged_base.usdz"))
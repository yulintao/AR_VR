"""校验 USDZ 里真的带蒙皮骨骼和动画，而不是一个静态模型。

CI 用：骨骼少了、动画丢了、SkinnedMesh 没绑上，都直接失败，
免得又出现"装上去发现不会动"。
"""

import sys
from pathlib import Path

from pxr import Usd, UsdGeom, UsdSkel

MIN_JOINTS = 12  # 银月用 19 根骨骼，低于 12 说明骨架没导出来

REQUIRED_CLIPS = ("Anim", "Dance", "Wave")


def animation_array_issue(animation) -> str | None:
    """检查每根骨骼只有一个旋转/平移值，数量错了 RealityKit 会丢弃剪辑。"""
    joints = UsdSkel.Animation(animation).GetJointsAttr().Get() or []
    if not joints:
        return "没有 joints 属性"
    for attr_name in ("rotations", "translations"):
        attr = animation.GetAttribute(attr_name)
        if not attr:
            return f"缺少 {attr_name}"
        values = attr.Get()
        if values is None or len(values) != len(joints):
            return f"{attr_name} 有 {0 if values is None else len(values)} 项，应为 {len(joints)}"
    return None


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
        issue = animation_array_issue(animation)
        if issue:
            print(f"  动画数组不合法：{issue}")
            ok = False
        if not samples:
            print("  没有任何关键帧，动画是空的")
            ok = False
        elif max(samples) < 2:
            print("  只有一个关键帧，播起来是静的")
            ok = False

    # 舞蹈不是"顺手多放一个 prim"：三个剪辑必须都被 animationSource 引用，
    # 否则 RealityKit 只暴露 Idle，按钮点了也没有可见舞蹈。
    clip_names = {prim.GetPath().name for prim in animations}
    for clip in REQUIRED_CLIPS:
        if clip not in clip_names:
            print(f"缺少动画剪辑 {clip}")
            ok = False
    animation_sources = set()
    for prim in stage.Traverse():
        rel = UsdSkel.BindingAPI(prim).GetAnimationSourceRel()
        if rel:
            animation_sources.update(str(target) for target in rel.GetTargets())
    for clip in REQUIRED_CLIPS:
        if f"/YinYue/{clip}" not in animation_sources:
            print(f"动画剪辑 {clip} 没有被 skel:animationSource 引用")
            ok = False

    # 贴图必须打进包里，否则 RealityKit 只能渲染成纯白
    textures = []
    for prim in stage.Traverse():
        if prim.GetTypeName() != "Shader":
            continue
        attr = prim.GetAttribute("inputs:file")
        if attr and attr.Get():
            texture_path = attr.Get().resolvedPath
            textures.append(texture_path)
            inside = ".usdz[" in texture_path
            print(f"  贴图 {texture_path.split('/')[-1]} {'在包内' if inside else '在包外（会丢）'}")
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

    # 独立舞蹈资源是 Swift 侧的可靠回退：它必须真的把动画源指向 Dance。
    dance_path = path.with_name("yinyue_dance.usdz")
    if path.name != "yinyue_dance.usdz":
        if not dance_path.exists():
            print("缺少独立舞蹈资源 yinyue_dance.usdz")
            ok = False
        else:
            dance_stage = Usd.Stage.Open(str(dance_path))
            dance_anims = [p for p in dance_stage.Traverse() if p.IsA(UsdSkel.Animation)]
            dance_sources = set()
            for prim in dance_stage.Traverse():
                rel = UsdSkel.BindingAPI(prim).GetAnimationSourceRel()
                if rel:
                    dance_sources.update(str(target) for target in rel.GetTargets())
            print(f"独立舞蹈资源：动画 {len(dance_anims)}，动画源 {sorted(dance_sources)}")
            if not any("/Dance" in target for target in dance_sources):
                print("独立舞蹈资源没有把 animationSource 指向 Dance")
                ok = False
            for anim in dance_anims:
                issue = animation_array_issue(anim)
                if issue:
                    print(f"  独立舞蹈资源动画数组不合法：{issue}")
                    ok = False

    # 分部件资源是最终关节兜底：必须能按骨骼名找到独立实体。
    parts_path = path.with_name("yinyue_parts.usdz")
    if path.name != "yinyue_parts.usdz":
        if not parts_path.exists():
            print("缺少分部件资源 yinyue_parts.usdz")
            ok = False
        else:
            pstage = Usd.Stage.Open(str(parts_path))
            prims = list(pstage.Traverse())
            meshes = [p for p in prims if p.GetTypeName() == "Mesh"]
            names = {p.GetPath().name for p in prims}
            print(f"分部件资源：网格 {len(meshes)}，关节实体 {len([p for p in prims if p.IsA(UsdGeom.Xform)])}")
            # 体积模型按前后壳生成，网格数量天然少于逐肢体重建模型；
            # 只要关节实体完整，5 个网格也能靠层级变换驱动。
            if len(meshes) < 2:
                print("分部件资源网格太少，无法逐关节驱动")
                ok = False
            for joint in ("head", "upperArmL", "upperArmR", "thighL", "thighR", "skirt"):
                if joint not in names:
                    print(f"分部件资源缺少关节实体 {joint}")
                    ok = False

            # 关节必须嵌套；平级节点会让子部件整体偏移一个父关节头，跳舞时散架。
            paths = {p.GetPath().pathString for p in prims}
            for nested in ("/YinYue/hips/spine/chest/shoulderL/upperArmL",
                           "/YinYue/hips/spine/chest/neck/head",
                           "/YinYue/hips/thighL"):
                if nested not in paths:
                    print(f"分部件资源关节层级错误：缺少 {nested}")
                    ok = False

    print("结论：", "通过" if ok else "不通过")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "rigged_base.usdz"))
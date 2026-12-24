"""Append a friendly right-arm waving segment to the Anastasia USDZ.

The installed USDZ has one SkelAnimation (IRIS_OUT_bone) with 573 frames:
  frames   1- 83 : walk / standing entrance
  frames  84-573 : IRIS OUT dance

RealityKit (iOS) exposes only the skel:animationSource clip as
availableAnimations, so rather than adding a second clip that might be
ignored, we append a 45-frame wave to the SAME clip:
  frames 574-618 : right-arm greeting wave (1.5s @ 30fps)

CharacterController.playReaction() plays this frame range via
effectPlayback.time = waveStart, then returns to playIdle() at waveEnd.
Existing frames 1-573 are byte-for-byte preserved.
"""
import argparse
import math
import tempfile
import zipfile
from pathlib import Path

from pxr import Gf, Usd, UsdSkel

USDZ = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
WAVE_START = 574
WAVE_END = 618
FPS = 30.0

#  defaults = natural human greeting wave (tuned via Blender FK + EEVEE renders)
#  肩_R -> 腕_R(上臂) 向右侧外展约 50°，肘部在肩下、明显离开躯干；
#  ひじ_R 屈肘约 135° 使前臂竖直抬起，手掌停在头侧耳旁（不是贴着身体直举）；
#  手首_R 掌心朝前（wrist_twist≈75°，绕 USD Y 轴）——之前 elbow_y=+30 让掌心
#  朝后（+Y，背离相机），等同于「看向我」修复前背对镜头的方向反转问题；
#  现在掌心正对相机（-Y），是真正的「向你挥手」，摆动时上臂与手腕同步小幅摇摆。
DEFAULT_POSE = dict(
    shoulder_z=0.0,    # 肩_R 不耸肩
    arm_z=-50.0,       # 腕_R 上臂外展到侧方，肘部在肩下、明显离开躯干
    arm_x=0.0,         # 腕_R 不前后倾，手停在头侧冠状面
    elbow_x=-135.0,    # ひじ_R 屈肘抬高前臂至头侧
    elbow_y=0.0,       # ひじ_R 不做前臂旋转（掌心方向交给 wrist_twist）
    wrist_z=18.0,      # 手首_R 左右摆动幅度（叠加 swing）
    wrist_twist=75.0,  # 手首_R 掌心转正对相机（0°侧向外、+75°朝向 -Y 观众）
)

SAMPLED = ("rotations", "translations", "scales", "blendShapeWeights")

# Right arm joint indices in the 828-joint skeleton (verified via joint tokens).
J_SHOULDER_R = 558   # 肩_R
J_ARM_R = 560        # 腕_R   (upper arm)
J_ELBOW_R = 562      # ひじ_R
J_WRIST_R = 564      # 手首_R


def rotmat(q):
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


def smoothstep(x):
    x = min(max(x, 0.0), 1.0)
    return x * x * (3.0 - 2.0 * x)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(USDZ), help="输出 USDZ 路径（默认原地修改）")
    for key, val in DEFAULT_POSE.items():
        ap.add_argument(f"--{key.replace('_', '-')}", type=float, default=val)
    args = ap.parse_args()
    pose = {k: getattr(args, k) for k in DEFAULT_POSE}
    out_path = Path(args.out)

    stage = Usd.Stage.Open(str(USDZ))
    anim = next(p for p in stage.Traverse() if p.IsA(UsdSkel.Animation))
    rot_attr = anim.GetAttribute("rotations")
    all_times = sorted(rot_attr.GetTimeSamples())
    # Idempotent: if a previous wave is already baked, drop its frames and re-bake
    # from the authoritative 1-573 base so the script can be re-run safely.
    base_times = [f for f in all_times if f <= 573]
    assert int(base_times[-1]) == 573, f"unexpected last base frame {base_times[-1]}"
    r1 = rot_attr.Get(1.0)
    n = len(r1)

    base_rm = [rotmat(r1[i]) for i in range(n)]
    values = {name: [] for name in SAMPLED}
    for name in SAMPLED:
        attr = anim.GetAttribute(name)
        if attr:
            times = [f for f in sorted(attr.GetTimeSamples()) if f <= 573]
            values[name] = [(float(f), attr.Get(f)) for f in times]

    n_frames = WAVE_END - WAVE_START + 1
    for k in range(n_frames):
        frame = WAVE_START + k
        t = k / (n_frames - 1)                  # 0..1
        # envelope: smooth raise -> hold -> smooth lower
        env = smoothstep(min(t / 0.22, 1.0)) * smoothstep(min((1.0 - t) / 0.22, 1.0))
        # 3 gentle side-to-side waves during the hold
        swing = math.sin(2.0 * math.pi * 3.0 * t) * env

        new_r = list(base_rm)
        # Natural friendly wave: upper arm slightly abducted, elbow bent so the
        # forearm rises with the hand beside the head, gentle side-to-side sway.
        # Parameters come from DEFAULT_POSE / CLI and were tuned via FK + Blender renders.
        new_r[J_SHOULDER_R] = new_r[J_SHOULDER_R] * delta((0, 0, 1), pose["shoulder_z"] * env)
        # 上臂外展角度随 swing 小幅起伏 → 手在头侧自然左右摆动；
        # 肘部屈伸只做很小的补偿，避免前臂前后甩动显得僵硬。
        new_r[J_ARM_R] = (new_r[J_ARM_R]
                          * delta((0, 0, 1), (pose["arm_z"] + 6.0 * swing) * env)
                          * delta((1, 0, 0), pose["arm_x"] * env))
        new_r[J_ELBOW_R] = (new_r[J_ELBOW_R]
                            * delta((1, 0, 0), (pose["elbow_x"] + 5.0 * swing) * env)
                            * delta((0, 1, 0), pose["elbow_y"] * env))
        new_r[J_WRIST_R] = (new_r[J_WRIST_R]
                            * delta((0, 0, 1), pose["wrist_z"] * swing * env)
                            * delta((0, 1, 0), pose["wrist_twist"] * env))

        for name in SAMPLED:
            if name != "rotations":
                values[name].append((float(frame), anim.GetAttribute(name).Get(1.0)))
            else:
                values[name].append((float(frame), [mat_to_quatf(m) for m in new_r]))

    for name in SAMPLED:
        attr = anim.GetAttribute(name)
        if not attr:
            continue
        attr.Clear()
        for t, v in values[name]:
            attr.Set(v, t)

    stage.SetStartTimeCode(1.0)
    stage.SetEndTimeCode(float(WAVE_END))

    with tempfile.TemporaryDirectory() as td:
        usdc = Path(td) / "anastasia.usdc"
        stage.GetRootLayer().Export(str(usdc))
        del stage
        with zipfile.ZipFile(USDZ) as zin:
            textures = {n: zin.read(n) for n in zin.namelist()
                        if n.lower().endswith((".png", ".exr", ".jpg", ".jpeg"))}
        tmp = out_path.with_suffix(".usdz.tmp")
        with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_STORED) as zout:
            zout.write(usdc, "anastasia.usdc")
            for name, data in textures.items():
                zout.writestr(name, data)
        tmp.replace(out_path)

    check = Usd.Stage.Open(str(out_path))
    ca = next(p for p in check.Traverse() if p.IsA(UsdSkel.Animation))
    ts = ca.GetAttribute("rotations").GetTimeSamples()
    print("OK", out_path, out_path.stat().st_size, "bytes", pose)
    print("  samples", len(ts), "range", ts[0], ts[-1])
    print("  wave frames", WAVE_START, "-", WAVE_END,
          f"({(WAVE_END - WAVE_START + 1) / FPS:.2f}s @ {FPS:.0f}fps)")


if __name__ == "__main__":
    main()

"""Bake a "lie down on the beach" segment into the Anastasia USDZ.

The installed USDZ has one SkelAnimation (IRIS_OUT_bone) with 618 frames:
  frames   1- 83 : walk / standing entrance
  frames  84-573 : IRIS OUT dance
  frames 574-618 : right-arm greeting wave

RealityKit (iOS) exposes only the skel:animationSource clip as
availableAnimations, so we append the new segment to the SAME clip:
  frames 619-676 : lie down on the sand + relax (58 frames, ~1.93s @ 30fps)

Design of the pose (skeleton is Y-up, ~15 units tall, 1 unit ~ 1cm):
- Root (全ての親) rotates ~90° about X so the whole body tips over onto its back.
  Lying along +Y (character faces +Z/-Y depending on bake) with the head toward -Y.
- センター/グルーブ keep the hips at ground level so the body does not sink.
- 腰 (waist) bends slightly, 首/頭 tilt back so the head rests on the sand.
- 腕_L/腕_R (upper arms) are lowered to the sides with a slight outward spread;
  ひじ slightly bent so forearms rest on the sand beside the torso.
- 足_L/足_R relaxed with knees slightly bent (a natural relaxed-leg pose).

Frames 1-618 are byte-for-byte preserved; the script is idempotent and
re-bakes from the authoritative base every time.
"""
import argparse
import math
import tempfile
import zipfile
from pathlib import Path

from pxr import Gf, Usd, UsdSkel

USDZ = Path(r"E:/code/AR_VR/ios/DeskIsleAR/DeskIsleAR/Content/yinyue_animated.usdz")
LIE_START = 619
LIE_END = 676
FPS = 30.0
BASE_END = 618

SAMPLED = ("rotations", "translations", "scales", "blendShapeWeights")

# Joint indices in the 828-joint skeleton (verified via joint tokens).
J_ROOT = 0        # 全ての親
J_CENTER = 1      # センター
J_GROOVE = 2      # グルーブ
J_WAIST = 3       # 腰
J_LOWER = 4       # 下半身
J_UPPER = 380     # 上半身
J_NECK = 383      # 首
J_HEAD = 384      # 頭
J_SHOULDER_L = 495
J_ARM_L = 497     # 腕_L  (upper arm)
J_ELBOW_L = 499   # ひじ_L
J_WRIST_L = 501   # 手首_L
J_SHOULDER_R = 558
J_ARM_R = 560     # 腕_R
J_ELBOW_R = 562   # ひじ_R
J_WRIST_R = 564   # 手首_R
J_LEG_L = 6       # 足_L
J_KNEE_L = 7      # ひざ_L
J_ANKLE_L = 8     # 足首_L
J_LEG_R = 22      # 足_R
J_KNEE_R = 23     # ひざ_R
J_ANKLE_R = 24    # 足首_R

# ---------------------------------------------------------------- pose parameters
DEFAULT_POSE = dict(
    # How far the body tips over onto its back (-75° = truly horizontal face-up in USD/Blender;
    # -90° left the feet ~5.5 units higher than the head due to the root pivot at the feet).
    lie_angle=-75.0,      # 根骨绕 X 轴旋转，使头脚齐平仰面躺平
    # Root lift along local +Z so the back/skirt rests on the sand instead of sinking.
    lift=2.5,             # 根骨沿 +Z 抬起，让躺下后背部贴着沙面而不陷进地里
    # Shift along the lying direction (+Y) so the body centers on the anchor
    # (feet stay at origin when standing; without this the whole body extends 22cm
    # away from the anchor after tipping over, off the side of the small beach).
    shift=11.0,           # 沿躺下方向回移，使身体中心落在锚点上
    # Head drops back onto the sand a little (neck extension).
    neck_drop=14.0,       # 首 绕 X 轴后仰
    # Arms: upper arms fall out to the sides and slightly forward.
    arm_out=22.0,         # 腕 绕 Z 轴外展（左右各带符号）
    arm_forward=8.0,      # 腕 绕 X 轴前摆
    elbow_bend=14.0,      # ひじ 轻微弯曲，前臂搭在沙上
    # Legs: relaxed, knees slightly bent and turned out a little.
    knee_bend=16.0,       # ひざ 弯曲
    leg_out=7.0,          # 足 绕 Z 轴外撇
    # Waist: slight arch so the body is not a rigid plank.
    waist_bend=-7.0,      # 腰 绕 X 轴微弯
    # Upper torso recline relative to the hips: raises shoulders/head onto the
    # backrest of a folding deck chair while the legs stay flat on the seat.
    upper_bend=0.0,       # 上半身 绕 X 轴抬起（沙滩椅靠背角度）
)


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
    # Idempotent: drop any previously baked lie-down frames and re-bake from
    # the authoritative base so the script can be re-run safely.
    base_times = [f for f in all_times if f <= BASE_END]
    assert int(base_times[-1]) == BASE_END, f"unexpected last base frame {base_times[-1]}"
    r1 = rot_attr.Get(1.0)
    n = len(r1)

    base_rm = [rotmat(r1[i]) for i in range(n)]
    t1 = anim.GetAttribute("translations").Get(1.0)
    base_tm = [Gf.Vec3f(v) for v in t1]
    values = {name: [] for name in SAMPLED}
    for name in SAMPLED:
        attr = anim.GetAttribute(name)
        if attr:
            times = [f for f in sorted(attr.GetTimeSamples()) if f <= BASE_END]
            values[name] = [(float(f), attr.Get(f)) for f in times]

    n_frames = LIE_END - LIE_START + 1
    for k in range(n_frames):
        frame = LIE_START + k
        t = k / (n_frames - 1)                  # 0..1
        # Envelope: first 55% is the fall-over, the rest is the relaxed hold.
        # A small breathing sway keeps the hold from looking frozen.
        fall = smoothstep(min(t / 0.55, 1.0))
        breathe = math.sin(2.0 * math.pi * 1.6 * t) * 0.6 * fall

        new_r = list(base_rm)
        # --- torso tips onto its back -------------------------------------
        # The root carries the whole body; rotating it by lie_angle lays the
        # character flat. Everything below inherits that rotation.
        new_r[J_ROOT] = new_r[J_ROOT] * delta((1, 0, 0), pose["lie_angle"] * fall)
        # センター/グルーブ counter-rotate slightly so the hips stay low and
        # the body does not slide away from where it was standing.
        new_r[J_CENTER] = new_r[J_CENTER] * delta((1, 0, 0), -6.0 * fall)
        new_r[J_GROOVE] = new_r[J_GROOVE] * delta((1, 0, 0), -4.0 * fall)

        # --- waist / spine -------------------------------------------------
        new_r[J_WAIST] = new_r[J_WAIST] * delta((1, 0, 0), pose["waist_bend"] * fall)
        new_r[J_UPPER] = (new_r[J_UPPER]
                          * delta((1, 0, 0), (-3.0 + pose["upper_bend"]) * fall))

        # --- head rests on the sand ---------------------------------------
        new_r[J_NECK] = new_r[J_NECK] * delta((1, 0, 0), pose["neck_drop"] * fall)
        new_r[J_HEAD] = new_r[J_HEAD] * delta((1, 0, 0), 6.0 * fall)

        # --- arms rest beside the body ------------------------------------
        for arm, elbow, wrist, shoulder, sign in (
            (J_ARM_L, J_ELBOW_L, J_WRIST_L, J_SHOULDER_L, 1.0),
            (J_ARM_R, J_ELBOW_R, J_WRIST_R, J_SHOULDER_R, -1.0),
        ):
            new_r[shoulder] = (new_r[shoulder]
                               * delta((0, 0, 1), 5.0 * sign * fall))
            new_r[arm] = (new_r[arm]
                          * delta((0, 0, 1), pose["arm_out"] * sign * fall)
                          * delta((1, 0, 0), pose["arm_forward"] * fall))
            new_r[elbow] = (new_r[elbow]
                            * delta((1, 0, 0), pose["elbow_bend"] * fall)
                            * delta((0, 1, 0), 12.0 * sign * fall))
            new_r[wrist] = new_r[wrist] * delta((0, 0, 1), 6.0 * sign * fall)

        # --- relaxed legs --------------------------------------------------
        for leg, knee, ankle, sign in (
            (J_LEG_L, J_KNEE_L, J_ANKLE_L, 1.0),
            (J_LEG_R, J_KNEE_R, J_ANKLE_R, -1.0),
        ):
            new_r[leg] = (new_r[leg]
                          * delta((0, 0, 1), pose["leg_out"] * sign * fall)
                          * delta((1, 0, 0), -4.0 * fall))
            new_r[knee] = new_r[knee] * delta((1, 0, 0), pose["knee_bend"] * fall)
            new_r[ankle] = new_r[ankle] * delta((1, 0, 0), -8.0 * fall)

        for name in SAMPLED:
            if name == "rotations":
                values[name].append((float(frame), [mat_to_quatf(m) for m in new_r]))
            elif name == "translations":
                new_t = list(base_tm)
                # 根骨抬升 + 回移：躺平后把身体整体沿 +Z 抬起使背部贴着沙面，
                # 同时沿 -Y 回移半个身长，让身体中心落在锚点上（不会伸出沙滩外）。
                base0 = new_t[J_ROOT]
                new_t[J_ROOT] = Gf.Vec3f(base0[0],
                                         base0[1] - pose["shift"] * fall,
                                         base0[2] + pose["lift"] * fall)
                values[name].append((float(frame), new_t))
            else:
                values[name].append((float(frame), anim.GetAttribute(name).Get(1.0)))

    for name in SAMPLED:
        attr = anim.GetAttribute(name)
        if not attr:
            continue
        attr.Clear()
        for t, v in values[name]:
            attr.Set(v, t)

    stage.SetStartTimeCode(1.0)
    stage.SetEndTimeCode(float(LIE_END))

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
    print("  lie frames", LIE_START, "-", LIE_END,
          f"({(LIE_END - LIE_START + 1) / FPS:.2f}s @ {FPS:.0f}fps)")


if __name__ == "__main__":
    main()

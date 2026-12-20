"""Map GNM Prediction output (OpenXR blendshapes + head axis-angle) onto
the Anastasia MMD rig (62 shape keys + head bone).

Reads the JSON from `gnm_predict.py` and writes a bake-ready JSON:

  {
    "fps": 25.0,
    "frames": N,
    "head_rotation_deg": [[rx, ry, rz], ...],   # Euler degrees for the 頭 bone
    "morphs": [{"あ": 0.3, "まばたき": 1.0, ...}, ...]  # per-frame key -> weight
  }

The head joint from GNM is in camera space, axis-angle radians. MMD's 頭 bone
uses a different rest axis, so we convert axis-angle -> matrix -> Euler XYZ and
apply a scale/sign tuned for the MMD head rest pose. The mapping below is the
semantic bridge from 68 OpenXR face-tracking channels to the 61 non-Basis
Japanese-named morphs of this model.
"""

from __future__ import annotations

import argparse
import json
import math
from pathlib import Path

import numpy as np

# ---------------------------------------------------------------------------
# OpenXR blendshape -> MMD morph mapping.
# Values are (mmd_morph_name, gain). Multiple OpenXR channels can drive one
# morph; they are summed then clamped to [0, 1].
# ---------------------------------------------------------------------------
OPENXR_TO_MMD: dict[str, list[tuple[str, float]]] = {
    # Eye blink: the model has a full blink (まばたき) and a half-lid (じと目).
    "eyeBlink_L": [("まばたき", 0.5), ("ウィンク右", 0.35)],
    "eyeBlink_R": [("まばたき", 0.5), ("ウィンク", 0.35)],
    "eyes_closed_L": [("まばたき", 0.4), ("じと目", 0.3)],
    "eyes_closed_R": [("まばたき", 0.4), ("じと目", 0.3)],
    "eyeSquint_L": [("じと目", 0.4), ("怒り目", 0.15)],
    "eyeSquint_R": [("じと目", 0.4), ("怒り目", 0.15)],
    "eyeWide_L": [("びっくり", 0.5), ("上", 0.3)],
    "eyeWide_R": [("びっくり", 0.5), ("上", 0.3)],
    "eyeLookUp_L": [("上", 0.5), ("上左", 0.4)],
    "eyeLookUp_R": [("上", 0.5), ("上右", 0.4)],
    "eyeLookDown_L": [("下", 0.5), ("下左", 0.4)],
    "eyeLookDown_R": [("下", 0.5), ("下右", 0.4)],
    "eyeLookIn_L": [("前", 0.4), ("前左", 0.3)],
    "eyeLookIn_R": [("前", 0.4), ("前右", 0.3)],
    "eyeLookOut_L": [("なごみ左", 0.3)],
    "eyeLookOut_R": [("なごみ右", 0.3)],
    "browInnerUp": [("困る", 0.5), ("びっくり", 0.2)],
    "browDown_L": [("怒り", 0.4), ("怒り左", 0.5)],
    "browDown_R": [("怒り", 0.4), ("怒り右", 0.5)],
    "browOuterUp_L": [("びっくり", 0.3), ("上左", 0.4)],
    "browOuterUp_R": [("びっくり", 0.3), ("上右", 0.4)],
    "cheekSquint_L": [("にこり左", 0.4)],
    "cheekSquint_R": [("にこり右", 0.4)],
    "cheekPuff": [("口横広げ", 0.3)],
    # Mouth / smile: split left/right into the asymmetric smile morphs.
    "mouthSmile_L": [("にこり", 0.35), ("にこり左", 0.6), ("笑い", 0.25)],
    "mouthSmile_R": [("にこり", 0.35), ("にこり右", 0.6), ("笑い", 0.25)],
    "mouthSmile": [("笑い", 0.5)],
    "mouthCornerPull_L": [("にこり左", 0.5), ("口角上げ", 0.4)],
    "mouthCornerPull_R": [("にこり右", 0.5), ("口角上げ", 0.4)],
    "mouthCornerDepressor_L": [("口角下げ", 0.5)],
    "mouthCornerDepressor_R": [("口角下げ", 0.5)],
    "mouthFrown_L": [("口角下げ", 0.5), ("悲しむ", 0.3)],
    "mouthFrown_R": [("口角下げ", 0.5), ("悲しむ", 0.3)],
    "dimpler_L": [("にこり左", 0.4)],
    "dimpler_R": [("にこり右", 0.4)],
    "mouthStretch_L": [("口横広げ", 0.5)],
    "mouthStretch_R": [("口横広げ", 0.5)],
    "mouthLeft": [("口横狭め", 0.4)],
    "mouthRight": [("口横狭め", 0.4)],
    "mouthPucker": [("ω", 0.6), ("口横狭め", 0.3)],
    "mouthFunnel": [("う", 0.6)],
    "mouthClose": [("ん", 0.3)],
    # Jaw / vowels: jawOpen drives the five vowel morphs by magnitude.
    "jawOpen": [("あ", 0.9), ("あ２", 0.4), ("下顎調整", 0.3)],
    "jawLeft": [("口横狭め", 0.3)],
    "jawRight": [("口横広げ", 0.3)],
    "jawForward": [("下顎調整", 0.3)],
    "mouthLowerDown_L": [("あ", 0.3)],
    "mouthLowerDown_R": [("あ", 0.3)],
    "mouthUpperUp_L": [("い", 0.3)],
    "mouthUpperUp_R": [("い", 0.3)],
    "mouthPress_L": [("ん", 0.3)],
    "mouthPress_R": [("ん", 0.3)],
    "mouthRollLower": [("う", 0.3)],
    "mouthRollUpper": [("う", 0.3)],
    "mouthShrugLower": [("お", 0.3)],
    "mouthShrugUpper": [("お", 0.3)],
    "tongueOut": [("ぺろっ", 0.8), ("てへぺろ", 0.4), ("舌広げ", 0.5)],
    "noseSneer_L": [("怒り左", 0.3)],
    "noseSneer_R": [("怒り右", 0.3)],
    "jawCheek_L": [("にやり左", 0.3)],
    "jawCheek_R": [("にやり右", 0.3)],
}


def axis_angle_to_euler_deg(vec: np.ndarray) -> list[float]:
    """Convert a single axis-angle (radians) to Euler XYZ degrees."""
    angle = float(np.linalg.norm(vec))
    if angle < 1e-8:
        return [0.0, 0.0, 0.0]
    axis = vec / angle
    x, y, z = axis
    c, s = math.cos(angle), math.sin(angle)
    t = 1.0 - c
    # Rodrigues -> rotation matrix (column-vector convention).
    r = np.array([
        [t*x*x + c,     t*x*y - z*s, t*x*z + y*s],
        [t*x*y + z*s,   t*y*y + c,   t*y*z - x*s],
        [t*x*z - y*s,   t*y*z + x*s, t*z*z + c],
    ])
    # Extract XYZ Euler from R (Blender 'XYZ' order).
    sy = math.sqrt(max(0.0, r[0, 0]**2 + r[1, 0]**2))
    if sy > 1e-8:
        rx = math.atan2(r[2, 1], r[2, 2])
        ry = math.atan2(-r[2, 0], sy)
        rz = math.atan2(r[1, 0], r[0, 0])
    else:
        rx = math.atan2(-r[1, 2], r[1, 1])
        ry = math.atan2(-r[2, 0], sy)
        rz = 0.0
    return [math.degrees(rx), math.degrees(ry), math.degrees(rz)]


def retarget(mocap: dict, ease: float = 1.0) -> dict:
    names = mocap["expression_names"]
    index = {n: i for i, n in enumerate(names)}
    rotations = np.asarray(mocap["rotations"], dtype=np.float32)       # (F,4,3)
    blendshapes = np.asarray(mocap["blendshapes"], dtype=np.float32)   # (F,68)
    frames = int(mocap["frames"])

    head_euler: list[list[float]] = []
    for f in range(frames):
        # GNM joint 0 = head. MMD 頭 bone rest axis differs: scale yaw/nod down
        # to a natural range and negate pitch so a nod reads correctly.
        rx, ry, rz = axis_angle_to_euler_deg(rotations[f, 0])
        head_euler.append([
            round(-rx * 0.55 * ease, 3),
            round(ry * 0.65 * ease, 3),
            round(-rz * 0.55 * ease, 3),
        ])

    morph_frames: list[dict[str, float]] = []
    for f in range(frames):
        weights: dict[str, float] = {}
        for oxr, targets in OPENXR_TO_MMD.items():
            i = index.get(oxr)
            if i is None or i >= blendshapes.shape[1]:
                continue
            value = float(blendshapes[f, i])
            if value <= 0.001:
                continue
            for morph, gain in targets:
                weights[morph] = weights.get(morph, 0.0) + value * gain
        morph_frames.append({
            k: round(min(1.0, v), 4) for k, v in weights.items() if v > 0.001
        })

    return {
        "fps": mocap["fps"],
        "frames": frames,
        "source": mocap.get("source", "unknown"),
        "head_rotation_deg": head_euler,
        "morphs": morph_frames,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--mocap", type=Path, required=True, help="JSON from gnm_predict.py")
    ap.add_argument("--out", type=Path, required=True, help="bake-ready retarget JSON")
    ap.add_argument("--ease", type=float, default=1.0, help="head motion scale")
    args = ap.parse_args()

    mocap = json.loads(args.mocap.read_text(encoding="utf-8"))
    result = retarget(mocap, ease=args.ease)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, ensure_ascii=False), encoding="utf-8")
    used = sorted({k for m in result["morphs"] for k in m})
    print(f"[retarget] wrote {args.out} ({result['frames']} frames, {len(used)} morphs used)")
    print(f"[retarget] morphs: {', '.join(used)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

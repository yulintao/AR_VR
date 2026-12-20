"""Google GNM Prediction runner -> facial motion-capture JSON.

GNM Prediction (github.com/google/GNM, released 2026-12-17) fits a GNM Head
to a monocular video and returns, per frame:

  * head + eye + jaw joint rotations, axis-angle, shape (F, 4, 3)
  * 383-D PCA expression coefficients, shape (F, 383)

This script runs that fit and writes a compact JSON that the downstream
`mocap_retarget.py` turns into keys on the Anastasia rig:

  {
    "fps": 25.0,
    "frames": N,
    "joint_names": ["head", "left_eye", "right_eye", "jaw"],
    "expression_names": [...],       # 68 OpenXR blendshape names
    "rotations": [[[x,y,z], ...], ...],   # (F, 4, 3) axis-angle radians
    "blendshapes": [[f, ...], ...],       # (F, 68) in [0,1]
    "source": "gnm" | "demo"
  }

Install (needs Python 3.12+, ~2 GB of checkpoints on first run):

    conda create -n gnm python=3.12 && conda activate gnm
    git clone https://github.com/google/GNM.git && cd GNM
    pip install -e ".[predict]"

Run:

    python tools/gnm_predict.py --video selfie.mp4 --out mocap.json
    python tools/gnm_predict.py --video selfie.mp4 --out mocap.json --max-frames 60

No-GPU / no-model smoke test (synthetic head motion, same schema):

    python tools/gnm_predict.py --demo --frames 90 --out mocap.json

The demo mode exists so the entire retarget -> bake -> iOS pipeline can be
validated on any machine before paying the GNM download cost.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np

# The 68 ARKit/OpenXR face-tracking blendshape names, in the canonical order
# used by XR_ANDROID_face_tracking and by GNM's OpenXR mapper metadata.
OPENXR_BLENDSHAPE_NAMES = [
    "browDown_L", "browDown_R", "browInnerUp", "browOuterUp_L", "browOuterUp_R",
    "cheekPuff", "cheekSquint_L", "cheekSquint_R",
    "eyeBlink_L", "eyeBlink_R", "eyeLookDown_L", "eyeLookDown_R",
    "eyeLookIn_L", "eyeLookIn_R", "eyeLookOut_L", "eyeLookOut_R",
    "eyeLookUp_L", "eyeLookUp_R", "eyeSquint_L", "eyeSquint_R", "eyeWide_L", "eyeWide_R",
    "jawForward", "jawLeft", "jawOpen", "jawRight",
    "mouthClose", "mouthDimple_L", "mouthDimple_R", "mouthFrown_L", "mouthFrown_R",
    "mouthFunnel", "mouthLeft", "mouthLowerDown_L", "mouthLowerDown_R",
    "mouthPress_L", "mouthPress_R", "mouthPucker", "mouthRight",
    "mouthRollLower", "mouthRollUpper", "mouthShrugLower", "mouthShrugUpper",
    "mouthSmile_L", "mouthSmile_R", "mouthStretch_L", "mouthStretch_R",
    "mouthUpperUp_L", "mouthUpperUp_R", "noseSneer_L", "noseSneer_R",
    "jawCheek_L", "jawCheek_R", "mouthCornerPull_L", "mouthCornerPull_R",
    "mouthCornerDepressor_L", "mouthCornerDepressor_R", "lowerLipDepressor_L",
    "lowerLipDepressor_R", "dimpler_L", "dimpler_R", "lipCornerPucker_L",
    "lipCornerPucker_R", "eyes_closed_L", "eyes_closed_R", "tongueOut", "mouthSmile",
]
# Trim/pad helper in case the installed GNM metadata has a different count.
while len(OPENXR_BLENDSHAPE_NAMES) < 68:
    OPENXR_BLENDSHAPE_NAMES.append(f"blendshape_{len(OPENXR_BLENDSHAPE_NAMES)}")
OPENXR_BLENDSHAPE_NAMES = OPENXR_BLENDSHAPE_NAMES[:68]

JOINT_NAMES = ["head", "left_eye", "right_eye", "jaw"]


def build_demo(num_frames: int, fps: float) -> dict:
    """Synthetic but realistic head pose + expression for pipeline testing."""
    rotations = np.zeros((num_frames, 4, 3), dtype=np.float32)
    blendshapes = np.zeros((num_frames, 68), dtype=np.float32)
    idx = {name: i for i, name in enumerate(OPENXR_BLENDSHAPE_NAMES)}

    for f in range(num_frames):
        t = f / fps
        # Slow head yaw ±18°, gentle nod ±8°, tiny roll ±4°.
        rotations[f, 0] = [
            math.radians(8.0) * math.sin(2 * math.pi * t / 4.0),   # x: nod
            math.radians(18.0) * math.sin(2 * math.pi * t / 6.0),  # y: yaw
            math.radians(4.0) * math.sin(2 * math.pi * t / 5.0),   # z: roll
        ]
        # Eyes track slightly with the head.
        rotations[f, 1] = [0.0, rotations[f, 0, 1] * 0.25, 0.0]
        rotations[f, 2] = [0.0, rotations[f, 0, 1] * 0.25, 0.0]
        # Periodic blink + smile + jaw motion to exercise the morph mapping.
        blink = max(0.0, math.sin(2 * math.pi * t / 3.4)) ** 12
        smile = 0.5 + 0.5 * math.sin(2 * math.pi * t / 5.2)
        jaw = max(0.0, math.sin(2 * math.pi * t / 2.1)) ** 4 * 0.35
        blendshapes[f, idx["eyeBlink_L"]] = blink
        blendshapes[f, idx["eyeBlink_R"]] = blink
        blendshapes[f, idx["eyes_closed_L"]] = blink * 0.6
        blendshapes[f, idx["eyes_closed_R"]] = blink * 0.6
        blendshapes[f, idx["mouthSmile_L"]] = smile * 0.7
        blendshapes[f, idx["mouthSmile_R"]] = smile * 0.7
        blendshapes[f, idx["jawOpen"]] = jaw
        blendshapes[f, idx["browInnerUp"]] = 0.2 + 0.15 * math.sin(2 * math.pi * t / 7.0)

    return {
        "fps": fps,
        "frames": num_frames,
        "joint_names": JOINT_NAMES,
        "expression_names": OPENXR_BLENDSHAPE_NAMES,
        "rotations": rotations.tolist(),
        "blendshapes": blendshapes.tolist(),
        "source": "demo",
    }


def run_gnm(video: Path, out: Path, fps: float, max_frames: int | None,
            landmark_preset: str, gmr_preset: str) -> dict:
    """Run the official GNM Prediction fitter and export mocap JSON."""
    try:
        from absl import flags
        from etils import epath
        from gnm.prediction import gnm_loader
        from gnm.prediction.fitter import collection as collection_module
        from gnm.prediction.fitter import first_order_fitter
        from gnm.prediction.fitter import forward
        from gnm.prediction.fitter import parameters as parameters_module
        from gnm.prediction.fitter import sample_data_loader
        from gnm.prediction.fitter.losses import face_losses
        from gnm.prediction.fitter.processors import box as box_processor
        from gnm.prediction.fitter.processors import gmr as gmr_processor
        from gnm.prediction.fitter.processors import intrinsics
        from gnm.prediction.fitter.processors import landmark_weights
        from gnm.prediction.fitter.processors import landmarks as landmarks_processor
        from gnm.prediction.fitter.processors import pipeline as pipeline_module
        from gnm.prediction.fitter.processors import pnp_initializer
        from gnm.prediction.fitter.scenarios import collection_builder
        from gnm.prediction.fitter.scenarios import presets
        from gnm.prediction.fitter.scenarios import scenario
        from gnm.prediction.models import catalog
        from gnm.prediction.predictors import gmr
        from gnm.prediction.predictors import landmarks
        from gnm.prediction.predictors.detectors import sliding_window_detector
        from gnm.prediction.predictors.trackers import landmark_tracker
        from gnm.shape import gnm_jax
        from gnm.shape import gnm_numpy
        from gnm.shape.conversion.openxr import openxr_conversion
    except Exception as exc:  # noqa: BLE001
        raise RuntimeError(
            "GNM not installed. Create a Python 3.12 env and run: "
            'git clone https://github.com/google/GNM.git && cd GNM && pip install -e ".[predict]"'
        ) from exc

    # absl flags are global; the GNM sample loader reads --input/--max_frames.
    # We call the loader directly with keyword args, so no flag parsing needed.
    sample = sample_data_loader.load_sample(str(video), max_frames=max_frames)
    if sample.scenario != scenario.Scenario.SINGLE_PERSON_VIDEO:
        raise RuntimeError(f"expected a video, got scenario {sample.scenario.value!r}")
    num_frames, height, width = sample.images.shape[:3]
    print(f"[GNM] loaded {num_frames} frames ({width}x{height})", flush=True)

    print("[GNM] loading GLR / GMR / GNM Head ...", flush=True)
    landmark_model = landmarks.LandmarkModel.from_remote(
        version=gnm_numpy.GNMMajorVersion.V4,
        variant=gnm_numpy.GNMVariant.HEAD,
        preset=catalog.LandmarkModelPreset(landmark_preset),
    )
    gmr_model = gmr.GMRModel.from_remote(
        version=gnm_numpy.GNMMajorVersion.V4,
        variant=gnm_numpy.GNMVariant.HEAD,
        preset=catalog.GMRModelPreset(gmr_preset),
        signature="inference_with_camera_to_image",
    )
    gnm_np = gnm_loader.load_gnm_from_remote(
        gnm_numpy.GNM,
        version=gnm_numpy.GNMMajorVersion.V4,
        variant=gnm_numpy.GNMVariant.HEAD,
    )
    gnm_jnp = gnm_jax.GNM.from_gnm(gnm_np)

    detector = sliding_window_detector.SlidingWindowDetector(model=landmark_model)
    tracker = landmark_tracker.LandmarkTracker(model=landmark_model, detector=detector)
    builder = collection_builder.CollectionBuilder.from_scenario(
        scenario.Scenario.SINGLE_PERSON_VIDEO,
        gnm_np=gnm_np,
        image_processor=sample.image_processor,
    )
    fitter = first_order_fitter.FirstOrderFitter(
        stages=presets.video_preset(),
        forward_fn=lambda parameters, collection: (
            forward.landmark_fitting_forward(
                gnm_jnp=gnm_jnp, parameters=parameters, collection=collection
            )
        ),
        losses=face_losses.build_face_loss(gnm_np=gnm_np),
    )
    pipeline = pipeline_module.ProcessorPipeline(
        processors=(
            builder.processors[0],
            box_processor.DetectorTrackerBoxProcessor(tracker=tracker),
            landmarks_processor.DenseLandmarksProcessor(model=landmark_model, refinement_steps=1),
            *builder.processors[1:],
            landmark_weights.OutOfFrameWeightsProcessor(),
            intrinsics.IntrinsicsFromImageSizeProcessor(),
            gmr_processor.GMRProcessor(model=gmr_model, gnm_np=gnm_np),
            pnp_initializer.GNMPnPInitializer(gnm_np=gnm_np),
            fitter,
        )
    )
    print("[GNM] fitting video ...", flush=True)
    _, fitted = pipeline.process(
        collection_module.Collection(), parameters_module.FittingParameters()
    )

    expression = np.asarray(fitted.gnm.expression.value)[0, :, 0, :]   # (F, 383)
    rotations = np.asarray(fitted.gnm.rotations.value)[0, :, 0, :, :]  # (F, 4, 3)

    print("[GNM] converting expression -> OpenXR blendshapes ...", flush=True)
    converter = openxr_conversion.OpenXRConversion.from_remote(
        version=gnm_numpy.GNMMajorVersion.V4
    )
    names = list(converter.output_expression_names or OPENXR_BLENDSHAPE_NAMES)
    blendshapes = np.asarray(converter.pca_to_openxr(expression))       # (F, 68)
    blendshapes = np.clip(blendshapes, 0.0, 1.0)

    return {
        "fps": fps,
        "frames": int(expression.shape[0]),
        "joint_names": JOINT_NAMES,
        "expression_names": names[: blendshapes.shape[1]],
        "rotations": rotations.astype(np.float32).tolist(),
        "blendshapes": blendshapes.astype(np.float32).tolist(),
        "source": "gnm",
        "video": video.name,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--video", type=Path, help="input monocular video (mp4/mov)")
    ap.add_argument("--out", type=Path, required=True, help="output mocap JSON")
    ap.add_argument("--fps", type=float, default=25.0)
    ap.add_argument("--max-frames", type=int, default=None)
    ap.add_argument("--landmark-preset", default="vit_large")
    ap.add_argument("--gmr-preset", default="vit_large")
    ap.add_argument("--demo", action="store_true", help="synthetic data, no GNM needed")
    ap.add_argument("--frames", type=int, default=90, help="demo frame count")
    args = ap.parse_args()

    if args.demo:
        data = build_demo(args.frames, args.fps)
    else:
        if not args.video or not args.video.exists():
            ap.error("--video is required unless --demo is set")
        data = run_gnm(args.video, args.out, args.fps, args.max_frames,
                       args.landmark_preset, args.gmr_preset)

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    print(f"[mocap] wrote {args.out} ({data['frames']} frames, source={data['source']})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

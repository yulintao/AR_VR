"""把 MMD 的 .vmd 动作文件解析成项目可消费的关节关键帧 JSON。

动作来源示例：GETCHA! / apr（社会の窓P）
  https://www.nicovideo.jp/watch/sm39269321
  https://bowlroll.net/file/261196
请遵守原作者的使用规约；本脚本只做格式转换，不内置任何动作数据。

用法：
  python tools/parse_vmd.py --vmd assets/mmd/GETCHA.vmd --out build/vmd/getcha.json
  python tools/parse_vmd.py --vmd assets/mmd/GETCHA.vmd --list-bones
"""

from __future__ import annotations

import argparse
import json
import struct
from collections import defaultdict
from pathlib import Path

VMD_MAGIC = b"Vocaloid Motion Data 0002"
FPS = 30.0

# MMD 骨骼名（Shift_JIS/cp932）-> 项目分部件实体名。
# 找不到精确名时按候选顺序回退；一个关节可对应多个 MMD 骨（如中心/下半身）。
BONE_MAP = {
    "hips": ("センター", "中心", "下半身"),
    "spine": ("上半身",),
    "chest": ("上半身2",),
    "neck": ("首",),
    "head": ("頭",),
    "hair": ("髪", "髪1"),
    "lidL": ("左目",),
    "lidR": ("右目",),
    "shoulderL": ("左肩",),
    "upperArmL": ("左腕",),
    "foreArmL": ("左ひじ",),
    "handL": ("左手首",),
    "shoulderR": ("右肩",),
    "upperArmR": ("右腕",),
    "foreArmR": ("右ひじ",),
    "handR": ("右手首",),
    "skirt": ("スカート",),
    "skirtTip": ("スカート末", "スカート先"),
    "thighL": ("左足",),
    "shinL": ("左ひざ",),
    "footL": ("左足首",),
    "thighR": ("右足",),
    "shinR": ("右ひざ",),
    "footR": ("右足首",),
}


def read_vmd(path: Path) -> tuple[str, dict[str, list[dict]]]:
    data = path.read_bytes()
    if len(data) < 54 or not data.startswith(VMD_MAGIC):
        raise SystemExit(f"[vmd] 不是有效的 VMD 文件：{path}")

    model = data[30:50].decode("cp932", errors="replace").rstrip("\x00")
    count = struct.unpack_from("<I", data, 50)[0]
    offset = 54

    bones: dict[str, list[dict]] = defaultdict(list)
    for _ in range(count):
        if offset + 111 > len(data):
            raise SystemExit("[vmd] 骨骼帧数据被截断")
        name = data[offset:offset + 15].decode("cp932", errors="replace").rstrip("\x00")
        frame = struct.unpack_from("<I", data, offset + 15)[0]
        pos = struct.unpack_from("<3f", data, offset + 19)
        quat = struct.unpack_from("<4f", data, offset + 31)  # x, y, z, w
        # MMD 是左手系；翻 Z 轴换取右手系时，位置 z 取反，
        # 四元数变为 (-x, -y, z, w)，否则关节会拧成一团。
        bones[name].append({
            "frame": frame,
            "pos": [float(pos[0]), float(pos[1]), -float(pos[2])],
            "quat": [-float(quat[0]), -float(quat[1]), float(quat[2]), float(quat[3])],
        })
        offset += 111

    return model, bones


def map_bones(bones: dict[str, list[dict]]) -> dict[str, list[dict]]:
    mapped = {}
    for joint, candidates in BONE_MAP.items():
        for candidate in candidates:
            if candidate in bones:
                mapped[joint] = sorted(bones[candidate], key=lambda k: k["frame"])
                break
    return mapped


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--vmd", required=True)
    ap.add_argument("--out")
    ap.add_argument("--list-bones", action="store_true")
    args = ap.parse_args()

    path = Path(args.vmd)
    model, bones = read_vmd(path)
    print(f"[vmd] model={model} 骨骼轨道 {len(bones)}，总帧数 "
          f"{sum(len(v) for v in bones.values())}")

    if args.list_bones:
        for name in sorted(bones):
            print(f"  {name}\t{len(bones[name])} 帧")
        return 0

    if not args.out:
        raise SystemExit("[vmd] 需要 --out 或 --list-bones")

    mapped = map_bones(bones)
    print(f"[vmd] 命中项目关节 {len(mapped)}/{len(BONE_MAP)}")
    missing = [joint for joint in BONE_MAP if joint not in mapped]
    if missing:
        print(f"[vmd] 未命中关节：{', '.join(missing)}")

    max_frame = max(
        (k["frame"] for frames in mapped.values() for k in frames),
        default=0,
    )
    payload = {
        "sourceModel": model,
        "fps": FPS,
        "maxFrame": max_frame,
        "durationSeconds": max_frame / FPS,
        "joints": mapped,
    }
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    print(f"[vmd] 写出 {out}  {out.stat().st_size / 1024:.1f} KB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

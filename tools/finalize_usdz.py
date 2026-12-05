"""收尾：修正 USDZ 里的 UV 插值，并按规范重新封装。

Blender 5.3 导出 `primvars:st` 时会把逐顶点相同的 UV 去重成"每顶点一份"，
但插值仍标 `faceVarying`。按 USD 规范 faceVarying 的数量必须等于面角数，
数量对不上时 RealityKit 贴图会错位。这里把这类 primvar 改成 `vertex`，
再把 usda + 贴图重新打进一个无压缩、64 字节对齐的 USDZ。
"""

from __future__ import annotations

import struct
import sys
import zipfile
import zlib
from pathlib import Path

from pxr import Sdf, Usd, UsdGeom, Vt


def apply_uv_sidecar(stage, sidecar: Path) -> int:
    """把 Blender 侧存下来的"面角 → UV"写回成合法的 faceVarying st。

    数量严格等于面角数，RealityKit 直接可读；不再依赖 Blender 那份被去重的坏数据。
    """
    flat = [tuple(map(float, line.split())) for line in sidecar.read_text().splitlines() if line.strip()]
    applied = 0
    for prim in stage.Traverse():
        if prim.GetTypeName() != "Mesh":
            continue
        mesh = UsdGeom.Mesh(prim)
        counts = mesh.GetFaceVertexCountsAttr().Get() or []
        corners = sum(counts)
        if corners != len(flat):
            print(f"  {prim.GetPath()} 面角 {corners} 与 sidecar {len(flat)} 不一致，跳过")
            continue
        api = UsdGeom.PrimvarsAPI(mesh)
        pv = api.GetPrimvar("st") or api.CreatePrimvar(
            "st", Sdf.ValueTypeNames.TexCoord2fArray, UsdGeom.Tokens.faceVarying)
        pv.Set(Vt.Vec2fArray([(u, v) for u, v in flat]))
        pv.SetInterpolation("faceVarying")
        applied += 1
        print(f"  {prim.GetPath()} st 按 sidecar 重写：{len(flat)} 个面角")
    return applied


def fix_interpolation(stage) -> int:
    fixed = 0
    for prim in stage.Traverse():
        if prim.GetTypeName() != "Mesh":
            continue
        mesh = UsdGeom.Mesh(prim)
        counts = mesh.GetFaceVertexCountsAttr().Get() or []
        corners = sum(counts)
        pts = len(mesh.GetPointsAttr().Get() or [])
        api = UsdGeom.PrimvarsAPI(mesh)
        for pv in api.GetPrimvars():
            if pv.GetInterpolation() != "faceVarying":
                continue
            # 带 indices 的 faceVarying 是合法写法（Blender 展开 UV 后就是这样），
            # 只要索引数量等于面角数就不用动
            pv_indices = pv.GetIndices()
            if pv_indices and len(pv_indices) == corners:
                continue
            n = len(pv.Get() or [])
            if n == corners:
                continue
            if n == pts:
                pv.SetInterpolation("vertex")
                print(f"  {prim.GetPath()} {pv.GetName()}: faceVarying({n}) → vertex({pts})")
                fixed += 1
            else:
                print(f"  {prim.GetPath()} {pv.GetName()}: {n} 个值，既不是面角数 {corners} 也不是顶点数 {pts}")
    return fixed


def pack_usdz(root_file: Path, extras: list[Path], out: Path) -> None:
    """无压缩 ZIP，每个文件数据起点 64 字节对齐，usda 放第一个。"""
    out.parent.mkdir(parents=True, exist_ok=True)
    entries = [(root_file.name, root_file.read_bytes())]
    for extra in extras:
        entries.append((extra.name, extra.read_bytes()))

    central = []
    with out.open("wb") as fh:
        for name, data in entries:
            encoded = name.encode("utf-8")
            crc = zlib.crc32(data) & 0xFFFFFFFF
            offset = fh.tell()
            # local header: 30 + name + extra
            pad = (64 - (30 + len(encoded)) % 64) % 64
            extra_field = b"\x00" * pad
            fh.write(struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, 0, 0, 0, 0,
                                 crc, len(data), len(data), len(encoded), pad))
            fh.write(encoded)
            fh.write(extra_field)
            fh.write(data)
            central.append((encoded, crc, len(data), offset, pad))

        cd_offset = fh.tell()
        for encoded, crc, size, offset, pad in central:
            fh.write(struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, 20, 20, 0, 0, 0, 0,
                                 crc, size, size, len(encoded), 0, 0, 0, 0, 0, offset))
            fh.write(encoded)
        cd_size = fh.tell() - cd_offset
        fh.write(struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, len(central), len(central),
                             cd_size, cd_offset, 0))
    print(f"  封装 {out.name}  {out.stat().st_size/1024:.0f} KB，{len(entries)} 个文件")


def collect_assets(source: Path, work: Path, stage) -> list[Path]:
    """把 usdz 包里被引用的贴图取出来，落到工作目录。"""
    work.mkdir(parents=True, exist_ok=True)
    names: set[str] = set()
    with zipfile.ZipFile(source) as z:
        for info in z.infolist():
            if info.filename.lower().endswith((".png", ".jpg", ".jpeg")):
                names.add(info.filename)
    out = []
    with zipfile.ZipFile(source) as z:
        for name in sorted(names):
            target = work / Path(name).name
            target.write_bytes(z.read(name))
            out.append(target)
    print(f"  取出贴图 {[p.name for p in out]}")
    return out


def opt_path(value: str | None):
    return Path(value) if value else None


def main() -> int:
    src = Path(sys.argv[1] if len(sys.argv) > 1 else "yinyue_skinned.usdz")
    dst = Path(sys.argv[2] if len(sys.argv) > 2 else "yinyue_skinned_fixed.usdz")
    replace_tex = opt_path(sys.argv[3] if len(sys.argv) > 3 else None)
    uv_sidecar = opt_path(sys.argv[4] if len(sys.argv) > 4 else None)
    workdir = dst.parent / "_usdz_stage"

    stage = Usd.Stage.Open(str(src))
    if uv_sidecar is not None and uv_sidecar.exists():
        apply_uv_sidecar(stage, uv_sidecar)
    fixed = fix_interpolation(stage)
    print(f"修正 {fixed} 个 primvar")

    assets = collect_assets(src, workdir, stage)

    if replace_tex is not None and assets:
        target = assets[0]
        target.write_bytes(replace_tex.read_bytes())
        print(f"  贴图替换为 {replace_tex.name}")

    # 贴图路径压成裸文件名，打包后按包根目录解析
    from pxr import Sdf, UsdShade
    for prim in stage.Traverse():
        if prim.GetTypeName() != "Shader":
            continue
        attr = prim.GetAttribute("inputs:file")
        if attr and attr.Get():
            name = Path(attr.Get().path).name
            attr.Set(Sdf.AssetPath(name))

    layer = workdir / (src.stem + ".usdc")
    stage.GetRootLayer().Export(str(layer))
    print(f"  导出 {layer.name}  {layer.stat().st_size/1024:.0f} KB")

    pack_usdz(layer, assets, dst)

    # 回读确认
    check = Usd.Stage.Open(str(dst))
    ok = True
    for prim in check.Traverse():
        if prim.GetTypeName() != "Mesh":
            continue
        api = UsdGeom.PrimvarsAPI(prim)
        for pv in api.GetPrimvars():
            if pv.GetName() == "st":
                idx_n = len(pv.GetIndices() or [])
                print(f"  回读 {prim.GetPath()} st={pv.GetInterpolation()} 值 {len(pv.Get())} 索引 {idx_n}，面角 {corners}")
                legal = (pv.GetInterpolation() != "faceVarying"
                         or len(pv.Get()) == corners
                         or idx_n == corners)
                if not legal:
                    ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
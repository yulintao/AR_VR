import Foundation
import UIKit

/// 导出前的自检。USDZ 一旦写坏，RealityKit 的反应是"什么都不显示"，
/// 真机上很难定位；所以宁可在写文件之前把可疑项全查一遍。
enum USDZValidator {

    struct Report {
        var fatal: [String] = []
        var warnings: [String] = []
        var summary: [String] = []

        var isOK: Bool { fatal.isEmpty }

        var text: String {
            (fatal.map { "✗ \($0)" } + warnings.map { "! \($0)" } + summary)
                .joined(separator: "\n")
        }
    }

    static func validate(
        mesh: DepthMeshBuilder.Result,
        rimQuadCount: Int,
        usda: String,
        texturePNG: Data
    ) -> Report {
        var report = Report()

        // 1. 网格本身
        if mesh.quads.isEmpty {
            report.fatal.append("网格为空：没有任何完整不透明的格子")
        }
        let vertexCount = mesh.positions.count
        let quadCount = mesh.quads.count / 4
        report.summary.append("正面 \(mesh.width)×\(mesh.height) 顶点 \(vertexCount)，四边形 \(quadCount)，封边 \(rimQuadCount)")

        var badIndex = 0
        var badPoint = 0
        var badUV = 0
        var badNormal = 0
        for v in mesh.quads where v < 0 || Int(v) >= vertexCount {
            badIndex += 1
        }
        for p in mesh.positions where !p.x.isFinite || !p.y.isFinite || !p.z.isFinite {
            badPoint += 1
        }
        for t in mesh.uvs where !(0...1).contains(t.x) || !(0...1).contains(t.y) {
            badUV += 1
        }
        for n in mesh.normals {
            let len = (n.x * n.x + n.y * n.y + n.z * n.z).squareRoot()
            if !len.isFinite || len < 0.5 || len > 1.5 { badNormal += 1 }
        }
        if badIndex > 0 { report.fatal.append("索引越界 \(badIndex) 处") }
        if badPoint > 0 { report.fatal.append("顶点含 NaN/Inf \(badPoint) 个") }
        if badUV > 0 { report.warnings.append("UV 超出 0..1 的顶点 \(badUV) 个（贴图会被 clamp）") }
        if badNormal > 0 { report.warnings.append("法线长度异常 \(badNormal) 个") }
        if mesh.uvs.count != vertexCount {
            report.fatal.append("UV 数量 \(mesh.uvs.count) 与顶点数 \(vertexCount) 不一致")
        }
        if mesh.normals.count != vertexCount {
            report.warnings.append("法线数量与顶点数不一致，RealityKit 会自行重算")
        }

        // 2. 尺寸是否荒唐
        if mesh.sizeY <= 0 || mesh.sizeY > 10 {
            report.fatal.append("模型高度 \(mesh.sizeY) 米不在合理范围")
        }

        // 3. USDA 文本
        let mustContain = [
            "#usda 1.0", "upAxis = \"Y\"", "point3f[] points",
            "int[] faceVertexCounts", "int[] faceVertexIndices",
            "texCoord2f[] primvars:st", "UsdPreviewSurface",
        ]
        for token in mustContain where !usda.contains(token) {
            report.fatal.append("USDA 缺少 \(token)")
        }
        if usda.contains("nan") || usda.contains("inf") {
            report.fatal.append("USDA 文本里出现 nan/inf")
        }
        if usda.utf8.count > 96 * 1024 * 1024 {
            report.warnings.append("USDA 超过 96MB，加载会很慢")
        }

        // 4. 贴图
        guard let image = UIImage(data: texturePNG), let cg = image.cgImage else {
            report.fatal.append("贴图不是可解码的图片")
            return report
        }
        if cg.width < 256 || cg.height < 256 {
            report.warnings.append("贴图只有 \(cg.width)×\(cg.height)，放大后会糊")
        }
        if texturePNG.count > 24 * 1024 * 1024 {
            report.warnings.append("贴图 \(texturePNG.count / 1024 / 1024)MB，USDZ 会偏大")
        }
        report.summary.append("贴图 \(cg.width)×\(cg.height)  \(texturePNG.count / 1024) KB")

        return report
    }
}
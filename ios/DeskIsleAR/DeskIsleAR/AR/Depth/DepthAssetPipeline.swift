import Foundation
import UIKit

/// 一条完整的"图片 → 可放置的 USDZ"流水线：
///
///   Core ML 深度估计 → Metal 生成网格 → 自写 USDA → 自封 USDZ → 落盘缓存
///
/// 只在首次启动时跑一次（结果按版本号缓存），之后直接读缓存文件，
/// 首屏不会被建模卡住。
enum DepthAssetPipeline {

    enum PipelineError: Error {
        case emptyMesh
        case encodeFailed
        case invalidGeometry(String)
    }

    /// 缓存版本号：改了网格参数就加一，旧缓存自动失效。
    private static let cacheVersion = 3

    static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("DepthAssets", isDirectory: true)
    }

    static func cachedURL(version: Int = cacheVersion) -> URL {
        cacheDirectory.appendingPathComponent("yinyue_depth_v\(version).usdz")
    }

    static func hasCache() -> Bool {
        FileManager.default.fileExists(atPath: cachedURL().path)
    }

    /// 生成并把 USDZ 写到缓存目录，返回文件 URL。
    static func build(
        image: UIImage,
        characterHeight: Float,
        targetWidth: Int = 200
    ) throws -> URL {
        try FileManager.default.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true
        )
        return try build(
            image: image,
            characterHeight: characterHeight,
            targetWidth: targetWidth,
            outputURL: cachedURL()
        )
    }

    /// 任意图片 → 任意落点，供"图片转 3D"入口复用同一套算法。
    static func build(
        image: UIImage,
        characterHeight: Float,
        targetWidth: Int,
        outputURL: URL
    ) throws -> URL {
        let estimator = try DepthAnythingEstimator()
        let depth = try estimator.estimate(from: image)
        let builder = try DepthMeshBuilder()
        let mesh = try builder.build(
            depth: depth.values,
            depthSize: (depth.width, depth.height),
            image: image,
            characterHeight: characterHeight,
            targetWidth: targetWidth
        )

        guard !mesh.quads.isEmpty else { throw PipelineError.emptyMesh }

        let front = USDAWriter.Shell(
            name: "surfaceFront",
            points: mesh.positions,
            normals: mesh.normals,
            uvs: mesh.uvs,
            quadIndices: mesh.quads,
            flipped: false
        )
        // 背面：同一张深度反着长一层，合起来是个薄壳，绕到后面不会是空的
        let back = USDAWriter.Shell(
            name: "surfaceBack",
            points: mesh.positions,
            normals: mesh.normals,
            uvs: mesh.uvs,
            quadIndices: mesh.quads,
            flipped: true
        )
        var shells = [front, back]

        // 侧面封边：不封的话侧面看是一条缝，转一圈就露馅
        let rim = builder.buildRim(
            positions: mesh.positions,
            uvs: mesh.uvs,
            quads: mesh.quads
        )
        if let rim {
            shells.append(
                USDAWriter.Shell(
                    name: "surfaceRim",
                    points: rim.points,
                    normals: rim.normals,
                    uvs: rim.uvs,
                    quadIndices: rim.quads,
                    flipped: false
                )
            )
        }

        let textureName = "surface.png"
        let usda = USDAWriter.makeDocument(
            heightMeters: mesh.sizeY,
            shells: shells,
            textureName: textureName
        )

        guard let png = image.pngData() else { throw PipelineError.encodeFailed }

        // 写文件之前先自检：索引、UV、法线、USDA 关键字段、贴图
        let report = USDZValidator.validate(
            mesh: mesh,
            rimQuadCount: (rim?.quads.count ?? 0) / 4,
            usda: usda,
            texturePNG: png
        )
        if !report.isOK {
            print("[USDZ] 自检未通过：\n\(report.text)")
            throw PipelineError.invalidGeometry(report.fatal.joined(separator: "；"))
        }
        if !report.warnings.isEmpty {
            print("[USDZ] 自检提醒：\n\(report.text)")
        }

        let usdz = try USDZPackager.package(
            rootLayerName: "yinyue_depth.usda",
            entries: [
                .init(name: "yinyue_depth.usda", data: Data(usda.utf8)),
                .init(name: textureName, data: png),
            ]
        )

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try usdz.write(to: outputURL, options: .atomic)

        let frontTriangles = mesh.quads.count / 4 * 2
        let rimTriangles = (rim?.quads.count ?? 0) / 4 * 2
        let kb = usdz.count / 1024
        print("[DepthMesh] 网格 \(mesh.width)×\(mesh.height)，三角面 \(frontTriangles + rimTriangles)，封边 \(rimTriangles / 2)，包体 \(kb) KB")
        return outputURL
    }
}
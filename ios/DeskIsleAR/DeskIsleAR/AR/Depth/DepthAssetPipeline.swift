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
    }

    /// 缓存版本号：改了网格参数就加一，旧缓存自动失效。
    private static let cacheVersion = 2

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

        let textureName = "surface.png"
        let usda = USDAWriter.makeDocument(
            heightMeters: mesh.sizeY,
            shells: [front, back],
            textureName: textureName
        )

        guard let png = image.pngData() else { throw PipelineError.encodeFailed }

        let usdz = try USDZPackager.package(
            rootLayerName: "yinyue_depth.usda",
            entries: [
                .init(name: "yinyue_depth.usda", data: Data(usda.utf8)),
                .init(name: textureName, data: png),
            ]
        )

        try FileManager.default.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true
        )
        let url = cachedURL()
        try usdz.write(to: url, options: .atomic)

        print("[DepthMesh] 网格 \(mesh.width)×\(mesh.height)，三角面 \(mesh.quads.count / 4 * 2)，包体 \(usdz.count / 1024) KB")
        return url
    }
}
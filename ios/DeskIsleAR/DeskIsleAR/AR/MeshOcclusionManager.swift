import Foundation
import UIKit
import ARKit
import RealityKit

/// 把 LiDAR 扫出来的场景网格变成遮挡体。
///
/// 做法：每个 `ARMeshAnchor` 生成一个挂着 `OcclusionMaterial` 的 `ModelEntity`，
/// 只写深度不写颜色 —— 相机画面透出来，虚拟角色被真实物体挡住的部分被深度剔除。
/// 这是 RealityKit 里做物体遮挡最省成本的方式，不需要手写深度比较。
final class MeshOcclusionManager {

    /// 网格重建很频繁（每秒数次），全部重算会掉帧。这个阈值控制最小重建间隔。
    var minInterval: TimeInterval = 0.4

    /// 调试时可打开，用线框把重建网格画出来。
    var showsWireframe: Bool = false {
        didSet { entries.values.forEach { applyMaterial(to: $0.entity) } }
    }

    private struct Entry {
        let entity: ModelEntity
        var lastVertexCount: Int
        var lastBuildTime: TimeInterval
        var lastTransform: simd_float4x4
    }

    private var entries: [UUID: Entry] = [:]

    private let occlusionMaterial = OcclusionMaterial()
    private lazy var wireframeMaterial: UnlitMaterial = {
        UnlitMaterial(color: UIColor(red: 0.35, green: 0.85, blue: 1.0, alpha: 0.18))
    }()

    // MARK: - 生命周期

    func upsert(_ anchor: ARMeshAnchor, in root: Entity) {
        let vertexCount = anchor.geometry.vertices.count
        let now = CACurrentMediaTime()

        if var entry = entries[anchor.identifier] {
            entry.entity.transform = Transform(matrix: anchor.transform)
            entry.lastTransform = anchor.transform

            let geometryChanged = vertexCount != entry.lastVertexCount
            let cooledDown = now - entry.lastBuildTime >= minInterval
            guard geometryChanged, cooledDown else {
                entries[anchor.identifier] = entry
                return
            }

            guard let mesh = Self.makeMesh(from: anchor.geometry) else { return }
            entry.entity.model?.mesh = mesh
            entry.lastVertexCount = vertexCount
            entry.lastBuildTime = now
            entries[anchor.identifier] = entry
            return
        }

        guard let mesh = Self.makeMesh(from: anchor.geometry) else { return }
        let entity = ModelEntity(mesh: mesh, materials: [occlusionMaterial])
        entity.transform = Transform(matrix: anchor.transform)
        entity.name = "lidar.mesh.\(anchor.identifier.uuidString.prefix(8))"
        applyMaterial(to: entity)

        // 遮挡体只关心深度，不参与阴影与射线检测，省一点渲染开销。
        root.addChild(entity)

        entries[anchor.identifier] = Entry(
            entity: entity,
            lastVertexCount: vertexCount,
            lastBuildTime: now,
            lastTransform: anchor.transform
        )
    }

    func remove(_ anchor: ARMeshAnchor) {
        guard let entry = entries.removeValue(forKey: anchor.identifier) else { return }
        entry.entity.removeFromParent()
    }

    func removeAll() {
        entries.values.forEach { $0.entity.removeFromParent() }
        entries.removeAll()
    }

    // MARK: - 内部

    private func applyMaterial(to entity: ModelEntity) {
        entity.model?.materials = [showsWireframe ? wireframeMaterial : occlusionMaterial]
    }

    private static func makeMesh(from geometry: ARMeshGeometry) -> MeshResource? {
        // RealityKit 没有 ARMeshGeometry → MeshResource 的直接通道，
        // 必须自己把 ARKit 的顶点/面索引读出来喂给 MeshDescriptor。
        // 遮挡只需要深度，不做法线，省一次遍历。
        let vertices = geometry.vertices
        var positions = [SIMD3<Float>]()
        positions.reserveCapacity(vertices.count)
        for index in 0..<vertices.count {
            let pointer = vertices.buffer.contents()
                .advanced(by: vertices.offset + vertices.stride * index)
            positions.append(pointer.assumingMemoryBound(to: SIMD3<Float>.self).pointee)
        }

        let faces = geometry.faces
        let indexCount = faces.count * faces.indexCountPerPrimitive
        var indices = [UInt32]()
        indices.reserveCapacity(indexCount)

        // ARGeometryElement 只给 buffer + bytesPerIndex，没有 offset/stride 概念，
        // 索引是紧排的，直接按元素宽度读。
        let raw = faces.buffer.contents()
        if faces.bytesPerIndex == 4 {
            let pointer = raw.assumingMemoryBound(to: UInt32.self)
            for index in 0..<indexCount {
                indices.append(pointer[index])
            }
        } else {
            let pointer = raw.assumingMemoryBound(to: UInt16.self)
            for index in 0..<indexCount {
                indices.append(UInt32(pointer[index]))
            }
        }

        var descriptor = MeshDescriptor(name: "lidar.mesh")
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.primitives = .triangles(indices)

        do {
            return try MeshResource.generate(from: [descriptor])
        } catch {
            print("[MeshOcclusion] 网格转换失败: \(error)")
            return nil
        }
    }
}
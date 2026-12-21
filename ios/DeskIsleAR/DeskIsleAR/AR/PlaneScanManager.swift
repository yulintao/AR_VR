import Foundation
import ARKit
import RealityKit
import UIKit

/// 平面扫描可视化：把 ARKit 识别到的水平面画成半透明青色薄片，
/// 让用户明确看到"扫到了哪块桌面"，点击该区域即可放置角色。
@MainActor
final class PlaneScanManager {

    private struct Entry {
        let entity: ModelEntity
        var center: SIMD3<Float>
        var extent: SIMD2<Float>
        /// 平面自身的世界变换。水平面也可能绕 Y 旋转，不能只按世界 X/Z 判定。
        var transform: simd_float4x4
    }

    /// 是否正在显示扫描网格（只在扫描放置模式下显示）。
    var showsPlanes: Bool = false {
        didSet { entries.values.forEach { $0.entity.isEnabled = showsPlanes } }
    }

    private var entries: [UUID: Entry] = [:]
    private let material = UnlitMaterial(
        color: UIColor(red: 0.29, green: 0.80, blue: 0.66, alpha: 0.30)
    )

    /// 已识别的水平面数量（供 HUD 提示）。
    var horizontalPlaneCount: Int { entries.count }

    /// 世界坐标点是否落在任一已识别水平面的范围内（按平面自身坐标判定）。
    func contains(_ point: SIMD3<Float>, tolerance: Float = 0.04) -> Bool {
        entries.values.contains { entry in
            let local = simd_mul(simd_inverse(entry.transform),
                                 SIMD4<Float>(point.x, point.y, point.z, 1))
            return abs(local.x) <= entry.extent.x / 2 + tolerance
                && abs(local.z) <= entry.extent.y / 2 + tolerance
        }
    }

    /// 用相机射线与已识别平面精确求交：返回用户手指真正点到的桌面位置。
    /// 不用 ARView.raycast 的"最近平面"结果，避免点到别的平面或估算面上。
    func hitTest(origin: SIMD3<Float>, direction: SIMD3<Float>) -> SIMD3<Float>? {
        var bestT: Float = .greatestFiniteMagnitude
        var bestPoint: SIMD3<Float>?
        for entry in entries.values {
            let col1 = entry.transform.columns.1
            let normal = SIMD3<Float>(col1.x, col1.y, col1.z)
            let denom = simd_dot(direction, normal)
            guard abs(denom) > 1e-4 else { continue }

            let t = simd_dot(entry.center - origin, normal) / denom
            guard t > 0.05, t < 5.0, t < bestT else { continue }

            let point = origin + direction * t
            let local = simd_mul(simd_inverse(entry.transform),
                                 SIMD4<Float>(point.x, point.y, point.z, 1))
            guard abs(local.x) <= entry.extent.x / 2 + 0.01,
                  abs(local.z) <= entry.extent.y / 2 + 0.01 else { continue }

            bestT = t
            bestPoint = point
        }
        return bestPoint
    }

    // MARK: - 生命周期

    func upsert(_ anchor: ARPlaneAnchor, in root: Entity) {
        // 只显示水平面：桌面/地面才是角色该站的地方。
        guard anchor.alignment == .horizontal else { return }

        let center = anchor.transform.translation
        let extent = SIMD2<Float>(anchor.planeExtent.width, anchor.planeExtent.height)

        if var entry = entries[anchor.identifier] {
            // 平面范围会随着扫描扩大，更新网格尺寸与位置。
            entry.entity.model?.mesh = Self.makeMesh(width: extent.x, depth: extent.y)
            entry.entity.transform = Transform(matrix: anchor.transform)
            entry.center = center
            entry.extent = extent
            entry.transform = anchor.transform
            entries[anchor.identifier] = entry
            return
        }

        let entity = ModelEntity(
            mesh: Self.makeMesh(width: extent.x, depth: extent.y),
            materials: [material]
        )
        entity.name = "plane.scan.\(anchor.identifier.uuidString.prefix(8))"
        entity.transform = Transform(matrix: anchor.transform)
        entity.isEnabled = showsPlanes
        root.addChild(entity)
        entries[anchor.identifier] = Entry(entity: entity, center: center, extent: extent,
                                           transform: anchor.transform)
    }

    func remove(_ anchor: ARPlaneAnchor) {
        guard let entry = entries.removeValue(forKey: anchor.identifier) else { return }
        entry.entity.removeFromParent()
    }

    func removeAll() {
        entries.values.forEach { $0.entity.removeFromParent() }
        entries.removeAll()
    }

    /// 截图测试用：非 AR 模式下没有真实平面锚点，手动放一块模拟平面验证可视化。
    func addSimulatedPlane(in root: Entity, center: SIMD3<Float>, size: SIMD2<Float>) {
        let entity = ModelEntity(
            mesh: Self.makeMesh(width: size.x, depth: size.y),
            materials: [material]
        )
        entity.name = "plane.scan.simulated"
        entity.position = center
        entity.isEnabled = showsPlanes
        root.addChild(entity)
        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4<Float>(center.x, center.y, center.z, 1)
        entries[UUID()] = Entry(entity: entity, center: center, extent: size,
                                transform: transform)
    }

    // MARK: - 内部

    private static func makeMesh(width: Float, depth: Float) -> MeshResource {
        // 给一个最小尺寸，避免刚识别时 extent 为 0 导致网格退化。
        .generatePlane(width: max(width, 0.02), depth: max(depth, 0.02))
    }
}

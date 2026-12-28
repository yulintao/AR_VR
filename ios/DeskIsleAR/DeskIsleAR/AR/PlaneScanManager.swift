import Foundation
import ARKit
import RealityKit
import UIKit

/// 平面扫描可视化：把 ARKit 识别到的水平面画成青色圆盘，
/// 并用一个跟随手指的「落点圆盘」精确指示角色会放在哪里。
@MainActor
final class PlaneScanManager {

    private struct Entry {
        let entity: ModelEntity
        var center: SIMD3<Float>
        var extent: SIMD2<Float>
        /// 平面自身的世界变换。水平面也可能绕 Y 旋转，不能只按世界 X/Z 判定。
        var transform: simd_float4x4
        /// ARKit 语义分类（.floor / .table 等）：真机上先认出桌面、还没认出地面时，
        /// 仅靠「最低水平面」会把沙滩放在桌面上，必须优先使用 .floor 分类。
        var classification: ARPlaneAnchor.Classification = []
    }

    /// 是否显示已识别平面的大青色圆盘（只在扫描放置模式下显示）。
    var showsPlanes: Bool = false {
        didSet { entries.values.forEach { $0.entity.isEnabled = showsPlanes } }
    }

    /// 是否允许显示指尖/手指落点的小圆盘。
    /// 与 showsPlanes 解耦：手势放置只需要小圆盘，不需要旧的大平面圆盘。
    var showsReticle: Bool = false {
        didSet { if !showsReticle { hideReticle() } }
    }

    private var entries: [UUID: Entry] = [:]
    private let material = UnlitMaterial(
        color: UIColor(red: 0.29, green: 0.80, blue: 0.66, alpha: 0.22)
    )

    // MARK: - 落点圆盘（reticle）
    /// 一个亮色圆环 + 中心实心小圆，跟随手指射线在已识别平面上的落点。
    private weak var reticleRoot: Entity?
    private var reticleRing: ModelEntity?
    private var reticleCore: ModelEntity?
    private let reticleRadius: Float = 0.055   // 角色脚底占地直径约 11 cm，和角色比例匹配
    private let ringMaterial = UnlitMaterial(
        color: UIColor(red: 0.36, green: 0.95, blue: 0.78, alpha: 0.90)
    )
    private let coreMaterial = UnlitMaterial(
        color: UIColor(red: 0.36, green: 0.95, blue: 0.78, alpha: 0.35)
    )

    /// 已识别的水平面数量（供 HUD 提示）。
    var horizontalPlaneCount: Int { entries.count }

    /// 已识别水平面中最接近地面的高度（世界 Y），用于把大沙滩贴到真实地面，
    /// 而不是悬在桌面/角色当前高度上。
    /// - 过滤太小的平面，避免手掌/小物件误检被当成地面；
    /// - 取最低高度 4 cm 内的平面簇，在簇内优先选离参考点最近的地面，
    ///   避免同一地面被 ARKit 拆成多块时选到远处那块的高度。
    /// - 完全没扫到平面时返回 nil，调用方保持原高度，不做无依据的下移。
    /// ARKit 明确分类为地面的水平面高度（世界 Y）。
    /// 真机对着桌面时，ARKit 往往先给 .table 平面而尚未给出 .floor；
    /// 此时最低水平面是桌面高度，直接拿来放沙滩就会「悬在桌上/太高」。
    /// 有明确 .floor 分类时优先用它的高度，其余情况返回 nil 交给估算地面兜底。
    var floorPlaneHeight: Float? {
        let floors = entries.values.filter { $0.classification.contains(.floor) }
        return floors.min { $0.center.y < $1.center.y }?.center.y
    }

    /// 是否已经由 ARKit 明确识别出地面平面。
    var hasFloorPlane: Bool {
        entries.values.contains { $0.classification.contains(.floor) }
    }

    func groundPlaneHeight(near horizontal: SIMD2<Float>? = nil) -> Float? {
        let usable = entries.values.filter { max($0.extent.x, $0.extent.y) >= 0.25 }
        let source = usable.isEmpty ? Array(entries.values) : usable
        guard let lowest = source.map(\.center.y).min() else { return nil }
        let floorCluster = source.filter { $0.center.y <= lowest + 0.04 }
        if let horizontal, floorCluster.count > 1 {
            return floorCluster.min { a, b in
                let ax = a.center.x - horizontal.x, az = a.center.z - horizontal.y
                let bx = b.center.x - horizontal.x, bz = b.center.z - horizontal.y
                let da = ax * ax + az * az
                let db = bx * bx + bz * bz
                return da < db
            }?.center.y
        }
        return floorCluster.min { $0.center.y < $1.center.y }?.center.y
    }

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
            guard t > 0.05, t < 8.0, t < bestT else { continue }

            let point = origin + direction * t
            let local = simd_mul(simd_inverse(entry.transform),
                                 SIMD4<Float>(point.x, point.y, point.z, 1))
            guard abs(local.x) <= entry.extent.x / 2 + 0.06,
                  abs(local.z) <= entry.extent.y / 2 + 0.06 else { continue }

            bestT = t
            bestPoint = point
        }
        return bestPoint
    }

    // MARK: - 落点圆盘

    /// 把落点圆盘移动到指定世界坐标。传 nil 或不可放置就隐藏。
    func updateReticle(to point: SIMD3<Float>?, valid: Bool = true, in root: Entity) {
        guard showsReticle, let point, valid else {
            hideReticle()
            return
        }
        if reticleRoot == nil {
            let anchor = AnchorEntity(world: .zero)
            anchor.name = "plane.scan.reticle"
            let ring = ModelEntity(mesh: Self.makeRing(inner: reticleRadius - 0.004,
                                                       outer: reticleRadius),
                                   materials: [ringMaterial])
            ring.name = "plane.scan.reticle.ring"
            let core = ModelEntity(mesh: Self.makeDisc(radius: reticleRadius - 0.005),
                                   materials: [coreMaterial])
            core.name = "plane.scan.reticle.core"
            anchor.addChild(ring)
            anchor.addChild(core)
            root.addChild(anchor)
            reticleRoot = anchor
            reticleRing = ring
            reticleCore = core
        }
        // 抬高 1.5 mm，避免和平面圆盘 z-fighting。
        reticleRoot?.position = point + SIMD3<Float>(0, 0.0015, 0)
        reticleRoot?.isEnabled = true
    }

    func hideReticle() {
        reticleRoot?.isEnabled = false
    }

    /// 有平面却没有手指落点时，把圆盘放在第一块平面的中心，给用户一个明确起点。
    func showDefaultReticle(in root: Entity) {
        guard let first = entries.values.first else { return }
        updateReticle(to: first.center, valid: true, in: root)
    }

    // MARK: - 生命周期

    func upsert(_ anchor: ARPlaneAnchor, in root: Entity) {
        // 只显示水平面：桌面/地面才是角色该站的地方。
        guard anchor.alignment == .horizontal else { return }

        let center = anchor.transform.translation
        let extent = SIMD2<Float>(anchor.planeExtent.width, anchor.planeExtent.height)

        if var entry = entries[anchor.identifier] {
            // 平面范围会随着扫描扩大，更新圆盘尺寸与位置。
            entry.entity.model?.mesh = Self.makeDisc(radius: Self.discRadius(extent))
            entry.entity.transform = Transform(matrix: anchor.transform)
            entry.center = center
            entry.extent = extent
            entry.transform = anchor.transform
            entry.classification = anchor.classification
            entries[anchor.identifier] = entry
            return
        }

        let entity = ModelEntity(
            mesh: Self.makeDisc(radius: Self.discRadius(extent)),
            materials: [material]
        )
        entity.name = "plane.scan.\(anchor.identifier.uuidString.prefix(8))"
        entity.transform = Transform(matrix: anchor.transform)
        entity.isEnabled = showsPlanes
        root.addChild(entity)
        entries[anchor.identifier] = Entry(entity: entity, center: center, extent: extent,
                                           transform: anchor.transform,
                                           classification: anchor.classification)
    }

    func remove(_ anchor: ARPlaneAnchor) {
        guard let entry = entries.removeValue(forKey: anchor.identifier) else { return }
        entry.entity.removeFromParent()
    }

    func removeAll() {
        entries.values.forEach { $0.entity.removeFromParent() }
        entries.removeAll()
        reticleRoot?.removeFromParent()
        reticleRoot = nil
        reticleRing = nil
        reticleCore = nil
    }

    /// 截图测试用：非 AR 模式下没有真实平面锚点，手动放一块模拟平面验证可视化。
    func addSimulatedPlane(in root: Entity, center: SIMD3<Float>, size: SIMD2<Float>) {
        let entity = ModelEntity(
            mesh: Self.makeDisc(radius: Self.discRadius(size)),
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

    /// 圆盘取平面的内切圆，保证整块圆盘都落在已识别平面内。
    private static func discRadius(_ extent: SIMD2<Float>) -> Float {
        max(min(extent.x, extent.y) * 0.45, 0.02)
    }

    /// 用三角扇生成水平圆盘（XZ 平面，法线朝 +Y），不依赖 iOS 18 的 generateCylinder。
    private static func makeDisc(radius: Float, segments: Int = 48) -> MeshResource {
        var vertices: [SIMD3<Float>] = [.zero]
        for i in 0..<segments {
            let angle = Float(i) / Float(segments) * 2 * .pi
            vertices.append(SIMD3<Float>(cos(angle) * radius, 0, sin(angle) * radius))
        }
        var indices: [UInt32] = []
        for i in 0..<segments {
            let next = (i + 1) % segments + 1
            // (0, next, i) 让法线朝 +Y，从上方俯视可见。
            indices.append(0)
            indices.append(UInt32(next))
            indices.append(UInt32(i + 1))
        }
        return Self.buildMesh(vertices: vertices, indices: indices)
    }

    /// 生成圆环（内半径到外半径之间的一圈），作为落点圆盘的高亮边框。
    private static func makeRing(inner: Float, outer: Float, segments: Int = 48) -> MeshResource {
        var vertices: [SIMD3<Float>] = []
        for i in 0..<segments {
            let angle = Float(i) / Float(segments) * 2 * .pi
            let c = cos(angle), s = sin(angle)
            vertices.append(SIMD3<Float>(c * inner, 0, s * inner))
            vertices.append(SIMD3<Float>(c * outer, 0, s * outer))
        }
        var indices: [UInt32] = []
        for i in 0..<segments {
            let cur = i * 2
            let next = ((i + 1) % segments) * 2
            indices.append(UInt32(cur))
            indices.append(UInt32(next + 1))
            indices.append(UInt32(cur + 1))
            indices.append(UInt32(cur))
            indices.append(UInt32(next))
            indices.append(UInt32(next + 1))
        }
        return Self.buildMesh(vertices: vertices, indices: indices)
    }

    /// 用 MeshDescriptor 组装自定义网格（稳定的 RealityKit API，各 iOS 版本一致）。
    private static func buildMesh(vertices: [SIMD3<Float>], indices: [UInt32]) -> MeshResource {
        var descriptor = MeshDescriptor()
        descriptor.positions = MeshBuffers.Positions(vertices)
        descriptor.primitives = .triangles(indices)
        return try! MeshResource.generate(from: [descriptor])
    }
}

import Foundation
import ARKit
import RealityKit

/// 点哪儿放哪儿。
///
/// 查询顺序是有讲究的：LiDAR 机型上 `existingPlaneGeometry` 来自已重建的真实平面，
/// 放上去不会漂；`estimatedPlane` 是纯推断，抬手一会儿角色就滑走。
/// 所以有真平面就绝不用推断平面，两者都没有时退回屏幕中心前方 40 cm 兜底。
struct PlacementController {

    enum Surface: String {
        case existingPlane = "已识别平面"
        case estimatedPlane = "估算平面"
        case fallback = "屏幕前方兜底"
    }

    struct Placement {
        let transform: simd_float4x4
        let surface: Surface
        let distance: Float
    }

    /// 判定“点到了桌面上”的容差：点在桌面边缘外一点点也算，避免用户戳半天没反应。
    var horizontalTolerance: Float = 0.05

    func placement(at point: CGPoint, in arView: ARView) -> Placement? {
        let results = arView.raycast(
            from: point,
            allowing: .existingPlaneGeometry,
            alignment: .any
        )
        if let first = results.first {
            return Placement(
                transform: snapped(first.worldTransform, in: arView),
                surface: .existingPlane,
                distance: simd_length(first.worldTransform.translation - arView.cameraTransform.translation)
            )
        }

        let estimated = arView.raycast(
            from: point,
            allowing: .estimatedPlane,
            alignment: .horizontal
        )
        if let first = estimated.first {
            return Placement(
                transform: snapped(first.worldTransform, in: arView),
                surface: .estimatedPlane,
                distance: simd_length(first.worldTransform.translation - arView.cameraTransform.translation)
            )
        }

        guard let frame = arView.session.currentFrame else { return nil }
        let camera = frame.camera.transform
        let forward = -SIMD3<Float>(camera.columns.2.x, camera.columns.2.y, camera.columns.2.z)
        var flat = SIMD3<Float>(forward.x, 0, forward.z)
        if simd_length(flat) < 0.001 { flat = SIMD3<Float>(0, 0, -1) }
        let position = camera.translation + normalize(flat) * 0.4
        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4<Float>(position.x, max(position.y, 0), position.z, 1)
        return Placement(transform: transform, surface: .fallback, distance: 0.4)
    }

    /// 让角色的朝向对准用户，而不是沿用平面的随机朝向。
    static func facingCamera(
        base transform: simd_float4x4,
        camera cameraTransform: simd_float4x4,
        modelOffset: Float
    ) -> simd_float4x4 {
        let origin = transform.translation
        let camera = cameraTransform.translation
        let yaw = atan2(camera.x - origin.x, camera.z - origin.z) + modelOffset
        var result = simd_float4x4(simd_quatf(angle: yaw, axis: [0, 1, 0]))
        result.columns.3 = transform.columns.3
        return result
    }

    // MARK: - 内部

    /// 把锚点吸附到附近最高的已识别平面，防止 LiDAR 网格抖动导致角色陷进桌子里。
    private func snapped(_ transform: simd_float4x4, in arView: ARView) -> simd_float4x4 {
        var result = transform
        guard let frame = arView.session.currentFrame else { return result }
        let position = transform.translation

        var bestY = position.y
        for anchor in frame.anchors {
            guard let plane = anchor as? ARPlaneAnchor,
                  plane.alignment == .horizontal else { continue }
            let center = plane.transform.translation
            let dx = position.x - center.x
            let dz = position.z - center.z
            let extent = plane.planeExtent
            let insideX = abs(dx) <= extent.width / 2 + horizontalTolerance
            let insideZ = abs(dz) <= extent.height / 2 + horizontalTolerance
            guard insideX, insideZ else { continue }
            let planeY = plane.transform.translation.y
            if planeY > bestY - 0.12 && abs(planeY - position.y) < 0.12 {
                bestY = max(bestY, planeY)
            }
        }

        result.columns.3.y = bestY
        return result
    }
}

extension simd_float4x4 {
    var translation: SIMD3<Float> {
        SIMD3<Float>(columns.3.x, columns.3.y, columns.3.z)
    }
}
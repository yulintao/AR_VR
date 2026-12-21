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
        return virtualPlacement(at: point, in: arView, frame: frame)
    }

    /// 没有识别到平面时，依然按手指点位放人：
    /// 从屏幕点反投影一条射线，与"相机下方 25 cm 的虚拟桌面"求交。
    /// 这样无需举着手机扫来扫去，点哪儿角色就站哪儿。
    private func virtualPlacement(at point: CGPoint, in arView: ARView, frame: ARFrame) -> Placement {
        let camera = frame.camera.transform
        let size = arView.bounds.size
        let w = max(size.width, 1)
        let h = max(size.height, 1)
        let ndc = SIMD4<Float>(
            Float(point.x / w) * 2 - 1,
            1 - Float(point.y / h) * 2,
            -1,
            1
        )
        let inverseProjection = simd_inverse(frame.camera.projectionMatrix)
        var cameraPoint = simd_mul(inverseProjection, ndc)
        cameraPoint /= cameraPoint.w

        let dirCamera = SIMD3<Float>(cameraPoint.x, cameraPoint.y, cameraPoint.z)
        let dirWorld = SIMD3<Float>(
            camera.columns.0.x * dirCamera.x + camera.columns.1.x * dirCamera.y + camera.columns.2.x * dirCamera.z,
            camera.columns.0.y * dirCamera.x + camera.columns.1.y * dirCamera.y + camera.columns.2.y * dirCamera.z,
            camera.columns.0.z * dirCamera.x + camera.columns.1.z * dirCamera.y + camera.columns.2.z * dirCamera.z
        )
        let direction = simd_length(dirWorld) > 0.0001 ? simd_normalize(dirWorld) : SIMD3<Float>(0, 0, -1)

        let eye = camera.translation
        let tableY = eye.y - 0.25
        let position: SIMD3<Float>
        let distance: Float

        if direction.y < -0.05 {
            let t = (tableY - eye.y) / direction.y
            distance = min(max(t, 0.15), 3.0)
            position = eye + direction * distance
        } else {
            // 点在屏幕上半部（射线朝上）时没有交点：退到正前方 0.5 m 的桌面高度。
            var forward = SIMD3<Float>(-camera.columns.2.x, 0, -camera.columns.2.z)
            if simd_length(forward) < 0.001 { forward = SIMD3<Float>(0, 0, -1) }
            forward = simd_normalize(forward)
            distance = 0.5
            position = SIMD3<Float>(
                eye.x + forward.x * distance,
                tableY,
                eye.z + forward.z * distance
            )
        }

        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4<Float>(position.x, position.y, position.z, 1)
        return Placement(transform: transform, surface: .fallback, distance: distance)
    }

    /// 平面扫描放置专用：只接受真实识别到的水平面，不用估算面/虚拟兜底。
    /// 扫描模式下必须踩在已识别的桌面上才能放人，否则提示继续扫描。
    func placementOnDetectedPlane(at point: CGPoint, in arView: ARView) -> Placement? {
        let results = arView.raycast(
            from: point,
            allowing: .existingPlaneGeometry,
            alignment: .horizontal
        )
        guard let first = results.first else { return nil }
        return Placement(
            transform: snapped(first.worldTransform, in: arView),
            surface: .existingPlane,
            distance: simd_length(first.worldTransform.translation - arView.cameraTransform.translation)
        )
    }

    /// 手势落点：优先 ARKit 精确内参命中的水平面（桌面/地面通吃），
    /// 再退到估算平面，最后退到虚拟桌面。保证圆盘始终跟随指尖、指向更准。
    func gestureHit(at point: CGPoint, in arView: ARView?) -> SIMD3<Float>? {
        guard let arView else { return nil }
        if let first = arView.raycast(
            from: point,
            allowing: .existingPlaneGeometry,
            alignment: .horizontal
        ).first {
            return first.worldTransform.translation
        }
        if let first = arView.raycast(
            from: point,
            allowing: .estimatedPlane,
            alignment: .horizontal
        ).first {
            return first.worldTransform.translation
        }
        guard let frame = arView.session.currentFrame else { return nil }
        return virtualPlacement(at: point, in: arView, frame: frame).transform.translation
    }

    /// 屏幕点 -> 相机射线。供扫描放置与路线投影共用，
    /// 保证"手指点哪里"和"世界命中哪里"是同一条射线。
    func cameraRay(at point: CGPoint, in arView: ARView) -> (origin: SIMD3<Float>, direction: SIMD3<Float>)? {
        guard let frame = arView.session.currentFrame else { return nil }
        let camera = frame.camera.transform
        let size = arView.bounds.size
        let w = max(size.width, 1)
        let h = max(size.height, 1)
        let ndc = SIMD4<Float>(
            Float(point.x / w) * 2 - 1,
            1 - Float(point.y / h) * 2,
            -1,
            1
        )
        var cameraPoint = simd_mul(simd_inverse(frame.camera.projectionMatrix), ndc)
        guard abs(cameraPoint.w) > 0.000001 else { return nil }
        cameraPoint /= cameraPoint.w

        let dirCamera = SIMD3<Float>(cameraPoint.x, cameraPoint.y, cameraPoint.z)
        let col0 = camera.columns.0
        let col1 = camera.columns.1
        let col2 = camera.columns.2
        let dirWorld = SIMD3<Float>(
            col0.x * dirCamera.x + col1.x * dirCamera.y + col2.x * dirCamera.z,
            col0.y * dirCamera.x + col1.y * dirCamera.y + col2.y * dirCamera.z,
            col0.z * dirCamera.x + col1.z * dirCamera.y + col2.z * dirCamera.z
        )
        guard simd_length(dirWorld) > 0.0001 else { return nil }
        let col3 = camera.columns.3
        return (SIMD3<Float>(col3.x, col3.y, col3.z), simd_normalize(dirWorld))
    }

    /// 扫描放置专用：直接用手指射线与已识别平面的交点，不做任何平面吸附。
    func placement(onPlaneAt point: SIMD3<Float>, in arView: ARView) -> Placement {
        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4<Float>(point.x, point.y, point.z, 1)
        return Placement(
            transform: transform,
            surface: .existingPlane,
            distance: simd_length(point - arView.cameraTransform.translation)
        )
    }

    /// 画路线专用：把屏幕上的点精确投到角色脚下的水平面。
    ///
    /// 不用 `raycast` 的平面吸附：那会把路点吸到最近的墙面/别的平面上，
    /// 再用 `eye.y - 0.25` 猜桌面高度更会让路点浮在桌面上方半米。
    /// 这里直接用相机投影矩阵反算射线，与用户手指点位求交，
    /// 所以绿点必然出现在手指点的位置，角色也会沿着这条线走。
    func routePoint(at point: CGPoint, in arView: ARView, planeY: Float) -> SIMD3<Float>? {
        guard let frame = arView.session.currentFrame else { return nil }
        let camera = frame.camera.transform
        let size = arView.bounds.size
        let w = max(size.width, 1)
        let h = max(size.height, 1)
        let ndc = SIMD4<Float>(
            Float(point.x / w) * 2 - 1,
            1 - Float(point.y / h) * 2,
            -1,
            1
        )
        var cameraPoint = simd_mul(simd_inverse(frame.camera.projectionMatrix), ndc)
        guard abs(cameraPoint.w) > 0.000001 else { return nil }
        cameraPoint /= cameraPoint.w

        let dirCamera = SIMD3<Float>(cameraPoint.x, cameraPoint.y, cameraPoint.z)
        let col0 = camera.columns.0
        let col1 = camera.columns.1
        let col2 = camera.columns.2
        let dirWorld = SIMD3<Float>(
            col0.x * dirCamera.x + col1.x * dirCamera.y + col2.x * dirCamera.z,
            col0.y * dirCamera.x + col1.y * dirCamera.y + col2.y * dirCamera.z,
            col0.z * dirCamera.x + col1.z * dirCamera.y + col2.z * dirCamera.z
        )
        guard simd_length(dirWorld) > 0.0001 else { return nil }
        let direction = simd_normalize(dirWorld)

        // 手指点在屏幕上半部时射线朝上，和水平面没有交点。
        guard direction.y < -0.01 else { return nil }
        let eye = camera.translation
        let t = (planeY - eye.y) / direction.y
        guard t > 0.05, t < 5.0 else { return nil }
        var world = eye + direction * t

        // ARKit 的 projectionMatrix 面向摄像头图像，RealityKit 的渲染相机还要考虑
        // ARView 的实际画幅。两者略有出入时，绿点会偏离手指，角色也就"不按路线走"。
        // 用渲染相机自己的 project() 做两次牛顿迭代，把世界点校准到手指像素上。
        let cam = arView.cameraTransform.matrix
        var right = SIMD3<Float>(cam.columns.0.x, 0, cam.columns.0.z)
        var forward = SIMD3<Float>(-cam.columns.2.x, 0, -cam.columns.2.z)
        if simd_length(right) > 0.001 { right = simd_normalize(right) }
        else { right = SIMD3<Float>(1, 0, 0) }
        if simd_length(forward) > 0.001 { forward = simd_normalize(forward) }
        else { forward = SIMD3<Float>(0, 0, -1) }

        let probe: Float = 0.01
        for _ in 0..<2 {
            guard let base = arView.project(world),
                  let px = arView.project(world + right * probe),
                  let pz = arView.project(world + forward * probe) else { break }
            let ex = Float(point.x) - Float(base.x)
            let ey = Float(point.y) - Float(base.y)
            if hypot(ex, ey) < 0.5 { break }

            let j11 = (Float(px.x) - Float(base.x)) / probe
            let j21 = (Float(px.y) - Float(base.y)) / probe
            let j12 = (Float(pz.x) - Float(base.x)) / probe
            let j22 = (Float(pz.y) - Float(base.y)) / probe
            let det = j11 * j22 - j12 * j21
            guard abs(det) > 1e-6 else { break }

            let dx = (ex * j22 - ey * j12) / det
            let dz = (ey * j11 - ex * j21) / det
            world += right * dx + forward * dz
            world.y = planeY
        }
        return world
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
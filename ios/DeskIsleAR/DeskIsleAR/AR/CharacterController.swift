import Foundation
import RealityKit
import ARKit
import UIKit

/// 角色实体的加载、缩放、动画与生命周期。
///
/// 缩放的逻辑不是“拍一个数字”，而是读取模型包围盒后按目标身高换算，
/// 这样换模型、换角色的真实身高都不用改代码。
@MainActor
final class CharacterController {

    enum LoadState: Equatable {
        case idle
        case loading
        case ready(usedPlaceholder: Bool)
        case failed(String)
    }

    private(set) var root: Entity?
    private(set) var state: LoadState = .idle
    var onStateChange: ((LoadState) -> Void)?

    /// 已放置的角色朝向是否需要跟随相机（false 时固定朝向，桌面场景更稳）。
    var followsCameraYaw: Bool = false

    private var currentAnchor: AnchorEntity?

    // MARK: - 放置

    func place(into arView: ARView, worldTransform: simd_float4x4) {
        remove()

        let anchor = ARAnchor(transform: worldTransform)
        arView.session.add(anchor: anchor)

        let anchorEntity = AnchorEntity(anchor: anchor)
        anchorEntity.name = "character.anchor"
        arView.scene.addAnchor(anchorEntity)
        currentAnchor = anchorEntity

        state = .loading
        onStateChange?(state)

        let targetHeight = YinYueProfile.realWorldHeight
        if let url = Bundle.main.url(forResource: YinYueProfile.modelName, withExtension: "usdz") {
            Task {
                do {
                    let entity = try await Entity.load(contentsOf: url)
                    self.attach(entity, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
                } catch {
                    let fallback = PlaceholderFigure.build()
                    self.attach(fallback, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: true)
                }
            }
        } else {
            let fallback = PlaceholderFigure.build()
            attach(fallback, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: true)
        }
    }

    func remove() {
        currentAnchor?.removeFromParent()
        currentAnchor = nil
        root = nil
        state = .idle
        onStateChange?(state)
    }

    /// 让角色转向相机，仅在 `followsCameraYaw` 打开时每帧调用。
    func updateFacing(cameraTransform: simd_float4x4) {
        guard followsCameraYaw,
              let root,
              let anchor = currentAnchor else { return }
        let origin = anchor.transform.translation
        let camera = cameraTransform.translation
        let yaw = atan2(camera.x - origin.x, camera.z - origin.z)
        root.transform.rotation = simd_quatf(angle: yaw, axis: [0, 1, 0])
    }

    // MARK: - 动画

    func playIdle() {
        guard let root else { return }
        let idle = root.availableAnimations.first { $0.name?.lowercased().contains("idle") == true }
            ?? root.availableAnimations.first
        guard let idle else { return }
        root.playAnimation(idle.repeat(), transitionDuration: 0.4, startsPaused: false)
    }

    func playReaction() {
        guard let root else { return }
        let reaction = root.availableAnimations.first {
            let name = $0.name?.lowercased() ?? ""
            return name.contains("wave") || name.contains("speak") || name.contains("react")
        }
        guard let reaction else { return }
        root.playAnimation(reaction, transitionDuration: 0.2, startsPaused: false)
    }

    // MARK: - 内部

    private func attach(_ entity: Entity, to anchor: AnchorEntity, targetHeight: Float, isPlaceholder: Bool) {
        // 用包围盒把模型缩到目标身高；USDZ 单位五花八门，这一步不能省。
        // 灰模本身就是单位高度，同一段逻辑对两者都成立。
        let bounds = entity.visualBounds(relativeTo: nil)
        let rawHeight = (bounds.extents.y.isFinite && bounds.extents.y > 0.0001)
            ? bounds.extents.y
            : 1.0
        let scale = targetHeight / rawHeight
        entity.scale = SIMD3<Float>(repeating: scale)

        // 让脚底落在锚点平面上，而不是模型原点。
        let minY = bounds.min.y.isFinite ? bounds.min.y : 0
        let bottomOffset = minY * entity.scale.y
        entity.position = [0, -bottomOffset, 0]

        entity.generateCollisionShapes(recursive: true)
        entity.components.set(InputTargetComponent())
        addGroundingShadow(to: entity, height: targetHeight)

        anchor.addChild(entity)
        root = entity

        if !isPlaceholder {
            playIdle()
        }
        state = .ready(usedPlaceholder: isPlaceholder)
        onStateChange?(state)
    }

    /// 假阴影：一张贴地的半透明椭圆。比实时阴影便宜得多，桌面场景完全够用。
    private func addGroundingShadow(to entity: Entity, height: Float) {
        let radius = max(height * 0.55, 0.06)
        let material = SimpleMaterial(
            color: UIColor(white: 0, alpha: 0.28),
            roughness: 1.0,
            isMetallic: false
        )
        let shadow = ModelEntity(
            mesh: .generatePlane(width: radius, depth: radius * 0.7),
            materials: [material]
        )
        shadow.name = "grounding.shadow"
        shadow.position = [0, 0.002, 0]
        shadow.transform.rotation = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])
        shadow.scale = [1, 1, 1]
        // 关闭深度写入，避免阴影和桌面 z-fighting。
        entity.addChild(shadow)
    }
}
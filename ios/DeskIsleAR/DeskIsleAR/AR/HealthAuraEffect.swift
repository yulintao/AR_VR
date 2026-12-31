import Foundation
import RealityKit
import UIKit

/// Apple Health 驱动的 3D 地面光环，补足「看得见」的健康反馈：
/// - `.breathing`：正念 / 静一静 / 夜间休息时按角色呼吸周期缓慢伸缩的引导光环；
/// - `.energy`：运动完成庆祝时的暖色扩散光晕；
/// - `.milestone`：步数里程碑的一次性脉冲光环。
///
/// 只读取 HealthCharacterState 的节奏与暖度，不接触健康原始数值，也不参与任何网络链路。
@MainActor
final class HealthAuraEffect {
    enum Mode: Equatable {
        case off
        case breathing
        case energy
        case milestone
    }

    private(set) var mode: Mode = .off
    private var anchor: AnchorEntity?
    private var disc: ModelEntity?
    private var timer: Timer?
    private var elapsed: Float = 0
    private var breathPeriod: Float = 4.2
    private var warmth: Float = 0.5

    func show(in arView: ARView, at position: SIMD3<Float>,
              state: HealthCharacterState, mode: Mode) {
        hide()
        guard mode != .off else { return }
        self.mode = mode
        self.breathPeriod = state.breathPeriod
        self.warmth = state.lightWarmth
        elapsed = 0

        let tint: UIColor
        switch mode {
        case .breathing:
            tint = UIColor(red: 0.52, green: 0.82, blue: 0.96, alpha: 1)
        case .energy:
            tint = UIColor(red: 1.0, green: 0.78 + CGFloat(warmth) * 0.12, blue: 0.52, alpha: 1)
        case .milestone:
            tint = UIColor(red: 0.79, green: 0.85, blue: 0.93, alpha: 1)
        case .off:
            return
        }
        var material = UnlitMaterial(color: tint)
        material.blending = .transparent(opacity: .init(floatLiteral: 0.24))
        if #available(iOS 18.0, *) {
            material.readsDepth = false
        }
        let entity = ModelEntity(
            mesh: .generateSphere(radius: 0.085),
            materials: [material]
        )
        entity.name = "health.aura"
        // 压成贴地的扁平光斑，不遮挡角色脚踝或造成穿模。
        entity.scale = SIMD3<Float>(0.8, 0.03, 0.8)

        let container = AnchorEntity(world: position)
        container.name = "health.aura.anchor"
        container.addChild(entity)
        arView.scene.addAnchor(container)
        anchor = container
        disc = entity

        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 健康状态刷新时同步呼吸节奏与暖度，不打断正在播放的光环。
    func updateAppearance(_ state: HealthCharacterState) {
        breathPeriod = state.breathPeriod
        warmth = state.lightWarmth
    }

    /// 角色移动时只改子实体位置，不对已锚定的 AnchorEntity(world:) 重新赋值。
    func move(to position: SIMD3<Float>) {
        guard let anchor else { return }
        disc?.position = position - anchor.position
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        anchor?.removeFromParent()
        anchor = nil
        disc = nil
        mode = .off
    }

    private func tick() {
        guard let disc else { return }
        elapsed += 1.0 / 30.0
        switch mode {
        case .breathing:
            let wave = 0.5 + 0.5 * sin(elapsed * 2 * .pi / max(breathPeriod, 1.0))
            let s = 0.72 + wave * 0.55
            disc.scale = SIMD3<Float>(s, 0.03, s)
        case .energy:
            let wave = 0.5 + 0.5 * sin(elapsed * 2 * .pi / 1.8)
            let s = 0.85 + wave * 0.45
            disc.scale = SIMD3<Float>(s, 0.03, s)
            if elapsed >= 5.0 { hide() }
        case .milestone:
            let s = 0.60 + elapsed * 0.55
            disc.scale = SIMD3<Float>(s, 0.03, s)
            if elapsed >= 2.2 { hide() }
        case .off:
            break
        }
    }
}

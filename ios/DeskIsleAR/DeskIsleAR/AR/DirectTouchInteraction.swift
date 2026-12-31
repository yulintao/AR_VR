import Foundation
import CoreGraphics
import RealityKit
import UIKit
import QuartzCore

/// 真手与 AR 角色的「直接接触式互动」层。
///
/// 与 `ARGestureMenu`（捏合唤出 3D 菜单、取放/搬运角色）互补：
/// - 手势放置模式只负责「放置与命令」，默认关闭；
/// - 本层默认开启，只要角色已放置，镜头里伸出手就能摸头、轻戳、挥手、牵手，
///   角色的视线与姿态实时跟手，指尖位置同时出现 3D 接触光点，
///   形成「手 → 光点 → 角色」的前后层次，打破「隔着屏幕点按钮」的观感。
///
/// 全部基于设备端 Vision / MediaPipe 关键点，不上传、不存储、不写回 HealthKit。
@MainActor
final class DirectTouchController {

    /// 指尖命中的角色身体分区。
    enum Zone: String, Equatable {
        case none
        case near
        case head
        case face
        case torso
        case hand
    }

    /// 一次直接触摸事件。
    struct Event: Equatable {
        var gesture: DirectTouchGesture
        var zone: Zone
        var hand: String
    }

    /// 角色屏幕包围盒按身体比例切出的命中区。
    struct Zones {
        let bounds: CGRect
        let head: CGRect
        let face: CGRect
        let torso: CGRect
        let handLeft: CGRect
        let handRight: CGRect
        let near: CGRect
    }

    /// 由上层（ARStageController）执行角色动作、气泡与触觉反馈。
    typealias FeedbackHandler = (Event, Float) -> Void

    private(set) var zone: Zone = .none
    private(set) var lastEvent: Event?
    private(set) var isHoldingHand = false
    private(set) var gazeYawOffset: Float = 0
    private(set) var contactPoint: SIMD3<Float>?

    /// 3D 接触光点（供 ARStageController 自检读取状态）。
    let effect = DirectTouchEffect()
    private let onFeedback: FeedbackHandler
    private var lastPoint: CGPoint?
    private var lastSampleAt: CFTimeInterval = 0
    private var zoneEnteredAt: CFTimeInterval = 0
    private var lastEventAt: CFTimeInterval = 0
    private var palmTrail: [CGFloat] = []
    private var waveCooldownUntil: CFTimeInterval = 0

    init(onFeedback: @escaping FeedbackHandler) {
        self.onFeedback = onFeedback
    }

    // MARK: - 纯逻辑（可独立测试）

    /// 用角色真实渲染包围盒切出头 / 脸 / 躯干 / 左右手 / 邻近区。
    /// 头顶留 0–22%，脸 10–32%，躯干 28–76%，手在腰侧 42–68%。
    static func zones(from bounds: CGRect) -> Zones {
        let w = max(bounds.width, 1)
        let h = max(bounds.height, 1)
        let x = bounds.minX
        let y = bounds.minY
        return Zones(
            bounds: bounds,
            head: CGRect(x: x + w * 0.30, y: y,
                         width: w * 0.40, height: h * 0.22),
            face: CGRect(x: x + w * 0.28, y: y + h * 0.10,
                         width: w * 0.44, height: h * 0.22),
            torso: CGRect(x: x + w * 0.18, y: y + h * 0.28,
                          width: w * 0.64, height: h * 0.48),
            handLeft: CGRect(x: x + w * 0.02, y: y + h * 0.42,
                             width: w * 0.24, height: h * 0.26),
            handRight: CGRect(x: x + w * 0.74, y: y + h * 0.42,
                              width: w * 0.24, height: h * 0.26),
            near: bounds.insetBy(dx: -w * 0.22, dy: -h * 0.12)
        )
    }

    /// 指尖命中分区：头优先于脸，手优先于躯干，最后判邻近区。
    static func zone(at point: CGPoint, in zones: Zones) -> Zone {
        if zones.head.contains(point) { return .head }
        if zones.face.contains(point) { return .face }
        if zones.handLeft.contains(point) || zones.handRight.contains(point) { return .hand }
        if zones.torso.contains(point) { return .torso }
        if zones.near.contains(point) { return .near }
        return .none
    }

    /// 指尖相对角色中心的水平偏移 → 角色视线偏航（限幅 ±24°）。
    static func gazeYawOffset(fingertipX: CGFloat, centerX: CGFloat, halfWidth: CGFloat) -> Float {
        let span = max(halfWidth, 24)
        let normalized = min(max((fingertipX - centerX) / span, -1), 1)
        return Float(normalized) * 0.42
    }

    /// 手掌中心在屏幕上来回摆动 → 判定为「挥手」。
    /// 至少 4 帧、方向反转 ≥ 2 次、水平总行程 > 42pt 且明显大于纵向抖动。
    static func isWave(trail: [CGFloat]) -> Bool {
        guard trail.count >= 4 else { return false }
        var reversals = 0
        var lastDirection = 0
        var travel: CGFloat = 0
        for i in 1..<trail.count {
            let dx = trail[i] - trail[i - 1]
            travel += abs(dx)
            let dir = dx > 1.5 ? 1 : (dx < -1.5 ? -1 : 0)
            if dir != 0 {
                if lastDirection != 0 && dir != lastDirection { reversals += 1 }
                lastDirection = dir
            }
        }
        return reversals >= 2 && travel > 42
    }

    /// 把指尖屏幕点反投影到「角色前方一点」的世界位置，让 3D 光点贴合指尖且
    /// 深度位于角色之前（真实手指在光点更前方，形成接触层次）。
    /// 只用 ARView.project 做两次透视校准，不依赖不确定的 unproject API。
    static func contactWorldPoint(
        fingertip: CGPoint,
        in arView: ARView,
        characterCenter: SIMD3<Float>,
        towardCameraOffset: Float = 0.07
    ) -> SIMD3<Float>? {
        guard let p0 = arView.project(characterCenter) else { return nil }
        let cam = arView.cameraTransform.matrix
        let right = simd_normalize(SIMD3<Float>(cam.columns.0.x, cam.columns.0.y, cam.columns.0.z))
        let up = simd_normalize(SIMD3<Float>(cam.columns.1.x, cam.columns.1.y, cam.columns.1.z))
        let forward = simd_normalize(SIMD3<Float>(-cam.columns.2.x, -cam.columns.2.y, -cam.columns.2.z))
        guard let pUp = arView.project(characterCenter + up * 0.10),
              let pRight = arView.project(characterCenter + right * 0.10) else { return nil }
        let pxPerMeterY = abs(pUp.y - p0.y) / 0.10
        let pxPerMeterX = abs(pRight.x - p0.x) / 0.10
        guard pxPerMeterX > 1, pxPerMeterY > 1 else { return nil }
        let dx = Float((fingertip.x - p0.x) / pxPerMeterX)
        let dy = Float((p0.y - fingertip.y) / pxPerMeterY)
        let offsetX = right * dx
        let offsetY = up * dy
        let towardCamera = forward * towardCameraOffset
        let base = characterCenter + offsetX + offsetY - towardCamera
        guard let p1 = arView.project(base) else { return base }
        let ex = Float((fingertip.x - p1.x) / pxPerMeterX)
        let ey = Float((p1.y - fingertip.y) / pxPerMeterY)
        let correctionX = right * ex
        let correctionY = up * ey
        return base + correctionX + correctionY
    }

    // MARK: - 主流程

    /// 每帧由已节流的手部检测结果驱动（约 20fps）。
    func handle(
        sample: HandTrackingManager.HandSample,
        pinch: Bool,
        in arView: ARView,
        character: CharacterController,
        now: CFTimeInterval = CACurrentMediaTime()
    ) {
        guard let bounds = character.screenBounds(in: arView, padding: 8) else { return }
        let zones = Self.zones(from: bounds)
        let newZone = Self.zone(at: sample.fingertip, in: zones)

        // 视线跟随：指尖一靠近角色，头/身体就轻微转向指尖，这是「能互动」最直观的反馈。
        let targetGaze: Float
        if newZone != .none {
            targetGaze = Self.gazeYawOffset(
                fingertipX: sample.fingertip.x,
                centerX: bounds.midX,
                halfWidth: bounds.width / 2
            )
        } else {
            targetGaze = 0
        }
        gazeYawOffset += (targetGaze - gazeYawOffset) * 0.35
        if abs(gazeYawOffset) < 0.005 { gazeYawOffset = 0 }
        character.setTouchGaze(yawOffset: gazeYawOffset, tilt: isHoldingHand ? 0.045 : 0)

        // 挥手：手掌左右摆动，不受指尖所在分区限制（离角色稍远也能打招呼）。
        if let palmX = sample.palmCenter?.x {
            palmTrail.append(palmX)
            if palmTrail.count > 8 { palmTrail.removeFirst(palmTrail.count - 8) }
            if now >= waveCooldownUntil, Self.isWave(trail: palmTrail) {
                palmTrail.removeAll()
                waveCooldownUntil = now + 2.0
                emit(.wave, zone: newZone, hand: sample.handName, now: now)
            }
        } else {
            palmTrail.removeAll()
        }

        // 分区进入时间：首次进入或换区时重置，避免跨区误判摸头。
        if newZone != zone {
            zone = newZone
            zoneEnteredAt = now
            if newZone != .hand { isHoldingHand = false }
        }

        // 接触光点放在角色前方、严格对齐指尖屏幕位置。
        if newZone != .none, let center = character.visualCenterWorld,
           let world = Self.contactWorldPoint(fingertip: sample.fingertip,
                                              in: arView, characterCenter: center) {
            contactPoint = world
            let mode: DirectTouchEffect.Mode
            switch newZone {
            case .head: mode = .pat
            case .face, .torso: mode = .poke
            case .hand: mode = .hold
            default: mode = .near
            }
            effect.show(in: arView, at: world, mode: mode)
            effect.move(to: world)
        } else {
            contactPoint = nil
            isHoldingHand = false
            effect.hide()
        }

        // 分区事件（带冷却，避免贴着角色时每帧连发台词/振动）。
        let dt = now > lastSampleAt ? now - lastSampleAt : 0.05
        let speed = lastPoint.map {
            hypot(sample.fingertip.x - $0.x, sample.fingertip.y - $0.y) / max(dt, 0.001)
        } ?? 0
        lastPoint = sample.fingertip
        lastSampleAt = now

        if newZone != .none, now - lastEventAt >= 1.25 {
            switch newZone {
            case .head:
                // 指尖在头顶停留 60ms 才算摸头，扫过不算。
                if now - zoneEnteredAt >= 0.06 {
                    emit(.headPat, zone: .head, hand: sample.handName, now: now)
                }
            case .face, .torso:
                // 主动戳一下（移动速度足够）才算，静止搭着不反复触发。
                if speed > 220 {
                    emit(.poke, zone: newZone, hand: sample.handName, now: now)
                }
            case .hand:
                if pinch || now - zoneEnteredAt >= 0.35 {
                    isHoldingHand = true
                    character.setTouchGaze(yawOffset: gazeYawOffset, tilt: 0.045)
                    emit(.handHold, zone: .hand, hand: sample.handName, now: now)
                }
            case .near, .none:
                break
            }
        }
    }

    private func emit(_ gesture: DirectTouchGesture, zone: Zone,
                      hand: String, now: CFTimeInterval) {
        let event = Event(gesture: gesture, zone: zone, hand: hand)
        lastEvent = event
        lastEventAt = now
        effect.pulse()
        onFeedback(event, gazeYawOffset)
    }

    func reset() {
        zone = .none
        lastEvent = nil
        isHoldingHand = false
        gazeYawOffset = 0
        contactPoint = nil
        lastPoint = nil
        lastSampleAt = 0
        palmTrail.removeAll()
        lastEventAt = 0
        waveCooldownUntil = 0
        effect.hide()
    }
}

/// 直接触摸事件对应的角色动作。
enum DirectTouchGesture: String, Equatable, CaseIterable {
    case none
    case headPat
    case poke
    case wave
    case handHold
}

/// 指尖在角色身前的 3D 接触光点与扩散涟漪。
/// 材质关闭深度写入/读取并半透明，确保光点位于角色前方、被真实手指「压住」。
@MainActor
final class DirectTouchEffect {
    enum Mode: Equatable {
        case off
        case near
        case pat
        case poke
        case hold
    }

    private(set) var mode: Mode = .off
    private var anchor: AnchorEntity?
    private var core: ModelEntity?
    private var ring: ModelEntity?
    private var timer: Timer?
    private var elapsed: Float = 0
    private var pulseAt: Float = 0

    func show(in arView: ARView, at position: SIMD3<Float>, mode: Mode) {
        guard mode != .off else { hide(); return }
        if self.mode != mode {
            self.mode = mode
            applyTint(mode)
        }
        guard anchor == nil else { return }
        let tint = tint(for: mode)
        let container = AnchorEntity(world: position)
        container.name = "directTouch.anchor"
        let core = ModelEntity(mesh: .generateSphere(radius: 0.012),
                               materials: [makeMaterial(tint, opacity: 0.92)])
        core.name = "directTouch.core"
        let ring = ModelEntity(mesh: .generateSphere(radius: 0.032),
                               materials: [makeMaterial(tint, opacity: 0.30)])
        ring.name = "directTouch.ring"
        ring.scale = SIMD3<Float>(1, 0.12, 1)
        container.addChild(core)
        container.addChild(ring)
        arView.scene.addAnchor(container)
        self.anchor = container
        self.core = core
        self.ring = ring
        elapsed = 0
        pulseAt = 0

        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 角色移动或换手时只改子实体位置，不对已锚定的 AnchorEntity(world:) 重新赋值。
    func move(to position: SIMD3<Float>) {
        guard let anchor else { return }
        let local = position - anchor.position
        core?.position = local
        ring?.position = local
    }

    /// 触发一次扩散涟漪（摸头/戳/挥手/牵手瞬间）。
    func pulse() {
        pulseAt = elapsed
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        anchor?.removeFromParent()
        anchor = nil
        core = nil
        ring = nil
        mode = .off
    }

    private func makeMaterial(_ color: UIColor, opacity: Float) -> UnlitMaterial {
        var material = UnlitMaterial(color: color)
        material.blending = .transparent(opacity: .init(floatLiteral: opacity))
        if #available(iOS 18.0, *) {
            material.readsDepth = false
        }
        return material
    }

    private func tint(for mode: Mode) -> UIColor {
        switch mode {
        case .near: return UIColor(red: 0.62, green: 0.92, blue: 1.0, alpha: 1)
        case .pat:  return UIColor(red: 1.0, green: 0.72, blue: 0.80, alpha: 1)
        case .poke: return UIColor(red: 0.52, green: 0.96, blue: 0.88, alpha: 1)
        case .hold: return UIColor(red: 1.0, green: 0.86, blue: 0.52, alpha: 1)
        case .off:  return UIColor.white
        }
    }

    private func applyTint(_ mode: Mode) {
        guard mode != .off else { return }
        let tint = tint(for: mode)
        core?.model?.materials = [makeMaterial(tint, opacity: 0.92)]
        ring?.model?.materials = [makeMaterial(tint, opacity: 0.30)]
    }

    private func tick() {
        guard core != nil, ring != nil else { return }
        elapsed += 1.0 / 30.0
        let age = elapsed - pulseAt
        // 涟漪 0.55s 内扩散并淡出；牵手时保持稳定的小光晕。
        let expand = min(max(age / 0.55, 0), 1)
        let scale = mode == .hold ? 0.85 + sin(elapsed * 4.0) * 0.08 : 0.55 + expand * 1.55
        ring?.scale = SIMD3<Float>(scale, 0.12, scale)
        let coreScale = 0.90 + sin(elapsed * 5.0) * 0.10
        core?.scale = SIMD3<Float>(repeating: coreScale)
    }
}

import Foundation
import RealityKit
import QuartzCore
import SwiftUI

/// 镜头语言 / 运镜编排。
///
/// 把「全景建立 → 推镜 → 环绕 → 特写 → 拉远」抽象成可复用的镜头序列：
/// - 非 AR 预览/截图模式：直接驱动 `PerspectiveCamera` 实体做真实的推拉摇移环绕；
/// - AR 模式：真机相机由 ARKit 与用户手持控制，不能抢占，因此输出每个镜头的
///   「运镜指引」（往哪走、抬高还是绕行），让用户的手机移动真正形成镜头语言，
///   同时不破坏平面锁定与地面贴合。
@MainActor
final class CinematicCameraDirector {

    enum ShotKind: String, CaseIterable, Identifiable {
        case establishing = "establishing"
        case dollyIn = "dollyIn"
        case orbit = "orbit"
        case closeUp = "closeUp"
        case pullBack = "pullBack"

        var id: String { rawValue }

        /// 镜头语言名称（HUD / 截图诊断可见）。
        var label: String {
            switch self {
            case .establishing: return "全景建立"
            case .dollyIn:      return "缓推"
            case .orbit:        return "环绕摇移"
            case .closeUp:      return "特写"
            case .pullBack:     return "拉远收尾"
            }
        }

        /// AR 模式下给用户的手持运镜指引。
        var guidance: String {
            switch self {
            case .establishing: return "退后半步、略微俯视，让沙滩与地面一起入画"
            case .dollyIn:      return "慢慢向前靠近角色与沙滩椅"
            case .orbit:        return "沿着沙滩椅横向绕半圈，带出海面与躺姿"
            case .closeUp:      return "再靠近一点，给脸部一个柔和特写"
            case .pullBack:     return "缓缓后退拉开阔景，回到置身沙滩的视角"
            }
        }
    }

    /// 相对关注点的球机位：距离、绕 Y 方位角、仰角（弧度）。
    struct Pose {
        var distance: Float
        var azimuth: Float
        var elevation: Float
    }

    struct Shot {
        let kind: ShotKind
        let duration: TimeInterval
        let from: Pose
        let to: Pose
        let focus: Focus
        enum Focus { case character, chair, beach }
    }

    /// 沙滩入场 / 躺椅的完整镜头序列（约 10.6 秒）。
    static let beachSequence: [Shot] = [
        Shot(kind: .establishing, duration: 2.2,
             from: Pose(distance: 1.45, azimuth: -0.35, elevation: 0.22),
             to:   Pose(distance: 1.15, azimuth: -0.18, elevation: 0.18),
             focus: .beach),
        Shot(kind: .dollyIn, duration: 2.0,
             from: Pose(distance: 1.15, azimuth: -0.18, elevation: 0.18),
             to:   Pose(distance: 0.62, azimuth:  0.05, elevation: 0.14),
             focus: .character),
        Shot(kind: .orbit, duration: 2.6,
             from: Pose(distance: 0.62, azimuth:  0.05, elevation: 0.14),
             to:   Pose(distance: 0.58, azimuth:  1.05, elevation: 0.26),
             focus: .chair),
        Shot(kind: .closeUp, duration: 1.8,
             from: Pose(distance: 0.58, azimuth:  1.05, elevation: 0.26),
             to:   Pose(distance: 0.36, azimuth:  1.25, elevation: 0.20),
             focus: .character),
        Shot(kind: .pullBack, duration: 2.0,
             from: Pose(distance: 0.36, azimuth:  1.25, elevation: 0.20),
             to:   Pose(distance: 1.30, azimuth:  0.00, elevation: 0.22),
             focus: .beach),
    ]

    /// 焦点世界坐标：角色 / 沙滩椅 / 沙滩中心（都来自真实渲染变换）。
    typealias FocusProvider = () -> (character: SIMD3<Float>, chair: SIMD3<Float>, beach: SIMD3<Float>)

    private var displayLink: CADisplayLink?
    private var shots: [Shot] = []
    private var shotIndex: Int = 0
    private var shotElapsed: TimeInterval = 0
    private var lastTimestamp: CFTimeInterval = 0
    private weak var cameraEntity: PerspectiveCamera?
    private var focusProvider: FocusProvider?
    private var onUpdate: ((ShotKind, String, Float) -> Void)?
    private var onFinish: (() -> Void)?

    private(set) var currentShot: ShotKind?
    private(set) var progress: Float = 0
    var isPlaying: Bool { displayLink != nil }
    var shotLabel: String { currentShot?.label ?? "" }
    var guidance: String { currentShot?.guidance ?? "" }

    func play(sequence: [Shot] = beachSequence,
              camera: PerspectiveCamera?,
              focus: @escaping FocusProvider,
              onUpdate: ((ShotKind, String, Float) -> Void)? = nil,
              onFinish: (() -> Void)? = nil) {
        stop()
        guard !sequence.isEmpty else { return }
        shots = sequence
        shotIndex = 0
        shotElapsed = 0
        lastTimestamp = 0
        cameraEntity = camera
        focusProvider = focus
        self.onUpdate = onUpdate
        self.onFinish = onFinish
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFramesPerSecond = 30
        link.add(to: .main, forMode: .common)
        displayLink = link
        emitCurrentShot()
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
        currentShot = nil
        progress = 0
        cameraEntity = nil
        focusProvider = nil
        onUpdate = nil
        onFinish = nil
    }

    // MARK: - 后台暂停

    func pauseDisplayLink() {
        displayLink?.isPaused = true
    }

    func resumeDisplayLinkIfPlaying() {
        displayLink?.isPaused = false
    }

    // MARK: - 运镜驱动

    @objc private func step(_ link: CADisplayLink) {
        defer { lastTimestamp = link.timestamp }
        guard lastTimestamp > 0, shotIndex < shots.count else { return }
        let dt = min(max(link.timestamp - lastTimestamp, 0), 0.1)
        guard dt > 0 else { return }

        let shot = shots[shotIndex]
        shotElapsed += dt
        let raw = min(Float(shotElapsed / max(shot.duration, 0.01)), 1.0)
        // smoothstep 缓入缓出：起落不生硬，像稳定器推拉而不是瞬移。
        let t = raw * raw * (3.0 - 2.0 * raw)
        progress = raw
        apply(shot, t: t)
        emitCurrentShot()
        if raw >= 1.0 {
            shotIndex += 1
            shotElapsed = 0
            if shotIndex >= shots.count {
                let done = onFinish
                stop()
                done?()
            }
        }
    }

    private func emitCurrentShot() {
        guard shotIndex < shots.count else { return }
        let kind = shots[shotIndex].kind
        currentShot = kind
        onUpdate?(kind, kind.guidance, progress)
    }

    private func apply(_ shot: Shot, t: Float) {
        guard let camera = cameraEntity, let focus = focusProvider else { return }
        let points = focus()
        let target: SIMD3<Float>
        switch shot.focus {
        case .character: target = points.character
        case .chair:     target = points.chair
        case .beach:     target = points.beach
        }
        let distance = shot.from.distance + (shot.to.distance - shot.from.distance) * t
        let azimuth  = shot.from.azimuth  + (shot.to.azimuth  - shot.from.azimuth)  * t
        let elevation = shot.from.elevation + (shot.to.elevation - shot.from.elevation) * t

        let horizontal = distance * cos(elevation)
        let offset = SIMD3<Float>(horizontal * sin(azimuth),
                                  distance * sin(elevation),
                                  horizontal * cos(azimuth))
        let position = target + offset
        camera.position = position
        camera.orientation = Self.lookAt(from: position, to: target)
    }

    /// RealityKit 相机沿本地 -Z 观察；从世界变换构造朝向目标的四元数。
    static func lookAt(from eye: SIMD3<Float>, to target: SIMD3<Float>) -> simd_quatf {
        let forward = target - eye
        guard simd_length(forward) > 1e-5 else { return simd_quatf(angle: 0, axis: [0, 1, 0]) }
        let zAxis = normalize(-forward)
        let worldUp = SIMD3<Float>(0, 1, 0)
        var xAxis = cross(worldUp, zAxis)
        if simd_length(xAxis) < 1e-4 {
            xAxis = SIMD3<Float>(1, 0, 0)
        } else {
            xAxis = normalize(xAxis)
        }
        let yAxis = normalize(cross(zAxis, xAxis))
        var m = matrix_identity_float4x4
        m.columns.0 = SIMD4<Float>(xAxis, 0)
        m.columns.1 = SIMD4<Float>(yAxis, 0)
        m.columns.2 = SIMD4<Float>(zAxis, 0)
        return simd_quatf(m)
    }
}

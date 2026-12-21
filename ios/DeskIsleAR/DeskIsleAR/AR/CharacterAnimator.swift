import Foundation
import UIKit
import QuartzCore
import RealityKit

/// 角色动态层：让角色在没有骨骼动画资产时也能“活着”。
///
/// 两条路径：
/// 1. **有动画剪辑**（USDZ 里带 idle / wave / speak）—— 交给 RealityKit 播剪辑，
///    本层只负责表情之外的位移（巡逻、转身），避免和骨骼动画打架。
/// 2. **没有剪辑**（灰模、静态模型）—— 本层按帧驱动部件做程序化动画：
///    呼吸、发梢摆动、广袖飘、说话点头、随机抬眼看别处、绕桌走两步。
///
/// 全部在主线程按 CADisplayLink 驱动，30 fps 节流（桌面微缩场景不需要 60）。
final class CharacterAnimator: NSObject {

    enum Motion {
        case idle
        case speaking
        case reacting
    }

    private enum Part: String, CaseIterable {
        case head, hair, sleeveL, sleeveR, skirt, torso
    }

    // MARK: - 配置

    /// 待机帧率。骨骼USDZ 待机时只有一个 8mm 的重心浮动，15fps 足够，
    /// 省下一半 displaylink 唤醒；走动时才升到 30fps。
    var idleFrameRate: Int = 15
    var walkFrameRate: Int = 30

    /// 巡逻半径（米）。桌面小，别走太远。
    var patrolRadius: Float = 0.075

    /// 巡逻一圈的时长（秒）。
    var patrolPeriod: Float = 18

    private(set) var isRunning = false
    private(set) var isPatrolling = false
    /// 截图测试诊断：实际找到的 MMD 骨骼关节数。
    var jointCount: Int { walkJoints.count }
    var walkDebug: String { isPatrolling ? "walking" : "idle" }

    /// 截图测试诊断：看 RealityKit 实际给骨骼实体起了什么名字。
    var jointNamesDebug: String {
        guard let root else { return "-" }
        var names: [String] = []
        func visit(_ entity: Entity, _ depth: Int) {
            if names.count >= 24 { return }
            if !entity.name.isEmpty { names.append(entity.name) }
            if depth < 8 {
                for child in entity.children { visit(child, depth + 1) }
            }
        }
        visit(root, 0)
        return names.joined(separator: ",")
    }
    /// 舞蹈由 CharacterController 的定时器独占根节点变换，动画层期间让开。
    var isDancing = false

    // MARK: - 状态

    private weak var root: Entity?
    private var parts: [Part: Entity] = [:]
    private var baseTransforms: [ObjectIdentifier: Transform] = [:]
    private var baseRootPosition: SIMD3<Float> = .zero

    /// MMD 资产的骨骼关节：走路时驱动腿骨，待机时把手臂锁回自然下垂的静止姿态。
    private var walkJoints: [String: Entity] = [:]
    private var walkBase: [ObjectIdentifier: Transform] = [:]

    /// 从 USDZ 骨架的 rest transform 直接读出的手臂局部旋转。
    /// 不依赖加载时那一帧的姿势，所以舞蹈结束后也能把手臂放回身侧。
    private let armRestQuats: [String: simd_quatf] = [
        "mmd_bonetrack_494": simd_quatf(ix: 0.0959, iy: -0.7006, iz: -0.0959, r: 0.7006),
        "mmd_bonetrack_495": simd_quatf(ix: -0.0720, iy: 0.8080, iz: -0.5825, r: -0.0522),
        "mmd_bonetrack_496": simd_quatf(ix: -0.5452, iy: -0.4503, iz: 0.6163, r: 0.3467),
        "mmd_bonetrack_497": simd_quatf(ix: 0.4001, iy: -0.1516, iz: 0.0291, r: 0.9034),
        "mmd_bonetrack_498": simd_quatf(ix: -0.0251, iy: 0.9603, iz: 0.0118, r: 0.2775),
        "mmd_bonetrack_499": simd_quatf(ix: 0.0075, iy: 0.9606, iz: 0.0017, r: 0.2780),
        "mmd_bonetrack_500": simd_quatf(ix: -0.0034, iy: 0.9994, iz: 0.0020, r: 0.0339),
        "mmd_bonetrack_501": simd_quatf(ix: 0.0702, iy: 0.9747, iz: 0.2103, r: 0.0278),
        "mmd_bonetrack_557": simd_quatf(ix: 0.0959, iy: -0.7006, iz: -0.0959, r: 0.7006),
        "mmd_bonetrack_558": simd_quatf(ix: -0.0503, iy: 0.5636, iz: 0.8213, r: 0.0733),
        "mmd_bonetrack_559": simd_quatf(ix: 0.6163, iy: -0.3467, iz: -0.5452, r: 0.4503),
        "mmd_bonetrack_560": simd_quatf(ix: -0.4370, iy: 0.6066, iz: 0.6614, r: 0.0602),
        "mmd_bonetrack_561": simd_quatf(ix: 0.0054, iy: 0.9982, iz: 0.0025, r: 0.0596),
        "mmd_bonetrack_562": simd_quatf(ix: 0.0372, iy: 0.9975, iz: -0.0057, r: 0.0596),
        "mmd_bonetrack_563": simd_quatf(ix: -0.0536, iy: 0.8404, iz: -0.0323, r: -0.5383),
        "mmd_bonetrack_564": simd_quatf(ix: -0.3798, iy: 0.7367, iz: -0.2032, r: -0.5213),
    ]

    /// RealityKit 把 USDZ 骨骼改名成 mmd_bonetrack_###，这里是腿骨对应的编号。
    private let legTracks: [String: String] = [
        "thighL": "mmd_bonetrack_015", "shinL": "mmd_bonetrack_016", "footL": "mmd_bonetrack_017",
        "thighR": "mmd_bonetrack_031", "shinR": "mmd_bonetrack_032", "footR": "mmd_bonetrack_033",
    ]

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var time: Float = 0

    /// 是否有骨骼剪辑。有剪辑时不碰部件，避免双重驱动。
    private var hasSkeletalClips = false

    /// 立牌模式：没有部件可驱动，朝向由 CharacterController 每帧算，
    /// 这里只负责巡逻位移，别去抢旋转。
    var isBillboard = false

    private var motion: Motion = .idle
    private var motionRemaining: Float = 0

    /// 随机小动作：每隔几秒让她抬眼看别处，打破“循环感”。
    private var glanceTimer: Float = 4
    private var glanceRemaining: Float = 0
    private var glanceYaw: Float = 0
    /// 当前实际朝向，缓动追踪 `glanceYaw`，避免瞬移。
    private var currentYaw: Float = 0

    // MARK: - 生命周期

    func attach(to root: Entity, hasSkeletalClips: Bool) {
        stop()
        self.root = root
        self.hasSkeletalClips = hasSkeletalClips
        baseRootPosition = root.position

        parts.removeAll()
        baseTransforms.removeAll()
        walkJoints.removeAll()
        walkBase.removeAll()
        if !hasSkeletalClips {
            for part in Part.allCases {
                if let entity = findPart(named: part.rawValue, under: root) {
                    parts[part] = entity
                    baseTransforms[ObjectIdentifier(entity)] = entity.transform
                }
            }
        } else {
            let names = Array(armRestQuats.keys) + Array(legTracks.values) + ["mmd_bonetrack_004"]
            for name in names {
                if let entity = findJoint(named: name, under: root) {
                    walkJoints[name] = entity
                    walkBase[ObjectIdentifier(entity)] = entity.transform
                }
            }
            applyArmDown()
        }

        time = 0
        lastTimestamp = 0
        motion = .idle
        start()
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        isRunning = false
        root = nil
        parts.removeAll()
        baseTransforms.removeAll()
        walkJoints.removeAll()
        walkBase.removeAll()
    }

    // MARK: - 外部指令

    func play(_ motion: Motion, duration: Float = 0) {
        self.motion = motion
        motionRemaining = duration
    }

    func setPatrolling(_ enabled: Bool) {
        isPatrolling = enabled
        applyFrameRate()
        // 骨骼资产由 CharacterController 播放 USDZ 里的 walk / idle 剪辑；
        // 这里只保留状态标记，不再去写刚体 Xform。
        guard !enabled, !hasSkeletalClips else { return }
        if let root { root.position = baseRootPosition }
        root?.transform.rotation = simd_quatf(angle: 0, axis: [0, 1, 0])
    }

    /// 走动时 30fps 保证步态顺滑，待机降到 15fps 省电。
    private func applyFrameRate() {
        guard let displayLink else { return }
        let rate = Float(isPatrolling ? walkFrameRate : idleFrameRate)
        displayLink.preferredFrameRateRange = CAFrameRateRange(
            minimum: rate, maximum: rate, preferred: rate)
    }

    // MARK: - 驱动

    private func start() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        let initialRate = Float(isPatrolling ? walkFrameRate : idleFrameRate)
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: initialRate, maximum: initialRate, preferred: initialRate)
        link.add(to: .main, forMode: .common)
        displayLink = link
        isRunning = true
    }

    @objc private func step(_ link: CADisplayLink) {
        defer { lastTimestamp = link.timestamp }
        guard lastTimestamp > 0 else { return }
        let dt = Float(min(link.timestamp - lastTimestamp, 0.1))
        guard dt > 0 else { return }
        time += dt

        if motionRemaining > 0 {
            motionRemaining -= dt
            if motionRemaining <= 0 {
                motion = .idle
            }
        }

        if isDancing {
            // 根节点交给舞蹈定时器；骨骼剪辑仍可继续驱动关节。
            updateGlanceTarget(dt: dt)
            return
        }
        // 有骨骼剪辑时，手臂/腿部姿势由 USDZ 的 idle / walk 剪辑独占。
        // 之前这里写 mmd_bonetrack_###，那些其实是头发/裙摆刚体 Xform，
        // 改它们既不会动骨架，还会把物理刚体推歪。
        applyBreathing()
        updateGlanceTarget(dt: dt)
        applyHead(dt: dt)
        applyCloth()
        applyRootWeightShift()
        applyPatrol()
    }

    /// 重心转移：这一层**不区分**有没有骨骼剪辑，因为它只动根节点的位移，
    /// 不和剪辑抢关节。人在一个地方站着，重心会每隔几秒从一条腿挪到另一条腿，
    /// 身体随之横向偏移 5–8 mm、轻微上下浮动——少了这个，角色就像被钉住。
    private func applyRootWeightShift() {
        guard let root, !isPatrolling else { return }
        let lateral = sin(time * (2 * .pi / 9.0)) * 0.008
        let bob = sin(time * (2 * .pi / 4.2)) * 0.002
        root.position = baseRootPosition + SIMD3<Float>(lateral, bob, 0)
    }

    // MARK: - 各层动作

    /// 呼吸：躯干 2% 的纵向起伏 + 头部极轻的上下浮动。幅度再大就假了。
    private func applyBreathing() {
        guard !hasSkeletalClips, let torso = parts[.torso] else { return }
        guard var base = baseTransforms[ObjectIdentifier(torso)] else { return }
        let breath = sin(time * (2 * .pi / 4.2))
        base.scale = SIMD3<Float>(1 + breath * 0.012, 1 + breath * 0.02, 1 + breath * 0.012)
        base.translation.y += breath * 0.004
        torso.transform = base
    }

    /// 随机扫视的目标：每 5–9 秒挑一次方向。
    private func updateGlanceTarget(dt: Float) {
        if glanceRemaining > 0 {
            glanceRemaining -= dt
        } else if glanceTimer > 0 {
            glanceTimer -= dt
            if glanceTimer <= 0 {
                glanceYaw = Float.random(in: -0.28...0.28)
                glanceRemaining = Float.random(in: 1.2...2.0)
                glanceTimer = Float.random(in: 5...9)
            }
        }
    }

    /// 头部所有动作合并在一处：扫视 yaw + 呼吸浮动 + 说话/反应点头。
    /// 分开写会互相覆盖，这是程序化动画最容易踩的坑。
    private func applyHead(dt: Float) {
        guard !hasSkeletalClips, let head = parts[.head] else { return }
        guard var base = baseTransforms[ObjectIdentifier(head)] else { return }

        let target: Float = glanceRemaining > 0 ? glanceYaw : 0
        currentYaw += (target - currentYaw) * min(1, dt * 3.5)

        var nod: Float = 0
        switch motion {
        case .speaking:
            nod = sin(time * 2 * .pi * 2.0) * 0.02
        case .reacting:
            let remaining = max(0, motionRemaining)
            let decay = remaining / 0.9
            nod = sin((0.9 - remaining) * 9) * 0.09 * decay
        case .idle:
            break
        }

        base.rotation = base.rotation
            * simd_quatf(angle: currentYaw, axis: [0, 1, 0])
            * simd_quatf(angle: nod, axis: [1, 0, 0])
        base.translation.y += sin(time * (2 * .pi / 4.2) + 0.6) * 0.0015
        head.transform = base
    }

    /// 发梢与广袖：不同相位、不同频率，避免整体像一块布在同一节奏里晃。
    private func applyCloth() {
        guard !hasSkeletalClips else { return }

        if let hair = parts[.hair], var base = baseTransforms[ObjectIdentifier(hair)] {
            base.rotation = simd_quatf(
                angle: sin(time * 1.25) * 0.045 + sin(time * 2.7) * 0.012,
                axis: [1, 0, 0]
            )
            hair.transform = base
        }

        if let skirt = parts[.skirt], var base = baseTransforms[ObjectIdentifier(skirt)] {
            let sway = sin(time * 0.9) * 0.012
            base.rotation = simd_quatf(angle: sway, axis: [0, 0, 1])
            skirt.transform = base
        }

        for (part, phase) in [(Part.sleeveL, Float(0)), (Part.sleeveR, Float.pi)] {
            guard let sleeve = parts[part],
                  var base = baseTransforms[ObjectIdentifier(sleeve)] else { continue }
            base.rotation = simd_quatf(
                angle: sin(time * 1.05 + phase) * 0.055,
                axis: [1, 0, 0]
            )
            sleeve.transform = base
        }
    }

    /// 走路：只驱动腿骨原地交替迈步，不再平移/旋转锚点或模型根节点。
    /// 之前移动根节点会把整个画面里的角色"推着走"，看起来像画面在动。
    private func applyPatrol() {
        guard isPatrolling, !hasSkeletalClips else { return }
        let phase = time * 2 * .pi / 1.05          // 约 1 秒一个完整步态循环
        let swing = sin(phase) * 0.90              // 大腿前后摆
        let knee = max(0, -sin(phase)) * 0.90      // 抬腿时屈膝

        for (side, sign) in [("L", Float(1)), ("R", Float(-1))] {
            if let thigh = walkJoints[legTracks["thigh" + side] ?? ""],
               let base = walkBase[ObjectIdentifier(thigh)] {
                var t = base
                t.rotation = base.rotation * simd_quatf(angle: swing * sign, axis: [1, 0, 0])
                thigh.transform = t
            }
            if let shin = walkJoints[legTracks["shin" + side] ?? ""],
               let base = walkBase[ObjectIdentifier(shin)] {
                var t = base
                t.rotation = base.rotation * simd_quatf(angle: knee * sign, axis: [1, 0, 0])
                shin.transform = t
            }
        }
        // 极轻微的上下起伏，像真人走路的重心，而不是把人挪走。
        if let root {
            root.position = baseRootPosition + SIMD3<Float>(0, abs(sin(phase)) * 0.004, 0)
        }
    }

    /// 手臂回到 USDZ 骨架里记录的静止姿态：自然垂在身侧。
    private func applyArmDown() {
        for (name, entity) in walkJoints {
            guard let rest = armRestQuats[name] else { continue }
            var t = entity.transform
            t.rotation = rest
            entity.transform = t
        }
    }

    /// 按骨骼名后缀查找关节，避开 _dummy_ / _shadow_ 辅助骨。
    private func findJoint(named suffix: String, under root: Entity) -> Entity? {
        if root.name == suffix || root.name.hasSuffix("/" + suffix) { return root }
        for child in root.children {
            if let found = findJoint(named: suffix, under: child) { return found }
        }
        return nil
    }

    // MARK: - 查找部件

    /// 按名字模糊匹配。灰模里是显式命名，USDZ 里常见 bone 名也能命中。
    private func findPart(named name: String, under root: Entity) -> Entity? {
        let target = name.lowercased()
        if let direct = root.findEntity(named: name) { return direct }
        for child in root.children {
            if child.name.lowercased().contains(target) { return child }
            if let nested = findPart(named: name, under: child) { return nested }
        }
        return nil
    }
}
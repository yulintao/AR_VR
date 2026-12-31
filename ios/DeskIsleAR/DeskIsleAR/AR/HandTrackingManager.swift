import Foundation
import CoreGraphics
import ARKit
import Vision
import ImageIO
import CoreVideo
import QuartzCore
import MediaPipeTasksVision

/// 手势识别后端：默认 Vision（系统自带、发热低），可切换 Google MediaPipe
/// Hand Landmarker（21 个 3D 关键点，近距/复杂手势更稳），两者共用同一套
/// 指尖映射、α-β 平滑、捏合迟滞与手选择逻辑，不影响 3D 菜单/放置链路。
enum HandDetectionBackend: String, CaseIterable, Identifiable {
    case vision = "Vision"
    case mediaPipe = "MediaPipe"
    var id: String { rawValue }
}

/// 用手势指向桌面/地面放置人物。
///
/// iOS 的 ARKit 没有手部骨骼 API（ARHandAnchor 只在 visionOS），所以走 Vision 的
/// VNDetectHumanHandPoseRequest：从 ARFrame 的摄像头画面里检出 2D 指尖关键点，
/// 再把归一化坐标精确映射到 ARView 屏幕，交给现有的"点屏幕放人"链路。
///
/// 精准度关键： Vision 关键点是在「旋正后的图像」里的归一化坐标（左下原点），
/// 而 ARView 显示的摄像头画面是原始 sensor 图像经 displayTransform 旋转+裁切的结果。
/// 因此先把 Vision 坐标逆旋转回原始 capturedImage 归一化坐标（左上原点），
/// 再用 ARFrame.displayTransform(for:viewportSize:) 映射到屏幕——这与 ARKit 渲染
/// 摄像头画面用的是同一个变换，圆盘因此能精准贴合指尖，不再有系统性偏移。
///
/// 真机稳定性设计：
/// - Vision 检测跑在独立后台串行队列，绝不阻塞 ARKit 帧回调线程（卡顿主因）；
///   忙时丢弃积压帧，只在队列内做节流，零数据竞争。
/// - 指尖坐标做指数平滑 + 跳变重置，消除 Vision 2D 关键点的抖动。
/// - 指尖沿「掌指关节→指尖」方向做小幅外推，补偿 Vision 常把点落在指尖偏后的偏差。
/// - 捏合距离用掌宽（indexMCP↔littleMCP）归一化，手离摄像头远近都能稳定判定。
/// - 捏合加迟滞：必须明显张开手才能再次捏合，避免一直捏着连发放置。
/// - 同手优先但不冻结：置信度波动时圆盘始终跟随可见的手，不会卡住。
final class HandTrackingManager {

    /// 一次检测的结果（值类型，可安全跨线程传递）。
    struct HandSample {
        /// 食指指尖在 ARView 屏幕上的坐标（像素，左上原点，已平滑）。
        var fingertip: CGPoint
        /// 食指指尖置信度。
        var confidence: Float
        /// 左右手（"左手"/"右手"/"手"）。
        var handName: String
        /// 拇指尖与食指尖的距离 / 掌宽，越小越接近捏合（与手远近、朝向无关）。
        var pinchRatio: Float
        /// 掌宽在屏幕上的像素跨度，用于估算手离镜头的远近与接触光点尺寸。
        var palmWidth: CGFloat = 0
        /// 手掌中心（食指/小指掌指关节中点）的屏幕坐标，供挥手摆动判定。
        var palmCenter: CGPoint?
        /// 手腕的屏幕坐标，供手掌朝向与挥手方向判定。
        var wrist: CGPoint?
    }

    private let request: VNDetectHumanHandPoseRequest = {
        let r = VNDetectHumanHandPoseRequest()
        r.maximumHandCount = 2
        return r
    }()

    /// MediaPipe Hand Landmarker（仅在 visionQueue 内延迟创建/读写）。
    private var handLandmarker: HandLandmarker?
    private var mediaPipeTimestamp: Int = 0
    private var activeBackend: HandDetectionBackend = .vision
    /// 最近一次 MediaPipe 初始化失败原因（诊断用，主线程可读）。
    private(set) var mediaPipeInitError: String?

    /// 后台串行队列：所有可变状态只在这里读写，避免与 ARKit 回调线程竞争。
    private let visionQueue = DispatchQueue(label: "deskaisle.hand.vision", qos: .utility)
    private var busy = false
    private var lastDetect: CFTimeInterval = 0
    /// 有手时的检测间隔 20fps：单次采样延迟从 67ms 降到 50ms，跟手明显更灵敏。
    /// 主线程 pollHandGesture 只做 20fps 轻量投递，真正的节流以本队列单调时钟为准，
    /// 避免两套时钟串联叠加成 ~10fps 的拖尾。
    private let interval: CFTimeInterval
    /// 长时间没有手时把 Vision 神经推理降到 8fps 省电；一有手立刻恢复 20fps。
    /// 相比 5fps，重新入画时最多等 120ms 而非 200ms，抬手即用不迟钝。
    private let idleInterval: CFTimeInterval = 0.12
    private var consecutiveEmpty = 0
    private let idleThreshold = 8

    // MARK: 捏合判定
    /// 连续 2 帧低于阈值才触发：滤掉单帧关键点抖动造成的误捏合，20fps 下仅 100ms，仍跟手。
    private let pinchRequiredFrames = 2
    private var pinchFrames = 0
    /// 捏合阈值稍放宽，手指不用捏得过紧就能触发；释放阈值保持更大间隔形成迟滞。
    private let pinchThreshold: Float = 0.36
    private let releaseThreshold: Float = 0.52
    private var pinchArmed = true
    private var pinchCooldownUntil: CFTimeInterval = 0
    /// 捏合瞬间锁光标的短窗口：只锁 0.12s，避免「一直捏着搬运人物」时光标被永久降增益拖住。
    private let pinchLockDuration: CFTimeInterval = 0.12
    private var pinchLockUntil: CFTimeInterval = 0

    // MARK: 指尖跟踪（α-β 滤波：位置 + 速度，比纯 EMA 更跟手且不牺牲稳定性）
    private var smoothedTip: CGPoint?
    private var tipVelocity: CGPoint = .zero
    private var lastSampleTime: CFTimeInterval = 0
    private var smoothedHand: String = ""
    /// 位置残差增益：静止时压抖、快速移动时跟手，按残差在两者之间自适应。
    /// 抬高 idle 下限让慢移/小幅指向也紧跟指尖，不会粘滞。
    private let alphaIdle: CGFloat = 0.62
    private let alphaMoving: CGFloat = 0.92
    /// 速度增益：用前几帧运动趋势预测下一帧，抵消检测帧间隔带来的拖尾。
    private let betaIdle: CGFloat = 0.22
    private let betaMoving: CGFloat = 0.34
    /// 超过 220pt 的瞬移视为换手/误检，直接重置，不拖尾。
    private let jumpResetPixels: CGFloat = 220
    /// 速度上限，防止偶发误检把圆盘甩出屏幕。
    private let maxTipSpeed: CGFloat = 2600

    // MARK: 手选择（同手优先，永不冻结）
    private var lockedHand: String = ""
    /// 稳定后的手名：Vision chirality 单帧在左/右/未知之间抖动时，不重置指尖滤波状态。
    private var stableHand: String = ""
    private var switchCandidate: String = ""
    private var switchFrames: Int = 0

    init(interval: CFTimeInterval = 0.050) {
        self.interval = interval
    }

    /// 切换手势识别后端（默认 Vision）。MediaPipe 在后台队列懒加载，
    /// 若模型缺失或初始化失败会自动回退 Vision，并通过 completion 回报结果。
    func setBackend(_ backend: HandDetectionBackend,
                    completion: ((Bool, String?) -> Void)? = nil) {
        visionQueue.async { [weak self] in
            guard let self else { return }
            self.activeBackend = backend
            self.resetStateLocked()
            if backend == .mediaPipe {
                let ok = self.ensureMediaPipe() != nil
                let err = self.mediaPipeInitError
                DispatchQueue.main.async { completion?(ok, err) }
            } else {
                self.mediaPipeInitError = nil
                self.handLandmarker = nil
                DispatchQueue.main.async { completion?(true, nil) }
            }
        }
    }

    /// 开关关闭时重置，避免下次开启残留旧捏合、节流、平滑和手锁定状态。
    func reset() {
        visionQueue.async { [weak self] in
            guard let self else { return }
            self.resetStateLocked()
        }
    }

    private func resetStateLocked() {
        lastDetect = 0
        consecutiveEmpty = 0
        pinchFrames = 0
        pinchArmed = true
        pinchCooldownUntil = 0
        pinchLockUntil = 0
        smoothedTip = nil
        tipVelocity = .zero
        lastSampleTime = 0
        smoothedHand = ""
        lockedHand = ""
        stableHand = ""
        switchCandidate = ""
        switchFrames = 0
    }

    /// 异步检测：调用方在 ARKit 回调线程调用，只投递一个 block 就立即返回，不阻塞相机管线。
    /// - Parameters:
    ///   - display: 当前帧 `ARFrame.displayTransform(for:viewportSize:)`，与摄像头画面渲染完全一致。
    ///   - orientation: Vision 旋正用的图像朝向。
    /// - Note: Swift ARC 自动管理 CVPixelBuffer 生命周期，回调线程可安全释放 ARFrame。
    /// - Completion 在后台检测队列触发，调用方需切回主线程更新 UI/AR 场景。
    func detectAsync(
        pixelBuffer: CVPixelBuffer,
        display: CGAffineTransform,
        viewSize: CGSize,
        orientation: CGImagePropertyOrientation,
        completion: @escaping (HandSample?, Bool) -> Void
    ) {
        visionQueue.async { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            // 忙时直接丢弃本帧，避免积压；节流统一在队列内按单调时钟做。
            // 长时间无手时降到 5fps，省下 Vision 神经推理的耗电，来手立刻恢复 15fps。
            let interval = Self.adaptiveInterval(
                consecutiveEmpty: self.consecutiveEmpty,
                active: self.interval, idle: self.idleInterval,
                threshold: self.idleThreshold)
            guard !self.busy, now - self.lastDetect >= interval else { return }
            self.busy = true
            defer { self.busy = false }
            self.lastDetect = now

            let sample: HandSample?
            if self.activeBackend == .mediaPipe,
               let mp = self.detectMediaPipeSync(
                   pixelBuffer: pixelBuffer,
                   display: display,
                   viewSize: viewSize
               ) {
                sample = mp
            } else {
                // MediaPipe 模型缺失/格式不支持时自动回退 Vision，手势交互不中断。
                sample = self.detectSync(
                    pixelBuffer: pixelBuffer,
                    display: display,
                    viewSize: viewSize,
                    orientation: orientation
                )
            }
            self.consecutiveEmpty = sample == nil ? self.consecutiveEmpty + 1 : 0
            // 捏合判定带迟滞/冷却状态，必须留在 visionQueue 内执行，避免跨线程竞争。
            let pinch = sample.map { self.isPinch($0) } ?? false
            completion(sample, pinch)
        }
    }

    // MARK: - 可独立测试的纯逻辑

    /// 自适应检测间隔：长时间无手时降到 idleInterval 省电，一有手立即恢复 activeInterval。
    static func adaptiveInterval(
        consecutiveEmpty: Int,
        active: CFTimeInterval = 0.050,
        idle: CFTimeInterval = 0.12,
        threshold: Int = 8
    ) -> CFTimeInterval {
        consecutiveEmpty >= threshold ? idle : active
    }

    /// α-β 指尖跟踪：先按上一帧速度预测，再用本帧观测修正位置与速度。
    /// 相比纯 EMA，快速移动时不会落后一拍，静止时仍能压住 Vision 的抖动。
    /// 换手或大幅跳变时重置速度，避免拖尾/甩飞。
    @discardableResult
    func smoothedTip(
        for raw: CGPoint,
        hand: String,
        now: CFTimeInterval = CACurrentMediaTime(),
        pinchActive: Bool = false,
        confidence: Float = 1.0
    ) -> CGPoint {
        guard let prev = smoothedTip, smoothedHand == hand else {
            resetTipState(to: raw, hand: hand, now: now)
            return raw
        }
        let jump = hypot(raw.x - prev.x, raw.y - prev.y)
        if jump > jumpResetPixels {
            resetTipState(to: raw, hand: hand, now: now)
            return raw
        }

        // 捏合瞬间拇指靠拢会带偏 Vision 的食指指尖 2D 坐标，
        // 如果照常预测就会让光标在按下的一刹那跳到相邻按钮（误触主因）。
        // 捏合期间大幅压低增益并清零速度，把光标稳稳锁在按钮上。
        if pinchActive {
            let locked = CGPoint(
                x: prev.x + (raw.x - prev.x) * 0.18,
                y: prev.y + (raw.y - prev.y) * 0.18
            )
            smoothedTip = locked
            tipVelocity = .zero
            lastSampleTime = now
            smoothedHand = hand
            return locked
        }

        let dt = min(max(now - lastSampleTime, 0.001), 0.10)
        let predicted = CGPoint(
            x: prev.x + tipVelocity.x * dt,
            y: prev.y + tipVelocity.y * dt
        )
        let residual = CGPoint(x: raw.x - predicted.x, y: raw.y - predicted.y)
        // 残差越大说明手指正在快速移动，立刻提高增益跟手；静止时回到低增益压抖。
        let responsiveness = min(max((hypot(residual.x, residual.y) - 4) / 36, 0), 1)
        // Vision 关键点置信度低时收紧增益，避免一次误检把光标拽走（下限 0.45 保证弱置信度也跟手）。
        let trust = min(max(CGFloat(confidence), 0.45), 1.0)
        let alpha = (alphaIdle + (alphaMoving - alphaIdle) * responsiveness) * trust
        let beta = (betaIdle + (betaMoving - betaIdle) * responsiveness) * trust
        let next = CGPoint(
            x: predicted.x + alpha * residual.x,
            y: predicted.y + alpha * residual.y
        )
        var velocity = CGPoint(
            x: tipVelocity.x + beta * residual.x / dt,
            y: tipVelocity.y + beta * residual.y / dt
        )
        // 方向反转时旧速度会把圆盘推过靶心，直接按新残差重设对应轴的速度。
        if tipVelocity.x * residual.x < 0, abs(residual.x) > 6 {
            velocity.x = residual.x / dt * 0.5
        }
        if tipVelocity.y * residual.y < 0, abs(residual.y) > 6 {
            velocity.y = residual.y / dt * 0.5
        }
        let speed = hypot(velocity.x, velocity.y)
        if speed > maxTipSpeed {
            let k = maxTipSpeed / speed
            velocity = CGPoint(x: velocity.x * k, y: velocity.y * k)
        }

        smoothedTip = next
        tipVelocity = velocity
        lastSampleTime = now
        smoothedHand = hand
        return next
    }

    private func resetTipState(to point: CGPoint, hand: String, now: CFTimeInterval) {
        smoothedTip = point
        tipVelocity = .zero
        lastSampleTime = now
        smoothedHand = hand
    }

    /// 同手优先，但锁定手不在时立刻切到当前置信度最高的手，绝不返回 nil 冻结圆盘。
    /// 传入 `lastTip` 时，如果锁定手明显跳远而另一只手正好贴着上一次指尖位置，
    /// 就主动换手——避免双手入画后圆盘被先锁定的那只手带走。
    func selectHand(from candidates: [HandSample], lastTip: CGPoint? = nil) -> HandSample? {
        guard !candidates.isEmpty else { return nil }
        if !lockedHand.isEmpty, let same = candidates.first(where: { $0.handName == lockedHand }) {
            if let lastTip,
               let other = candidates.first(where: { $0.handName != lockedHand }),
               other.confidence >= same.confidence - 0.10 {
                let sameDistance = hypot(same.fingertip.x - lastTip.x,
                                         same.fingertip.y - lastTip.y)
                let otherDistance = hypot(other.fingertip.x - lastTip.x,
                                          other.fingertip.y - lastTip.y)
                if sameDistance > 120, otherDistance < 60 {
                    lockedHand = other.handName
                    return other
                }
            }
            return same
        }
        let best = candidates.max { $0.confidence < $1.confidence }!
        lockedHand = best.handName
        return best
    }

    /// 是否处于捏合瞬间的短锁光标窗口（仅供自检与诊断读取）。
    var isPinchLockActive: Bool { CACurrentMediaTime() < pinchLockUntil }

    /// 当前样本是否构成一次"新捏合"（带迟滞、防抖与冷却）。
    func isPinch(_ sample: HandSample) -> Bool {
        let now = CACurrentMediaTime()
        let ratio = sample.pinchRatio

        // 迟滞：捏合后必须先明显张开手，才会重新允许下一次捏合。
        if ratio > releaseThreshold {
            pinchArmed = true
            pinchFrames = 0
        }
        guard pinchArmed, now >= pinchCooldownUntil else { return false }

        if ratio < pinchThreshold {
            pinchFrames += 1
            if pinchFrames >= pinchRequiredFrames {
                pinchFrames = 0
                pinchArmed = false
                // 冷却 0.22s：两次捏合之间不必等太久；连发防护仍由 pinchArmed 迟滞
                // （必须张手超过 releaseThreshold 0.52 才能再次捏合）保证，不会误触连发。
                pinchCooldownUntil = now + 0.22
                pinchLockUntil = now + pinchLockDuration
                return true
            }
        } else {
            pinchFrames = 0
        }
        return false
    }

    /// 把 Vision「旋正后、左下原点」的归一化关键点，逆旋转回原始 capturedImage
    /// 「左上原点」的归一化坐标，供 ARFrame.displayTransform 使用。
    ///
    /// 推导（W×H 原始横屏 sensor，Vision 的 orientation 指明如何旋正）：
    /// - .up：无旋转 → (vx, 1-vy)
    /// - .down：180° → (1-vx, vy)
    /// - .right：顺时针 90° → (1-vy, 1-vx)
    /// - .left：逆时针 90° → (vy, vx)
    static func rawImageNormalized(
        from norm: CGPoint,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        let vx = min(max(norm.x, 0), 1)
        let vy = min(max(norm.y, 0), 1)
        switch orientation {
        case .up, .upMirrored:
            return CGPoint(x: vx, y: 1 - vy)
        case .down, .downMirrored:
            return CGPoint(x: 1 - vx, y: vy)
        case .right, .rightMirrored:
            return CGPoint(x: 1 - vy, y: 1 - vx)
        case .left, .leftMirrored:
            return CGPoint(x: vy, y: vx)
        @unknown default:
            return CGPoint(x: vx, y: 1 - vy)
        }
    }

    /// Vision 归一化点 → ARView 屏幕像素（左上原点）。
    /// 这是精准度核心：走 ARKit 自己的 displayTransform，与摄像头画面逐像素对齐。
    static func screenPoint(
        from norm: CGPoint,
        display: CGAffineTransform,
        viewSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        let raw = rawImageNormalized(from: norm, orientation: orientation)
        let viewNorm = raw.applying(display)
        return CGPoint(
            x: viewNorm.x * max(viewSize.width, 1),
            y: viewNorm.y * max(viewSize.height, 1)
        )
    }

    /// 指尖沿「掌指关节 → 指尖」方向小幅外推，补偿 Vision 把点落在指尖偏后的系统偏差。
    /// MCP 置信度不足时原样返回，避免放大噪声。
    static func extrapolatedTip(
        indexTip: CGPoint,
        indexMCP: CGPoint?,
        factor: CGFloat = 0.10
    ) -> CGPoint {
        guard let mcp = indexMCP else { return indexTip }
        let dx = indexTip.x - mcp.x
        let dy = indexTip.y - mcp.y
        // 掌指距离过小说明关节不稳，不外推。
        guard hypot(dx, dy) > 0.015 else { return indexTip }
        return CGPoint(x: indexTip.x + dx * factor, y: indexTip.y + dy * factor)
    }

    /// 在屏幕空间沿「掌指关节 → 指尖」方向外推，补偿 Vision 把点落在指尖偏后的偏差。
    /// 与归一化空间外推相比，竖屏下 x/y 尺度不同也不会把光标往某一轴拉偏；
    /// 同时用 maxOffset 限制像素偏移，避免手很大时冲过指尖。
    static func extrapolatedScreenTip(
        indexTip: CGPoint,
        indexMCP: CGPoint?,
        factor: CGFloat = 0.07,
        maxOffset: CGFloat = 8
    ) -> CGPoint {
        guard let mcp = indexMCP else { return indexTip }
        let dx = indexTip.x - mcp.x
        let dy = indexTip.y - mcp.y
        let distance = hypot(dx, dy)
        guard distance > 12 else { return indexTip }
        let offset = min(distance * factor, maxOffset)
        return CGPoint(x: indexTip.x + dx / distance * offset,
                       y: indexTip.y + dy / distance * offset)
    }

    /// 掌宽归一化的捏合比例。indexMCP/littleMCP 不可用时退回到"画幅宽度 22%"的近似掌宽。
    static func pinchRatio(
        indexTip: CGPoint,
        thumbTip: CGPoint,
        indexMCP: CGPoint?,
        littleMCP: CGPoint?,
        imageResolution: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> Float {
        // Vision 的 x/y 分别按宽/高归一化；把 y 折算成"宽度单位"后距离才与朝向无关。
        let yScale = 1.0 / rotatedImageAspect(
            imageResolution: imageResolution,
            orientation: orientation
        )
        let dx = indexTip.x - thumbTip.x
        let dy = (indexTip.y - thumbTip.y) * yScale
        let pinch = hypot(dx, dy)

        let palm: CGFloat
        if let mcpA = indexMCP, let mcpB = littleMCP {
            let pdx = mcpA.x - mcpB.x
            let pdy = (mcpA.y - mcpB.y) * yScale
            palm = hypot(pdx, pdy)
        } else {
            palm = 0
        }
        // 掌宽太小说明小指关节被遮挡（指向时很常见），改用食指长度反推掌宽，
        // 比固定画幅比例更贴合手离摄像头的真实距离，捏合判定远近一致。
        let scale: CGFloat
        if palm > 0.02 {
            scale = palm
        } else if let mcp = indexMCP {
            let fdx = indexTip.x - mcp.x
            let fdy = (indexTip.y - mcp.y) * yScale
            let finger = hypot(fdx, fdy)
            scale = finger > 0.02 ? finger / 0.65 : 0.22
        } else {
            scale = 0.22
        }
        return Float(pinch / scale)
    }

    private static func isPortrait(_ orientation: CGImagePropertyOrientation) -> Bool {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored: return true
        default: return false
        }
    }

    private static func rotatedImageAspect(
        imageResolution: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> CGFloat {
        let w = max(imageResolution.width, 1)
        let h = max(imageResolution.height, 1)
        return isPortrait(orientation) ? h / w : w / h
    }

    // MARK: - MediaPipe Hand Landmarker（只在 visionQueue 调用）

    private func ensureMediaPipe() -> HandLandmarker? {
        if let handLandmarker {
            mediaPipeInitError = nil
            return handLandmarker
        }
        guard let modelPath = Bundle.main.path(forResource: "hand_landmarker", ofType: "task") else {
            mediaPipeInitError = "缺少 hand_landmarker.task"
            return nil
        }
        var options = HandLandmarkerOptions()
        options.baseOptions.modelAssetPath = modelPath
        // 本类已有独立串行队列与 20fps 节流，用同步 .video 模式保证时间戳单调递增、
        // 不引入异步回调重入，且忙碌时直接丢帧不积压。
        options.runningMode = .video
        options.numHands = 2
        options.minHandDetectionConfidence = 0.5
        options.minHandPresenceConfidence = 0.5
        options.minTrackingConfidence = 0.5
        do {
            let marker = try HandLandmarker(options: options)
            mediaPipeInitError = nil
            handLandmarker = marker
            return marker
        } catch {
            mediaPipeInitError = error.localizedDescription
            return nil
        }
    }

    private func detectMediaPipeSync(
        pixelBuffer: CVPixelBuffer,
        display: CGAffineTransform,
        viewSize: CGSize
    ) -> HandSample? {
        guard let marker = ensureMediaPipe(),
              let mpImage = try? MPImage(pixelBuffer: pixelBuffer) else { return nil }
        mediaPipeTimestamp += 1
        guard let result = try? marker.detect(
            videoFrame: mpImage,
            timestampInMilliseconds: mediaPipeTimestamp
        ) else { return nil }

        let imageResolution = CGSize(
            width: CGFloat(CVPixelBufferGetWidth(pixelBuffer)),
            height: CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        )
        var candidates: [HandSample] = []
        for (hands, landmarks) in zip(result.handedness, result.landmarks) {
            guard landmarks.count > 17 else { continue }
            let indexTip = landmarks[8]
            let thumbTip = landmarks[4]
            let indexMCP = landmarks[5]
            let littleMCP = landmarks[17]
            let wristPoint = landmarks[0]
            // MediaPipe 关键点已是原始 capturedImage 的「左上原点」归一化坐标，
            // 不再经过 Vision 的逆旋转，直接用 ARFrame.displayTransform 即可。
            let tipScreen = Self.rawScreenPoint(
                from: CGPoint(x: CGFloat(indexTip.x), y: CGFloat(indexTip.y)),
                display: display, viewSize: viewSize
            )
            let mcpScreen = Self.rawScreenPoint(
                from: CGPoint(x: CGFloat(indexMCP.x), y: CGFloat(indexMCP.y)),
                display: display, viewSize: viewSize
            )
            let littleMCPScreen = Self.rawScreenPoint(
                from: CGPoint(x: CGFloat(littleMCP.x), y: CGFloat(littleMCP.y)),
                display: display, viewSize: viewSize
            )
            let screen = Self.extrapolatedScreenTip(indexTip: tipScreen, indexMCP: mcpScreen)
            let palmCenter = CGPoint(
                x: (mcpScreen.x + littleMCPScreen.x) / 2,
                y: (mcpScreen.y + littleMCPScreen.y) / 2
            )
            let pinch = Self.rawPinchRatio(
                indexTip: CGPoint(x: CGFloat(indexTip.x), y: CGFloat(indexTip.y)),
                thumbTip: CGPoint(x: CGFloat(thumbTip.x), y: CGFloat(thumbTip.y)),
                indexMCP: CGPoint(x: CGFloat(indexMCP.x), y: CGFloat(indexMCP.y)),
                littleMCP: CGPoint(x: CGFloat(littleMCP.x), y: CGFloat(littleMCP.y)),
                imageResolution: imageResolution
            )
            let label = hands.first?.categoryName ?? ""
            let handName: String
            if label.lowercased().contains("left") {
                handName = L10n.tr("hand.left")
            } else if label.lowercased().contains("right") {
                handName = L10n.tr("hand.right")
            } else {
                handName = L10n.tr("hand.any")
            }
            candidates.append(HandSample(
                fingertip: screen,
                confidence: Float(hands.first?.score ?? 0.9),
                handName: handName,
                pinchRatio: pinch,
                palmWidth: hypot(mcpScreen.x - littleMCPScreen.x,
                                 mcpScreen.y - littleMCPScreen.y),
                palmCenter: palmCenter,
                wrist: Self.rawScreenPoint(
                    from: CGPoint(x: CGFloat(wristPoint.x), y: CGFloat(wristPoint.y)),
                    display: display, viewSize: viewSize
                )
            ))
        }
        return finalizeSample(from: candidates, viewSize: viewSize)
    }

    /// 原始 capturedImage 归一化坐标（左上原点）→ ARView 屏幕像素。
    static func rawScreenPoint(
        from raw: CGPoint,
        display: CGAffineTransform,
        viewSize: CGSize
    ) -> CGPoint {
        let viewNorm = raw.applying(display)
        return CGPoint(
            x: viewNorm.x * max(viewSize.width, 1),
            y: viewNorm.y * max(viewSize.height, 1)
        )
    }

    /// MediaPipe 原始画幅归一化坐标下的掌宽归一化捏合比例。
    static func rawPinchRatio(
        indexTip: CGPoint,
        thumbTip: CGPoint,
        indexMCP: CGPoint,
        littleMCP: CGPoint,
        imageResolution: CGSize
    ) -> Float {
        let yScale = max(imageResolution.height, 1) / max(imageResolution.width, 1)
        let dx = indexTip.x - thumbTip.x
        let dy = (indexTip.y - thumbTip.y) * yScale
        let pinch = hypot(dx, dy)
        let palm = hypot((indexMCP.x - littleMCP.x), (indexMCP.y - littleMCP.y) * yScale)
        let scale = palm > 0.02 ? palm : 0.22
        return Float(pinch / scale)
    }

    // MARK: - 内部（只在 visionQueue 调用）

    /// 屏幕点是否落在画面合理范围内（允许 15% 边缘余量）。
    /// 旋转设备瞬间 orientation 缓存可能滞后一帧，错映射会导致圆盘飞到另一侧，直接丢弃该帧。
    static func isWithinViewBounds(_ point: CGPoint, viewSize: CGSize) -> Bool {
        let w = max(viewSize.width, 1)
        let h = max(viewSize.height, 1)
        return point.x >= -w * 0.15 && point.x <= w * 1.15
            && point.y >= -h * 0.15 && point.y <= h * 1.15
    }

    private func finalizeSample(from candidates: [HandSample], viewSize: CGSize) -> HandSample? {
        guard let chosen = selectHand(from: candidates, lastTip: smoothedTip) else { return nil }
        // chirality 单帧抖动会触发 smoothedTip 的手切换重置，导致指尖突然跳一下；
        // 连续 2 帧稳定后才换锁定的手名，既保留换手灵敏度又滤掉抖动。
        let name = chosen.handName
        if stableHand.isEmpty || name == stableHand {
            stableHand = name
            switchCandidate = ""
            switchFrames = 0
        } else if name == switchCandidate {
            switchFrames += 1
            if switchFrames >= 2 {
                stableHand = name
                switchCandidate = ""
                switchFrames = 0
            }
        } else {
            switchCandidate = name
            switchFrames = 1
        }
        var result = chosen
        result.handName = stableHand
        let now = CACurrentMediaTime()
        // 只在捏合触发后的 0.12s 内锁光标防误触；持续捏着搬运人物时恢复 α-β 跟手，
        // 不再因 pinchRatio 一直低于阈值而把光标永久压成 0.18 增益。
        let pinchActive = now < pinchLockUntil
        result.fingertip = smoothedTip(
            for: chosen.fingertip,
            hand: stableHand,
            now: now,
            pinchActive: pinchActive,
            confidence: chosen.confidence
        )
        guard Self.isWithinViewBounds(result.fingertip, viewSize: viewSize) else { return nil }
        return result
    }

    private func detectSync(
        pixelBuffer: CVPixelBuffer,
        display: CGAffineTransform,
        viewSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> HandSample? {
        let handler = VNImageRequestHandler(
            cvPixelBuffer: pixelBuffer,
            orientation: orientation,
            options: [:]
        )
        try? handler.perform([request])
        guard let observations = request.results, !observations.isEmpty else { return nil }

        var candidates: [HandSample] = []
        let imageResolution = CGSize(
            width: CGFloat(CVPixelBufferGetWidth(pixelBuffer)),
            height: CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        )
        for observation in observations {
            if let sample = makeSample(
                from: observation,
                display: display,
                viewSize: viewSize,
                imageResolution: imageResolution,
                orientation: orientation
            ) {
                candidates.append(sample)
            }
        }
        return finalizeSample(from: candidates, viewSize: viewSize)
    }

    private func makeSample(
        from observation: VNHumanHandPoseObservation,
        display: CGAffineTransform,
        viewSize: CGSize,
        imageResolution: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> HandSample? {
        // 指向确认只依赖食指指尖：拇指常被遮挡，不再把它作为必需条件，
        // 大幅提高"随手一指"的检出率。捏合比例仍保留供自检，拇指缺失时给个中性值。
        guard let indexTip = try? observation.recognizedPoint(.indexTip),
              indexTip.confidence > 0.25 else { return nil }

        let indexNorm = CGPoint(x: CGFloat(indexTip.location.x), y: CGFloat(indexTip.location.y))
        let indexMCP = try? observation.recognizedPoint(.indexMCP)
        let littleMCP = try? observation.recognizedPoint(.littleMCP)
        let wrist = try? observation.recognizedPoint(.wrist)
        let mcpA: CGPoint? = (indexMCP.map { $0.confidence > 0.2 } == true)
            ? CGPoint(x: CGFloat(indexMCP!.location.x), y: CGFloat(indexMCP!.location.y)) : nil
        let mcpB: CGPoint? = (littleMCP.map { $0.confidence > 0.2 } == true)
            ? CGPoint(x: CGFloat(littleMCP!.location.x), y: CGFloat(littleMCP!.location.y)) : nil

        let tipScreen = Self.screenPoint(
            from: indexNorm,
            display: display,
            viewSize: viewSize,
            orientation: orientation
        )
        let mcpScreen = mcpA.map {
            Self.screenPoint(from: $0, display: display,
                             viewSize: viewSize, orientation: orientation)
        }
        let littleMCPScreen = mcpB.map {
            Self.screenPoint(from: $0, display: display,
                             viewSize: viewSize, orientation: orientation)
        }
        let wristScreen = (wrist.map { $0.confidence > 0.2 } == true)
            ? Self.screenPoint(from: CGPoint(x: CGFloat(wrist!.location.x),
                                             y: CGFloat(wrist!.location.y)),
                               display: display, viewSize: viewSize,
                               orientation: orientation)
            : nil
        let screen = Self.extrapolatedScreenTip(indexTip: tipScreen, indexMCP: mcpScreen)
        let palmCenter: CGPoint?
        let palmWidth: CGFloat
        if let mcpScreen, let littleMCPScreen {
            palmCenter = CGPoint(x: (mcpScreen.x + littleMCPScreen.x) / 2,
                                 y: (mcpScreen.y + littleMCPScreen.y) / 2)
            palmWidth = hypot(mcpScreen.x - littleMCPScreen.x,
                              mcpScreen.y - littleMCPScreen.y)
        } else {
            palmCenter = wristScreen.map {
                CGPoint(x: (tipScreen.x + $0.x) / 2, y: (tipScreen.y + $0.y) / 2)
            }
            palmWidth = 0
        }

        let pinch: Float
        if let thumbTip = try? observation.recognizedPoint(.thumbTip), thumbTip.confidence > 0.12 {
            pinch = Self.pinchRatio(
                indexTip: indexNorm,
                thumbTip: CGPoint(x: CGFloat(thumbTip.location.x), y: CGFloat(thumbTip.location.y)),
                indexMCP: mcpA,
                littleMCP: mcpB,
                imageResolution: imageResolution,
                orientation: orientation
            )
        } else {
            pinch = 1.0
        }

        let handName: String
        switch observation.chirality {
        case .left: handName = L10n.tr("hand.left")
        case .right: handName = L10n.tr("hand.right")
        case .unknown: handName = L10n.tr("hand.any")
        @unknown default: handName = L10n.tr("hand.any")
        }

        return HandSample(
            fingertip: screen,
            confidence: indexTip.confidence,
            handName: handName,
            pinchRatio: pinch,
            palmWidth: palmWidth,
            palmCenter: palmCenter,
            wrist: wristScreen
        )
    }
}

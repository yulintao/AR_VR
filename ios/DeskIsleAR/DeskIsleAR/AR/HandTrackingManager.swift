import Foundation
import ARKit
import Vision
import ImageIO
import QuartzCore

/// 用手势指向桌面放置人物。
///
/// iOS 的 ARKit 没有手部骨骼 API（ARHandAnchor 只在 visionOS），所以走 Vision 的
/// VNDetectHumanHandPoseRequest：从 ARFrame 的摄像头画面里检出 2D 指尖关键点，
/// 再把归一化坐标映射到屏幕，交给现有的"点屏幕放人"链路。
///
/// 真机稳定性设计：
/// - 用 frame.camera.imageResolution 的真实宽高比做坐标映射，不硬编码 3:4。
/// - 指尖坐标做指数平滑 + 跳变重置，消除 Vision 2D 关键点的抖动。
/// - 捏合距离用掌宽（indexMCP↔littleMCP）归一化，手离摄像头远近都能稳定判定。
/// - 捏合加迟滞：必须明显张开手才能再次捏合，避免一直捏着连发放置。
/// - 锁定当前手 + 换手滞后，防止左右手置信度波动导致圆盘来回跳。
/// - 10 fps 节流 + 只在开关打开时跑，避免常开拖累跳舞帧率和耗电。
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
    }

    private let request: VNDetectHumanHandPoseRequest = {
        let r = VNDetectHumanHandPoseRequest()
        r.maximumHandCount = 2
        return r
    }()

    /// 节流：两次检测至少间隔 0.1 秒（10 fps）。
    private var lastDetect: CFTimeInterval = 0
    private let interval: CFTimeInterval

    // MARK: 捏合判定
    /// 连续多少帧低于阈值才确认（0.2 秒防误触）。
    private let pinchRequiredFrames = 2
    private var pinchFrames = 0
    /// 捏合阈值：拇指食指尖距离 / 掌宽。
    private let pinchThreshold: Float = 0.32
    /// 松开阈值：明显高于捏合阈值，构成迟滞，防止持续捏合连发。
    private let releaseThreshold: Float = 0.48
    /// 触发一次后是否允许再次捏合（必须先张开手）。
    private var pinchArmed = true
    /// 捏合后冷却 1 秒，避免快速开合连发多次放置。
    private var pinchCooldownUntil: CFTimeInterval = 0

    // MARK: 指尖平滑
    private var smoothedTip: CGPoint?
    private var smoothedHand: String = ""
    /// EMA 系数：每帧向新位置靠近 40%，平滑且不迟钝。
    private let smoothAlpha: CGFloat = 0.4
    /// 单帧位移超过该像素值视为误检跳变，直接重置平滑避免拖尾。
    private let jumpResetPixels: CGFloat = 160

    // MARK: 手锁定（防左右手来回跳）
    private var lockedHand: String = ""
    private var switchCandidate: String = ""
    private var switchFrames = 0
    private let switchRequiredFrames = 2

    init(interval: CFTimeInterval = 0.1) {
        self.interval = interval
    }

    /// 开关关闭时重置，避免下次开启残留旧捏合、节流、平滑和手锁定状态。
    func reset() {
        lastDetect = 0
        pinchFrames = 0
        pinchArmed = true
        pinchCooldownUntil = 0
        smoothedTip = nil
        smoothedHand = ""
        lockedHand = ""
        switchCandidate = ""
        switchFrames = 0
    }

    /// 从相机帧检测手。返回 nil 表示这一帧被节流跳过、没检测到手或正在确认换手。
    /// - Parameters:
    ///   - frame: 当前 AR 帧，用它的 capturedImage 检测（在回调线程调用，别放主线程）。
    ///   - viewSize: ARView 屏幕尺寸，用于把归一化坐标映射到屏幕像素。
    ///   - imageResolution: frame.camera.imageResolution，真实传感器分辨率。
    ///   - orientation: 设备朝向，用于把摄像头 Sensor 图像旋正到屏幕坐标。
    func detect(
        in frame: ARFrame,
        viewSize: CGSize,
        imageResolution: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> HandSample? {
        let now = CACurrentMediaTime()
        guard now - lastDetect >= interval else { return nil }
        lastDetect = now

        let pixelBuffer = frame.capturedImage
        let handler = VNImageRequestHandler(
            cvPixelBuffer: pixelBuffer,
            orientation: orientation,
            options: [:]
        )
        try? handler.perform([request])
        guard let observations = request.results, !observations.isEmpty else { return nil }

        var candidates: [HandSample] = []
        for observation in observations {
            if let sample = makeSample(
                from: observation,
                viewSize: viewSize,
                imageResolution: imageResolution,
                orientation: orientation
            ) {
                candidates.append(sample)
            }
        }
        guard !candidates.isEmpty else { return nil }

        guard let chosen = selectHand(from: candidates) else { return nil }
        var result = chosen
        result.fingertip = smoothedTip(for: chosen.fingertip, hand: chosen.handName)
        return result
    }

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
                pinchCooldownUntil = now + 1.0
                return true
            }
        } else {
            pinchFrames = 0
        }
        return false
    }

    // MARK: - 可独立测试的纯逻辑

    /// 对指尖屏幕坐标做指数平滑；换手或大幅跳变时重置，避免拖尾。
    func smoothedTip(for raw: CGPoint, hand: String) -> CGPoint {
        guard let prev = smoothedTip, smoothedHand == hand else {
            smoothedTip = raw
            smoothedHand = hand
            return raw
        }
        let jump = hypot(raw.x - prev.x, raw.y - prev.y)
        if jump > jumpResetPixels {
            smoothedTip = raw
            smoothedHand = hand
            return raw
        }
        let next = CGPoint(
            x: prev.x + (raw.x - prev.x) * smoothAlpha,
            y: prev.y + (raw.y - prev.y) * smoothAlpha
        )
        smoothedTip = next
        return next
    }

    /// 锁定当前手，避免左右手置信度波动导致圆盘来回跳。
    /// 返回 nil 表示锁定手暂时消失且尚未确认换手，调用方应保持上一帧圆盘。
    func selectHand(from candidates: [HandSample]) -> HandSample? {
        // 已锁定的手仍在画面里：继续用它。
        if !lockedHand.isEmpty, let locked = candidates.first(where: { $0.handName == lockedHand }) {
            switchCandidate = ""
            switchFrames = 0
            return locked
        }
        // 还没有锁定：选置信度最高的手并锁定。
        if lockedHand.isEmpty {
            let best = candidates.max { $0.confidence < $1.confidence }!
            lockedHand = best.handName
            return best
        }
        // 锁定手离开画面：另一只手连续出现几帧才切换，避免偶发误判。
        let top = candidates.max { $0.confidence < $1.confidence }!
        if top.handName == switchCandidate {
            switchFrames += 1
        } else {
            switchCandidate = top.handName
            switchFrames = 1
        }
        if switchFrames >= switchRequiredFrames {
            lockedHand = top.handName
            switchCandidate = ""
            switchFrames = 0
            return top
        }
        return nil
    }

    /// 把 Vision 归一化坐标映射到 ARView 屏幕像素（真实分辨率 + aspect fill）。
    static func screenPoint(
        from norm: CGPoint,
        viewSize: CGSize,
        imageResolution: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        let viewW = max(viewSize.width, 1)
        let viewH = max(viewSize.height, 1)
        let imageAspect = rotatedImageAspect(
            imageResolution: imageResolution,
            orientation: orientation
        )

        // Vision 归一化坐标（左下原点）→ 左上原点。
        let ux = min(max(norm.x, 0), 1)
        let uy = 1 - min(max(norm.y, 0), 1)

        // 把图像表示为逻辑尺寸 (imageAspect, 1)，按 aspect fill 铺满 view。
        let scale = max(viewW / imageAspect, viewH)
        let drawnW = imageAspect * scale
        let drawnH = scale
        let offsetX = (drawnW - viewW) / 2
        let offsetY = (drawnH - viewH) / 2

        return CGPoint(
            x: ux * drawnW - offsetX,
            y: uy * drawnH - offsetY
        )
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
        // 掌宽太小说明关节置信度不足，退回经验掌宽，避免除零放大噪声。
        let scale = palm > 0.02 ? palm : 0.22
        return Float(pinch / scale)
    }

    /// orientation 旋正后是否为竖幅。
    private static func isPortrait(_ orientation: CGImagePropertyOrientation) -> Bool {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored: return true
        default: return false
        }
    }

    /// 旋正后图像的宽高比：竖屏 = sensorH/sensorW，横屏 = sensorW/sensorH。
    private static func rotatedImageAspect(
        imageResolution: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> CGFloat {
        let w = max(imageResolution.width, 1)
        let h = max(imageResolution.height, 1)
        return isPortrait(orientation) ? h / w : w / h
    }

    // MARK: - 内部

    private func makeSample(
        from observation: VNHumanHandPoseObservation,
        viewSize: CGSize,
        imageResolution: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> HandSample? {
        guard let indexTip = try? observation.recognizedPoint(.indexTip),
              let thumbTip = try? observation.recognizedPoint(.thumbTip),
              indexTip.confidence > 0.2,
              thumbTip.confidence > 0.2 else { return nil }

        let indexNorm = CGPoint(x: CGFloat(indexTip.location.x), y: CGFloat(indexTip.location.y))
        let screen = Self.screenPoint(
            from: indexNorm,
            viewSize: viewSize,
            imageResolution: imageResolution,
            orientation: orientation
        )

        let indexMCP = try? observation.recognizedPoint(.indexMCP)
        let littleMCP = try? observation.recognizedPoint(.littleMCP)
        let mcpA: CGPoint? = (indexMCP.map { $0.confidence > 0.2 } == true)
            ? CGPoint(x: CGFloat(indexMCP!.location.x), y: CGFloat(indexMCP!.location.y)) : nil
        let mcpB: CGPoint? = (littleMCP.map { $0.confidence > 0.2 } == true)
            ? CGPoint(x: CGFloat(littleMCP!.location.x), y: CGFloat(littleMCP!.location.y)) : nil

        let pinch = Self.pinchRatio(
            indexTip: indexNorm,
            thumbTip: CGPoint(x: CGFloat(thumbTip.location.x), y: CGFloat(thumbTip.location.y)),
            indexMCP: mcpA,
            littleMCP: mcpB,
            imageResolution: imageResolution,
            orientation: orientation
        )

        let handName: String
        switch observation.chirality {
        case .left: handName = "左手"
        case .right: handName = "右手"
        case .unknown: handName = "手"
        @unknown default: handName = "手"
        }

        return HandSample(
            fingertip: screen,
            confidence: indexTip.confidence,
            handName: handName,
            pinchRatio: pinch
        )
    }
}

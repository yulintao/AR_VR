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
/// 设计取舍：
/// - 最多检两只手，取置信度最高的那只，左右手都能用。
/// - 10 fps 节流 + 只在开关打开时跑，避免常开拖累跳舞帧率和耗电。
/// - 检测在 ARSession 回调线程同步跑（不占主线程），结果作为值类型抛回主线程。
/// - 捏合（拇指尖 + 食指尖靠近）作确认，连续 N 帧成立才算，防误触。
final class HandTrackingManager {

    /// 一次检测的结果（值类型，可安全跨线程传递）。
    struct HandSample {
        /// 食指指尖在 ARView 屏幕上的坐标（像素，左上原点）。
        var fingertip: CGPoint
        /// 食指指尖置信度。
        var confidence: Float
        /// 左右手（"左手"/"右手"）。
        var handName: String
        /// 拇指尖与食指尖的归一化距离，越小越接近捏合。
        var pinchDistance: Float
    }

    private let request: VNDetectHumanHandPoseRequest = {
        let r = VNDetectHumanHandPoseRequest()
        r.maximumHandCount = 2
        return r
    }()

    /// 节流：两次检测至少间隔 0.1 秒（10 fps）。
    private var lastDetect: CFTimeInterval = 0
    private let interval: CFTimeInterval

    /// 捏合防抖：连续多少帧距离低于阈值才确认。
    private var pinchFrames = 0
    private let pinchRequiredFrames = 2
    /// 捏合阈值（归一化坐标下的距离），约画面宽度的 4.5%。
    private let pinchThreshold: Float = 0.045
    /// 捏合后冷却 1 秒，避免一次捏合连发多次放置。
    private var pinchCooldownUntil: CFTimeInterval = 0

    init(interval: CFTimeInterval = 0.1) {
        self.interval = interval
    }

    /// 开关关闭时重置，避免下次开启残留旧捏合/节流时间。
    func reset() {
        lastDetect = 0
        pinchFrames = 0
        pinchCooldownUntil = 0
    }

    /// 从相机帧检测手。返回 nil 表示这一帧被节流跳过或没检测到手。
    /// - Parameters:
    ///   - frame: 当前 AR 帧，用它的 capturedImage 检测（在回调线程调用，别放主线程）。
    ///   - viewSize: ARView 屏幕尺寸，用于把归一化坐标映射到屏幕像素。
    ///   - orientation: 设备朝向，用于把摄像头 Sensor 图像旋正到屏幕坐标。
    func detect(
        in frame: ARFrame,
        viewSize: CGSize,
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

        // 取置信度最高的手；左右手一视同仁，谁清晰用谁。
        var best: HandSample?
        for observation in observations {
            guard let sample = makeSample(
                from: observation,
                viewSize: viewSize,
                orientation: orientation
            ) else { continue }
            if best == nil || sample.confidence > best!.confidence {
                best = sample
            }
        }
        return best
    }

    /// 当前样本是否构成一次"新捏合"（带防抖与冷却）。
    func isPinch(_ sample: HandSample) -> Bool {
        let now = CACurrentMediaTime()
        guard now >= pinchCooldownUntil else { return false }

        if sample.pinchDistance < pinchThreshold {
            pinchFrames += 1
            if pinchFrames >= pinchRequiredFrames {
                pinchFrames = 0
                pinchCooldownUntil = now + 1.0
                return true
            }
        } else {
            pinchFrames = 0
        }
        return false
    }

    // MARK: - 内部

    private func makeSample(
        from observation: VNHumanHandPoseObservation,
        viewSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> HandSample? {
        guard let indexTip = try? observation.recognizedPoint(.indexTip),
              let thumbTip = try? observation.recognizedPoint(.thumbTip),
              indexTip.confidence > 0.2,
              thumbTip.confidence > 0.2 else { return nil }

        // Vision 坐标：左下原点，x 右 y 上，归一化 0...1。
        let indexNorm = CGPoint(x: CGFloat(indexTip.location.x), y: CGFloat(indexTip.location.y))
        let screen = screenPoint(from: indexNorm, viewSize: viewSize, orientation: orientation)

        // Vision 的 x/y 分别按宽/高归一化，直接算欧氏距离会把横竖屏混在一起。
        // 把 y 按画幅比例折算成"宽度占比"，捏合阈值在两种朝向下含义一致。
        let dx = indexTip.location.x - thumbTip.location.x
        let dy = indexTip.location.y - thumbTip.location.y
        let yScale: CGFloat = Self.isPortrait(orientation) ? 4.0 / 3.0 : 3.0 / 4.0
        let pinch = Float(hypot(dx, dy * yScale))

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
            pinchDistance: pinch
        )
    }

    /// orientation 旋正后是否为竖幅（3:4）。
    private static func isPortrait(_ orientation: CGImagePropertyOrientation) -> Bool {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored: return true
        default: return false
        }
    }

    /// 把 Vision 归一化坐标映射到 ARView 屏幕像素。
    ///
    /// Vision 坐标是"旋正后图像"的坐标（左下原点、归一化）。摄像头 Sensor 图像是
    /// 横向的，orientation 让 Vision 旋成竖屏；ARView 再以 aspect fill 铺满屏幕。
    /// 所以：y 翻转到左上原点 + 按画幅比例做 aspect fill 裁剪映射。
    private func screenPoint(
        from norm: CGPoint,
        viewSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        let viewW = max(viewSize.width, 1)
        let viewH = max(viewSize.height, 1)

        // 旋正后图像的宽高比：竖屏约 0.75（3:4），横屏约 1.333（4:3）。
        let isPortrait = Self.isPortrait(orientation)
        let imageAspect: CGFloat = isPortrait ? 0.75 : 1.0 / 0.75

        // Vision 归一化坐标（左下原点）→ 左上原点。
        let ux = min(max(norm.x, 0), 1)
        let uy = 1 - min(max(norm.y, 0), 1)

        // 把图像表示为逻辑尺寸 (imageAspect, 1)，按 aspect fill 铺满 view。
        let scale = max(viewW / imageAspect, viewH)
        let drawnW = imageAspect * scale
        let drawnH = scale
        let offsetX = (drawnW - viewW) / 2
        let offsetY = (drawnH - viewH) / 2

        let px = ux * drawnW - offsetX
        let py = uy * drawnH - offsetY
        return CGPoint(x: px, y: py)
    }
}

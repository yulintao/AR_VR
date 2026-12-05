import CoreML
import CoreVideo
import UIKit

/// 单目深度估计。模型是 Apple 发布的 Depth Anything V2 Small（Apache-2.0），
/// 已经编译成 .mlmodelc 随 IPA 一起下发，运行时不联网、不上传图片。
///
/// 输出是相对深度（数值越大越靠近观察者），取值范围因图而异，所以必须逐次归一化，
/// 不能当成米制深度用。
final class DepthAnythingEstimator {

    struct Depth {
        let width: Int
        let height: Int
        /// 归一化到 0..1，1 表示离观察者最近
        let values: [Float]
    }

    enum EstimateError: Error {
        case modelMissing
        case badInput
        case predictionFailed
        case outputMissing
        case unsupportedLayout
    }

    private let model: MLModel
    private let inputName: String
    private let outputName: String
    let inputWidth: Int
    let inputHeight: Int

    init(resourceName: String = "DepthAnythingV2SmallF16", bundle: Bundle = .main) throws {
        guard let url = bundle.url(forResource: resourceName, withExtension: "mlmodelc") else {
            throw EstimateError.modelMissing
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        model = try MLModel(contentsOf: url, configuration: config)

        let inputs = model.modelDescription.inputDescriptionsByName
        guard let input = inputs.first,
              let constraint = input.value.imageConstraint else {
            throw EstimateError.badInput
        }
        inputName = input.key
        inputWidth = constraint.pixelsWide
        inputHeight = constraint.pixelsHigh

        let outputs = model.modelDescription.outputDescriptionsByName
        guard let outputName = outputs.keys.first else { throw EstimateError.outputMissing }
        self.outputName = outputName
    }

    var describeInput: String { "\(inputName) \(inputWidth)×\(inputHeight)" }

    func estimate(from image: UIImage) throws -> Depth {
        let pixelBuffer = try makePixelBuffer(from: image)

        let provider = try MLDictionaryFeatureProvider(
            dictionary: [inputName: MLFeatureValue(pixelBuffer: pixelBuffer)]
        )
        let prediction = try model.prediction(from: provider)

        guard let array = prediction.featureValue(for: outputName)?.multiArrayValue else {
            throw EstimateError.outputMissing
        }

        // 形状通常是 [1, H, W]，也可能带一层 channel，取最后两维
        let shape = array.shape.map { $0.intValue }
        guard shape.count >= 2 else { throw EstimateError.unsupportedLayout }
        let height = shape[shape.count - 2]
        let width = shape[shape.count - 1]
        let count = width * height
        guard count > 0, count <= array.count else { throw EstimateError.unsupportedLayout }

        var raw = [Float](repeating: 0, count: count)
        if array.dataType == .float32 {
            let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
            for i in 0..<count { raw[i] = pointer[array.count - count + i] }
        } else {
            for i in 0..<count {
                raw[i] = Float(truncating: array[array.count - count + i])
            }
        }

        // 归一化：深度值本身没有绝对单位，只能按本次的最小/最大拉伸
        var minValue = Float.greatestFiniteMagnitude
        var maxValue = -Float.greatestFiniteMagnitude
        for value in raw {
            if !value.isFinite { continue }
            minValue = min(minValue, value)
            maxValue = max(maxValue, value)
        }
        let span = max(maxValue - minValue, 1e-6)
        for i in 0..<count {
            let value = raw[i].isFinite ? raw[i] : minValue
            raw[i] = min(max((value - minValue) / span, 0), 1)
        }

        return Depth(width: width, height: height, values: raw)
    }

    // MARK: - 预处理

    private func makePixelBuffer(from image: UIImage) throws -> CVPixelBuffer {
        let width = inputWidth
        let height = inputHeight
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer = buffer else {
            throw EstimateError.badInput
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { throw EstimateError.badInput }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let context = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw EstimateError.badInput }

        guard let cgImage = image.cgImage else { throw EstimateError.badInput }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }
}
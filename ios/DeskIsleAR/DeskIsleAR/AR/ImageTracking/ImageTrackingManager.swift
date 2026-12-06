import ARKit
import CoreGraphics
import UIKit

/// 图片追踪。把一张现实里的图（打印的立绘、海报、屏幕上的图）当作锚点，
/// 角色就站在那张图的位置上——手机一挪，角色跟着图走，不需要先找平面。
///
/// 这里只负责"把 UIImage 变成 ARKit 认得的参考图"，以及算好角色在图上该怎么站。
/// 会话配置与锚点生命周期在 `ARStageController` 里。
enum ImageTrackingManager {

    /// 参考图最小边长（像素）。低于这个尺寸，ARKit 提不出足够的特征点，
    /// 会出现"盯着看半天不识别"的体验，所以在入口就拦掉。
    static let minPixelSide: CGFloat = 200

    /// 参考图最长边。太大只是白白占内存和拖慢追踪，没有额外收益。
    static let maxPixelSide: CGFloat = 2048

    /// ARKit 没有单独的"图片追踪能力"标志：能跑 world tracking 的机型都支持图片追踪，
/// 所以判断设备能不能用 AR 就够了。
    static var isSupported: Bool {
        ARWorldTrackingConfiguration.isSupported
    }

    /// 做一张 ARKit 用的参考图。
    /// - Parameter physicalWidth: 那张图在现实里的宽度（米）。这个值给错，
    ///   追踪出来的距离和大小就全错，所以界面上必须让用户自己填。
    static func referenceImage(from image: UIImage, physicalWidth: CGFloat) -> ARReferenceImage? {
        guard let cg = normalizedCGImage(from: image) else { return nil }
        guard physicalWidth > 0.01, physicalWidth < 2.0 else { return nil }

        let ref = ARReferenceImage(cg, orientation: .up, physicalWidth: physicalWidth)
        ref.name = "desk.marker"
        return ref
    }

    /// 把任意来源的图片规整成 ARKit 吃得下的位图：
    /// 统一 8-bit sRGB、限制边长、去掉透明度。带 alpha 的 PNG 直接用会出现
    /// "整张图特征点都提不到"的情况，所以先铺一层白底再画。
    static func normalizedCGImage(from image: UIImage) -> CGImage? {
        let source = image.cgImage
        let width = CGFloat(source?.width ?? Int(image.size.width))
        let height = CGFloat(source?.height ?? Int(image.size.height))
        guard width >= minPixelSide, height >= minPixelSide else { return nil }

        let longest = max(width, height)
        let ratio = longest > maxPixelSide ? maxPixelSide / longest : 1
        let targetW = Int((width * ratio).rounded())
        let targetH = Int((height * ratio).rounded())
        guard targetW > 0, targetH > 0 else { return nil }

        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }

    /// 把图片锚点的变换转成"角色站着"的世界变换。
    ///
    /// ARKit 给图片锚点的坐标系是：+Z 垂直于图面向外，+X 向右，+Y 向上（在图面内）。
    /// 角色是 Y-up 的，所以要绕 X 轴转 -90°，把人从"躺"扶成"站"。
    /// 再绕新位置的 Y 轴转向相机，并补上模型自身的朝向偏移。
    static func standTransform(
        imageTransform: simd_float4x4,
        cameraPosition: SIMD3<Float>,
        modelFacingOffset: Float
    ) -> simd_float4x4 {
        let layDown = simd_float4x4(
            simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(1, 0, 0))
        )
        let base = simd_mul(imageTransform, layDown)

        let origin = SIMD3<Float>(base.columns.3.x, base.columns.3.y, base.columns.3.z)
        let toCamera = cameraPosition - origin
        let yaw = atan2(toCamera.x, toCamera.z) + modelFacingOffset

        var stand = simd_float4x4(simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0)))
        stand.columns.3 = SIMD4<Float>(origin.x, origin.y, origin.z, 1)
        return stand
    }
}
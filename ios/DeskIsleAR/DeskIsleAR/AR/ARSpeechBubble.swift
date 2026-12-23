import Foundation
import ARKit
import RealityKit
import UIKit

/// AR 场景里「角色嘴边」的对话气泡。
///
/// 世界锚点固定在原点，气泡作为子实体用世界坐标定位，避免给已加入场景的
/// AnchorEntity(world:) 重新赋值 position 导致锚定失效。每帧根据角色嘴部位置
/// 和相机方向更新位置与朝向（只有 Y 轴 yaw，保持文字竖直）。
@MainActor
final class ARSpeechBubble {

    private var anchor: AnchorEntity?
    private var plane: ModelEntity?
    private(set) var isShown: Bool = false

    /// 显示一句对话：上行是用户原句，下行是角色回应。
    func show(
        user: String,
        reply: String,
        mouth: SIMD3<Float>,
        camera: SIMD3<Float>,
        in arView: ARView
    ) {
        hide()
        guard let cgImage = Self.image(user: user, reply: reply) else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("speech.bubble.\(L10n.resolved).png")
        guard let data = UIImage(cgImage: cgImage).pngData(),
              (try? data.write(to: url, options: .atomic)) != nil,
              let texture = try? TextureResource.load(contentsOf: url) else { return }

        var mat = UnlitMaterial()
        mat.color.texture = .init(texture)
        mat.blending = .transparent(opacity: .init(floatLiteral: 1.0))
        // 气泡要浮在真实场景之前，不被桌面/角色挡住（iOS 18+ 才支持 readsDepth）。
        if #available(iOS 18.0, *) {
            mat.readsDepth = false
        }

        let entity = ModelEntity(
            mesh: .generatePlane(width: 0.14, height: 0.070),
            materials: [mat]
        )
        entity.name = "speech.bubble"

        let container = AnchorEntity(world: .zero)
        container.name = "speech.bubble.anchor"
        container.addChild(entity)
        arView.scene.addAnchor(container)
        anchor = container
        plane = entity
        isShown = true
        update(mouth: mouth, camera: camera)
    }

    /// 每帧跟随角色嘴部；相机在任意方位时气泡都转到正面朝用户。
    func update(mouth: SIMD3<Float>, camera: SIMD3<Float>) {
        guard let plane else { return }
        let toCamera = camera - mouth
        let distance = simd_length(toCamera)
        let forward = distance > 0.001 ? toCamera / distance : SIMD3<Float>(0, 0, 1)
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), forward))
        // 气泡放在嘴的右前方，尾巴朝左下指向嘴；不压住脸部和角色主体。
        let center = mouth
            + right * 0.115
            + SIMD3<Float>(0, 0.010, 0)
            + forward * 0.020
        plane.position = center
        plane.transform.rotation = simd_quatf(
            angle: atan2(forward.x, forward.z),
            axis: SIMD3<Float>(0, 1, 0)
        )
    }

    func hide() {
        anchor?.removeFromParent()
        anchor = nil
        plane = nil
        isShown = false
    }

    // MARK: - 纹理

    /// 用 CoreGraphics 画带尾巴的圆角气泡，上行小字是用户原句，下行是角色回应。
    private static func image(user: String, reply: String) -> CGImage? {
        let size = CGSize(width: 720, height: 360)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            let body = CGRect(x: 10, y: 10, width: 700, height: 300)
            let path = UIBezierPath(roundedRect: body, cornerRadius: 46)

            // 尾巴指向左下方（角色嘴在气泡左侧偏下）。
            let tail = UIBezierPath()
            tail.move(to: CGPoint(x: 118, y: body.maxY - 8))
            tail.addLine(to: CGPoint(x: 56, y: 344))
            tail.addLine(to: CGPoint(x: 188, y: body.maxY - 8))
            tail.close()

            UIColor.black.withAlphaComponent(0.74).setFill()
            path.fill()
            tail.fill()
            UIColor(red: 0.79, green: 0.85, blue: 0.93, alpha: 0.92).setStroke()
            ctx.cgContext.setLineWidth(5)
            ctx.cgContext.addPath(path.cgPath)
            ctx.cgContext.strokePath()
            ctx.cgContext.setLineWidth(4)
            ctx.cgContext.addPath(tail.cgPath)
            ctx.cgContext.strokePath()

            let userStyle = NSMutableParagraphStyle()
            userStyle.lineBreakMode = .byTruncatingTail
            let replyStyle = NSMutableParagraphStyle()
            replyStyle.lineBreakMode = .byTruncatingTail

            let userAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .medium),
                .foregroundColor: UIColor(red: 0.70, green: 0.80, blue: 0.95, alpha: 1),
                .paragraphStyle: userStyle,
            ]
            let replyAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 40, weight: .semibold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: replyStyle,
            ]

            if user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // 主动打招呼等没有用户上行的场景：把台词居中显示，不出现空的「你：」。
                reply.draw(in: CGRect(x: 44, y: 74, width: 632, height: 212),
                           withAttributes: replyAttrs)
            } else {
                (L10n.tr("bubble.you") + user).draw(in: CGRect(x: 44, y: 40, width: 632, height: 46),
                                                    withAttributes: userAttrs)
                reply.draw(in: CGRect(x: 44, y: 108, width: 632, height: 178),
                           withAttributes: replyAttrs)
            }
        }
        return image.cgImage
    }
}

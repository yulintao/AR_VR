import Foundation
import ARKit
import RealityKit
import UIKit

/// AR 摄像头画面里悬浮的 3D 交互菜单。
///
/// 挂在相机锚点上，始终浮在用户视线前方，跟着摄像头画面一起走；
/// 菜单内容是「情境化」的：
/// - 指尖指向桌面/地面：确认放置 / 加入路线 / 取消
/// - 指尖触碰角色：旋转 / 移动 / 跳舞 / 走动 / 取消
/// - 旋转/移动进行中：完成 / 取消
/// 全部用指尖悬停高亮、捏合选择，全程在 AR 场景里完成，不用进 2D 菜单。
@MainActor
final class ARGestureMenu {

    enum Action: String, CaseIterable {
        // 放置情境
        case place = "确认放置"
        case route = "加入路线"
        // 角色交互情境
        case rotate = "旋转"
        case move = "移动"
        case dance = "跳舞"
        case walk = "走动"
        // 旋转/移动进行中
        case done = "完成"
        // 通用
        case cancel = "取消"

        var accent: UIColor {
            switch self {
            case .place: return UIColor(red: 0.36, green: 0.95, blue: 0.78, alpha: 1) // 银月青
            case .route: return UIColor(red: 0.55, green: 0.80, blue: 1.00, alpha: 1)
            case .rotate: return UIColor(red: 0.62, green: 0.86, blue: 1.00, alpha: 1)
            case .move: return UIColor(red: 0.78, green: 0.68, blue: 1.00, alpha: 1)
            case .dance: return UIColor(red: 1.00, green: 0.72, blue: 0.88, alpha: 1)
            case .walk: return UIColor(red: 0.55, green: 0.95, blue: 0.66, alpha: 1)
            case .done: return UIColor(red: 0.36, green: 0.95, blue: 0.78, alpha: 1)
            case .cancel: return UIColor(red: 1.00, green: 0.48, blue: 0.48, alpha: 1)
            }
        }
    }

    /// 三组情境按钮。
    static let placementActions: [Action] = [.place, .route, .cancel]
    static let characterActions: [Action] = [.rotate, .move, .dance, .walk, .cancel]
    static let transformActions: [Action] = [.done, .cancel]

    private struct Button {
        let action: Action
        let entity: ModelEntity
        var normal: UnlitMaterial
        var highlighted: UnlitMaterial
    }

    private var anchor: AnchorEntity?
    private var buttons: [Button] = []
    private(set) var highlighted: Action?
    private(set) var actions: [Action] = []
    private var testMode = false
    private var cameraDistance: Float = 0.42

    /// 按钮尺寸与间距（米）：竖排放在相机前方 0.42 m。
    /// 宽高比 2.5:1 与标签纹理 360×144 一致，避免中文被拉伸；
    /// 竖排而非横排，确保竖屏窄视场里按钮都完整落在画面内、指尖好点。
    private var buttonWidth: Float { actions.count >= 5 ? 0.105 : 0.125 }
    private var buttonGap: Float { actions.count >= 5 ? 0.006 : 0.009 }
    /// 真机菜单整体上移，让下方的角色与指尖圆盘不被按钮挡住；
    /// 5 个按钮时整体更紧凑，避免竖屏顶部被裁切。
    private var verticalOffset: Float { actions.count >= 5 ? 0.07 : 0.10 }
    /// 悬停命中容差（屏幕点），让指尖不用绝对精准也能选中按钮。
    private let hitPadding: CGFloat = 12

    private var buttonHeight: Float {
        switch actions.count {
        case 5...: return 0.030
        case 4: return 0.038
        default: return 0.050
        }
    }

    var isShown: Bool { anchor != nil }

    /// 显示 3D 菜单。`testMode` 下无 AR 相机，改为放在截图测试相机前方的世界锚点。
    func show(in arView: ARView, testMode: Bool = false, actions: [Action]? = nil) {
        self.testMode = testMode
        self.actions = actions ?? ARGestureMenu.placementActions
        guard anchor == nil else {
            rebuildButtons(in: arView)
            return
        }
        let container: AnchorEntity
        if testMode {
            // 截图测试相机在 (0, 0.22, 0.85)，把菜单抬到角色头顶上方、圆盘之上；
            // 5 按钮时菜单更高，锚点略降以免顶部按钮出画。
            container = AnchorEntity(world: SIMD3<Float>(
                0, self.actions.count >= 5 ? 0.26 : 0.30, 0.42))
        } else {
            container = AnchorEntity(.camera)
        }
        container.name = "gesture.menu"
        arView.scene.addAnchor(container)
        anchor = container
        rebuildButtons(in: arView)
    }

    /// 切换情境按钮集合（放置 ↔ 角色交互 ↔ 变换中），不动锚点，避免闪烁。
    func setActions(_ actions: [Action], in arView: ARView?) {
        guard actions != self.actions else { return }
        self.actions = actions
        guard let arView, let anchor else { return }
        if testMode {
            anchor.position = SIMD3<Float>(0, actions.count >= 5 ? 0.26 : 0.30, 0.42)
        }
        rebuildButtons(in: arView)
    }

    func hide() {
        anchor?.removeFromParent()
        anchor = nil
        buttons.removeAll()
        highlighted = nil
        actions = []
    }

    /// 高亮被指尖悬停的按钮；传 nil 恢复全部常态。
    func setHighlighted(_ action: Action?) {
        guard highlighted != action else { return }
        highlighted = action
        for i in buttons.indices {
            let isActive = buttons[i].action == action
            buttons[i].entity.model?.materials = [isActive ? buttons[i].highlighted : buttons[i].normal]
        }
    }

    /// 指尖屏幕坐标是否落在某个 3D 按钮上：把按钮四角投影到屏幕求命中矩形。
    func hoverAction(at screenPoint: CGPoint, in arView: ARView?) -> Action? {
        guard let arView, anchor != nil else { return nil }
        let hw = buttonWidth / 2
        let hh = buttonHeight / 2
        for button in buttons {
            let corners = [
                SIMD3<Float>(-hw, -hh, 0),
                SIMD3<Float>( hw, -hh, 0),
                SIMD3<Float>( hw,  hh, 0),
                SIMD3<Float>(-hw,  hh, 0),
            ].map { button.entity.convert(position: $0, to: nil) }
            let projected = corners.compactMap { arView.project($0) }
            guard projected.count == 4 else { continue }
            let minX = projected.map(\.x).min()! - hitPadding
            let maxX = projected.map(\.x).max()! + hitPadding
            let minY = projected.map(\.y).min()! - hitPadding
            let maxY = projected.map(\.y).max()! + hitPadding
            let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            if rect.contains(screenPoint) { return button.action }
        }
        return nil
    }

    // MARK: - 内部

    private func rebuildButtons(in arView: ARView) {
        for button in buttons { button.entity.removeFromParent() }
        buttons.removeAll()
        highlighted = nil
        guard let container = anchor else { return }

        let spacing = buttonHeight + buttonGap
        for (index, action) in actions.enumerated() {
            let x: Float = 0
            // 竖排：从上到下按 actions 顺序；真机整体上移让出角色与圆盘。
            let y = ((Float(actions.count) - 1) / 2 - Float(index)) * spacing
                + (testMode ? 0 : verticalOffset)
            let z = testMode ? 0 : -cameraDistance
            let normal = Self.material(for: action, active: false)
            let active = Self.material(for: action, active: true)
            // 用 XY 平面（法线 +Z）而不是 XZ 水平面，菜单正对镜头才看得见字。
            let entity = ModelEntity(
                mesh: .generatePlane(width: buttonWidth, height: buttonHeight),
                materials: [normal]
            )
            entity.name = "gesture.menu.\(action.rawValue)"
            entity.position = SIMD3<Float>(x, y, z)
            container.addChild(entity)
            buttons.append(Button(action: action, entity: entity,
                                  normal: normal, highlighted: active))
        }
        _ = arView
    }

    /// 用 CoreGraphics 画出带中文标签的圆角按钮，转成 RealityKit 纹理。
    private static func material(for action: Action, active: Bool) -> UnlitMaterial {
        let texture = buttonTexture(for: action, active: active)
        var mat = UnlitMaterial()
        if let texture {
            mat.color.texture = .init(texture)
        } else {
            mat.color.tint = active ? action.accent : UIColor.black.withAlphaComponent(0.72)
        }
        mat.blending = .transparent(opacity: .init(floatLiteral: 1.0))
        // 菜单浮在摄像头画面最前，不被真实物体遮挡，保证始终可点（iOS 18+ 支持 readsDepth）。
        if #available(iOS 18.0, *) {
            mat.readsDepth = false
        }
        return mat
    }

    private static func buttonTexture(for action: Action, active: Bool) -> TextureResource? {
        guard let cgImage = buttonCGImage(label: action.rawValue, active: active,
                                          accent: action.accent) else { return nil }
        // 写到临时 PNG 再同步加载：TextureResource.load(contentsOf:) 在所有 iOS 17 环境稳定可用。
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gesture.menu.\(action.rawValue).\(active ? "on" : "off").png")
        guard let data = UIImage(cgImage: cgImage).pngData() else { return nil }
        try? data.write(to: url, options: .atomic)
        return try? TextureResource.load(contentsOf: url)
    }

    private static func buttonCGImage(label: String, active: Bool, accent: UIColor) -> CGImage? {
        let size = CGSize(width: 360, height: 144)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 28)
            if active {
                accent.setFill()
                path.fill()
                UIColor.white.setStroke()
            } else {
                UIColor.black.withAlphaComponent(0.72).setFill()
                path.fill()
                accent.setStroke()
            }
            ctx.cgContext.setLineWidth(active ? 6 : 4)
            ctx.cgContext.addPath(path.cgPath)
            ctx.cgContext.strokePath()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 52, weight: .bold),
                .foregroundColor: active ? UIColor.black : UIColor.white,
            ]
            let text = NSAttributedString(string: label, attributes: attrs)
            let textSize = text.size()
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2,
                                  y: (size.height - textSize.height) / 2))
        }
        return image.cgImage
    }
}

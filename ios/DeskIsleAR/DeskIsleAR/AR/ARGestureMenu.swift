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
        case actions = "人物动作"
        // 角色交互情境
        case pickUp = "拿起"
        case rotate = "旋转"
        case move = "移动"
        case dance = "跳舞"
        case walk = "走动"
        case stopDance = "停舞"
        case turnAround = "转一圈"
        case lookAtMe = "看向我"
        case greet = "打招呼"
        case bigger = "变大"
        case smaller = "变小"
        // 旋转/移动进行中
        case done = "完成"
        // 全局手势操作浏览器（所有 2D 菜单操作都能在 AR 里捏合完成）
        case more = "更多"
        case next = "下一页"
        case back = "上一页"
        case routeWalk = "沿路线走"
        case clearRoute = "清路线"
        case weather = "3D海景"
        case beach = "沙滩躺下"
        case reset = "重扫"
        case planes = "显示平面"
        case diagnostics = "定位诊断"
        case imageTracking = "扫图"
        case ai = "AI口令"
        case voice = "语音操控"
        case powerSave = "省电模式"
        case photo = "拍照造"
        case mocap = "面部动捕"
        case studio = "转3D"
        // 通用
        case cancel = "取消"

        /// 3D 按钮上显示的本地化文案。`rawValue` 保持中文作为稳定内部标识
        /// （命中判定、截图测试入参、实体名都依赖它），只有渲染文本走本地化。
        var localizedLabel: String {
            L10n.tr("gesture.\(String(describing: self))")
        }

        var accent: UIColor {
            switch self {
            case .place, .done, .reset, .pickUp, .actions:
                return UIColor(red: 0.36, green: 0.95, blue: 0.78, alpha: 1) // 银月青
            case .route, .routeWalk, .weather, .beach, .next:
                return UIColor(red: 0.55, green: 0.80, blue: 1.00, alpha: 1)
            case .rotate, .planes, .diagnostics:
                return UIColor(red: 0.62, green: 0.86, blue: 1.00, alpha: 1)
            case .move, .mocap, .back, .bigger, .smaller:
                return UIColor(red: 0.78, green: 0.68, blue: 1.00, alpha: 1)
            case .dance, .ai, .voice, .greet, .turnAround:
                return UIColor(red: 1.00, green: 0.72, blue: 0.88, alpha: 1)
            case .lookAtMe, .powerSave:
                return UIColor(red: 0.62, green: 0.95, blue: 0.70, alpha: 1)
            case .walk, .more, .stopDance:
                return UIColor(red: 0.55, green: 0.95, blue: 0.66, alpha: 1)
            case .clearRoute, .imageTracking, .photo, .studio, .cancel:
                return UIColor(red: 1.00, green: 0.48, blue: 0.48, alpha: 1)
            }
        }
    }

    /// 三组情境按钮 + 全局操作分页。
    static let placementActions: [Action] = [.place, .route, .actions, .more, .cancel]
    static let characterActions: [Action] = [.pickUp, .rotate, .move, .dance, .more]
    static let transformActions: [Action] = [.done, .cancel]
    /// 每页最多 5 个按钮，竖屏 3D 菜单能完整显示；捏合「下一页/上一页」翻页。
    static let browserPages: [[Action]] = [
        [.place, .route, .routeWalk, .clearRoute, .next],
        [.rotate, .move, .dance, .walk, .next],
        [.back, .greet, .turnAround, .lookAtMe, .next],
        [.back, .stopDance, .bigger, .smaller, .next],
        [.back, .weather, .reset, .planes, .next],
        [.back, .beach, .diagnostics, .imageTracking, .next],
        [.back, .ai, .photo, .mocap, .next],
        [.back, .studio, .voice, .powerSave, .next],
        [.back, .pickUp, .actions, .cancel],
    ]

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
    private var browserPage = 0
    /// 悬停停留状态：连续命中同一按钮的帧数，达到 dwellRequiredFrames 才确认选中。
    private var dwellAction: Action?
    private var dwellFrames = 0

    /// 按钮尺寸与间距（米）：竖排放在相机前方 0.42 m 的【上方四分之一】区域。
    /// 菜单刻意收窄并上移，留出画面中部与下方的指尖工作区，避免菜单按钮
    /// 抢走指尖命中、遮挡手部、干扰放置圆盘与人物触碰的手势识别精度。
    /// 宽高比 2.5:1 与标签纹理 360×144 一致，避免中文被拉伸。
    private var buttonWidth: Float { actions.count >= 5 ? 0.098 : 0.112 }
    private var buttonGap: Float { actions.count >= 5 ? 0.002 : 0.006 }
    /// 真机菜单整体上移到屏幕上沿，中央和下部完全留给指尖指向/圆盘/人物；
    /// 同时避开顶部灵动岛/状态栏，最上方按钮不会被裁掉。
    private var verticalOffset: Float { actions.count >= 5 ? 0.125 : 0.120 }
    /// 悬停命中容差（屏幕点）：配合屏幕级指尖光标可见，容差放宽到 6pt 让指尖更容易点中按钮。
    private let hitPadding: CGFloat = 6
    /// 悬停确认帧数：指尖光标已直接可见，命中首帧即可高亮并捏合选中；
    /// 防抖由 resolveHover 迟滞 + 捏合迟滞共同保证，不再叠加 100ms 停留延迟。
    private let dwellRequiredFrames = 1

    private var buttonHeight: Float {
        switch actions.count {
        case 5...: return 0.024
        case 4: return 0.032
        default: return 0.042
        }
    }

    var isShown: Bool { anchor != nil }
    /// 菜单当前是否真的显示。平时锚点存在但 disable，手指捏合时才亮出来。
    var isVisible: Bool { anchor?.isEnabled == true }
    /// 当前按钮集合，收起后重新唤出时沿用（翻页状态也保留）。
    var currentActions: [Action] { actions }

    /// 手指捏合唤出 / 收起菜单；不动锚点，只切显隐，位置和分页都保留。
    func setVisible(_ visible: Bool) {
        anchor?.isEnabled = visible
        if !visible {
            highlighted = nil
            resetDwell()
        }
    }

    /// 从任意情境进入全局操作浏览器（第 1 页）。
    func openBrowser(in arView: ARView?) {
        browserPage = 0
        setActions(Self.browserPages[0], in: arView)
    }

    /// 翻页；到达首尾时停住，不循环，避免误操作。
    func stepBrowser(in arView: ARView?, by delta: Int) {
        browserPage = max(0, min(Self.browserPages.count - 1, browserPage + delta))
        setActions(Self.browserPages[browserPage], in: arView)
    }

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
            // 截图测试相机在 (0, 0.22, 0.85)，把菜单抬到角色头顶上方、圆盘之上。
            // 世界锚点一旦加入场景不要再改 position，否则 RealityKit 会丢失锚定位置。
            container = AnchorEntity(world: SIMD3<Float>(0, 0.30, 0.42))
        } else {
            container = AnchorEntity(.camera)
        }
        container.name = "gesture.menu"
        // 默认隐藏：手指在 AR 里捏一下才唤出，不占着画面。
        container.isEnabled = false
        arView.scene.addAnchor(container)
        anchor = container
        rebuildButtons(in: arView)
    }

    /// 切换情境按钮集合（放置 ↔ 角色交互 ↔ 变换中），不动锚点，避免闪烁。
    func setActions(_ actions: [Action], in arView: ARView?) {
        guard actions != self.actions else { return }
        self.actions = actions
        guard let arView, anchor != nil else { return }
        rebuildButtons(in: arView)
    }

    /// 语言切换后重画按钮纹理，使 3D 菜单文案立刻跟随新语言。
    func refreshLabels(in arView: ARView?) {
        guard let arView, anchor != nil else { return }
        rebuildButtons(in: arView)
    }

    func hide() {
        anchor?.removeFromParent()
        anchor = nil
        buttons.removeAll()
        highlighted = nil
        actions = []
        browserPage = 0
        resetDwell()
    }

    private func resetDwell() {
        dwellAction = nil
        dwellFrames = 0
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

    /// 按钮命中区域（已经含屏幕容差），供纯逻辑命中测试与 UI 测试自检复用。
    struct HitBox {
        let action: Action
        let center: CGPoint
        let size: CGSize
    }

    /// 纯逻辑悬停判定：按「相对半宽/半高的最大偏离」排序，而不是返回第一个命中的矩形。
    /// 竖排按钮的容差区会重叠，取最近中心才能避免捏合时选到相邻动作。
    /// 迟滞：当前高亮按钮仍在容差内、且新候选没有明显更近时保持原选择，防止抖动手指反复跳选。
    static func resolveHover(at point: CGPoint, boxes: [HitBox], previous: Action?) -> Action? {
        func distance(_ box: HitBox) -> CGFloat {
            let hw = max(box.size.width / 2, 1)
            let hh = max(box.size.height / 2, 1)
            return max(abs(point.x - box.center.x) / hw,
                       abs(point.y - box.center.y) / hh)
        }

        let candidates = boxes
            .map { ($0, distance($0)) }
            .filter { $0.1 <= 1.12 }
            .sorted { $0.1 < $1.1 }
        guard let best = candidates.first else { return nil }

        // 迟滞：只有新候选明显更近（< 0.80×）才允许从当前按钮切走，
        // 避免指尖在两按钮分界附近抖动时来回跳、捏合瞬间误触隔壁。
        if let previous,
           let current = candidates.first(where: { $0.0.action == previous }),
           current.1 <= 1.05, best.1 > current.1 * 0.80 {
            return previous
        }
        return best.0.action
    }

    /// 指尖屏幕坐标是否落在某个 3D 按钮上：把按钮四角投影到屏幕求命中矩形，
    /// 再用 `resolveHover` 做最近中心 + 迟滞判定。
    func hoverAction(at screenPoint: CGPoint, in arView: ARView?) -> Action? {
        guard let arView, isVisible else { return nil }
        let boxes = hitBoxes(in: arView)
        // 停留确认中途 setHighlighted(nil) 会清掉 highlighted；用 dwellAction 兜底做迟滞锚点，
        // 否则第 2 帧失去锚点容易在相邻按钮间跳选。
        return Self.resolveHover(at: screenPoint, boxes: boxes,
                                 previous: highlighted ?? dwellAction)
    }

    /// 纯逻辑停留确认：连续命中同一按钮累计帧数，达到 required 才确认；
    /// 一旦命中不同按钮或离开，立即重新计数，避免扫过误触。
    static func settle(
        raw: Action?,
        dwellAction: Action?,
        dwellFrames: Int,
        required: Int = 2
    ) -> (action: Action?, frames: Int) {
        if raw == dwellAction {
            return (raw, dwellFrames + 1)
        }
        return (raw, raw == nil ? 0 : 1)
    }

    /// 带停留确认的悬停：指尖必须在同一按钮上连续稳定 dwellRequiredFrames 帧，
    /// 才返回可捏合选中的动作；返回 nil 表示还在停留确认中或不在按钮上。
    /// 同时驱动高亮，让「停留够了」在画面上有明确反馈。
    @discardableResult
    func settleHover(at screenPoint: CGPoint, in arView: ARView?) -> Action? {
        settleHover(raw: hoverAction(at: screenPoint, in: arView))
    }

    /// 复用已算好的 raw 悬停做停留确认，避免一次采样里重复投影按钮四角
    /// （每次 hoverAction 都要对每个按钮做 4 次 arView.project，15fps 下白白翻倍）。
    @discardableResult
    func settleHover(raw: Action?) -> Action? {
        let settled = Self.settle(raw: raw, dwellAction: dwellAction,
                                  dwellFrames: dwellFrames,
                                  required: dwellRequiredFrames)
        dwellAction = settled.action
        dwellFrames = settled.frames
        guard let action = dwellAction, dwellFrames >= dwellRequiredFrames else {
            setHighlighted(nil)
            return nil
        }
        setHighlighted(action)
        return action
    }

    /// UI 测试用：返回当前按钮中心的屏幕坐标，用来注入真实投影路径的悬停测试点。
    func buttonCenters(in arView: ARView?) -> [(action: Action, point: CGPoint)] {
        guard let arView else { return [] }
        return hitBoxes(in: arView).map { ($0.action, $0.center) }
    }

    private func hitBoxes(in arView: ARView) -> [HitBox] {
        let hw = buttonWidth / 2
        let hh = buttonHeight / 2
        var boxes: [HitBox] = []
        for button in buttons {
            let corners = [
                SIMD3<Float>(-hw, -hh, 0),
                SIMD3<Float>( hw, -hh, 0),
                SIMD3<Float>( hw,  hh, 0),
                SIMD3<Float>(-hw,  hh, 0),
            ].map { button.entity.convert(position: $0, to: nil) }
            let projected = corners.compactMap { arView.project($0) }
            guard projected.count == 4 else { continue }
            let minX = projected.map(\.x).min()!
            let maxX = projected.map(\.x).max()!
            let minY = projected.map(\.y).min()!
            let maxY = projected.map(\.y).max()!
            let buttonSize = min(maxX - minX, maxY - minY)
            // 容差随按钮尺寸自适应但设更紧的上限，避免相邻按钮判定区重叠、误抢指尖。
            let pad = min(hitPadding, buttonSize * 0.10)
            boxes.append(HitBox(
                action: button.action,
                center: CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2),
                size: CGSize(width: maxX - minX + pad * 2,
                             height: maxY - minY + pad * 2)
            ))
        }
        return boxes
    }

    // MARK: - 内部

    private func rebuildButtons(in arView: ARView) {
        for button in buttons { button.entity.removeFromParent() }
        buttons.removeAll()
        highlighted = nil
        resetDwell()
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
        guard let cgImage = buttonCGImage(label: action.localizedLabel, active: active,
                                          accent: action.accent) else { return nil }
        // 写到临时 PNG 再同步加载：TextureResource.load(contentsOf:) 在所有 iOS 17 环境稳定可用。
        // 文件名带上语言，切换语言后不会命中旧纹理缓存。
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gesture.menu.\(action.rawValue).\(L10n.resolved).\(active ? "on" : "off").png")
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

            // 英文/日文/韩文标签可能比中文长，按最大宽度自适应字号，避免被裁切。
            let color = active ? UIColor.black : UIColor.white
            var fontSize: CGFloat = 52
            var attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: color,
            ]
            let maxWidth = size.width - 40
            while fontSize > 26
                    && NSAttributedString(string: label, attributes: attrs).size().width > maxWidth {
                fontSize -= 4
                attrs[.font] = UIFont.systemFont(ofSize: fontSize, weight: .bold)
            }
            let text = NSAttributedString(string: label, attributes: attrs)
            let textSize = text.size()
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2,
                                  y: (size.height - textSize.height) / 2))
        }
        return image.cgImage
    }
}

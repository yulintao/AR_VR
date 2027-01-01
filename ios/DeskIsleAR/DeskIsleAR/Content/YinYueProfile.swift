import Foundation
import SwiftUI

/// 「银月」公主角色的配置。
///
/// 默认 3D 角色使用带 UsdSkel 骨架与 676 帧动画的 `yinyue_animated.usdz`：
/// 1–83 帧走路、84–573 帧舞蹈、574–618 帧挥手、619–676 帧躺平，帧段与
/// `CharacterController` 对齐。文件名、骨骼动画、朝向都集中在这里，方便替换。
enum YinYueProfile {

    static var displayName: String { L10n.tr("profile.name") }
    static let modelName = "yinyue"
    /// 公主骨骼资产：带 UsdSkel 骨架与 676 帧动画的 USDZ，默认 3D 角色。
    static let riggedModelName = "yinyue_animated"
    static let useRiggedAsset = true

    /// 体积模型：从正/侧/背三张立绘反推厚度生成的封闭网格。
    /// 它是有真实厚度的实体，绕过去看到的是侧面而不是换贴图。
    static let volumeModelName = "yinyue_volume"

    /// 骨骼资产的兜底名。留一个常量是为了资产换名时不用改加载顺序。
    static let riggedBaseModelName = "yinyue_skinned"
    /// 打开时优先加载骨骼资产（有体积、会动、可 360° 看）。
    static let preferRiggedBase = true
    /// 精绘立绘（透明底），立牌模式用；找不到时退回 USDZ 体块模型。
    static let billboardName = "yinyue_billboard"
    /// 备选立绘：保留狼耳设定的版本，改 `billboardName` 指向它即可切换。
    static let billboardNameWithEars = "yinyue_billboard_ears"

    // 多角度立绘：按相机方位角切换，正面 ±35°、3/4 侧 35°–125°、背面 125°+
    static let billboardFront = "yinyue_billboard"
    static let billboardLeft = "yinyue_view_left"
    static let billboardRight = "yinyue_view_right"
    static let billboardSideLeft = "yinyue_view_side_left"
    static let billboardSideRight = "yinyue_view_side_right"
    static let billboardBack = "yinyue_view_back"

    /// 正面区间半角（度）。|δ| 小于它就用正面图。
    static let frontAngleDegrees: Float = 35
    /// 3/4 侧与正侧的边界（度）。
    static let sideAngleDegrees: Float = 65
    /// 背面区间起点（度）。|δ| 大于它就用背面图。
    static let backAngleDegrees: Float = 115
    /// 迟滞带（度）：站在阈值上左右微动不会来回闪图。
    static let hysteresisDegrees: Float = 6
    /// 真机上如果发现左右两张图反了，把这个改成 true，不用动切换逻辑。
    static let swappedSideViews: Bool = false

    // 呼吸循环帧：每个视角一套，靠换贴图驱动，避免静态立牌"像贴纸"。
    static let idleFrameCount = 12
    /// 单帧停留时长（秒）。12 帧 × 0.3 s ≈ 3.6 s 一个循环，接近静息呼吸节奏。
    static let idleFrameDuration: Float = 0.30
    static let idleFramePrefixes: [String: String] = [
        billboardFront: "front",
        billboardLeft: "left",
        billboardRight: "right",
        billboardSideLeft: "side_left",
        billboardSideRight: "side_right",
        billboardBack: "back",
    ]
    static var originNote: String { L10n.tr("profile.origin") }

    /// 现实世界里的高度（米）。桌面微缩场景用 0.22–0.25，真人等高改 1.62。
    static let realWorldHeight: Float = 0.24

    /// 锚点旋转不再额外叠加 π（模型局部正面就是 +Z，放置时锚点朝向相机即可）。
    /// 以前这里给锚点加 .pi，导致 anchorYaw 与 pivotYaw 两套坐标系混用：
    /// lookAt 扣掉了锚点角，而 route/patrol 的 face() 直接把世界角写进 pivot，
    /// 结果「放置后/看向我」背对相机、沿路线行走时面朝反方向。
    /// 现在 CharacterController.applyYaw 是唯一的「世界偏航 → pivot 本地」换算点，
    /// 所有朝向路径统一在世界偏航角下记账，锚点本身的旋转会被正确扣掉。
    static let modelFacingOffset: Float = 0

    /// 放置后默认偏一个 3/4 角度（度）。完全正对镜头时赛璐璐贴图看着像纸片，
    /// 微转一点能立刻看到鼻梁、裙摆和发丝的侧面厚度，立体感马上出来。
    static let defaultThreeQuarterDegrees: Float = 20

    /// 主色，HUD、台词条、光晕统一取这里，避免到处写魔法值。
    static let silver = Color(red: 0.79, green: 0.85, blue: 0.93)
    static let moonlight = Color(red: 0.58, green: 0.72, blue: 0.96)

    /// 台词：短、冷、留白。她不是卖萌角色，多一个字都出戏。
    /// 按当前语言从 `.strings` 取，保证切换语言后气泡台词立刻跟随。
    static var lines: [String] {
        (1...7).map { L10n.tr("line.\($0)") }
    }

    static func randomLine() -> String {
        lines.randomElement() ?? "……"
    }
}
import Foundation
import SwiftUI

/// 「银月」的角色配置。
///
/// 只做风格参考：银白长发、月白广袖、清冷寡言的语气。没有官方素材授权，
/// 因此模型走自建低模，文件名、骨骼动画、朝向都集中在这里，方便替换。
enum YinYueProfile {

    static let displayName = "银月"
    static let modelName = "yinyue"
    /// 正式带骨骼资产的投放位：把 `yinyue_rigged.usdz` 放进 Content 就会自动优先加载，
    /// 需要 idle / wave / speak 三条动画轨道（见资产规格文档）。
    static let riggedModelName = "yinyue_rigged"

    /// 体积模型：从正/侧/背三张立绘反推厚度生成的封闭网格。
    /// 它是有真实厚度的实体，绕过去看到的是侧面而不是换贴图。
    static let volumeModelName = "yinyue_volume"

    /// 开源骨骼资产（Khronos CesiumMan，CC-BY 4.0），CI 里由 Blender 转成 USDZ。
    /// 它不是银月，只用来验证"骨架 + 蒙皮 + 动画"这条链路真的在设备上跑得通。
    static let riggedBaseModelName = "rigged_base"
    /// 打开时优先展示骨骼演示模型；关掉就回到银月的深度网格。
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
    static let originNote = "形象参考《凡人修仙传》银月，自建模型"

    /// 现实世界里的高度（米）。桌面微缩场景用 0.22–0.25，真人等高改 1.62。
    static let realWorldHeight: Float = 0.24

    /// USDZ 默认朝 +Z；朝向反了就改成 0 或 .pi。
    static let modelFacingOffset: Float = .pi

    /// 主色，HUD、台词条、光晕统一取这里，避免到处写魔法值。
    static let silver = Color(red: 0.79, green: 0.85, blue: 0.93)
    static let moonlight = Color(red: 0.58, green: 0.72, blue: 0.96)

    /// 台词：短、冷、留白。她不是卖萌角色，多一个字都出戏。
    static let lines: [String] = [
        "……此处灵气稀薄，倒还干净。",
        "你盯着我作甚？",
        "这张桌子，比我想的整齐。",
        "有人来了。……我不喜欢这样。",
        "天色暗了。你还不走？",
        "把手伸过来。只准这一次。",
        "别把杯子放在我脚边。"
    ]

    static func randomLine() -> String {
        lines.randomElement() ?? "……"
    }
}
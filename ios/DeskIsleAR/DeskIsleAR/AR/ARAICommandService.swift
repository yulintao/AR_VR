import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// 端侧 AI 口令解析：优先走 iOS 26 的 Foundation Models（Apple Intelligence 端侧大模型），
/// 设备不支持或未开启 Apple Intelligence 时自动退回本地关键词解析，保证任何 iOS 17+ 设备可用。
///
/// 说明：Foundation Models 不需要额外 entitlement，但要求设备支持 Apple Intelligence 且已开启；
/// 通过 `SystemLanguageModel.default.availability` 在运行期检测，绝不在不支持的机型上崩溃。
enum ARAICommandService {

    /// 当前设备是否能用端侧大模型（供 UI 显示能力状态与测试断言）。
    @MainActor
    static var foundationModelsAvailable: Bool {
        if #available(iOS 26.0, *), isAppleIntelligenceReady {
            return true
        }
        return false
    }

    @available(iOS 26.0, *)
    @MainActor
    private static var isAppleIntelligenceReady: Bool {
        SystemLanguageModel.default.availability == .available
    }

    /// 解析一句自然语言口令并下发到 AR 舞台。返回最终命中的指令与来源。
    /// 用 @MainActor 隔离：指令总线是 MainActor，避免跨 actor 分发。
    @discardableResult
    @MainActor
    static func handle(
        _ text: String,
        allowsFoundationModels: Bool = true
    ) async -> (ARStageCommand?, String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, "AI") }

        // 先用端侧大模型做语义解析（能理解「转过来看看」「跳一段」这类口语）。
        // 模拟器 / UI 测试可关闭此路径：首次加载端侧模型可能耗时数秒甚至不可用，
        // 测试只需验证「解析 → 指令总线 → 角色动作」这条链路。
        if allowsFoundationModels, #available(iOS 26.0, *), isAppleIntelligenceReady,
           let ai = await interpretWithFoundationModels(trimmed) {
            ARCommandBus.shared.dispatch(ai, source: "AI·FoundationModels")
            return (ai, "AI·FoundationModels")
        }

        // 兜底：本地关键词解析（中/英/日/韩）。
        guard let fallback = ARCommandBus.parseKeywords(trimmed) else {
            return (nil, "AI")
        }
        let source = L10n.tr("ai.keywordFallback")
        ARCommandBus.shared.dispatch(fallback, source: source)
        return (fallback, source)
    }

    @available(iOS 26.0, *)
    @MainActor
    private static func interpretWithFoundationModels(_ text: String) async -> ARStageCommand? {
        do {
            let session = LanguageModelSession(
                instructions: """
                你是 AR 角色「小月」的指令解析器。把用户的中文、英文、日文或韩文口语映射成下面中文词之一：
                跳舞、停止跳舞、走动、停止走动、沿路线走、清路线、左转、右转、转一圈、看向我、
                左移、右移、向前、向后、变大、变小、打招呼、沙滩椅躺下、拍照、省电模式、重置、手势放置、扫描放置、
                开始运镜、停止运镜、健康状态、起身提醒、运动庆祝、静一静。
                只输出最匹配的一个中文词，不要解释；闲聊或无法判断时输出 unknown。
                """
            )
            let response = try await session.respond(to: text)
            let answer = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return ARStageCommand(rawValue: answer) ?? ARCommandBus.parseKeywords(answer)
        } catch {
            return nil
        }
    }
}

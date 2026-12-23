import Foundation

/// 把 Siri / AI 听写到的自然语言变成安娜丝塔夏的一句回应。
///
/// 这里刻意用确定性的本地规则而不是联网服务：
/// - Siri 短语触发后要立刻出气泡，不能有网络延迟；
/// - 台词风格跟 `YinYueProfile.lines` 一致（短、冷、留白）；
/// - UI 测试要能断言固定文案，不受随机或端侧模型加载影响。
enum ARConversationService {

    /// 生成一句角色的回应。命令类语句给简短确认，闲聊走角色台词。
    static func reply(for utterance: String, source: String = "Siri") -> String {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "……你要说什么？" }

        if let command = ARCommandBus.parseKeywords(trimmed) {
            return acknowledgement(for: command)
        }

        let lower = trimmed.lowercased()
        if lower.contains("你好") || lower.contains("hi") || lower.contains("hello") {
            return "嗯，我在。"
        }
        if lower.contains("名字") || lower.contains("你是谁") || lower.contains("who are you") {
            return "安娜丝塔夏。记住了？"
        }
        if lower.contains("漂亮") || lower.contains("好看") || lower.contains("美") {
            return "……这话不必说第二遍。"
        }
        if lower.contains("累") || lower.contains("休息") {
            return "我不累。别把我当纸人。"
        }
        if lower.contains("天气") || lower.contains("下雨") {
            return "天色如何，自己抬头看。"
        }
        if lower.contains("谢谢") || lower.contains("thank") {
            return "……不必。"
        }
        if lower.contains("陪") || lower.contains("无聊") || lower.contains("寂寞") {
            return "我在这儿。别吵就行。"
        }
        if lower.contains("唱") || lower.contains("歌") {
            return "歌不唱。舞可以再跳一遍。"
        }
        if lower.contains("几点") || lower.contains("时间") {
            return "时间对我没意义。你自己的，别耽误了。"
        }
        if lower.contains("再见") || lower.contains("拜拜") || lower.contains("bye") {
            return "……走吧。别回头。"
        }

        // 非命令闲聊：按输入内容取固定台词，保证同一句话每次回应一致。
        let index = trimmed.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % YinYueProfile.lines.count }
        return YinYueProfile.lines[index]
    }

    private static func acknowledgement(for command: ARStageCommand) -> String {
        switch command {
        case .dance: return "好。看仔细了。"
        case .stopDance: return "……跳够了。"
        case .walk: return "那我走两步。"
        case .stopWalk: return "停。这样行？"
        case .routeWalk: return "沿着你画的线走。"
        case .clearRoute: return "线收了。"
        case .rotateLeft, .rotateRight: return "转过去给你看。"
        case .turnAround: return "转一圈，看清楚。"
        case .lookAtMe: return "……看着你了。"
        case .moveLeft, .moveRight, .moveForward, .moveBack: return "挪一点就是了。"
        case .bigger: return "近一点看？"
        case .smaller: return "这样够小了。"
        case .greet: return "嗯，我在。"
        case .photo: return "要拍就拍。"
        case .powerSave: return "省点电，也好。"
        case .reset: return "重来一遍。"
        case .gesture: return "把手伸出来。"
        case .scanPlace: return "先找块平地。"
        }
    }
}

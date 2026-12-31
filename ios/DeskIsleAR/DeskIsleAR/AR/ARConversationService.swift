import Foundation

/// 把 Siri / AI 听写到的自然语言变成小月的一句回应。
///
/// 这里刻意用确定性的本地规则而不是联网服务：
/// - Siri 短语触发后要立刻出气泡，不能有网络延迟；
/// - 台词风格跟 `YinYueProfile.lines` 一致（短、冷、留白）；
/// - UI 测试要能断言固定文案，不受随机或端侧模型加载影响；
/// - 回应与闲聊关键词都走 `L10n`，支持简体中文 / 英文 / 日文 / 韩文。
enum ARConversationService {

    /// 生成一句角色的回应。命令类语句给简短确认，闲聊走角色台词；
    /// 健康问答只在用户主动询问时读取本机快照，绝不拼入任何网络请求。
    static func reply(for utterance: String, source: String = "Siri",
                      snapshot: HealthSnapshot? = nil) -> String {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return L10n.tr("reply.default") }

        if let command = ARCommandBus.parseKeywords(trimmed) {
            return acknowledgement(for: command)
        }

        let lower = trimmed.lowercased()
        // 健康问答：命中后再检查快照，无授权/无数据时统一给"还没有同步"的简短回应。
        if containsAny(lower, ["步数", "走了多少", "多少步", "步了", "step", "歩数", "걸음"]) {
            guard let snap = snapshot, snap.hasData else { return L10n.tr("health.chat.noData") }
            return String(format: L10n.tr("health.chat.steps"), snap.steps)
        }
        if containsAny(lower, ["睡眠", "睡了", "睡得", "sleep", "眠", "수면"]) {
            guard let snap = snapshot, let hours = snap.sleepHours else { return L10n.tr("health.chat.noData") }
            return String(format: L10n.tr("health.chat.sleep"), String(format: "%.1f", hours))
        }
        if containsAny(lower, ["心率", "心跳", "heart rate", "脉搏", "脈", "심박"]) {
            guard let snap = snapshot, let bpm = snap.heartRateBPM else { return L10n.tr("health.chat.noData") }
            return String(format: L10n.tr("health.chat.heart"), Int(bpm.rounded()))
        }
        if containsAny(lower, ["卡路里", "消耗", "活动能量", "calorie", "energy", "カロリー", "칼로리"]) {
            guard let snap = snapshot, snap.hasData else { return L10n.tr("health.chat.noData") }
            return String(format: L10n.tr("health.chat.energy"), Int(snap.activeEnergyKcal.rounded()))
        }
        // 只用明确的健康措辞，避免截走「今天天气怎么样」等既有闲聊。
        if containsAny(lower, ["健康", "身体状态", "今天的状态", "我的状态", "状态如何",
                               "health status", "調子", "건강 상태"]) {
            guard let snap = snapshot, snap.hasData else { return L10n.tr("health.chat.noData") }
            let state = HealthStateResolver.resolve(snap)
            return L10n.tr(state.statusKey)
        }
        if Self.containsAny(lower, [
            "你好", "hi", "hello", "こんにちは", "こんばんは", "안녕", "하이"
        ]) {
            return L10n.tr("chat.hello")
        }
        if Self.containsAny(lower, [
            "名字", "你是谁", "who are you", "your name", "名前", "誰", "이름", "누구"
        ]) {
            return L10n.tr("chat.name")
        }
        if Self.containsAny(lower, [
            "漂亮", "好看", "美", "pretty", "beautiful", "かわいい", "綺麗", "예쁘", "아름답"
        ]) {
            return L10n.tr("chat.pretty")
        }
        if Self.containsAny(lower, [
            "累", "休息", "tired", "rest", "疲れ", "休め", "지쳤", "쉬어"
        ]) {
            return L10n.tr("chat.tired")
        }
        if Self.containsAny(lower, [
            "天气", "下雨", "weather", "rain", "天気", "雨", "날씨", "비"
        ]) {
            return L10n.tr("chat.weather")
        }
        if Self.containsAny(lower, [
            "谢谢", "thank", "ありがとう", "고마워", "감사"
        ]) {
            return L10n.tr("chat.thanks")
        }
        if Self.containsAny(lower, [
            "陪", "无聊", "寂寞", "company", "bored", "lonely",
            "寂しい", "退屈", "심심", "외로"
        ]) {
            return L10n.tr("chat.company")
        }
        if Self.containsAny(lower, [
            "唱", "歌", "sing", "song", "노래", "부르"
        ]) {
            return L10n.tr("chat.sing")
        }
        if Self.containsAny(lower, [
            "几点", "时间", "time", "何時", "時間", "몇 시", "시간"
        ]) {
            return L10n.tr("chat.time")
        }
        if Self.containsAny(lower, [
            "再见", "拜拜", "bye", "goodbye", "さようなら", "バイバイ", "안녕히", "잘 가"
        ]) {
            return L10n.tr("chat.bye")
        }

        // 非命令闲聊：按输入内容取固定台词，保证同一句话每次回应一致。
        let index = trimmed.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % YinYueProfile.lines.count }
        return YinYueProfile.lines[index]
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    private static func acknowledgement(for command: ARStageCommand) -> String {
        switch command {
        case .dance: return L10n.tr("reply.danceAck")
        case .stopDance: return L10n.tr("reply.stopDance")
        case .walk: return L10n.tr("reply.walk")
        case .stopWalk: return L10n.tr("reply.stopWalk")
        case .routeWalk: return L10n.tr("reply.routeWalk")
        case .clearRoute: return L10n.tr("reply.clearRoute")
        case .rotateLeft: return L10n.tr("reply.rotateLeft")
        case .rotateRight: return L10n.tr("reply.rotateRight")
        case .turnAround: return L10n.tr("reply.turnAround")
        case .lookAtMe: return L10n.tr("reply.lookAtMe")
        case .moveLeft, .moveRight, .moveForward, .moveBack: return L10n.tr("reply.move")
        case .bigger: return L10n.tr("reply.bigger")
        case .smaller: return L10n.tr("reply.smaller")
        case .greet: return L10n.tr("reply.greet")
        case .beachLie: return L10n.tr("reply.beachLie")
        case .photo: return L10n.tr("reply.photo")
        case .powerSave: return L10n.tr("reply.powerSave")
        case .reset: return L10n.tr("reply.reset")
        case .gesture: return L10n.tr("reply.gesture")
        case .scanPlace: return L10n.tr("reply.scanPlace")
        case .cinematic: return L10n.tr("reply.cinematic")
        case .stopCinematic: return L10n.tr("reply.stopCinematic")
        case .healthSummary: return L10n.tr("reply.healthSummary")
        case .restReminder: return L10n.tr("reply.restReminder")
        case .celebrateWorkout: return L10n.tr("reply.celebrateWorkout")
        case .calmDown: return L10n.tr("reply.calmDown")
        }
    }
}

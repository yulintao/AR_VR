import Foundation

/// 语音 / Siri / AI 下达给 AR 舞台的指令。
/// 用一条轻量的进程内总线把 App Intents、Foundation Models 与 ARStageController 解耦，
/// 避免 Siri 后台拉起 App 时拿不到 SwiftUI 里的 stage 实例。
enum ARStageCommand: String, CaseIterable {
    // 舞蹈 / 走动
    case dance = "跳舞"
    case stopDance = "停止跳舞"
    case walk = "走动"
    case stopWalk = "停止走动"
    case routeWalk = "沿路线走"
    case clearRoute = "清路线"
    // 转向
    case rotateLeft = "左转"
    case rotateRight = "右转"
    case turnAround = "转一圈"
    case lookAtMe = "看向我"
    // 相机相对位移
    case moveLeft = "左移"
    case moveRight = "右移"
    case moveForward = "向前"
    case moveBack = "向后"
    // 尺寸 / 情绪互动
    case bigger = "变大"
    case smaller = "变小"
    case greet = "打招呼"
    // 场景 / 系统
    case beachLie = "沙滩椅躺下"
    case photo = "拍照"
    case powerSave = "省电模式"
    case reset = "重置"
    case gesture = "手势放置"
    case scanPlace = "扫描放置"
    case cinematic = "开始运镜"
    case stopCinematic = "停止运镜"
    // Apple Health 融合（状态/事件/对话三条路径共用）
    case healthSummary = "健康状态"
    case restReminder = "起身提醒"
    case celebrateWorkout = "运动庆祝"
    case calmDown = "静一静"

    /// 中 / 英 / 日 / 韩口语关键词，供无 Apple Intelligence 的设备做本地兜底解析。
    /// 长串优先匹配（见 `parseKeywords`），所以「停止跳舞」不会被「跳舞」吃掉，
    /// 韩文「춤 정지」也不会被「춤」吃掉。
    var keywords: [String] {
        switch self {
        case .dance: return ["跳舞", "舞蹈", "跳一个", "跳个舞", "来一段",
                             "dance", "ダンス", "춤춰", "춤추"]
        case .stopDance: return ["停止跳舞", "别跳了", "不跳了", "停下跳舞",
                                 "stop dance", "ダンス停止", "춤 정지", "춤 멈춰", "춤 그만"]
        case .walk: return ["走动", "走路", "走走", "开始走",
                            "walk", "歩く", "歩いて", "걷기", "걸어"]
        case .stopWalk: return ["停止走动", "别走", "站住", "停下", "stop",
                                "歩行停止", "止まって", "걷기 중지", "걷기 멈춰", "멈춰"]
        case .routeWalk: return ["沿路线走", "按路线走", "走路线",
                                 "route walk", "ルートに沿って", "경로 따라"]
        case .clearRoute: return ["清路线", "清空路线", "清除路线",
                                  "clear route", "ルート消去", "경로 지우기"]
        case .rotateLeft: return ["左转", "往左转", "转左边", "向左转",
                                  "turn left", "左へ回", "左へ", "왼쪽으로 돌", "좌회전"]
        case .rotateRight: return ["右转", "往右转", "转右边", "向右转", "转过来看看", "转过来", "转个身",
                                   "turn right", "右へ回", "오른쪽으로 돌", "우회전"]
        case .turnAround: return ["转一圈", "转个圈", "旋转一圈", "转一圈看看",
                                  "turn around", "spin", "一回り", "한 바퀴"]
        case .lookAtMe: return ["看向我", "看着我", "看我", "面向我", "转过来看我",
                                "look at me", "こちらを見", "나를 보", "나를 봐", "날 봐"]
        case .moveLeft: return ["左移", "往左移", "向左移动", "往左一点",
                                "move left", "左に動", "왼쪽으로 이동"]
        case .moveRight: return ["右移", "往右移", "向右移动", "往右一点",
                                 "move right", "右に動", "오른쪽으로 이동"]
        case .moveForward: return ["向前", "往前", "靠近点", "走近点", "前移",
                                   "forward", "前へ", "앞으로"]
        case .moveBack: return ["向后", "往后", "退后", "后退", "后移",
                                "back", "後ろへ", "뒤로"]
        case .bigger: return ["变大", "放大", "大一点", "长高",
                              "bigger", "larger", "大きく", "拡大", "커지", "크게"]
        case .smaller: return ["变小", "缩小", "小一点", "矮一点",
                               "smaller", "小さく", "縮小", "작아지", "작게"]
        case .greet: return ["打招呼", "招手", "挥手", "嗨一下",
                             "greet", "wave", "挨拶", "手を振", "인사", "손 흔"]
        case .beachLie: return ["沙滩椅躺下", "走到沙滩椅", "去沙滩椅", "躺到沙滩椅",
                                "沙滩椅", "海滩躺下", "去沙滩躺下", "躺下",
                                "beach chair", "lie on beach", "beach lounger", "lie down",
                                "砂浜チェア", "ビーチチェア", "横になる",
                                "해변 의자", "해변에 눕기", "눕기"]
        case .photo: return ["拍照", "拍张照", "合影",
                             "photo", "撮影", "写真", "사진"]
        case .powerSave: return ["省电", "省电模式", "低功耗",
                                 "power save", "省電力", "절전"]
        case .reset: return ["重置", "复位", "重来", "重扫",
                             "reset", "リセット", "초기화"]
        case .gesture: return ["手势放置", "手势", "开手势",
                               "gesture", "ジェスチャー", "제스처"]
        case .scanPlace: return ["扫描放置", "扫描", "扫平面",
                                 "scan", "スキャン", "스캔"]
        case .cinematic: return ["开始运镜", "运镜", "镜头", "电影感", "推镜", "环绕拍摄",
                                 "cinematic", "camera move", "シネマティック", "운경", "카메라 무빙"]
        case .stopCinematic: return ["停止运镜", "关闭运镜", "别运镜", "不要运镜",
                                     "stop cinematic", "シネマティック停止", "시네마틱 정지"]
        case .healthSummary: return ["健康状态", "今天怎么样", "今日状态", "走了多少步", "睡眠怎么样",
                                     "health status", "step count", "how are you today",
                                     "健康状態", "歩数", "調子", "건강 상태", "걸음 수", "오늘 어때"]
        case .restReminder: return ["起身提醒", "起来活动", "久坐提醒", "站起来",
                                    "stand up", "sit less", "take a break",
                                    "立ち上がり", "立って", "일어나기", "오래 앉아"]
        case .celebrateWorkout: return ["运动庆祝", "庆祝一下", "练完了", "运动完成",
                                        "workout done", "celebrate", "good run",
                                        "運動完了", "お祝い", "운동 완료", "축하"]
        case .calmDown: return ["静一静", "陪我放松", "呼吸一下", "放松一下",
                                "calm down", "breathe with me", "relax",
                                "落ち着く", "呼吸", "リラックス", "진정", "호흡", "편안"]
        }
    }
}

/// 进程内指令总线：Siri（App Intents）与 AI（Foundation Models）共用。
@MainActor
final class ARCommandBus {
    static let shared = ARCommandBus()

    /// 最近一条指令，供 UI 测试与真机调试核对。
    private(set) var lastCommand: ARStageCommand?
    private(set) var lastSource: String = ""
    /// 最近一次 Siri/AI 对话内容与角色回应，供 HUD 气泡与 UI 测试核对。
    private(set) var lastUtterance: String = ""
    private(set) var lastReply: String = ""
    private var handler: ((ARStageCommand, String) -> Void)?
    private var conversationHandler: ((String, String, String) -> Void)?

    func register(_ handler: @escaping (ARStageCommand, String) -> Void) {
        self.handler = handler
    }

    /// 注册对话通道：Siri 听写原句 + 角色回应，用来在角色嘴边显示气泡。
    func registerConversation(_ handler: @escaping (String, String, String) -> Void) {
        self.conversationHandler = handler
    }

    func unregister() {
        handler = nil
        conversationHandler = nil
    }

    /// 走对话通道（不是简单命令）：保留原句与回应，驱动 AR 场景内气泡。
    @discardableResult
    func dispatchConversation(_ utterance: String, reply: String, source: String) -> Bool {
        lastUtterance = utterance
        lastReply = reply
        guard let conversationHandler else { return false }
        conversationHandler(utterance, reply, source)
        return true
    }

    @discardableResult
    func dispatch(_ command: ARStageCommand, source: String = "AI") -> Bool {
        lastCommand = command
        lastSource = source
        guard let handler else { return false }
        handler(command, source)
        return true
    }

    /// 纯逻辑：中文口令 → 指令（本地关键词兜底，长串优先匹配避免「停止走动」被「走动」吃掉）。
    nonisolated static func parseKeywords(_ text: String) -> ARStageCommand? {
        let normalized = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let all = ARStageCommand.allCases.flatMap { cmd in cmd.keywords.map { ($0.lowercased(), cmd) } }
        return all
            .filter { normalized.contains($0.0) }
            .max { $0.0.count < $1.0.count }?
            .1
    }
}

/// 供 Siri / App Intents 调用的静态入口（非隔离，便于 AppIntent 的 perform 调起）。
nonisolated enum ARVoiceBridge {
    static func perform(_ command: ARStageCommand, source: String) {
        Task { @MainActor in
            ARCommandBus.shared.dispatch(command, source: source)
        }
    }

    /// Siri 听写的一句话：生成角色回应后走对话通道，让 AR 里角色嘴边出气泡。
    static func ask(_ utterance: String, source: String = "Siri") {
        Task { @MainActor in
            let reply = ARConversationService.reply(
                for: utterance, source: source, snapshot: HealthKitService.shared.snapshot)
            // 能听懂的语句同时执行对应动作，对话与动作一体完成。
            if let command = ARCommandBus.parseKeywords(utterance) {
                ARCommandBus.shared.dispatch(command, source: source)
            }
            ARCommandBus.shared.dispatchConversation(utterance, reply: reply, source: source)
        }
    }
}

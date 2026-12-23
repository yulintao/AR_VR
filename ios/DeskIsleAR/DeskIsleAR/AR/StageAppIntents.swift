import AppIntents
import Foundation

/// 让 Siri / 快捷指令 / Apple Intelligence 直接驱动 AR 舞台角色。
///
/// 用 iOS 16+ 的 App Intents（无需 SiriKit 授权、也无需特殊 entitlement），
/// 用户在 Siri 里说「让安娜丝塔夏跳舞」「让安娜丝塔夏走动」等即可触发。
/// 指令经 ARVoiceBridge → ARCommandBus → ARStageController 落到正在运行的 AR 场景。
/// 标题/描述/短标题走 Localizable.strings（中/英/日/韩），Siri 短语同时收录四种语言。

struct StageDanceIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.dance.title"
    static let description = IntentDescription("intent.dance.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.dance, source: "Siri")
        return .result()
    }
}

struct StageWalkIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.walk.title"
    static let description = IntentDescription("intent.walk.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.walk, source: "Siri")
        return .result()
    }
}

struct StageStopWalkIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.stopWalk.title"
    static let description = IntentDescription("intent.stopWalk.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.stopWalk, source: "Siri")
        return .result()
    }
}

struct StageRotateLeftIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.rotateLeft.title"
    static let description = IntentDescription("intent.rotateLeft.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.rotateLeft, source: "Siri")
        return .result()
    }
}

struct StageRotateRightIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.rotateRight.title"
    static let description = IntentDescription("intent.rotateRight.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.rotateRight, source: "Siri")
        return .result()
    }
}

struct StageStopDanceIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.stopDance.title"
    static let description = IntentDescription("intent.stopDance.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.stopDance, source: "Siri")
        return .result()
    }
}

struct StageGreetIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.greet.title"
    static let description = IntentDescription("intent.greet.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.greet, source: "Siri")
        return .result()
    }
}

struct StageLookAtMeIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.lookAtMe.title"
    static let description = IntentDescription("intent.lookAtMe.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.lookAtMe, source: "Siri")
        return .result()
    }
}

struct StageTurnAroundIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.turnAround.title"
    static let description = IntentDescription("intent.turnAround.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.turnAround, source: "Siri")
        return .result()
    }
}

struct StageGestureIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.gesture.title"
    static let description = IntentDescription("intent.gesture.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.gesture, source: "Siri")
        return .result()
    }
}

struct StageResetIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.reset.title"
    static let description = IntentDescription("intent.reset.desc")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.reset, source: "Siri")
        return .result()
    }
}

/// 真正的 Siri 对话入口：用户随便说一句，Siri 把原句传进来，
/// 角色在 AR 场景里用气泡回应，同时能听懂「跳舞/走动」这类口令。
struct StageAskIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.ask.title"
    static let description = IntentDescription("intent.ask.desc")
    static let openAppWhenRun = true

    @Parameter(title: "intent.ask.param")
    var utterance: String

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.ask(utterance, source: "Siri")
        return .result()
    }
}

/// Siri 快捷短语：安装 App 后系统会自动索引，中/英/日/韩四种说法都能命中。
struct DeskIsleAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StageDanceIntent(),
            phrases: [
                "让\(.applicationName)跳舞", "\(.applicationName)跳个舞",
                "Dance with \(.applicationName)",
                "\(.applicationName)にダンスを",
                "\(.applicationName) 춤춰"
            ],
            shortTitle: "gesture.dance",
            systemImageName: "music.note"
        )
        AppShortcut(
            intent: StageWalkIntent(),
            phrases: [
                "让\(.applicationName)走动", "\(.applicationName)走两步",
                "Make \(.applicationName) walk",
                "\(.applicationName)を歩かせて",
                "\(.applicationName) 걸어"
            ],
            shortTitle: "gesture.walk",
            systemImageName: "figure.walk"
        )
        AppShortcut(
            intent: StageStopWalkIntent(),
            phrases: [
                "让\(.applicationName)停下", "\(.applicationName)别走",
                "Stop \(.applicationName)",
                "\(.applicationName)を止めて",
                "\(.applicationName) 멈춰"
            ],
            shortTitle: "row.stopWalk",
            systemImageName: "stop.circle"
        )
        // App 最多索引 10 条 AppShortcut：左转/重置的 Intent 仍保留，可在「快捷指令」App 里调用。
        AppShortcut(
            intent: StageRotateRightIntent(),
            phrases: [
                "让\(.applicationName)右转",
                "Turn \(.applicationName) right",
                "\(.applicationName)を右へ回して",
                "\(.applicationName) 오른쪽으로 돌아"
            ],
            shortTitle: "intent.rotateRight.title",
            systemImageName: "arrow.turn.up.right"
        )
        AppShortcut(
            intent: StageStopDanceIntent(),
            phrases: [
                "让\(.applicationName)别跳了", "\(.applicationName)停下跳舞",
                "Stop \(.applicationName) dancing",
                "\(.applicationName)のダンスを止めて",
                "\(.applicationName) 춤 정지"
            ],
            shortTitle: "gesture.stopDance",
            systemImageName: "music.note.list"
        )
        AppShortcut(
            intent: StageGreetIntent(),
            phrases: [
                "让\(.applicationName)打招呼", "\(.applicationName)挥个手",
                "Have \(.applicationName) greet",
                "\(.applicationName)に挨拶させて",
                "\(.applicationName) 인사해"
            ],
            shortTitle: "gesture.greet",
            systemImageName: "hand.raised"
        )
        AppShortcut(
            intent: StageLookAtMeIntent(),
            phrases: [
                "让\(.applicationName)看向我", "\(.applicationName)看着我",
                "Have \(.applicationName) look at me",
                "\(.applicationName)にこちらを見させて",
                "\(.applicationName) 나를 봐"
            ],
            shortTitle: "gesture.lookAtMe",
            systemImageName: "eyes"
        )
        AppShortcut(
            intent: StageTurnAroundIntent(),
            phrases: [
                "让\(.applicationName)转一圈", "\(.applicationName)转个圈",
                "Spin \(.applicationName)",
                "\(.applicationName)を一回りさせて",
                "\(.applicationName) 한 바퀴 돌아"
            ],
            shortTitle: "gesture.turnAround",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: StageGestureIntent(),
            phrases: [
                "开启\(.applicationName)手势放置",
                "Turn on \(.applicationName) gesture mode",
                "\(.applicationName)のジェスチャー配置をオン",
                "\(.applicationName) 제스처 켜줘"
            ],
            shortTitle: "gesture.place",
            systemImageName: "hand.point.up"
        )
        // 对话入口固定短语：Siri 说出后打开 App，把一句话交给应用内的 AI 口令框。
        // AppShortcut 短语只支持 \(.applicationName) 这一个 token，不能插入自定义参数；
        // 想直接说整句话，可在「快捷指令」App 里用「问安娜丝塔夏」这个 Intent 传 utterance。
        AppShortcut(
            intent: StageAskIntent(),
            phrases: [
                "跟\(.applicationName)说话", "问\(.applicationName)一句话",
                "Talk to \(.applicationName)",
                "\(.applicationName)に話しかける",
                "\(.applicationName)에게 말해"
            ],
            shortTitle: "intent.ask.title",
            systemImageName: "bubble.left.and.bubble.right"
        )
    }
}

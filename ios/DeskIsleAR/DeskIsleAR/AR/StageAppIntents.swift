import AppIntents
import Foundation

/// 让 Siri / 快捷指令 / Apple Intelligence 直接驱动 AR 舞台角色。
///
/// 用 iOS 16+ 的 App Intents（无需 SiriKit 授权、也无需特殊 entitlement），
/// 用户在 Siri 里说「让安娜丝塔夏跳舞」「让安娜丝塔夏走动」等即可触发。
/// 指令经 ARVoiceBridge → ARCommandBus → ARStageController 落到正在运行的 AR 场景。

struct StageDanceIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏跳舞"
    static let description = IntentDescription("让 AR 里的安娜丝塔夏跳一段 IRIS OUT")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.dance, source: "Siri")
        return .result()
    }
}

struct StageWalkIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏走动"
    static let description = IntentDescription("切换安娜丝塔夏原地走动")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.walk, source: "Siri")
        return .result()
    }
}

struct StageStopWalkIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏停下"
    static let description = IntentDescription("停止安娜丝塔夏走动")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.stopWalk, source: "Siri")
        return .result()
    }
}

struct StageRotateLeftIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏左转"
    static let description = IntentDescription("把安娜丝塔夏向左转一点")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.rotateLeft, source: "Siri")
        return .result()
    }
}

struct StageRotateRightIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏右转"
    static let description = IntentDescription("把安娜丝塔夏向右转一点")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.rotateRight, source: "Siri")
        return .result()
    }
}

struct StageStopDanceIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏别跳了"
    static let description = IntentDescription("停止安娜丝塔夏跳舞")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.stopDance, source: "Siri")
        return .result()
    }
}

struct StageGreetIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏打招呼"
    static let description = IntentDescription("让安娜丝塔夏挥手打招呼并说话")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.greet, source: "Siri")
        return .result()
    }
}

struct StageLookAtMeIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏看向我"
    static let description = IntentDescription("把安娜丝塔夏转到正对镜头")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.lookAtMe, source: "Siri")
        return .result()
    }
}

struct StageTurnAroundIntent: AppIntent {
    static let title: LocalizedStringResource = "让安娜丝塔夏转一圈"
    static let description = IntentDescription("让安娜丝塔夏平滑旋转一圈")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.turnAround, source: "Siri")
        return .result()
    }
}

struct StageGestureIntent: AppIntent {
    static let title: LocalizedStringResource = "开启安娜丝塔夏手势放置"
    static let description = IntentDescription("打开或关闭 AR 手势交互")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.gesture, source: "Siri")
        return .result()
    }
}

struct StageResetIntent: AppIntent {
    static let title: LocalizedStringResource = "重置初心小岛"
    static let description = IntentDescription("重置 AR 场景")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.perform(.reset, source: "Siri")
        return .result()
    }
}

/// 真正的 Siri 对话入口：用户随便说一句，Siri 把原句传进来，
/// 角色在 AR 场景里用气泡回应，同时能听懂「跳舞/走动」这类口令。
struct StageAskIntent: AppIntent {
    static let title: LocalizedStringResource = "问安娜丝塔夏"
    static let description = IntentDescription("对 AR 里的安娜丝塔夏说话，她会用气泡回应")
    static let openAppWhenRun = true

    @Parameter(title: "说的话")
    var utterance: String

    func perform() async throws -> some IntentResult {
        ARVoiceBridge.ask(utterance, source: "Siri")
        return .result()
    }
}

/// Siri 快捷短语：安装 App 后系统会自动索引，说「嘿 Siri，让安娜丝塔夏跳舞」即可命中。
struct DeskIsleAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StageDanceIntent(),
            phrases: ["让\(.applicationName)跳舞", "\(.applicationName)跳个舞"],
            shortTitle: "跳舞",
            systemImageName: "music.note"
        )
        AppShortcut(
            intent: StageWalkIntent(),
            phrases: ["让\(.applicationName)走动", "\(.applicationName)走两步"],
            shortTitle: "走动",
            systemImageName: "figure.walk"
        )
        AppShortcut(
            intent: StageStopWalkIntent(),
            phrases: ["让\(.applicationName)停下", "\(.applicationName)别走"],
            shortTitle: "停下",
            systemImageName: "stop.circle"
        )
        AppShortcut(
            intent: StageRotateLeftIntent(),
            phrases: ["让\(.applicationName)左转"],
            shortTitle: "左转",
            systemImageName: "arrow.turn.up.left"
        )
        AppShortcut(
            intent: StageRotateRightIntent(),
            phrases: ["让\(.applicationName)右转"],
            shortTitle: "右转",
            systemImageName: "arrow.turn.up.right"
        )
        AppShortcut(
            intent: StageStopDanceIntent(),
            phrases: ["让\(.applicationName)别跳了", "\(.applicationName)停下跳舞"],
            shortTitle: "别跳了",
            systemImageName: "music.note.list"
        )
        AppShortcut(
            intent: StageGreetIntent(),
            phrases: ["让\(.applicationName)打招呼", "\(.applicationName)挥个手"],
            shortTitle: "打招呼",
            systemImageName: "hand.raised"
        )
        AppShortcut(
            intent: StageLookAtMeIntent(),
            phrases: ["让\(.applicationName)看向我", "\(.applicationName)看着我"],
            shortTitle: "看向我",
            systemImageName: "eyes"
        )
        AppShortcut(
            intent: StageTurnAroundIntent(),
            phrases: ["让\(.applicationName)转一圈", "\(.applicationName)转个圈"],
            shortTitle: "转一圈",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: StageGestureIntent(),
            phrases: ["开启\(.applicationName)手势放置"],
            shortTitle: "手势放置",
            systemImageName: "hand.point.up"
        )
        AppShortcut(
            intent: StageResetIntent(),
            phrases: ["重置\(.applicationName)"],
            shortTitle: "重置",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        // 对话入口固定短语：Siri 说出后打开 App，把一句话交给应用内的 AI 口令框。
        // AppShortcut 短语只支持 \(.applicationName) 这一个 token，不能插入自定义参数；
        // 想直接说整句话，可在「快捷指令」App 里用「问安娜丝塔夏」这个 Intent 传 utterance。
        AppShortcut(
            intent: StageAskIntent(),
            phrases: ["跟\(.applicationName)说话", "问\(.applicationName)一句话"],
            shortTitle: "对话",
            systemImageName: "bubble.left.and.bubble.right"
        )
    }
}

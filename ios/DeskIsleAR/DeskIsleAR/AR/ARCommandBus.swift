import Foundation

/// 语音 / Siri / AI 下达给 AR 舞台的指令。
/// 用一条轻量的进程内总线把 App Intents、Foundation Models 与 ARStageController 解耦，
/// 避免 Siri 后台拉起 App 时拿不到 SwiftUI 里的 stage 实例。
enum ARStageCommand: String, CaseIterable {
    case dance = "跳舞"
    case walk = "走动"
    case stopWalk = "停止走动"
    case rotateLeft = "左转"
    case rotateRight = "右转"
    case moveLeft = "左移"
    case moveRight = "右移"
    case reset = "重置"
    case gesture = "手势放置"
    case scanPlace = "扫描放置"

    /// 中文口语关键词，供无 Apple Intelligence 的设备做本地兜底解析。
    var keywords: [String] {
        switch self {
        case .dance: return ["跳舞", "舞蹈", "跳一个", "跳个舞", "dance"]
        case .walk: return ["走动", "走路", "走走", "开始走", "walk"]
        case .stopWalk: return ["停止走动", "别走", "站住", "停下", "stop"]
        case .rotateLeft: return ["左转", "往左转", "转左边", "向左转"]
        case .rotateRight: return ["右转", "往右转", "转右边", "向右转"]
        case .moveLeft: return ["左移", "往左移", "向左移动", "往左一点"]
        case .moveRight: return ["右移", "往右移", "向右移动", "往右一点"]
        case .reset: return ["重置", "复位", "重来", "重扫", "reset"]
        case .gesture: return ["手势放置", "手势", "开手势"]
        case .scanPlace: return ["扫描放置", "扫描", "扫平面"]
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
    private var handler: ((ARStageCommand, String) -> Void)?

    func register(_ handler: @escaping (ARStageCommand, String) -> Void) {
        self.handler = handler
    }

    func unregister() {
        handler = nil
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
}

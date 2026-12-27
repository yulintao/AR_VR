import Foundation
import UIKit

/// 「截图聊天」第一步：把当前 AR 画面转成多模态对话上下文。
///
/// 链路：AR 截图 → 多模态分析服务（可配置自建 VLM 代理）→ 场景观察文本
/// → 交给 Vidu S3 实时数字人播报/对话。
/// 未配置服务端时提供本地场景理解兜底，让功能在离线/未配 Key 时也能完整跑通。
struct ScreenshotChatContext: Codable {
    var characterPlaced: Bool
    var beachVisible: Bool
    var beachLying: Bool
    var weatherMode: String
    var gestureEnabled: Bool
    var handBackend: String
    var hint: String
    var locale: String
    var question: String?

    /// 供 UI 测试与本地兜底使用的纯逻辑场景描述。
    var localObservation: String {
        var parts: [String] = []
        if characterPlaced {
            parts.append("画面中有一位 AR 角色")
        } else {
            parts.append("画面中尚未放置 AR 角色")
        }
        if beachVisible {
            parts.append(beachLying ? "她正躺在条纹沙滩椅上" : "沙滩、大海与沙滩椅已展开")
        }
        if weatherMode != "sunny" {
            parts.append("当前天气模式为 \(weatherMode)")
        }
        if gestureEnabled {
            parts.append("手势交互已开启，后端为 \(handBackend)")
        }
        let text = parts.joined(separator: "，") + "。"
        return text
    }

    /// 本地兜底对话回复：根据画面状态给出自然、贴合场景的回应。
    var localReply: String {
        if let question, !question.isEmpty {
            return "我看到你拍下了此刻的小岛：\(localObservation)关于「\(question)」，我先陪你聊聊这一幕吧。"
        }
        if beachLying {
            return "这张照片里我正躺在沙滩椅上晒太阳，海风轻轻吹过来，真舒服呀～"
        }
        if beachVisible {
            return "我把沙滩和大海都铺开啦，想让我走到沙滩椅上躺下，还是一起看看风景？"
        }
        if !characterPlaced {
            return "这里还空着呢，点一下屏幕就能把我放进来，一起布置这座小岛吧。"
        }
        return "我在这座小岛陪着你，可以让我跳舞、打招呼，或者展开沙滩一起晒太阳～"
    }
}

struct ScreenshotChatResult {
    let observation: String
    let reply: String
    /// "多模态服务" / "本地场景理解"
    let source: String
}

final class ScreenshotChatService {

    static let shared = ScreenshotChatService()

    /// 自建多模态代理地址（API Key 只留在服务端，不写进 App）。
    /// 读取顺序：启动参数 / 环境变量 / Info.plist ScreenshotChatEndpoint。
    let endpointURL: URL? = {
        let env = ProcessInfo.processInfo.environment["DESKAISLE_SCREENSHOT_CHAT_URL"]
        let plist = Bundle.main.object(forInfoDictionaryKey: "ScreenshotChatEndpoint") as? String
        return (env ?? plist).flatMap { URL(string: $0) }
    }()

    private init() {}

    /// 压缩 AR 截图（最长边 640px、JPEG 0.72），避免上传整张高分屏图像。
    static func compress(_ image: UIImage, maxSide: CGFloat = 640) -> Data? {
        let size = image.size
        let scale = min(1, maxSide / max(max(size.width, size.height), 1))
        let target = CGSize(width: max(1, size.width * scale), height: max(1, size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.72)
    }

    /// 分析截图并生成角色回应文本；任何网络/配置失败都会回退到本地场景理解。
    func analyze(image: UIImage,
                 context: ScreenshotChatContext,
                 question: String? = nil) async -> ScreenshotChatResult {
        var ctx = context
        ctx.question = question
        guard let endpointURL,
              let jpeg = Self.compress(image) else {
            return ScreenshotChatResult(
                observation: ctx.localObservation,
                reply: ctx.localReply,
                source: "本地场景理解"
            )
        }

        do {
            let payload = try await postMultipart(to: endpointURL, image: jpeg, context: ctx)
            let observation = payload["observation"] as? String ?? ctx.localObservation
            let reply = payload["reply"] as? String ?? ctx.localReply
            return ScreenshotChatResult(observation: observation, reply: reply, source: "多模态服务")
        } catch {
            return ScreenshotChatResult(
                observation: ctx.localObservation,
                reply: ctx.localReply,
                source: "本地场景理解"
            )
        }
    }

    /// multipart/form-data：image（JPEG）+ context（JSON）。
    private func postMultipart(to url: URL,
                               image: Data,
                               context: ScreenshotChatContext) async throws -> [String: Any] {
        let boundary = "DeskIsleBoundary-\(UUID().uuidString)"
        var body = Data()
        let contextJSON = try JSONEncoder().encode(context)
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"context\"\r\n".utf8))
        body.append(Data("Content-Type: application/json\r\n\r\n".utf8))
        body.append(contextJSON)
        body.append(Data("\r\n--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"image\"; filename=\"ar.png\"\r\n".utf8))
        body.append(Data("Content-Type: image/jpeg\r\n\r\n".utf8))
        body.append(image)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 12
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "ScreenshotChat", code: -1, userInfo: nil)
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

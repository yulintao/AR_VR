import Foundation
import AVFoundation

/// Vidu S3-Avatar 实时数字人链路的 iOS 客户端。
///
/// 官方接入流程（https://platform.vidu.cn/vidu-stream/doc/s3-avatar/realtime/introduction）：
/// 1) REST POST /live/s_avatar/realtime 创建会话（API Key 只放自建服务端代理）；
/// 2) WSS /live/ws/live/connect 发送 type=1 conn_init，等待 type=2 conn_init_ack.success=true；
/// 3) 控制信令发 type=99 text_msg / type=100 text_tts / type=102 text_dialog，
///    音视频由 RTC 承载（需要 AliRTC SDK 与服务端下发的 rtc 凭证）；
/// 4) 结束时发 type=5 call_hangup 并由服务端查询 GET /live/v1/lives/{live_id} 确认 ended。
///
/// 本类只负责会话与信令；未配置代理时用系统 TTS 播报本地场景理解回复，
/// 保证「截图聊天」在离线/未配 Key 时也能完整体验。
enum ViduS3TextKind {
    case textMsg     // type 99：进入对话并触发数字人动作
    case textTTS     // type 100：仅按指定文本播报
    case textDialog  // type 102：仅生成对话回复
}

enum ViduS3Error: LocalizedError {
    case notConfigured
    case proxyFailed(String)
    case websocketFailed(String)
    case handshakeTimeout

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "未配置 Vidu S3 服务端代理"
        case .proxyFailed(let m): return "Vidu 会话创建失败：\(m)"
        case .websocketFailed(let m): return "Vidu 控制连接失败：\(m)"
        case .handshakeTimeout: return "Vidu 会话初始化超时"
        }
    }
}

struct ViduS3Session: Decodable {
    let liveId: String
    let clientSecret: String
    let host: String
    let wsURL: String?

    enum CodingKeys: String, CodingKey {
        case liveId = "live_id"
        case clientSecret = "client_secret"
        case host
        case wsURL = "ws_url"
    }
}

final class ViduS3AvatarService: NSObject, URLSessionWebSocketDelegate {

    static let shared = ViduS3AvatarService()

    /// 自建代理地址（服务端持有 VIDU_API_KEY，App 只连代理）。
    /// 读取顺序：环境变量 / Info.plist ViduS3ProxyBaseURL。
    let proxyBaseURL: URL? = {
        let env = ProcessInfo.processInfo.environment["DESKAISLE_VIDU_PROXY_URL"]
        let plist = Bundle.main.object(forInfoDictionaryKey: "ViduS3ProxyBaseURL") as? String
        return (env ?? plist).flatMap { URL(string: $0) }
    }()

    var isConfigured: Bool { proxyBaseURL != nil }
    private(set) var isReady = false
    private(set) var currentSession: ViduS3Session?

    private var webSocket: URLSessionWebSocketTask?
    private var socketSession: URLSession?
    private var connId = ""
    private var seqId = 0
    private let lock = NSLock()
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var readyTimeout: DispatchWorkItem?
    private let speech = AVSpeechSynthesizer()

    override private init() {
        super.init()
    }

    /// 创建会话并建立 WebSocket 控制连接，等待 conn_init_ack.success=true。
    func startSession(persona: String, avatarImageURI: String? = nil) async throws -> ViduS3Session {
        guard let proxyBaseURL else { throw ViduS3Error.notConfigured }
        hangup(resetSession: true)

        let createURL = proxyBaseURL.appendingPathComponent("api/vidu/s3/session")
        var body: [String: Any] = [
            "model": "vidu-s3",
            "call_mode": "video",
            "avatar": ["persona": persona, "image_uri": avatarImageURI ?? ""]
        ]
        if let rtc = ProcessInfo.processInfo.environment["DESKAISLE_VIDU_RTC_INFO"],
           let data = rtc.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body["rtc_info"] = obj
        }
        let createData = try JSONSerialization.data(withJSONObject: body)
        var request = URLRequest(url: createURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15
        request.httpBody = createData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \( (response as? HTTPURLResponse)?.statusCode ?? 0 )"
            throw ViduS3Error.proxyFailed(msg)
        }
        let session = try JSONDecoder().decode(ViduS3Session.self, from: data)
        currentSession = session
        connId = "deskaisle-\(UUID().uuidString)"
        seqId = 1

        let wsString: String
        if let custom = session.wsURL, !custom.isEmpty {
            wsString = custom
        } else {
            let host = session.host.isEmpty ? "api.vidu.cn" : session.host
            var comps = URLComponents(string: "wss://\(host)/live/ws/live/connect")!
            comps.queryItems = [
                URLQueryItem(name: "live_id", value: session.liveId),
                URLQueryItem(name: "conn_id", value: connId),
                URLQueryItem(name: "client_secret", value: session.clientSecret)
            ]
            wsString = comps.url!.absoluteString
        }
        guard let wsURL = URL(string: wsString) else {
            throw ViduS3Error.websocketFailed("无效 WebSocket 地址")
        }

        let socketSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        let task = socketSession.webSocketTask(with: wsURL)
        self.socketSession = socketSession
        self.webSocket = task
        task.resume()
        receiveLoop()

        let initPayload: [String: Any] = [
            "type": 1,
            "live_id": session.liveId,
            "conn_id": connId,
            "seq_id": seqId,
            "payload": ["conn_init": ["version": 1]]
        ]
        try await sendJSONObject(initPayload)

        // 等待 type=2 conn_init_ack；NOT_READY 可按文档重试，这里先给 10s 上限。
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let timeout = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.finishHandshake(error: ViduS3Error.handshakeTimeout)
            }
            lock.lock()
            readyContinuation = continuation
            readyTimeout = timeout
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
        }
        isReady = true
        return session
    }

    /// 发送对话文本（默认 type=99 text_msg，进入数字人对话上下文）。
    func sendText(_ text: String, kind: ViduS3TextKind = .textMsg) async throws {
        guard isReady, let session = currentSession else { throw ViduS3Error.notConfigured }
        seqId += 1
        let msgId = "deskaisle-msg-\(seqId)"
        let payload: [String: Any]
        let type: Int
        switch kind {
        case .textMsg:
            type = 99
            payload = ["text_msg": [
                "msg_id": msgId,
                "content": text,
                "timestamp": Int(Date().timeIntervalSince1970 * 1000)
            ]]
        case .textTTS:
            type = 100
            payload = ["text_tts": ["msg_id": msgId, "content": text]]
        case .textDialog:
            type = 102
            payload = ["text_dialog": ["msg_id": msgId, "content": text]]
        }
        let object: [String: Any] = [
            "type": type,
            "live_id": session.liveId,
            "conn_id": connId,
            "seq_id": seqId,
            "payload": payload
        ]
        try await sendJSONObject(object)
    }

    /// 未配置 Vidu 代理时，用系统 TTS 把角色回复念出来（离线兜底）。
    func speakLocally(_ text: String) {
        speech.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.5
        speech.speak(utterance)
    }

    func stopLocalSpeech() {
        speech.stopSpeaking(at: .immediate)
    }

    /// 挂断：先发 type=5 call_hangup，再释放 WS，并通知服务端代理结束会话。
    func hangup(resetSession: Bool = false) {
        let wasReady = isReady
        let session = currentSession
        finishHandshake(error: ViduS3Error.websocketFailed("会话已结束"))
        isReady = false
        // 就绪态下先发 type=5 call_hangup，再关闭 WS；未就绪时服务端会超时回收。
        if wasReady, let session, let webSocket {
            seqId += 1
            let msg: [String: Any] = [
                "type": 5,
                "live_id": session.liveId,
                "conn_id": connId,
                "seq_id": seqId,
                "payload": [:]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: msg),
               let text = String(data: data, encoding: .utf8) {
                webSocket.send(.string(text)) { _ in
                    webSocket.cancel(with: .normalClosure, reason: nil)
                }
            }
        }
        if let session, let proxyBaseURL {
            let endURL = proxyBaseURL.appendingPathComponent("api/vidu/s3/end")
            var request = URLRequest(url: endURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = (try? JSONSerialization.data(withJSONObject: ["live_id": session.liveId]))
            Task { _ = try? await URLSession.shared.data(for: request) }
        }
        if !wasReady {
            webSocket?.cancel(with: .normalClosure, reason: nil)
        }
        webSocket = nil
        socketSession?.invalidateAndCancel()
        socketSession = nil
        stopLocalSpeech()
        if resetSession { currentSession = nil }
    }

    // MARK: - WebSocket

    private func sendJSONObject(_ object: [String: Any]) async throws {
        guard let webSocket else { throw ViduS3Error.websocketFailed("连接不存在") }
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ViduS3Error.websocketFailed("信令编码失败")
        }
        try await webSocket.send(.string(text))
    }

    private func receiveLoop() {
        webSocket?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message { self.handleSignal(text) }
                self.receiveLoop()
            case .failure(let error):
                self.finishHandshake(error: ViduS3Error.websocketFailed(error.localizedDescription))
                self.isReady = false
            }
        }
    }

    private func handleSignal(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? Int else { return }
        if type == 2,
           let payload = obj["payload"] as? [String: Any],
           let ack = payload["conn_init_ack"] as? [String: Any],
           let success = ack["success"] as? Bool {
            if success {
                finishHandshake(error: nil)
            } else {
                let code = ack["error_code"] as? String ?? ""
                finishHandshake(error: ViduS3Error.websocketFailed("NOT_READY \(code)"))
            }
        } else if type == 6 {
            isReady = false
            finishHandshake(error: ViduS3Error.websocketFailed("服务端强制挂断"))
        }
    }

    private func finishHandshake(error: Error?) {
        lock.lock()
        let cont = readyContinuation
        let timeout = readyTimeout
        readyContinuation = nil
        readyTimeout = nil
        lock.unlock()
        timeout?.cancel()
        if let cont {
            if let error { cont.resume(throwing: error) }
            else { cont.resume() }
        }
    }

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {}

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        isReady = false
        finishHandshake(error: ViduS3Error.websocketFailed("WS closed \(closeCode.rawValue)"))
    }
}

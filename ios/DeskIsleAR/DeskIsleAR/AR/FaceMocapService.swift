import Foundation
import UIKit

/// "录一段自拍视频 → GNM 面部动捕 → 烘焙成会动的角色 USDZ" 的客户端。
///
/// 服务端跑 Google GNM Prediction（头部姿态 + 68 个 OpenXR 表情），映射到
/// 角色的面部表情，再把舞步一起烘焙进 USDZ。手机端只
/// 负责上传视频、轮询、下载，和 `PhotoCharacterService` 是同一套流程。
///
/// 服务端见仓库 `server/gnm_mocap_server.py`。
@MainActor
final class FaceMocapService: ObservableObject {

    enum Stage: Equatable {
        case idle
        case uploading
        case capturing(String)
        case downloading
        case done(URL)
        case failed(String)

        var text: String {
            switch self {
            case .idle: return L10n.tr("service.mocapIdle")
            case .uploading: return L10n.tr("service.uploadingVideo")
            case .capturing(let s): return s.isEmpty ? L10n.tr("service.gnmFitting") : s
            case .downloading: return L10n.tr("service.downloadingMocap")
            case .done: return L10n.tr("service.mocapDone")
            case .failed(let m): return String(format: L10n.tr("service.failed"), m)
            }
        }

        var isBusy: Bool {
            switch self {
            case .uploading, .capturing, .downloading: return true
            default: return false
            }
        }
    }

    @Published private(set) var stage: Stage = .idle

    static let endpointKey = "gnm.mocap.endpoint"
    /// 自建服务可选 Bearer Token（与 server/common.py 的 DESKAISLE_API_TOKEN 对应）。
    static let tokenKey = "deskaisle.api.token"

    var endpoint: String {
        get { UserDefaults.standard.string(forKey: Self.endpointKey) ?? "http://192.168.1.10:8001" }
        set { UserDefaults.standard.set(newValue, forKey: Self.endpointKey) }
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config)
    }()

    func reset() { stage = .idle }

    /// 主流程：上传 → 轮询 → 下载。`demo` 为 true 时服务端用合成头部运动，
    /// 不需要下载 2 GB 的 GNM 模型，方便先跑通链路。
    func capture(video: URL, demo: Bool = false) async {
        guard let base = URL(string: endpoint) else {
            stage = .failed(L10n.tr("service.badEndpoint"))
            return
        }
        stage = .uploading
        do {
            let jobID = try await upload(video, to: base, demo: demo)
            stage = .capturing(L10n.tr("service.queued"))
            let remote = try await poll(jobID, base: base)
            stage = .downloading
            let local = try await download(remote, fileName: "mocap-\(jobID).usdz")
            stage = .done(local)
        } catch {
            stage = .failed(error.localizedDescription)
        }
    }

    // MARK: - 三步

    private func upload(_ video: URL, to base: URL, demo: Bool) async throws -> String {
        let data = try Data(contentsOf: video)
        var request = URLRequest(url: base.appendingPathComponent("mocap"))
        request.httpMethod = "POST"
        let boundary = "Boundary-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyAuth(&request)

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"video\"; filename=\"selfie.mp4\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: video/mp4\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"demo\"\r\n\r\n".data(using: .utf8)!)
        body.append("\(demo ? 1 : 0)\r\n".data(using: .utf8)!)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        let (respData, response) = try await session.data(for: request)
        try check(response)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let jobID = obj["job_id"] as? String else {
            throw FlowError.message(L10n.tr("service.noJobID"))
        }
        return jobID
    }

    private func poll(_ jobID: String, base: URL) async throws -> URL {
        let deadline = Date().addingTimeInterval(900)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            var request = URLRequest(url: base.appendingPathComponent("mocap/jobs/\(jobID)"))
            request.timeoutInterval = 30
            applyAuth(&request)
            let (data, response) = try await session.data(for: request)
            try check(response)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            switch obj["state"] as? String ?? "" {
            case "done":
                guard let urlString = obj["usdz_url"] as? String,
                      let url = URL(string: urlString, relativeTo: base) else {
                    throw FlowError.message(L10n.tr("service.noModelURL"))
                }
                return url
            case "failed":
                throw FlowError.message(obj["error"] as? String ?? L10n.tr("service.serverMocapFail"))
            default:
                stage = .capturing(obj["progress"] as? String ?? L10n.tr("service.gnmFitting"))
            }
        }
        throw FlowError.message(L10n.tr("service.timeout"))
    }

    private func download(_ url: URL, fileName: String) async throws -> URL {
        var request = URLRequest(url: url)
        applyAuth(&request)
        let (data, response) = try await session.data(for: request)
        try check(response)
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mocap", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(fileName)
        try data.write(to: target, options: .atomic)
        return target
    }

    private func applyAuth(_ request: inout URLRequest) {
        guard let token = UserDefaults.standard.string(forKey: Self.tokenKey), !token.isEmpty else { return }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    private func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw FlowError.message(String(format: L10n.tr("service.httpStatus"), http.statusCode))
        }
    }

    private enum FlowError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let m): return m
            }
        }
    }
}

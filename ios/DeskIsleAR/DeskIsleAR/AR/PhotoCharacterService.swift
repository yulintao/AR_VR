import Foundation
import UIKit

/// "拍一张照片 → 生成一个能在 AR 里站着的角色" 的客户端。
///
/// 单张照片变成真 3D 网格必须靠生成模型（本地跑不动，得要 GPU），所以这里只做
/// 客户端的那一半：把照片发给一个自建服务，轮询进度，把回来的 USDZ 落到沙盒里。
/// 服务端见仓库 `server/img2three_server.py`，后端可以是本地 Hunyuan3D，也可以
/// 接 Meshy / Tripo 这类付费 API——客户端不关心，只认"最后给个 usdz"。
@MainActor
final class PhotoCharacterService: ObservableObject {

    enum Stage: Equatable {
        case idle
        case uploading
        case generating(String)
        case downloading
        case done(URL)
        case failed(String)

        var text: String {
            switch self {
            case .idle: return L10n.tr("service.photoIdle")
            case .uploading: return L10n.tr("service.uploadingPhoto")
            case .generating(let s): return s.isEmpty ? L10n.tr("service.generating") : s
            case .downloading: return L10n.tr("service.downloadingModel")
            case .done: return L10n.tr("service.generateDone")
            case .failed(let m): return String(format: L10n.tr("service.failed"), m)
            }
        }

        var isBusy: Bool {
            switch self {
            case .uploading, .generating, .downloading: return true
            default: return false
            }
        }
    }

    @Published private(set) var stage: Stage = .idle

    /// 服务地址，存在 UserDefaults 里，换机器不用改代码。
    static let endpointKey = "img2three.endpoint"
    /// 自建服务可选 Bearer Token（与 server/common.py 的 DESKAISLE_API_TOKEN 对应）。
    static let tokenKey = "deskaisle.api.token"

    var endpoint: String {
        get { UserDefaults.standard.string(forKey: Self.endpointKey) ?? "http://192.168.1.10:8000" }
        set { UserDefaults.standard.set(newValue, forKey: Self.endpointKey) }
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config)
    }()

    func reset() { stage = .idle }

    /// 主流程：上传 → 轮询 → 下载。整个过程最多等 10 分钟。
    func generate(from image: UIImage) async {
        guard let base = URL(string: endpoint) else {
            stage = .failed(L10n.tr("service.badEndpoint"))
            return
        }
        stage = .uploading
        do {
            let jobID = try await upload(image, to: base)
            stage = .generating(L10n.tr("service.queued"))
            let remote = try await poll(jobID, base: base)
            stage = .downloading
            let local = try await download(remote, fileName: "generated-\(jobID).usdz")
            stage = .done(local)
        } catch {
            stage = .failed(error.localizedDescription)
        }
    }

    // MARK: - 三步

    private func upload(_ image: UIImage, to base: URL) async throws -> String {
        guard let jpeg = image.jpegData(compressionQuality: 0.9) else {
            throw FlowError.message(L10n.tr("service.photoEncodeFail"))
        }
        var request = URLRequest(url: base.appendingPathComponent("generate"))
        request.httpMethod = "POST"
        let boundary = "Boundary-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyAuth(&request)

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"photo\"; filename=\"photo.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(jpeg)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        try check(response)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let jobID = obj["job_id"] as? String else {
            throw FlowError.message(L10n.tr("service.noJobID"))
        }
        return jobID
    }

    private func poll(_ jobID: String, base: URL) async throws -> URL {
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            var request = URLRequest(url: base.appendingPathComponent("jobs/\(jobID)"))
            request.timeoutInterval = 30
            applyAuth(&request)
            let (data, response) = try await session.data(for: request)
            try check(response)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let state = obj["state"] as? String ?? ""
            let progress = obj["progress"] as? String ?? ""
            switch state {
            case "done":
                guard let urlString = obj["usdz_url"] as? String,
                      let url = URL(string: urlString, relativeTo: base) else {
                    throw FlowError.message(L10n.tr("service.noModelURL"))
                }
                return url
            case "failed":
                throw FlowError.message(obj["error"] as? String ?? L10n.tr("service.serverGenerateFail"))
            default:
                stage = .generating(progress.isEmpty ? L10n.tr("service.generating") : progress)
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
            .appendingPathComponent("Generated", isDirectory: true)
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
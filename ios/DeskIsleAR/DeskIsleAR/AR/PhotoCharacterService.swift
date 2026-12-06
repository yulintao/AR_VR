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
            case .idle: return "选一张正面全身照"
            case .uploading: return "正在上传照片"
            case .generating(let s): return s.isEmpty ? "生成中" : s
            case .downloading: return "正在下载模型"
            case .done: return "生成完成"
            case .failed(let m): return "失败：\(m)"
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
            stage = .failed("服务地址不合法")
            return
        }
        stage = .uploading
        do {
            let jobID = try await upload(image, to: base)
            stage = .generating("排队中")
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
            throw FlowError.message("照片编码失败")
        }
        var request = URLRequest(url: base.appendingPathComponent("generate"))
        request.httpMethod = "POST"
        let boundary = "Boundary-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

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
            throw FlowError.message("服务没有返回任务号")
        }
        return jobID
    }

    private func poll(_ jobID: String, base: URL) async throws -> URL {
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            var request = URLRequest(url: base.appendingPathComponent("jobs/\(jobID)"))
            request.timeoutInterval = 30
            let (data, response) = try await session.data(for: request)
            try check(response)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let state = obj["state"] as? String ?? ""
            let progress = obj["progress"] as? String ?? ""
            switch state {
            case "done":
                guard let urlString = obj["usdz_url"] as? String,
                      let url = URL(string: urlString, relativeTo: base) else {
                    throw FlowError.message("任务完成但没有模型地址")
                }
                return url
            case "failed":
                throw FlowError.message(obj["error"] as? String ?? "服务端生成失败")
            default:
                stage = .generating(progress.isEmpty ? "生成中" : progress)
            }
        }
        throw FlowError.message("等待超时，服务可能还在排队")
    }

    private func download(_ url: URL, fileName: String) async throws -> URL {
        let (tmp, response) = try await session.download(from: url)
        try check(response)
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Generated", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.moveItem(at: tmp, to: target)
        return target
    }

    private func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw FlowError.message("服务返回 \(http.statusCode)")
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
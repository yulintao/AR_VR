import Foundation
import AVFoundation
import Speech

/// 本机语音识别：把用户说的一句话转成文字，交给 iPhone 端侧 AI 解析。
///
/// - 优先 `requiresOnDeviceRecognition`：语音不离开设备，配合 Foundation Models 全程本机。
/// - 模拟器 / UI 测试没有麦克风，用 `ARStageController.previewVoiceInput` 走同一条后半段链路。
/// - 识别到最终文本后回传，自动停止，避免一直开着麦克风耗电。
@MainActor
final class ARVoiceInputService: ObservableObject {

    @Published private(set) var isListening = false
    @Published private(set) var transcript = ""
    @Published private(set) var status: String = ""

    private var recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var stopTask: Task<Void, Never>?
    private var tapInstalled = false

    /// 语音识别语言跟随 App 当前语言，让英文/日文/韩文模式下也能直接说对应口令。
    static var recognitionLocale: Locale {
        switch L10n.resolved {
        case "en": return Locale(identifier: "en-US")
        case "ja": return Locale(identifier: "ja-JP")
        case "ko": return Locale(identifier: "ko-KR")
        default: return Locale(identifier: "zh-CN")
        }
    }

    /// 这台设备是否支持纯本机识别（不支持时退回系统识别，仍不落盘音频）。
    var usesOnDeviceRecognition: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    /// 申请语音识别 + 麦克风权限。两个都要给，少一个就不能听。
    func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard speech == .authorized else {
            status = L10n.tr("voice.noSpeechAuth")
            return false
        }
        let mic = await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard mic else {
            status = L10n.tr("voice.noMicAuth")
            return false
        }
        return true
    }

    /// 开始听。识别到一句完整的话后回调并自动停止。
    func start(onFinal: @escaping (String) -> Void) async -> Bool {
        guard await requestPermissions() else { return false }
        recognizer = SFSpeechRecognizer(locale: Self.recognitionLocale)
        guard let recognizer, recognizer.isAvailable else {
            status = L10n.tr("voice.unavailable")
            return false
        }
        stop()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let req = SFSpeechAudioBufferRecognitionRequest()
            if recognizer.supportsOnDeviceRecognition {
                req.requiresOnDeviceRecognition = true
            }
            req.shouldReportPartialResults = true
            request = req

            let input = audioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                req.append(buffer)
            }
            tapInstalled = true
            audioEngine.prepare()
            try audioEngine.start()

            isListening = true
            status = L10n.tr(recognizer.supportsOnDeviceRecognition
                             ? "voice.listeningOnDevice" : "voice.listening")

            recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let result {
                        let text = result.bestTranscription.formattedString
                        self.transcript = text
                        if result.isFinal {
                            let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            self.finish()
                            if !spoken.isEmpty { onFinal(spoken) }
                        }
                    }
                    if error != nil {
                        self.finish()
                    }
                }
            }

            // 8 秒没说出完整句子就自动收，别一直占着麦克风。
            stopTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.finish() }
            }
            return true
        } catch {
            finish()
            status = String(format: L10n.tr("voice.startFail"), error.localizedDescription)
            return false
        }
    }

    /// 手动停止（用户再点一次麦克风）。
    func stop() {
        finish()
        status = L10n.tr("voice.stopped")
    }

    private func finish() {
        stopTask?.cancel()
        stopTask = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        audioEngine.stop()
        request?.endAudio()
        request = nil
        isListening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

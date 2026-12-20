import SwiftUI
import PhotosUI

/// GNM 面部动捕：选一段正脸视频，服务端用 Google GNM Prediction 拟合头部姿态
/// 与表情，烘焙成会动的 USDZ 后回到 AR 直接播放。
struct FaceMocapSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var service = FaceMocapService()

    @State private var endpointText = ""
    @State private var selectedItem: PhotosPickerItem?
    @State private var demoMode = false
    @State private var localVideo: URL?

    var onReady: (URL) -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Text("选一段 5–10 秒的正脸视频。服务端用 GNM 拟合头部姿态与 68 个表情，映射到角色后连同 IRIS OUT 舞步一起烘焙成 USDZ。")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    Text("服务地址").font(.system(size: 12, weight: .medium))
                    TextField("http://192.168.1.10:8001", text: $endpointText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(size: 13, design: .monospaced))
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        .onSubmit { service.endpoint = endpointText }
                }

                PhotosPicker(selection: $selectedItem, matching: .videos) {
                    HStack(spacing: 6) {
                        Image(systemName: "video.fill").font(.system(size: 13, weight: .semibold))
                        Text(localVideo == nil ? "选一段视频" : "已选：\(localVideo!.lastPathComponent)")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(service.stage.isBusy)
                .onChange(of: selectedItem) { _, newItem in
                    guard let newItem else { return }
                    Task {
                        if let url = try? await newItem.loadTransferable(type: URL.self) {
                            localVideo = url
                        }
                    }
                }

                Toggle("演示模式（无需下载 GNM 模型，合成头部运动）", isOn: $demoMode)
                    .font(.system(size: 13))

                Button {
                    service.endpoint = endpointText
                    guard let video = localVideo else { return }
                    Task { await service.capture(video: video, demo: demoMode) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform.path.ecg").font(.system(size: 13, weight: .semibold))
                        Text("开始动捕").font(.system(size: 14, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .foregroundStyle(.white)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(service.stage.isBusy || localVideo == nil)

                statusRow
                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle("面部动捕 · GNM")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { endpointText = service.endpoint }
            .onChange(of: service.stage) { _, newValue in
                if case .done(let url) = newValue {
                    onReady(url)
                    dismiss()
                }
            }
        }
    }

    private var statusRow: some View {
        HStack(spacing: 8) {
            if service.stage.isBusy { ProgressView().controlSize(.small) }
            Text(service.stage.text)
                .font(.system(size: 13))
                .foregroundStyle(isFailure ? Color.red : Color.secondary)
            Spacer(minLength: 0)
        }
    }

    private var isFailure: Bool {
        if case .failed = service.stage { return true }
        return false
    }
}

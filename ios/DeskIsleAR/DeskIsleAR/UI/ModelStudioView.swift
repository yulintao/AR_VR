import PhotosUI
import QuickLook
import SwiftUI

/// 「图片转 3D」：相册选一张图 → 本地 Core ML 深度 → Metal 网格 → 自写 USDA → 自封 USDZ
/// → 直接丢给系统 AR Quick Look 放到真实桌面上。
///
/// 这一整套都在设备内完成，图片不出手机。
struct ModelStudioView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var pick: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var modelURL: URL?
    @State private var busy = false
    @State private var status = L10n.tr("studio.desc")
    @State private var errorText: String?
    @State private var showQuickLook = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                preview
                Text(status)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                if let errorText {
                    Text(errorText)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Spacer(minLength: 0)

                VStack(spacing: 10) {
                    PhotosPicker(selection: $pick, matching: .images) {
                        Label(image == nil ? L10n.tr("studio.pick") : L10n.tr("marker.change"),
                              systemImage: "photo.on.rectangle")
                            .font(.system(size: 15, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
                    }

                    Button {
                        Task { await generate() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? L10n.tr("studio.generating") : L10n.tr("studio.generate"))
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .background(image == nil || busy ? Color.gray.opacity(0.35) : Color.accentColor,
                                    in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                    }
                    .disabled(image == nil || busy)

                    Button {
                        showQuickLook = true
                    } label: {
                        Label(L10n.tr("studio.place"), systemImage: "arkit")
                            .font(.system(size: 15, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .disabled(modelURL == nil)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            .navigationTitle(L10n.tr("studio.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.tr("common.close")) { dismiss() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .l10nLanguageDidChange)) { _ in
                if !busy && modelURL == nil { status = L10n.tr("studio.desc") }
            }
            .onChange(of: pick) { _, newValue in
                Task { await load(newValue) }
            }
            .sheet(isPresented: $showQuickLook) {
                if let modelURL {
                    QuickLookARView(url: modelURL)
                        .ignoresSafeArea()
                }
            }
        }
    }

    private var preview: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18)
                .fill(.black.opacity(0.06))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(8)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 34, weight: .light))
                    Text(L10n.tr("studio.noImage"))
                        .font(.system(size: 12))
                }
                .foregroundStyle(.secondary)
            }
        }
        .frame(height: 300)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private func load(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let loaded = UIImage(data: data) else {
                status = L10n.tr("studio.readFail")
                return
            }
            image = loaded
            modelURL = nil
            errorText = nil
            status = String(format: L10n.tr("studio.loaded"),
                            Int(loaded.size.width), Int(loaded.size.height))
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func generate() async {
        guard let image, let payload = image.pngData() else { return }
        busy = true
        errorText = nil
        status = L10n.tr("studio.processing")
        let started = Date()
        do {
            let url = try await Task.detached(priority: .userInitiated) { () throws -> URL in
                guard let decoded = UIImage(data: payload) else {
                    throw DepthAssetPipeline.PipelineError.encodeFailed
                }
                let out = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Studio-\(Int(Date().timeIntervalSince1970)).usdz")
                return try DepthAssetPipeline.build(
                    image: decoded,
                    characterHeight: 0.24,
                    targetWidth: 220,
                    outputURL: out
                )
            }.value
            modelURL = url
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let bytes = (attrs?[.size] as? NSNumber)?.doubleValue ?? 0
            status = String(
                format: L10n.tr("studio.elapsed"),
                Date().timeIntervalSince(started),
                bytes / 1024
            )
        } catch {
            errorText = String(format: L10n.tr("studio.generateFail"), "\(error)")
            status = L10n.tr("studio.noModel")
        }
        busy = false
    }
}

/// QLPreviewController 自带的 AR 模式：点开后是系统级的真实空间放置界面。
private struct QuickLookARView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
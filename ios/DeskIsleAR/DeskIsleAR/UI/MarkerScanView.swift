import PhotosUI
import SwiftUI

/// 「扫图」入口：选一张现实里有的图（打印出来的立绘、海报、屏幕上显示的图），
/// 告诉 App 这张纸实际有多宽，然后回到相机里去对准它。
///
/// 为什么必须要宽度：ARKit 靠它把"像素里的图"换算成"世界里的米"。
/// 填错的话角色大小和距离全都不对，所以这里做成显式滑杆，默认 15cm。
struct MarkerScanView: View {
    @Environment(\.dismiss) private var dismiss

    /// 确认后回调「参考图 + 实际宽度（米）」。
    var onConfirm: (UIImage, CGFloat) -> Void

    @State private var pick: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var widthCM: Double = 15
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                preview

                Text(L10n.tr("marker.desc"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(L10n.tr("marker.width"))
                            .font(.system(size: 13, weight: .medium))
                        Spacer()
                        Text(String(format: "%.0f cm", widthCM))
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $widthCM, in: 5...40, step: 1)
                }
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
                        Label(image == nil ? L10n.tr("marker.pick") : L10n.tr("marker.change"),
                              systemImage: "photo.on.rectangle")
                            .font(.system(size: 15, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
                    }

                    Button {
                        guard let image else { return }
                        onConfirm(image, CGFloat(widthCM / 100))
                        dismiss()
                    } label: {
                        Text(loading ? L10n.tr("marker.loading") : L10n.tr("marker.start"))
                            .font(.system(size: 15, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(image == nil ? Color.gray.opacity(0.35) : Color.accentColor,
                                        in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                    }
                    .disabled(image == nil)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }
            .padding(.top, 12)
            .navigationTitle(L10n.tr("marker.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.cancel")) { dismiss() }
                }
            }
            .onChange(of: pick) { _, newValue in
                guard let newValue else { return }
                Task { await load(newValue) }
            }
        }
    }

    private var preview: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(0.06))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(8)
            } else {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 220)
        .padding(.horizontal, 24)
    }

    @MainActor
    private func load(_ item: PhotosPickerItem) async {
        loading = true
        errorText = nil
        defer { loading = false }

        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let decoded = UIImage(data: data) else {
                errorText = L10n.tr("marker.readFail")
                return
            }
            // 先过一遍规整化：太小、带透明通道的图 ARKit 提不到特征点，
            // 在这里就给出明确的失败提示，而不是等用户举着手机干瞪眼。
            guard ImageTrackingManager.normalizedCGImage(from: decoded) != nil else {
                errorText = L10n.tr("marker.tooSmall")
                image = nil
                return
            }
            image = decoded
        } catch {
            errorText = String(format: L10n.tr("marker.readError"), error.localizedDescription)
        }
    }
}
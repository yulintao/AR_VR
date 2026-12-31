import SwiftUI
import UIKit

/// 拍照造角色：拍一张 / 选一张，剩下的交给服务端，回来后自动换到 AR 里。
struct PhotoToCharacterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var service = PhotoCharacterService()

    @State private var showsCamera = false
    @State private var showsLibrary = false
    @State private var endpointText = ""
    @State private var tokenText = ""
    @State private var preview: UIImage?

    /// 生成完成回调：把落地后的 USDZ 交给 AR 场景。
    var onReady: (URL) -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Text(L10n.tr("photo.desc"))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let preview {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 220)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("photo.server")).font(.system(size: 12, weight: .medium))
                    TextField("http://192.168.1.10:8000", text: $endpointText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(size: 13, design: .monospaced))
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        .onSubmit { service.endpoint = endpointText }
                    SecureField(L10n.tr("service.token"), text: $tokenText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(size: 13, design: .monospaced))
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        .onSubmit { UserDefaults.standard.set(tokenText, forKey: PhotoCharacterService.tokenKey) }
                }

                HStack(spacing: 10) {
                    button(L10n.tr("photo.take"), icon: "camera.fill") {
                        service.endpoint = endpointText
                        UserDefaults.standard.set(tokenText, forKey: PhotoCharacterService.tokenKey)
                        showsCamera = true
                    }
                    button(L10n.tr("photo.library"), icon: "photo.on.rectangle") {
                        service.endpoint = endpointText
                        UserDefaults.standard.set(tokenText, forKey: PhotoCharacterService.tokenKey)
                        showsLibrary = true
                    }
                }

                statusRow

                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle(L10n.tr("photo.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.close")) { dismiss() }
                }
            }
            .onAppear {
                endpointText = service.endpoint
                tokenText = UserDefaults.standard.string(forKey: PhotoCharacterService.tokenKey) ?? ""
            }
            .fullScreenCover(isPresented: $showsCamera) {
                CameraPicker { image in
                    handle(image)
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showsLibrary) {
                LibraryPicker { image in
                    handle(image)
                }
            }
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
            if service.stage.isBusy {
                ProgressView().controlSize(.small)
            }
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

    private func handle(_ image: UIImage) {
        preview = image
        Task { await service.generate(from: image) }
    }

    private func button(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 13, weight: .semibold))
                Text(title).font(.system(size: 14, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(service.stage.isBusy)
    }
}

// MARK: - 相机 / 相册

struct CameraPicker: UIViewControllerRepresentable {
    var onPick: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let controller = UIImagePickerController()
        controller.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onPick: (UIImage) -> Void
        init(onPick: @escaping (UIImage) -> Void) { self.onPick = onPick }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage { onPick(image) }
            picker.dismiss(animated: true)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }
    }
}

struct LibraryPicker: UIViewControllerRepresentable {
    var onPick: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let controller = UIImagePickerController()
        controller.sourceType = .photoLibrary
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onPick: (UIImage) -> Void
        init(onPick: @escaping (UIImage) -> Void) { self.onPick = onPick }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage { onPick(image) }
            picker.dismiss(animated: true)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }
    }
}
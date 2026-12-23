import SwiftUI

/// 自然语言口令输入：iOS 26 上走端侧 Foundation Models，其他机型走关键词兜底。
/// Siri 用户无需打开本页，直接说「嘿 Siri，让初心小岛跳舞」即可（见 StageAppIntents）。
struct AICommandSheet: View {
    var onSubmit: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    private var aiReady: Bool { ARAICommandService.foundationModelsAvailable }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Label(
                    L10n.tr(aiReady ? "ai.ready" : "ai.unavailable"),
                    systemImage: aiReady ? "sparkles" : "keyboard"
                )
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(aiReady ? YinYueProfile.silver : .secondary)

                TextField(L10n.tr("ai.example"), text: $text)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("ai.command.input")

                Text(L10n.tr("ai.keywords"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Button {
                    onSubmit(text)
                    text = ""
                    dismiss()
                } label: {
                    Label(L10n.tr("ai.execute"), systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(YinYueProfile.silver)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("ai.command.submit")

                Spacer()
            }
            .padding(20)
            .navigationTitle(L10n.tr("ai.title"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.tr("menu.done")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

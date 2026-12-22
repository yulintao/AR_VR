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
                    aiReady ? "端侧 AI 已就绪 · 说一句口令试试" : "端侧 AI 不可用 · 使用关键词口令",
                    systemImage: aiReady ? "sparkles" : "keyboard"
                )
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(aiReady ? YinYueProfile.silver : .secondary)

                TextField("例如：跳个舞 / 往左转 / 走两步 / 停下", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("ai.command.input")

                Text("可用口令：跳舞、走动、停止走动、左转、右转、左移、右移、重置、手势放置、扫描放置")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Button {
                    onSubmit(text)
                    text = ""
                    dismiss()
                } label: {
                    Label("执行口令", systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(YinYueProfile.silver)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("ai.command.submit")

                Spacer()
            }
            .padding(20)
            .navigationTitle("AI 口令")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

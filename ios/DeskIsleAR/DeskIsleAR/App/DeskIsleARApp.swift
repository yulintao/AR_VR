import SwiftUI

@main
struct DeskIsleARApp: App {
    var body: some Scene {
        WindowGroup {
            StageScreen()
        }
    }
}

/// 唯一的一屏：AR 视图 + HUD 叠层。
struct StageScreen: View {
    @StateObject private var stage = ARStageController()

    var body: some View {
        ZStack {
            ARStageView(controller: stage)
                .ignoresSafeArea()

            StageHUD(stage: stage)
                .ignoresSafeArea(edges: .bottom)
        }
        .statusBarHidden()
        .onDisappear { stage.pause() }
    }
}
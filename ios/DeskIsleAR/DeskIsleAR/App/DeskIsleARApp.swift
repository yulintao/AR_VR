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
    @StateObject private var weather = WeatherService()

    var body: some View {
        ZStack {
            ARStageView(controller: stage)
                .ignoresSafeArea()

            StageHUD(stage: stage, weather: weather)
                .ignoresSafeArea(edges: .bottom)
        }
        .statusBarHidden()
        .onAppear { weather.start() }
        .onDisappear { stage.pause() }
    }
}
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
    @Environment(\.scenePhase) private var scenePhase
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
        .onAppear {
            Self.setScreenAwake(true)
            weather.start()
        }
        .onDisappear {
            Self.setScreenAwake(false)
            stage.pause()
        }
        // 切后台时暂停 ARKit 会话与所有 CADisplayLink，回前台原地恢复：
        // 这是 AR 耗电的大头，光靠系统挂起偶尔拦不住动画回调继续唤醒 CPU。
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                Self.setScreenAwake(false)
                stage.pauseForBackground()
            case .active:
                Self.setScreenAwake(true)
                stage.resumeFromBackground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }

    /// AR 界面常亮：只禁用自动锁屏计时器，不改动 UIScreen.main.brightness，
    /// 亮度仍完全跟随系统（含自动亮度与用户手动调节）。
    private static func setScreenAwake(_ awake: Bool) {
        UIApplication.shared.isIdleTimerDisabled = awake
    }
}
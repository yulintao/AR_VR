import SwiftUI

/// 操作层。桌面 AR 的 UI 必须“贴在边上”，中间要留给场景本身。
struct StageHUD: View {
    @ObservedObject var stage: ARStageController
    @ObservedObject var weather: WeatherService
    @State private var showsStudio = false
    @State private var showsMarker = false
    @State private var showsPhoto = false
    @State private var showsMocap = false
    @State private var showsWeather = false

    var body: some View {
        VStack {
            topBar
            weatherCard
            Spacer()
            if stage.showsPlacementDiagnostics {
                placementDiagnosticsPanel
            }
            if let line = stage.spokenLine {
                lineBubble(line)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if ProcessInfo.processInfo.arguments.contains("--screenshot-test") {
                // 每 0.25 秒重算一次诊断文字，否则 SwiftUI 不重绘时
                // 走路/路线的位置会是点击那一刻的旧快照，截图看不出角色有没有动。
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    Text("\(stage.viewDebug) | \(stage.interactionDebug)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.yellow)
                        .accessibilityIdentifier("test.debug")
                }
                HStack(spacing: 10) {
                    Button("转90°") { stage.previewRotate(by: 90) }
                        .accessibilityIdentifier("test.rotate")
                    Button("转180°") { stage.previewRotate(by: 180) }
                        .accessibilityIdentifier("test.rotate180")
                    Button("移动") { stage.previewMove() }
                        .accessibilityIdentifier("test.move")
                    Button("路线走") { stage.previewRouteWalk() }
                        .accessibilityIdentifier("test.routewalk")
                    Button("3D天气") { stage.showWeatherScene(weather.mode) }
                        .accessibilityIdentifier("test.weather3d")
                    Button("扫描放置") { stage.previewScanToPlace() }
                        .accessibilityIdentifier("test.planescan")
                    Button("正0") { stage.previewSetYaw(0) }
                        .accessibilityIdentifier("test.yaw0")
                    Button("正90") { stage.previewSetYaw(90) }
                        .accessibilityIdentifier("test.yaw90")
                    Button("正180") { stage.previewSetYaw(180) }
                        .accessibilityIdentifier("test.yaw180")
                    Button("正270") { stage.previewSetYaw(270) }
                        .accessibilityIdentifier("test.yaw270")
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(.bottom, 6)
            }
            controls
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .animation(.easeInOut(duration: 0.25), value: stage.spokenLine)
        .animation(.easeInOut(duration: 0.2), value: stage.phase)
        .sheet(isPresented: $showsStudio) {
            ModelStudioView()
        }
        .sheet(isPresented: $showsPhoto) {
            PhotoToCharacterSheet { url in
                stage.applyGeneratedModel(url)
            }
        }
        .sheet(isPresented: $showsMocap) {
            FaceMocapSheet { url in
                stage.applyMocapModel(url)
            }
        }
        .sheet(isPresented: $showsMarker) {
            MarkerScanView { image, width in
                stage.startImageTracking(with: image, physicalWidth: width)
            }
        }
        .sheet(isPresented: $showsWeather) {
            weatherSheet
        }
    }

    // MARK: - 天气卡片

    private var weatherCard: some View {
        Button {
            // 点天气卡片直接切换 3D 场景；明细页仍可从底部「天气预报」进入。
            if stage.isWeatherSceneVisible {
                stage.hideWeatherScene()
            } else {
                stage.showWeatherScene(weather.mode)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: weather.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(YinYueProfile.silver)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("\(weather.cityName) · \(weather.temperature)")
                            .font(.system(size: 13, weight: .semibold))
                        Text(weather.condition)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    if !weather.humidity.isEmpty {
                        Text(weather.humidity)
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: stage.isWeatherSceneVisible ? "eye.slash" : "cube")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                if weather.isLoading {
                    ProgressView().tint(.white).scaleEffect(0.8)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.black.opacity(0.45), in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 2)
        .accessibilityIdentifier("weather.card")
    }

    private var weatherSheet: some View {
        NavigationStack {
            List {
                Section("当前") {
                    HStack {
                        Image(systemName: weather.symbolName)
                            .foregroundStyle(YinYueProfile.silver)
                        Text("\(weather.cityName) \(weather.temperature) \(weather.condition)")
                        Spacer()
                        Button("刷新") { weather.refresh() }
                    }
                    if let error = weather.errorMessage {
                        Text(error).font(.caption).foregroundStyle(.orange)
                    }
                    Button {
                        if stage.isWeatherSceneVisible {
                            stage.hideWeatherScene()
                        } else {
                            stage.showWeatherScene(weather.mode)
                        }
                    } label: {
                        Label(stage.isWeatherSceneVisible ? "隐藏 3D 天气场景" : "显示 3D 天气场景（大海·沙滩）",
                              systemImage: "cube")
                    }
                    .accessibilityIdentifier("weather.scene3d")
                }
                Section("切换城市") {
                    ForEach(WeatherService.City.presets) { city in
                        Button {
                            weather.select(city)
                        } label: {
                            HStack {
                                Text(city.name)
                                Spacer()
                                if city.name == weather.cityName {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(YinYueProfile.silver)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("天气预报")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showsWeather = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - 顶部

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 13, weight: .semibold))
                Text(stage.hint)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.black.opacity(0.45), in: Capsule())

            HStack(spacing: 6) {
                tag(ARDeviceCapability.hasLiDAR ? "LiDAR" : "深度降级",
                    highlighted: ARDeviceCapability.hasLiDAR)
                if !stage.surfaceText.isEmpty {
                    tag(stage.surfaceText, highlighted: false)
                }
                if stage.isScanningToPlace {
                    tag(stage.detectedPlaneCount > 0
                        ? "已识别 \(stage.detectedPlaneCount) 个平面"
                        : "扫描平面中", highlighted: stage.detectedPlaneCount > 0)
                }
                if stage.isUsingPlaceholder {
                    tag("灰模", highlighted: false)
                }
                if !stage.viewDebug.isEmpty {
                    tag(stage.viewDebug, highlighted: false)
                }
                if !stage.animationDebug.isEmpty {
                    tag(stage.animationDebug, highlighted: false)
                }
            }
        }
        .padding(.top, 52)
    }

    private func tag(_ text: String, highlighted: Bool) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(highlighted ? YinYueProfile.silver : .white.opacity(0.85))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.35), in: Capsule())
    }

    // MARK: - 台词

    private func lineBubble(_ line: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(YinYueProfile.silver)
                .overlay(Text("月").font(.system(size: 9, weight: .bold)).foregroundStyle(.black))
                .frame(width: 22, height: 22)
            Text(line)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(YinYueProfile.silver.opacity(0.35), lineWidth: 0.5)
        )
        .padding(.bottom, 12)
    }

    // MARK: - 定位诊断

    private var placementDiagnosticsPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("定位诊断", systemImage: "location.viewfinder")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Button("关闭") { stage.togglePlacementDiagnostics() }
                    .font(.system(size: 11))
            }
            Text(stage.placementDiagnostics)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.yellow)
                .textSelection(.enabled)
        }
        .foregroundStyle(.white)
        .padding(10)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("debug.placement.text")
    }

    // MARK: - 底部控制

    private var controls: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                actionButton(title: "说话", icon: "bubble.left") {
                    stage.poke()
                }
                .disabled(stage.phase != .placed)

                actionButton(title: "走动",
                             icon: "figure.walk",
                             active: stage.isPatrolling && stage.routeCount < 2) {
                    stage.isPatrolling.toggle()
                }
                .disabled(stage.phase != .placed)

                actionButton(title: stage.isDrawingRoute ? "完成" : "画路线",
                             icon: "map",
                             active: stage.isDrawingRoute) {
                    stage.toggleRouteDrawing()
                }
                .disabled(stage.phase != .placed)

                actionButton(title: "沿路线走",
                             icon: "figure.walk.circle",
                             active: stage.isPatrolling && stage.routeCount >= 2) {
                    stage.startRouteWalk()
                }
                .disabled(stage.phase != .placed || stage.routeCount < 2)

                actionButton(title: stage.routeCount > 0 ? "清线\(stage.routeCount)" : "清线",
                             icon: "xmark.circle") {
                    stage.clearRoute()
                }
                .disabled(stage.routeCount == 0)
            }

            HStack(spacing: 6) {
                actionButton(title: "扫图",
                             icon: "viewfinder",
                             active: stage.isImageTracking) {
                    if stage.isImageTracking {
                        stage.stopImageTracking()
                    } else {
                        showsMarker = true
                    }
                }

                actionButton(title: "网格",
                             icon: "square.grid.3x3",
                             active: stage.showsMesh) {
                    stage.showsMesh.toggle()
                }

                actionButton(title: "重扫", icon: "arrow.triangle.2.circlepath") {
                    stage.resetScene()
                }

                actionButton(title: "跳舞", icon: "music.note") {
                    stage.dance()
                }
                .disabled(stage.phase != .placed)

                actionButton(title: "拍照造", icon: "camera.badge.ellipsis") {
                    showsPhoto = true
                }

                actionButton(title: "面部动捕", icon: "waveform.path.ecg") {
                    showsMocap = true
                }
            }

            HStack(spacing: 6) {
                actionButton(title: stage.isScanningToPlace ? "取消扫描" : "扫描放置",
                             icon: "viewfinder.circle",
                             active: stage.isScanningToPlace) {
                    stage.toggleScanToPlace()
                }
                .accessibilityIdentifier("scan.place")

                actionButton(title: "天气预报", icon: "cloud.sun") {
                    showsWeather = true
                }
                .accessibilityIdentifier("weather.button")

                actionButton(title: "转3D", icon: "square.and.arrow.up.on.square") {
                    showsStudio = true
                }

                actionButton(title: stage.showsPlacementDiagnostics ? "关诊断" : "定位诊断",
                             icon: "location",
                             active: stage.showsPlacementDiagnostics) {
                    stage.togglePlacementDiagnostics()
                }
                .accessibilityIdentifier("debug.placement.toggle")
            }
        }
        .padding(.bottom, 24)
    }

    private func actionButton(
        title: String,
        icon: String,
        active: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(active ? Color.black : Color.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(
                Capsule().fill(active ? YinYueProfile.silver : Color.black.opacity(0.45))
            )
        }
        .buttonStyle(.plain)
        .opacity(stage.phase == .placed || active ? 1 : 0.75)
    }
}
import SwiftUI

/// 操作层。桌面 AR 的 UI 必须“贴在边上”，中间要留给场景本身。
struct StageHUD: View {
    @ObservedObject var stage: ARStageController
    @ObservedObject var weather: WeatherService
    @State private var showsStudio = false
    @State private var showsMarker = false
    @State private var showsPhoto = false
    @State private var showsMocap = false
    @State private var showsMainMenu = false

    var body: some View {
        VStack {
            topBar
            weatherCard
            Spacer()
            if stage.isPickingTarget {
                targetPickingPanel
            }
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
                    Button("选点") { stage.previewTargetPicking() }
                        .accessibilityIdentifier("test.targetpick")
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
        .sheet(isPresented: $showsMainMenu) {
            mainMenu
        }
    }

    // MARK: - 天气卡片

    private var weatherCard: some View {
        Button {
            // 点天气卡片直接切换 3D 场景；城市明细已从主页面移除。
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

    // MARK: - 选点确认

    private var targetPickingPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("选点定位", systemImage: "scope")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("退出") { stage.toggleTargetPicking() }
                    .font(.system(size: 12))
            }
            Text(stage.pickedTarget == nil
                 ? "手指在画面上移动，圆盘会落在桌面；停好后点一下确认"
                 : "位置已确认 · 选择用途")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.9))
            if stage.pickedTarget != nil {
                HStack(spacing: 8) {
                    Button {
                        stage.placeCharacterAtPickedTarget()
                    } label: {
                        Label("放人物到这里", systemImage: "figure.stand")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(YinYueProfile.silver)
                    .accessibilityIdentifier("target.place")

                    Button {
                        stage.addPickedTargetToRoute()
                    } label: {
                        Label("加入路线", systemImage: "map")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .accessibilityIdentifier("target.route")
                }
            }
        }
        .foregroundStyle(.white)
        .padding(12)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
        // 不要给这个容器 VStack 设 accessibilityIdentifier：SwiftUI 会把子按钮
        // 合并进容器，导致 target.place / target.route 在 XCTest 无障碍树里消失。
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

    // MARK: - 唯一入口：菜单

    /// 主页面只保留一个按钮，所有操作都在同一个列表里。
    /// 「说话」「天气预报」已按要求移除：说话可直接点角色，天气看顶部卡片。
    private var controls: some View {
        Button {
            showsMainMenu = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 16, weight: .semibold))
                Text("菜单")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if let status = menuStatus {
                    Text(status)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(YinYueProfile.silver.opacity(0.22), in: Capsule())
                }
                Image(systemName: "chevron.up")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(.black.opacity(0.55), in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 24)
        .accessibilityIdentifier("menu.main")
    }

    /// 菜单按钮上显示当前正在进行的操作，不用展开菜单也能知道状态。
    private var menuStatus: String? {
        if stage.isScanningToPlace { return "扫描放置" }
        if stage.isDrawingRoute { return "画路线" }
        if stage.isPatrolling { return stage.routeCount >= 2 ? "沿路线走" : "走动中" }
        if stage.isImageTracking { return "扫图" }
        if stage.isWeatherSceneVisible { return "3D天气" }
        return nil
    }

    private var mainMenu: some View {
        NavigationStack {
            // 用 ScrollView 而不是 List：List 会懒加载，屏幕外的条目在
            // XCTest 的可访问性树里不存在，扫描放置等靠下的条目会点不到。
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    menuSection("角色") {
                        menuRow("走动",
                                icon: "figure.walk",
                                active: stage.isPatrolling && stage.routeCount < 2,
                                disabled: stage.phase != .placed,
                                id: "menu.walk") {
                            stage.isPatrolling.toggle()
                        }
                        menuRow(stage.isDrawingRoute ? "完成画路线" : "画路线",
                                icon: "map",
                                active: stage.isDrawingRoute,
                                disabled: stage.phase != .placed,
                                id: "menu.route") {
                            stage.toggleRouteDrawing()
                        }
                        menuRow("沿路线走",
                                icon: "figure.walk.circle",
                                active: stage.isPatrolling && stage.routeCount >= 2,
                                disabled: stage.phase != .placed || stage.routeCount < 2,
                                id: "menu.routeWalk") {
                            stage.startRouteWalk()
                        }
                        menuRow(stage.routeCount > 0 ? "清线 \(stage.routeCount)" : "清线",
                                icon: "xmark.circle",
                                disabled: stage.routeCount == 0,
                                id: "menu.clearRoute") {
                            stage.clearRoute()
                        }
                        menuRow("跳舞",
                                icon: "music.note",
                                disabled: stage.phase != .placed,
                                id: "menu.dance") {
                            stage.dance()
                        }
                    }

                Section("选点") {
                    menuRow(stage.isPickingTarget ? "退出选点" : "选点定位",
                            icon: "scope",
                            active: stage.isPickingTarget,
                            id: "target.pick") {
                        stage.toggleTargetPicking()
                    }
                }

                Section("场景") {
                        menuRow(stage.isImageTracking ? "停止扫图" : "扫图",
                                icon: "viewfinder",
                                active: stage.isImageTracking,
                                id: "menu.imageTracking") {
                            if stage.isImageTracking {
                                stage.stopImageTracking()
                            } else {
                                openMenuChild { showsMarker = true }
                            }
                        }
                        menuRow("网格",
                                icon: "square.grid.3x3",
                                active: stage.showsMesh,
                                id: "menu.mesh") {
                            stage.showsMesh.toggle()
                        }
                        menuRow("重扫", icon: "arrow.triangle.2.circlepath", id: "menu.reset") {
                            stage.resetScene()
                        }
                        menuRow(stage.isScanningToPlace ? "取消扫描" : "扫描放置",
                                icon: "viewfinder.circle",
                                active: stage.isScanningToPlace,
                                id: "scan.place") {
                            stage.toggleScanToPlace()
                        }
                    }

                    menuSection("工具") {
                        menuRow("拍照造", icon: "camera.badge.ellipsis", id: "menu.photo") {
                            openMenuChild { showsPhoto = true }
                        }
                        menuRow("面部动捕", icon: "waveform.path.ecg", id: "menu.mocap") {
                            openMenuChild { showsMocap = true }
                        }
                        menuRow("转3D", icon: "square.and.arrow.up.on.square", id: "menu.studio") {
                            openMenuChild { showsStudio = true }
                        }
                        menuRow(stage.showsPlacementDiagnostics ? "关诊断" : "定位诊断",
                                icon: "location",
                                active: stage.showsPlacementDiagnostics,
                                id: "debug.placement.toggle") {
                            stage.togglePlacementDiagnostics()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .navigationTitle("菜单")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showsMainMenu = false }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func menuSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            content()
        }
    }

    /// 菜单项执行后自动收起，让用户立刻看到 AR 场景里的效果。
    private func closeMenu(then action: (() -> Void)? = nil) {
        showsMainMenu = false
        guard let action else { return }
        // 等主菜单 dismissal 结束再弹出下一个 sheet，避免两次 present 冲突。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: action)
    }

    /// 需要弹出下一级页面时用这个，普通操作直接关菜单即可。
    private func openMenuChild(_ present: @escaping () -> Void) {
        closeMenu(then: present)
    }

    private func menuRow(
        _ title: String,
        icon: String,
        active: Bool = false,
        disabled: Bool = false,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            closeMenu(then: action)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(active ? YinYueProfile.silver : .primary)
                    .frame(width: 24)
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                Spacer()
                if active {
                    Image(systemName: "checkmark")
                        .foregroundStyle(YinYueProfile.silver)
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(active ? YinYueProfile.silver.opacity(0.18) : Color.primary.opacity(0.05))
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .accessibilityIdentifier(id)
    }
}

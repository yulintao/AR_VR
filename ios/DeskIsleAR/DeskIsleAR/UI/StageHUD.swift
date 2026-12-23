import SwiftUI

/// 操作层。桌面 AR 的 UI 必须“贴在边上”，中间要留给场景本身。
struct StageHUD: View {
    @ObservedObject var stage: ARStageController
    @State private var showsStudio = false
    @State private var showsMarker = false
    @State private var showsPhoto = false
    @State private var showsMocap = false
    @State private var showsMainMenu = false
    @State private var showsAICommand = false

    var body: some View {
        VStack {
            // 主画面只留角色与场景：操作提示、调试标签、天气卡片已按要求移除。
            // 3D 海景功能暂时移除，入口与资源保留便于日后恢复。
            Spacer()
            if stage.isGesturePlacement && !stage.gestureStatus.isEmpty {
                Text(stage.gestureStatus)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.6), in: Capsule())
                    .accessibilityIdentifier("gesture.status")
            }
            if stage.isPickingTarget {
                targetPickingPanel
            }
            if stage.showsPlacementDiagnostics {
                placementDiagnosticsPanel
            }
            // 角色台词已改成 AR 场景内嘴边 3D 气泡（ARSpeechBubble），不再占用屏幕底部。
            if ProcessInfo.processInfo.arguments.contains("--screenshot-test") {
                // 每 0.25 秒重算一次诊断文字，否则 SwiftUI 不重绘时
                // 走路/路线的位置会是点击那一刻的旧快照，截图看不出角色有没有动。
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    Text("\(stage.viewDebug) | \(stage.interactionDebug)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.yellow)
                        .accessibilityIdentifier("test.debug")
                }
                // 截图测试入口很多，单行 HStack 会把靠后的按钮挤成 0 宽，
                // 导致 XCTest scroll-to-visible 失败；分多行保证每个 identifier 都可点。
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Button("转90°") { stage.previewRotate(by: 90) }
                            .accessibilityIdentifier("test.rotate")
                        Button("转180°") { stage.previewRotate(by: 180) }
                            .accessibilityIdentifier("test.rotate180")
                        Button("移动") { stage.previewMove() }
                            .accessibilityIdentifier("test.move")
                        Button("路线走") { stage.previewRouteWalk() }
                            .accessibilityIdentifier("test.routewalk")
                        Button("路线自检") { stage.previewRouteSelfCheck() }
                            .accessibilityIdentifier("test.routeselfcheck")
                        Button("扫描") { stage.previewScanToPlace() }
                            .accessibilityIdentifier("test.planescan")
                        Button("选点") { stage.previewTargetPicking() }
                            .accessibilityIdentifier("test.targetpick")
                    }
                    HStack(spacing: 6) {
                        Button("右手") { stage.previewGesturePlacement(hand: "右手") }
                            .accessibilityIdentifier("test.gestureRight")
                        Button("左手") { stage.previewGesturePlacement(hand: "左手") }
                            .accessibilityIdentifier("test.gestureLeft")
                        Button("无手") { stage.previewGestureNoHand() }
                            .accessibilityIdentifier("test.gestureNoHand")
                        Button("右捏") { stage.previewGesturePinch(hand: "右手") }
                            .accessibilityIdentifier("test.gesturePinchRight")
                        Button("左捏") { stage.previewGesturePinch(hand: "左手") }
                            .accessibilityIdentifier("test.gesturePinchLeft")
                        Button("自检") { stage.previewGestureSelfCheck() }
                            .accessibilityIdentifier("test.gestureCheck")
                        Button("悬确认") { stage.previewGestureHover("确认放置") }
                            .accessibilityIdentifier("test.gestureHoverPlace")
                        Button("悬取消") { stage.previewGestureHover("取消") }
                            .accessibilityIdentifier("test.gestureHoverCancel")
                    }
                    HStack(spacing: 6) {
                        Button("捏确认") { stage.previewGestureMenuPinch("确认放置") }
                            .accessibilityIdentifier("test.gestureMenuPlace")
                        Button("捏路线") { stage.previewGestureMenuPinch("加入路线") }
                            .accessibilityIdentifier("test.gestureMenuRoute")
                        Button("捏取消") { stage.previewGestureMenuPinch("取消") }
                            .accessibilityIdentifier("test.gestureMenuCancel")
                        Button("触人物") { stage.previewGestureTouchCharacter() }
                            .accessibilityIdentifier("test.gestureTouch")
                        Button("捏跳舞") { stage.previewGestureMenuPinch("跳舞") }
                            .accessibilityIdentifier("test.gestureMenuDance")
                        Button("捏走动") { stage.previewGestureMenuPinch("走动") }
                            .accessibilityIdentifier("test.gestureMenuWalk")
                        Button("手势转") { stage.previewGestureRotateByHand() }
                            .accessibilityIdentifier("test.gestureRotateChar")
                        Button("手势移") { stage.previewGestureMoveByHand() }
                            .accessibilityIdentifier("test.gestureMoveChar")
                    }
                    HStack(spacing: 6) {
                        Button("唤出") { stage.previewGestureMenuToggle() }
                            .accessibilityIdentifier("test.gestureMenuToggle")
                        Button("命中") { stage.previewGestureMenuHitTest() }
                            .accessibilityIdentifier("test.gestureMenuHit")
                        Button("更多") { stage.previewGestureMenuPinch("更多") }
                            .accessibilityIdentifier("test.gestureMore")
                        Button("下一页") { stage.previewGestureMenuPinch("下一页") }
                            .accessibilityIdentifier("test.gestureNext")
                        Button("上一页") { stage.previewGestureMenuPinch("上一页") }
                            .accessibilityIdentifier("test.gestureBack")
                        Button("平面") { stage.previewGestureMenuPinch("显示平面") }
                            .accessibilityIdentifier("test.gesturePlanes")
                        Button("清线") { stage.previewGestureMenuPinch("清路线") }
                            .accessibilityIdentifier("test.gestureClearRoute")
                        Button("AI口令") { stage.previewVoiceCommand("跳个舞") }
                            .accessibilityIdentifier("test.aiCommand")
                    }
                    HStack(spacing: 6) {
                        Button("Siri说话") { stage.previewSiriConversation("跳个舞") }
                            .accessibilityIdentifier("test.siriDialogue")
                        Button("问天气") { stage.previewSiriConversation("今天天气怎么样") }
                            .accessibilityIdentifier("test.siriWeather")
                        Button("语音AI") { stage.previewVoiceInput("转过来看看") }
                            .accessibilityIdentifier("test.voiceAI")
                        Button("省电") { stage.toggleLowPowerMode() }
                            .accessibilityIdentifier("test.lowPower")
                    }
                    HStack(spacing: 6) {
                        Button("指令覆盖") { stage.previewCommandCoverage() }
                            .accessibilityIdentifier("test.commandCoverage")
                        Button("互动自检") { stage.previewCommercialInteractions() }
                            .accessibilityIdentifier("test.interactions")
                        Button("跳完站立") { stage.previewDanceFinishStanding() }
                            .accessibilityIdentifier("test.danceStand")
                        Button("打招呼") { stage.previewGreet() }
                            .accessibilityIdentifier("test.greet")
                    }
                    HStack(spacing: 6) {
                        Button("指令动作") { stage.previewCommandActionCoverage() }
                            .accessibilityIdentifier("test.commandActions")
                    }
                    HStack(spacing: 10) {
                        Button("正0") { stage.previewSetYaw(0) }
                            .accessibilityIdentifier("test.yaw0")
                        Button("正90") { stage.previewSetYaw(90) }
                            .accessibilityIdentifier("test.yaw90")
                        Button("正180") { stage.previewSetYaw(180) }
                            .accessibilityIdentifier("test.yaw180")
                        Button("正270") { stage.previewSetYaw(270) }
                            .accessibilityIdentifier("test.yaw270")
                    }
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
        .sheet(isPresented: $showsAICommand) {
            AICommandSheet { text in
                stage.previewVoiceCommand(text)
            }
        }
        // 3D 手势菜单里选中「扫图 / AI / 拍照造 / 面部动捕 / 转3D」时，
        // 手势本身已在 AR 内完成；只有需要输入或选图的页面才弹对应 sheet。
        .onChange(of: stage.gestureSheetRequest) { request in
            guard !request.isEmpty else { return }
            switch request {
            case "marker": showsMarker = true
            case "ai": showsAICommand = true
            case "photo": showsPhoto = true
            case "mocap": showsMocap = true
            case "studio": showsStudio = true
            default: break
            }
            stage.gestureSheetRequest = ""
        }
    }

    // MARK: - 台词（保留 2D 气泡实现作为无 AR 环境降级备用；正常走 AR 3D 嘴边气泡）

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

    // MARK: - 手势确认已迁移到 AR 场景内 3D 悬浮菜单（ARGestureMenu）：
    // 指尖悬停高亮按钮、捏合选择，不再需要屏幕底部的 2D 确认面板。
    // 这里只保留一行手势状态提示，方便真机核对坐标映射与自检。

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
        HStack(spacing: 10) {
            // 语音操控：说话 → iPhone 端侧 AI → 角色动作 + 嘴边气泡。
            Button {
                stage.toggleVoiceControl()
            } label: {
                Image(systemName: stage.isVoiceListening ? "mic.fill" : "mic")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(stage.isVoiceListening ? .black : .white)
                    .frame(width: 44, height: 44)
                    .background(
                        stage.isVoiceListening
                            ? YinYueProfile.silver
                            : .black.opacity(0.55),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("voice.toggle")

            // AR 常驻手势小按钮：一点开关手势，无需进菜单切换。
            Button {
                stage.isGesturePlacement.toggle()
            } label: {
                Image(systemName: "hand.point.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(stage.isGesturePlacement ? .black : .white)
                    .frame(width: 44, height: 44)
                    .background(
                        stage.isGesturePlacement
                            ? YinYueProfile.silver
                            : .black.opacity(0.55),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("gesture.quickToggle")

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
            .accessibilityIdentifier("menu.main")
        }
        .padding(.bottom, 24)
    }

    /// 菜单按钮上显示当前正在进行的操作，不用展开菜单也能知道状态。
    private var menuStatus: String? {
        if stage.isVoiceListening { return "语音聆听" }
        if stage.isGesturePlacement { return "手势放置" }
        if stage.isScanningToPlace { return "扫描放置" }
        if stage.isDrawingRoute { return "画路线" }
        if stage.isPatrolling { return stage.routeCount >= 2 ? "沿路线走" : "走动中" }
        if stage.isImageTracking { return "扫图" }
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

                    menuSection("互动") {
                        menuRow("打招呼", icon: "hand.raised",
                                disabled: stage.phase != .placed,
                                id: "menu.greet") {
                            stage.runStageCommand(.greet, source: "菜单")
                        }
                        menuRow("看向我", icon: "eyes",
                                disabled: stage.phase != .placed,
                                id: "menu.lookAtMe") {
                            stage.runStageCommand(.lookAtMe, source: "菜单")
                        }
                        menuRow("转一圈", icon: "arrow.triangle.2.circlepath",
                                disabled: stage.phase != .placed,
                                id: "menu.turnAround") {
                            stage.runStageCommand(.turnAround, source: "菜单")
                        }
                        menuRow("变大", icon: "plus.magnifyingglass",
                                disabled: stage.phase != .placed,
                                id: "menu.bigger") {
                            stage.runStageCommand(.bigger, source: "菜单")
                        }
                        menuRow("变小", icon: "minus.magnifyingglass",
                                disabled: stage.phase != .placed,
                                id: "menu.smaller") {
                            stage.runStageCommand(.smaller, source: "菜单")
                        }
                        menuRow("停舞", icon: "stop.circle",
                                disabled: !stage.isDancing,
                                id: "menu.stopDance") {
                            stage.runStageCommand(.stopDance, source: "菜单")
                        }
                    }

                Section("选点") {
                    menuRow(stage.isPickingTarget ? "退出选点" : "选点定位",
                            icon: "scope",
                            active: stage.isPickingTarget,
                            id: "target.pick") {
                        stage.toggleTargetPicking()
                    }
                    menuRow(stage.isGesturePlacement ? "关闭手势放置" : "手势放置",
                            icon: "hand.point.up",
                            active: stage.isGesturePlacement,
                            id: "gesture.toggle") {
                        stage.isGesturePlacement.toggle()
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
                        menuRow(stage.isLowPowerMode ? "高画质遮挡（较耗电）" : "省电模式（已关遮挡）",
                                icon: "battery.bolt",
                                active: !stage.isLowPowerMode,
                                id: "menu.lowPower") {
                            stage.toggleLowPowerMode()
                        }
                        menuRow("语音操控 iPhone AI", icon: "mic.fill", id: "menu.voice") {
                            stage.toggleVoiceControl()
                        }
                        menuRow("AI 口令 / Siri", icon: "sparkles", id: "menu.ai") {
                            openMenuChild { showsAICommand = true }
                        }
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

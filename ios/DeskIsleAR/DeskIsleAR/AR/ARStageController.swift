import Foundation
import UIKit
import SwiftUI
import ARKit
import RealityKit
import QuartzCore

/// 仅驱动指尖小光标的高频状态，避免 20fps 指尖坐标变化触发整个 HUD 重绘。
@MainActor
final class GestureCursorState: ObservableObject {
    @Published var point: CGPoint?
    @Published var pinching: Bool = false
}

/// AR 会话的大脑：建场景、跑配置、收网格、管放置与交互。
@MainActor
final class ARStageController: NSObject, ObservableObject {

    // MARK: - 对 UI 暴露的状态

    enum Phase: Equatable {
        case initializing
        case scanning
        case readyToPlace
        case loading
        case placed
    }

    @Published private(set) var phase: Phase = .initializing
    @Published private(set) var hint: String = "正在初始化 AR 会话"
    @Published private(set) var capabilityText: String = ARDeviceCapability.summary
    /// 省电模式（关闭每帧人物分割/LiDAR 网格/自动对焦），默认开，可持久化切换。
    @Published private(set) var isLowPowerMode: Bool = ARStageConfiguration.lowPowerEnabled
    /// 角色当前是否跳舞中（供 HUD「停舞」按钮禁用态与 UI 测试核对）。
    var isDancing: Bool { character.isDancing }
    /// 角色是否已在沙滩躺下（供 2D 菜单「起身离开沙滩」文案切换与 UI 测试核对）。
    @Published private(set) var isBeachLying = false
    @Published private(set) var surfaceText: String = ""
    @Published private(set) var spokenLine: String?
    @Published private(set) var isUsingPlaceholder: Bool = false
    /// 扫描放置模式：开启后显示 AR 扫描引导 + 已识别平面网格，
    /// 只有点在真实识别的水平面上才放置人物。
    @Published var isScanningToPlace: Bool = false {
        didSet { applyScanMode() }
    }
    /// 已识别的水平面数量，HUD 提示用。
    @Published private(set) var detectedPlaneCount: Int = 0
    /// 立牌多角度切换的实时诊断：当前视图 + 方位角。真机上用来核对阈值和左右映射。
    @Published private(set) var viewDebug: String = ""
    /// 动画诊断：舞蹈剪辑来自独立资源、主资产剪辑还是纯程序化兜底。
    @Published private(set) var animationDebug: String = ""
    /// 定位诊断面板：真机上核对"手指点哪里 → 射线命中哪里 → 角色/海滩落在哪里"。
    /// 默认关闭，只在用户点「定位诊断」后显示，不影响正常界面。
    @Published var showsPlacementDiagnostics = false
    @Published private(set) var placementDiagnostics: String = "还没有点击记录"
    /// 图片追踪模式：角色站在一张现实里的图上，而不是靠平面点击。
    @Published private(set) var isImageTracking: Bool = false
    @Published var isPatrolling: Bool = false {
        didSet { character.setPatrolling(isPatrolling) }
    }
    /// 画路线模式：开启后每次单指点屏幕都往路线里加一个路点，而不是放置角色。
    @Published var isDrawingRoute: Bool = false {
        didSet {
            // 画路线时关掉单指旋转/双指平移，否则轻微手抖会被 pan 吃掉，
            // 点按手势永远不触发，用户会觉得"点了没反应"。
            rotatePan?.isEnabled = !isDrawingRoute
            movePanGesture?.isEnabled = !isDrawingRoute
            if isDrawingRoute {
                hint = "点桌面添加路点（至少 2 个），再在菜单里点「沿路线走」"
            }
        }
    }
    /// 选点模式：手指在摄像头画面上移动 → 圆盘跟随 → 点一下确认位置。
    /// 确认后的位置既能放人物，也能作为行走路线的路点。
    @Published var isPickingTarget = false
    @Published private(set) var pickedTarget: SIMD3<Float>?
    /// 手势放置模式（默认关，可用 AR 常驻手势小按钮或菜单开启）：Vision 检测食指指尖当屏幕光标，
    /// 圆盘跟随指尖，悬停 AR 场景内 3D 悬浮菜单并捏合选择「确认放置 / 加入路线 / 取消」。
    /// 关闭时完全不跑检测。
    @Published var isGesturePlacement = false {
        didSet { applyGestureMode() }
    }
    /// 直接触摸互动（默认开）：角色已放置时，镜头里伸出手就能摸头/轻戳/挥手/牵手，
    /// 无需先打开手势放置模式，也不需要捏合唤出 3D 菜单。关闭时零 Vision 开销。
    @Published var isDirectTouchEnabled = true {
        didSet { applyDirectTouchMode() }
    }
    /// 直接触摸状态提示（摸头/轻戳/挥手/牵手）。
    @Published private(set) var directTouchStatus: String = ""
    /// 手势检测状态，给 HUD 显示，便于真机调试坐标映射。
    @Published private(set) var gestureStatus: String = ""
    /// 指尖光标独立状态：20fps 更新只重绘小光标，不让整个 StageHUD 跟着重排（省电/控温）。
    let gestureCursor = GestureCursorState()
    var isScreenshotTestMode: Bool { screenshotTestMode }

    /// 本地化状态文案：统一用 %@ 占位符，避免 CVarArg 数字格式差异。
    private func statusText(_ key: String, _ args: String...) -> String {
        String(format: L10n.tr(key), arguments: args)
    }
    /// 指尖当前锁定的世界落点：手离开或悬停菜单时圆盘定格在这里，供捏合确认用。
    @Published private(set) var gestureCandidate: SIMD3<Float>?
    /// 指尖当前悬停的 3D 菜单按钮（nil 表示不在菜单上，圆盘继续跟随指尖）。
    @Published private(set) var gestureHoverAction: ARGestureMenu.Action?
    /// 手势与角色的交互情境：指向落点 / 触碰角色（弹动作菜单）/ 旋转中 / 移动中 / 拿起搬运中。
    private enum GestureInteractionMode {
        case placement
        case characterMenu
        case rotating
        case moving
        case carrying
    }
    private var gestureInteraction: GestureInteractionMode = .placement
    /// 拿起前的世界位置：取消手势或退出手势模式时把人物放回原位，避免悬空丢失。
    private var carryOrigin: SIMD3<Float>?
    /// 搬运中的目标地面落点（不含拿起抬起高度），松开捏合时人物落到这里。
    private var carryTarget: SIMD3<Float>?
    /// 拿起时的离地高度：给出「拿在手里」的视觉反馈，也避开指尖圆盘穿透脚底。
    private let carryLift: Float = 0.045
    /// 上一帧指尖屏幕点，用于旋转/移动的增量计算。
    private var lastGesturePoint: CGPoint?
    /// 世界落点也做平滑：Vision 2D 抖动经相机射线放大后会让圆盘跳，这里压掉小幅跳动。
    private var smoothedReticle: SIMD3<Float>?
    /// 3D 菜单选择需要弹出 2D 输入页时，用这个请求通知 HUD（手势本身仍全程在 AR 内完成）。
    @Published var gestureSheetRequest: String = ""
    /// 当前锁定手的名字，给确认提示用。
    private var gestureHandName: String = "手"
    /// 已画路点数，HUD 上提示用。
    @Published private(set) var routeCount: Int = 0
    private var routePoints: [SIMD3<Float>] = []
    /// 路点可视化：一个小圆盘 + 连线，放在世界锚点下，不随角色移动。
    private var routeMarkerAnchor: AnchorEntity?

    // MARK: - 组件

    private let occlusion = MeshOcclusionManager()
    private let placement = PlacementController()
    private let character = CharacterController()
    private let weatherScene = WeatherSceneController()
    private let planeScan = PlaneScanManager()
    /// 镜头语言/运镜编排：预览模式驱动虚拟相机，AR 模式输出手持运镜指引。
    private let cinema = CinematicCameraDirector()
    private weak var previewCamera: PerspectiveCamera?
    /// AR 场景内 3D 悬浮确认菜单：指尖悬停高亮 + 捏合选择，全程在摄像头画面里完成。
    private let gestureMenu = ARGestureMenu()
    /// Siri / AI 对话气泡：贴在角色嘴边，随角色和相机移动。
    private let speechBubble = ARSpeechBubble()
    private var bubbleTask: Task<Void, Never>?
    /// 本机语音识别：说话 → iPhone 端侧 AI 解析 → 角色动作 + 嘴边气泡。
    private let voiceInput = ARVoiceInputService()
    @Published private(set) var isVoiceListening: Bool = false
    @Published private(set) var voiceStatus: String = ""
    @Published private(set) var voiceTranscript: String = ""
    /// 最近一次对话的用户原句与角色回应，HUD / UI 测试核对用。
    @Published private(set) var dialogueUtterance: String = ""
    @Published private(set) var dialogueReply: String = ""
    /// 选完就收起菜单的动作；「加入路线/旋转/移动/翻页/更多」保留菜单，便于连续操作。
    private let gestureActionsThatHideMenu: Set<ARGestureMenu.Action> = [
        .place, .cancel, .pickUp, .dance, .walk, .routeWalk, .clearRoute,
        .weather, .beach, .stopDance, .turnAround, .lookAtMe, .greet, .bigger, .smaller,
        .reset, .planes, .diagnostics, .imageTracking,
        .ai, .voice, .powerSave, .photo, .mocap, .studio, .done,
    ]
    /// 手势检测。默认 Vision，可切换 MediaPipe Hand Landmarker；
    /// 内部把推理放到后台队列异步跑，只把结果抛回主线程。
    nonisolated(unsafe) private let handTracker = HandTrackingManager()
    /// 当前手势后端（默认 Vision；MediaPipe 可一键切换对比灵敏度/发热）。
    @Published private(set) var handBackend: HandDetectionBackend = .vision
    @Published private(set) var isMediaPipeReady: Bool = false
    /// 截图聊天状态：AR 截图 → 多模态分析 → Vidu S3 数字人回复（未配 Key 时本地 TTS 兜底）。
    enum ScreenshotChatState: Equatable {
        case idle
        case analyzing
        case chatting
        case done(String)
        case failed(String)
    }
    @Published private(set) var screenshotChatState: ScreenshotChatState = .idle
    @Published private(set) var screenshotChatObservation: String = ""
    @Published private(set) var screenshotChatReply: String = ""
    /// 运镜状态：镜头语言名称、AR 手持指引、播放进度（HUD 与截图测试核对用）。
    @Published private(set) var isCinematicMode: Bool = false
    @Published private(set) var cinemaShotLabel: String = ""
    @Published private(set) var cameraGuidance: String = ""
    @Published private(set) var cinemaProgress: Float = 0
    /// Apple Health 融合：主观状态与角色节奏参数。原始健康数值只留在 HealthKitService 内存，
    /// 不进 iCloud / 网络请求 / 诊断日志，避免隐私外泄。
    @Published private(set) var healthSnapshot = HealthSnapshot()
    @Published private(set) var healthState = HealthCharacterState.neutral
    /// 健康同步开关：默认关，用户主动开启时才请求 HealthKit 读取权限。
    @Published var isHealthSyncEnabled = false
    private let healthService = HealthKitService.shared
    /// 当日已触发过的健康事件，防止刷新或回前台时重复弹气泡。
    private var firedHealthEvents: [String: Date] = [:]
    private var stageKeyLight: DirectionalLight?
    private var stageFillLight: DirectionalLight?
    /// Apple Health 驱动的 3D 地面光环（呼吸引导 / 运动光晕 / 步数里程碑）。
    private let healthAura = HealthAuraEffect()
    /// 行走地图的定位路线记录器。由舞台持有而不是地图页持有：
    /// 关闭地图页后继续记录路线，再次打开仍能看到同一条路线与角色位置；
    /// 路线只在本机内存，`resetScene` 不清理，只有用户点「清除」或退出 App 才释放。
    let walkingTracker = WalkingRouteTracker()
    /// 最近一次应用的天气模式，供截图聊天上下文读取。
    private var currentWeatherMode: WeatherService.WeatherMode = .sunny
    /// 回调线程只做 60fps 上限的轻量节流，真正的 20fps/8fps 检测节流统一由
    /// HandTrackingManager 队列内单调时钟负责，避免两套 20fps 时钟拍频串联丢帧。
    nonisolated(unsafe) private var lastHandDispatch: TimeInterval = 0
    /// 连续没检出手的帧数：累计几帧才收起圆盘，避免单帧漏检导致闪烁。
    private var consecutiveNoHand = 0
    private let noHandGraceFrames = 2
    /// 直接触摸状态机：分区判定、3D 接触光点与视线跟随，onFeedback 在主线程驱动角色反应。
    private lazy var directTouch: DirectTouchController = DirectTouchController { [weak self] event, gaze in
        Task { @MainActor in self?.handleDirectTouch(event, gazeYawOffset: gaze) }
    }
    /// 3D 菜单刚唤出时的捏合冷却：唤出菜单那一下捏合（以及随后残留的捏合帧）
    /// 不允许立刻选中/收起按钮，避免菜单弹出瞬间误触，提升手势识别准确度。
    private var gestureMenuPinchCooldownUntil: CFTimeInterval = 0
    /// 手离开后自动收起 3D 菜单，避免下次抬手做普通手势时仍被菜单状态机截获。
    private var menuAutoHideTask: Task<Void, Never>?
    /// isGesturePlacement 的非隔离镜像，供 ARSession 回调线程读取（避免跨 actor 读）。
    nonisolated(unsafe) private var gestureEnabledPlain = false
    /// 直接触摸是否需要跑手部检测（isDirectTouchEnabled && character.isPlaced）。
    nonisolated(unsafe) private var directTouchActivePlain = false
    /// 任一需要手部检测的模式开启时的镜像，供 ARSession 回调线程用。
    nonisolated(unsafe) private var handActivePlain = false
    /// ARView 屏幕尺寸镜像，供回调线程做指尖坐标映射，避免跨 actor 读 view。
    nonisolated(unsafe) private var handViewSize: CGSize = .zero
    /// 设备朝向镜像。UIDevice.current 是 MainActor 隔离的，回调线程不能直接读，
    /// 所以在主线程缓存后给 Vision 用；横竖屏切换时由通知刷新。
    nonisolated(unsafe) private var handOrientationPlain: CGImagePropertyOrientation = .right
    /// UI 界面朝向镜像：ARFrame.displayTransform(for:) 需要它，同样在主线程缓存。
    nonisolated(unsafe) private var handUIOrientationPlain: UIInterfaceOrientation = .portrait
    private var orientationObserver: NSObjectProtocol?
    private var arView: ARView?
    private var coaching: ARCoachingOverlayView?
    private var lastDebugUpdate: CFTimeInterval = 0
    /// 相机帧回调本身是 60fps，每帧都派发一个 Task 到主线程很耗电。
    /// 角色朝向和诊断 30fps 足够，省一半主线程调度。
    nonisolated(unsafe) private var lastFrameDispatch: TimeInterval = 0
    /// 锚点（网格/平面）更新同频 60fps，10Hz 足够遮挡与平面显示，再省一笔主线程调度。
    nonisolated(unsafe) private var lastAnchorDispatch: TimeInterval = 0
    private var worldRoot: Entity?
    private var activeReference: ARReferenceImage?
    private var placedImageAnchors: Set<UUID> = []
    /// 最近一次点击的定位链路快照，供真机诊断面板核对偏移。
    private struct PlacementProbe {
        var screen: CGPoint = .zero
        var rayOrigin: SIMD3<Float> = .zero
        var rayDirection: SIMD3<Float> = .zero
        var planeHit: SIMD3<Float>?
        var projectedHit: CGPoint?
        var routeHit: SIMD3<Float>?
        var projectedRoute: CGPoint?
        var character: SIMD3<Float>?
        var beachCenter: SIMD3<Float>?
        var beachOnPlane = false
        var planeCount = 0
        var surface = ""
    }
    private var probe = PlacementProbe()

    /// 手指拖拽旋转角色的状态。只在起点命中角色时接管手势。
    private var isRotatingCharacter = false
    private var lastPanX: CGFloat = 0
    /// 双指拖动平移角色的状态。
    private var isMovingCharacter = false
    private var lastMovePoint: CGPoint = .zero
    /// 画路线时临时禁用这两个 pan，保证点按一定能生成路点。
    private weak var rotatePan: UIPanGestureRecognizer?
    private weak var movePanGesture: UIPanGestureRecognizer?
    /// GitHub Actions 截图测试模式：用 nonAR 场景 + 固定相机，绕开真机摄像头。
    private let screenshotTestMode = ProcessInfo.processInfo.arguments.contains("--screenshot-test")

    /// 不再自动放置：启动后直接点屏幕，点哪里角色站哪里。
    var autoPlacement: Bool = false
    private var didAutoPlace = false
    private var autoPlaceTask: Task<Void, Never>?

    /// 拍照生成回来的 USDZ。有它就用它，没有就用包里自带的小月。
    private(set) var customModelURL: URL?
    /// 上一次放置用的世界变换：换模型时原地替换，不用用户重新点。
    private var lastPlacement: simd_float4x4?

    // MARK: - 建视图

    func makeARView() -> ARView {
        if let arView { return arView }

        let view = ARView(
            frame: .zero,
            cameraMode: screenshotTestMode ? .nonAR : .ar,
            automaticallyConfigureSession: false
        )
        if !screenshotTestMode {
            view.session.delegate = self
            // 主线程读一次朝向，之后横竖屏变化由通知刷新，回调线程只读缓存值。
            Task { @MainActor [weak self] in self?.refreshHandOrientation() }
            orientationObserver = NotificationCenter.default.addObserver(
                forName: UIDevice.orientationDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshHandOrientation() }
            }
        }
        // 语言切换后重画 3D 手势菜单按钮纹理，让 AR 场景内文案立刻跟随。
        NotificationCenter.default.addObserver(
            forName: .l10nLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.gestureMenu.refreshLabels(in: self.arView)
            }
        }
        // ARView 自带的交互手势会和我们自己写的旋转/平移 recognizer 抢同一批触摸，
        // 真机上表现为"拖了没反应"；这里先清掉所有默认 recognizer，再挂我们自己的。
        for recognizer in view.gestureRecognizers ?? [] {
            view.removeGestureRecognizer(recognizer)
        }
        // 环境光是均匀漫射，MMD 的赛璐璐贴图自带平涂明暗，在纯环境光下会糊成一张纸。
        // 略提曝光，再叠加定向主光/补光，让鼻梁、裙摆、发丝吃到真实的明暗梯度。
        view.environment.lighting.intensityExponent = 1.2
        view.renderOptions.insert(.disableMotionBlur)
        if screenshotTestMode {
            view.backgroundColor = UIColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1)
        }
        arView = view
        // 注册 Siri / AI 指令总线：App Intents 与 Foundation Models 都经此驱动角色。
        ARCommandBus.shared.register { [weak self] command, source in
            self?.runStageCommand(command, source: source)
        }
        // Siri 对话通道：听写原句与角色回应都要在 AR 里出现气泡。
        ARCommandBus.shared.registerConversation { [weak self] utterance, reply, source in
            self?.showDialogue(utterance: utterance, reply: reply, source: source)
        }

        let root = Entity()
        root.name = "stage.root"
        let stageAnchor = AnchorEntity(world: .zero)
        stageAnchor.name = "stage.anchor"
        stageAnchor.addChild(root)
        view.scene.addAnchor(stageAnchor)
        worldRoot = root

        // 定向主光：从上方偏左斜射，制造能看出体积的明暗面。
        let key = DirectionalLight()
        key.name = "stage.keylight"
        key.light.color = UIColor(white: 1.0, alpha: 1.0)
        key.light.intensity = 1800
        key.orientation = simd_quatf(angle: -.pi / 3.2, axis: [1, 0, 0])
            * simd_quatf(angle: .pi / 5, axis: [0, 1, 0])
        root.addChild(key)
        stageKeyLight = key

        // 弱冷补光：从另一侧补亮暗面，避免一侧死黑；强度低于主光以保留立体感。
        let fill = DirectionalLight()
        fill.name = "stage.filllight"
        fill.light.color = UIColor(red: 0.82, green: 0.88, blue: 1.0, alpha: 1.0)
        fill.light.intensity = 700
        fill.orientation = simd_quatf(angle: -.pi / 4, axis: [1, 0, 0])
            * simd_quatf(angle: -.pi / 2.6, axis: [0, 1, 0])
        root.addChild(fill)
        stageFillLight = fill

        if screenshotTestMode {
            addScreenshotTestCamera(to: view)
        } else {
            attachCoaching(to: view)
        }
        attachGestures(to: view)
        setupCharacterCallbacks()

        if screenshotTestMode {
            // 等实体加载完再进预览；UI 测试靠 HUD 文案判断 ready。
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                self?.enterScreenshotTestPreview()
            }
        } else {
            runSession()
        }

        return view
    }

    deinit {
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
        bubbleTask?.cancel()
        Task { @MainActor in ARCommandBus.shared.unregister() }
    }

    /// 截图测试：固定相机 + 固定角色，不依赖 ARKit 平面检测。
    private func addScreenshotTestCamera(to view: ARView) {
        let camera = PerspectiveCamera()
        camera.name = "preview.camera"
        camera.position = SIMD3<Float>(0, 0.22, 0.85)
        camera.orientation = simd_quatf(angle: -0.11, axis: [1, 0, 0])
        let anchor = AnchorEntity(world: .zero)
        anchor.name = "preview.cameraAnchor"
        anchor.addChild(camera)
        view.scene.addAnchor(anchor)
        previewCamera = camera
    }

    /// UI 测试入口：放好角色并暴露稳定的状态文案。
    func enterScreenshotTestPreview() {
        guard let arView else { return }
        character.place(into: arView, worldTransform: matrix_identity_float4x4, assetURL: nil)
        phase = .placed
        hint = "预览模式 · 单指转 / 双指移"
        viewDebug = "截图测试"
    }

    /// 截图测试诊断文本：直接读角色的 pivot 状态，HUD 会显示出来。
    /// 附带省电模式稳定标记，避免舞蹈收尾等异步回调覆盖 viewDebug 时丢失该状态。
    var interactionDebug: String {
        "\(character.interactionDebug) lowPower=\(isLowPowerMode ? "on" : "off")"
    }

    /// UI 测试用旋转： degrees 为正时角色转到侧面。
    func previewRotate(by degrees: Float) {
        character.previewRotate(by: degrees)
        viewDebug = "截图测试 · \(character.interactionDebug)"
    }

    /// 截图测试用：把角色直接转到绝对角度。
    func previewSetYaw(_ degrees: Float) {
        character.debugSetYaw(degrees)
        viewDebug = "截图测试 · \(character.interactionDebug)"
    }

    /// UI 测试用平移：把角色往右前方挪一段。
    func previewMove() {
        character.previewMove(right: 0.09, forward: 0.03)
        lastPlacement = character.worldTransform
        viewDebug = "截图测试 · \(character.interactionDebug)"
    }

    /// HUD「定位诊断」按钮：只切换面板，不改变任何 AR 行为。
    func togglePlacementDiagnostics() {
        showsPlacementDiagnostics.toggle()
    }

    /// 把定位链路快照格式化成一段可复制的中文文本。
    /// 真机上如果"绿点不在手指位置"，对照 tap 与 projectedRoute 的像素差即可定位是射线还是投影问题。
    private func refreshPlacementDiagnostics() {
        func vec(_ v: SIMD3<Float>) -> String {
            String(format: "(%.3f, %.3f, %.3f)", v.x, v.y, v.z)
        }
        func pt(_ p: CGPoint) -> String {
            String(format: "(%.0f, %.0f)", p.x, p.y)
        }
        var lines: [String] = []
        lines.append("点屏 \(pt(probe.screen)) · 平面 \(probe.planeCount) · \(probe.surface)")
        lines.append("射线 o\(vec(probe.rayOrigin))")
        lines.append("射线 d\(vec(probe.rayDirection))")
        if let hit = probe.planeHit {
            lines.append("平面命中 \(vec(hit))")
            lines.append("回投屏幕 \(probe.projectedHit.map(pt) ?? "无")")
        }
        if let route = probe.routeHit {
            lines.append("路点 \(vec(route))")
            lines.append("路点回投 \(probe.projectedRoute.map(pt) ?? "无")")
        }
        if let character = probe.character {
            lines.append("角色 \(vec(character))")
        }
        if let beach = probe.beachCenter {
            lines.append("海滩 \(vec(beach)) · 平面内 \(probe.beachOnPlane ? "是" : "否")")
        }
        placementDiagnostics = lines.joined(separator: "\n")
    }

    /// UI 测试用：直接给一条往返路线并开走，绕开真机的点屏幕投影。
    /// UI 测试用：非 AR 模式下没有真实平面，直接给一个选点结果验证确认面板。
    func previewTargetPicking() {
        isDrawingRoute = false
        isScanningToPlace = false
        isPickingTarget = true
        planeScan.showsPlanes = false
        planeScan.showsReticle = true
        let target = character.worldPosition ?? SIMD3<Float>(0, 0, 0)
        pickedTarget = target
        if let worldRoot {
            planeScan.updateReticle(to: target, valid: true, in: worldRoot)
        }
        hint = "位置已确认 · 选「放到这里」或「加入路线」"
        viewDebug = "截图测试 · 选点定位"
    }

    /// 当前相机世界变换：真机取 ARView 相机，截图测试用固定机位，
    /// 供「看向我 / 左移右移 / 前后」按镜头方向换算，不写死世界轴。
    private var stageCameraTransform: simd_float4x4 {
        if screenshotTestMode {
            // 运镜期间按虚拟相机的真实机位换算「看向我 / 前后左右」，避免仍按静态机位算。
            if cinema.isPlaying, let previewCamera {
                return previewCamera.transform.matrix
            }
            var m = matrix_identity_float4x4
            m.columns.3 = SIMD4<Float>(0, 0.22, 0.85, 1)
            return m
        }
        return arView?.session.currentFrame?.camera.transform
            ?? arView?.cameraTransform.matrix
            ?? matrix_identity_float4x4
    }

    /// 执行 Siri / AI / 语音下达的指令，复用现有 2D 菜单与手势的同一套动作。
    /// 每条指令都是真实可执行的，未放置角色时只做场景级动作（手势/扫描/省电/重置/拍照）。
    func runStageCommand(_ command: ARStageCommand, source: String) {
        let camera = stageCameraTransform
        switch command {
        // 舞蹈 / 走动
        case .dance:
            if character.isPlaced, !character.isDancing {
                if isPatrolling { isPatrolling = false }
                character.playDance()
                speak("看好了。只跳这一次。")
            }
        case .stopDance:
            if character.isDancing {
                character.stopDance()
                speak("……跳够了。")
            }
        case .walk:
            if character.isPlaced, !isPatrolling { isPatrolling = true }
        case .stopWalk:
            isPatrolling = false
        case .routeWalk:
            startRouteWalk()
        case .clearRoute:
            clearRoute()
        // 转向
        case .rotateLeft:
            character.rotate(by: -.pi / 6)
        case .rotateRight:
            character.rotate(by: .pi / 6)
        case .turnAround:
            character.spinOnce()
        case .lookAtMe:
            character.lookAt(cameraTransform: camera)
        // 相机相对位移
        case .moveLeft:
            character.moveCameraRelative(right: -0.05, cameraTransform: camera)
            lastPlacement = character.worldTransform
        case .moveRight:
            character.moveCameraRelative(right: 0.05, cameraTransform: camera)
            lastPlacement = character.worldTransform
        case .moveForward:
            character.moveCameraRelative(forward: 0.05, cameraTransform: camera)
            lastPlacement = character.worldTransform
        case .moveBack:
            character.moveCameraRelative(forward: -0.05, cameraTransform: camera)
            lastPlacement = character.worldTransform
        // 尺寸 / 情绪互动
        case .bigger:
            character.scale(by: 1.2)
        case .smaller:
            character.scale(by: 1 / 1.2)
        case .greet:
            poke()
        // 场景 / 系统
        case .beachLie:
            lieOnBeach()
        case .photo:
            gestureSheetRequest = "photo"
        case .powerSave:
            toggleLowPowerMode()
        case .reset:
            resetScene()
        case .gesture:
            isGesturePlacement.toggle()
        case .scanPlace:
            isScanningToPlace.toggle()
        case .cinematic:
            if !isCinematicMode { playCinematicSequence() }
            speak("看好了，镜头慢慢推过去。")
        case .stopCinematic:
            if isCinematicMode {
                isCinematicMode = false
                stopCinematicSequence()
                speak("不拍了。")
            }
        // Apple Health 融合：所有台词只表达主观状态与提醒，不播报医学判断。
        case .healthSummary:
            speak(L10n.tr(healthState.statusKey))
        case .restReminder:
            character.lookAt(cameraTransform: camera)
            character.playReaction()
            speak(L10n.tr("health.event.stand"))
        case .celebrateWorkout:
            character.spinOnce()
            showHealthAura(.energy)
            speak(L10n.tr("health.event.workout"))
        case .calmDown:
            character.playIdle()
            showHealthAura(.breathing)
            speak(L10n.tr("health.event.calm"))
        }
        let text = "\(source)指令「\(command.rawValue)」"
        hint = text
        viewDebug = "截图测试 · \(text) · scale=\(String(format: "%.2f", character.currentUserScale))"
    }

    /// UI 测试用：模拟语音/AI 输入一句话，走完整解析与分发链路。
    func previewVoiceCommand(_ text: String) {
        Task { @MainActor in
            await ARAICommandService.handle(text, allowsFoundationModels: false)
            // AI 口令框和 Siri 共用同一套嘴边气泡，用户能看到角色对口令的回应。
            showDialogue(
                utterance: text,
                reply: ARConversationService.reply(for: text, source: "AI", snapshot: healthSnapshot),
                source: "AI"
            )
        }
    }

    /// Siri / AI 对话：在角色嘴边出气泡，并让角色做说话口型。
    func showDialogue(utterance: String, reply: String, source: String) {
        dialogueUtterance = utterance
        dialogueReply = reply
        // 保留命令原文，AI 口令测试与 Siri 指令测试可共用同一条调试断言。
        let commandText = ARCommandBus.parseKeywords(utterance).map { " 指令「\($0.rawValue)」" } ?? ""
        viewDebug = "截图测试 · \(source)对话「\(utterance)」→「\(reply)」\(commandText)"
        // Siri 固定短语启动但没有传句子时，弹出 AI 口令框让用户把话说完整。
        if utterance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            gestureSheetRequest = "ai"
        }

        character.speak(duration: 5.0)
        guard let arView else { return }
        let camera = screenshotTestMode
            ? SIMD3<Float>(0, 0.22, 0.85)
            : (arView.session.currentFrame?.camera.transform.translation
               ?? SIMD3<Float>(0, 0.22, 0.85))
        let mouth = character.mouthWorldPosition ?? SIMD3<Float>(
            0, YinYueProfile.realWorldHeight * 0.82, 0
        )
        speechBubble.show(user: utterance, reply: reply, mouth: mouth, camera: camera, in: arView)

        bubbleTask?.cancel()
        bubbleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.speechBubble.hide()
        }
    }

    /// UI 测试用：模拟 Siri 听写一句话，验证「口令执行 + 嘴边气泡」整条链路。
    func previewSiriConversation(_ text: String) {
        let reply = ARConversationService.reply(for: text, source: "Siri")
        if let command = ARCommandBus.parseKeywords(text) {
            runStageCommand(command, source: "Siri")
        }
        ARCommandBus.shared.dispatchConversation(text, reply: reply, source: "Siri")
    }

    /// 麦克风按钮：开始/停止语音操控角色。识别结果走 iPhone 端侧 AI。
    func toggleVoiceControl() {
        if voiceInput.isListening {
            voiceInput.stop()
            isVoiceListening = false
            voiceStatus = voiceInput.status
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await self.voiceInput.start { [weak self] spoken in
                Task { @MainActor in
                    self?.runVoiceAICommand(spoken)
                }
            }
            self.isVoiceListening = started
            self.voiceStatus = self.voiceInput.status
        }
    }

    /// 语音识别最终文本 → Foundation Models（iPhone AI）解析 → 角色动作 + 嘴边气泡。
    private func runVoiceAICommand(_ text: String) {
        isVoiceListening = false
        voiceTranscript = text
        Task { @MainActor [weak self] in
            guard let self else { return }
            let (_, source) = await ARAICommandService.handle(text)
            let reply = ARConversationService.reply(for: text, source: source)
            self.voiceStatus = statusText("voice.executed", text)
            self.showDialogue(utterance: text, reply: reply, source: "语音·\(source)")
        }
    }

    /// UI 测试用：跳过麦克风，直接把一句“识别出的话”送进同一条 AI 链路。
    func previewVoiceInput(_ text: String) {
        voiceTranscript = text
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 模拟器首次加载端侧模型太慢，预览走确定性关键词路径。
            let (_, source) = await ARAICommandService.handle(text, allowsFoundationModels: false)
            let reply = ARConversationService.reply(for: text, source: source)
            self.voiceStatus = statusText("voice.executed", text)
            self.showDialogue(utterance: text, reply: reply, source: "语音·\(source)")
        }
    }

    /// UI 测试用：逐条跑通全部语音/AI 指令，验证每条都有关键词与回应、无遗漏分支。
    /// 同时核对 3D 手势菜单浏览页能覆盖这些互动动作。
    func previewCommandCoverage() {
        let commands = ARStageCommand.allCases
        var missingKeywords = 0
        var missingReply = 0
        for cmd in commands {
            if cmd.keywords.isEmpty { missingKeywords += 1 }
            let reply = ARConversationService.reply(for: cmd.rawValue, source: "自检")
            if reply.isEmpty || reply == "……" { missingReply += 1 }
        }
        let browserActions = Set(ARGestureMenu.browserPages.flatMap { $0 })
        let requiredMenu: Set<ARGestureMenu.Action> = [
            .greet, .turnAround, .lookAtMe, .stopDance, .bigger, .smaller,
            .routeWalk, .clearRoute, .powerSave, .photo, .pickUp, .actions,
        ]
        let menuOK = requiredMenu.isSubset(of: browserActions)
        let ok = commands.count >= 22 && missingKeywords == 0 && missingReply == 0 && menuOK
        viewDebug = ok
            ? "截图测试 · 指令覆盖自检通过（\(commands.count) 条指令，菜单含互动/缩放/停舞）"
            : "截图测试 · 指令覆盖自检失败 count=\(commands.count) kw=\(missingKeywords) reply=\(missingReply) menu=\(menuOK)"
    }

    /// UI 测试用：核对简体中文/英文/日文/韩文四套本地化资源齐全、键对齐、无空值，
    /// 且多语言关键词与对话回应都能命中，防止国际化退化。
    func previewLocalizationCheck() {
        let langs = ["zh-Hans", "en", "ja", "ko"]
        var tables: [String: [String: String]] = [:]
        var missing = 0
        var empty = 0
        for lang in langs {
            let path = Bundle.main.path(forResource: "Localizable", ofType: "strings", inDirectory: "\(lang).lproj")
            let dict = path.flatMap { NSDictionary(contentsOfFile: $0) as? [String: String] } ?? [:]
            tables[lang] = dict
            missing += dict.isEmpty ? 1 : 0
            empty += dict.values.filter { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        }
        let base = Set(tables["zh-Hans"]?.keys ?? [String: String]().keys)
        let keyAligned = langs.allSatisfy { Set(tables[$0]?.keys ?? [String: String]().keys) == base }
        let count = base.count
        // 多语言关键词兜底：同一动作的四种说法都应解析到同一条指令。
        let kwOK = ARCommandBus.parseKeywords("dance") == .dance
            && ARCommandBus.parseKeywords("ダンス") == .dance
            && ARCommandBus.parseKeywords("춤춰") == .dance
            && ARCommandBus.parseKeywords("stop dance") == .stopDance
            && ARCommandBus.parseKeywords("こちらを見る") == .lookAtMe
            && ARCommandBus.parseKeywords("나를 봐") == .lookAtMe
        let ok = count >= 200 && missing == 0 && empty == 0 && keyAligned && kwOK
        viewDebug = ok
            ? "截图测试 · 国际化自检通过（\(count) 键 × 4 语言，键对齐/无空值/多语言口令）"
            : "截图测试 · 国际化自检失败 count=\(count) missing=\(missing) empty=\(empty) align=\(keyAligned) kw=\(kwOK)"
    }

    /// UI 测试用：逐条真正执行全部 22 条指令，核对每条都产生了可观测的角色/场景效果，
    /// 再还原自检前的现场。与 previewCommandCoverage（关键词/回应/菜单静态核对）互补，
    /// 专门防止「有关键词有回应、但动作分支是空壳或气泡不显示」这类退化。
    func previewCommandActionCoverage() {
        guard character.isPlaced, let arView else {
            viewDebug = "截图测试 · 指令动作自检跳过（角色未放置）"
            return
        }
        // 保存现场，自检结束恢复，避免影响后续截图或真实使用。
        let baseScale = character.currentUserScale
        let baseYawDeg = character.currentYaw * 180 / .pi
        let basePos = character.worldPosition
        let baseTransform = character.worldTransform
        let baseLowPower = ARStageConfiguration.lowPowerEnabled
        let baseGesture = isGesturePlacement
        let baseScan = isScanningToPlace

        // 归零到干净起点。
        bubbleTask?.cancel()
        speechBubble.hide()
        character.playIdle()
        isPatrolling = false
        clearRoute()
        isGesturePlacement = false
        isScanningToPlace = false
        gestureSheetRequest = ""

        var passed = 0
        var failed: [String] = []
        func check(_ cmd: ARStageCommand, _ ok: Bool) {
            if ok { passed += 1 } else { failed.append(cmd.rawValue) }
        }
        func run(_ cmd: ARStageCommand) { runStageCommand(cmd, source: "自检") }

        // 1. 跳舞 + 可见嘴边气泡（历史缺口：speak 只写已不显示的 spokenLine）
        run(.dance)
        check(.dance, character.isDancing && speechBubble.isShown)
        // 2. 停舞 + 可见气泡
        run(.stopDance)
        check(.stopDance, !character.isDancing && speechBubble.isShown)
        // 3. 打招呼 = 挥手 + 可见气泡
        run(.greet)
        check(.greet, character.isWaving && speechBubble.isShown)
        character.playIdle()
        // 4. 走动 / 停止走动
        run(.walk)
        check(.walk, isPatrolling)
        run(.stopWalk)
        check(.stopWalk, !isPatrolling)
        // 5. 左转 / 右转
        let yaw0 = character.currentYaw
        run(.rotateLeft)
        let yaw1 = character.currentYaw
        check(.rotateLeft, abs(yaw1 - yaw0) > 0.1)
        run(.rotateRight)
        check(.rotateRight, abs(character.currentYaw - yaw1) > 0.1)
        // 6. 看向我：先转开，再核对朝向相机；并校验 applyYaw 在世界偏航角下的换算
        //    对「放置后」与「看向我」都成立（锚点不带旋转，pivot 直接等于世界朝向）。
        character.rotate(by: .pi)
        let yawAway = character.currentYaw
        run(.lookAtMe)
        let pos = character.worldPosition ?? .zero
        let cam = stageCameraTransform.translation
        let expected = atan2(cam.x - pos.x, cam.z - pos.z)
        let testCamYaw: Float = 0.4
        let offsetAnchorYaw = YinYueProfile.modelFacingOffset
        let pivotYaw = CharacterController.lookAtPivotYaw(
            cameraYaw: testCamYaw, anchorYaw: offsetAnchorYaw)
        let worldFacing = offsetAnchorYaw + pivotYaw
        check(.lookAtMe, offsetAnchorYaw == 0
            && abs(character.currentYaw - expected) < 0.05
            && abs(character.currentYaw - yawAway) > 0.1
            && abs(worldFacing - testCamYaw) < 0.001)
        // 7. 相机相对四向位移
        for cmd in [ARStageCommand.moveLeft, .moveRight, .moveForward, .moveBack] {
            let before = character.worldPosition ?? .zero
            run(cmd)
            let after = character.worldPosition ?? .zero
            check(cmd, simd_length(after - before) > 0.001)
        }
        // 8. 变大 / 变小
        let scale0 = character.currentUserScale
        run(.bigger)
        let scale1 = character.currentUserScale
        check(.bigger, scale1 > scale0)
        run(.smaller)
        check(.smaller, character.currentUserScale < scale1)
        // 9. 转一圈
        run(.turnAround)
        check(.turnAround, character.isSpinning)
        // 10. 拍照弹层
        run(.photo)
        check(.photo, gestureSheetRequest == "photo")
        // 11. 省电模式
        let power0 = ARStageConfiguration.lowPowerEnabled
        run(.powerSave)
        check(.powerSave, ARStageConfiguration.lowPowerEnabled != power0)
        // 12. 手势 / 扫描开关
        let gesture0 = isGesturePlacement
        run(.gesture)
        check(.gesture, isGesturePlacement != gesture0)
        let scan0 = isScanningToPlace
        run(.scanPlace)
        check(.scanPlace, isScanningToPlace != scan0)
        // 13. 沿路线走 / 清路线
        if let start = character.worldPosition {
            character.setRoute([start, start + SIMD3<Float>(0.06, 0, 0)])
        }
        run(.routeWalk)
        check(.routeWalk, character.hasRoute && isPatrolling)
        run(.clearRoute)
        check(.clearRoute, !character.hasRoute && !isPatrolling)
        // 14. 沙滩椅躺下：展开海滩并开始走向椅子（到位回调再播躺平帧段）。
        run(.beachLie)
        check(.beachLie, weatherScene.isBuilt && character.isWalking)
        hideWeatherScene()
        // 15. 运镜开关
        run(.cinematic)
        check(.cinematic, isCinematicMode)
        run(.stopCinematic)
        check(.stopCinematic, !isCinematicMode)
        // 16. Apple Health 融合指令：气泡 + 挥手/转圈/静息动作，确保四个分支均有真实可见效果。
        run(.healthSummary)
        check(.healthSummary, speechBubble.isShown)
        run(.restReminder)
        check(.restReminder, character.isWaving && speechBubble.isShown)
        run(.celebrateWorkout)
        check(.celebrateWorkout, character.isSpinning && speechBubble.isShown)
        run(.calmDown)
        check(.calmDown, speechBubble.isShown)
        // 17. 重置（最后执行，随后恢复现场）
        run(.reset)
        check(.reset, !character.isPlaced)

        // 恢复现场。
        ARStageConfiguration.lowPowerEnabled = baseLowPower
        isLowPowerMode = baseLowPower
        isGesturePlacement = baseGesture
        isScanningToPlace = baseScan
        gestureSheetRequest = ""
        if !character.isPlaced {
            if screenshotTestMode {
                enterScreenshotTestPreview()
            } else {
                character.place(into: arView,
                                worldTransform: baseTransform ?? matrix_identity_float4x4,
                                assetURL: nil)
                phase = .placed
            }
        }
        character.playIdle()
        isPatrolling = false
        character.scale(by: baseScale / max(character.currentUserScale, 0.001))
        character.debugSetYaw(baseYawDeg)
        if let basePos, let now = character.worldPosition {
            character.move(by: basePos - now)
        }
        bubbleTask?.cancel()
        speechBubble.hide()
        spokenLine = nil
        hint = "指令动作自检完成"

        let total = ARStageCommand.allCases.count
        let ok = failed.isEmpty && passed == total
        viewDebug = ok
            ? "截图测试 · 指令动作自检通过（\(passed)/\(total) 条指令均真实驱动角色/场景，含可见气泡）"
            : "截图测试 · 指令动作自检失败 \(passed)/\(total) 缺=\(failed.joined(separator: ","))"
    }

    /// UI 测试用：验证商业互动能力（看向我 / 变大变小 / 转一圈 / 停舞 / 打招呼）真实驱动角色。
    func previewCommercialInteractions() {
        guard character.isPlaced else {
            viewDebug = "截图测试 · 互动自检跳过（角色未放置）"
            return
        }
        let camera = stageCameraTransform
        character.lookAt(cameraTransform: camera)
        let before = character.currentUserScale
        character.scale(by: 1.2)
        let bigger = character.currentUserScale > before
        character.scale(by: 1 / 1.2)
        let restored = abs(character.currentUserScale - before) < 0.01
        character.spinOnce()
        poke()
        let waved = character.isWaving
        let bubble = speechBubble.isShown
        let ok = bigger && restored && waved && bubble
        viewDebug = ok
            ? "截图测试 · 互动自检通过（看向我/变大变小/转一圈/打招呼挥手+气泡）"
            : "截图测试 · 互动自检失败 big=\(bigger) restore=\(restored) wave=\(waved) bubble=\(bubble)"
    }

    /// UI 测试用：验证「跳完舞保持站立」——段尾判定 + 收尾后停在站立姿势（不再循环）。
    func previewDanceFinishStanding() {
        let beforeEnd = CharacterController.danceReachedEnd(573.0 / 30.0 - 0.5)
        let atEnd = CharacterController.danceReachedEnd(573.0 / 30.0)
        let logicOK = !beforeEnd && atEnd
        if character.isDancing {
            character.finishDanceStanding()
        }
        let standing = !character.isDancing
        viewDebug = logicOK && standing
            ? "截图测试 · 舞蹈收尾站立自检通过（跳完一遍停在站姿）"
            : "截图测试 · 舞蹈收尾站立自检失败 logic=\(logicOK) standing=\(standing)"
    }

    /// UI 测试用：非 AR 模式没有摄像头画面跑 Vision，直接模拟"指尖落点 + 3D 悬浮菜单"。
    /// 只显示指尖小圆盘，不再显示旧的大平面圆盘。
    func previewGesturePlacement(hand: String = "右手", confidence: Float = 0.92) {
        guard let worldRoot else { return }
        handViewSize = UIScreen.main.bounds.size
        isGesturePlacement = true
        // 模拟一块桌面，只供 hitTest 用；平面圆盘保持隐藏。
        planeScan.removeAll()
        planeScan.showsPlanes = false
        planeScan.showsReticle = true
        planeScan.addSimulatedPlane(in: worldRoot,
                                     center: SIMD3<Float>(0, 0, -0.03),
                                     size: SIMD2<Float>(0.28, 0.22))
        let target = SIMD3<Float>(0.04, 0, -0.04)
        planeScan.updateReticle(to: target, valid: true, in: worldRoot)
        pickedTarget = target
        gestureCandidate = target
        gestureHandName = hand
        gestureStatus = statusText("gesture.status.aim", hand, "\(Int(confidence * 100))%")
        hint = L10n.tr("gesture.status.hintPlace")
        viewDebug = "截图测试 · 手势放置 · 平面圆盘隐藏"
    }

    /// UI 测试用：模拟手离开画面，圆盘定格、3D 菜单仍可用。
    func previewGestureNoHand() {
        guard isGesturePlacement else { return }
        gestureHoverAction = nil
        gestureMenu.setHighlighted(nil)
        gestureStatus = L10n.tr("gesture.status.handLeft")
    }

    /// UI 测试用：模拟指尖悬停在 3D 菜单某个按钮上（highlights 高亮）。
    func previewGestureHover(_ raw: String) {
        guard isGesturePlacement, let action = ARGestureMenu.Action(rawValue: raw) else { return }
        // 菜单平时隐藏，悬停测试前先模拟「捏合唤出」。
        if !gestureMenu.isVisible { showGestureMenu(hand: gestureHandName) }
        gestureHoverAction = action
        gestureMenu.setHighlighted(action)
        gestureStatus = statusText("gesture.status.hover", L10n.tr("hand.right"), action.localizedLabel)
        viewDebug = "截图测试 · 手势悬停 \(action.rawValue)"
    }

    /// UI 测试用：走真实 ARView 投影路径验证按钮命中。
    /// 取当前菜单第一个按钮中心、故意偏移几像素，仍应命中同一个按钮。
    func previewGestureMenuHitTest() {
        guard isGesturePlacement else { return }
        if !gestureMenu.isVisible { showGestureMenu(hand: gestureHandName) }
        guard let arView,
              let first = gestureMenu.buttonCenters(in: arView).first else { return }
        let point = CGPoint(x: first.point.x + 3, y: first.point.y + 2)
        let hovered = gestureMenu.hoverAction(at: point, in: arView)
        gestureHoverAction = hovered
        gestureMenu.setHighlighted(hovered)
        let ok = hovered == first.action
        gestureStatus = ok
            ? statusText("gesture.status.hover", gestureHandName, first.action.localizedLabel)
            : L10n.tr("gesture.status.hitMiss")
        viewDebug = ok
            ? "截图测试 · 菜单命中测试通过（\(first.action.rawValue)）"
            : "截图测试 · 菜单命中测试失败"
    }

    /// UI 测试用：模拟在 AR 里捏一下空气唤出/收起 3D 菜单。
    func previewGestureMenuToggle() {
        guard isGesturePlacement else { return }
        if gestureMenu.isVisible {
            hideGestureMenu(reason: statusText("gesture.status.menuClose", gestureHandName))
            viewDebug = "截图测试 · \(gestureHandName)收起 3D 菜单"
        } else {
            showGestureMenu(hand: gestureHandName)
        }
    }

    /// UI 测试用：模拟在 3D 菜单上捏合选中某按钮。
    /// 不传 hand 时沿用当前锁定的手，保证「左手指向→捏合确认」的断言能核对到左手。
    func previewGestureMenuPinch(_ raw: String, hand: String? = nil) {
        guard isGesturePlacement, let action = ARGestureMenu.Action(rawValue: raw) else { return }
        // 真机上只有菜单唤出后才会捏到按钮，预览先补上这一步。
        if !gestureMenu.isVisible { showGestureMenu(hand: hand ?? gestureHandName) }
        if let hand { gestureHandName = hand }
        // 各动作自己写入更具体的截图调试文本（放置/跳舞/走动/完成旋转移动），
        // 这里不要覆盖，否则真机链路与测试断言看到的都会是泛化的「捏合 xxx」。
        performGestureMenu(action: action)
    }

    /// UI 测试用：模拟在 3D 菜单「确认放置」上捏合，把定格落点放成人物。
    func previewGesturePinch(hand: String = "右手") {
        guard let target = gestureCandidate else { return }
        confirmGesturePlacement(atWorld: target, hand: hand)
        isGesturePlacement = false
    }

    /// UI 测试用：模拟指尖触碰角色，弹出「旋转/移动/跳舞/走动/取消」动作菜单。
    func previewGestureTouchCharacter(hand: String = "右手") {
        guard isGesturePlacement, character.isPlaced else { return }
        gestureHandName = hand
        gestureInteraction = .characterMenu
        lastGesturePoint = nil
        gestureMenu.setActions(ARGestureMenu.characterActions, in: arView)
        planeScan.hideReticle()
        gestureCandidate = nil
        gestureStatus = statusText("gesture.status.touchChar", hand)
        viewDebug = "截图测试 · \(hand)触碰人物 · 动作菜单"
    }

    /// UI 测试用：模拟指尖横移/拖动驱动角色旋转或移动（先选「旋转」/「移动」进入模式）。
    func previewGestureTransformCharacter(dx: CGFloat = 60, dy: CGFloat = 0, hand: String = "右手") {
        guard isGesturePlacement else { return }
        gestureHandName = hand
        let start = CGPoint(x: 200, y: 400)
        lastGesturePoint = start
        applyGestureTransform(at: CGPoint(x: start.x + dx, y: start.y + dy), hand: hand)
        lastGesturePoint = nil
        viewDebug = "截图测试 · \(hand)手势\(gestureInteraction == .rotating ? "旋转" : "移动")人物"
    }

    /// UI 测试用：完整走一遍「触碰人物 → 捏合旋转 → 指尖横移 → 捏合完成」。
    func previewGestureRotateByHand(hand: String = "右手") {
        guard isGesturePlacement else { return }
        previewGestureTouchCharacter(hand: hand)
        startGestureRotate()
        previewGestureTransformCharacter(dx: 80, hand: hand)
        finishGestureTransform(hand: hand)
    }

    /// UI 测试用：完整走一遍「触碰人物 → 捏合移动 → 指尖拖动 → 捏合完成」。
    func previewGestureMoveByHand(hand: String = "右手") {
        guard isGesturePlacement else { return }
        previewGestureTouchCharacter(hand: hand)
        startGestureMove()
        previewGestureTransformCharacter(dx: 40, dy: -20, hand: hand)
        finishGestureTransform(hand: hand)
    }

    /// UI 测试用：模拟「捏合人物拿起 → 指尖搬到新落点」，人物保持悬停待放下。
    func previewGesturePickUpAndCarry(hand: String = "右手") {
        guard isGesturePlacement, character.isPlaced, let origin = character.worldPosition else { return }
        gestureHandName = hand
        startGestureCarry(hand: hand)
        let target = SIMD3<Float>(origin.x + 0.06, origin.y, origin.z + 0.04)
        carryTarget = target
        smoothedReticle = target
        gestureCandidate = target
        if let current = character.worldPosition {
            character.nudge(by: SIMD3<Float>(target.x - current.x,
                                             target.y + carryLift - current.y,
                                             target.z - current.z))
        }
        if let worldRoot {
            planeScan.updateReticle(to: target, valid: true, in: worldRoot)
        }
        gestureStatus = statusText("gesture.status.carrying", hand, "92%")
        viewDebug = "截图测试 · \(hand)搬运人物"
    }

    /// UI 测试用：模拟再捏合一次放下人物。
    func previewGestureDrop(hand: String = "右手") {
        guard isGesturePlacement, gestureInteraction == .carrying else { return }
        finishGestureCarry(hand: hand)
    }

    /// UI 测试用：驱动手势核心算法（掌宽归一化/平滑/防连发/手锁定）自检。
    /// 真机 Vision 无法在模拟器里跑，这里用可注入的纯逻辑覆盖最容易出问题的分支。
    func previewGestureSelfCheck() {
        let res = CGSize(width: 1920, height: 1440)
        let ori: CGImagePropertyOrientation = .right

        // 1. 掌宽归一化：远近两种尺度、同一捏合姿态应得到一致比例。
        let near = HandTrackingManager.pinchRatio(
            indexTip: CGPoint(x: 0.50, y: 0.50),
            thumbTip: CGPoint(x: 0.46, y: 0.46),
            indexMCP: CGPoint(x: 0.50, y: 0.35),
            littleMCP: CGPoint(x: 0.20, y: 0.35),
            imageResolution: res, orientation: ori)
        let far = HandTrackingManager.pinchRatio(
            indexTip: CGPoint(x: 0.50, y: 0.50),
            thumbTip: CGPoint(x: 0.48, y: 0.48),
            indexMCP: CGPoint(x: 0.50, y: 0.425),
            littleMCP: CGPoint(x: 0.35, y: 0.425),
            imageResolution: res, orientation: ori)
        let pinchScales = abs(near - far) < 0.03

        // 2. 指尖平滑：单帧大位移应被平滑，而不是直接跳到新位置。
        let tSmooth = HandTrackingManager()
        _ = tSmooth.smoothedTip(for: CGPoint(x: 100, y: 100), hand: "右手")
        let sm = tSmooth.smoothedTip(for: CGPoint(x: 200, y: 100), hand: "右手")
        let smoothing = sm.x > 100 && sm.x < 200

        // 3. 捏合迟滞 + 单帧误触抑制：连续 2 帧才触发，触发后持续捏合不再连发。
        let tPinch = HandTrackingManager()
        let pinchSample = HandTrackingManager.HandSample(
            fingertip: .zero, confidence: 0.9, handName: "右手", pinchRatio: 0.10)
        let openSample = HandTrackingManager.HandSample(
            fingertip: .zero, confidence: 0.9, handName: "右手", pinchRatio: 0.9)
        var fired = 0
        for _ in 0..<6 { if tPinch.isPinch(pinchSample) { fired += 1 } }
        let hysteresis = fired == 1
        let tGlitch = HandTrackingManager()
        let g1 = tGlitch.isPinch(pinchSample)
        let g2 = tGlitch.isPinch(openSample)
        let g3 = tGlitch.isPinch(pinchSample)
        let glitchOK = !g1 && !g2 && !g3

        // 4. 手选择：同手优先不跳手；锁定手离开后立即切换，圆盘不冻结。
        let tHand = HandTrackingManager()
        let right = HandTrackingManager.HandSample(
            fingertip: .zero, confidence: 0.90, handName: "右手", pinchRatio: 0.8)
        let left = HandTrackingManager.HandSample(
            fingertip: .zero, confidence: 0.95, handName: "左手", pinchRatio: 0.8)
        _ = tHand.selectHand(from: [right])
        let hold = tHand.selectHand(from: [right, left])
        let switchNow = tHand.selectHand(from: [left])
        let handFollow = hold?.handName == "右手" && switchNow?.handName == "左手"

        // 5. 坐标映射：竖屏 .right 的中心应映射到原始画面中心，
        //    旋正画面顶部应映射到原始 sensor 左缘（displayTransform 前的逆旋转）。
        let rawCenter = HandTrackingManager.rawImageNormalized(
            from: CGPoint(x: 0.5, y: 0.5), orientation: .right)
        let rawTop = HandTrackingManager.rawImageNormalized(
            from: CGPoint(x: 0.5, y: 1.0), orientation: .right)
        let mappingOK = abs(rawCenter.x - 0.5) < 0.001 && abs(rawCenter.y - 0.5) < 0.001
            && abs(rawTop.x - 0.0) < 0.001 && abs(rawTop.y - 0.5) < 0.001
        // 用 identity display + 390x844 屏幕验证 screenPoint 落在正确像素。
        let sp = HandTrackingManager.screenPoint(
            from: CGPoint(x: 0.5, y: 0.5),
            display: .identity, viewSize: CGSize(width: 390, height: 844), orientation: .right)
        let screenOK = abs(sp.x - 195) < 0.5 && abs(sp.y - 422) < 0.5

        // 6. 指尖外推：沿 MCP→指尖方向轻微前移，补偿 Vision 落点偏后。
        let ext = HandTrackingManager.extrapolatedTip(
            indexTip: CGPoint(x: 0.6, y: 0.6), indexMCP: CGPoint(x: 0.5, y: 0.5))
        let extrapolateOK = ext.x > 0.6 && ext.y > 0.6 && ext.x < 0.63

        // 7. α-β 轨迹预测：连续快速移动时圆盘应紧跟指尖，不能像纯 EMA 那样落后一拍。
        let tTrack = HandTrackingManager()
        let baseTime = CACurrentMediaTime()
        var tracked = CGPoint(x: 100, y: 100)
        for i in 0...4 {
            tracked = tTrack.smoothedTip(
                for: CGPoint(x: 100 + CGFloat(i) * 40, y: 100),
                hand: "右手",
                now: baseTime + CFTimeInterval(i) * 0.067)
        }
        let trackingOK = tracked.x > 235 && tracked.x < 265

        // 8. 屏幕空间外推：只沿指尖方向前移几像素，且不会因手大而冲过头。
        let screenExt = HandTrackingManager.extrapolatedScreenTip(
            indexTip: CGPoint(x: 200, y: 300), indexMCP: CGPoint(x: 180, y: 260))
        let screenExtOK = screenExt.x > 200 && screenExt.y > 300
            && screenExt.x < 209 && screenExt.y < 309
            && hypot(screenExt.x - 200, screenExt.y - 300) <= 8.01

        // 9. 菜单命中：重叠判定区取最近中心；当前高亮有迟滞；远离菜单不误高亮。
        let boxes: [ARGestureMenu.HitBox] = [
            .init(action: .place, center: CGPoint(x: 180, y: 200), size: CGSize(width: 80, height: 60)),
            .init(action: .route, center: CGPoint(x: 180, y: 240), size: CGSize(width: 80, height: 60)),
            .init(action: .cancel, center: CGPoint(x: 180, y: 280), size: CGSize(width: 80, height: 60)),
        ]
        let hitRoute = ARGestureMenu.resolveHover(
            at: CGPoint(x: 180, y: 238), boxes: boxes, previous: nil)
        let hitStable = ARGestureMenu.resolveHover(
            at: CGPoint(x: 180, y: 222), boxes: boxes, previous: .place)
        let hitMiss = ARGestureMenu.resolveHover(
            at: CGPoint(x: 20, y: 700), boxes: boxes, previous: nil)
        let menuHitOK = hitRoute == .route && hitStable == .place && hitMiss == nil

        // 10. 双手切换：锁定手跳远、另一只手贴着上次指尖时立即换手。
        let tSwitch = HandTrackingManager()
        let nearRight = HandTrackingManager.HandSample(
            fingertip: CGPoint(x: 150, y: 300), confidence: 0.90,
            handName: "右手", pinchRatio: 0.8)
        let nearLeft = HandTrackingManager.HandSample(
            fingertip: CGPoint(x: 152, y: 302), confidence: 0.88,
            handName: "左手", pinchRatio: 0.8)
        _ = tSwitch.selectHand(from: [nearRight, nearLeft],
                               lastTip: CGPoint(x: 150, y: 300))
        let farRight = HandTrackingManager.HandSample(
            fingertip: CGPoint(x: 320, y: 100), confidence: 0.92,
            handName: "右手", pinchRatio: 0.8)
        let handSwitchOK = tSwitch.selectHand(
            from: [farRight, nearLeft], lastTip: CGPoint(x: 152, y: 302))?.handName == "左手"

        // 11. 捏合锁光标：拇指靠拢带偏指尖时，捏合帧不应把光标甩到相邻按钮。
        let tPinchLock = HandTrackingManager()
        _ = tPinchLock.smoothedTip(for: CGPoint(x: 200, y: 300), hand: "右手")
        let lockedTip = tPinchLock.smoothedTip(
            for: CGPoint(x: 260, y: 300), hand: "右手",
            now: CACurrentMediaTime() + 0.067, pinchActive: true)
        let pinchLockOK = lockedTip.x > 200 && lockedTip.x < 215

        // 12. 悬停停留确认：单帧扫过不选中，连续停够 2 帧才确认，换按钮立即重计。
        let s1 = ARGestureMenu.settle(raw: .place, dwellAction: nil, dwellFrames: 0)
        let s2 = ARGestureMenu.settle(raw: .route, dwellAction: s1.action, dwellFrames: s1.frames)
        let s3 = ARGestureMenu.settle(raw: .route, dwellAction: s2.action, dwellFrames: s2.frames)
        let s4 = ARGestureMenu.settle(raw: .cancel, dwellAction: s3.action, dwellFrames: s3.frames)
        let s5 = ARGestureMenu.settle(raw: .cancel, dwellAction: s4.action, dwellFrames: s4.frames)
        let dwellOK = s1.frames == 1 && s2.frames == 1 && s3.frames == 2
            && s4.frames == 1 && s5.frames == 2

        // 13. 置信度加权：低置信度观测不应把光标大幅拽走。
        let tTrust = HandTrackingManager()
        _ = tTrust.smoothedTip(for: CGPoint(x: 200, y: 300), hand: "右手", confidence: 0.95)
        let highTrust = tTrust.smoothedTip(for: CGPoint(x: 260, y: 300), hand: "右手",
                                           now: CACurrentMediaTime() + 0.067, confidence: 0.95)
        let tLow = HandTrackingManager()
        _ = tLow.smoothedTip(for: CGPoint(x: 200, y: 300), hand: "右手", confidence: 0.95)
        let lowTrust = tLow.smoothedTip(for: CGPoint(x: 260, y: 300), hand: "右手",
                                        now: CACurrentMediaTime() + 0.067, confidence: 0.30)
        let trustOK = (highTrust.x - 200) > (lowTrust.x - 200) + 15

        // 14. 圆盘自适应平滑：慢移压抖（但不粘滞）、快移跟手。
        let slowBlend = Self.reticleBlendFactor(step: 0.002)
        let fastBlend = Self.reticleBlendFactor(step: 0.06)
        let reticleOK = slowBlend >= 0.67 && slowBlend <= 0.72 && fastBlend >= 0.94

        // 15. 自适应检测降频：有手时 20fps 跟手，长时间无手降到 8fps 省电。
        let activeInterval = HandTrackingManager.adaptiveInterval(consecutiveEmpty: 0)
        let idleInterval = HandTrackingManager.adaptiveInterval(consecutiveEmpty: 10)
        let adaptiveOK = activeInterval <= 0.055 && idleInterval >= 0.11 && idleInterval > activeInterval

        // 16. 3D 菜单上移避让指尖工作区：按钮只在屏幕上方，中央/下方指向落点不误命中。
        let topBoxes: [ARGestureMenu.HitBox] = [
            .init(action: .place, center: CGPoint(x: 190, y: 90), size: CGSize(width: 90, height: 40)),
            .init(action: .cancel, center: CGPoint(x: 190, y: 140), size: CGSize(width: 90, height: 40)),
        ]
        let menuAvoidOK = ARGestureMenu.resolveHover(
            at: CGPoint(x: 190, y: 360), boxes: topBoxes, previous: nil) == nil
            && ARGestureMenu.resolveHover(
                at: CGPoint(x: 190, y: 141), boxes: topBoxes, previous: nil) == .cancel

        // 17. 省电采集格式：即使 30fps 档里有 4K/2560×1920，也不选超像素上限的档，
        //     避免采集/追踪/Vision 像素吞吐反超默认 60fps 导致 AR 发烫。
        let formatCandidates = [
            (fps: 60, width: 1920, height: 1440),
            (fps: 30, width: 3840, height: 2880),
            (fps: 30, width: 2560, height: 1920),
            (fps: 30, width: 1920, height: 1440),
            (fps: 30, width: 1280, height: 960),
        ]
        let picked = ARStageConfiguration.selectLowPowerFormat(formatCandidates)
        let powerFormatOK = picked?.fps == 30
            && picked?.width == 1920 && picked?.height == 1440

        // 18. 小指关节被遮挡时用食指长度反推掌宽：远近手捏合比例仍一致。
        let fallbackNear = HandTrackingManager.pinchRatio(
            indexTip: CGPoint(x: 0.50, y: 0.50), thumbTip: CGPoint(x: 0.46, y: 0.46),
            indexMCP: CGPoint(x: 0.50, y: 0.35), littleMCP: nil,
            imageResolution: res, orientation: ori)
        let fallbackFar = HandTrackingManager.pinchRatio(
            indexTip: CGPoint(x: 0.50, y: 0.50), thumbTip: CGPoint(x: 0.48, y: 0.48),
            indexMCP: CGPoint(x: 0.50, y: 0.425), littleMCP: nil,
            imageResolution: res, orientation: ori)
        let palmFallbackOK = abs(fallbackNear - fallbackFar) < 0.04

        // 19. 旋屏瞬间错映射保护：画面外 15% 以外的坐标直接丢弃，不甩飞圆盘。
        let testView = CGSize(width: 390, height: 844)
        let boundsOK = HandTrackingManager.isWithinViewBounds(CGPoint(x: 100, y: 200), viewSize: testView)
            && !HandTrackingManager.isWithinViewBounds(CGPoint(x: -120, y: 200), viewSize: testView)

        // 20. 捏合锁光标只持续 0.12s：防误触之后立刻恢复搬运跟手，不永久粘滞。
        let tCarry = HandTrackingManager()
        _ = tCarry.isPinch(openSample)
        _ = tCarry.isPinch(pinchSample)
        _ = tCarry.isPinch(pinchSample)
        let lockImmediately = tCarry.isPinchLockActive
        Thread.sleep(forTimeInterval: 0.14)
        let carryFollowOK = lockImmediately && !tCarry.isPinchLockActive

        let ok = pinchScales && smoothing && hysteresis && glitchOK && handFollow
            && mappingOK && screenOK && extrapolateOK && trackingOK
            && screenExtOK && menuHitOK && handSwitchOK && pinchLockOK && dwellOK
            && trustOK && reticleOK && adaptiveOK && menuAvoidOK && powerFormatOK
            && palmFallbackOK && boundsOK && carryFollowOK
        viewDebug = ok
            ? "截图测试 · 手势自检通过（掌宽归一化/遮挡掌宽兜底/平滑/轨迹预测/防连发/单帧误触抑制/手跟随/坐标映射/越界保护/指尖外推/菜单命中/菜单避让指尖/双手切换/捏合锁光标/短锁跟手/停留确认/置信度加权/圆盘自适应/自适应降频/省电采集格式）"
            : "截图测试 · 手势自检失败 scale=\(pinchScales) palmFallback=\(palmFallbackOK) smooth=\(smoothing) track=\(trackingOK) hyst=\(hysteresis) glitch=\(glitchOK) follow=\(handFollow) map=\(mappingOK) bounds=\(boundsOK) screen=\(screenOK) ext=\(extrapolateOK) screenExt=\(screenExtOK) menu=\(menuHitOK) avoid=\(menuAvoidOK) switch=\(handSwitchOK) lock=\(pinchLockOK) carryFollow=\(carryFollowOK) dwell=\(dwellOK) trust=\(trustOK) reticle=\(reticleOK) adaptive=\(adaptiveOK) powerFormat=\(powerFormatOK)"
    }

    /// UI 测试用：给一条带高度变化的折线路线并开走，验证 3D 跟随（含 Y 方向）。
    func previewRouteWalk() {
        let origin = character.worldTransform?.translation ?? SIMD3<Float>(0, 0, 0)
        // 高度差 6 cm：UI 测试只采样 3 个点，3 cm 时采样点可能都落在同一段、
        // 高度差不到 5 mm 触发误报；6 cm 仍能代表桌面微缩场景的跨层路线。
        let pts = [
            origin,
            origin + SIMD3<Float>(0.10, 0.06, 0),
            origin + SIMD3<Float>(0.10, 0.06, 0.08),
            origin + SIMD3<Float>(0, 0, 0.08),
        ]
        character.setRoute(pts)
        beginRouteWalk()
        viewDebug = "截图测试 · 路线 \(character.routeCount) 点"
    }

    /// UI 测试用：直接用固定输入驱动 3D 路线跟随算法，验证不同高度路点真的会爬升/下降。
    /// 不依赖 CADisplayLink 的真实帧间隔，能保证确定性，覆盖之前"忽略 Y"的回归。
    func previewRouteSelfCheck() {
        let route = [
            SIMD3<Float>(0, 0, 0),
            SIMD3<Float>(0.05, 0.05, 0),     // 爬升 5 cm
            SIMD3<Float>(0.05, 0.05, 0.05),  // 平移
            SIMD3<Float>(0, 0, 0.05),        // 回到 0 高度
        ]
        let a = CharacterController.advanceRouteStep(
            from: route[0], route: route, index: 0, step: 0.02)
        let b = CharacterController.advanceRouteStep(
            from: a.position, route: route, index: a.index, step: 0.02)
        let climbed = a.position.y > 0.001 && b.position.y > a.position.y
        let moved = simd_length(a.position - route[0]) > 0.01
        // 前进方向 = 指向下一路点；模型正面 +Z 要沿该方向，世界偏航角应等于 atan2(facing.x, facing.z)。
        // 锚点不带旋转（modelFacingOffset=0），pivot 直接写这个角，人物就面朝行进方向而非倒着走。
        let travel = a.facing
        let forwardMatch = simd_dot(SIMD3<Float>(travel.x, 0, travel.z),
                                    SIMD3<Float>(0.05, 0, 0)) > 0
        let travelYaw = atan2(travel.x, travel.z)
        let pivotYaw = CharacterController.lookAtPivotYaw(
            cameraYaw: travelYaw, anchorYaw: YinYueProfile.modelFacingOffset)
        let facingForward = abs(pivotYaw - travelYaw) < 0.001
        let ok = climbed && moved && forwardMatch && facingForward
        viewDebug = ok
            ? "截图测试 · 3D路线自检通过（含高度变化 + 面朝行进方向）"
            : "截图测试 · 3D路线自检失败 climb=\(climbed) move=\(moved) forward=\(forwardMatch) face=\(facingForward)"
    }

    private func attachCoaching(to view: ARView) {
        let overlay = ARCoachingOverlayView()
        overlay.session = view.session
        overlay.goal = .horizontalPlane
        overlay.delegate = self
        // 平时隐藏（点屏幕即可放置）；进入"扫描放置"模式时才显示引导。
        overlay.activatesAutomatically = false
        overlay.isHidden = true
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        coaching = overlay
    }

    private func attachGestures(to view: ARView) {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.numberOfTapsRequired = 1
        view.addGestureRecognizer(tap)

        let twoFingerReset = UITapGestureRecognizer(target: self, action: #selector(handleReset(_:)))
        twoFingerReset.numberOfTapsRequired = 2
        twoFingerReset.numberOfTouchesRequired = 2
        view.addGestureRecognizer(twoFingerReset)
        tap.require(toFail: twoFingerReset)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        rotatePan = pan

        let movePan = UIPanGestureRecognizer(target: self, action: #selector(handleMove(_:)))
        movePan.minimumNumberOfTouches = 2
        movePan.maximumNumberOfTouches = 2
        view.addGestureRecognizer(movePan)
        movePanGesture = movePan

        // 单指横滑旋转，双指拖动平移；点按仍然触发说话，三者互不抢手势。
        tap.require(toFail: pan)
        tap.require(toFail: movePan)
    }

    private func setupCharacterCallbacks() {
        character.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .loading:
                self.hint = "正在加载角色"
            case .ready(let usedPlaceholder):
                self.isUsingPlaceholder = usedPlaceholder
                self.phase = .placed
                // 先放海滩再放人物时，海滩此前停在原点/旧平面高度；角色一落地就
                // 把大沙滩重新对齐到脚下，避免沙面从腰腿处截断角色、无法站在沙上。
                if self.weatherScene.isBuilt {
                    self.alignWeatherSceneToCharacter()
                    let center = self.weatherSceneCenter()
                    if let feet = self.character.worldPosition {
                        let dy = abs(center.y - feet.y)
                        let dxz = simd_length(SIMD2<Float>(center.x - feet.x,
                                                           center.z - feet.z))
                        self.viewDebug = String(format: "beachΔy=%.4f beachΔxz=%.4f", dy, dxz)
                    }
                }
                self.hint = usedPlaceholder
                    ? "灰模占位：放入 yinyue.usdz 后自动替换"
                    : "点她说话 · 单指转 · 双指移 · 更多操作在菜单"
            case .failed(let message):
                self.hint = "角色加载失败：\(message)"
            case .idle:
                self.phase = .readyToPlace
                self.hint = "点屏幕放置"
            }
        }
        character.onDanceFinished = { [weak self] in
            guard let self else { return }
            self.hint = "跳完了 · 保持站立"
            // 不要在这里写 viewDebug：舞蹈是异步收尾的，会覆盖 UI 测试刚设置的
            // 截图调试文本（如 3D 菜单翻页/手势自检），造成偶发竞态失败。
            // 舞蹈收尾站立由 previewDanceFinishStanding() 主动同步断言。
        }
    }

    // MARK: - 会话

    private func runSession(restoring map: ARWorldMap? = nil) {
        // 截图测试用 nonAR 会话，不启动 ARKit 世界追踪（模拟器也不支持）。
        guard let arView, !screenshotTestMode else { return }
        let config = map.map { ARStageConfiguration.make(restoring: $0) }
            ?? ARStageConfiguration.make(tracking: activeReference)
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        placedImageAnchors.removeAll()
        occlusion.removeAll()
    }

    func pause() {
        pausedForBackground = false
        arView?.session.pause()
        weatherScene.stopDisplayLink()
        cinema.stop()
        isCinematicMode = false
        occlusion.removeAll()
        character.remove()
    }

    /// 是否因切后台暂停过；避免首次 .active 就无条件重启会话。
    private var pausedForBackground = false

    /// 进入后台：只暂停 AR 会话与动画驱动，保留角色与场景，
    /// 回到前台可原地恢复，不必重新扫描放置。
    func pauseForBackground() {
        guard !pausedForBackground else { return }
        pausedForBackground = true
        arView?.session.pause()
        weatherScene.stopDisplayLink()
        cinema.pauseDisplayLink()
        character.pauseAnimations()
    }

    /// 回到前台：只有确实因后台暂停过才恢复，角色仍在原位。
    func resumeFromBackground() {
        guard pausedForBackground, let arView else { return }
        pausedForBackground = false
        runSession()
        if character.isPlaced {
            weatherScene.startDisplayLinkIfBuilt()
        }
        cinema.resumeDisplayLinkIfPlaying()
        character.resumeAnimations()
        // 回前台刷新一次健康快照（仅已开启同步时执行，不弹权限页、不进后台交付）。
        Task { @MainActor [weak self] in await self?.refreshHealthData() }
    }

    /// 省电模式开关：关掉每帧人物分割、LiDAR 网格重建与自动对焦，
    /// 需要改动 ARSession 配置，所以重启会话；角色已在场时按原变换原地保留。
    func toggleLowPowerMode() {
        ARStageConfiguration.lowPowerEnabled.toggle()
        let on = ARStageConfiguration.lowPowerEnabled
        isLowPowerMode = on
        // 截图测试是无相机的 nonAR 会话，不重启 ARSession，只切状态供测试核对。
        if !screenshotTestMode {
            let saved = lastPlacement
            let wasPlaced = character.isPlaced
            let custom = customModelURL
            runSession()
            if wasPlaced, let saved, let arView {
                character.place(into: arView, worldTransform: saved, assetURL: custom)
                phase = .placed
            }
        }
        hint = on ? "省电模式已开 · 关闭遮挡神经网络更省电" : "高画质遮挡已开 · 人物/物体遮挡更真实"
        viewDebug = "截图测试 · \(on ? "省电模式开" : "高画质遮挡开")"
    }

    /// 手势识别后端切换：Vision ↔ MediaPipe Hand Landmarker（默认 Vision）。
    /// MediaPipe 模型缺失或初始化失败时自动回退 Vision，并给出提示。
    func setHandBackend(_ backend: HandDetectionBackend) {
        handBackend = backend
        // 立即回显目标后端，避免 MediaPipe 首次加载模型期间界面/测试无反馈；
        // 若后台初始化失败，下面的 completion 会回退到 Vision 并改写调试文本。
        viewDebug = "截图测试 · hand=\(backend.rawValue)"
        hint = backend == .mediaPipe ? "正在准备 MediaPipe Hand Landmarker…" : "已切换 Vision 手势"
        handTracker.setBackend(backend) { [weak self] ok, errorText in
            guard let self, self.handBackend == backend else { return }
            // 只有用户仍停留在目标后端时才回写状态/调试文本，
            // 避免 MediaPipe 慢初始化回调覆盖之后的切换或截图聊天结果。
            self.isMediaPipeReady = (backend == .mediaPipe) && ok
            if backend == .mediaPipe && !ok {
                self.handBackend = .vision
                self.hint = "MediaPipe 模型未就绪，已回退 Vision 手势"
            } else {
                self.hint = backend == .mediaPipe
                    ? "已切换 MediaPipe Hand Landmarker 手势"
                    : "已切换 Vision 手势"
            }
            let reason = errorText.map { " err=\($0.prefix(80))" } ?? ""
            self.viewDebug = "截图测试 · hand=\(self.handBackend.rawValue) ready=\(self.isMediaPipeReady)\(reason)"
        }
    }

    func toggleHandBackend() {
        setHandBackend(handBackend == .vision ? .mediaPipe : .vision)
    }

    /// 截图聊天：截下当前 AR 画面 → 多模态分析 → Vidu S3 数字人播报/对话。
    /// 未配置 Vidu 代理时用本地场景理解 + 系统 TTS 兜底，保证离线也能跑通。
    func startScreenshotChat(question: String? = nil) {
        if screenshotChatState == .analyzing || screenshotChatState == .chatting {
            stopScreenshotChat()
            return
        }
        screenshotChatState = .analyzing
        Task { @MainActor [weak self] in
            guard let self else { return }
            let image = await self.captureCurrentARImage()
            let context = ScreenshotChatContext(
                characterPlaced: self.character.isPlaced,
                beachVisible: self.isWeatherSceneVisible,
                beachLying: self.isBeachLying,
                weatherMode: self.currentWeatherMode.rawValue,
                gestureEnabled: self.isGesturePlacement,
                handBackend: self.handBackend.rawValue,
                hint: self.hint,
                locale: L10n.resolved,
                question: question
            )
            let result = await ScreenshotChatService.shared.analyze(
                image: image, context: context, question: question
            )
            self.screenshotChatObservation = result.observation
            self.screenshotChatReply = result.reply
            self.screenshotChatState = .chatting

            let vidu = ViduS3AvatarService.shared
            var channel = result.source
            if vidu.isConfigured {
                do {
                    let persona = "你是 AR 小岛里的公主角色，结合用户拍下的画面自然、温柔地回应，回答不超过两句。"
                    _ = try await vidu.startSession(persona: persona)
                    try await vidu.sendText(
                        "用户拍下了此刻的 AR 画面：\(result.observation)\n请这样回应：\(result.reply)",
                        kind: .textMsg
                    )
                    channel = "Vidu S3 · \(result.source)"
                } catch {
                    // 会话失败时降级为本地播报，不让截图聊天中断。
                    vidu.speakLocally(result.reply)
                    channel = "\(result.source) · 本地播报"
                }
            } else {
                vidu.speakLocally(result.reply)
            }
            self.screenshotChatState = .done(channel)
            self.showDialogue(
                utterance: question ?? "拍下此刻的小岛",
                reply: result.reply,
                source: "截图聊天"
            )
            self.hint = "截图聊天：\(result.reply)"
            self.viewDebug = "截图测试 · chat=\(channel) | \(result.reply)"
        }
    }

    func stopScreenshotChat() {
        ViduS3AvatarService.shared.hangup()
        screenshotChatState = .idle
        hint = "已结束截图聊天"
        viewDebug = "截图测试 · chat=idle"
    }

    private func captureCurrentARImage() async -> UIImage {
        let placeholder = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 640)).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 640))
        }
        // 截图测试模式没有 ARKit 会话，ARView.snapshot 回调可能永不触发，直接用占位图。
        guard !screenshotTestMode, let arView else { return placeholder }
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            let finish: (UIImage) -> Void = { image in
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                lock.unlock()
                continuation.resume(returning: image)
            }
            arView.snapshot(saveToHDR: false) { image in
                finish(image ?? placeholder)
            }
            // 真机极端情况下快照回调丢失时兜底，不让截图聊天卡在 analyzing。
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                finish(placeholder)
            }
        }
    }

    func resetScene() {
        bubbleTask?.cancel()
        voiceInput.stop()
        isVoiceListening = false
        speechBubble.hide()
        healthAura.hide()
        directTouch.reset()
        character.clearTouchPose()
        directTouchStatus = ""
        dialogueUtterance = ""
        dialogueReply = ""
        autoPlaceTask?.cancel()
        autoPlaceTask = nil
        didAutoPlace = false
        spokenLine = nil
        isPatrolling = false
        clearRoute()
        hideWeatherScene()
        isCinematicMode = false
        stopCinematicSequence()
        isScanningToPlace = false
        planeScan.removeAll()
        detectedPlaneCount = 0
        character.remove()
        occlusion.removeAll()
        runSession()
        surfaceText = ""
        phase = .scanning
        hint = "点屏幕放置小月"
        directTouchActivePlain = false
        handActivePlain = gestureEnabledPlain
    }

    // MARK: - 图片追踪

    /// 拿一张图当锚点。用户指着打印出来的立绘、海报、甚至屏幕上的一张图，
    /// 角色就站在那张图上——不需要找平面，也不怕桌面太空旷。
    func startImageTracking(with image: UIImage, physicalWidth: CGFloat) {
        guard ImageTrackingManager.isSupported else {
            hint = "这台设备不支持图片追踪"
            return
        }
        guard let reference = ImageTrackingManager.referenceImage(from: image, physicalWidth: physicalWidth) else {
            hint = "这张图太小或太糊，换一张清晰的（边长 200pt 以上）"
            return
        }

        activeReference = reference
        isImageTracking = true
        character.remove()
        occlusion.removeAll()
        placedImageAnchors.removeAll()

        coaching?.goal = .tracking
        coaching?.activatesAutomatically = true

        runSession()
        phase = .scanning
        hint = "对准那张图，慢慢靠近"
        surfaceText = "图片追踪 · \(Int(physicalWidth * 100)) cm"
    }

    func stopImageTracking() {
        guard isImageTracking else { return }
        activeReference = nil
        isImageTracking = false
        placedImageAnchors.removeAll()
        character.remove()
        coaching?.goal = .horizontalPlane
        runSession()
        phase = .scanning
        hint = "对准桌面，点一下放置"
        surfaceText = ""
    }

    /// 需要在 delegate 回调里把图锚点变成一个站着的人。
    private func placeOnImage(_ anchor: ARImageAnchor) {
        guard let arView else { return }
        guard placedImageAnchors.insert(anchor.identifier).inserted else { return }

        let world = ImageTrackingManager.standTransform(
            imageTransform: anchor.transform,
            cameraPosition: arView.cameraTransform.translation,
            modelFacingOffset: YinYueProfile.modelFacingOffset
        )
        lastPlacement = world
        character.place(into: arView, worldTransform: world, assetURL: customModelURL)
        phase = .loading
        hint = "她到了，绕一圈看看"
    }

    private func realignOnImage(_ anchor: ARImageAnchor) {
        guard placedImageAnchors.contains(anchor.identifier) else { return }
        guard let arView else { return }
        let world = ImageTrackingManager.standTransform(
            imageTransform: anchor.transform,
            cameraPosition: arView.cameraTransform.translation,
            modelFacingOffset: YinYueProfile.modelFacingOffset
        )
        character.align(to: world)
    }

    // MARK: - 交互

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard let arView else { return }
        // 手势放置模式下，落点确认/取消由 AR 面板按钮负责，
        // 点画面本身不触发常规放置，避免抬手去点按钮时误放人物。
        if isGesturePlacement { return }
        let point = recognizer.location(in: arView)
        probe.screen = point
        probe.planeCount = detectedPlaneCount
        probe.character = character.worldPosition

        // 选点模式：点一下确认当前圆盘所在位置，弹出用途选择。
        if isPickingTarget {
            confirmPickedTarget(at: point, in: arView)
            return
        }

        // 画路线模式：每次点桌面加一个路点，放一个可见的小圆点，不放置角色。
        if isDrawingRoute {
            addRoutePoint(at: point, in: arView)
            return
        }

        // 扫描放置模式：用手指射线与"用户看到的青色平面"精确求交，
        // 不用 ARView.raycast 的最近平面结果，避免点到别的平面或位置偏移。
        if isScanningToPlace {
            let ray = placement.cameraRay(at: point, in: arView)
            guard let ray, let hit = planeScan.hitTest(origin: ray.origin, direction: ray.direction) else {
                probe.rayOrigin = ray?.origin ?? .zero
                probe.rayDirection = ray?.direction ?? .zero
                probe.planeHit = nil
                probe.projectedHit = nil
                probe.surface = "未命中平面"
                refreshPlacementDiagnostics()
                hint = "这里还没扫到桌面 · 缓慢移动手机出现青色网格后再点"
                return
            }
            probe.rayOrigin = ray.origin
            probe.rayDirection = ray.direction
            probe.planeHit = hit
            probe.projectedHit = arView.project(hit)
            probe.surface = "扫描命中"
            refreshPlacementDiagnostics()
            if let worldRoot { planeScan.updateReticle(to: hit, valid: true, in: worldRoot) }
            let result = placement.placement(onPlaneAt: hit, in: arView)
            placeCharacter(at: result, in: arView)
            // 放置成功后退出扫描模式，恢复常规点击放置。
            isScanningToPlace = false
            hint = "已放在识别到的桌面上 · 单指转 / 双指移"
            return
        }

        // 先判断是不是点在角色身上：命中就只做反应，不重放。
        // iOS 18 走碰撞体命中，低版本走屏幕投影距离判定。
        let hitEntity = arView.entity(at: point)
        if (hitEntity.map(isCharacterHit) ?? false)
            || character.isTapOnCharacter(at: point, in: arView) {
            poke()
            return
        }

        guard let result = placement.placement(at: point, in: arView) else {
            probe.surface = "放置失败"
            refreshPlacementDiagnostics()
            hint = isImageTracking ? "扫图模式：把镜头对准那张图" : "点屏幕上你想放的位置"
            return
        }
        probe.surface = result.surface.rawValue
        probe.planeHit = result.transform.translation
        probe.projectedHit = arView.project(result.transform.translation)
        if let ray = placement.cameraRay(at: point, in: arView) {
            probe.rayOrigin = ray.origin
            probe.rayDirection = ray.direction
        }
        refreshPlacementDiagnostics()

        placeCharacter(at: result, in: arView)
        hint = "放置中"
    }

    /// 把角色放到某个命中位置。常规点击放置与扫描放置共用，避免两套逻辑漂移。
    private func placeCharacter(at result: PlacementController.Placement, in arView: ARView) {
        let facing = PlacementController.facingCamera(
            base: result.transform,
            camera: arView.cameraTransform.matrix,
            modelOffset: YinYueProfile.modelFacingOffset
        )
        lastPlacement = facing
        // 换位置放人：旧路线/路点不再对应新站位，清掉避免残留。
        clearRoute()
        character.place(into: arView, worldTransform: facing, assetURL: customModelURL)
        surfaceText = "\(result.surface.rawValue) · \(String(format: "%.2f", result.distance)) m"
        phase = .loading
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let arView else { return }
        // 选点模式：单指移动让圆盘跟随手指，点按留给确认。
        if isPickingTarget {
            updateTargetReticle(at: recognizer.location(in: arView), in: arView)
            return
        }
        // 扫描放置模式：单指移动只更新落点圆盘，不旋转角色（此时角色还没放）。
        if isScanningToPlace {
            updateScanReticle(at: recognizer.location(in: arView), in: arView)
            return
        }
        // 画路线时单指拖动不旋转角色，避免和点路点混淆。
        guard !isDrawingRoute else { return }

        if recognizer.state == .began {
            // 桌面上只有一个角色。蒙皮网格的射线命中很不可靠，之前要求"必须按在
            // 角色身上"经常一整段拖动都没被识别。现在只要角色已放置，单指横滑
            //  anywhere 都旋转它；点按说话 / 双指复位仍由各自的 recognizer 处理。
            isRotatingCharacter = character.isPlaced
            lastPanX = recognizer.translation(in: arView).x
        }
        guard isRotatingCharacter else { return }

        let x = recognizer.translation(in: arView).x
        // 提高灵敏度并去掉旧的比例：让一次普通横滑就能转过大半圈看背面。
        character.rotate(by: Float(x - lastPanX) * 0.022)
        lastPanX = x

        switch recognizer.state {
        case .ended, .cancelled, .failed:
            isRotatingCharacter = false
            lastPanX = 0
        default:
            break
        }
    }

    /// 双指拖动：在放置平面上平移角色。之前只有旋转，用户会觉得角色钉死在桌上。
    @objc private func handleMove(_ recognizer: UIPanGestureRecognizer) {
        guard let arView else { return }
        guard !isDrawingRoute else { return }

        if recognizer.state == .began {
            isMovingCharacter = character.isPlaced
            lastMovePoint = recognizer.location(in: arView)
        }
        guard isMovingCharacter else { return }

        let point = recognizer.location(in: arView)
        let dx = point.x - lastMovePoint.x
        let dy = point.y - lastMovePoint.y
        lastMovePoint = point

        // 屏幕像素 -> 世界位移：相机的右向量是 columns.0，往前是 -columns.2 的水平投影。
        let camera = arView.cameraTransform.matrix
        var right = SIMD3<Float>(camera.columns.0.x, 0, camera.columns.0.z)
        var forward = SIMD3<Float>(-camera.columns.2.x, 0, -camera.columns.2.z)
        if simd_length(right) > 0.001 { right = simd_normalize(right) }
        if simd_length(forward) > 0.001 { forward = simd_normalize(forward) }

        // 0.24 m 高的角色大约占屏幕 1/3，1 pt 对应约 0.001 m。
        let metersPerPoint = YinYueProfile.realWorldHeight * 0.0045
        let delta = right * Float(dx) * metersPerPoint
            - forward * Float(dy) * metersPerPoint
        character.move(by: delta)
        lastPlacement = character.worldTransform

        switch recognizer.state {
        case .ended, .cancelled, .failed:
            isMovingCharacter = false
            lastMovePoint = .zero
        default:
            break
        }
    }

    // MARK: - 屏幕画路线

    /// 把屏幕点精确投影到角色脚下的桌面，追加一个路点并放一个可见的小圆点。
    /// 投影高度取角色锚点的 y，这样路点必定在角色走的那一层桌面上，
    /// 不会出现"点在这里、绿点却飘到别处、角色也走不过去"。
    private func addRoutePoint(at point: CGPoint, in arView: ARView) {
        let planeY = character.worldTransform?.translation.y ?? 0
        guard let world = placement.routePoint(at: point, in: arView, planeY: planeY) else {
            hint = "这个方向点不到桌面，往下一点再试"
            return
        }
        // 第一个路点：把角色当前站位也作为路线起点并画出连接线，
        // 这样角色起步就踩在绿色连线上，不会凭空斜穿到第一个点。
        if routePoints.isEmpty, let start = character.worldPosition,
           simd_distance(start, world) >= 0.006 {
            routePoints.append(start)
            addRouteMarker(at: start, in: arView)
        }
        let previous = routePoints.last
        // 和 CharacterController.setRoute 的清洗阈值保持一致，避免 HUD 路点数
        // 与实际生效路点数对不上，也省得点在原地冒出一堆重叠绿点。
        if let previous, simd_distance(previous, world) < 0.006 {
            hint = "这个路点太靠近上一个 · 换个位置再点"
            return
        }
        routePoints.append(world)
        routeCount = routePoints.count
        if let ray = placement.cameraRay(at: point, in: arView) {
            probe.rayOrigin = ray.origin
            probe.rayDirection = ray.direction
        }
        probe.routeHit = world
        probe.projectedRoute = arView.project(world)
        probe.surface = "画路线"
        refreshPlacementDiagnostics()
        addRouteMarker(at: world, in: arView)
        if let previous {
            addRouteSegment(from: previous, to: world, in: arView)
        }
        character.setRoute(routePoints)
        hint = routePoints.count < 2
            ? "路点 1：再点几个点连成路线"
            : "已设 \(routePoints.count) 个路点，点「沿路线走」开始"
        print("[Route] 路点 \(routePoints.count): \(world.x),\(world.y),\(world.z) screen \(point.x),\(point.y)")
    }

    /// 世界坐标处放一个绿色发光小圆点，标出用户点的路点。
    private func addRouteMarker(at world: SIMD3<Float>, in arView: ARView) {
        if routeMarkerAnchor == nil {
            let anchor = AnchorEntity(world: .zero)
            anchor.name = "route.markers"
            arView.scene.addAnchor(anchor)
            routeMarkerAnchor = anchor
        }
        let radius: Float = 0.008
        let disc = ModelEntity(
            mesh: .generateSphere(radius: radius),
            materials: [SimpleMaterial(color: UIColor(red: 0.29, green: 0.80, blue: 0.66, alpha: 1.0),
                                       isMetallic: false)]
        )
        disc.name = "route.marker"
        disc.position = world + SIMD3<Float>(0, 0.006, 0)
        routeMarkerAnchor?.addChild(disc)
    }

    /// 在两个路点之间画一条细线，让用户一眼看到自己指定的路线。
    private func addRouteSegment(from a: SIMD3<Float>, to b: SIMD3<Float>, in arView: ARView) {
        let delta = b - a
        let length = simd_length(delta)
        guard length > 0.002 else { return }
        // 画路线时锚点已确保存在，这里只负责补线。
        if routeMarkerAnchor == nil {
            let anchor = AnchorEntity(world: .zero)
            anchor.name = "route.markers"
            arView.scene.addAnchor(anchor)
            routeMarkerAnchor = anchor
        }
        let material = SimpleMaterial(
            color: UIColor(red: 0.29, green: 0.80, blue: 0.66, alpha: 0.85),
            isMetallic: false
        )
        // generateCylinder 是 iOS 18+，这里用细长方块兼容 iOS 17。
        let line = ModelEntity(
            mesh: .generateBox(width: 0.003, height: length, depth: 0.003),
            materials: [material]
        )
        line.name = "route.segment"
        line.position = (a + b) / 2 + SIMD3<Float>(0, 0.005, 0)
        // 方块默认沿 Y 轴，转到线段方向。
        line.orientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: delta / length)
        routeMarkerAnchor?.addChild(line)
    }

    /// HUD「画路线」：进入/退出画路线模式。退出时若已有 ≥2 点则自动开走。
    func toggleRouteDrawing() {
        if isDrawingRoute {
            isDrawingRoute = false
            if character.hasRoute {
                beginRouteWalk()
                hint = "沿路线行走中 · 菜单里点「画路线」可重画"
            } else {
                hint = "路点不足 2 个，路线未生效"
            }
        } else {
            clearRoute()
            isDrawingRoute = true
            hint = "点桌面添加路点（至少 2 个）"
        }
    }

    /// 清掉所有路点与可视化小圆点。
    func clearRoute() {
        isDrawingRoute = false
        isPatrolling = false
        routePoints.removeAll()
        routeCount = 0
        character.clearRoute()
        routeMarkerAnchor?.removeFromParent()
        routeMarkerAnchor = nil
    }

    /// 真正把路线交给角色层。
    /// `isPatrolling` 的 didSet 只在值变化时触发；如果用户本来就在绕圈走，
    /// 单纯再写一次 `true` 不会重新设置 isFollowingRoute，角色就继续绕圈。
    /// 所以这里显式调用 character.setPatrolling，保证每次都按新路线重算。
    private func beginRouteWalk() {
        // didSet 只在值变化时触发：已经在走路时显式重算路线，
        // 没在走路时交给 didSet 调用一次，避免同帧两次重启走步剪辑。
        if isPatrolling {
            character.setPatrolling(true)
        } else {
            isPatrolling = true
        }
    }

    /// HUD「沿路线走」：有路线就走路线，没有则提示先画。
    func startRouteWalk() {
        if !character.hasRoute {
            hint = "先用 3D 手势菜单「加入路线」捏合至少 2 个路点"
            return
        }
        isDrawingRoute = false
        beginRouteWalk()
        hint = "沿路线行走中"
    }

    /// HUD「跳舞」按钮：再点一次停止。
    func dance() {
        if character.isDancing {
            character.stopDance()
            hint = "跳完了"
        } else {
            // 跳舞前必须停掉走路：否则 walk 的锚点位移/pivot 朝向每帧还在写，
            // 会一边跳一边沿路线滑走，调试信息也一直显示 walking。
            if isPatrolling { isPatrolling = false }
            character.playDance()
            speak("看好了。只跳这一次。")
        }
    }

    /// GNM 面部动捕模型回来后：原地换人并立即播放烘焙好的 mocap 剪辑。
    func applyMocapModel(_ url: URL) {
        applyGeneratedModel(url)
        // applyGeneratedModel 异步加载实体，等 ready 后播 mocap 剪辑。
        Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<40 {
                if case .ready = self.character.state { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let ok = self.character.playMocapClip()
            self.hint = ok ? "表情动捕播放中 · 单指可转" : "动捕模型已载入"
        }
    }

    @objc private func handleReset(_ recognizer: UITapGestureRecognizer) {
        resetScene()
    }

    // MARK: - 拍照生成的角色

    /// 服务端把照片重建成 USDZ 后调这里：原地换人，保留当前站位与朝向。
    func applyGeneratedModel(_ url: URL) {
        guard let arView else { return }
        customModelURL = url
        let transform: simd_float4x4
        if let last = lastPlacement {
            transform = last
        } else {
            let camera = arView.cameraTransform.matrix
            let eye = camera.translation
            var forward = SIMD3<Float>(-camera.columns.2.x, 0, -camera.columns.2.z)
            if simd_length(forward) < 0.01 { forward = SIMD3<Float>(0, 0, -1) }
            forward = simd_normalize(forward)
            var virtual = matrix_identity_float4x4
            virtual.columns.3 = SIMD4<Float>(eye + forward * 0.5 - SIMD3<Float>(0, 0.22, 0), 1)
            transform = PlacementController.facingCamera(
                base: virtual,
                camera: camera,
                modelOffset: YinYueProfile.modelFacingOffset
            )
            lastPlacement = transform
        }
        character.place(into: arView, worldTransform: transform, assetURL: url)
        didAutoPlace = true
        phase = .loading
        hint = "新人到了 · 绕一圈看看"
    }

    // MARK: - 手势放置（食指指向 + 捏合确认）

    /// 在主线程读取设备朝向并缓存，供 ARSession 回调线程做 Vision 图像旋正与显示变换。
    @MainActor
    private func refreshHandOrientation() {
        handOrientationPlain = Self.visionOrientation()
        switch UIDevice.current.orientation {
        case .landscapeLeft: handUIOrientationPlain = .landscapeLeft
        case .landscapeRight: handUIOrientationPlain = .landscapeRight
        case .portraitUpsideDown: handUIOrientationPlain = .portraitUpsideDown
        case .portrait, .faceUp, .faceDown, .unknown: handUIOrientationPlain = .portrait
        @unknown default: handUIOrientationPlain = .portrait
        }
        if let arView, arView.bounds.width > 0, arView.bounds.height > 0 {
            handViewSize = arView.bounds.size
        }
    }

    /// 手指在 AR 里捏一下唤出菜单：复用当前情境按钮，翻页状态也保留。
    private func showGestureMenu(hand: String? = nil) {
        guard let arView else { return }
        let who = hand ?? gestureHandName
        if !gestureMenu.isShown {
            let actions: [ARGestureMenu.Action]
            if !gestureMenu.currentActions.isEmpty {
                actions = gestureMenu.currentActions
            } else {
                switch gestureInteraction {
                case .placement, .carrying: actions = ARGestureMenu.placementActions
                case .characterMenu: actions = ARGestureMenu.characterActions
                case .rotating, .moving: actions = ARGestureMenu.transformActions
                }
            }
            gestureMenu.show(in: arView, testMode: screenshotTestMode, actions: actions)
        }
        gestureMenu.setVisible(true)
        menuAutoHideTask?.cancel()
        menuAutoHideTask = nil
        // 唤出后 0.10s 内忽略捏合，避免同一次捏合连发误选按钮；
        // 配合指尖光标可见，抬手即能选，菜单响应更跟手。
        gestureMenuPinchCooldownUntil = CACurrentMediaTime() + 0.10
        gestureStatus = statusText("gesture.status.menuOpen", who)
        viewDebug = "截图测试 · \(who)唤出 3D 菜单"
    }

    /// 收起菜单但保留手势模式；圆盘继续跟随指尖，方便继续指向落点。
    private func hideGestureMenu(reason: String? = nil) {
        gestureMenu.setVisible(false)
        gestureHoverAction = nil
        menuAutoHideTask?.cancel()
        menuAutoHideTask = nil
        if let reason { gestureStatus = reason }
    }

    /// 菜单开关：开手势放置时，与触摸选点/扫描/画路线互斥；关时清掉圆盘与状态。
    private func applyGestureMode() {
        if !isGesturePlacement { restoreCarryOrigin() }
        gestureEnabledPlain = isGesturePlacement
        consecutiveNoHand = 0
        gestureHoverAction = nil
        gestureCursor.point = nil
        gestureCursor.pinching = false
        menuAutoHideTask?.cancel()
        menuAutoHideTask = nil
        if isGesturePlacement {
            // 用 ARView 真实 bounds 做指尖坐标映射（makeUIView 时 view.bounds 还是 0）。
            handViewSize = (arView?.bounds.size).map { $0.width > 0 ? $0 : UIScreen.main.bounds.size }
                ?? UIScreen.main.bounds.size
            handTracker.reset()
            isPickingTarget = false
            isScanningToPlace = false
            isDrawingRoute = false
            pickedTarget = nil
            gestureCandidate = nil
            smoothedReticle = nil
            carryOrigin = nil
            carryTarget = nil
            gestureInteraction = .placement
            lastGesturePoint = nil
            gestureStatus = L10n.tr("gesture.status.enabled")
            hint = L10n.tr("gesture.status.modeHint")
            // 手势只需要指尖小圆盘；旧的大平面圆盘不再显示，避免误以为那是落点。
            planeScan.showsPlanes = false
            planeScan.showsReticle = true
            if let arView {
                gestureMenu.show(in: arView, testMode: screenshotTestMode,
                                 actions: ARGestureMenu.placementActions)
                gestureMenu.setVisible(false)
            }
        } else {
            handTracker.reset()
            gestureStatus = ""
            gestureCandidate = nil
            smoothedReticle = nil
            gestureInteraction = .placement
            lastGesturePoint = nil
            gestureMenu.hide()
            planeScan.showsReticle = false
            planeScan.showsPlanes = isScanningToPlace
            if character.isPlaced {
                hint = "点她说话 · 单指转 · 双指移 · 更多操作在菜单"
            } else {
                hint = "点屏幕放置小月"
            }
        }
        directTouchActivePlain = isDirectTouchEnabled && character.isPlaced
        handActivePlain = gestureEnabledPlain || directTouchActivePlain
    }

    /// 直接触摸开关：关闭时立即清掉 3D 接触光点、视线偏移与状态提示。
    private func applyDirectTouchMode() {
        directTouchActivePlain = isDirectTouchEnabled && character.isPlaced
        handActivePlain = gestureEnabledPlain || directTouchActivePlain
        if !isDirectTouchEnabled {
            directTouch.reset()
            character.clearTouchPose()
            directTouchStatus = ""
        } else {
            directTouchStatus = L10n.tr("directTouch.status.ready")
        }
    }

    /// 直接触摸事件 → 角色动作、嘴边气泡、触觉反馈与状态提示。
    private func handleDirectTouch(_ event: DirectTouchController.Event, gazeYawOffset: Float) {
        guard isDirectTouchEnabled, character.isPlaced else { return }
        let style: UIImpactFeedbackGenerator.FeedbackStyle = event.gesture == .poke ? .medium : .light
        UIImpactFeedbackGenerator(style: style).impactOccurred()
        switch event.gesture {
        case .headPat:
            character.playHeadPat()
            speak(L10n.tr("directTouch.reply.pat"))
            directTouchStatus = L10n.tr("directTouch.status.pat")
            viewDebug = "截图测试 · \(event.hand)摸头 · 角色低头回应 + 3D 接触光点"
        case .poke:
            character.playPoke()
            speak(L10n.tr("directTouch.reply.poke"))
            directTouchStatus = L10n.tr("directTouch.status.poke")
            viewDebug = "截图测试 · \(event.hand)轻戳 · 角色后仰回应 + 3D 接触光点"
        case .wave:
            character.playReaction()
            speak(L10n.tr("directTouch.reply.wave"))
            directTouchStatus = L10n.tr("directTouch.status.wave")
            viewDebug = "截图测试 · \(event.hand)挥手 · 角色挥手回应"
        case .handHold:
            speak(L10n.tr("directTouch.reply.hold"))
            directTouchStatus = L10n.tr("directTouch.status.hold")
            viewDebug = "截图测试 · \(event.hand)牵手 · 视线跟随 \(Int(abs(gazeYawOffset) * 180 / .pi))°"
        case .none:
            break
        }
    }

    /// 截图测试自检：不依赖真机摄像头，验证分区判定、挥手/视线纯逻辑、
    /// 角色触摸姿态与 3D 接触光点四类表现全部接线。
    func previewDirectTouchSelfCheck() {
        guard character.isPlaced else {
            viewDebug = "截图测试 · 直接触摸自检失败：角色未放置"
            return
        }
        let z = DirectTouchController.zones(from: CGRect(x: 100, y: 100, width: 120, height: 300))
        let headOK = DirectTouchController.zone(at: CGPoint(x: 160, y: 130), in: z) == .head
        let faceOK = DirectTouchController.zone(at: CGPoint(x: 160, y: 175), in: z) == .face
        let torsoOK = DirectTouchController.zone(at: CGPoint(x: 160, y: 250), in: z) == .torso
        let handOK = DirectTouchController.zone(at: CGPoint(x: 110, y: 230), in: z) == .hand
        // 邻近区在角色包围盒外扩 22%/12%，取外扩区左侧内部一点验证；
        // 之前写死的 (60,250) 已落在 near 之外，导致自检误报。
        let nearOK = DirectTouchController.zone(
            at: CGPoint(x: z.near.minX + 10, y: z.torso.midY), in: z
        ) == .near
        let noneOK = DirectTouchController.zone(at: CGPoint(x: 5, y: 5), in: z) == .none
        let waveOK = DirectTouchController.isWave(trail: [120, 145, 118, 150, 122, 156])
        let gaze = DirectTouchController.gazeYawOffset(fingertipX: 220, centerX: 160, halfWidth: 60)
        let gazeOK = abs(gaze - 0.42) < 0.001

        character.setTouchGaze(yawOffset: 0.30, tilt: 0.04)
        let poseOK = abs(character.touchYawOffsetDebug - 0.30) < 0.01
        character.playHeadPat()
        character.playPoke()
        character.playReaction()
        character.clearTouchPose()

        var auraOK = false
        if let arView, let center = character.visualCenterWorld {
            directTouch.effect.show(in: arView, at: center, mode: .pat)
            directTouch.effect.pulse()
            let patOK = directTouch.effect.mode == .pat
            directTouch.effect.show(in: arView, at: center, mode: .poke)
            let pokeOK = directTouch.effect.mode == .poke
            directTouch.effect.show(in: arView, at: center, mode: .hold)
            let holdOK = directTouch.effect.mode == .hold
            directTouch.effect.hide()
            auraOK = patOK && pokeOK && holdOK && directTouch.effect.mode == .off
        }

        isDirectTouchEnabled = true
        directTouchStatus = L10n.tr("directTouch.status.ready")
        let allOK = headOK && faceOK && torsoOK && handOK && nearOK && noneOK
            && waveOK && gazeOK && poseOK && auraOK
        viewDebug = allOK
            ? "截图测试 · 直接触摸自检通过（摸头/轻戳/挥手/牵手/视线跟随/3D 接触光点）"
            : "截图测试 · 直接触摸自检失败 head=\(headOK) face=\(faceOK) torso=\(torsoOK) hand=\(handOK) near=\(nearOK) none=\(noneOK) wave=\(waveOK) gaze=\(gazeOK && poseOK) aura=\(auraOK)"
    }

    /// 由 ARSession 帧回调（非主线程）调用：节流后跑一次手部检测。
    /// - Parameters:
    ///   - frame: 当前帧
    ///   - viewSize: ARView 屏幕尺寸
    ///   - uiOrientation: 界面朝向，供 ARFrame.displayTransform 精确映射摄像头画面
    ///   - orientation: Vision 图像旋正朝向
    nonisolated func pollHandGesture(
        frame: ARFrame,
        viewSize: CGSize,
        uiOrientation: UIInterfaceOrientation,
        orientation: CGImagePropertyOrientation
    ) {
        // 手势放置和直接触摸都没开就直接返回，一帧 Vision 都不跑，零开销。
        guard handActivePlain else { return }
        // 回调线程只做轻量节流，Vision 检测投递到后台队列，绝不阻塞相机管线。
        // 60fps 上限投递，由 HandTrackingManager 队列内单一 20fps/8fps 时钟节流，
        // 消除两套 20fps 时钟拍频串联造成的实际 ~12fps 迟钝感。
        let now = frame.timestamp
        guard now - lastHandDispatch >= 0.016 else { return }
        lastHandDispatch = now

        // 与 ARView 渲染摄像头画面用的是同一个变换，圆盘因此贴合指尖、无系统偏移。
        let display = frame.displayTransform(for: uiOrientation, viewportSize: viewSize)
        handTracker.detectAsync(
            pixelBuffer: frame.capturedImage,
            display: display,
            viewSize: viewSize,
            orientation: orientation
        ) { [weak self] sample, pinch in
            Task { @MainActor [weak self] in
                guard let self, self.handActivePlain else { return }
                guard let sample else {
                    self.consecutiveNoHand += 1
                    // 手离开镜头：收起接触光点与视线跟随，恢复自然朝向。
                    if self.isDirectTouchEnabled {
                        self.directTouch.reset()
                        self.character.clearTouchPose()
                        let idle = L10n.tr("directTouch.status.idle")
                        if self.directTouchStatus != idle {
                            self.directTouchStatus = idle
                        }
                    }
                    guard self.isGesturePlacement else { return }
                    // 单帧漏检不收圆盘，连续几帧没手才提示，避免闪烁。
                    // 手离开时圆盘定格在最后的落点，方便抬手去捏合 3D 菜单。
                    guard self.consecutiveNoHand >= self.noHandGraceFrames else { return }
                    self.gestureHoverAction = nil
                    self.gestureCursor.point = nil
                    self.gestureCursor.pinching = false
                    self.gestureMenu.setHighlighted(nil)
                    // 手离开 1.2s 后自动收起菜单，避免抬手做普通手势时还被菜单吞掉。
                    if self.gestureMenu.isVisible, self.menuAutoHideTask == nil {
                        self.menuAutoHideTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            guard let self, self.consecutiveNoHand >= self.noHandGraceFrames,
                                  self.gestureMenu.isVisible else { return }
                            self.hideGestureMenu()
                            self.menuAutoHideTask = nil
                        }
                    }
                    let text = L10n.tr(self.gestureInteraction == .carrying
                                       ? "gesture.status.handLeftCarry"
                                       : "gesture.status.handLeft")
                    if self.gestureStatus != text { self.gestureStatus = text }
                    return
                }
                self.consecutiveNoHand = 0
                self.menuAutoHideTask?.cancel()
                self.menuAutoHideTask = nil
                // 置信度按 5% 分档，避免数字每帧跳动让 SwiftUI 反复重排。
                let confidence = Float(min(max(Int(sample.confidence * 20), 0), 20) * 5) / 100.0
                if self.isGesturePlacement {
                    self.handleGestureSample(
                        at: sample.fingertip,
                        hand: sample.handName,
                        confidence: confidence,
                        pinch: pinch
                    )
                }
                // 直接触摸与手势放置可同时生效：伸手即可摸头/戳/挥手/牵手，
                // 捏合仍走原有的 3D 菜单与取放搬运链路，互不抢占。
                if self.isDirectTouchEnabled, let arView = self.arView {
                    self.directTouch.handle(
                        sample: sample, pinch: pinch,
                        in: arView, character: self.character
                    )
                }
            }
        }
    }

    /// 指尖落点主流程：3D 菜单平时隐藏，捏合一下唤出；菜单显示时悬停高亮按钮、
    /// 捏合执行动作，空白处捏合收起。旋转/移动进行中则按指尖增量驱动角色。
    private func handleGestureSample(
        at point: CGPoint,
        hand: String,
        confidence: Float,
        pinch: Bool
    ) {
        // 指尖光标与 3D 落点圆盘互斥，同一时刻只显示一个，避免两个圆圈重复：
        // - 菜单展开 / 搬运 / 旋转移动 / 触碰人物：只留屏幕指尖光标（菜单会盖住手，需要对准按钮）；
        // - 指向桌面地面准备放置：只留 3D 落点圆盘（显示真实世界落点）。
        gestureCursor.pinching = pinch
        showOnlyFingertipCursor(at: point)

        // 1) 菜单已唤出：悬停停留确认后再捏合才执行，避免扫过/抖动误触隔壁按钮。
        if gestureMenu.isVisible {
            let cooldown = CACurrentMediaTime() < gestureMenuPinchCooldownUntil
            let raw = gestureMenu.hoverAction(at: point, in: arView)
            let settled = gestureMenu.settleHover(raw: raw)
            gestureHoverAction = settled
            // 指尖不在按钮上时继续刷新落点/搬运/旋转反馈（不显示圆盘），菜单不再冻结手势状态；
            // 上方按钮区与中部指尖工作区几何隔离，互不抢占命中。
            if raw == nil {
                continueGestureFeedback(at: point, hand: hand, confidence: confidence)
            }
            if let action = settled, !cooldown {
                gestureStatus = statusText("gesture.status.dwell", hand, action.localizedLabel)
                if pinch { performGestureMenu(action: action) }
                lastGesturePoint = point
                return
            }
            if pinch {
                // 冷却期内或指尖还在按钮上但没停够确认帧：忽略这次捏合，不误收起也不误选。
                if !cooldown && raw == nil {
                    hideGestureMenu(reason: statusText("gesture.status.menuClose", hand))
                    viewDebug = "截图测试 · \(hand)收起 3D 菜单"
                }
                lastGesturePoint = point
                return
            }
            if raw == nil {
                gestureStatus = statusText("gesture.status.hoverMenu", hand)
            } else {
                gestureStatus = statusText("gesture.status.dwellPending", hand, raw!.localizedLabel)
            }
            lastGesturePoint = point
            return
        }

        // 菜单未展开：默认只显示指尖光标，走到「指向放置面」分支时再切换成 3D 圆盘。
        showOnlyFingertipCursor(at: point)

        // 2) 搬运中：指尖实时带着人物走，再捏合一次落到指尖对准的桌面/地面。
        //    手离开时 carryTarget 定格，人物保持悬停，不丢位置。
        if gestureInteraction == .carrying {
            if pinch {
                finishGestureCarry(hand: hand)
            } else {
                updateGestureCarry(at: point, hand: hand, confidence: confidence)
            }
            lastGesturePoint = point
            return
        }

        // 3) 指尖捏合人物：直接「拿起」，进入搬运模式（无需先进菜单）。
        if character.isPlaced, isFingertipOnCharacter(point), pinch {
            startGestureCarry(hand: hand)
            lastGesturePoint = point
            return
        }

        // 4) 菜单隐藏时，捏合空处就是「唤出菜单」，不误放人/误选路点。
        if pinch {
            showGestureMenu(hand: hand)
            lastGesturePoint = point
            return
        }

        // 5) 旋转 / 移动进行中：指尖增量驱动角色；捏合会先唤出「完成/取消」菜单。
        if gestureInteraction == .rotating || gestureInteraction == .moving {
            applyGestureTransform(at: point, hand: hand)
            lastGesturePoint = point
            return
        }

        // 6) 指尖触碰人物：只切换情境，不自动弹菜单；捏合人物拿起，捏合空处唤动作菜单。
        if character.isPlaced, isFingertipOnCharacter(point) {
            if gestureInteraction != .characterMenu {
                gestureInteraction = .characterMenu
                gestureMenu.setActions(ARGestureMenu.characterActions, in: arView)
                planeScan.hideReticle()
                gestureCandidate = nil
            }
            gestureStatus = statusText("gesture.status.touchChar", hand)
            lastGesturePoint = point
            return
        }

        // 7) 指向桌面/地面：恢复放置情境 + 圆盘跟随指尖，菜单仍保持隐藏。
        if gestureInteraction != .placement {
            gestureInteraction = .placement
            gestureMenu.setActions(ARGestureMenu.placementActions, in: arView)
        }
        updateGestureReticle(at: point, hand: hand, confidence: confidence)
        lastGesturePoint = point
    }

    /// 指尖是否落在角色真实渲染包围盒的屏幕投影内（含缩放/躺姿/朝向）。
    /// 视觉包围盒拿不到时退回按当前缩放计算的脚底-头顶矩形。
    private func isFingertipOnCharacter(_ point: CGPoint) -> Bool {
        guard let arView, let base = character.worldPosition else { return false }
        if let bounds = character.screenBounds(in: arView) {
            return bounds.contains(point)
        }
        let height = YinYueProfile.realWorldHeight * character.currentUserScale
        let foot = SIMD3<Float>(base.x, base.y, base.z)
        let head = SIMD3<Float>(base.x, base.y + height, base.z)
        guard let pFoot = arView.project(foot), let pHead = arView.project(head) else { return false }
        let width = abs(pHead.y - pFoot.y) * 0.55
        let pad: CGFloat = 22
        let rect = CGRect(
            x: min(pFoot.x, pHead.x) - width / 2 - pad,
            y: min(pFoot.y, pHead.y) - pad,
            width: width + pad * 2,
            height: abs(pHead.y - pFoot.y) + pad * 2
        )
        return rect.contains(point)
    }

    /// 旋转/移动进行中：用指尖相对上一帧的位移驱动角色。
    private func applyGestureTransform(at point: CGPoint, hand: String) {
        guard let prev = lastGesturePoint, let arView else { return }
        let dx = point.x - prev.x
        let dy = point.y - prev.y
        switch gestureInteraction {
        case .rotating:
            character.rotate(by: Float(dx) * 0.022)
            gestureStatus = statusText("gesture.status.rotating", hand)
        case .moving:
            let camera = arView.cameraTransform.matrix
            var right = SIMD3<Float>(camera.columns.0.x, 0, camera.columns.0.z)
            var forward = SIMD3<Float>(-camera.columns.2.x, 0, -camera.columns.2.z)
            if simd_length(right) > 0.001 { right = simd_normalize(right) }
            if simd_length(forward) > 0.001 { forward = simd_normalize(forward) }
            let metersPerPoint = YinYueProfile.realWorldHeight * 0.0045
            let delta = right * Float(dx) * metersPerPoint - forward * Float(dy) * metersPerPoint
            character.move(by: delta)
            lastPlacement = character.worldTransform
            gestureStatus = statusText("gesture.status.moving", hand)
        default:
            break
        }
    }

    /// 结束旋转/移动，回到角色动作菜单。
    private func finishGestureTransform(hand: String) {
        let wasRotating = gestureInteraction == .rotating
        gestureInteraction = .characterMenu
        lastGesturePoint = nil
        gestureMenu.setActions(ARGestureMenu.characterActions, in: arView)
        let action = wasRotating ? "旋转" : "移动"
        gestureStatus = statusText(wasRotating ? "gesture.status.doneRotate" : "gesture.status.doneMove", hand)
        viewDebug = "截图测试 · \(hand)手势完成\(action)人物"
    }

    // MARK: - 手势拿起 / 搬运 / 放下

    /// 捏合人物 → 拿起：记录原位、停掉行走与舞蹈，人物离地一点点给出「拿在手里」的反馈。
    private func startGestureCarry(hand: String) {
        guard character.isPlaced, let origin = character.worldPosition else { return }
        carryOrigin = origin
        carryTarget = SIMD3<Float>(origin.x, origin.y, origin.z)
        smoothedReticle = carryTarget
        gestureCandidate = carryTarget
        gestureHandName = hand
        gestureInteraction = .carrying
        gestureMenu.setVisible(false)
        gestureHoverAction = nil
        isPatrolling = false
        if character.isDancing { character.stopDance() }
        // 搬运中只留指尖光标，人物本身即落点反馈，不再叠加 3D 圆盘。
        planeScan.hideReticle()
        let lifted = SIMD3<Float>(origin.x, origin.y + carryLift, origin.z)
        character.nudge(by: lifted - origin)
        gestureStatus = statusText("gesture.status.pickUp", hand)
        viewDebug = "截图测试 · \(hand)拿起人物"
    }

    /// 搬运中：指尖命中的桌面/地面就是目标落点；沙滩可见时贴到沙面高度，
    /// 避免人物穿过沙面被截断。落点做自适应平滑，人物与圆盘同步移动。
    private func updateGestureCarry(at point: CGPoint, hand: String, confidence: Float) {
        guard var hit = placement.gestureHit(at: point, in: arView) else { return }
        if isWeatherSceneVisible, let sand = weatherScene.containerWorldPosition {
            hit.y = sand.y
        }
        let stable: SIMD3<Float>
        if let prev = smoothedReticle, simd_distance(prev, hit) < 0.14 {
            let factor = Self.reticleBlendFactor(step: simd_distance(prev, hit))
            stable = simd_mix(prev, hit, SIMD3<Float>(repeating: factor))
        } else {
            stable = hit
        }
        smoothedReticle = stable
        carryTarget = stable
        gestureCandidate = stable
        gestureHandName = hand
        planeScan.hideReticle()
        if let current = character.worldPosition {
            let desired = SIMD3<Float>(stable.x, stable.y + carryLift, stable.z)
            let delta = desired - current
            if simd_length(delta) > 0.0005 {
                character.nudge(by: delta)
            }
        }
        gestureStatus = statusText("gesture.status.carrying", hand, "\(Int(confidence * 100))%")
    }

    /// 再捏合 → 放下：把抬起高度扣掉，人物精确落在指尖对准的平面/沙面上。
    private func finishGestureCarry(hand: String) {
        guard let target = carryTarget ?? gestureCandidate else { return }
        if let current = character.worldPosition {
            let desired = SIMD3<Float>(target.x, target.y, target.z)
            character.nudge(by: desired - current)
        }
        lastPlacement = character.worldTransform
        if let worldRoot {
            gestureCursor.point = nil
            planeScan.updateReticle(to: target, valid: true, in: worldRoot)
        }
        carryOrigin = nil
        carryTarget = nil
        gestureInteraction = .placement
        gestureMenu.setActions(ARGestureMenu.placementActions, in: arView)
        gestureStatus = statusText("gesture.status.drop", hand)
        viewDebug = "截图测试 · \(hand)放下人物 · x=\(String(format: "%.3f", target.x)) z=\(String(format: "%.3f", target.z))"
        if isWeatherSceneVisible { groundCharacterToSand() }
    }

    /// 取消/退出手势时把悬空的人物放回拿起前的位置，避免留在半空。
    private func restoreCarryOrigin() {
        guard gestureInteraction == .carrying, let origin = carryOrigin,
              let current = character.worldPosition else { return }
        character.nudge(by: origin - current)
        lastPlacement = character.worldTransform
        carryOrigin = nil
        carryTarget = nil
        gestureInteraction = .placement
    }

    /// 从放置菜单进入人物动作菜单：直接捏合人物已改为「拿起」，
    /// 跳舞/旋转/移动等动作从这里（或「更多」浏览器）进入。
    private func openCharacterActionsMenu() {
        guard character.isPlaced else { return }
        gestureInteraction = .characterMenu
        gestureMenu.setActions(ARGestureMenu.characterActions, in: arView)
        gestureMenu.setVisible(true)
        menuAutoHideTask?.cancel()
        menuAutoHideTask = nil
        gestureMenuPinchCooldownUntil = CACurrentMediaTime() + 0.10
        gestureStatus = statusText("gesture.status.charActions", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)唤出人物动作菜单"
    }

    /// 只显示屏幕指尖光标、隐藏 3D 落点圆盘（菜单/搬运/变换情境）。
    private func showOnlyFingertipCursor(at point: CGPoint) {
        planeScan.hideReticle()
        gestureCursor.point = point
    }

    /// 菜单显示时，指尖不在按钮上仍持续刷新当前情境的实时反馈
    /// （搬运跟随 / 旋转移动驱动 / 落点锁定），但不显示 3D 圆盘，避免与指尖光标重复。
    private func continueGestureFeedback(at point: CGPoint, hand: String, confidence: Float) {
        switch gestureInteraction {
        case .carrying:
            updateGestureCarry(at: point, hand: hand, confidence: confidence)
        case .rotating, .moving:
            applyGestureTransform(at: point, hand: hand)
        case .placement, .characterMenu:
            updateGestureReticle(at: point, hand: hand, confidence: confidence,
                                 showsReticle: false)
        }
    }

    /// 圆盘世界落点的自适应平滑增益：微抖时压住（0.68），快移时紧跟（0.96）。
    /// 抬高下限让慢移时圆盘也跟手，不再是 0.55 的粘滞拖尾。
    static func reticleBlendFactor(step: Float) -> Float {
        min(max(0.68 + step * 6.0, 0.68), 0.96)
    }

    /// 指尖屏幕坐标 → ARKit 精确落点（已识别平面 → 估算平面 → 虚拟桌面）并锁定落点。
    /// `showsReticle=true` 时只显示 3D 落点圆盘、隐藏指尖光标；
    /// `showsReticle=false`（菜单展开中）只更新落点与状态，圆盘与光标都不叠加显示。
    private func updateGestureReticle(at point: CGPoint, hand: String, confidence: Float,
                                      showsReticle: Bool = true) {
        guard let worldRoot else { return }
        if showsReticle {
            gestureCursor.point = nil
        }
        let hit = placement.gestureHit(at: point, in: arView)
        if let hit {
            // 自适应平滑：大幅换平面/换手立刻跟上，避免圆盘在桌面与地面之间拖一条线；
            // 小幅抖动时按位移大小调增益——慢移压抖、快移跟手，不再一刀切拖尾。
            let stable: SIMD3<Float>
            if let prev = smoothedReticle, simd_distance(prev, hit) < 0.14 {
                let factor = Self.reticleBlendFactor(step: simd_distance(prev, hit))
                stable = simd_mix(prev, hit, SIMD3<Float>(repeating: factor))
            } else {
                stable = hit
            }
            smoothedReticle = stable
            if showsReticle {
                planeScan.updateReticle(to: stable, valid: true, in: worldRoot)
            } else {
                planeScan.hideReticle()
            }
            gestureCandidate = stable
            gestureHandName = hand
            gestureStatus = statusText("gesture.status.aimPoint", hand, "\(Int(confidence * 100))%")
        } else {
            if showsReticle {
                planeScan.updateReticle(to: nil, valid: false, in: worldRoot)
            } else {
                planeScan.hideReticle()
            }
            gestureCandidate = nil
            gestureStatus = statusText("gesture.status.scanSurface", hand)
        }
    }

    // MARK: - AR 场景 3D 菜单动作（确认 / 加入路线 / 取消）

    /// 执行 3D 悬浮菜单里被捏合选中的按钮。
    func performGestureMenu(action: ARGestureMenu.Action) {
        switch action {
        case .place: confirmGesturePlacementByButton()
        case .route: addGestureCandidateToRoute()
        case .cancel: cancelGesturePlacement()
        case .pickUp: startGestureCarry(hand: gestureHandName)
        case .actions: openCharacterActionsMenu()
        case .rotate: startGestureRotate()
        case .move: startGestureMove()
        case .dance: performGestureDance()
        case .walk: performGestureWalk()
        case .stopDance: performGestureStopDance()
        case .turnAround: performGestureTurnAround()
        case .lookAtMe: performGestureLookAtMe()
        case .greet: performGestureGreet()
        case .bigger: performGestureScale(by: 1.2)
        case .smaller: performGestureScale(by: 1 / 1.2)
        case .done: finishGestureTransform(hand: gestureHandName)

        // 全局操作浏览器：所有 2D 菜单操作都能在 AR 里用指尖悬停 + 捏合完成。
        case .more: gestureMenu.openBrowser(in: arView)
        case .next: gestureMenu.stepBrowser(in: arView, by: 1)
        case .back: gestureMenu.stepBrowser(in: arView, by: -1)
        case .routeWalk: startRouteWalk()
        case .clearRoute: clearRoute()
        case .weather: toggleGestureWeather()
        case .beach: lieOnBeach()
        case .reset: resetScene()
        case .planes: planeScan.showsPlanes.toggle()
        case .diagnostics: togglePlacementDiagnostics()
        case .imageTracking: gestureSheetRequest = "marker"
        case .ai: gestureSheetRequest = "ai"
        case .voice: toggleVoiceControl()
        case .powerSave: toggleLowPowerMode()
        case .photo: gestureSheetRequest = "photo"
        case .mocap: gestureSheetRequest = "mocap"
        case .studio: gestureSheetRequest = "studio"
        }

        switch action {
        case .place, .route, .cancel, .pickUp, .actions, .rotate, .move, .dance, .walk, .done,
             .stopDance, .turnAround, .lookAtMe, .greet, .bigger, .smaller, .beach:
            // 这些动作自己写了更具体的状态/调试文本，不覆盖。
            break
        default:
            gestureStatus = statusText("gesture.status.pinch", gestureHandName, action.localizedLabel)
            viewDebug = "截图测试 · \(gestureHandName)捏合 \(action.rawValue)"
        }

        // 选完就收起；连续操作（加入路线/旋转/移动/翻页）保留菜单。
        if gestureActionsThatHideMenu.contains(action) {
            hideGestureMenu()
        }
    }

    /// 3D 菜单里的 3D 海景开关；手势模式保持开启，不打断后续操作。
    private func toggleGestureWeather() {
        if isWeatherSceneVisible {
            hideWeatherScene()
        } else {
            showWeatherScene(.sunny)
        }
    }

    /// 进入指尖旋转人物模式：菜单切到「完成/取消」，指尖左右移动即旋转。
    private func startGestureRotate() {
        guard character.isPlaced else { return }
        gestureInteraction = .rotating
        lastGesturePoint = nil
        gestureMenu.setActions(ARGestureMenu.transformActions, in: arView)
        gestureStatus = statusText("gesture.status.hintRotate", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)开始旋转人物"
    }

    /// 进入指尖移动人物模式：菜单切到「完成/取消」，指尖拖动即平移。
    private func startGestureMove() {
        guard character.isPlaced else { return }
        gestureInteraction = .moving
        lastGesturePoint = nil
        gestureMenu.setActions(ARGestureMenu.transformActions, in: arView)
        gestureStatus = statusText("gesture.status.hintMove", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)开始移动人物"
    }

    /// 触碰人物菜单「跳舞」：与 2D 菜单跳舞共用同一动作。
    private func performGestureDance() {
        guard character.isPlaced else { return }
        dance()
        gestureStatus = statusText("gesture.status.tapDance", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)触碰跳舞"
    }

    /// 触碰人物菜单「走动」：切换原地走动。
    private func performGestureWalk() {
        guard character.isPlaced else { return }
        isPatrolling.toggle()
        gestureStatus = statusText(isPatrolling ? "gesture.status.tapWalkStart" : "gesture.status.tapWalkStop", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)触碰走动 \(isPatrolling ? "开" : "关")"
    }

    /// 3D 菜单「停舞」：停止当前骨骼舞蹈，回到稳定待机。
    private func performGestureStopDance() {
        guard character.isDancing else { return }
        character.stopDance()
        gestureStatus = statusText("gesture.status.pinchStopDance", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)捏合 停舞"
    }

    /// 3D 菜单「转一圈」：平滑转 360°。
    private func performGestureTurnAround() {
        guard character.isPlaced else { return }
        character.spinOnce()
        gestureStatus = statusText("gesture.status.pinchSpin", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)捏合 转一圈"
    }

    /// 3D 菜单「看向我」：转到正对镜头。
    private func performGestureLookAtMe() {
        guard character.isPlaced else { return }
        character.lookAt(cameraTransform: stageCameraTransform)
        gestureStatus = statusText("gesture.status.pinchLook", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)捏合 看向我"
    }

    /// 3D 菜单「打招呼」：触发反应动作 + 嘴边气泡台词。
    private func performGestureGreet() {
        guard character.isPlaced else { return }
        poke()
        gestureStatus = statusText("gesture.status.pinchGreet", gestureHandName)
        viewDebug = "截图测试 · \(gestureHandName)捏合 打招呼"
    }

    /// 3D 菜单「变大/变小」：按倍率调整尺寸。
    private func performGestureScale(by factor: Float) {
        guard character.isPlaced else { return }
        character.scale(by: factor)
        gestureStatus = statusText("gesture.status.pinchScale", gestureHandName,
                                   L10n.tr(factor > 1 ? "gesture.bigger" : "gesture.smaller"),
                                   String(format: "%.2f", character.currentUserScale))
        viewDebug = "截图测试 · \(gestureHandName)捏合 \(factor > 1 ? "变大" : "变小") scale=\(String(format: "%.2f", character.currentUserScale))"
    }

    /// 3D 菜单「确认放置」：用指尖定格的世界落点放人物，然后收起手势模式。
    func confirmGesturePlacementByButton() {
        guard let hit = gestureCandidate else {
            gestureStatus = L10n.tr("gesture.status.noPoint")
            return
        }
        confirmGesturePlacement(atWorld: hit, hand: gestureHandName)
        isGesturePlacement = false
    }

    /// 3D 菜单「加入路线」：把指尖定格点追加为路线路点，保持手势模式可继续选点。
    func addGestureCandidateToRoute() {
        guard let target = gestureCandidate else {
            gestureStatus = L10n.tr("gesture.status.noPoint")
            return
        }
        appendRoutePoint(target)
        gestureStatus = statusText("gesture.status.addedRoute", "\(routeCount)")
        planeScan.hideReticle()
        gestureCandidate = nil
        smoothedReticle = nil
    }

    /// 3D 菜单「取消」：直接退出手势模式，无需进菜单；若正拿着人物则放回原位。
    func cancelGesturePlacement() {
        restoreCarryOrigin()
        isGesturePlacement = false
    }

    /// 真正执行放置：接受世界坐标，真机与截图测试共用。
    private func confirmGesturePlacement(atWorld hit: SIMD3<Float>, hand: String) {
        guard let arView else { return }
        var base = matrix_identity_float4x4
        base.columns.3 = SIMD4<Float>(hit.x, hit.y, hit.z, 1)
        let facing = PlacementController.facingCamera(
            base: base,
            camera: arView.cameraTransform.matrix,
            modelOffset: YinYueProfile.modelFacingOffset
        )
        lastPlacement = facing
        clearRoute()
        character.place(into: arView, worldTransform: facing, assetURL: customModelURL)
        surfaceText = "手势放置 · \(String(format: "%.2f", hit.x)),\(String(format: "%.2f", hit.z))"
        phase = .loading
        gestureStatus = statusText("gesture.status.placed", hand)
        viewDebug = "截图测试 · \(hand)确认放置 · 已放到指尖位置"
        hint = L10n.tr("gesture.status.placedHint")
        gestureCandidate = nil
        smoothedReticle = nil
        planeScan.hideReticle()
    }

    // MARK: - 选点定位（圆盘 + 点按确认）

    /// 进入/退出选点模式。任何阶段都能用：移动手指出圆盘，点一下确认，再选用途。
    func toggleTargetPicking() {
        isPickingTarget.toggle()
        if isPickingTarget {
            // 与其它会抢点击的模式互斥。
            isDrawingRoute = false
            isScanningToPlace = false
            isGesturePlacement = false
            pickedTarget = nil
            planeScan.showsPlanes = false
            planeScan.showsReticle = true
            guard let arView, let worldRoot else { return }
            coaching?.isHidden = false
            coaching?.activatesAutomatically = true
            hint = "移动手指让圆盘对准桌面，停好后点一下确认"
            // 有平面就先给一个默认落点，没平面则引导扫描。
            if detectedPlaneCount > 0 {
                planeScan.showDefaultReticle(in: worldRoot)
            }
            probe.surface = "选点中"
            refreshPlacementDiagnostics()
            _ = arView
        } else {
            coaching?.activatesAutomatically = false
            coaching?.isHidden = true
            planeScan.showsReticle = false
            pickedTarget = nil
            hint = character.isPlaced
                ? "点她说话 · 单指转 · 双指移 · 更多操作在菜单"
                : "点屏幕放置小月"
        }
    }

    /// 选点模式手指移动：圆盘跟随手指射线与已识别平面的交点。
    private func updateTargetReticle(at point: CGPoint, in arView: ARView) {
        guard let worldRoot else { return }
        guard let ray = placement.cameraRay(at: point, in: arView),
              let hit = planeScan.hitTest(origin: ray.origin, direction: ray.direction) else {
            planeScan.hideReticle()
            hint = "圆盘还没落到桌面 · 对准已识别的平面再移动"
            return
        }
        planeScan.updateReticle(to: hit, valid: true, in: worldRoot)
        hint = "圆盘已对准 · 点一下确认位置"
    }

    /// 点一下确认圆盘位置。确认后不改任何场景，等用户选「放人物」或「加入路线」。
    private func confirmPickedTarget(at point: CGPoint, in arView: ARView) {
        guard let worldRoot else { return }
        let hit: SIMD3<Float>?
        if let ray = placement.cameraRay(at: point, in: arView) {
            hit = planeScan.hitTest(origin: ray.origin, direction: ray.direction)
        } else {
            hit = nil
        }
        guard let target = hit else {
            planeScan.hideReticle()
            hint = "这里还没扫到桌面 · 让圆盘落在青色平面上再点"
            return
        }
        pickedTarget = target
        planeScan.updateReticle(to: target, valid: true, in: worldRoot)
        probe.routeHit = target
        probe.projectedHit = arView.project(target)
        probe.surface = "已确认选点"
        refreshPlacementDiagnostics()
        hint = "位置已确认 · 选「放到这里」或「加入路线」"
    }

    /// 把确认的位置用作人物放置点。
    func placeCharacterAtPickedTarget() {
        guard let arView, let target = pickedTarget else { return }
        var base = matrix_identity_float4x4
        base.columns.3 = SIMD4<Float>(target.x, target.y, target.z, 1)
        let facing = PlacementController.facingCamera(
            base: base,
            camera: arView.cameraTransform.matrix,
            modelOffset: YinYueProfile.modelFacingOffset
        )
        lastPlacement = facing
        clearRoute()
        character.place(into: arView, worldTransform: facing, assetURL: customModelURL)
        surfaceText = "已选点 · \(String(format: "%.2f", target.x)),\(String(format: "%.2f", target.z))"
        phase = .loading
        finishTargetPicking()
        hint = "已放到你选的位置"
    }

    /// 把确认的位置追加为行走路线的路点（选点定位用）。
    func addPickedTargetToRoute() {
        guard let target = pickedTarget else { return }
        appendRoutePoint(target)
        // 保留选点模式让用户连续选路点：收起圆盘、清掉确认点，
        // 面板回到"移动手指"提示，下一步点按即可确认下一个路点。
        planeScan.hideReticle()
        pickedTarget = nil
        hint += "（圆盘已收起，移动手指继续选下一个路点）"
    }

    /// 把一个世界坐标追加为路线路点，并同步可视化与角色路线；选点定位和手势共用。
    /// 第一个路点会把角色当前站位也作为起点并画出连接线，
    /// 让绿色连线从角色脚下开始，角色起步就沿着自己画出的线走。
    private func appendRoutePoint(_ target: SIMD3<Float>) {
        if routePoints.isEmpty, let start = character.worldPosition,
           simd_distance(start, target) >= 0.006 {
            routePoints.append(start)
            if let arView { addRouteMarker(at: start, in: arView) }
        }
        let previous = routePoints.last
        if let previous, simd_distance(previous, target) < 0.006 {
            hint = "这个点和上一个路点太近 · 换个位置再选"
            return
        }
        routePoints.append(target)
        routeCount = routePoints.count
        if let arView { addRouteMarker(at: target, in: arView) }
        if let previous, let arView { addRouteSegment(from: previous, to: target, in: arView) }
        character.setRoute(routePoints)
        hint = routePoints.count < 2
            ? "路点 1：再选几个点连成路线"
            : "已选 \(routePoints.count) 个路点 · 可继续选或点「沿路线走」"
    }

    private func finishTargetPicking() {
        isPickingTarget = false
        coaching?.activatesAutomatically = false
        coaching?.isHidden = true
        planeScan.hideReticle()
        pickedTarget = nil
    }

    /// 手指在扫描模式下移动：把射线打到已识别平面上的点作为落点圆盘位置。
    /// 没扫到平面就隐藏圆盘，明确告诉用户"这里不能放"。
    private func updateScanReticle(at point: CGPoint, in arView: ARView) {
        guard let worldRoot else { return }
        guard let ray = placement.cameraRay(at: point, in: arView),
              let hit = planeScan.hitTest(origin: ray.origin, direction: ray.direction) else {
            planeScan.hideReticle()
            return
        }
        planeScan.updateReticle(to: hit, valid: true, in: worldRoot)
    }

    /// 进入/退出扫描放置模式。进入时显示 AR 扫描引导和已识别平面网格。
    func toggleScanToPlace() {
        isScanningToPlace.toggle()
    }

    private func applyScanMode() {
        guard arView != nil else { return }
        // 大平面圆盘只属于扫描放置；小落点圆盘在扫描/选点/手势模式下都可用。
        planeScan.showsPlanes = isScanningToPlace
        planeScan.showsReticle = isScanningToPlace || isGesturePlacement || isPickingTarget
        if isScanningToPlace {
            // 关掉画路线/天气场景，避免点击语义冲突。
            isDrawingRoute = false
            hideWeatherScene()
            coaching?.isHidden = false
            coaching?.activatesAutomatically = true
            phase = .scanning
            hint = detectedPlaneCount > 0
                ? "已识别 \(detectedPlaneCount) 个平面 · 移动手指看圆盘落点，点击放置"
                : "缓慢移动手机扫描桌面 · 出现青色圆盘后可点击放置"
        } else {
            coaching?.activatesAutomatically = false
            coaching?.isHidden = true
            // 取消扫描必须把 phase 还回去，否则会一直停在 .scanning，
            // HUD 上「走动 / 跳舞」因为这些按钮要求 phase == .placed 而点不动。
            if character.isPlaced {
                phase = .placed
                hint = "点她说话 · 单指转 · 双指移 · 更多操作在菜单"
            } else {
                phase = .readyToPlace
                hint = "点屏幕放置小月"
            }
        }
    }

    /// 收到 ARKit 平面锚点：记录并可视化水平面。
    /// UI 测试入口：非 AR 模式没有真实平面锚点，模拟一块平面并进入扫描模式验证可视化。
    func previewScanToPlace() {
        guard let worldRoot else { return }
        planeScan.removeAll()
        planeScan.showsPlanes = true
        planeScan.showsReticle = true
        planeScan.addSimulatedPlane(in: worldRoot,
                                     center: SIMD3<Float>(0, 0, -0.03),
                                     size: SIMD2<Float>(0.28, 0.22))
        detectedPlaneCount = planeScan.horizontalPlaneCount
        isScanningToPlace = true
        planeScan.showDefaultReticle(in: worldRoot)
        hint = "已识别 \(detectedPlaneCount) 个平面 · 圆盘标出落点，点击放置"
        viewDebug = "截图测试 · 扫描放置 \(detectedPlaneCount) 平面"
    }

    private func upsertPlane(_ anchor: ARPlaneAnchor) {
        guard let root = worldRoot else { return }
        planeScan.upsert(anchor, in: root)
        let count = planeScan.horizontalPlaneCount
        if count != detectedPlaneCount {
            detectedPlaneCount = count
        }
        if isScanningToPlace, count > 0 {
            if let worldRoot { planeScan.showDefaultReticle(in: worldRoot) }
            hint = "已识别 \(count) 个平面 · 移动手指看圆盘落点，点击放置"
        }
    }

    // MARK: - 3D 天气场景

    /// 显示/隐藏真实尺度的大沙滩（大海 + 沙滩 + 棕榈树 + 沙滩椅 + 天气粒子）。
    /// 沙滩以角色当前站位为中心铺开约 6.4 m，用户可置身其中，角色全程保持原尺寸。
    func showWeatherScene(_ mode: WeatherService.WeatherMode) {
        guard let worldRoot else { return }
        currentWeatherMode = mode
        let center = weatherSceneCenter()
        let yaw = character.hasResolvedYaw ? character.currentYaw : character.renderedPivotWorldYaw
        if weatherScene.isBuilt {
            weatherScene.move(to: center, yaw: yaw)
        } else {
            weatherScene.build(in: worldRoot, center: center, yaw: yaw)
        }
        // 沙滩贴到真实地面后，把角色一并落到沙面，避免她悬在桌面上方。
        groundCharacterToSand()
        weatherScene.apply(mode: mode)
        frameBeachChairCamera()
        hint = "大沙滩已铺到地面 · 再点天气卡片可隐藏"
        if isCinematicMode { playCinematicSequence() }
    }

    /// 截图测试专用：把固定预览机位拉到「角色与沙滩椅」后上方，
    /// 让自主走向椅子、躺下的全过程在同一画面里可见；AR 模式不调用，绝不抢真实相机。
    private func frameBeachChairCamera() {
        guard screenshotTestMode, let previewCamera, weatherScene.isBuilt else { return }
        let feet = character.worldPosition ?? .zero
        let chair = weatherScene.chairWorldPosition ?? feet
        let target = (feet + chair) * 0.5
        let seaDir = simd_act(simd_quatf(angle: weatherScene.worldYaw, axis: [0, 1, 0]),
                              SIMD3<Float>(0, 0, 1))
        let inland = -SIMD3<Float>(seaDir.x, 0, seaDir.z)
        let inlandUnit = simd_length(inland) > 0.001 ? simd_normalize(inland) : SIMD3<Float>(0, 0, 1)
        let camPos = target + inlandUnit * 1.05 + SIMD3<Float>(0, 0.36, 0)
        let horizontal = SIMD2<Float>(target.x - camPos.x, target.z - camPos.z)
        let yaw = atan2(-horizontal.x, -horizontal.y)
        let pitch = atan2(target.y + 0.06 - camPos.y, simd_length(horizontal))
        previewCamera.position = camPos
        previewCamera.orientation =
            simd_quatf(angle: yaw, axis: [0, 1, 0]) *
            simd_quatf(angle: pitch, axis: [1, 0, 0])
    }

    /// 把已展开的大沙滩重新对齐到角色当前脚下（含高度）与朝向。
    /// 角色放置/重新放置后必须调用：沙面本地原点高度恒为 0，这样角色脚底永远
    /// 与沙面齐平，不会被不同高度的平面或初始原点位置截断。
    private func alignWeatherSceneToCharacter() {
        guard weatherScene.isBuilt else { return }
        let center = weatherSceneCenter()
        // 直接回读 yawPivot 的真实世界偏航角，不用放置偏航角 + 3/4 展示角推测：
        // 3D 骨骼模型的 frontYaw 不会由 updateFacing 锁定，推测值可能与真实渲染朝向
        // 差 20°~70°，导致海滩轴线与角色躺下方向错位、椅子目标横偏。
        let yaw = character.hasResolvedYaw ? character.currentYaw : character.renderedPivotWorldYaw
        weatherScene.move(to: center, yaw: yaw)
        groundCharacterToSand()
    }

    /// 沙滩落点取真实地面，而不是角色当前脚底高度：
    /// 真机上角色常放在桌面（比地面高 0.6~0.8 m），若直接用角色脚底当沙面高度，
    /// 6.4 m 大沙滩会整块悬在半空，用户感觉「海滩放置位置太高」。
    /// 优先级：ARKit .floor 语义分类 > 已识别的最低水平面 > 相机向下估算的真机地面。
    /// 走估算地面时还会把落点前移到相机前方的地面，避开桌面遮挡，并让角色一起站到沙面。
    private func groundedBeachPlacement() -> (center: SIMD3<Float>, estimated: Bool) {
        let base = character.worldPosition ?? lastPlacement?.translation ?? .zero
        let feetY = base.y
        let minDrop: Float = 0.02
        if let floorY = planeScan.floorPlaneHeight, floorY < feetY - minDrop {
            return (SIMD3<Float>(base.x, floorY, base.z), false)
        }
        if let groundY = planeScan.groundPlaneHeight(near: SIMD2<Float>(base.x, base.z)),
           groundY < feetY - minDrop {
            return (SIMD3<Float>(base.x, groundY, base.z), false)
        }
        // 手机只照桌面时 ARKit 常还没识别到 .floor（地面在画面外），
        // 用相机离地高度向下估算真机地面，并把沙滩/角色一起挪到相机前方地面，
        // 否则沙滩会停在桌面上方，或降到桌面正下方被桌子挡住看不见。
        if !screenshotTestMode, let arView, let estimated = estimatedFloorY(),
           estimated < feetY - 0.12 {
            let cam = arView.cameraTransform
            let forward = -SIMD3<Float>(cam.matrix.columns.2.x, 0, cam.matrix.columns.2.z)
            let len = simd_length(forward)
            let dir: SIMD3<Float> = len > 0.001 ? forward / len : SIMD3<Float>(0, 0, -1)
            let center = SIMD3<Float>(cam.translation.x + dir.x * 0.85,
                                      estimated,
                                      cam.translation.z + dir.z * 0.85)
            return (center, true)
        }
        return (base, false)
    }

    private func groundedBeachY(for base: SIMD3<Float>) -> Float {
        groundedBeachPlacement().center.y
    }

    /// 真机地面高度估算：先从相机竖直向下打一条 ARKit 估算水平面射线；
    /// 射线不可用时按手持手机离地约 1.35 m 估算。
    private func estimatedFloorY() -> Float? {
        guard let arView else { return nil }
        let cam = arView.cameraTransform.translation
        let handheldFloor = cam.y - 1.35
        let query = ARRaycastQuery(origin: cam,
                                   direction: SIMD3<Float>(0, -1, 0),
                                   allowing: .estimatedPlane,
                                   alignment: .horizontal)
        // 只接受与手持离地高度接近的估算面；桌面（离相机约 0.5 m）不能当成地面，
        // 否则沙滩依旧会被放到桌面上。
        if let hit = arView.session.raycast(query).first?.worldTransform.translation.y,
           abs(hit - handheldFloor) < 0.30 {
            return hit
        }
        return handheldFloor
    }

    /// 菜单「把沙滩贴到地面」：把已展开的大沙滩重新落到真实地面高度，
    /// 并同步把角色下到沙面；若 ARKit 尚未给出 .floor，提示低头扫描地面。
    func groundBeachToFloor() {
        guard worldRoot != nil else { return }
        if !isWeatherSceneVisible {
            showWeatherScene(.sunny)
        }
        let center = weatherSceneCenter()
        weatherScene.move(to: center, yaw: weatherScene.worldYaw)
        groundCharacterToSand()
        beachReturnPoint = nil
        let hasFloor = planeScan.hasFloorPlane
        hint = hasFloor ? "沙滩已贴到真实地面" : "沙滩已贴到地面 · 低头扫地面可让精度更高"
        viewDebug = String(format: "沙滩贴地 sandY=%.3f floor=%@",
                           center.y, hasFloor ? "plane" : "estimate")
    }

    /// 把角色脚底同步下到沙面高度，并更新 lastPlacement（省电重启/换模型用）。
    private func groundCharacterToSand() {
        guard character.isPlaced,
              let feet = character.worldPosition,
              let sandY = weatherScene.containerWorldPosition?.y else { return }
        let dy = sandY - feet.y
        guard dy < -0.02, dy > -2.5 else { return }
        character.nudge(by: SIMD3<Float>(0, dy, 0))
        if var saved = lastPlacement {
            let c = saved.columns.3
            saved.columns.3 = SIMD4<Float>(c.x, c.y + dy, c.z, c.w)
            lastPlacement = saved
        }
    }

    /// 大沙滩以角色当前站位为中心，X/Z 随角色移动，Y 贴真实地面：
    /// 沙滩椅在角色右手 0.26 m，大海在正前方，沙面与角色脚底齐平。
    @discardableResult
    private func weatherSceneCenter() -> SIMD3<Float> {
        let placement = groundedBeachPlacement()
        let center = placement.center
        // 估算地面时落点前移到相机前方，角色也要一并站过去，
        // 不能留在原桌面高度上，否则沙滩与人物再次错位。
        if placement.estimated, character.isPlaced, let feet = character.worldPosition {
            let delta = center - feet
            if simd_length(delta) > 0.001 {
                character.nudge(by: delta)
                if var saved = lastPlacement {
                    saved.columns.3 = SIMD4<Float>(center.x, center.y, center.z, 1)
                    lastPlacement = saved
                }
            }
        }
        probe.beachCenter = center
        probe.beachOnPlane = planeScan.contains(center)
        refreshPlacementDiagnostics()
        return center
    }

    // MARK: - 镜头语言 / 运镜

    /// 开关运镜模式：开启后展开海滩、走上躺椅时自动按镜头序列编排分镜。
    func toggleCinematicMode() {
        if isCinematicMode {
            isCinematicMode = false
            stopCinematicSequence()
            hint = "已关闭运镜"
            viewDebug = "截图测试 · 运镜关闭"
        } else {
            playCinematicSequence()
        }
    }

    /// 播放「全景建立 → 缓推 → 环绕摇移 → 特写 → 拉远收尾」镜头序列。
    /// nonAR 预览驱动虚拟相机真实运镜；AR 模式输出手持运镜指引，不抢 ARKit 相机。
    func playCinematicSequence() {
        isCinematicMode = true
        let focus: CinematicCameraDirector.FocusProvider = { [weak self] in
            guard let self else { return (.zero, .zero, .zero) }
            let char = self.character.worldPosition ?? .zero
            let chair = self.weatherScene.chairWorldPosition ?? char
            let beach = self.weatherScene.containerWorldPosition ?? char
            // 焦点抬到上半身/躺姿躯干，而不是脚底，构图才有人物主体。
            return (char + SIMD3<Float>(0, 0.10, 0),
                    chair + SIMD3<Float>(0, 0.10, 0),
                    beach + SIMD3<Float>(0, 0.08, 0))
        }
        cinema.play(camera: screenshotTestMode ? previewCamera : nil,
                    focus: focus,
                    onUpdate: { [weak self] kind, guidance, progress in
                        guard let self else { return }
                        self.cinemaShotLabel = kind.label
                        self.cameraGuidance = guidance
                        self.cinemaProgress = progress
                        self.hint = "运镜 · \(kind.label) · \(guidance)"
                        if let cam = self.previewCamera {
                            self.viewDebug = String(format: "截图测试 · 运镜 %@ %.0f%% cam(%.2f,%.2f,%.2f)",
                                                    kind.label, progress * 100,
                                                    cam.position.x, cam.position.y, cam.position.z)
                        } else {
                            self.viewDebug = "运镜 · \(kind.label) \(Int(progress * 100))% · \(guidance)"
                        }
                    },
                    onFinish: { [weak self] in
                        guard let self, self.isCinematicMode else { return }
                        // 序列播完恢复默认机位，避免后续截图被定格特写影响。
                        self.resetPreviewCamera()
                        self.cinemaShotLabel = ""
                        self.cameraGuidance = ""
                        self.hint = "运镜完成 · 再点可重播"
                    })
    }

    func stopCinematicSequence() {
        cinema.stop()
        resetPreviewCamera()
        cinemaShotLabel = ""
        cameraGuidance = ""
        cinemaProgress = 0
    }

    private func resetPreviewCamera() {
        guard screenshotTestMode, let previewCamera else { return }
        previewCamera.position = SIMD3<Float>(0, 0.22, 0.85)
        previewCamera.orientation = simd_quatf(angle: -0.11, axis: [1, 0, 0])
    }

    /// UI 测试用：展开大沙滩并启动运镜序列，核对虚拟相机确实移动、镜头标签生效。
    func previewCinematicBeach() {
        if !isWeatherSceneVisible {
            showWeatherScene(.sunny)
        }
        playCinematicSequence()
    }

    /// UI 测试用：模拟「角色在桌面、真实地面低 0.25 m」，核对沙滩贴地且角色同步落到沙面。
    func previewGroundedBeach() {
        guard let worldRoot else { return }
        planeScan.removeAll()
        let feetBefore = character.worldPosition?.y ?? 0
        let groundY = feetBefore - 0.25
        planeScan.addSimulatedPlane(in: worldRoot,
                                     center: SIMD3<Float>(0, groundY, 0),
                                     size: SIMD2<Float>(3.0, 3.0))
        showWeatherScene(.sunny)
        let feetAfter = character.worldPosition?.y ?? 0
        let sandY = weatherScene.containerWorldPosition?.y ?? 0
        planeScan.removeAll()
        viewDebug = String(format: "截图测试 · 沙滩贴地 groundΔ=%.3f charΔ=%.3f sandY=%.3f",
                           feetBefore - sandY, feetBefore - feetAfter, sandY)
    }

    /// UI 测试用：复现「先放海滩、再在另一高度放人物」，验证沙滩自动对齐脚下。
    func previewBeachThenCharacter() {
        guard let arView else { return }
        hideWeatherScene()
        character.remove()
        phase = .readyToPlace
        showWeatherScene(.sunny)  // 角色未放置时海滩停在原点
        var t = simd_float4x4(simd_quatf(angle: 270 * .pi / 180, axis: [0, 1, 0]))
        t.columns.3 = SIMD4<Float>(0.08, -0.05, 0.06, 1)
        lastPlacement = t
        character.place(into: arView, worldTransform: t, assetURL: customModelURL)
    }

    /// UI 测试用：复现「先放海滩 → 再放人物（与海滩朝向不一致）→ 走到沙滩椅躺下」。
    func previewBeachChairWalk() {
        previewBeachThenCharacter()
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard self.character.isPlaced else { return }
            // 先把海滩与角色一起转到便于观察椅子的视角，再让角色相对海滩多转 20°；
            // 椅子目标仍必须取自海滩容器真实变换，而不是角色偏航角。
            let viewYaw = -90 * Float.pi / 180
            self.weatherScene.move(to: self.weatherSceneCenter(), yaw: viewYaw)
            self.character.setWorldYaw(viewYaw)
            self.character.rotate(by: 20 * .pi / 180)
            self.frameBeachChairCamera()
            self.lieOnBeach()
        }
    }

    func hideWeatherScene() {
        weatherScene.remove()
        if screenshotTestMode { resetPreviewCamera() }
        if isCinematicMode {
            isCinematicMode = false
            stopCinematicSequence()
        }
        // 隐藏海滩或重扫时，若角色还在沙滩椅躺下流程中，起身并走回原站位。
        if let back = beachReturnPoint {
            character.stopLieDown()
            isBeachLying = false
            character.walkTo(back)
            beachReturnPoint = nil
        }
    }

    var isWeatherSceneVisible: Bool { weatherScene.isBuilt }

    /// 让角色走上沙滩椅并自然仰躺：
    /// 1) 确保大沙滩已展开；2) 保持原尺寸走到右手侧沙滩椅；
    /// 3) 对齐椅子轴线后播躺平帧段（头枕在枕头上、身体落在条纹躺布上）。
    /// 再触发一次则起身并走回原站位。
    func lieOnBeach() {
        guard character.isPlaced else { return }
        if character.isLying {
            character.stopLieDown()
            isBeachLying = false
            if let back = beachReturnPoint {
                character.walkTo(back)
            }
            beachReturnPoint = nil
            hint = "已起身 · 离开沙滩椅"
            return
        }

        if beachReturnPoint == nil {
            beachReturnPoint = character.worldPosition
        }
        if !isWeatherSceneVisible {
            showWeatherScene(.sunny)
        }
        // 海滩一旦展开就作为固定世界地标保留，不再在每次「沙滩椅躺下」时
        // 把整块沙地重新对齐到角色脚下 —— 否则椅子会跟着人走，角色无法
        // 自主识别并走向一个固定的椅子，只能被瞬移/拽到椅子上。

        // 从加载后的 weather_chair_* 网格世界包围盒读椅子真实站位与轴线。
        let beachYaw = weatherScene.worldYaw
        var chairTarget = weatherScene.chairWorldPosition
            ?? (weatherSceneCenter() + simd_act(simd_quatf(angle: beachYaw, axis: [0, 1, 0]),
                                                SIMD3<Float>(0.36, 0, 0.42)))
        // 脚底下沉 4 mm，使躺平后的身体中轴正好贴在 0.054 m 的躺布上。
        chairTarget.y -= 0.004
        let walkDist = character.worldPosition.map {
            simd_length(SIMD2<Float>(chairTarget.x - $0.x, chairTarget.z - $0.z))
        } ?? 0
        viewDebug = String(format: "走向椅子 walkDist=%.3f chairStart=(%.3f,%.3f) y%.0f",
                           walkDist, chairTarget.x, chairTarget.z, beachYaw * 180 / .pi)
        character.walkTo(chairTarget, arrivalYaw: beachYaw) { [weak self] in
            self?.finishBeachChairWalk(chairTarget: chairTarget,
                                       beachYaw: beachYaw,
                                       walkDist: walkDist,
                                       retriesLeft: 2)
        }
        hint = "正在自主走向沙滩椅…"
    }

    /// 走到椅子后的落座判定。真机掉帧/超时可能提前触发到达回调，
    /// 必须核对角色确实站到椅子 3 cm 内才播躺下，否则继续走，
    /// 绝不在椅子旁边躺下（用户看到的「认不出躺椅」）。
    private func finishBeachChairWalk(chairTarget: SIMD3<Float>,
                                      beachYaw: Float,
                                      walkDist: Float,
                                      retriesLeft: Int) {
        guard character.isPlaced else { return }
        var target = chairTarget
        if let fresh = weatherScene.chairWorldPosition {
            target = SIMD3<Float>(fresh.x, fresh.y - 0.004, fresh.z)
        }
        let arrived = character.worldPosition.map {
            simd_length(SIMD2<Float>($0.x - target.x, $0.z - target.z))
        } ?? .nan
        if arrived > 0.03, retriesLeft > 0 {
            viewDebug = String(format: "继续走向椅子 retry=%d arrived=%.3f target=(%.3f,%.3f)",
                               retriesLeft, arrived, target.x, target.z)
            character.walkTo(target, arrivalYaw: beachYaw) { [weak self] in
                self?.finishBeachChairWalk(chairTarget: target,
                                           beachYaw: beachYaw,
                                           walkDist: walkDist,
                                           retriesLeft: retriesLeft - 1)
            }
            return
        }
        let c = character.worldPosition ?? .zero
        viewDebug = String(format: "chairΔ=%.4f walkΔ=%.4f walkDist=%.3f chairEnd=(%.3f,%.3f) c(%.3f,%.3f,%.3f) ry%.0f",
                           arrived, arrived, walkDist,
                           target.x, target.z,
                           c.x, c.y, c.z,
                           character.renderedPivotWorldYaw * 180 / .pi)
        character.setWorldYaw(beachYaw)
        character.playLieDown()
        isBeachLying = true
        hint = "已躺在沙滩椅上 · 再点可起身"
        if isCinematicMode { playCinematicSequence() }
        // 躺姿定格后只允许 ≤9 cm 的平滑微调（分 30 帧 ≈ 0.5 s），
        // 用来吸收骨骼姿势与椅子中心的残差，绝不再一次性 nudge 0.6 m 硬拽上椅子。
        Task { @MainActor [weak self] in
            // 躺平剪辑 619–676 共 1.9 s，必须等骨骼姿势定格后再读 visualBounds；
            // 过早（1.2 s）读到的是过渡姿势，会误判偏移。
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self, self.isBeachLying,
                  let vc = self.character.visualCenterWorld,
                  let chair = self.weatherScene.chairWorldPosition,
                  let sandY = self.weatherScene.containerWorldPosition?.y else { return }
            // 躺姿网格中心在坐垫/靠背上的理想高度为沙面 +0.120 m（由 11a 视觉校准）。
            let targetY = sandY + 0.120
            let delta = SIMD3<Float>(chair.x - vc.x, targetY - vc.y, chair.z - vc.z)
            let d = simd_length(delta)
            let capped = min(d, 0.09)
            if d > 0.001 && capped > 0.0005 {
                let perFrame = (delta / d) * (capped / 30)
                for _ in 0..<30 {
                    self.character.nudge(by: perFrame)
                    try? await Task.sleep(nanoseconds: 16_000_000)
                }
            }
            self.viewDebug = String(format: "chairΔ=%.4f walkΔ=%.4f walkDist=%.3f nudge=%.3f vcΔ=%.3f vc(%.3f,%.3f,%.3f) chair(%.3f,%.3f,%.3f) t=%.2f ry%.0f",
                                    arrived, arrived, walkDist, capped, d,
                                    vc.x, vc.y, vc.z, chair.x, chair.y, chair.z,
                                    self.character.effectClipTime,
                                    self.character.renderedPivotWorldYaw * 180 / .pi)
        }
    }

    /// 走向沙滩椅前的站位，用于起身时恢复。
    private var beachReturnPoint: SIMD3<Float>?

    /// 回到包里自带的小月。
    func clearGeneratedModel() {
        guard customModelURL != nil, let arView, let last = lastPlacement else { return }
        customModelURL = nil
        character.place(into: arView, worldTransform: last, assetURL: nil)
        phase = .loading
    }

    // MARK: - 自动放置

    /// 跟踪稳定后等一小会儿再放：一进 App 立刻放会在平面还没探到时放到半空。
    private func scheduleAutoPlace(delay: Double = 1.4) {
        guard autoPlacement, !didAutoPlace, !isImageTracking, autoPlaceTask == nil else { return }
        autoPlaceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.autoPlaceTask = nil
            self.attemptAutoPlace()
        }
    }

    private func attemptAutoPlace() {
        guard autoPlacement, !didAutoPlace, !isImageTracking, let arView else { return }
        guard !character.isPlaced, phase != .loading else { return }
        guard arView.session.currentFrame?.camera.trackingState == .normal else {
            // 还没稳定，等下一次 didUpdate 再排一次
            return
        }

        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        let camera = arView.cameraTransform.matrix
        var base: simd_float4x4
        var surfaceTextValue: String

        if let hit = placement.placement(at: center, in: arView) {
            base = hit.transform
            surfaceTextValue = "\(hit.surface.rawValue) · \(String(format: "%.2f", hit.distance)) m"
        } else {
            // 平面还没探到：先按"正前方半米、桌面高度"虚拟放一个，
            // 之后用户点桌面会重新放到真实平面上。
            let eye = camera.translation
            var forward = SIMD3<Float>(-camera.columns.2.x, 0, -camera.columns.2.z)
            if simd_length(forward) < 0.01 { forward = SIMD3<Float>(0, 0, -1) }
            forward = simd_normalize(forward)
            let target = eye + forward * 0.5 - SIMD3<Float>(0, 0.22, 0)
            var virtual = matrix_identity_float4x4
            virtual.columns.3 = SIMD4<Float>(target, 1)
            base = virtual
            surfaceTextValue = "屏幕前方兜底 · 0.50 m"
        }

        let facing = PlacementController.facingCamera(
            base: base,
            camera: camera,
            modelOffset: YinYueProfile.modelFacingOffset
        )
        lastPlacement = facing
        character.place(into: arView, worldTransform: facing, assetURL: customModelURL)
        surfaceText = surfaceTextValue
        didAutoPlace = true
        phase = .loading
        hint = "她来了 · 绕一圈看看"
    }

    private func isCharacterHit(_ entity: Entity) -> Bool {
        var node: Entity? = entity
        while let current = node {
            if current.name == "placeholder.yinyue"
                || current.name == YinYueProfile.modelName
                || current.name.hasPrefix("character") {
                return true
            }
            node = current.parent
        }
        return false
    }

    /// 角色主动台词（跳舞开场、停舞、点 character 等）统一走嘴边 3D 气泡，
    /// 不再只写已经不在 HUD 上显示的 spokenLine。
    private func speak(_ line: String) {
        showGreetingBubble(line)
    }

    /// 供 HUD / 手势菜单 / 语音指令主动触发打招呼：挥手 + 嘴边 3D 气泡。
    func poke() {
        character.playReaction()
        showGreetingBubble(YinYueProfile.randomLine())
    }

    /// 主动打招呼的嘴边气泡（没有用户上行），与 Siri/AI 对话共用同一套 3D 气泡与自动收起。
    private func showGreetingBubble(_ line: String) {
        spokenLine = line
        character.speak(duration: 3.6)
        guard let arView else { return }
        let camera = screenshotTestMode
            ? SIMD3<Float>(0, 0.22, 0.85)
            : (arView.session.currentFrame?.camera.transform.translation
               ?? SIMD3<Float>(0, 0.22, 0.85))
        let mouth = character.mouthWorldPosition ?? SIMD3<Float>(
            0, YinYueProfile.realWorldHeight * 0.82, 0
        )
        speechBubble.show(user: "", reply: line, mouth: mouth, camera: camera, in: arView)
        bubbleTask?.cancel()
        bubbleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_800_000_000)
            guard !Task.isCancelled else { return }
            self?.speechBubble.hide()
            self?.spokenLine = nil
        }
    }

    /// UI 测试用：直接验证「打招呼 = 挥手动画 + 嘴边气泡」整条链路。
    func previewGreet() {
        poke()
        let waving = character.isWaving
        let bubble = speechBubble.isShown
        viewDebug = waving && bubble
            ? "截图测试 · 打招呼自检通过（挥手 + 嘴边气泡）"
            : "截图测试 · 打招呼自检失败 wave=\(waving) bubble=\(bubble)"
    }

    // MARK: - Apple Health 融合（状态驱动 / 事件驱动 / 对话驱动）

    /// 用户主动开启或关闭健康同步。只在开启时请求最小读取权限，符合 HealthKit 上下文授权要求。
    func setHealthSyncEnabled(_ enabled: Bool) async {
        guard enabled else {
            isHealthSyncEnabled = false
            healthSnapshot = HealthSnapshot()
            healthState = .neutral
            applyHealthState(.neutral)
            firedHealthEvents.removeAll()
            hint = L10n.tr("health.sync.disabled")
            return
        }
        guard HealthKitService.isAvailable else {
            hint = L10n.tr("health.sync.unavailable")
            return
        }
        let ok = await healthService.requestAuthorization(includeExtended: false)
        guard ok else {
            hint = L10n.tr("health.sync.unavailable")
            return
        }
        isHealthSyncEnabled = true
        hint = L10n.tr("health.sync.enabled")
        await refreshHealthData()
    }

    /// 读取当日快照 → 换算主观状态 → 应用到角色与灯光 → 触发当日未 fired 的一次性事件。
    func refreshHealthData(applyEvents: Bool = true) async {
        guard isHealthSyncEnabled || screenshotTestMode else { return }
        let previous = healthSnapshot
        let snap = await healthService.refresh()
        healthSnapshot = snap
        healthState = HealthStateResolver.resolve(snap)
        applyHealthState(healthState)
        guard applyEvents, !screenshotTestMode else { return }
        let now = Date()
        for event in HealthStateResolver.events(for: snap, previous: previous, now: now) {
            let key: String
            switch event {
            case .standReminder: key = "stand"
            case .restSuggested: key = "rest"
            case .celebrateWorkout: key = "workout"
            case .calmSession: key = "calm"
            case .stepsMilestone(let n): key = "steps\(n)"
            }
            if let last = firedHealthEvents[key], Calendar.current.isDate(last, inSameDayAs: now) {
                continue
            }
            firedHealthEvents[key] = now
            switch event {
            case .standReminder:
                runStageCommand(.restReminder, source: "健康")
            case .restSuggested:
                character.playIdle()
                showHealthAura(.breathing)
                speak(L10n.tr("health.event.rest"))
            case .celebrateWorkout:
                runStageCommand(.celebrateWorkout, source: "健康")
            case .calmSession:
                runStageCommand(.calmDown, source: "健康")
            case .stepsMilestone(let n):
                character.spinOnce()
                showHealthAura(.milestone)
                speak(String(format: L10n.tr("health.event.milestone"), n))
            }
        }
    }

    /// 把健康状态落到角色节奏与场景灯光：活力高则走得快、灯火更暖；疲惫则放慢呼吸与脚步。
    private func applyHealthState(_ state: HealthCharacterState) {
        character.applyHealthState(state)
        healthAura.updateAppearance(state)
        let warmth = CGFloat(state.lightWarmth)
        let keyGreen: CGFloat = 0.90 + warmth * 0.08
        let keyBlue: CGFloat = 1.0 - warmth * 0.30
        let keyColor = UIColor(red: 1.0, green: keyGreen, blue: keyBlue, alpha: 1.0)
        stageKeyLight?.light.color = keyColor
        let keyIntensity: Float = 1500 + Float(warmth) * 500
        stageKeyLight?.light.intensity = keyIntensity
        let fillRed: CGFloat = 0.80 + warmth * 0.18
        let fillGreen: CGFloat = 0.88 + warmth * 0.06
        let fillBlue: CGFloat = 1.0 - warmth * 0.22
        let fillColor = UIColor(red: fillRed, green: fillGreen, blue: fillBlue, alpha: 1.0)
        stageFillLight?.light.color = fillColor
        let fillIntensity: Float = 600 + Float(warmth) * 300
        stageFillLight?.light.intensity = fillIntensity
    }

    /// 在角色脚下显示健康光环；未放置角色或没有 ARView 时静默跳过。
    private func showHealthAura(_ mode: HealthAuraEffect.Mode) {
        guard character.isPlaced, let arView else { return }
        let position = character.worldPosition ?? .zero
        healthAura.show(
            in: arView,
            at: SIMD3<Float>(position.x, position.y + 0.002, position.z),
            state: healthState,
            mode: mode
        )
    }

    /// UI 测试用：注入两份模拟健康快照，核对状态映射、巡逻节奏变化与一次性事件，不依赖真机健康库。
    func previewHealthSyncSelfCheck() {
        let active = HealthSnapshot(
            hasData: true, steps: 8200, distanceMeters: 6100, flightsClimbed: 6,
            activeEnergyKcal: 380, workoutMinutes: 30, heartRateBPM: 72,
            restingHeartRateBPM: 58, hrvSDNN: 62, sleepHours: 7.8,
            standHours: 9, mindfulMinutes: 12
        )
        let tired = HealthSnapshot(
            hasData: true, steps: 420, distanceMeters: 300, flightsClimbed: 0,
            activeEnergyKcal: 25, workoutMinutes: 0, heartRateBPM: 88,
            restingHeartRateBPM: 62, hrvSDNN: 28, sleepHours: 4.6,
            standHours: 0, mindfulMinutes: 0
        )
        healthSnapshot = active
        healthState = HealthStateResolver.resolve(active)
        applyHealthState(healthState)
        let activePeriod = character.animator.patrolPeriod
        let activeOK = (healthState.mood == .energetic || healthState.mood == .rested)
            && activePeriod <= 16

        healthSnapshot = tired
        healthState = HealthStateResolver.resolve(tired)
        applyHealthState(healthState)
        let tiredPeriod = character.animator.patrolPeriod
        let tiredOK = (healthState.mood == .needRest || healthState.mood == .tired)
            && tiredPeriod >= 24

        let events = HealthStateResolver.events(for: active, previous: tired)
        let eventOK = events.contains(.celebrateWorkout)
            && events.contains(.stepsMilestone(5000))
            && events.contains(.calmSession)
        // 久坐与夜间休息按时间段判定，用固定时刻覆盖全部 5 类健康事件。
        let noon = Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 1,
                                                              hour: 12, minute: 0))!
        let night = Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 1,
                                                               hour: 21, minute: 0))!
        var sedentary = HealthSnapshot()
        sedentary.hasData = true
        sedentary.steps = 3200
        sedentary.activeEnergyKcal = 90
        sedentary.sleepHours = 7.6
        sedentary.standHours = 0
        let standEvents = HealthStateResolver.events(for: sedentary, previous: HealthSnapshot(), now: noon)
        let restEvents = HealthStateResolver.events(for: tired, previous: HealthSnapshot(), now: night)
        let allEventsOK = eventOK && standEvents.contains(.standReminder)
            && restEvents.contains(.restSuggested)

        showHealthAura(.breathing)
        let auraOK = healthAura.mode == .breathing
        showHealthAura(.energy)
        let energyAuraOK = healthAura.mode == .energy
        showHealthAura(.milestone)
        let milestoneAuraOK = healthAura.mode == .milestone
        healthAura.hide()

        healthSnapshot = HealthSnapshot()
        healthState = .neutral
        applyHealthState(.neutral)
        let allOK = activeOK && tiredOK && allEventsOK && auraOK && energyAuraOK && milestoneAuraOK
        viewDebug = allOK
            ? "截图测试 · 健康自检通过（活力/疲惫 patrol \(Int(activePeriod))/\(Int(tiredPeriod))s，5 类事件与 3 种光环触发）"
            : "截图测试 · 健康自检失败 active=\(activeOK) tired=\(tiredOK) event=\(allEventsOK) aura=\(auraOK && energyAuraOK && milestoneAuraOK)"
    }

    // MARK: - 行走地图（定位路线 + 步数驱动）

    /// UI 测试用：用确定性演示路线验证「定位路线 + 步数 → 角色行走路线」的纯逻辑。
    func previewWalkingRouteSelfCheck() {
        let route = WalkingRoutePlanner.demoRoute()
        let length = WalkingRoutePlanner.polylineLength(route)
        let simplified = WalkingRoutePlanner.simplify(route, tolerance: 2)
        let stride = WalkingRoutePlanner.defaultStrideMeters

        // 0 步：角色停在起点，整条路线都还没走。
        let startPlan = WalkingRoutePlanner.plan(route: simplified, steps: 0, strideMeters: stride)
        let startOK: Bool = {
            guard let p = startPlan else { return false }
            return p.traveledMeters == 0 && p.progress == 0 && !p.completedRoute
                && p.lapCount == 0 && p.walkedPath.count == 1
                && WalkingRoutePlanner.distanceMeters(from: p.coordinate, to: route[0]) < 0.5
        }()

        // 1200 步：走 864 m，停在路线约 88% 处，留下 1000 步里程碑。
        let walkPlan = WalkingRoutePlanner.plan(route: simplified, steps: 1200, strideMeters: stride)
        let walkOK: Bool = {
            guard let p = walkPlan else { return false }
            let expected = 1200 * stride
            let lastWalked = p.walkedPath.last
            let headMatches = lastWalked.map {
                WalkingRoutePlanner.distanceMeters(from: $0, to: p.coordinate) < 0.5
            } ?? false
            return abs(p.traveledMeters - expected) < 0.001
                && !p.completedRoute && p.lapCount == 0
                && p.progress > 0.85 && p.progress < 0.92
                && headMatches
                && p.stepMarkers.count == 1 && p.stepMarkers[0].steps == 1000
                && p.remainingSteps > 0
        }()

        // 5000 步：超过路线长度后环形绕圈，已走完 3 圈，进度按当前圈重算。
        let loopPlan = WalkingRoutePlanner.plan(route: simplified, steps: 5000, strideMeters: stride)
        let loopOK: Bool = {
            guard let p = loopPlan else { return false }
            let expectedLaps = Int(floor(5000 * stride / length))
            return p.completedRoute && p.lapCount == expectedLaps && expectedLaps == 3
                && p.progress > 0.6 && p.progress < 0.7
                && p.walkedPath.count == simplified.count
                && p.stepMarkers.count == 5
                && p.remainingSteps > 0
        }()

        // 路线抽稀：间距 3 m 内的抖动点被清理，路线长度保持稳定。
        let noisy = route.flatMap { p -> [RouteCoordinate] in
            let jitter = RouteCoordinate(latitude: p.latitude + 0.00001,
                                         longitude: p.longitude + 0.00001)
            return [p, jitter]
        }
        let cleaned = WalkingRoutePlanner.cleaned(noisy, minimumSpacing: 3)
        let cleanedOK = cleaned.count < noisy.count
            && abs(WalkingRoutePlanner.polylineLength(cleaned) - length) < length * 0.02

        // 步幅推算：有 距离/步数 时按真实步幅，数据不足时回退默认值。
        let strideOK = abs(WalkingRoutePlanner.strideMeters(steps: 1000, distanceMeters: 780) - 0.78) < 0.001
            && WalkingRoutePlanner.strideMeters(steps: 0, distanceMeters: 0) == WalkingRoutePlanner.defaultStrideMeters

        // 整圈边界：步数刚好凑满一圈时进入绕圈，进度回到起点附近，仍提示剩余步数。
        let lapSteps = Int(ceil(length / stride))
        let boundaryPlan = WalkingRoutePlanner.plan(route: simplified, steps: lapSteps, strideMeters: stride)
        let boundaryOK: Bool = {
            guard let p = boundaryPlan else { return false }
            return p.completedRoute && p.lapCount == 1
                && p.progress >= 0 && p.progress < 0.01
                && p.remainingSteps > 0 && p.remainingSteps <= lapSteps
                && p.walkedPath.count == simplified.count
        }()

        // 沿路线取点的边界钳制：负距离回到起点，超出全长停在终点。
        let beforeStart = WalkingRoutePlanner.point(at: -50, along: simplified)
        let afterEnd = WalkingRoutePlanner.point(at: length + 50, along: simplified)
        let clampOK: Bool = {
            guard let start = beforeStart, let end = afterEnd,
                  let last = simplified.last else { return false }
            return WalkingRoutePlanner.distanceMeters(from: start.coordinate, to: simplified[0]) < 0.5
                && WalkingRoutePlanner.distanceMeters(from: end.coordinate, to: last) < 0.5
        }()

        let allOK = startOK && walkOK && loopOK && cleanedOK && strideOK && boundaryOK && clampOK
        viewDebug = allOK
            ? String(format: "截图测试 · 行走路线自检通过（route %.0f m，1200 步 %.0f m / %d%%，5000 步 %d 圈）",
                     length, 1200 * stride, Int((walkPlan?.progress ?? 0) * 100), loopPlan?.lapCount ?? 0)
            : "截图测试 · 行走路线自检失败 start=\(startOK) walk=\(walkOK) loop=\(loopOK) clean=\(cleanedOK) stride=\(strideOK) boundary=\(boundaryOK) clamp=\(clampOK)"
    }

    // MARK: - 世界地图持久化（M0 的“关掉再开还在原位”）

    private var worldMapURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("desk.worldmap")
    }

    func saveWorldMap() {
        guard let session = arView?.session else { return }
        let url = worldMapURL
        session.getCurrentWorldMap { map, error in
            guard let map else {
                if let error { print("[WorldMap] 保存失败: \(error)") }
                return
            }
            do {
                let data = try NSKeyedArchiver.archivedData(
                    withRootObject: map,
                    requiringSecureCoding: true
                )
                try data.write(to: url, options: .atomic)
            } catch {
                print("[WorldMap] 写入失败: \(error)")
            }
        }
    }

    func restoreWorldMapIfNeeded() {
        let url = worldMapURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let map = try? NSKeyedUnarchiver.unarchivedObject(
                ofClass: ARWorldMap.self,
                from: data
              ) else { return }
        runSession(restoring: map)
    }
}

// MARK: - ARSessionDelegate

extension ARStageController: ARSessionDelegate {

    /// 把设备朝向映射成 Vision 需要的图像朝向。
    /// ARKit 的 capturedImage 是横向 sensor 图像（宽 > 高），本项目只支持竖屏，
    /// 竖屏持握时传感器相对屏幕逆时针转了 90°，对应 Vision 的 .right。
    @MainActor static func visionOrientation() -> CGImagePropertyOrientation {
        switch UIDevice.current.orientation {
        case .landscapeLeft: return .up
        case .landscapeRight: return .down
        case .portraitUpsideDown: return .left
        case .portrait, .faceUp, .faceDown, .unknown: return .right
        @unknown default: return .right
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // 60fps 全量派发到主线程是耗电大头；
        // 手势时 25fps 外层派发（内层 HandTrackingManager 自己按 20fps 节流，
        // 外层略快于内层，避免两套时钟串联叠加拖慢手势），平时 12fps 足够
        // 慢速朝向摆动/气泡跟随/诊断。
        // 备注：角色骨骼动画与平面追踪由 RealityKit/ARKit 自己按采集帧率驱动，
        // 这里只是我们自己的 Swift 回调，降频不影响画面流畅度。
        let now = frame.timestamp
        let minInterval = handActivePlain ? 1.0 / 25 : 1.0 / 12
        guard now - lastFrameDispatch >= minInterval else { return }
        lastFrameDispatch = now

        let cameraTransform = frame.camera.transform
        let trackingState = frame.camera.trackingState

        // 手势放置或直接触摸：任一开启才跑手部检测（内部还有 20fps/8fps 节流）。
        if handActivePlain {
            self.pollHandGesture(
                frame: frame,
                viewSize: self.handViewSize,
                uiOrientation: self.handUIOrientationPlain,
                orientation: self.handOrientationPlain
            )
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            // 放置完成后自动让直接触摸生效；角色未放置时零 Vision 开销。
            let wasDirectTouchActive = self.directTouchActivePlain
            self.directTouchActivePlain = self.isDirectTouchEnabled && self.character.isPlaced
            if !wasDirectTouchActive && self.directTouchActivePlain {
                self.directTouchStatus = L10n.tr("directTouch.status.ready")
            }
            self.handActivePlain = self.gestureEnabledPlain || self.directTouchActivePlain
            // 旋转设备时 UIDevice.orientationDidChangeNotification 可能滞后或漏发，
            // 手部检测开启期间随帧刷新朝向缓存，避免 Vision 逆旋转错向导致指尖系统性偏移。
            if self.handActivePlain { self.refreshHandOrientation() }
            self.character.updateFacing(cameraTransform: cameraTransform)

            // Siri 对话气泡跟着角色嘴部与相机走，角色走动/旋转时不脱离嘴边。
            if self.speechBubble.isShown, let mouth = self.character.mouthWorldPosition {
                let cameraPos = SIMD3<Float>(
                    cameraTransform.columns.3.x,
                    cameraTransform.columns.3.y,
                    cameraTransform.columns.3.z
                )
                self.speechBubble.update(mouth: mouth, camera: cameraPos)
            }

            // 诊断文字按 4 Hz 刷新就够看，跟着 60 fps 刷会让 SwiftUI 一直重排。
            let now = CACurrentMediaTime()
            if now - self.lastDebugUpdate > 0.25 {
                self.lastDebugUpdate = now
                let debug = self.character.viewDiagnostics
                if debug != self.viewDebug { self.viewDebug = debug }
                let animation = self.character.animationDiagnostics
                if animation != self.animationDebug { self.animationDebug = animation }
            }

            guard self.phase == .initializing || self.phase == .scanning || self.phase == .readyToPlace else {
                return
            }
            switch trackingState {
            case .normal:
                self.phase = .readyToPlace
                self.hint = self.isImageTracking ? "把镜头对准那张图" : "点屏幕放置小月"
                self.scheduleAutoPlace()
            case .limited(let reason):
                self.hint = reason == .initializing ? "正在建立空间，请缓慢移动" : "跟踪受限，找有纹理的地面"
            case .notAvailable:
                self.hint = "相机不可用"
            }
        }
    }

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        let images = anchors.compactMap { $0 as? ARImageAnchor }
        let planes = anchors.compactMap { $0 as? ARPlaneAnchor }
        guard !meshes.isEmpty || !images.isEmpty || !planes.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let root = self.worldRoot {
                meshes.forEach { self.occlusion.upsert($0, in: root) }
            }
            images.forEach { self.placeOnImage($0) }
            planes.forEach { self.upsertPlane($0) }
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        let images = anchors.compactMap { $0 as? ARImageAnchor }
        let planes = anchors.compactMap { $0 as? ARPlaneAnchor }
        guard !meshes.isEmpty || !images.isEmpty || !planes.isEmpty else { return }
        // 网格/平面每帧都会微调，10Hz 更新足够跟手，省下大量主线程任务与网格重建；
        // 图片追踪的锚定必须跟满 60fps，不能节流，否则角色会从图上滑开。
        if images.isEmpty {
            let now = CACurrentMediaTime()
            guard now - lastAnchorDispatch >= 0.10 else { return }
            lastAnchorDispatch = now
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let root = self.worldRoot {
                meshes.forEach { self.occlusion.upsert($0, in: root) }
            }
            images.forEach { self.realignOnImage($0) }
            planes.forEach { self.upsertPlane($0) }
        }
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        let planes = anchors.compactMap { $0 as? ARPlaneAnchor }
        guard !meshes.isEmpty || !planes.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            meshes.forEach { self.occlusion.remove($0) }
            planes.forEach { self.planeScan.remove($0) }
            self.detectedPlaneCount = self.planeScan.horizontalPlaneCount
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.hint = "AR 会话异常：\(error.localizedDescription)"
        }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor [weak self] in
            self?.hint = "会话中断"
        }
    }
}

// MARK: - ARCoachingOverlayViewDelegate

extension ARStageController: ARCoachingOverlayViewDelegate {
    /// 扫描引导完成（识别到水平面）：隐藏引导层，露出青色圆盘让用户点击放置。
    nonisolated func coachingOverlayViewDidDeactivate(_ coachingOverlayView: ARCoachingOverlayView) {
        Task { @MainActor [weak self] in
            guard let self, self.isScanningToPlace else { return }
            self.coaching?.isHidden = true
            if self.detectedPlaneCount > 0 {
                self.hint = "已识别 \(self.detectedPlaneCount) 个平面 · 移动手指看圆盘落点，点击放置"
            }
        }
    }
}
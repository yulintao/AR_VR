import Foundation
import RealityKit
import ARKit
import UIKit
import QuartzCore

/// 角色实体的加载、缩放、动画与生命周期。
///
/// 缩放的逻辑不是“拍一个数字”，而是读取模型包围盒后按目标身高换算，
/// 这样换模型、换角色的真实身高都不用改代码。
@MainActor
final class CharacterController {

    /// 三种呈现方式：
    /// - `volume`：从多视角立绘反推出厚度剖面，生成真正有体积的封闭曲面（正反两片），
    ///   绕过去看得到躯干厚度，转 360° 都是实体；
    /// - `billboard`：一张精绘立绘做成始终朝向相机的立牌，观感最像原画，但它是平面；
    /// - `mesh`：程序化 USDZ 体块，有真实体积和面部朝向，但只是代理模型。
    enum RenderMode {
        case depthMesh
        case volume
        case billboard
        case mesh
    }

    enum LoadState: Equatable {
        case idle
        case loading
        case ready(usedPlaceholder: Bool)
        case failed(String)
    }

    /// 默认加载骨骼 USDZ：真 3D 网格、360° 可看、带待机动画。
    /// 骨骼资产加载失败时才按这里指定的降级模式退回。
    var renderMode: RenderMode = .depthMesh

    private(set) var root: Entity?
    private(set) var state: LoadState = .idle
    var onStateChange: ((LoadState) -> Void)?
    /// 舞蹈自然播完一遍后停在站立姿势时触发，供上层更新提示文案。
    var onDanceFinished: (() -> Void)?

    /// 动态层：剪辑动画 + 程序化动作，两者由它统一调度。
    let animator = CharacterAnimator()

    /// 已放置的角色朝向是否需要跟随相机（false 时固定朝向，桌面场景更稳）。
    var followsCameraYaw: Bool = false

    private var currentAnchor: AnchorEntity?
    /// 路线行走专用移动层。真机上 AnchorEntity(world:) 的 transform 会被 ARKit
    /// 的锚点更新循环覆盖，每帧写它会出现"角色走两步又被拉回原位"。
    /// 改成锚点固定不动，移动这个普通 Entity，transform 由 RealityKit 稳定应用。
    private weak var routeMover: Entity?
    /// 用户手动旋转的专用父节点。角色模型挂在它下面，骨骼动画/呼吸/舞步都只写
    /// 子节点，永远碰不到这个 pivot，所以手指拖动转到哪个角度就稳定停在哪。
    private weak var yawPivot: Entity?
    private var isBillboard = false
    /// 体积模型：真实网格，朝向固定，绕过去看的是它的侧面而不是换一张图。
    private var isVolume = false
    private var volumeBaseScale: Float = 1
    /// 截图诊断： USDZ 原始包围盒高度与换算出的缩放，确认 AR 里的真实身高。
    private var debugScaleInfo: String = ""
    /// 截图诊断：骨骼资产到底加载成功，还是异常回退到了占位体。
    private var assetDebug: String = "-"
    /// 用户拖拽产生的额外偏航角，叠加在放置时的正面朝向上。
    private var manualYaw: Float = 0
    /// 用户语音/手势调整的角色缩放（挂在 yawPivot 上，不跟骨骼/呼吸/root.scale 抢写）。
    private var userScale: Float = 1
    private let minUserScale: Float = 0.6
    private let maxUserScale: Float = 1.8
    /// 转一圈（360°）用的一次性计时器：按 30fps 累加偏航，不长期占用 display link。
    private var spinTimer: Timer?
    private var spinRemaining: Float = 0
    /// 骨骼资产没有动画可播时的兜底呼吸驱动，保证她不会像石膏一样钉在原地。
    private var breathTimer: Timer?
    private var breathTime: Float = 0
    private var breathBaseScale: SIMD3<Float> = SIMD3<Float>(repeating: 1)
    private var breathBasePosition: SIMD3<Float> = .zero

    /// RealityKit 的播放控制器。不显式停掉 Idle 再播 Dance，两个剪辑会互相抢骨架。
    private var idlePlayback: AnimationPlaybackController?
    private var effectPlayback: AnimationPlaybackController?
    private var dancePlayback: AnimationPlaybackController?
    /// 走路剪辑的播放控制器。walk 与 idle 同时播会互相抢骨架，必须显式停掉。
    private var walkPlayback: AnimationPlaybackController?

    /// RealityKit 把 USDZ 里的多个 SkelAnimation 合并成一条通用动画，
    /// 剪辑名拿不到，所以改成在同一条时间轴上按帧段播放。USD 的 30 fps 时间码：
    /// 1–83 帧是协调走路，84–573 帧是原创舞蹈，
    /// 574–618 帧是烘焙进同一条时间轴的右手挥手打招呼（1.5s），
    /// 619–676 帧是仰面躺平在沙滩上的放松姿势（1.93s）。
    private let walkStart: TimeInterval = 1.0 / 30.0
    private let walkEnd: TimeInterval = 83.0 / 30.0
    private let danceStart: TimeInterval = 84.0 / 30.0
    private let danceEnd: TimeInterval = 573.0 / 30.0
    private let waveStart: TimeInterval = 574.0 / 30.0
    private let waveEnd: TimeInterval = 618.0 / 30.0
    private let lieStart: TimeInterval = 619.0 / 30.0
    private let lieEnd: TimeInterval = 676.0 / 30.0
    /// 打招呼挥手是否正在播放（供上层调试与截图自检）。
    private(set) var isWaving = false
    /// 是否正在躺平/已躺平（供上层调试与截图自检）。
    private(set) var isLying = false
    /// 绕圈行走用 CADisplayLink 跟屏幕刷新同频，Timer 的 10 Hz 会明显一顿一顿。
    private final class PatrolLinkTarget: NSObject {
        weak var owner: CharacterController?
        @objc func tick(_ link: CADisplayLink) {
            // checkClipLoops 是 @MainActor，必须经 Task 跳回主线程（Swift 并发要求）。
            Task { @MainActor in owner?.checkClipLoops() }
        }
    }
    private var patrolDisplayLink: CADisplayLink?
    private var patrolLinkTarget: PatrolLinkTarget?

    /// 绕圈行走：圆心取开始走路时的位置，半径 8 cm，5 秒一圈。
    private var patrolCenter: SIMD3<Float>?
    private var patrolAngle: Float = 0
    private var patrolRadius: Float = 0.08
    private var patrolPeriod: Float = 5.0
    private var lastClipTick: CFTimeInterval = 0

    /// 用户屏幕上画的巡游路线（世界坐标路点）。非空时「走动」沿路线行走，
    /// 否则退回原来的绕小圈。速度刻意放慢，桌面微缩场景更像散步。
    private var routePoints: [SIMD3<Float>] = []
    private var userRouteCount: Int = 0
    private var routeIndex: Int = 0
    private var isFollowingRoute = false
    /// 24 cm 高的桌面角色，10 cm/s 大约是 0.4 个身高/秒，能看出在走又不至于冲出桌面。
    private let routeSpeed: Float = 0.10
    var hasRoute: Bool { routePoints.count >= 2 }
    var routeCount: Int { userRouteCount }
    /// 已经被替换成的新路线会整体覆盖；重复的相邻点会被忽略。
    /// 用户画的开放折线会"展开"成往返闭环：A→B→C→B→A，
    /// 这样走到末端会沿原路折返，而不是从 C 直_line_ 跳回 A 抄近路。
    func setRoute(_ points: [SIMD3<Float>]) {
        var cleaned: [SIMD3<Float>] = []
        for p in points {
            if let last = cleaned.last, simd_distance(last, p) < 0.006 { continue }
            cleaned.append(p)
        }
        userRouteCount = cleaned.count
        // 展开成往返路径：原路点 + 反向的内部点（不含两端）。
        // [A,B,C] -> [A,B,C,B]；首尾相接时最后一段 B→A 正是返程。
        var expanded = cleaned
        if cleaned.count > 2 {
            expanded.append(contentsOf: cleaned.dropFirst().dropLast().reversed())
        }
        routePoints = expanded
        routeIndex = 0
        // 画路线时角色可能已经在绕圈走。马上切到路线模式，
        // 不要等用户再点一次「沿路线走」才发现没反应。
        if animator.isPatrolling {
            isFollowingRoute = hasRoute
            lastClipTick = CACurrentMediaTime()
        }
    }
    func clearRoute() {
        routePoints.removeAll()
        userRouteCount = 0
        routeIndex = 0
        isFollowingRoute = false
    }

    /// 诊断用：当前实际会用的舞蹈剪辑来源。
    private var danceClipSource: String = "根舞"

    /// Swift 侧全身舞蹈驱动。不依赖 RealityKit 是否暴露 USDZ 的额外剪辑。
    private(set) var isDancing = false
    private var danceTimer: Timer?
    private var danceTime: Float = 0
    private var danceBasePosition: SIMD3<Float> = .zero
    private var danceBaseRotation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var danceBaseScale: SIMD3<Float> = SIMD3<Float>(repeating: 1)
    /// 当前跳的是 USDZ 内置骨骼剪辑，还是 Swift 侧根变换兜底。两者不能同时写根节点。
    private var usesSkeletalDance = false

    /// 当前桌前是否已经站着人。自动放置逻辑靠它判断要不要再放一次。
    var isPlaced: Bool { root != nil }
    /// 当前角色锚点的世界矩阵，移动后给控制器回写 lastPlacement 用。
    /// 角色真实的世界变换。走路时位置写在 routeMover 上，不能只读锚点，
    /// 否则画路线/截图测试拿到的 origin 会落后于角色实际位置。
    var worldTransform: simd_float4x4? {
        guard let anchor = currentAnchor else { return nil }
        if let mover = routeMover {
            return anchor.transform.matrix * mover.transform.matrix
        }
        return anchor.transform.matrix
    }
    /// 角色脚下的世界位置（含路线位移）。
    var worldPosition: SIMD3<Float>? { worldTransform?.translation }
    /// 当前用户缩放系数（语音「变大/变小」调整，供诊断与气泡高度同步）。
    var currentUserScale: Float { userScale }
    /// 嘴部世界位置：气泡贴着这里显示。模型缩放到 realWorldHeight，嘴约在身高 82% 处。
    var mouthWorldPosition: SIMD3<Float>? {
        guard let pos = worldPosition else { return nil }
        return SIMD3<Float>(pos.x, pos.y + YinYueProfile.realWorldHeight * 0.82 * userScale, pos.z)
    }

    /// 从 yawPivot 真实四元数回读的世界偏航角（含锚点朝向）。
    /// 3D 骨骼模型不会走 updateFacing 锁定 frontYaw，因此对齐海滩时必须读这个真实值，
    /// 不能用放置偏航角 + 3/4 展示角去猜（模拟器和真机上都会差 20° 以上）。
    var renderedWorldYaw: Float {
        guard let pivot = yawPivot else { return 0 }
        let anchorYaw = currentAnchor.map { Self.yaw(from: $0.transform.rotation) } ?? 0
        return 2 * atan2(pivot.transform.rotation.imag.y, pivot.transform.rotation.real) + anchorYaw
    }

    /// 直接从 RealityKit 场景图回读 yawPivot 的真实世界偏航角（含锚点实际渲染变换）。
    var renderedPivotWorldYaw: Float {
        guard let pivot = yawPivot else { return 0 }
        let t = pivot.convert(transform: .identity, to: nil)
        return 2 * atan2(t.rotation.imag.y, t.rotation.real)
    }

    /// 角色渲染网格的世界包围盒中心，用来核对躺下后身体实际落在何处。
    var visualCenterWorld: SIMD3<Float>? {
        guard let root else { return nil }
        return root.visualBounds(relativeTo: nil).center
    }

    /// 角色真实渲染包围盒在屏幕上的投影矩形（含缩放、躺姿、朝向），
    /// 供手势「捏合人物拿起」精确命中；比按固定身高估算的矩形更贴合实际画面。
    func screenBounds(in arView: ARView, padding: CGFloat = 22) -> CGRect? {
        guard let root else { return nil }
        let bounds = root.visualBounds(relativeTo: nil)
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for x in [bounds.min.x, bounds.max.x] {
            for y in [bounds.min.y, bounds.max.y] {
                for z in [bounds.min.z, bounds.max.z] {
                    guard let p = arView.project(SIMD3<Float>(x, y, z)) else { continue }
                    minX = min(minX, p.x)
                    maxX = max(maxX, p.x)
                    minY = min(minY, p.y)
                    maxY = max(maxY, p.y)
                }
            }
        }
        guard minX.isFinite, minY.isFinite, maxX > minX, maxY > minY else { return nil }
        return CGRect(x: minX - padding, y: minY - padding,
                      width: maxX - minX + padding * 2,
                      height: maxY - minY + padding * 2)
    }

    /// 当前特效剪辑时间码（躺下帧段 619–676 → 20.63–22.53s），诊断是否播完定格。
    var effectClipTime: Float { effectPlayback.map { Float($0.time) } ?? -1 }

    /// 当前实际偏航角（弧度），供指令全链路自检读取。
    var currentYaw: Float { (frontYaw ?? 0) + manualYaw }
    /// 角色朝向是否已由 updateFacing 锁定（放置后下一帧才为 true）。
    var hasResolvedYaw: Bool { frontYaw != nil }

    /// 是否正在平滑转一圈（spinOnce 的计时器仍在跑）。
    var isSpinning: Bool { spinTimer != nil }

    /// 截图测试诊断：把 pivot 的真实偏航角与锚点位置暴露给 HUD，
    /// 用来区分"按钮没触发"和"旋转被动画覆盖"两种故障。
    var interactionDebug: String {
        let front = (frontYaw ?? 0) * 180 / .pi
        let manual = manualYaw * 180 / .pi
        let pos = worldPosition ?? SIMD3<Float>(repeating: .nan)
        // 回读 pivot 的真实四元数并换算成世界偏航（加上锚点偏航），
        // 才能和 frontYaw + manualYaw 同一坐标系比较，判断"写了 yawPivot 但实体没跟着转"是哪种故障。
        var pivotAngle: Float = 0
        if let p = yawPivot {
            let q = p.transform.rotation
            let anchorYaw = currentAnchor.map { Self.yaw(from: $0.transform.rotation) } ?? 0
            pivotAngle = (2 * atan2(q.imag.y, q.real) + anchorYaw) * 180 / .pi
        }
        let parent = root?.parent?.name ?? "nil"
        let clips = root?.availableAnimations.compactMap { $0.name }.joined(separator: "/") ?? "-"
        let walkTime = walkPlayback.map { $0.time.isFinite ? String(format: "%.2f", $0.time) : "-" } ?? "-"
        var routeState = ""
        if !routePoints.isEmpty {
            let target = routePoints[routeIndex]
            // 3D 剩余距离：选点定位的路线可能跨桌面/地面，只看 XZ 会误判"已到达"。
            let remain = simd_length(target - pos)
            routeState = String(format: " route %d/%d(%@) remain %.3f walkT%@",
                                routeIndex, routePoints.count,
                                isFollowingRoute ? "on" : "off", remain, walkTime)
        }
        return String(format: "yaw %.0f+%.0f°/q%.0f pos %.3f,%.3f parent=%@ joints=%d(%@) clips=%@ animN=%d asset=%@ wave=%@ lie=%@ scale[%@]%@",
                      front, manual, pivotAngle, pos.x, pos.y, parent,
                      animator.jointCount, animator.walkDebug, clips,
                      root?.availableAnimations.count ?? -1, assetDebug,
                      isWaving ? "on" : "off", isLying ? "lie" : "-", debugScaleInfo, routeState)
    }

    /// 截图测试用：把偏航角设成绝对值（不是增量），便于验证 pivot 是否真的驱动渲染。
    func debugSetYaw(_ degrees: Float) {
        manualYaw = degrees * .pi / 180 - (frontYaw ?? 0)
        applyYaw(degrees * .pi / 180)
    }

    /// 直接把角色朝向设为世界偏航角（弧度），用于躺上沙滩椅时与椅子轴线对齐。
    func setWorldYaw(_ yaw: Float) {
        applyYaw(yaw)
        frontYaw = yaw
        manualYaw = 0
    }
    /// 深度建模任务，换放置位置时取消上一次，避免旧结果盖到新锚点上。
    private var depthBuildTask: Task<Void, Never>?
    private var billboardStartedAt: CFTimeInterval = 0
    private var speakUntil: CFTimeInterval = 0

    // MARK: - 多角度立牌状态

    private struct BillboardView {
        let name: String
        let aspect: Float
        /// 呼吸循环的所有帧材质。只有一张时就是静态立牌。
        let frames: [PhysicallyBasedMaterial]
    }

    /// 预先加载的四个角度。切贴图只换材质，不重建实体，切起来不掉帧。
    private var billboardViews: [String: BillboardView] = [:]
    /// 角色"正面"朝向的方位角（放置那一刻对准相机），之后不再变。
    private var frontYaw: Float?
    private var currentViewName: String = ""
    /// 立牌基础缩放：attach 按高度算出来的值，切视图时只改 x 分量。
    private var billboardBaseScale: Float = 1
    /// 当前方位角（度）与正在用的视图，供 HUD 显示，方便真机上核对阈值。
    private(set) var billboardDeltaDegrees: Float = 0
    private(set) var billboardViewLabel: String = "正面"
    /// 当前呼吸帧序号，-1 表示需要强制刷新。
    private var currentFrameIndex = -1

    /// 给 UI 用的一行诊断文字。
    var viewDiagnostics: String {
        if isVolume {
            return String(format: "立体网格 · 固定朝向 %.0f°", (frontYaw ?? 0) * 180 / .pi)
        }
        guard isBillboard else { return "" }
        return String(format: "%@ · δ %.0f°", billboardViewLabel, billboardDeltaDegrees)
    }

    /// 真机诊断：舞蹈剪辑到底来自哪条路径，HUD 上直接看得到。
    var animationDiagnostics: String {
        let names = root?.availableAnimations.map { $0.name ?? "(unnamed)" } ?? []
        return names.isEmpty ? "根舞" : "包内 · " + names.joined(separator: "/")
    }

    // MARK: - 放置

    func place(into arView: ARView, worldTransform: simd_float4x4, assetURL: URL? = nil) {
        remove()
        manualYaw = 0

        // 用世界锚点而不是 ARAnchor：RealityKit 的 AnchorEntity(anchor:) 要求
        // ARAnchor & HasAnchoring，裸 ARAnchor 不满足，编译期就会报没有匹配的初始化器。
        // 锚点只保留平移，朝向全部交给 yawPivot：ARKit/RealityKit 会重解释
        // AnchorEntity(world:) 带入的旋转（transform.rotation 与真实渲染朝向可差 90°），
        // 一旦 applyYaw 扣掉这个虚拟 anchorYaw，角色躺下方向就会与沙滩椅错位。
        var anchorTransform = worldTransform
        anchorTransform.columns.0 = SIMD4<Float>(1, 0, 0, 0)
        anchorTransform.columns.1 = SIMD4<Float>(0, 1, 0, 0)
        anchorTransform.columns.2 = SIMD4<Float>(0, 0, 1, 0)
        pendingPlacementYaw = Self.yaw(from: simd_quatf(worldTransform))
        let anchorEntity = AnchorEntity(world: anchorTransform)
        anchorEntity.name = "character.anchor"
        arView.scene.addAnchor(anchorEntity)
        currentAnchor = anchorEntity

        state = .loading
        onStateChange?(state)

        let targetHeight = YinYueProfile.realWorldHeight

        // 拍照造角色传进来的 assetURL 始终优先；包内骨骼资产则由开关控制，
        // 避免当前贴图质量不达标的 USDZ 把精绘立牌挤掉。
        let bundledRigged = YinYueProfile.useRiggedAsset
            ? Bundle.main.url(forResource: YinYueProfile.riggedModelName, withExtension: "usdz")
            : nil
        if let rigged = assetURL ?? bundledRigged {
            isBillboard = false
            // 骨骼资产是实体：朝向锁死，绕桌一圈看到的是真侧面和真背面
            isVolume = true
            Task {
                do {
                    self.assetDebug = "loading"
                    let entity = try await Entity.load(contentsOf: rigged)
                    self.assetDebug = "ok"
                    self.attach(entity, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
                } catch {
                    self.assetDebug = "fail:\(error.localizedDescription)"
                    print("[Character] 骨骼资产加载失败：\(error)")
                    let fallback = PlaceholderFigure.build()
                    self.attach(fallback, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: true)
                }
            }
            return
        }

        // 骨骼资产（小月本体）：带 UsdSkel 骨架与待机动画，同样锁朝向、可绕看
        if YinYueProfile.preferRiggedBase,
           let base = Bundle.main.url(forResource: YinYueProfile.riggedBaseModelName, withExtension: "usdz") {
            isBillboard = false
            isVolume = false
            Task {
                do {
                    let entity = try await Entity.load(contentsOf: base)
                    self.attach(entity, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
                } catch {
                    print("[RiggedBase] 加载失败：\(error)")
                    if let billboard = self.makeBillboard() {
                        self.isBillboard = true
                        self.attach(billboard, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
                    }
                }
            }
            return
        }

        // 深度建模：Core ML 估深度 → Metal 生成网格 → 自写 USDA → 自封 USDZ。
        // 第一次跑要几百毫秒到两秒，先拿立牌占位，建完再换，桌上不空着。
        if renderMode == .depthMesh {
            isVolume = false
            if let billboard = makeBillboard() {
                isBillboard = true
                attach(billboard, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
            }
            startDepthBuild(anchor: anchorEntity, targetHeight: targetHeight)
            return
        }

        // 立牌优先：立绘是精绘资产，观感远超体块代理模型。
        if renderMode == .volume,
           let url = Bundle.main.url(forResource: YinYueProfile.volumeModelName, withExtension: "usdz") {
            isBillboard = false
            isVolume = true
            Task {
                do {
                    let entity = try await Entity.load(contentsOf: url)
                    self.attach(entity, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
                } catch {
                    // 体积模型加载失败就退回立牌，别让桌上空着
                    self.isVolume = false
                    if let billboard = self.makeBillboard() {
                        self.isBillboard = true
                        self.attach(billboard, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
                    }
                }
            }
            return
        }
        isVolume = false

        if renderMode == .billboard, let billboard = makeBillboard() {
            isBillboard = true
            attach(billboard, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
            return
        }

        isBillboard = false
        if let url = Bundle.main.url(forResource: YinYueProfile.modelName, withExtension: "usdz") {
            Task {
                do {
                    let entity = try await Entity.load(contentsOf: url)
                    self.attach(entity, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
                } catch {
                    let fallback = PlaceholderFigure.build()
                    self.attach(fallback, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: true)
                }
            }
        } else {
            let fallback = PlaceholderFigure.build()
            attach(fallback, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: true)
        }
    }

    /// 用立绘贴图建一张带透明通道的竖直平面。
    /// 面朝向 +Z，之后每帧绕 Y 轴转成面向相机；平面本身是 1×1 的正方形，
    /// 宽度靠 `scale.x` 按贴图宽高比拉伸，切视图时只改这个比例。
    private func makeBillboard() -> ModelEntity? {
        billboardViews.removeAll()

        guard let front = loadView(viewName: YinYueProfile.billboardFront) else { return nil }
        billboardViews[front.name] = front

        let mesh = MeshResource.generatePlane(width: 1.0, height: 1.0, cornerRadius: 0)
        let entity = ModelEntity(mesh: mesh, materials: [front.frames[0]])
        entity.name = "yinyue.billboard"
        entity.scale = SIMD3<Float>(front.aspect, 1.0, 1.0)
        currentViewName = front.name
        frontYaw = nil
        return entity
    }

    func remove() {
        if isDancing {
            isDancing = false
            animator.isDancing = false
            usesSkeletalDance = false
            danceTimer?.invalidate()
            danceTimer = nil
        }
        isLying = false
        isWalkingToTarget = false
        onWalkToArrive = nil
        clearRoute()
        stopAllAnimations()
        stopSpin()
        danceClipSource = "根舞"
        animator.stop()
        stopBreathFallback()
        currentAnchor?.removeFromParent()
        currentAnchor = nil
        routeMover = nil
        yawPivot = nil
        lastPivotYaw = nil
        root = nil
        isBillboard = false
        isVolume = false
        userScale = 1
        frontYaw = nil
        state = .idle
        onStateChange?(state)
    }

    /// 后台暂停 / 前台恢复所有动画驱动，不卸载角色，回前台原地继续。
    func pauseAnimations() {
        animator.stopDisplayLink()
        stopClipLoopTimer()
        stopSpin()
    }

    func resumeAnimations() {
        guard root != nil else { return }
        animator.startDisplayLinkIfNeeded()
        if animator.isPatrolling || isDancing || isWaving || isLying || isWalkingToTarget {
            startClipLoopTimer()
        }
    }

    /// 图片追踪时用：图在动，角色得跟着动。
    /// 只改锚点变换，不重载模型，所以每帧调用也不会有明显开销。
    func align(to worldTransform: simd_float4x4) {
        guard let anchor = currentAnchor else { return }
        anchor.setTransformMatrix(worldTransform, relativeTo: nil)
    }

    /// 开/关「走路」。骨骼资产播放 USDZ 里烘焙好的 walk 剪辑：
    /// 只有腿部骨架在动，锚点和画面都不平移；idle 剪辑则让双臂自然垂放。
    /// Apple Health 驱动的角色活力：只调巡逻节奏、半径与兜底呼吸周期，
    /// 不抢 USDZ 骨骼动画的所有权，也不改变放置/朝向/世界锚点逻辑。
    func applyHealthState(_ state: HealthCharacterState) {
        patrolPeriod = state.patrolPeriod
        patrolRadius = state.patrolRadius
        animator.patrolPeriod = state.patrolPeriod
        animator.patrolRadius = state.patrolRadius
        animator.breathPeriod = state.breathPeriod
    }

    func setPatrolling(_ enabled: Bool) {
        animator.setPatrolling(enabled)
        guard let root else { return }

        if enabled {
            if isDancing { stopDance() }
            if isLying { stopLieDown() }
            isWalkingToTarget = false
            onWalkToArrive = nil
            // 起点取角色当前真实位置（含上一次的 mover 位移）。
            let start = worldPosition ?? currentAnchor?.transform.translation ?? .zero
            // 绕圈圆心往后退一个半径，让第 0 帧的目标正好是 start，
            // 不会一开走就瞬移 8cm 到圆周上。
            patrolCenter = start - SIMD3<Float>(patrolRadius, 0, 0)
            patrolAngle = 0
            // 保留 mover 当前位移：角色从她站着的地方出发，不跳回锚点。
            // 有画好的路线就沿路线走，否则退回绕小圈。
            isFollowingRoute = hasRoute
            routeIndex = 0
            lastClipTick = CACurrentMediaTime()
            // 路线位移由显示链接驱动，必须与"资产有没有可播骨骼剪辑"解耦：
            // 以前在 availableAnimations.first 为空时提前 return，导致 isFollowingRoute
            // 不置位、显示链接也不启动，点了「沿路线走」角色纹丝不动。
            startClipLoopTimer()
            idlePlayback?.stop()
            idlePlayback = nil
            effectPlayback?.stop()
            effectPlayback = nil
            walkPlayback?.stop()
            if let clip = root.availableAnimations.first {
                walkPlayback = root.playAnimation(clip, transitionDuration: 0.2)
                walkPlayback?.time = walkStart
                print("[Character] 播放走路帧段 \(walkStart)-\(walkEnd)s")
            } else {
                print("[Character] 无骨骼走路剪辑，仅按路线移动")
            }
        } else {
            walkPlayback?.stop()
            walkPlayback = nil
            patrolCenter = nil
            isFollowingRoute = false
            if !isDancing { playIdle() }
            // playIdle() 会创建 idlePlayback，旧条件 `idlePlayback == nil` 永远不成立，
            // 导致走路停止后这个 120Hz 的循环检查器一直空转。没有巡逻/骨骼舞蹈时
            // 它没有工作可做，必须停掉，否则待机也持续耗电。
            if !animator.isPatrolling && !(isDancing && usesSkeletalDance) {
                stopClipLoopTimer()
            }
        }
    }

    /// 走路/舞蹈都共用同一条动画，靠时间码分段。到段尾就把时间拨回段首，
    /// 视觉上就是无缝循环，且不会把另一段（例如走路）误播出来。
    private func startClipLoopTimer() {
        guard patrolDisplayLink == nil else { return }
        let target = PatrolLinkTarget()
        target.owner = self
        let link = CADisplayLink(target: target, selector: #selector(PatrolLinkTarget.tick(_:)))
        // 30fps 足够：这个 link 只做路线/绕圈位移、朝向缓动与骨骼剪辑的循环边界检查，
        // 位移与缓动都按 dt 积分，与帧率无关；RealityKit 的 AnimationPlaybackController
        // 走自己的渲染循环，不受本 CADisplayLink 的 preferredFramesPerSecond 影响。
        // 在 120Hz ProMotion 上不锁帧会每秒额外派发 120 次 MainActor Task，白耗电量。
        link.preferredFramesPerSecond = 30
        link.add(to: .main, forMode: .common)
        patrolLinkTarget = target
        patrolDisplayLink = link
        lastClipTick = CACurrentMediaTime()
    }

    private func stopClipLoopTimer() {
        patrolDisplayLink?.invalidate()
        patrolDisplayLink = nil
        patrolLinkTarget = nil
    }

    private func checkClipLoops() {
        let now = CACurrentMediaTime()
        let dt = Float(min(now - lastClipTick, 0.5))
        lastClipTick = now

        if animator.isPatrolling {
            if isFollowingRoute {
                advanceAlongRoute(dt: dt)
            } else {
                advancePatrol(dt: dt)
            }
            if let playback = walkPlayback, playback.time >= walkEnd {
                playback.time = walkStart
            }
        }
        // 跳完一遍就停在站立姿势，不再无限循环：
        // stopDance() 会调 playIdle()(定格第 1 帧双臂下垂的站姿) 并释放循环检查器。
        if isDancing, usesSkeletalDance, let playback = dancePlayback,
           Self.danceReachedEnd(playback.time) {
            finishDanceStanding()
        }
        // 打招呼挥手播完就回到垂手站姿，避免卡在举手帧或回落到走路开头。
        if isWaving, let playback = effectPlayback, playback.time >= waveEnd - 1.0 / 30.0 {
            finishWave()
        }
        // 走到沙滩目标点：按水平距离推进，接近时触发到达回调并转入躺下。
        if isWalkingToTarget {
            advanceWalkToTarget(dt: dt)
        }
        // 躺下动画播到最后一帧就定格在仰面躺平姿势（不循环、不回站姿）。
        if isLying, let playback = effectPlayback, playback.time >= lieEnd - 1.0 / 30.0 {
            playback.time = lieEnd - 1.0 / 30.0
            playback.pause()
            stopClipLoopTimer()
        }
    }

    /// 一次性走向指定世界坐标（不循环），到达后回调。用于「走上沙滩躺下」。
    private var isWalkingToTarget = false
    /// 是否正在走向指定站位（供指令动作自检读取）。
    var isWalking: Bool { isWalkingToTarget }
    private var walkToTarget: SIMD3<Float> = .zero
    private var walkToArrivalYaw: Float?
    private var onWalkToArrive: (() -> Void)?
    private var walkToElapsed: Float = 0
    private var walkToInitialDistance: Float = 0

    func walkTo(_ target: SIMD3<Float>, arrivalYaw: Float? = nil, onArrive: (() -> Void)? = nil) {
        guard let root else { return }
        // 新的走向目标优先于上一段未完成的 walkTo（例如连续点沙滩椅/起身）。
        onWalkToArrive = nil
        stopLieDown()
        if isDancing { stopDance() }
        animator.setPatrolling(false)
        isWaving = false
        effectPlayback?.stop()
        effectPlayback = nil
        idlePlayback?.stop()
        idlePlayback = nil
        walkPlayback?.stop()
        walkPlayback = nil

        let current = worldPosition
        walkToInitialDistance = current.map {
            simd_length(SIMD2<Float>(target.x - $0.x, target.z - $0.z))
        } ?? 0
        isWalkingToTarget = true
        walkToTarget = target
        walkToArrivalYaw = arrivalYaw
        onWalkToArrive = onArrive
        walkToElapsed = 0
        lastClipTick = CACurrentMediaTime()
        startClipLoopTimer()

        if let clip = root.availableAnimations.first {
            walkPlayback = root.playAnimation(clip, transitionDuration: 0.2)
            walkPlayback?.time = walkStart
        }
    }

    private func advanceWalkToTarget(dt: Float) {
        walkToElapsed += dt
        guard let current = worldPosition else { return }
        let toTarget = SIMD3<Float>(walkToTarget.x - current.x, 0, walkToTarget.z - current.z)
        let dist = simd_length(toTarget)
        // 到达阈值 3mm；兜底时长按实际距离留足余量，避免真机丢帧/省电降频时
        // 半路提前触发超时、还没走到椅子就直接躺下。
        let timeout = max(10.0, walkToInitialDistance / routeSpeed * 3.5 + 3.0)
        if dist < 0.003 || walkToElapsed > timeout {
            finishWalkToTarget()
            return
        }
        let step = min(routeSpeed * dt, dist)
        let dir = toTarget / dist
        moveMover(to: SIMD3<Float>(current.x + dir.x * step,
                                   walkToTarget.y,
                                   current.z + dir.z * step))
        // 最后 0.20 m 逐步把朝向从行进方向过渡到椅子轴线，躺下时不再瞬间硬转 90°。
        var targetYaw = atan2(dir.x, dir.z)
        if let arrivalYaw = walkToArrivalYaw, dist < 0.20 {
            let t: Float = min(1, max(0, (0.20 - dist) / 0.18))
            let blend = t * t * (3 - 2 * t)
            var d: Float = arrivalYaw - targetYaw
            while d > Float.pi { d -= 2 * Float.pi }
            while d < -Float.pi { d += 2 * Float.pi }
            targetYaw += d * blend
        }
        face(targetYaw, dt: dt)
        if let playback = walkPlayback, playback.time >= walkEnd {
            playback.time = walkStart
        }
    }

    private func finishWalkToTarget() {
        isWalkingToTarget = false
        walkToArrivalYaw = nil
        walkPlayback?.stop()
        walkPlayback = nil
        let done = onWalkToArrive
        onWalkToArrive = nil
        done?()
    }

    /// 播放烘焙进主剪辑的沙滩躺平帧段（619–676），播完定格在仰面躺平姿势。
    func playLieDown() {
        guard let root, let clip = root.availableAnimations.first, !isDancing else { return }
        stopBreathFallback()
        isWalkingToTarget = false
        onWalkToArrive = nil
        walkPlayback?.stop()
        walkPlayback = nil
        idlePlayback?.stop()
        idlePlayback = nil
        isLying = true
        // 躺姿帧段本身已带 45° 抬起的靠背角度，与折叠沙滩椅贴合，无需额外俯仰。
        effectPlayback?.stop()
        effectPlayback = root.playAnimation(clip, transitionDuration: 0, startsPaused: false)
        effectPlayback?.time = lieStart
        startClipLoopTimer()
        animator.play(.idle)
    }

    /// 停止躺平并回到垂手站姿。
    func stopLieDown() {
        guard isLying else { return }
        isLying = false
        effectPlayback?.stop()
        effectPlayback = nil
        playIdle()
        stopClipLoopTimer()
    }

    /// 挥手收尾：停掉特效剪辑并回到垂手站姿。
    func finishWave() {
        guard isWaving else { return }
        isWaving = false
        effectPlayback?.stop()
        effectPlayback = nil
        playIdle()
        if !animator.isPatrolling && !(isDancing && usesSkeletalDance) {
            stopClipLoopTimer()
        }
    }

    /// 舞蹈是否播到段尾。留 1 帧容差，避免 RealityKit 时间码卡在 danceEnd 前一点点而不触发。
    static func danceReachedEnd(_ time: TimeInterval,
                                end: TimeInterval = 573.0 / 30.0) -> Bool {
        time >= end - 1.0 / 30.0
    }

    /// 舞蹈收尾：停在站立姿势并通知上层，不再回到舞蹈开头循环。
    func finishDanceStanding() {
        guard isDancing else { return }
        stopDance()
        onDanceFinished?()
    }

    /// 有界闭环微调：按世界坐标增量平移 mover，不触碰锚点与朝向。
    /// 用于躺下后把渲染网格中心精确贴合沙滩椅中心。
    func nudge(by worldDelta: SIMD3<Float>) {
        guard let current = worldPosition else { return }
        moveMover(to: current + worldDelta)
    }

    /// 把世界坐标位置写到 mover 的本地坐标。锚点本身保持不动，
    /// 避免真机上 ARKit 重置 AnchorEntity 的 transform 把角色拉回起点。
    private func moveMover(to world: SIMD3<Float>) {
        guard let anchor = currentAnchor, let mover = routeMover else { return }
        // 用逆矩阵把世界点换到锚点本地，兼容锚点带旋转的情况。
        let local = simd_mul(simd_inverse(anchor.transform.matrix),
                             SIMD4<Float>(world.x, world.y, world.z, 1))
        mover.position = SIMD3<Float>(local.x, local.y, local.z)
    }

    /// 平滑转向：直接写目标 yaw 会在路点折角处瞬间转身；按角速度缓动更像真人。
    /// 用弧度最短路径插值（处理 ±π 环绕），比四元数 slerp 更可控且不依赖额外 API。
    /// targetYaw 是世界偏航角（模型正面 +Z 朝向该方位），与 applyYaw 同一坐标系；
    /// 同时回写 frontYaw/manualYaw，保证 currentYaw 与 interactionDebug 不会和 pivot 脱节。
    private func face(_ targetYaw: Float, dt: Float) {
        guard let pivot = yawPivot else { return }
        let q = pivot.transform.rotation
        let anchorYaw = currentAnchor.map { Self.yaw(from: $0.transform.rotation) } ?? 0
        let currentYaw = 2 * atan2(q.imag.y, q.real) + anchorYaw
        var delta = targetYaw - currentYaw
        while delta > .pi { delta -= 2 * .pi }
        while delta < -.pi { delta += 2 * .pi }
        let step = delta * min(1.0, dt * 8.0)
        let newYaw = currentYaw + step
        applyYaw(newYaw)
        frontYaw = newYaw
        manualYaw = 0
    }

    /// 绕圈走：只改 mover 的位置与 pivot 的朝向，相机和场景都不动。
    /// 切线方向即前进方向，所以转身和脚步是同步的。
    private func advancePatrol(dt: Float) {
        guard let center = patrolCenter else { return }
        patrolAngle += dt * 2 * .pi / patrolPeriod
        let x = center.x + patrolRadius * cos(patrolAngle)
        let z = center.z + patrolRadius * sin(patrolAngle)
        moveMover(to: SIMD3<Float>(x, center.y, z))

        let tangent = SIMD3<Float>(-sin(patrolAngle), 0, cos(patrolAngle))
        face(atan2(tangent.x, tangent.z), dt: dt)
    }

    /// 沿用户在屏幕上画出的路线行走。位置写在 mover（不是锚点），
    /// 朝向用 slerp 平滑转向。路线是"展开"过的：走到末端会原路折返，
    /// 不会从终点直接拉一条直线跳回起点（那不是用户画的轨迹）。
    private func advanceAlongRoute(dt: Float) {
        guard routePoints.count >= 2, let start = worldPosition else { return }
        let result = Self.advanceRouteStep(
            from: start, route: routePoints, index: routeIndex, step: routeSpeed * dt)
        routeIndex = result.index
        moveMover(to: result.position)
        // 朝向只看水平投影：跨桌面/地面时身体不会跟着路线前倾或后仰。
        let flat = SIMD3<Float>(result.facing.x, 0, result.facing.z)
        if simd_length(flat) > 0.0001 {
            face(atan2(flat.x, flat.z), dt: dt)
        }
    }

    /// 纯逻辑：从当前世界位置沿 3D 折线推进 `step` 米，返回新位置、新路点索引与前进方向。
    /// 选点定位命中的是不同高度的水平面（桌面 / 地面），路点是完整 3D 坐标，
    /// 必须按三维距离推进，否则角色只在桌面高度走 XZ 投影，视觉上脱离绿色连线。
    /// 拆成静态方法便于自检/UI 测试用固定输入验证不同高度路点的跟随，不依赖真实帧间隔。
    static func advanceRouteStep(
        from position: SIMD3<Float>,
        route: [SIMD3<Float>],
        index: Int,
        step: Float
    ) -> (position: SIMD3<Float>, index: Int, facing: SIMD3<Float>) {
        var remaining = step
        var pos = position
        var idx = index
        var facing = SIMD3<Float>(0, 0, 1)
        guard route.count >= 2 else { return (pos, idx, facing) }
        // 一帧可能跨过多个很近的路点，用 while 把剩余步长走完。
        var guardCount = 0
        while remaining > 0, guardCount < route.count + 2 {
            guardCount += 1
            let target = route[idx]
            let delta = target - pos
            let dist = simd_length(delta)
            if dist < 0.006 {
                idx = (idx + 1) % route.count
                continue
            }
            facing = delta / dist
            let s = min(remaining, dist)
            pos += facing * s
            remaining -= s
            if s >= dist - 0.0001 {
                idx = (idx + 1) % route.count
            }
        }
        return (pos, idx, facing)
    }

    /// 低版本系统或碰撞体没命中时的点击判定。
    /// 之前只投影脚底并用 44 pt 圆区， desktop 微缩后点身体根本命中不了；
    /// 现在投影包围盒八个角，得到屏幕矩形，点身体任意位置都能触发拖拽/说话。
    func isTapOnCharacter(at point: CGPoint, in arView: ARView, tolerance: CGFloat = 16) -> Bool {
        guard let root else { return false }
        let bounds = root.visualBounds(relativeTo: nil)
        guard bounds.extents.x > 0.0001, bounds.extents.y > 0.0001 else { return false }

        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for x in [bounds.min.x, bounds.max.x] {
            for y in [bounds.min.y, bounds.max.y] {
                for z in [bounds.min.z, bounds.max.z] {
                    // 显式声明成可选：不同 SDK 里 project 的返回签名有 Optional / 非 Optional 两种。
                    let projected: CGPoint? = arView.project(SIMD3<Float>(x, y, z))
                    guard let p = projected, p.x.isFinite, p.y.isFinite else { continue }
                    minX = min(minX, p.x)
                    maxX = max(maxX, p.x)
                    minY = min(minY, p.y)
                    maxY = max(maxY, p.y)
                }
            }
        }
        guard minX <= maxX, minY <= maxY else { return false }
        return point.x >= minX - tolerance && point.x <= maxX + tolerance
            && point.y >= minY - tolerance && point.y <= maxY + tolerance
    }

    /// 说话：有 speak 剪辑就播剪辑，没有就靠程序化点头，时长跟台词条一致。
    func speak(duration: Float) {
        playClip(matching: ["speak", "talk"], loop: false)
        animator.play(.speaking, duration: duration)
        speakUntil = CACurrentMediaTime() + Double(duration)
    }

    /// 手指横向拖拽：绕 Y 轴自由转动角色。立牌模式下没有真侧面，仍然允许转，
    /// 但画面会按视角切换贴图；骨骼模型下是真正的 360° 旋转。
    func rotate(by deltaYaw: Float) {
        guard root != nil else { return }
        manualYaw += deltaYaw
        refreshYawAfterInputChange()
    }

    /// 唯一的「世界偏航 → pivot 本地偏航」换算点。
    /// 模型正面在局部 +Z，pivot 挂在 anchor 下，所以世界朝向 = anchorYaw + pivotYaw；
    /// 要让正面指向世界方位 `worldYaw`，pivot 必须写 `worldYaw - anchorYaw`。
    /// 锚点现在不带旋转（modelFacingOffset=0），anchorYaw≈0，但仍保留扣减，
    /// 以便图片追踪等带旋转的锚点也能正确朝向。所有朝向路径（lookAt / updateFacing /
    /// rotate / face / debugSetYaw）都统一走这里，杜绝两套坐标系混用。
    /// 死区：连续摆动每帧变化极小（<0.15°）时跳过写 transform，
    /// 避免反复弄脏 RealityKit 场景图导致每帧重绘、无谓发热。
    private var lastPivotYaw: Float?
    private var lastTouchTilt: Float = 0
    /// 直接触摸时叠加的视线偏航（±24°），不写 frontYaw / manualYaw。
    private var touchYawOffset: Float = 0
    /// 牵手时的轻微侧倾。
    private var touchTiltBase: Float = 0
    private enum TouchImpulse: Equatable { case headPat, poke }
    private var touchImpulseKind: TouchImpulse?
    private var touchImpulseStartedAt: CFTimeInterval = 0
    /// place() 传入的放置偏航角，attach() 建好 yawPivot 后一次性写入。
    private var pendingPlacementYaw: Float = 0
    private func applyYaw(_ worldYaw: Float) {
        let anchorYaw = currentAnchor.map { Self.yaw(from: $0.transform.rotation) } ?? 0
        let pivotYaw = worldYaw - anchorYaw + touchYawOffset
        let tilt = touchTiltNow()
        if let last = lastPivotYaw, abs(pivotYaw - last) < 0.0025,
           abs(tilt - lastTouchTilt) < 0.0025 { return }
        lastPivotYaw = pivotYaw
        lastTouchTilt = tilt
        let yawQ = simd_quatf(angle: pivotYaw, axis: [0, 1, 0])
        // 无倾斜时保持纯 Y 轴四元数，避免给现有偏航诊断引入额外分量。
        if abs(tilt) > 0.001 {
            yawPivot?.transform.rotation = yawQ * simd_quatf(angle: tilt, axis: [1, 0, 0])
        } else {
            yawPivot?.transform.rotation = yawQ
        }
    }

    /// 摸头/被戳的一次性俯仰脉冲（0.45–0.65s 自动回位）。
    private func touchTiltNow() -> Float {
        guard let kind = touchImpulseKind else { return touchTiltBase }
        let age = CACurrentMediaTime() - touchImpulseStartedAt
        let duration: CFTimeInterval = kind == .headPat ? 0.65 : 0.45
        guard age >= 0, age < duration else {
            touchImpulseKind = nil
            return touchTiltBase
        }
        let t = Float(age / duration)
        switch kind {
        case .headPat:
            return sin(t * .pi) * 0.11 + sin(t * 3 * .pi) * 0.025 * (1 - t)
        case .poke:
            return -sin(t * .pi) * 0.13
        }
    }

    /// 截图测试诊断：直接触摸叠加的视线偏航量。
    var touchYawOffsetDebug: Float { touchYawOffset }

    /// 直接触摸：指尖靠近时让角色视线轻微转向指尖，不干扰相机朝向与偏航诊断。
    func setTouchGaze(yawOffset: Float, tilt: Float = 0) {
        guard root != nil else { return }
        let yaw = min(max(yawOffset, -0.42), 0.42)
        let lean = min(max(tilt, -0.12), 0.12)
        // 手部采样 20fps 连续到达，数值没变就不重复写 pivot，免得空转弄脏场景图。
        guard abs(yaw - touchYawOffset) >= 0.0005 || abs(lean - touchTiltBase) >= 0.0005 else { return }
        touchYawOffset = yaw
        touchTiltBase = lean
        refreshYawAfterInputChange()
    }

    /// 摸头回应：轻轻低头点头，配合 3D 接触光点与嘴边气泡。
    func playHeadPat() {
        guard root != nil else { return }
        touchImpulseKind = .headPat
        touchImpulseStartedAt = CACurrentMediaTime()
        speak(duration: 1.6)
    }

    /// 被戳回应：轻微后仰回弹。
    func playPoke() {
        guard root != nil else { return }
        touchImpulseKind = .poke
        touchImpulseStartedAt = CACurrentMediaTime()
        speak(duration: 1.2)
    }

    /// 手离开或重置场景时清除触摸姿态。
    func clearTouchPose() {
        // 无手时手部检测仍在 8–20fps 回调；姿态本来就是干净的直接返回，
        // 不再每个采样都去碰一次 yawPivot。
        guard touchYawOffset != 0 || touchTiltBase != 0 || touchImpulseKind != nil else { return }
        touchYawOffset = 0
        touchTiltBase = 0
        touchImpulseKind = nil
        lastTouchTilt = 0
        refreshYawAfterInputChange()
    }

    /// 体积模型待机朝向的唯一计算式：3/4 角 + 手动偏航 + 极慢左右摆 + 说话点头。
    /// 每帧的 `updateFacing` 与直接触摸（改视线 / 清姿态 / 手指旋转）都必须走这里。
    /// 以前触摸层写裸的 `frontYaw + manualYaw`、`updateFacing` 写带慢摆的偏航，
    /// 两处以 20–25Hz 互相覆盖，肉眼就是人物一放置就高频抖动。
    private func applyIdleVolumeYaw() {
        let base = (frontYaw ?? 0) + manualYaw
        let now = CACurrentMediaTime()
        let t = Float(now - billboardStartedAt)
        let nod = now < speakUntil ? sin(Float(now) * 6.0) * 0.010 : 0
        applyYaw(base + sin(t * 0.35) * 0.12 + nod)
    }

    /// 触摸层或手动旋转改动偏航输入后立即刷新 pivot。
    /// 体积待机时必须复用 `applyIdleVolumeYaw` 的慢摆公式，不能写裸的基准偏航。
    private func refreshYawAfterInputChange() {
        guard frontYaw != nil else { return }
        if isVolume, !animator.isPatrolling, !isDancing {
            applyIdleVolumeYaw()
        } else {
            applyYaw((frontYaw ?? 0) + manualYaw)
        }
    }

    /// 双指拖动：在放置平面上平移角色。只改锚点，不碰骨骼动画和 yaw pivot。
    func move(by worldDelta: SIMD3<Float>) {
        guard let anchor = currentAnchor else { return }
        var matrix = anchor.transform.matrix
        let moved = matrix.translation + worldDelta
        matrix.columns.3 = SIMD4<Float>(moved.x, moved.y, moved.z, 1)
        anchor.setTransformMatrix(matrix, relativeTo: nil)
    }

    /// 相机相对位移：把「左移/右移/向前/向后」按当前镜头朝向换算成世界方向，
    /// 而不是写死世界 X/Z——用户绕桌子转到另一侧后，口令方向依然符合直觉。
    func moveCameraRelative(right: Float = 0, forward: Float = 0, cameraTransform: simd_float4x4) {
        var rightVec = SIMD3<Float>(cameraTransform.columns.0.x, 0, cameraTransform.columns.0.z)
        var forwardVec = SIMD3<Float>(-cameraTransform.columns.2.x, 0, -cameraTransform.columns.2.z)
        if simd_length(rightVec) > 0.001 { rightVec = simd_normalize(rightVec) }
        if simd_length(forwardVec) > 0.001 { forwardVec = simd_normalize(forwardVec) }
        move(by: rightVec * right + forwardVec * forward)
    }

    /// 从旋转四元数取绕 Y 的偏航角（弧度）。锚点/yawPivot 都只做 Y 轴旋转。
    static func yaw(from rotation: simd_quatf) -> Float {
        2 * atan2(rotation.imag.y, rotation.real)
    }

    /// 纯逻辑：模型正面在局部 +Z，yawPivot 挂在带 modelFacingOffset 的锚点下，
    /// 要让正面（世界朝向 = anchorYaw + pivotYaw）对准相机方位角，
    /// pivot 的本地角必须扣掉锚点自身的偏航。
    /// 直接把世界 cameraYaw 写进 pivot 会叠加锚点朝向，导致「看向我」背对人。
    static func lookAtPivotYaw(cameraYaw: Float, anchorYaw: Float) -> Float {
        cameraYaw - anchorYaw
    }

    /// 按相机位置把角色转到正对观察者（「看向我」口令）。
    /// cameraYaw 就是「正面 +Z 对准相机」所需的世界偏航角，直接交给 applyYaw 换算。
    func lookAt(cameraTransform: simd_float4x4) {
        guard let origin = worldPosition, currentAnchor != nil else { return }
        let camera = cameraTransform.translation
        let cameraYaw = atan2(camera.x - origin.x, camera.z - origin.z)
        frontYaw = cameraYaw
        manualYaw = 0
        applyYaw(cameraYaw)
    }

    /// 语音/手势调整尺寸：缩放挂在 yawPivot 上，不跟骨骼动画、呼吸、root.scale 抢写。
    /// 范围 0.6–1.8，避免缩到看不见或大到穿出桌面。
    func scale(by factor: Float) {
        guard yawPivot != nil else { return }
        userScale = min(max(userScale * factor, minUserScale), maxUserScale)
        yawPivot?.scale = SIMD3<Float>(repeating: userScale)
    }

    /// 直接把人物缩放到指定倍率（用于走上微缩沙滩时匹配微缩岛比例）。
    /// 允许低至 0.30（比手势「变小」的下限 0.6 更小），以便躺进微缩沙滩。
    func setUserScale(_ scale: Float) {
        guard yawPivot != nil else { return }
        userScale = min(max(scale, 0.30), maxUserScale)
        yawPivot?.scale = SIMD3<Float>(repeating: userScale)
    }

    /// 平滑转一圈（360°）：约 0.9 秒匀速转完，停在起始朝向，不长期占用 display link。
    func spinOnce() {
        guard root != nil else { return }
        spinTimer?.invalidate()
        spinRemaining = 2 * Float.pi
        let step: Float = (2 * Float.pi) / 0.9 / 30
        spinTimer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let delta = min(step, self.spinRemaining)
                self.rotate(by: delta)
                self.spinRemaining -= delta
                if self.spinRemaining <= 0.0001 {
                    self.spinTimer?.invalidate()
                    self.spinTimer = nil
                }
            }
        }
        RunLoop.main.add(spinTimer!, forMode: .common)
    }

    private func stopSpin() {
        spinTimer?.invalidate()
        spinTimer = nil
        spinRemaining = 0
    }

    /// 截图测试/UI 测试用：直接设置偏航角，避免模拟器里做多指手势。
    func previewRotate(by deltaDegrees: Float) {
        rotate(by: deltaDegrees * Float.pi / 180)
    }

    /// 截图测试/UI 测试用：沿桌面右前方移动一段距离。
    func previewMove(right: Float = 0.08, forward: Float = 0.0) {
        move(by: SIMD3<Float>(right, 0, -forward))
    }

    /// 播放舞蹈：优先播单一蒙皮 USDZ 内置的骨骼剪辑。剪辑存在时根节点完全交给
    /// RealityKit，不再叠加 Swift 侧重心抖动，否则两套不同节拍会把骨骼动作
    /// 拽得别扭。只有完全没有可播剪辑时才退回根变换舞步。
    func playDance() {
        guard let root, !isDancing else { return }
        stopBreathFallback()
        stopAllAnimations()
        isLying = false
        isWalkingToTarget = false
        onWalkToArrive = nil
        isDancing = true
        animator.isDancing = true
        danceTime = 0
        danceBasePosition = root.position
        danceBaseRotation = root.transform.rotation
        danceBaseScale = root.scale

        // USDZ 里 walk 与 IRIS 合并成同一条动画；84 帧之后才是舞蹈。
        // 过渡时长必须为 0：非零过渡会从时间 0（走路段）开始混合，
        // 结果就是跳舞开头先闪一下多余的走路动作。零过渡直接跳到舞蹈段。
        if let mainClip = root.availableAnimations.first {
            usesSkeletalDance = true
            danceClipSource = "包内"
            dancePlayback = root.playAnimation(mainClip, transitionDuration: 0)
            dancePlayback?.time = danceStart
            startClipLoopTimer()
            print("[Character] 播放骨骼动画舞蹈帧段 \(danceStart)-\(danceEnd)s")
            return
        }

        // 没有可播骨骼动画时，只驱动整个实体的重心。
        usesSkeletalDance = false
        danceClipSource = "根舞"
        print("[Character] 未发现可播骨骼剪辑，使用稳定根变换舞蹈")

        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickDance() }
        }
        RunLoop.main.add(timer, forMode: .common)
        danceTimer = timer
    }

    func stopDance() {
        guard isDancing else { return }
        isDancing = false
        animator.isDancing = false
        usesSkeletalDance = false
        danceTimer?.invalidate()
        danceTimer = nil
        dancePlayback?.stop()
        dancePlayback = nil
        root?.isEnabled = true
        root?.position = danceBasePosition
        root?.transform.rotation = danceBaseRotation
        root?.scale = danceBaseScale
        playIdle()
        if let root, root.availableAnimations.isEmpty {
            startBreathFallback(root)
        }
        // 舞蹈停了以后不需要再每帧检查骨骼剪辑是否到尾，及时释放 display link。
        if !animator.isPatrolling && !(isDancing && usesSkeletalDance) {
            stopClipLoopTimer()
        }
    }

    private func stopAllAnimations() {
        isWaving = false
        idlePlayback?.stop()
        idlePlayback = nil
        effectPlayback?.stop()
        effectPlayback = nil
        dancePlayback?.stop()
        dancePlayback = nil
        walkPlayback?.stop()
        walkPlayback = nil
        stopClipLoopTimer()
    }

    private func tickDance() {
        guard isDancing, let root else { return }
        danceTime += 1.0 / 30.0
        // GETCHA 的推进感：150 BPM，两拍一个左右往返，重心跟着上下弹。
        let beat = danceTime * (2 * .pi / 0.4)
        let sway = sin(beat * 0.5)
        let lateral = sway * 0.010
        let bob = abs(sin(beat * 2)) * 0.005
        let yaw = sway * 0.12
        let roll = sin(beat) * 0.05
        let pump = 1.0 + abs(sin(beat * 2)) * 0.015

        root.position = danceBasePosition + SIMD3<Float>(lateral, bob, 0)
        root.transform.rotation = danceBaseRotation
            * simd_quatf(angle: yaw, axis: [0, 1, 0])
            * simd_quatf(angle: roll, axis: [0, 0, 1])
        root.scale = SIMD3<Float>(
            danceBaseScale.x * pump,
            danceBaseScale.y * pump,
            danceBaseScale.z * pump
        )
    }

    /// 让角色转向相机。
    /// 立牌走"只看 Y 轴"的版本：像一张立在桌上的卡纸，不会跟着俯仰角翻倒；
    /// 体块模型则按 `followsCameraYaw` 决定要不要转。
    func updateFacing(cameraTransform: simd_float4x4) {
        guard let root else { return }
        // 手动旋转写在独立 pivot 上，舞蹈期间不必让开；但待机摆幅只在闲置时叠加。
        // 这里不再早退，否则用户边跳舞边转就转不动了。

        // 体积模型：朝向锁死在放置时对准相机的那一版，绕桌走一圈看到的是它真正的
        // 侧面和背面，而不是换贴图。动作只给呼吸起伏和极慢的左右摆动。
        if isVolume {
            guard let anchor = currentAnchor, yawPivot != nil else { return }
            // 走路后 mover 已经把角色带离锚点，算朝向要用实际站位，不然会朝旧位置。
            let origin = worldPosition ?? anchor.transform.translation
            let camera = cameraTransform.translation
            let cameraYaw = atan2(camera.x - origin.x, camera.z - origin.z)
            // cameraYaw 是「正面 +Z 对准相机」的世界偏航角，与 lookAt 一致；
            // 锚点旋转的扣减统一交给 applyYaw，默认 3/4 角相对「正对相机」而言。
            let facingYaw = cameraYaw
            if frontYaw == nil {
                // 正对镜头时赛璐璐贴图最像纸片，默认偏一个 3/4 角露出侧面厚度。
                let showAngle = YinYueProfile.defaultThreeQuarterDegrees * Float.pi / 180
                frontYaw = facingYaw + showAngle
            }

            // 巡逻时朝向交给动画层，这里不写，避免每帧被慢摆覆盖。
            guard !animator.isPatrolling else { return }

            // 舞蹈期间 pivot 完全交给 rotate() 的手动角度：这里每帧再写一次
            // 会和骨骼剪辑的渲染抢 transform，表现为掉帧/抖动。手指转动走
            // rotate() 直写 applyYaw，不受这里早退影响。
            guard !isDancing else { return }

            // 慢摆与说话点头统一在 applyIdleVolumeYaw 里算，触摸层也复用同一公式，
            // 两处写入的偏航必须完全一致，否则会互相覆盖成高频抖动。
            applyIdleVolumeYaw()
            return
        }

        if isBillboard {
            guard let anchor = currentAnchor else { return }
            // 同上：立牌视角切换按角色当前位置算，不能拿没有位移的锚点。
            let origin = worldPosition ?? anchor.transform.translation
            let camera = cameraTransform.translation
            let cameraYaw = atan2(camera.x - origin.x, camera.z - origin.z)

            // 第一次调用时把"此刻的相机方向"记成角色正面，之后角色不跟着转。
            if frontYaw == nil { frontYaw = cameraYaw }

            // 极轻的呼吸摆与说话点头：立绘本身是静态图，动得太大会立刻露馅。
            let now = CACurrentMediaTime()
            let t = Float(now - billboardStartedAt)
            let sway = sin(t * 0.8) * 0.018
            let nod = now < speakUntil ? sin(Float(now) * 6.0) * 0.012 : 0

            // 平面始终正对相机，但贴图按"相机相对角色正面的方位角"切换，
            // 于是绕桌走一圈时看到的是她不同侧面的画，而不是一张恒定正脸。
            root.transform.rotation = simd_quatf(angle: cameraYaw + sway, axis: [0, 1, 0])
                * simd_quatf(angle: nod, axis: [1, 0, 0])

            applyBillboardView(for: wrappedAngle(cameraYaw - (frontYaw ?? cameraYaw)))
            advanceIdleFrame(now: now)
            return
        }

        guard followsCameraYaw,
              let anchor = currentAnchor else { return }
        let origin = worldPosition ?? anchor.transform.translation
        let camera = cameraTransform.translation
        let yaw = atan2(camera.x - origin.x, camera.z - origin.z)
        root.transform.rotation = simd_quatf(angle: yaw, axis: [0, 1, 0])
    }

    // MARK: - 多角度切换

    /// 把角度收敛到 (-π, π]，避免绕圈累计后比较阈值出错。
    private func wrappedAngle(_ angle: Float) -> Float {
        var value = angle
        while value > .pi { value -= 2 * .pi }
        while value <= -.pi { value += 2 * .pi }
        return value
    }

    /// 按方位角挑一张立绘。
    /// |δ| ≤ 35° 用正面，35°–125° 用 3/4 侧，125° 以上用背面。
    /// 每次切换都要求多走 6°（迟滞），否则站在阈值上轻轻晃就会疯狂闪图。
    /// 按方位角挑一张立绘，五档：正面 / 3/4 侧 / 正侧 / 背面。
    /// |δ| ≤ 35° 正面；35°–65° 3/4 侧；65°–115° 正侧；115° 以上背面。
    /// 跨档时要求多走 6°（迟滞），否则站在阈值上轻轻晃就会疯狂闪图。
    private func applyBillboardView(for delta: Float) {
        guard let root, let entity = root as? ModelEntity else { return }

        billboardDeltaDegrees = delta * 180 / .pi

        let radians: Float = .pi / 180
        let margin = YinYueProfile.hysteresisDegrees * radians
        let magnitude = abs(delta)

        let currentZone = zone(of: currentViewName)
        var targetZone = magnitudeZone(magnitude)

        if targetZone != currentZone {
            // 往外走要多转 6°，往回走要多退 6°，单纯算分区会在边界抖
            let adjusted = magnitude - (targetZone > currentZone ? margin : -margin)
            if magnitudeZone(adjusted) != targetZone {
                targetZone = currentZone
            }
        }

        // δ > 0 表示相机移到她左侧，看到的是她身体转向画面左侧的那张。
        // 真机上左右反了就打开 swappedSideViews，别去改这里的条件。
        let useLeftView = (delta > 0) != YinYueProfile.swappedSideViews
        let target: String
        switch targetZone {
        case 0:
            target = YinYueProfile.billboardFront
        case 1:
            target = useLeftView ? YinYueProfile.billboardLeft : YinYueProfile.billboardRight
        case 2:
            target = useLeftView ? YinYueProfile.billboardSideLeft : YinYueProfile.billboardSideRight
        default:
            target = YinYueProfile.billboardBack
        }

        if target != currentViewName {
            if billboardViews[target] == nil, let loaded = loadView(viewName: target) {
                billboardViews[target] = loaded
            }
            if let view = billboardViews[target] {
                entity.model?.materials = [view.frames[0]]
                entity.scale = SIMD3<Float>(billboardBaseScale * view.aspect, billboardBaseScale, billboardBaseScale)
                currentViewName = target
                // 换视角后强制刷新一次帧，避免沿用一个不属于这套图的帧号
                currentFrameIndex = -1
            }
        }

        billboardViewLabel = label(for: currentViewName)
    }

    /// 角度分区：0 正面、1 的 3/4 侧、2 正侧、3 背面。
    private func magnitudeZone(_ magnitude: Float) -> Int {
        let radians: Float = .pi / 180
        if magnitude <= YinYueProfile.frontAngleDegrees * radians { return 0 }
        if magnitude < YinYueProfile.sideAngleDegrees * radians { return 1 }
        if magnitude < YinYueProfile.backAngleDegrees * radians { return 2 }
        return 3
    }

    private func zone(of viewName: String) -> Int {
        switch viewName {
        case YinYueProfile.billboardFront: return 0
        case YinYueProfile.billboardLeft, YinYueProfile.billboardRight: return 1
        case YinYueProfile.billboardSideLeft, YinYueProfile.billboardSideRight: return 2
        default: return 3
        }
    }

    /// 载入某个视角：优先用呼吸循环帧，缺帧就退回单张静态立绘。
    /// 每套 12 张纹理，全部预载太占显存，所以按需加载（正面在放置时就要用）。
    private func loadView(viewName: String) -> BillboardView? {
        let prefix = YinYueProfile.idleFramePrefixes[viewName] ?? "front"
        var frames: [PhysicallyBasedMaterial] = []
        var aspect: Float = 0

        for index in 0..<YinYueProfile.idleFrameCount {
            let frameName = "yinyue_idle_\(prefix)_\(String(format: "%02d", index))"
            guard let texture = try? TextureResource.load(named: frameName) else { break }
            if frames.isEmpty {
                aspect = Float(texture.width) / Float(texture.height)
            }
            frames.append(Self.material(for: texture))
        }

        if frames.isEmpty {
            guard let texture = try? TextureResource.load(named: viewName) else { return nil }
            aspect = Float(texture.width) / Float(texture.height)
            frames = [Self.material(for: texture)]
        }

        return BillboardView(name: viewName, aspect: aspect, frames: frames)
    }

    private static func material(for texture: TextureResource) -> PhysicallyBasedMaterial {
        var material = PhysicallyBasedMaterial()
        material.baseColor = .init(tint: .white, texture: .init(texture))
        material.roughness = .init(floatLiteral: 0.85)
        material.metallic = .init(floatLiteral: 0.0)
        // 立牌两面都要能看，避免贴图正面朝错时整块消失
        material.faceCulling = .none
        // 透明混合交给贴图的 alpha 通道处理，抠图边缘才不会出现黑底
        material.blending = .transparent(opacity: .init(floatLiteral: 1.0))
        return material
    }

    /// 呼吸循环：按时间取帧换材质。换的是材质不是网格，代价很低。
    private func advanceIdleFrame(now: CFTimeInterval) {
        guard let root, let entity = root as? ModelEntity,
              let view = billboardViews[currentViewName],
              view.frames.count > 1 else { return }

        let elapsed = Float(now - billboardStartedAt)
        let index = Int(elapsed / YinYueProfile.idleFrameDuration) % view.frames.count
        guard index != currentFrameIndex else { return }
        currentFrameIndex = index
        entity.model?.materials = [view.frames[index]]
    }

    private func label(for viewName: String) -> String {
        switch viewName {
        case YinYueProfile.billboardFront: return "正面"
        case YinYueProfile.billboardBack: return "背面"
        case YinYueProfile.billboardLeft: return "3/4 左"
        case YinYueProfile.billboardRight: return "3/4 右"
        case YinYueProfile.billboardSideLeft: return "正侧 左"
        case YinYueProfile.billboardSideRight: return "正侧 右"
        default: return "未知"
        }
    }

    // MARK: - 动画

    func playIdle() {
        guard let root else { return }
        animator.play(.idle)
        stopSpin()
        isWaving = false
        isLying = false
        isWalkingToTarget = false
        onWalkToArrive = nil
        effectPlayback?.stop()
        effectPlayback = nil
        walkPlayback?.stop()
        walkPlayback = nil
        idlePlayback?.stop()
        // 待机定格在合并动画的第 1 帧：手臂自然下垂、双腿站立。
        guard let clip = root.availableAnimations.first else {
            idlePlayback = nil
            return
        }
        // 不要用 blend 过渡：过渡期间写 time 再 pause，骨架会停在过渡起始帧
        // （即抬手的舞蹈帧）。零过渡直接定格到第 1 帧才是垂手站姿。
        idlePlayback = root.playAnimation(clip, transitionDuration: 0)
        idlePlayback?.time = walkStart
        idlePlayback?.pause()
    }

    /// 打招呼：播 USDZ 内置的右手挥手帧段（574–618 帧）。
    /// 之前 playClip(matching: ["wave","react"]) 在只有一条主剪辑的
    /// USDZ 里永远找不到匹配剪辑，而程序化点头又被 hasSkeletalClips 屏蔽，
    /// 结果「打招呼」没有任何可见动作。这里走与主剪辑同一条时间轴，真机与截图一致。
    func playReaction() {
        guard let root, let clip = root.availableAnimations.first, !isDancing else { return }
        stopBreathFallback()
        if isLying { stopLieDown() }
        isWaving = true
        effectPlayback?.stop()
        // 零过渡直接进挥手帧段，避免非零过渡从时间 0（走路段）闪一下多余动作。
        effectPlayback = root.playAnimation(clip, transitionDuration: 0, startsPaused: false)
        effectPlayback?.time = waveStart
        startClipLoopTimer()
        animator.play(.reacting, duration: 1.5)
    }

    /// 播放 GNM 面部动捕烘焙出来的剪辑（名字含 mocap）。
    /// 该 USDZ 同时含身体舞步与头部姿态/表情，所以交给 RealityKit
    /// 独占整条骨骼；Swift 侧程序化动画停手，避免两层抢同一批关节。
    @discardableResult
    func playMocapClip() -> Bool {
        stopBreathFallback()
        stopAllAnimations()
        animator.isDancing = true
        isDancing = true
        usesSkeletalDance = true
        danceClipSource = "面部动捕"
        return playClip(matching: ["mocap"], loop: true) != nil
    }

    /// 按名字挑一个剪辑播。找不到就静默返回，由程序化动作兜底。
    @discardableResult
    private func playClip(matching keywords: [String], loop: Bool) -> AnimationPlaybackController? {
        guard let root else { return nil }
        let clip = root.availableAnimations.first { animation in
            let name = animation.name?.lowercased() ?? ""
            return keywords.contains { name.contains($0) }
        }
        guard let clip else { return nil }
        effectPlayback?.stop()
        effectPlayback = root.playAnimation(
            loop ? clip.repeat() : clip,
            transitionDuration: 0.2,
            startsPaused: false
        )
        return effectPlayback
    }

    // MARK: - 深度建模

    /// 后台跑一次"图片 → USDZ"，完成后把桌上的立牌换成带体积的模型。
    /// 重活放在 detached 里，主线程只负责换实体，不会卡住 AR 会话。
    private func startDepthBuild(anchor: AnchorEntity, targetHeight: Float) {
        depthBuildTask?.cancel()
        depthBuildTask = Task { [weak self] in
            guard let self else { return }
            do {
                let url: URL
                if DepthAssetPipeline.hasCache() {
                    url = DepthAssetPipeline.cachedURL()
                    print("[DepthMesh] 命中缓存")
                } else {
                    guard let image = UIImage(named: YinYueProfile.billboardFront) else { return }
                    let built = try await Task.detached(priority: .userInitiated) {
                        try DepthAssetPipeline.build(image: image, characterHeight: 1.71)
                    }.value
                    url = built
                }
                if Task.isCancelled { return }
                let entity = try await Entity.load(contentsOf: url)
                self.swapInDepthMesh(entity, anchor: anchor, targetHeight: targetHeight)
            } catch {
                // 设备不支持 Core ML / Metal 的极端情况：保留立牌，不弹错误
                print("[DepthMesh] 建模失败，保留立牌：\(error)")
            }
        }
    }

    private func swapInDepthMesh(_ entity: Entity, anchor: AnchorEntity, targetHeight: Float) {
        root?.removeFromParent()
        isBillboard = false
        // 复用体积模式的朝向逻辑：朝向固定，绕桌一圈看到的是真侧面
        isVolume = true
        frontYaw = nil
        billboardStartedAt = CACurrentMediaTime()
        attach(entity, to: anchor, targetHeight: targetHeight, isPlaceholder: false)
    }

    // MARK: - 内部

    /// 剥掉 USDZ 里自带的相机。
    /// 部分外部 USDZ 资产内嵌了 /root/ShowCam/ShowCam，它会随模型一起被加载；
    /// 转模型时连这台相机一起转，画面就永远"看起来没变"。程序化生成的
    /// 默认角色不含内嵌相机；这里统一清理，避免外部资产破坏旋转视角。
    private func stripEmbeddedCameras(from root: Entity) {
        var stack: [Entity] = Array(root.children)
        while let candidate = stack.popLast() {
            let name = candidate.name.lowercased()
            if name.contains("showcam") || name.contains("camera") {
                candidate.removeFromParent()
                continue
            }
            stack.append(contentsOf: candidate.children)
        }
    }

    private func attach(_ entity: Entity, to anchor: AnchorEntity, targetHeight: Float, isPlaceholder: Bool) {
        stripEmbeddedCameras(from: entity)
        // 用包围盒把模型缩到目标身高；USDZ 单位五花八门，这一步不能省。
        // 灰模本身就是单位高度，同一段逻辑对两者都成立。
        let bounds = entity.visualBounds(relativeTo: nil)
        let rawHeight = (bounds.extents.y.isFinite && bounds.extents.y > 0.0001)
            ? bounds.extents.y
            : 1.0
        let scale = targetHeight / rawHeight
        debugScaleInfo = String(format: "raw=%.3f scale=%.4f target=%.2f bounds=%.2fx%.2fx%.2f",
                                rawHeight, scale, targetHeight,
                                bounds.extents.x, bounds.extents.y, bounds.extents.z)
        if isBillboard, let view = billboardViews[currentViewName] {
            // 立牌：高度按包围盒缩到目标身高，宽度单独按贴图宽高比给
            billboardBaseScale = scale
            entity.scale = SIMD3<Float>(scale * view.aspect, scale, scale)
        } else if isVolume {
            // 体积模型等比缩放，呼吸动画在此基础上乘系数，所以基准值要留档
            volumeBaseScale = scale
            entity.scale = SIMD3<Float>(repeating: scale)
        } else {
            entity.scale = SIMD3<Float>(repeating: scale)
        }

        // 让脚底落在锚点平面上，而不是模型原点。
        // 额外抬 2 mm：LiDAR 网格遮挡体也在桌面高度，贴太紧会 z-fighting 闪烁。
        let minY = bounds.min.y.isFinite ? bounds.min.y : 0
        let bottomOffset = minY * entity.scale.y
        entity.position = [0, -bottomOffset + 0.002, 0]

        // 碰撞体与输入组件只用于点击检测；iOS 18 以下走屏幕投影判定，见 isTapOnCharacter。
        if #available(iOS 18.0, *) {
            entity.generateCollisionShapes(recursive: true)
            entity.components.set(InputTargetComponent())
        }
        addGroundingShadow(to: entity, height: targetHeight)

        // 换模型/换锚点时旧播放控制器不能留着，否则会继续驱动已被移除的实体。
        stopAllAnimations()
        danceClipSource = "根舞"

        // 三层结构：anchor 固定（ARKit 管）→ mover 走路移动 → pivot 手动旋转 → 模型。
        // 以前把位移写在 anchor 上，真机里 ARKit 会覆盖它，角色走两步就被拉回。
        let mover = Entity()
        mover.name = "character.routeMover"
        anchor.addChild(mover)
        routeMover = mover

        let pivot = Entity()
        pivot.name = "character.yawPivot"
        mover.addChild(pivot)
        pivot.addChild(entity)
        yawPivot = pivot
        lastPivotYaw = nil
        applyYaw(pendingPlacementYaw)
        root = entity
        billboardStartedAt = CACurrentMediaTime()

        // 只有真的有骨骼剪辑时才让动画层完全放手；否则保留根节点重心摆动，
        // 避免 USDZ 的 UsdSkel 没被 RealityKit 解析成 availableAnimations 时彻底像石膏。
        animator.isBillboard = isBillboard || isVolume
        let hasClips = !entity.availableAnimations.isEmpty
        animator.attach(to: entity, hasSkeletalClips: hasClips)

        if !isPlaceholder {
            playIdle()
        } else {
            animator.play(.idle)
        }
        if !isPlaceholder {
            let names = entity.availableAnimations.map { $0.name ?? "(unnamed)" }
            print("[Character] availableAnimations: \(names)")
            danceClipSource = names.isEmpty ? "根舞" : "包内"
            if names.isEmpty {
                startBreathFallback(entity)
            }
        }
        state = .ready(usedPlaceholder: isPlaceholder)
        onStateChange?(state)
    }

    /// 兜底的"活着"：整体纵向呼吸与起伏。幅度 1.5%，在 24 cm 尺度下能看出在呼吸。
    private func startBreathFallback(_ entity: Entity) {
        stopBreathFallback()
        breathBaseScale = entity.scale
        breathBasePosition = entity.position
        breathTime = 0
        print("[Character] 资产没有可播剪辑，启用兜底呼吸")
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickBreath() }
        }
        RunLoop.main.add(timer, forMode: .common)
        breathTimer = timer
    }

    private func stopBreathFallback() {
        breathTimer?.invalidate()
        breathTimer = nil
        if let root, breathBaseScale != SIMD3<Float>(repeating: 1) {
            root.scale = breathBaseScale
            root.position = breathBasePosition
        }
    }

    private func tickBreath() {
        guard let root, !isDancing else { return }
        breathTime += 0.05
        let breath = sin(breathTime * (2 * .pi / 4.6))
        // 只驱动缩放：位置统一交给 CharacterAnimator 的重心/巡逻层，
        // 两个循环同时写 root.position 会互相覆盖，表现为高频闪动。
        root.scale = SIMD3<Float>(
            breathBaseScale.x * (1 + breath * 0.008),
            breathBaseScale.y * (1 + breath * 0.015),
            breathBaseScale.z * (1 + breath * 0.008)
        )
    }

    /// 接地阴影。
    ///
    /// 优先用 iOS 18 的 `GroundingShadowComponent`：它按真实网格投软阴影，
    /// 光从哪来影子就往哪歪，角色的“重量感”几乎全靠这一下。
    /// 老系统退回叠层假阴影——单层半透明椭圆边缘是刀切的，一眼假，
    /// 所以拆成四层不同半径、不同透明度，用同心衰减做出软边。
    private func addGroundingShadow(to entity: Entity, height: Float) {
        if #available(iOS 18.0, *) {
            entity.components.set(GroundingShadowComponent(castsShadow: true))
            return
        }

        let radius = max(height * 0.55, 0.06)
        let layers: [(scale: Float, alpha: CGFloat)] = [
            (1.00, 0.05),
            (0.82, 0.06),
            (0.62, 0.08),
            (0.42, 0.11)
        ]
        let group = Entity()
        group.name = "grounding.shadow"
        for (i, layer) in layers.enumerated() {
            let material = SimpleMaterial(
                color: UIColor(white: 0, alpha: layer.alpha),
                roughness: 1.0,
                isMetallic: false
            )
            let disc = ModelEntity(
                mesh: .generatePlane(width: radius * layer.scale, depth: radius * 0.7 * layer.scale),
                materials: [material]
            )
            // 每层抬 0.3 mm，避免四层互相 z-fighting
            disc.position = [0, 0.002 + Float(i) * 0.0003, 0]
            disc.transform.rotation = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])
            group.addChild(disc)
        }
        entity.addChild(group)
    }
}
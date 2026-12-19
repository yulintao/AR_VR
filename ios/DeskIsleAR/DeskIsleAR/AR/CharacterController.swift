import Foundation
import RealityKit
import ARKit
import UIKit
import QuartzCore

/// 从 VMD 烘焙出的逐关节动画数据。每条采样是 8 个 Float：
/// frame, qx, qy, qz, qw, tx, ty, tz。
private struct VmdMotion: Decodable {
    let sourceModel: String
    let fps: Float
    let sampleStep: Float
    let maxFrame: Float
    let durationSeconds: Float
    let joints: [String: [[Float]]]
}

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

    /// 动态层：剪辑动画 + 程序化动作，两者由它统一调度。
    let animator = CharacterAnimator()

    /// 已放置的角色朝向是否需要跟随相机（false 时固定朝向，桌面场景更稳）。
    var followsCameraYaw: Bool = false

    private var currentAnchor: AnchorEntity?
    private var isBillboard = false
    /// 体积模型：真实网格，朝向固定，绕过去看的是它的侧面而不是换一张图。
    private var isVolume = false
    private var volumeBaseScale: Float = 1
    /// 用户拖拽产生的额外偏航角，叠加在放置时的正面朝向上。
    private var manualYaw: Float = 0
    /// 骨骼资产没有动画可播时的兜底呼吸驱动，保证她不会像石膏一样钉在原地。
    private var breathTimer: Timer?
    private var breathTime: Float = 0
    private var breathBaseScale: SIMD3<Float> = SIMD3<Float>(repeating: 1)
    private var breathBasePosition: SIMD3<Float> = .zero

    /// RealityKit 的播放控制器。不显式停掉 Idle 再播 Dance，两个剪辑会互相抢骨架。
    private var idlePlayback: AnimationPlaybackController?
    private var effectPlayback: AnimationPlaybackController?
    private var dancePlayback: AnimationPlaybackController?
    /// 从单独的 yinyue_dance.usdz 里取出的舞蹈实体。主资产没暴露 Dance 时直接显示它，
    /// 动画目标路径与实体同源，关节一定会被骨骼动画驱动。
    private var danceEntity: Entity?
    private var isUsingDanceEntity = false
    private var danceClip: AnimationResource?

    /// 分部件实体：RealityKit 不暴露骨骼剪辑时的最终兜底，按实体名逐关节驱动。
    private var partsEntity: Entity?
    private var isUsingPartsEntity = false
    /// 从烘焙 JSON（当前为 IRIS OUT）加载的 VMD 舞蹈数据，优先级高于手工关键姿态。
    private var vmdMotion: VmdMotion?
    private var isUsingVmdMotion = false
    /// 刚体分部件无法稳定承载 VMD 骨骼旋转；默认关闭，改用根变换舞蹈。
    private let useVmdJointMotion = false

    /// MMD 原始动作含大量 180° 躯干/肩部旋转，刚体分部件直接跟随会挤成一团。
    /// 这里按关节限制角度，保留舞感但让人体结构不散。
    private let vmdJointLimits: [String: Float] = [
        "hips": 14, "spine": 18, "chest": 24, "neck": 20, "head": 28,
        "shoulderL": 35, "shoulderR": 35,
        "upperArmL": 95, "upperArmR": 95,
        "foreArmL": 100, "foreArmR": 100,
        "handL": 55, "handR": 55,
        "thighL": 50, "thighR": 50,
        "shinL": 70, "shinR": 70,
        "footL": 40, "footR": 40
    ]

    private var jointEntities: [String: Entity] = [:]
    private var jointBaseTransforms: [String: Transform] = [:]
    private let partsJointNames = [
        "hips", "spine", "chest", "neck", "head", "hair", "lidL", "lidR",
        "shoulderL", "upperArmL", "foreArmL", "handL",
        "shoulderR", "upperArmR", "foreArmR", "handR",
        "skirt", "skirtTip", "thighL", "shinL", "footL",
        "thighR", "shinR", "footR"
    ]

    private struct DanceKeyframe {
        let time: Float
        let rotations: [String: Float]
        let hip: SIMD3<Float>
    }

    /// 照 GETCHA 视频逐秒抽帧重编的 8 个关键姿态，4 秒一轮。
    /// 角度单位：度；左侧手臂绕 Z 正向为下压，右侧相反。
    private let danceKeyframes: [DanceKeyframe] = [
        DanceKeyframe(time: 0.0, rotations: [
            "hips": 0, "spine": 0, "chest": 0, "neck": 0, "head": 0,
            "shoulderL": 0, "shoulderR": 0,
            "upperArmL": 55, "upperArmR": -55, "foreArmL": 70, "foreArmR": -70,
            "handL": 8, "handR": -8, "thighL": 5, "thighR": -5,
            "shinL": 5, "shinR": 5, "footL": 0, "footR": 0
        ], hip: .zero),
        DanceKeyframe(time: 0.5, rotations: [
            "hips": 5, "spine": -3, "chest": -8, "neck": 5, "head": 10,
            "shoulderL": 3, "shoulderR": -2,
            "upperArmL": 20, "upperArmR": -50, "foreArmL": 25, "foreArmR": -85,
            "handL": 10, "handR": -12, "thighL": 12, "thighR": -5,
            "shinL": 8, "shinR": 5, "footL": 4, "footR": 0
        ], hip: SIMD3<Float>(0.010, 0.004, 0)),
        DanceKeyframe(time: 1.0, rotations: [
            "hips": -5, "spine": 3, "chest": 8, "neck": -5, "head": -10,
            "shoulderL": -2, "shoulderR": 3,
            "upperArmL": 30, "upperArmR": -30, "foreArmL": 90, "foreArmR": -90,
            "handL": -8, "handR": 10, "thighL": -5, "thighR": 10,
            "shinL": 5, "shinR": 8, "footL": 0, "footR": 4
        ], hip: SIMD3<Float>(-0.010, 0, 0)),
        DanceKeyframe(time: 1.5, rotations: [
            "hips": 6, "spine": -3, "chest": 5, "neck": 4, "head": 8,
            "shoulderL": 3, "shoulderR": -3,
            "upperArmL": 40, "upperArmR": -15, "foreArmL": 85, "foreArmR": -25,
            "handL": 12, "handR": -10, "thighL": 5, "thighR": -15,
            "shinL": 5, "shinR": 12, "footL": 0, "footR": 6
        ], hip: SIMD3<Float>(0.009, 0.006, 0)),
        DanceKeyframe(time: 2.0, rotations: [
            "hips": 0, "spine": 0, "chest": 0, "neck": 0, "head": 0,
            "shoulderL": 0, "shoulderR": 0,
            "upperArmL": 80, "upperArmR": -80, "foreArmL": 25, "foreArmR": -25,
            "handL": 0, "handR": 0, "thighL": 10, "thighR": 10,
            "shinL": 15, "shinR": 15, "footL": 3, "footR": 3
        ], hip: SIMD3<Float>(0, -0.004, 0)),
        DanceKeyframe(time: 2.5, rotations: [
            "hips": -8, "spine": 4, "chest": 10, "neck": -3, "head": -8,
            "shoulderL": -2, "shoulderR": 2,
            "upperArmL": 50, "upperArmR": -50, "foreArmL": 80, "foreArmR": -80,
            "handL": 8, "handR": -8, "thighL": -12, "thighR": 12,
            "shinL": 10, "shinR": 10, "footL": 4, "footR": 4
        ], hip: SIMD3<Float>(-0.012, 0.005, 0)),
        DanceKeyframe(time: 3.0, rotations: [
            "hips": 6, "spine": -3, "chest": -8, "neck": 5, "head": 12,
            "shoulderL": 3, "shoulderR": -2,
            "upperArmL": 25, "upperArmR": -20, "foreArmL": 95, "foreArmR": -30,
            "handL": 12, "handR": -8, "thighL": 12, "thighR": -8,
            "shinL": 8, "shinR": 10, "footL": 3, "footR": 5
        ], hip: SIMD3<Float>(0.012, 0, 0)),
        DanceKeyframe(time: 3.5, rotations: [
            "hips": 0, "spine": 0, "chest": 0, "neck": 0, "head": 0,
            "shoulderL": 0, "shoulderR": 0,
            "upperArmL": 45, "upperArmR": -45, "foreArmL": 40, "foreArmR": -40,
            "handL": 0, "handR": 0, "thighL": -5, "thighR": 5,
            "shinL": 5, "shinR": 5, "footL": 0, "footR": 0
        ], hip: SIMD3<Float>(0, 0.002, 0))
    ]

    private let danceLoopDuration: Float = 4.0

    /// 诊断用：当前实际会用的舞蹈剪辑来源。
    private var danceClipSource: String = "程序化"

    /// Swift 侧全身舞蹈驱动。不依赖 RealityKit 是否暴露 USDZ 的额外剪辑。
    private(set) var isDancing = false
    private var danceTimer: Timer?
    private var danceTime: Float = 0
    private var danceBasePosition: SIMD3<Float> = .zero
    private var danceBaseRotation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var danceBaseScale: SIMD3<Float> = SIMD3<Float>(repeating: 1)

    /// 当前桌前是否已经站着人。自动放置逻辑靠它判断要不要再放一次。
    var isPlaced: Bool { root != nil }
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
        return "\(danceClipSource)舞 · 剪辑\(names.count)"
    }

    // MARK: - 放置

    func place(into arView: ARView, worldTransform: simd_float4x4, assetURL: URL? = nil) {
        remove()
        manualYaw = 0

        // 用世界锚点而不是 ARAnchor：RealityKit 的 AnchorEntity(anchor:) 要求
        // ARAnchor & HasAnchoring，裸 ARAnchor 不满足，编译期就会报没有匹配的初始化器。
        let anchorEntity = AnchorEntity(world: worldTransform)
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
                    let entity = try await Entity.load(contentsOf: rigged)
                    self.attach(entity, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: false)
                } catch {
                    let fallback = PlaceholderFigure.build()
                    self.attach(fallback, to: anchorEntity, targetHeight: targetHeight, isPlaceholder: true)
                }
            }
            return
        }

        // 骨骼资产（银月本体）：带 UsdSkel 骨架与待机动画，同样锁朝向、可绕看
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
            danceTimer?.invalidate()
            danceTimer = nil
        }
        stopAllAnimations()
        danceEntity?.removeFromParent()
        danceEntity = nil
        isUsingDanceEntity = false
        partsEntity?.removeFromParent()
        partsEntity = nil
        isUsingPartsEntity = false
        jointEntities.removeAll()
        jointBaseTransforms.removeAll()
        vmdMotion = nil
        isUsingVmdMotion = false
        danceClip = nil
        danceClipSource = "程序化"
        animator.stop()
        stopBreathFallback()
        currentAnchor?.removeFromParent()
        currentAnchor = nil
        root = nil
        isBillboard = false
        isVolume = false
        frontYaw = nil
        state = .idle
        onStateChange?(state)
    }

    /// 图片追踪时用：图在动，角色得跟着动。
    /// 只改锚点变换，不重载模型，所以每帧调用也不会有明显开销。
    func align(to worldTransform: simd_float4x4) {
        guard let anchor = currentAnchor else { return }
        anchor.setTransformMatrix(worldTransform, relativeTo: nil)
    }

    /// 开/关「绕桌踱步」。走得太远会掉下桌子，半径在 animator 里收着。
    func setPatrolling(_ enabled: Bool) {
        animator.setPatrolling(enabled)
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
        // 舞蹈期间 updateFacing 会让开，手动转头要直接写进舞蹈基准朝向。
        if isDancing {
            danceBaseRotation = danceBaseRotation * simd_quatf(angle: deltaYaw, axis: [0, 1, 0])
        }
    }

    /// 播放舞蹈：优先用主资产里的 Dance 剪辑。它和当前实体共享同一套骨架路径，
    /// 关节才会真的被驱动；独立 USDZ 的剪辑只在主资产没暴露 Dance 时兜底。
    /// 最后仍有 Swift 侧根变换舞步，但那只是视觉兜底，不等于关节动画。
    func playDance() {
        guard let root, !isDancing else { return }
        stopBreathFallback()
        stopAllAnimations()
        isDancing = true
        animator.isDancing = true
        danceTime = 0
        danceBasePosition = root.position
        danceBaseRotation = root.transform.rotation
        danceBaseScale = root.scale

        let mainClip = root.availableAnimations.first { animation in
            let name = animation.name?.lowercased() ?? ""
            return name.contains("dance") || name.contains("iris")
        } ?? root.availableAnimations.first
        if let mainClip {
            // 单一蒙皮 USDZ 内置的骨骼动画：角色保持完整，关节由 RealityKit 蒙皮驱动。
            isUsingDanceEntity = false
            isUsingPartsEntity = false
            isUsingVmdMotion = false
            danceClipSource = "包内"
            dancePlayback = root.playAnimation(mainClip.repeat(), transitionDuration: 0.15)
            print("[Character] 播放骨骼动画剪辑：\(mainClip.name ?? "(unnamed)")")
        } else if !useVmdJointMotion {
            // 没有可播骨骼动画时，只驱动整个实体的重心，完全不碰分部件关节。
            isUsingDanceEntity = false
            isUsingPartsEntity = false
            isUsingVmdMotion = false
            danceClipSource = "根舞"
            print("[Character] 使用稳定根变换舞蹈（未发现可播骨骼剪辑）")
        } else if let vmdMotion, let partsEntity, !jointEntities.isEmpty {
            // 已烘焙的 VMD 关节数据优先于手工关键姿态。
            root.isEnabled = false
            partsEntity.isEnabled = true
            partsEntity.scale = root.scale
            partsEntity.position = root.position
            partsEntity.transform.rotation = root.transform.rotation
            isUsingDanceEntity = false
            isUsingPartsEntity = true
            isUsingVmdMotion = true
            danceClipSource = "VMD"
            print("[Character] 使用 VMD 舞蹈：\(vmdMotion.sourceModel)，\(vmdMotion.joints.count) 关节")
        } else if let partsEntity, !jointEntities.isEmpty {
            // 骨骼剪辑和 VMD 都不可用：显示分部件实体，用手写关键姿态。
            root.isEnabled = false
            partsEntity.isEnabled = true
            partsEntity.scale = root.scale
            partsEntity.position = root.position
            partsEntity.transform.rotation = root.transform.rotation
            isUsingDanceEntity = false
            isUsingPartsEntity = true
            isUsingVmdMotion = false
            danceClipSource = "部件"
            print("[Character] 使用分部件关节舞（GETCHA 风格），关节数 \(jointEntities.count)")
        } else if let danceEntity,
                  let ownClip = danceEntity.availableAnimations.first(where: {
                      $0.name?.lowercased().contains("dance") == true
                  }) ?? danceEntity.availableAnimations.first {
            // 分部件资源也没加载出来时，退回同源舞蹈实体。
            root.isEnabled = false
            danceEntity.isEnabled = true
            danceEntity.scale = root.scale
            danceEntity.position = root.position
            danceEntity.transform.rotation = root.transform.rotation
            isUsingDanceEntity = true
            isUsingPartsEntity = false
            isUsingVmdMotion = false
            danceClipSource = "独立"
            dancePlayback = danceEntity.playAnimation(ownClip.repeat(), transitionDuration: 0.15)
            print("[Character] 显示舞蹈实体并播放：\(ownClip.name ?? "(unnamed)")")
        } else {
            // 所有骨骼路径都不可用，只剩根变换舞步兜底。
            isUsingDanceEntity = false
            isUsingPartsEntity = false
            isUsingVmdMotion = false
            danceClipSource = "程序化"
            print("[Character] 没有可用关节路径，只使用根变换舞步")
        }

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
        danceTimer?.invalidate()
        danceTimer = nil
        dancePlayback?.stop()
        dancePlayback = nil
        if isUsingPartsEntity {
            partsEntity?.isEnabled = false
            partsEntity?.position = danceBasePosition
            partsEntity?.transform.rotation = danceBaseRotation
            partsEntity?.scale = danceBaseScale
            for (name, base) in jointBaseTransforms {
                jointEntities[name]?.transform = base
            }
            isUsingPartsEntity = false
        }
        if isUsingDanceEntity {
            danceEntity?.isEnabled = false
            danceEntity?.position = danceBasePosition
            danceEntity?.transform.rotation = danceBaseRotation
            danceEntity?.scale = danceBaseScale
            isUsingDanceEntity = false
        }
        root?.isEnabled = true
        root?.position = danceBasePosition
        root?.transform.rotation = danceBaseRotation
        root?.scale = danceBaseScale
        playIdle()
        if let root, root.availableAnimations.isEmpty {
            startBreathFallback(root)
        }
    }

    private func stopAllAnimations() {
        idlePlayback?.stop()
        idlePlayback = nil
        effectPlayback?.stop()
        effectPlayback = nil
        dancePlayback?.stop()
        dancePlayback = nil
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

        // 重心打拍作用在真正可见的实体上。
        let target: Entity
        if isUsingPartsEntity {
            target = partsEntity ?? root
        } else if isUsingDanceEntity {
            target = danceEntity ?? root
        } else {
            target = root
        }
        target.position = danceBasePosition + SIMD3<Float>(lateral, bob, 0)
        target.transform.rotation = danceBaseRotation
            * simd_quatf(angle: yaw, axis: [0, 1, 0])
            * simd_quatf(angle: roll, axis: [0, 0, 1])
        target.scale = SIMD3<Float>(
            danceBaseScale.x * pump,
            danceBaseScale.y * pump,
            danceBaseScale.z * pump
        )

        if isUsingPartsEntity {
            applyPartsJointDance()
        }
    }

    /// 对标「MikuのGETCHA」的能量：150 BPM、不对称交替点手、屈膝侧步、
    /// 转头看手、身体起伏。直接写分部件实体的关节变换，不依赖动画剪辑暴露。
    private func applyPartsJointDance() {
        if isUsingVmdMotion {
            applyVmdJointDance()
            return
        }
        let phase = danceTime.truncatingRemainder(dividingBy: danceLoopDuration)
        let rad = Float.pi / 180
        let z = SIMD3<Float>(0, 0, 1)
        let y = SIMD3<Float>(0, 1, 0)
        let x = SIMD3<Float>(1, 0, 0)

        func rot(_ degrees: Float, _ axis: SIMD3<Float>) -> simd_quatf {
            simd_quatf(angle: degrees * rad, axis: axis)
        }
        func set(_ name: String, _ q: simd_quatf,
                 _ translation: SIMD3<Float> = .zero) {
            guard let entity = jointEntities[name], var base = jointBaseTransforms[name] else { return }
            base.rotation = base.rotation * q
            base.translation += translation
            entity.transform = base
        }

        let axes: [String: SIMD3<Float>] = [
            "hips": z, "spine": z, "chest": y, "neck": y, "head": y,
            "shoulderL": z, "shoulderR": z,
            "upperArmL": z, "upperArmR": z, "foreArmL": z, "foreArmR": z,
            "handL": z, "handR": z,
            "thighL": x, "thighR": x, "shinL": x, "shinR": x,
            "footL": x, "footR": x
        ]

        var i = 0
        while i < danceKeyframes.count - 1 && danceKeyframes[i + 1].time <= phase {
            i += 1
        }
        let a = danceKeyframes[i]
        let b = danceKeyframes[(i + 1) % danceKeyframes.count]
        let span = b.time > a.time
            ? b.time - a.time
            : danceLoopDuration - a.time + b.time
        let raw = b.time > a.time
            ? (phase - a.time) / span
            : (phase - a.time + danceLoopDuration) / span
        let t = min(max(raw, 0), 1)
        // 五次缓动：起停更柔，中间更快，减少机械感。
        let eased = t * t * t * (t * (t * 6 - 15) + 10)

        for (name, axis) in axes {
            let r0 = a.rotations[name] ?? 0
            let r1 = b.rotations[name] ?? 0
            let angle = r0 + (r1 - r0) * eased
            let translation = name == "hips"
                ? a.hip + (b.hip - a.hip) * eased
                : .zero
            set(name, rot(angle, axis), translation)
        }

        // 头发和裙摆滞后半拍，避免跟身体像一块板子。
        let secondary = phase / danceLoopDuration * 2 * .pi
        set("hair", rot(5 * sin(secondary + 1.0), x))
        set("skirt", rot(8 * sin(secondary + 1.3), x))
        set("skirtTip", rot(12 * sin(secondary + 1.8), x))
    }

    /// 用 VMD 烘焙数据逐关节回放，取代手写关键姿态。
    private func applyVmdJointDance() {
        guard let motion = vmdMotion else { return }
        let duration = max(motion.durationSeconds, 0.001)
        let time = danceTime.truncatingRemainder(dividingBy: duration)
        let frame = time * motion.fps

        func clamped(_ q: simd_quatf, for name: String) -> simd_quatf {
            let limit = (vmdJointLimits[name] ?? 90) * Float.pi / 180
            guard q.angle > limit else { return q }
            return simd_quatf(angle: limit, axis: q.axis)
        }

        for (name, samples) in motion.joints {
            guard samples.count >= 2,
                  let entity = jointEntities[name],
                  let base = jointBaseTransforms[name] else { continue }

            let rawIndex = frame / motion.sampleStep
            let i0 = max(0, min(Int(rawIndex), samples.count - 1))
            let i1 = min(i0 + 1, samples.count - 1)
            let s0 = samples[i0]
            let s1 = samples[i1]
            let f0 = s0[0]
            let f1 = s1[0]
            let alpha = f1 > f0 ? min(max((frame - f0) / (f1 - f0), 0), 1) : 0

            let q0 = simd_quatf(ix: s0[1], iy: s0[2], iz: s0[3], r: s0[4])
            let q1 = simd_quatf(ix: s1[1], iy: s1[2], iz: s1[3], r: s1[4])
            // Blender 已按 MMD 原生骨骼轴重定向并换算到 RealityKit 坐标，这里直接用。
            let q = clamped(simd_slerp(q0, q1, alpha), for: name)

            var transform = base
            transform.rotation = base.rotation * q
            transform.translation = base.translation + SIMD3<Float>(
                s0[5] + (s1[5] - s0[5]) * alpha,
                s0[6] + (s1[6] - s0[6]) * alpha,
                s0[7] + (s1[7] - s0[7]) * alpha
            )
            entity.transform = transform
        }

        // 头发和裙摆沿用滞后摆动，VMD 里没有这些物理骨。
        let secondary = time / duration * 2 * .pi
        let rad = Float.pi / 180
        let xAxis = SIMD3<Float>(1, 0, 0)
        func sway(_ name: String, _ degrees: Float) {
            guard let entity = jointEntities[name], var base = jointBaseTransforms[name] else { return }
            base.rotation = base.rotation * simd_quatf(angle: degrees * rad, axis: xAxis)
            entity.transform = base
        }
        sway("hair", 5 * sin(secondary + 1.0))
        sway("skirt", 8 * sin(secondary + 1.3))
        sway("skirtTip", 12 * sin(secondary + 1.8))
    }

    /// 让角色转向相机。
    /// 立牌走"只看 Y 轴"的版本：像一张立在桌上的卡纸，不会跟着俯仰角翻倒；
    /// 体块模型则按 `followsCameraYaw` 决定要不要转。
    func updateFacing(cameraTransform: simd_float4x4) {
        guard let root else { return }
        // 舞蹈期间根节点由 tickDance 独占，避免每帧朝向写入抵消舞步。
        guard !isDancing else { return }

        // 体积模型：朝向锁死在放置时对准相机的那一版，绕桌走一圈看到的是它真正的
        // 侧面和背面，而不是换贴图。动作只给呼吸起伏和极慢的左右摆动。
        if isVolume {
            guard let anchor = currentAnchor else { return }
            let origin = anchor.transform.translation
            let camera = cameraTransform.translation
            let cameraYaw = atan2(camera.x - origin.x, camera.z - origin.z)
            if frontYaw == nil {
                frontYaw = cameraYaw
                root.transform.rotation = simd_quatf(angle: cameraYaw, axis: [0, 1, 0])
            }

            // 缩放只能由动画层/兜底呼吸写；这里再写一次会互相覆盖，肉眼就是闪动。
            // 巡逻时朝向也交给动画层，避免每帧被这里的慢摆覆盖。
            guard !animator.isPatrolling else { return }
            let now = CACurrentMediaTime()
            let t = Float(now - billboardStartedAt)
            let nod = now < speakUntil ? sin(Float(now) * 6.0) * 0.010 : 0
            root.transform.rotation = simd_quatf(
                angle: (frontYaw ?? cameraYaw) + manualYaw + sin(t * 0.5) * 0.045 + nod,
                axis: [0, 1, 0]
            )
            return
        }

        if isBillboard {
            guard let anchor = currentAnchor else { return }
            let origin = anchor.transform.translation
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
        let origin = anchor.transform.translation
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
        idlePlayback?.stop()
        // 只播名字确实是 idle 的剪辑；动画 USDZ 里唯一的 IRIS_OUT 不能当待机播放。
        let idle = root.availableAnimations.first { $0.name?.lowercased().contains("idle") == true }
        guard let idle else {
            idlePlayback = nil
            return
        }
        idlePlayback = root.playAnimation(idle.repeat(), transitionDuration: 0.4, startsPaused: false)
    }

    func playReaction() {
        guard root != nil else { return }
        animator.play(.reacting, duration: 0.9)
        playClip(matching: ["wave", "react"], loop: false)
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

    private func attach(_ entity: Entity, to anchor: AnchorEntity, targetHeight: Float, isPlaceholder: Bool) {
        // 用包围盒把模型缩到目标身高；USDZ 单位五花八门，这一步不能省。
        // 灰模本身就是单位高度，同一段逻辑对两者都成立。
        let bounds = entity.visualBounds(relativeTo: nil)
        let rawHeight = (bounds.extents.y.isFinite && bounds.extents.y > 0.0001)
            ? bounds.extents.y
            : 1.0
        let scale = targetHeight / rawHeight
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
        danceEntity?.removeFromParent()
        danceEntity = nil
        isUsingDanceEntity = false
        partsEntity?.removeFromParent()
        partsEntity = nil
        isUsingPartsEntity = false
        jointEntities.removeAll()
        jointBaseTransforms.removeAll()
        vmdMotion = nil
        isUsingVmdMotion = false
        danceClip = nil
        danceClipSource = "程序化"

        anchor.addChild(entity)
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
        // 有骨骼剪辑就让 RealityKit 播；万一这份 USDZ 的 UsdSkel 没被解析成剪辑，
        // 至少还能靠整体呼吸动起来，不至于站着像一尊石膏。
        if !isPlaceholder {
            let names = entity.availableAnimations.map { $0.name ?? "(unnamed)" }
            print("[Character] availableAnimations: \(names)")
            danceClipSource = names.contains { $0.lowercased().contains("dance") } ? "包内" : "程序化"
            if names.isEmpty {
                startBreathFallback(entity)
            }

            // 独立舞蹈资源用同一套 USDA，只把动画源改成 Dance。
            // 加载成隐藏实体备用：主资产不暴露 Dance 时直接显示它，关节动画必定同源。
            if let danceURL = Bundle.main.url(forResource: "yinyue_dance", withExtension: "usdz") {
                Task { @MainActor [weak self] in
                    guard let self, self.root === entity else { return }
                    guard let loaded = try? await Entity.load(contentsOf: danceURL) else {
                        print("[Character] 独立舞蹈资源加载失败")
                        return
                    }
                    loaded.name = "character.dance"
                    loaded.scale = entity.scale
                    loaded.position = entity.position
                    loaded.transform.rotation = entity.transform.rotation
                    if #available(iOS 18.0, *) {
                        loaded.components.set(GroundingShadowComponent(castsShadow: true))
                    }
                    loaded.isEnabled = false
                    anchor.addChild(loaded)
                    self.danceEntity = loaded

                    let clip = loaded.availableAnimations.first {
                        $0.name?.lowercased().contains("dance") == true
                    } ?? loaded.availableAnimations.first
                    self.danceClip = clip
                    if self.danceClipSource == "程序化" && clip != nil {
                        self.danceClipSource = "独立"
                    }
                    print("[Character] 独立舞蹈实体就绪：\(clip?.name ?? "无")")
                }
            }

            // 真正的舞蹈数据：从 VMD 烘焙出的逐关节关键帧。
            let motionURL = Bundle.main.url(forResource: "iris_out_full_motion", withExtension: "json")
                ?? Bundle.main.url(forResource: "iris_out_motion", withExtension: "json")
                ?? Bundle.main.url(forResource: "getcha_motion", withExtension: "json")
            if let motionURL {
                Task { @MainActor [weak self] in
                    guard let self, self.root === entity else { return }
                    guard let data = try? Data(contentsOf: motionURL),
                          let motion = try? JSONDecoder().decode(VmdMotion.self, from: data) else {
                        print("[Character] VMD 舞蹈数据加载失败")
                        return
                    }
                    self.vmdMotion = motion
                    if self.danceClipSource == "程序化" {
                        self.danceClipSource = "VMD"
                    }
                    print("[Character] VMD 舞蹈就绪：\(motion.joints.count) 关节，\(motion.maxFrame) 帧，\(motion.sourceModel)")
                }
            }

            // 最终兜底：分部件实体。无骨骼剪辑时直接逐关节写变换。
            if let partsURL = Bundle.main.url(forResource: "yinyue_parts", withExtension: "usdz") {
                Task { @MainActor [weak self] in
                    guard let self, self.root === entity else { return }
                    guard let loaded = try? await Entity.load(contentsOf: partsURL) else {
                        print("[Character] 分部件资源加载失败")
                        return
                    }
                    loaded.name = "character.parts"
                    loaded.scale = entity.scale
                    loaded.position = entity.position
                    loaded.transform.rotation = entity.transform.rotation
                    if #available(iOS 18.0, *) {
                        loaded.components.set(GroundingShadowComponent(castsShadow: true))
                    }
                    loaded.isEnabled = false
                    anchor.addChild(loaded)
                    self.partsEntity = loaded

                    self.jointEntities.removeAll()
                    self.jointBaseTransforms.removeAll()
                    for name in self.partsJointNames {
                        if let joint = loaded.findEntity(named: name) {
                            self.jointEntities[name] = joint
                            self.jointBaseTransforms[name] = joint.transform
                        }
                    }
                    print("[Character] 分部件关节就绪：\(self.jointEntities.count)/\(self.partsJointNames.count)")
                }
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
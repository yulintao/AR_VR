import Foundation
import RealityKit
import QuartzCore
import SwiftUI

/// AR 桌面上的 3D 动态天气微缩场景：大海 + 沙滩 + 棕榈树 + 随天气变化的粒子。
///
/// 海面/沙滩/沙滩椅/棕榈树来自 Blender 导出的真实尺度 USDZ（纹理全烘焙进 UV 贴图）。
/// 海面用一组小方块做行波，雨/雪用一组下落粒子循环复用，
/// 由 CADisplayLink 驱动，20fps 节流（海浪/云/粒子都是低频环境动画，
/// 只降本回调频率，不影响 RealityKit 渲染；省下高刷屏上的 CPU/GPU 唤醒）。
@MainActor
final class WeatherSceneController {

    private var root: Entity?
    /// 从 Blender 导出的海景 USDZ 里找到的海面实体；顶点色自带浅→深渐变，只做轻微起伏。
    private var sea: ModelEntity?
    private var seaBaseY: Float = 0
    private var rainDrops: [ModelEntity] = []
    private var snowFlakes: [ModelEntity] = []
    private var sun: Entity?
    private var cloudGroup: Entity?

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var time: Float = 0
    private var mode: WeatherService.WeatherMode = .sunny
    /// USDZ 海面自带的顶点色渐变 PBR 材质，晴天时原样使用。
    private var seaBaseMaterial: RealityKit.Material?
    /// 上一次已应用的天气模式，避免重复重建海面材质。
    private var appliedSeaMode: WeatherService.WeatherMode?

    /// 场景是否已经建好。
    var isBuilt: Bool { root != nil }

    /// 沙滩椅在容器本地坐标（Blender CHAIR=(0.36,-0.42) → USD (0.36,0,0.42)），
    /// 仅当真实椅子网格尚未识别到时兜底。
    /// 必须从 root.convert(to: nil) 取真实世界变换：容器挂在 stage.anchor 下，
    /// ARKit 会话重置/重定位后 stage.anchor 不再恒等于单位矩阵，直接用
    /// root.transform.matrix 会把「相对 stage.anchor 的局部坐标」当成世界坐标。
    private static let chairLocalOffset = SIMD3<Float>(0.36, 0, 0.42)

    /// 由海滩容器真实世界变换 + Blender 导出的椅子地标 (0.36, 0, 0.42) 推算椅子落点。
    /// 不依赖 RealityKit 是否保留了 USDZ 节点名，作为真机上最稳定的兜底。
    var chairLandmarkWorldPosition: SIMD3<Float>? {
        guard let root else { return nil }
        let world = root.convert(transform: .identity, to: nil)
        return world.translation + simd_act(world.rotation, Self.chairLocalOffset)
    }

    /// 从真正加载的 weather_chair_* 网格世界包围盒中心识别椅子落点（取 X/Z）；
    /// 高度沿用沙面原点，保持躺姿高度校准。
    /// 真机上若节点名被改写或包围盒返回了容器局部坐标，与地标偏差超过 25 cm 时
    /// 一律以地标为准，避免角色走向错误落点、躺在椅子旁边。
    var chairWorldPosition: SIMD3<Float>? {
        guard let root, let landmark = chairLandmarkWorldPosition else { return nil }
        let world = root.convert(transform: .identity, to: nil)
        if let meshCenter = chairMeshWorldPosition {
            let err = simd_length(SIMD2<Float>(meshCenter.x - landmark.x,
                                               meshCenter.z - landmark.z))
            if err < 0.25 {
                return SIMD3<Float>(meshCenter.x, world.translation.y, meshCenter.z)
            }
        }
        return landmark
    }

    /// 海滩容器当前真实世界偏航角（沙滩椅轴线与大海正方向）。
    var worldYaw: Float {
        guard let root else { return 0 }
        let world = root.convert(transform: .identity, to: nil)
        return CharacterController.yaw(from: world.rotation)
    }

    /// 从真正加载的 USDZ 椅子网格集合求世界包围盒中心，而不是猜一个固定偏移。
    var chairMeshWorldPosition: SIMD3<Float>? {
        guard let root,
              let diorama = root.children.first(where: { $0.name == "weather.diorama.model" }) else { return nil }
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var found = false
        func visit(_ entity: Entity) {
            if entity.name.contains("weather_chair") {
                let bounds = entity.visualBounds(relativeTo: nil)
                if bounds.extents.x > 0 && bounds.extents.y > 0 && bounds.extents.z > 0 {
                    lo = simd_min(lo, bounds.center - bounds.extents * 0.5)
                    hi = simd_max(hi, bounds.center + bounds.extents * 0.5)
                    found = true
                }
            }
            for child in entity.children { visit(child) }
        }
        visit(diorama)
        return found ? (lo + hi) * 0.5 : nil
    }

    /// 海滩容器真实世界坐标（诊断与躺姿高度校准用）。
    var containerWorldPosition: SIMD3<Float>? {
        root?.convert(transform: .identity, to: nil).translation
    }

    /// 把大沙滩挂到 AR 场景根节点上，以角色当前站位为中心（置身其中），
    /// 并按角色朝向旋转：沙滩椅固定在角色右前方约 0.55 m，成为可走过去的世界地标。
    func build(in sceneRoot: Entity, center: SIMD3<Float> = .zero, yaw: Float = 0) {
        if root != nil { return }

        let container = Entity()
        container.name = "weather.diorama"
        sceneRoot.addChild(container)
        root = container
        // center / yaw 均为世界坐标，按父节点真实世界变换换算为局部变换。
        move(to: center, yaw: yaw)

        // Blender 导出的圆形海景：平滑海面 + 沙滩环 + 礁石 + 棕榈树。
        // 加载失败时不让整个天气功能崩掉，太阳/粒子仍可显示。
        if let diorama = try? Entity.loadModel(named: "weather_diorama") {
            diorama.name = "weather.diorama.model"
            container.addChild(diorama)
            if let found = Self.findEntity(containing: "weather_sea", in: diorama) as? ModelEntity {
                sea = found
                seaBaseY = found.position.y
                seaBaseMaterial = found.model?.materials.first
            }
        }
        buildSun(into: container)
        buildClouds(into: container)
        buildRain(into: container)
        buildSnow(into: container)

        apply(mode: mode)
        start()
    }

    /// 角色移动或相机换角度后，把已建好的大沙滩挪到角色当前世界站位并同步世界朝向。
    /// 父节点（stage.root → stage.anchor）经 ARKit 重定位后可能有非零平移/旋转，
    /// 因此必须把目标世界坐标反算回父节点局部坐标，不能把 center 直接写进 root.position。
    func move(to center: SIMD3<Float>, yaw: Float = 0) {
        guard let root, let parent = root.parent else { return }
        let parentWorld = parent.convert(transform: .identity, to: nil)
        let local = simd_act(parentWorld.rotation.inverse, center - parentWorld.translation)
        root.position = local
        let parentYaw = CharacterController.yaw(from: parentWorld.rotation)
        root.transform.rotation = simd_quatf(angle: yaw - parentYaw, axis: [0, 1, 0])
    }

    func remove() {
        stop()
        root?.removeFromParent()
        root = nil
        sea = nil
        rainDrops.removeAll()
        snowFlakes.removeAll()
        sun = nil
        cloudGroup = nil
        seaBaseMaterial = nil
        appliedSeaMode = nil
    }

    /// 天气切换：晴/多云/雨/雪，改变光照和粒子显隐。
    func apply(mode: WeatherService.WeatherMode) {
        self.mode = mode
        guard root != nil else { return }

        let cloudy = (mode == .cloudy || mode == .rain || mode == .snow)
        sun?.isEnabled = !cloudy
        cloudGroup?.isEnabled = cloudy
        rainDrops.forEach { $0.isEnabled = (mode == .rain) }
        snowFlakes.forEach { $0.isEnabled = (mode == .snow) }

        // 海面顶点色自带「浅滩青绿 → 深海湛蓝」渐变，晴天直接沿用 USDZ 原材质
        // （含 0.16 粗糙度 / 0.10 金属度与浅深渐变，不再整块盖成纯色）；
        // 阴雨/雪天才叠一层淡色做氛围，且只在模式变化时重建材质。
        let seaTint: UIColor?
        switch mode {
        case .sunny:  seaTint = nil
        case .cloudy: seaTint = UIColor(red: 0.74, green: 0.80, blue: 0.84, alpha: 1)
        case .rain:   seaTint = UIColor(red: 0.60, green: 0.70, blue: 0.78, alpha: 1)
        case .snow:   seaTint = UIColor(red: 0.90, green: 0.95, blue: 1.00, alpha: 1)
        }
        if appliedSeaMode != mode, let sea, let seaBaseMaterial {
            if let seaTint {
                // SimpleMaterial.color 与 displayColor 顶点色相乘，浅深渐变得以保留。
                sea.model?.materials = [SimpleMaterial(color: seaTint,
                                                        roughness: 0.20, isMetallic: false)]
            } else {
                // 晴天：还原 USDZ 原材质（含浅深渐变与原始粗糙度/金属度）。
                sea.model?.materials = [seaBaseMaterial]
            }
            appliedSeaMode = mode
        }
    }

    // MARK: - 场景搭建

    /// USDZ 导入后实体名可能带前缀，按包含关系递归找海面。
    private static func findEntity(containing token: String, in node: Entity) -> Entity? {
        if node.name.contains(token) { return node }
        for child in node.children {
            if let found = findEntity(containing: token, in: child) { return found }
        }
        return nil
    }

    private func buildSun(into parent: Entity) {
        let sunEntity = Entity()
        sunEntity.name = "weather.sun"
        // 6.4 m 真实尺度沙滩：太阳放在海平面上方 2.2 m 的天空里，不再像微缩场景
        // 那样贴着沙滩椅悬浮。
        sunEntity.position = SIMD3<Float>(0.90, 2.20, -1.60)
        let disc = ModelEntity(
            mesh: .generateSphere(radius: 0.10),
            materials: [UnlitMaterial(color: UIColor(red: 1.0, green: 0.85, blue: 0.35, alpha: 1))]
        )
        sunEntity.addChild(disc)
        // 不再挂 PointLight：ARKit 场景已有主光/补光与 IBL，额外动态点光源会
        // 每帧增加一次实时光照计算，是 AR 发热的隐性开销；太阳本身是 Unlit 发光球体。

        parent.addChild(sunEntity)
        sun = sunEntity
    }

    private func buildClouds(into parent: Entity) {
        let group = Entity()
        group.name = "weather.clouds"
        group.position = SIMD3<Float>(0.60, 1.90, -1.20)
        let cloudMat = SimpleMaterial(color: UIColor(red: 0.78, green: 0.80, blue: 0.84, alpha: 1),
                                      roughness: 1.0, isMetallic: false)
        for i in 0..<4 {
            let puff = ModelEntity(mesh: .generateSphere(radius: 0.14), materials: [cloudMat])
            puff.position = SIMD3<Float>(Float(i) * 0.22 - 0.33, Float(i % 2) * 0.06, 0)
            puff.scale = SIMD3<Float>(1.2, 0.8, 1.0)
            group.addChild(puff)
        }
        parent.addChild(group)
        cloudGroup = group
    }

    private func buildRain(into parent: Entity) {
        let mat = UnlitMaterial(color: UIColor(red: 0.60, green: 0.78, blue: 0.95, alpha: 0.85))
        for i in 0..<26 {
            let drop = ModelEntity(
                mesh: .generateBox(width: 0.004, height: 0.12, depth: 0.004),
                materials: [mat]
            )
            let x = Float(i % 9) * 0.28 - 1.12
            let z = Float(i / 9) * 0.28 - 0.84
            drop.position = SIMD3<Float>(x, Float(i % 5) * 0.28 + 0.10, z)
            drop.name = "weather.rain"
            parent.addChild(drop)
            rainDrops.append(drop)
        }
    }

    private func buildSnow(into parent: Entity) {
        let mat = UnlitMaterial(color: UIColor.white)
        for i in 0..<24 {
            let flake = ModelEntity(
                mesh: .generateSphere(radius: 0.009),
                materials: [mat]
            )
            let x = Float(i % 8) * 0.30 - 1.05
            let z = Float(i / 8) * 0.30 - 0.75
            flake.position = SIMD3<Float>(x, Float(i % 6) * 0.26 + 0.08, z)
            flake.name = "weather.snow"
            parent.addChild(flake)
            snowFlakes.append(flake)
        }
    }

    // MARK: - 动画

    private func start() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        // 海浪/云/粒子是缓慢环境动画，20fps 足够，省下高刷屏上的多余 CPU/GPU 唤醒。
        link.preferredFramesPerSecond = 20
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stop() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
    }

    /// 后台暂停 / 前台恢复，不动已建好的场景。
    func stopDisplayLink() { stop() }
    func startDisplayLinkIfBuilt() {
        guard root != nil, displayLink == nil else { return }
        start()
    }

    @objc private func step(_ link: CADisplayLink) {
        defer { lastTimestamp = link.timestamp }
        guard lastTimestamp > 0 else { return }
        let dt = Float(min(link.timestamp - lastTimestamp, 0.1))
        guard dt > 0 else { return }
        time += dt

        // Blender 海面已经带静态波纹 + 浅深渐变；这里只做整体轻浮 + 微倾。
        // 变化极小时跳过写 transform，避免反复弄脏 RealityKit 场景图。
        if let sea {
            let newY = seaBaseY + sin(time * 1.1) * 0.0006
            if abs(newY - sea.position.y) > 0.00003 {
                sea.position.y = newY
                sea.transform.rotation = simd_quatf(angle: sin(time * 0.55) * 0.004,
                                                    axis: [0, 0, 1])
            }
        }

        // 太阳缓慢上下浮动（Unlit 发光球体，无实时光源开销）。
        if let sun, sun.isEnabled {
            let newY = 2.20 + sin(time * 0.6) * 0.04
            if abs(newY - sun.position.y) > 0.0005 {
                sun.position.y = newY
            }
        }

        if mode == .rain {
            for (i, drop) in rainDrops.enumerated() {
                var p = drop.position
                p.y -= dt * 1.20
                if p.y < 0.02 { p.y = 1.40 + Float(i % 4) * 0.12 }
                drop.position = p
            }
        }
        if mode == .snow {
            for (i, flake) in snowFlakes.enumerated() {
                var p = flake.position
                p.y -= dt * 0.18
                p.x += sin(time * 0.8 + Float(i)) * dt * 0.04
                if p.y < 0.02 { p.y = 1.55 }
                flake.position = p
            }
        }
    }
}

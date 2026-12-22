import Foundation
import RealityKit
import QuartzCore
import SwiftUI

/// AR 桌面上的 3D 动态天气微缩场景：大海 + 沙滩 + 棕榈树 + 随天气变化的粒子。
///
/// 全部用程序化几何生成，不依赖外部模型/贴图，包体零增量。
/// 海面用一组小方块做行波，雨/雪用一组下落粒子循环复用，
/// 由 CADisplayLink 驱动，30fps 节流（只降本回调频率，不影响 RealityKit 渲染）。
@MainActor
final class WeatherSceneController {

    private var root: Entity?
    /// 从 Blender 导出的海景 USDZ 里找到的海面实体；只做轻微起伏，不再逐块画方格。
    private var sea: ModelEntity?
    private var seaBaseY: Float = 0
    private var rainDrops: [ModelEntity] = []
    private var snowFlakes: [ModelEntity] = []
    private var sun: Entity?
    private var cloudGroup: Entity?
    private var sunLight: PointLight?

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var time: Float = 0
    private var mode: WeatherService.WeatherMode = .sunny

    /// 场景是否已经建好。
    var isBuilt: Bool { root != nil }

    /// 把场景挂到 AR 场景根节点上。位置放在角色旁边（桌面局部坐标）。
    func build(in sceneRoot: Entity, center: SIMD3<Float> = SIMD3<Float>(0.13, 0, -0.02)) {
        if root != nil { return }

        let container = Entity()
        container.name = "weather.diorama"
        container.position = center
        sceneRoot.addChild(container)
        root = container

        // Blender 导出的圆形海景：平滑海面 + 沙滩环 + 礁石 + 棕榈树。
        // 加载失败时不让整个天气功能崩掉，太阳/粒子仍可显示。
        if let diorama = try? Entity.loadModel(named: "weather_diorama") {
            diorama.name = "weather.diorama.model"
            container.addChild(diorama)
            if let found = Self.findEntity(containing: "weather_sea", in: diorama) as? ModelEntity {
                sea = found
                seaBaseY = found.position.y
            }
        }
        buildSun(into: container)
        buildClouds(into: container)
        buildRain(into: container)
        buildSnow(into: container)

        apply(mode: mode)
        start()
    }

    /// 角色移动或相机换角度后，把已建好的微缩场景挪到新的"角色右侧"。
    func move(to center: SIMD3<Float>) {
        guard let root else { return }
        root.position = center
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
        sunLight = nil
    }

    /// 天气切换：晴/多云/雨/雪，改变光照和粒子显隐。
    func apply(mode: WeatherService.WeatherMode) {
        self.mode = mode
        guard root != nil else { return }

        let cloudy = (mode == .cloudy || mode == .rain || mode == .snow)
        sun?.isEnabled = !cloudy
        sunLight?.isEnabled = !cloudy
        cloudGroup?.isEnabled = cloudy
        rainDrops.forEach { $0.isEnabled = (mode == .rain) }
        snowFlakes.forEach { $0.isEnabled = (mode == .snow) }

        // 晴：海面更亮更蓝；阴雨天：压暗偏灰，避免恶劣天气还很鲜艳。
        let seaColor: UIColor
        switch mode {
        case .sunny: seaColor = UIColor(red: 0.10, green: 0.55, blue: 0.85, alpha: 1)
        case .cloudy: seaColor = UIColor(red: 0.24, green: 0.40, blue: 0.52, alpha: 1)
        case .rain: seaColor = UIColor(red: 0.16, green: 0.31, blue: 0.44, alpha: 1)
        case .snow: seaColor = UIColor(red: 0.45, green: 0.62, blue: 0.72, alpha: 1)
        }
        let mat = SimpleMaterial(color: seaColor, roughness: 0.25, isMetallic: false)
        sea?.model?.materials = [mat]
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
        sunEntity.position = SIMD3<Float>(0.05, 0.085, -0.05)
        let disc = ModelEntity(
            mesh: .generateSphere(radius: 0.011),
            materials: [UnlitMaterial(color: UIColor(red: 1.0, green: 0.85, blue: 0.35, alpha: 1))]
        )
        sunEntity.addChild(disc)

        let light = PointLight()
        light.light.color = UIColor(red: 1.0, green: 0.93, blue: 0.75, alpha: 1)
        light.light.intensity = 2200
        sunEntity.addChild(light)
        sunLight = light

        parent.addChild(sunEntity)
        sun = sunEntity
    }

    private func buildClouds(into parent: Entity) {
        let group = Entity()
        group.name = "weather.clouds"
        group.position = SIMD3<Float>(0.03, 0.075, -0.04)
        let cloudMat = SimpleMaterial(color: UIColor(red: 0.78, green: 0.80, blue: 0.84, alpha: 1),
                                      roughness: 1.0, isMetallic: false)
        for i in 0..<4 {
            let puff = ModelEntity(mesh: .generateSphere(radius: 0.010), materials: [cloudMat])
            puff.position = SIMD3<Float>(Float(i) * 0.012 - 0.018, Float(i % 2) * 0.004, 0)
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
                mesh: .generateBox(width: 0.0007, height: 0.012, depth: 0.0007),
                materials: [mat]
            )
            let x = Float(i % 9) * 0.018 - 0.072
            let z = Float(i / 9) * 0.018 - 0.054
            drop.position = SIMD3<Float>(x, Float(i % 5) * 0.012, z)
            drop.name = "weather.rain"
            parent.addChild(drop)
            rainDrops.append(drop)
        }
    }

    private func buildSnow(into parent: Entity) {
        let mat = UnlitMaterial(color: UIColor.white)
        for i in 0..<24 {
            let flake = ModelEntity(
                mesh: .generateSphere(radius: 0.0016),
                materials: [mat]
            )
            let x = Float(i % 8) * 0.020 - 0.070
            let z = Float(i / 8) * 0.020 - 0.050
            flake.position = SIMD3<Float>(x, Float(i % 6) * 0.010, z)
            flake.name = "weather.snow"
            parent.addChild(flake)
            snowFlakes.append(flake)
        }
    }

    // MARK: - 动画

    private func start() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        // 海浪/云是缓慢环境动画，30fps 足够，省下高刷屏上的多余 CPU/GPU 唤醒。
        link.preferredFramesPerSecond = 30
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

        // Blender 海面已经带静态波纹；这里只做整体轻浮 + 微倾，比逐块抖动自然且省电。
        if let sea {
            sea.position.y = seaBaseY + sin(time * 1.1) * 0.0006
            sea.transform.rotation = simd_quatf(angle: sin(time * 0.55) * 0.004,
                                                axis: [0, 0, 1])
        }

        // 太阳缓慢自转 + 轻微上下浮动。
        if let sun, sun.isEnabled {
            sun.position.y = 0.085 + sin(time * 0.6) * 0.003
        }

        if mode == .rain {
            for (i, drop) in rainDrops.enumerated() {
                var p = drop.position
                p.y -= dt * 0.11
                if p.y < 0.006 { p.y = 0.075 + Float(i % 4) * 0.006 }
                drop.position = p
            }
        }
        if mode == .snow {
            for (i, flake) in snowFlakes.enumerated() {
                var p = flake.position
                p.y -= dt * 0.018
                p.x += sin(time * 0.8 + Float(i)) * dt * 0.004
                if p.y < 0.006 { p.y = 0.070 }
                flake.position = p
            }
        }
    }
}

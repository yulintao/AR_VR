import Foundation
import RealityKit
import QuartzCore
import SwiftUI

/// AR 桌面上的 3D 动态天气微缩场景：大海 + 沙滩 + 棕榈树 + 随天气变化的粒子。
///
/// 全部用程序化几何生成，不依赖外部模型/贴图，包体零增量。
/// 海面用一组小方块做行波，雨/雪用一组下落粒子循环复用，
/// 由 CADisplayLink 驱动，不锁帧（锁帧会把整个渲染拖慢）。
@MainActor
final class WeatherSceneController {

    private var root: Entity?
    private var seaTiles: [ModelEntity] = []
    private var seaBase: [Float] = []
    private var rainDrops: [ModelEntity] = []
    private var snowFlakes: [ModelEntity] = []
    private var sun: Entity?
    private var cloudGroup: Entity?
    private var sunLight: PointLight?

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var time: Float = 0
    private var mode: WeatherService.WeatherMode = .sunny

    private let seaCols = 10
    private let seaRows = 10
    private let tile: Float = 0.016
    private let seaHeight: Float = 0.004
    private let sceneWidth: Float = 0.16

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

        buildSea(into: container)
        buildBeach(into: container)
        buildPalm(into: container, at: SIMD3<Float>(-0.052, 0, 0.045), scale: 1.0)
        buildPalm(into: container, at: SIMD3<Float>(-0.068, 0, 0.028), scale: 0.75)
        buildSun(into: container)
        buildClouds(into: container)
        buildRain(into: container)
        buildSnow(into: container)

        apply(mode: mode)
        start()
    }

    func remove() {
        stop()
        root?.removeFromParent()
        root = nil
        seaTiles.removeAll()
        seaBase.removeAll()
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
        seaTiles.forEach { $0.model?.materials = [mat] }
    }

    // MARK: - 场景搭建

    private func buildSea(into parent: Entity) {
        for r in 0..<seaRows {
            for c in 0..<seaCols {
                let x = (Float(c) - Float(seaCols - 1) / 2) * tile
                let z = (Float(r) - Float(seaRows - 1) / 2) * tile
                let tileEntity = ModelEntity(
                    mesh: .generateBox(width: tile * 0.96, height: seaHeight, depth: tile * 0.96),
                    materials: [SimpleMaterial(color: UIColor(red: 0.10, green: 0.55, blue: 0.85, alpha: 1),
                                               roughness: 0.25, isMetallic: false)]
                )
                tileEntity.position = SIMD3<Float>(x, 0.003, z)
                tileEntity.name = "weather.sea.\(r).\(c)"
                parent.addChild(tileEntity)
                seaTiles.append(tileEntity)
                seaBase.append(z)
            }
        }
    }

    private func buildBeach(into parent: Entity) {
        // 沙滩：一块压扁的暖色立方体 + 几块小礁石，做出海岸线层次。
        let sand = ModelEntity(
            mesh: .generateBox(width: sceneWidth * 0.72, height: 0.006, depth: 0.055),
            materials: [SimpleMaterial(color: UIColor(red: 0.94, green: 0.83, blue: 0.62, alpha: 1),
                                       roughness: 0.95, isMetallic: false)]
        )
        sand.position = SIMD3<Float>(-0.045, 0.002, 0.02)
        sand.name = "weather.beach"
        parent.addChild(sand)

        let rockColors: [UIColor] = [
            UIColor(red: 0.55, green: 0.54, blue: 0.52, alpha: 1),
            UIColor(red: 0.46, green: 0.47, blue: 0.48, alpha: 1)
        ]
        let spots: [SIMD3<Float>] = [
            SIMD3<Float>(-0.005, 0.006, 0.055),
            SIMD3<Float>(0.02, 0.005, 0.05),
            SIMD3<Float>(-0.09, 0.005, 0.052)
        ]
        for (i, spot) in spots.enumerated() {
            let rock = ModelEntity(
                mesh: .generateSphere(radius: 0.006),
                materials: [SimpleMaterial(color: rockColors[i % rockColors.count],
                                           roughness: 0.9, isMetallic: false)]
            )
            rock.scale = SIMD3<Float>(1.3, 0.7, 1.0)
            rock.position = spot
            rock.name = "weather.rock"
            parent.addChild(rock)
        }
    }

    private func buildPalm(into parent: Entity, at position: SIMD3<Float>, scale: Float) {
        let palm = Entity()
        palm.name = "weather.palm"
        palm.position = position
        palm.scale = SIMD3<Float>(repeating: scale)

        // generateCylinder 是 iOS 18+，工程目标 iOS 17，用细长方块当树干。
        let trunk = ModelEntity(
            mesh: .generateBox(width: 0.0044, height: 0.045, depth: 0.0044),
            materials: [SimpleMaterial(color: UIColor(red: 0.55, green: 0.38, blue: 0.22, alpha: 1),
                                       roughness: 0.9, isMetallic: false)]
        )
        trunk.position = [0, 0.026, 0]
        trunk.orientation = simd_quatf(angle: 0.12, axis: [0, 0, 1])
        palm.addChild(trunk)

        let leafMat = SimpleMaterial(color: UIColor(red: 0.20, green: 0.62, blue: 0.32, alpha: 1),
                                     roughness: 0.8, isMetallic: false)
        for i in 0..<6 {
            let leaf = ModelEntity(
                mesh: .generateBox(width: 0.024, height: 0.0012, depth: 0.006),
                materials: [leafMat]
            )
            let angle = Float(i) * (2 * .pi / 6)
            leaf.position = SIMD3<Float>(cos(angle) * 0.010, 0.049, sin(angle) * 0.010)
            leaf.orientation = simd_quatf(angle: angle, axis: [0, 1, 0])
                * simd_quatf(angle: -0.25, axis: [0, 0, 1])
            palm.addChild(leaf)
        }
        parent.addChild(palm)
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
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stop() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
    }

    @objc private func step(_ link: CADisplayLink) {
        defer { lastTimestamp = link.timestamp }
        guard lastTimestamp > 0 else { return }
        let dt = Float(min(link.timestamp - lastTimestamp, 0.1))
        guard dt > 0 else { return }
        time += dt

        // 海面行波：两个不同频率的正弦叠加，避免整齐得像传送带。
        for (i, tile) in seaTiles.enumerated() {
            let x = Float(i % seaCols)
            let z = seaBase[i]
            let wave = sin(x * 0.55 + time * 1.6) * 0.0022
                + cos(z * 70 + time * 1.1) * 0.0014
            tile.position.y = 0.003 + wave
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

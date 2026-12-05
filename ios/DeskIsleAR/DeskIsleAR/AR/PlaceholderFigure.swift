import Foundation
import RealityKit
import UIKit

/// 没有美术资产时的灰模人形。
///
/// M0 必须先跑链路再谈美术（计划书第 8 节的原话）。这里用基础几何体拼一个
/// 有比例的站姿人形，带裙摆和长发轮廓，方便判断尺度、遮挡和取景是否成立。
/// 返回的是**单位高度（约 1.0）**的实体，真实身高由 `CharacterController` 统一换算。
enum PlaceholderFigure {

    static func build() -> Entity {
        let root = Entity()
        root.name = "placeholder.yinyue"

        let skin = SimpleMaterial(color: UIColor(white: 0.82, alpha: 1), roughness: 0.7, isMetallic: false)
        let robe = SimpleMaterial(color: UIColor(red: 0.88, green: 0.90, blue: 0.94, alpha: 1), roughness: 0.55, isMetallic: false)
        let hair = SimpleMaterial(color: UIColor(red: 0.90, green: 0.92, blue: 0.96, alpha: 1), roughness: 0.35, isMetallic: false)
        let accent = SimpleMaterial(color: UIColor(red: 0.55, green: 0.72, blue: 0.95, alpha: 1), roughness: 0.4, isMetallic: true)

        // 单位高度 = 1，最后统一缩放，改比例不影响代码。
        // 头高约占 1/7，裙摆从腰线向下张开。
        let head = ModelEntity(mesh: .generateSphere(radius: 0.055), materials: [skin])
        head.name = "head"
        head.position = [0, 0.905, 0]

        let hairBack = ModelEntity(
            mesh: column(height: 0.42, radius: 0.075),
            materials: [hair]
        )
        hairBack.name = "hair"
        hairBack.position = [0, 0.72, -0.03]

        let neck = ModelEntity(mesh: column(height: 0.05, radius: 0.022), materials: [skin])
        neck.position = [0, 0.845, 0]

        let torso = ModelEntity(mesh: column(height: 0.24, radius: 0.085), materials: [robe])
        torso.name = "torso"
        torso.position = [0, 0.71, 0]

        let skirt = ModelEntity(
            mesh: flared(height: 0.60, radius: 0.22),
            materials: [robe]
        )
        skirt.name = "skirt"
        skirt.position = [0, 0.30, 0]

        let sleeveL = ModelEntity(mesh: column(height: 0.34, radius: 0.045), materials: [robe])
        sleeveL.name = "sleeveL"
        sleeveL.position = [-0.11, 0.62, 0]
        sleeveL.transform.rotation = simd_quatf(angle: -0.18, axis: [0, 0, 1])

        let sleeveR = sleeveL.clone(recursive: false)
        sleeveR.name = "sleeveR"
        sleeveR.position = [0.11, 0.62, 0]
        sleeveR.transform.rotation = simd_quatf(angle: 0.18, axis: [0, 0, 1])

        let belt = ModelEntity(mesh: column(height: 0.02, radius: 0.088), materials: [accent])
        belt.position = [0, 0.585, 0]

        // 额间月纹：一小片自发光，暗光下也能认出是个角色而不是灰模。
        let mark = ModelEntity(
            mesh: .generateSphere(radius: 0.012),
            materials: [UnlitMaterial(color: UIColor(red: 0.62, green: 0.80, blue: 1.0, alpha: 1))]
        )
        mark.position = [0, 0.925, 0.052]

        [hairBack, neck, torso, skirt, sleeveL, sleeveR, belt, head, mark].forEach { root.addChild($0) }

        return root
    }
    // MARK: - 几何体兜底

    /// 圆柱在 iOS 18 之前没有生成器，用圆角方块近似。灰模够用，正式资产走 USDZ。
    private static func column(height: Float, radius: Float) -> MeshResource {
        if #available(iOS 18.0, *) {
            return .generateCylinder(height: height, radius: radius)
        }
        return .generateBox(size: [radius * 2, height, radius * 2], cornerRadius: radius * 0.45)
    }

    /// 裙摆的锥体同理，退化成略宽的圆角方块，保住上身窄、下摆宽的轮廓。
    private static func flared(height: Float, radius: Float) -> MeshResource {
        if #available(iOS 18.0, *) {
            return .generateCone(height: height, radius: radius)
        }
        return .generateBox(size: [radius * 2, height, radius * 1.8], cornerRadius: radius * 0.35)
    }
}

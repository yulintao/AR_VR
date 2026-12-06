import ARKit
import RealityKit

/// 设备能力探测。AR 的体验分叉几乎全在这几行里，所以单独收口。
enum ARDeviceCapability {

    /// LiDAR 机型：能拿到稠密场景网格，可以真正做物体级遮挡（水杯、键盘、显示器）。
    static var hasLiDAR: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
    }

    /// 深度帧（LiDAR 与部分 TrueDepth 机型均可）。smoothedSceneDepth 比 sceneDepth 稳。
    /// 注意：`.sceneDepth` 与 `.smoothedSceneDepth` 只取其一，且不要和
    /// `.personSegmentationWithDepth` 同时塞进 frameSemantics，容易触发不支持的组合。
    /// 当前链路的人物遮挡由 RealityKit 按 `.personSegmentationWithDepth` 自动处理，
    /// 场景网格遮挡由 `MeshOcclusionManager` 负责，所以这里默认不额外开深度帧。
    static var depthSemantic: ARConfiguration.FrameSemantics? {
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            return .smoothedSceneDepth
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            return .sceneDepth
        }
        return nil
    }

    /// 人物遮挡：同事走过时角色不被“穿透”，这是存在感的关键。
    static var supportsPersonOcclusion: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentationWithDepth)
    }

    static var summary: String {
        hasLiDAR ? "LiDAR 场景网格已启用" : "无 LiDAR：深度降级模式"
    }
}

enum ARStageConfiguration {

    /// 桌面场景的基准配置。
    /// - 只保留必要的语义，帧语义越多 GPU/CPU 开销越大，桌面场景不需要 bodyTracking。
    /// - Parameter tracking: 传入参考图时开启图片追踪，此时不用先找平面，
    ///   角色直接站在那张图上。传 nil 就是常规的平面检测模式。
    static func make(tracking referenceImage: ARReferenceImage? = nil) -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()

        // 桌面是水平面，墙面留一个是为了让用户在会议室也能立起来看。
        // 图片追踪模式下不需要平面，关掉能省一部分算力。
        config.planeDetection = referenceImage == nil ? [.horizontal, .vertical] : []

        // 图片追踪：只追一张图，追得越久越稳；同时追多张会让每张的更新频率掉下来。
        // ARKit 没有"是否支持图片追踪"的能力位——所有支持 world tracking 的机型都支持，
        // 所以这里不需要再判断能力。
        if let referenceImage {
            config.detectionImages = [referenceImage]
            config.maximumNumberOfTrackedImages = 1
            // 图片不需要完全被看到才开始追，斜着扫也能出锚点
            config.automaticImageScaleEstimationEnabled = false
        }
        config.worldAlignment = .gravity
        config.isAutoFocusEnabled = true

        // 环境贴图：让角色的金属/珠光材质吃到真实光照，暗光环境下不会糊成一片。
        config.environmentTexturing = .automatic

        var semantics: ARConfiguration.FrameSemantics = []
        if ARDeviceCapability.supportsPersonOcclusion {
            semantics.insert(.personSegmentationWithDepth)
        }
        config.frameSemantics = semantics

        // LiDAR：网格 + 分类（floor / seat / table / wall），后面做“避让桌面杂物”要用分类。
        if ARDeviceCapability.hasLiDAR {
            config.sceneReconstruction = .meshWithClassification
        }

        return config
    }

    /// 恢复已保存的世界地图时用，其余参数保持一致。
    static func make(restoring worldMap: ARWorldMap) -> ARWorldTrackingConfiguration {
        let config = make()
        config.initialWorldMap = worldMap
        return config
    }
}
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

    /// 省电模式开关的持久化键。默认开启：AR 里最耗电的不是渲染，而是每帧的
    /// 人物分割神经网络 + LiDAR 逐帧网格重建，桌面小场景里几乎看不出差别。
    private static let lowPowerKey = "deskaisle.ar.lowPower"
    static var lowPowerEnabled: Bool {
        get { UserDefaults.standard.object(forKey: lowPowerKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: lowPowerKey) }
    }

    /// 桌面场景的基准配置。
    /// - 只保留必要的语义，帧语义越多 GPU/CPU 开销越大，桌面场景不需要 bodyTracking。
    /// - Parameter tracking: 传入参考图时开启图片追踪，此时不用先找平面，
    ///   角色直接站在那张图上。传 nil 就是常规的平面检测模式。
    /// - Parameter lowPower: 省电模式关掉每帧人物分割、LiDAR 网格重建与自动对焦；
    ///   只留水平面检测，放置/路线/交互完全不受影响，续航明显更久。
    static func make(
        tracking referenceImage: ARReferenceImage? = nil,
        lowPower: Bool = lowPowerEnabled
    ) -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()

        // 桌面场景只需要水平面。竖平面之前是给"靠墙立着看"用的，但画路线
        // 现在直接按相机射线投影，不再依赖平面命中；关掉竖平面能明显降低
        // ARKit 的平面追踪负载和耗电。
        config.planeDetection = referenceImage == nil ? [.horizontal] : []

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
        // 自动对焦会持续驱动马达与 focus 搜索，桌面微缩场景用固定对焦足够清晰。
        config.isAutoFocusEnabled = !lowPower

        // 相机采集帧率是 AR 耗电最大的一项：默认 60fps 会同时驱动摄像头、ARKit 跟踪
        // 和每帧回调。省电模式下挑 30fps 里分辨率最高的一档，直接省掉一半采集与跟踪功耗，
        // 又保留足够像素给平面检测与指尖定位。高画质模式沿用系统默认。
        if lowPower, let format = Self.preferredLowPowerVideoFormat() {
            config.videoFormat = format
        }

        // 环境贴图：让角色的金属/珠光材质吃到真实光照，暗光环境下不会糊成一片。
        config.environmentTexturing = lowPower ? .none : .automatic

        // 人物分割（.personSegmentationWithDepth）每帧跑一次神经推理，是 AR 耗电大头；
        // 省电模式下关掉，只有用户主动切到「高画质遮挡」才启用。
        var semantics: ARConfiguration.FrameSemantics = []
        if !lowPower, ARDeviceCapability.supportsPersonOcclusion {
            semantics.insert(.personSegmentationWithDepth)
        }
        config.frameSemantics = semantics

        // LiDAR：只重建网格做遮挡。分类（floor/table/wall）目前没有任何代码读取，
        // 却要多跑一遍语义推理，是耗电大头；省电模式直接不重建网格。
        if !lowPower, ARDeviceCapability.hasLiDAR {
            config.sceneReconstruction = .mesh
        }

        return config
    }

    /// 恢复已保存的世界地图时用，其余参数保持一致。
    static func make(restoring worldMap: ARWorldMap) -> ARWorldTrackingConfiguration {
        let config = make()
        config.initialWorldMap = worldMap
        return config
    }

    /// 省电模式像素上限：1920×1440（约 2.76 MP）。
    /// iPhone Pro 的 30fps 档里存在 2560×1920、3840×2880 等高分辨率档，
    /// 之前"挑 30fps 里分辨率最高的一档"会把像素吞吐推到 331 MP/s，
    /// 反而比默认 1920×1440@60（166 MP/s）更耗电、更烫，是 AR 发烫的主因。
    /// 桌面微缩场景用 1920×1440@30（83 MP/s）已足够平面检测与指尖定位，
    /// 采集/ARKit 追踪/Vision 输入像素量直接降到原来的 1/4。
    static let lowPowerMaxPixels = 1920 * 1440

    /// 纯逻辑：在候选采集格式里挑「≤30fps 且分辨率不超过上限」中最高的一档；
    /// 没有满足上限的 30fps 档时退回 30fps 里最低分辨率，没有 30fps 档则 nil。
    static func selectLowPowerFormat(
        _ candidates: [(fps: Int, width: Int, height: Int)],
        maxPixels: Int = lowPowerMaxPixels
    ) -> (fps: Int, width: Int, height: Int)? {
        let thirty = candidates.filter { $0.fps <= 30 }
        guard !thirty.isEmpty else { return nil }
        let bounded = thirty.filter { $0.width * $0.height <= maxPixels }
        let pool = bounded.isEmpty ? thirty : bounded
        return pool.max { $0.width * $0.height < $1.width * $1.height }
    }

    /// 在设备支持的采集格式里按 `selectLowPowerFormat` 的省电策略挑选；
    /// 没有 30fps 档就退回系统默认配置。
    static func preferredLowPowerVideoFormat() -> ARConfiguration.VideoFormat? {
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        let candidates = formats.map {
            (fps: Int($0.framesPerSecond),
             width: Int($0.imageResolution.width),
             height: Int($0.imageResolution.height))
        }
        guard let picked = selectLowPowerFormat(candidates) else { return nil }
        return formats.first {
            Int($0.framesPerSecond) == picked.fps
                && Int($0.imageResolution.width) == picked.width
                && Int($0.imageResolution.height) == picked.height
        }
    }
}
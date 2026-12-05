import Foundation
import UIKit
import SwiftUI
import ARKit
import RealityKit
import QuartzCore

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
    @Published private(set) var surfaceText: String = ""
    @Published private(set) var spokenLine: String?
    @Published private(set) var isUsingPlaceholder: Bool = false
    /// 立牌多角度切换的实时诊断：当前视图 + 方位角。真机上用来核对阈值和左右映射。
    @Published private(set) var viewDebug: String = ""
    @Published var showsMesh: Bool = false {
        didSet { occlusion.showsWireframe = showsMesh }
    }
    @Published var isPatrolling: Bool = false {
        didSet { character.setPatrolling(isPatrolling) }
    }

    // MARK: - 组件

    private let occlusion = MeshOcclusionManager()
    private let placement = PlacementController()
    private let character = CharacterController()
    private var arView: ARView?
    private var coaching: ARCoachingOverlayView?
    private var lineTask: Task<Void, Never>?
    private var lastDebugUpdate: CFTimeInterval = 0
    private var worldRoot: Entity?

    // MARK: - 建视图

    func makeARView() -> ARView {
        if let arView { return arView }

        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.session.delegate = self
        view.environment.lighting.intensityExponent = 1.0
        view.renderOptions.insert(.disableMotionBlur)
        arView = view

        let root = Entity()
        root.name = "stage.root"
        let stageAnchor = AnchorEntity(world: .zero)
        stageAnchor.name = "stage.anchor"
        stageAnchor.addChild(root)
        view.scene.addAnchor(stageAnchor)
        worldRoot = root

        attachCoaching(to: view)
        attachGestures(to: view)
        setupCharacterCallbacks()
        runSession()

        return view
    }

    private func attachCoaching(to view: ARView) {
        let overlay = ARCoachingOverlayView()
        overlay.session = view.session
        overlay.goal = .horizontalPlane
        overlay.activatesAutomatically = true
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
                self.hint = usedPlaceholder
                    ? "灰模占位：放入 yinyue.usdz 后自动替换"
                    : "点一下她，会说话"
            case .failed(let message):
                self.hint = "角色加载失败：\(message)"
            case .idle:
                self.phase = .readyToPlace
                self.hint = "点桌面放置"
            }
        }
    }

    // MARK: - 会话

    private func runSession(restoring map: ARWorldMap? = nil) {
        guard let arView else { return }
        let config = map.map { ARStageConfiguration.make(restoring: $0) }
            ?? ARStageConfiguration.make()
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        occlusion.removeAll()
    }

    func pause() {
        arView?.session.pause()
        occlusion.removeAll()
        character.remove()
    }

    func resetScene() {
        lineTask?.cancel()
        spokenLine = nil
        isPatrolling = false
        character.remove()
        occlusion.removeAll()
        runSession()
        surfaceText = ""
        phase = .scanning
        hint = "重新扫描中，请对准桌面"
    }

    // MARK: - 交互

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard let arView else { return }
        let point = recognizer.location(in: arView)

        // 先判断是不是点在角色身上：命中就只做反应，不重放。
        // iOS 18 走碰撞体命中，低版本走屏幕投影距离判定。
        let hitEntity = arView.entity(at: point)
        if (hitEntity.map(isCharacterHit) ?? false)
            || character.isTapOnCharacter(at: point, in: arView) {
            character.playReaction()
            speak(YinYueProfile.randomLine())
            return
        }

        guard let result = placement.placement(at: point, in: arView) else {
            hint = "没找到平面，慢一点移动手机再试"
            return
        }

        let facing = PlacementController.facingCamera(
            base: result.transform,
            camera: arView.cameraTransform.matrix,
            modelOffset: YinYueProfile.modelFacingOffset
        )
        character.place(into: arView, worldTransform: facing)
        surfaceText = "\(result.surface.rawValue) · \(String(format: "%.2f", result.distance)) m"
        phase = .loading
        hint = "放置中"
    }

    @objc private func handleReset(_ recognizer: UITapGestureRecognizer) {
        resetScene()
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

    private func speak(_ line: String) {
        spokenLine = line
        character.speak(duration: 3.2)
        lineTask?.cancel()
        lineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled else { return }
            self?.spokenLine = nil
        }
    }

    /// 供 HUD 主动触发一句台词。
    func poke() {
        character.playReaction()
        speak(YinYueProfile.randomLine())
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

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let cameraTransform = frame.camera.transform
        let trackingState = frame.camera.trackingState

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.character.updateFacing(cameraTransform: cameraTransform)

            // 诊断文字按 4 Hz 刷新就够看，跟着 60 fps 刷会让 SwiftUI 一直重排。
            let now = CACurrentMediaTime()
            if now - self.lastDebugUpdate > 0.25 {
                self.lastDebugUpdate = now
                let debug = self.character.viewDiagnostics
                if debug != self.viewDebug { self.viewDebug = debug }
            }

            guard self.phase == .initializing || self.phase == .scanning || self.phase == .readyToPlace else {
                return
            }
            switch trackingState {
            case .normal:
                self.phase = .readyToPlace
                self.hint = "对准桌面，点一下放置"
            case .limited(let reason):
                self.hint = reason == .initializing ? "正在建立空间，请缓慢移动" : "跟踪受限，找有纹理的地面"
            case .notAvailable:
                self.hint = "相机不可用"
            }
        }
    }

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshes.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, let root = self.worldRoot else { return }
            meshes.forEach { self.occlusion.upsert($0, in: root) }
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshes.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, let root = self.worldRoot else { return }
            meshes.forEach { self.occlusion.upsert($0, in: root) }
        }
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshes.isEmpty else { return }
        Task { @MainActor [weak self] in
            meshes.forEach { self?.occlusion.remove($0) }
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
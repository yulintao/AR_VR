import CoreLocation
import Foundation

/// 记录真实定位路线（只在 App 进程内存里，不上传、不写磁盘）。
///
/// 只有在用户主动点击「开始记录」时才请求定位权限并开始更新；
/// 定位精度默认降低时（`NSLocationDefaultAccuracyReduced`），绘制路线前
/// 会请求一次临时精确位置，仅用于在本机地图上画出路线。
@MainActor
final class WalkingRouteTracker: NSObject, ObservableObject {

    /// 简化后的路线折线，直接用于地图与 `WalkingRoutePlanner`。
    @Published private(set) var route: [RouteCoordinate] = []
    @Published private(set) var isTracking = false
    @Published private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var accuracyAuthorization: CLAccuracyAuthorization = .reducedAccuracy
    /// 截图测试模式使用内置演示路线，不触发系统定位授权。
    @Published private(set) var usingDemoRoute = false
    /// 当前状态文案键，由界面通过 `L10n.tr` 本地化。
    @Published private(set) var statusKey: String = "walkmap.status.idle"

    private let manager = CLLocationManager()
    private var rawPoints: [RouteCoordinate] = []
    private var wantsTracking = false
    private let screenshotMode = ProcessInfo.processInfo.arguments.contains("--screenshot-test")
    private let fullAccuracyPurposeKey = "WalkingRoute"
    private let maximumRawPoints = 6000

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 4
        manager.activityType = .fitness
        manager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
    }

    /// 用户主动开始记录路线。
    func startTracking() {
        if screenshotMode {
            loadDemoRoute()
            return
        }
        wantsTracking = true
        authorizationStatus = manager.authorizationStatus
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            beginUpdates()
        case .notDetermined:
            statusKey = "walkmap.status.requesting"
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            isTracking = false
            statusKey = "walkmap.status.denied"
        @unknown default:
            isTracking = false
            statusKey = "walkmap.status.denied"
        }
    }

    /// 停止记录，但保留已经画出的路线。
    func stopTracking() {
        wantsTracking = false
        manager.stopUpdatingLocation()
        isTracking = false
        if !route.isEmpty {
            statusKey = "walkmap.status.paused"
        } else {
            statusKey = "walkmap.status.idle"
        }
    }

    /// 清除路线与原始采样点。
    func clearRoute() {
        wantsTracking = false
        manager.stopUpdatingLocation()
        rawPoints.removeAll()
        route = []
        isTracking = false
        usingDemoRoute = false
        statusKey = "walkmap.status.idle"
    }

    /// 载入确定性演示路线（截图测试与自检使用）。
    func loadDemoRoute() {
        rawPoints = WalkingRoutePlanner.demoRoute()
        route = WalkingRoutePlanner.simplify(
            rawPoints, tolerance: 2, maxPoints: WalkingRoutePlanner.maximumRoutePoints)
        isTracking = true
        usingDemoRoute = true
        statusKey = "walkmap.status.tracking"
    }

    // MARK: - 内部

    private func beginUpdates() {
        if manager.accuracyAuthorization == .reducedAccuracy {
            // 仅在绘制路线时请求一次临时精确位置；路线本身只留在本机内存。
            manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: fullAccuracyPurposeKey)
        }
        manager.startUpdatingLocation()
        isTracking = true
        usingDemoRoute = false
        statusKey = "walkmap.status.tracking"
    }

    fileprivate func handleAuthorization(_ status: CLAuthorizationStatus,
                                         accuracy: CLAccuracyAuthorization) {
        authorizationStatus = status
        accuracyAuthorization = accuracy
        guard wantsTracking else { return }
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            beginUpdates()
        case .denied, .restricted:
            isTracking = false
            statusKey = "walkmap.status.denied"
        case .notDetermined:
            statusKey = "walkmap.status.requesting"
        @unknown default:
            break
        }
    }

    fileprivate func ingest(_ samples: [(lat: Double, lon: Double, time: Date)]) {
        guard isTracking, !usingDemoRoute else { return }
        var changed = false
        for sample in samples {
            let point = RouteCoordinate(latitude: sample.lat, longitude: sample.lon,
                                        timestamp: sample.time)
            if let last = rawPoints.last,
               WalkingRoutePlanner.distanceMeters(from: last, to: point)
                < WalkingRoutePlanner.minimumPointSpacingMeters {
                continue
            }
            rawPoints.append(point)
            changed = true
        }
        guard changed else { return }
        if rawPoints.count > maximumRawPoints {
            rawPoints.removeFirst(rawPoints.count - maximumRawPoints)
        }
        route = WalkingRoutePlanner.simplify(
            rawPoints, maxPoints: WalkingRoutePlanner.maximumRoutePoints)
        statusKey = "walkmap.status.tracking"
    }
}

// MARK: - CLLocationManagerDelegate

extension WalkingRouteTracker: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        Task { @MainActor [weak self] in
            self?.handleAuthorization(status, accuracy: accuracy)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        let samples: [(lat: Double, lon: Double, time: Date)] = locations.compactMap { location in
            let accuracy = location.horizontalAccuracy
            // 过滤无效或明显漂移的定位点（精度差于 35 m 不画进路线）。
            guard accuracy > 0, accuracy <= 35 else { return nil }
            return (lat: location.coordinate.latitude,
                    lon: location.coordinate.longitude,
                    time: location.timestamp)
        }
        guard !samples.isEmpty else { return }
        Task { @MainActor [weak self] in
            self?.ingest(samples)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 定位失败时保留已有路线；权限被拒绝由 locationManagerDidChangeAuthorization 处理。
    }
}

import CoreLocation
import Foundation

/// 定位路线上的一个采样点。只保留经纬度与时间，不含任何用户身份信息。
struct RouteCoordinate: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var timestamp: Date = Date()

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// 步数里程碑在地图上的落点（每 1000 步一个）。
struct StepMarker: Identifiable, Equatable, Sendable {
    let id: Int
    let steps: Int
    let coordinate: RouteCoordinate
}

/// 由「定位路线 + 步数」算出的角色行走方案。
struct CharacterWalkPlan: Equatable, Sendable {
    /// 角色在地图上的当前位置。
    var coordinate: RouteCoordinate
    /// 当前前进方位角（度，0 = 正北）。
    var headingDegrees: Double
    /// 步数折算出的角色行走距离（米）= 步数 × 步幅。
    var traveledMeters: Double
    /// 整条定位路线的长度（米）。
    var routeLengthMeters: Double
    /// 当前这一圈内的进度（0…1）。
    var progress: Double
    /// 角色是否已经至少走完整条路线一次。
    var completedRoute: Bool
    /// 已经走完的整圈数（未走完时为 0）。
    var lapCount: Int
    /// 距走完当前这一圈还差多少步。
    var remainingSteps: Int
    /// 角色已经走过的路线（用于地图高亮）；绕圈后为整条路线。
    var walkedPath: [RouteCoordinate]
    /// 角色接下来还要走的路线。
    var remainingPath: [RouteCoordinate]
    /// 已到达的步数里程碑。
    var stepMarkers: [StepMarker]
}

/// 纯逻辑：把真实定位路线和步数换算成角色在地图上的行走路线。
///
/// 规则：
/// 1. 角色沿定位路线前进，距离 = 步数 × 步幅（步幅优先用健康数据里的 距离/步数 推算）；
/// 2. 步数不够走完整条路线时，角色停在按步数折算出的位置；
/// 3. 步数超过路线长度后，角色沿同一条路线环形继续走，并记录已走完的圈数；
/// 4. 每 1000 步在地图上打一个里程碑标记。
enum WalkingRoutePlanner {
    /// 成年人平均步幅（米）。健康数据里没有 距离/步数 时使用。
    static let defaultStrideMeters: Double = 0.72
    /// 步数里程碑间隔。
    static let stepMarkerInterval: Int = 1000
    /// 地图上最多展示的里程碑数量，避免路线很短时标记堆叠。
    static let maximumStepMarkers: Int = 20
    /// 相邻定位点的最小间距（米），过滤原地抖动的 GPS 漂移。
    static let minimumPointSpacingMeters: Double = 3.0
    /// Douglas–Peucker 抽稀容差（米）。
    static let simplifyToleranceMeters: Double = 5.0
    /// 简化后最多保留的路线点数。
    static let maximumRoutePoints: Int = 400

    private static let earthRadiusMeters: Double = 6_371_000

    // MARK: - 距离与方位

    static func distanceMeters(from a: RouteCoordinate, to b: RouteCoordinate) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadiusMeters * asin(min(1, sqrt(h)))
    }

    static func bearingDegrees(from a: RouteCoordinate, to b: RouteCoordinate) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let degrees = atan2(y, x) * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }

    static func polylineLength(_ route: [RouteCoordinate]) -> Double {
        guard route.count >= 2 else { return 0 }
        var total = 0.0
        for index in 1..<route.count {
            total += distanceMeters(from: route[index - 1], to: route[index])
        }
        return total
    }

    /// 由当日步数与步行距离推算步幅；数据不足时回退到平均步幅。
    static func strideMeters(steps: Int, distanceMeters: Double) -> Double {
        guard steps >= 100, distanceMeters > 0 else { return defaultStrideMeters }
        let derived = distanceMeters / Double(steps)
        return min(max(derived, 0.45), 0.95)
    }

    // MARK: - 路线清洗与抽稀

    /// 过滤掉间距过近的漂移点，并保证首尾保留。
    static func cleaned(_ points: [RouteCoordinate],
                        minimumSpacing: Double = minimumPointSpacingMeters) -> [RouteCoordinate] {
        guard points.count > 1 else { return points }
        var result: [RouteCoordinate] = []
        for point in points {
            if let last = result.last,
               distanceMeters(from: last, to: point) < minimumSpacing {
                continue
            }
            result.append(point)
        }
        if result.isEmpty { return [] }
        if let end = points.last,
           let last = result.last,
           distanceMeters(from: last, to: end) > 0.05 {
            result.append(end)
        }
        return result
    }

    /// Douglas–Peucker 抽稀，降低地图折线点数与渲染开销。
    static func simplify(_ points: [RouteCoordinate],
                         tolerance: Double = simplifyToleranceMeters,
                         maxPoints: Int = maximumRoutePoints) -> [RouteCoordinate] {
        guard points.count > 2, tolerance > 0 else { return points }
        let origin = points[0]
        let planar = points.map { projected($0, origin: origin) }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack: [(Int, Int)] = [(0, points.count - 1)]
        while let pair = stack.popLast() {
            let (start, end) = pair
            guard end > start + 1 else { continue }
            let ax = planar[start].x
            let ay = planar[start].y
            let bx = planar[end].x
            let by = planar[end].y
            let dx = bx - ax
            let dy = by - ay
            let lengthSquared = dx * dx + dy * dy
            var maxDistance = -1.0
            var maxIndex = start
            for index in (start + 1)..<end {
                let px = planar[index].x - ax
                let py = planar[index].y - ay
                let t = lengthSquared > 1e-9
                    ? max(0, min(1, (px * dx + py * dy) / lengthSquared))
                    : 0
                let cx = px - t * dx
                let cy = py - t * dy
                let distance = (cx * cx + cy * cy).squareRoot()
                if distance > maxDistance {
                    maxDistance = distance
                    maxIndex = index
                }
            }
            if maxDistance > tolerance {
                keep[maxIndex] = true
                stack.append((start, maxIndex))
                stack.append((maxIndex, end))
            }
        }
        var result = points.enumerated()
            .filter { keep[$0.offset] }
            .map { $0.element }
        if result.count > maxPoints, maxPoints >= 2 {
            // 等距抽稀，保留首尾。
            let source = result
            let step = Double(source.count - 1) / Double(maxPoints - 1)
            result = (0..<maxPoints).map { index in
                source[Int((Double(index) * step).rounded())]
            }
        }
        return result
    }

    private static func projected(_ point: RouteCoordinate,
                                  origin: RouteCoordinate) -> (x: Double, y: Double) {
        let latRadians = origin.latitude * .pi / 180
        let x = (point.longitude - origin.longitude) * .pi / 180
            * earthRadiusMeters * cos(latRadians)
        let y = (point.latitude - origin.latitude) * .pi / 180 * earthRadiusMeters
        return (x, y)
    }

    // MARK: - 沿路线取点

    /// 取沿路线距离 `distance` 米处的坐标、方位角与所在路段下标。
    static func point(at distance: Double, along route: [RouteCoordinate])
        -> (coordinate: RouteCoordinate, headingDegrees: Double, index: Int)? {
        guard route.count >= 2 else { return nil }
        let total = polylineLength(route)
        guard total > 0 else { return nil }
        let target = min(max(distance, 0), total)
        var accumulated = 0.0
        for index in 0..<(route.count - 1) {
            let a = route[index]
            let b = route[index + 1]
            let segment = distanceMeters(from: a, to: b)
            guard segment > 1e-6 else { continue }
            if accumulated + segment >= target - 1e-9 {
                let t = min(max((target - accumulated) / segment, 0), 1)
                let coordinate = RouteCoordinate(
                    latitude: a.latitude + (b.latitude - a.latitude) * t,
                    longitude: a.longitude + (b.longitude - a.longitude) * t,
                    timestamp: b.timestamp
                )
                return (coordinate, bearingDegrees(from: a, to: b), index)
            }
            accumulated += segment
        }
        let lastIndex = route.count - 2
        return (route[route.count - 1],
                bearingDegrees(from: route[lastIndex], to: route[lastIndex + 1]),
                lastIndex)
    }

    /// 截取路线上 `from`…`to` 米的子折线（含两端插值点）。
    static func subpath(_ route: [RouteCoordinate], from: Double, to: Double) -> [RouteCoordinate] {
        guard route.count >= 2 else { return route }
        let total = polylineLength(route)
        guard total > 0 else { return route }
        let low = min(max(from, 0), total)
        let high = min(max(to, 0), total)
        guard high > low + 1e-6 else {
            if let single = point(at: low, along: route) { return [single.coordinate] }
            return []
        }
        var result: [RouteCoordinate] = []
        if let start = point(at: low, along: route) {
            result.append(start.coordinate)
        }
        var accumulated = 0.0
        for index in 0..<(route.count - 1) {
            let segment = distanceMeters(from: route[index], to: route[index + 1])
            let segmentEnd = accumulated + segment
            if segmentEnd > low + 1e-6, segmentEnd < high - 1e-6 {
                result.append(route[index + 1])
            }
            accumulated = segmentEnd
        }
        if let end = point(at: high, along: route) {
            if let last = result.last, distanceMeters(from: last, to: end.coordinate) < 0.01 {
                // 终点与最后一个顶点重合，不重复追加。
            } else {
                result.append(end.coordinate)
            }
        }
        return result
    }

    // MARK: - 行走方案

    /// 根据定位路线与步数决定角色在地图上的行走路线；路线不足两点或长度过短时返回 nil。
    static func plan(route: [RouteCoordinate],
                     steps: Int,
                     strideMeters: Double = defaultStrideMeters) -> CharacterWalkPlan? {
        guard route.count >= 2 else { return nil }
        let length = polylineLength(route)
        guard length >= 1 else { return nil }
        let stride = strideMeters > 0 ? strideMeters : defaultStrideMeters
        let stepCount = max(steps, 0)
        let traveled = Double(stepCount) * stride
        let completed = traveled >= length - 1e-6
        let lapCount = Int(floor(traveled / length))
        let effective = traveled.truncatingRemainder(dividingBy: length)
        let positionDistance = min(max(effective, 0), length)
        guard let position = point(at: positionDistance, along: route) else { return nil }

        let progress = min(max(positionDistance / length, 0), 1)
        let walkedPath: [RouteCoordinate]
        let remainingPath: [RouteCoordinate]
        if traveled >= length {
            walkedPath = route
            remainingPath = subpath(route, from: positionDistance, to: length)
        } else {
            walkedPath = subpath(route, from: 0, to: positionDistance)
            remainingPath = subpath(route, from: positionDistance, to: length)
        }
        let remainingDistance = max(length - positionDistance, 0)
        let remainingSteps = Int(ceil(remainingDistance / stride))

        var markers: [StepMarker] = []
        let maxThreshold = min(stepCount, stepMarkerInterval * maximumStepMarkers)
        var threshold = stepMarkerInterval
        while threshold <= maxThreshold {
            let markerDistance = Double(threshold) * stride
            let markerEffective = markerDistance.truncatingRemainder(dividingBy: length)
            if let marker = point(at: markerEffective, along: route) {
                markers.append(StepMarker(id: threshold, steps: threshold,
                                          coordinate: marker.coordinate))
            }
            threshold += stepMarkerInterval
        }

        return CharacterWalkPlan(
            coordinate: position.coordinate,
            headingDegrees: position.headingDegrees,
            traveledMeters: traveled,
            routeLengthMeters: length,
            progress: progress,
            completedRoute: completed,
            lapCount: lapCount,
            remainingSteps: remainingSteps,
            walkedPath: walkedPath,
            remainingPath: remainingPath,
            stepMarkers: markers
        )
    }

    // MARK: - 演示 / 自检用路线

    /// 截图测试与自检使用的确定性环形路线（北京朝阳公园附近，约 987 米）。
    /// 1200 步 × 0.72 m = 864 m，约走完 88%，并在地图上留下 1000 步里程碑。
    static let demoSteps: Int = 1200

    static func demoRoute() -> [RouteCoordinate] {
        let centerLat = 39.9435
        let centerLon = 116.4783
        let latHalf = 0.0009
        let lonHalf = 0.00205
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        let raw: [(Double, Double)] = [
            (centerLat + latHalf, centerLon - lonHalf),
            (centerLat + latHalf, centerLon - lonHalf * 0.3),
            (centerLat + latHalf, centerLon + lonHalf * 0.4),
            (centerLat + latHalf * 0.6, centerLon + lonHalf),
            (centerLat - latHalf * 0.4, centerLon + lonHalf),
            (centerLat - latHalf, centerLon + lonHalf * 0.5),
            (centerLat - latHalf, centerLon - lonHalf * 0.4),
            (centerLat - latHalf * 0.5, centerLon - lonHalf),
            (centerLat + latHalf * 0.5, centerLon - lonHalf),
            (centerLat + latHalf, centerLon - lonHalf),
        ]
        return raw.enumerated().map { index, pair in
            RouteCoordinate(latitude: pair.0, longitude: pair.1,
                            timestamp: base.addingTimeInterval(Double(index) * 30))
        }
    }
}

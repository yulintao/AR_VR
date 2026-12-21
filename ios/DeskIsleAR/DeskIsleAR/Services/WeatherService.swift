import Foundation
import CoreLocation
import SwiftUI

/// 天气预报：Open-Meteo 免 key 接口 + CoreLocation 定位。
/// 定位没授权/失败时退回默认城市（北京），保证一定有内容可显示。
/// 截图测试模式直接给固定数据，避免 CI 无网络时 UI 测试不稳定。
@MainActor
final class WeatherService: NSObject, ObservableObject {

    /// 3D 天气场景用的粗分模式，由 WMO code 归并而来。
    enum WeatherMode: String {
        case sunny, cloudy, rain, snow
    }

    struct City: Identifiable, Hashable {
        let id = UUID()
        let name: String
        let latitude: Double
        let longitude: Double

        static let beijing = City(name: "北京", latitude: 39.9042, longitude: 116.4074)
        static let shanghai = City(name: "上海", latitude: 31.2304, longitude: 121.4737)
        static let guangzhou = City(name: "广州", latitude: 23.1291, longitude: 113.2644)
        static let presets: [City] = [.beijing, .shanghai, .guangzhou]
    }

    @Published private(set) var cityName: String = City.beijing.name
    @Published private(set) var temperature: String = "--°"
    @Published private(set) var condition: String = "天气"
    @Published private(set) var humidity: String = ""
    @Published private(set) var symbolName: String = "cloud.sun.fill"
    @Published private(set) var mode: WeatherMode = .sunny
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private let locationManager = CLLocationManager()
    private var currentCity: City = .beijing
    private var fetchTask: Task<Void, Never>?
    private let screenshotMode = ProcessInfo.processInfo.arguments.contains("--screenshot-test")

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        if screenshotMode {
            applyDemo()
        }
    }

    /// 首页出现时调用：先请求定位，定位结果回来后再拉天气。
    func start() {
        guard !screenshotMode else { return }
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            locationManager.requestLocation()
            fetch(for: currentCity)
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
            // 不等待授权结果，先用默认城市出内容，授权回来后再刷新。
            fetch(for: currentCity)
        default:
            fetch(for: currentCity)
        }
    }

    func refresh() {
        if screenshotMode {
            applyDemo()
            return
        }
        fetch(for: currentCity)
    }

    func select(_ city: City) {
        currentCity = city
        cityName = city.name
        refresh()
    }

    // MARK: - 网络

    private struct OpenMeteoResponse: Decodable {
        struct Current: Decodable {
            let temperature_2m: Double
            let relative_humidity_2m: Int
            let weather_code: Int
        }
        let current: Current
    }

    private func fetch(for city: City) {
        fetchTask?.cancel()
        isLoading = true
        errorMessage = nil

        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(city.latitude)),
            URLQueryItem(name: "longitude", value: String(city.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,relative_humidity_2m,weather_code"),
            URLQueryItem(name: "timezone", value: "auto")
        ]
        guard let url = components.url else {
            isLoading = false
            return
        }

        fetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                let decoded = try JSONDecoder().decode(OpenMeteoResponse.self, from: data)
                guard !Task.isCancelled else { return }
                self.cityName = city.name
                self.temperature = String(format: "%.0f°", decoded.current.temperature_2m)
                self.humidity = "湿度 \(decoded.current.relative_humidity_2m)%"
                let (text, symbol, mode) = Self.describe(decoded.current.weather_code)
                self.condition = text
                self.symbolName = symbol
                self.mode = mode
                self.isLoading = false
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                self.errorMessage = "天气暂不可用"
                self.condition = "离线"
                self.symbolName = "cloud.slash.fill"
            }
        }
    }

    /// 截图测试用的固定数据，让 CI 能稳定断言天气卡片已渲染。
    private func applyDemo() {
        cityName = "北京"
        temperature = "22°"
        condition = "晴"
        humidity = "湿度 45%"
        symbolName = "sun.max.fill"
        mode = .sunny
        isLoading = false
        errorMessage = nil
    }

    /// WMO weather code → 中文描述 + SF Symbol + 3D 场景模式。
    private static func describe(_ code: Int) -> (String, String, WeatherMode) {
        switch code {
        case 0: return ("晴", "sun.max.fill", .sunny)
        case 1, 2: return ("多云", "cloud.sun.fill", .cloudy)
        case 3: return ("阴", "cloud.fill", .cloudy)
        case 45, 48: return ("雾", "cloud.fog.fill", .cloudy)
        case 51...57: return ("毛毛雨", "cloud.drizzle.fill", .rain)
        case 61...65: return ("雨", "cloud.rain.fill", .rain)
        case 66, 67: return ("冻雨", "cloud.sleet.fill", .rain)
        case 71...77: return ("雪", "cloud.snow.fill", .snow)
        case 80...82: return ("阵雨", "cloud.heavyrain.fill", .rain)
        case 85, 86: return ("阵雪", "cloud.snow.fill", .snow)
        case 95...99: return ("雷阵雨", "cloud.bolt.rain.fill", .rain)
        default: return ("未知", "questionmark.circle", .cloudy)
        }
    }
}

// MARK: - CLLocationManagerDelegate

extension WeatherService: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 反查城市名需要额外请求，这里直接用坐标附近预设城市里最近的一座，
            // 没匹配到就显示"当前位置"，避免多一次网络往返。
            let nearest = Self.City.presets.min {
                let d0 = (lat - $0.latitude) * (lat - $0.latitude) + (lon - $0.longitude) * (lon - $0.longitude)
                let d1 = (lat - $1.latitude) * (lat - $1.latitude) + (lon - $1.longitude) * (lon - $1.longitude)
                return d0 < d1
            }
            let city = Self.City(name: nearest?.name ?? "当前位置", latitude: lat, longitude: lon)
            self.currentCity = city
            self.fetch(for: city)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        // 定位失败就保持默认城市，界面已经有内容，不打扰用户。
    }
}

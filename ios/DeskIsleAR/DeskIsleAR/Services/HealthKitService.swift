import Foundation
import HealthKit

/// Apple Health 当日快照。只保留驱动角色表现所需的最小聚合值，
/// 不保存原始样本、不写回 HealthKit、不进 iCloud、不参与任何网络请求或诊断日志。
struct HealthSnapshot: Equatable, Sendable {
    var hasData: Bool = false
    var steps: Int = 0
    var distanceMeters: Double = 0
    var flightsClimbed: Int = 0
    var activeEnergyKcal: Double = 0
    var workoutMinutes: Int = 0
    var heartRateBPM: Double?
    var restingHeartRateBPM: Double?
    var hrvSDNN: Double?
    var sleepHours: Double?
    var standHours: Int = 0
    var mindfulMinutes: Int = 0
    var updatedAt: Date = Date()
}

/// 只读 Apple Health 数据层。
///
/// 合规边界（App Store 5.1.3）：仅用于本机角色陪伴与久坐/休息提醒，用途在主菜单与权限文案中明示；
/// 只申请核心 5 类读取权限，扩展类型按需读取（未授权时 HealthKit 返回空，静默降级）；
/// 绝不写回 HealthKit，绝不把健康数值传给截图聊天、照片生成、天气服务或日志。
@MainActor
final class HealthKitService: ObservableObject {
    static let shared = HealthKitService()

    @Published private(set) var snapshot = HealthSnapshot()
    /// 仅记录本 App 是否发起过授权请求；HealthKit 不向 App 透露读权限是否被拒绝。
    @Published private(set) var didRequestAuthorization = false

    private let store = HKHealthStore()

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// 核心读取类型：步数、活动能量、睡眠、站立小时、心率。
    var coreReadTypes: Set<HKObjectType> {
        [
            HKQuantityType(.stepCount),
            HKQuantityType(.activeEnergyBurned),
            HKCategoryType(.sleepAnalysis),
            HKCategoryType(.appleStandHour),
            HKQuantityType(.heartRate),
        ]
    }

    /// 扩展类型：只有用户主动开启「完整健康同步」时才请求，默认不申请，避免权限过宽。
    var extendedReadTypes: Set<HKObjectType> {
        [
            HKQuantityType(.distanceWalkingRunning),
            HKQuantityType(.flightsClimbed),
            HKQuantityType(.restingHeartRate),
            HKQuantityType(.heartRateVariabilitySDNN),
            HKCategoryType(.mindfulSession),
            HKObjectType.workoutType(),
        ]
    }

    func requestAuthorization(includeExtended: Bool = false) async -> Bool {
        guard Self.isAvailable else { return false }
        var read = coreReadTypes
        if includeExtended { read.formUnion(extendedReadTypes) }
        do {
            try await store.requestAuthorization(toShare: [], read: read)
            didRequestAuthorization = true
            return true
        } catch {
            // 权限文案缺失或设备受限时会抛错；一律按无健康数据降级，不记录原始信息。
            return false
        }
    }

    /// 刷新当日与近 7 天聚合值。单次查询失败不会中断其余指标。
    @discardableResult
    func refresh(now: Date = Date()) async -> HealthSnapshot {
        guard Self.isAvailable, didRequestAuthorization else {
            snapshot = HealthSnapshot()
            return snapshot
        }
        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: now)
        let weekStart = calendar.date(byAdding: .day, value: -7, to: dayStart) ?? dayStart
        // 睡眠可跨夜，向前多取 18 小时覆盖昨夜入睡片段。
        let sleepStart = calendar.date(byAdding: .hour, value: -18, to: dayStart) ?? weekStart

        async let steps = sumQuantity(.stepCount, unit: .count(), start: dayStart, end: now)
        async let distance = sumQuantity(.distanceWalkingRunning, unit: .meter(), start: dayStart, end: now)
        async let flights = sumQuantity(.flightsClimbed, unit: .count(), start: dayStart, end: now)
        async let energy = sumQuantity(.activeEnergyBurned, unit: .kilocalorie(), start: dayStart, end: now)
        async let latestHR = latestQuantity(.heartRate,
                                            unit: HKUnit.count().unitDivided(by: .minute()),
                                            start: weekStart, end: now)
        async let restingHR = averageQuantity(.restingHeartRate,
                                              unit: HKUnit.count().unitDivided(by: .minute()),
                                              start: weekStart, end: now)
        async let hrv = averageQuantity(.heartRateVariabilitySDNN,
                                        unit: HKUnit.secondUnit(with: .milli),
                                        start: weekStart, end: now)
        async let sleep = sleepHours(start: sleepStart, end: now)
        async let stand = standHours(start: dayStart, end: now)
        async let mindful = mindfulMinutes(start: dayStart, end: now)
        async let workout = workoutMinutes(start: dayStart, end: now)

        let s = await steps
        let d = await distance
        let f = await flights
        let e = await energy
        let hr = await latestHR
        let rhr = await restingHR
        let v = await hrv
        let sl = await sleep
        let st = await stand
        let mf = await mindful
        let wk = await workout

        var next = HealthSnapshot()
        next.steps = Int((s ?? 0).rounded())
        next.distanceMeters = d ?? 0
        next.flightsClimbed = Int((f ?? 0).rounded())
        next.activeEnergyKcal = e ?? 0
        next.heartRateBPM = hr
        next.restingHeartRateBPM = rhr
        next.hrvSDNN = v
        next.sleepHours = sl
        next.standHours = st
        next.mindfulMinutes = mf
        next.workoutMinutes = wk
        next.updatedAt = now
        // nil 与 0 不同：所有指标都是 nil 时视为「无授权/无数据」，不误判为「久坐不动」。
        next.hasData = s != nil || e != nil || sl != nil || st > 0 || hr != nil || mf > 0
        snapshot = next
        return next
    }

    private func dayPredicate(start: Date, end: Date) -> NSPredicate {
        HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
    }

    private func sumQuantity(_ id: HKQuantityTypeIdentifier, unit: HKUnit,
                             start: Date, end: Date) async -> Double? {
        let type = HKQuantityType(id)
        let predicate = HKSamplePredicate.quantitySample(
            type: type, predicate: dayPredicate(start: start, end: end))
        let query = HKStatisticsQueryDescriptor(predicate: predicate, options: .cumulativeSum)
        return try? await query.result(for: store)?.sumQuantity()?.doubleValue(for: unit)
    }

    private func averageQuantity(_ id: HKQuantityTypeIdentifier, unit: HKUnit,
                                 start: Date, end: Date) async -> Double? {
        let type = HKQuantityType(id)
        let predicate = HKSamplePredicate.quantitySample(
            type: type, predicate: dayPredicate(start: start, end: end))
        let query = HKStatisticsQueryDescriptor(predicate: predicate, options: .discreteAverage)
        return try? await query.result(for: store)?.averageQuantity()?.doubleValue(for: unit)
    }

    private func latestQuantity(_ id: HKQuantityTypeIdentifier, unit: HKUnit,
                                start: Date, end: Date) async -> Double? {
        let type = HKQuantityType(id)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: dayPredicate(start: start, end: end))],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 1
        )
        let samples = try? await descriptor.result(for: store)
        return samples?.first?.quantity.doubleValue(for: unit)
    }

    private func sleepHours(start: Date, end: Date) async -> Double? {
        let type = HKCategoryType(.sleepAnalysis)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: type, predicate: dayPredicate(start: start, end: end))],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)],
            limit: nil
        )
        guard let samples = try? await descriptor.result(for: store), !samples.isEmpty else { return nil }
        var seconds: TimeInterval = 0
        for sample in samples {
            // allAsleepValues 覆盖 asleepUnspecified / core / deep / REM，排除 inBed 与 awake。
            let stage = HKCategoryValueSleepAnalysis(rawValue: sample.value)
            if let stage, HKCategoryValueSleepAnalysis.allAsleepValues.contains(stage) {
                seconds += sample.endDate.timeIntervalSince(sample.startDate)
            }
        }
        return seconds > 0 ? seconds / 3600 : nil
    }

    private func standHours(start: Date, end: Date) async -> Int {
        let type = HKCategoryType(.appleStandHour)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: type, predicate: dayPredicate(start: start, end: end))],
            sortDescriptors: [],
            limit: nil
        )
        let samples = try? await descriptor.result(for: store)
        return samples?.filter { HKCategoryValueAppleStandHour(rawValue: $0.value) == .stood }.count ?? 0
    }

    private func mindfulMinutes(start: Date, end: Date) async -> Int {
        let type = HKCategoryType(.mindfulSession)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: type, predicate: dayPredicate(start: start, end: end))],
            sortDescriptors: [],
            limit: nil
        )
        let seconds = (try? await descriptor.result(for: store))?.reduce(TimeInterval(0)) {
            $0 + $1.endDate.timeIntervalSince($1.startDate)
        } ?? 0
        return Int((seconds / 60).rounded())
    }

    private func workoutMinutes(start: Date, end: Date) async -> Int {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(dayPredicate(start: start, end: end))],
            sortDescriptors: [],
            limit: nil
        )
        let minutes = (try? await descriptor.result(for: store))?.reduce(TimeInterval(0)) {
            $0 + $1.duration / 60
        } ?? 0
        return Int(minutes.rounded())
    }
}

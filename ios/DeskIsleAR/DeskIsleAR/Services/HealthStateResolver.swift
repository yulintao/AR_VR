import Foundation

/// 由 Apple Health 聚合值推导出的角色主观状态。
/// 只表达陪伴语气与动作节奏，不做医疗判断或异常告警。
enum HealthMood: String, Equatable, Sendable {
    case unknown
    case rested
    case energetic
    case steady
    case tired
    case needRest
}

/// 健康状态 → 角色表现参数。数值都夹在桌面微缩场景的安全范围内，
/// 不会让角色走出桌面，也不会覆盖 USDZ 骨骼动画的所有权。
struct HealthCharacterState: Equatable, Sendable {
    var mood: HealthMood = .unknown
    var energy: Float = 0.5
    var fatigue: Float = 0.0
    /// 程序化呼吸周期（秒）；骨骼资产下由剪辑主导，仅作兜底与节拍参考。
    var breathPeriod: Float = 4.2
    /// 巡逻一圈的时长（秒）。
    var patrolPeriod: Float = 5.0
    /// 巡逻半径（米），上限仍受桌面安全半径约束。
    var patrolRadius: Float = 0.08
    /// 小岛主光暖度 0（清冷）…1（温暖），随活动能量点亮灯火。
    var lightWarmth: Float = 0.5
    /// HUD / 气泡使用的主观状态文案键，不直接展示原始健康数值。
    var statusKey: String = "health.status.unknown"

    static let neutral = HealthCharacterState()
}

/// 只在「跨越阈值」时触发一次的角色事件，避免每次刷新都重复打扰。
enum HealthEvent: Equatable, Sendable {
    case standReminder
    case restSuggested
    case celebrateWorkout
    case calmSession
    case stepsMilestone(Int)
}

enum HealthStateResolver {

    static func resolve(_ snap: HealthSnapshot, now: Date = Date()) -> HealthCharacterState {
        guard snap.hasData else { return .neutral }

        let stepScore = clamp(Double(snap.steps) / 6000.0)
        let energyScore = clamp(snap.activeEnergyKcal / 400.0)
        let sleepScore = snap.sleepHours.map { clamp($0 / 7.5) } ?? 0.5
        let standScore = clamp(Double(snap.standHours) / 8.0)
        let activity = (stepScore * 0.55 + energyScore * 0.25 + standScore * 0.20)
        let shortSleep = snap.sleepHours.map { $0 < 5.5 } ?? false
        let mediumSleep = snap.sleepHours.map { $0 < 6.5 } ?? false
        // 心率仅用于氛围冷暖：相对静息心率偏高时放慢节奏，不做任何异常判定。
        let hrElevated: Bool = {
            guard let hr = snap.heartRateBPM, let rest = snap.restingHeartRateBPM else { return false }
            return hr > rest + 25
        }()
        let lowHRV = snap.hrvSDNN.map { $0 < 35 } ?? false

        var fatigue = (1.0 - sleepScore) * 0.55 + (1.0 - activity) * 0.25
        if hrElevated { fatigue += 0.12 }
        if lowHRV { fatigue += 0.08 }
        fatigue = clamp(fatigue)

        let mood: HealthMood
        if shortSleep || (fatigue > 0.78 && snap.steps < 1200) {
            mood = .needRest
        } else if mediumSleep || snap.steps < 1500 || fatigue > 0.62 {
            mood = .tired
        } else if snap.steps >= 6000 || snap.activeEnergyKcal >= 350 || snap.workoutMinutes >= 20 {
            mood = .energetic
        } else if (snap.sleepHours ?? 0) >= 7.0 {
            mood = .rested
        } else {
            mood = .steady
        }

        // 活力越高，巡逻更快、步幅稍大、光更暖；疲劳时放慢呼吸与脚步、收小活动半径。
        let patrolPeriod: Float
        let patrolRadius: Float
        let breathPeriod: Float
        let lightWarmth: Float
        switch mood {
        case .needRest:
            patrolPeriod = 28; patrolRadius = 0.050; breathPeriod = 5.4; lightWarmth = 0.20
        case .tired:
            patrolPeriod = 24; patrolRadius = 0.060; breathPeriod = 4.8; lightWarmth = 0.35
        case .energetic:
            patrolPeriod = 12; patrolRadius = 0.082; breathPeriod = 3.4; lightWarmth = 0.88
        case .rested:
            patrolPeriod = 16; patrolRadius = 0.075; breathPeriod = 3.9; lightWarmth = 0.62
        case .steady:
            patrolPeriod = 18; patrolRadius = 0.075; breathPeriod = 4.2; lightWarmth = 0.50
        case .unknown:
            patrolPeriod = 18; patrolRadius = 0.075; breathPeriod = 4.2; lightWarmth = 0.50
        }

        return HealthCharacterState(
            mood: mood,
            energy: Float(clamp(activity)),
            fatigue: Float(fatigue),
            breathPeriod: breathPeriod,
            patrolPeriod: patrolPeriod,
            patrolRadius: patrolRadius,
            lightWarmth: lightWarmth,
            statusKey: "health.status.\(mood.rawValue)"
        )
    }

    /// 根据前后两次快照激发事件；事件本身由 ARStageController 做当日去重。
    static func events(for current: HealthSnapshot, previous: HealthSnapshot?,
                       now: Date = Date()) -> [HealthEvent] {
        guard current.hasData else { return [] }
        var result: [HealthEvent] = []
        let hour = Calendar.current.component(.hour, from: now)
        let prev = previous ?? HealthSnapshot()

        if current.steps > 0, current.standHours == 0, (9...18).contains(hour) {
            result.append(.standReminder)
        }
        if let sleep = current.sleepHours, sleep < 5.5, hour >= 20 {
            result.append(.restSuggested)
        }
        if current.workoutMinutes >= 20, prev.workoutMinutes < 20 {
            result.append(.celebrateWorkout)
        }
        if current.mindfulMinutes >= 10, prev.mindfulMinutes < 10 {
            result.append(.calmSession)
        }
        // 跨过里程碑时只播报最高的一档，避免一次刷新连弹两条气泡。
        if current.steps >= 10000, prev.steps < 10000 {
            result.append(.stepsMilestone(10000))
        } else if current.steps >= 5000, prev.steps < 5000 {
            result.append(.stepsMilestone(5000))
        }
        return result
    }

    private static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}

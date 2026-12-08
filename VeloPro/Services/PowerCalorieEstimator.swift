//
//  PowerCalorieEstimator.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import Foundation

/// 自行车动力学功率模型与热量估算配置参数。
nonisolated struct PowerCalorieConfiguration: Sendable, Equatable {
    /// 人车总质量（kg）。
    var totalMassKg: Double
    /// 滚动阻力系数 Crr（无量纲）。
    var rollingResistanceCoefficient: Double
    /// 有效风阻面积 CdA（m²）。
    var dragAreaCdA: Double
    /// 传动系统与花鼓轴承综合机械效率（默认 0.95，贴合日常真实润滑链条与轴承综合损耗）。
    var drivetrainEfficiency: Double
    /// 功率 3 秒指数移动平均（EMA）时间常数（秒）。
    var powerSmoothingTimeConstant: TimeInterval
    /// 判定 HealthKit 活跃千卡断流并切换回功率积分兜底的超时阈值（秒）。
    var healthKitCalorieTimeoutSeconds: TimeInterval
    /// 海平面标准空气密度（kg/m³）。
    var seaLevelAirDensity: Double
    /// 气压标高（米，用于按海拔衰减估算空气密度）。
    var airDensityScaleHeightMeters: Double
    /// 重力加速度（m/s²）。
    var gravity: Double

    static let `default` = PowerCalorieConfiguration(settings: .default)
    static let defaultDrivetrainEfficiency: Double = 0.95

    init(
        totalMassKg: Double = RideSettings.default.totalMassKg,
        rollingResistanceCoefficient: Double = RideSettings.default.rollingResistanceCoefficient,
        dragAreaCdA: Double = RideSettings.default.dragAreaCdA,
        drivetrainEfficiency: Double = PowerCalorieConfiguration.defaultDrivetrainEfficiency,
        powerSmoothingTimeConstant: TimeInterval = 3.0,
        healthKitCalorieTimeoutSeconds: TimeInterval = 15.0,
        seaLevelAirDensity: Double = 1.225,
        airDensityScaleHeightMeters: Double = 8500.0,
        gravity: Double = 9.80665
    ) {
        self.totalMassKg = max(1.0, totalMassKg)
        self.rollingResistanceCoefficient = max(0.0, rollingResistanceCoefficient)
        self.dragAreaCdA = max(0.0, dragAreaCdA)
        self.drivetrainEfficiency = min(1.0, max(0.5, drivetrainEfficiency))
        self.powerSmoothingTimeConstant = max(0.1, powerSmoothingTimeConstant)
        self.healthKitCalorieTimeoutSeconds = max(1.0, healthKitCalorieTimeoutSeconds)
        self.seaLevelAirDensity = max(0.1, seaLevelAirDensity)
        self.airDensityScaleHeightMeters = max(1000.0, airDensityScaleHeightMeters)
        self.gravity = max(1.0, gravity)
    }

    init(
        settings: RideSettings,
        drivetrainEfficiency: Double = PowerCalorieConfiguration.defaultDrivetrainEfficiency,
        powerSmoothingTimeConstant: TimeInterval = 3.0,
        healthKitCalorieTimeoutSeconds: TimeInterval = 15.0
    ) {
        self.init(
            totalMassKg: settings.totalMassKg,
            rollingResistanceCoefficient: settings.rollingResistanceCoefficient,
            dragAreaCdA: settings.dragAreaCdA,
            drivetrainEfficiency: drivetrainEfficiency,
            powerSmoothingTimeConstant: powerSmoothingTimeConstant,
            healthKitCalorieTimeoutSeconds: healthKitCalorieTimeoutSeconds
        )
    }
}

/// 功率与热量计算器的输出快照。
nonisolated struct PowerCalorieSnapshot: Sendable, Equatable {
    /// 未平滑的瞬时动力学估算功率（W，已钳位非负）。
    let rawPower: Double
    /// 经过 3 秒 EMA 平滑后的当前展示功率（W）。
    let currentPower: Double
    /// 全程骑行时间加权平均功率（W）。
    let averagePower: Double
    /// 全程最大平滑功率（W）。
    let maxPower: Double
    /// 纯机械功积分估算千卡（kcal）。
    let powerEstimatedCalories: Double
    /// 最近一次 HealthKit 上报的有效活跃千卡（kcal）。
    let healthKitCalories: Double?
    /// 最终融合后单调非递减的活跃千卡（kcal）。
    let activeCalories: Double
    /// 当前是否优先采用 HealthKit 活跃千卡。
    let isUsingHealthKitCalories: Bool
}

/// 功率与热量累计统计断点快照（用于崩溃热恢复）。
nonisolated struct PowerCheckpointStats: Codable, Sendable, Equatable {
    let maxPower: Double
    let totalMechanicalWorkJoules: Double
    let activePowerDuration: TimeInterval
    let powerEstimatedCalories: Double
    let latestHealthKitCalories: Double?
    let activeCalories: Double
    let hasActivePowerData: Bool
    let ridingElapsedClock: TimeInterval
    let lastHealthKitUpdateClock: TimeInterval?
    let activeCaloriesAtLastHealthKitUpdate: Double
    let powerCaloriesAtLastHealthKitUpdate: Double

    static let empty = PowerCheckpointStats(
        maxPower: 0,
        totalMechanicalWorkJoules: 0,
        activePowerDuration: 0,
        powerEstimatedCalories: 0,
        latestHealthKitCalories: nil,
        activeCalories: 0,
        hasActivePowerData: false,
        ridingElapsedClock: 0,
        lastHealthKitUpdateClock: nil,
        activeCaloriesAtLastHealthKitUpdate: 0,
        powerCaloriesAtLastHealthKitUpdate: 0
    )

    var averagePower: Double? {
        guard hasActivePowerData else { return nil }
        return activePowerDuration > 0 ? (totalMechanicalWorkJoules / activePowerDuration) : 0
    }
}

/// 3 秒持续峰值功率跟踪器。
/// 维护最近 `windowDuration`（默认 3 秒）滑动窗口内的平均功率，屏蔽单秒瞬时功率毛刺。
nonisolated struct PeakPowerTracker: Sendable, Equatable {
    private struct PowerSample: Sendable, Equatable {
        let elapsedTime: TimeInterval
        let power: Double
    }

    static let maxReasonablePowerWatts: Double = PhysiologyBounds.maxValidPowerWatts

    let windowDuration: TimeInterval
    private(set) var peakPower: Double = 0
    private var samples: [PowerSample] = []

    init(windowDuration: TimeInterval = 3.0) {
        self.windowDuration = max(1.0, windowDuration)
    }

    mutating func reset() {
        peakPower = 0
        samples.removeAll()
    }

    /// 暂停或遇到静止/断流间隙时清空活跃窗口，保留历史已达成的最高持续峰值。
    mutating func clearWindow() {
        samples.removeAll()
    }

    /// 从断点恢复历史持续峰值功率。
    mutating func restore(peakPower: Double) {
        self.peakPower = peakPower.isFinite ? max(0, peakPower) : 0
        samples.removeAll()
    }

    /// 记录一条功率样本（按单调递增相对时钟秒数），当窗口覆盖满持续时长时更新持续峰值功率。
    @discardableResult
    mutating func record(power: Double, at elapsedTime: TimeInterval) -> Double {
        guard power.isFinite, power >= 0, elapsedTime.isFinite else { return peakPower }
        if let last = samples.last {
            if elapsedTime < last.elapsedTime {
                return peakPower
            }
            // 同时间戳覆盖最新样本，避免重复计权
            if abs(elapsedTime - last.elapsedTime) <= 1e-9 {
                samples[samples.count - 1] = PowerSample(elapsedTime: elapsedTime, power: power)
            } else {
                samples.append(PowerSample(elapsedTime: elapsedTime, power: power))
            }
        } else {
            samples.append(PowerSample(elapsedTime: elapsedTime, power: power))
        }

        // 1 Hz 下 [t=1, 2, 3] 代表连续 3 秒（时间跨度 2.0s < 3.0s）；当新点跨度 >= windowDuration 时滑出旧点
        while let first = samples.first,
              (elapsedTime - first.elapsedTime) >= windowDuration - 1e-9 {
            samples.removeFirst()
        }

        let minimumSpan = max(0, windowDuration - 1.0)
        if let first = samples.first,
           samples.count >= 2,
           (elapsedTime - first.elapsedTime) >= minimumSpan - 1e-9 {
            let sum = samples.reduce(0.0) { $0 + $1.power }
            let windowAverage = sum / Double(samples.count)
            peakPower = max(peakPower, windowAverage)
        }

        return peakPower
    }

    /// 对离线/稀疏轨迹功率序列执行抗毛刺清洗：
    /// 1. 钳位/插值剔除 `> 1500 W` 或非有限值异常点；
    /// 2. 在连续非暂停段内执行 3 点中值滤波，滤除孤立单点尖峰（如 `150 -> 600 -> 150`），同时无损保留 >= 2 点真实冲刺与爬坡平台；
    /// 3. 对首尾孤立极端尖峰执行邻居钳位保护。
    static func despikePowerSeries(
        _ powers: [Double],
        timestamps: [Date],
        gapThresholdSeconds: TimeInterval = PhysiologyBounds.offlineSeriesDespikeGapSeconds
    ) -> [Double] {
        guard !powers.isEmpty else { return [] }
        let safeGap = max(1.0, gapThresholdSeconds)

        // Step 1: 清洗非有限值与 > 1500W 极端爆表点
        let finiteSanitized = sanitizeExtremeOutliers(powers)
        guard finiteSanitized.count >= 3, finiteSanitized.count == timestamps.count else {
            return finiteSanitized
        }

        // Step 2: 连续非暂停段内执行 3 点中值去孤立单点毛刺
        var result = finiteSanitized
        for idx in 1..<(finiteSanitized.count - 1) {
            let leftDt = timestamps[idx].timeIntervalSince(timestamps[idx - 1])
            let rightDt = timestamps[idx + 1].timeIntervalSince(timestamps[idx])
            if leftDt.isFinite, leftDt > 0, leftDt <= safeGap,
               rightDt.isFinite, rightDt > 0, rightDt <= safeGap {
                result[idx] = medianOfThree(
                    finiteSanitized[idx - 1],
                    finiteSanitized[idx],
                    finiteSanitized[idx + 1]
                )
            }
        }

        // Step 3: 首尾孤立极端单点毛刺保护
        let dt01 = timestamps[1].timeIntervalSince(timestamps[0])
        let dt12 = timestamps[2].timeIntervalSince(timestamps[1])
        if dt01.isFinite, dt01 > 0, dt01 <= safeGap,
           dt12.isFinite, dt12 > 0, dt12 <= safeGap {
            let neighborCeiling = max(result[1], result[2])
            if result[0] > neighborCeiling * 1.8 + 150.0 {
                result[0] = result[1]
            }
        }

        let lastIdx = result.count - 1
        let dtLast = timestamps[lastIdx].timeIntervalSince(timestamps[lastIdx - 1])
        let dtPrev = timestamps[lastIdx - 1].timeIntervalSince(timestamps[lastIdx - 2])
        if dtLast.isFinite, dtLast > 0, dtLast <= safeGap,
           dtPrev.isFinite, dtPrev > 0, dtPrev <= safeGap {
            let neighborCeiling = max(result[lastIdx - 1], result[lastIdx - 2])
            if result[lastIdx] > neighborCeiling * 1.8 + 150.0 {
                result[lastIdx] = result[lastIdx - 1]
            }
        }

        return result
    }

    /// 基于 3 秒滑动窗口计算功率序列的持续峰值功率（W）：
    /// - 遇到暂停间隙（`dt > gapThresholdSeconds`）自动断开窗口；
    /// - 兼容 1 Hz 密集轨迹与 2~10 秒稀疏导入轨迹（连续段内按 1 秒线性插值喂入窗口）。
    static func computeSustainedPeak(
        powers: [Double],
        timestamps: [Date],
        gapThresholdSeconds: TimeInterval = PhysiologyBounds.offlineSeriesDespikeGapSeconds,
        windowDuration: TimeInterval = 3.0
    ) -> Double {
        guard !powers.isEmpty, powers.count == timestamps.count else { return 0 }
        let safeGap = max(windowDuration, gapThresholdSeconds)

        var tracker = PeakPowerTracker(windowDuration: windowDuration)
        var maxPointPower: Double = 0
        var originTimestamp: Date?
        var previousIndex: Int?

        for idx in powers.indices {
            let power = powers[idx]
            guard power.isFinite, power >= 0 else { continue }
            let timestamp = timestamps[idx]
            maxPointPower = max(maxPointPower, power)

            if originTimestamp == nil {
                originTimestamp = timestamp
            }
            guard let origin = originTimestamp else { continue }

            if let prevIdx = previousIndex {
                let prevTime = timestamps[prevIdx]
                let prevPower = powers[prevIdx]
                let dt = timestamp.timeIntervalSince(prevTime)
                if !dt.isFinite || dt < 0 {
                    continue
                }
                if dt > safeGap {
                    tracker.clearWindow()
                } else if dt > 1.5 {
                    let steps = max(1, Int(dt.rounded()))
                    if steps > 1 {
                        for step in 1..<steps {
                            let fraction = Double(step) / Double(steps)
                            let interpElapsed = prevTime.timeIntervalSince(origin) + dt * fraction
                            let interpPower = prevPower + (power - prevPower) * fraction
                            tracker.record(power: max(0, interpPower), at: interpElapsed)
                        }
                    }
                }
            }

            tracker.record(power: power, at: timestamp.timeIntervalSince(origin))
            previousIndex = idx
        }

        return tracker.peakPower > 0 ? tracker.peakPower : maxPointPower
    }

    /// 强制保证功率统计数学不变量：`0 <= averagePower <= normalizedPower <= maxPower`。
    static func enforceInvariants(
        averagePower: Double?,
        normalizedPower: Double?,
        maxPower: Double?
    ) -> (averagePower: Double?, normalizedPower: Double?, maxPower: Double?) {
        guard let avg = averagePower, avg.isFinite, avg >= 0 else {
            let safeMax = (maxPower?.isFinite == true) ? max(0, maxPower!) : nil
            let safeNP: Double?
            if let np = normalizedPower, np.isFinite, np >= 0 {
                safeNP = safeMax.map { min(np, $0) } ?? np
            } else {
                safeNP = nil
            }
            return (nil, safeNP, safeMax)
        }

        let safeAvg = max(0, avg)
        let rawMax = (maxPower?.isFinite == true) ? max(0, maxPower!) : safeAvg
        let safeMax = max(rawMax, safeAvg)
        let safeNP: Double?
        if let np = normalizedPower, np.isFinite, np >= 0 {
            safeNP = min(max(np, safeAvg), safeMax)
        } else {
            safeNP = nil
        }
        return (safeAvg, safeNP, safeMax)
    }

    private static func sanitizeExtremeOutliers(_ powers: [Double]) -> [Double] {
        let hasOutlier = powers.contains { !$0.isFinite || $0 > maxReasonablePowerWatts || $0 < 0 }
        guard hasOutlier else { return powers }

        let candidates: [Double?] = powers.map { power in
            guard power.isFinite, power >= 0, power <= maxReasonablePowerWatts else { return nil }
            return power
        }
        let validIndices = candidates.indices.filter { candidates[$0] != nil }
        guard let firstValid = validIndices.first, let lastValid = validIndices.last else {
            return powers.map { power in
                guard power.isFinite else { return 0 }
                return min(maxReasonablePowerWatts, max(0, power))
            }
        }

        var result = Array(repeating: 0.0, count: powers.count)
        var cursor = 0
        for index in powers.indices {
            if let valid = candidates[index] {
                result[index] = valid
                while cursor + 1 < validIndices.count && validIndices[cursor + 1] <= index {
                    cursor += 1
                }
            } else if index <= firstValid {
                result[index] = candidates[firstValid] ?? 0
            } else if index >= lastValid {
                result[index] = candidates[lastValid] ?? 0
            } else {
                while cursor + 1 < validIndices.count && validIndices[cursor + 1] < index {
                    cursor += 1
                }
                let leftIdx = validIndices[cursor]
                let rightIdx = validIndices[min(cursor + 1, validIndices.count - 1)]
                let leftVal = candidates[leftIdx] ?? 0
                let rightVal = candidates[rightIdx] ?? 0
                let span = Double(max(1, rightIdx - leftIdx))
                let fraction = Double(index - leftIdx) / span
                result[index] = min(maxReasonablePowerWatts, max(0, leftVal + (rightVal - leftVal) * fraction))
            }
        }
        return result
    }

    private static func medianOfThree(_ a: Double, _ b: Double, _ c: Double) -> Double {
        max(min(a, b), min(max(a, b), c))
    }
}

/// 纯逻辑牛顿力学骑行功率估算与双算法千卡融合器。
/// - 动力学模型（Martin et al. 1998）：`P_total = (P_gravity + P_rolling + P_aero + P_kinetic) / eta`，下坡或负功钳位为 `0 W` 并执行 3 秒 EMA 平滑；
/// - 持续峰值：`maxPower` 通过 `PeakPowerTracker`（3 秒滑动窗口平均）替代单点瞬时最大值，彻底抑制单秒尖峰污染极值；
/// - 千卡融合：优先采用 HealthKit 实时活跃千卡（`> 0`），无心率/HealthKit 不可用或断流时无缝回退为功率机械功积分，并保证全程热量单调递增不倒退。
nonisolated struct PowerCalorieEstimator: Sendable {
    /// 加速度 EMA 平滑时间常数（秒）：1.0 s 既能滤除 1 Hz GPS 抖动，又避免刹车后负加速度尾拖压制再踩踏功率。
    private static let accelerationSmoothingTimeConstant: TimeInterval = 1.0
    private static let maxAbsAccelerationMetersPerSecondSquared: Double = 3.0
    /// 真机 1 Hz GPS 差分推导加速度的稳健限幅（m/s²），保留真实城市红灯起步与摇车加速，同时拦截 GPS 瞬移尖峰。
    private static let maxGpsDerivedPositiveAcceleration: Double = 1.5
    private static let maxGpsDerivedNegativeAcceleration: Double = -2.0
    /// 微幅 GPS 速度抖动死区（m/s²，约 0.14 km/h/s），抑制巡航锯齿同时保留平缓加速做功。
    private static let accelerationNoiseDeadband: Double = 0.04
    /// 从静止起步瞬间的 GPS 追赶首拍衰减系数（配合梯形中值速度保证动能守恒）。
    private static let standingStartAccelerationDamping: Double = 0.6
    /// 静止/极低速红灯等待阈值（m/s，约 1.8 km/h）：低于此速度视为尚未移动或红灯停车防抖期，不计入平均功率分母。
    static let stationarySpeedThresholdMetersPerSecond: Double = RideMotionThresholds.liveStationarySpeedMetersPerSecond
    /// 判定为暂停/后台断档的最大连续加速度差分步长（秒）：超过此间隔不跨档差分加速度，防止恢复首拍产生虚假动能脉冲。
    static let maxContinuousAccelerationGapSeconds: TimeInterval = RideMotionThresholds.offlinePauseGapSeconds
    /// 真机实时估算功率物理合理上限（W）。
    private static let maxLiveEstimatedPowerWatts: Double = PhysiologyBounds.maxValidPowerWatts
    private static let wheelEquivalentMassKg: Double = 0.15

    private(set) var configuration: PowerCalorieConfiguration

    private(set) var rawPower: Double = 0
    private(set) var currentPower: Double = 0
    private(set) var maxPower: Double = 0
    private(set) var totalMechanicalWorkJoules: Double = 0
    private(set) var activePowerDuration: TimeInterval = 0
    private(set) var powerEstimatedCalories: Double = 0
    private(set) var latestHealthKitCalories: Double?
    private(set) var activeCalories: Double = 0
    private(set) var hasActivePowerData: Bool = false

    private var hasSmoothedPowerSample: Bool = false
    private var previousSpeedMetersPerSecond: Double?
    private var smoothedAcceleration: Double = 0
    private var peakPowerTracker = PeakPowerTracker(windowDuration: 3.0)
    private var ridingElapsedClock: TimeInterval = 0
    private var lastHealthKitUpdateClock: TimeInterval?
    private var activeCaloriesAtLastHealthKitUpdate: Double = 0
    private var powerCaloriesAtLastHealthKitUpdate: Double = 0

    /// 骑行阶段时间加权平均功率（W）。
    var averagePower: Double {
        guard activePowerDuration > 0 else { return 0 }
        return totalMechanicalWorkJoules / activePowerDuration
    }

    /// 当前是否处于 HealthKit 活跃千卡优先模式。
    var isUsingHealthKitCalories: Bool {
        guard latestHealthKitCalories != nil,
              let lastHKClock = lastHealthKitUpdateClock else {
            return false
        }
        return (ridingElapsedClock - lastHKClock) <= configuration.healthKitCalorieTimeoutSeconds
    }

    init(configuration: PowerCalorieConfiguration = .default) {
        self.configuration = configuration
    }

    init(
        settings: RideSettings,
        drivetrainEfficiency: Double = PowerCalorieConfiguration.defaultDrivetrainEfficiency,
        powerSmoothingTimeConstant: TimeInterval = 3.0,
        healthKitCalorieTimeoutSeconds: TimeInterval = 15.0
    ) {
        self.configuration = PowerCalorieConfiguration(
            settings: settings,
            drivetrainEfficiency: drivetrainEfficiency,
            powerSmoothingTimeConstant: powerSmoothingTimeConstant,
            healthKitCalorieTimeoutSeconds: healthKitCalorieTimeoutSeconds
        )
    }

    /// 根据海拔高度估算空气密度（kg/m³）：`rho = 1.225 * exp(-h / 8500)`。
    static func airDensity(
        atAltitudeMeters altitude: Double,
        seaLevelDensity: Double = 1.225,
        scaleHeightMeters: Double = 8500.0
    ) -> Double {
        guard altitude.isFinite else { return seaLevelDensity }
        let clampedAltitude = min(12_000.0, max(-500.0, altitude))
        return seaLevelDensity * exp(-clampedAltitude / scaleHeightMeters)
    }

    /// 计算瞬时骑行功率（W，Martin et al. 1998 完整动力学方程，未经 EMA 平滑，负值已钳位为 0）。
    /// - Parameters:
    ///   - speedMetersPerSecond: 骑行速度（m/s）。
    ///   - gradePercent: 坡度百分比（如 `5.0` 表示 `5%` 爬坡）。
    ///   - altitudeMeters: 当前海拔高度（米），用于空气密度衰减。
    ///   - configuration: 车辆与物理参数配置。
    ///   - headwindMetersPerSecond: 迎风风速分量（m/s，正值为逆风，负值为顺风，默认 `0`）。
    ///   - accelerationMetersPerSecondSquared: 骑行加速度（m/s²，限幅 `-3.0...3.0`，默认 `0`）。
    ///   - kineticReferenceSpeedMetersPerSecond: 可选离散时间步动能参考速度（如梯形中值 `(v_prev + v_curr)/2`），默认使用 `speedMetersPerSecond`。
    static func instantaneousPower(
        speedMetersPerSecond: Double,
        gradePercent: Double,
        altitudeMeters: Double,
        configuration: PowerCalorieConfiguration,
        headwindMetersPerSecond: Double = 0,
        accelerationMetersPerSecondSquared: Double = 0,
        kineticReferenceSpeedMetersPerSecond: Double? = nil
    ) -> Double {
        guard speedMetersPerSecond.isFinite, speedMetersPerSecond > 0 else {
            return 0
        }

        let safeGradePercent = gradePercent.isFinite ? gradePercent : 0
        let theta = atan(safeGradePercent / 100.0)
        let mass = configuration.totalMassKg
        let g = configuration.gravity

        let gravityPower = mass * g * speedMetersPerSecond * sin(theta)
        let rollingPower = configuration.rollingResistanceCoefficient * mass * g * speedMetersPerSecond * cos(theta)

        let rho = airDensity(
            atAltitudeMeters: altitudeMeters,
            seaLevelDensity: configuration.seaLevelAirDensity,
            scaleHeightMeters: configuration.airDensityScaleHeightMeters
        )
        let safeHeadwind = headwindMetersPerSecond.isFinite ? headwindMetersPerSecond : 0
        let relativeAirSpeed = speedMetersPerSecond + safeHeadwind
        let aeroPower = 0.5 * rho * configuration.dragAreaCdA * relativeAirSpeed * abs(relativeAirSpeed) * speedMetersPerSecond

        let safeAcceleration = accelerationMetersPerSecondSquared.isFinite
            ? min(maxAbsAccelerationMetersPerSecondSquared, max(-maxAbsAccelerationMetersPerSecondSquared, accelerationMetersPerSecondSquared))
            : 0
        let kineticSpeed: Double
        if let refSpeed = kineticReferenceSpeedMetersPerSecond, refSpeed.isFinite, refSpeed >= 0 {
            kineticSpeed = refSpeed
        } else {
            kineticSpeed = speedMetersPerSecond
        }
        let kineticPower = (mass + wheelEquivalentMassKg) * safeAcceleration * kineticSpeed

        let wheelPower = gravityPower + rollingPower + aeroPower + kineticPower
        let pedalPower = wheelPower / configuration.drivetrainEfficiency
        guard pedalPower.isFinite else { return 0 }
        return max(0, pedalPower)
    }

    /// 重置全部功率平滑、做功积分与热量融合状态。
    mutating func reset() {
        rawPower = 0
        currentPower = 0
        maxPower = 0
        totalMechanicalWorkJoules = 0
        activePowerDuration = 0
        powerEstimatedCalories = 0
        latestHealthKitCalories = nil
        activeCalories = 0
        hasActivePowerData = false
        hasSmoothedPowerSample = false
        previousSpeedMetersPerSecond = nil
        smoothedAcceleration = 0
        peakPowerTracker.reset()
        ridingElapsedClock = 0
        lastHealthKitUpdateClock = nil
        activeCaloriesAtLastHealthKitUpdate = 0
        powerCaloriesAtLastHealthKitUpdate = 0
    }

    /// 动态更新用户物理参数（如体重、车型 Crr/CdA）。
    mutating func updateSettings(_ settings: RideSettings) {
        configuration = PowerCalorieConfiguration(
            settings: settings,
            drivetrainEfficiency: configuration.drivetrainEfficiency,
            powerSmoothingTimeConstant: configuration.powerSmoothingTimeConstant,
            healthKitCalorieTimeoutSeconds: configuration.healthKitCalorieTimeoutSeconds
        )
    }

    /// 在 `.riding` 状态下推进一次物理功率与千卡计算。
    /// - Parameter cadence: 当前踏频传感器实时读数（RPM）；`nil` 表示未连接或无读数（完整沿用 Martin 1998 物理估算），`0` 表示确认停脚滑行（机械输出门控为 `0 W`）。
    @discardableResult
    mutating func updateRiding(
        speedMetersPerSecond: Double,
        gradePercent: Double,
        altitudeMeters: Double,
        headwindMetersPerSecond: Double = 0,
        cadence: Int? = nil,
        dt: TimeInterval
    ) -> PowerCalorieSnapshot {
        let safeSpeed = speedMetersPerSecond.isFinite ? max(0, speedMetersPerSecond) : 0

        // 静止/极低速红灯等待防抖段（< 0.5 m/s ≈ 1.8 km/h）：瞬时功率清零且不摊薄移动平均功率分母
        if safeSpeed < Self.stationarySpeedThresholdMetersPerSecond {
            rawPower = 0
            currentPower = 0
            hasSmoothedPowerSample = false
            smoothedAcceleration = 0
            peakPowerTracker.clearWindow()
            previousSpeedMetersPerSecond = safeSpeed
            if dt.isFinite && dt > 0 {
                ridingElapsedClock += dt
            }
            return snapshot()
        }

        if dt.isFinite && dt > Self.maxContinuousAccelerationGapSeconds {
            // 长暂停或后台唤醒大时间间隔首拍：重置历史速度与加速度惯性及 3 秒峰值窗，绝不产生虚假加速动能脉冲
            previousSpeedMetersPerSecond = nil
            smoothedAcceleration = 0
            hasSmoothedPowerSample = false
            peakPowerTracker.clearWindow()
        }

        let previousSpeedSnapshot = previousSpeedMetersPerSecond
        if let previousSpeed = previousSpeedSnapshot,
           dt.isFinite, dt > 0 {
            var rawAccel = (safeSpeed - previousSpeed) / dt
            if !rawAccel.isFinite {
                rawAccel = 0
            } else if abs(rawAccel) < Self.accelerationNoiseDeadband {
                rawAccel = 0
            } else if previousSpeed < Self.stationarySpeedThresholdMetersPerSecond && (safeSpeed - previousSpeed) > 1.0 {
                // 从静止起步瞬间的 GPS 速度追赶往往存在 1 秒过冲，适度衰减首拍冲击
                rawAccel *= Self.standingStartAccelerationDamping
            }
            let clampedAccel = min(
                Self.maxGpsDerivedPositiveAcceleration,
                max(Self.maxGpsDerivedNegativeAcceleration, rawAccel)
            )
            let accelAlpha = 1.0 - exp(-dt / Self.accelerationSmoothingTimeConstant)
            smoothedAcceleration += accelAlpha * (clampedAccel - smoothedAcceleration)
            smoothedAcceleration = min(
                Self.maxGpsDerivedPositiveAcceleration,
                max(Self.maxGpsDerivedNegativeAcceleration, smoothedAcceleration)
            )
        } else {
            smoothedAcceleration = 0
        }
        previousSpeedMetersPerSecond = safeSpeed

        // 按动能定理 ΔE_k = 1/2 m (v2² - v1²) = m * a * ((v1 + v2)/2) * dt 使用时间步中值速度，避免稀疏 GPS 加速过估
        // 当踏频器在线且明确上报 0 RPM 停脚滑行时（严格区分 nil），本步机械功率门控为 0 W，杜绝下坡/顺风假功率与假卡路里
        let isCoastingZeroCadence = (cadence == 0)
        let computedRaw: Double
        if isCoastingZeroCadence {
            computedRaw = 0
        } else {
            let stepMidSpeed = previousSpeedSnapshot.map { 0.5 * ($0 + safeSpeed) } ?? safeSpeed
            computedRaw = min(
                Self.maxLiveEstimatedPowerWatts,
                Self.instantaneousPower(
                    speedMetersPerSecond: safeSpeed,
                    gradePercent: gradePercent,
                    altitudeMeters: altitudeMeters,
                    configuration: configuration,
                    headwindMetersPerSecond: headwindMetersPerSecond,
                    accelerationMetersPerSecondSquared: smoothedAcceleration,
                    kineticReferenceSpeedMetersPerSecond: stepMidSpeed
                )
            )
        }
        rawPower = computedRaw

        if !hasSmoothedPowerSample {
            currentPower = computedRaw
            hasSmoothedPowerSample = true
        } else if dt.isFinite && dt > 0 {
            let alpha = 1.0 - exp(-dt / configuration.powerSmoothingTimeConstant)
            currentPower += alpha * (computedRaw - currentPower)
            if computedRaw == 0 && currentPower < 0.05 {
                currentPower = 0
            }
        }
        currentPower = max(0, currentPower)

        hasActivePowerData = true

        let peakSamplePower = isCoastingZeroCadence ? 0 : currentPower
        if dt.isFinite && dt > 0 {
            ridingElapsedClock += dt
            activePowerDuration += dt
            let workDeltaJoules = isCoastingZeroCadence ? 0 : (currentPower * dt)
            totalMechanicalWorkJoules += workDeltaJoules
            powerEstimatedCalories = totalMechanicalWorkJoules / 1000.0

            peakPowerTracker.record(power: peakSamplePower, at: ridingElapsedClock)

            if !isUsingHealthKitCalories {
                if lastHealthKitUpdateClock != nil {
                    // HealthKit 曾上报过但已停止更新/断流：在当时活跃千卡基础上无损叠加后续功率做功增量
                    let powerDeltaSinceLastHK = max(0, powerEstimatedCalories - powerCaloriesAtLastHealthKitUpdate)
                    activeCalories = max(activeCalories, activeCaloriesAtLastHealthKitUpdate + powerDeltaSinceLastHK)
                } else {
                    activeCalories = max(activeCalories, powerEstimatedCalories)
                }
            }
        } else {
            peakPowerTracker.record(power: peakSamplePower, at: ridingElapsedClock)
        }

        // 使用 3 秒持续平均峰值功率替代单点瞬时最大值，并严格保持 maxPower >= averagePower
        let sustainedPeak = peakPowerTracker.peakPower
        maxPower = sustainedPeak > 0 ? max(sustainedPeak, averagePower) : averagePower

        return snapshot()
    }

    /// 接入 HealthKit 实时累计活跃千卡（仅有效正值会更新优先数据源，并严格保持全程不倒退）。
    @discardableResult
    mutating func updateHealthKitCalories(_ calories: Double?) -> PowerCalorieSnapshot {
        guard let calories, calories.isFinite, calories > 0 else {
            return snapshot()
        }

        latestHealthKitCalories = max(latestHealthKitCalories ?? 0, calories)
        lastHealthKitUpdateClock = ridingElapsedClock
        activeCalories = max(activeCalories, calories)
        activeCaloriesAtLastHealthKitUpdate = activeCalories
        powerCaloriesAtLastHealthKitUpdate = powerEstimatedCalories
        return snapshot()
    }

    /// 暂停骑行时清零瞬时展示功率并重置 EMA 与 3 秒峰值窗口，避免恢复时产生历史尾拖或跨暂停拼接。
    @discardableResult
    mutating func pause() -> PowerCalorieSnapshot {
        rawPower = 0
        currentPower = 0
        hasSmoothedPowerSample = false
        previousSpeedMetersPerSecond = nil
        smoothedAcceleration = 0
        peakPowerTracker.clearWindow()
        return snapshot()
    }

    /// 恢复骑行时重新初始化 EMA 与 3 秒峰值窗口起点。
    @discardableResult
    mutating func resume() -> PowerCalorieSnapshot {
        hasSmoothedPowerSample = false
        previousSpeedMetersPerSecond = nil
        smoothedAcceleration = 0
        peakPowerTracker.clearWindow()
        return snapshot()
    }

    /// 输出当前不可变计算快照。
    func snapshot() -> PowerCalorieSnapshot {
        PowerCalorieSnapshot(
            rawPower: rawPower,
            currentPower: currentPower,
            averagePower: averagePower,
            maxPower: maxPower,
            powerEstimatedCalories: powerEstimatedCalories,
            healthKitCalories: latestHealthKitCalories,
            activeCalories: activeCalories,
            isUsingHealthKitCalories: isUsingHealthKitCalories
        )
    }

    /// 导出用于本地断点落盘的功率与热量累计统计。
    func exportCheckpointStats() -> PowerCheckpointStats {
        PowerCheckpointStats(
            maxPower: maxPower,
            totalMechanicalWorkJoules: totalMechanicalWorkJoules,
            activePowerDuration: activePowerDuration,
            powerEstimatedCalories: powerEstimatedCalories,
            latestHealthKitCalories: latestHealthKitCalories,
            activeCalories: activeCalories,
            hasActivePowerData: hasActivePowerData,
            ridingElapsedClock: ridingElapsedClock,
            lastHealthKitUpdateClock: lastHealthKitUpdateClock,
            activeCaloriesAtLastHealthKitUpdate: activeCaloriesAtLastHealthKitUpdate,
            powerCaloriesAtLastHealthKitUpdate: powerCaloriesAtLastHealthKitUpdate
        )
    }

    /// 从本地断点恢复功率与热量累计统计。
    mutating func restore(from stats: PowerCheckpointStats, settings: RideSettings) {
        updateSettings(settings)
        rawPower = 0
        currentPower = 0
        maxPower = max(0, stats.maxPower)
        totalMechanicalWorkJoules = max(0, stats.totalMechanicalWorkJoules)
        activePowerDuration = max(0, stats.activePowerDuration)
        powerEstimatedCalories = max(0, stats.powerEstimatedCalories)
        latestHealthKitCalories = stats.latestHealthKitCalories
        activeCalories = max(0, stats.activeCalories)
        hasActivePowerData = stats.hasActivePowerData
        hasSmoothedPowerSample = false
        previousSpeedMetersPerSecond = nil
        smoothedAcceleration = 0
        peakPowerTracker.restore(peakPower: stats.maxPower)
        ridingElapsedClock = max(0, stats.ridingElapsedClock)
        lastHealthKitUpdateClock = stats.lastHealthKitUpdateClock
        activeCaloriesAtLastHealthKitUpdate = max(0, stats.activeCaloriesAtLastHealthKitUpdate)
        powerCaloriesAtLastHealthKitUpdate = max(0, stats.powerCaloriesAtLastHealthKitUpdate)
    }
}

/// Coggan 标准化功率（Normalized Power, NP）纯逻辑计算器。
/// 严格按 Coggan 算法计算：每秒功率做 30 秒滚动平均 -> 取四次方均值 -> 开四次方根；
/// 骑行有效时长不足 30 秒时回退为平均功率。
nonisolated enum NormalizedPowerCalculator: Sendable {
    static let rollingWindowSeconds: Int = 30

    /// 基于逐秒功率序列计算标准化功率（W）。
    static func calculate(from powerSamples: [Double]) -> Double? {
        let validSamples = powerSamples.compactMap { power -> Double? in
            guard power.isFinite else { return nil }
            return max(0, power)
        }
        guard !validSamples.isEmpty else { return nil }

        if validSamples.count < rollingWindowSeconds {
            let sum = validSamples.reduce(0, +)
            return sum / Double(validSamples.count)
        }

        var windowSum = 0.0
        var fourthPowerSum = 0.0
        var windowCount = 0

        for index in validSamples.indices {
            windowSum += validSamples[index]
            if index >= rollingWindowSeconds {
                windowSum -= validSamples[index - rollingWindowSeconds]
            }
            if index >= rollingWindowSeconds - 1 {
                let rollingAverage = windowSum / Double(rollingWindowSeconds)
                let squared = rollingAverage * rollingAverage
                fourthPowerSum += squared * squared
                windowCount += 1
            }
        }

        guard windowCount > 0 else { return nil }
        let meanFourthPower = fourthPowerSum / Double(windowCount)
        let normalizedPower = pow(meanFourthPower, 0.25)
        return normalizedPower.isFinite ? normalizedPower : nil
    }

    /// 基于轨迹点序列计算标准化功率（W）。
    static func calculate(from trackPoints: [TrackPoint]) -> Double? {
        guard !trackPoints.isEmpty else { return nil }
        return calculate(from: trackPoints.map { $0.cadence == 0 ? 0 : $0.estimatedPower })
    }
}

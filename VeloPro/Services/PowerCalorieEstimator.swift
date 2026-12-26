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
    static let maxReasonablePowerWatts: Double = PhysiologyBounds.maxValidPowerWatts

    private var core: SustainedWindowPeakTracker

    var windowDuration: TimeInterval { core.windowDuration }
    var peakPower: Double { core.peakValue }

    init(windowDuration: TimeInterval = 3.0) {
        self.core = SustainedWindowPeakTracker(
            windowDuration: windowDuration,
            overwriteSameTimestamp: true,
            inclusiveUpperExpiration: true
        )
    }

    mutating func reset() { core.reset() }
    mutating func clearWindow() { core.clearWindow() }
    mutating func restore(peakPower: Double) { core.restore(peakValue: peakPower) }

    /// 记录一条功率样本（按单调递增相对时钟秒数），当窗口覆盖满持续时长时更新持续峰值功率。
    @discardableResult
    mutating func record(power: Double, at elapsedTime: TimeInterval) -> Double {
        core.record(value: power, at: elapsedTime)
    }

    /// 对离线/稀疏轨迹功率序列执行抗毛刺清洗：先清洗极端异常点，再通过共享 3 点中值 + 首尾跳变保护去毛刺。
    static func despikePowerSeries(
        _ powers: [Double],
        timestamps: [Date],
        gapThresholdSeconds: TimeInterval = PhysiologyBounds.offlineSeriesDespikeGapSeconds
    ) -> [Double] {
        guard !powers.isEmpty else { return [] }
        let finiteSanitized = sanitizeExtremeOutliers(powers)
        return SustainedWindowPeakTracker.despikeSeries(
            finiteSanitized,
            timestamps: timestamps,
            gapThresholdSeconds: gapThresholdSeconds,
            edgeSpikeOffset: 150.0
        )
    }

    /// 基于 3 秒滑动窗口计算功率序列的持续峰值功率（W）。
    static func computeSustainedPeak(
        powers: [Double],
        timestamps: [Date],
        gapThresholdSeconds: TimeInterval = PhysiologyBounds.offlineSeriesDespikeGapSeconds,
        windowDuration: TimeInterval = 3.0
    ) -> Double {
        guard !powers.isEmpty, powers.count == timestamps.count else { return 0 }
        return SustainedWindowPeakTracker.computeSustainedPeak(
            values: powers,
            timestamps: timestamps,
            gapThresholdSeconds: gapThresholdSeconds,
            windowDuration: windowDuration,
            overwriteSameTimestamp: true,
            inclusiveUpperExpiration: true
        )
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
}

/// 离线轨迹功率汇总与机械功积分单数据源（统一服务 `RideAnalyticsProcessor` 与 `RideCropProcessor`）。
nonisolated enum OfflinePowerMetricsCalculator: Sendable {
    struct Summary: Sendable, Equatable {
        let despikedPowers: [Double]
        let averagePower: Double?
        let maxPower: Double?
        let normalizedPowerWatts: Double?
        let mechanicalWorkJoules: Double
        let activeDuration: TimeInterval
    }

    static func effectivePower(for point: TrackPoint) -> Double {
        if point.cadence == 0 {
            return 0
        }
        return point.estimatedPower.isFinite ? max(0, point.estimatedPower) : 0
    }

    static func despikedEffectivePowers(
        for points: [TrackPoint],
        timestamps: [Date]? = nil,
        precomputedGatedRawPowers: [Double]? = nil
    ) -> [Double] {
        guard !points.isEmpty else { return [] }
        let ts = timestamps ?? points.map(\.timestamp)
        let gated = precomputedGatedRawPowers ?? points.map(effectivePower(for:))
        var despiked = PeakPowerTracker.despikePowerSeries(
            gated,
            timestamps: ts,
            gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds
        )
        for idx in points.indices where points[idx].cadence == 0 {
            despiked[idx] = 0
        }
        return despiked
    }

    /// 共享离线暂停间隙判定（与后端 `_is_offline_pause_gap` 100% 同口径）：
    /// - 超过 `maxGapSeconds` 或非正间隔直接视为暂停；
    /// - `dt > 10s` 时仅当实际位移推导速度 `stepDistance / dt >= 0.7 m/s`（且在物理速度上限内，例如连续隧道骑行）才放行，否则按暂停剔除。
    static func isOfflinePauseGap(
        from prev: TrackPoint,
        to curr: TrackPoint,
        dt: TimeInterval,
        maxGapSeconds: TimeInterval = PhysiologyBounds.offlinePowerIntegrationMaxGapSeconds
    ) -> Bool {
        guard dt.isFinite, dt > 0, dt <= maxGapSeconds else {
            return true
        }
        if dt > RideMotionThresholds.offlinePauseGapSeconds {
            let stepDistance: Double
            if prev.distanceFromStart.isFinite,
               curr.distanceFromStart.isFinite,
               (curr.distanceFromStart > prev.distanceFromStart || (prev.distanceFromStart > 0 && curr.distanceFromStart >= prev.distanceFromStart)) {
                stepDistance = max(0, curr.distanceFromStart - prev.distanceFromStart)
            } else {
                stepDistance = max(
                    0,
                    LocationTelemetryProcessor.horizontalDistanceMeters(
                        fromLatitude: prev.latitude,
                        longitude: prev.longitude,
                        toLatitude: curr.latitude,
                        longitude: curr.longitude
                    )
                )
            }
            let segmentSpeed = stepDistance / dt
            if !PhysiologyBounds.isValidSpeedMetersPerSecond(segmentSpeed)
                || segmentSpeed < RideMotionThresholds.offlineMovingSpeedMetersPerSecond {
                return true
            }
        }
        return false
    }

    static func mechanicalWork(
        from points: [TrackPoint],
        powers: [Double],
        timestamps: [Date]? = nil
    ) -> (joules: Double, activeDuration: TimeInterval) {
        guard points.count == powers.count, points.count >= 2 else { return (0, 0) }
        let ts = timestamps ?? points.map(\.timestamp)
        let maxGap = PhysiologyBounds.offlinePowerIntegrationMaxGapSeconds
        let movingThreshold = RideMotionThresholds.offlineMovingSpeedMetersPerSecond

        var joules = 0.0
        var activeDuration: TimeInterval = 0
        for idx in 1..<points.count {
            let dt = ts[idx].timeIntervalSince(ts[idx - 1])
            guard !isOfflinePauseGap(from: points[idx - 1], to: points[idx], dt: dt, maxGapSeconds: maxGap) else {
                continue
            }
            let p = powers[idx].isFinite ? max(0, powers[idx]) : 0
            joules += p * dt
            if p > 0 || (points[idx].speed.isFinite && points[idx].speed >= movingThreshold) {
                activeDuration += dt
            }
        }
        return (joules, activeDuration)
    }

    static func summarize(
        points: [TrackPoint],
        timestamps: [Date]? = nil,
        precomputedGatedRawPowers: [Double]? = nil,
        precomputedDespikedPowers: [Double]? = nil,
        fallbackAverageUsesPositiveOnly: Bool = false
    ) -> Summary {
        let ts = timestamps ?? points.map(\.timestamp)
        let despiked = precomputedDespikedPowers ?? despikedEffectivePowers(
            for: points,
            timestamps: ts,
            precomputedGatedRawPowers: precomputedGatedRawPowers
        )
        guard !despiked.isEmpty else {
            return Summary(
                despikedPowers: [],
                averagePower: nil,
                maxPower: nil,
                normalizedPowerWatts: nil,
                mechanicalWorkJoules: 0,
                activeDuration: 0
            )
        }

        let maxGap = PhysiologyBounds.offlinePowerIntegrationMaxGapSeconds
        let movingThreshold = RideMotionThresholds.offlineMovingSpeedMetersPerSecond
        var joules = 0.0
        var activeDuration: TimeInterval = 0
        var expandedPowers: [Double] = []
        expandedPowers.reserveCapacity(points.count)
        var hasPositivePower = false
        var positiveSum = 0.0
        var positiveCount = 0
        var nonNegativeSum = 0.0
        var nonNegativeCount = 0

        for p in despiked where p.isFinite && p >= 0 {
            nonNegativeSum += p
            nonNegativeCount += 1
            if p > 0 {
                hasPositivePower = true
                positiveSum += p
                positiveCount += 1
            }
        }

        for idx in 1..<points.count {
            let dt = ts[idx].timeIntervalSince(ts[idx - 1])
            guard !isOfflinePauseGap(from: points[idx - 1], to: points[idx], dt: dt, maxGapSeconds: maxGap) else {
                continue
            }
            let p = despiked[idx].isFinite ? max(0, despiked[idx]) : 0
            joules += p * dt
            let isActive = p > 0 || (points[idx].speed.isFinite && points[idx].speed >= movingThreshold)
            guard isActive else { continue }
            activeDuration += dt
            let secCount = min(60, max(1, Int(dt.rounded())))
            for _ in 0..<secCount {
                expandedPowers.append(p)
            }
        }

        guard hasPositivePower else {
            return Summary(
                despikedPowers: despiked,
                averagePower: nil,
                maxPower: nil,
                normalizedPowerWatts: nil,
                mechanicalWorkJoules: joules,
                activeDuration: activeDuration
            )
        }

        let rawAvg: Double
        if activeDuration > 0 {
            rawAvg = joules / activeDuration
        } else if fallbackAverageUsesPositiveOnly {
            rawAvg = positiveCount > 0 ? (positiveSum / Double(positiveCount)) : 0
        } else {
            rawAvg = nonNegativeCount > 0 ? (nonNegativeSum / Double(nonNegativeCount)) : 0
        }

        let rawPeak = PeakPowerTracker.computeSustainedPeak(
            powers: despiked,
            timestamps: ts,
            gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds
        )
        let rawNP = (!expandedPowers.isEmpty
            ? NormalizedPowerCalculator.calculate(from: expandedPowers)
            : NormalizedPowerCalculator.calculate(from: despiked)) ?? rawAvg

        let enforced = PeakPowerTracker.enforceInvariants(
            averagePower: rawAvg,
            normalizedPower: rawNP,
            maxPower: rawPeak
        )
        return Summary(
            despikedPowers: despiked,
            averagePower: enforced.averagePower,
            maxPower: enforced.maxPower,
            normalizedPowerWatts: enforced.normalizedPower,
            mechanicalWorkJoules: joules,
            activeDuration: activeDuration
        )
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
    /// 崩溃热恢复后 HealthKit 新建体能会话的活跃千卡基准偏移量（kcal），确保恢复后增量千卡平滑累加在崩溃前总千卡之上。
    private(set) var healthKitCaloriesBaseOffset: Double = 0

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
        healthKitCaloriesBaseOffset = 0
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

    /// 接入 HealthKit 实时累计活跃千卡（仅有效正值会更新优先数据源，并在崩溃热恢复后自动叠加崩溃前基准偏移，严格保持全程不倒退）。
    @discardableResult
    mutating func updateHealthKitCalories(_ calories: Double?) -> PowerCalorieSnapshot {
        guard let calories, calories.isFinite, calories > 0 else {
            return snapshot()
        }

        let cumulativeCalories = healthKitCaloriesBaseOffset + calories
        latestHealthKitCalories = max(latestHealthKitCalories ?? 0, cumulativeCalories)
        lastHealthKitUpdateClock = ridingElapsedClock
        activeCalories = max(activeCalories, cumulativeCalories)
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
        let restoredActiveCalories = max(0, stats.activeCalories)
        activeCalories = restoredActiveCalories
        // 崩溃热恢复后会启动全新的 HKLiveWorkoutBuilder（从 0 kcal 重新累计），
        // 必须以崩溃前累计 activeCalories 作为基准偏移，避免恢复后热量长期冻结在 max(preCrash, postCrash)。
        healthKitCaloriesBaseOffset = restoredActiveCalories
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

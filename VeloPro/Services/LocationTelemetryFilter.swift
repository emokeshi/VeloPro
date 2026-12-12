//
//  LocationTelemetryFilter.swift
//  VeloPro
//

import CoreLocation
import Foundation

/// 定位过滤与速度平滑算法配置参数。
nonisolated struct LocationFilterConfiguration: Sendable, Equatable {
    /// 允许接收样本的最大时间戳滞后（秒）。
    var maxSampleAge: TimeInterval
    /// 允许接受的最大水平精度半径（米）。
    var maxHorizontalAccuracy: Double
    /// 骑行物理合理速度上限（m/s，默认 35 m/s = 126 km/h）。
    var maxValidSpeed: Double
    /// 当多普勒速度显著低于推导速度时用于识别漂移跳变的推导速度下限（m/s）。
    var dopplerSpikeDerivedSpeedLimit: Double
    /// 判定为处于移动状态的最低速度阈值（m/s）。
    var stationarySpeedThreshold: Double
    /// 静止时平滑速度归零截断阈值（m/s）。
    var stationaryZeroSnapThreshold: Double
    /// 静止微抖过滤半径（米），在此半径内的坐标抖动不计入里程。
    var stationaryJitterRadius: Double
    /// 连续多少个彼此自洽的跳变点后允许重锚定位置（防止永久卡死）。
    var relocationConfirmationCount: Int
    /// 相对会话起始时刻允许的极小 GPS 时钟容差（秒，默认 0.5s；早于 `minimumTimestamp - tolerance` 的缓存旧定位一律丢弃）。
    var startupTimestampTolerance: TimeInterval
    /// 起步静止破冰确认所需的最小净位移（米，默认 8.0m）。
    var launchBreakoutMinDistance: Double
    /// 起步静止破冰确认的水平精度位移系数（默认 0.65，门槛 = max(8.0, horizontalAccuracy * 0.65)）。
    var launchBreakoutAccuracyFactor: Double
    /// 起步静止破冰确认所需的连续自洽前向移动样本数（默认 2，防止单点 GPS 跳变误破冰）。
    var launchBreakoutConfirmationCount: Int
    /// 踏频传感器加速确认起步破冰的有效踩踏阈值（RPM，与自动恢复统一采用 `PhysiologyBounds.activePedalingCadenceThresholdRPM` 即 30 RPM）。
    var launchBreakoutCadenceThresholdRPM: Int
    /// 踏频加速破冰时仍需叠加的最小合理位移（米，默认 4.0m）。
    var launchBreakoutCadenceMinDistance: Double
    /// 踏频加速破冰时的水平精度位移系数（默认 0.40）。
    var launchBreakoutCadenceAccuracyFactor: Double
    /// 起步破冰单步最小有效移动位移（米，默认 0.5m）。
    var launchBreakoutMinStepDistance: Double
    /// 起步破冰前向直线性比率门槛（净位移 / 累计路径，默认 0.70）。
    var launchBreakoutPathStraightnessRatio: Double
    /// 稀疏 GPS 大时间步破冰的最小时间跨度（秒，默认 2.0s）。
    var sparseLaunchBreakoutMinDeltaTime: TimeInterval
    /// 稀疏 GPS 大时间步破冰的最小净位移下限（米，默认 16.0m）。
    var sparseLaunchBreakoutMinDistance: Double
    /// 稀疏 GPS 大时间步破冰相对常规破冰距离的放大倍数（默认 2.0）。
    var sparseLaunchBreakoutDistanceMultiplier: Double
    /// 稀疏 GPS 破冰允许的多普勒与衍生速度绝对误差底线（m/s，默认 4.0 m/s）。
    var sparseLaunchBreakoutSpeedToleranceFloor: Double
    /// 稀疏 GPS 破冰允许的多普勒与衍生速度相对误差比例（默认 0.50）。
    var sparseLaunchBreakoutSpeedToleranceRatio: Double

    static let `default` = LocationFilterConfiguration()

    init(
        maxSampleAge: TimeInterval = 5.0,
        maxHorizontalAccuracy: Double = 20.0,
        maxValidSpeed: Double = PhysiologyBounds.maxValidSpeedMetersPerSecond,
        dopplerSpikeDerivedSpeedLimit: Double = 22.0,
        stationarySpeedThreshold: Double = RideMotionThresholds.liveStationarySpeedMetersPerSecond,
        stationaryZeroSnapThreshold: Double = RideMotionThresholds.liveStationaryZeroSnapMetersPerSecond,
        stationaryJitterRadius: Double = 5.0,
        relocationConfirmationCount: Int = 3,
        startupTimestampTolerance: TimeInterval = CoreLocationTrackingService.startupTimestampToleranceSeconds,
        launchBreakoutMinDistance: Double = 8.0,
        launchBreakoutAccuracyFactor: Double = 0.65,
        launchBreakoutConfirmationCount: Int = 2,
        launchBreakoutCadenceThresholdRPM: Int = PhysiologyBounds.activePedalingCadenceThresholdRPM,
        launchBreakoutCadenceMinDistance: Double = 4.0,
        launchBreakoutCadenceAccuracyFactor: Double = 0.40,
        launchBreakoutMinStepDistance: Double = 0.5,
        launchBreakoutPathStraightnessRatio: Double = 0.70,
        sparseLaunchBreakoutMinDeltaTime: TimeInterval = 2.0,
        sparseLaunchBreakoutMinDistance: Double = 16.0,
        sparseLaunchBreakoutDistanceMultiplier: Double = 2.0,
        sparseLaunchBreakoutSpeedToleranceFloor: Double = 4.0,
        sparseLaunchBreakoutSpeedToleranceRatio: Double = 0.50
    ) {
        self.maxSampleAge = max(0.5, maxSampleAge)
        self.maxHorizontalAccuracy = max(1.0, maxHorizontalAccuracy)
        self.maxValidSpeed = max(1.0, maxValidSpeed)
        self.dopplerSpikeDerivedSpeedLimit = max(5.0, dopplerSpikeDerivedSpeedLimit)
        self.stationarySpeedThreshold = max(0.0, stationarySpeedThreshold)
        self.stationaryZeroSnapThreshold = max(0.0, stationaryZeroSnapThreshold)
        self.stationaryJitterRadius = max(0.5, stationaryJitterRadius)
        self.relocationConfirmationCount = max(2, relocationConfirmationCount)
        self.startupTimestampTolerance = max(0.0, startupTimestampTolerance)
        self.launchBreakoutMinDistance = max(1.0, launchBreakoutMinDistance)
        self.launchBreakoutAccuracyFactor = max(0.0, launchBreakoutAccuracyFactor)
        self.launchBreakoutConfirmationCount = max(1, launchBreakoutConfirmationCount)
        self.launchBreakoutCadenceThresholdRPM = max(1, launchBreakoutCadenceThresholdRPM)
        self.launchBreakoutCadenceMinDistance = max(0.5, launchBreakoutCadenceMinDistance)
        self.launchBreakoutCadenceAccuracyFactor = max(0.0, launchBreakoutCadenceAccuracyFactor)
        self.launchBreakoutMinStepDistance = max(0.1, launchBreakoutMinStepDistance)
        self.launchBreakoutPathStraightnessRatio = min(1.0, max(0.1, launchBreakoutPathStraightnessRatio))
        self.sparseLaunchBreakoutMinDeltaTime = max(0.5, sparseLaunchBreakoutMinDeltaTime)
        self.sparseLaunchBreakoutMinDistance = max(1.0, sparseLaunchBreakoutMinDistance)
        self.sparseLaunchBreakoutDistanceMultiplier = max(1.0, sparseLaunchBreakoutDistanceMultiplier)
        self.sparseLaunchBreakoutSpeedToleranceFloor = max(0.5, sparseLaunchBreakoutSpeedToleranceFloor)
        self.sparseLaunchBreakoutSpeedToleranceRatio = max(0.05, sparseLaunchBreakoutSpeedToleranceRatio)
    }
}

/// 定位脏点被丢弃的原因。
nonisolated enum LocationRejectionReason: String, Sendable, Equatable {
    case staleTimestamp
    case invalidCoordinates
    case poorHorizontalAccuracy
    case nonMonotonicTimestamp
    case speedJumpExceeded
}

/// 定位点处理后的输出结果。
nonisolated struct LocationProcessingResult: Sendable, Equatable {
    let accepted: Bool
    let rejectionReason: LocationRejectionReason?
    let sample: LocationTelemetrySample
    let smoothedSpeed: Double
    let distanceDelta: Double
    let totalDistance: Double
    let isMoving: Bool
}

/// 1D 自适应卡尔曼速度滤波器。
/// 根据 GPS `speedAccuracy` 动态调节测量噪声方差 R：
/// - `speedAccuracy` 越小越信任当前测量，降低急刹与起步延迟；
/// - 精度差或无效时自动提高 R 值，增强平滑并抑制速度抖动。
nonisolated struct AdaptiveSpeedKalmanFilter: Sendable, Equatable {
    /// 过程噪声谱密度（m²/s³），用于按时间步长 `dt` 推进状态方差 `Q = q * dt`。
    let processNoisePerSecond: Double
    /// 测量噪声方差下限（m²/s²）。
    let minMeasurementVariance: Double
    /// 测量噪声方差上限（m²/s²）。
    let maxMeasurementVariance: Double
    /// 当 `speedAccuracy` 无效或采用坐标推导速度时的兜底测量噪声方差（m²/s²）。
    let fallbackMeasurementVariance: Double

    private(set) var estimate: Double = 0
    private(set) var errorCovariance: Double = 1.0

    init(
        processNoisePerSecond: Double = 1.5,
        minMeasurementVariance: Double = 0.04,
        maxMeasurementVariance: Double = 25.0,
        fallbackMeasurementVariance: Double = 4.5
    ) {
        self.processNoisePerSecond = max(0.05, processNoisePerSecond)
        self.minMeasurementVariance = max(0.01, minMeasurementVariance)
        self.maxMeasurementVariance = max(self.minMeasurementVariance, maxMeasurementVariance)
        self.fallbackMeasurementVariance = max(self.minMeasurementVariance, fallbackMeasurementVariance)
    }

    mutating func reset(initialSpeed: Double = 0) {
        estimate = initialSpeed.isFinite ? max(0, initialSpeed) : 0
        errorCovariance = 1.0
    }

    /// 推进一次 1D 卡尔曼预测与更新。
    @discardableResult
    mutating func update(
        measurement: Double,
        speedAccuracy: Double,
        dt: TimeInterval,
        useAccuracy: Bool = true
    ) -> Double {
        let safeMeasurement = measurement.isFinite ? max(0, measurement) : 0
        guard dt.isFinite, dt > 0 else {
            return estimate
        }

        // 1. 预测步
        let predictedCovariance = errorCovariance + processNoisePerSecond * dt

        // 2. 自适应测量噪声方差 R
        let measurementVariance: Double
        if useAccuracy, speedAccuracy.isFinite, speedAccuracy >= 0 {
            let rawVariance = speedAccuracy * speedAccuracy
            measurementVariance = min(maxMeasurementVariance, max(minMeasurementVariance, rawVariance))
        } else {
            measurementVariance = fallbackMeasurementVariance
        }

        // 3. 更新步
        let kalmanGain = predictedCovariance / (predictedCovariance + measurementVariance)
        estimate = max(0, estimate + kalmanGain * (safeMeasurement - estimate))
        errorCovariance = max(1e-4, (1.0 - kalmanGain) * predictedCovariance)
        return estimate
    }
}

/// 3 秒持续峰值极速跟踪器。
/// 维护最近 `windowDuration`（默认 3 秒）滑动窗口内的平均速度，屏蔽单点 1 秒 GPS 跳变导致的虚假极速。
nonisolated struct PeakSpeedTracker: Sendable, Equatable {
    private struct SpeedSample: Sendable, Equatable {
        let timestamp: Date
        let speed: Double
    }

    let windowDuration: TimeInterval
    private(set) var peakSpeed: Double = 0
    private var samples: [SpeedSample] = []

    init(windowDuration: TimeInterval = 3.0) {
        self.windowDuration = max(1.0, windowDuration)
    }

    mutating func reset() {
        peakSpeed = 0
        samples.removeAll()
    }

    /// 暂停或遇到断流间隙时清空活跃窗口，保留历史最高持续峰值极速。
    mutating func clearWindow() {
        samples.removeAll()
    }

    /// 从断点恢复历史峰值速度。
    mutating func restore(peakSpeed: Double) {
        self.peakSpeed = peakSpeed.isFinite ? max(0, peakSpeed) : 0
        samples.removeAll()
    }

    /// 对轨迹速度序列执行 3 点中值去孤立单点毛刺与首尾极端跳变保护（保留 >= 2 点真实冲刺）。
    static func despikeSpeedSeries(
        _ speeds: [Double],
        timestamps: [Date],
        gapThresholdSeconds: TimeInterval = PhysiologyBounds.offlineSeriesDespikeGapSeconds
    ) -> [Double] {
        guard !speeds.isEmpty else { return [] }
        let safeGap = max(1.0, gapThresholdSeconds)
        let sanitized = speeds.map { ($0.isFinite && $0 >= 0) ? $0 : 0.0 }
        guard sanitized.count >= 3, sanitized.count == timestamps.count else {
            return sanitized
        }

        var result = sanitized
        for idx in 1..<(sanitized.count - 1) {
            let leftDt = timestamps[idx].timeIntervalSince(timestamps[idx - 1])
            let rightDt = timestamps[idx + 1].timeIntervalSince(timestamps[idx])
            if leftDt.isFinite, leftDt > 0, leftDt <= safeGap,
               rightDt.isFinite, rightDt > 0, rightDt <= safeGap {
                result[idx] = max(
                    min(sanitized[idx - 1], sanitized[idx]),
                    min(max(sanitized[idx - 1], sanitized[idx]), sanitized[idx + 1])
                )
            }
        }

        let dt01 = timestamps[1].timeIntervalSince(timestamps[0])
        let dt12 = timestamps[2].timeIntervalSince(timestamps[1])
        if dt01.isFinite, dt01 > 0, dt01 <= safeGap,
           dt12.isFinite, dt12 > 0, dt12 <= safeGap {
            let neighborCeiling = max(result[1], result[2])
            if result[0] > neighborCeiling * 1.8 + 4.0 {
                result[0] = result[1]
            }
        }

        let lastIdx = result.count - 1
        let dtLast = timestamps[lastIdx].timeIntervalSince(timestamps[lastIdx - 1])
        let dtPrev = timestamps[lastIdx - 1].timeIntervalSince(timestamps[lastIdx - 2])
        if dtLast.isFinite, dtLast > 0, dtLast <= safeGap,
           dtPrev.isFinite, dtPrev > 0, dtPrev <= safeGap {
            let neighborCeiling = max(result[lastIdx - 1], result[lastIdx - 2])
            if result[lastIdx] > neighborCeiling * 1.8 + 4.0 {
                result[lastIdx] = result[lastIdx - 1]
            }
        }

        return result
    }

    /// 基于 3 秒滑动窗口计算轨迹点的持续峰值极速（m/s）：
    /// - 默认先执行 3 点中值抗毛刺清洗，滤除孤立单点 GPS 极速尖峰；
    /// - 遇到暂停间隙（`dt > gapThresholdSeconds`）自动断开窗口；
    /// - 兼容 1 Hz 密集轨迹与 2~10 秒稀疏轨迹（连续段按 1 秒线性插值喂入窗口）。
    static func computeSustainedPeak(
        from points: [TrackPoint],
        gapThresholdSeconds: TimeInterval = PhysiologyBounds.offlineSeriesDespikeGapSeconds,
        despike: Bool = true
    ) -> Double {
        guard !points.isEmpty else { return 0 }
        let safeGap = max(3.0, gapThresholdSeconds)
        let timestamps = points.map(\.timestamp)
        let rawSpeeds = points.map { ($0.speed.isFinite && $0.speed >= 0) ? $0.speed : 0.0 }
        let effectiveSpeeds = despike
            ? despikeSpeedSeries(rawSpeeds, timestamps: timestamps, gapThresholdSeconds: safeGap)
            : rawSpeeds
        return computeSustainedPeak(
            speeds: effectiveSpeeds,
            timestamps: timestamps,
            gapThresholdSeconds: safeGap
        )
    }

    /// 基于已清洗速度序列与时间戳计算 3 秒持续峰值极速（m/s），支持跨模块复用去毛刺数组避免重复计算。
    static func computeSustainedPeak(
        speeds effectiveSpeeds: [Double],
        timestamps: [Date],
        gapThresholdSeconds: TimeInterval = PhysiologyBounds.offlineSeriesDespikeGapSeconds
    ) -> Double {
        let count = min(effectiveSpeeds.count, timestamps.count)
        guard count > 0 else { return 0 }
        let safeGap = max(3.0, gapThresholdSeconds)

        var tracker = PeakSpeedTracker(windowDuration: 3.0)
        var maxPointSpeed: Double = 0
        var previousIndex: Int?

        for idx in 0..<count {
            let speed = effectiveSpeeds[idx]
            guard speed.isFinite, speed >= 0 else { continue }
            let timestamp = timestamps[idx]
            maxPointSpeed = max(maxPointSpeed, speed)

            if let prevIdx = previousIndex {
                let prevTime = timestamps[prevIdx]
                let prevSpeed = effectiveSpeeds[prevIdx]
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
                            let interpDate = prevTime.addingTimeInterval(dt * fraction)
                            let interpSpeed = prevSpeed + (speed - prevSpeed) * fraction
                            tracker.record(speed: max(0, interpSpeed), at: interpDate)
                        }
                    }
                }
            }

            tracker.record(speed: speed, at: timestamp)
            previousIndex = idx
        }

        return tracker.peakSpeed > 0 ? tracker.peakSpeed : maxPointSpeed
    }

    /// 记录当前平滑速度样本，并在窗口覆盖达到至少 `windowDuration - 1.0` 秒时更新持续峰值极速。
    @discardableResult
    mutating func record(speed: Double, at timestamp: Date) -> Double {
        guard speed.isFinite, speed >= 0 else { return peakSpeed }
        if let last = samples.last, timestamp < last.timestamp {
            return peakSpeed
        }

        samples.append(SpeedSample(timestamp: timestamp, speed: speed))
        while let first = samples.first,
              timestamp.timeIntervalSince(first.timestamp) > windowDuration {
            samples.removeFirst()
        }

        let minimumSpan = max(0, windowDuration - 1.0)
        if let first = samples.first,
           samples.count >= 2,
           timestamp.timeIntervalSince(first.timestamp) >= minimumSpan {
            let sum = samples.reduce(0.0) { $0 + $1.speed }
            let windowAverage = sum / Double(samples.count)
            peakSpeed = max(peakSpeed, windowAverage)
        }

        return peakSpeed
    }
}

/// 纯逻辑定位脏点过滤、速度平滑与有效行驶里程累加器。
/// 支持脱离 CoreLocation 硬件独立进行确定性单元测试。
nonisolated struct LocationTelemetryProcessor: Sendable {
    let configuration: LocationFilterConfiguration

    private(set) var lastAcceptedSample: LocationTelemetrySample?
    private(set) var smoothedSpeed: Double = 0
    private(set) var maxSpeed: Double = 0
    private(set) var totalDistance: Double = 0
    private(set) var isMoving: Bool = false
    /// 是否已完成起步静止破冰确认（未破冰前严格锁定速度 0.0、冻结里程与极速）。
    private(set) var hasBrokenOutFromStart: Bool = false
    /// 起步阶段建立的空间起点锚点。
    private(set) var startAnchorSample: LocationTelemetrySample?
    /// 当前会话允许接收的最小定位时间戳（拦截早于开骑/恢复时刻的系统缓存旧定位）。
    private(set) var minimumAcceptedTimestamp: Date?

    private var speedKalmanFilter = AdaptiveSpeedKalmanFilter()
    private var peakSpeedTracker = PeakSpeedTracker()
    private var stationaryAnchorSample: LocationTelemetrySample?
    private var lastDistanceSample: LocationTelemetrySample?
    private var pendingRelocationSamples: [LocationTelemetrySample] = []
    private var consecutiveLaunchSamples: Int = 0
    private var lastLaunchAnchorDistance: Double = 0
    private var launchPathDistance: Double = 0

    init(configuration: LocationFilterConfiguration = .default) {
        self.configuration = configuration
    }

    /// 重置所有滤波与里程累计状态；可指定会话起始时刻以严格拦截系统缓存旧定位。
    mutating func reset(minimumTimestamp: Date? = nil) {
        lastAcceptedSample = nil
        smoothedSpeed = 0
        maxSpeed = 0
        totalDistance = 0
        isMoving = false
        hasBrokenOutFromStart = false
        startAnchorSample = nil
        minimumAcceptedTimestamp = minimumTimestamp
        speedKalmanFilter.reset()
        peakSpeedTracker.reset()
        stationaryAnchorSample = nil
        lastDistanceSample = nil
        pendingRelocationSamples.removeAll()
        consecutiveLaunchSamples = 0
        lastLaunchAnchorDistance = 0
        launchPathDistance = 0
    }

    /// 断点恢复时同步起步破冰状态与最小允许时间戳。
    mutating func restoreBreakoutState(
        hasBrokenOut: Bool,
        minimumTimestamp: Date? = nil
    ) {
        hasBrokenOutFromStart = hasBrokenOut
        if let minimumTimestamp {
            minimumAcceptedTimestamp = minimumTimestamp
        }
        consecutiveLaunchSamples = 0
        lastLaunchAnchorDistance = 0
        launchPathDistance = 0
    }

    /// 暂停（`autoPaused` / `manualPaused`）恢复首拍重锚定：
    /// 清空暂停前的坐标锚点与速度滤波器惯性，保留已累计总里程、历史极速与起步破冰状态，
    /// 彻底防止暂停期间的步行位移或大时间间隔注入骑行里程与速度脉冲。
    mutating func reanchor(
        at sample: LocationTelemetrySample? = nil,
        initialSpeed: Double? = nil,
        minimumTimestamp: Date? = nil
    ) {
        pendingRelocationSamples.removeAll()
        peakSpeedTracker.clearWindow()
        lastAcceptedSample = sample
        stationaryAnchorSample = sample
        lastDistanceSample = sample
        if !hasBrokenOutFromStart {
            startAnchorSample = sample
            consecutiveLaunchSamples = 0
            lastLaunchAnchorDistance = 0
            launchPathDistance = 0
        }
        if let minimumTimestamp {
            minimumAcceptedTimestamp = minimumTimestamp
        }

        if hasBrokenOutFromStart,
           let initialSpeed,
           initialSpeed.isFinite,
           initialSpeed >= configuration.stationarySpeedThreshold {
            isMoving = true
            smoothedSpeed = initialSpeed
            speedKalmanFilter.reset(initialSpeed: initialSpeed)
        } else {
            isMoving = false
            smoothedSpeed = 0
            speedKalmanFilter.reset(initialSpeed: 0)
        }
    }

    /// 处理单个定位遥测样本。
    /// - Parameters:
    ///   - sample: 待处理的原始定位遥测样本。
    ///   - receivedAt: 样本到达的当前系统时间；传入非 nil 时校验 `maxSampleAge`（超过 5 秒丢弃），
    ///                 为 nil 时跳过墙钟过期校验以便确定性回放测试。
    ///   - cadenceRPM: 可选当前在线踏频传感器读数（RPM）；在起步破冰阶段有效踩踏（>= 25 RPM）叠加合理位移时加速确认起步。
    @discardableResult
    mutating func process(
        _ sample: LocationTelemetrySample,
        receivedAt: Date? = nil,
        cadenceRPM: Int? = nil
    ) -> LocationProcessingResult {
        if let minimumAcceptedTimestamp,
           sample.timestamp.timeIntervalSince(minimumAcceptedTimestamp) < -configuration.startupTimestampTolerance {
            return rejectedResult(for: sample, reason: .staleTimestamp)
        }

        if let receivedAt,
           receivedAt.timeIntervalSince(sample.timestamp) > configuration.maxSampleAge {
            return rejectedResult(for: sample, reason: .staleTimestamp)
        }

        guard Self.hasValidCoordinates(sample) else {
            return rejectedResult(for: sample, reason: .invalidCoordinates)
        }

        guard sample.horizontalAccuracy.isFinite,
              sample.horizontalAccuracy >= 0,
              sample.horizontalAccuracy <= configuration.maxHorizontalAccuracy else {
            return rejectedResult(for: sample, reason: .poorHorizontalAccuracy)
        }

        let dopplerValid = sample.dopplerSpeed.isFinite && sample.dopplerSpeed >= 0
        if dopplerValid, sample.dopplerSpeed > configuration.maxValidSpeed {
            return rejectedResult(for: sample, reason: .speedJumpExceeded)
        }

        guard let previous = lastAcceptedSample else {
            acceptInitialSample(sample, dopplerValid: dopplerValid)
            return acceptedResult(for: sample, distanceDelta: 0)
        }

        let dt = sample.timestamp.timeIntervalSince(previous.timestamp)
        guard dt > 0 else {
            return rejectedResult(for: sample, reason: .nonMonotonicTimestamp)
        }

        let stepDistance = Self.horizontalDistance(from: previous, to: sample)
        let derivedSpeed = stepDistance / dt

        if isJumpSpike(derivedSpeed: derivedSpeed, sample: sample, dopplerValid: dopplerValid) {
            if attemptRelocationRecovery(with: sample, dopplerValid: dopplerValid) {
                return acceptedResult(for: sample, distanceDelta: 0)
            }
            return rejectedResult(for: sample, reason: .speedJumpExceeded)
        }

        pendingRelocationSamples.removeAll()

        var didJustBreakOutFromStart = false
        if !hasBrokenOutFromStart {
            let launchAnchor = startAnchorSample ?? previous
            let brokeOut = evaluateLaunchBreakout(
                sample: sample,
                previous: previous,
                anchor: launchAnchor,
                dt: dt,
                stepDistance: stepDistance,
                derivedSpeed: derivedSpeed,
                dopplerValid: dopplerValid,
                cadenceRPM: cadenceRPM
            )
            lastAcceptedSample = sample
            if !brokeOut {
                isMoving = false
                smoothedSpeed = 0
                speedKalmanFilter.reset(initialSpeed: 0)
                return acceptedResult(for: sample, distanceDelta: 0)
            }
            hasBrokenOutFromStart = true
            didJustBreakOutFromStart = true
            consecutiveLaunchSamples = 0
            lastLaunchAnchorDistance = 0
            launchPathDistance = 0
        } else {
            lastAcceptedSample = sample
        }

        let rawSpeed = dopplerValid ? sample.dopplerSpeed : derivedSpeed
        let anchor = stationaryAnchorSample ?? previous
        let distanceFromAnchor = Self.horizontalDistance(from: anchor, to: sample)
        let effectiveJitterRadius = max(
            configuration.stationaryJitterRadius,
            min(sample.horizontalAccuracy, 10.0)
        )

        // 瞬时速度低于静止阈值（默认 0.5 m/s）时直接判定静止，避免等红灯期间 GPS 漂移偷加“幽灵里程”
        let rawIsMoving: Bool
        if dopplerValid {
            rawIsMoving = sample.dopplerSpeed >= configuration.stationarySpeedThreshold
        } else if derivedSpeed < configuration.stationarySpeedThreshold {
            rawIsMoving = false
        } else {
            let reliableDerivedThreshold = max(configuration.stationarySpeedThreshold, 1.0)
            rawIsMoving = derivedSpeed >= reliableDerivedThreshold
                || distanceFromAnchor >= effectiveJitterRadius
                || (isMoving && stepDistance > 0.25)
        }

        if didJustBreakOutFromStart {
            // 破冰瞬间以位移衍生速度与多普勒速度交叉验证的保守值初始化卡尔曼状态，
            // 既杜绝单点多普勒虚高毛刺，又保证 2~3 秒破冰后立即自然流畅跟上真实骑行速度。
            let verifiedLaunchSpeed = dopplerValid
                ? min(sample.dopplerSpeed, derivedSpeed)
                : derivedSpeed
            let clampedLaunchSpeed = max(0, min(verifiedLaunchSpeed, configuration.maxValidSpeed))
            speedKalmanFilter.reset(initialSpeed: clampedLaunchSpeed)
            smoothedSpeed = clampedLaunchSpeed
        } else {
            updateSmoothedSpeed(
                rawSpeed: rawSpeed,
                isRawMoving: rawIsMoving,
                speedAccuracy: sample.speedAccuracy,
                useSpeedAccuracy: dopplerValid,
                dt: dt
            )
        }

        // 当瞬时速度或平滑速度任一 < 0.5 m/s（触发自动暂停前的停稳期）时，冻结有效移动里程累加
        let effectivelyMoving = rawIsMoving && smoothedSpeed >= configuration.stationarySpeedThreshold
        if !effectivelyMoving && smoothedSpeed < configuration.stationarySpeedThreshold {
            // 已判定静止冻结态且平滑速度处于 < 0.5 m/s 静止死区时，输出给 UI 的速度干净归零为 0.0
            smoothedSpeed = 0
            if !isMoving {
                speedKalmanFilter.reset(initialSpeed: 0)
            }
        }
        let distanceDelta = updateMovementAndDistance(
            for: sample,
            anchor: anchor,
            dt: dt,
            effectivelyMoving: effectivelyMoving
        )

        if isMoving {
            if dt > configuration.maxSampleAge {
                peakSpeedTracker.clearWindow()
            }
            maxSpeed = peakSpeedTracker.record(speed: smoothedSpeed, at: sample.timestamp)
        }

        return acceptedResult(for: sample, distanceDelta: distanceDelta)
    }

    /// 计算两经纬度样本间的 WGS-84 地表水平距离（米）。
    static func horizontalDistance(
        from start: LocationTelemetrySample,
        to end: LocationTelemetrySample
    ) -> Double {
        let startLocation = CLLocation(latitude: start.latitude, longitude: start.longitude)
        let endLocation = CLLocation(latitude: end.latitude, longitude: end.longitude)
        return max(0, startLocation.distance(from: endLocation))
    }

    // MARK: - 内部过滤与平滑逻辑

    private static func hasValidCoordinates(_ sample: LocationTelemetrySample) -> Bool {
        sample.latitude.isFinite
            && sample.longitude.isFinite
            && abs(sample.latitude) <= 90.0
            && abs(sample.longitude) <= 180.0
    }

    private func isJumpSpike(
        derivedSpeed: Double,
        sample: LocationTelemetrySample,
        dopplerValid: Bool
    ) -> Bool {
        if !derivedSpeed.isFinite || derivedSpeed > configuration.maxValidSpeed {
            return true
        }
        if dopplerValid {
            let contradictionLimit = max(
                configuration.dopplerSpikeDerivedSpeedLimit,
                sample.dopplerSpeed * 2.5 + 8.0
            )
            if derivedSpeed > contradictionLimit {
                return true
            }
        }
        return false
    }

    private mutating func attemptRelocationRecovery(
        with sample: LocationTelemetrySample,
        dopplerValid: Bool
    ) -> Bool {
        if let lastPending = pendingRelocationSamples.last {
            let pendingDt = sample.timestamp.timeIntervalSince(lastPending.timestamp)
            if pendingDt > 0 {
                let pendingDist = Self.horizontalDistance(from: lastPending, to: sample)
                let pendingSpeed = pendingDist / pendingDt
                if !isJumpSpike(derivedSpeed: pendingSpeed, sample: sample, dopplerValid: dopplerValid) {
                    pendingRelocationSamples.append(sample)
                } else {
                    pendingRelocationSamples = [sample]
                }
            } else {
                pendingRelocationSamples = [sample]
            }
        } else {
            pendingRelocationSamples = [sample]
        }

        guard pendingRelocationSamples.count >= configuration.relocationConfirmationCount else {
            return false
        }

        let relocationSpan = pendingRelocationSamples.first.map {
            Self.horizontalDistance(from: $0, to: sample)
        } ?? 0
        let breakoutDistance = max(
            configuration.launchBreakoutMinDistance,
            sample.horizontalAccuracy * configuration.launchBreakoutAccuracyFactor
        )
        let relocationConfirmsMovement = hasBrokenOutFromStart
            || (relocationSpan >= breakoutDistance
                && (!dopplerValid || sample.dopplerSpeed >= configuration.stationarySpeedThreshold))

        pendingRelocationSamples.removeAll()
        lastAcceptedSample = sample
        stationaryAnchorSample = sample
        lastDistanceSample = sample
        consecutiveLaunchSamples = 0
        lastLaunchAnchorDistance = 0
        launchPathDistance = 0

        if relocationConfirmsMovement {
            hasBrokenOutFromStart = true
            if dopplerValid, sample.dopplerSpeed >= configuration.stationarySpeedThreshold {
                isMoving = true
                smoothedSpeed = sample.dopplerSpeed
                speedKalmanFilter.reset(initialSpeed: sample.dopplerSpeed)
            } else {
                isMoving = false
                smoothedSpeed = 0
                speedKalmanFilter.reset(initialSpeed: 0)
            }
        } else {
            // 尚未破冰且重锚点群本身无显著前向位移：仅重置空间起点锚点，速度严格锁 0
            startAnchorSample = sample
            isMoving = false
            smoothedSpeed = 0
            speedKalmanFilter.reset(initialSpeed: 0)
        }
        return true
    }

    private mutating func acceptInitialSample(
        _ sample: LocationTelemetrySample,
        dopplerValid: Bool
    ) {
        pendingRelocationSamples.removeAll()
        lastAcceptedSample = sample
        stationaryAnchorSample = sample
        lastDistanceSample = sample
        consecutiveLaunchSamples = 0
        lastLaunchAnchorDistance = 0
        launchPathDistance = 0

        if !hasBrokenOutFromStart {
            // 起步首包严格仅建立空间起点锚点，绝不采用首包噪声多普勒速度起跳
            startAnchorSample = sample
            isMoving = false
            smoothedSpeed = 0
            speedKalmanFilter.reset(initialSpeed: 0)
            return
        }

        // 已破冰后的手动暂停恢复首拍重锚：允许承接有效骑行速度，但距离增量为 0
        if dopplerValid, sample.dopplerSpeed >= configuration.stationarySpeedThreshold {
            isMoving = true
            smoothedSpeed = sample.dopplerSpeed
            speedKalmanFilter.reset(initialSpeed: sample.dopplerSpeed)
        } else {
            isMoving = false
            smoothedSpeed = 0
            speedKalmanFilter.reset(initialSpeed: 0)
        }
    }

    /// 评估起步静止破冰条件（Stationary Launch Breakout）：
    /// - 常规 GPS：相对起点锚点净位移 >= `max(8.0m, horizontalAccuracy * 0.65)` 且连续 >= 2 拍前向自洽移动；
    /// - 踏频加速：已连接踏频器且有效踩踏 >= 25 RPM，叠加合理位移 >= `max(4.0m, horizontalAccuracy * 0.40)` 且速度自洽；
    /// - 稀疏高置信：单拍间隔 >= 2.0s 且净位移 >= `max(16.0m, 2 * breakoutDistance)` 且衍生速度与多普勒速度高度一致。
    private mutating func evaluateLaunchBreakout(
        sample: LocationTelemetrySample,
        previous: LocationTelemetrySample,
        anchor: LocationTelemetrySample,
        dt: TimeInterval,
        stepDistance: Double,
        derivedSpeed: Double,
        dopplerValid: Bool,
        cadenceRPM: Int?
    ) -> Bool {
        let distanceFromStart = Self.horizontalDistance(from: anchor, to: sample)
        let breakoutDistance = max(
            configuration.launchBreakoutMinDistance,
            sample.horizontalAccuracy * configuration.launchBreakoutAccuracyFactor
        )

        let stepMovingConsistent: Bool
        if dopplerValid {
            stepMovingConsistent = stepDistance > configuration.launchBreakoutMinStepDistance
                && derivedSpeed >= configuration.stationarySpeedThreshold
                && sample.dopplerSpeed >= configuration.stationarySpeedThreshold
        } else {
            let reliableDerivedThreshold = max(configuration.stationarySpeedThreshold, 1.0)
            stepMovingConsistent = stepDistance > configuration.launchBreakoutMinStepDistance
                && derivedSpeed >= reliableDerivedThreshold
        }

        let isForwardFromAnchor = Self.isAdvancingForward(
            anchor: anchor,
            previous: previous,
            current: sample,
            previousDistanceFromAnchor: lastLaunchAnchorDistance,
            currentDistanceFromAnchor: distanceFromStart
        )

        if stepMovingConsistent && isForwardFromAnchor {
            let candidatePath = launchPathDistance + stepDistance
            if distanceFromStart >= candidatePath * configuration.launchBreakoutPathStraightnessRatio {
                consecutiveLaunchSamples += 1
                launchPathDistance = candidatePath
                lastLaunchAnchorDistance = distanceFromStart
            } else {
                consecutiveLaunchSamples = 0
                launchPathDistance = 0
                lastLaunchAnchorDistance = distanceFromStart
            }
        } else {
            consecutiveLaunchSamples = 0
            launchPathDistance = 0
            lastLaunchAnchorDistance = distanceFromStart
        }

        // 1. 常规 GPS 连续前向破冰
        if stepMovingConsistent
            && distanceFromStart >= breakoutDistance
            && consecutiveLaunchSamples >= configuration.launchBreakoutConfirmationCount {
            return true
        }

        // 2. 已连接踏频传感器且有效踩踏 (>= 30 RPM) 叠加合理位移加速破冰
        if let cadenceRPM,
           cadenceRPM >= configuration.launchBreakoutCadenceThresholdRPM,
           stepMovingConsistent {
            let cadenceDistanceThreshold = max(
                configuration.launchBreakoutCadenceMinDistance,
                sample.horizontalAccuracy * configuration.launchBreakoutCadenceAccuracyFactor
            )
            if distanceFromStart >= cadenceDistanceThreshold {
                return true
            }
        }

        // 3. 稀疏 GPS 大时间步高置信远距破冰（防止稀疏采样起步卡顿）
        if stepMovingConsistent,
           dt >= configuration.sparseLaunchBreakoutMinDeltaTime,
           distanceFromStart >= max(
               configuration.sparseLaunchBreakoutMinDistance,
               breakoutDistance * configuration.sparseLaunchBreakoutDistanceMultiplier
           ) {
            let speedConsistentWithDoppler = !dopplerValid
                || abs(derivedSpeed - sample.dopplerSpeed) <= max(
                    configuration.sparseLaunchBreakoutSpeedToleranceFloor,
                    derivedSpeed * configuration.sparseLaunchBreakoutSpeedToleranceRatio
                )
            if speedConsistentWithDoppler {
                return true
            }
        }

        return false
    }

    /// 检查当前步是否相对起点锚点保持前向推进（屏蔽原地 ±5~8m 来回折返锯齿漂移）。
    private static func isAdvancingForward(
        anchor: LocationTelemetrySample,
        previous: LocationTelemetrySample,
        current: LocationTelemetrySample,
        previousDistanceFromAnchor: Double,
        currentDistanceFromAnchor: Double
    ) -> Bool {
        guard currentDistanceFromAnchor > previousDistanceFromAnchor + 0.5 else {
            return false
        }
        if previous == anchor {
            return true
        }
        let cosLat = cos(anchor.latitude * .pi / 180.0)
        let prevX = (previous.longitude - anchor.longitude) * cosLat
        let prevY = previous.latitude - anchor.latitude
        let stepX = (current.longitude - previous.longitude) * cosLat
        let stepY = current.latitude - previous.latitude
        let dotProduct = prevX * stepX + prevY * stepY
        return dotProduct > 0
    }

    private mutating func updateMovementAndDistance(
        for sample: LocationTelemetrySample,
        anchor: LocationTelemetrySample,
        dt: TimeInterval,
        effectivelyMoving: Bool
    ) -> Double {
        if effectivelyMoving {
            let referenceForDistance = isMoving ? (lastDistanceSample ?? anchor) : anchor
            let delta = Self.horizontalDistance(from: referenceForDistance, to: sample)
            // 仅当位移未超过由最大速度决定的合理距离上限时计入累计里程（破冰补齐起点位移时按跨度时长校验）
            let elapsedFromReference = sample.timestamp.timeIntervalSince(referenceForDistance.timestamp)
            let effectiveDt = elapsedFromReference.isFinite ? max(dt, elapsedFromReference) : dt
            let maxReasonableDelta = configuration.maxValidSpeed * max(effectiveDt, 1.0)
            let validDelta = delta <= maxReasonableDelta ? delta : 0
            totalDistance += validDelta
            lastDistanceSample = sample
            stationaryAnchorSample = sample
            isMoving = true
            return validDelta
        } else {
            if isMoving {
                // 刚进入静止，锁存当前点作为静止锚点以屏蔽后续漂移
                stationaryAnchorSample = lastDistanceSample ?? sample
            }
            isMoving = false
            return 0
        }
    }

    private mutating func updateSmoothedSpeed(
        rawSpeed: Double,
        isRawMoving: Bool,
        speedAccuracy: Double,
        useSpeedAccuracy: Bool,
        dt: TimeInterval
    ) {
        let targetSpeed = isRawMoving ? max(0, rawSpeed) : 0
        if dt > configuration.maxSampleAge {
            speedKalmanFilter.reset(initialSpeed: targetSpeed)
            smoothedSpeed = targetSpeed
        } else {
            smoothedSpeed = speedKalmanFilter.update(
                measurement: targetSpeed,
                speedAccuracy: isRawMoving ? speedAccuracy : 0.2,
                dt: dt,
                useAccuracy: isRawMoving ? useSpeedAccuracy : true
            )
        }

        let zeroSnapThreshold = max(
            configuration.stationaryZeroSnapThreshold,
            configuration.stationarySpeedThreshold
        )
        if !isRawMoving && smoothedSpeed < zeroSnapThreshold {
            smoothedSpeed = 0
            speedKalmanFilter.reset(initialSpeed: 0)
        } else if smoothedSpeed < 0 {
            smoothedSpeed = 0
            speedKalmanFilter.reset(initialSpeed: 0)
        }
    }

    private func acceptedResult(
        for sample: LocationTelemetrySample,
        distanceDelta: Double
    ) -> LocationProcessingResult {
        LocationProcessingResult(
            accepted: true,
            rejectionReason: nil,
            sample: sample,
            smoothedSpeed: smoothedSpeed,
            distanceDelta: distanceDelta,
            totalDistance: totalDistance,
            isMoving: isMoving
        )
    }

    private func rejectedResult(
        for sample: LocationTelemetrySample,
        reason: LocationRejectionReason
    ) -> LocationProcessingResult {
        LocationProcessingResult(
            accepted: false,
            rejectionReason: reason,
            sample: sample,
            smoothedSpeed: smoothedSpeed,
            distanceDelta: 0,
            totalDistance: totalDistance,
            isMoving: isMoving
        )
    }
}

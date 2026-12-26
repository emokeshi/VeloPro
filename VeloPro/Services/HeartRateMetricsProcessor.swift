//
//  HeartRateMetricsProcessor.swift
//  VeloPro
//

import Foundation

/// 实时心率信号状态。
nonisolated enum HeartRateSignalStatus: String, Sendable, Equatable {
    /// 尚未收到有效心率样本。
    case noSignal
    /// 正在正常接收心率样本（未超过超时阈值）。
    case active
    /// 超过设定阈值（默认 15 秒）未收到新心率样本，判定为信号过期/断流。
    case stale
}

/// 心率统计与信号断流检测配置参数。
nonisolated struct HeartRateMetricsConfiguration: Sendable, Equatable {
    /// 最大心率（bpm），用于划分 Z1~Z5 训练区间。
    var maxHeartRate: Int
    /// 静息心率（bpm），用于 Karvonen 储备心率法划分 Z1~Z5 训练区间。
    var restingHeartRate: Int
    /// 心率信号超时/摘下判定阈值（秒，默认 15 秒）。
    var signalTimeoutSeconds: TimeInterval
    /// 有效心率下限（bpm）。
    var minValidHeartRate: Int
    /// 有效心率上限（bpm）。
    var maxValidHeartRate: Int
    /// 单段有效连续区间（严格处于 `signalTimeoutSeconds` 内）允许累计的封顶时长（秒）；绝不越过 `signalTimeoutSeconds` 放行断流/暂停空窗。
    var maxAccumulationIntervalSeconds: TimeInterval?

    static let `default` = HeartRateMetricsConfiguration()

    init(
        maxHeartRate: Int = RideSettings.default.maxHeartRate,
        restingHeartRate: Int = RideSettings.default.restingHeartRate,
        signalTimeoutSeconds: TimeInterval = PhysiologyBounds.liveHeartRateSignalTimeoutSeconds,
        minValidHeartRate: Int = PhysiologyBounds.validHeartRateSampleRange.lowerBound,
        maxValidHeartRate: Int = PhysiologyBounds.validHeartRateSampleRange.upperBound,
        maxAccumulationIntervalSeconds: TimeInterval? = nil
    ) {
        let canonical = PhysiologyBounds.canonicalHeartRateBounds(
            maxHeartRate: maxHeartRate,
            restingHeartRate: restingHeartRate
        )
        self.maxHeartRate = canonical.maxHeartRate
        self.restingHeartRate = canonical.restingHeartRate
        self.signalTimeoutSeconds = max(1.0, signalTimeoutSeconds)
        self.minValidHeartRate = max(1, minValidHeartRate)
        self.maxValidHeartRate = max(self.minValidHeartRate, maxValidHeartRate)
        self.maxAccumulationIntervalSeconds = maxAccumulationIntervalSeconds.map { max(1.0, $0) }
    }

    init(
        settings: RideSettings,
        signalTimeoutSeconds: TimeInterval = PhysiologyBounds.liveHeartRateSignalTimeoutSeconds,
        minValidHeartRate: Int = PhysiologyBounds.validHeartRateSampleRange.lowerBound,
        maxValidHeartRate: Int = PhysiologyBounds.validHeartRateSampleRange.upperBound,
        maxAccumulationIntervalSeconds: TimeInterval? = nil
    ) {
        self.init(
            maxHeartRate: settings.maxHeartRate,
            restingHeartRate: settings.restingHeartRate,
            signalTimeoutSeconds: signalTimeoutSeconds,
            minValidHeartRate: minValidHeartRate,
            maxValidHeartRate: maxValidHeartRate,
            maxAccumulationIntervalSeconds: maxAccumulationIntervalSeconds
        )
    }
}

/// 心率统计处理器输出快照。
nonisolated struct HeartRateMetricsSnapshot: Sendable, Equatable {
    /// 当前可展示的实时心率（bpm）；无信号或信号已过期断流时为 `nil`。
    let currentHeartRate: Int?
    /// 最近一次收到的有效心率样本值（即使当前已断流仍保留用于参考）。
    let lastReceivedHeartRate: Int?
    /// 最近一次有效心率采样时间戳。
    let lastHeartRateTimestamp: Date?
    /// 当前心率信号状态。
    let signalStatus: HeartRateSignalStatus
    /// 时间加权平均心率（bpm）。
    let averageHeartRate: Int?
    /// 全程最大心率（bpm）。
    let maxHeartRate: Int?
    /// Z1~Z5 各区间累计耗时（秒）。
    let zoneSeconds: [HeartRateZone: TimeInterval]
    /// 有效心率覆盖总时长（秒，与各区间耗时总和一致）。
    let effectiveDuration: TimeInterval

    /// 是否处于过期/断流状态。
    var isSignalStale: Bool {
        signalStatus == .stale
    }

    /// 持久化使用的字符串键区间耗时分布（`"Z1"`...`"Z5"`）。
    var rawZoneSeconds: [String: TimeInterval] {
        var encoded = HeartRateZone.zeroRawDistribution
        for zone in HeartRateZone.allCases {
            encoded[zone.rawValue] = zoneSeconds[zone] ?? 0
        }
        return encoded
    }
}

/// 心率累计统计断点快照（用于崩溃热恢复）。
nonisolated struct HeartRateCheckpointStats: Codable, Sendable, Equatable {
    let lastReceivedHeartRate: Int?
    let lastHeartRateTimestamp: Date?
    let maxHeartRate: Int?
    let zoneSeconds: [String: TimeInterval]
    let effectiveDuration: TimeInterval
    let weightedHeartRateSum: Double
    let fallbackSampleSum: Double
    let fallbackSampleCount: Int

    static let empty = HeartRateCheckpointStats(
        lastReceivedHeartRate: nil,
        lastHeartRateTimestamp: nil,
        maxHeartRate: nil,
        zoneSeconds: [:],
        effectiveDuration: 0,
        weightedHeartRateSum: 0,
        fallbackSampleSum: 0,
        fallbackSampleCount: 0
    )

    var averageHeartRate: Int? {
        if effectiveDuration > 0 {
            return Int((weightedHeartRateSum / effectiveDuration).rounded())
        }
        if fallbackSampleCount > 0 {
            return Int((fallbackSampleSum / Double(fallbackSampleCount)).rounded())
        }
        return nil
    }
}

/// 纯逻辑心率统计引擎：负责时间加权平均心率、最大心率、Z1~Z5 区间耗时累计、光学心率单点毛刺过滤及 15 秒断流检测。
/// 支持脱离 HealthKit 硬件独立进行确定性单元测试。
nonisolated struct HeartRateMetricsProcessor: Sendable {
    /// 光学心率孤立单点跳变判定阈值（bpm）：前后双侧均骤升或骤降 >= 40 bpm 视为瞬态光电干扰毛刺。
    static let isolatedSpikeJumpThresholdBpm: Int = 40
    /// 孤立单点跳变判定的单侧最大采样间隔（秒）。
    static let isolatedSpikeMaxSideGapSeconds: TimeInterval = 30.0
    /// 首尾孤立极端毛刺判定阈值（bpm）。
    static let isolatedEndpointSpikeThresholdBpm: Int = 45

    private struct PendingSpikeCandidate: Sendable {
        let heartRate: Int
        let timestamp: Date
    }

    private(set) var configuration: HeartRateMetricsConfiguration
    private var cachedZoneBoundaries: (z2Lower: Int, z3Lower: Int, z4Lower: Int, z5Lower: Int)

    private(set) var lastReceivedHeartRate: Int?
    private(set) var lastHeartRateTimestamp: Date?
    private(set) var signalStatus: HeartRateSignalStatus = .noSignal
    private(set) var maxHeartRate: Int?
    private(set) var zoneSeconds: [HeartRateZone: TimeInterval] = HeartRateZone.zeroDistribution
    private(set) var effectiveDuration: TimeInterval = 0
    private(set) var isPaused: Bool = false

    private var weightedHeartRateSum: Double = 0
    private var fallbackSampleSum: Double = 0
    private var fallbackSampleCount: Int = 0
    private var openIntervalHeartRate: Int?
    private var openIntervalStartTimestamp: Date?
    private var pendingSpikeCandidate: PendingSpikeCandidate?

    /// 当前可展示的实时心率（断流或无信号时为 `nil`）。
    var currentHeartRate: Int? {
        guard signalStatus == .active else { return nil }
        return lastReceivedHeartRate
    }

    /// 是否处于信号过期/断流状态。
    var isSignalStale: Bool {
        signalStatus == .stale
    }

    /// 时间加权平均心率（bpm）。
    /// 存在有效时间区间时严格按 $\sum (\text{HR}_i \cdot \Delta t_i) / \sum \Delta t_i$ 计算；
    /// 仅收到单个孤立样本时返回其本身（或多个孤立样本的兜底均值）。
    var averageHeartRate: Int? {
        if effectiveDuration > 0 {
            return Int((weightedHeartRateSum / effectiveDuration).rounded())
        }
        if fallbackSampleCount > 0 {
            return Int((fallbackSampleSum / Double(fallbackSampleCount)).rounded())
        }
        return nil
    }

    init(configuration: HeartRateMetricsConfiguration = .default) {
        self.configuration = configuration
        self.cachedZoneBoundaries = RideSettings.heartRateZoneBoundaries(
            maxHeartRate: configuration.maxHeartRate,
            restingHeartRate: configuration.restingHeartRate
        )
    }

    init(
        settings: RideSettings,
        signalTimeoutSeconds: TimeInterval = PhysiologyBounds.liveHeartRateSignalTimeoutSeconds,
        maxAccumulationIntervalSeconds: TimeInterval? = nil
    ) {
        let resolvedConfig = HeartRateMetricsConfiguration(
            settings: settings,
            signalTimeoutSeconds: signalTimeoutSeconds,
            maxAccumulationIntervalSeconds: maxAccumulationIntervalSeconds
        )
        self.configuration = resolvedConfig
        self.cachedZoneBoundaries = RideSettings.heartRateZoneBoundaries(
            maxHeartRate: resolvedConfig.maxHeartRate,
            restingHeartRate: resolvedConfig.restingHeartRate
        )
    }

    /// 动态同步完整心率设置（同时更新最大心率与静息心率，不影响已累计的历史区间时长，对后续累计立即生效）。
    mutating func updateSettings(_ settings: RideSettings) {
        let canonical = PhysiologyBounds.canonicalHeartRateBounds(
            maxHeartRate: settings.maxHeartRate,
            restingHeartRate: settings.restingHeartRate
        )
        configuration.maxHeartRate = canonical.maxHeartRate
        configuration.restingHeartRate = canonical.restingHeartRate
        cachedZoneBoundaries = RideSettings.heartRateZoneBoundaries(
            maxHeartRate: canonical.maxHeartRate,
            restingHeartRate: canonical.restingHeartRate
        )
    }

    /// 重置全部心率统计与断流状态。
    mutating func reset() {
        lastReceivedHeartRate = nil
        lastHeartRateTimestamp = nil
        signalStatus = .noSignal
        maxHeartRate = nil
        zoneSeconds = HeartRateZone.zeroDistribution
        effectiveDuration = 0
        isPaused = false
        weightedHeartRateSum = 0
        fallbackSampleSum = 0
        fallbackSampleCount = 0
        openIntervalHeartRate = nil
        openIntervalStartTimestamp = nil
        pendingSpikeCandidate = nil
    }

    /// 判定中间点 `curr` 是否为光学心率传感器的孤立单点毛刺（双侧均骤升或骤降 >= 40 bpm 且相邻时间间隔 <= 30 秒）。
    static func isIsolatedSpike(
        prev: Double,
        curr: Double,
        next: Double,
        dtLeft: TimeInterval,
        dtRight: TimeInterval
    ) -> Bool {
        guard prev.isFinite, curr.isFinite, next.isFinite,
              dtLeft.isFinite, dtRight.isFinite,
              dtLeft > 0, dtLeft <= isolatedSpikeMaxSideGapSeconds,
              dtRight > 0, dtRight <= isolatedSpikeMaxSideGapSeconds else {
            return false
        }
        let threshold = Double(isolatedSpikeJumpThresholdBpm)
        let upwardSpike = (curr - prev) >= threshold && (curr - next) >= threshold
        let downwardSpike = (prev - curr) >= threshold && (next - curr) >= threshold
        return upwardSpike || downwardSpike
    }

    /// 离线/批量清洗心率样本序列中的孤立单点光学毛刺（如 `130 -> 195 -> 130`），用相邻有效样本时间线性插值替代。
    /// 保留真实持续冲刺与稀疏长间隔（> 30s）的合法生理心率爬升。
    static func despikeSamples(
        _ samples: [(timestamp: Date, bpm: Double)]
    ) -> [(timestamp: Date, bpm: Double)] {
        guard samples.count >= 3 else { return samples }
        var result = samples

        // 1. 内部孤立单点毛刺检测与线性插值替代
        for idx in 1..<(samples.count - 1) {
            let left = result[idx - 1]
            let curr = samples[idx]
            let right = samples[idx + 1]
            let dtLeft = curr.timestamp.timeIntervalSince(left.timestamp)
            let dtRight = right.timestamp.timeIntervalSince(curr.timestamp)

            if isIsolatedSpike(
                prev: left.bpm,
                curr: curr.bpm,
                next: right.bpm,
                dtLeft: dtLeft,
                dtRight: dtRight
            ) {
                let totalDt = dtLeft + dtRight
                let interpolated = totalDt > 1e-6
                    ? (left.bpm + (right.bpm - left.bpm) * (dtLeft / totalDt))
                    : ((left.bpm + right.bpm) * 0.5)
                result[idx] = (timestamp: curr.timestamp, bpm: interpolated)
            }
        }

        // 2. 首尾孤立极端光学毛刺保护（如开表贴合抖动或摘表瞬间跳变）
        let endpointThreshold = Double(isolatedEndpointSpikeThresholdBpm)
        let dt01 = result[1].timestamp.timeIntervalSince(result[0].timestamp)
        let dt12 = result[2].timestamp.timeIntervalSince(result[1].timestamp)
        if dt01 > 0, dt01 <= isolatedSpikeMaxSideGapSeconds,
           dt12 > 0, dt12 <= isolatedSpikeMaxSideGapSeconds,
           abs(result[1].bpm - result[2].bpm) <= 15.0,
           abs(result[0].bpm - result[1].bpm) >= endpointThreshold {
            result[0] = (timestamp: result[0].timestamp, bpm: result[1].bpm)
        }

        let lastIdx = result.count - 1
        let dtLast = result[lastIdx].timestamp.timeIntervalSince(result[lastIdx - 1].timestamp)
        let dtPrev = result[lastIdx - 1].timestamp.timeIntervalSince(result[lastIdx - 2].timestamp)
        if dtLast > 0, dtLast <= isolatedSpikeMaxSideGapSeconds,
           dtPrev > 0, dtPrev <= isolatedSpikeMaxSideGapSeconds,
           abs(result[lastIdx - 1].bpm - result[lastIdx - 2].bpm) <= 15.0,
           abs(result[lastIdx].bpm - result[lastIdx - 1].bpm) >= endpointThreshold {
            result[lastIdx] = (timestamp: result[lastIdx].timestamp, bpm: result[lastIdx - 1].bpm)
        }

        return result
    }

    /// 处理一条来自 HealthKit 会话的实时指标样本。
    /// 若样本仅包含活跃千卡（`heartRate == nil`），不会刷新心率活跃时间戳，仅执行断流超时检查。
    @discardableResult
    mutating func process(_ sample: WorkoutMetricsSample) -> HeartRateMetricsSnapshot {
        if let heartRate = sample.heartRate {
            return process(heartRate: heartRate, at: sample.timestamp)
        }
        return evaluateStaleness(at: sample.timestamp)
    }

    /// 处理一条心率采样数据（内置 1 拍光学心率孤立毛刺确认机制，拦截 `130 -> 195 -> 130` 类单点光电跳变）。
    @discardableResult
    mutating func process(heartRate: Int, at timestamp: Date) -> HeartRateMetricsSnapshot {
        guard isValidHeartRate(heartRate) else {
            return evaluateStaleness(at: timestamp)
        }

        let latestSeenTimestamp = pendingSpikeCandidate?.timestamp ?? lastHeartRateTimestamp
        if let previousTimestamp = latestSeenTimestamp,
           timestamp <= previousTimestamp {
            // 丢弃乱序或重复时间戳样本，避免负时间间隔或重复加权
            return snapshot()
        }

        if !isPaused {
            // 1. 若上一拍存在待确认的大幅跳变候选点，根据当前样本决定丢弃毛刺或补录提交
            if let pending = pendingSpikeCandidate {
                pendingSpikeCandidate = nil
                if let baseHR = openIntervalHeartRate ?? lastReceivedHeartRate,
                   let baseTS = openIntervalStartTimestamp ?? lastHeartRateTimestamp {
                    let dtLeft = pending.timestamp.timeIntervalSince(baseTS)
                    let dtRight = timestamp.timeIntervalSince(pending.timestamp)
                    if Self.isIsolatedSpike(
                        prev: Double(baseHR),
                        curr: Double(pending.heartRate),
                        next: Double(heartRate),
                        dtLeft: dtLeft,
                        dtRight: dtRight
                    ) {
                        // 确认为单点光学毛刺：静默丢弃 pending；若左右单侧均未超时，桥接累计 openHR 覆盖 dtLeft + dtRight 避免丢失整段有效时长
                        if let openHR = openIntervalHeartRate,
                           dtLeft > 0, dtLeft <= configuration.signalTimeoutSeconds,
                           dtRight > 0, dtRight <= configuration.signalTimeoutSeconds {
                            let leftEff = configuration.maxAccumulationIntervalSeconds.map { min(dtLeft, $0) } ?? dtLeft
                            let rightEff = configuration.maxAccumulationIntervalSeconds.map { min(dtRight, $0) } ?? dtRight
                            accumulate(heartRate: openHR, duration: leftEff + rightEff)
                            openIntervalHeartRate = nil
                            openIntervalStartTimestamp = nil
                        }
                        commitActiveSample(heartRate: heartRate, at: timestamp)
                        return snapshot()
                    }
                }
                // 非孤立毛刺（真实冲刺/爬升）：先无损提交 pending，再评估当前样本
                commitActiveSample(heartRate: pending.heartRate, at: pending.timestamp)
            }

            // 2. 检测当前样本是否为相对上一有效点的单步大幅突变（>= 40 bpm 且间隔 <= 30s）
            if let openHR = openIntervalHeartRate,
               let openStart = openIntervalStartTimestamp {
                let dt = timestamp.timeIntervalSince(openStart)
                if dt > 0,
                   dt <= Self.isolatedSpikeMaxSideGapSeconds,
                   abs(heartRate - openHR) >= Self.isolatedSpikeJumpThresholdBpm {
                    pendingSpikeCandidate = PendingSpikeCandidate(heartRate: heartRate, timestamp: timestamp)
                    return snapshot()
                }
            }

            commitActiveSample(heartRate: heartRate, at: timestamp)
            return snapshot()
        }

        pendingSpikeCandidate = nil
        lastReceivedHeartRate = heartRate
        lastHeartRateTimestamp = timestamp
        signalStatus = .active

        return snapshot()
    }

    private mutating func commitActiveSample(heartRate: Int, at timestamp: Date) {
        if let openHR = openIntervalHeartRate,
           let openStart = openIntervalStartTimestamp {
            let dt = timestamp.timeIntervalSince(openStart)
            if dt > 0 && dt <= configuration.signalTimeoutSeconds {
                let effectiveDuration = configuration.maxAccumulationIntervalSeconds.map { min(dt, $0) } ?? dt
                accumulate(heartRate: openHR, duration: effectiveDuration)
            }
        }

        openIntervalHeartRate = heartRate
        openIntervalStartTimestamp = timestamp

        if let currentMax = maxHeartRate {
            maxHeartRate = max(currentMax, heartRate)
        } else {
            maxHeartRate = heartRate
        }

        fallbackSampleSum += Double(heartRate)
        fallbackSampleCount += 1

        lastReceivedHeartRate = heartRate
        lastHeartRateTimestamp = timestamp
        signalStatus = .active
    }

    /// 根据当前时间评估心率信号是否已超时断流（默认超过 15 秒未收到新心率样本；计入在途待确认毛刺候选时间戳避免误判过期）。
    @discardableResult
    mutating func evaluateStaleness(at now: Date) -> HeartRateMetricsSnapshot {
        let latestTimestamp: Date?
        switch (lastHeartRateTimestamp, pendingSpikeCandidate?.timestamp) {
        case let (last?, pending?):
            latestTimestamp = max(last, pending)
        case let (last?, nil):
            latestTimestamp = last
        case let (nil, pending?):
            latestTimestamp = pending
        case (nil, nil):
            latestTimestamp = nil
        }

        guard let latestTimestamp else {
            signalStatus = .noSignal
            return snapshot()
        }

        let elapsedSinceLastSample = now.timeIntervalSince(latestTimestamp)
        if elapsedSinceLastSample > configuration.signalTimeoutSeconds {
            signalStatus = .stale
            // 信号断流后关闭开放区间与未确认毛刺候选，防止后续恢复采样时将断流空窗期计入耗时与均值
            openIntervalHeartRate = nil
            openIntervalStartTimestamp = nil
            pendingSpikeCandidate = nil
        }

        return snapshot()
    }

    /// 暂停骑行统计：结算暂停前未超时的最后一段有效心率区间，暂停期间不再累计区间耗时与均心率。
    @discardableResult
    mutating func pause(at date: Date) -> HeartRateMetricsSnapshot {
        pendingSpikeCandidate = nil
        if !isPaused {
            closeOpenInterval(at: date)
            isPaused = true
        }
        return evaluateStaleness(at: date)
    }

    /// 恢复骑行统计：清空暂停前锚点，下一条有效心率样本作为新的时间加权起点。
    @discardableResult
    mutating func resume(at date: Date) -> HeartRateMetricsSnapshot {
        isPaused = false
        openIntervalHeartRate = nil
        openIntervalStartTimestamp = nil
        pendingSpikeCandidate = nil
        return evaluateStaleness(at: date)
    }

    /// 骑行结束时调用，结算最后一条有效心率样本至结束时刻之间的未超时区间（幂等）。
    @discardableResult
    mutating func finalize(at endDate: Date) -> HeartRateMetricsSnapshot {
        pendingSpikeCandidate = nil
        if !isPaused {
            closeOpenInterval(at: endDate)
        }
        return evaluateStaleness(at: endDate)
    }

    /// 离线/外部导入场景：直接按已知有效时段累计指定心率与持续时长，统一使用 Karvonen HRR 划分区间与时间加权均值。
    mutating func recordActiveInterval(heartRate: Int, duration: TimeInterval) {
        guard isValidHeartRate(heartRate), duration.isFinite, duration > 0 else { return }
        if let currentMax = maxHeartRate {
            maxHeartRate = max(currentMax, heartRate)
        } else {
            maxHeartRate = heartRate
        }
        fallbackSampleSum += Double(heartRate)
        fallbackSampleCount += 1
        accumulate(heartRate: heartRate, duration: duration)
    }

    /// 离线/外部导入场景：登记在有效移动时段内观测到的单点心率样本（确保瞬时峰值心率不因时间细分而遗漏）。
    mutating func recordObservedSample(heartRate: Int) {
        guard isValidHeartRate(heartRate) else { return }
        if let currentMax = maxHeartRate {
            maxHeartRate = max(currentMax, heartRate)
        } else {
            maxHeartRate = heartRate
        }
        fallbackSampleSum += Double(heartRate)
        fallbackSampleCount += 1
    }

    /// 外部导入统一心率统计入口：
    /// 结合骑行真实移动/活跃时段 `activeIntervals` 与原始心率样本序列，
    /// 解决稀疏采样（如手表后台 10~300 秒间隔）被短阈值截断的问题，同时剔除停顿/暂停时段避免静息心率污染区间与均值。
    static func computeImportedMetrics(
        samples: [(timestamp: Date, bpm: Double)],
        activeIntervals: [DateInterval],
        workoutStart: Date,
        workoutEnd: Date,
        settings: RideSettings,
        maxBridgeGapSeconds: TimeInterval = PhysiologyBounds.importedHeartRateMaxBridgeGapSeconds
    ) -> HeartRateMetricsSnapshot {
        let safeEnd = max(workoutStart, workoutEnd)
        let windowStart = workoutStart.addingTimeInterval(-30.0)
        let windowEnd = safeEnd.addingTimeInterval(30.0)

        let rawValid: [(timestamp: Date, bpm: Double)] = samples
            .filter { sample in
                PhysiologyBounds.isValidHeartRateSample(sample.bpm)
                    && sample.timestamp >= windowStart
                    && sample.timestamp <= windowEnd
            }
            .sorted { $0.timestamp < $1.timestamp }

        guard !rawValid.isEmpty else {
            return HeartRateMetricsProcessor(settings: settings).snapshot()
        }

        // 合并完全相同时间戳的重复样本（取均值避免丢失信息）
        var mergedSamples: [(timestamp: Date, bpm: Double)] = []
        mergedSamples.reserveCapacity(rawValid.count)
        var idx = 0
        while idx < rawValid.count {
            let ts = rawValid[idx].timestamp
            var bpmSum = rawValid[idx].bpm
            var count = 1.0
            var next = idx + 1
            while next < rawValid.count && abs(rawValid[next].timestamp.timeIntervalSince(ts)) <= 1e-6 {
                bpmSum += rawValid[next].bpm
                count += 1.0
                next += 1
            }
            mergedSamples.append((timestamp: ts, bpm: bpmSum / count))
            idx = next
        }

        // 清洗光学心率传感器孤立单点毛刺（如 130 -> 195 -> 130），确保均心率、最大心率与 Z1~Z5 区间完全自洽
        let validSamples = despikeSamples(mergedSamples)

        // 计算中位采样间隔，用于确定首尾单侧有效延展时长（兼顾 5~60s 常规采样与 2~5min 手表后台稀疏采样）
        var positiveIntervals: [TimeInterval] = []
        if validSamples.count >= 2 {
            positiveIntervals.reserveCapacity(validSamples.count - 1)
            for i in 1..<validSamples.count {
                let dt = validSamples[i].timestamp.timeIntervalSince(validSamples[i - 1].timestamp)
                if dt > 0 {
                    positiveIntervals.append(dt)
                }
            }
        }
        let typicalInterval: TimeInterval
        if !positiveIntervals.isEmpty {
            let sorted = positiveIntervals.sorted()
            typicalInterval = sorted[sorted.count / 2]
        } else {
            typicalInterval = 30.0
        }
        let edgeCarrySeconds = min(max(typicalInterval * 0.5, 15.0), 180.0)
        let effectiveBridgeGap = max(60.0, maxBridgeGapSeconds)

        // 规范化并合并活跃时段，裁剪至 [workoutStart, safeEnd]
        let clippedIntervals: [DateInterval] = activeIntervals
            .compactMap { interval in
                let start = max(workoutStart, interval.start)
                let end = min(safeEnd, interval.end)
                guard end > start else { return nil }
                return DateInterval(start: start, end: end)
            }
            .sorted { $0.start < $1.start }

        var mergedActive: [DateInterval] = []
        for interval in clippedIntervals {
            if let last = mergedActive.last, interval.start <= last.end {
                mergedActive[mergedActive.count - 1] = DateInterval(
                    start: last.start,
                    end: max(last.end, interval.end)
                )
            } else {
                mergedActive.append(interval)
            }
        }

        func lastSampleIndexAtOrBefore(_ target: Date) -> Int? {
            var low = 0
            var high = validSamples.count - 1
            var result: Int?
            while low <= high {
                let mid = low + (high - low) / 2
                if validSamples[mid].timestamp <= target {
                    result = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            return result
        }

        func firstSampleIndexAtOrAfter(_ target: Date) -> Int? {
            var low = 0
            var high = validSamples.count - 1
            var result: Int?
            while low <= high {
                let mid = low + (high - low) / 2
                if validSamples[mid].timestamp >= target {
                    result = mid
                    high = mid - 1
                } else {
                    low = mid + 1
                }
            }
            return result
        }

        var processor = HeartRateMetricsProcessor(
            settings: settings,
            signalTimeoutSeconds: PhysiologyBounds.offlineHeartRateSignalTimeoutSeconds,
            maxAccumulationIntervalSeconds: effectiveBridgeGap
        )

        for interval in mergedActive {
            // 收集落入当前移动时段内的全部样本，确保瞬时最大心率准确捕获并按样本时刻细分时段
            var boundaries: [Date] = [interval.start]
            if let startIdx = firstSampleIndexAtOrAfter(interval.start) {
                var sIdx = startIdx
                while sIdx < validSamples.count && validSamples[sIdx].timestamp <= interval.end {
                    let sample = validSamples[sIdx]
                    processor.recordObservedSample(heartRate: Int(sample.bpm.rounded()))
                    if sample.timestamp > interval.start && sample.timestamp < interval.end {
                        boundaries.append(sample.timestamp)
                    }
                    sIdx += 1
                }
            }
            boundaries.append(interval.end)

            for bIdx in 1..<boundaries.count {
                let a = boundaries[bIdx - 1]
                let b = boundaries[bIdx]
                guard b > a else { continue }

                let prevSample = lastSampleIndexAtOrBefore(a).map { validSamples[$0] }
                let nextSample = firstSampleIndexAtOrAfter(b).map { validSamples[$0] }

                switch (prevSample, nextSample) {
                case let (prev?, next?):
                    let gap = next.timestamp.timeIntervalSince(prev.timestamp)
                    if gap <= effectiveBridgeGap {
                        if gap <= 60.0 {
                            processor.recordActiveInterval(
                                heartRate: Int(prev.bpm.rounded()),
                                duration: b.timeIntervalSince(a)
                            )
                        } else {
                            // 稀疏采样（60s ~ 360s）：按两样本中点对称切分归属，避免单向偏置或被 120s 硬截断
                            let midpoint = prev.timestamp.addingTimeInterval(gap * 0.5)
                            let firstEnd = min(b, midpoint)
                            if firstEnd > a {
                                processor.recordActiveInterval(
                                    heartRate: Int(prev.bpm.rounded()),
                                    duration: firstEnd.timeIntervalSince(a)
                                )
                            }
                            let secondStart = max(a, midpoint)
                            if b > secondStart {
                                processor.recordActiveInterval(
                                    heartRate: Int(next.bpm.rounded()),
                                    duration: b.timeIntervalSince(secondStart)
                                )
                            }
                        }
                    } else {
                        // 超长断流（> 6 分钟）：仅在有效边界内小幅延展，不凭空伪造断流期心率
                        let prevLimit = min(b, prev.timestamp.addingTimeInterval(edgeCarrySeconds))
                        if prevLimit > a {
                            processor.recordActiveInterval(
                                heartRate: Int(prev.bpm.rounded()),
                                duration: prevLimit.timeIntervalSince(a)
                            )
                        }
                        let nextLimit = max(a, next.timestamp.addingTimeInterval(-edgeCarrySeconds))
                        let safeNextStart = max(nextLimit, prevLimit)
                        if b > safeNextStart {
                            processor.recordActiveInterval(
                                heartRate: Int(next.bpm.rounded()),
                                duration: b.timeIntervalSince(safeNextStart)
                            )
                        }
                    }

                case let (nil, next?):
                    let coverageStart = max(a, next.timestamp.addingTimeInterval(-edgeCarrySeconds))
                    if b > coverageStart {
                        processor.recordActiveInterval(
                            heartRate: Int(next.bpm.rounded()),
                            duration: b.timeIntervalSince(coverageStart)
                        )
                    }

                case let (prev?, nil):
                    let coverageEnd = min(b, prev.timestamp.addingTimeInterval(edgeCarrySeconds))
                    if coverageEnd > a {
                        processor.recordActiveInterval(
                            heartRate: Int(prev.bpm.rounded()),
                            duration: coverageEnd.timeIntervalSince(a)
                        )
                    }

                case (nil, nil):
                    break
                }
            }
        }

        if processor.effectiveDuration > 0 || processor.averageHeartRate != nil {
            return processor.snapshot()
        }

        // 极端兜底：例如整段移动时长为 0 或心率样本仅分布在非移动段时，按样本自身覆盖时长兜底统计
        var fallbackProcessor = HeartRateMetricsProcessor(
            settings: settings,
            signalTimeoutSeconds: effectiveBridgeGap,
            maxAccumulationIntervalSeconds: effectiveBridgeGap
        )
        for sample in validSamples {
            let clampedTimestamp = min(max(sample.timestamp, workoutStart), safeEnd)
            fallbackProcessor.process(heartRate: Int(sample.bpm.rounded()), at: clampedTimestamp)
        }
        return fallbackProcessor.finalize(at: safeEnd)
    }

    /// 输出当前不可变状态快照（严格保证 `averageHeartRate <= maxHeartRate`）。
    func snapshot() -> HeartRateMetricsSnapshot {
        let resolvedAverage = averageHeartRate
        let resolvedMax: Int?
        if let maxHR = maxHeartRate, let avgHR = resolvedAverage {
            resolvedMax = max(maxHR, avgHR)
        } else {
            resolvedMax = maxHeartRate ?? resolvedAverage
        }
        return HeartRateMetricsSnapshot(
            currentHeartRate: currentHeartRate,
            lastReceivedHeartRate: lastReceivedHeartRate,
            lastHeartRateTimestamp: lastHeartRateTimestamp,
            signalStatus: signalStatus,
            averageHeartRate: resolvedAverage,
            maxHeartRate: resolvedMax,
            zoneSeconds: zoneSeconds,
            effectiveDuration: effectiveDuration
        )
    }

    /// 导出用于本地断点落盘的心率累计统计。
    func exportCheckpointStats() -> HeartRateCheckpointStats {
        HeartRateCheckpointStats(
            lastReceivedHeartRate: lastReceivedHeartRate,
            lastHeartRateTimestamp: lastHeartRateTimestamp,
            maxHeartRate: maxHeartRate,
            zoneSeconds: snapshot().rawZoneSeconds,
            effectiveDuration: effectiveDuration,
            weightedHeartRateSum: weightedHeartRateSum,
            fallbackSampleSum: fallbackSampleSum,
            fallbackSampleCount: fallbackSampleCount
        )
    }

    /// 从本地断点恢复心率累计统计（恢复后默认将信号置为非活跃直到新样本到来）。
    mutating func restore(from stats: HeartRateCheckpointStats, settings: RideSettings) {
        configuration = HeartRateMetricsConfiguration(settings: settings)
        cachedZoneBoundaries = RideSettings.heartRateZoneBoundaries(
            maxHeartRate: configuration.maxHeartRate,
            restingHeartRate: configuration.restingHeartRate
        )
        lastReceivedHeartRate = stats.lastReceivedHeartRate
        lastHeartRateTimestamp = stats.lastHeartRateTimestamp
        signalStatus = stats.lastHeartRateTimestamp == nil ? .noSignal : .stale
        maxHeartRate = stats.maxHeartRate
        let normalized = HeartRateZoneCodec.normalize(stats.zoneSeconds)
        var restoredZones = HeartRateZone.zeroDistribution
        for zone in HeartRateZone.allCases {
            restoredZones[zone] = normalized[zone.rawValue] ?? 0
        }
        zoneSeconds = restoredZones
        effectiveDuration = max(0, stats.effectiveDuration)
        weightedHeartRateSum = max(0, stats.weightedHeartRateSum)
        fallbackSampleSum = max(0, stats.fallbackSampleSum)
        fallbackSampleCount = max(0, stats.fallbackSampleCount)
        isPaused = false
        openIntervalHeartRate = nil
        openIntervalStartTimestamp = nil
        pendingSpikeCandidate = nil
    }

    /// 计算指定心率对应的 Z1~Z5 训练区间（与 `RideSettings.heartRateZone(for:)` 规则完全一致，零临时对象分配）。
    func heartRateZone(for heartRate: Int) -> HeartRateZone {
        RideSettings.heartRateZone(for: heartRate, boundaries: cachedZoneBoundaries)
    }

    // MARK: - 内部加权与结算

    private func isValidHeartRate(_ heartRate: Int) -> Bool {
        heartRate >= configuration.minValidHeartRate
            && heartRate <= configuration.maxValidHeartRate
    }

    private mutating func closeOpenInterval(at date: Date) {
        defer {
            openIntervalHeartRate = nil
            openIntervalStartTimestamp = nil
        }

        guard let openHR = openIntervalHeartRate,
              let openStart = openIntervalStartTimestamp else {
            return
        }

        let dt = date.timeIntervalSince(openStart)
        if dt > 0 && dt <= configuration.signalTimeoutSeconds {
            let effectiveDuration = configuration.maxAccumulationIntervalSeconds.map { min(dt, $0) } ?? dt
            accumulate(heartRate: openHR, duration: effectiveDuration)
        }
    }

    private mutating func accumulate(heartRate: Int, duration: TimeInterval) {
        guard duration.isFinite, duration > 0 else { return }
        weightedHeartRateSum += Double(heartRate) * duration
        effectiveDuration += duration

        let zone = heartRateZone(for: heartRate)
        zoneSeconds[zone, default: 0] += duration
    }
}

// MARK: - 灵性自适应心率基线校准引擎

/// 自适应心率校准结果快照。
nonisolated struct HeartRateBaselineCalibrationResult: Sendable, Equatable {
    let settings: RideSettings
    let didChange: Bool
    let didChangeHeartRateBounds: Bool
    let observedSustainedPeak: Int?
    let observedSustainedLowestActive: Int?
}

/// 纯逻辑自适应心率基线校准器：
/// - 从实时骑行或健康导入序列提取连续 >= 5 秒的真实稳态峰值心率（彻底屏蔽 1~2 秒光学尖峰噪点，合理上限 `PhysiologyBounds.validMaxHeartRateRange.upperBound`），
///   未手动锁定时自动上调 `maxHeartRate`；
/// - 提取移动/活跃时段持续 >= 5 秒的稳态最低有效心率（>= `PhysiologyBounds.minValidActiveHeartRate` 即 40 bpm）写入 `observedLowestActiveHeartRate`，
///   强制校验 `restingHeartRate <= min(85, observedLowestActiveHR - 15)` 并清洗越界脏数据（如 103 bpm -> 65 bpm）。
nonisolated enum HeartRateBaselineCalibrator: Sendable {
    static let minValidRestingHeartRate: Int = PhysiologyBounds.validRestingHeartRateRange.lowerBound
    static let maxValidRestingHeartRate: Int = PhysiologyBounds.validRestingHeartRateRange.upperBound
    static let fallbackRestingHeartRate: Int = PhysiologyBounds.fallbackRestingHeartRate
    static let minValidActiveHeartRate: Int = PhysiologyBounds.minValidActiveHeartRate
    static let minPhysiologicalMaxHeartRate: Int = PhysiologyBounds.validMaxHeartRateRange.lowerBound
    static let maxPhysiologicalMaxHeartRate: Int = PhysiologyBounds.validMaxHeartRateRange.upperBound
    static let sustainedWindowSeconds: TimeInterval = 5.0
    /// 兼容常规 1–5s 实时心率与外部导入/手表 15–45s 稀疏心率采样，防止有效高心率冲刺因采样间隔略超 15s 被整段丢弃。
    static let maxAdjacentGapSeconds: TimeInterval = PhysiologyBounds.baselineCalibrationMaxGapSeconds
    static let minActiveToRestingMargin: Int = PhysiologyBounds.minHeartRateReserveSpread
    static let activeMovingSpeedThresholdMetersPerSecond: Double = RideMotionThresholds.offlineMovingSpeedMetersPerSecond

    /// 计算受骑行稳态最低心率反证约束的静息心率安全上限：`min(85, max(38, lowestActive - 15))`。
    static func restingHeartRateCeiling(observedLowestActiveHeartRate: Int?) -> Int {
        guard let lowestActive = observedLowestActiveHeartRate,
              lowestActive >= minValidActiveHeartRate else {
            return maxValidRestingHeartRate
        }
        return min(
            maxValidRestingHeartRate,
            max(minValidRestingHeartRate, lowestActive - minActiveToRestingMargin)
        )
    }

    /// 清洗并钳位静息心率：越出 `38...85` 时回退 `65`，并强制不高于 `observedLowestActiveHR - 15`。
    static func sanitizeRestingHeartRate(
        _ rawRestingHeartRate: Int,
        observedLowestActiveHeartRate: Int? = nil
    ) -> Int {
        let base: Int
        if (minValidRestingHeartRate...maxValidRestingHeartRate).contains(rawRestingHeartRate) {
            base = rawRestingHeartRate
        } else {
            base = fallbackRestingHeartRate
        }
        let ceiling = restingHeartRateCeiling(observedLowestActiveHeartRate: observedLowestActiveHeartRate)
        return min(base, ceiling)
    }

    private enum SustainedExtremaMode {
        case peak
        case lowest
    }

    /// 提取连续至少 5 秒的真实稳态峰值心率（屏蔽 1~2 秒光学单点尖峰，合理上限 215 bpm）。
    static func sustainedPeakHeartRate(
        from samples: [(timestamp: Date, bpm: Int)],
        windowSeconds: TimeInterval = sustainedWindowSeconds,
        maxGapSeconds: TimeInterval = maxAdjacentGapSeconds
    ) -> Int? {
        sustainedExtremaHeartRate(
            from: samples,
            mode: .peak,
            windowSeconds: windowSeconds,
            maxGapSeconds: maxGapSeconds
        ).map { min($0, maxPhysiologicalMaxHeartRate) }
    }

    /// 提取连续至少 5 秒的真实稳态最低有效心率（>= 40 bpm，屏蔽 1~2 秒光学跌落噪点）。
    static func sustainedLowestActiveHeartRate(
        from samples: [(timestamp: Date, bpm: Int)],
        windowSeconds: TimeInterval = sustainedWindowSeconds,
        maxGapSeconds: TimeInterval = maxAdjacentGapSeconds
    ) -> Int? {
        sustainedExtremaHeartRate(
            from: samples,
            mode: .lowest,
            windowSeconds: windowSeconds,
            maxGapSeconds: maxGapSeconds
        )
    }

    private static func sustainedExtremaHeartRate(
        from samples: [(timestamp: Date, bpm: Int)],
        mode: SustainedExtremaMode,
        windowSeconds: TimeInterval,
        maxGapSeconds: TimeInterval
    ) -> Int? {
        let cleaned = normalizedActiveSamples(from: samples)
        guard cleaned.count >= 2 else { return nil }
        let safeWindow = max(1.0, windowSeconds)
        let safeGap = max(safeWindow, maxGapSeconds)

        var best: Int?
        var segmentStart = 0
        while segmentStart < cleaned.count {
            var segmentEnd = segmentStart
            while segmentEnd + 1 < cleaned.count {
                let dt = cleaned[segmentEnd + 1].timestamp.timeIntervalSince(cleaned[segmentEnd].timestamp)
                if dt <= safeGap {
                    segmentEnd += 1
                } else {
                    break
                }
            }

            if segmentEnd > segmentStart {
                var right = segmentStart
                for left in segmentStart...segmentEnd {
                    if right < left { right = left }
                    while right < segmentEnd
                        && cleaned[right].timestamp.timeIntervalSince(cleaned[left].timestamp) < safeWindow - 1e-6 {
                        right += 1
                    }
                    let span = cleaned[right].timestamp.timeIntervalSince(cleaned[left].timestamp)
                    if right > left && span >= safeWindow - 1e-6 {
                        var windowBound = cleaned[left].bpm
                        for idx in (left + 1)...right {
                            switch mode {
                            case .peak:
                                windowBound = min(windowBound, cleaned[idx].bpm)
                            case .lowest:
                                windowBound = max(windowBound, cleaned[idx].bpm)
                            }
                        }
                        if let currentBest = best {
                            best = (mode == .peak) ? max(currentBest, windowBound) : min(currentBest, windowBound)
                        } else {
                            best = windowBound
                        }
                    }
                }
            }

            segmentStart = segmentEnd + 1
        }
        return best
    }

    /// 从骑行轨迹点集合执行自适应心率基线校准（峰值采用全部有效心率点，最低活跃心率优先采用移动段有效心率点）。
    static func calibrate(
        settings: RideSettings,
        trackPoints: [TrackPoint]
    ) -> HeartRateBaselineCalibrationResult {
        let allSamples: [(timestamp: Date, bpm: Int)] = trackPoints.compactMap { point in
            guard let hr = point.heartRate else { return nil }
            return (timestamp: point.timestamp, bpm: hr)
        }
        let movingSamples: [(timestamp: Date, bpm: Int)] = trackPoints.compactMap { point in
            guard let hr = point.heartRate,
                  point.speed.isFinite,
                  point.speed >= activeMovingSpeedThresholdMetersPerSecond else {
                return nil
            }
            return (timestamp: point.timestamp, bpm: hr)
        }
        let lowestSource = movingSamples.count >= 2 ? movingSamples : allSamples
        return calibrate(
            settings: settings,
            peakSamples: allSamples,
            activeLowestSamples: lowestSource
        )
    }

    /// 从原始心率样本序列执行自适应心率基线校准。
    static func calibrate(
        settings: RideSettings,
        samples: [(timestamp: Date, bpm: Int)]
    ) -> HeartRateBaselineCalibrationResult {
        calibrate(settings: settings, peakSamples: samples, activeLowestSamples: samples)
    }

    private static func calibrate(
        settings: RideSettings,
        peakSamples: [(timestamp: Date, bpm: Int)],
        activeLowestSamples: [(timestamp: Date, bpm: Int)]
    ) -> HeartRateBaselineCalibrationResult {
        var updated = settings
        let observedPeak = sustainedPeakHeartRate(from: peakSamples)
        let observedLowest = sustainedLowestActiveHeartRate(from: activeLowestSamples)

        if let observedPeak {
            if let previousPeak = updated.observedPeakHeartRate {
                updated.observedPeakHeartRate = max(previousPeak, observedPeak)
            } else {
                updated.observedPeakHeartRate = observedPeak
            }
            if !updated.isMaxHeartRateLockedManually, observedPeak > updated.maxHeartRate {
                updated.maxHeartRate = min(observedPeak, maxPhysiologicalMaxHeartRate)
            }
        }

        if let observedLowest {
            if let previousLowest = updated.observedLowestActiveHeartRate {
                updated.observedLowestActiveHeartRate = min(previousLowest, observedLowest)
            } else {
                updated.observedLowestActiveHeartRate = observedLowest
            }
        }

        if !updated.isRestingHeartRateLockedManually {
            let safeRest = sanitizeRestingHeartRate(
                updated.restingHeartRate,
                observedLowestActiveHeartRate: updated.observedLowestActiveHeartRate
            )
            updated.restingHeartRate = min(
                safeRest,
                max(minValidRestingHeartRate, updated.maxHeartRate - minActiveToRestingMargin)
            )
        }

        let didChangeBounds = updated.maxHeartRate != settings.maxHeartRate
            || updated.restingHeartRate != settings.restingHeartRate
        return HeartRateBaselineCalibrationResult(
            settings: updated,
            didChange: updated != settings,
            didChangeHeartRateBounds: didChangeBounds,
            observedSustainedPeak: observedPeak,
            observedSustainedLowestActive: observedLowest
        )
    }

    /// 将 Apple 健康身体档案融合应用至 `RideSettings`，严格遵守手动锁定、实测高最大心率保护与静息心率防脏交叉校验。
    static func applyBodyProfile(
        _ profile: HealthKitBodyProfile,
        to settings: RideSettings
    ) -> HeartRateBaselineCalibrationResult {
        var updated = settings

        if !updated.hasCustomRiderWeight,
           let bodyMassKg = profile.bodyMassKg,
           abs(updated.riderWeightKg - bodyMassKg) > 0.05 {
            updated.riderWeightKg = bodyMassKg
        }

        if !updated.isMaxHeartRateLockedManually {
            if let estimatedMaxHR = profile.estimatedMaxHeartRate {
                let targetMaxHR = min(
                    max(estimatedMaxHR, updated.observedPeakHeartRate ?? 0),
                    maxPhysiologicalMaxHeartRate
                )
                updated.maxHeartRate = targetMaxHR
            } else if let observedPeak = updated.observedPeakHeartRate,
                      observedPeak > updated.maxHeartRate {
                updated.maxHeartRate = min(observedPeak, maxPhysiologicalMaxHeartRate)
            }
        }

        if !updated.isRestingHeartRateLockedManually {
            let candidateRest = profile.restingHeartRate ?? updated.restingHeartRate
            let safeRest = sanitizeRestingHeartRate(
                candidateRest,
                observedLowestActiveHeartRate: updated.observedLowestActiveHeartRate
            )
            updated.restingHeartRate = min(
                safeRest,
                max(minValidRestingHeartRate, updated.maxHeartRate - minActiveToRestingMargin)
            )
        }

        let didChangeBounds = updated.maxHeartRate != settings.maxHeartRate
            || updated.restingHeartRate != settings.restingHeartRate
        return HeartRateBaselineCalibrationResult(
            settings: updated,
            didChange: updated != settings,
            didChangeHeartRateBounds: didChangeBounds,
            observedSustainedPeak: nil,
            observedSustainedLowestActive: nil
        )
    }

    /// 批量基于历史有效骑行轨迹执行一次性回溯自适应校准（严格尊重手动锁定，绝不覆盖用户手动锁定值）。
    static func calibrateFromHistoricalRides(
        settings: RideSettings,
        trackPointSets: [[TrackPoint]]
    ) -> HeartRateBaselineCalibrationResult {
        var current = settings
        var highestPeak: Int?
        var lowestActive: Int?

        for points in trackPointSets where points.count >= 2 {
            let step = calibrate(settings: current, trackPoints: points)
            if step.didChange {
                current = step.settings
            }
            if let peak = step.observedSustainedPeak {
                highestPeak = highestPeak.map { max($0, peak) } ?? peak
            }
            if let lowest = step.observedSustainedLowestActive {
                lowestActive = lowestActive.map { min($0, lowest) } ?? lowest
            }
        }

        let didChangeBounds = current.maxHeartRate != settings.maxHeartRate
            || current.restingHeartRate != settings.restingHeartRate
        return HeartRateBaselineCalibrationResult(
            settings: current,
            didChange: current != settings,
            didChangeHeartRateBounds: didChangeBounds,
            observedSustainedPeak: highestPeak,
            observedSustainedLowestActive: lowestActive
        )
    }

    private static func normalizedActiveSamples(
        from rawSamples: [(timestamp: Date, bpm: Int)]
    ) -> [(timestamp: Date, bpm: Int)] {
        let filtered = rawSamples
            .filter { $0.bpm >= minValidActiveHeartRate && PhysiologyBounds.isValidHeartRateSample($0.bpm) }
            .sorted { $0.timestamp < $1.timestamp }
        guard !filtered.isEmpty else { return [] }

        // 合并相同时间戳样本（取均值）
        var merged: [(timestamp: Date, bpm: Double)] = []
        merged.reserveCapacity(filtered.count)
        var idx = 0
        while idx < filtered.count {
            let ts = filtered[idx].timestamp
            var sum = Double(filtered[idx].bpm)
            var count = 1.0
            var next = idx + 1
            while next < filtered.count && abs(filtered[next].timestamp.timeIntervalSince(ts)) <= 1e-6 {
                sum += Double(filtered[next].bpm)
                count += 1.0
                next += 1
            }
            merged.append((timestamp: ts, bpm: sum / count))
            idx = next
        }

        // 先经孤立单点光学毛刺清洗，再参与连续 5 秒窗口校验
        let despiked = HeartRateMetricsProcessor.despikeSamples(merged)
        return despiked.compactMap { sample in
            let rounded = Int(sample.bpm.rounded())
            guard rounded >= minValidActiveHeartRate && PhysiologyBounds.isValidHeartRateSample(rounded) else {
                return nil
            }
            return (timestamp: sample.timestamp, bpm: rounded)
        }
    }
}

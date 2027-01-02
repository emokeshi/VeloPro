//
//  PostWorkoutHeartRateRecovery.swift
//  VeloPro
//
//  体能训练后 0~3 分钟心率恢复纯逻辑数据模型与 1 分钟回落计算器：
//  - 支持优先采信 Apple Health 官方 `heartRateRecoveryOneMinute` 聚合指标
//  - 当系统尚未聚合时，基于 `[0...15s]` 稳健中位基线与 `[50...70s]` 样本（严格约束实测跨度 `45...75s`）确定性计算 1 分钟心率变化（真实保留上升/持平/回落，不静默钳零）
//  - 强制展示有效性契约（无 1 分钟指标时需 `>= 2` 点、`>= 45s` 跨度且含晚于 `endDate` 样本），彻底杜绝单点 `152 → 152` 假卡片
//  - 内置 UUID 去重、`HKMetadataKeyWasUserEntered` 过滤、光学毛刺去尖峰与 `[endDate - 5s, endDate]` 基线防畸变归并
//

import Foundation

/// 训练结束后 0~3 分钟内的单个心率恢复采样点。
nonisolated struct PostWorkoutHeartRateSample: Identifiable, Sendable, Equatable, Hashable {
    let timestamp: Date
    /// 相对训练结束时刻的偏移秒数（`0...180`）。
    let offsetSeconds: TimeInterval
    let bpm: Int

    var id: TimeInterval { offsetSeconds }
}

/// 1 分钟心率回落客观状态分级。
nonisolated enum HeartRateRecoveryStatus: String, Sendable, Equatable {
    /// `< 12 bpm`
    case slow
    /// `12...24 bpm`
    case normal
    /// `>= 25 bpm`
    case fast

    var displayName: String {
        switch self {
        case .slow: "恢复偏慢"
        case .normal: "恢复正常"
        case .fast: "恢复较快"
        }
    }

    static func classify(dropBpm: Int) -> HeartRateRecoveryStatus {
        if dropBpm < 12 {
            return .slow
        }
        if dropBpm <= 24 {
            return .normal
        }
        return .fast
    }
}

/// HealthKit 原始训练后心率采样入参（用于纯逻辑去重、过滤手动录入与光学毛刺清洗）。
nonisolated struct PostWorkoutRawHeartRateInput: Sendable, Equatable {
    let uuid: UUID
    let timestamp: Date
    let bpm: Double
    let wasUserEntered: Bool

    init(
        uuid: UUID = UUID(),
        timestamp: Date,
        bpm: Double,
        wasUserEntered: Bool = false
    ) {
        self.uuid = uuid
        self.timestamp = timestamp
        self.bpm = bpm
        self.wasUserEntered = wasUserEntered
    }
}

/// 体能训练后 3 分钟心率恢复快照。
nonisolated struct PostWorkoutHeartRateRecovery: Sendable, Equatable {
    static let windowDurationSeconds: TimeInterval = 180.0
    /// 允许结束瞬间跨越 `endDate` 边界的起始基线样本微幅前移容差（秒），归并后安全锚定至 `0.0s`。
    static let preEndToleranceSeconds: TimeInterval = 5.0
    /// 1 分钟回落起始基线窗口上限（`[0...15s]`，多点取稳健中位数）。
    static let startWindowUpperSeconds: TimeInterval = 15.0
    /// 1 分钟回落目标读数窗口（`[50...70s]`）。
    static let oneMinuteWindowLowerSeconds: TimeInterval = 50.0
    static let oneMinuteWindowUpperSeconds: TimeInterval = 70.0
    static let oneMinuteTargetSeconds: TimeInterval = 60.0
    /// 1 分钟回落起止代表时刻的合法实测时间跨度闭区间（`45...75s`，杜绝 `17s` / `84s` 伪 1 分钟回落）。
    static let oneMinuteValidSpanRange: ClosedRange<TimeInterval> = 45.0...75.0
    /// 无 1 分钟回落指标时卡片展示所需的最小独立样本数与最小时间跨度（杜绝单点/短窗 `152 → 152` 假卡片）。
    static let minimumDisplaySampleCount: Int = 2
    static let minimumDisplaySpanSeconds: TimeInterval = 45.0
    /// 刚结束 4 分钟复查窗口内判定非官方采样流已完整覆盖 3 分钟恢复期的最小结束后续覆盖时长（秒）。
    static let minimumCompleteCoverageSeconds: TimeInterval = 150.0

    let workoutEndDate: Date
    /// `[endDate, endDate + 180s]` 窗口内按时间升序排列的有效心率样本。
    let samples: [PostWorkoutHeartRateSample]
    /// 恢复窗口起始心率（bpm）。
    let startHeartRate: Int
    /// 恢复窗口末期心率（bpm）。
    let endHeartRate: Int
    /// 恢复窗口内峰值心率（bpm）。
    let peakHeartRate: Int
    /// 1 分钟心率回落（bpm；正值表示回落，0 表示持平，负值表示心率继续上升；优先采信官方 `heartRateRecoveryOneMinute`，否则按 `[0...15s]` 中位基线与 `[50...70s]` 确定性推算）。
    let oneMinuteDropBpm: Int?
    /// 是否直接来源于 Apple 健康官方 `heartRateRecoveryOneMinute` 聚合样本。
    let isOfficialOneMinuteMetric: Bool

    /// 1 分钟心率回落客观状态（`nil` 表示缺乏 1 分钟回落数据）。
    var recoveryStatus: HeartRateRecoveryStatus? {
        oneMinuteDropBpm.map(HeartRateRecoveryStatus.classify(dropBpm:))
    }

    /// 1 分钟心率是否不降反升（`oneMinuteDropBpm < 0`）。
    var isOneMinuteRising: Bool {
        if let drop = oneMinuteDropBpm {
            return drop < 0
        }
        return false
    }

    /// 样本是否确实覆盖到训练结束时刻之后（区分真实的结束后续样本与仅落在 `[endDate - 5s, endDate]` 的预结束桩样本）。
    var hasPostEndSamples: Bool {
        samples.contains { $0.timestamp > workoutEndDate }
    }

    /// 严格晚于 `workoutEndDate` 的最远有效样本偏移秒数（无有效后续样本时为 `0`）。
    var postEndCoverageSeconds: TimeInterval {
        samples.last(where: { $0.timestamp > workoutEndDate })?.offsetSeconds ?? 0
    }

    /// 样本序列起止偏移跨度（秒；不足 2 个样本时为 `0`）。
    var sampleSpanSeconds: TimeInterval {
        guard samples.count >= 2,
              let first = samples.first,
              let last = samples.last else {
            return 0
        }
        return max(0, last.offsetSeconds - first.offsetSeconds)
    }

    /// 卡片与分析展示有效性契约：
    /// - 具备 1 分钟恢复指标（官方或严格 `[0...15s] -> [50...70s]` 推算）；或
    /// - 至少拥有 `>= 2` 个独立样本、时间跨度 `>= 45s` 且包含严格晚于 `workoutEndDate` 的后续样本。
    var isDisplayValid: Bool {
        if oneMinuteDropBpm != nil {
            return true
        }
        return hasPostEndSamples
            && samples.count >= Self.minimumDisplaySampleCount
            && sampleSpanSeconds >= Self.minimumDisplaySpanSeconds
    }

    /// 判定训练后恢复心率是否仍处于不完整桩态，需要在刚结束后的 4 分钟窗口内继续延迟复查：
    /// - `nil` 或未达到展示有效性（如单点 `+2s` 样本或跨度 `< 45s`）必然不完整；
    /// - 具备 Apple 健康官方 `heartRateRecoveryOneMinute` 聚合指标时视为已完整；
    /// - 否则需样本覆盖达到 `>= 150s`（完整 3 分钟恢复段）才宣告完整，确保新结束骑行跑完延迟复查轮次。
    static func isIncompleteStub(_ recovery: PostWorkoutHeartRateRecovery?) -> Bool {
        guard let recovery else { return true }
        if recovery.isOfficialOneMinuteMetric && recovery.oneMinuteDropBpm != nil {
            return false
        }
        guard recovery.isDisplayValid else {
            return true
        }
        return recovery.postEndCoverageSeconds < minimumCompleteCoverageSeconds
    }

    /// 统一 HealthKit 原始训练后心率样本清洗管线：
    /// 1. 过滤手动录入（`HKMetadataKeyWasUserEntered`）；
    /// 2. 按 `sample.uuid` 严格去重；
    /// 3. 过滤生理越界心率（`30...240 bpm`）并按时间升序排列；
    /// 4. 经 `HeartRateMetricsProcessor.despikeSamples` 滤除光学孤立单点尖峰毛刺。
    static func sanitizeHealthKitSamples(
        _ inputs: [PostWorkoutRawHeartRateInput]
    ) -> [(timestamp: Date, bpm: Double)] {
        var seenUUIDs: Set<UUID> = []
        var cleaned: [(timestamp: Date, bpm: Double)] = []
        cleaned.reserveCapacity(inputs.count)

        for item in inputs where seenUUIDs.insert(item.uuid).inserted {
            guard !item.wasUserEntered,
                  PhysiologyBounds.isValidHeartRateSample(item.bpm) else {
                continue
            }
            cleaned.append((timestamp: item.timestamp, bpm: item.bpm))
        }

        cleaned.sort { $0.timestamp < $1.timestamp }
        return HeartRateMetricsProcessor.despikeSamples(cleaned)
    }

    /// 纯逻辑构建器：基于 `[endDate - 5s, endDate + 180s]` 原始心率样本与可选官方 1 分钟回落值生成快照。
    /// 只要存在有效心率样本或有效的官方 `heartRateRecoveryOneMinute` 指标即可构建；两者皆无时返回 `nil`。
    static func build(
        endDate: Date,
        rawSamples: [(timestamp: Date, bpm: Double)],
        officialOneMinuteDropBpm: Double? = nil
    ) -> PostWorkoutHeartRateRecovery? {
        let validOfficialDrop: Int? = if let official = officialOneMinuteDropBpm,
                                         official.isFinite,
                                         official >= Double(PhysiologyBounds.validRecoveryDropRange.lowerBound),
                                         official <= Double(PhysiologyBounds.validRecoveryDropRange.upperBound) {
            max(0, Int(official.rounded()))
        } else {
            nil
        }

        let inWindowSorted: [(timestamp: Date, bpm: Double)] = rawSamples
            .compactMap { item in
                guard PhysiologyBounds.isValidHeartRateSample(item.bpm) else { return nil }
                let rawOffset = item.timestamp.timeIntervalSince(endDate)
                guard rawOffset.isFinite,
                      rawOffset >= -preEndToleranceSeconds,
                      rawOffset <= windowDurationSeconds else {
                    return nil
                }
                return (item.timestamp, item.bpm)
            }
            .sorted { $0.timestamp < $1.timestamp }

        guard !inWindowSorted.isEmpty else {
            guard let validOfficialDrop else {
                return nil
            }
            return PostWorkoutHeartRateRecovery(
                workoutEndDate: endDate,
                samples: [],
                startHeartRate: 0,
                endHeartRate: 0,
                peakHeartRate: 0,
                oneMinuteDropBpm: validOfficialDrop,
                isOfficialOneMinuteMetric: true
            )
        }

        // 先按真实时间戳合并完全重合采样，再统一过光学去毛刺滤除孤立单点尖峰
        let timestampMerged = mergeIdenticalTimestamps(inWindowSorted)
        let despiked = HeartRateMetricsProcessor.despikeSamples(timestampMerged)

        // 严格分离 `[endDate - 5s, endDate]` 预结束基线样本与严格晚于 `endDate` 的训练后样本：
        // - 多条预结束样本归并为唯一 `offsetSeconds = 0.0` 基线点，采用最接近 `endDate` 的最新时间戳与中位心率，
        //   绝不让最早的 `-4.5s` 畸变 `baseDate` 或吞并严格晚于 `endDate` 的真实后续样本。
        let preEndSamples = despiked.filter { $0.timestamp <= endDate }
        let postEndSamples = despiked.filter { $0.timestamp > endDate }

        var mergedSamples: [PostWorkoutHeartRateSample] = []
        mergedSamples.reserveCapacity((preEndSamples.isEmpty ? 0 : 1) + postEndSamples.count)

        if let latestPreEnd = preEndSamples.last {
            let medianPreBpm = medianDouble(preEndSamples.map(\.bpm))
            mergedSamples.append(
                PostWorkoutHeartRateSample(
                    timestamp: latestPreEnd.timestamp,
                    offsetSeconds: 0.0,
                    bpm: Int(medianPreBpm.rounded())
                )
            )
        }

        for item in postEndSamples {
            let offset = min(windowDurationSeconds, max(0.0, item.timestamp.timeIntervalSince(endDate)))
            mergedSamples.append(
                PostWorkoutHeartRateSample(
                    timestamp: item.timestamp,
                    offsetSeconds: offset,
                    bpm: Int(item.bpm.rounded())
                )
            )
        }

        guard let firstSample = mergedSamples.first,
              let lastSample = mergedSamples.last else {
            return nil
        }

        let startHR = firstSample.bpm
        let endHR = lastSample.bpm
        let peakHR = mergedSamples.map(\.bpm).max() ?? startHR

        let resolvedDrop: Int?
        let isOfficial: Bool

        if let validOfficialDrop {
            resolvedDrop = validOfficialDrop
            isOfficial = true
        } else {
            let baselineCandidates = mergedSamples.filter { $0.offsetSeconds <= startWindowUpperSeconds }
            if !baselineCandidates.isEmpty {
                let baselineBpm = Int(medianDouble(baselineCandidates.map { Double($0.bpm) }).rounded())
                let baselineOffset = medianDouble(baselineCandidates.map(\.offsetSeconds))

                let oneMinuteCandidates = mergedSamples.filter { sample in
                    sample.offsetSeconds >= oneMinuteWindowLowerSeconds
                        && sample.offsetSeconds <= oneMinuteWindowUpperSeconds
                        && oneMinuteValidSpanRange.contains(sample.offsetSeconds - baselineOffset)
                }

                let oneMinuteSample = oneMinuteCandidates.min { lhs, rhs in
                    let dl = abs(lhs.offsetSeconds - oneMinuteTargetSeconds)
                    let dr = abs(rhs.offsetSeconds - oneMinuteTargetSeconds)
                    if abs(dl - dr) <= 1e-6 {
                        return lhs.offsetSeconds < rhs.offsetSeconds
                    }
                    return dl < dr
                }

                if let oneMinuteSample {
                    // 诚实保留真实差值（心率上升时为负值，绝不静默钳为 0）
                    resolvedDrop = baselineBpm - oneMinuteSample.bpm
                } else {
                    resolvedDrop = nil
                }
            } else {
                resolvedDrop = nil
            }
            isOfficial = false
        }

        return PostWorkoutHeartRateRecovery(
            workoutEndDate: endDate,
            samples: mergedSamples,
            startHeartRate: startHR,
            endHeartRate: endHR,
            peakHeartRate: peakHR,
            oneMinuteDropBpm: resolvedDrop,
            isOfficialOneMinuteMetric: isOfficial
        )
    }

    private static func mergeIdenticalTimestamps(
        _ sortedSamples: [(timestamp: Date, bpm: Double)]
    ) -> [(timestamp: Date, bpm: Double)] {
        var result: [(timestamp: Date, bpm: Double)] = []
        result.reserveCapacity(sortedSamples.count)
        var idx = 0
        while idx < sortedSamples.count {
            let baseDate = sortedSamples[idx].timestamp
            var bpmSum = sortedSamples[idx].bpm
            var count = 1.0
            var next = idx + 1
            while next < sortedSamples.count
                    && abs(sortedSamples[next].timestamp.timeIntervalSince(baseDate)) <= 1e-3 {
                bpmSum += sortedSamples[next].bpm
                count += 1.0
                next += 1
            }
            result.append((timestamp: baseDate, bpm: bpmSum / count))
            idx = next
        }
        return result
    }

    private static func medianDouble(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }
        return sorted[mid]
    }
}

/// 体能训练后心率恢复查询协议（便于详情页依赖注入与单元测试）。
nonisolated protocol PostWorkoutHeartRateFetching: Sendable {
    func fetchPostWorkoutHeartRateRecovery(endDate: Date) async -> PostWorkoutHeartRateRecovery?
}

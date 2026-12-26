//
//  PostWorkoutHeartRateRecovery.swift
//  VeloPro
//
//  体能训练后 0~3 分钟心率恢复纯逻辑数据模型与 1 分钟回落计算器：
//  - 支持优先采信 Apple Health 官方 `heartRateRecoveryOneMinute` 聚合指标
//  - 当系统尚未聚合时，基于 [0~35s] 与 [50~85s] 心率样本确定性计算 1 分钟心率回落
//  - 窗口内无任何有效心率样本时返回 `nil`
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

/// 体能训练后 3 分钟心率恢复快照。
nonisolated struct PostWorkoutHeartRateRecovery: Sendable, Equatable {
    static let windowDurationSeconds: TimeInterval = 180.0
    /// 允许结束瞬间跨越 `endDate` 边界的起始基线样本微幅前移容差（秒），安全钳位至 `0.0s`。
    static let preEndToleranceSeconds: TimeInterval = 5.0
    static let startWindowUpperSeconds: TimeInterval = 35.0
    static let oneMinuteWindowLowerSeconds: TimeInterval = 50.0
    static let oneMinuteWindowUpperSeconds: TimeInterval = 85.0
    static let oneMinuteTargetSeconds: TimeInterval = 60.0

    let workoutEndDate: Date
    /// `[endDate, endDate + 180s]` 窗口内按时间升序排列的有效心率样本。
    let samples: [PostWorkoutHeartRateSample]
    /// 恢复窗口起始心率（bpm）。
    let startHeartRate: Int
    /// 恢复窗口末期心率（bpm）。
    let endHeartRate: Int
    /// 恢复窗口内峰值心率（bpm，用于图表右上角标注如 `139`）。
    let peakHeartRate: Int
    /// 1 分钟心率回落（bpm；优先采信官方 `heartRateRecoveryOneMinute`，否则按 `0~35s` 与 `50~85s` 确定性推算）。
    let oneMinuteDropBpm: Int?
    /// 是否直接来源于 Apple 健康官方 `heartRateRecoveryOneMinute` 聚合样本。
    let isOfficialOneMinuteMetric: Bool

    /// 1 分钟心率回落客观状态（`nil` 表示缺乏 1 分钟回落数据）。
    var recoveryStatus: HeartRateRecoveryStatus? {
        oneMinuteDropBpm.map(HeartRateRecoveryStatus.classify(dropBpm:))
    }

    /// 样本是否确实覆盖到训练结束时刻之后（区分真实的结束后续样本与仅落在 `[endDate - 5s, endDate]` 的单点桩样本）。
    var hasPostEndSamples: Bool {
        samples.contains { $0.timestamp > workoutEndDate }
    }

    /// 判定训练后恢复心率是否仍不完整，需要继续在 4 分钟窗口内延迟复查：
    /// 仅当已拿到 1 分钟回落值或已有严格晚于 `endDate` 的后续样本时才视为具备有效恢复数据，
    /// 绝不因刚结束时落入 `[endDate - 5s, endDate]` 的 1 点桩样本而提前短路重试。
    static func isIncompleteStub(_ recovery: PostWorkoutHeartRateRecovery?) -> Bool {
        guard let recovery else { return true }
        if recovery.oneMinuteDropBpm != nil {
            return false
        }
        return !recovery.hasPostEndSamples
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

        let filtered: [(offset: TimeInterval, timestamp: Date, bpm: Double)] = rawSamples
            .compactMap { item in
                guard PhysiologyBounds.isValidHeartRateSample(item.bpm) else { return nil }
                let rawOffset = item.timestamp.timeIntervalSince(endDate)
                guard rawOffset.isFinite,
                      rawOffset >= -preEndToleranceSeconds,
                      rawOffset <= windowDurationSeconds else {
                    return nil
                }
                let clampedOffset = max(0.0, rawOffset)
                return (clampedOffset, item.timestamp, item.bpm)
            }
            .sorted { $0.offset < $1.offset }

        guard !filtered.isEmpty else {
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

        // 合并完全相同时间戳的重复采样（取均值）
        var mergedSamples: [PostWorkoutHeartRateSample] = []
        mergedSamples.reserveCapacity(filtered.count)
        var idx = 0
        while idx < filtered.count {
            let baseOffset = filtered[idx].offset
            let baseDate = filtered[idx].timestamp
            var bpmSum = filtered[idx].bpm
            var count = 1.0
            var next = idx + 1
            while next < filtered.count && abs(filtered[next].offset - baseOffset) <= 1e-3 {
                bpmSum += filtered[next].bpm
                count += 1.0
                next += 1
            }
            mergedSamples.append(
                PostWorkoutHeartRateSample(
                    timestamp: baseDate,
                    offsetSeconds: baseOffset,
                    bpm: Int((bpmSum / count).rounded())
                )
            )
            idx = next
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
            let earlySample = mergedSamples.first { $0.offsetSeconds <= startWindowUpperSeconds }
            let oneMinuteCandidates = mergedSamples.filter {
                $0.offsetSeconds >= oneMinuteWindowLowerSeconds
                    && $0.offsetSeconds <= oneMinuteWindowUpperSeconds
            }
            let oneMinuteSample = oneMinuteCandidates.min { lhs, rhs in
                let dl = abs(lhs.offsetSeconds - oneMinuteTargetSeconds)
                let dr = abs(rhs.offsetSeconds - oneMinuteTargetSeconds)
                if abs(dl - dr) <= 1e-6 {
                    return lhs.offsetSeconds < rhs.offsetSeconds
                }
                return dl < dr
            }

            if let earlySample, let oneMinuteSample {
                resolvedDrop = max(0, earlySample.bpm - oneMinuteSample.bpm)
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
}

/// 体能训练后心率恢复查询协议（便于详情页依赖注入与单元测试）。
nonisolated protocol PostWorkoutHeartRateFetching: Sendable {
    func fetchPostWorkoutHeartRateRecovery(endDate: Date) async -> PostWorkoutHeartRateRecovery?
}

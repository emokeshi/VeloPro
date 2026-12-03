//
//  RideGearAnalyticsProcessor.swift
//  VeloPro
//
//  E-TUBE 同款纯逻辑齿比与飞轮使用率分析引擎（全链路 nonisolated Sendable）：
//  - 直接从轨迹 `[TrackPoint]` 毫秒级计算，零 SwiftData Schema 迁移风险；
//  - 严格复用 `RideMotionThresholds` 离线移动口径（`>= 0.7 m/s`、`<= 10s` 连续段），剔除红灯静止堆积；
//  - 统计前后拨及总换挡次数（内置单拍异常跳回防抖），输出单盘 12 槽或双盘大/小盘双组统计、主力齿比、时间加权平均齿比及每档联动均速/非零均踏频。
//

import Foundation

/// 单个飞轮档位槽统计模型（用于 E-TUBE 12 速柱状图与点选明细）。
nonisolated struct RideGearCogStat: Equatable, Sendable, Identifiable {
    /// 前拨档位索引（单盘为 nil，双盘为 1 = 小盘 / 2 = 大盘）。
    let frontGearIndex: Int?
    /// 后拨档位索引（1 = 最轻最大飞轮，12 = 最重 11T）。
    let rearGearIndex: Int
    /// 前盘齿数。
    let frontTeeth: Int
    /// 后飞轮齿数。
    let rearTeeth: Int
    /// 齿比（`frontTeeth / rearTeeth`）。
    let gearRatio: Double
    /// 在该档位有效移动总时长（秒）。
    let durationSeconds: TimeInterval
    /// 占整场有效档位移动总时长的百分比（`0...100`）。
    let usagePercentage: Double
    /// 在该档位下的时间加权平均速度（km/h，无使用时为 nil）。
    let averageSpeedKmh: Double?
    /// 在该档位下的非零时间加权平均踏频（RPM，无有效非零踏频时为 nil）。
    let averageCadenceRpm: Int?

    var id: String {
        "\(frontGearIndex ?? 0)-\(rearGearIndex)"
    }

    var combinationText: String {
        "\(frontTeeth)×\(rearTeeth)T"
    }
}

/// 单个前盘对应的飞轮使用分组（单盘 1 组 12 槽；双盘为大盘/小盘 2 组）。
nonisolated struct RideGearChainringGroup: Equatable, Sendable, Identifiable {
    let id: String
    let frontGearIndex: Int?
    let frontTeeth: Int
    let title: String
    let totalDurationSeconds: TimeInterval
    let usagePercentage: Double
    /// 按 `rearGearIndex` 从 1（最轻最大飞）到 `N`（最重最小飞）有序排列。
    let cogs: [RideGearCogStat]
}

/// 整场骑行的档位与齿比分析汇总。
nonisolated struct RideGearUsageSummary: Equatable, Sendable {
    let totalShifts: Int
    let frontShifts: Int
    let rearShifts: Int
    let isSingleChainring: Bool
    let frontTeethSummary: String
    /// 规格副标（例如 `52T · 11-34T` 或 `52-36T · 11-34T`）。
    let cassetteLabel: String
    let totalGearMovingSeconds: TimeInterval
    let groups: [RideGearChainringGroup]
    let mostUsedCog: RideGearCogStat
    let weightedAverageRatio: Double
}

/// E-TUBE 风格档位明细文案格式化器（纯逻辑，供卡片与单测复用）。
nonisolated enum RideGearDetailFormatter: Sendable {
    /// 格式化档位使用时长（例如 `18分24秒`、`1小时05分`、`42秒`）。
    static func durationText(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds.rounded() : 0))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            if minutes > 0 {
                return String(format: "%d小时%02d分", hours, minutes)
            }
            return "\(hours)小时"
        }
        if minutes > 0 {
            return String(format: "%d分%02d秒", minutes, secs)
        }
        return "\(secs)秒"
    }

    /// 格式化柱顶或明细中的占比百分比文本（如 `26%`、`<1%`、`0%`）。
    static func percentageText(_ percentage: Double) -> String {
        guard percentage.isFinite, percentage > 0 else { return "0%" }
        if percentage < 0.5 {
            return "<1%"
        }
        return "\(Int(percentage.rounded()))%"
    }

    /// 格式化选中单根飞轮柱时的单行明细文案：
    /// `52×17T (7档) · 18分24秒 (26%) · 均速 29.4 km/h · 踏频 88 RPM`（无踏频自动省略）。
    static func selectedCogLine(for cog: RideGearCogStat) -> String {
        var parts: [String] = []
        parts.append("\(cog.combinationText) (\(cog.rearGearIndex)档)")
        if cog.durationSeconds > 0 {
            parts.append("\(durationText(cog.durationSeconds)) (\(percentageText(cog.usagePercentage)))")
        } else {
            parts.append("未使用")
        }
        if let speedKmh = cog.averageSpeedKmh, speedKmh.isFinite, speedKmh > 0 {
            parts.append(String(format: "均速 %.1f km/h", speedKmh))
        }
        if let cadence = cog.averageCadenceRpm, cadence > 0 {
            parts.append("踏频 \(cadence) RPM")
        }
        return parts.joined(separator: " · ")
    }
}

/// 纯逻辑档位与齿比分析引擎。
nonisolated enum RideGearAnalyticsProcessor: Sendable {
    private static let defaultTickDurationSeconds: TimeInterval = 1.0

    private struct MovingGearSample {
        let timestamp: Date
        let dt: TimeInterval
        let frontIndex: Int?
        let rearIndex: Int
        let frontTeeth: Int
        let rearTeeth: Int
        let speedMps: Double
        let cadenceRpm: Int?
    }

    private struct CogAccumulator {
        var durationSeconds: TimeInterval = 0
        var speedWeightedSumMps: Double = 0
        var cadenceDurationSeconds: TimeInterval = 0
        var cadenceWeightedSumRpm: Double = 0
    }

    /// 分析整场轨迹的 Shimano Di2 档位与齿比分布；若无有效移动档位数据则返回 `nil`。
    static func analyze(
        trackPoints: [TrackPoint],
        fallbackDrivetrain: Di2DrivetrainConfig = .default1x52
    ) -> RideGearUsageSummary? {
        guard !trackPoints.isEmpty else { return nil }

        let orderedPoints: [TrackPoint] = isNonDecreasingTimestamps(trackPoints)
            ? trackPoints
            : trackPoints.sorted { $0.timestamp < $1.timestamp }

        let inferredCassette = inferCassettePreset(
            from: orderedPoints,
            fallback: fallbackDrivetrain.cassettePreset
        )

        var movingSamples: [MovingGearSample] = []
        movingSamples.reserveCapacity(orderedPoints.count)

        for idx in orderedPoints.indices {
            let point = orderedPoints[idx]
            guard point.speed.isFinite,
                  point.speed >= RideMotionThresholds.offlineMovingSpeedMetersPerSecond else {
                continue
            }
            guard let resolved = resolveSampleGear(
                for: point,
                inferredCassette: inferredCassette,
                fallbackDrivetrain: fallbackDrivetrain
            ) else {
                continue
            }

            let dt = resolvedPointDuration(at: idx, in: orderedPoints)
            guard dt > 0 else { continue }

            let validCadence: Int? = if let rpm = point.cadence,
                                        rpm > 0,
                                        Double(rpm) <= CadenceMetricsProcessor.maxValidRPM {
                rpm
            } else {
                nil
            }

            movingSamples.append(
                MovingGearSample(
                    timestamp: point.timestamp,
                    dt: dt,
                    frontIndex: resolved.frontIndex,
                    rearIndex: resolved.rearIndex,
                    frontTeeth: resolved.frontTeeth,
                    rearTeeth: resolved.rearTeeth,
                    speedMps: max(0, point.speed),
                    cadenceRpm: validCadence
                )
            )
        }

        guard !movingSamples.isEmpty else { return nil }

        let totalGearMovingSeconds = movingSamples.reduce(0.0) { $0 + $1.dt }
        guard totalGearMovingSeconds > 0 else { return nil }

        // 判断单盘 vs 双盘：只要出现有效前拨档位索引，或观测到多个不同前盘齿数，则按双盘分组展示
        let observedFrontIndices = Set(movingSamples.compactMap(\.frontIndex))
        let observedFrontTeeth = Set(movingSamples.map(\.frontTeeth))
        let isSingleChainring = observedFrontIndices.isEmpty && observedFrontTeeth.count <= 1

        // 确定后飞轮槽位数（默认 12 速，兼容观测到的更大后飞轮索引上限 13）
        let maxObservedRearIndex = movingSamples.map(\.rearIndex).max() ?? inferredCassette.cogTeeth.count
        let slotCount = max(inferredCassette.cogTeeth.count, min(13, maxObservedRearIndex))

        // 构建每个飞轮槽位的齿数表：以推断飞轮为基底，优先保留轨迹实际记录齿数
        var slotRearTeeth: [Int: Int] = [:]
        for (offset, teeth) in inferredCassette.cogTeeth.enumerated() {
            slotRearTeeth[offset + 1] = teeth
        }
        var rearTeethVotes: [Int: [Int: TimeInterval]] = [:]
        for sample in movingSamples {
            rearTeethVotes[sample.rearIndex, default: [:]][sample.rearTeeth, default: 0] += sample.dt
        }
        for (rearIdx, votes) in rearTeethVotes {
            if let dominantTeeth = votes.max(by: { lhs, rhs in
                lhs.value < rhs.value || (lhs.value == rhs.value && lhs.key < rhs.key)
            })?.key {
                slotRearTeeth[rearIdx] = dominantTeeth
            }
        }

        // 计算换挡次数（过滤单拍异常跳回防抖）
        let (frontShifts, rearShifts) = countDebouncedShifts(
            in: movingSamples,
            isSingleChainring: isSingleChainring
        )
        let totalShifts = frontShifts + rearShifts

        // 汇总每组每槽的耗时、均速与非零均踏频
        let groups: [RideGearChainringGroup]
        let frontTeethSummary: String

        if isSingleChainring {
            let dominantFrontTeeth = dominantValue(
                from: movingSamples.map { ($0.frontTeeth, $0.dt) }
            ) ?? fallbackDrivetrain.chainring.frontTeeth(for: nil)

            var accumulators: [Int: CogAccumulator] = [:]
            for sample in movingSamples {
                var acc = accumulators[sample.rearIndex, default: CogAccumulator()]
                acc.durationSeconds += sample.dt
                acc.speedWeightedSumMps += sample.speedMps * sample.dt
                if let rpm = sample.cadenceRpm {
                    acc.cadenceDurationSeconds += sample.dt
                    acc.cadenceWeightedSumRpm += Double(rpm) * sample.dt
                }
                accumulators[sample.rearIndex] = acc
            }

            let cogs = buildCogStats(
                frontGearIndex: nil,
                frontTeeth: dominantFrontTeeth,
                slotCount: slotCount,
                slotRearTeeth: slotRearTeeth,
                accumulators: accumulators,
                totalGearMovingSeconds: totalGearMovingSeconds
            )
            frontTeethSummary = "\(dominantFrontTeeth)T"
            groups = [
                RideGearChainringGroup(
                    id: "single",
                    frontGearIndex: nil,
                    frontTeeth: dominantFrontTeeth,
                    title: frontTeethSummary,
                    totalDurationSeconds: totalGearMovingSeconds,
                    usagePercentage: 100.0,
                    cogs: cogs
                ),
            ]
        } else {
            let (smallRingTeeth, largeRingTeeth) = resolveDoubleChainringTeeth(
                from: movingSamples,
                fallback: fallbackDrivetrain.chainring
            )

            var smallAccumulators: [Int: CogAccumulator] = [:]
            var largeAccumulators: [Int: CogAccumulator] = [:]
            var smallTotalDuration: TimeInterval = 0
            var largeTotalDuration: TimeInterval = 0

            for sample in movingSamples {
                let isSmallRing: Bool
                if let fIdx = sample.frontIndex {
                    isSmallRing = (fIdx == 1)
                } else {
                    isSmallRing = abs(sample.frontTeeth - smallRingTeeth) < abs(sample.frontTeeth - largeRingTeeth)
                }

                if isSmallRing {
                    var acc = smallAccumulators[sample.rearIndex, default: CogAccumulator()]
                    acc.durationSeconds += sample.dt
                    acc.speedWeightedSumMps += sample.speedMps * sample.dt
                    if let rpm = sample.cadenceRpm {
                        acc.cadenceDurationSeconds += sample.dt
                        acc.cadenceWeightedSumRpm += Double(rpm) * sample.dt
                    }
                    smallAccumulators[sample.rearIndex] = acc
                    smallTotalDuration += sample.dt
                } else {
                    var acc = largeAccumulators[sample.rearIndex, default: CogAccumulator()]
                    acc.durationSeconds += sample.dt
                    acc.speedWeightedSumMps += sample.speedMps * sample.dt
                    if let rpm = sample.cadenceRpm {
                        acc.cadenceDurationSeconds += sample.dt
                        acc.cadenceWeightedSumRpm += Double(rpm) * sample.dt
                    }
                    largeAccumulators[sample.rearIndex] = acc
                    largeTotalDuration += sample.dt
                }
            }

            let largeCogs = buildCogStats(
                frontGearIndex: 2,
                frontTeeth: largeRingTeeth,
                slotCount: slotCount,
                slotRearTeeth: slotRearTeeth,
                accumulators: largeAccumulators,
                totalGearMovingSeconds: totalGearMovingSeconds
            )
            let smallCogs = buildCogStats(
                frontGearIndex: 1,
                frontTeeth: smallRingTeeth,
                slotCount: slotCount,
                slotRearTeeth: slotRearTeeth,
                accumulators: smallAccumulators,
                totalGearMovingSeconds: totalGearMovingSeconds
            )

            frontTeethSummary = "\(largeRingTeeth)-\(smallRingTeeth)T"
            groups = [
                RideGearChainringGroup(
                    id: "front-2",
                    frontGearIndex: 2,
                    frontTeeth: largeRingTeeth,
                    title: "大盘 \(largeRingTeeth)T",
                    totalDurationSeconds: largeTotalDuration,
                    usagePercentage: (largeTotalDuration / totalGearMovingSeconds) * 100.0,
                    cogs: largeCogs
                ),
                RideGearChainringGroup(
                    id: "front-1",
                    frontGearIndex: 1,
                    frontTeeth: smallRingTeeth,
                    title: "小盘 \(smallRingTeeth)T",
                    totalDurationSeconds: smallTotalDuration,
                    usagePercentage: (smallTotalDuration / totalGearMovingSeconds) * 100.0,
                    cogs: smallCogs
                ),
            ]
        }

        let allCogs = groups.flatMap(\.cogs)
        guard let mostUsedCog = allCogs.max(by: { lhs, rhs in
            if abs(lhs.durationSeconds - rhs.durationSeconds) > 1e-6 {
                return lhs.durationSeconds < rhs.durationSeconds
            }
            return lhs.rearGearIndex < rhs.rearGearIndex
        }) else {
            return nil
        }

        let weightedRatioNumerator = allCogs.reduce(0.0) { partial, cog in
            partial + cog.gearRatio * cog.durationSeconds
        }
        let weightedAverageRatio = weightedRatioNumerator / totalGearMovingSeconds

        let minCog = slotRearTeeth[slotCount] ?? inferredCassette.cogTeeth.last ?? 11
        let maxCog = slotRearTeeth[1] ?? inferredCassette.cogTeeth.first ?? 34
        let cassetteSpecText = "\(minCog)-\(maxCog)T"
        let cassetteLabel = "\(frontTeethSummary) · \(cassetteSpecText)"

        return RideGearUsageSummary(
            totalShifts: totalShifts,
            frontShifts: frontShifts,
            rearShifts: rearShifts,
            isSingleChainring: isSingleChainring,
            frontTeethSummary: frontTeethSummary,
            cassetteLabel: cassetteLabel,
            totalGearMovingSeconds: totalGearMovingSeconds,
            groups: groups,
            mostUsedCog: mostUsedCog,
            weightedAverageRatio: weightedAverageRatio
        )
    }

    // MARK: - 内部辅助方法

    private static func isNonDecreasingTimestamps(_ points: [TrackPoint]) -> Bool {
        guard points.count >= 2 else { return true }
        for idx in 1..<points.count where points[idx].timestamp < points[idx - 1].timestamp {
            return false
        }
        return true
    }

    private static func resolvedPointDuration(
        at index: Int,
        in points: [TrackPoint]
    ) -> TimeInterval {
        if index > 0 {
            let prevDt = points[index].timestamp.timeIntervalSince(points[index - 1].timestamp)
            if prevDt.isFinite && prevDt > 0 && prevDt <= RideMotionThresholds.offlinePauseGapSeconds {
                return prevDt
            }
        }
        if index + 1 < points.count {
            let nextDt = points[index + 1].timestamp.timeIntervalSince(points[index].timestamp)
            if nextDt.isFinite && nextDt > 0 && nextDt <= RideMotionThresholds.offlinePauseGapSeconds {
                return min(nextDt, defaultTickDurationSeconds)
            }
        }
        return defaultTickDurationSeconds
    }

    private static func inferCassettePreset(
        from points: [TrackPoint],
        fallback: Di2CassettePreset
    ) -> Di2CassettePreset {
        var observedPairs: [(index: Int, teeth: Int)] = []
        for point in points {
            if let idx = point.rearGearIndex, let teeth = point.rearGearTeeth,
               idx >= 1, idx <= 12, teeth > 0 {
                observedPairs.append((idx, teeth))
            }
        }
        guard !observedPairs.isEmpty else { return fallback }

        // 先检查 fallback 是否完全吻合，吻合则直接沿用
        let fallbackMatchesAll = observedPairs.allSatisfy { pair in
            fallback.teeth(forRearIndex: pair.index) == pair.teeth
        }
        if fallbackMatchesAll {
            return fallback
        }

        // 否则寻找吻合度最高的原厂飞轮预设
        let bestPreset = Di2CassettePreset.allCases.max { lhs, rhs in
            let lhsScore = observedPairs.reduce(0) { $0 + (lhs.teeth(forRearIndex: $1.index) == $1.teeth ? 1 : 0) }
            let rhsScore = observedPairs.reduce(0) { $0 + (rhs.teeth(forRearIndex: $1.index) == $1.teeth ? 1 : 0) }
            return lhsScore < rhsScore
        }
        return bestPreset ?? fallback
    }

    private static func resolveSampleGear(
        for point: TrackPoint,
        inferredCassette: Di2CassettePreset,
        fallbackDrivetrain: Di2DrivetrainConfig
    ) -> (frontIndex: Int?, rearIndex: Int, frontTeeth: Int, rearTeeth: Int)? {
        let resolvedRearIndex: Int
        if let rawIdx = point.rearGearIndex, rawIdx >= 1, rawIdx <= 13 {
            resolvedRearIndex = rawIdx
        } else if let rawRearTeeth = point.rearGearTeeth,
                  let matchedOffset = inferredCassette.cogTeeth.firstIndex(of: rawRearTeeth) {
            resolvedRearIndex = matchedOffset + 1
        } else {
            return nil
        }

        let resolvedRearTeeth: Int
        if let rawRearTeeth = point.rearGearTeeth, rawRearTeeth > 0 {
            resolvedRearTeeth = rawRearTeeth
        } else if let presetTeeth = inferredCassette.teeth(forRearIndex: resolvedRearIndex) {
            resolvedRearTeeth = presetTeeth
        } else {
            return nil
        }

        let resolvedFrontIndex: Int? = if let fIdx = point.frontGearIndex, (1...3).contains(fIdx) {
            fIdx
        } else {
            nil
        }

        let resolvedFrontTeeth: Int
        if let rawFrontTeeth = point.frontGearTeeth, rawFrontTeeth > 0 {
            resolvedFrontTeeth = rawFrontTeeth
        } else {
            resolvedFrontTeeth = fallbackDrivetrain.chainring.frontTeeth(for: resolvedFrontIndex)
        }
        guard resolvedFrontTeeth > 0 else { return nil }

        return (resolvedFrontIndex, resolvedRearIndex, resolvedFrontTeeth, resolvedRearTeeth)
    }

    private static func countDebouncedShifts(
        in samples: [MovingGearSample],
        isSingleChainring: Bool
    ) -> (frontShifts: Int, rearShifts: Int) {
        guard samples.count >= 2 else { return (0, 0) }

        var rearSequence = samples.map(\.rearIndex)
        var frontSequence = samples.map(\.frontIndex)

        // 单拍异常跳回防抖：连续采样中出现 A -> B -> A 的孤立 1 拍毛刺，过滤为 A -> A -> A
        if samples.count >= 3 {
            for idx in 1..<(samples.count - 1) {
                let leftGap = samples[idx].timestamp.timeIntervalSince(samples[idx - 1].timestamp)
                let rightGap = samples[idx + 1].timestamp.timeIntervalSince(samples[idx].timestamp)
                let isContinuous = leftGap >= 0
                    && leftGap <= RideMotionThresholds.offlinePauseGapSeconds
                    && rightGap >= 0
                    && rightGap <= RideMotionThresholds.offlinePauseGapSeconds
                guard isContinuous else { continue }

                if rearSequence[idx - 1] == rearSequence[idx + 1],
                   rearSequence[idx] != rearSequence[idx - 1] {
                    rearSequence[idx] = rearSequence[idx - 1]
                }
                if !isSingleChainring,
                   let prevFront = frontSequence[idx - 1],
                   let nextFront = frontSequence[idx + 1],
                   prevFront == nextFront,
                   frontSequence[idx] != prevFront {
                    frontSequence[idx] = prevFront
                }
            }
        }

        var frontShifts = 0
        var rearShifts = 0
        for idx in 1..<samples.count {
            if rearSequence[idx] != rearSequence[idx - 1] {
                rearShifts += 1
            }
            if !isSingleChainring,
               let currFront = frontSequence[idx],
               let prevFront = frontSequence[idx - 1],
               currFront != prevFront {
                frontShifts += 1
            }
        }
        return (frontShifts, rearShifts)
    }

    private static func buildCogStats(
        frontGearIndex: Int?,
        frontTeeth: Int,
        slotCount: Int,
        slotRearTeeth: [Int: Int],
        accumulators: [Int: CogAccumulator],
        totalGearMovingSeconds: TimeInterval
    ) -> [RideGearCogStat] {
        var cogs: [RideGearCogStat] = []
        cogs.reserveCapacity(slotCount)

        for rearIdx in 1...slotCount {
            let rearTeeth = slotRearTeeth[rearIdx] ?? max(11, 35 - rearIdx * 2)
            let ratio = rearTeeth > 0 ? (Double(frontTeeth) / Double(rearTeeth)) : 0
            let acc = accumulators[rearIdx] ?? CogAccumulator()
            let percentage = totalGearMovingSeconds > 0
                ? (acc.durationSeconds / totalGearMovingSeconds) * 100.0
                : 0
            let avgSpeedKmh: Double? = acc.durationSeconds > 0
                ? (acc.speedWeightedSumMps / acc.durationSeconds) * 3.6
                : nil
            let avgCadence: Int? = acc.cadenceDurationSeconds > 0
                ? Int((acc.cadenceWeightedSumRpm / acc.cadenceDurationSeconds).rounded())
                : nil

            cogs.append(
                RideGearCogStat(
                    frontGearIndex: frontGearIndex,
                    rearGearIndex: rearIdx,
                    frontTeeth: frontTeeth,
                    rearTeeth: rearTeeth,
                    gearRatio: ratio,
                    durationSeconds: acc.durationSeconds,
                    usagePercentage: percentage,
                    averageSpeedKmh: avgSpeedKmh,
                    averageCadenceRpm: avgCadence
                )
            )
        }
        return cogs
    }

    private static func resolveDoubleChainringTeeth(
        from samples: [MovingGearSample],
        fallback: Di2ChainringConfig
    ) -> (small: Int, large: Int) {
        let smallVotes = samples.filter { $0.frontIndex == 1 }.map { ($0.frontTeeth, $0.dt) }
        let largeVotes = samples.filter { $0.frontIndex == 2 }.map { ($0.frontTeeth, $0.dt) }

        let fallbackSmall: Int
        let fallbackLarge: Int
        switch fallback {
        case .double2x(let s, let l):
            fallbackSmall = s
            fallbackLarge = l
        case .single1x(let t):
            fallbackLarge = t
            fallbackSmall = max(30, t - 16)
        }

        let small = dominantValue(from: smallVotes) ?? fallbackSmall
        let large = dominantValue(from: largeVotes) ?? fallbackLarge
        return (min(small, large), max(small, large))
    }

    private static func dominantValue(from weighted: [(Int, TimeInterval)]) -> Int? {
        guard !weighted.isEmpty else { return nil }
        var totals: [Int: TimeInterval] = [:]
        for (value, weight) in weighted {
            totals[value, default: 0] += weight
        }
        return totals.max { lhs, rhs in
            lhs.value < rhs.value || (lhs.value == rhs.value && lhs.key < rhs.key)
        }?.key
    }
}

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
    /// 前盘齿数（索引越界或未配置预设表时为 `nil`，绝不编造虚假齿数）。
    let frontTeeth: Int?
    /// 后飞轮齿数（索引越界或未配置预设表时为 `nil`，绝不编造虚假齿数）。
    let rearTeeth: Int?
    /// 齿比（`frontTeeth / rearTeeth`，仅当前后齿数均有效时计算，否则为 `nil`）。
    let gearRatio: Double?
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

    /// 是否具备完整前后齿数（可展示 `52×17T` 与真实齿比）。
    var hasResolvedTeeth: Bool {
        if let frontTeeth, frontTeeth > 0, let rearTeeth, rearTeeth > 0 {
            return true
        }
        return false
    }

    /// 档位展示文本：有真实齿数时输出 `52×17T`，否则如实展示档位索引（如 `13档` 或 `1-13档`）。
    var combinationText: String {
        if let frontTeeth, frontTeeth > 0, let rearTeeth, rearTeeth > 0 {
            return "\(frontTeeth)×\(rearTeeth)T"
        }
        if let frontGearIndex {
            return "\(frontGearIndex)-\(rearGearIndex)档"
        }
        return "\(rearGearIndex)档"
    }

    /// 飞轮柱底部标注文本：有真实齿数时输出齿数，否则如实输出档位索引（如 `13档`）。
    var cogAxisLabel: String {
        if let rearTeeth, rearTeeth > 0 {
            return "\(rearTeeth)"
        }
        return "\(rearGearIndex)档"
    }
}

/// 单个前盘对应的飞轮使用分组（单盘 1 组 12 槽；双盘为大盘/小盘 2 组）。
nonisolated struct RideGearChainringGroup: Equatable, Sendable, Identifiable {
    let id: String
    let frontGearIndex: Int?
    let frontTeeth: Int?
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
    /// 时间加权平均齿比（仅基于具备有效前后齿数的档位加权计算；若全程无有效齿数则为 `nil`）。
    let weightedAverageRatio: Double?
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
        if cog.hasResolvedTeeth {
            parts.append("\(cog.combinationText) (\(cog.rearGearIndex)档)")
        } else {
            parts.append(cog.combinationText)
        }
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
        let frontTeeth: Int?
        let rearTeeth: Int?
        let speedMps: Double
        let cadenceRpm: Int?
    }

    private struct CogAccumulator {
        var durationSeconds: TimeInterval = 0
        var speedWeightedSumMps: Double = 0
        var cadenceDurationSeconds: TimeInterval = 0
        var cadenceWeightedSumRpm: Double = 0
    }

    /// 分析整场轨迹的 Shimano Di2 / 电子变速档位与齿比分布；若无有效移动档位数据则返回 `nil`。
    /// - Note: 不默认强假设 `.default1x52`，无显式配置且轨迹未带齿数时如实按档位索引统计，绝不编造齿数。
    static func analyze(
        trackPoints: [TrackPoint],
        fallbackDrivetrain: Di2DrivetrainConfig? = nil
    ) -> RideGearUsageSummary? {
        guard !trackPoints.isEmpty,
              trackPoints.contains(where: { $0.rearGearIndex != nil || $0.rearGearTeeth != nil }) else {
            return nil
        }

        let orderedPoints: [TrackPoint] = isNonDecreasingTimestamps(trackPoints)
            ? trackPoints
            : trackPoints.sorted { $0.timestamp < $1.timestamp }

        let inferredCassetteCogs = inferCassetteCogs(
            from: orderedPoints,
            fallback: fallbackDrivetrain?.effectiveCassetteCogs
        )

        var movingSamples: [MovingGearSample] = []
        movingSamples.reserveCapacity(orderedPoints.count)

        for idx in orderedPoints.indices {
            let point = orderedPoints[idx]
            guard PhysiologyBounds.isValidSpeedMetersPerSecond(point.speed),
                  point.speed >= RideMotionThresholds.offlineMovingSpeedMetersPerSecond else {
                continue
            }
            guard let resolved = resolveSampleGear(
                for: point,
                inferredCassetteCogs: inferredCassetteCogs,
                fallbackDrivetrain: fallbackDrivetrain
            ) else {
                continue
            }

            let dt = resolvedPointDuration(at: idx, in: orderedPoints)
            guard dt > 0 else { continue }

            let validCadence: Int? = if let rpm = point.cadence,
                                        PhysiologyBounds.isValidCadenceRPM(rpm, allowZero: false) {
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
        let observedFrontTeeth = Set(movingSamples.compactMap(\.frontTeeth))
        let isSingleChainring = observedFrontIndices.isEmpty && observedFrontTeeth.count <= 1

        // 确定后飞轮槽位数（按生效飞轮齿表与观测后拨最大档位动态收敛，最高支持 13 速）
        let maxObservedRearIndex = movingSamples.map(\.rearIndex).max() ?? inferredCassetteCogs?.count ?? 1
        let slotCount = max(
            1,
            max(
                inferredCassetteCogs?.count ?? 0,
                min(Di2DrivetrainConfig.validCassetteSpeedCountRange.upperBound, maxObservedRearIndex)
            )
        )

        // 构建每个飞轮槽位的齿数表：以生效飞轮为基底，优先保留轨迹实际记录齿数（无配置或越界槽位严禁编造虚假齿数）
        var slotRearTeeth: [Int: Int] = [:]
        if let inferredCassetteCogs {
            for (offset, teeth) in inferredCassetteCogs.enumerated() {
                slotRearTeeth[offset + 1] = teeth
            }
        }
        var rearTeethVotes: [Int: [Int: TimeInterval]] = [:]
        for sample in movingSamples {
            if let rearTeeth = sample.rearTeeth, rearTeeth > 0 {
                rearTeethVotes[sample.rearIndex, default: [:]][rearTeeth, default: 0] += sample.dt
            }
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
            let dominantFrontTeeth: Int? = dominantValue(
                from: movingSamples.compactMap { sample in
                    sample.frontTeeth.map { ($0, sample.dt) }
                }
            ) ?? {
                if let fallbackDrivetrain, case .single1x(let t) = fallbackDrivetrain.chainring, t > 0 {
                    return t
                }
                return nil
            }()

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
            frontTeethSummary = dominantFrontTeeth.map { "\($0)T" } ?? "单盘"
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
                fallback: fallbackDrivetrain?.chainring
            )

            var smallAccumulators: [Int: CogAccumulator] = [:]
            var largeAccumulators: [Int: CogAccumulator] = [:]
            var smallTotalDuration: TimeInterval = 0
            var largeTotalDuration: TimeInterval = 0

            for sample in movingSamples {
                let isSmallRing: Bool
                if let fIdx = sample.frontIndex {
                    isSmallRing = (fIdx == 1)
                } else if let sampleFront = sample.frontTeeth,
                          let smallRingTeeth,
                          let largeRingTeeth {
                    isSmallRing = abs(sampleFront - smallRingTeeth) < abs(sampleFront - largeRingTeeth)
                } else {
                    isSmallRing = false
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

            if let largeRingTeeth, let smallRingTeeth {
                frontTeethSummary = "\(largeRingTeeth)-\(smallRingTeeth)T"
            } else {
                frontTeethSummary = "双盘"
            }
            let largeTitle = largeRingTeeth.map { "大盘 \($0)T" } ?? "大盘"
            let smallTitle = smallRingTeeth.map { "小盘 \($0)T" } ?? "小盘"
            groups = [
                RideGearChainringGroup(
                    id: "front-2",
                    frontGearIndex: 2,
                    frontTeeth: largeRingTeeth,
                    title: largeTitle,
                    totalDurationSeconds: largeTotalDuration,
                    usagePercentage: (largeTotalDuration / totalGearMovingSeconds) * 100.0,
                    cogs: largeCogs
                ),
                RideGearChainringGroup(
                    id: "front-1",
                    frontGearIndex: 1,
                    frontTeeth: smallRingTeeth,
                    title: smallTitle,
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

        var weightedRatioNumerator = 0.0
        var weightedRatioDuration: TimeInterval = 0
        for cog in allCogs where cog.durationSeconds > 0 {
            if let ratio = cog.gearRatio, ratio.isFinite, ratio > 0 {
                weightedRatioNumerator += ratio * cog.durationSeconds
                weightedRatioDuration += cog.durationSeconds
            }
        }
        let weightedAverageRatio: Double? = weightedRatioDuration > 0
            ? (weightedRatioNumerator / weightedRatioDuration)
            : nil

        let cassetteSpecText: String
        if let minCog = slotRearTeeth[slotCount], let maxCog = slotRearTeeth[1] {
            cassetteSpecText = "\(minCog)-\(maxCog)T"
        } else {
            cassetteSpecText = "\(slotCount)速"
        }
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

    private static func inferCassetteCogs(
        from points: [TrackPoint],
        fallback: [Int]?
    ) -> [Int]? {
        var observedPairs: [(index: Int, teeth: Int)] = []
        for point in points {
            if let idx = point.rearGearIndex, let teeth = point.rearGearTeeth,
               idx >= 1, idx <= Di2DrivetrainConfig.validCassetteSpeedCountRange.upperBound, teeth > 0 {
                observedPairs.append((idx, teeth))
            }
        }
        guard !observedPairs.isEmpty else { return fallback }

        // 先检查 fallback 是否完全吻合，吻合则直接沿用
        if let fallback {
            let fallbackMatchesAll = observedPairs.allSatisfy { pair in
                pair.index >= 1 && pair.index <= fallback.count && fallback[pair.index - 1] == pair.teeth
            }
            if fallbackMatchesAll {
                return fallback
            }
        }

        // 否则寻找吻合度最高的原厂飞轮预设（至少命中 1 个观测对才采用，否则保留 fallback）
        let bestPreset = Di2CassettePreset.allCases.max { lhs, rhs in
            let lhsScore = observedPairs.reduce(0) { $0 + (lhs.teeth(forRearIndex: $1.index) == $1.teeth ? 1 : 0) }
            let rhsScore = observedPairs.reduce(0) { $0 + (rhs.teeth(forRearIndex: $1.index) == $1.teeth ? 1 : 0) }
            return lhsScore < rhsScore
        }
        if let bestPreset {
            let score = observedPairs.reduce(0) { $0 + (bestPreset.teeth(forRearIndex: $1.index) == $1.teeth ? 1 : 0) }
            if score > 0 {
                return bestPreset.cogTeeth
            }
        }
        return fallback
    }

    private static func resolveSampleGear(
        for point: TrackPoint,
        inferredCassetteCogs: [Int]?,
        fallbackDrivetrain: Di2DrivetrainConfig?
    ) -> (frontIndex: Int?, rearIndex: Int, frontTeeth: Int?, rearTeeth: Int?)? {
        let resolvedRearIndex: Int
        if let rawIdx = point.rearGearIndex,
           rawIdx >= 1,
           rawIdx <= Di2DrivetrainConfig.validCassetteSpeedCountRange.upperBound {
            resolvedRearIndex = rawIdx
        } else if let rawRearTeeth = point.rearGearTeeth,
                  let cogs = inferredCassetteCogs,
                  let matchedOffset = cogs.firstIndex(of: rawRearTeeth) {
            resolvedRearIndex = matchedOffset + 1
        } else {
            return nil
        }

        // 仅有索引无齿数时严格查生效飞轮表；无配置或越界时保持 nil，绝不编造虚假齿数
        let resolvedRearTeeth: Int?
        if let rawRearTeeth = point.rearGearTeeth, rawRearTeeth > 0 {
            resolvedRearTeeth = rawRearTeeth
        } else if let cogs = inferredCassetteCogs,
                  resolvedRearIndex >= 1,
                  resolvedRearIndex <= cogs.count {
            resolvedRearTeeth = cogs[resolvedRearIndex - 1]
        } else {
            resolvedRearTeeth = nil
        }

        let resolvedFrontIndex: Int? = if let fIdx = point.frontGearIndex, (1...3).contains(fIdx) {
            fIdx
        } else {
            nil
        }

        let resolvedFrontTeeth: Int?
        if let rawFrontTeeth = point.frontGearTeeth, rawFrontTeeth > 0 {
            resolvedFrontTeeth = rawFrontTeeth
        } else if let fallbackDrivetrain {
            resolvedFrontTeeth = fallbackDrivetrain.chainring.frontTeeth(for: resolvedFrontIndex)
        } else {
            resolvedFrontTeeth = nil
        }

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
        frontTeeth: Int?,
        slotCount: Int,
        slotRearTeeth: [Int: Int],
        accumulators: [Int: CogAccumulator],
        totalGearMovingSeconds: TimeInterval
    ) -> [RideGearCogStat] {
        var cogs: [RideGearCogStat] = []
        cogs.reserveCapacity(slotCount)

        for rearIdx in 1...slotCount {
            let rearTeeth = slotRearTeeth[rearIdx]
            let ratio: Double? = if let frontTeeth, frontTeeth > 0, let rearTeeth, rearTeeth > 0 {
                Double(frontTeeth) / Double(rearTeeth)
            } else {
                nil
            }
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
        fallback: Di2ChainringConfig?
    ) -> (small: Int?, large: Int?) {
        let smallVotes = samples
            .filter { $0.frontIndex == 1 }
            .compactMap { sample in sample.frontTeeth.map { ($0, sample.dt) } }
        let largeVotes = samples
            .filter { $0.frontIndex == 2 }
            .compactMap { sample in sample.frontTeeth.map { ($0, sample.dt) } }

        let fallbackSmall: Int?
        let fallbackLarge: Int?
        switch fallback {
        case .some(.double2x(let s, let l)):
            fallbackSmall = s > 0 ? s : nil
            fallbackLarge = l > 0 ? l : nil
        case .some(.single1x), .none:
            fallbackSmall = nil
            fallbackLarge = nil
        }

        let small = dominantValue(from: smallVotes) ?? fallbackSmall
        let large = dominantValue(from: largeVotes) ?? fallbackLarge
        if let small, let large {
            return (min(small, large), max(small, large))
        }
        return (small, large)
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

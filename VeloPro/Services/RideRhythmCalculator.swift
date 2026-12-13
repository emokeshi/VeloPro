//
//  RideRhythmCalculator.swift
//  VeloPro
//
//  近 14 天骑行节奏微条纯逻辑计算器（严格 nonisolated Sendable，支持独立单元测试）。
//

import CoreGraphics
import Foundation

/// 供节奏计算器使用的轻量化骑行样本（与持久化层解耦，便于单元测试）。
nonisolated struct RideRhythmSample: Equatable, Sendable {
    let startDate: Date
    let distanceMeters: Double
    let movingTimeSeconds: TimeInterval?
    let trackPointCount: Int?

    init(
        startDate: Date,
        distanceMeters: Double,
        movingTimeSeconds: TimeInterval? = nil,
        trackPointCount: Int? = nil
    ) {
        self.startDate = startDate
        self.distanceMeters = distanceMeters
        self.movingTimeSeconds = movingTimeSeconds
        self.trackPointCount = trackPointCount
    }
}

/// 近 14 天窗口内单日统计桶（索引 0 为 13 天前，索引 13 为今天）。
nonisolated struct RideRhythmDayBucket: Identifiable, Equatable, Sendable {
    let dayIndex: Int
    let dayStart: Date
    let distanceMeters: Double
    let rideCount: Int
    let isToday: Bool
    let normalizedHeightRatio: Double

    var id: Int { dayIndex }

    var distanceKm: Double {
        distanceMeters / 1000.0
    }

    /// 当日存在有效骑行里程（>= 50 m）时为 `true`（渲染高对比竖条，否则渲染静谧淡灰圆点）。
    var hasActivity: Bool {
        distanceMeters >= RideRhythmCalculator.minimumValidDistanceMeters
    }

    /// 当日有骑行且属于今天时启用满饱和高亮标识。
    var isTodayHighlighted: Bool {
        isToday && hasActivity
    }

    /// 按当日里程相对 14 天峰值缩放竖条高度（有骑行日范围 `[minHeight, maxHeight]`，无骑行日返回 0）。
    func barHeight(minHeight: CGFloat = 12.0, maxHeight: CGFloat = 44.0) -> CGFloat {
        guard hasActivity else { return 0 }
        let clampedRatio = min(1.0, max(0.0, normalizedHeightRatio))
        let lower = max(0, minHeight)
        let upper = max(lower, maxHeight)
        return lower + (upper - lower) * CGFloat(clampedRatio)
    }
}

/// 近 14 天骑行节奏与全部历史累计汇总快照。
nonisolated struct RideRhythmSummary: Equatable, Sendable {
    static let windowDayCount = 14

    let days: [RideRhythmDayBucket]
    let recent14DayDistanceMeters: Double
    let recent14DayActiveDays: Int
    let recent14DayRideCount: Int
    let peakDayDistanceMeters: Double
    let allTimeDistanceMeters: Double
    let allTimeRideCount: Int

    var recent14DayDistanceKm: Double {
        recent14DayDistanceMeters / 1000.0
    }

    var allTimeDistanceKm: Double {
        allTimeDistanceMeters / 1000.0
    }

    var hasRideToday: Bool {
        days.last?.isTodayHighlighted ?? false
    }
}

/// 近 14 天骑行节奏微条纯逻辑计算器（按自然日向前连续回溯 14 天，含今天共 14 桶）。
nonisolated enum RideRhythmCalculator: Sendable {
    static let windowDayCount = RideRhythmSummary.windowDayCount
    /// 过滤极短误触/GPS 抖动记录（与云端同步最小有效里程门槛一致）。
    static let minimumValidDistanceMeters = 50.0

    /// 基于轻量化样本计算近 14 天节奏桶与全量统计（跨月/跨年安全，支持同一天多趟累加，自动过滤 `< 50 m` 误触记录）。
    static func summarize(
        samples: [RideRhythmSample],
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> RideRhythmSummary {
        let todayStart = calendar.startOfDay(for: referenceDate)
        let windowStart = calendar.date(
            byAdding: .day,
            value: -(windowDayCount - 1),
            to: todayStart
        ) ?? todayStart

        var bucketDistances = Array(repeating: 0.0, count: windowDayCount)
        var bucketCounts = Array(repeating: 0, count: windowDayCount)

        var allTimeDistanceMeters = 0.0
        var allTimeRideCount = 0
        var recent14DayRideCount = 0

        for sample in samples {
            let safeDistance = sample.distanceMeters.isFinite ? max(0.0, sample.distanceMeters) : 0.0
            if let movingTime = sample.movingTimeSeconds, let pointCount = sample.trackPointCount {
                guard !RideRecord.shouldExcludeFromCloudSync(
                    totalDistance: safeDistance,
                    movingTime: movingTime,
                    trackPointCount: pointCount
                ) else {
                    continue
                }
            } else {
                guard safeDistance >= Self.minimumValidDistanceMeters else {
                    continue
                }
            }

            allTimeDistanceMeters += safeDistance
            allTimeRideCount += 1

            let sampleDayStart = calendar.startOfDay(for: sample.startDate)
            guard let offset = calendar.dateComponents([.day], from: windowStart, to: sampleDayStart).day,
                  offset >= 0,
                  offset < windowDayCount else {
                continue
            }

            bucketDistances[offset] += safeDistance
            bucketCounts[offset] += 1
            recent14DayRideCount += 1
        }

        let peakDayDistanceMeters = bucketDistances.max() ?? 0.0
        let recent14DayDistanceMeters = bucketDistances.reduce(0.0, +)
        let recent14DayActiveDays = bucketDistances.filter { $0 >= Self.minimumValidDistanceMeters }.count

        var days: [RideRhythmDayBucket] = []
        days.reserveCapacity(windowDayCount)

        for index in 0..<windowDayCount {
            let dayStart = calendar.date(byAdding: .day, value: index, to: windowStart) ?? windowStart
            let distance = bucketDistances[index]
            let ratio: Double = if distance >= Self.minimumValidDistanceMeters, peakDayDistanceMeters > 0 {
                min(1.0, max(0.0, distance / peakDayDistanceMeters))
            } else {
                0.0
            }

            days.append(
                RideRhythmDayBucket(
                    dayIndex: index,
                    dayStart: dayStart,
                    distanceMeters: distance,
                    rideCount: bucketCounts[index],
                    isToday: index == windowDayCount - 1,
                    normalizedHeightRatio: ratio
                )
            )
        }

        return RideRhythmSummary(
            days: days,
            recent14DayDistanceMeters: recent14DayDistanceMeters,
            recent14DayActiveDays: recent14DayActiveDays,
            recent14DayRideCount: recent14DayRideCount,
            peakDayDistanceMeters: peakDayDistanceMeters,
            allTimeDistanceMeters: allTimeDistanceMeters,
            allTimeRideCount: allTimeRideCount
        )
    }

    /// 供主线程视图便捷调用的 `RideRecord` 汇总入口。
    @MainActor
    static func summarize(
        rides: [RideRecord],
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> RideRhythmSummary {
        let samples = rides.map { ride in
            RideRhythmSample(
                startDate: ride.startDate,
                distanceMeters: ride.totalDistance,
                movingTimeSeconds: ride.movingTime,
                trackPointCount: ride.trackPointCount
            )
        }
        return summarize(
            samples: samples,
            referenceDate: referenceDate,
            calendar: calendar
        )
    }
}

//
//  RideRhythmCalculatorTests.swift
//  VeloProTests
//
//

import CoreGraphics
import Foundation
import Testing
@testable import VeloPro

@Suite("近 14 天骑行节奏计算器")
struct RideRhythmCalculatorTests {
    private static func makeCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }

    private static func makeDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int = 8,
        minute: Int = 0,
        calendar: Calendar
    ) -> Date {
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )
        return calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }

    @Test("空记录返回 14 个零值分桶，末位标记为今日且不高亮")
    func emptySamplesProducesFourteenZeroBucketsWithTodayFlag() {
        let calendar = Self.makeCalendar()
        let reference = Self.makeDate(year: 2026, month: 3, day: 5, hour: 19, minute: 30, calendar: calendar)

        let summary = RideRhythmCalculator.summarize(
            samples: [],
            referenceDate: reference,
            calendar: calendar
        )

        #expect(summary.days.count == 14)
        #expect(summary.recent14DayDistanceMeters == 0)
        #expect(summary.recent14DayActiveDays == 0)
        #expect(summary.recent14DayRideCount == 0)
        #expect(summary.peakDayDistanceMeters == 0)
        #expect(summary.allTimeDistanceMeters == 0)
        #expect(summary.allTimeRideCount == 0)
        #expect(!summary.hasRideToday)

        for (index, bucket) in summary.days.enumerated() {
            #expect(bucket.dayIndex == index)
            #expect(bucket.distanceMeters == 0)
            #expect(bucket.rideCount == 0)
            #expect(!bucket.hasActivity)
            #expect(!bucket.isTodayHighlighted)
            #expect(bucket.barHeight() == 0)
            #expect(bucket.isToday == (index == 13))
        }
    }

    @Test("跨月 14 天自然日分桶准确包含边界日，窗口外记录仅计入全部历史累计")
    func crossMonthWindowBucketsAndAllTimeTotals() {
        let calendar = Self.makeCalendar()
        // 2026年3月5日往前 13 天为 2026年2月20日（2026 年 2 月共 28 天）
        let reference = Self.makeDate(year: 2026, month: 3, day: 5, hour: 18, minute: 0, calendar: calendar)

        let samples: [RideRhythmSample] = [
            // 窗口外：2月19日（14 天前）
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 2, day: 19, hour: 23, minute: 50, calendar: calendar),
                distanceMeters: 42_000
            ),
            // 窗口首日（桶 0）：2月20日
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 2, day: 20, hour: 6, minute: 15, calendar: calendar),
                distanceMeters: 15_000
            ),
            // 跨月交界日（桶 8）：2月28日
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 2, day: 28, hour: 9, minute: 0, calendar: calendar),
                distanceMeters: 30_000
            ),
            // 3月1日（桶 9）
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 3, day: 1, hour: 16, minute: 20, calendar: calendar),
                distanceMeters: 10_000
            ),
            // 今日（桶 13）：3月5日
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 3, day: 5, hour: 7, minute: 45, calendar: calendar),
                distanceMeters: 20_000
            ),
        ]

        let summary = RideRhythmCalculator.summarize(
            samples: samples,
            referenceDate: reference,
            calendar: calendar
        )

        #expect(summary.days.count == 14)
        #expect(calendar.isDate(
            summary.days[0].dayStart,
            inSameDayAs: Self.makeDate(year: 2026, month: 2, day: 20, calendar: calendar)
        ))
        #expect(calendar.isDate(
            summary.days[8].dayStart,
            inSameDayAs: Self.makeDate(year: 2026, month: 2, day: 28, calendar: calendar)
        ))
        #expect(calendar.isDate(
            summary.days[9].dayStart,
            inSameDayAs: Self.makeDate(year: 2026, month: 3, day: 1, calendar: calendar)
        ))
        #expect(calendar.isDate(
            summary.days[13].dayStart,
            inSameDayAs: Self.makeDate(year: 2026, month: 3, day: 5, calendar: calendar)
        ))

        #expect(summary.days[0].distanceMeters == 15_000)
        #expect(summary.days[8].distanceMeters == 30_000)
        #expect(summary.days[9].distanceMeters == 10_000)
        #expect(summary.days[13].distanceMeters == 20_000)
        #expect(summary.days[1].distanceMeters == 0)

        #expect(abs(summary.recent14DayDistanceKm - 75.0) < 1e-6)
        #expect(summary.recent14DayActiveDays == 4)
        #expect(summary.recent14DayRideCount == 4)
        #expect(summary.peakDayDistanceMeters == 30_000)
        #expect(abs(summary.allTimeDistanceKm - 117.0) < 1e-6)
        #expect(summary.allTimeRideCount == 5)
        #expect(summary.hasRideToday)
        #expect(summary.days[13].isTodayHighlighted)
        #expect(!summary.days[8].isTodayHighlighted)
    }

    @Test("同一天多趟骑行正确累加并按峰值比例缩放微条高度")
    func sameDayMultipleRidesAccumulateAndScaleBarHeights() {
        let calendar = Self.makeCalendar()
        let reference = Self.makeDate(year: 2026, month: 11, day: 25, hour: 21, minute: 0, calendar: calendar)

        let samples: [RideRhythmSample] = [
            // 2 天前（桶 11）：早晚通勤各一趟 -> 累计 25 km
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 11, day: 23, hour: 7, minute: 30, calendar: calendar),
                distanceMeters: 12_000
            ),
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 11, day: 23, hour: 18, minute: 15, calendar: calendar),
                distanceMeters: 13_000
            ),
            // 今日（桶 13）：两趟累计 50 km（峰值）
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 11, day: 25, hour: 6, minute: 20, calendar: calendar),
                distanceMeters: 18_000
            ),
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 11, day: 25, hour: 17, minute: 40, calendar: calendar),
                distanceMeters: 32_000
            ),
        ]

        let summary = RideRhythmCalculator.summarize(
            samples: samples,
            referenceDate: reference,
            calendar: calendar
        )

        #expect(summary.recent14DayActiveDays == 2)
        #expect(summary.recent14DayRideCount == 4)
        #expect(abs(summary.recent14DayDistanceKm - 75.0) < 1e-6)
        #expect(summary.peakDayDistanceMeters == 50_000)

        let twoDaysAgo = summary.days[11]
        let today = summary.days[13]

        #expect(twoDaysAgo.distanceMeters == 25_000)
        #expect(twoDaysAgo.rideCount == 2)
        #expect(abs(twoDaysAgo.normalizedHeightRatio - 0.5) < 1e-6)
        #expect(abs(twoDaysAgo.barHeight(minHeight: 12, maxHeight: 44) - 28.0) < 1e-6)

        #expect(today.distanceMeters == 50_000)
        #expect(today.rideCount == 2)
        #expect(abs(today.normalizedHeightRatio - 1.0) < 1e-6)
        #expect(abs(today.barHeight(minHeight: 12, maxHeight: 44) - 44.0) < 1e-6)
        #expect(today.isTodayHighlighted)
    }

    @Test("跨年窗口与异常非有限负里程被安全钳制且不触发今日高亮")
    func crossYearWindowAndInvalidDistancesAreSanitized() {
        let calendar = Self.makeCalendar()
        let reference = Self.makeDate(year: 2027, month: 1, day: 4, hour: 10, minute: 0, calendar: calendar)

        let samples: [RideRhythmSample] = [
            // 2026年12月22日（桶 0）
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 12, day: 22, hour: 9, minute: 0, calendar: calendar),
                distanceMeters: 12_500
            ),
            // 2027年1月4日（今日，无效负值与 NaN）
            RideRhythmSample(
                startDate: Self.makeDate(year: 2027, month: 1, day: 4, hour: 8, minute: 0, calendar: calendar),
                distanceMeters: -500
            ),
            RideRhythmSample(
                startDate: Self.makeDate(year: 2027, month: 1, day: 4, hour: 9, minute: 0, calendar: calendar),
                distanceMeters: .nan
            ),
        ]

        let summary = RideRhythmCalculator.summarize(
            samples: samples,
            referenceDate: reference,
            calendar: calendar
        )

        #expect(calendar.isDate(
            summary.days[0].dayStart,
            inSameDayAs: Self.makeDate(year: 2026, month: 12, day: 22, calendar: calendar)
        ))
        #expect(summary.days[0].distanceMeters == 12_500)
        #expect(summary.days[13].distanceMeters == 0)
        #expect(summary.days[13].rideCount == 0)
        #expect(!summary.days[13].hasActivity)
        #expect(!summary.days[13].isTodayHighlighted)
        #expect(!summary.hasRideToday)
        #expect(summary.recent14DayActiveDays == 1)
        #expect(summary.allTimeRideCount == 1)
        #expect(abs(summary.allTimeDistanceKm - 12.5) < 1e-6)
    }

    @Test("小于 50 米的误触与 GPS 抖动记录被过滤，不会归一化为满高橙柱")
    func shortAccidentalRidesUnderFiftyMetersAreFilteredOut() {
        let calendar = Self.makeCalendar()
        let reference = Self.makeDate(year: 2026, month: 11, day: 30, hour: 18, minute: 0, calendar: calendar)

        let jitterOnlySamples: [RideRhythmSample] = [
            RideRhythmSample(
                startDate: Self.makeDate(year: 2026, month: 11, day: 28, hour: 8, minute: 0, calendar: calendar),
                distanceMeters: 49.9
            ),
            RideRhythmSample(
                startDate: reference,
                distanceMeters: 3.0
            ),
        ]

        let jitterSummary = RideRhythmCalculator.summarize(
            samples: jitterOnlySamples,
            referenceDate: reference,
            calendar: calendar
        )
        #expect(jitterSummary.recent14DayActiveDays == 0)
        #expect(jitterSummary.recent14DayRideCount == 0)
        #expect(jitterSummary.peakDayDistanceMeters == 0)
        #expect(jitterSummary.allTimeRideCount == 0)
        #expect(!jitterSummary.hasRideToday)
        #expect(!jitterSummary.days[11].hasActivity)
        #expect(!jitterSummary.days[13].hasActivity)
        #expect(jitterSummary.days[13].barHeight() == 0)

        let exactBoundaryBucket = RideRhythmDayBucket(
            dayIndex: 13,
            dayStart: calendar.startOfDay(for: reference),
            distanceMeters: 49.0,
            rideCount: 1,
            isToday: true,
            normalizedHeightRatio: 1.0
        )
        #expect(!exactBoundaryBucket.hasActivity)
        #expect(exactBoundaryBucket.barHeight() == 0)

        let validSamples = jitterOnlySamples + [
            RideRhythmSample(
                startDate: reference,
                distanceMeters: 50.0
            )
        ]
        let validSummary = RideRhythmCalculator.summarize(
            samples: validSamples,
            referenceDate: reference,
            calendar: calendar
        )
        #expect(validSummary.recent14DayActiveDays == 1)
        #expect(validSummary.allTimeRideCount == 1)
        #expect(validSummary.days[13].hasActivity)
        #expect(validSummary.days[13].distanceMeters == 50.0)
    }
}

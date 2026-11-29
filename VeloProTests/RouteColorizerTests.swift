//
//  RouteColorizerTests.swift
//  VeloProTests
//
//  覆盖 RouteColorizer 纯逻辑引擎：
//  - 速度 5%~95% 分位鲁棒归一化（防单点极速尖峰拉偏、匀速边界）
//  - 高速对应更深色阶的亮度严格单调递减校验
//  - 心率 Z1~Z5 区间平滑着色与局部断流插值
//  - 无心率数据时的优雅回退机制
//  - 空轨迹、单点轨迹、静止点与渐变色标严格递增边界
//

import CoreLocation
import Foundation
import Testing
@testable import VeloPro

@Suite("彩色渐变轨迹引擎：分位归一化、色阶单调性与心率回退")
struct RouteColorizerTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makePoint(
        second: TimeInterval,
        latOffset: Double = 0.0,
        lonOffset: Double = 0.0,
        speed: Double,
        heartRate: Int? = nil
    ) -> TrackPoint {
        TrackPoint(
            timestamp: baseDate.addingTimeInterval(second),
            latitude: 31.2304 + latOffset,
            longitude: 121.4737 + lonOffset,
            altitude: 25.0,
            horizontalAccuracy: 5.0,
            speed: speed,
            heartRate: heartRate,
            estimatedPower: 180.0,
            grade: 0.0,
            distanceFromStart: second * max(0.0, speed)
        )
    }

    // MARK: - 速度分位鲁棒归一化

    @Test("速度 5%~95% 分位鲁棒归一化可防止单点极速尖峰拉偏整体色域")
    func speedQuantileNormalizationResistsSinglePointOutlier() {
        // 构造 30 个常规速度点（4.0 ~ 10.0 m/s）外加 1 个单点 GPS 极速毛刺（45.0 m/s）
        var speeds: [Double] = (0..<30).map { idx in
            4.0 + (Double(idx) / 29.0) * 6.0
        }
        speeds.append(45.0)

        let normalized = RouteColorizer.normalizeSpeeds(speeds)
        #expect(normalized.count == speeds.count)

        // 若无分位截断，10.0 m/s 只会被压扁到 (10-4)/(45-4) ≈ 0.146；
        // 采用 5%~95% 分位后，常规高速点（10.0 m/s）仍应接近色域顶端（>= 0.90）
        let regularHighNormalized = normalized[29]
        let regularLowNormalized = normalized[0]
        let outlierNormalized = normalized[30]

        #expect(regularLowNormalized <= 0.05)
        #expect(regularHighNormalized >= 0.90)
        #expect(outlierNormalized == 1.0)
        #expect(regularHighNormalized > regularLowNormalized + 0.85)
    }

    @Test("匀速轨迹归一化输出稳定有限值，无 NaN 或除零异常")
    func constantSpeedNormalizesCleanlyWithoutNaN() {
        let constant = Array(repeating: 8.5, count: 20)
        let normalized = RouteColorizer.normalizeSpeeds(constant)

        #expect(normalized.count == 20)
        for value in normalized {
            #expect(value.isFinite)
            #expect(abs(value - 0.5) < 1e-6)
        }
    }

    // MARK: - 色阶深浅单调性

    @Test("速度色阶随归一化速度升高严格变深（相对亮度单调递减）")
    func speedPaletteLuminanceStrictlyDecreasesAsSpeedIncreases() {
        let steps = 20
        var previousLuminance = Double.infinity

        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let rgba = RouteColorizer.color(forNormalized: t, mode: .speed)
            let luminance = rgba.relativeLuminance

            #expect(luminance < previousLuminance)
            previousLuminance = luminance
        }
    }

    @Test("加速轨迹的高速段颜色显著深于低速段颜色")
    func acceleratingTrackMapsFasterPointsToDeeperColors() {
        let points: [TrackPoint] = (0..<40).map { i in
            makePoint(
                second: Double(i),
                latOffset: Double(i) * 0.0001,
                speed: 3.0 + Double(i) * 0.25
            )
        }

        let gradient = RouteColorizer.buildGradient(from: points, mode: .speed)
        #expect(gradient.effectiveMode == .speed)
        #expect(gradient.samples.count == points.count)

        let slowLuminance = gradient.samples.first!.color.relativeLuminance
        let midLuminance = gradient.samples[points.count / 2].color.relativeLuminance
        let fastLuminance = gradient.samples.last!.color.relativeLuminance

        #expect(slowLuminance > midLuminance)
        #expect(midLuminance > fastLuminance)
    }

    // MARK: - 心率区间着色

    @Test("心率模式依据 Karvonen HRR 与 Z1~Z5 区间平滑升温并逐级变深")
    func heartRateColoringMapsZonesMonotonically() {
        let maxHR = 190
        let restHR = 60
        // HRR = 130 -> 50% HRR = 125, 60% = 138, 70% = 151, 80% = 164, 90% = 177
        let zoneHeartRates = [125, 144, 158, 170, 182] // Z1 -> Z2 -> Z3 -> Z4 -> Z5

        var prevNormalized = -1.0
        var prevLuminance = Double.infinity

        for hr in zoneHeartRates {
            let normalized = RouteColorizer.normalizeHeartRate(
                Double(hr),
                maxHeartRate: maxHR,
                restingHeartRate: restHR
            )
            let luminance = RouteColorizer.color(forNormalized: normalized, mode: .heartRate).relativeLuminance

            #expect(normalized > prevNormalized)
            #expect(luminance < prevLuminance)

            prevNormalized = normalized
            prevLuminance = luminance
        }

        // 相同绝对心率在不同最大心率设定下应体现相对强度差异
        let lowMaxRatio = RouteColorizer.normalizeHeartRate(150, maxHeartRate: 165)
        let highMaxRatio = RouteColorizer.normalizeHeartRate(150, maxHeartRate: 205)
        #expect(lowMaxRatio > highMaxRatio)
    }

    @Test("心率轨迹中间短暂断流时平滑插值且保持心率着色模式")
    func heartRateModeInterpolatesBriefMissingSamples() {
        let points = [
            makePoint(second: 0, latOffset: 0.0000, speed: 8.0, heartRate: 120),
            makePoint(second: 1, latOffset: 0.0001, speed: 8.0, heartRate: nil),
            makePoint(second: 2, latOffset: 0.0002, speed: 8.0, heartRate: nil),
            makePoint(second: 3, latOffset: 0.0003, speed: 8.0, heartRate: 180),
        ]

        let gradient = RouteColorizer.buildGradient(from: points, mode: .heartRate, maxHeartRate: 190)
        #expect(gradient.hasHeartRateData)
        #expect(gradient.effectiveMode == .heartRate)
        #expect(gradient.samples.count == 4)

        // 中间两个插值点强度应严格介于起点与终点之间
        #expect(gradient.samples[1].normalizedIntensity > gradient.samples[0].normalizedIntensity)
        #expect(gradient.samples[2].normalizedIntensity > gradient.samples[1].normalizedIntensity)
        #expect(gradient.samples[3].normalizedIntensity > gradient.samples[2].normalizedIntensity)
    }

    // MARK: - 无心率优雅回退

    @Test("无心率数据时请求心率着色自动优雅回退为速度着色")
    func heartRateModeGracefullyFallsBackToSpeedWhenHeartRateAbsent() {
        let points: [TrackPoint] = (0..<15).map { i in
            makePoint(
                second: Double(i),
                latOffset: Double(i) * 0.0001,
                speed: 4.0 + Double(i) * 0.5,
                heartRate: nil
            )
        }

        let hrRequested = RouteColorizer.buildGradient(from: points, mode: .heartRate)
        let speedDirect = RouteColorizer.buildGradient(from: points, mode: .speed)

        #expect(!hrRequested.hasHeartRateData)
        #expect(hrRequested.requestedMode == .heartRate)
        #expect(hrRequested.effectiveMode == .speed)
        #expect(hrRequested.samples == speedDirect.samples)
        #expect(hrRequested.gradientStops == speedDirect.gradientStops)

        // 非法 <= 0 心率同样视为无有效心率数据
        let zeroHRPoints = points.map {
            makePoint(second: $0.timestamp.timeIntervalSince(baseDate), latOffset: $0.latitude - 31.2304, speed: $0.speed, heartRate: 0)
        }
        let zeroHRGradient = RouteColorizer.buildGradient(from: zeroHRPoints, mode: .heartRate)
        #expect(!zeroHRGradient.hasHeartRateData)
        #expect(zeroHRGradient.effectiveMode == .speed)
    }

    // MARK: - 空轨迹、单点与色标边界

    @Test("空轨迹与单点轨迹安全处理且无崩溃")
    func handlesEmptyAndSinglePointBoundaries() {
        let emptyGradient = RouteColorizer.buildGradient(from: [], mode: .speed)
        #expect(emptyGradient.samples.isEmpty)
        #expect(emptyGradient.gradientStops.isEmpty)
        #expect(emptyGradient.effectiveMode == .speed)

        let single = [makePoint(second: 0, speed: 9.0, heartRate: 145)]
        let singleGradient = RouteColorizer.buildGradient(from: single, mode: .heartRate, maxHeartRate: 190)
        #expect(singleGradient.samples.count == 1)
        #expect(singleGradient.effectiveMode == .heartRate)
        #expect(singleGradient.gradientStops.count == 1)
        #expect(singleGradient.gradientStops[0].location == 0.0)
    }

    @Test("超长轨迹的渐变色标严格递增、首尾为 0 与 1 且遵守点数预算")
    func gradientStopsAreStrictlyIncreasingAndBoundedForLargeTracks() {
        let points: [TrackPoint] = (0..<3_000).map { i in
            makePoint(
                second: Double(i),
                latOffset: Double(i) * 0.00005,
                lonOffset: sin(Double(i) / 100.0) * 0.0002,
                speed: 6.0 + sin(Double(i) / 40.0) * 3.5,
                heartRate: 140 + (i % 35)
            )
        }

        let maxStops = 120
        let gradient = RouteColorizer.buildGradient(
            from: points,
            mode: .speed,
            maxRoutePoints: 800,
            maxStops: maxStops
        )

        #expect(gradient.samples.count <= 800)
        #expect(gradient.gradientStops.count >= 2)
        #expect(gradient.gradientStops.count <= maxStops)
        #expect(gradient.gradientStops.first?.location == 0.0)
        #expect(gradient.gradientStops.last?.location == 1.0)

        for idx in 1..<gradient.gradientStops.count {
            #expect(gradient.gradientStops[idx].location > gradient.gradientStops[idx - 1].location)
        }
    }

    @Test("全 0 速度或极低速轨迹映射为清浅低速色，绝不涂成高速深红色")
    func zeroAndVeryLowSpeedTracksNeverMapToHighSpeedRed() {
        let zeroPoints: [TrackPoint] = (0..<20).map { i in
            makePoint(second: Double(i), latOffset: Double(i) * 0.0001, speed: 0.0)
        }
        let zeroGradient = RouteColorizer.buildGradient(from: zeroPoints, mode: .speed)
        #expect(zeroGradient.samples.count == 20)
        for sample in zeroGradient.samples {
            #expect(sample.normalizedIntensity <= 0.20)
            #expect(sample.color.relativeLuminance > 0.70)
            #expect(sample.color.red < 0.70)
        }

        let slowPoints: [TrackPoint] = (0..<20).map { i in
            makePoint(second: Double(i), latOffset: Double(i) * 0.0001, speed: 0.4 + Double(i % 3) * 0.15)
        }
        let slowGradient = RouteColorizer.buildGradient(from: slowPoints, mode: .speed)
        for sample in slowGradient.samples {
            #expect(sample.normalizedIntensity <= 0.20)
            #expect(sample.color.relativeLuminance > 0.70)
            #expect(sample.color.red < 0.70)
        }
    }

    @Test("buildColorSegments 将长轨迹切分为 60~100 段首尾重叠 1 点的连续矢量微段")
    func buildColorSegmentsProducesOverlappingContinuousSegments() {
        let points: [TrackPoint] = (0..<400).map { i in
            makePoint(
                second: Double(i),
                latOffset: Double(i) * 0.0001,
                speed: 5.0 + Double(i % 20) * 0.4
            )
        }

        let gradient = RouteColorizer.buildGradient(from: points, mode: .speed)
        let coords = gradient.samples.map(\.coordinate)
        let segments = RouteColorizer.buildColorSegments(
            from: gradient,
            coordinates: coords,
            targetSegmentCount: 80
        )

        #expect((60...100).contains(segments.count))
        for idx in 1..<segments.count {
            let prevLast = segments[idx - 1].coordinates.last!
            let currFirst = segments[idx].coordinates.first!
            #expect(prevLast.latitude == currFirst.latitude)
            #expect(prevLast.longitude == currFirst.longitude)
        }
    }
}

//
//  RideAnalyticsProcessorTests.swift
//  VeloProTests
//
//  覆盖 RideAnalyticsProcessor 纯逻辑：
//  - ChartDownsampler：空数组、短数组、万级长数组点数上限、首尾保留、局部极值保留与最近点查找
//  - RideSplitCalculator：整公里分段、末段非整公里余量、跨边界线性插值、均速/均心率/均功率与净爬升守恒
//  - HeartRateZoneAnalyzer 与 ChartElevationScale 边界校验
//

import Foundation
import Testing
@testable import VeloPro

@Suite("骑行历史数据分析引擎：降采样、每公里分段与心率区间")
struct RideAnalyticsProcessorTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makePoint(
        second: TimeInterval,
        distanceMeters: Double,
        altitude: Double = 50.0,
        speed: Double = 8.0,
        heartRate: Int? = 150,
        power: Double = 200.0,
        grade: Double = 0.0,
        cadence: Int? = nil
    ) -> TrackPoint {
        TrackPoint(
            timestamp: baseDate.addingTimeInterval(second),
            latitude: 31.2304 + distanceMeters * 0.000008,
            longitude: 121.4737 + distanceMeters * 0.000008,
            altitude: altitude,
            horizontalAccuracy: 5.0,
            speed: speed,
            heartRate: heartRate,
            estimatedPower: power,
            grade: grade,
            distanceFromStart: distanceMeters,
            cadence: cadence
        )
    }

    // MARK: - ChartDownsampler 测试

    @Test("ChartDownsampler 对空数组与短数组保持精确无损返回")
    func downsamplerHandlesEmptyAndShortArrays() {
        let emptyResult = ChartDownsampler.downsample([], maxPoints: 260)
        #expect(emptyResult.isEmpty)

        let single = [makePoint(second: 0, distanceMeters: 0)]
        #expect(ChartDownsampler.downsample(single, maxPoints: 260) == single)
        #expect(ChartDownsampler.downsample(single, maxPoints: 1) == single)
        #expect(ChartDownsampler.downsample(single, maxPoints: 0).isEmpty)

        let shortPoints = (0..<40).map { i in
            makePoint(
                second: Double(i),
                distanceMeters: Double(i) * 8.0,
                altitude: 50.0 + Double(i) * 0.2,
                speed: 8.0 + Double(i % 5) * 0.5
            )
        }
        let shortResult = ChartDownsampler.downsample(shortPoints, maxPoints: 260)
        #expect(shortResult.count == shortPoints.count)
        #expect(shortResult == shortPoints)

        // maxPoints = 2 仅保留精确首尾点
        let endpointsOnly = ChartDownsampler.downsample(shortPoints, maxPoints: 2)
        #expect(endpointsOnly.count == 2)
        #expect(endpointsOnly.first == shortPoints.first)
        #expect(endpointsOnly.last == shortPoints.last)
    }

    @Test("ChartDownsampler 对万级长数组严格控制输出上限并保留首尾与局部极值")
    func downsamplerCapsLargeTracksAndPreservesEndpointsAndExtrema() {
        let totalCount = 12_000
        let peakIndex = 3_456
        let valleyIndex = 8_765

        let largePoints: [TrackPoint] = (0..<totalCount).map { i in
            let baseSpeed: Double
            if i == peakIndex {
                baseSpeed = 22.5 // 81 km/h 下坡极速尖峰
            } else if i == valleyIndex {
                baseSpeed = 0.5  // 急弯减速谷值
            } else {
                baseSpeed = 8.0 + sin(Double(i) / 180.0) * 2.0
            }

            return makePoint(
                second: Double(i),
                distanceMeters: Double(i) * 7.5,
                altitude: 100.0 + sin(Double(i) / 400.0) * 45.0,
                speed: baseSpeed,
                heartRate: 140 + (i % 30),
                power: 180.0 + Double(i % 40)
            )
        }

        let targetBudget = 260
        let sampled = ChartDownsampler.downsample(
            largePoints,
            metric: .speed,
            maxPoints: targetBudget
        )

        #expect(sampled.count <= targetBudget)
        #expect(sampled.count >= 200)
        #expect(sampled.first == largePoints.first)
        #expect(sampled.last == largePoints.last)

        // 验证单调时间与单调距离顺序不被打乱
        for idx in 1..<sampled.count {
            #expect(sampled[idx].timestamp > sampled[idx - 1].timestamp)
            #expect(sampled[idx].distanceFromStart >= sampled[idx - 1].distanceFromStart)
        }

        // 验证注入的局部极值点被准确保留
        #expect(sampled.contains(largePoints[peakIndex]))
        #expect(sampled.contains(largePoints[valleyIndex]))
    }

    @Test("ChartDownsampler 在心率全缺失时自动回退至海拔极值且遵守上限")
    func downsamplerHandlesMissingHeartRateGracefully() {
        let points: [TrackPoint] = (0..<1_500).map { i in
            let altitudeOffset: Double = i == 777 ? 320.0 : Double(i % 50)
            return makePoint(
                second: Double(i),
                distanceMeters: Double(i) * 6.0,
                altitude: 20.0 + altitudeOffset,
                speed: 6.0,
                heartRate: nil
            )
        }

        let sampled = ChartDownsampler.downsample(points, metric: .heartRate, maxPoints: 240)
        #expect(sampled.count <= 240)
        #expect(sampled.first == points.first)
        #expect(sampled.last == points.last)
        #expect(sampled.contains(points[777]))
    }

    @Test("ChartDownsampler.nearestPoint 按累计距离精准匹配最近轨迹点")
    func nearestPointFindsClosestSampleByDistance() {
        let points = [
            makePoint(second: 0, distanceMeters: 0),
            makePoint(second: 100, distanceMeters: 1_000),
            makePoint(second: 200, distanceMeters: 2_000),
            makePoint(second: 300, distanceMeters: 3_000),
        ]

        #expect(ChartDownsampler.nearestPoint(in: [], toDistanceKm: 1.0) == nil)
        #expect(ChartDownsampler.nearestPoint(in: points, toDistanceKm: -0.5) == points[0])
        #expect(ChartDownsampler.nearestPoint(in: points, toDistanceKm: 0.4) == points[0])
        #expect(ChartDownsampler.nearestPoint(in: points, toDistanceKm: 0.6) == points[1])
        #expect(ChartDownsampler.nearestPoint(in: points, toDistanceKm: 2.0) == points[2])
        #expect(ChartDownsampler.nearestPoint(in: points, toDistanceKm: 9.9) == points[3])
    }

    // MARK: - RideSplitCalculator 测试

    @Test("RideSplitCalculator 对空数组、单点与零里程轨迹返回空分段")
    func splitCalculatorReturnsEmptyForDegenerateTracks() {
        #expect(RideSplitCalculator.calculateSplits(from: []).isEmpty)
        #expect(RideSplitCalculator.calculateSplits(from: [makePoint(second: 0, distanceMeters: 0)]).isEmpty)

        let stationary = [
            makePoint(second: 0, distanceMeters: 0),
            makePoint(second: 10, distanceMeters: 0),
        ]
        #expect(RideSplitCalculator.calculateSplits(from: stationary).isEmpty)
    }

    @Test("RideSplitCalculator 精确计算整公里分段的均速、均心率、均功率与净海拔变化")
    func splitCalculatorComputesExactIntegerKilometerSplits() {
        // 构造 3.0 km 轨迹：
        // - 第 1 km（0~100s）：10 m/s（36 km/h），HR 140，功率 200 W，海拔 100 -> 125 m（+25 m）
        // - 第 2 km（100~300s）：5 m/s（18 km/h），HR 165，功率 260 W，海拔 125 -> 185 m（+60 m）
        // - 第 3 km（300~380s）：12.5 m/s（45 km/h），HR 130，功率 120 W，海拔 185 -> 145 m（-40 m）
        var points: [TrackPoint] = []

        // 第 1 km：100 步，每秒 10 m
        for s in 0...100 {
            points.append(
                makePoint(
                    second: Double(s),
                    distanceMeters: Double(s) * 10.0,
                    altitude: 100.0 + Double(s) * 0.25,
                    speed: 10.0,
                    heartRate: 140,
                    power: 200.0
                )
            )
        }
        // 第 2 km：200 步，每秒 5 m
        for s in 1...200 {
            points.append(
                makePoint(
                    second: 100.0 + Double(s),
                    distanceMeters: 1_000.0 + Double(s) * 5.0,
                    altitude: 125.0 + Double(s) * 0.30,
                    speed: 5.0,
                    heartRate: 165,
                    power: 260.0
                )
            )
        }
        // 第 3 km：80 步，每秒 12.5 m
        for s in 1...80 {
            points.append(
                makePoint(
                    second: 300.0 + Double(s),
                    distanceMeters: 2_000.0 + Double(s) * 12.5,
                    altitude: 185.0 - Double(s) * 0.50,
                    speed: 12.5,
                    heartRate: 130,
                    power: 120.0
                )
            )
        }

        let splits = RideSplitCalculator.calculateSplits(from: points)
        #expect(splits.count == 3)

        // 分段 1
        #expect(splits[0].index == 1)
        #expect(!splits[0].isPartial)
        #expect(abs(splits[0].distanceMeters - 1_000.0) < 0.01)
        #expect(abs(splits[0].duration - 100.0) < 0.01)
        #expect(abs(splits[0].averageSpeed - 10.0) < 0.01)
        #expect(splits[0].averageHeartRate == 140)
        #expect(abs((splits[0].averagePower ?? 0) - 200.0) < 0.5)
        #expect(abs(splits[0].elevationDelta - 25.0) < 0.01)

        // 分段 2（含 100s->101s 从 200W 阶跃至 260W 的 1 秒梯形过渡：(230 + 199*260)/200 = 259.85W）
        #expect(splits[1].index == 2)
        #expect(!splits[1].isPartial)
        #expect(abs(splits[1].distanceMeters - 1_000.0) < 0.01)
        #expect(abs(splits[1].duration - 200.0) < 0.01)
        #expect(abs(splits[1].averageSpeed - 5.0) < 0.01)
        #expect(splits[1].averageHeartRate == 165)
        #expect(abs((splits[1].averagePower ?? 0) - 259.85) < 0.01)
        #expect(abs(splits[1].elevationDelta - 60.0) < 0.01)

        // 分段 3（含 300s->301s 从 260W 阶跃至 120W 的 1 秒梯形过渡：(190 + 79*120)/80 = 120.875W）
        #expect(splits[2].index == 3)
        #expect(!splits[2].isPartial)
        #expect(abs(splits[2].distanceMeters - 1_000.0) < 0.01)
        #expect(abs(splits[2].duration - 80.0) < 0.01)
        #expect(abs(splits[2].averageSpeed - 12.5) < 0.01)
        #expect(splits[2].averageHeartRate == 130)
        #expect(abs((splits[2].averagePower ?? 0) - 120.875) < 0.01)
        #expect(abs(splits[2].elevationDelta - (-40.0)) < 0.01)
    }

    @Test("RideSplitCalculator 精确切分末段非整公里余量并保证跨边界总时长与净爬升守恒")
    func splitCalculatorHandlesPartialFinalSplitAndBoundaryInterpolation() {
        // 故意让采样点不落在 1000m / 2000m 整数边界上：
        // P0: d=0m, t=0s, alt=50m, hr=150, power=180
        // P1: d=1500m, t=150s, alt=80m (+30m -> 20m/km), hr=150, power=180
        // P2: d=2450m, t=245s, alt=70.5m (-9.5m -> -10m/km), hr=160, power=220
        let points = [
            makePoint(second: 0, distanceMeters: 0, altitude: 50.0, speed: 10.0, heartRate: 150, power: 180.0),
            makePoint(second: 150, distanceMeters: 1_500.0, altitude: 80.0, speed: 10.0, heartRate: 150, power: 180.0),
            makePoint(second: 245, distanceMeters: 2_450.0, altitude: 70.5, speed: 10.0, heartRate: 160, power: 220.0),
        ]

        let splits = RideSplitCalculator.calculateSplits(from: points)
        #expect(splits.count == 3)

        // 第 1 km：0~1000m -> 100s, +20m, HR 150, Power 180W
        #expect(splits[0].index == 1)
        #expect(!splits[0].isPartial)
        #expect(abs(splits[0].distanceMeters - 1_000.0) < 0.01)
        #expect(abs(splits[0].duration - 100.0) < 0.01)
        #expect(abs(splits[0].averageSpeed - 10.0) < 0.01)
        #expect(splits[0].averageHeartRate == 150)
        #expect(abs((splits[0].averagePower ?? 0) - 180.0) < 0.1)
        #expect(abs(splits[0].elevationDelta - 20.0) < 0.01)

        // 第 2 km：1000~1500m (+10m, 50s) + 1500~2000m (-5m, 50s) -> 净海拔 +5m, 总时长 100s
        #expect(splits[1].index == 2)
        #expect(!splits[1].isPartial)
        #expect(abs(splits[1].distanceMeters - 1_000.0) < 0.01)
        #expect(abs(splits[1].duration - 100.0) < 0.01)
        #expect(abs(splits[1].averageSpeed - 10.0) < 0.01)
        #expect(abs(splits[1].elevationDelta - 5.0) < 0.01)

        // 末段余量段（第 3 段）：2000~2450m -> 450m, 45s, 净海拔 -4.5m, isPartial == true
        #expect(splits[2].index == 3)
        #expect(splits[2].isPartial)
        #expect(abs(splits[2].distanceMeters - 450.0) < 0.01)
        #expect(abs(splits[2].duration - 45.0) < 0.01)
        #expect(abs(splits[2].averageSpeed - 10.0) < 0.01)
        #expect(abs(splits[2].elevationDelta - (-4.5)) < 0.01)

        // 全局守恒校验
        let totalSplitDistance = splits.reduce(0.0) { $0 + $1.distanceMeters }
        let totalSplitDuration = splits.reduce(0.0) { $0 + $1.duration }
        let totalSplitElevation = splits.reduce(0.0) { $0 + $1.elevationDelta }
        #expect(abs(totalSplitDistance - 2_450.0) < 0.01)
        #expect(abs(totalSplitDuration - 245.0) < 0.01)
        #expect(abs(totalSplitElevation - (70.5 - 50.0)) < 0.01)
    }

    @Test("RideSplitCalculator 在无心率数据时返回 nil 心率并正常计算其他指标")
    func splitCalculatorHandlesNilHeartRate() {
        let points = [
            makePoint(second: 0, distanceMeters: 0, altitude: 10.0, speed: 8.0, heartRate: nil, power: 190.0),
            makePoint(second: 125, distanceMeters: 1_000.0, altitude: 22.0, speed: 8.0, heartRate: nil, power: 210.0),
        ]

        let splits = RideSplitCalculator.calculateSplits(from: points)
        #expect(splits.count == 1)
        #expect(splits[0].averageHeartRate == nil)
        #expect(abs(splits[0].averageSpeed - 8.0) < 0.01)
        #expect(abs((splits[0].averagePower ?? 0) - 200.0) < 0.1)
        #expect(abs(splits[0].elevationDelta - 12.0) < 0.01)
    }

    @Test("RideSplitCalculator 剔除 dt > 10s 暂停间隙与 < 0.7 m/s 红灯静止时长，分段均速与整体移动均速严格自洽")
    func splitCalculatorExcludesPauseGapsAndRedLightStationaryDurations() {
        // 模拟真实城市骑行（约 3.0 km，真实巡航速度 4.61 m/s ≈ 16.6 km/h）：
        // - 第 1 km 内插入 60 秒红灯静止（1Hz，速度 0.0 m/s）与 20 秒缓行推车（0.35 m/s < 0.7 m/s）
        // - 第 2 km 内插入 180 秒自动暂停断档（dt = 180s > 10s，恢复时有 3m 轻微位移）
        // - 第 3 km 内插入 45 秒暂停断档（dt = 45s > 10s，零位移）与 30 秒红灯静止
        let cruiseSpeedMps = 16.6 / 3.6 // ≈ 4.6111 m/s
        var points: [TrackPoint] = []
        var t: TimeInterval = 0
        var dist: Double = 0

        points.append(
            makePoint(second: t, distanceMeters: dist, altitude: 10.0, speed: cruiseSpeedMps, heartRate: 126, power: 60.0)
        )

        func rideDistance(_ meters: Double, heartRate: Int) {
            let steps = Int((meters / cruiseSpeedMps).rounded())
            let stepDist = meters / Double(max(1, steps))
            for _ in 0..<steps {
                t += 1.0
                dist += stepDist
                points.append(
                    makePoint(
                        second: t,
                        distanceMeters: dist,
                        altitude: 10.0,
                        speed: stepDist,
                        heartRate: heartRate,
                        power: 60.0
                    )
                )
            }
        }

        // 第 1 km：先骑 500m，红灯停 60s（0.0 m/s），再低速推车 20s（0.35 m/s，7m），再骑 493m
        rideDistance(500.0, heartRate: 126)
        for _ in 0..<60 {
            t += 1.0
            points.append(
                makePoint(second: t, distanceMeters: dist, altitude: 10.0, speed: 0.0, heartRate: 98, power: 0.0)
            )
        }
        for _ in 0..<20 {
            t += 1.0
            dist += 0.35
            points.append(
                makePoint(second: t, distanceMeters: dist, altitude: 10.0, speed: 0.35, heartRate: 102, power: 0.0)
            )
        }
        rideDistance(493.0, heartRate: 126)

        // 第 2 km：骑 400m，自动暂停 180s（dt = 180s > 10s，带 3m GPS 漂移），再骑 597m
        rideDistance(400.0, heartRate: 124)
        t += 180.0
        dist += 3.0
        points.append(
            makePoint(second: t, distanceMeters: dist, altitude: 10.0, speed: cruiseSpeedMps, heartRate: 110, power: 55.0)
        )
        rideDistance(597.0, heartRate: 124)

        // 第 3 km：骑 600m，暂停 45s（零位移）+ 红灯停 30s，再骑 400m
        rideDistance(600.0, heartRate: 118)
        t += 45.0
        points.append(
            makePoint(second: t, distanceMeters: dist, altitude: 10.0, speed: 0.0, heartRate: 95, power: 0.0)
        )
        for _ in 0..<30 {
            t += 1.0
            points.append(
                makePoint(second: t, distanceMeters: dist, altitude: 10.0, speed: 0.0, heartRate: 95, power: 0.0)
            )
        }
        rideDistance(400.0, heartRate: 118)

        let splits = RideSplitCalculator.calculateSplits(from: points)
        let movingSummary = HealthKitWorkoutImportConverter.analyzeTrackMovingAndStationaryDuration(
            trackPoints: points
        )

        #expect(splits.count == 3)

        // 每公里移动耗时应稳定在约 215~218 秒（约 03:36），绝不会被红灯/暂停拉长到 5~8 分钟
        for split in splits {
            #expect(!split.isPartial)
            #expect(abs(split.distanceMeters - 1_000.0) < 0.05)
            #expect(split.duration >= 205.0 && split.duration <= 225.0)
            let speedKmh = split.averageSpeed * 3.6
            #expect(speedKmh >= 16.0 && speedKmh <= 17.2)
        }

        // 分段总移动时长与整体移动时间口径完全一致，分段加权均速与整体移动均速自洽
        let totalSplitDistance = splits.reduce(0.0) { $0 + $1.distanceMeters }
        let totalSplitDuration = splits.reduce(0.0) { $0 + $1.duration }
        #expect(abs(totalSplitDuration - movingSummary.movingTime) < 1.0)

        let overallSplitSpeedKmh = (totalSplitDistance / totalSplitDuration) * 3.6
        let overallMovingSpeedKmh = (dist / movingSummary.movingTime) * 3.6
        #expect(abs(overallSplitSpeedKmh - overallMovingSpeedKmh) < 0.1)
        #expect(abs(overallSplitSpeedKmh - 16.6) < 0.3)

        // 红灯静止期低心率（95~102 bpm）不应拉低骑行分段心率
        #expect(splits[0].averageHeartRate == 126)
        #expect(splits[1].averageHeartRate == 124)
        #expect(splits[2].averageHeartRate == 118)
    }

    // MARK: - 心率区间与海拔缩放辅助测试

    @Test("HeartRateZoneAnalyzer 输出有序 Z1~Z5 区间并正确归一化百分比")
    func heartRateZoneAnalyzerNormalizesPercentages() {
        let entries = HeartRateZoneAnalyzer.buildEntries(from: [
            "Z1": 60,
            "Z2": 240,
            "Z3": 180,
            "Z4": 90,
            "Z5": 30,
        ])

        #expect(entries.map(\.zone) == HeartRateZone.allCases)
        #expect(abs(entries[0].percentage - 10.0) < 0.01)
        #expect(abs(entries[1].percentage - 40.0) < 0.01)
        #expect(abs(entries[2].percentage - 30.0) < 0.01)
        #expect(abs(entries[3].percentage - 15.0) < 0.01)
        #expect(abs(entries[4].percentage - 5.0) < 0.01)

        let emptyEntries = HeartRateZoneAnalyzer.buildEntries(from: [:])
        #expect(emptyEntries.count == 5)
        #expect(emptyEntries.allSatisfy { $0.duration == 0 && $0.percentage == 0 })
    }

    @Test("ChartElevationScale 将海拔剖面严格映射至主曲线值域下半区")
    func elevationScaleMapsAltitudeIntoLowerMetricBand() {
        let points = [
            makePoint(second: 0, distanceMeters: 0, altitude: 50, speed: 5.0),
            makePoint(second: 100, distanceMeters: 1_000, altitude: 250, speed: 10.0),
        ]

        let scale = ChartElevationScale(points: points, metric: .speed, elevationBandRatio: 0.5)
        let mappedLow = scale.mappedAltitude(50)
        let mappedHigh = scale.mappedAltitude(250)

        #expect(mappedLow >= scale.metricDomain.lowerBound)
        #expect(mappedHigh > mappedLow)
        #expect(mappedHigh <= scale.metricDomain.lowerBound + (scale.metricDomain.upperBound - scale.metricDomain.lowerBound) * 0.51)
    }

    @Test("ChartElevationScale 动态计算 [minY, maxY] 留出余量，匀速近值与高极值均不裁切或坍缩")
    func elevationScaleHandlesConstantAndOutOfDefaultRangeValuesWithoutClipping() {
        let flatHighSpeedPoints = (0..<10).map { i in
            makePoint(
                second: Double(i),
                distanceMeters: Double(i) * 100,
                altitude: 40,
                speed: 20.0, // 72 km/h（超过旧默认 40 km/h）
                heartRate: 195, // 超过旧默认 190 bpm
                power: 520.0, // 超过旧默认 300 W
                grade: 14.5, // 超过旧默认 10%
                cadence: 125 // 超过默认 120 RPM
            )
        }

        for metric in RideChartMetric.allCases {
            let scale = ChartElevationScale(points: flatHighSpeedPoints, metric: metric)
            let value = metric.value(from: flatHighSpeedPoints[0])!
            #expect(scale.metricDomain.lowerBound < value)
            #expect(scale.metricDomain.upperBound > value)
            #expect((scale.metricDomain.upperBound - scale.metricDomain.lowerBound) >= 3.0)
        }
    }

    @Test("RideAnalyticsSnapshot 自动清洗 NaN、重建全 0 累计距离并兜底补算全 0 速度")
    func snapshotSanitizesNonFiniteAndRebuildsCollapsedDistanceAndSpeed() {
        var corruptedPoints: [TrackPoint] = []
        for i in 0..<10 {
            let alt: Double = i == 3 ? .nan : 25.0 + Double(i)
            let spd: Double = i == 2 ? .nan : 0.0
            let pwr: Double = i == 4 ? .infinity : 150.0
            let grd: Double = i == 5 ? .nan : 1.0
            corruptedPoints.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(i) * 5.0),
                    latitude: 31.2304 + Double(i) * 0.0005,
                    longitude: 121.4737,
                    altitude: alt,
                    horizontalAccuracy: 5.0,
                    speed: spd,
                    heartRate: 145,
                    estimatedPower: pwr,
                    grade: grd,
                    distanceFromStart: 0.0
                )
            )
        }

        let snapshot = RideAnalyticsSnapshot.build(from: corruptedPoints)
        #expect(snapshot.trackPoints.count == 10)
        for pt in snapshot.trackPoints {
            #expect(pt.altitude.isFinite)
            #expect(pt.speed.isFinite)
            #expect(pt.estimatedPower.isFinite)
            #expect(pt.grade.isFinite)
            #expect(pt.distanceFromStart.isFinite)
        }
        #expect((snapshot.trackPoints.last?.distanceFromStart ?? 0) > 400.0)
        #expect(snapshot.chartPoints(for: .speed).contains { $0.speed > 5.0 })
    }

    @Test("HeartRateZoneAnalyzer 在持久化区间为空但轨迹含心率时现场重算 Z1~Z5，无心率时返回全 0")
    func zoneAnalyzerResolvesFromTrackPointsWhenPersistedIsEmpty() {
        let settings = RideSettings(maxHeartRate: 200, restingHeartRate: 60)
        let pointsWithHR = [
            makePoint(second: 0, distanceMeters: 0, heartRate: 140),   // Z1
            makePoint(second: 30, distanceMeters: 200, heartRate: 150), // Z2
            makePoint(second: 60, distanceMeters: 400, heartRate: 165), // Z3
        ]

        let resolved = HeartRateZoneAnalyzer.resolveZoneSeconds(
            persisted: [:],
            trackPoints: pointsWithHR,
            settings: settings
        )
        #expect(resolved["Z1"] == 30.0)
        #expect(resolved["Z2"] == 30.0)
        #expect(HeartRateZoneAnalyzer.totalDuration(of: resolved) == 60.0)

        let noHRPoints = [
            makePoint(second: 0, distanceMeters: 0, heartRate: nil),
            makePoint(second: 30, distanceMeters: 200, heartRate: nil),
        ]
        let emptyResolved = HeartRateZoneAnalyzer.resolveZoneSeconds(
            persisted: [:],
            trackPoints: noHRPoints,
            settings: settings
        )
        #expect(HeartRateZoneAnalyzer.totalDuration(of: emptyResolved) == 0.0)
    }

    @Test("RemoteRideSummary 兼容字符串键、数字键及整型字典数组格式的心率区间解码不丢失")
    func remoteRideSummaryDecodesAllHeartRateZoneFormats() throws {
        let stringKeyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "serverId": "11111111-1111-1111-1111-111111111111",
          "title": "测试骑行",
          "startDate": "2026-11-22T10:00:00Z",
          "endDate": "2026-11-22T10:30:00Z",
          "totalDistance": 10000,
          "movingTime": 1800,
          "elapsedTime": 1800,
          "totalElevationGain": 50,
          "totalElevationLoss": 50,
          "averageMovingSpeed": 5.5,
          "maxSpeed": 9.0,
          "activeCalories": 300,
          "heartRateZoneSeconds": {"1": 120, "z2": 240, "Z3": 180},
          "trackPointCount": 100,
          "updatedAt": "2026-11-22T10:30:00Z",
          "syncedAt": "2026-11-22T10:31:00Z"
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedString = try decoder.decode(RemoteRideSummary.self, from: Data(stringKeyJSON.utf8))
        #expect(decodedString.heartRateZoneSeconds["Z1"] == 120)
        #expect(decodedString.heartRateZoneSeconds["Z2"] == 240)
        #expect(decodedString.heartRateZoneSeconds["Z3"] == 180)

        let intArrayJSON = stringKeyJSON.replacingOccurrences(
            of: "{\"1\": 120, \"z2\": 240, \"Z3\": 180}",
            with: "[1, 90, 4, 45]"
        )
        let decodedArray = try decoder.decode(RemoteRideSummary.self, from: Data(intArrayJSON.utf8))
        #expect(decodedArray.heartRateZoneSeconds["Z1"] == 90)
        #expect(decodedArray.heartRateZoneSeconds["Z4"] == 45)
    }

    // MARK: - 最低/最高海拔统计与 Strava 图表坐标刻度测试

    @Test("RideAnalyticsSnapshot 准确统计最低海拔、最高海拔与海拔极差，并正确处理平路、负海拔与全 NaN 边界")
    func snapshotComputesMinAndMaxAltitudeStatisticsAccurately() {
        // 1. 常规起伏轨迹（4m ~ 9m，极差 5m >= 1m）
        let hillyPoints = [
            makePoint(second: 0, distanceMeters: 0, altitude: 6.5),
            makePoint(second: 30, distanceMeters: 300, altitude: 9.0),
            makePoint(second: 60, distanceMeters: 600, altitude: 4.0),
            makePoint(second: 90, distanceMeters: 900, altitude: 7.2),
        ]
        let hillySnapshot = RideAnalyticsSnapshot.build(from: hillyPoints)
        #expect(hillySnapshot.hasValidAltitude)
        #expect(hillySnapshot.minAltitude == 4.0)
        #expect(hillySnapshot.maxAltitude == 9.0)
        #expect(hillySnapshot.altitudeSpan == 5.0)
        #expect(hillySnapshot.hasMeaningfulElevation)
        #expect(!hillySnapshot.chartPoints(for: .altitude).isEmpty)

        // 2. 极平路段（极差 0.4m < 1m）：仍含有效海拔点，但背景海拔山影应隐藏
        let flatPoints = [
            makePoint(second: 0, distanceMeters: 0, altitude: 12.2),
            makePoint(second: 20, distanceMeters: 200, altitude: 12.6),
            makePoint(second: 40, distanceMeters: 400, altitude: 12.4),
        ]
        let flatSnapshot = RideAnalyticsSnapshot.build(from: flatPoints)
        #expect(flatSnapshot.hasValidAltitude)
        #expect(flatSnapshot.minAltitude == 12.2)
        #expect(flatSnapshot.maxAltitude == 12.6)
        #expect(!flatSnapshot.hasMeaningfulElevation)

        // 3. 负海拔路段（低于海平面）
        let belowSeaLevelPoints = [
            makePoint(second: 0, distanceMeters: 0, altitude: -35.0),
            makePoint(second: 30, distanceMeters: 300, altitude: -12.0),
        ]
        let belowSeaLevelSnapshot = RideAnalyticsSnapshot.build(from: belowSeaLevelPoints)
        #expect(belowSeaLevelSnapshot.hasValidAltitude)
        #expect(belowSeaLevelSnapshot.minAltitude == -35.0)
        #expect(belowSeaLevelSnapshot.maxAltitude == -12.0)
        #expect(belowSeaLevelSnapshot.altitudeSpan == 23.0)
        #expect(belowSeaLevelSnapshot.hasMeaningfulElevation)

        // 4. 空轨迹与全 NaN 海拔轨迹
        #expect(!RideAnalyticsSnapshot.empty.hasValidAltitude)
        #expect(RideAnalyticsSnapshot.empty.minAltitude == nil)
        #expect(RideAnalyticsSnapshot.empty.maxAltitude == nil)
        #expect(!RideAnalyticsSnapshot.empty.hasMeaningfulElevation)

        let nanAltitudePoints = [
            makePoint(second: 0, distanceMeters: 0, altitude: .nan),
            makePoint(second: 20, distanceMeters: 200, altitude: .infinity),
        ]
        let nanSnapshot = RideAnalyticsSnapshot.build(from: nanAltitudePoints)
        #expect(!nanSnapshot.hasValidAltitude)
        #expect(nanSnapshot.minAltitude == nil)
        #expect(nanSnapshot.maxAltitude == nil)
        #expect(!nanSnapshot.hasMeaningfulElevation)

        // 5. 混合有效海拔与 NaN：忽略 NaN 仅基于有限海拔计算极值
        let mixedPoints = [
            makePoint(second: 0, distanceMeters: 0, altitude: .nan),
            makePoint(second: 20, distanceMeters: 200, altitude: 18.0),
            makePoint(second: 40, distanceMeters: 400, altitude: .nan),
            makePoint(second: 60, distanceMeters: 600, altitude: 42.5),
        ]
        let mixedSnapshot = RideAnalyticsSnapshot.build(from: mixedPoints)
        #expect(mixedSnapshot.hasValidAltitude)
        #expect(mixedSnapshot.minAltitude == 18.0)
        #expect(mixedSnapshot.maxAltitude == 42.5)
    }

    @Test("ChartElevationScale 对海拔图留出充裕顶部余量，不贴顶")
    func altitudeChartDomainLeavesGenerousTopHeadroom() {
        let points = [
            makePoint(second: 0, distanceMeters: 0, altitude: 4.0),
            makePoint(second: 60, distanceMeters: 600, altitude: 9.0),
            makePoint(second: 120, distanceMeters: 1_200, altitude: 6.0),
        ]
        let scale = ChartElevationScale(points: points, metric: .altitude)
        #expect(scale.metricDomain.lowerBound < 4.0)
        #expect(scale.metricDomain.upperBound >= 18.0)
    }

    @Test("ChartAxisTicks 生成干净的公里刻度与避让底角单位的 Y 轴刻度")
    func axisTicksProduceCleanDistanceAndInteriorYAxisMarks() {
        let distTicks = ChartAxisTicks.distanceTicks(maxDistanceKm: 2.45)
        #expect(distTicks.step == 0.5)
        #expect(distTicks.labeledTicks == [0.5, 1.0, 1.5, 2.0])
        #expect(ChartAxisTicks.formatDistanceTick(0.5, step: distTicks.step) == "0.5 km")
        #expect(ChartAxisTicks.formatDistanceTick(2.0, step: distTicks.step) == "2.0 km")

        let longDistTicks = ChartAxisTicks.distanceTicks(maxDistanceKm: 22.0)
        #expect(longDistTicks.step == 5.0)
        #expect(longDistTicks.labeledTicks == [5.0, 10.0, 15.0, 20.0])
        #expect(ChartAxisTicks.formatDistanceTick(10.0, step: longDistTicks.step) == "10 km")

        let hrTicks = ChartAxisTicks.yAxisTicks(domain: 99.0...199.0, desiredCount: 4)
        #expect(hrTicks == [120.0, 140.0, 160.0, 180.0])

        let speedTicks = ChartAxisTicks.yAxisTicks(domain: 0.0...45.0, desiredCount: 4)
        #expect(speedTicks == [10.0, 20.0, 30.0, 40.0])
    }

    @Test("HeartRateChartSmoother 消除历史阶梯心率跳变并轻度平滑图表序列，同时严格保留真实平均/最大心率汇总值")
    func heartRateChartSmoothingEliminatesStaircaseWithoutAlteringSummaryStats() {
        // 构造典型的旧版阶梯平铺心率轨迹：前 10 点恒定 120 bpm，中 10 点恒定 180 bpm，后 10 点恒定 140 bpm
        var points: [TrackPoint] = []
        for idx in 0..<30 {
            let hr: Int
            if idx < 10 {
                hr = 120
            } else if idx < 20 {
                hr = 180
            } else {
                hr = 140
            }
            points.append(
                makePoint(
                    second: Double(idx * 5),
                    distanceMeters: Double(idx) * 35.0,
                    speed: 7.0,
                    heartRate: hr
                )
            )
        }

        let snapshot = RideAnalyticsSnapshot.build(from: points)

        // 真实最大心率与平均心率严格保持原始值，不被图表平滑篡改
        #expect(snapshot.maxHeartRate == 180)
        #expect(snapshot.averageHeartRate == 147) // (10*120 + 10*180 + 10*140) / 30 = 146.67 -> 147

        // 图表渲染序列消除 60 bpm 垂直直角跳变，呈现平滑递增与回落
        let chartHRs = snapshot.chartPoints(for: .heartRate).compactMap(\.heartRate)
        #expect(chartHRs.count == 30)
        #expect(chartHRs.first == 120)
        #expect(chartHRs.last == 140)

        var maxStepJump = 0
        for i in 1..<chartHRs.count {
            maxStepJump = max(maxStepJump, abs(chartHRs[i] - chartHRs[i - 1]))
        }
        #expect(maxStepJump <= 12)
        // 验证存在丰富的中间过渡值，而非仅有 {120, 180, 140} 三个阶梯常数
        #expect(Set(chartHRs).count >= 12)
    }

    @Test("CompassHeadingTracker.nextContinuousAngle 按最短路径平滑跨越 359° 与 0° 边界")
    func compassHeadingContinuousAngleWrapsAcrossZeroWithoutSpinningBackwards() {
        let initial = CompassHeadingTracker.nextContinuousAngle(from: nil, target: 355.0)
        #expect(abs(initial - 355.0) < 0.001)

        // 顺时针跨 0°：355° -> 5° 应前进 +10° 至 365°，而非倒转 -350°
        let clockwise = CompassHeadingTracker.nextContinuousAngle(from: initial, target: 5.0)
        #expect(abs(clockwise - 365.0) < 0.001)

        // 逆时针跨 0°：365° -> 352° 应回退 -13° 至 352°
        let counterClockwise = CompassHeadingTracker.nextContinuousAngle(from: clockwise, target: 352.0)
        #expect(abs(counterClockwise - 352.0) < 0.001)
    }

    @Test("HeartRateZoneAnalyzer 自动修复历史 100% 坍缩于 Z1 但轨迹含中高强度心率的异常记录")
    func zoneAnalyzerRepairsStaleAllZ1CollapseWhenTrackHasHigherZones() {
        let settings = RideSettings(maxHeartRate: 190, restingHeartRate: 60)
        // Z1: <138, Z2: 138..<151, Z3: >=151
        var points: [TrackPoint] = []
        for s in 0..<120 {
            let hr = s < 80 ? 120 : (s < 110 ? 145 : 153)
            points.append(
                makePoint(
                    second: Double(s),
                    distanceMeters: Double(s) * 4.5,
                    speed: 4.5,
                    heartRate: hr
                )
            )
        }

        // 模拟真机历史记录（全部 120s 误落盘在 Z1，Z2~Z5 全 0）
        let corruptedPersisted: [String: TimeInterval] = [
            "Z1": 120.0, "Z2": 0.0, "Z3": 0.0, "Z4": 0.0, "Z5": 0.0,
        ]
        let repaired = HeartRateZoneAnalyzer.resolveZoneSeconds(
            persisted: corruptedPersisted,
            trackPoints: points,
            settings: settings
        )
        #expect((repaired["Z2"] ?? 0) >= 25.0)
        #expect((repaired["Z3"] ?? 0) >= 5.0)

        // 正常已分布于多区间的持久化数据保持原样不覆盖
        let healthyPersisted: [String: TimeInterval] = [
            "Z1": 60.0, "Z2": 40.0, "Z3": 20.0, "Z4": 0.0, "Z5": 0.0,
        ]
        let kept = HeartRateZoneAnalyzer.resolveZoneSeconds(
            persisted: healthyPersisted,
            trackPoints: points,
            settings: settings
        )
        #expect(kept["Z1"] == 60.0)
        #expect(kept["Z2"] == 40.0)
        #expect(kept["Z3"] == 20.0)
    }

    @Test("RideChartSeriesBuilder 清洗暂停重复距离粘连、0 速垂刺与单点毛刺，输出严格单调顺滑的速度曲线")
    func speedChartSeriesEliminatesPauseDuplicateXAndZeroSpikes() {
        var points: [TrackPoint] = []
        var t: TimeInterval = 0
        var dist: Double = 0

        // 模拟 1000s 骑行，包含 5 次红灯自动暂停（每次暂停前在相同距离堆积 3 个 0.0 m/s 点并跨越 60s 间隙）
        for step in 0..<600 {
            if step > 0 && step % 120 == 0 {
                // 相同距离的 3 秒 0 速尾点 + 60 秒暂停断档
                for _ in 0..<3 {
                    t += 1
                    points.append(makePoint(second: t, distanceMeters: dist, speed: 0.0, power: 0.0))
                }
                t += 60
                points.append(makePoint(second: t, distanceMeters: dist, speed: 3.2, power: 40.0))
                continue
            }

            t += 1
            let baseSpeed = 4.5 + sin(Double(step) / 40.0) * 1.2
            // 注入 1 秒单点 GPS 尖刺
            let speed = (step == 200) ? 18.0 : baseSpeed
            dist += baseSpeed
            points.append(makePoint(second: t, distanceMeters: dist, speed: speed, power: 45.0))
        }

        let snapshot = RideAnalyticsSnapshot.build(from: points)
        let speedSeries = snapshot.chartPoints(for: .speed)

        #expect(speedSeries.count >= 20)
        #expect(speedSeries.count <= RideChartSeriesBuilder.defaultSpeedPowerBins)

        // 验证 X 轴距离严格递增（绝无重复 distanceFromStart 导致 .monotone 纵向断崖）
        for i in 1..<speedSeries.count {
            #expect(speedSeries[i].distanceFromStart > speedSeries[i - 1].distanceFromStart)
        }

        // 验证嵌入暂停点的 0.0 m/s 垂刺被清洗，且单秒 18 m/s GPS 尖刺被 3 点中值过滤
        let interiorSpeeds = speedSeries.dropFirst().dropLast().map(\.speed)
        #expect(interiorSpeeds.allSatisfy { $0 > 1.5 })
        #expect(interiorSpeeds.allSatisfy { $0 < 8.0 })
    }

    @Test("详情页四大图表视觉峰值与下方统计行严格同源一致：自动修复历史 521 W 污染且保留真实 3 秒冲刺波峰")
    func chartPeaksAndSummaryMetricsStayCoherentAcrossAllFourMetrics() throws {
        // 场景 A：精准复现历史脏记录（如 2026-11-20 21:50）
        // 整段 600 秒骑行真实功率在 140~200 W，中间混入 1 个 521 W 单点毛刺；
        // 同时在轨迹中注入单点速度 24 m/s 毛刺、单点心率 195 bpm 光学毛刺、单点海拔 85 m 跳变
        var dirtyPoints: [TrackPoint] = []
        var dist = 0.0
        for sec in 0..<600 {
            let baseSpeed = (sec >= 300 && sec <= 308) ? 9.5 : 5.8 // 中段有 9 秒真实 34.2 km/h 冲刺
            let basePower = (sec >= 300 && sec <= 308) ? 200.0 : 145.0
            let baseHR = (sec >= 300 && sec <= 320) ? 158 : 132
            let baseAlt = 12.0 + sin(Double(sec) / 120.0) * 4.0 // 8m ~ 16m

            let speed = (sec == 100) ? 24.0 : baseSpeed
            let power = (sec == 150) ? 521.0 : basePower
            let hr = (sec == 200) ? 195 : baseHR
            let alt = (sec == 250) ? 85.0 : baseAlt

            if sec > 0 {
                dist += baseSpeed
            }
            dirtyPoints.append(
                makePoint(
                    second: Double(sec),
                    distanceMeters: dist,
                    altitude: alt,
                    speed: speed,
                    heartRate: hr,
                    power: power
                )
            )
        }

        let snapshot = RideAnalyticsSnapshot.build(from: dirtyPoints)

        // 模拟历史旧版持久化字段（含单点毛刺污染：maxPower = 521 W, maxSpeed = 24 m/s, maxHR = 195）
        let display = snapshot.resolvedDisplayMetrics(
            persistedAverageSpeed: 5.8,
            persistedMaxSpeed: 24.0,
            persistedAverageHeartRate: 135,
            persistedMaxHeartRate: 195,
            persistedAveragePower: 148.0,
            persistedNormalizedPower: 155.0,
            persistedMaxPower: 521.0
        )

        // 1. 功率：图表峰值约 200 W，下方最大功率自动对齐约 200 W（彻底消除“图 200 W vs 字 521 W”打架）
        let chartPeakPower = try #require(snapshot.chartPeakPower)
        let displayMaxPower = try #require(display.maxPower)
        let displayAvgPower = try #require(display.averagePower)
        let displayNP = try #require(display.normalizedPower)
        #expect(chartPeakPower >= 185.0 && chartPeakPower <= 210.0)
        #expect(abs(displayMaxPower - chartPeakPower) <= 10.0)
        #expect(displayMaxPower < 250.0)
        #expect(displayAvgPower <= displayNP + 1e-6)
        #expect(displayNP <= displayMaxPower + 1e-6)

        // 2. 速度：单点 24 m/s 假毛刺被滤除，真实 9.5 m/s 冲刺波峰在图表与统计行同时忠实保留
        let chartPeakSpeed = try #require(snapshot.chartPeakSpeed)
        #expect(chartPeakSpeed >= 9.0 && chartPeakSpeed <= 10.0)
        #expect(abs(display.maxSpeed - chartPeakSpeed) <= 0.5)
        #expect(display.averageMovingSpeed <= display.maxSpeed + 1e-6)

        // 3. 心率：单点 195 bpm 光学毛刺被清除，图表峰值、下方峰值标注与 Z1~Z5 区间完全一致
        let chartPeakHR = try #require(snapshot.chartPeakHeartRate)
        let displayMaxHR = try #require(display.maxHeartRate)
        let displayAvgHR = try #require(display.averageHeartRate)
        #expect(chartPeakHR == 158)
        #expect(displayMaxHR == 158)
        #expect(displayAvgHR <= displayMaxHR)

        let settings = RideSettings(maxHeartRate: 190, restingHeartRate: 60)
        let pollutedPersistedZones: [String: TimeInterval] = [
            "Z1": 500, "Z2": 60, "Z3": 35, "Z4": 0, "Z5": 5,
        ]
        let resolvedZones = HeartRateZoneAnalyzer.resolveZoneSeconds(
            persisted: pollutedPersistedZones,
            trackPoints: dirtyPoints,
            settings: settings
        )
        #expect((resolvedZones["Z5"] ?? 0) == 0)

        // 4. 海拔：单点 85m 毛刺被清除，图表极值与最高/最低海拔完全一致
        let chartAlts = snapshot.chartPoints(for: .altitude).map(\.altitude)
        let minAlt = try #require(display.minAltitude)
        let maxAlt = try #require(display.maxAltitude)
        #expect(minAlt <= maxAlt)
        #expect(maxAlt < 20.0)
        #expect(abs(minAlt - (chartAlts.min() ?? 0)) < 1e-6)
        #expect(abs(maxAlt - (chartAlts.max() ?? 0)) < 1e-6)

        // 场景 B：长距离骑行中的真实 4 秒 360 W 冲刺不被降采样过度抹扁
        var longRide: [TrackPoint] = []
        var longDist = 0.0
        for sec in 0..<1200 {
            let isSprint = (sec >= 600 && sec <= 603) // 仅 4 秒（~40m）真实冲刺，远小于单个 100m 距离桶
            let spd = isSprint ? 10.5 : 6.0
            let pwr = isSprint ? 360.0 : 150.0
            if sec > 0 { longDist += spd }
            longRide.append(
                makePoint(
                    second: Double(sec),
                    distanceMeters: longDist,
                    altitude: 20.0,
                    speed: spd,
                    heartRate: 145,
                    power: pwr
                )
            )
        }
        let longSnapshot = RideAnalyticsSnapshot.build(from: longRide)
        let longChartPeakPower = try #require(longSnapshot.chartPeakPower)
        let longSustainedPeakPower = try #require(longSnapshot.sustainedMaxPower)
        #expect(longSustainedPeakPower >= 340.0)
        #expect(longChartPeakPower >= 340.0)
        #expect(abs(longChartPeakPower - longSustainedPeakPower) <= 10.0)
    }

    @Test("RideAnalyticsProcessor 有踏频时生成平滑降采样踏频曲线与非零统计，无踏频时返回空/nil")
    func analyticsBuildsSmoothCadenceSeriesAndReturnsEmptyWhenAbsent() throws {
        // 1. 含踏频的长轨迹：前段 84 RPM 稳态、中段 10 秒 0 RPM 滑行、冲刺段 112 RPM、混入 1 个 260 RPM 异常毛刺
        var cadencePoints: [TrackPoint] = []
        var dist = 0.0
        for sec in 0..<420 {
            if sec > 0 { dist += 8.0 }
            let cadence: Int
            if sec >= 150 && sec < 160 {
                cadence = 0 // 滑行停脚，不应拉低非零平均踏频
            } else if sec >= 280 && sec <= 284 {
                cadence = 112 // 真实冲刺峰值
            } else if sec == 310 {
                cadence = 260 // 超出生理上限 (> 220 RPM) 的非法毛刺，应被清洗
            } else {
                cadence = 84 + (sec % 3 == 0 ? 1 : 0)
            }
            cadencePoints.append(
                makePoint(
                    second: Double(sec),
                    distanceMeters: dist,
                    altitude: 20.0 + sin(Double(sec) / 40.0) * 5.0,
                    speed: 8.0,
                    heartRate: 148,
                    power: 190.0,
                    cadence: cadence
                )
            )
        }

        let snapshot = RideAnalyticsSnapshot.build(from: cadencePoints)
        #expect(snapshot.hasCadenceData)

        let series = try #require(snapshot.cadenceSeries)
        #expect(series.count >= 2)
        #expect(series.count <= RideChartSeriesBuilder.defaultSpeedPowerBins)

        // 距离严格单调递增，时间轴与速度曲线范围完全对齐
        for idx in 1..<series.count {
            #expect(series[idx].distanceFromStart > series[idx - 1].distanceFromStart)
        }
        #expect(abs((series.last?.distanceFromStart ?? 0) - (snapshot.chartPoints(for: .speed).last?.distanceFromStart ?? 0)) < 1.0)

        // 非零均踏频不被 0 RPM 滑行段稀释，峰值保留 112 RPM 且滤除 260 RPM 异常毛刺
        let avgCad = try #require(snapshot.averageCadence)
        let maxCad = try #require(snapshot.maxCadence)
        #expect(avgCad >= 83 && avgCad <= 86)
        #expect(maxCad == 112)
        #expect(snapshot.chartPeakCadence == 112)

        let display = snapshot.resolvedDisplayMetrics(
            persistedAverageSpeed: 8.0,
            persistedMaxSpeed: 8.5,
            persistedAverageHeartRate: 148,
            persistedMaxHeartRate: 155,
            persistedAveragePower: 190.0,
            persistedNormalizedPower: 195.0,
            persistedMaxPower: 220.0,
            persistedAverageCadence: nil,
            persistedMaxCadence: nil
        )
        #expect(display.averageCadence == avgCad)
        #expect(display.maxCadence == maxCad)

        // 2. 无踏频历史骑行：踏频序列为空/nil，统计指标为 nil
        let legacyPoints = (0..<60).map { sec in
            makePoint(
                second: Double(sec),
                distanceMeters: Double(sec) * 7.5,
                altitude: 15.0 + Double(sec) * 0.1,
                speed: 7.5,
                cadence: nil
            )
        }
        let legacySnapshot = RideAnalyticsSnapshot.build(from: legacyPoints)
        #expect(!legacySnapshot.hasCadenceData)
        #expect(legacySnapshot.chartPoints(for: .cadence).isEmpty)
        #expect(legacySnapshot.cadenceSeries == nil)
        #expect(legacySnapshot.averageCadence == nil)
        #expect(legacySnapshot.maxCadence == nil)
        #expect(legacySnapshot.chartPeakCadence == nil)

        // 3. 全 0 RPM（传感器未踩踏）同样判定无有效踏频
        let zeroCadencePoints = (0..<20).map { sec in
            makePoint(
                second: Double(sec),
                distanceMeters: Double(sec) * 6.0,
                cadence: 0
            )
        }
        let zeroSnapshot = RideAnalyticsSnapshot.build(from: zeroCadencePoints)
        #expect(!zeroSnapshot.hasCadenceData)
        #expect(zeroSnapshot.chartPoints(for: .cadence).isEmpty)
        #expect(zeroSnapshot.cadenceSeries == nil)
        #expect(zeroSnapshot.averageCadence == nil)
        #expect(zeroSnapshot.maxCadence == nil)
    }
}

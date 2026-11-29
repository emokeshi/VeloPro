//
//  RideCropProcessorTests.swift
//  VeloProTests
//
//  验证骑行路线起终点裁剪与全指标重算纯逻辑引擎：
//  - 裁掉开头静止段与结尾异常飙升段后，新起点距离归零且所有汇总指标严格自洽
//  - 边界与异常索引保护（点数不足、startIndex >= endIndex、越界等安全报错不崩溃）
//

import Foundation
import Testing
@testable import VeloPro

@Suite("骑行路线裁剪与全指标重算引擎")
struct RideCropProcessorTests {
    @Test("裁掉开头静止段与结尾异常段后，距离归零且全指标严格重算")
    func cropsLeadingStationaryAndTrailingSpikeWithFullRecalculation() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        var settings = RideSettings.default
        settings.maxHeartRate = 190
        settings.restingHeartRate = 60

        var points: [TrackPoint] = []

        // 0...4：开头 5 秒静止段（速度 0，心率 95，功率 0，距离 0）
        for sec in 0..<5 {
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300,
                    longitude: 121.4700,
                    altitude: 10.0,
                    horizontalAccuracy: 5.0,
                    speed: 0.0,
                    heartRate: 95,
                    estimatedPower: 0.0,
                    grade: 0.0,
                    distanceFromStart: 0.0
                )
            )
        }

        // 5...39：有效骑行段（35 秒，每秒 10 m/s = 36 km/h，爬升 10m -> 22m，心率 160，功率 250W）
        var cumulativeDistance = 0.0
        for sec in 5..<40 {
            if sec > 5 {
                cumulativeDistance += 10.0
            }
            let altitude = 10.0 + Double(sec - 5) * (12.0 / 34.0) // 从 10m 爬升到 22m（+12m）
            let speed = (sec >= 20 && sec <= 23) ? 12.0 : 10.0
            let power = (sec >= 20 && sec <= 23) ? 320.0 : 250.0
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300 + Double(sec - 4) * 0.0001,
                    longitude: 121.4700,
                    altitude: altitude,
                    horizontalAccuracy: 4.0,
                    speed: speed,
                    heartRate: 160,
                    estimatedPower: power,
                    grade: 3.5,
                    distanceFromStart: cumulativeDistance
                )
            )
        }

        // 40...42：结尾异常段（GPS 漂移飙升 33 m/s，心率 188，功率 950W）
        for sec in 40..<43 {
            cumulativeDistance += 33.0
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2400 + Double(sec - 40) * 0.001,
                    longitude: 121.4800,
                    altitude: 50.0,
                    horizontalAccuracy: 18.0,
                    speed: 33.0,
                    heartRate: 188,
                    estimatedPower: 950.0,
                    grade: 10.0,
                    distanceFromStart: cumulativeDistance
                )
            )
        }

        // 裁剪保留索引 5...39（剔除开头静止 0...4 与结尾异常 40...42）
        let result = try RideCropProcessor.crop(
            trackPoints: points,
            startIndex: 5,
            endIndex: 39,
            settings: settings,
            originalActiveCalories: 20.0
        )

        #expect(result.trackPoints.count == 35)
        #expect(result.trackPoints.first?.distanceFromStart == 0.0)
        #expect(result.startDate == baseDate.addingTimeInterval(5))
        #expect(result.endDate == baseDate.addingTimeInterval(39))
        #expect(abs(result.elapsedTime - 34.0) < 0.001)
        #expect(abs(result.totalDistance - 340.0) < 0.001)
        #expect(abs(result.movingTime - 34.0) < 0.001)

        // 移动均速严格等于 totalDistance / movingTime
        let expectedAvgSpeed = result.totalDistance / result.movingTime
        #expect(abs(result.averageMovingSpeed - expectedAvgSpeed) < 1e-9)

        // 3 秒峰值极速应为保留段内 12.0 m/s（而非结尾被裁掉的 33.0 m/s）
        #expect(abs(result.maxSpeed - 12.0) < 0.01)

        // 滞回爬升：10m -> 22m（+12m），无下降
        #expect(abs(result.totalElevationGain - 12.0) < 0.1)
        #expect(result.totalElevationLoss == 0.0)

        // 心率：保留段全程 160 bpm（最大心率非结尾的 188），HRR = (160-60)/(190-60) = 76.9% -> Z3
        #expect(result.averageHeartRate == 160)
        #expect(result.maxHeartRate == 160)
        #expect((result.heartRateZoneSeconds["Z3"] ?? 0) > 30.0)
        #expect((result.heartRateZoneSeconds["Z5"] ?? 0) == 0.0)

        // 功率与标准化功率：不含结尾 950W 异常点
        #expect((result.maxPower ?? 0) == 320.0)
        #expect((result.averagePower ?? 0) > 250.0 && (result.averagePower ?? 0) < 270.0)
        #expect((result.normalizedPowerWatts ?? 0) > 250.0 && (result.normalizedPowerWatts ?? 0) < 300.0)

        // 活跃千卡按功比例严格小于原 20.0 kcal
        #expect(result.activeCalories > 0 && result.activeCalories < 20.0)
    }

    @Test("边界与异常索引保护：点数不足或索引非法时安全报错不崩溃")
    func protectsAgainstInvalidIndicesAndTooFewPoints() {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let settings = RideSettings.default

        let singlePoint = [
            TrackPoint(
                timestamp: baseDate,
                latitude: 31.23,
                longitude: 121.47,
                altitude: 10,
                horizontalAccuracy: 5,
                speed: 5
            )
        ]

        #expect(throws: RideCropError.insufficientPoints) {
            try RideCropProcessor.crop(
                trackPoints: [],
                startIndex: 0,
                endIndex: 0,
                settings: settings
            )
        }

        #expect(throws: RideCropError.insufficientPoints) {
            try RideCropProcessor.crop(
                trackPoints: singlePoint,
                startIndex: 0,
                endIndex: 0,
                settings: settings
            )
        }

        let validPoints = (0..<5).map { idx in
            TrackPoint(
                timestamp: baseDate.addingTimeInterval(Double(idx)),
                latitude: 31.23 + Double(idx) * 0.0001,
                longitude: 121.47,
                altitude: 10,
                horizontalAccuracy: 5,
                speed: 8.0,
                distanceFromStart: Double(idx) * 8.0
            )
        }

        // startIndex == endIndex
        #expect(throws: RideCropError.invalidIndexRange) {
            try RideCropProcessor.crop(
                trackPoints: validPoints,
                startIndex: 2,
                endIndex: 2,
                settings: settings
            )
        }

        // startIndex > endIndex
        #expect(throws: RideCropError.invalidIndexRange) {
            try RideCropProcessor.crop(
                trackPoints: validPoints,
                startIndex: 3,
                endIndex: 1,
                settings: settings
            )
        }

        // 负数或越界索引
        #expect(throws: RideCropError.invalidIndexRange) {
            try RideCropProcessor.crop(
                trackPoints: validPoints,
                startIndex: -1,
                endIndex: 4,
                settings: settings
            )
        }

        #expect(throws: RideCropError.invalidIndexRange) {
            try RideCropProcessor.crop(
                trackPoints: validPoints,
                startIndex: 0,
                endIndex: 5,
                settings: settings
            )
        }
    }

    @Test("刚好保留 2 个点且无心率无功率时正常重算")
    func cropsMinimumTwoPointsWithoutHeartRateOrPower() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let points = (0..<4).map { idx in
            TrackPoint(
                timestamp: baseDate.addingTimeInterval(Double(idx * 2)),
                latitude: 31.23 + Double(idx) * 0.0002,
                longitude: 121.47,
                altitude: 12.0,
                horizontalAccuracy: 5.0,
                speed: 6.0,
                heartRate: nil,
                estimatedPower: 0,
                grade: 0,
                distanceFromStart: Double(idx) * 12.0
            )
        }

        let result = try RideCropProcessor.crop(
            trackPoints: points,
            startIndex: 1,
            endIndex: 2,
            settings: .default
        )

        #expect(result.trackPoints.count == 2)
        #expect(result.trackPoints[0].distanceFromStart == 0.0)
        #expect(abs(result.trackPoints[1].distanceFromStart - 12.0) < 0.001)
        #expect(abs(result.totalDistance - 12.0) < 0.001)
        #expect(abs(result.movingTime - 2.0) < 0.001)
        #expect(abs(result.averageMovingSpeed - 6.0) < 0.001)
        #expect(result.averageHeartRate == nil)
        #expect(result.maxHeartRate == nil)
        #expect(result.averagePower == nil)
        #expect(result.maxPower == nil)
        #expect(result.normalizedPowerWatts == nil)
        #expect(result.activeCalories == 0.0)
    }

    @Test("稀疏 5 秒轨迹裁剪同时拦截速度/心率/功率/海拔单点极端毛刺，并严格保持全指标数学不变量")
    func cropFiltersSinglePointSpikesAcrossAllFourMetricsOnSparseTrack() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let settings = RideSettings(maxHeartRate: 190, restingHeartRate: 60)

        // 构造 20 个 5 秒稀疏点（每 5 秒前进 30m = 6.0 m/s，功率 160 W，心率 135 bpm，海拔 20 m）
        // 在中间分别注入单点速度 23 m/s、功率 620 W、心率 195 bpm、海拔 85 m 孤立毛刺
        var points: [TrackPoint] = []
        for idx in 0..<20 {
            let speed = (idx == 6) ? 23.0 : 6.0
            let power = (idx == 9) ? 620.0 : 160.0
            let hr = (idx == 12) ? 195 : 135
            let alt = (idx == 15) ? 85.0 : 20.0
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(idx * 5)),
                    latitude: 31.2300 + Double(idx) * 0.00027,
                    longitude: 121.4700,
                    altitude: alt,
                    horizontalAccuracy: 5.0,
                    speed: speed,
                    heartRate: hr,
                    estimatedPower: power,
                    grade: 0.0,
                    distanceFromStart: Double(idx) * 30.0
                )
            )
        }

        let result = try RideCropProcessor.crop(
            trackPoints: points,
            startIndex: 1,
            endIndex: 18,
            settings: settings
        )

        // 1. 速度：单点 23 m/s 被 3 点中值 + 3 秒窗口过滤，且 averageMovingSpeed <= maxSpeed
        #expect(result.maxSpeed < 7.5)
        #expect(result.averageMovingSpeed <= result.maxSpeed + 1e-6)

        // 2. 功率：单点 620 W 被滤除，且 avgPower <= NP <= maxPower
        let avgP = try #require(result.averagePower)
        let np = try #require(result.normalizedPowerWatts)
        let maxP = try #require(result.maxPower)
        #expect(maxP < 200.0)
        #expect(avgP <= np + 1e-6)
        #expect(np <= maxP + 1e-6)

        // 3. 心率：单点 195 bpm 被过滤，且 avgHR <= maxHR 且 Z5 == 0
        #expect(result.maxHeartRate == 135)
        #expect(result.averageHeartRate == 135)
        #expect((result.heartRateZoneSeconds["Z5"] ?? 0) == 0)

        // 4. 海拔：单点 85 m 毛刺不产生虚假 65 m 爬升
        #expect(result.totalElevationGain < 2.0)
        #expect(result.totalElevationLoss < 2.0)
    }

    @Test("RideMotionThresholds 统一对齐分段、裁剪与外部导入离线静止阈值（0.7 m/s / 10s），并与实时防漂移（0.5 m/s）明确区分")
    func motionThresholdsAlignOfflineModulesAndSeparateLiveDriftThreshold() throws {
        // 1. 静态阈值常量口径一致校验
        #expect(RideMotionThresholds.liveStationarySpeedMetersPerSecond == 0.5)
        #expect(LocationFilterConfiguration.default.stationarySpeedThreshold == RideMotionThresholds.liveStationarySpeedMetersPerSecond)
        #expect(PowerCalorieEstimator.stationarySpeedThresholdMetersPerSecond == RideMotionThresholds.liveStationarySpeedMetersPerSecond)

        #expect(RideMotionThresholds.offlineMovingSpeedMetersPerSecond == 0.7)
        #expect(RideMotionThresholds.offlinePauseGapSeconds == 10.0)
        #expect(RideSplitCalculator.movingSpeedThresholdMetersPerSecond == RideMotionThresholds.offlineMovingSpeedMetersPerSecond)
        #expect(RideSplitCalculator.pauseGapThresholdSeconds == RideMotionThresholds.offlinePauseGapSeconds)
        #expect(RideCropProcessor.movingSpeedThresholdMetersPerSecond == RideMotionThresholds.offlineMovingSpeedMetersPerSecond)
        #expect(RideCropProcessor.pauseGapThresholdSeconds == RideMotionThresholds.offlinePauseGapSeconds)
        #expect(HealthKitWorkoutImportConverter.movingSpeedThresholdMetersPerSecond == RideMotionThresholds.offlineMovingSpeedMetersPerSecond)
        #expect(HealthKitWorkoutImportConverter.pauseGapThresholdSeconds == RideMotionThresholds.offlinePauseGapSeconds)

        // 2. 行为一致性：10 秒 0.55 m/s 推车慢行段（位于实时 0.5 与离线 0.7 之间）在裁剪、分段与导入移动时间分析中均被剔除
        let baseDate = Date(timeIntervalSince1970: 1_760_900_000)
        var points: [TrackPoint] = []
        var dist = 0.0
        // 0...10：10 秒 0.55 m/s 推车段
        for sec in 0...10 {
            if sec > 0 { dist += 0.55 }
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300 + dist / 111_320.0,
                    longitude: 121.4700,
                    altitude: 10.0,
                    horizontalAccuracy: 4.0,
                    speed: 0.55,
                    distanceFromStart: dist
                )
            )
        }
        // 11...30：20 秒 8.0 m/s 正常骑行段
        for sec in 11...30 {
            dist += 8.0
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300 + dist / 111_320.0,
                    longitude: 121.4700,
                    altitude: 10.0,
                    horizontalAccuracy: 4.0,
                    speed: 8.0,
                    distanceFromStart: dist
                )
            )
        }

        let cropped = try RideCropProcessor.crop(
            trackPoints: points,
            startIndex: 0,
            endIndex: points.count - 1,
            settings: .default
        )
        let importedTiming = HealthKitWorkoutImportConverter.analyzeTrackMovingAndStationaryDuration(
            trackPoints: points
        )
        let splits = RideSplitCalculator.calculateSplits(from: points, splitDistanceMeters: 1_000)
        let splitMovingDuration = splits.reduce(0.0) { $0 + $1.duration }

        // 0...10 的 10 秒推车段全部剔除，有效移动时长均为 20 秒
        #expect(abs(cropped.movingTime - 20.0) < 0.01)
        #expect(abs(importedTiming.movingTime - 20.0) < 0.01)
        #expect(abs(splitMovingDuration - 20.0) < 0.01)
    }

    @Test("路线裁剪同步保留轨迹踏频并按专业非零口径重算平均与峰值踏频")
    func cropPreservesTrackCadenceAndRecalculatesNonZeroCadenceStats() throws {
        let baseDate = Date(timeIntervalSince1970: 1_761_000_000)
        var points: [TrackPoint] = []
        var dist = 0.0

        // 0...4：开头将被裁掉的高踏频热身冲刺（118 RPM）
        for sec in 0..<5 {
            if sec > 0 { dist += 9.0 }
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300 + dist / 111_320.0,
                    longitude: 121.4700,
                    altitude: 15.0,
                    horizontalAccuracy: 4.0,
                    speed: 9.0,
                    heartRate: 150,
                    estimatedPower: 220.0,
                    grade: 0.0,
                    distanceFromStart: dist,
                    cadence: 118
                )
            )
        }

        // 5...14：保留段前半（10 秒，80 RPM）
        for sec in 5..<15 {
            dist += 8.0
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300 + dist / 111_320.0,
                    longitude: 121.4700,
                    altitude: 15.0,
                    horizontalAccuracy: 4.0,
                    speed: 8.0,
                    heartRate: 145,
                    estimatedPower: 185.0,
                    grade: 0.0,
                    distanceFromStart: dist,
                    cadence: 80
                )
            )
        }

        // 15...19：保留段中间停脚滑行（5 秒，0 RPM，非零均踏频必须忽略）
        for sec in 15..<20 {
            dist += 7.0
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300 + dist / 111_320.0,
                    longitude: 121.4700,
                    altitude: 15.0,
                    horizontalAccuracy: 4.0,
                    speed: 7.0,
                    heartRate: 140,
                    estimatedPower: 0.0,
                    grade: 0.0,
                    distanceFromStart: dist,
                    cadence: 0
                )
            )
        }

        // 20...29：保留段后半（10 秒，90 RPM，其中第 25 秒为 104 RPM 峰值，第 26 秒为 240 RPM 毛刺）
        for sec in 20..<30 {
            dist += 8.5
            let cad: Int = if sec == 25 {
                104
            } else if sec == 26 {
                240 // 异常毛刺，应被忽略
            } else {
                90
            }
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300 + dist / 111_320.0,
                    longitude: 121.4700,
                    altitude: 15.0,
                    horizontalAccuracy: 4.0,
                    speed: 8.5,
                    heartRate: 152,
                    estimatedPower: 205.0,
                    grade: 0.0,
                    distanceFromStart: dist,
                    cadence: cad
                )
            )
        }

        // 30...34：结尾将被裁掉的 125 RPM 冲刺段
        for sec in 30..<35 {
            dist += 10.0
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.2300 + dist / 111_320.0,
                    longitude: 121.4700,
                    altitude: 15.0,
                    horizontalAccuracy: 4.0,
                    speed: 10.0,
                    heartRate: 165,
                    estimatedPower: 280.0,
                    grade: 0.0,
                    distanceFromStart: dist,
                    cadence: 125
                )
            )
        }

        // 裁剪保留 5...29
        let cropped = try RideCropProcessor.crop(
            trackPoints: points,
            startIndex: 5,
            endIndex: 29,
            settings: .default
        )

        // 轨迹点必须完整保留原始 cadence 字段
        #expect(cropped.trackPoints.count == 25)
        #expect(cropped.trackPoints.first?.cadence == 80)
        #expect(cropped.trackPoints[10].cadence == 0)
        #expect(cropped.trackPoints[20].cadence == 104)

        // 10 个 80 RPM + 8 个 90 RPM + 1 个 104 RPM（5 个 0 RPM 滑行与 1 个 240 RPM 毛刺均剔除）
        // 均值 = (10*80 + 8*90 + 104) / 19 = 1624 / 19 = 85.47 -> 85 RPM；峰值 = 104 RPM
        #expect(cropped.averageCadence == 85)
        #expect(cropped.maxCadence == 104)

        // 仅裁剪到 0 RPM 滑行区间（15...19）时，均踏频与峰值踏频均为 nil
        let coastOnly = try RideCropProcessor.crop(
            trackPoints: points,
            startIndex: 15,
            endIndex: 19,
            settings: .default
        )
        #expect(coastOnly.averageCadence == nil)
        #expect(coastOnly.maxCadence == nil)
    }

    @Test("路线裁剪与离线分析对显式 cadence == 0 点执行 0 W 门控，且不改变 cadence == nil 老记录功率")
    func cropAndAnalyticsGatePowerToZeroOnZeroCadenceWhilePreservingNilCadence() throws {
        let baseDate = Date(timeIntervalSince1970: 1_761_300_000)

        func buildTrack(cadenceForSecond: (Int) -> Int?) -> [TrackPoint] {
            var list: [TrackPoint] = []
            var dist = 0.0
            for sec in 0..<20 {
                if sec > 0 { dist += 10.0 }
                let cad = cadenceForSecond(sec)
                // 刻意给所有点写入 240 W，验证 cadence == 0 门控归零、cadence == nil 保持 240 W
                list.append(
                    TrackPoint(
                        timestamp: baseDate.addingTimeInterval(Double(sec)),
                        latitude: 31.2300 + dist / 111_320.0,
                        longitude: 121.4700,
                        altitude: 15.0,
                        horizontalAccuracy: 4.0,
                        speed: 10.0,
                        heartRate: 145,
                        estimatedPower: 240.0,
                        grade: 0.0,
                        distanceFromStart: dist,
                        cadence: cad
                    )
                )
            }
            return list
        }

        // 1. 前 10 秒踩踏（88 RPM）+ 后 10 秒高速滑行（0 RPM）
        let mixedPoints = buildTrack { sec in sec < 10 ? 88 : 0 }
        let coastOnlyCrop = try RideCropProcessor.crop(
            trackPoints: mixedPoints,
            startIndex: 10,
            endIndex: 19,
            settings: .default
        )
        #expect(coastOnlyCrop.averagePower == nil)
        #expect(coastOnlyCrop.maxPower == nil)
        #expect(coastOnlyCrop.normalizedPowerWatts == nil)
        #expect(coastOnlyCrop.activeCalories == 0)

        let fullMixedCrop = try RideCropProcessor.crop(
            trackPoints: mixedPoints,
            startIndex: 0,
            endIndex: 19,
            settings: .default
        )
        let mixedAvg = try #require(fullMixedCrop.averagePower)
        let mixedNP = try #require(fullMixedCrop.normalizedPowerWatts)
        let mixedMax = try #require(fullMixedCrop.maxPower)
        #expect(mixedAvg < 150.0)
        #expect(mixedAvg <= mixedNP + 1e-6)
        #expect(mixedNP <= mixedMax + 1e-6)

        // 2. RideAnalyticsSnapshot 与裁剪口径对齐：0 RPM 点功率被清洗为 0 W 且满足不变量
        let analytics = RideAnalyticsSnapshot.build(from: mixedPoints)
        let sanitizedCoasting = analytics.trackPoints.filter { $0.cadence == 0 }
        #expect(!sanitizedCoasting.isEmpty)
        #expect(sanitizedCoasting.allSatisfy { $0.estimatedPower == 0 })
        let robustAvg = try #require(analytics.robustAveragePower)
        let robustNP = try #require(analytics.robustNormalizedPower)
        let robustMax = try #require(analytics.sustainedMaxPower)
        #expect(robustAvg < 150.0)
        #expect(robustAvg <= robustNP + 1e-6)
        #expect(robustNP <= robustMax + 1e-6)

        // 3. cadence == nil 老记录 100% 保留原有 240 W 功率与千卡
        let legacyPoints = buildTrack { _ in nil }
        let legacyCrop = try RideCropProcessor.crop(
            trackPoints: legacyPoints,
            startIndex: 10,
            endIndex: 19,
            settings: .default
        )
        let legacyAvg = try #require(legacyCrop.averagePower)
        let legacyNP = try #require(legacyCrop.normalizedPowerWatts)
        let legacyMax = try #require(legacyCrop.maxPower)
        #expect(abs(legacyAvg - 240.0) < 1.0)
        #expect(abs(legacyNP - 240.0) < 1.0)
        #expect(abs(legacyMax - 240.0) < 1.0)
        #expect(legacyCrop.activeCalories > 2.0)
    }
}

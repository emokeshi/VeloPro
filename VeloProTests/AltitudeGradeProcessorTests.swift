//
//  AltitudeGradeProcessorTests.swift
//  VeloProTests
//

import Foundation
import Testing
@testable import VeloPro

@Suite("气压计海拔校准、滞回爬升与实时坡度引擎")
struct AltitudeGradeProcessorTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeLocation(
        offsetSeconds: TimeInterval,
        gpsAltitude: Double,
        verticalAccuracy: Double,
        dopplerSpeed: Double = 5.0
    ) -> LocationTelemetrySample {
        LocationTelemetrySample(
            timestamp: baseDate.addingTimeInterval(offsetSeconds),
            latitude: 31.2304,
            longitude: 121.4737,
            gpsAltitude: gpsAltitude,
            horizontalAccuracy: 5.0,
            verticalAccuracy: verticalAccuracy,
            dopplerSpeed: dopplerSpeed
        )
    }

    private func makeAltimeter(
        offsetSeconds: TimeInterval,
        relativeAltitude: Double,
        pressureKPa: Double = 101.3
    ) -> AltimeterSample {
        AltimeterSample(
            timestamp: baseDate.addingTimeInterval(offsetSeconds),
            relativeAltitude: relativeAltitude,
            pressureKPa: pressureKPa
        )
    }

    @Test("气压计模式仅使用首个高置信度 GPS 海拔作为基准，并支持与气压样本乱序到达")
    func calibratesBaseAltitudeFromFirstHighConfidenceGPS() {
        var processor = AltitudeGradeProcessor(supportsBarometer: true)

        // 低置信度点（verticalAccuracy < 0 或 > 15）不应触发锚定
        processor.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 200, verticalAccuracy: -1),
            totalDistance: 0
        )
        #expect(!processor.hasCalibratedBaseAltitude)

        processor.processLocationSample(
            makeLocation(offsetSeconds: 1, gpsAltitude: 180, verticalAccuracy: 16.0),
            totalDistance: 5
        )
        #expect(!processor.hasCalibratedBaseAltitude)

        // 首个高置信度 GPS（verticalAccuracy <= 15）锁存基准海拔
        processor.processLocationSample(
            makeLocation(offsetSeconds: 2, gpsAltitude: 52.5, verticalAccuracy: 12.0),
            totalDistance: 10
        )
        #expect(processor.hasCalibratedBaseAltitude)
        #expect(processor.calibratedBaseAltitude == 52.5)
        #expect(processor.currentAltitude == 52.5)

        // 后续 GPS 海拔不应覆盖初始基准，高度变化完全由气压增量驱动
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 3, relativeAltitude: 0.0))
        processor.processLocationSample(
            makeLocation(offsetSeconds: 4, gpsAltitude: 99.0, verticalAccuracy: 4.0),
            totalDistance: 20
        )
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 5, relativeAltitude: 4.5))

        #expect(processor.calibratedBaseAltitude == 52.5)
        #expect(abs(processor.currentAltitude - 57.0) < 1e-6)

        // 场景二：气压计样本先到达、高置信度 GPS 随后到达，不应产生虚假爬升跳变
        var baroFirstProcessor = AltitudeGradeProcessor(supportsBarometer: true)
        baroFirstProcessor.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0.0))
        baroFirstProcessor.processAltimeterSample(makeAltimeter(offsetSeconds: 1, relativeAltitude: 2.5))
        baroFirstProcessor.processLocationSample(
            makeLocation(offsetSeconds: 2, gpsAltitude: 102.5, verticalAccuracy: 8.0),
            totalDistance: 20
        )
        #expect(abs(baroFirstProcessor.currentAltitude - 102.5) < 1e-6)
        #expect(abs(baroFirstProcessor.totalElevationGain - 2.5) < 1e-6)

        baroFirstProcessor.processAltimeterSample(makeAltimeter(offsetSeconds: 3, relativeAltitude: 6.0))
        #expect(abs(baroFirstProcessor.currentAltitude - 106.0) < 1e-6)
        #expect(abs(baroFirstProcessor.totalElevationGain - 6.0) < 1e-6)
    }

    @Test("气压计长途骑行持续接收极高置信度 GPS 时慢速防漂移，且不引入虚假爬升与破坏坡度")
    func correctsLongRideBarometerDriftSlowlyWithoutFalseElevationGain() {
        var processor = AltitudeGradeProcessor(supportsBarometer: true)
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0.0))
        processor.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 100.0, verticalAccuracy: 6.0, dopplerSpeed: 8.0),
            totalDistance: 0.0,
            smoothedSpeed: 8.0
        )
        #expect(processor.calibratedBaseAltitude == 100.0)

        // 模拟数小时后天气变化导致气压计相对高度维持 0 m，但真实海拔持续稳定在 115 m（verticalAccuracy <= 10）
        for second in 1...120 {
            processor.processAltimeterSample(makeAltimeter(offsetSeconds: Double(second), relativeAltitude: 0.0))
            processor.processLocationSample(
                makeLocation(offsetSeconds: Double(second), gpsAltitude: 115.0, verticalAccuracy: 5.0, dopplerSpeed: 8.0),
                totalDistance: Double(second) * 8.0,
                smoothedSpeed: 8.0
            )
        }

        // 基准海拔应已被缓慢拉齐向 115 m 靠近，但爬升与坡度仍严格由气压计相对高度驱动（保持 0）
        #expect((processor.calibratedBaseAltitude ?? 0) > 110.0)
        #expect(processor.currentAltitude > 110.0)
        #expect(processor.totalElevationGain == 0)
        #expect(processor.totalElevationLoss == 0)
        #expect(processor.currentGrade == 0)
    }

    @Test("无气压计环境优雅降级为滤波后的 GPS 海拔")
    func fallsBackToFilteredGPSAltitudeWhenBarometerUnavailable() {
        var processor = AltitudeGradeProcessor(supportsBarometer: false)

        // 无效垂直精度应被忽略
        processor.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 999, verticalAccuracy: -1),
            totalDistance: 0
        )
        #expect(processor.currentAltitude == 0)

        let rawAltitudes = [50.0, 56.0, 48.0, 52.0, 50.0]
        var filteredOutputs: [Double] = []
        for (idx, alt) in rawAltitudes.enumerated() {
            let snapshot = processor.processLocationSample(
                makeLocation(offsetSeconds: Double(idx + 1), gpsAltitude: alt, verticalAccuracy: 10.0),
                totalDistance: Double(idx) * 5.0
            )
            filteredOutputs.append(snapshot.currentAltitude)
        }

        // 经滤波后 56.0 毛刺应被显著平滑（远低于 56.0）
        #expect(filteredOutputs[1] > 50.0 && filteredOutputs[1] < 53.0)
        // 气压样本在降级模式下不应生效
        let beforeBaro = processor.currentAltitude
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 10, relativeAltitude: 30.0))
        #expect(processor.currentAltitude == beforeBaro)
    }

    @Test("抗风噪滞回算法屏蔽阵风微抖，精准统计真实爬升与下降")
    func rejectsWindNoiseWithHysteresisAndAccumulatesRealElevation() {
        var processor = AltitudeGradeProcessor(
            supportsBarometer: true,
            configuration: AltitudeGradeConfiguration(elevationHysteresisMeters: 1.8)
        )

        processor.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 10.0, verticalAccuracy: 5.0),
            totalDistance: 0
        )

        // 迎面阵风引发 ±1.5m 气压抖动（小于 1.8m 滞回阈值）
        let windNoise = [0.0, 1.2, -0.9, 1.5, -1.4, 0.8, -0.7, 1.4, 0.0]
        for (idx, rel) in windNoise.enumerated() {
            processor.processAltimeterSample(makeAltimeter(offsetSeconds: Double(idx), relativeAltitude: rel))
        }
        #expect(processor.totalElevationGain == 0)
        #expect(processor.totalElevationLoss == 0)

        // 持续爬坡至 +10m（中途夹杂小于 1.8m 的风噪回落，不应计入下降或重复计入爬升）
        let climbWithNoise = [1.0, 2.5, 1.8, 4.0, 3.0, 6.5, 5.4, 8.2, 7.3, 10.0]
        for (idx, rel) in climbWithNoise.enumerated() {
            processor.processAltimeterSample(
                makeAltimeter(offsetSeconds: Double(20 + idx), relativeAltitude: rel)
            )
        }
        #expect(abs(processor.totalElevationGain - 10.0) < 1e-6)
        #expect(processor.totalElevationLoss == 0)

        // 随后下坡 5m（10.0 -> 5.0，期间夹杂小幅反弹 6.2 -> 5.0）
        let descent = [9.2, 8.0, 6.8, 5.0, 6.2, 5.0]
        for (idx, rel) in descent.enumerated() {
            processor.processAltimeterSample(
                makeAltimeter(offsetSeconds: Double(40 + idx), relativeAltitude: rel)
            )
        }
        #expect(abs(processor.totalElevationGain - 10.0) < 1e-6)
        #expect(abs(processor.totalElevationLoss - 5.0) < 1e-6)
    }

    @Test("基于 30 米滑动距离窗口计算实时坡度，低速或距离不足 15 米输出 0%，并限幅在 ±30%")
    func computesSlidingWindowGradeWithLowSpeedShortDistanceZeroingAndClamping() {
        var processor = AltitudeGradeProcessor(
            supportsBarometer: true,
            configuration: AltitudeGradeConfiguration(
                gradeWindowDistanceMeters: 30.0,
                minGradeWindowDistanceMeters: 15.0,
                minGradeSpeedMetersPerSecond: 0.8,
                maxAbsGradePercent: 30.0
            )
        )

        processor.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 100.0, verticalAccuracy: 5.0, dopplerSpeed: 5.0),
            totalDistance: 0,
            smoothedSpeed: 5.0
        )
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0.0))

        // 样本距离不足 15 米（10 米爬升 1 米）应输出 0%
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 2, relativeAltitude: 1.0))
        processor.processLocationSample(
            makeLocation(offsetSeconds: 2, gpsAltitude: 101.0, verticalAccuracy: 5.0, dopplerSpeed: 5.0),
            totalDistance: 10.0,
            smoothedSpeed: 5.0
        )
        #expect(processor.currentGrade == 0)

        // 模拟 0~20m 平路 (0%), 20~50m 均匀 10% 上坡（每 5 米一个点）
        var flatAndClimbProcessor = AltitudeGradeProcessor(supportsBarometer: true)
        let profile: [(distance: Double, relAlt: Double)] = [
            (0, 0.0),
            (5, 0.0),
            (10, 0.0),
            (15, 0.0),
            (20, 0.0),
            (25, 0.5),
            (30, 1.0),
            (35, 1.5),
            (40, 2.0),
            (45, 2.5),
            (50, 3.0),
        ]

        var gradeAt35 = 0.0
        var gradeAt50 = 0.0
        for (idx, point) in profile.enumerated() {
            flatAndClimbProcessor.processAltimeterSample(
                makeAltimeter(offsetSeconds: Double(idx), relativeAltitude: point.relAlt)
            )
            let snapshot = flatAndClimbProcessor.processLocationSample(
                makeLocation(offsetSeconds: Double(idx), gpsAltitude: 100 + point.relAlt, verticalAccuracy: 5.0),
                totalDistance: point.distance,
                smoothedSpeed: 5.0
            )
            if point.distance == 35 { gradeAt35 = snapshot.currentGrade }
            if point.distance == 50 { gradeAt50 = snapshot.currentGrade }
        }

        // 在 35m 处，过去 30m 窗口 [5m..35m] 海拔差 1.5m -> 1.5 / 30 = 5.0%
        #expect(abs(gradeAt35 - 5.0) < 0.05)
        // 在 50m 处，过去 30m 窗口 [20m..50m] 全程 10% 上坡 -> 3.0 / 30 = 10.0%
        #expect(abs(gradeAt50 - 10.0) < 0.05)

        // 低速状态（0.5 m/s < 0.8 m/s）应输出 0%
        let lowSpeedSnapshot = flatAndClimbProcessor.processLocationSample(
            makeLocation(offsetSeconds: 12, gpsAltitude: 103.5, verticalAccuracy: 5.0, dopplerSpeed: 0.5),
            totalDistance: 52.0,
            smoothedSpeed: 0.5
        )
        #expect(lowSpeedSnapshot.currentGrade == 0)

        // 极限陡坡 (+45% / -45%) 应限幅至 +30% / -30%
        var steepUpProcessor = AltitudeGradeProcessor(supportsBarometer: true)
        steepUpProcessor.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0))
        steepUpProcessor.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 100, verticalAccuracy: 5),
            totalDistance: 0,
            smoothedSpeed: 4.0
        )
        steepUpProcessor.processAltimeterSample(makeAltimeter(offsetSeconds: 6, relativeAltitude: 13.5))
        let steepUp = steepUpProcessor.processLocationSample(
            makeLocation(offsetSeconds: 6, gpsAltitude: 113.5, verticalAccuracy: 5),
            totalDistance: 30,
            smoothedSpeed: 4.0
        )
        #expect(steepUp.currentGrade == 30.0)

        var steepDownProcessor = AltitudeGradeProcessor(supportsBarometer: true)
        steepDownProcessor.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0))
        steepDownProcessor.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 100, verticalAccuracy: 5),
            totalDistance: 0,
            smoothedSpeed: 10.0
        )
        steepDownProcessor.processAltimeterSample(makeAltimeter(offsetSeconds: 3, relativeAltitude: -13.5))
        let steepDown = steepDownProcessor.processLocationSample(
            makeLocation(offsetSeconds: 3, gpsAltitude: 86.5, verticalAccuracy: 5),
            totalDistance: 30,
            smoothedSpeed: 10.0
        )
        #expect(steepDown.currentGrade == -30.0)
    }

    @Test("暂停恢复与初始气压未就绪阶段绝不产生虚假陡坡毛刺（回归真机 -9.2% / -4.9% 异常）")
    func avoidsFalseGradeCliffsOnInitialCalibrationAndAfterPause() {
        var processor = AltitudeGradeProcessor(supportsBarometer: true)

        // 1. 初始阶段先收到 GPS 基准校准，尚未收到气压计相对高度前，坡度必须保持 0%（不混入假 0 基准）
        processor.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 6.4, verticalAccuracy: 8.0, dopplerSpeed: 4.0),
            totalDistance: 0,
            smoothedSpeed: 4.0
        )
        processor.processLocationSample(
            makeLocation(offsetSeconds: 4, gpsAltitude: 6.4, verticalAccuracy: 8.0, dopplerSpeed: 4.0),
            totalDistance: 20,
            smoothedSpeed: 4.0
        )
        // 气压计首个样本以 -2.0m 到达，随后在平路上保持 -2.0m
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 5, relativeAltitude: -2.0))
        let afterFirstBaro = processor.processLocationSample(
            makeLocation(offsetSeconds: 5, gpsAltitude: 4.6, verticalAccuracy: 8.0, dopplerSpeed: 4.0),
            totalDistance: 24,
            smoothedSpeed: 4.0
        )
        #expect(afterFirstBaro.currentGrade == 0)

        // 2. 正常平路骑行 40m
        for s in 6...15 {
            processor.processAltimeterSample(makeAltimeter(offsetSeconds: Double(s), relativeAltitude: -2.0))
            processor.processLocationSample(
                makeLocation(offsetSeconds: Double(s), gpsAltitude: 4.6, verticalAccuracy: 8.0, dopplerSpeed: 4.0),
                totalDistance: 24 + Double(s - 5) * 4.0,
                smoothedSpeed: 4.0
            )
        }

        // 3. 模拟暂停 150 秒期间气压漂移 +1.0m（-2.0 -> -1.0），恢复骑行后平路推进不应出现 -4.9% 假下坡
        processor.resetGradeWindow()
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 165, relativeAltitude: -1.0))
        let resumeFirst = processor.processLocationSample(
            makeLocation(offsetSeconds: 165, gpsAltitude: 5.6, verticalAccuracy: 8.0, dopplerSpeed: 3.5),
            totalDistance: 64.0,
            smoothedSpeed: 3.5
        )
        #expect(resumeFirst.currentGrade == 0)

        for step in 1...6 {
            processor.processAltimeterSample(makeAltimeter(offsetSeconds: Double(165 + step), relativeAltitude: -1.0))
            let snap = processor.processLocationSample(
                makeLocation(offsetSeconds: Double(165 + step), gpsAltitude: 5.6, verticalAccuracy: 8.0, dopplerSpeed: 3.5),
                totalDistance: 64.0 + Double(step) * 3.5,
                smoothedSpeed: 3.5
            )
            #expect(abs(snap.currentGrade) < 0.05)
        }
    }

    @Test("海拔单点极端毛刺在实时气压/GPS 降级与离线清洗中均被过滤，同时无损保留真实缓坡与山顶")
    func filtersSinglePointAltitudeSpikesWhilePreservingRealTerrainPeaks() {
        // 1. 离线/展示层 despikeAltitudes：剔除单点 +65m 与 -45m 毛刺，保留真实爬坡顶峰
        let altitudes = [15.0, 15.2, 80.0, 15.5, 16.0, -30.0, 16.5, 22.0, 26.0, 22.0, 18.0]
        let distances = (0..<altitudes.count).map { Double($0) * 35.0 }
        let timestamps = (0..<altitudes.count).map { baseDate.addingTimeInterval(Double($0 * 5)) }

        let cleaned = AltitudeGradeProcessor.despikeAltitudes(
            altitudes,
            distances: distances,
            timestamps: timestamps
        )
        #expect(cleaned[2] < 18.0)
        #expect(cleaned[5] > 14.0 && cleaned[5] < 18.0)
        // 真实山顶 26.0m（+4m / 35m = 11.4% 坡度）被 100% 保留
        #expect(abs(cleaned[8] - 26.0) < 1e-6)
        #expect((cleaned.min() ?? 0) <= (cleaned.max() ?? 0))
        #expect((cleaned.max() ?? 0) == 26.0)

        // 2. 气压计模式：拦截单秒 +40m 瞬态尖峰，不污染 currentAltitude 与 totalElevationGain
        var baro = AltitudeGradeProcessor(supportsBarometer: true)
        baro.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 20.0, verticalAccuracy: 5.0),
            totalDistance: 0
        )
        baro.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0.0))
        baro.processAltimeterSample(makeAltimeter(offsetSeconds: 1, relativeAltitude: 0.2))
        let afterGlitch = baro.processAltimeterSample(makeAltimeter(offsetSeconds: 2, relativeAltitude: 42.0))
        #expect(afterGlitch.currentAltitude < 22.0)
        #expect(afterGlitch.totalElevationGain == 0)

        // 3. 无气压计 GPS 降级模式：低置信度单点 +80m 跳变被丢弃
        var gpsFallback = AltitudeGradeProcessor(supportsBarometer: false)
        gpsFallback.processLocationSample(
            makeLocation(offsetSeconds: 0, gpsAltitude: 20.0, verticalAccuracy: 8.0),
            totalDistance: 0
        )
        let afterGPSGlitch = gpsFallback.processLocationSample(
            makeLocation(offsetSeconds: 1, gpsAltitude: 100.0, verticalAccuracy: 25.0),
            totalDistance: 6
        )
        #expect(abs(afterGPSGlitch.currentAltitude - 20.0) < 1e-6)
        #expect(afterGPSGlitch.totalElevationGain == 0)
    }
}

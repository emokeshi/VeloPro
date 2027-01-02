//
//  RideAnalyticsCropAndExportTests.swift
//  VeloProTests
//
//  骑行数据分析图表、分段、路线裁剪、GPX 1.1 导出与 14 天节奏测试套件：
//  - ChartDownsampler 降采样保留首尾与局部极值、最近距离点匹配与坐标轴刻度
//  - RideSplitCalculator 整公里/末段余量切分、剔除 >10s 暂停与 <0.7 m/s 红灯静止时长
//  - 四大图表视觉峰值与下方统计行同源一致（自动洗白 521 W 污染、保留真实 3 秒冲刺、平滑阶梯心率与踏频序列）
//  - RideCropProcessor 裁剪重算全指标、边界保护、0 RPM 门控与 RideMotionThresholds 离线阈值统一
//  - GPX 1.1 导出（含 XML 转义、<gpxtpx:hr>/<gpxtpx:cad>/<power> 与 0 RPM 门控）及临时文件名清理
//  - RideRhythmCalculator 14 天跨月/跨年分桶、同日累加与 <50m 误触过滤
//

import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import VeloPro

@Suite("骑行分析图表、裁剪重算、GPX 导出与 14 天节奏")
struct RideAnalyticsCropAndExportTests {
    private let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

    private func makePoint(
        second: TimeInterval,
        distanceMeters: Double,
        altitude: Double = 20.0,
        speed: Double = 8.0,
        heartRate: Int? = 148,
        power: Double = 185.0,
        cadence: Int? = nil
    ) -> TrackPoint {
        TestSupport.makeTrackPoint(
            timestamp: baseDate.addingTimeInterval(second),
            latitude: 31.2300 + distanceMeters / 111_320.0,
            longitude: 121.4700,
            altitude: altitude,
            speed: speed,
            heartRate: heartRate,
            estimatedPower: power,
            distanceFromStart: distanceMeters,
            cadence: cadence
        )
    }

    // MARK: - 1. 图表降采样、分段剔停顿与四大图表峰值同源

    @Test("ChartDownsampler 控制上限并保留首尾与极值，ChartElevationScale 与 ChartAxisTicks 计算准确")
    func downsamplerElevationScaleAndAxisTicks() {
        #expect(ChartDownsampler.downsample([], maxPoints: 260).isEmpty)
        let short = (0..<40).map { makePoint(second: Double($0), distanceMeters: Double($0) * 8) }
        #expect(ChartDownsampler.downsample(short, maxPoints: 260) == short)
        #expect(ChartDownsampler.downsample(short, maxPoints: 2) == [short.first!, short.last!])

        let total = 12_000
        let peakIdx = 3_456
        let valleyIdx = 8_765
        let large = (0..<total).map { i -> TrackPoint in
            let spd = i == peakIdx ? 22.5 : (i == valleyIdx ? 0.5 : 8.0 + sin(Double(i) / 180.0) * 2.0)
            return makePoint(second: Double(i), distanceMeters: Double(i) * 7.5, altitude: 100 + sin(Double(i) / 400.0) * 45, speed: spd)
        }
        let sampled = ChartDownsampler.downsample(large, metric: .speed, maxPoints: 260)
        #expect(sampled.count <= 260 && sampled.first == large.first && sampled.last == large.last)
        #expect(sampled.contains(large[peakIdx]) && sampled.contains(large[valleyIdx]))
        for idx in 1..<sampled.count {
            #expect(sampled[idx].timestamp > sampled[idx - 1].timestamp && sampled[idx].distanceFromStart >= sampled[idx - 1].distanceFromStart)
        }

        // 心率全缺失回退海拔极值
        let noHR = (0..<1_500).map { makePoint(second: Double($0), distanceMeters: Double($0) * 6, altitude: $0 == 777 ? 320 : 20, heartRate: nil) }
        #expect(ChartDownsampler.downsample(noHR, metric: .heartRate, maxPoints: 240).contains(noHR[777]))

        // nearestPoint 精准匹配
        let kmPts = (0...3).map { makePoint(second: Double($0 * 100), distanceMeters: Double($0 * 1_000)) }
        #expect(ChartDownsampler.nearestPoint(in: kmPts, toDistanceKm: 0.4) == kmPts[0])
        #expect(ChartDownsampler.nearestPoint(in: kmPts, toDistanceKm: 0.6) == kmPts[1])
        #expect(ChartDownsampler.nearestPoint(in: kmPts, toDistanceKm: 9.9) == kmPts[3])

        // 刻度与海拔下半区映射
        let distTicks = ChartAxisTicks.distanceTicks(maxDistanceKm: 2.45)
        #expect(distTicks.step == 0.5 && distTicks.labeledTicks == [0.5, 1.0, 1.5, 2.0])
        #expect(ChartAxisTicks.yAxisTicks(domain: 99...199, desiredCount: 4) == [120, 140, 160, 180])
        let scale = ChartElevationScale(points: [makePoint(second: 0, distanceMeters: 0, altitude: 50, speed: 5), makePoint(second: 100, distanceMeters: 1000, altitude: 250, speed: 10)], metric: .speed, elevationBandRatio: 0.5)
        #expect(scale.mappedAltitude(250) > scale.mappedAltitude(50))
    }

    @Test("RideSplitCalculator 整公里/末段余量切分守恒，剔除 >10s 暂停与 <0.7 m/s 红灯静止时长")
    func splitCalculatorConservationAndPauseExclusion() {
        #expect(RideSplitCalculator.calculateSplits(from: []).isEmpty)

        // 1. 跨边界线性插值与末段余量守恒
        let interpPts = [
            makePoint(second: 0, distanceMeters: 0, altitude: 50, speed: 10, heartRate: 150, power: 180),
            makePoint(second: 150, distanceMeters: 1_500, altitude: 80, speed: 10, heartRate: 150, power: 180),
            makePoint(second: 245, distanceMeters: 2_450, altitude: 70.5, speed: 10, heartRate: 160, power: 220)
        ]
        let interpSplits = RideSplitCalculator.calculateSplits(from: interpPts)
        #expect(interpSplits.count == 3 && !interpSplits[0].isPartial && interpSplits[2].isPartial)
        #expect(abs(interpSplits.reduce(0) { $0 + $1.distanceMeters } - 2_450) < 0.01)
        #expect(abs(interpSplits.reduce(0) { $0 + $1.duration } - 245) < 0.01)
        #expect(abs(interpSplits.reduce(0) { $0 + $1.elevationDelta } - 20.5) < 0.01)

        // 2. 剔除红灯静止 (< 0.7 m/s) 与自动暂停间隙 (> 10s)，分段均速与整体移动均速自洽
        let cruise = 16.6 / 3.6
        var cityPts: [TrackPoint] = [makePoint(second: 0, distanceMeters: 0, speed: cruise, heartRate: 126, power: 60)]
        var t = 0.0; var d = 0.0
        func ride(_ m: Double, hr: Int) {
            let steps = Int((m / cruise).rounded())
            let stepD = m / Double(max(1, steps))
            for _ in 0..<steps { t += 1; d += stepD; cityPts.append(makePoint(second: t, distanceMeters: d, speed: stepD, heartRate: hr, power: 60)) }
        }
        ride(500, hr: 126)
        for _ in 0..<60 { t += 1; cityPts.append(makePoint(second: t, distanceMeters: d, speed: 0, heartRate: 98, power: 0)) }
        for _ in 0..<20 { t += 1; d += 0.35; cityPts.append(makePoint(second: t, distanceMeters: d, speed: 0.35, heartRate: 102, power: 0)) }
        ride(493, hr: 126)
        ride(400, hr: 124)
        t += 180; d += 3; cityPts.append(makePoint(second: t, distanceMeters: d, speed: cruise, heartRate: 110, power: 55))
        ride(597, hr: 124)

        let citySplits = RideSplitCalculator.calculateSplits(from: cityPts)
        let movingSummary = HealthKitWorkoutImportConverter.analyzeTrackMovingAndStationaryDuration(trackPoints: cityPts)
        #expect(citySplits.count == 2)
        #expect(citySplits.allSatisfy { ($0.averageSpeed * 3.6) >= 16.0 && ($0.averageSpeed * 3.6) <= 17.2 })
        #expect(abs(citySplits.reduce(0) { $0 + $1.duration } - movingSummary.movingTime) < 1.0)
        #expect(citySplits[0].averageHeartRate == 126 && citySplits[1].averageHeartRate == 124)
    }

    @Test("详情页四大图表视觉峰值与下方统计行同源一致、阶梯心率平滑、Z1 坍缩自愈与踏频非零曲线")
    func chartPeakCoherenceHeartRateSmoothingZoneRepairAndCadenceSeries() throws {
        // 1. 单点毛刺 (24 m/s, 521 W, 195 bpm, 85 m) 全面洗白，真实 9s 冲刺忠实保留
        var dirty: [TrackPoint] = []
        var dist = 0.0
        for sec in 0..<600 {
            let baseSpd = (300...308).contains(sec) ? 9.5 : 5.8
            let basePwr = (300...308).contains(sec) ? 200.0 : 145.0
            let baseHR = (300...320).contains(sec) ? 158 : 132
            let baseAlt = 12.0 + sin(Double(sec) / 120.0) * 4.0
            if sec > 0 { dist += baseSpd }
            dirty.append(makePoint(
                second: Double(sec), distanceMeters: dist,
                altitude: sec == 250 ? 85 : baseAlt,
                speed: sec == 100 ? 24 : baseSpd,
                heartRate: sec == 200 ? 195 : baseHR,
                power: sec == 150 ? 521 : basePwr
            ))
        }
        let snap = RideAnalyticsSnapshot.build(from: dirty)
        let display = snap.resolvedDisplayMetrics(
            persistedAverageSpeed: 5.8, persistedMaxSpeed: 24.0,
            persistedAverageHeartRate: 135, persistedMaxHeartRate: 195,
            persistedAveragePower: 148, persistedNormalizedPower: 155, persistedMaxPower: 521
        )
        let chartPeakP = try #require(snap.chartPeakPower)
        let dispMaxP = try #require(display.maxPower)
        #expect(abs(dispMaxP - chartPeakP) <= 10.0 && dispMaxP < 250.0)
        #expect(display.maxHeartRate == 158 && snap.chartPeakHeartRate == 158)
        let dirtyPreparedHR = try #require(snap.preparedChart(for: .heartRate))
        #expect((dirtyPreparedHR.validMetricSeries.map(\.value).max() ?? 0) <= 158.0 + 1e-6)
        #expect(abs(display.maxSpeed - (snap.chartPeakSpeed ?? 0)) <= 0.5)
        #expect((display.maxAltitude ?? 999) < 20.0)

        // 2. 3.9.2 距离域 preparedChart(for: .heartRate) 契约：
        //    静止聚簇收口确保严格单值递增距离轴、5 点高斯平滑消除 60 bpm 直角跳变、精确保留全局峰谷极值与统计真值
        var stairPts: [TrackPoint] = (0..<30).map { i in
            let hr = i < 10 ? 120 : (i < 20 ? 180 : 140)
            return makePoint(second: Double(i * 5), distanceMeters: Double(i * 35), speed: 7, heartRate: hr)
        }
        // 在中途同一距离处插入静止聚簇，验证距离轴严格递增无竖线毛刺
        stairPts.insert(makePoint(second: 72, distanceMeters: 14 * 35.0, speed: 0, heartRate: 176), at: 15)
        stairPts.insert(makePoint(second: 74, distanceMeters: 14 * 35.0, speed: 0, heartRate: 178), at: 16)
        let stairSnap = RideAnalyticsSnapshot.build(from: stairPts)
        let preparedHR = try #require(stairSnap.preparedChart(for: .heartRate))
        let hrSeries = preparedHR.validMetricSeries
        let hrValues = hrSeries.map(\.value)
        #expect(stairSnap.maxHeartRate == 180 && (147...149).contains(stairSnap.averageHeartRate ?? 0))
        #expect(hrSeries.count >= 10)
        #expect(zip(hrSeries, hrSeries.dropFirst()).allSatisfy { $1.distanceKm > $0.distanceKm })
        #expect(abs((hrValues.min() ?? 0) - 120.0) < 1e-6)
        #expect(abs((hrValues.max() ?? 0) - 180.0) < 1e-6)
        let maxStepBpm = zip(hrValues, hrValues.dropFirst()).map { abs($1 - $0) }.max() ?? 99
        #expect(maxStepBpm > 0 && maxStepBpm <= 25.0)
        // 验证 120 -> 180 过渡段被 5 点高斯核单调软化，而非原始 60 bpm 直角台阶
        if let firstAboveBase = hrValues.firstIndex(where: { $0 > 120.5 }),
           let peakIdx = hrValues.firstIndex(where: { $0 >= 179.5 }),
           firstAboveBase < peakIdx {
            let riseSlice = Array(hrValues[firstAboveBase...peakIdx])
            #expect(riseSlice.count >= 4)
            #expect(zip(riseSlice, riseSlice.dropFirst()).allSatisfy { $1 >= $0 - 1e-6 })
        } else {
            Issue.record("Expected monotonic Gaussian rise from 120 bpm to pinned 180 bpm peak")
        }

        // 3. 历史 100% 坍缩 Z1 自动修复
        let hrPts = (0..<120).map { s in makePoint(second: Double(s), distanceMeters: Double(s) * 4.5, speed: 4.5, heartRate: s < 80 ? 120 : (s < 110 ? 145 : 153)) }
        let repairedZones = HeartRateZoneAnalyzer.resolveZoneSeconds(persisted: ["Z1": 120, "Z2": 0, "Z3": 0, "Z4": 0, "Z5": 0], trackPoints: hrPts, settings: RideSettings(maxHeartRate: 190, restingHeartRate: 60))
        #expect((repairedZones["Z2"] ?? 0) >= 25 && (repairedZones["Z3"] ?? 0) >= 5)

        // 4. 含踏频平滑曲线与非零统计（剔除 0 RPM 与 260 RPM 毛刺），全 nil / 全 0 返回 nil
        var cadPts: [TrackPoint] = []
        for sec in 0..<200 {
            let cad = (50..<60).contains(sec) ? 0 : ((120...124).contains(sec) ? 112 : (sec == 140 ? 260 : 85))
            cadPts.append(makePoint(second: Double(sec), distanceMeters: Double(sec) * 8, speed: 8, cadence: cad))
        }
        let cadSnap = RideAnalyticsSnapshot.build(from: cadPts)
        #expect(cadSnap.hasCadenceData && cadSnap.maxCadence == 112 && (84...87).contains(cadSnap.averageCadence ?? 0))
        #expect(!RideAnalyticsSnapshot.build(from: (0..<20).map { makePoint(second: Double($0), distanceMeters: Double($0) * 6, cadence: 0) }).hasCadenceData)
    }

    // MARK: - 2. 路线裁剪、0 RPM 门控与阈值统一

    @Test("路线裁剪全指标重算、异常索引保护、毛刺过滤、0 RPM 功率门控与离线静止阈值 0.7 m/s 对齐")
    func cropRecalculationGuardsZeroRpmGatingAndOfflineThresholds() throws {
        // 1. 静态阈值单数据源统一校验
        #expect(RideMotionThresholds.liveStationarySpeedMetersPerSecond == 0.5)
        #expect(RideMotionThresholds.offlineMovingSpeedMetersPerSecond == 0.7)
        #expect(RideSplitCalculator.movingSpeedThresholdMetersPerSecond == 0.7 && RideCropProcessor.movingSpeedThresholdMetersPerSecond == 0.7 && HealthKitWorkoutImportConverter.movingSpeedThresholdMetersPerSecond == 0.7)

        // 2. 裁掉开头静止与结尾异常飙升，距离归零且全指标重算
        var pts: [TrackPoint] = []
        for s in 0..<5 { pts.append(makePoint(second: Double(s), distanceMeters: 0, altitude: 10, speed: 0, heartRate: 95, power: 0, cadence: 118)) }
        var dist = 0.0
        for s in 5..<40 {
            if s > 5 { dist += 10 }
            let sprint = (20...23).contains(s)
            pts.append(makePoint(second: Double(s), distanceMeters: dist, altitude: 10 + Double(s - 5) * (12.0 / 34.0), speed: sprint ? 12 : 10, heartRate: 160, power: sprint ? 320 : 250, cadence: s == 25 ? 0 : 88))
        }
        for s in 40..<43 {
            dist += 33
            pts.append(makePoint(second: Double(s), distanceMeters: dist, altitude: 50, speed: 33, heartRate: 188, power: 950, cadence: 125))
        }

        let cropped = try RideCropProcessor.crop(trackPoints: pts, startIndex: 5, endIndex: 39, settings: RideSettings(maxHeartRate: 190, restingHeartRate: 60), originalActiveCalories: 20)
        #expect(cropped.trackPoints.count == 35 && cropped.trackPoints.first?.distanceFromStart == 0)
        #expect(abs(cropped.totalDistance - 340) < 0.01 && abs(cropped.maxSpeed - 12) < 0.01 && abs(cropped.totalElevationGain - 12) < 0.1)
        #expect(cropped.maxHeartRate == 160 && cropped.maxPower == 320 && cropped.averageCadence == 88 && cropped.activeCalories < 20)

        // 3. 异常边界保护
        #expect(throws: RideCropError.insufficientPoints) { try RideCropProcessor.crop(trackPoints: [], startIndex: 0, endIndex: 0, settings: .default) }
        #expect(throws: RideCropError.invalidIndexRange) { try RideCropProcessor.crop(trackPoints: pts, startIndex: 10, endIndex: 10, settings: .default) }
        #expect(throws: RideCropError.invalidIndexRange) { try RideCropProcessor.crop(trackPoints: pts, startIndex: -1, endIndex: 5, settings: .default) }

        // 4. 显式 cadence == 0 执行 0 W 门控，cadence == nil 老记录保留 240 W
        let mixed = (0..<20).map { s in makePoint(second: Double(s), distanceMeters: Double(s) * 10, speed: 10, power: 240, cadence: s < 10 ? 88 : 0) }
        let coastOnly = try RideCropProcessor.crop(trackPoints: mixed, startIndex: 10, endIndex: 19, settings: .default)
        #expect(coastOnly.averagePower == nil && coastOnly.activeCalories == 0)
        let fullMixed = try RideCropProcessor.crop(trackPoints: mixed, startIndex: 0, endIndex: 19, settings: .default)
        #expect((fullMixed.averagePower ?? 999) < 150)

        let legacyNil = (0..<20).map { s in makePoint(second: Double(s), distanceMeters: Double(s) * 10, speed: 10, power: 240, cadence: nil) }
        let legacyCrop = try RideCropProcessor.crop(trackPoints: legacyNil, startIndex: 10, endIndex: 19, settings: .default)
        #expect(abs((legacyCrop.averagePower ?? 0) - 240) < 1.0 && legacyCrop.activeCalories > 2.0)

        // 5. A1 不变量：原生骑行（importAlgorithmVersion == nil，即使已导出 HealthKit）裁剪后必须保持 nil；
        //    仅已导入记录（非 nil）升级至 HealthKitImportAlgorithm.currentVersion
        #expect(RideCropProcessor.resolvedImportAlgorithmVersion(existing: nil) == nil)
        #expect(RideCropProcessor.resolvedImportAlgorithmVersion(existing: 1) == HealthKitImportAlgorithm.currentVersion)
        #expect(RideCropProcessor.resolvedImportAlgorithmVersion(existing: 2) == HealthKitImportAlgorithm.currentVersion)
        #expect(RideCropProcessor.resolvedImportAlgorithmVersion(existing: HealthKitImportAlgorithm.currentVersion) == HealthKitImportAlgorithm.currentVersion)
    }

    // MARK: - 3. GPX 1.1 导出（含踏频扩展与路径清理）

    @Test("GPX 1.1 导出命名空间、XML 特殊字符转义、<gpxtpx:hr>/<gpxtpx:cad>/<power> 门控与安全临时文件名")
    func gpx11ExportExtensionsEscapingAndTempFileSanitization() async throws {
        let exporter = GPXExporter()
        let start = Date(timeIntervalSince1970: 1_763_800_255) // 2025-11-22T08:30:55Z

        #expect(throws: GPXExportError.emptyTrackPoints) {
            try exporter.generateGPXData(title: "空", startDate: start, trackPoints: [])
        }

        let pts = [
            TestSupport.makeTrackPoint(timestamp: start, latitude: 30.2741512, longitude: 120.1551489, altitude: 128.4, heartRate: 152, estimatedPower: 210, cadence: 88),
            TestSupport.makeTrackPoint(timestamp: start.addingTimeInterval(1), latitude: 30.27426, longitude: 120.15526, altitude: -3.2, heartRate: 140, estimatedPower: 142, cadence: 0),
            TestSupport.makeTrackPoint(timestamp: start.addingTimeInterval(2), latitude: 30.27436, longitude: 120.15536, altitude: 10, heartRate: nil, estimatedPower: 180, cadence: nil),
            TestSupport.makeTrackPoint(timestamp: start.addingTimeInterval(3), latitude: 30.27446, longitude: 120.15546, altitude: 10, heartRate: nil, estimatedPower: 180, cadence: 260)
        ]
        let trickyTitle = "晨骑 & 爬坡 <测试> \"A\" 'B'"
        // 3. 裁剪预览前缀和与正式裁剪引擎单数据源完全一致
        let previewPrefix = RideCropProcessor.buildPreviewPrefix(from: pts)
        let fullCrop = try RideCropProcessor.crop(trackPoints: pts, startIndex: 0, endIndex: pts.count - 1, settings: .default)
        let fullPreview = previewPrefix.metrics(startIndex: 0, endIndex: pts.count - 1)
        #expect(abs(fullPreview.distance - fullCrop.totalDistance) < 1e-6)
        #expect(abs(fullPreview.movingTime - fullCrop.movingTime) < 1e-6)
        #expect(abs(fullPreview.averageMovingSpeed - fullCrop.averageMovingSpeed) < 1e-6)

        // 4. GPX 1.1 导出命名空间、XML 特殊字符转义、<gpxtpx:hr>/<gpxtpx:cad>/<power> 门控与安全临时文件名
        let data = try exporter.generateGPXData(title: trickyTitle, startDate: start, trackPoints: pts)
        let xml = try #require(String(data: data, encoding: .utf8))
        #expect(xml.contains("<gpx version=\"1.1\"") && xml.contains("xmlns:gpxtpx=\"http://www.garmin.com/xmlschemas/TrackPointExtension/v1\""))
        #expect(xml.contains("&amp;") && xml.contains("&lt;测试&gt;") && xml.contains("<gpxtpx:cad>88</gpxtpx:cad>") && xml.contains("<gpxtpx:cad>0</gpxtpx:cad>") && !xml.contains("<gpxtpx:cad>260</gpxtpx:cad>"))

        let parsed = try GPXTestXMLParser.parse(data: data)
        #expect(parsed.metadataName == trickyTitle && parsed.metadataTime == "2025-11-22T08:30:55Z" && parsed.trackPoints.count == 4)
        #expect(parsed.trackPoints[0].heartRate == "152" && parsed.trackPoints[0].cadence == "88" && parsed.trackPoints[0].power == "210")
        #expect(parsed.trackPoints[1].cadence == "0" && parsed.trackPoints[1].power == "0")
        #expect(!parsed.trackPoints[2].hasExtension && !parsed.trackPoints[3].hasExtension)

        let tempDir = try TestSupport.makeTempDirectory(prefix: "GPXExport")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = try await GPXExporter(outputDirectoryURL: tempDir).exportGPXFile(
            for: RideUploadPayload(
                id: UUID(), title: "夜骑 / 西山: *?\"<>|", startDate: start, endDate: start.addingTimeInterval(60),
                totalDistance: 500, movingTime: 60, elapsedTime: 60, totalElevationGain: 10, totalElevationLoss: 5,
                averageMovingSpeed: 8.3, maxSpeed: 10, averageHeartRate: 150, maxHeartRate: 160,
                averagePower: 200, maxPower: 250, activeCalories: 30, heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
                updatedAt: start, trackPoints: pts
            )
        )
        let name = fileURL.lastPathComponent
        #expect(name.hasPrefix("VeloPro_") && name.hasSuffix(".gpx") && !name.contains("/") && !name.contains(":") && !name.contains("*"))
    }

    // MARK: - 4. 近 14 天骑行节奏计算器

    @Test("近 14 天骑行节奏：跨月/跨年分桶、同日累加比例缩放、<50m 过滤与 0 RPM 功率门控/展示指标 SSOT")
    func rhythmCalculatorCrossMonthCrossYearScalingAndFiltering() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        func d(_ y: Int, _ m: Int, _ day: Int, _ h: Int = 8) -> Date {
            cal.date(from: DateComponents(calendar: cal, timeZone: cal.timeZone, year: y, month: m, day: day, hour: h))!
        }

        // 1. 空记录 -> 14 个零值分桶
        let empty = RideRhythmCalculator.summarize(samples: [], referenceDate: d(2026, 3, 5, 19), calendar: cal)
        #expect(empty.days.count == 14 && empty.days[13].isToday && !empty.hasRideToday)

        // 2. 跨月边界 (2/20 ~ 3/5) + 窗口外计入历史累计 + 同日多趟累加按峰值缩放
        let samples = [
            RideRhythmSample(startDate: d(2026, 2, 19, 23), distanceMeters: 42_000),
            RideRhythmSample(startDate: d(2026, 2, 20, 6), distanceMeters: 15_000),
            RideRhythmSample(startDate: d(2026, 2, 28, 9), distanceMeters: 30_000),
            RideRhythmSample(startDate: d(2026, 3, 5, 7), distanceMeters: 10_000),
            RideRhythmSample(startDate: d(2026, 3, 5, 17), distanceMeters: 20_000)
        ]
        let sum = RideRhythmCalculator.summarize(samples: samples, referenceDate: d(2026, 3, 5, 18), calendar: cal)
        #expect(sum.recent14DayActiveDays == 3 && sum.recent14DayRideCount == 4 && abs(sum.recent14DayDistanceKm - 75) < 1e-6)
        #expect(abs(sum.allTimeDistanceKm - 117) < 1e-6 && sum.days[13].isTodayHighlighted)
        #expect(abs(sum.days[0].normalizedHeightRatio - 0.5) < 1e-6 && abs(sum.days[13].normalizedHeightRatio - 1.0) < 1e-6)

        // 3. 跨年 + 负值/NaN + <50m 误触过滤
        let dirty = [
            RideRhythmSample(startDate: d(2026, 12, 22, 9), distanceMeters: 12_500),
            RideRhythmSample(startDate: d(2027, 1, 4, 8), distanceMeters: -500),
            RideRhythmSample(startDate: d(2027, 1, 4, 9), distanceMeters: .nan),
            RideRhythmSample(startDate: d(2027, 1, 4, 10), distanceMeters: 49.9)
        ]
        let sanitized = RideRhythmCalculator.summarize(samples: dirty, referenceDate: d(2027, 1, 4, 11), calendar: cal)
        #expect(sanitized.recent14DayActiveDays == 1 && !sanitized.hasRideToday && sanitized.days[13].barHeight() == 0)

        // 4. 0 RPM 门控在功率去毛刺后仍然保持 0 W，且展示层不再以 12%/6bpm/15W 容差强行覆写合法持久化指标
        let base = Date(timeIntervalSince1970: 1_766_200_000)
        let gatedPts: [TrackPoint] = [
            TestSupport.makeTrackPoint(timestamp: base, speed: 9.0, heartRate: 145, estimatedPower: 210, distanceFromStart: 0, cadence: 85),
            TestSupport.makeTrackPoint(timestamp: base.addingTimeInterval(1), speed: 9.0, heartRate: 146, estimatedPower: 180, distanceFromStart: 9, cadence: 0),
            TestSupport.makeTrackPoint(timestamp: base.addingTimeInterval(2), speed: 9.0, heartRate: 145, estimatedPower: 215, distanceFromStart: 18, cadence: 86),
        ]
        let powerSeries = RideChartSeriesBuilder.prepareSeries(from: gatedPts, metric: .power, maxPoints: 100)
        let coastPoint = try #require(powerSeries.first { abs($0.distanceFromStart - 9.0) < 0.5 })
        #expect(coastPoint.estimatedPower == 0)

        let snap = RideAnalyticsSnapshot.build(from: gatedPts)
        let trackMetrics = snap.resolvedDisplayMetrics(
            persistedAverageSpeed: 8.5,
            persistedMaxSpeed: 11.0,
            persistedAverageHeartRate: 145,
            persistedMaxHeartRate: 162,
            persistedAveragePower: 200,
            persistedNormalizedPower: 205,
            persistedMaxPower: 280
        )
        // 有轨迹时直接采用轨迹清洗峰值（不再按 12%/6bpm/15W 容差分支跳变），无轨迹时回退持久化极值
        #expect(abs(trackMetrics.maxSpeed - 9.0) < 0.01 && trackMetrics.maxHeartRate == 146)
        let emptySnapMetrics = RideAnalyticsSnapshot.build(from: []).resolvedDisplayMetrics(
            persistedAverageSpeed: 8.5,
            persistedMaxSpeed: 11.0,
            persistedAverageHeartRate: 145,
            persistedMaxHeartRate: 162,
            persistedAveragePower: 200,
            persistedNormalizedPower: 205,
            persistedMaxPower: 280
        )
        #expect(emptySnapMetrics.maxSpeed == 11.0 && emptySnapMetrics.maxHeartRate == 162 && emptySnapMetrics.maxPower == 280)
    }

    @Test("TrackPoint.updating 与裁剪/清洗/心率回填全链路保留 .meter 功率来源不退化")
    func trackPointUpdatingAndPipelinesPreserveMeterPowerSource() throws {
        let base = Date(timeIntervalSince1970: 1_766_300_000)

        // 1. TrackPoint.updating 默认完整透传 powerSource 与全部未修改字段，且支持通过显式可选变量置空可选字段
        let original = TrackPoint(
            timestamp: base,
            latitude: 31.23,
            longitude: 121.47,
            altitude: 15.0,
            horizontalAccuracy: 4.0,
            speed: 9.2,
            heartRate: 152,
            estimatedPower: 265,
            powerSource: .meter,
            grade: 1.5,
            distanceFromStart: 120,
            cadence: 90,
            frontGearIndex: 2,
            rearGearIndex: 7,
            frontGearTeeth: 52,
            rearGearTeeth: 17
        )
        let updatedSpeed = original.updating(speed: 10.1, distanceFromStart: 130)
        #expect(updatedSpeed.powerSource == .meter)
        #expect(updatedSpeed.heartRate == 152 && updatedSpeed.cadence == 90)
        #expect(updatedSpeed.frontGearIndex == 2 && updatedSpeed.rearGearIndex == 7 && updatedSpeed.rearGearTeeth == 17)

        let clearedHR: Int? = nil
        let updatedClearedHR = original.updating(heartRate: clearedHR)
        #expect(updatedClearedHR.powerSource == .meter && updatedClearedHR.heartRate == nil)

        // 2. 构造含单点速度/海拔/心率毛刺与非单调距离的 .meter 轨迹，校验分析快照清洗/降采样全链路保留 .meter
        let meterPoints: [TrackPoint] = (0..<12).map { idx in
            let isSpike = idx == 5
            return TrackPoint(
                timestamp: base.addingTimeInterval(Double(idx)),
                latitude: 31.23 + Double(idx) * 0.0001,
                longitude: 121.47 + Double(idx) * 0.0001,
                altitude: isSpike ? 140.0 : (15.0 + Double(idx) * 0.2),
                horizontalAccuracy: 4.0,
                speed: isSpike ? 29.0 : 9.0,
                heartRate: isSpike ? 205 : 148,
                estimatedPower: isSpike ? 1400 : 250,
                powerSource: .meter,
                grade: 0.5,
                distanceFromStart: idx == 6 ? 40.0 : Double(idx) * 9.0,
                cadence: 88,
                rearGearIndex: 7,
                frontGearTeeth: 52,
                rearGearTeeth: 17
            )
        }

        let analytics = RideAnalyticsSnapshot.build(from: meterPoints)
        #expect(!analytics.trackPoints.isEmpty)
        #expect(analytics.trackPoints.allSatisfy { $0.powerSource == .meter })
        #expect(analytics.hasHeartRateData && analytics.hasPowerData)
        #expect(analytics.preparedChart(for: .speed) != nil)
        #expect(analytics.preparedChart(for: .power) != nil)
        for metric in [RideChartMetric.speed, .power, .heartRate, .cadence, .altitude] {
            let series = analytics.chartPoints(for: metric)
            #expect(series.allSatisfy { $0.powerSource == .meter })
        }

        // 3. 裁剪流程保留 .meter 功率来源
        let cropResult = try RideCropProcessor.crop(
            trackPoints: analytics.trackPoints,
            startIndex: 2,
            endIndex: 9,
            settings: .default
        )
        #expect(cropResult.trackPoints.count == 8)
        #expect(cropResult.trackPoints.allSatisfy { $0.powerSource == .meter })

        // 4. HealthKit 心率回填保留 .meter 功率来源
        let hrlessMeterPoints = meterPoints.map { $0.updating(heartRate: clearedHR) }
        let backfillSamples = [
            HeartRateRawSample(uuid: UUID(), timestamp: base, bpm: 144),
            HeartRateRawSample(uuid: UUID(), timestamp: base.addingTimeInterval(5), bpm: 152),
            HeartRateRawSample(uuid: UUID(), timestamp: base.addingTimeInterval(11), bpm: 158),
        ]
        let backfill = RideHeartRateBackfillProcessor.applyBackfill(
            trackPoints: hrlessMeterPoints,
            rawSamples: backfillSamples,
            startDate: base,
            endDate: base.addingTimeInterval(11),
            settings: .default
        )
        #expect(backfill.didBackfill)
        #expect(backfill.trackPoints.allSatisfy { $0.powerSource == .meter })
    }

    @Test("P1-9, P2-2 & P2-3: 离线心率区间剔暂停、权威去毛刺峰值心率与偶长峰锚吸附、分段距离时长原子同入同出")
    func offlineHRPauseSegmentationAuthoritativePeakHRAndAtomicSplits() throws {
        let settings = RideSettings(maxHeartRate: 190, restingHeartRate: 60)

        // 1. P1-9: 30s 暂停间隙（dt=30s, segSpeed=0 < 0.7）必须被离线心率区间与裁剪心率统计剔除
        let hrPauseTrack: [TrackPoint] = [
            makePoint(second: 0, distanceMeters: 0, speed: 8.0, heartRate: 160),
            makePoint(second: 10, distanceMeters: 80, speed: 8.0, heartRate: 160),
            // 30s 暂停（移动 0m，静息心率 80 bpm）
            makePoint(second: 40, distanceMeters: 80, speed: 8.0, heartRate: 80),
            makePoint(second: 50, distanceMeters: 160, speed: 8.0, heartRate: 160),
        ]
        let zones = HeartRateZoneAnalyzer.calculateZoneSeconds(from: hrPauseTrack, settings: settings)
        let totalZoneDur = HeartRateZoneAnalyzer.totalDuration(of: zones)
        #expect(abs(totalZoneDur - 20.0) < 1e-6)

        let cropped = try RideCropProcessor.crop(trackPoints: hrPauseTrack, startIndex: 0, endIndex: 3, settings: settings)
        let croppedZoneTotal = HeartRateZoneAnalyzer.totalDuration(of: cropped.heartRateZoneSeconds)
        #expect(abs(croppedZoneTotal - 20.0) < 1e-6)

        // 2. P2-2: 偶长内部峰值平台在 5s SMA + LTTB 显示管线后保留精确峰谷，且 resolvedDisplayMetrics 采用权威 robustMaxHeartRate
        var plateauTrack: [TrackPoint] = []
        let hrs = [140, 140, 140, 178, 178, 140, 140, 140]
        for (i, hr) in hrs.enumerated() {
            plateauTrack.append(makePoint(second: Double(i), distanceMeters: Double(i * 10), speed: 10.0, heartRate: hr))
        }
        let displaySeries = HeartRateChartSmoother.buildDisplaySeries(from: plateauTrack)
        #expect(abs((displaySeries.map(\.bpm).max() ?? 0) - 178.0) < 1e-6)
        #expect(abs((displaySeries.map(\.bpm).min() ?? 0) - 140.0) < 1e-6)

        let snap = RideAnalyticsSnapshot.build(from: plateauTrack)
        let display = snap.resolvedDisplayMetrics(
            persistedAverageSpeed: 10.0,
            persistedMaxSpeed: 10.0,
            persistedAverageHeartRate: 150,
            persistedMaxHeartRate: 178,
            persistedAveragePower: nil,
            persistedNormalizedPower: nil,
            persistedMaxPower: nil
        )
        #expect(display.maxHeartRate == snap.robustMaxHeartRate && display.maxHeartRate == 178)

        // 3. P2-3: RideSplitCalculator 距离与时长原子同入同出，且对齐 RideCropProcessor（刹车末端降速至 0.3 m/s 仍计入有效移动段）
        let splitPts: [TrackPoint] = [
            makePoint(second: 0, distanceMeters: 0, speed: 8.0),
            makePoint(second: 50, distanceMeters: 400, speed: 8.0),
            // 刹车段：curSpeed=8.0, endSpeed=0.3, segDist=25m, dt=10s -> distanceSpeed=2.5 >= 0.7 -> 必须同时计入距离与时间
            makePoint(second: 60, distanceMeters: 425, speed: 0.3),
            // 静止暂停段：dt=20s, segDist=4m -> distanceSpeed=0.2 < 0.7 -> 距离与时间必须原子双双剔除
            makePoint(second: 80, distanceMeters: 429, speed: 0.1),
            makePoint(second: 150, distanceMeters: 1004, speed: 8.2),
        ]
        let splits = RideSplitCalculator.calculateSplits(from: splitPts, splitDistanceMeters: 1_000.0)
        #expect(splits.count == 1)
        #expect(splits[0].duration > 0)
        #expect(abs(splits[0].distanceMeters - 1_000.0) < 1e-3)
        #expect(abs(splits[0].duration - 130.0) < 1e-3)
    }

    @Test("B-3/B-4/B-25: 裁剪非均匀索引映射、区间时长四舍五入与短距/长距刻度去重")
    func cropNonUniformIndexMapZoneDurationRoundingAndAxisTicks() {
        // 1. 构造含长静止停顿的轨迹：前 10 点移动，中 60 点静止重合，后 10 点移动
        var pts: [TrackPoint] = []
        for i in 0..<10 {
            pts.append(makePoint(second: Double(i), distanceMeters: Double(i * 10), speed: 10))
        }
        let stopDist = 90.0
        for i in 10..<70 {
            pts.append(makePoint(second: Double(i), distanceMeters: stopDist, speed: 0))
        }
        for i in 70..<80 {
            pts.append(makePoint(second: Double(i), distanceMeters: stopDist + Double((i - 69) * 10), speed: 10))
        }
        let routeMap = RideCropDisplayRouteMap.build(from: pts, maxSampledPoints: 900)
        #expect(!routeMap.coordinates.isEmpty)
        #expect(routeMap.coordinates.count == routeMap.rawTrackIndices.count)
        // 静止段中任意点都应映射回同一停顿顶点，而不是线性偏移到后续路段
        let stopStartDisplay = routeMap.displayIndex(forRawIndex: 10)
        let stopMidDisplay = routeMap.displayIndex(forRawIndex: 40)
        let stopEndDisplay = routeMap.displayIndex(forRawIndex: 69)
        #expect(stopMidDisplay >= stopStartDisplay && stopMidDisplay <= stopEndDisplay)
        #expect(stopEndDisplay < routeMap.displayIndex(forRawIndex: 79))

        // 2. zoneDuration 先四舍五入整秒再判定满 1 小时，杜绝 "60:00"
        #expect(RideMetricsFormatter.zoneDuration(0) == "00:00")
        #expect(RideMetricsFormatter.zoneDuration(3599.4) == "59:59")
        #expect(RideMetricsFormatter.zoneDuration(3599.6) == "1:00:00")
        #expect(RideMetricsFormatter.zoneDuration(3600.0) == "1:00:00")

        // 3. 短距离 (< 0.4 km) 刻度标签无重复，长距离 (105 km) 尾部不贴边溢出
        let shortTicks = ChartAxisTicks.distanceTicks(maxDistanceKm: 0.35)
        let shortLabels = shortTicks.labeledTicks.map { ChartAxisTicks.formatDistanceTick($0, step: shortTicks.step) }
        #expect(Set(shortLabels).count == shortLabels.count)

        let longTicks = ChartAxisTicks.distanceTicks(maxDistanceKm: 105.0)
        #expect(longTicks.labeledTicks.allSatisfy { $0 < 105.0 * 0.92 })
    }

    @Test("Option B 心率距离网格 + 5 点高斯平滑：零重复 X/条码毛刺、单一连续分段、零阶梯且精确保留峰谷")
    func heartRateDoubleDisplayPipelineEliminatesStaircasesAndPreservesPeak() {
        // Case 1: 1 Hz 5 秒持值过渡（5 点高斯核消除阶梯并精确保留全局峰谷）
        let hrs1 = Array(repeating: 140, count: 6)
            + Array(repeating: 145, count: 6)
            + Array(repeating: 150, count: 6)
            + Array(repeating: 145, count: 6)
            + Array(repeating: 140, count: 6)
        let track1 = hrs1.enumerated().map { idx, hr in
            makePoint(second: Double(idx), distanceMeters: Double(idx * 10), speed: 10.0, heartRate: hr)
        }
        let snap1 = RideAnalyticsSnapshot.build(from: track1)
        let values1 = (snap1.preparedChart(for: .heartRate)?.validMetricSeries ?? []).map(\.value)
        #expect(values1.count == hrs1.count)
        #expect(abs((values1.min() ?? 0) - 140.0) < 1e-6)
        #expect(abs((values1.max() ?? 0) - 150.0) < 1e-6)
        #expect(values1.contains(where: { $0 > 140.5 && $0 < 144.5 }))
        #expect(snap1.robustMaxHeartRate == 150)

        // Case 2: 46.6 km 高密原生骑行（1 Hz、8.5 km/22 km 红灯 GPS 抖动聚簇、5 秒光学持值、瞬时 nil 丢点、196 bpm 峰与 108 bpm 谷）
        var denseTrack: [TrackPoint] = []
        denseTrack.reserveCapacity(6_100)
        var tSec = 0.0
        var distM = 0.0
        for step in 0...5_825 {
            let hrVal: Int?
            if step == 1_500 || step == 3_200 || step == 4_500 {
                hrVal = nil
            } else if step >= 3_000 && step <= 3_004 {
                hrVal = 196
            } else if step >= 1_800 && step <= 1_808 {
                hrVal = 108
            } else {
                let q = step / 5
                hrVal = Int((156.0 + 18.0 * sin(Double(q) * 0.09) + 8.0 * cos(Double(q) * 0.23)).rounded())
            }
            denseTrack.append(makePoint(second: tSec, distanceMeters: distM, speed: 8.0, heartRate: hrVal))

            if step == 1_062 || step == 2_750 {
                // 90s 红灯聚簇（含 2.5m GPS 漂移，心率从 174 降至 118），Option B 必须收口为单值，零竖线毛刺
                for s in 1...90 {
                    tSec += 1.0
                    let jitterD = distM + (Double(s) / 90.0) * 2.5
                    let stopHR = Int((174.0 - (Double(s) / 90.0) * 56.0).rounded())
                    denseTrack.append(makePoint(second: tSec, distanceMeters: jitterD, speed: 0.0, heartRate: stopHR))
                }
                distM += 2.5
            }
            tSec += 1.0
            distM += 8.0
        }

        let denseRawHRsBefore = denseTrack.map(\.heartRate)
        let denseSnap = RideAnalyticsSnapshot.build(from: denseTrack)
        let denseChart = denseSnap.preparedChart(for: .heartRate)
        let denseSeries = denseChart?.validMetricSeries ?? []
        let denseValues = denseSeries.map(\.value)
        let denseSegCount = Set(denseSeries.map(\.segmentID)).count
        let denseDupX = zip(denseSeries, denseSeries.dropFirst()).filter { $1.distanceKm <= $0.distanceKm + 1e-6 }.count
        let denseFlatSteps = zip(denseValues, denseValues.dropFirst()).filter { abs($1 - $0) < 1e-6 }.count

        #expect(denseSegCount == 1)
        #expect(denseSeries.count <= 242 && denseSeries.count >= 200)
        #expect(denseDupX == 0)
        #expect(denseFlatSteps == 0)
        #expect(abs((denseValues.max() ?? 0) - 196.0) < 1e-6)
        #expect(abs((denseValues.min() ?? 0) - 108.0) < 1e-6)
        #expect(denseSnap.robustMaxHeartRate == 196)
        #expect(denseTrack.map(\.heartRate) == denseRawHRsBefore)
        #expect(denseChart?.interpolatedValue(atDistanceKm: 15.6) != nil)

        // Case 3: 26.3 km 稀疏健康导入骑行（每 ~15s 刷新一次心率 + 8.5 km 红灯聚簇 + 瞬时 nil 丢点 + 172 bpm 峰 / 104 bpm 谷）
        var sparseTrack: [TrackPoint] = []
        sparseTrack.reserveCapacity(800)
        var stSec = 0.0
        var sDistM = 0.0
        for step in 0...750 {
            let hrVal: Int?
            if step == 200 || step == 500 {
                hrVal = nil
            } else if step >= 420 && step <= 422 {
                hrVal = 172
            } else if step >= 140 && step <= 142 {
                hrVal = 104
            } else {
                let q = step / 3
                let wave = 140.0 + 16.0 * sin(Double(q) * 0.19) + 7.0 * cos(Double(q) * 0.43) + Double((q % 3) - 1)
                hrVal = Int(wave.rounded())
            }
            sparseTrack.append(makePoint(second: stSec, distanceMeters: sDistM, speed: 7.0, heartRate: hrVal))

            if step == 243 {
                for s in 1...12 {
                    stSec += 5.0
                    sparseTrack.append(
                        makePoint(
                            second: stSec,
                            distanceMeters: sDistM + Double(s) * 0.15,
                            speed: 0.0,
                            heartRate: 166 - s * 4
                        )
                    )
                }
                sDistM += 1.8
            }
            stSec += 5.0
            sDistM += 35.0
        }

        let sparseSnap = RideAnalyticsSnapshot.build(from: sparseTrack)
        let sparseSeries = sparseSnap.preparedChart(for: .heartRate)?.validMetricSeries ?? []
        let sparseValues = sparseSeries.map(\.value)
        let sparseSegCount = Set(sparseSeries.map(\.segmentID)).count
        let sparseDupX = zip(sparseSeries, sparseSeries.dropFirst()).filter { $1.distanceKm <= $0.distanceKm + 1e-6 }.count
        let sparseFlatSteps = zip(sparseValues, sparseValues.dropFirst()).filter { abs($1 - $0) < 1e-6 }.count

        #expect(sparseSegCount == 1)
        #expect(sparseSeries.count <= 242 && sparseSeries.count >= 200)
        #expect(sparseDupX == 0)
        #expect(sparseFlatSteps == 0)
        #expect(abs((sparseValues.max() ?? 0) - 172.0) < 1e-6)
        #expect(abs((sparseValues.min() ?? 0) - 104.0) < 1e-6)
        #expect(sparseSnap.robustMaxHeartRate == 172)
    }

    @Test("路线尾段裁剪标记 didTrimTail 并屏蔽 HealthKit 训练后 3 分钟恢复心率查询（仅裁头段不屏蔽）")
    @MainActor
    func tailCroppedRideSuppressesPostWorkoutHeartRateRecoveryQuery() async throws {
        let pts = (0..<20).map { sec in
            makePoint(second: Double(sec * 5), distanceMeters: Double(sec * 40), speed: 8.0, heartRate: 150)
        }

        let headOnlyCrop = try RideCropProcessor.crop(trackPoints: pts, startIndex: 3, endIndex: pts.count - 1, settings: .default)
        #expect(headOnlyCrop.didTrimTail == false)

        let tailCrop = try RideCropProcessor.crop(trackPoints: pts, startIndex: 0, endIndex: pts.count - 4, settings: .default)
        #expect(tailCrop.didTrimTail == true)

        // 持久化标记按用户严格隔离，并阻断预热阶段的训练后恢复心率 HealthKit 查询
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "TailCropHRGuard")
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = StubUserIdentityStore(userID: "u_tailcrop01")
        let importStateStore = HealthKitImportStateStore(userDefaults: defaults, identityStore: identity)

        let rideA = TestSupport.makeRideRecord(
            startDate: baseDate.addingTimeInterval(-3600),
            duration: 1800,
            updatedAt: baseDate.addingTimeInterval(-600)
        )
        let rideB = TestSupport.makeRideRecord(
            startDate: baseDate.addingTimeInterval(-7200),
            duration: 1800,
            updatedAt: baseDate.addingTimeInterval(-4200)
        )

        #expect(!importStateStore.isTailCropped(rideID: rideA.id))
        importStateStore.markRideTailCropped(rideID: rideA.id)
        #expect(importStateStore.isTailCropped(rideID: rideA.id))
        #expect(!importStateStore.isTailCropped(rideID: rideB.id))

        let queriedEndDates = Mutex<[Date]>([])
        let hrFetcher = StubPostWorkoutHeartRateFetcher { endDate in
            queriedEndDates.withLock { $0.append(endDate) }
            return nil
        }
        let tempDir = try TestSupport.makeTempDirectory(prefix: "TailCropPrefetch")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        mock.setHandler { req, _ in MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404) }

        let analysisService = RideAnalysisService(
            session: mock.session,
            cacheStore: RideAnalysisCacheStore(baseDirectoryURL: tempDir),
            trackStore: StubTrackFileStore(),
            syncService: StubSyncService(),
            identityStore: identity,
            postWorkoutHeartRateFetcher: hrFetcher,
            importStateStore: importStateStore,
            nowProvider: { baseDate }
        )
        var settings = RideSettings.default
        settings.serverBaseURL = "http://127.0.0.1:8765"
        settings.serverAPIKey = "test-key"

        await analysisService.prefetchRecentReports(for: [rideA, rideB], settings: settings)
        let fetchedDates = queriedEndDates.withLock { $0 }
        #expect(fetchedDates == [rideB.endDate])
    }

    @Test("海拔平滑局部坡度抗气压计抖动、安全限幅至 ±25% 及图表预计算坡度插值")
    func smoothedElevationGradeResistsJitterClampsAndFeedsPreparedChart() throws {
        // 1. 平路叠加 ±1.5m 高频气压计交替抖动：平滑局部坡度应稳定在 ±1.0% 以内且无误判爬坡
        let flatJitterPoints: [TrackPoint] = (0...100).map { idx in
            let dist = Double(idx) * 10.0
            let jitter = idx.isMultiple(of: 2) ? 1.5 : -1.5
            return makePoint(second: Double(idx), distanceMeters: dist, altitude: 50.0 + jitter, speed: 10.0)
        }
        let flatGrades = RideElevationGradeAnalyzer.smoothedGrades(for: flatJitterPoints)
        #expect(flatGrades.count == flatJitterPoints.count)
        #expect(flatGrades.allSatisfy { abs($0) < 1.0 })
        #expect(RideElevationGradeAnalyzer.detectClimbs(from: flatJitterPoints).isEmpty)

        // 2. 恒定 5.0% 缓坡：对称平滑零畸变，精确输出 5.0%
        let steadyRampPoints: [TrackPoint] = (0...80).map { idx in
            let dist = Double(idx) * 10.0
            return makePoint(second: Double(idx), distanceMeters: dist, altitude: 100.0 + dist * 0.05, speed: 6.0)
        }
        let rampGrades = RideElevationGradeAnalyzer.smoothedGrades(for: steadyRampPoints)
        #expect(abs(rampGrades[40] - 5.0) < 0.05)

        // 3. 极端阶跃/陡崖（+40m / 40m = 100% 理论坡度）严格钳位至 [-25.0, +25.0]%
        let cliffPoints: [TrackPoint] = (0...30).map { idx in
            let dist = Double(idx) * 20.0
            let alt: Double
            if idx < 10 {
                alt = 100.0
            } else if idx <= 14 {
                alt = 100.0 + Double(idx - 10) * 12.0 // +60% 理论爬升
            } else if idx <= 20 {
                alt = 148.0
            } else if idx <= 24 {
                alt = 148.0 - Double(idx - 20) * 12.0 // -60% 理论下坡
            } else {
                alt = 100.0
            }
            return makePoint(second: Double(idx * 2), distanceMeters: dist, altitude: alt, speed: 8.0)
        }
        let cliffGrades = RideElevationGradeAnalyzer.smoothedGrades(for: cliffPoints)
        #expect(cliffGrades.allSatisfy { $0 >= -25.0 && $0 <= 25.0 })
        #expect((cliffGrades.max() ?? 0) > 20.0)
        #expect((cliffGrades.min() ?? 0) < -20.0)

        // 4. RideAnalyticsSnapshot 预计算海拔模型携带坡度停靠点与 O(log N) 插值坡度
        let snapshot = RideAnalyticsSnapshot.build(from: steadyRampPoints)
        let altChart = try #require(snapshot.preparedChart(for: .altitude))
        #expect(!altChart.gradeColorStops.isEmpty)
        let midGrade = try #require(altChart.interpolatedGradePercent(atDistanceKm: 0.4))
        #expect(abs(midGrade - 5.0) < 0.15)
    }

    @Test("自动爬坡检测：合并 <=150m/<=5m 短平缓或微下坡、过滤噪点小起伏并准确输出多爬坡统计与分级")
    func autoClimbDetectionMergesBriefDipsFiltersNoiseAndComputesMetrics() {
        // 构造合成多段地形（每 10m 一个点）：
        // 0...500m: 平路 (alt=100)
        // 500...700m: 小噪点起伏 (+12m / 200m，不满足标准/短陡门槛，必须滤除)
        // 700...1000m: 回落至 100m
        // 1000...2000m: 爬坡 1 前半 (+60m, 6.0%)
        // 2000...2120m: 短暂微下坡打断 (120m 水平 <= 150m, -3m 下降 <= 5m) -> 必须合并
        // 2120...3120m: 爬坡 1 后半 (+60m, 6.0%，合并总长 ~2120m, 净爬升 ~117m, 均坡 ~5.5%, score ~11660 -> 4级)
        // 3120...3600m: 下坡至 150m (480m 间隔 > 150m 且下降 67m -> 独立分隔)
        // 3600...3900m: 爬坡 2 短陡坡 (+21m / 300m, 7.0%，满足 punchy >=250m & >=15m & >=5.0%, score ~2100 -> nil)
        // 3900...4300m: 平路结束
        var pts: [TrackPoint] = []
        var sec = 0.0
        for step in 0...430 {
            let d = Double(step) * 10.0
            let alt: Double
            switch d {
            case 0..<500:
                alt = 100.0
            case 500..<700:
                alt = 100.0 + (d - 500.0) * 0.06 // +12m
            case 700..<1000:
                alt = 112.0 - (d - 700.0) * (12.0 / 300.0)
            case 1000..<2000:
                alt = 100.0 + (d - 1000.0) * 0.06 // -> 160m
            case 2000..<2120:
                alt = 160.0 - (d - 2000.0) * (3.0 / 120.0) // -> 157m (-3m over 120m)
            case 2120..<3120:
                alt = 157.0 + (d - 2120.0) * 0.06 // -> 217m
            case 3120..<3600:
                alt = 217.0 - (d - 3120.0) * (67.0 / 480.0) // -> 150m
            case 3600..<3900:
                alt = 150.0 + (d - 3600.0) * 0.07 // -> 171m (+21m over 300m, 7.0%)
            default:
                alt = 171.0
            }
            pts.append(makePoint(second: sec, distanceMeters: d, altitude: alt, speed: 6.0))
            sec += 1.5
        }

        let climbs = RideElevationGradeAnalyzer.detectClimbs(from: pts)
        #expect(climbs.count == 2)
        #expect(climbs[0].index == 1 && climbs[1].index == 2)
        #expect(climbs[0].startDistanceKm < climbs[1].startDistanceKm)

        // 爬坡 1：合并微下坡后成为完整单一爬坡，长度约 2.12 km，爬升约 117 m，均坡约 5.5%，最高 100m 坡约 6.0%，评级 4级
        let c1 = climbs[0]
        #expect(c1.lengthMeters >= 2_050 && c1.lengthMeters <= 2_200)
        #expect(c1.elevationGainMeters >= 112 && c1.elevationGainMeters <= 120)
        #expect(c1.averageGradePercent >= 5.2 && c1.averageGradePercent <= 5.8)
        #expect(c1.maxGradePercent >= 5.8 && c1.maxGradePercent <= 6.5)
        #expect(c1.category == .cat4)

        // 爬坡 2：短陡坡 300m / +21m / 7.0%，分数 < 8000 无分级标签
        let c2 = climbs[1]
        #expect(c2.lengthMeters >= 280 && c2.lengthMeters <= 340)
        #expect(c2.elevationGainMeters >= 19 && c2.elevationGainMeters <= 22)
        #expect(c2.averageGradePercent >= 6.0 && c2.averageGradePercent <= 7.3)
        #expect(c2.maxGradePercent >= c2.averageGradePercent)
        #expect(c2.category == nil)

        // 分类阶梯边界校验
        #expect(RideClimbCategory.from(lengthMeters: 1_000, averageGradePercent: 7.9) == nil)
        #expect(RideClimbCategory.from(lengthMeters: 1_000, averageGradePercent: 8.0) == .cat4)
        #expect(RideClimbCategory.from(lengthMeters: 4_000, averageGradePercent: 4.5) == .cat3)
        #expect(RideClimbCategory.from(lengthMeters: 6_000, averageGradePercent: 6.0) == .cat2)
        #expect(RideClimbCategory.from(lengthMeters: 10_000, averageGradePercent: 6.5) == .cat1)
        #expect(RideClimbCategory.from(lengthMeters: 12_000, averageGradePercent: 7.0) == .hc)
    }
}

// MARK: - 轻量 GPX XML 校验器

private struct ParsedGPXPoint {
    var heartRate: String?
    var cadence: String?
    var power: String?
    var hasExtension = false
}

private struct ParsedGPXDoc {
    var metadataName: String?
    var metadataTime: String?
    var trackPoints: [ParsedGPXPoint] = []
}

private nonisolated final class GPXTestXMLParser: NSObject, XMLParserDelegate {
    private var doc = ParsedGPXDoc()
    private var stack: [String] = []
    private var text = ""
    private var current: ParsedGPXPoint?
    private var parseError: Error?

    static func parse(data: Data) throws -> ParsedGPXDoc {
        let delegate = GPXTestXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.parseError == nil, parser.parserError == nil else {
            throw delegate.parseError ?? parser.parserError ?? GPXExportError.emptyTrackPoints
        }
        return delegate.doc
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        stack.append(name); text = ""
        if name == "trkpt" { current = ParsedGPXPoint() }
        else if name == "gpxtpx:TrackPointExtension" { current?.hasExtension = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text.append(string) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        let val = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if stack == ["gpx", "metadata", "name"] { doc.metadataName = val }
        else if stack == ["gpx", "metadata", "time"] { doc.metadataTime = val }
        else if stack.contains("trkpt") {
            switch name {
            case "gpxtpx:hr": current?.heartRate = val
            case "gpxtpx:cad": current?.cadence = val
            case "power": current?.power = val
            case "trkpt": if let pt = current { doc.trackPoints.append(pt); current = nil }
            default: break
            }
        }
        _ = stack.popLast(); text = ""
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { self.parseError = parseError }
}

//
//  HeartRateMetricsProcessorTests.swift
//  VeloProTests
//

import Foundation
import Testing
@testable import VeloPro

@Suite("心率时间加权统计、Z1~Z5 区间累计与 15 秒断流检测")
struct HeartRateMetricsProcessorTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func date(at seconds: TimeInterval) -> Date {
        baseDate.addingTimeInterval(seconds)
    }

    @Test("变采样率下严格按时间间隔加权平均，不被高频密集样本拉偏")
    func computesTimeWeightedAverageAcrossIrregularIntervals() {
        var processor = HeartRateMetricsProcessor(
            settings: RideSettings(maxHeartRate: 200)
        )

        // 前 20 秒处于 110 bpm（稀疏采样：0s、12s、20s），随后 5 秒处于 170 bpm（每秒 1 Hz 密集采样：20s~25s）
        let samples: [(TimeInterval, Int)] = [
            (0, 110),
            (12, 110),
            (20, 170),
            (21, 170),
            (22, 170),
            (23, 170),
            (24, 170),
            (25, 170),
        ]

        for (offset, bpm) in samples {
            processor.process(heartRate: bpm, at: date(at: offset))
        }

        // 时间加权均心率 = (110 * 20 + 170 * 5) / 25 = 3050 / 25 = 122 bpm
        // （若误用简单算术平均则会高达 (110*2 + 170*6) / 8 = 155 bpm）
        #expect(processor.effectiveDuration == 25.0)
        #expect(processor.averageHeartRate == 122)
        #expect(processor.currentHeartRate == 170)
        #expect(processor.maxHeartRate == 170)

        // 结束时刻 t = 30s，补算最后 5 秒 @ 170 bpm -> (110*20 + 170*10) / 30 = 3900 / 30 = 130 bpm
        let finalSnapshot = processor.finalize(at: date(at: 30))
        #expect(finalSnapshot.effectiveDuration == 30.0)
        #expect(finalSnapshot.averageHeartRate == 130)

        // 重复调用 finalize 保持幂等，不重复累加
        let repeatedSnapshot = processor.finalize(at: date(at: 32))
        #expect(repeatedSnapshot.effectiveDuration == 30.0)
        #expect(repeatedSnapshot.averageHeartRate == 130)
    }

    @Test("单样本兜底均值、最大心率单调更新及非法/乱序样本过滤")
    func updatesMaxHeartRateAndRejectsInvalidOrOutOfOrderSamples() {
        var processor = HeartRateMetricsProcessor(
            settings: RideSettings(maxHeartRate: 190)
        )

        // 初始无信号状态
        #expect(processor.currentHeartRate == nil)
        #expect(processor.averageHeartRate == nil)
        #expect(processor.maxHeartRate == nil)
        #expect(processor.signalStatus == .noSignal)
        #expect(!processor.isSignalStale)

        // 非法值（<= 0 或超出合理范围）应被忽略
        processor.process(heartRate: 0, at: date(at: 0))
        processor.process(heartRate: -15, at: date(at: 1))
        processor.process(heartRate: 300, at: date(at: 2))
        #expect(processor.signalStatus == .noSignal)
        #expect(processor.maxHeartRate == nil)

        // 单个有效样本时，均心率与最大心率均为该样本值
        processor.process(heartRate: 135, at: date(at: 5))
        #expect(processor.currentHeartRate == 135)
        #expect(processor.averageHeartRate == 135)
        #expect(processor.maxHeartRate == 135)

        // 乱序或重复时间戳样本应被丢弃，不污染最大心率与当前心率
        processor.process(heartRate: 198, at: date(at: 5))
        processor.process(heartRate: 199, at: date(at: 4))
        #expect(processor.currentHeartRate == 135)
        #expect(processor.maxHeartRate == 135)
        #expect(processor.effectiveDuration == 0)

        // 正常冲刺至 184 bpm 后回落至 148 bpm，最大心率保持 184
        processor.process(heartRate: 184, at: date(at: 10))
        processor.process(heartRate: 148, at: date(at: 15))
        #expect(processor.currentHeartRate == 148)
        #expect(processor.maxHeartRate == 184)
    }

    @Test("基于 RideSettings Karvonen 储备心率法（HRR）精准划分 Z1~Z5 边界并累计各区间耗时")
    func classifiesZoneBoundariesAndAccumulatesDurations() {
        // maxHR = 200, restingHR = 60 -> HRR = 140:
        // Z1: < 60 + 0.60 * 140 = 144
        // Z2: 144..<158 (60%~70% HRR)
        // Z3: 158..<172 (70%~80% HRR)
        // Z4: 172..<186 (80%~90% HRR)
        // Z5: >= 186 (>=90% HRR)
        let settings = RideSettings(maxHeartRate: 200, restingHeartRate: 60)
        var processor = HeartRateMetricsProcessor(settings: settings)

        // 校验精确边界分类
        #expect(processor.heartRateZone(for: 143) == .z1)
        #expect(processor.heartRateZone(for: 144) == .z2)
        #expect(processor.heartRateZone(for: 157) == .z2)
        #expect(processor.heartRateZone(for: 158) == .z3)
        #expect(processor.heartRateZone(for: 171) == .z3)
        #expect(processor.heartRateZone(for: 172) == .z4)
        #expect(processor.heartRateZone(for: 185) == .z4)
        #expect(processor.heartRateZone(for: 186) == .z5)
        #expect(processor.heartRateZone(for: 195) == .z5)

        // 自定义静息心率（restHR = 50 -> HRR = 150 -> Z2 起点 = 50 + 90 = 140）
        let customRestSettings = RideSettings(maxHeartRate: 200, restingHeartRate: 50)
        #expect(customRestSettings.heartRateZone(for: 139) == .z1)
        #expect(customRestSettings.heartRateZone(for: 140) == .z2)

        // 依次覆盖 Z1(10s) -> Z2(10s) -> Z3(12s) -> Z4(8s) -> Z5(6s)
        processor.process(heartRate: 143, at: date(at: 0))   // [0, 10] -> Z1: 10s
        processor.process(heartRate: 144, at: date(at: 10))  // [10, 20] -> Z2: 10s
        processor.process(heartRate: 158, at: date(at: 20))  // [20, 32] -> Z3: 12s
        processor.process(heartRate: 172, at: date(at: 32))  // [32, 40] -> Z4: 8s
        processor.process(heartRate: 186, at: date(at: 40))  // [40, 46] -> Z5: 6s
        let snapshot = processor.finalize(at: date(at: 46))

        #expect(snapshot.zoneSeconds[.z1] == 10.0)
        #expect(snapshot.zoneSeconds[.z2] == 10.0)
        #expect(snapshot.zoneSeconds[.z3] == 12.0)
        #expect(snapshot.zoneSeconds[.z4] == 8.0)
        #expect(snapshot.zoneSeconds[.z5] == 6.0)
        #expect(snapshot.effectiveDuration == 46.0)

        // 验证持久化字符串字典与枚举字典完全一致
        let raw = snapshot.rawZoneSeconds
        #expect(raw["Z1"] == 10.0)
        #expect(raw["Z2"] == 10.0)
        #expect(raw["Z3"] == 12.0)
        #expect(raw["Z4"] == 8.0)
        #expect(raw["Z5"] == 6.0)
    }

    @Test("旧版 RideSettings JSON 缺少 restingHeartRate 时向后兼容回退为 60 bpm")
    func decodesLegacyRideSettingsWithoutRestingHeartRate() throws {
        let legacyJSON = """
        {
          "riderWeightKg": 72.0,
          "hasCustomRiderWeight": true,
          "bikeWeightKg": 8.5,
          "bikeType": "road",
          "maxHeartRate": 188
        }
        """
        let decoded = try JSONDecoder().decode(RideSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.maxHeartRate == 188)
        #expect(decoded.restingHeartRate == 60)
    }

    @Test("超过 15 秒未收到新心率样本时标记断流并隐藏旧读数，恢复采样后自动清除且不计入断流空窗")
    func detects15SecondSignalDropoutAndRecoversCleanly() {
        var processor = HeartRateMetricsProcessor(
            settings: RideSettings(maxHeartRate: 200),
            signalTimeoutSeconds: 15.0
        )

        processor.process(heartRate: 150, at: date(at: 0))
        processor.process(heartRate: 150, at: date(at: 10))
        #expect(processor.effectiveDuration == 10.0)
        #expect(processor.zoneSeconds[.z2] == 10.0)
        #expect(!processor.isSignalStale)
        #expect(processor.currentHeartRate == 150)

        // 恰好 15.0 秒（未超过 15 秒）仍视为有效活跃信号
        let atBoundary = processor.evaluateStaleness(at: date(at: 25.0))
        #expect(!atBoundary.isSignalStale)
        #expect(atBoundary.signalStatus == .active)
        #expect(atBoundary.currentHeartRate == 150)

        // 超过 15 秒（15.1 秒）触发断流标记，currentHeartRate 变为 nil 避免卡死旧值
        let staleSnapshot = processor.evaluateStaleness(at: date(at: 25.1))
        #expect(staleSnapshot.isSignalStale)
        #expect(staleSnapshot.signalStatus == .stale)
        #expect(staleSnapshot.currentHeartRate == nil)
        #expect(staleSnapshot.lastReceivedHeartRate == 150)
        #expect(staleSnapshot.averageHeartRate == 150)
        #expect(staleSnapshot.maxHeartRate == 150)

        // 仅包含活跃千卡（heartRate == nil）的 HealthKit 样本不能解除断流状态
        let caloriesOnlySample = WorkoutMetricsSample(
            timestamp: date(at: 40.0),
            heartRate: nil,
            activeCalories: 120.5
        )
        let afterCaloriesOnly = processor.process(caloriesOnlySample)
        #expect(afterCaloriesOnly.isSignalStale)
        #expect(afterCaloriesOnly.currentHeartRate == nil)

        // 重新佩戴耳机恢复采样（t = 70s，间隔 60s > 15s）：自动清除断流标记，且 60s 断流期不计入时长
        let recovered = processor.process(
            WorkoutMetricsSample(timestamp: date(at: 70.0), heartRate: 170, activeCalories: 145.0)
        )
        #expect(!recovered.isSignalStale)
        #expect(recovered.signalStatus == .active)
        #expect(recovered.currentHeartRate == 170)
        #expect(recovered.maxHeartRate == 170)
        #expect(recovered.effectiveDuration == 10.0)
        #expect(recovered.zoneSeconds[.z2] == 10.0)

        // 恢复后继续正常采样 10 秒 -> 有效总时长为 20s（10s @ 150 + 10s @ 170 -> 均心率 160）
        let resumedStats = processor.process(heartRate: 170, at: date(at: 80.0))
        #expect(resumedStats.effectiveDuration == 20.0)
        #expect(resumedStats.averageHeartRate == 160)
        #expect(resumedStats.zoneSeconds[.z2] == 10.0)
        #expect(resumedStats.zoneSeconds[.z3] == 10.0)
    }

    @Test("未显式轮询超时检测时，长间隔后的新样本同样自动剔除超长空窗期")
    func excludesDropoutGapEvenWithoutExplicitStalenessPolling() {
        var processor = HeartRateMetricsProcessor(
            settings: RideSettings(maxHeartRate: 200),
            signalTimeoutSeconds: 15.0
        )

        processor.process(heartRate: 130, at: date(at: 0))
        processor.process(heartRate: 130, at: date(at: 5))   // 5s @ 130 (Z1)
        // 中间 90 秒无样本，直接到达新样本
        processor.process(heartRate: 170, at: date(at: 95))  // 90s 断流不计入
        processor.process(heartRate: 170, at: date(at: 100)) // 5s @ 170 (Z3)

        #expect(processor.effectiveDuration == 10.0)
        #expect(processor.averageHeartRate == 150)
        #expect(processor.zoneSeconds[.z1] == 5.0)
        #expect(processor.zoneSeconds[.z3] == 5.0)
    }

    @Test("暂停期间不累计区间耗时与加权均值，但仍正常显示实时心率并支持恢复")
    func excludesPausedPeriodFromWeightedAverageAndZones() {
        var processor = HeartRateMetricsProcessor(
            settings: RideSettings(maxHeartRate: 200),
            signalTimeoutSeconds: 15.0
        )

        processor.process(heartRate: 160, at: date(at: 0))
        processor.process(heartRate: 160, at: date(at: 10)) // 10s @ 160 (Z3)

        // t = 12s 暂停，结算 10~12s 共 2s @ 160 -> Z3 共 12s
        processor.pause(at: date(at: 12))
        #expect(processor.effectiveDuration == 12.0)
        #expect(processor.zoneSeconds[.z3] == 12.0)

        // 暂停期间心率回落至 100 bpm（Z1），仅更新当前展示心率，不计入骑行区间与均心率
        processor.process(heartRate: 100, at: date(at: 20))
        processor.process(heartRate: 95, at: date(at: 30))
        #expect(processor.currentHeartRate == 95)
        #expect(processor.effectiveDuration == 12.0)
        #expect(processor.zoneSeconds[.z1] == 0)
        #expect(processor.averageHeartRate == 160)

        // t = 40s 恢复骑行并重新采样 8s @ 140 (Z1)
        processor.resume(at: date(at: 40))
        processor.process(heartRate: 140, at: date(at: 42))
        processor.process(heartRate: 140, at: date(at: 50))
        #expect(processor.effectiveDuration == 20.0)
        #expect(processor.zoneSeconds[.z3] == 12.0)
        #expect(processor.zoneSeconds[.z1] == 8.0)
        // (160*12 + 140*8) / 20 = 3040 / 20 = 152 bpm
        #expect(processor.averageHeartRate == 152)
    }

    @Test("稀疏心率样本（30 秒间隔）在配置 maxAccumulationIntervalSeconds 后正确累计至 Z1~Z5 区间")
    func accumulatesSparseHeartRateSamplesIntoZones() {
        let settings = RideSettings(maxHeartRate: 200, restingHeartRate: 60)
        var processor = HeartRateMetricsProcessor(
            settings: settings,
            signalTimeoutSeconds: 15.0,
            maxAccumulationIntervalSeconds: 120.0
        )

        processor.process(heartRate: 135, at: date(at: 0))   // [0, 30] -> Z1: 30s
        processor.process(heartRate: 150, at: date(at: 30))  // [30, 60] -> Z2: 30s
        processor.process(heartRate: 165, at: date(at: 60))  // [60, 90] -> Z3: 30s
        let snapshot = processor.finalize(at: date(at: 90))

        #expect(snapshot.zoneSeconds[.z1] == 30.0)
        #expect(snapshot.zoneSeconds[.z2] == 30.0)
        #expect(snapshot.zoneSeconds[.z3] == 30.0)
        #expect(snapshot.effectiveDuration == 90.0)
    }

    @Test("动态同步 RideSettings 同时更新最大心率与静息心率，且 HealthKit 静息心率清洗过滤偏高离群值")
    func updatesBothHeartRateBoundsAndSanitizesRestingHeartRateOutliers() {
        var processor = HeartRateMetricsProcessor(
            settings: RideSettings(maxHeartRate: 195, restingHeartRate: 88)
        )
        // 偏高静息心率 88 时，148 bpm 会被错误归入 Z1（88 + 0.6*107 = 152.2）
        #expect(processor.heartRateZone(for: 148) == .z1)

        // 动态同步真实静息心率 60 / 最大心率 190 后，148 bpm 应立即归入 Z2（138..<151）
        processor.updateSettings(RideSettings(maxHeartRate: 190, restingHeartRate: 60))
        #expect(processor.heartRateZone(for: 148) == .z2)
        #expect(processor.heartRateZone(for: 151) == .z3)

        // HealthKit 多日静息心率清洗：剔除 >90 bpm 白天偏高读数与 <35 bpm 非法值并取中位数
        let sanitized = HealthKitBodyProfile.sanitizedRestingHeartRate(
            from: [98.0, 62.0, 58.0, 112.0, 60.0, 28.0]
        )
        #expect(sanitized == 60)

        let allOutliers = HealthKitBodyProfile.sanitizedRestingHeartRate(from: [96.0, 105.0, 115.0])
        #expect(allOutliers == nil)
    }

    @Test("HeartRateZone 基于 RideSettings Karvonen HRR 实时格式化苹果健身精确边界文案")
    func formatsAppleFitnessHeartRateZoneBoundaries() {
        // maxHR = 195, restingHR = 72 -> HRR = 123:
        // 60%: 145.8 -> 146, 70%: 158.1 -> 158, 80%: 170.4 -> 170, 90%: 182.7 -> 183
        let appleRefSettings = RideSettings(maxHeartRate: 195, restingHeartRate: 72)
        #expect(HeartRateZone.z1.appleFitnessTitle == "区间 1")
        #expect(HeartRateZone.z5.appleFitnessTitle == "区间 5")
        #expect(HeartRateZone.z1.bpmRangeText(for: appleRefSettings) == "<145 次/分")
        #expect(HeartRateZone.z2.bpmRangeText(for: appleRefSettings) == "146–157 次/分")
        #expect(HeartRateZone.z3.bpmRangeText(for: appleRefSettings) == "158–169 次/分")
        #expect(HeartRateZone.z4.bpmRangeText(for: appleRefSettings) == "170–182 次/分")
        #expect(HeartRateZone.z5.bpmRangeText(for: appleRefSettings) == "183+ 次/分")

        // 默认配置 maxHR = 190, restingHR = 60 -> HRR = 130:
        // 60%: 138, 70%: 151, 80%: 164, 90%: 177
        let defaultSettings = RideSettings(maxHeartRate: 190, restingHeartRate: 60)
        #expect(HeartRateZone.z1.bpmRangeText(for: defaultSettings) == "<137 次/分")
        #expect(HeartRateZone.z2.bpmRangeText(for: defaultSettings) == "138–150 次/分")
        #expect(HeartRateZone.z3.bpmRangeText(for: defaultSettings) == "151–163 次/分")
        #expect(HeartRateZone.z4.bpmRangeText(for: defaultSettings) == "164–176 次/分")
        #expect(HeartRateZone.z5.bpmRangeText(for: defaultSettings) == "177+ 次/分")
    }

    @Test("光学心率孤立单点极端跳变（130 -> 195 -> 130）在实时与导入链路均被滤除，均心率/最大心率与 Z1~Z5 完全自洽")
    func rejectsIsolatedOpticalHeartRateSpikeInLiveAndImportedPipelines() {
        let settings = RideSettings(maxHeartRate: 190, restingHeartRate: 60)

        // 1. 实时流：前后 130 bpm，中间单点突然飙到 195 bpm
        var liveProcessor = HeartRateMetricsProcessor(settings: settings)
        let liveSamples: [(TimeInterval, Int)] = [
            (0, 130),
            (5, 130),
            (10, 195), // 孤立光学毛刺（+65 / -65 bpm）
            (15, 130),
            (20, 130),
            (25, 132),
        ]
        for (offset, bpm) in liveSamples {
            liveProcessor.process(heartRate: bpm, at: date(at: offset))
        }
        let liveSnapshot = liveProcessor.finalize(at: date(at: 30))

        #expect(liveSnapshot.maxHeartRate == 132)
        #expect((liveSnapshot.averageHeartRate ?? 0) <= (liveSnapshot.maxHeartRate ?? 0))
        #expect((liveSnapshot.averageHeartRate ?? 0) >= 130 && (liveSnapshot.averageHeartRate ?? 0) <= 132)
        #expect((liveSnapshot.zoneSeconds[.z5] ?? 0) == 0)
        #expect((liveSnapshot.zoneSeconds[.z4] ?? 0) == 0)
        #expect((liveSnapshot.zoneSeconds[.z1] ?? 0) >= 25.0)

        // 2. 外部导入链路：同样拦截孤立 195 bpm 毛刺并保持 Z5 == 0
        let importSamples: [(timestamp: Date, bpm: Double)] = liveSamples.map { (date(at: $0.0), Double($0.1)) }
        let importedSnapshot = HeartRateMetricsProcessor.computeImportedMetrics(
            samples: importSamples,
            activeIntervals: [DateInterval(start: date(at: 0), end: date(at: 30))],
            workoutStart: date(at: 0),
            workoutEnd: date(at: 30),
            settings: settings
        )
        #expect(importedSnapshot.maxHeartRate == 132)
        #expect((importedSnapshot.averageHeartRate ?? 0) <= (importedSnapshot.maxHeartRate ?? 0))
        #expect((importedSnapshot.zoneSeconds[.z5] ?? 0) == 0)
        #expect((importedSnapshot.zoneSeconds[.z1] ?? 0) >= 25.0)
    }

    @Test("HeartRateBaselineCalibrator 连续 5 秒实测突破自动上调最大心率，且彻底屏蔽 1~2 秒光学单点尖峰")
    func calibratorRaisesMaxHeartRateOnSustainedPeakAndIgnoresTransientSpikes() {
        let baseSettings = RideSettings(maxHeartRate: 190, restingHeartRate: 62)

        // 1. 仅 1~2 秒孤立尖峰飙到 205 bpm，不应触发最大心率上调
        let spikeSamples: [(timestamp: Date, bpm: Int)] = [
            (date(at: 0), 172),
            (date(at: 1), 174),
            (date(at: 2), 205),
            (date(at: 3), 204),
            (date(at: 4), 173),
            (date(at: 5), 172),
            (date(at: 6), 171),
        ]
        let spikeResult = HeartRateBaselineCalibrator.calibrate(settings: baseSettings, samples: spikeSamples)
        #expect(spikeResult.settings.maxHeartRate == 190)

        // 2. 连续 6 秒（跨度 >= 5s）实测稳定在 196~199 bpm，应自动上调 maxHeartRate 至 196
        let sustainedSamples: [(timestamp: Date, bpm: Int)] = [
            (date(at: 0), 196),
            (date(at: 1), 197),
            (date(at: 2), 198),
            (date(at: 3), 199),
            (date(at: 4), 197),
            (date(at: 5), 196),
        ]
        let sustainedResult = HeartRateBaselineCalibrator.calibrate(settings: baseSettings, samples: sustainedSamples)
        #expect(sustainedResult.observedSustainedPeak == 196)
        #expect(sustainedResult.settings.maxHeartRate == 196)
        #expect(sustainedResult.didChangeHeartRateBounds == true)

        // 3. 手动锁定时不自动上调最大心率
        var lockedSettings = baseSettings
        lockedSettings.isMaxHeartRateLockedManually = true
        let lockedResult = HeartRateBaselineCalibrator.calibrate(settings: lockedSettings, samples: sustainedSamples)
        #expect(lockedResult.settings.maxHeartRate == 190)
    }

    @Test("HeartRateBaselineCalibrator 依据骑行稳态最低心率反证压低静息心率，并清洗 103 bpm 脏缓存")
    func calibratorEnforcesLowestActiveCrossCheckAndSanitizesLegacyDirtyRestingHR() throws {
        // 1. 旧版 JSON 缓存若被污染为 restingHeartRate = 103，解码即无感清洗回 65 bpm
        let dirtyJSON = """
        {
          "riderWeightKg": 72.0,
          "bikeWeightKg": 9.0,
          "bikeType": "road",
          "maxHeartRate": 195,
          "restingHeartRate": 103
        }
        """
        let decoded = try JSONDecoder().decode(RideSettings.self, from: Data(dirtyJSON.utf8))
        #expect(decoded.restingHeartRate == 65)
        #expect(decoded.maxHeartRate == 195)
        #expect(decoded.isMaxHeartRateLockedManually == false)
        #expect(decoded.isRestingHeartRateLockedManually == false)

        // 2. 骑行移动中出现持续 >= 5s 的稳态最低心率 92 bpm，静息心率必须 <= min(85, 92 - 15) = 77 bpm
        let highRestSettings = RideSettings(maxHeartRate: 195, restingHeartRate: 83)
        let activeSamples: [(timestamp: Date, bpm: Int)] = [
            (date(at: 0), 92),
            (date(at: 1), 92),
            (date(at: 2), 92),
            (date(at: 3), 92),
            (date(at: 4), 92),
            (date(at: 5), 92),
        ]
        let calibrated = HeartRateBaselineCalibrator.calibrate(settings: highRestSettings, samples: activeSamples)
        #expect(calibrated.observedSustainedLowestActive == 92)
        #expect(calibrated.settings.observedLowestActiveHeartRate == 92)
        #expect(calibrated.settings.restingHeartRate == 77)
        #expect(calibrated.didChangeHeartRateBounds == true)

        // 3. HealthKitBodyProfile.sanitizedRestingHeartRate 收紧至 38...85，多样本取下半四分位过滤白天偏高读数
        let quartileRest = HealthKitBodyProfile.sanitizedRestingHeartRate(
            from: [54.0, 56.0, 62.0, 78.0, 84.0, 92.0, 103.0]
        )
        #expect(quartileRest == 56)
    }
}

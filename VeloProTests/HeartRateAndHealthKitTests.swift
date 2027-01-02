//
//  HeartRateAndHealthKitTests.swift
//  VeloProTests
//
//  心率算法与 Apple 健康双向互通测试套件：
//  - Karvonen HRR 单数据源边界、时间加权均心率、15s 断流、光学毛刺过滤与自适应/历史回溯校准
//  - HealthKit 路线分批写入、双通道去重、僵尸会话重试自愈、15s 看门狗、0 心率补捞与 3 分钟恢复心率
//  - Apple 健康外部骑行 v3 导入防爆表、停顿剔除、稀疏心率线性插值、三重防重与墓碑防复活
//

import CoreLocation
import Foundation
import HealthKit
import SwiftData
import Synchronization
import Testing
@testable import VeloPro

@Suite("心率引擎与 Apple 健康双向互通")
struct HeartRateAndHealthKitTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private var shanghaiCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private func date(at seconds: TimeInterval) -> Date {
        baseDate.addingTimeInterval(seconds)
    }

    private func makeMorningStartDate() -> Date {
        shanghaiCalendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 9, minute: 30, second: 0))!
    }

    // MARK: - Karvonen HRR、时间加权统计与 15 秒断流

    @Test("变采样率时间加权均心率、单样本兜底、非法/乱序过滤与 Karvonen HRR 单数据源边界")
    func timeWeightedHeartRateAndKarvonenHRRBoundaries() {
        // 1. 变采样率时间加权与 finalize 幂等
        var processor = HeartRateMetricsProcessor(settings: RideSettings(maxHeartRate: 200))
        for (offset, bpm) in [(0.0, 110), (12.0, 110), (20.0, 170), (21.0, 170), (22.0, 170), (23.0, 170), (24.0, 170), (25.0, 170)] {
            processor.process(heartRate: bpm, at: date(at: offset))
        }
        #expect(processor.effectiveDuration == 25.0 && processor.averageHeartRate == 122 && processor.maxHeartRate == 170)
        let finalSnap = processor.finalize(at: date(at: 30))
        #expect(finalSnap.effectiveDuration == 30.0 && finalSnap.averageHeartRate == 130)
        #expect(processor.finalize(at: date(at: 32)).averageHeartRate == 130)

        // 2. 非法/乱序过滤与最大心率单调更新
        var filterProc = HeartRateMetricsProcessor(settings: RideSettings(maxHeartRate: 190))
        for (offset, bad) in [(0.0, 0), (1.0, -15), (2.0, 300)] {
            filterProc.process(heartRate: bad, at: date(at: offset))
        }
        #expect(filterProc.signalStatus == .noSignal && filterProc.maxHeartRate == nil)
        filterProc.process(heartRate: 135, at: date(at: 5))
        filterProc.process(heartRate: 198, at: date(at: 5))
        filterProc.process(heartRate: 199, at: date(at: 4))
        #expect(filterProc.currentHeartRate == 135 && filterProc.maxHeartRate == 135)
        filterProc.process(heartRate: 184, at: date(at: 10))
        filterProc.process(heartRate: 148, at: date(at: 15))
        #expect(filterProc.currentHeartRate == 148 && filterProc.maxHeartRate == 184)

        // 3. Karvonen HRR 单数据源边界校验与区间耗时累计
        let refSettings = RideSettings(maxHeartRate: 195, restingHeartRate: 72)
        let bounds = refSettings.heartRateZoneBoundaries()
        #expect(bounds.z2Lower == 146 && bounds.z3Lower == 158 && bounds.z4Lower == 170 && bounds.z5Lower == 183)

        let settings = RideSettings(maxHeartRate: 200, restingHeartRate: 60)
        var zoneProc = HeartRateMetricsProcessor(settings: settings)
        #expect(zoneProc.heartRateZone(for: 143) == .z1)
        #expect(zoneProc.heartRateZone(for: 144) == .z2)
        #expect(zoneProc.heartRateZone(for: 158) == .z3)
        #expect(zoneProc.heartRateZone(for: 172) == .z4)
        #expect(zoneProc.heartRateZone(for: 186) == .z5)

        zoneProc.process(heartRate: 143, at: date(at: 0))
        zoneProc.process(heartRate: 144, at: date(at: 10))
        zoneProc.process(heartRate: 158, at: date(at: 20))
        zoneProc.process(heartRate: 172, at: date(at: 32))
        zoneProc.process(heartRate: 186, at: date(at: 40))
        let zSnap = zoneProc.finalize(at: date(at: 46))
        #expect(zSnap.zoneSeconds[.z1] == 10 && zSnap.zoneSeconds[.z2] == 10 && zSnap.zoneSeconds[.z3] == 12 && zSnap.zoneSeconds[.z4] == 8 && zSnap.zoneSeconds[.z5] == 6)

        // 4. maxAccumulationIntervalSeconds 仅在 signalTimeoutSeconds 内封顶，绝不越过断流阈值放行长空窗
        var cappedProc = HeartRateMetricsProcessor(settings: settings, signalTimeoutSeconds: 45, maxAccumulationIntervalSeconds: 20)
        cappedProc.process(heartRate: 135, at: date(at: 0))
        cappedProc.process(heartRate: 150, at: date(at: 30))
        cappedProc.process(heartRate: 165, at: date(at: 60))
        let cappedSnap = cappedProc.finalize(at: date(at: 90))
        #expect(cappedSnap.zoneSeconds[.z1] == 20 && cappedSnap.zoneSeconds[.z2] == 20 && cappedSnap.zoneSeconds[.z3] == 20)
    }

    @Test("HeartRateMetricsProcessor pause-gap > signalTimeoutSeconds accumulates 0s and HealthKit import stops 60s loops")
    @MainActor
    func heartRatePauseGapZeroAccumulationAndHealthKitImportLoopProtection() async throws {
        // 1. P0-4: pause gap > signalTimeoutSeconds accumulates 0s (never 120s) in commitActiveSample & finalize
        let hrSettings = RideSettings(maxHeartRate: 200, restingHeartRate: 60)
        var proc = HeartRateMetricsProcessor(
            settings: hrSettings,
            signalTimeoutSeconds: PhysiologyBounds.offlineHeartRateSignalTimeoutSeconds,
            maxAccumulationIntervalSeconds: PhysiologyBounds.offlineHeartRateMaxAccumulationGapSeconds
        )
        proc.process(heartRate: 160, at: date(at: 0))
        proc.process(heartRate: 160, at: date(at: 10))
        // 600s pause gap (> 45s signalTimeoutSeconds) MUST accumulate 0s (not 120s)
        proc.process(heartRate: 145, at: date(at: 610))
        proc.process(heartRate: 145, at: date(at: 620))
        // 300s tail gap before finalize MUST also accumulate 0s (not 120s)
        let snap = proc.finalize(at: date(at: 920))
        #expect(snap.effectiveDuration == 20.0)
        #expect(snap.zoneSeconds[.z3] == 10.0)
        #expect(snap.zoneSeconds[.z2] == 10.0)
        #expect(snap.averageHeartRate == 153)

        // Verify consistency across HeartRateZoneAnalyzer.resolveZoneSeconds and RideCropProcessor.crop
        let trackWithPause = [
            TestSupport.makeTrackPoint(timestamp: date(at: 0), speed: 8.0, heartRate: 160, distanceFromStart: 0),
            TestSupport.makeTrackPoint(timestamp: date(at: 10), speed: 8.0, heartRate: 160, distanceFromStart: 80),
            TestSupport.makeTrackPoint(timestamp: date(at: 610), speed: 8.0, heartRate: 145, distanceFromStart: 80),
            TestSupport.makeTrackPoint(timestamp: date(at: 620), speed: 8.0, heartRate: 145, distanceFromStart: 160),
        ]
        let resolvedZones = HeartRateZoneAnalyzer.resolveZoneSeconds(
            persisted: [:],
            trackPoints: trackWithPause,
            settings: hrSettings
        )
        #expect(HeartRateZoneAnalyzer.totalDuration(of: resolvedZones) == 20.0)

        let cropped = try RideCropProcessor.crop(
            trackPoints: trackWithPause,
            startIndex: 0,
            endIndex: trackWithPause.count - 1,
            settings: hrSettings
        )
        #expect(HeartRateZoneAnalyzer.totalDuration(of: cropped.heartRateZoneSeconds) == 20.0)
        #expect(cropped.averageHeartRate == 153)

        // 2. P0-7: summary-HR-only workout (0 valid HR samples), anomalous unfixable workout, and cropped workout never loop or overwrite
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "HKLoopProtect")
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = StubUserIdentityStore(userID: "u_hkloop0001")
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)
        let importStateStore = HealthKitImportStateStore(userDefaults: defaults, identityStore: identity)
        let trackStore = StubTrackFileStore()
        let context = try TestSupport.makeInMemoryModelContext()

        let now = date(at: 10_000)
        let summaryHRWorkoutID = UUID()
        let croppedWorkoutID = UUID()
        let anomalousWorkoutID = UUID()

        let summaryHRBundle = HealthKitExternalWorkoutBundle(
            snapshot: HealthKitExternalWorkoutSnapshot(
                workoutUUID: summaryHRWorkoutID,
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: now.addingTimeInterval(-3600),
                endDate: now.addingTimeInterval(-1800),
                duration: 1800,
                totalDistanceMeters: 12_000,
                activeCaloriesKcal: 260,
                averageHeartRate: 142,
                maxHeartRate: 165
            ),
            loadLocations: { [] },
            loadHeartRateSamples: { [] }
        )
        let croppedBundle = HealthKitExternalWorkoutBundle(
            snapshot: HealthKitExternalWorkoutSnapshot(
                workoutUUID: croppedWorkoutID,
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: now.addingTimeInterval(-7200),
                endDate: now.addingTimeInterval(-5400),
                duration: 1800,
                totalDistanceMeters: 15_000,
                activeCaloriesKcal: 310
            ),
            loadLocations: { [] },
            loadHeartRateSamples: { [] }
        )
        // Unrealistic high summary speed (> 60 km/h) that keeps needsRepair == true after v3 conversion
        let anomalousBundle = HealthKitExternalWorkoutBundle(
            snapshot: HealthKitExternalWorkoutSnapshot(
                workoutUUID: anomalousWorkoutID,
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: now.addingTimeInterval(-10_800),
                endDate: now.addingTimeInterval(-10_700),
                duration: 100,
                totalDistanceMeters: 2_500,
                activeCaloriesKcal: 80
            ),
            loadLocations: { [] },
            loadHeartRateSamples: { [] }
        )

        var importSettings = RideSettings.default
        importSettings.enableAutoSync = false
        let importService = HealthKitRideImportService(
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            importStateStore: importStateStore,
            cooldownInterval: 0,
            nowProvider: { now },
            healthDataAvailabilityCheck: { true },
            workoutFetcher: { [summaryHRBundle, croppedBundle, anomalousBundle] }
        )

        let firstPass = await importService.importNewRidesIfAuthorized(
            modelContext: context,
            settings: importSettings,
            ignoreCooldown: true,
            triggerBackgroundSync: false
        )
        #expect(firstPass == 3)

        // Manually crop the second ride and mark it protected
        let records = try context.fetch(FetchDescriptor<RideRecord>())
        let croppedRecord = try #require(records.first { $0.healthKitWorkoutUUID == croppedWorkoutID })
        croppedRecord.totalDistance = 9_500
        croppedRecord.importAlgorithmVersion = nil
        try context.save()
        importStateStore.markRideManuallyCropped(rideID: croppedRecord.id, healthKitWorkoutUUID: croppedWorkoutID)

        // Second pass (simulating 60s timer): MUST import/repair 0 rides and MUST NOT overwrite cropped ride
        let secondPass = await importService.importNewRidesIfAuthorized(
            modelContext: context,
            settings: importSettings,
            ignoreCooldown: true,
            triggerBackgroundSync: false
        )
        #expect(secondPass == 0)
        #expect(croppedRecord.totalDistance == 9_500)
    }

    @Test("15 秒断流检测隐藏旧值且剔除断流/暂停空窗，实时与导入双链路同步滤除孤立光学毛刺")
    func dropoutDetectionPauseExclusionAndOpticalSpikeRejection() {
        // 1. 15 秒断流与恢复不计入断流空窗
        var processor = HeartRateMetricsProcessor(settings: RideSettings(maxHeartRate: 200), signalTimeoutSeconds: 15.0)
        processor.process(heartRate: 150, at: date(at: 0))
        processor.process(heartRate: 150, at: date(at: 10))
        #expect(!processor.evaluateStaleness(at: date(at: 25.0)).isSignalStale)

        let stale = processor.evaluateStaleness(at: date(at: 25.1))
        #expect(stale.isSignalStale && stale.signalStatus == .stale && stale.currentHeartRate == nil)
        let afterCalOnly = processor.process(WorkoutMetricsSample(timestamp: date(at: 40), heartRate: nil, activeCalories: 120.5))
        #expect(afterCalOnly.isSignalStale && afterCalOnly.currentHeartRate == nil)

        let recovered = processor.process(WorkoutMetricsSample(timestamp: date(at: 70), heartRate: 170, activeCalories: 145))
        #expect(!recovered.isSignalStale && recovered.currentHeartRate == 170 && recovered.effectiveDuration == 10.0)
        let afterResume = processor.process(heartRate: 170, at: date(at: 80))
        #expect(afterResume.effectiveDuration == 20.0 && afterResume.averageHeartRate == 160)

        // 2. 未显式轮询超时检测时同样剔除长空窗 & 暂停期间不累计区间耗时
        var pauseProc = HeartRateMetricsProcessor(settings: RideSettings(maxHeartRate: 200), signalTimeoutSeconds: 15.0)
        pauseProc.process(heartRate: 160, at: date(at: 0))
        pauseProc.process(heartRate: 160, at: date(at: 10))
        pauseProc.pause(at: date(at: 12))
        pauseProc.process(heartRate: 95, at: date(at: 30))
        #expect(pauseProc.currentHeartRate == 95 && pauseProc.effectiveDuration == 12.0 && pauseProc.zoneSeconds[.z1] == 0)
        pauseProc.resume(at: date(at: 40))
        pauseProc.process(heartRate: 140, at: date(at: 42))
        pauseProc.process(heartRate: 140, at: date(at: 50))
        #expect(pauseProc.effectiveDuration == 20.0 && pauseProc.averageHeartRate == 152)

        // 3. 孤立光学毛刺 (130 -> 195 -> 130) 在实时与导入双链路均被清除
        let hrSettings = RideSettings(maxHeartRate: 190, restingHeartRate: 60)
        let samples: [(TimeInterval, Int)] = [(0, 130), (5, 130), (10, 195), (15, 130), (20, 130), (25, 132)]
        var liveSpikeProc = HeartRateMetricsProcessor(settings: hrSettings)
        for (offset, bpm) in samples { liveSpikeProc.process(heartRate: bpm, at: date(at: offset)) }
        let liveSnap = liveSpikeProc.finalize(at: date(at: 30))
        #expect(liveSnap.maxHeartRate == 132 && (liveSnap.zoneSeconds[.z5] ?? 0) == 0)

        let importedSnap = HeartRateMetricsProcessor.computeImportedMetrics(
            samples: samples.map { (date(at: $0.0), Double($0.1)) },
            activeIntervals: [DateInterval(start: date(at: 0), end: date(at: 30))],
            workoutStart: date(at: 0),
            workoutEnd: date(at: 30),
            settings: hrSettings
        )
        #expect(importedSnap.maxHeartRate == 132 && (importedSnap.zoneSeconds[.z5] ?? 0) == 0)
    }

    @Test("自适应心率基线校准：Tanaka 推算、持续 5s 突破上调、最低心率反证、手动锁定与历史回溯推送")
    @MainActor
    func adaptiveBaselineCalibrationManualLockAndHistoricalSync() async throws {
        // 1. Tanaka 推算与 HealthKit 静息心率下四分位清洗
        let referenceDate = shanghaiCalendar.date(from: DateComponents(year: 2026, month: 11, day: 22))!
        let age = HealthKitBodyProfile.age(from: DateComponents(year: 1996, month: 5, day: 10), referenceDate: referenceDate, calendar: shanghaiCalendar)
        #expect(age == 30)
        #expect(HealthKitBodyProfile(bodyMassKg: 66.5, ageYears: age, restingHeartRate: 52).estimatedMaxHeartRate == 187)
        #expect(HealthKitBodyProfile(bodyMassKg: 65.0, ageYears: 105).estimatedMaxHeartRate == 135)
        #expect(HealthKitBodyProfile(bodyMassKg: 65.0, ageYears: 110).estimatedMaxHeartRate == 131)
        #expect(HealthKitBodyProfile(bodyMassKg: 65.0, ageYears: 111).estimatedMaxHeartRate == nil)
        #expect(HeartRateBaselineCalibrator.minValidActiveHeartRate == PhysiologyBounds.minValidActiveHeartRate && PhysiologyBounds.minValidActiveHeartRate == 40)
        #expect(PhysiologyBounds.healthKitHeartRateBackfillEdgePaddingSeconds == 30.0 && PhysiologyBounds.offlineHeartRateSignalTimeoutSeconds == 45.0)
        #expect(HealthKitBodyProfile.sanitizedRestingHeartRate(from: [54, 56, 62, 78, 84, 92, 103]) == 56)
        #expect(HealthKitBodyProfile.sanitizedRestingHeartRate(from: [96, 105, 115]) == nil)

        // 2. 屏蔽 1~2 秒光学尖峰，连续 5s 突破上调最大心率，稳态最低心率反证压低静息心率
        let base = RideSettings(maxHeartRate: 190, restingHeartRate: 62)
        let spikeSamples = [(0, 172), (1, 174), (2, 205), (3, 204), (4, 173), (5, 172)].map { (date(at: TimeInterval($0.0)), $0.1) }
        #expect(HeartRateBaselineCalibrator.calibrate(settings: base, samples: spikeSamples).settings.maxHeartRate == 190)

        let sustainedSamples = (0...5).map { (date(at: TimeInterval($0)), 196 + ($0 % 3)) }
        let sustained = HeartRateBaselineCalibrator.calibrate(settings: base, samples: sustainedSamples)
        #expect(sustained.settings.maxHeartRate == 196 && sustained.didChangeHeartRateBounds)

        let lowestActive = HeartRateBaselineCalibrator.calibrate(
            settings: RideSettings(maxHeartRate: 195, restingHeartRate: 83),
            samples: (0...5).map { (date(at: TimeInterval($0)), 92) }
        )
        #expect(lowestActive.settings.restingHeartRate == 77)

        // 3. 脏缓存 103 bpm 无感清洗，且手动锁定绝不被 HealthKit 或历史回溯覆盖
        let dirtyDecoded = try JSONDecoder().decode(RideSettings.self, from: Data(#"{"maxHeartRate":195,"restingHeartRate":103}"#.utf8))
        #expect(dirtyDecoded.restingHeartRate == 65)

        let locked = RideSettings(maxHeartRate: 180, restingHeartRate: 58, isMaxHeartRateLockedManually: true, isRestingHeartRateLockedManually: true)
        let lockedBody = HeartRateBaselineCalibrator.applyBodyProfile(HealthKitBodyProfile(bodyMassKg: 70, ageYears: 20, restingHeartRate: 46), to: locked)
        #expect(lockedBody.settings.maxHeartRate == 180 && lockedBody.settings.restingHeartRate == 58)

        // 4. RideSettingsStore 历史回溯校准 + 自动静默推云 + 远端合并防多余回推
        let (defaults, suiteName) = TestSupport.makeIsolatedUserDefaults(prefix: "HRCalStore")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let clock = MutableTestClock(Date(timeIntervalSince1970: 1_765_000_000))
        let spySync = StubSyncService()
        let store = RideSettingsStore(
            userDefaults: defaults,
            syncService: spySync,
            nowProvider: { clock.now },
            profileSyncDebounce: .zero,
            autoSyncProfileOnChange: true
        )
        var syncConfigured = store.settings
        syncConfigured.serverBaseURL = "http://127.0.0.1:8765"
        syncConfigured.serverAPIKey = "test-hr-cal-key"
        syncConfigured.enableAutoSync = true
        store.applySynchronizedProfile(syncConfigured)
        let context = try TestSupport.makeInMemoryModelContext()
        let trackStore = StubTrackFileStore()
        let rideID = UUID()
        let histPoints = (0...8).map { sec in
            TestSupport.makeTrackPoint(timestamp: date(at: TimeInterval(sec)), latitude: 31.23 + Double(sec) * 0.0001, speed: 8.5, heartRate: sec <= 5 ? 198 : 70)
        }
        _ = try await trackStore.saveTrackPoints(histPoints, for: rideID)
        context.insert(TestSupport.makeRideRecord(id: rideID, startDate: date(at: 0), duration: 60, totalDistance: 500, averageHeartRate: 165, maxHeartRate: 198, trackPointCount: histPoints.count))
        try context.save()

        #expect(await store.runHistoricalHeartRateCalibrationIfNeeded(modelContext: context, trackStore: trackStore))
        await store.flushPendingProfileSync()
        #expect(store.settings.maxHeartRate == 198 && spySync.syncedProfileSettings.last?.maxHeartRate == 198)
        #expect(await store.runHistoricalHeartRateCalibrationIfNeeded(modelContext: context, trackStore: trackStore) == false)

        let beforeCount = spySync.syncedProfileSettings.count
        var remoteMerged = store.settings
        remoteMerged.bikeWeightKg = 11.5
        remoteMerged.profileUpdatedAt = Date(timeIntervalSince1970: 1_765_000_300)
        store.applySynchronizedProfile(remoteMerged)
        await store.flushPendingProfileSync()
        #expect(store.settings.bikeWeightKg == 11.5 && spySync.syncedProfileSettings.count == beforeCount)
    }

    // MARK: - HealthKit 路线分批、双通道去重、僵尸会话清理、15s 看门狗与恢复心率

    @Test("路线转换去重排序、500 点分批写入失败自动 discard，及 HealthKit 权限清单与不可用安全降级")
    func workoutRouteBatchingAuthTypesAndGracefulDegradation() async throws {
        // 1. 过滤非法点、排序并保留高精度同时间戳点
        let pEarly = TestSupport.makeTrackPoint(timestamp: date(at: 1), latitude: 31.2304, horizontalAccuracy: 6.0, speed: 7.8)
        let pBest = TestSupport.makeTrackPoint(timestamp: date(at: 2), latitude: 31.2305, altitude: 22.0, horizontalAccuracy: 4.5, speed: 8.2)
        let pWorseDup = TestSupport.makeTrackPoint(timestamp: date(at: 2), latitude: 31.2399, horizontalAccuracy: 15.0, speed: 5.0)
        let pBadLat = TestSupport.makeTrackPoint(timestamp: date(at: 3), latitude: 95.0)
        let pMissingSpeed = TestSupport.makeTrackPoint(timestamp: date(at: 8), altitude: .nan, horizontalAccuracy: 8.0, speed: -3.0)

        let locs = WorkoutRouteBatchConverter.makeLocations(from: [pBest, pWorseDup, pBadLat, pEarly, pMissingSpeed])
        #expect(locs.count == 3)
        #expect(locs[0].timestamp == date(at: 1) && locs[1].horizontalAccuracy == 4.5 && locs[2].speed == -1 && locs[2].verticalAccuracy == -1)

        // 2. 500 点分批写入与中途失败自动 discardRoute
        enum StubRouteError: Error, Equatable { case diskFull }
        let points1050 = (0..<1050).map { TestSupport.makeTrackPoint(timestamp: date(at: Double($0)), latitude: 31.2304 + Double($0) * 0.00001) }
        let batches = WorkoutRouteBatchConverter.chunk(WorkoutRouteBatchConverter.makeLocations(from: points1050), batchSize: 500)
        #expect(batches.map(\.count) == [500, 500, 50])

        let failRecorder = Mutex<(inserted: [Int], finished: Int, discarded: Int)>(([], 0, 0))
        await #expect(throws: StubRouteError.diskFull) {
            _ = try await WorkoutRouteBatchConverter.writeBatches(
                batches,
                insertBatch: { batch in
                    let attempt = failRecorder.withLock { s -> Int in s.inserted.append(batch.count); return s.inserted.count }
                    if attempt == 2 { throw StubRouteError.diskFull }
                },
                finishRoute: { failRecorder.withLock { $0.finished += 1 } },
                discardRoute: { failRecorder.withLock { $0.discarded += 1 } }
            )
        }
        let fState = failRecorder.withLock { $0 }
        #expect(fState.inserted == [500, 500] && fState.finished == 0 && fState.discarded == 1)

        // 3. HealthKit 权限集合校验（含 cyclingCadence 读写）& 设备不支持/拒绝授权优雅降级
        let readWithMass = HealthKitAuthorizationTypes.readTypes(includeBodyMass: true)
        let readWithoutMass = HealthKitAuthorizationTypes.readTypes(includeBodyMass: false)
        let shareSet = HealthKitAuthorizationTypes.shareTypes
        #expect(readWithMass.count == 10 && readWithMass.contains(HKQuantityType(.cyclingCadence)))
        #expect(readWithoutMass.count == 8 && readWithoutMass.contains(HKQuantityType(.cyclingCadence)))
        #expect(shareSet.count == 5 && shareSet.contains(HKQuantityType(.cyclingCadence)))

        // 3B. HealthKit 踏频样本转换：过滤越界/nil、时间戳去重、窗口夹逼与 500 点分批
        let cadenceTrack = [
            TestSupport.makeTrackPoint(timestamp: date(at: -5), cadence: 80),
            TestSupport.makeTrackPoint(timestamp: date(at: 1), cadence: 86),
            TestSupport.makeTrackPoint(timestamp: date(at: 1), cadence: 90),
            TestSupport.makeTrackPoint(timestamp: date(at: 2), cadence: 0),
            TestSupport.makeTrackPoint(timestamp: date(at: 3), cadence: nil),
            TestSupport.makeTrackPoint(timestamp: date(at: 4), cadence: 260),
            TestSupport.makeTrackPoint(timestamp: date(at: 5), cadence: 94),
            TestSupport.makeTrackPoint(timestamp: date(at: 500), cadence: 88)
        ]
        let hkCadenceSamples = WorkoutCadenceSampleConverter.makeSamples(from: cadenceTrack, startDate: baseDate, endDate: date(at: 300))
        #expect(hkCadenceSamples.count == 3)
        let rpmUnit = HKUnit.count().unitDivided(by: .minute())
        #expect(hkCadenceSamples.map { Int($0.quantity.doubleValue(for: rpmUnit).rounded()) } == [90, 0, 94])
        #expect(WorkoutCadenceSampleConverter.chunk(hkCadenceSamples, batchSize: 2).map(\.count) == [2, 1])

        let unavailable = HealthKitWorkoutService(availabilityCheck: { false })
        #expect(try await unavailable.requestAuthorization() == false)
        let stream = try await unavailable.startOutdoorCyclingWorkout(startDate: baseDate)
        var count = 0
        for await _ in stream { count += 1 }
        let degradedState = await unavailable.sessionState
        #expect(count == 0 && degradedState == .degraded(.healthDataUnavailable))
        #expect(try await unavailable.finishWorkout(endDate: date(at: 300), routeLocations: []) == nil)
        await unavailable.prewarmAndCleanupOrphanedSessions()
        #expect(await unavailable.sessionState == .idle)
    }

    @Test("双通道心率去重合并、僵尸会话延迟重试自愈、15 秒看门狗、0 心率补捞保留踏频与 3 分钟恢复心率")
    func dualChannelDedupZombieRetryWatchdogBackfillAndPostWorkoutRecovery() async {
        // 1. 双通道去重与 5s 提前回溯窗口
        #expect(HealthKitWorkoutService.anchoredQueryPreWindowSeconds == 5.0)
        var dedup = HeartRateDualChannelDeduplicator(sessionStartDate: baseDate)
        #expect(dedup.accept(uuid: UUID(), bpm: 132, timestamp: date(at: -6), channel: .anchoredObjectQuery) == nil)
        #expect(dedup.accept(uuid: UUID(), bpm: 136, timestamp: date(at: -4.5), channel: .anchoredObjectQuery)?.heartRate == 136)
        #expect(dedup.accept(uuid: UUID(), bpm: 140, timestamp: date(at: 5), channel: .anchoredObjectQuery, wasUserEntered: true) == nil)

        let t1 = date(at: 5)
        #expect(dedup.accept(uuid: nil, bpm: 148.4, timestamp: t1, channel: .liveWorkoutBuilder)?.heartRate == 148)
        let echoID = UUID()
        #expect(dedup.accept(uuid: echoID, bpm: 148.1, timestamp: t1.addingTimeInterval(0.3), channel: .anchoredObjectQuery) == nil)
        #expect(dedup.hasSeen(uuid: echoID))
        let queryID = UUID()
        #expect(dedup.accept(uuid: queryID, bpm: 156.6, timestamp: date(at: 10), channel: .anchoredObjectQuery)?.heartRate == 157)
        #expect(dedup.accept(uuid: queryID, bpm: 157, timestamp: date(at: 13), channel: .anchoredObjectQuery) == nil)

        // 2. 僵尸会话清理与启动失败延迟重试自愈
        enum StubStartupError: LocalizedError { case transient, persistent }
        let counters = Mutex<(cleanups: Int, attempts: Int)>((0, 0))
        let recovered = await HealthKitSessionStartupCoordinator.startWithRetry(
            retryDelay: .milliseconds(5),
            maxAttempts: 2,
            cleanupBeforeAttempt: { attempt, isFailure in if isFailure || attempt > 1 { counters.withLock { $0.cleanups += 1 } } },
            attemptStart: { attempt in
                counters.withLock { $0.attempts += 1 }
                if attempt == 1 { throw StubStartupError.transient }
                return "ok"
            }
        )
        #expect(recovered.resource == "ok" && recovered.status == .active && counters.withLock { $0.cleanups } == 2)

        let failed = await HealthKitSessionStartupCoordinator.startWithRetry(
            retryDelay: .milliseconds(5),
            maxAttempts: 2,
            cleanupBeforeAttempt: {},
            attemptStart: { _ -> String in throw StubStartupError.persistent }
        )
        #expect(failed.resource == nil && failed.attempts == 2)

        // 3. 15 秒断流看门狗（暂停态不累计，满 15s 触发一次，冷却后可再触发）
        var watchdog = HeartRateStallWatchdog()
        for sec in 1...20 {
            let triggered = watchdog.evaluate(rideState: .autoPaused, dt: 1, now: date(at: Double(sec)), lastHeartRateTimestamp: nil)
            #expect(!triggered)
        }
        var firedAt: [Int] = []
        for sec in 1...30 {
            if watchdog.evaluate(rideState: .riding, dt: 1, now: date(at: Double(sec)), lastHeartRateTimestamp: nil) {
                firedAt.append(sec)
            }
        }
        #expect(firedAt == [15] && watchdog.wakeupAttemptCount == 1)

        // 4. 0 心率终极补捞滤除 210 bpm 毛刺并 100% 保留逐秒踏频
        let pointsWithCadence = [
            TestSupport.makeTrackPoint(timestamp: date(at: 2), speed: 8.0, heartRate: nil, cadence: 88),
            TestSupport.makeTrackPoint(timestamp: date(at: 8), speed: 8.2, heartRate: nil, estimatedPower: 0, cadence: 0),
            TestSupport.makeTrackPoint(timestamp: date(at: 15), speed: 7.8, heartRate: nil, cadence: nil),
            TestSupport.makeTrackPoint(timestamp: date(at: 19), speed: 8.5, heartRate: nil, cadence: 94)
        ]
        let backfillRes = RideHeartRateBackfillProcessor.applyBackfill(
            trackPoints: pointsWithCadence,
            rawSamples: [
                HeartRateRawSample(uuid: UUID(), timestamp: date(at: 2), bpm: 142),
                HeartRateRawSample(uuid: UUID(), timestamp: date(at: 6), bpm: 210),
                HeartRateRawSample(uuid: UUID(), timestamp: date(at: 10), bpm: 154),
                HeartRateRawSample(uuid: UUID(), timestamp: date(at: 19), bpm: 162)
            ],
            startDate: baseDate,
            endDate: date(at: 20),
            settings: RideSettings(maxHeartRate: 190, restingHeartRate: 60)
        )
        #expect(backfillRes.didBackfill && backfillRes.filledTrackPointCount == 4)
        #expect(backfillRes.trackPoints.map(\.cadence) == [88, 0, nil, 94])
        #expect((backfillRes.maxHeartRate ?? 999) <= 165)

        // 5. 3 分钟恢复心率（官方回落优先 + 0~35s/50~85s 确定性回退 + 状态分级）
        #expect(PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: []) == nil)
        let official = PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [(date(at: 5), 139), (date(at: 62), 118), (date(at: 175), 108)],
            officialOneMinuteDropBpm: 25.2
        )
        #expect(official?.isOfficialOneMinuteMetric == true && official?.oneMinuteDropBpm == 25 && official?.recoveryStatus == .fast)

        let fallbackNormal = PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [(date(at: 8), 142), (date(at: 61), 118), (date(at: 160), 104)]
        )
        #expect(fallbackNormal?.isOfficialOneMinuteMetric == false && fallbackNormal?.oneMinuteDropBpm == 24 && fallbackNormal?.recoveryStatus == .normal)

        let fallbackRising = PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [(date(at: 10), 120), (date(at: 60), 124), (date(at: 150), 115)]
        )
        #expect(fallbackRising?.oneMinuteDropBpm == -4 && fallbackRising?.isOneMinuteRising == true && fallbackRising?.recoveryStatus == .slow)

        let officialOnly = PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [],
            officialOneMinuteDropBpm: 19.6
        )
        #expect(officialOnly != nil && officialOnly?.samples.isEmpty == true && officialOnly?.oneMinuteDropBpm == 20 && officialOnly?.isOfficialOneMinuteMetric == true)

        let boundaryClamped = PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [(date(at: -4), 146), (date(at: 60), 121)]
        )
        #expect(boundaryClamped?.samples.first?.offsetSeconds == 0 && boundaryClamped?.oneMinuteDropBpm == 25)
    }

    // MARK: - Apple 健康外部骑行 v3 导入与墓碑防复活

    @Test("外部 GPS/室内无路线转换、稀疏心率线性插值、三重防重与墓碑防复活")
    @MainActor
    func externalWorkoutConversionLinearHRInterpolationDeduplicationAndTombstones() {
        let startDate = makeMorningStartDate()
        let baseLat = 31.2304
        let baseLon = 121.4737
        let metersPerLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 1. 含速度缺失(-1)与打乱顺序/非法点的外部爬坡 GPS 转换
        var rawLocs: [CLLocation] = (0..<15).map { step in
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon + Double(step) * 40.0 / metersPerLon),
                altitude: 20.0 + Double(step) * 1.5,
                horizontalAccuracy: 5.0,
                verticalAccuracy: 6.0,
                course: 90,
                speed: step < 8 ? 8.0 : -1.0,
                timestamp: startDate.addingTimeInterval(Double(step * 5))
            )
        }.reversed()
        rawLocs.append(CLLocation(coordinate: CLLocationCoordinate2D(latitude: 120, longitude: 121.47), altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 5, timestamp: startDate.addingTimeInterval(12)))

        let wid = UUID()
        let payload = HealthKitWorkoutImportConverter.convert(
            snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: wid, sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate, endDate: startDate.addingTimeInterval(70), duration: 70, totalDistanceMeters: 560, activeCaloriesKcal: 42.5),
            locations: rawLocs,
            heartRateSamples: [(startDate, 144), (startDate.addingTimeInterval(20), 170), (startDate.addingTimeInterval(30), 170)],
            settings: RideSettings(riderWeightKg: 70, bikeWeightKg: 9, maxHeartRate: 190)
        )
        let record = payload.makeRideRecord(trackFileRelativePath: "VeloPro/Tracks/\(wid.uuidString).json")
        #expect(payload.trackPoints.count == 15 && record.healthKitWorkoutUUID == wid && record.activeCalories == 42.5)
        #expect(record.totalElevationGain > 15.0 && (record.averagePower ?? 0) > 100 && record.maxHeartRate == 170)

        // 2. 缺失千卡回退物理功 & 室内无路线安全导入
        let noCalPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: UUID(), sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate, endDate: startDate.addingTimeInterval(70), duration: 70, totalDistanceMeters: 560, activeCaloriesKcal: nil),
            locations: rawLocs,
            heartRateSamples: []
        )
        #expect(noCalPayload.activeCalories > 0)

        let indoorPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: UUID(), sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate, endDate: startDate.addingTimeInterval(1800), duration: 1800, totalDistanceMeters: 15_000, activeCaloriesKcal: 360),
            locations: [],
            heartRateSamples: [(startDate, 152), (startDate.addingTimeInterval(20), 158)]
        )
        #expect(indoorPayload.trackPoints.isEmpty && indoorPayload.totalDistance == 15_000 && indoorPayload.maxHeartRate == 158)

        // 3. 稀疏心率样本按时间戳线性插值（消除 60 bpm 直角跳变）
        let linearLocs = (0...24).map { step in
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon + Double(step) * 35.0 / metersPerLon), altitude: 15, horizontalAccuracy: 5, verticalAccuracy: 5, course: 90, speed: 7, timestamp: startDate.addingTimeInterval(Double(step * 5)))
        }
        let linearPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: UUID(), sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate, endDate: startDate.addingTimeInterval(120), duration: 120, totalDistanceMeters: 840, activeCaloriesKcal: 60),
            locations: linearLocs,
            heartRateSamples: [(startDate, 120), (startDate.addingTimeInterval(60), 180), (startDate.addingTimeInterval(120), 150)]
        )
        let hrs = linearPayload.trackPoints.compactMap(\.heartRate)
        #expect(hrs.count == 25 && hrs[0] == 120 && hrs[6] == 150 && hrs[12] == 180 && hrs[18] == 165 && hrs[24] == 150)

        // 4. 三重防重与墓碑防复活
        let existingUUID = UUID()
        let existing = [
            ExistingRideFingerprint(healthKitWorkoutUUID: existingUUID, startDate: startDate, totalDistanceMeters: 20_000),
            ExistingRideFingerprint(healthKitWorkoutUUID: nil, startDate: startDate.addingTimeInterval(3600), totalDistanceMeters: 10_000)
        ]
        #expect(HealthKitImportDeduplicator.shouldSkipImport(workoutUUID: UUID(), sourceBundleIdentifier: "com.aaron.VeloPro", startDate: startDate.addingTimeInterval(7200), totalDistanceMeters: 5000, appBundleIdentifier: "com.aaron.VeloPro", existingRides: existing))
        #expect(HealthKitImportDeduplicator.shouldSkipImport(workoutUUID: existingUUID, sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate.addingTimeInterval(9999), totalDistanceMeters: 99_999, appBundleIdentifier: "com.aaron.VeloPro", existingRides: existing))
        #expect(HealthKitImportDeduplicator.shouldSkipImport(workoutUUID: UUID(), sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate.addingTimeInterval(3620), totalDistanceMeters: 10_180, appBundleIdentifier: "com.aaron.VeloPro", existingRides: existing))
        #expect(!HealthKitImportDeduplicator.shouldSkipImport(workoutUUID: UUID(), sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate.addingTimeInterval(3645), totalDistanceMeters: 10_000, appBundleIdentifier: "com.aaron.VeloPro", existingRides: existing))

        let (defaults, suiteName) = TestSupport.makeIsolatedUserDefaults(prefix: "Tombstone")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults)
        let deletedID = UUID()
        tombstoneStore.addIgnoredHealthKitWorkoutUUID(deletedID)
        #expect(HealthKitImportDeduplicator.shouldSkipImport(workoutUUID: deletedID, sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate, totalDistanceMeters: 12_000, appBundleIdentifier: "com.aaron.VeloPro", existingRides: [], ignoredWorkoutUUIDs: tombstoneStore.ignoredHealthKitWorkoutUUIDs))
        tombstoneStore.clearIgnoredHealthKitWorkoutUUIDs()
        #expect(!HealthKitImportDeduplicator.shouldSkipImport(workoutUUID: deletedID, sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate, totalDistanceMeters: 12_000, appBundleIdentifier: "com.aaron.VeloPro", existingRides: [], ignoredWorkoutUUIDs: tombstoneStore.ignoredHealthKitWorkoutUUIDs))
    }

    @Test("v3 导入防 126 km/h 与 8741 W 爆表、压扁时间戳重映射、停顿剔除移动时间与 needsRepair 判定")
    func v3ImportAntiSpikeSquashedRemapMovingTimeAndNeedsRepair() throws {
        let startDate = makeMorningStartDate()
        let baseLat = 31.5200
        let baseLon = 120.2600
        let metersPerLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 1. 密集 dt=0.01s 与单点 200m 跃迁毛刺不爆表
        var denseLocs: [CLLocation] = []
        var cumM = 0.0
        for step in 0..<24 {
            let t = startDate.addingTimeInterval(Double(step * 5))
            if step == 10 {
                for b in 0..<5 {
                    cumM += 10.0
                    denseLocs.append(CLLocation(coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon + cumM / metersPerLon), altitude: 25, horizontalAccuracy: 5, verticalAccuracy: 5, course: 90, speed: -1, timestamp: t.addingTimeInterval(Double(b) * 0.01)))
                }
            } else {
                if step > 0 { cumM += (step == 16 ? 200.0 : 37.5) }
                denseLocs.append(CLLocation(coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon + cumM / metersPerLon), altitude: 25, horizontalAccuracy: 5, verticalAccuracy: 5, course: 90, speed: -1, timestamp: t))
            }
        }
        let densePayload = HealthKitWorkoutImportConverter.convert(
            snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: UUID(), sourceBundleIdentifier: "com.ext", startDate: startDate, endDate: startDate.addingTimeInterval(115), duration: 115, totalDistanceMeters: 860, activeCaloriesKcal: nil),
            locations: denseLocs,
            heartRateSamples: []
        )
        #expect(densePayload.maxSpeed * 3.6 < 60.0 && (densePayload.maxPower ?? 0) <= 1500.0)

        // 2. 压扁时间戳按距离重映射恢复真实速度与分段
        var squashedMeters = 0.0
        let squashedLocs = (0..<160).map { idx -> CLLocation in
            if idx > 0 { squashedMeters += (idx < 80 ? 40.0 : 60.0) }
            return CLLocation(coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon + squashedMeters / metersPerLon), altitude: 15 + Double(idx) * 0.5, horizontalAccuracy: 5, verticalAccuracy: 8, course: 90, speed: -1, timestamp: startDate.addingTimeInterval(Double(idx) * 0.01))
        }
        let squashedPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: UUID(), sourceBundleIdentifier: "com.ext", startDate: startDate, endDate: startDate.addingTimeInterval(1200), duration: 1200, totalDistanceMeters: squashedMeters, activeCaloriesKcal: 260),
            locations: squashedLocs,
            heartRateSamples: []
        )
        let span = squashedPayload.trackPoints.last!.timestamp.timeIntervalSince(squashedPayload.trackPoints.first!.timestamp)
        #expect(span >= 1100 && squashedPayload.averageMovingSpeed * 3.6 > 18 && squashedPayload.averageMovingSpeed * 3.6 < 32)
        #expect(RideSplitCalculator.calculateSplits(from: squashedPayload.trackPoints).count >= 7)

        // 3. 44 分钟含 15 分钟静止与暂停间隙：精确剔除停顿计算移动时间，且不削平 35.5 km/h 冲刺波峰
        var realLocs: [CLLocation] = []
        var offset: TimeInterval = 0
        var meters = 0.0
        func addPt(_ dt: TimeInterval, _ dist: Double, _ spd: Double) {
            offset += dt
            meters += dist
            realLocs.append(CLLocation(coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon + meters / metersPerLon), altitude: 15, horizontalAccuracy: 5, verticalAccuracy: 6, course: 90, speed: spd, timestamp: startDate.addingTimeInterval(offset)))
        }
        addPt(0, 0, 5.5)
        for _ in 0..<180 { addPt(5, 27.5, 5.5) }        // 15m 骑行
        for _ in 0..<120 { addPt(5, 0, 0.0) }           // 10m 红灯静止
        addPt(300, 0, 5.5)                              // 5m 暂停间隙
        for _ in 0..<150 { addPt(5, 27.5, 5.5) }        // 12.5m 骑行
        for _ in 0..<18 { addPt(5, 9.86 * 5, -1.0) }    // 1.5m 冲刺 (35.5 km/h)

        let movingPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: UUID(), sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate, endDate: startDate.addingTimeInterval(offset), duration: offset, totalDistanceMeters: meters, activeCaloriesKcal: 265),
            locations: realLocs,
            heartRateSamples: []
        )
        #expect(abs(movingPayload.elapsedTime - 2640) < 5 && abs(movingPayload.movingTime - 1740) <= 15)
        #expect(movingPayload.maxSpeed * 3.6 > 33 && movingPayload.maxSpeed >= movingPayload.averageMovingSpeed)

        // 4. v3 单点速度/海拔/心率毛刺清洗 & needsRepair 版本与不变量检查
        #expect(HealthKitImportAlgorithm.currentVersion == 3)
        let v3Locs: [CLLocation] = (0..<30).map { step in
            let coord = CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon + Double(step) * 30.0 / metersPerLon)
            let alt: Double = step == 10 ? 85 : 20
            let spd: Double = step == 18 ? 22 : 6
            return CLLocation(coordinate: coord, altitude: alt, horizontalAccuracy: 5, verticalAccuracy: 8, course: 90, speed: spd, timestamp: startDate.addingTimeInterval(Double(step * 5)))
        }
        let v3HR = (0..<30).map { (startDate.addingTimeInterval(Double($0 * 5)), $0 == 12 ? 195.0 : 130.0) }
        let v3Payload = HealthKitWorkoutImportConverter.convert(
            snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: UUID(), sourceBundleIdentifier: "com.apple.Fitness", startDate: startDate, endDate: startDate.addingTimeInterval(145), duration: 145, totalDistanceMeters: 870, activeCaloriesKcal: nil),
            locations: v3Locs,
            heartRateSamples: v3HR
        )
        #expect(v3Payload.maxSpeed < 8.0 && v3Payload.maxHeartRate == 130 && v3Payload.totalElevationGain < 2.0)
        let avgP = try #require(v3Payload.averagePower)
        let np = try #require(v3Payload.normalizedPowerWatts)
        let maxP = try #require(v3Payload.maxPower)
        #expect(avgP <= np + 1e-6 && np <= maxP + 1e-6)

        for oldVer: Int? in [1, 2] {
            #expect(HealthKitRideImportService.needsRepair(totalDistance: v3Payload.totalDistance, averageMovingSpeed: v3Payload.averageMovingSpeed, maxSpeed: v3Payload.maxSpeed, averagePower: avgP, maxPower: maxP, normalizedPowerWatts: np, averageHeartRate: v3Payload.averageHeartRate, maxHeartRate: v3Payload.maxHeartRate, movingTime: v3Payload.movingTime, elapsedTime: v3Payload.elapsedTime, importAlgorithmVersion: oldVer, trackPoints: v3Payload.trackPoints))
        }
        #expect(!HealthKitRideImportService.needsRepair(totalDistance: v3Payload.totalDistance, averageMovingSpeed: v3Payload.averageMovingSpeed, maxSpeed: v3Payload.maxSpeed, averagePower: avgP, maxPower: maxP, normalizedPowerWatts: np, averageHeartRate: v3Payload.averageHeartRate, maxHeartRate: v3Payload.maxHeartRate, movingTime: v3Payload.movingTime, elapsedTime: v3Payload.elapsedTime, importAlgorithmVersion: nil, trackPoints: v3Payload.trackPoints))
        #expect(!HealthKitRideImportService.needsRepair(totalDistance: v3Payload.totalDistance, averageMovingSpeed: v3Payload.averageMovingSpeed, maxSpeed: v3Payload.maxSpeed, averagePower: avgP, maxPower: maxP, normalizedPowerWatts: np, averageHeartRate: v3Payload.averageHeartRate, maxHeartRate: v3Payload.maxHeartRate, movingTime: v3Payload.movingTime, elapsedTime: v3Payload.elapsedTime, importAlgorithmVersion: 3, trackPoints: v3Payload.trackPoints))
        #expect(HealthKitRideImportService.needsRepair(totalDistance: 8000, averageMovingSpeed: 7, maxSpeed: 35.1, averagePower: 220, importAlgorithmVersion: 3, trackPoints: v3Payload.trackPoints))
        #expect(HealthKitRideImportService.needsRepair(totalDistance: 8000, averageMovingSpeed: 7, maxSpeed: 11, averagePower: 180, maxPower: 150, normalizedPowerWatts: 190, importAlgorithmVersion: 3, trackPoints: v3Payload.trackPoints))
    }

    @Test("HealthKitRideImportService 解除 100 条硬上限与写权限拦截，保持 60 秒冷却与墓碑保护")
    @MainActor
    func importServiceRemoves100CapAndPreservesCooldownAndTombstones() async throws {
        #expect(HealthKitRideImportService.defaultWorkoutFetchLimit == nil)
        let context = try TestSupport.makeInMemoryModelContext()
        let tempDir = try TestSupport.makeTempDirectory(prefix: "HKImportCap")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = TestSupport.makeIsolatedUserDefaults(prefix: "HKImportCap")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults)
        let trackStore = RideTrackFileStore(baseDirectoryURL: tempDir)
        let baseStart = makeMorningStartDate()
        var bundles: [HealthKitExternalWorkoutBundle] = []
        var tombstoned: [UUID] = []
        for idx in 0..<125 {
            let wid = UUID()
            if idx == 5 || idx == 110 {
                tombstoned.append(wid)
                tombstoneStore.addIgnoredHealthKitWorkoutUUID(wid)
            }
            let start = baseStart.addingTimeInterval(Double(-idx * 7200))
            bundles.append(HealthKitExternalWorkoutBundle(
                snapshot: HealthKitExternalWorkoutSnapshot(workoutUUID: wid, sourceBundleIdentifier: "com.apple.Fitness", startDate: start, endDate: start.addingTimeInterval(1800), duration: 1800, totalDistanceMeters: 12_000, activeCaloriesKcal: 260),
                loadLocations: { [] },
                loadHeartRateSamples: { [] }
            ))
        }

        let now = Date(timeIntervalSince1970: 1_795_900_000)
        let immutableBundles = bundles
        let service = HealthKitRideImportService(
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            cooldownInterval: 60.0,
            nowProvider: { now },
            healthDataAvailabilityCheck: { true },
            workoutFetcher: { immutableBundles }
        )
        var settings = RideSettings.default
        settings.enableAutoSync = false

        let imported = await service.importNewRidesIfAuthorized(modelContext: context, settings: settings, ignoreCooldown: false, triggerBackgroundSync: false)
        #expect(imported == 123)
        let stored = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(stored.count == 123 && tombstoned.allSatisfy { id in !stored.contains { $0.healthKitWorkoutUUID == id } })
        #expect(await service.importNewRidesIfAuthorized(modelContext: context, settings: settings, ignoreCooldown: false, triggerBackgroundSync: false) == 0)

        // 2. 外部健康导入踏频样本对齐还原至 TrackPoint.cadence 并汇总 averageCadence / maxCadence（含 0 RPM 门控与室内兜底）
        let baseLat = 31.2304; let baseLon = 121.4737
        let metersPerLon = 111_320.0 * cos(baseLat * .pi / 180.0)
        let cadLocs = (0..<10).map { step in
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon + Double(step) * 8.0 / metersPerLon),
                altitude: 15, horizontalAccuracy: 5, verticalAccuracy: 5, course: 90, speed: 8.0,
                timestamp: baseStart.addingTimeInterval(Double(step))
            )
        }
        let cadSnapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(), sourceBundleIdentifier: "com.apple.Fitness",
            startDate: baseStart, endDate: baseStart.addingTimeInterval(9), duration: 9,
            totalDistanceMeters: 72, activeCaloriesKcal: 20
        )
        let cadSamples: [(Date, Double)] = [
            (baseStart.addingTimeInterval(0), 80),
            (baseStart.addingTimeInterval(4), 100),
            (baseStart.addingTimeInterval(7), 0),
            (baseStart.addingTimeInterval(9), 0),
        ]
        let cadPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: cadSnapshot, locations: cadLocs, heartRateSamples: [], cadenceSamples: cadSamples
        )
        #expect(cadPayload.trackPoints.first?.cadence == 80)
        #expect(cadPayload.trackPoints[4].cadence == 100)
        #expect(cadPayload.trackPoints.last?.cadence == 0 && cadPayload.trackPoints.last?.estimatedPower == 0)
        #expect(cadPayload.averageCadence != nil && (cadPayload.averageCadence ?? 0) > 0 && cadPayload.maxCadence == 100)

        let indoorCadPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: cadSnapshot, locations: [], heartRateSamples: [],
            cadenceSamples: [(baseStart, 82), (baseStart.addingTimeInterval(3), 90), (baseStart.addingTimeInterval(6), 0)]
        )
        #expect(indoorCadPayload.averageCadence == 86 && indoorCadPayload.maxCadence == 90)
    }

    @Test("P1-1, P1-13 & P2-4: 存在类型动态派发保留踏频、恢复心率单点桩不短路重试、毛刺候选防误判过期与桥接累计")
    func existentialCadenceDispatchRecoveryStubRetryAndSpikeBridge() async throws {
        // 1. P1-1: 通过存在类型 `any HeartRateWorkoutServiceProtocol` 调用时，必须动态派发至具体实现的 trackPoints 重载
        actor CadenceDispatchProbe: HeartRateWorkoutServiceProtocol {
            private(set) var finishTrackPointCounts: [Int] = []
            private(set) var recoveredTrackPointCounts: [Int] = []
            private(set) var routeOnlyFinishCount = 0

            func requestAuthorization() async throws -> Bool { true }
            func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
                AsyncStream { $0.finish() }
            }
            func pauseWorkout() async throws {}
            func resumeWorkout() async throws {}
            func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID? {
                routeOnlyFinishCount += 1
                return nil
            }
            func finishAndSave(endDate: Date, trackPoints: [TrackPoint]) async throws -> UUID? {
                finishTrackPointCounts.append(trackPoints.compactMap(\.cadence).count)
                return UUID()
            }
            func saveRecoveredWorkout(
                startDate: Date,
                endDate: Date,
                totalDistanceMeters: Double,
                activeCaloriesKcal: Double,
                trackPoints: [TrackPoint]
            ) async throws -> UUID? {
                recoveredTrackPointCounts.append(trackPoints.compactMap(\.cadence).count)
                return UUID()
            }
            func discardWorkout() async {}
        }

        let probe = CadenceDispatchProbe()
        let existential: any HeartRateWorkoutServiceProtocol = probe
        let t0 = Date(timeIntervalSince1970: 1_767_000_000)
        let cadencePoints = [
            TestSupport.makeTrackPoint(timestamp: t0, cadence: 85),
            TestSupport.makeTrackPoint(timestamp: t0.addingTimeInterval(2), distanceFromStart: 16, cadence: 90),
        ]
        _ = try await existential.finishAndSave(endDate: t0.addingTimeInterval(2), trackPoints: cadencePoints)
        _ = try await existential.saveRecoveredWorkout(
            startDate: t0,
            endDate: t0.addingTimeInterval(2),
            totalDistanceMeters: 16,
            activeCaloriesKcal: 2,
            trackPoints: cadencePoints
        )
        #expect(await probe.finishTrackPointCounts == [2])
        #expect(await probe.recoveredTrackPointCounts == [2])
        #expect(await probe.routeOnlyFinishCount == 0)

        // 2. P1-13: 仅命中 [endDate - 5s, endDate] 单点边界桩（无 1 分钟回落且无晚于 endDate 样本）不得短路延迟复查
        let stubRecovery = PostWorkoutHeartRateRecovery.build(
            endDate: t0,
            rawSamples: [(t0.addingTimeInterval(-2), 145.0)],
            officialOneMinuteDropBpm: nil
        )
        #expect(stubRecovery != nil)
        #expect(PostWorkoutHeartRateRecovery.isIncompleteStub(stubRecovery))
        #expect(PostWorkoutHeartRateRecovery.isIncompleteStub(nil))

        let shortPostEndRecovery = PostWorkoutHeartRateRecovery.build(
            endDate: t0,
            rawSamples: [(t0.addingTimeInterval(-1), 145.0), (t0.addingTimeInterval(20), 132.0)],
            officialOneMinuteDropBpm: nil
        )
        #expect(shortPostEndRecovery?.isDisplayValid == false)
        #expect(PostWorkoutHeartRateRecovery.isIncompleteStub(shortPostEndRecovery))

        let fullThreeMinuteRecovery = PostWorkoutHeartRateRecovery.build(
            endDate: t0,
            rawSamples: [
                (t0.addingTimeInterval(2), 148.0),
                (t0.addingTimeInterval(62), 124.0),
                (t0.addingTimeInterval(155), 112.0),
            ],
            officialOneMinuteDropBpm: nil
        )
        #expect(fullThreeMinuteRecovery?.isDisplayValid == true)
        #expect(!PostWorkoutHeartRateRecovery.isIncompleteStub(fullThreeMinuteRecovery))

        let officialDropRecovery = PostWorkoutHeartRateRecovery.build(
            endDate: t0,
            rawSamples: [(t0.addingTimeInterval(-1), 145.0)],
            officialOneMinuteDropBpm: 24.0
        )
        #expect(!PostWorkoutHeartRateRecovery.isIncompleteStub(officialDropRecovery))

        // 3. P2-4: 待确认毛刺候选时间戳参与断流判定，且丢弃孤立毛刺时（dtLeft=10s, dtRight=10s <= 15s）桥接累计 20s
        var hrProc = HeartRateMetricsProcessor(
            configuration: HeartRateMetricsConfiguration(maxHeartRate: 190, restingHeartRate: 60, signalTimeoutSeconds: 15.0)
        )
        _ = hrProc.process(heartRate: 140, at: t0)
        _ = hrProc.process(heartRate: 195, at: t0.addingTimeInterval(10)) // pending spike candidate
        let staleCheck = hrProc.evaluateStaleness(at: t0.addingTimeInterval(18)) // 18 - 10 = 8s <= 15s
        #expect(!staleCheck.isSignalStale)

        let afterDiscard = hrProc.process(heartRate: 142, at: t0.addingTimeInterval(20)) // dtLeft=10, dtRight=10
        #expect(afterDiscard.maxHeartRate == 142)
        #expect(abs(afterDiscard.effectiveDuration - 20.0) < 1e-6)
    }

    @Test("P0 防覆盖：跨 Bundle ID / SideStore Team ID 识别、原生 nil 版本禁自动修复与全量重扫不覆写原生轨迹")
    @MainActor
    func crossBundleIDSelfSkipAndNativeRecordProtectionAgainstOverwrite() async throws {
        // 1. Layer 1: 规范基包名跨 Xcode / SideStore Team ID 双向精准识别
        #expect(HealthKitRideImportService.isVeloProOwnedSourceBundleIdentifier(
            "com.aaron.VeloPro",
            currentAppBundleID: "com.aaron.VeloPro.A1B2C3D4E5"
        ))
        #expect(HealthKitRideImportService.isVeloProOwnedSourceBundleIdentifier(
            "com.aaron.VeloPro.A1B2C3D4E5",
            currentAppBundleID: "com.aaron.VeloPro"
        ))
        #expect(HealthKitRideImportService.isVeloProOwnedSourceBundleIdentifier(
            "COM.AARON.VELOPRO.9Z8Y7X6W5V",
            currentAppBundleID: "com.aaron.VeloPro.A1B2C3D4E5"
        ))
        #expect(HealthKitRideImportService.isVeloProOwnedSourceBundleIdentifier(
            "com.custom.ForkApp",
            currentAppBundleID: "com.custom.ForkApp.AB12CD34EF"
        ))
        #expect(!HealthKitRideImportService.isVeloProOwnedSourceBundleIdentifier(
            "com.apple.Fitness",
            currentAppBundleID: "com.aaron.VeloPro.A1B2C3D4E5"
        ))
        #expect(!HealthKitRideImportService.isVeloProOwnedSourceBundleIdentifier(
            "com.aaron.VeloProOther",
            currentAppBundleID: "com.aaron.VeloPro"
        ))
        #expect(!HealthKitRideImportService.isVeloProOwnedSourceBundleIdentifier(
            nil,
            currentAppBundleID: "com.aaron.VeloPro"
        ))

        // 2. Layer 2: 原生记录 (importAlgorithmVersion == nil) 绝不被 needsRepair 判定为需覆盖
        #expect(!HealthKitRideImportService.needsRepair(
            totalDistance: 26_300,
            averageMovingSpeed: 7.5,
            maxSpeed: 12.0,
            averagePower: 180,
            maxPower: 320,
            normalizedPowerWatts: 195,
            averageHeartRate: 145,
            maxHeartRate: 175,
            movingTime: 3_500,
            elapsedTime: 3_800,
            importAlgorithmVersion: nil,
            trackPoints: nil
        ))
        #expect(!HealthKitRideImportService.needsRepair(
            totalDistance: 26_300,
            averageMovingSpeed: 7.5,
            maxSpeed: 40.0, // 即使存在极端毛刺，原生 nil 记录也不走 HealthKit 自动覆盖
            importAlgorithmVersion: nil,
            trackPoints: nil
        ))
        #expect(HealthKitRideImportService.needsRepair(
            totalDistance: 26_300,
            averageMovingSpeed: 7.5,
            maxSpeed: 12.0,
            importAlgorithmVersion: 1,
            trackPoints: nil
        ))
        #expect(HealthKitRideImportService.needsRepair(
            totalDistance: 26_300,
            averageMovingSpeed: 7.5,
            maxSpeed: 12.0,
            importAlgorithmVersion: 2,
            trackPoints: nil
        ))

        // 3. 端到端强力重扫 (forceFullRepairScan: true)：跨 Bundle ID 原生记录与带非空轨迹的 nil 版本记录均零覆写
        let context = try TestSupport.makeInMemoryModelContext()
        let tempDir = try TestSupport.makeTempDirectory(prefix: "HKAntiOverwrite")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = TestSupport.makeIsolatedUserDefaults(prefix: "HKAntiOverwrite")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let trackStore = RideTrackFileStore(baseDirectoryURL: tempDir)
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults)
        let importStateStore = HealthKitImportStateStore(userDefaults: defaults)
        let startDate = makeMorningStartDate()

        let nativeWorkoutUUID = UUID()
        let beltWorkoutUUID = UUID()
        let nativeRideID = UUID()
        let beltRideID = UUID()

        let nativePoints = (0..<12).map { i in
            TestSupport.makeTrackPoint(
                timestamp: startDate.addingTimeInterval(Double(i * 5)),
                speed: 8.0,
                heartRate: 152,
                estimatedPower: 205,
                distanceFromStart: Double(i * 40),
                cadence: 90
            )
        }
        let nativeTrackPath = try await trackStore.saveTrackPoints(nativePoints, for: nativeRideID)
        let beltTrackPath = try await trackStore.saveTrackPoints(nativePoints, for: beltRideID)

        let nativeRecord = RideRecord(
            id: nativeRideID,
            title: "原生骑行-跨签",
            startDate: startDate,
            endDate: startDate.addingTimeInterval(600),
            totalDistance: 26_300,
            movingTime: 3_500,
            elapsedTime: 3_800,
            totalElevationGain: 120,
            totalElevationLoss: 115,
            averageMovingSpeed: 7.5,
            maxSpeed: 12.5,
            averageHeartRate: 152,
            maxHeartRate: 178,
            trackFileRelativePath: nativeTrackPath,
            trackPointCount: nativePoints.count,
            healthKitWorkoutUUID: nativeWorkoutUUID,
            importAlgorithmVersion: nil,
            averageCadence: 90,
            maxCadence: 102
        )
        let beltRecord = RideRecord(
            id: beltRideID,
            title: "原生骑行-防呆双保险",
            startDate: startDate.addingTimeInterval(7200),
            endDate: startDate.addingTimeInterval(7800),
            totalDistance: 34_200,
            movingTime: 4_500,
            elapsedTime: 4_800,
            totalElevationGain: 150,
            totalElevationLoss: 145,
            averageMovingSpeed: 7.6,
            maxSpeed: 13.0,
            averageHeartRate: 154,
            maxHeartRate: 181,
            trackFileRelativePath: beltTrackPath,
            trackPointCount: nativePoints.count,
            healthKitWorkoutUUID: beltWorkoutUUID,
            importAlgorithmVersion: nil,
            averageCadence: 88,
            maxCadence: 104
        )
        context.insert(nativeRecord)
        context.insert(beltRecord)
        try context.save()

        let bundles = [
            HealthKitExternalWorkoutBundle(
                snapshot: HealthKitExternalWorkoutSnapshot(
                    workoutUUID: nativeWorkoutUUID,
                    sourceBundleIdentifier: "com.aaron.VeloPro",
                    startDate: startDate,
                    endDate: startDate.addingTimeInterval(600),
                    duration: 600,
                    totalDistanceMeters: 9_999,
                    activeCaloriesKcal: 120
                ),
                loadLocations: { [] },
                loadHeartRateSamples: { [] }
            ),
            HealthKitExternalWorkoutBundle(
                snapshot: HealthKitExternalWorkoutSnapshot(
                    workoutUUID: beltWorkoutUUID,
                    sourceBundleIdentifier: "com.apple.Fitness",
                    startDate: startDate.addingTimeInterval(7200),
                    endDate: startDate.addingTimeInterval(7800),
                    duration: 600,
                    totalDistanceMeters: 8_888,
                    activeCaloriesKcal: 110
                ),
                loadLocations: { [] },
                loadHeartRateSamples: { [] }
            ),
        ]

        let service = HealthKitRideImportService(
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            importStateStore: importStateStore,
            cooldownInterval: 0,
            healthDataAvailabilityCheck: { true },
            workoutFetcher: { bundles },
            currentAppBundleIDProvider: { "com.aaron.VeloPro.A1B2C3D4E5" }
        )
        var settings = RideSettings.default
        settings.enableAutoSync = false

        let repairedCount = await service.importNewRidesIfAuthorized(
            modelContext: context,
            settings: settings,
            ignoreCooldown: true,
            forceFullRepairScan: true,
            triggerBackgroundSync: false
        )
        #expect(repairedCount == 0)
        #expect(nativeRecord.importAlgorithmVersion == nil && nativeRecord.totalDistance == 26_300 && nativeRecord.averageCadence == 90)
        #expect(beltRecord.importAlgorithmVersion == nil && beltRecord.totalDistance == 34_200 && beltRecord.averageCadence == 88)
    }

    @Test("3 分钟恢复心率取证修复：杜绝单点 152->152、严格 45–75s 回落窗、心率上升诚实展示、HealthKit 清洗去毛刺与完整重试门控")
    func postWorkoutRecoveryForensicFixesDisplayValidityWindowHonestyAndHygiene() throws {
        // 1. 杜绝单点 (+2s / 0s) 与短跨度 (< 45s) 渲染假卡片 "152 -> 152" 且不提前短路重试
        let singleAtZero = PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: [(date(at: 0), 152)])
        #expect(singleAtZero != nil && singleAtZero?.isDisplayValid == false && PostWorkoutHeartRateRecovery.isIncompleteStub(singleAtZero))

        let singleAtPlus2 = PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: [(date(at: 2), 152)])
        #expect(singleAtPlus2 != nil && singleAtPlus2?.isDisplayValid == false && PostWorkoutHeartRateRecovery.isIncompleteStub(singleAtPlus2))

        let short8sStub = PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: [(date(at: 0), 152), (date(at: 8), 152)])
        #expect(short8sStub != nil && short8sStub?.isDisplayValid == false && PostWorkoutHeartRateRecovery.isIncompleteStub(short8sStub))
        #expect(RideAnalysisContextFingerprint.canonicalRecoveryValues(from: short8sStub) == nil)

        // 达到 >= 45s 跨度且含结束后续样本 -> 可展示；但 < 150s 且无官方指标时仍保持 isIncompleteStub == true 以跑完 3 分钟延迟复查
        let oneMinOnly = PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: [(date(at: 5), 150), (date(at: 62), 125)])
        #expect(oneMinOnly?.isDisplayValid == true && oneMinOnly?.oneMinuteDropBpm == 25)
        #expect(PostWorkoutHeartRateRecovery.isIncompleteStub(oneMinOnly))

        // 2. 严格 [0...15s] 中位基线 -> [50...70s] 且实测跨度 45...75s：拒绝 34s->51s (17s)、1s->85s (84s)、15s->55s (40s)
        let bogus17s = PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: [(date(at: 34), 150), (date(at: 51), 130)])
        #expect(bogus17s?.oneMinuteDropBpm == nil && bogus17s?.isDisplayValid == false)

        let bogus84s = PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: [(date(at: 1), 150), (date(at: 85), 120)])
        #expect(bogus84s?.oneMinuteDropBpm == nil && bogus84s?.isDisplayValid == true)

        let bogus40s = PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: [(date(at: 15), 150), (date(at: 55), 130)])
        #expect(bogus40s?.oneMinuteDropBpm == nil && bogus40s?.isDisplayValid == false)

        // 多点 [0...15s] 基线取稳健中位数（148 / 150 / 160 -> 中位数 150，中位偏移 5s）-> 60s (122) 准确得 28 bpm
        let medianBaseline = PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [(date(at: 0), 148), (date(at: 5), 150), (date(at: 12), 160), (date(at: 60), 122), (date(at: 160), 110)]
        )
        #expect(medianBaseline?.oneMinuteDropBpm == 28 && !PostWorkoutHeartRateRecovery.isIncompleteStub(medianBaseline))

        // 3. 心率上升诚实展示（绝不误报 "回落 0 bpm" 或 VoiceOver "回落至"）
        let risingOneMin = try #require(PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [(date(at: 5), 128), (date(at: 60), 135), (date(at: 160), 132)]
        ))
        #expect(risingOneMin.oneMinuteDropBpm == -7 && risingOneMin.isOneMinuteRising)
        let risingDisplay = try #require(PostWorkoutHeartRateCardView.oneMinuteSummaryDisplay(for: risingOneMin))
        #expect(risingDisplay.valueText == "+7 bpm")
        let risingVoiceOver = PostWorkoutHeartRateCardView.accessibilitySummary(for: risingOneMin)
        #expect(!risingVoiceOver.contains("回落至") && risingVoiceOver.contains("7 bpm"))

        let risingThreeMin = try #require(PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [(date(at: 5), 124), (date(at: 100), 130), (date(at: 165), 134)]
        ))
        #expect(risingThreeMin.oneMinuteDropBpm == nil && risingThreeMin.isDisplayValid)
        let rising3mVoiceOver = PostWorkoutHeartRateCardView.accessibilitySummary(for: risingThreeMin)
        #expect(!rising3mVoiceOver.contains("回落至") && rising3mVoiceOver.contains("124") && rising3mVoiceOver.contains("134"))

        // 4. HealthKit 清洗卫生：过滤手动录入、UUID 去重、去光学毛刺，以及多条预结束样本不畸变 baseDate
        let dupID = UUID()
        let cleaned = PostWorkoutHeartRateRecovery.sanitizeHealthKitSamples([
            PostWorkoutRawHeartRateInput(uuid: dupID, timestamp: date(at: -4), bpm: 146),
            PostWorkoutRawHeartRateInput(uuid: dupID, timestamp: date(at: -4), bpm: 199), // 重复 UUID 丢弃
            PostWorkoutRawHeartRateInput(timestamp: date(at: -1), bpm: 150),
            PostWorkoutRawHeartRateInput(timestamp: date(at: 5), bpm: 148),
            PostWorkoutRawHeartRateInput(timestamp: date(at: 10), bpm: 215), // 孤立光学毛刺 -> 插值清洗
            PostWorkoutRawHeartRateInput(timestamp: date(at: 15), bpm: 144),
            PostWorkoutRawHeartRateInput(timestamp: date(at: 30), bpm: 185, wasUserEntered: true), // 手动录入丢弃
            PostWorkoutRawHeartRateInput(timestamp: date(at: 60), bpm: 122),
            PostWorkoutRawHeartRateInput(timestamp: date(at: 160), bpm: 110),
        ])
        #expect(!cleaned.contains(where: { $0.bpm > 170 }))
        let sanitizedRecovery = try #require(PostWorkoutHeartRateRecovery.build(endDate: baseDate, rawSamples: cleaned))
        #expect(sanitizedRecovery.peakHeartRate <= 155)
        // 多条 [-4s, -1s] 预结束样本合并为单一 offset 0.0 且保留最接近 endDate 的 -1s，不吞并 +5s 样本
        #expect(sanitizedRecovery.samples.first?.offsetSeconds == 0.0)
        #expect(sanitizedRecovery.samples.first?.timestamp == date(at: -1))
        #expect(sanitizedRecovery.samples.contains(where: { abs($0.offsetSeconds - 5.0) < 1e-6 }))
    }

    @Test("HeartRateAccessCheckState 待命态权限与侧载缺失 entitlement 状态映射")
    func standbyHeartRateAccessCheckStateMapping() async {
        // 1. 纯状态映射：不可用 / 已授权 / 未请求 / 显式拒绝 / 侧载缺 entitlement
        let unavailable = HeartRateAccessCheckState.resolve(
            isHealthDataAvailable: false,
            requestStatusResult: .success(.unnecessary),
            workoutAuthorizationStatus: .sharingAuthorized
        )
        #expect(unavailable == .unavailable && unavailable.shouldShowStandbyPill && !unavailable.prefersDirectAuthorizationRequest && unavailable.standbyPillText != nil)

        let authorized = HeartRateAccessCheckState.resolve(
            isHealthDataAvailable: true,
            requestStatusResult: .success(.unnecessary),
            workoutAuthorizationStatus: .sharingAuthorized
        )
        #expect(authorized == .authorized && !authorized.shouldShowStandbyPill && authorized.standbyPillText == nil)

        let requestable = HeartRateAccessCheckState.resolve(
            isHealthDataAvailable: true,
            requestStatusResult: .success(.shouldRequest),
            workoutAuthorizationStatus: .notDetermined
        )
        #expect(requestable == .needsAuthorizationRequest && requestable.shouldShowStandbyPill && requestable.prefersDirectAuthorizationRequest && requestable.standbyPillText != nil)

        let denied = HeartRateAccessCheckState.resolve(
            isHealthDataAvailable: true,
            requestStatusResult: .success(.unnecessary),
            workoutAuthorizationStatus: .sharingDenied
        )
        #expect(denied == .denied && denied.shouldShowStandbyPill && !denied.prefersDirectAuthorizationRequest && denied.standbyPillText != nil)

        let entitlementError = NSError(
            domain: "com.apple.healthkit",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Missing com.apple.developer.healthkit entitlement."]
        )
        let missingEntitlement = HeartRateAccessCheckState.resolve(
            isHealthDataAvailable: true,
            requestStatusResult: .failure(entitlementError),
            workoutAuthorizationStatus: .notDetermined
        )
        #expect(missingEntitlement == .missingEntitlement && missingEntitlement.shouldShowStandbyPill && !missingEntitlement.prefersDirectAuthorizationRequest && missingEntitlement.standbyPillText != nil)

        // 2. Actor 服务注入集成验证（支持无真机 HealthKit 环境的确定性测试）
        let serviceEntitlementStripped = HealthKitWorkoutService(
            availabilityCheck: { true },
            authorizationStatusOverride: { _ in .notDetermined },
            requestStatusCheckOverride: { throw entitlementError }
        )
        #expect(await serviceEntitlementStripped.checkHeartRateAccessState() == .missingEntitlement)

        let serviceAuthorized = HealthKitWorkoutService(
            availabilityCheck: { true },
            authorizationStatusOverride: { _ in .sharingAuthorized },
            requestStatusCheckOverride: { .unnecessary }
        )
        #expect(await serviceAuthorized.checkHeartRateAccessState() == .authorized)

        let serviceShouldRequest = HealthKitWorkoutService(
            availabilityCheck: { true },
            authorizationStatusOverride: { _ in .notDetermined },
            requestStatusCheckOverride: { .shouldRequest }
        )
        #expect(await serviceShouldRequest.checkHeartRateAccessState() == .needsAuthorizationRequest)
    }
}

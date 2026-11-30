//
//  WorkoutRouteAndHealthKitServiceTests.swift
//  VeloProTests
//

import CoreLocation
import Foundation
import HealthKit
import Synchronization
import Testing
@testable import VeloPro

@Suite("锻炼路线批处理转换与 HealthKit 服务安全降级")
struct WorkoutRouteAndHealthKitServiceTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeTrackPoint(
        offsetSeconds: TimeInterval,
        latitude: Double = 31.2304,
        longitude: Double = 121.4737,
        altitude: Double = 18.5,
        horizontalAccuracy: Double = 5.0,
        speed: Double = 7.5
    ) -> TrackPoint {
        TrackPoint(
            timestamp: baseDate.addingTimeInterval(offsetSeconds),
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            horizontalAccuracy: horizontalAccuracy,
            speed: speed,
            heartRate: 152,
            estimatedPower: 210,
            grade: 1.2,
            distanceFromStart: offsetSeconds * speed
        )
    }

    // MARK: - TrackPoint -> CLLocation 与分批逻辑

    @Test("TrackPoint 转换为 CLLocation 保留坐标、海拔、精度、速度与时间戳，并过滤非法点与按时间排序去重")
    func convertsFiltersSortsAndDeduplicatesTrackPoints() {
        let validEarly = makeTrackPoint(
            offsetSeconds: 2,
            latitude: 31.2305,
            longitude: 121.4738,
            altitude: 22.0,
            horizontalAccuracy: 4.5,
            speed: 8.2
        )
        let validEarlier = makeTrackPoint(
            offsetSeconds: 1,
            latitude: 31.2304,
            longitude: 121.4737,
            altitude: 20.5,
            horizontalAccuracy: 6.0,
            speed: 7.8
        )
        // 同时间戳但水平精度更差的重复点应被丢弃
        let duplicateWorseAccuracy = makeTrackPoint(
            offsetSeconds: 2,
            latitude: 31.2399,
            longitude: 121.4799,
            altitude: 99.0,
            horizontalAccuracy: 15.0,
            speed: 5.0
        )
        // 各类非法点
        let invalidLatitude = makeTrackPoint(offsetSeconds: 3, latitude: 95.0, longitude: 121.47)
        let invalidLongitude = makeTrackPoint(offsetSeconds: 4, latitude: 31.23, longitude: -181.0)
        let nanCoordinate = makeTrackPoint(offsetSeconds: 5, latitude: .nan, longitude: 121.47)
        let negativeAccuracy = makeTrackPoint(offsetSeconds: 6, horizontalAccuracy: -1.0)
        let poorAccuracy = makeTrackPoint(offsetSeconds: 7, horizontalAccuracy: 80.0)
        // 负速度和 NaN 海拔应安全降级为 -1 / 无效垂直精度，而非整点丢弃
        let validWithMissingSpeedAndAlt = makeTrackPoint(
            offsetSeconds: 8,
            altitude: .nan,
            horizontalAccuracy: 8.0,
            speed: -3.0
        )

        let locations = WorkoutRouteBatchConverter.makeLocations(
            from: [
                validEarly,
                duplicateWorseAccuracy,
                invalidLatitude,
                invalidLongitude,
                nanCoordinate,
                negativeAccuracy,
                poorAccuracy,
                validEarlier,
                validWithMissingSpeedAndAlt,
            ]
        )

        #expect(locations.count == 3)
        // 验证严格按时间戳升序
        #expect(locations[0].timestamp == baseDate.addingTimeInterval(1))
        #expect(locations[1].timestamp == baseDate.addingTimeInterval(2))
        #expect(locations[2].timestamp == baseDate.addingTimeInterval(8))

        // 验证同时间戳保留更高精度点，且关键字段保真
        #expect(abs(locations[1].coordinate.latitude - 31.2305) < 1e-7)
        #expect(abs(locations[1].coordinate.longitude - 121.4738) < 1e-7)
        #expect(locations[1].altitude == 22.0)
        #expect(locations[1].horizontalAccuracy == 4.5)
        #expect(locations[1].verticalAccuracy > 0)
        #expect(locations[1].speed == 8.2)

        // 验证缺失速度与非有限海拔的安全降级
        #expect(locations[2].speed == -1)
        #expect(locations[2].verticalAccuracy == -1)
    }

    @Test("按 500 点默认批次准确切分不同规模的路线数组")
    func chunksTrackPointsInto500PointBatches() {
        #expect(WorkoutRouteBatchConverter.makeLocationBatches(from: []).isEmpty)

        let singleBatch = WorkoutRouteBatchConverter.makeLocationBatches(
            from: [makeTrackPoint(offsetSeconds: 0)]
        )
        #expect(singleBatch.count == 1)
        #expect(singleBatch[0].count == 1)

        // 恰好 500 个点 -> 1 批（500）
        let exact500 = (0..<500).map { idx in
            makeTrackPoint(
                offsetSeconds: Double(idx),
                latitude: 31.2304 + Double(idx) * 0.00001
            )
        }
        let exactBatches = WorkoutRouteBatchConverter.makeLocationBatches(from: exact500)
        #expect(exactBatches.count == 1)
        #expect(exactBatches[0].count == 500)

        // 1234 个点 -> 3 批（500, 500, 234）且全局顺序连续无丢失
        let largeTrack = (0..<1234).map { idx in
            makeTrackPoint(
                offsetSeconds: Double(idx),
                latitude: 31.2304 + Double(idx) * 0.00001
            )
        }
        let largeBatches = WorkoutRouteBatchConverter.makeLocationBatches(from: largeTrack)
        #expect(largeBatches.count == 3)
        #expect(largeBatches.map(\.count) == [500, 500, 234])
        #expect(largeBatches[0].first?.timestamp == baseDate)
        #expect(largeBatches[0].last?.timestamp == baseDate.addingTimeInterval(499))
        #expect(largeBatches[1].first?.timestamp == baseDate.addingTimeInterval(500))
        #expect(largeBatches[2].last?.timestamp == baseDate.addingTimeInterval(1233))
    }

    @Test("路线批处理写入按序提交全部批次，中途失败时自动调用 discard 防止脏路线残留")
    func writesBatchesInOrderAndDiscardsOnFailure() async throws {
        struct WriteRecorder: Sendable {
            var insertedBatchSizes: [Int] = []
            var finishedCount: Int = 0
            var discardedCount: Int = 0
        }

        enum StubRouteError: Error, Equatable {
            case diskFull
        }

        let points = (0..<1050).map { idx in
            makeTrackPoint(offsetSeconds: Double(idx))
        }
        let batches = WorkoutRouteBatchConverter.makeLocationBatches(from: points)

        // 场景一：正常写入全部 3 批并 finishRoute
        let successState = Mutex(WriteRecorder())
        let wroteAny = try await WorkoutRouteBatchConverter.writeBatches(
            batches,
            insertBatch: { batch in
                successState.withLock { $0.insertedBatchSizes.append(batch.count) }
            },
            finishRoute: {
                successState.withLock { $0.finishedCount += 1 }
            },
            discardRoute: {
                successState.withLock { $0.discardedCount += 1 }
            }
        )

        let successSnapshot = successState.withLock { $0 }
        #expect(wroteAny)
        #expect(successSnapshot.insertedBatchSizes == [500, 500, 50])
        #expect(successSnapshot.finishedCount == 1)
        #expect(successSnapshot.discardedCount == 0)

        // 场景二：空批次短路返回 false，不触发 finish 或 discard
        let emptyState = Mutex(WriteRecorder())
        let wroteEmpty = try await WorkoutRouteBatchConverter.writeBatches(
            [],
            insertBatch: { batch in
                emptyState.withLock { $0.insertedBatchSizes.append(batch.count) }
            },
            finishRoute: {
                emptyState.withLock { $0.finishedCount += 1 }
            },
            discardRoute: {
                emptyState.withLock { $0.discardedCount += 1 }
            }
        )
        let emptySnapshot = emptyState.withLock { $0 }
        #expect(!wroteEmpty)
        #expect(emptySnapshot.insertedBatchSizes.isEmpty)
        #expect(emptySnapshot.finishedCount == 0)
        #expect(emptySnapshot.discardedCount == 0)

        // 场景三：第 2 批写入失败时立即触发 discardRoute 并向上抛出错误
        let failureState = Mutex(WriteRecorder())
        await #expect(throws: StubRouteError.diskFull) {
            _ = try await WorkoutRouteBatchConverter.writeBatches(
                batches,
                insertBatch: { batch in
                    let attempt = failureState.withLock { state -> Int in
                        state.insertedBatchSizes.append(batch.count)
                        return state.insertedBatchSizes.count
                    }
                    if attempt == 2 {
                        throw StubRouteError.diskFull
                    }
                },
                finishRoute: {
                    failureState.withLock { $0.finishedCount += 1 }
                },
                discardRoute: {
                    failureState.withLock { $0.discardedCount += 1 }
                }
            )
        }
        let failureSnapshot = failureState.withLock { $0 }
        #expect(failureSnapshot.insertedBatchSizes == [500, 500])
        #expect(failureSnapshot.finishedCount == 0)
        #expect(failureSnapshot.discardedCount == 1)
    }

    // MARK: - HealthKit 权限集合、指标提取与优雅降级

    @Test("HealthKit 读写权限清单完整包含心率、训练后1分钟心率恢复、活跃千卡、骑行距离、可选体重与出生日期、体能训练与路线")
    func verifiesHealthKitReadAndShareAuthorizationTypes() {
        let readWithBodyMass = HealthKitAuthorizationTypes.readTypes(includeBodyMass: true)
        #expect(readWithBodyMass.contains(HKWorkoutType.workoutType()))
        #expect(readWithBodyMass.contains(HKSeriesType.workoutRoute()))
        #expect(readWithBodyMass.contains(HKQuantityType(.heartRate)))
        #expect(readWithBodyMass.contains(HKQuantityType(.restingHeartRate)))
        #expect(readWithBodyMass.contains(HKQuantityType(.heartRateRecoveryOneMinute)))
        #expect(readWithBodyMass.contains(HKQuantityType(.activeEnergyBurned)))
        #expect(readWithBodyMass.contains(HKQuantityType(.distanceCycling)))
        #expect(readWithBodyMass.contains(HKQuantityType(.bodyMass)))
        #expect(readWithBodyMass.contains(HKCharacteristicType(.dateOfBirth)))
        #expect(readWithBodyMass.count == 9)

        let readWithoutBodyMass = HealthKitAuthorizationTypes.readTypes(includeBodyMass: false)
        #expect(readWithoutBodyMass.contains(HKWorkoutType.workoutType()))
        #expect(readWithoutBodyMass.contains(HKSeriesType.workoutRoute()))
        #expect(readWithoutBodyMass.contains(HKQuantityType(.restingHeartRate)))
        #expect(readWithoutBodyMass.contains(HKQuantityType(.heartRateRecoveryOneMinute)))
        #expect(!readWithoutBodyMass.contains(HKQuantityType(.bodyMass)))
        #expect(!readWithoutBodyMass.contains(HKCharacteristicType(.dateOfBirth)))
        #expect(readWithoutBodyMass.count == 7)

        let shareTypes = HealthKitAuthorizationTypes.shareTypes
        #expect(shareTypes.contains(HKWorkoutType.workoutType()))
        #expect(shareTypes.contains(HKSeriesType.workoutRoute()))
        #expect(shareTypes.contains(HKQuantityType(.activeEnergyBurned)))
        #expect(shareTypes.contains(HKQuantityType(.distanceCycling)))
        #expect(shareTypes.count == 4)
    }

    @Test("PostWorkoutHeartRateRecovery 支持官方回落、0~35s/50~85s 确定性回退计算及无数据返回 nil")
    func computesPostWorkoutHeartRateRecoveryAndHandlesFallbacks() async {
        let endDate = baseDate

        // 1. 窗口内无有效心率样本（或仅窗口外样本）应返回 nil
        #expect(PostWorkoutHeartRateRecovery.build(endDate: endDate, rawSamples: []) == nil)
        #expect(
            PostWorkoutHeartRateRecovery.build(
                endDate: endDate,
                rawSamples: [
                    (endDate.addingTimeInterval(-10), 140),
                    (endDate.addingTimeInterval(185), 100),
                ],
                officialOneMinuteDropBpm: 24
            ) == nil
        )

        // 2. 官方 heartRateRecoveryOneMinute 优先采信，并正确分级
        let officialRecovery = PostWorkoutHeartRateRecovery.build(
            endDate: endDate,
            rawSamples: [
                (endDate.addingTimeInterval(5), 139),
                (endDate.addingTimeInterval(62), 118),
                (endDate.addingTimeInterval(175), 108),
            ],
            officialOneMinuteDropBpm: 25.2
        )
        #expect(officialRecovery != nil)
        #expect(officialRecovery?.isOfficialOneMinuteMetric == true)
        #expect(officialRecovery?.oneMinuteDropBpm == 25)
        #expect(officialRecovery?.recoveryStatus == .fast)
        #expect(officialRecovery?.recoveryStatus?.displayName == "恢复较快")
        #expect(officialRecovery?.startHeartRate == 139)
        #expect(officialRecovery?.endHeartRate == 108)
        #expect(officialRecovery?.peakHeartRate == 139)

        // 3. 系统暂无聚合值时，自动按 0~35s 与 50~85s（最接近 60s）确定性计算 oneMinuteDropBpm
        let computedNormal = PostWorkoutHeartRateRecovery.build(
            endDate: endDate,
            rawSamples: [
                (endDate.addingTimeInterval(8), 142),
                (endDate.addingTimeInterval(30), 135),
                (endDate.addingTimeInterval(52), 125),
                (endDate.addingTimeInterval(61), 118), // 最接近 60s
                (endDate.addingTimeInterval(160), 104),
            ],
            officialOneMinuteDropBpm: nil
        )
        #expect(computedNormal != nil)
        #expect(computedNormal?.isOfficialOneMinuteMetric == false)
        #expect(computedNormal?.oneMinuteDropBpm == 24)
        #expect(computedNormal?.recoveryStatus == .normal)
        #expect(computedNormal?.recoveryStatus?.displayName == "恢复正常")

        // 4. 回落 < 12 判定为恢复偏慢；若 1 分钟后心率反升则钳位为 0
        let computedSlow = PostWorkoutHeartRateRecovery.build(
            endDate: endDate,
            rawSamples: [
                (endDate.addingTimeInterval(10), 120),
                (endDate.addingTimeInterval(60), 124),
                (endDate.addingTimeInterval(150), 115),
            ]
        )
        #expect(computedSlow?.oneMinuteDropBpm == 0)
        #expect(computedSlow?.recoveryStatus == .slow)
        #expect(computedSlow?.recoveryStatus?.displayName == "恢复偏慢")

        // 5. 缺少 50~85s 样本时，保留曲线但 oneMinuteDropBpm 为 nil
        let partialRecovery = PostWorkoutHeartRateRecovery.build(
            endDate: endDate,
            rawSamples: [
                (endDate.addingTimeInterval(12), 136),
                (endDate.addingTimeInterval(140), 102),
            ]
        )
        #expect(partialRecovery != nil)
        #expect(partialRecovery?.oneMinuteDropBpm == nil)
        #expect(partialRecovery?.recoveryStatus == nil)

        // 6. HealthKit 不可用时 fetchPostWorkoutHeartRateRecovery 安全返回 nil
        let unavailableService = HealthKitWorkoutService(availabilityCheck: { false })
        let fetched = await unavailableService.fetchPostWorkoutHeartRateRecovery(endDate: endDate)
        #expect(fetched == nil)
    }

    @Test("HealthKit 身体档案自动按 Tanaka 公式推算最大心率并同步静息心率（无数据时回退默认值）")
    @MainActor
    func derivesMaxHeartRateAndAppliesBodyProfileSafely() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let referenceDate = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22))!
        let dob = DateComponents(year: 1996, month: 5, day: 10)

        let age = HealthKitBodyProfile.age(from: dob, referenceDate: referenceDate, calendar: calendar)
        #expect(age == 30)

        // Tanaka: round(208 - 0.7 * 30) = 187
        let profile = HealthKitBodyProfile(bodyMassKg: 66.5, ageYears: age, restingHeartRate: 52)
        #expect(profile.estimatedMaxHeartRate == 187)

        // Tanaka: round(208 - 0.7 * 25) = round(190.5) = 191
        let youngerProfile = HealthKitBodyProfile(bodyMassKg: 64.0, ageYears: 25)
        #expect(youngerProfile.estimatedMaxHeartRate == 191)

        // Tanaka 下限钳位 140
        let olderProfile = HealthKitBodyProfile(bodyMassKg: 65.0, ageYears: 105)
        #expect(olderProfile.estimatedMaxHeartRate == 140)

        let emptyProfile = HealthKitBodyProfile.empty
        #expect(emptyProfile.estimatedMaxHeartRate == nil)
        #expect(emptyProfile.restingHeartRate == nil)

        // 验证 RideSettingsStore 自动应用并在用户自定义体重后不覆盖手动值
        let suiteName = "com.aaron.VeloPro.tests.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let store = RideSettingsStore(userDefaults: testDefaults)
        #expect(store.settings.riderWeightKg == 70.0)
        #expect(store.settings.maxHeartRate == 190)
        #expect(store.settings.restingHeartRate == 60)

        store.applyHealthKitBodyProfile(youngerProfile)
        #expect(store.settings.riderWeightKg == 64.0)
        #expect(store.settings.maxHeartRate == 191)
        #expect(store.settings.restingHeartRate == 60)

        store.settings.riderWeightKg = 68.0
        store.settings.hasCustomRiderWeight = true
        store.applyHealthKitBodyProfile(HealthKitBodyProfile(bodyMassKg: 75.0, ageYears: 32, restingHeartRate: 54))
        #expect(store.settings.riderWeightKg == 68.0)
        // Tanaka: round(208 - 0.7 * 32) = round(185.6) = 186
        #expect(store.settings.maxHeartRate == 186)
        #expect(store.settings.restingHeartRate == 54)
    }

    @Test("宿主应用 Info.plist 包含非空的 HealthKit 读取与写入隐私说明")
    func verifiesHealthKitPrivacyUsageDescriptionsInHostBundle() {
        let info = Bundle.main.infoDictionary ?? [:]
        let shareDescription = info["NSHealthShareUsageDescription"] as? String
        let updateDescription = info["NSHealthUpdateUsageDescription"] as? String

        #expect(shareDescription?.isEmpty == false)
        #expect(updateDescription?.isEmpty == false)
    }

    @Test("HealthKitMetricsExtractor 准确提取心率与活跃千卡并屏蔽重复心率回调")
    func extractsWorkoutMetricsAndDeduplicatesHeartRateCallbacks() {
        let t1 = baseDate.addingTimeInterval(10)
        let t2 = baseDate.addingTimeInterval(15)
        let t3 = baseDate.addingTimeInterval(20)

        // 心率 + 活跃千卡同时到达
        let first = HealthKitMetricsExtractor.extractSample(
            heartRateBPM: 154.6,
            heartRateIntervalEnd: t1,
            activeCaloriesKcal: 85.4,
            activeCaloriesIntervalEnd: t1,
            fallbackTimestamp: t1,
            lastEmittedHeartRateTimestamp: nil
        )
        #expect(first.sample == WorkoutMetricsSample(timestamp: t1, heartRate: 155, activeCalories: 85.4))
        #expect(first.updatedHeartRateTimestamp == t1)

        // 重复的旧心率时间戳仅伴随新千卡 -> 心率应被去重为 nil，千卡正常更新
        let duplicateHRWithEnergy = HealthKitMetricsExtractor.extractSample(
            heartRateBPM: 154.6,
            heartRateIntervalEnd: t1,
            activeCaloriesKcal: 92.0,
            activeCaloriesIntervalEnd: t2,
            fallbackTimestamp: t2,
            lastEmittedHeartRateTimestamp: first.updatedHeartRateTimestamp
        )
        #expect(duplicateHRWithEnergy.sample == WorkoutMetricsSample(timestamp: t2, heartRate: nil, activeCalories: 92.0))
        #expect(duplicateHRWithEnergy.updatedHeartRateTimestamp == t1)

        // 仅重复心率、无新千卡 -> 返回 nil
        let pureDuplicateHR = HealthKitMetricsExtractor.extractSample(
            heartRateBPM: 154.6,
            heartRateIntervalEnd: t1,
            activeCaloriesKcal: nil,
            activeCaloriesIntervalEnd: nil,
            fallbackTimestamp: t2,
            lastEmittedHeartRateTimestamp: first.updatedHeartRateTimestamp
        )
        #expect(pureDuplicateHR.sample == nil)

        // 新心率样本到达 -> 正常发出并更新时间戳
        let freshHR = HealthKitMetricsExtractor.extractSample(
            heartRateBPM: 162.2,
            heartRateIntervalEnd: t3,
            activeCaloriesKcal: nil,
            activeCaloriesIntervalEnd: nil,
            fallbackTimestamp: t3,
            lastEmittedHeartRateTimestamp: duplicateHRWithEnergy.updatedHeartRateTimestamp
        )
        #expect(freshHR.sample == WorkoutMetricsSample(timestamp: t3, heartRate: 162, activeCalories: nil))
        #expect(freshHR.updatedHeartRateTimestamp == t3)
    }

    @Test("设备不支持 HealthKit 或拒绝授权时全生命周期优雅降级，绝不崩溃")
    func degradesGracefullyWhenHealthKitUnavailableOrDenied() async throws {
        // 场景一：设备不支持 HealthKit
        let unavailableService = HealthKitWorkoutService(
            availabilityCheck: { false }
        )
        #expect(!unavailableService.isHealthDataAvailable)
        let unavailableAuth = try await unavailableService.requestAuthorization()
        #expect(!unavailableAuth)

        let protocolRef: any HeartRateWorkoutServiceProtocol = unavailableService
        let stream = try await protocolRef.startOutdoorCyclingWorkout(startDate: baseDate)
        var receivedSamples: [WorkoutMetricsSample] = []
        for await sample in stream {
            receivedSamples.append(sample)
        }
        #expect(receivedSamples.isEmpty)
        #expect(await unavailableService.sessionState == .degraded(.healthDataUnavailable))

        try await protocolRef.pauseWorkout()
        try await protocolRef.resumeWorkout()
        let savedUUID = try await protocolRef.finishAndSave(
            endDate: baseDate.addingTimeInterval(600),
            trackPoints: [makeTrackPoint(offsetSeconds: 0), makeTrackPoint(offsetSeconds: 10)]
        )
        #expect(savedUUID == nil)
        #expect(await unavailableService.sessionState == .idle)
        await protocolRef.discardWorkout()

        // 场景二：设备支持但用户拒绝体能训练写入授权
        let deniedService = HealthKitWorkoutService(
            availabilityCheck: { true },
            authorizationStatusOverride: { _ in .sharingDenied }
        )
        let deniedAuth = try await deniedService.requestAuthorization()
        #expect(!deniedAuth)

        let deniedStream = try await deniedService.startOutdoorCyclingWorkout(startDate: baseDate)
        var deniedSamples: [WorkoutMetricsSample] = []
        for await sample in deniedStream {
            deniedSamples.append(sample)
        }
        #expect(deniedSamples.isEmpty)
        #expect(await deniedService.sessionState == .degraded(.authorizationDenied))

        try await deniedService.pauseWorkout()
        try await deniedService.resumeWorkout()
        let deniedUUID = try await deniedService.finishWorkout(
            endDate: baseDate.addingTimeInterval(300),
            routeLocations: []
        )
        #expect(deniedUUID == nil)
        await deniedService.discardWorkout()
        #expect(await deniedService.sessionState == .idle)

        // 场景三：未启动会话（idle）下调用暂停/恢复/结束/放弃均为安全空操作
        let idleService = HealthKitWorkoutService(availabilityCheck: { false })
        try await idleService.pauseWorkout()
        try await idleService.resumeWorkout()
        let idleUUID = try await idleService.finishWorkout(endDate: baseDate, routeLocations: [])
        #expect(idleUUID == nil)
        await idleService.discardWorkout()
        #expect(await idleService.sessionState == .idle)
        #expect(await idleService.currentHeartRateSessionStatus() == .idle)
    }

    // MARK: - 四重高可靠心率加固单元测试

    @Test("双通道去重合并器支持 Builder 与 AnchoredQuery 协同喂流、UUID 重放拦截与跨通道同拍合并")
    func deduplicatesAndMergesDualChannelHeartRateSamples() {
        var dedup = HeartRateDualChannelDeduplicator(
            sessionStartDate: baseDate,
            startToleranceSeconds: 2.0,
            maxTrackedUUIDs: 64
        )

        // 1. 开骑前旧样本、用户手动录入样本、越界样本一律丢弃
        #expect(
            dedup.accept(
                uuid: UUID(),
                bpm: 130,
                timestamp: baseDate.addingTimeInterval(-10),
                channel: .anchoredObjectQuery
            ) == nil
        )
        #expect(
            dedup.accept(
                uuid: UUID(),
                bpm: 140,
                timestamp: baseDate.addingTimeInterval(5),
                channel: .anchoredObjectQuery,
                wasUserEntered: true
            ) == nil
        )
        #expect(
            dedup.accept(
                uuid: UUID(),
                bpm: 12,
                timestamp: baseDate.addingTimeInterval(5),
                channel: .liveWorkoutBuilder
            ) == nil
        )
        #expect(
            dedup.accept(
                uuid: UUID(),
                bpm: 280,
                timestamp: baseDate.addingTimeInterval(5),
                channel: .anchoredObjectQuery
            ) == nil
        )

        // 2. Builder 首拍到达 -> 正常放行
        let t1 = baseDate.addingTimeInterval(5)
        let first = dedup.accept(
            uuid: nil,
            bpm: 148.4,
            timestamp: t1,
            channel: .liveWorkoutBuilder
        )
        #expect(first == WorkoutMetricsSample(timestamp: t1, heartRate: 148, activeCalories: nil))

        // 3. AnchoredQuery 在 0.3s 后推来同拍回波（同 BPM 且时间差 <= 0.5s）-> 去重并记录 UUID
        let echoUUID = UUID()
        #expect(
            dedup.accept(
                uuid: echoUUID,
                bpm: 148.1,
                timestamp: t1.addingTimeInterval(0.3),
                channel: .anchoredObjectQuery
            ) == nil
        )
        #expect(dedup.hasSeen(uuid: echoUUID))

        // 4. 模拟 Builder 静默停摆：AnchoredQuery 独立推送新样本 -> 正常放行
        let t2 = baseDate.addingTimeInterval(10)
        let queryUUID = UUID()
        let second = dedup.accept(
            uuid: queryUUID,
            bpm: 156.6,
            timestamp: t2,
            channel: .anchoredObjectQuery
        )
        #expect(second == WorkoutMetricsSample(timestamp: t2, heartRate: 157, activeCalories: nil))

        // 5. 模拟查询重启重放相同 UUID（即使时间戳前进也必须按 UUID 拦截）
        #expect(
            dedup.accept(
                uuid: queryUUID,
                bpm: 157.0,
                timestamp: t2.addingTimeInterval(3),
                channel: .anchoredObjectQuery
            ) == nil
        )

        // 6. Builder 同时间戳回波被拦截，随后 Builder 恢复新拍正常放行
        #expect(
            dedup.accept(
                uuid: nil,
                bpm: 157.0,
                timestamp: t2,
                channel: .liveWorkoutBuilder
            ) == nil
        )
        let t3 = baseDate.addingTimeInterval(15)
        let third = dedup.accept(
            uuid: nil,
            bpm: 163.0,
            timestamp: t3,
            channel: .liveWorkoutBuilder
        )
        #expect(third == WorkoutMetricsSample(timestamp: t3, heartRate: 163, activeCalories: nil))
        #expect(dedup.emittedCount == 3)
        #expect(dedup.builderAcceptedCount == 2)
        #expect(dedup.anchoredQueryAcceptedCount == 1)
    }

    @Test("僵尸会话清理与启动失败延迟重试协调器：首次失败自动清理重试自愈，双次失败转 unavailable，中途取消安全中止")
    func cleansUpZombieSessionsAndRetriesStartupSafely() async {
        enum StubStartupError: LocalizedError {
            case transientFailure
            case persistentFailure

            var errorDescription: String? {
                switch self {
                case .transientFailure: "transient session conflict"
                case .persistentFailure: "healthd unavailable"
                }
            }
        }

        // 场景一：首次启动因残留会话冲突失败，清理后延迟重试一次成功自愈
        let recoveryCounters = Mutex<(cleanups: Int, attempts: Int)>((0, 0))
        let recoveredOutcome = await HealthKitSessionStartupCoordinator.startWithRetry(
            retryDelay: .milliseconds(10),
            maxAttempts: 2,
            cleanupBeforeAttempt: {
                recoveryCounters.withLock { $0.cleanups += 1 }
            },
            attemptStart: { attempt in
                recoveryCounters.withLock { $0.attempts += 1 }
                if attempt == 1 {
                    throw StubStartupError.transientFailure
                }
                return "recovered-session"
            }
        )
        let recoveredStats = recoveryCounters.withLock { $0 }
        #expect(recoveredOutcome.resource == "recovered-session")
        #expect(recoveredOutcome.status == .active)
        #expect(recoveredOutcome.attempts == 2)
        #expect(recoveredOutcome.lastErrorDescription == nil)
        #expect(recoveredStats.attempts == 2)
        // attempt1 前清理 + attempt1 失败后清理 + attempt2 前清理 = 3 次
        #expect(recoveredStats.cleanups == 3)

        // 场景二：连续两次均失败 -> 明确输出 .unavailable(reason) 且清理残留
        let failCounters = Mutex<(cleanups: Int, attempts: Int)>((0, 0))
        let failedOutcome = await HealthKitSessionStartupCoordinator.startWithRetry(
            retryDelay: .milliseconds(10),
            maxAttempts: 2,
            cleanupBeforeAttempt: {
                failCounters.withLock { $0.cleanups += 1 }
            },
            attemptStart: { _ -> String in
                failCounters.withLock { $0.attempts += 1 }
                throw StubStartupError.persistentFailure
            }
        )
        let failedStats = failCounters.withLock { $0 }
        #expect(failedOutcome.resource == nil)
        #expect(failedOutcome.status == .unavailable("healthd unavailable"))
        #expect(failedOutcome.attempts == 2)
        #expect(failedStats.cleanups == 4)

        // 场景三：等待重试期间会话已被外部舍弃 -> 不发起第二次启动且状态复位为 .idle
        let cancelledFlag = Mutex(false)
        let cancelledAttempts = Mutex(0)
        let cancelledOutcome = await HealthKitSessionStartupCoordinator.startWithRetry(
            retryDelay: .milliseconds(10),
            maxAttempts: 2,
            isStillCurrent: {
                !cancelledFlag.withLock { $0 }
            },
            cleanupBeforeAttempt: {},
            attemptStart: { _ -> String in
                cancelledAttempts.withLock { $0 += 1 }
                cancelledFlag.withLock { $0 = true }
                throw StubStartupError.transientFailure
            }
        )
        #expect(cancelledOutcome.resource == nil)
        #expect(cancelledOutcome.status == .idle)
        #expect(cancelledAttempts.withLock { $0 } == 1)
    }

    @Test("骑行中心率 15 秒默认断流看门狗在持续无信号或断流满 15 秒时静默触发唤醒且具备防抖冷却")
    func triggersSingleWatchdogWakeupAfterDefaultFifteenSecondsWithoutHeartRate() {
        #expect(HeartRateStallWatchdog.defaultStallThresholdSeconds == 15.0)

        var watchdog = HeartRateStallWatchdog()

        // 1. 暂停态不累计断流时长
        for sec in 1...25 {
            let fired = watchdog.evaluate(
                rideState: .autoPaused,
                dt: 1.0,
                now: baseDate.addingTimeInterval(Double(sec)),
                lastHeartRateTimestamp: nil
            )
            #expect(!fired)
        }
        #expect(watchdog.wakeupAttemptCount == 0)

        // 2. 骑行态前 14 秒不触发，第 15 秒精确触发 1 次，随后不重复刷屏
        var triggerSeconds: [Int] = []
        for sec in 1...30 {
            let fired = watchdog.evaluate(
                rideState: .riding,
                dt: 1.0,
                now: baseDate.addingTimeInterval(Double(sec)),
                lastHeartRateTimestamp: nil
            )
            if fired {
                triggerSeconds.append(sec)
            }
        }
        #expect(triggerSeconds == [15])
        #expect(watchdog.wakeupAttemptCount == 1)

        // 3. 收到新心率后清零当前断流计数；在冷却期内再次断流不触发，超过冷却期后可再次唤醒
        let recoveredTime = baseDate.addingTimeInterval(35)
        watchdog.recordHeartRateReceived()
        #expect(watchdog.ridingDurationWithoutSignal == 0)

        var secondTriggerAt: Int?
        for offset in 1...20 {
            let now = baseDate.addingTimeInterval(90 + Double(offset))
            if watchdog.evaluate(
                rideState: .riding,
                dt: 1.0,
                now: now,
                lastHeartRateTimestamp: recoveredTime
            ) {
                secondTriggerAt = 90 + offset
            }
        }
        #expect(secondTriggerAt == 105)
        #expect(watchdog.wakeupAttemptCount == 2)
    }

    @Test("结算前终极补捞处理器在全程 0 心率时自动补齐轨迹点心率、均/最大心率与 HRR 五区间，已有心率则跳过")
    func backfillsZeroHeartRateRideTrackPointsAndStatistics() {
        let settings = RideSettings(maxHeartRate: 190, restingHeartRate: 60)

        let zeroHRPoints: [TrackPoint] = (0..<120).map { sec in
            TrackPoint(
                timestamp: baseDate.addingTimeInterval(Double(sec)),
                latitude: 31.2304 + Double(sec) * 0.00005,
                longitude: 121.4737,
                altitude: 15.0,
                horizontalAccuracy: 5.0,
                speed: 7.0,
                heartRate: nil,
                estimatedPower: 160.0,
                grade: 0.0,
                distanceFromStart: Double(sec) * 7.0
            )
        }

        // 已有心率时不需要补捞
        #expect(
            !RideHeartRateBackfillProcessor.needsBackfill(
                averageHeartRate: 145,
                maxHeartRate: 168,
                trackPoints: zeroHRPoints
            )
        )
        #expect(
            RideHeartRateBackfillProcessor.needsBackfill(
                averageHeartRate: nil,
                maxHeartRate: nil,
                trackPoints: zeroHRPoints
            )
        )

        // 构造带重复 UUID 与孤立单点光学毛刺的 HealthKit 心率样本（覆盖 0~120s）
        let duplicateID = UUID()
        let rawSamples: [HeartRateRawSample] = [
            HeartRateRawSample(uuid: duplicateID, timestamp: baseDate.addingTimeInterval(5), bpm: 138),
            HeartRateRawSample(uuid: duplicateID, timestamp: baseDate.addingTimeInterval(5), bpm: 138),
            HeartRateRawSample(uuid: UUID(), timestamp: baseDate.addingTimeInterval(25), bpm: 146),
            // 孤立单点毛刺 210 bpm（应被 despikeSamples 滤除，不拉爆最大心率）
            HeartRateRawSample(uuid: UUID(), timestamp: baseDate.addingTimeInterval(35), bpm: 210),
            HeartRateRawSample(uuid: UUID(), timestamp: baseDate.addingTimeInterval(45), bpm: 150),
            HeartRateRawSample(uuid: UUID(), timestamp: baseDate.addingTimeInterval(80), bpm: 162),
            HeartRateRawSample(uuid: UUID(), timestamp: baseDate.addingTimeInterval(115), bpm: 166),
        ]

        let result = RideHeartRateBackfillProcessor.applyBackfill(
            trackPoints: zeroHRPoints,
            rawSamples: rawSamples,
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(119),
            settings: settings
        )

        #expect(result.didBackfill)
        #expect(result.filledTrackPointCount == 120)
        #expect(result.trackPoints.count == 120)
        #expect(result.trackPoints.allSatisfy { ($0.heartRate ?? 0) >= 130 && ($0.heartRate ?? 0) <= 170 })
        #expect(result.averageHeartRate != nil)
        #expect(result.maxHeartRate != nil)
        if let avgHR = result.averageHeartRate, let maxHR = result.maxHeartRate {
            #expect((145...162).contains(avgHR))
            #expect(maxHR >= avgHR)
            #expect(maxHR <= 170) // 210 bpm 孤立毛刺已被剔除
        }
        let totalZoneDuration = HeartRateZoneAnalyzer.totalDuration(of: result.zoneSeconds)
        #expect(totalZoneDuration > 90.0)
    }

    @Test("无感秒连预热：默认双通道提前 5 秒回溯窗口、首次启动不阻塞清僵尸、预热接口在不可用/未授权时安全无副作用")
    func prewarmsSafelyAndUsesFiveSecondPreWindowWithoutBlockingFirstAttempt() async throws {
        // 1. 双通道默认回溯窗口为 startDate - 5s，能立即接住开骑前 4 秒内已产生的有效样本并拒绝 -6s 旧样本
        #expect(HealthKitWorkoutService.anchoredQueryPreWindowSeconds == 5.0)
        var dedup = HeartRateDualChannelDeduplicator(sessionStartDate: baseDate)
        #expect(
            dedup.accept(
                uuid: UUID(),
                bpm: 132,
                timestamp: baseDate.addingTimeInterval(-6.0),
                channel: .anchoredObjectQuery
            ) == nil
        )
        let preWindowSample = dedup.accept(
            uuid: UUID(),
            bpm: 136,
            timestamp: baseDate.addingTimeInterval(-4.5),
            channel: .anchoredObjectQuery
        )
        #expect(preWindowSample?.heartRate == 136)

        // 2. 启动协调器支持区分首启与重试清理，确保首启不阻塞僵尸清理而重试自动清理自愈
        enum StubError: Error { case busy }
        let orphanCleanups = Mutex(0)
        let outcome = await HealthKitSessionStartupCoordinator.startWithRetry(
            retryDelay: .milliseconds(5),
            maxAttempts: 2,
            cleanupBeforeAttempt: { attempt, isFailureCleanup in
                if isFailureCleanup || attempt > 1 {
                    orphanCleanups.withLock { $0 += 1 }
                }
            },
            attemptStart: { attempt in
                if attempt == 1 {
                    throw StubError.busy
                }
                return "ok"
            }
        )
        #expect(outcome.resource == "ok")
        #expect(outcome.attempts == 2)
        // attempt1 失败后清理 + attempt2 前清理 = 2 次（attempt1 首启前为 0 次）
        #expect(orphanCleanups.withLock { $0 } == 2)

        // 3. 后台静默预热在不支持或未授权设备上优雅空操作，不抛异常也不改变 idle 状态
        let unavailableService = HealthKitWorkoutService(availabilityCheck: { false })
        await unavailableService.prewarmAndCleanupOrphanedSessions()
        #expect(await unavailableService.isWorkoutAuthorized() == false)
        #expect(await unavailableService.sessionState == .idle)

        let deniedService = HealthKitWorkoutService(
            availabilityCheck: { true },
            authorizationStatusOverride: { _ in .sharingDenied }
        )
        await deniedService.prewarmAndCleanupOrphanedSessions()
        #expect(await deniedService.isWorkoutAuthorized() == false)
        #expect(await deniedService.sessionState == .idle)

        // 4. saveRecoveredWorkout 在不支持或未授权设备上优雅返回 nil，绝不抛错阻塞断点直存
        let recoveredStart = baseDate
        let recoveredEnd = baseDate.addingTimeInterval(300)
        let unavailableRecovered = try await unavailableService.saveRecoveredWorkout(
            startDate: recoveredStart,
            endDate: recoveredEnd,
            totalDistanceMeters: 2_000,
            activeCaloriesKcal: 65,
            trackPoints: [makeTrackPoint(offsetSeconds: 0), makeTrackPoint(offsetSeconds: 60)]
        )
        #expect(unavailableRecovered == nil)

        let deniedRecovered = try await deniedService.saveRecoveredWorkout(
            startDate: recoveredStart,
            endDate: recoveredEnd,
            totalDistanceMeters: 2_000,
            activeCaloriesKcal: 65,
            trackPoints: [makeTrackPoint(offsetSeconds: 0), makeTrackPoint(offsetSeconds: 60)]
        )
        #expect(deniedRecovered == nil)
    }

    @Test("0 心率终极补捞回填心率时完整保留每个 TrackPoint 的逐秒 cadence（含正值、0 RPM 滑行与 nil）")
    func heartRateBackfillPreservesTrackPointCadence() {
        let start = baseDate
        let end = start.addingTimeInterval(20)
        let originalPoints: [TrackPoint] = [
            TrackPoint(timestamp: start.addingTimeInterval(2), latitude: 31.2304, longitude: 121.4737, altitude: 12, horizontalAccuracy: 5, speed: 8.0, heartRate: nil, estimatedPower: 185, grade: 0.5, distanceFromStart: 16, cadence: 88),
            TrackPoint(timestamp: start.addingTimeInterval(8), latitude: 31.2308, longitude: 121.4737, altitude: 13, horizontalAccuracy: 5, speed: 8.2, heartRate: nil, estimatedPower: 0, grade: -1.0, distanceFromStart: 64, cadence: 0),
            TrackPoint(timestamp: start.addingTimeInterval(15), latitude: 31.2314, longitude: 121.4737, altitude: 14, horizontalAccuracy: 5, speed: 7.8, heartRate: nil, estimatedPower: 170, grade: 0.0, distanceFromStart: 120, cadence: nil),
            TrackPoint(timestamp: start.addingTimeInterval(19), latitude: 31.2318, longitude: 121.4737, altitude: 15, horizontalAccuracy: 5, speed: 8.5, heartRate: nil, estimatedPower: 205, grade: 1.0, distanceFromStart: 154, cadence: 94),
        ]

        let rawHRSamples: [HeartRateRawSample] = [
            HeartRateRawSample(uuid: UUID(), timestamp: start.addingTimeInterval(2), bpm: 142),
            HeartRateRawSample(uuid: UUID(), timestamp: start.addingTimeInterval(10), bpm: 154),
            HeartRateRawSample(uuid: UUID(), timestamp: start.addingTimeInterval(19), bpm: 162),
        ]

        let result = RideHeartRateBackfillProcessor.applyBackfill(
            trackPoints: originalPoints,
            rawSamples: rawHRSamples,
            startDate: start,
            endDate: end,
            settings: RideSettings(maxHeartRate: 190, restingHeartRate: 60)
        )

        #expect(result.didBackfill == true)
        #expect(result.filledTrackPointCount == 4)
        #expect(result.trackPoints.count == 4)
        #expect(result.trackPoints.allSatisfy { ($0.heartRate ?? 0) >= 140 })
        #expect(result.trackPoints.map(\.cadence) == [88, 0, nil, 94])
    }
}

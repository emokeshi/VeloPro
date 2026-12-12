//
//  HealthKitRideImportService.swift
//  VeloPro
//
//  Apple 健康（HealthKit）骑行记录无感自动导入服务：
//  - 静默查询与落盘 `HealthKitRideImportService`：仅在已授权时静默运行，绝不主动弹权限框
//  - 异常旧记录自动修复判定 `needsRepair` 与 HealthKit 后台查询辅助
//

import CoreLocation
import Foundation
import HealthKit
import SwiftData
import Synchronization

// MARK: - Apple 健康无感自动导入服务

/// 可测试的外部健康骑行抓取单元（生产路径由真实 `HKHealthStore` 懒加载路线、心率与踏频；测试路径可注入任意数量样本）。
nonisolated struct HealthKitExternalWorkoutBundle: Sendable {
    let snapshot: HealthKitExternalWorkoutSnapshot
    let loadLocations: @Sendable () async -> [CLLocation]
    let loadHeartRateSamples: @Sendable () async -> [(Date, Double)]
    let loadCadenceSamples: @Sendable () async -> [(Date, Double)]

    init(
        snapshot: HealthKitExternalWorkoutSnapshot,
        loadLocations: @escaping @Sendable () async -> [CLLocation],
        loadHeartRateSamples: @escaping @Sendable () async -> [(Date, Double)],
        loadCadenceSamples: @escaping @Sendable () async -> [(Date, Double)] = { [] }
    ) {
        self.snapshot = snapshot
        self.loadLocations = loadLocations
        self.loadHeartRateSamples = loadHeartRateSamples
        self.loadCadenceSamples = loadCadenceSamples
    }
}

/// 负责从 Apple 健康静默拉取外部骑行记录、还原分析数据并写入本地 SwiftData 与轨迹文件。
@MainActor
final class HealthKitRideImportService {
    static let shared = HealthKitRideImportService()
    /// 解除 100 条硬上限：`nil` 对应 `HKObjectQueryNoLimit`，支持拉取全量外部健康骑行记录。
    nonisolated static let defaultWorkoutFetchLimit: Int? = nil
    /// 自动静默补查缺失 GPS/心率样本的时间回溯上限（48 小时；超出后仅由设置页手动全量重导触发）。
    nonisolated static let autoBackfillLookbackSeconds: TimeInterval = 48.0 * 3600.0

    private let trackStore: any TrackFileStoreProtocol
    private let syncService: any RideSyncServiceProtocol
    private let tombstoneStore: RideSyncTombstoneStore
    private let analysisService: any RideAnalysisServiceProtocol
    private let cooldownInterval: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private let healthDataAvailabilityCheck: @Sendable () -> Bool
    private let workoutFetcher: (@Sendable () async throws -> [HealthKitExternalWorkoutBundle])?

    private var isImporting = false
    private var lastImportCheckDate: Date?

    init(
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        tombstoneStore: RideSyncTombstoneStore = .shared,
        analysisService: any RideAnalysisServiceProtocol = RideAnalysisService.shared,
        cooldownInterval: TimeInterval = 60.0,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        healthDataAvailabilityCheck: @escaping @Sendable () -> Bool = { HKHealthStore.isHealthDataAvailable() },
        workoutFetcher: (@Sendable () async throws -> [HealthKitExternalWorkoutBundle])? = nil
    ) {
        self.trackStore = trackStore
        self.syncService = syncService
        self.tombstoneStore = tombstoneStore
        self.analysisService = analysisService
        self.cooldownInterval = max(0, cooldownInterval)
        self.nowProvider = nowProvider
        self.healthDataAvailabilityCheck = healthDataAvailabilityCheck
        self.workoutFetcher = workoutFetcher
    }

    /// 静默检查并导入 Apple 健康中的外部骑行记录。
    /// - Note: Apple HealthKit 隐私策略无法查询读权限状态，且只读查询绝不会弹出系统权限框；
    ///   因此不再用写权限 `sharingAuthorized` 误拦只读导入，而是直接执行静默查询并优雅处理空结果。
    /// - Parameters:
    ///   - modelContext: 本地 SwiftData 上下文。
    ///   - settings: 当前骑行物理与同步配置。
    ///   - ignoreCooldown: 是否忽略 60 秒冷却间隔（下拉刷新或手动点击云端同步时传入 `true`）。
    ///   - triggerBackgroundSync: 导入完成后若开启自动同步，是否静默触发后台上传。
    /// - Returns: 本次新导入或修复的骑行记录数量。
    @discardableResult
    func importNewRidesIfAuthorized(
        modelContext: ModelContext,
        settings: RideSettings,
        ignoreCooldown: Bool = false,
        forceFullRepairScan: Bool = false,
        triggerBackgroundSync: Bool = true,
        onSettingsCalibrated: ((RideSettings) -> Void)? = nil
    ) async -> Int {
        guard !isImporting else { return 0 }

        let now = nowProvider()
        if !ignoreCooldown,
           let lastCheck = lastImportCheckDate,
           now.timeIntervalSince(lastCheck) < cooldownInterval {
            return 0
        }

        guard healthDataAvailabilityCheck() else {
            return 0
        }

        isImporting = true
        lastImportCheckDate = now
        defer { isImporting = false }

        let existingRecords = (try? modelContext.fetch(FetchDescriptor<RideRecord>())) ?? []
        var existingFingerprints = existingRecords.map(ExistingRideFingerprint.init(record:))
        var existingByWorkoutUUID: [UUID: RideRecord] = [:]
        for record in existingRecords {
            if let uuid = record.healthKitWorkoutUUID {
                existingByWorkoutUUID[uuid] = record
            }
        }

        let workoutBundles: [HealthKitExternalWorkoutBundle]
        do {
            if let workoutFetcher {
                workoutBundles = try await workoutFetcher()
            } else {
                let store = HKHealthStore()
                let workouts = try await Self.fetchRecentCyclingWorkouts(
                    from: store,
                    limit: Self.defaultWorkoutFetchLimit
                )
                workoutBundles = workouts.map { workout in
                    let snapshot = HealthKitExternalWorkoutSnapshot(workout: workout)
                    return HealthKitExternalWorkoutBundle(
                        snapshot: snapshot,
                        loadLocations: {
                            await Self.fetchRouteLocations(for: workout, from: store)
                        },
                        loadHeartRateSamples: {
                            await Self.fetchHeartRateSamples(
                                for: workout,
                                startDate: snapshot.startDate,
                                endDate: snapshot.endDate,
                                from: store
                            )
                        },
                        loadCadenceSamples: {
                            await Self.fetchCadenceSamples(
                                for: workout,
                                startDate: snapshot.startDate,
                                endDate: snapshot.endDate,
                                from: store
                            )
                        }
                    )
                }
            }
        } catch {
            return 0
        }

        guard !workoutBundles.isEmpty else {
            return 0
        }

        var importedPairs: [(RideRecord, [TrackPoint])] = []

        for bundle in workoutBundles {
            let snapshot = bundle.snapshot

            // 绝不重复导入或覆盖本应用自己记录并写入 Apple 健康的原生骑行记录
            if let appBundleID = Bundle.main.bundleIdentifier,
               !appBundleID.isEmpty,
               let sourceBundleID = snapshot.sourceBundleIdentifier,
               sourceBundleID == appBundleID {
                continue
            }

            if let existingRecord = existingByWorkoutUUID[snapshot.workoutUUID] {
                // 1. 优先基于持久化元数据不变量与算法版本判定：已完成 v3 导入且元数据自洽的记录免去全盘读轨迹与 JSON 解码
                var shouldRepair = Self.needsRepair(
                    totalDistance: existingRecord.totalDistance,
                    averageMovingSpeed: existingRecord.averageMovingSpeed,
                    maxSpeed: existingRecord.maxSpeed,
                    averagePower: existingRecord.averagePower,
                    maxPower: existingRecord.maxPower,
                    normalizedPowerWatts: existingRecord.normalizedPowerWatts,
                    averageHeartRate: existingRecord.averageHeartRate,
                    maxHeartRate: existingRecord.maxHeartRate,
                    movingTime: existingRecord.movingTime,
                    elapsedTime: existingRecord.elapsedTime,
                    importAlgorithmVersion: existingRecord.importAlgorithmVersion,
                    trackPoints: nil
                )

                var existingTrackPoints: [TrackPoint]?
                if !shouldRepair && forceFullRepairScan && existingRecord.trackPointCount > 0 {
                    existingTrackPoints = try? await trackStore.loadTrackPoints(
                        relativePath: existingRecord.trackFileRelativePath
                    )
                    shouldRepair = Self.needsRepair(
                        totalDistance: existingRecord.totalDistance,
                        averageMovingSpeed: existingRecord.averageMovingSpeed,
                        maxSpeed: existingRecord.maxSpeed,
                        averagePower: existingRecord.averagePower,
                        maxPower: existingRecord.maxPower,
                        normalizedPowerWatts: existingRecord.normalizedPowerWatts,
                        averageHeartRate: existingRecord.averageHeartRate,
                        maxHeartRate: existingRecord.maxHeartRate,
                        movingTime: existingRecord.movingTime,
                        elapsedTime: existingRecord.elapsedTime,
                        importAlgorithmVersion: existingRecord.importAlgorithmVersion,
                        trackPoints: existingTrackPoints
                    )
                }

                // 2. 缺失 GPS 或心率的自动补查仅针对近 48 小时内骑行（设置页手动「重新导入健康记录」通过 forceFullRepairScan 强制穿透）
                let isWithinAutoBackfillWindow = forceFullRepairScan
                    || now.timeIntervalSince(snapshot.endDate) <= Self.autoBackfillLookbackSeconds

                var prefetchedLocations: [CLLocation]?
                let isMissingTrackPoints = forceFullRepairScan
                    ? (existingTrackPoints?.isEmpty ?? true)
                    : (existingRecord.trackPointCount <= 0)
                if !shouldRepair && isMissingTrackPoints && isWithinAutoBackfillWindow {
                    let routeLocations = await bundle.loadLocations()
                    prefetchedLocations = routeLocations
                    if !routeLocations.isEmpty {
                        shouldRepair = true
                    }
                }

                var prefetchedHeartRates: [(Date, Double)]?
                if !shouldRepair && isWithinAutoBackfillWindow {
                    let existingZoneTotal = HeartRateZoneAnalyzer.totalDuration(
                        of: existingRecord.heartRateZoneSeconds
                    )
                    let missingHeartRate = (existingRecord.averageHeartRate ?? 0) <= 0 || existingZoneTotal <= 0
                    if missingHeartRate {
                        let hrSamples = await bundle.loadHeartRateSamples()
                        prefetchedHeartRates = hrSamples
                        if !hrSamples.isEmpty || (snapshot.averageHeartRate ?? 0) > 0 {
                            shouldRepair = true
                        }
                    }
                }

                guard shouldRepair else {
                    continue
                }

                let locations: [CLLocation]
                if let prefetchedLocations {
                    locations = prefetchedLocations
                } else {
                    locations = await bundle.loadLocations()
                }

                let hrSamples: [(Date, Double)]
                if let prefetchedHeartRates {
                    hrSamples = prefetchedHeartRates
                } else {
                    hrSamples = await bundle.loadHeartRateSamples()
                }
                let cadenceSamples = await bundle.loadCadenceSamples()

                let payload = HealthKitWorkoutImportConverter.convert(
                    snapshot: snapshot,
                    locations: locations,
                    heartRateSamples: hrSamples,
                    cadenceSamples: cadenceSamples,
                    settings: settings,
                    recordID: existingRecord.id
                )

                let relativePath: String
                do {
                    relativePath = try await trackStore.saveTrackPoints(
                        payload.trackPoints,
                        for: existingRecord.id
                    )
                } catch {
                    continue
                }

                existingRecord.totalDistance = payload.totalDistance
                existingRecord.movingTime = payload.movingTime
                existingRecord.elapsedTime = payload.elapsedTime
                existingRecord.totalElevationGain = payload.totalElevationGain
                existingRecord.totalElevationLoss = payload.totalElevationLoss
                existingRecord.averageMovingSpeed = payload.averageMovingSpeed
                existingRecord.maxSpeed = payload.maxSpeed
                existingRecord.averageHeartRate = payload.averageHeartRate
                existingRecord.maxHeartRate = payload.maxHeartRate
                existingRecord.averagePower = payload.averagePower
                existingRecord.maxPower = payload.maxPower
                existingRecord.normalizedPowerWatts = payload.normalizedPowerWatts
                existingRecord.activeCalories = payload.activeCalories
                existingRecord.heartRateZoneSeconds = payload.heartRateZoneSeconds
                existingRecord.averageCadence = payload.averageCadence
                existingRecord.maxCadence = payload.maxCadence
                existingRecord.trackFileRelativePath = relativePath
                existingRecord.trackPointCount = payload.trackPoints.count
                existingRecord.importAlgorithmVersion = HealthKitImportAlgorithm.currentVersion
                let isTooShort = RideRecord.shouldExcludeFromCloudSync(
                    totalDistance: payload.totalDistance,
                    movingTime: payload.movingTime,
                    trackPointCount: payload.trackPoints.count
                )
                existingRecord.syncStatus = isTooShort ? .localOnly : .pendingUpload
                existingRecord.updatedAt = nowProvider()

                await RideRouteSnapshotStore.shared.removeSnapshots(for: existingRecord.id)
                await analysisService.deleteCachedReport(for: existingRecord.id)
                importedPairs.append((existingRecord, payload.trackPoints))
                continue
            }

            let shouldSkip = HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: snapshot.workoutUUID,
                sourceBundleIdentifier: snapshot.sourceBundleIdentifier,
                startDate: snapshot.startDate,
                totalDistanceMeters: snapshot.totalDistanceMeters,
                existingRides: existingFingerprints,
                ignoredWorkoutUUIDs: tombstoneStore.ignoredHealthKitWorkoutUUIDs
            )
            if shouldSkip {
                continue
            }

            async let routeLocations = bundle.loadLocations()
            async let heartRates = bundle.loadHeartRateSamples()
            async let cadences = bundle.loadCadenceSamples()

            let locations = await routeLocations
            let hrSamples = await heartRates
            let cadenceSamples = await cadences

            let payload = HealthKitWorkoutImportConverter.convert(
                snapshot: snapshot,
                locations: locations,
                heartRateSamples: hrSamples,
                cadenceSamples: cadenceSamples,
                settings: settings
            )

            let relativePath: String
            do {
                relativePath = try await trackStore.saveTrackPoints(payload.trackPoints, for: payload.recordID)
            } catch {
                continue
            }

            let record = payload.makeRideRecord(trackFileRelativePath: relativePath)
            modelContext.insert(record)
            importedPairs.append((record, payload.trackPoints))
            existingFingerprints.append(ExistingRideFingerprint(record: record))
            existingByWorkoutUUID[snapshot.workoutUUID] = record
        }

        guard !importedPairs.isEmpty else {
            return 0
        }

        do {
            try modelContext.save()
        } catch {
            return 0
        }

        // 基于本次导入/修复的健康骑行轨迹执行自适应心率基线校准
        var calibratedSettings = settings
        var didChangeBounds = false
        for (_, trackPoints) in importedPairs {
            let calibration = HeartRateBaselineCalibrator.calibrate(
                settings: calibratedSettings,
                trackPoints: trackPoints
            )
            if calibration.didChange {
                calibratedSettings = calibration.settings
            }
            if calibration.didChangeHeartRateBounds {
                didChangeBounds = true
            }
        }
        if calibratedSettings != settings {
            if didChangeBounds {
                calibratedSettings.profileUpdatedAt = nowProvider()
            }
            onSettingsCalibrated?(calibratedSettings)
        }

        if triggerBackgroundSync, calibratedSettings.enableAutoSync, calibratedSettings.hasConfiguredServer {
            let uploadablePairs = importedPairs.filter { $0.0.syncStatus != .localOnly }
            if !uploadablePairs.isEmpty || didChangeBounds {
                let service = syncService
                let finalSettings = calibratedSettings
                let shouldSyncProfile = didChangeBounds
                Task { @MainActor in
                    if shouldSyncProfile {
                        _ = await service.syncUserProfile(settings: finalSettings)
                    }
                    for (record, trackPoints) in uploadablePairs {
                        _ = await service.upload(ride: record, trackPoints: trackPoints, settings: finalSettings)
                    }
                }
            }
        }

        return importedPairs.count
    }

    // MARK: - 异常旧记录自动修复判定

    /// 判断已导入的 HealthKit 骑行记录是否属于旧算法版本（`< HealthKitImportAlgorithm.currentVersion`）
    /// 或存在数学/物理异常（均速大于极速、速度曲线被总均速平顶削波、速度全 0 / 爆表、功率异常、全程耗时误算为移动时间），
    /// 命中时触发从 Apple 健康重新拉取原始路线与心率样本并全量重算覆盖。
    nonisolated static func needsRepair(
        totalDistance: Double,
        averageMovingSpeed: Double,
        maxSpeed: Double,
        averagePower: Double? = nil,
        maxPower: Double? = nil,
        normalizedPowerWatts: Double? = nil,
        averageHeartRate: Int? = nil,
        maxHeartRate: Int? = nil,
        movingTime: TimeInterval? = nil,
        elapsedTime: TimeInterval? = nil,
        importAlgorithmVersion: Int? = HealthKitImportAlgorithm.currentVersion,
        trackPoints: [TrackPoint]?
    ) -> Bool {
        // 1. 算法版本号低于当前版本（含未打标、v1、v2 旧版导入记录）无条件触发全量重算洗白
        if (importAlgorithmVersion ?? 0) < HealthKitImportAlgorithm.currentVersion {
            return true
        }

        guard totalDistance > 100 else { return false }
        if !averageMovingSpeed.isFinite || !maxSpeed.isFinite {
            return true
        }

        // 2. 硬性数学不变量：任何有效骑行都不可能出现均速大于最大速度、均功/NP 大于最大功率或均心率大于最大心率
        if maxSpeed + 0.05 < averageMovingSpeed {
            return true
        }
        if let averagePower, let maxPower,
           averagePower.isFinite, maxPower.isFinite,
           maxPower + 1.0 < averagePower {
            return true
        }
        if let normalizedPowerWatts, let maxPower,
           normalizedPowerWatts.isFinite, maxPower.isFinite,
           maxPower + 1.0 < normalizedPowerWatts {
            return true
        }
        if let averageHeartRate, let maxHeartRate,
           averageHeartRate > maxHeartRate {
            return true
        }

        let avgSpeedKmh = averageMovingSpeed * 3.6
        if avgSpeedKmh < 0.5 || maxSpeed < 0.1 {
            return true
        }
        if avgSpeedKmh > 60.0 || maxSpeed >= PhysiologyBounds.maxValidSpeedMetersPerSecond {
            return true
        }
        if let averagePower, averagePower.isFinite, averagePower > 1200.0 {
            return true
        }
        if let trackPoints, !trackPoints.isEmpty {
            let zeroSpeedCount = trackPoints.filter { !$0.speed.isFinite || $0.speed <= 0.05 }.count
            if zeroSpeedCount * 10 >= trackPoints.count * 9 {
                return true
            }
            if trackPoints.contains(where: {
                !$0.speed.isFinite
                    || $0.speed >= PhysiologyBounds.maxValidSpeedMetersPerSecond
                    || !$0.estimatedPower.isFinite
                    || $0.estimatedPower > PhysiologyBounds.maxValidPowerWatts
                    || !$0.distanceFromStart.isFinite
                    || $0.distanceFromStart < 0
            }) {
                return true
            }
            if trackPoints.count >= 2 {
                var isNonMonotonic = false
                for index in 1..<trackPoints.count {
                    if trackPoints[index].distanceFromStart + 1e-3 < trackPoints[index - 1].distanceFromStart {
                        isNonMonotonic = true
                        break
                    }
                }
                let span = trackPoints[trackPoints.count - 1].distanceFromStart - trackPoints[0].distanceFromStart
                if isNonMonotonic || span <= 1.0 {
                    return true
                }

                // 3. 检测速度曲线异常平顶削波（如大量波峰被削平在全程总均速 totalDistance / elapsedTime 上）
                if let elapsedTime,
                   elapsedTime.isFinite,
                   elapsedTime > 120.0 {
                    let overallAvg = totalDistance / elapsedTime
                    let movingSpeeds = trackPoints
                        .map(\.speed)
                        .filter { $0.isFinite && $0 >= HealthKitWorkoutImportConverter.movingSpeedThresholdMetersPerSecond }
                    if movingSpeeds.count >= 20, let peak = movingSpeeds.max(), peak > 0.5 {
                        let tolerance = max(0.05, peak * 0.015)
                        let pinnedAtPeakCount = movingSpeeds.filter { abs($0 - peak) <= tolerance }.count
                        let wellBelowPeakCount = movingSpeeds.filter { $0 < peak * 0.85 }.count
                        let matchesOverallAvg = overallAvg > 0.5
                            && abs(peak - overallAvg) / overallAvg < 0.08
                        if matchesOverallAvg
                            && pinnedAtPeakCount * 4 >= movingSpeeds.count
                            && wellBelowPeakCount * 5 >= movingSpeeds.count {
                            return true
                        }
                    }
                }

                // 4. 检测旧版导入“把全程耗时直接当成移动时间”的记录：
                // movingTime 与 elapsedTime 几乎相等（相差 < 5 秒），但轨迹中存在明显静止/停顿总时长（> 15 秒）
                if let movingTime,
                   let elapsedTime,
                   movingTime.isFinite,
                   elapsedTime.isFinite,
                   elapsedTime > 0,
                   abs(elapsedTime - movingTime) < 5.0 {
                    let timing = HealthKitWorkoutImportConverter.analyzeTrackMovingAndStationaryDuration(
                        trackPoints: trackPoints
                    )
                    if timing.stationaryOrPausedTime > 15.0, timing.movingTime > 0 {
                        return true
                    }
                }
            }
        }
        return false
    }

    // MARK: - HealthKit 后台查询辅助

    private nonisolated static func fetchRecentCyclingWorkouts(
        from store: HKHealthStore,
        limit: Int? = nil
    ) async throws -> [HKWorkout] {
        let predicate = HKQuery.predicateForWorkouts(with: .cycling)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(predicate)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: limit
        )
        return try await descriptor.result(for: store)
    }

    private nonisolated static func fetchRouteLocations(
        for workout: HKWorkout,
        from store: HKHealthStore
    ) async -> [CLLocation] {
        let routePredicate = HKQuery.predicateForObjects(from: workout)
        let routeDescriptor = HKSampleQueryDescriptor(
            predicates: [.workoutRoute(routePredicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        )

        guard let routes = try? await routeDescriptor.result(for: store), !routes.isEmpty else {
            return []
        }

        var allLocations: [CLLocation] = []
        for route in routes {
            if let chunk = try? await fetchLocations(for: route, from: store) {
                allLocations.append(contentsOf: chunk)
            }
        }
        return allLocations
    }

    private nonisolated static func fetchLocations(
        for route: HKWorkoutRoute,
        from store: HKHealthStore
    ) async throws -> [CLLocation] {
        let state = Mutex<(locations: [CLLocation], resumed: Bool)>(([], false))
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKWorkoutRouteQuery(route: route) { _, newLocations, done, error in
                if let error {
                    let shouldResume = state.withLock { current -> Bool in
                        guard !current.resumed else { return false }
                        current.resumed = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                    return
                }

                let result: [CLLocation]? = state.withLock { current in
                    if let newLocations, !newLocations.isEmpty {
                        current.locations.append(contentsOf: newLocations)
                    }
                    guard done, !current.resumed else { return nil }
                    current.resumed = true
                    return current.locations
                }
                if let result {
                    continuation.resume(returning: result)
                }
            }
            store.execute(query)
        }
    }

    private nonisolated static func fetchHeartRateSamples(
        for workout: HKWorkout,
        startDate: Date,
        endDate: Date,
        from store: HKHealthStore
    ) async -> [(Date, Double)] {
        guard endDate >= startDate else { return [] }
        let heartRateType = HKQuantityType(.heartRate)
        let windowPredicate = HKQuery.predicateForSamples(
            withStart: startDate.addingTimeInterval(-30),
            end: endDate.addingTimeInterval(30),
            options: []
        )
        let workoutPredicate = HKQuery.predicateForObjects(from: workout)

        let windowDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: heartRateType, predicate: windowPredicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        )
        let workoutDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: heartRateType, predicate: workoutPredicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        )

        async let windowResult = try? windowDescriptor.result(for: store)
        async let workoutResult = try? workoutDescriptor.result(for: store)

        let combined = (await windowResult ?? []) + (await workoutResult ?? [])
        guard !combined.isEmpty else { return [] }

        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        var seenUUIDs: Set<UUID> = []
        var merged: [(Date, Double)] = []
        merged.reserveCapacity(combined.count)

        for sample in combined where seenUUIDs.insert(sample.uuid).inserted {
            let bpm = sample.quantity.doubleValue(for: bpmUnit)
            if bpm.isFinite {
                merged.append((sample.startDate, bpm))
            }
        }
        merged.sort { $0.0 < $1.0 }
        return merged
    }

    private nonisolated static func fetchCadenceSamples(
        for workout: HKWorkout,
        startDate: Date,
        endDate: Date,
        from store: HKHealthStore
    ) async -> [(Date, Double)] {
        guard endDate >= startDate else { return [] }
        let cadenceType = HKQuantityType(.cyclingCadence)
        let windowPredicate = HKQuery.predicateForSamples(
            withStart: startDate.addingTimeInterval(-15),
            end: endDate.addingTimeInterval(15),
            options: []
        )
        let workoutPredicate = HKQuery.predicateForObjects(from: workout)

        let windowDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: cadenceType, predicate: windowPredicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        )
        let workoutDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: cadenceType, predicate: workoutPredicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        )

        async let windowResult = try? windowDescriptor.result(for: store)
        async let workoutResult = try? workoutDescriptor.result(for: store)

        let combined = (await windowResult ?? []) + (await workoutResult ?? [])
        guard !combined.isEmpty else { return [] }

        let rpmUnit = HKUnit.count().unitDivided(by: .minute())
        var seenUUIDs: Set<UUID> = []
        var merged: [(Date, Double)] = []
        merged.reserveCapacity(combined.count)

        for sample in combined where seenUUIDs.insert(sample.uuid).inserted {
            let rpm = sample.quantity.doubleValue(for: rpmUnit)
            if rpm.isFinite, rpm >= 0, rpm <= Double(PhysiologyBounds.maxValidCadenceRPM) {
                merged.append((sample.startDate, rpm))
            }
        }
        merged.sort { $0.0 < $1.0 }
        return merged
    }
}

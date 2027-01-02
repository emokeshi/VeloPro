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

/// Apple 健康导入保护与修复去重状态存储（按 `X-User-Id` 严格隔离，不改动冻结的 SwiftData `VeloProSchemaV1/V2`）：
/// - 记录用户手动裁剪过的骑行 ID / HealthKit Workout UUID，防止自动导入/修复将裁剪结果回滚为原始健康数据；
/// - 记录每条外部 HealthKit Workout 最近一次导入/修复尝试指纹，杜绝无变化异常记录陷入 60 秒无限重导与缓存失效死循环。
nonisolated final class HealthKitImportStateStore: Sendable {
    static let shared = HealthKitImportStateStore()

    private enum StorageKey {
        static func croppedRideIDs(for userID: String) -> String {
            "VeloPro.HealthKitImport.CroppedRideIDs.\(userID)"
        }

        static func croppedWorkoutUUIDs(for userID: String) -> String {
            "VeloPro.HealthKitImport.CroppedWorkoutUUIDs.\(userID)"
        }

        static func tailCroppedRideIDs(for userID: String) -> String {
            "VeloPro.HealthKitImport.TailCroppedRideIDs.\(userID)"
        }

        static func repairAttemptFingerprints(for userID: String) -> String {
            "VeloPro.HealthKitImport.RepairAttemptFingerprints.\(userID)"
        }
    }

    private struct UserState: Sendable {
        var croppedRideIDs: Set<String>
        var croppedWorkoutUUIDs: Set<String>
        var tailCroppedRideIDs: Set<String>
        var repairAttemptFingerprints: [String: String]
    }

    private let state: Mutex<[String: UserState]>
    private let identityStore: any RideUserIdentityStoreProtocol
    private nonisolated(unsafe) let userDefaults: UserDefaults

    init(
        userDefaults: UserDefaults = .standard,
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared
    ) {
        self.userDefaults = userDefaults
        self.identityStore = identityStore
        self.state = Mutex([:])
    }

    private func activeUserID(_ explicitUserID: String? = nil) -> String {
        let raw = (explicitUserID ?? identityStore.currentUserID()).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "default" : raw
    }

    private func loadUserStateLocked(
        for userID: String,
        cache: inout [String: UserState]
    ) -> UserState {
        if let cached = cache[userID] {
            return cached
        }
        let rideIDs = Set(userDefaults.stringArray(forKey: StorageKey.croppedRideIDs(for: userID)) ?? [])
        let workoutUUIDs = Set(userDefaults.stringArray(forKey: StorageKey.croppedWorkoutUUIDs(for: userID)) ?? [])
        let tailCroppedIDs = Set(userDefaults.stringArray(forKey: StorageKey.tailCroppedRideIDs(for: userID)) ?? [])
        let fingerprints = (userDefaults.dictionary(forKey: StorageKey.repairAttemptFingerprints(for: userID)) as? [String: String]) ?? [:]
        let loaded = UserState(
            croppedRideIDs: rideIDs,
            croppedWorkoutUUIDs: workoutUUIDs,
            tailCroppedRideIDs: tailCroppedIDs,
            repairAttemptFingerprints: fingerprints
        )
        cache[userID] = loaded
        return loaded
    }

    func markRideManuallyCropped(rideID: UUID, healthKitWorkoutUUID: UUID?, userID explicitUserID: String? = nil) {
        let userID = activeUserID(explicitUserID)
        let rideKey = rideID.uuidString.uppercased()
        let workoutKey = healthKitWorkoutUUID?.uuidString.uppercased()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            var changedRides = false
            var changedWorkouts = false
            if current.croppedRideIDs.insert(rideKey).inserted {
                changedRides = true
            }
            if let workoutKey, current.croppedWorkoutUUIDs.insert(workoutKey).inserted {
                changedWorkouts = true
            }
            if changedRides || changedWorkouts {
                cache[userID] = current
            }
            if changedRides {
                userDefaults.set(current.croppedRideIDs.sorted(), forKey: StorageKey.croppedRideIDs(for: userID))
            }
            if changedWorkouts {
                userDefaults.set(current.croppedWorkoutUUIDs.sorted(), forKey: StorageKey.croppedWorkoutUUIDs(for: userID))
            }
        }
    }

    func isManuallyCropped(rideID: UUID, workoutUUID: UUID, userID explicitUserID: String? = nil) -> Bool {
        let userID = activeUserID(explicitUserID)
        let rideKey = rideID.uuidString.uppercased()
        let workoutKey = workoutUUID.uuidString.uppercased()
        return state.withLock { cache in
            let current = loadUserStateLocked(for: userID, cache: &cache)
            return current.croppedRideIDs.contains(rideKey) || current.croppedWorkoutUUIDs.contains(workoutKey)
        }
    }

    /// 标记指定骑行曾裁掉尾段（`endDate` 向内收缩），用于屏蔽对该记录的训练后 3 分钟心率恢复 HealthKit 查询。
    func markRideTailCropped(rideID: UUID, userID explicitUserID: String? = nil) {
        let userID = activeUserID(explicitUserID)
        let rideKey = rideID.uuidString.uppercased()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            guard current.tailCroppedRideIDs.insert(rideKey).inserted else { return }
            cache[userID] = current
            userDefaults.set(
                current.tailCroppedRideIDs.sorted(),
                forKey: StorageKey.tailCroppedRideIDs(for: userID)
            )
        }
    }

    /// 查询指定骑行是否曾裁掉尾段（为 `true` 时禁止查询训练后心率恢复，防止读取被裁掉的活跃骑行心率）。
    func isTailCropped(rideID: UUID, userID explicitUserID: String? = nil) -> Bool {
        let userID = activeUserID(explicitUserID)
        let rideKey = rideID.uuidString.uppercased()
        return state.withLock { cache in
            loadUserStateLocked(for: userID, cache: &cache).tailCroppedRideIDs.contains(rideKey)
        }
    }

    func clearCroppedProtection(forWorkoutUUID workoutUUID: UUID, userID explicitUserID: String? = nil) {
        let userID = activeUserID(explicitUserID)
        let workoutKey = workoutUUID.uuidString.uppercased()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            guard current.croppedWorkoutUUIDs.remove(workoutKey) != nil else { return }
            cache[userID] = current
            userDefaults.set(current.croppedWorkoutUUIDs.sorted(), forKey: StorageKey.croppedWorkoutUUIDs(for: userID))
        }
    }

    func repairAttemptFingerprint(for workoutUUID: UUID, userID explicitUserID: String? = nil) -> String? {
        let userID = activeUserID(explicitUserID)
        let workoutKey = workoutUUID.uuidString.uppercased()
        return state.withLock { cache in
            loadUserStateLocked(for: userID, cache: &cache).repairAttemptFingerprints[workoutKey]
        }
    }

    func recordRepairAttemptFingerprint(_ fingerprint: String, for workoutUUID: UUID, userID explicitUserID: String? = nil) {
        let userID = activeUserID(explicitUserID)
        let workoutKey = workoutUUID.uuidString.uppercased()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            guard current.repairAttemptFingerprints[workoutKey] != fingerprint else { return }
            current.repairAttemptFingerprints[workoutKey] = fingerprint
            cache[userID] = current
            userDefaults.set(
                current.repairAttemptFingerprints,
                forKey: StorageKey.repairAttemptFingerprints(for: userID)
            )
        }
    }

    func clearRepairAttemptFingerprints(userID explicitUserID: String? = nil) {
        let userID = activeUserID(explicitUserID)
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            guard !current.repairAttemptFingerprints.isEmpty else { return }
            current.repairAttemptFingerprints.removeAll()
            cache[userID] = current
            userDefaults.removeObject(forKey: StorageKey.repairAttemptFingerprints(for: userID))
        }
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
    private let importStateStore: HealthKitImportStateStore
    private let analysisService: any RideAnalysisServiceProtocol
    private let identityStore: any RideUserIdentityStoreProtocol
    private let cooldownInterval: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private let healthDataAvailabilityCheck: @Sendable () -> Bool
    private let workoutFetcher: (@Sendable () async throws -> [HealthKitExternalWorkoutBundle])?
    private let currentAppBundleIDProvider: @Sendable () -> String?

    private var importGeneration: UInt64 = 0
    private var activeImportTask: Task<Int, Never>?
    private var isImporting = false
    private var lastImportCheckDate: Date?

    init(
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        tombstoneStore: RideSyncTombstoneStore = .shared,
        importStateStore: HealthKitImportStateStore = .shared,
        analysisService: any RideAnalysisServiceProtocol = RideAnalysisService.shared,
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared,
        cooldownInterval: TimeInterval = 60.0,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        healthDataAvailabilityCheck: @escaping @Sendable () -> Bool = { HKHealthStore.isHealthDataAvailable() },
        workoutFetcher: (@Sendable () async throws -> [HealthKitExternalWorkoutBundle])? = nil,
        currentAppBundleIDProvider: @escaping @Sendable () -> String? = { Bundle.main.bundleIdentifier }
    ) {
        self.trackStore = trackStore
        self.syncService = syncService
        self.tombstoneStore = tombstoneStore
        self.importStateStore = importStateStore
        self.analysisService = analysisService
        self.identityStore = identityStore
        self.cooldownInterval = max(0, cooldownInterval)
        self.nowProvider = nowProvider
        self.healthDataAvailabilityCheck = healthDataAvailabilityCheck
        self.workoutFetcher = workoutFetcher
        self.currentAppBundleIDProvider = currentAppBundleIDProvider
    }

    private func normalizedUserID() -> String {
        let raw = identityStore.currentUserID().trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "default" : raw
    }

    private func isImportStillValid(pinnedUserID: String, generation: UInt64) -> Bool {
        !Task.isCancelled
            && importGeneration == generation
            && normalizedUserID() == pinnedUserID
    }

    /// 取消并排空当前在途的 HealthKit 自动/手动导入任务（账号切换第 0 步调用，彻底隔绝旧账号跨 `await` 回写）。
    func cancelAndDrainActiveImport() async {
        while true {
            importGeneration &+= 1
            guard let task = activeImportTask else {
                isImporting = false
                return
            }
            task.cancel()
            _ = await task.value
            if activeImportTask == nil {
                isImporting = false
                return
            }
        }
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
        // 若已有静默导入在途：普通静默触发直接跳过；用户主动发起的 `forceFullRepairScan` 排队等待其结束再执行，避免误报「无新增记录」
        if isImporting {
            guard forceFullRepairScan else { return 0 }
            let waiterUserID = normalizedUserID()
            let waiterGeneration = importGeneration
            while let inFlight = activeImportTask {
                _ = await inFlight.value
                if Task.isCancelled || importGeneration != waiterGeneration || normalizedUserID() != waiterUserID {
                    return 0
                }
            }
        }

        let now = nowProvider()
        if !ignoreCooldown,
           !forceFullRepairScan,
           let lastCheck = lastImportCheckDate,
           now.timeIntervalSince(lastCheck) < cooldownInterval {
            return 0
        }

        guard healthDataAvailabilityCheck() else {
            return 0
        }

        importGeneration &+= 1
        let assignedGeneration = importGeneration
        let pinnedUserID = normalizedUserID()
        isImporting = true
        lastImportCheckDate = now

        let importTask = Task<Int, Never> { @MainActor in
            await self.performImport(
                modelContext: modelContext,
                settings: settings,
                now: now,
                forceFullRepairScan: forceFullRepairScan,
                triggerBackgroundSync: triggerBackgroundSync,
                pinnedUserID: pinnedUserID,
                generation: assignedGeneration,
                onSettingsCalibrated: onSettingsCalibrated
            )
        }
        activeImportTask = importTask
        let importedCount = await withTaskCancellationHandler {
            await importTask.value
        } onCancel: {
            importTask.cancel()
        }
        if importGeneration == assignedGeneration {
            activeImportTask = nil
            isImporting = false
        }
        return importedCount
    }

    private func performImport(
        modelContext: ModelContext,
        settings: RideSettings,
        now: Date,
        forceFullRepairScan: Bool,
        triggerBackgroundSync: Bool,
        pinnedUserID: String,
        generation: UInt64,
        onSettingsCalibrated: ((RideSettings) -> Void)?
    ) async -> Int {
        guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
            return 0
        }

        let existingRecords = (try? modelContext.fetch(FetchDescriptor<RideRecord>())) ?? []
        var deduplicationIndex = HealthKitImportDeduplicationIndex(
            existingRides: existingRecords.map(ExistingRideFingerprint.init(record:))
        )
        var existingByWorkoutUUID: [UUID: RideRecord] = [:]
        existingByWorkoutUUID.reserveCapacity(existingRecords.count)
        for record in existingRecords where !record.isDeleted && record.modelContext != nil {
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

        guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
            return 0
        }
        guard !workoutBundles.isEmpty else {
            return 0
        }

        var importedPairs: [(RideRecord, [TrackPoint])] = []
        var newlyCreatedTrackPaths: [String] = []

        for bundle in workoutBundles {
            guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                modelContext.rollback()
                for path in newlyCreatedTrackPaths {
                    try? await trackStore.deleteTrackFile(relativePath: path)
                }
                return 0
            }

            let snapshot = bundle.snapshot

            // Layer 1：无条件跳过任何由本应用（包括 Xcode 原生包名与任意 SideStore Team ID 重签包名）写入 Apple 健康的记录，
            // 无论普通导入还是 forceFullRepairScan 均绝不触碰原生骑行记录
            if Self.isVeloProOwnedSourceBundleIdentifier(
                snapshot.sourceBundleIdentifier,
                currentAppBundleID: currentAppBundleIDProvider()
            ) {
                continue
            }

            if let existingRecord = existingByWorkoutUUID[snapshot.workoutUUID] {
                guard !existingRecord.isDeleted, existingRecord.modelContext != nil else {
                    continue
                }
                // Layer 2（防呆双保险）：原生 VeloPro 记录（importAlgorithmVersion == nil）只要本地已有非空轨迹，
                // 即使在 forceFullRepairScan 下也绝不允许被 HealthKit 导入覆盖
                if existingRecord.importAlgorithmVersion == nil {
                    if existingRecord.trackPointCount > 0 {
                        continue
                    }
                    let existingPointsOnDisk = (try? await trackStore.loadTrackPoints(
                        relativePath: existingRecord.trackFileRelativePath
                    )) ?? []
                    guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                        modelContext.rollback()
                        for path in newlyCreatedTrackPaths {
                            try? await trackStore.deleteTrackFile(relativePath: path)
                        }
                        return 0
                    }
                    guard !existingRecord.isDeleted, existingRecord.modelContext != nil else {
                        continue
                    }
                    if !existingPointsOnDisk.isEmpty {
                        continue
                    }
                }
                // 0. 用户手动裁剪过的外部健康记录绝对禁止被原始 HealthKit 数据覆盖回滚
                if importStateStore.isManuallyCropped(
                    rideID: existingRecord.id,
                    workoutUUID: snapshot.workoutUUID,
                    userID: pinnedUserID
                ) {
                    continue
                }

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
                    guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                        modelContext.rollback()
                        for path in newlyCreatedTrackPaths {
                            try? await trackStore.deleteTrackFile(relativePath: path)
                        }
                        return 0
                    }
                    guard !existingRecord.isDeleted, existingRecord.modelContext != nil else {
                        continue
                    }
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
                    guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                        modelContext.rollback()
                        for path in newlyCreatedTrackPaths {
                            try? await trackStore.deleteTrackFile(relativePath: path)
                        }
                        return 0
                    }
                    guard !existingRecord.isDeleted, existingRecord.modelContext != nil else {
                        continue
                    }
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
                    let hasExistingAverageHR = (existingRecord.averageHeartRate ?? 0) > 0
                    let missingHeartRate = !hasExistingAverageHR || existingZoneTotal <= 0
                    if missingHeartRate {
                        let hrSamples = await bundle.loadHeartRateSamples()
                        guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                            modelContext.rollback()
                            for path in newlyCreatedTrackPaths {
                                try? await trackStore.deleteTrackFile(relativePath: path)
                            }
                            return 0
                        }
                        guard !existingRecord.isDeleted, existingRecord.modelContext != nil else {
                            continue
                        }
                        prefetchedHeartRates = hrSamples
                        let hasValidHRSamples = hrSamples.contains {
                            PhysiologyBounds.isValidHeartRateSample($0.1)
                        }
                        // 若记录已有摘要均心率但外部仅含摘要无逐点心率样本，绝不因 snapshot.averageHeartRate > 0 陷入 60s 无限修复循环
                        if hasValidHRSamples || (!hasExistingAverageHR && (snapshot.averageHeartRate ?? 0) > 0) {
                            shouldRepair = true
                        }
                    }
                }

                guard shouldRepair else {
                    continue
                }

                let existingRecordID = existingRecord.id
                async let fetchedLocations: [CLLocation] = {
                    if let prefetchedLocations { return prefetchedLocations }
                    return await bundle.loadLocations()
                }()
                async let fetchedHeartRates: [(Date, Double)] = {
                    if let prefetchedHeartRates { return prefetchedHeartRates }
                    return await bundle.loadHeartRateSamples()
                }()
                async let fetchedCadences = bundle.loadCadenceSamples()

                let locations = await fetchedLocations
                let hrSamples = await fetchedHeartRates
                let cadenceSamples = await fetchedCadences

                guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                    modelContext.rollback()
                    for path in newlyCreatedTrackPaths {
                        try? await trackStore.deleteTrackFile(relativePath: path)
                    }
                    return 0
                }
                guard !existingRecord.isDeleted, existingRecord.modelContext != nil else {
                    continue
                }

                let attemptFingerprint = Self.makeRepairAttemptFingerprint(
                    snapshot: snapshot,
                    locationCount: locations.count,
                    heartRateSamples: hrSamples,
                    cadenceSampleCount: cadenceSamples.count
                )
                if !forceFullRepairScan,
                   importStateStore.repairAttemptFingerprint(for: snapshot.workoutUUID, userID: pinnedUserID) == attemptFingerprint {
                    continue
                }

                let payload = await Task.detached(priority: .utility) {
                    HealthKitWorkoutImportConverter.convert(
                        snapshot: snapshot,
                        locations: locations,
                        heartRateSamples: hrSamples,
                        cadenceSamples: cadenceSamples,
                        settings: settings,
                        recordID: existingRecordID
                    )
                }.value

                guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                    modelContext.rollback()
                    for path in newlyCreatedTrackPaths {
                        try? await trackStore.deleteTrackFile(relativePath: path)
                    }
                    return 0
                }
                guard !existingRecord.isDeleted, existingRecord.modelContext != nil else {
                    continue
                }

                let relativePath: String
                do {
                    relativePath = try await trackStore.saveTrackPoints(
                        payload.trackPoints,
                        for: existingRecordID
                    )
                } catch {
                    continue
                }

                guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                    modelContext.rollback()
                    for path in newlyCreatedTrackPaths {
                        try? await trackStore.deleteTrackFile(relativePath: path)
                    }
                    return 0
                }
                guard !existingRecord.isDeleted, existingRecord.modelContext != nil else {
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
                if existingRecord.importAlgorithmVersion != nil {
                    existingRecord.importAlgorithmVersion = HealthKitImportAlgorithm.currentVersion
                }
                let isTooShort = RideRecord.shouldExcludeFromCloudSync(
                    totalDistance: payload.totalDistance,
                    movingTime: payload.movingTime,
                    trackPointCount: payload.trackPoints.count
                )
                existingRecord.syncStatus = isTooShort ? .localOnly : .pendingUpload
                existingRecord.updatedAt = nowProvider()

                importStateStore.recordRepairAttemptFingerprint(attemptFingerprint, for: snapshot.workoutUUID, userID: pinnedUserID)
                await RideRouteSnapshotStore.shared.removeSnapshots(for: existingRecordID)
                await analysisService.deleteCachedReport(for: existingRecordID)
                importedPairs.append((existingRecord, payload.trackPoints))
                continue
            }

            let shouldSkip = deduplicationIndex.shouldSkipImport(
                workoutUUID: snapshot.workoutUUID,
                sourceBundleIdentifier: snapshot.sourceBundleIdentifier,
                startDate: snapshot.startDate,
                totalDistanceMeters: snapshot.totalDistanceMeters,
                ignoredWorkoutUUIDs: tombstoneStore.ignoredHealthKitWorkoutUUIDs(for: pinnedUserID)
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

            guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                modelContext.rollback()
                for path in newlyCreatedTrackPaths {
                    try? await trackStore.deleteTrackFile(relativePath: path)
                }
                return 0
            }

            let payload = await Task.detached(priority: .utility) {
                HealthKitWorkoutImportConverter.convert(
                    snapshot: snapshot,
                    locations: locations,
                    heartRateSamples: hrSamples,
                    cadenceSamples: cadenceSamples,
                    settings: settings
                )
            }.value

            guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                modelContext.rollback()
                for path in newlyCreatedTrackPaths {
                    try? await trackStore.deleteTrackFile(relativePath: path)
                }
                return 0
            }

            let relativePath: String
            do {
                relativePath = try await trackStore.saveTrackPoints(payload.trackPoints, for: payload.recordID)
            } catch {
                continue
            }

            guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
                try? await trackStore.deleteTrackFile(relativePath: relativePath)
                modelContext.rollback()
                for path in newlyCreatedTrackPaths {
                    try? await trackStore.deleteTrackFile(relativePath: path)
                }
                return 0
            }

            let record = payload.makeRideRecord(trackFileRelativePath: relativePath)
            let initialFingerprint = Self.makeRepairAttemptFingerprint(
                snapshot: snapshot,
                locationCount: locations.count,
                heartRateSamples: hrSamples,
                cadenceSampleCount: cadenceSamples.count
            )
            importStateStore.clearCroppedProtection(forWorkoutUUID: snapshot.workoutUUID, userID: pinnedUserID)
            importStateStore.recordRepairAttemptFingerprint(initialFingerprint, for: snapshot.workoutUUID, userID: pinnedUserID)
            modelContext.insert(record)
            newlyCreatedTrackPaths.append(relativePath)
            importedPairs.append((record, payload.trackPoints))
            deduplicationIndex.insert(ExistingRideFingerprint(record: record))
            existingByWorkoutUUID[snapshot.workoutUUID] = record
        }

        guard !importedPairs.isEmpty else {
            return 0
        }

        guard isImportStillValid(pinnedUserID: pinnedUserID, generation: generation) else {
            modelContext.rollback()
            for path in newlyCreatedTrackPaths {
                try? await trackStore.deleteTrackFile(relativePath: path)
            }
            return 0
        }

        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            for path in newlyCreatedTrackPaths {
                try? await trackStore.deleteTrackFile(relativePath: path)
            }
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
            let uploadablePairs = importedPairs.filter { !$0.0.isDeleted && $0.0.modelContext != nil && $0.0.syncStatus != .localOnly }
            if !uploadablePairs.isEmpty || didChangeBounds {
                let service = syncService
                let finalSettings = calibratedSettings
                let shouldSyncProfile = didChangeBounds
                let expectedUserID = pinnedUserID
                let bgTask = Task<Void, Never> { @MainActor in
                    guard !Task.isCancelled, self.normalizedUserID() == expectedUserID else { return }
                    if shouldSyncProfile {
                        _ = await service.syncUserProfile(settings: finalSettings)
                    }
                    for (record, trackPoints) in uploadablePairs {
                        guard !Task.isCancelled, self.normalizedUserID() == expectedUserID else { return }
                        guard !record.isDeleted, record.modelContext != nil else { continue }
                        _ = await service.upload(ride: record, trackPoints: trackPoints, settings: finalSettings)
                    }
                }
                service.registerBackgroundMutationTask(bgTask)
            }
        }

        return importedPairs.count
    }

    // MARK: - 本应用来源识别、修复尝试指纹与异常旧记录自动修复判定

    /// 判断某条 HealthKit 体能训练是否由本应用写入（覆盖 Xcode 原生 `com.aaron.VeloPro` 与任意 SideStore 重签 `com.aaron.VeloPro.<10位TeamID>`）。
    nonisolated static func isVeloProOwnedSourceBundleIdentifier(
        _ sourceBundleID: String?,
        currentAppBundleID: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        guard let rawSource = sourceBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSource.isEmpty else {
            return false
        }
        let sourceLower = rawSource.lowercased()
        let canonicalKnownBase = "com.aaron.velopro"
        if sourceLower == canonicalKnownBase || sourceLower.hasPrefix(canonicalKnownBase + ".") {
            return true
        }

        guard let rawCurrent = currentAppBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCurrent.isEmpty else {
            return false
        }
        let currentLower = rawCurrent.lowercased()
        if sourceLower == currentLower {
            return true
        }
        let derivedBase = canonicalBaseBundleIdentifier(from: currentLower)
        guard !derivedBase.isEmpty else { return false }
        return sourceLower == derivedBase || sourceLower.hasPrefix(derivedBase + ".")
    }

    private nonisolated static func canonicalBaseBundleIdentifier(from normalizedBundleID: String) -> String {
        let components = normalizedBundleID.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 4,
              let last = components.last,
              last.count == 10,
              last.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") }) else {
            return normalizedBundleID
        }
        return components.dropLast().joined(separator: ".")
    }

    nonisolated static func makeRepairAttemptFingerprint(
        snapshot: HealthKitExternalWorkoutSnapshot,
        locationCount: Int,
        heartRateSamples: [(Date, Double)],
        cadenceSampleCount: Int
    ) -> String {
        let validHRCount = heartRateSamples.reduce(into: 0) { count, sample in
            if PhysiologyBounds.isValidHeartRateSample(sample.1) {
                count += 1
            }
        }
        let startSec = Int64(snapshot.startDate.timeIntervalSince1970.rounded())
        let endSec = Int64(snapshot.endDate.timeIntervalSince1970.rounded())
        let distRounded = Int(snapshot.totalDistanceMeters.isFinite ? snapshot.totalDistanceMeters.rounded() : 0)
        return "\(HealthKitImportAlgorithm.currentVersion)|\(startSec)|\(endSec)|\(distRounded)|\(locationCount)|\(validHRCount)|\(cadenceSampleCount)|\(snapshot.averageHeartRate ?? -1)|\(snapshot.maxHeartRate ?? -1)"
    }

    /// 判断已导入的 HealthKit 骑行记录是否属于旧算法版本（`0 < version < HealthKitImportAlgorithm.currentVersion`）
    /// 或存在数学/物理异常（均速大于极速、速度曲线被总均速平顶削波、速度全 0 / 爆表、功率异常、全程耗时误算为移动时间），
    /// 命中时触发从 Apple 健康重新拉取原始路线与心率样本并全量重算覆盖。
    /// 原生 VeloPro 记录的 `importAlgorithmVersion` 恒为 `nil`，绝不触发 HealthKit 自动修复。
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
        // 1. 仅对显式标记为 HealthKit 导入（importAlgorithmVersion > 0）的记录执行自动修复；
        // 原生 VeloPro 记录（importAlgorithmVersion == nil）绝不当作 0 < currentVersion 触发覆盖
        guard let version = importAlgorithmVersion, version > 0 else {
            return false
        }
        if version < HealthKitImportAlgorithm.currentVersion {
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
        if avgSpeedKmh > 60.0 || maxSpeed > PhysiologyBounds.maxValidSpeedMetersPerSecond {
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
                    || $0.speed > PhysiologyBounds.maxValidSpeedMetersPerSecond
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

    private nonisolated static func fetchMergedQuantitySamples(
        for workout: HKWorkout,
        quantityType: HKQuantityType,
        unit: HKUnit,
        edgePaddingSeconds: TimeInterval,
        startDate: Date,
        endDate: Date,
        from store: HKHealthStore,
        isValidValue: (Double) -> Bool
    ) async -> [(Date, Double)] {
        guard endDate >= startDate else { return [] }
        let windowPredicate = HKQuery.predicateForSamples(
            withStart: startDate.addingTimeInterval(-edgePaddingSeconds),
            end: endDate.addingTimeInterval(edgePaddingSeconds),
            options: []
        )
        let workoutPredicate = HKQuery.predicateForObjects(from: workout)

        let windowDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: quantityType, predicate: windowPredicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        )
        let workoutDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: quantityType, predicate: workoutPredicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        )

        async let windowResult = try? windowDescriptor.result(for: store)
        async let workoutResult = try? workoutDescriptor.result(for: store)

        let combined = (await windowResult ?? []) + (await workoutResult ?? [])
        guard !combined.isEmpty else { return [] }

        var seenUUIDs: Set<UUID> = []
        var merged: [(Date, Double)] = []
        merged.reserveCapacity(combined.count)

        for sample in combined where seenUUIDs.insert(sample.uuid).inserted {
            let value = sample.quantity.doubleValue(for: unit)
            if isValidValue(value) {
                merged.append((sample.startDate, value))
            }
        }
        merged.sort { $0.0 < $1.0 }
        return merged
    }

    private nonisolated static func fetchHeartRateSamples(
        for workout: HKWorkout,
        startDate: Date,
        endDate: Date,
        from store: HKHealthStore
    ) async -> [(Date, Double)] {
        await fetchMergedQuantitySamples(
            for: workout,
            quantityType: HKQuantityType(.heartRate),
            unit: HKUnit.count().unitDivided(by: .minute()),
            edgePaddingSeconds: 30,
            startDate: startDate,
            endDate: endDate,
            from: store,
            isValidValue: { $0.isFinite }
        )
    }

    private nonisolated static func fetchCadenceSamples(
        for workout: HKWorkout,
        startDate: Date,
        endDate: Date,
        from store: HKHealthStore
    ) async -> [(Date, Double)] {
        let maxRPM = Double(PhysiologyBounds.maxValidCadenceRPM)
        return await fetchMergedQuantitySamples(
            for: workout,
            quantityType: HKQuantityType(.cyclingCadence),
            unit: HKUnit.count().unitDivided(by: .minute()),
            edgePaddingSeconds: 15,
            startDate: startDate,
            endDate: endDate,
            from: store,
            isValidValue: { $0.isFinite && $0 >= 0 && $0 <= maxRPM }
        )
    }
}

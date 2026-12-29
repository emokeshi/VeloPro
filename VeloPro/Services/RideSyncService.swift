//
//  RideSyncService.swift
//  VeloPro
//

import Foundation
import SwiftData
import Synchronization

/// 用户档案（`UserProfile`）双向同步冲突裁决与字段合并纯逻辑（`nonisolated Sendable`，便于独立单测）。
/// 规则：
/// - 基于 `updatedAt`（1 秒容差）裁决新旧：远端更新时合并远端档案到本地，本地更新或远端缺字段时推给服务端；
/// - 踏频传感器仅单向上报只读状态摘要，合并远端档案时绝不反向覆盖手机本地绑定的 `pairedCadenceSensor`（含 `peripheralUUID`）。
nonisolated enum RideUserProfileMerger: Sendable {
    static let timestampEqualityToleranceSeconds: TimeInterval = 1.0

    enum Resolution: Sendable, Equatable {
        case pullRemote(RideSettings)
        case pullRemoteAndPushBackfill(RideSettings)
        case pushLocal
        case upToDate
    }

    /// 将远端 `RemoteUserProfile` 合并进本地 `RideSettings`（保留本地 BLE 踏频绑定 UUID 与本地偏好，不反向覆盖设备绑定）。
    static func applyRemoteProfile(
        _ remoteProfile: RemoteUserProfile,
        to settings: RideSettings
    ) -> (settings: RideSettings, didChange: Bool) {
        var updated = settings
        var didChange = false

        if let maxHr = remoteProfile.maxHr,
           PhysiologyBounds.validMaxHeartRateRange.contains(maxHr),
           updated.maxHeartRate != maxHr {
            updated.maxHeartRate = maxHr
            didChange = true
        }
        if let restHr = remoteProfile.restHr,
           PhysiologyBounds.validRestingHeartRateRange.contains(restHr),
           restHr <= updated.maxHeartRate - PhysiologyBounds.minHeartRateReserveSpread,
           updated.restingHeartRate != restHr {
            updated.restingHeartRate = restHr
            didChange = true
        }
        if let maxLocked = remoteProfile.maxHrLocked,
           updated.isMaxHeartRateLockedManually != maxLocked {
            updated.isMaxHeartRateLockedManually = maxLocked
            didChange = true
        }
        if let restLocked = remoteProfile.restHrLocked,
           updated.isRestingHeartRateLockedManually != restLocked {
            updated.isRestingHeartRateLockedManually = restLocked
            didChange = true
        }
        if let rawBike = remoteProfile.bikeType,
           let parsedBike = BikeType(rawValue: rawBike.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
           updated.bikeType != parsedBike {
            updated.applyBikeTypeDefaults(parsedBike)
            didChange = true
        }
        if let riderWeight = remoteProfile.riderWeightKg,
           riderWeight.isFinite,
           PhysiologyBounds.validRiderWeightKgRange.contains(riderWeight) {
            if abs(updated.riderWeightKg - riderWeight) >= 0.05 {
                updated.riderWeightKg = riderWeight
                didChange = true
            }
            if !updated.hasCustomRiderWeight {
                updated.hasCustomRiderWeight = true
                didChange = true
            }
        }
        if let bikeWeight = remoteProfile.bikeWeightKg,
           bikeWeight.isFinite,
           PhysiologyBounds.validBikeWeightKgRange.contains(bikeWeight),
           abs(updated.bikeWeightKg - bikeWeight) >= 0.05 {
            updated.bikeWeightKg = bikeWeight
            didChange = true
        }
        if let remoteDrivetrain = remoteProfile.di2Drivetrain,
           updated.di2DrivetrainConfig != remoteDrivetrain {
            updated.di2DrivetrainConfig = remoteDrivetrain
            didChange = true
        }
        if let remoteUpdatedAt = remoteProfile.updatedAt {
            let localStamp = updated.profileUpdatedAt.map { Int64($0.timeIntervalSince1970.rounded()) }
            let remoteStamp = Int64(remoteUpdatedAt.timeIntervalSince1970.rounded())
            if localStamp != remoteStamp {
                updated.profileUpdatedAt = remoteUpdatedAt
                didChange = true
            }
        }
        return (updated, didChange)
    }

    /// 裁决本地档案与远端档案的双向同步方向。
    static func resolve(
        local: RideSettings,
        remote: RemoteUserProfile?,
        localNeedsSync: Bool
    ) -> Resolution {
        guard let remote else {
            return localNeedsSync ? .pushLocal : .upToDate
        }

        if !remote.hasPersistedRemoteProfile {
            return .pushLocal
        }

        if let remoteUpdatedAt = remote.updatedAt {
            if let localUpdatedAt = local.profileUpdatedAt {
                let delta = remoteUpdatedAt.timeIntervalSince(localUpdatedAt)
                if delta > timestampEqualityToleranceSeconds {
                    let merged = applyRemoteProfile(remote, to: local)
                    return .pullRemote(merged.settings)
                }
                if delta < -timestampEqualityToleranceSeconds {
                    return .pushLocal
                }
                // 两者时间戳近似相等：若远端缺少核心车种/体重字段或本地签名尚未同步，则补推本地
                if remote.isMissingCoreVehicleOrWeightFields || localNeedsSync {
                    return .pushLocal
                }
                return .upToDate
            } else {
                // 本地无 profileUpdatedAt（例如换新机、切号复位或老版本首次升级）：
                // 无论远端是否缺核心车种/体重字段，必须先将远端已持久化的全部非空字段合并进本地，
                // 绝不直接 pushLocal 用出厂默认值（190/60/road）覆盖云端真实档案；若远端缺字段则合并后再补推。
                let merged = applyRemoteProfile(remote, to: local)
                if remote.isMissingCoreVehicleOrWeightFields {
                    return .pullRemoteAndPushBackfill(merged.settings)
                }
                return .pullRemote(merged.settings)
            }
        }

        // 远端无 updatedAt（兼容旧版服务端）：若本地同样无 profileUpdatedAt（如切号复位或换新机）且远端已持久化档案字段，
        // 必须先合并远端非空字段再补推缺省字段，绝不反向覆盖云端已保存心率/车种。
        if local.profileUpdatedAt == nil {
            let merged = applyRemoteProfile(remote, to: local)
            if remote.isMissingCoreVehicleOrWeightFields || localNeedsSync {
                return .pullRemoteAndPushBackfill(merged.settings)
            }
            if merged.didChange {
                return .pullRemote(merged.settings)
            }
            return .upToDate
        }
        if remote.isMissingCoreVehicleOrWeightFields || localNeedsSync {
            return .pushLocal
        }
        return .upToDate
    }
}

/// 个人服务器双向云端同步实现（支持注入自定义 `URLSession`、`TrackFileStoreProtocol` 与 `UserDefaults` 以便单元测试）。
nonisolated final class RideSyncService: RideSyncServiceProtocol, Sendable {
    static let shared = RideSyncService()

    private static let requestTimeoutSeconds: TimeInterval = 15

    private enum StorageKey {
        static let legacyLastIncrementalSyncAt = "VeloPro.RideSync.LastIncrementalSyncAt"
        static let legacySyncCursorMigrated = "VeloPro.RideSync.LegacySyncCursorMigrated"

        static func lastIncrementalSyncAt(for userID: String) -> String {
            "VeloPro.RideSync.LastIncrementalSyncAt.\(userID)"
        }

        static func lastSyncedProfileSignature(for userID: String) -> String {
            "VeloPro.RideSync.LastSyncedProfileSignature.\(userID)"
        }
    }

    private struct ActiveSyncHandle: Sendable {
        let generation: UInt64
        let cancel: @Sendable () -> Void
        let completion: Task<Void, Never>
    }

    private struct ActiveSyncState: Sendable {
        var generation: UInt64 = 0
        var activeHandle: ActiveSyncHandle?
    }

    private struct InFlightUploadHandle: Sendable {
        let token: UUID
        let cancel: @Sendable () -> Void
        let completion: Task<Void, Never>
    }

    private struct InFlightUploadRegistry: Sendable {
        var active: [UUID: [UUID: InFlightUploadHandle]] = [:]
        var preFinishedTokens: Set<UUID> = []
    }

    private struct BackgroundMutationRegistry: Sendable {
        var active: [UUID: Task<Void, Never>] = [:]
        var preFinishedTokens: Set<UUID> = []
    }

    private let session: URLSession
    private let trackStore: any TrackFileStoreProtocol
    private let tombstoneStore: RideSyncTombstoneStore
    private let identityStore: any RideUserIdentityStoreProtocol
    private let analysisCacheStore: RideAnalysisCacheStore
    private nonisolated(unsafe) let userDefaults: UserDefaults
    private let lastSyncState: Mutex<[String: Date?]>
    private let inFlightTrackFetches: Mutex<[UUID: (token: UUID, task: Task<[TrackPoint], Error>)]>
    private let inFlightUploads: Mutex<InFlightUploadRegistry>
    private let backgroundMutationTasks: Mutex<BackgroundMutationRegistry>
    private let canonicalRedirectMap: Mutex<[UUID: UUID]>
    private let activeSyncState: Mutex<ActiveSyncState>

    static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = requestTimeoutSeconds
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }

    init(
        session: URLSession = RideSyncService.makeDefaultSession(),
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        tombstoneStore: RideSyncTombstoneStore = .shared,
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared,
        analysisCacheStore: RideAnalysisCacheStore = .shared,
        userDefaults: UserDefaults = .standard
    ) {
        self.session = session
        self.trackStore = trackStore
        self.tombstoneStore = tombstoneStore
        self.identityStore = identityStore
        self.analysisCacheStore = analysisCacheStore
        self.userDefaults = userDefaults
        self.lastSyncState = Mutex([:])
        self.inFlightTrackFetches = Mutex([:])
        self.inFlightUploads = Mutex(InFlightUploadRegistry())
        self.backgroundMutationTasks = Mutex(BackgroundMutationRegistry())
        self.canonicalRedirectMap = Mutex([:])
        self.activeSyncState = Mutex(ActiveSyncState())
    }

    private func normalizedUserID(_ raw: String? = nil) -> String {
        let resolved = (raw ?? identityStore.currentUserID()).trimmingCharacters(in: .whitespacesAndNewlines)
        return resolved.isEmpty ? "default" : resolved
    }

    private func loadIncrementalSyncCursorLocked(
        for userID: String,
        cache: inout [String: Date?]
    ) -> Date? {
        if let existing = cache[userID] {
            return existing
        }

        let namespacedKey = StorageKey.lastIncrementalSyncAt(for: userID)
        if userDefaults.object(forKey: namespacedKey) == nil,
           !userDefaults.bool(forKey: StorageKey.legacySyncCursorMigrated) {
            if let legacyTimestamp = userDefaults.object(forKey: StorageKey.legacyLastIncrementalSyncAt) as? Double {
                userDefaults.set(legacyTimestamp, forKey: namespacedKey)
            }
            userDefaults.removeObject(forKey: StorageKey.legacyLastIncrementalSyncAt)
            userDefaults.set(true, forKey: StorageKey.legacySyncCursorMigrated)
        }

        let storedTimestamp = userDefaults.object(forKey: namespacedKey) as? Double
        let resolvedDate = storedTimestamp.map { Date(timeIntervalSince1970: $0) }
        cache[userID] = resolvedDate
        return resolvedDate
    }

    var lastIncrementalSyncAt: Date? {
        let userID = normalizedUserID()
        return lastSyncState.withLock { cache in
            loadIncrementalSyncCursorLocked(for: userID, cache: &cache)
        }
    }

    func clearIncrementalSyncCursor() {
        let userID = normalizedUserID()
        lastSyncState.withLock { cache in
            cache[userID] = .some(nil)
            userDefaults.removeObject(forKey: StorageKey.lastIncrementalSyncAt(for: userID))
        }
    }

    func cancelInFlightTrackFetch(for rideID: UUID) {
        let removed = inFlightTrackFetches.withLock { tasks in
            tasks.removeValue(forKey: rideID)
        }
        removed?.task.cancel()
    }

    func cancelAllInFlightTrackFetches() {
        let allTasks = inFlightTrackFetches.withLock { tasks -> [Task<[TrackPoint], Error>] in
            let current = tasks.values.map(\.task)
            tasks.removeAll()
            return current
        }
        for task in allTasks {
            task.cancel()
        }
    }

    func canonicalRideIDRedirect(for rideID: UUID) -> UUID? {
        canonicalRedirectMap.withLock { map in
            var current = rideID
            var visited = Set<UUID>([current])
            while let next = map[current], visited.insert(next).inserted {
                current = next
            }
            return current == rideID ? nil : current
        }
    }

    private func recordCanonicalRedirect(from oldID: UUID, to canonicalID: UUID) {
        guard oldID != canonicalID else { return }
        canonicalRedirectMap.withLock { map in
            if map.count > 128 {
                map.removeAll()
            }
            map[oldID] = canonicalID
        }
    }

    /// 登记单条骑行在途上传句柄，供删除前排空或切号隔离取消。
    /// 若完成任务在登记前已率先结束，通过 `preFinishedTokens` 消解竞态，防止残留陈旧句柄。
    private func registerInFlightUpload(_ handle: InFlightUploadHandle, for rideID: UUID) {
        inFlightUploads.withLock { registry in
            if registry.preFinishedTokens.remove(handle.token) != nil {
                return
            }
            registry.active[rideID, default: [:]][handle.token] = handle
        }
    }

    private func unregisterInFlightUpload(token: UUID, for rideID: UUID) {
        inFlightUploads.withLock { registry in
            if registry.active[rideID]?.removeValue(forKey: token) != nil {
                if registry.active[rideID]?.isEmpty == true {
                    registry.active.removeValue(forKey: rideID)
                }
            } else {
                registry.preFinishedTokens.insert(token)
            }
        }
    }

    private func nextUndrainedInFlightUploads(
        for rideID: UUID?,
        excluding drainedTokens: Set<UUID>
    ) -> [InFlightUploadHandle]? {
        let handles: [InFlightUploadHandle] = inFlightUploads.withLock { registry in
            if let rideID {
                guard let bucket = registry.active[rideID], !bucket.isEmpty else { return [] }
                return bucket.values.filter { !drainedTokens.contains($0.token) }
            }
            return registry.active.values
                .flatMap { $0.values }
                .filter { !drainedTokens.contains($0.token) }
        }
        return handles.isEmpty ? nil : handles
    }

    /// 统一执行带结构化取消传播与自注销保障的单条骑行上传：
    /// 外部任务取消或 `cancelAndWaitInFlightUpload` 触发时均会立即取消底层 `networkTask`，
    /// 并确保当前世代令牌在返回前已完成自注销，绝不误删同 `rideID` 的新上传。
    private func runTrackedUpload(
        rideID: UUID,
        payload: RideUploadPayload,
        settings: RideSettings,
        userID: String
    ) async throws -> RideSyncReceipt {
        let token = UUID()
        let networkTask = Task<RideSyncReceipt, Error> { [self] in
            try await self.uploadRide(payload, settings: settings, userID: userID)
        }
        let completionTask = Task<Void, Never> { [self] in
            defer {
                self.unregisterInFlightUpload(token: token, for: rideID)
            }
            await withTaskCancellationHandler {
                _ = try? await networkTask.value
            } onCancel: {
                networkTask.cancel()
            }
        }
        let handle = InFlightUploadHandle(
            token: token,
            cancel: {
                networkTask.cancel()
                completionTask.cancel()
            },
            completion: completionTask
        )
        registerInFlightUpload(handle, for: rideID)

        return try await withTaskCancellationHandler {
            do {
                let receipt = try await networkTask.value
                await completionTask.value
                return receipt
            } catch {
                await completionTask.value
                throw error
            }
        } onCancel: {
            handle.cancel()
        }
    }

    /// 取消并等待指定 `rideID` 全部在途上传彻底结束后再返回（防止删除前并发 POST 与 DELETE 竞态复活）。
    func cancelAndWaitInFlightUpload(for rideID: UUID) async {
        var drainedTokens = Set<UUID>()
        while let handles = nextUndrainedInFlightUploads(for: rideID, excluding: drainedTokens) {
            for handle in handles {
                drainedTokens.insert(handle.token)
                handle.cancel()
            }
            for handle in handles {
                await handle.completion.value
            }
        }
    }

    private func cancelAndDrainAllInFlightUploads() async {
        var drainedTokens = Set<UUID>()
        while let handles = nextUndrainedInFlightUploads(for: nil, excluding: drainedTokens) {
            for handle in handles {
                drainedTokens.insert(handle.token)
                handle.cancel()
            }
            for handle in handles {
                await handle.completion.value
            }
        }
    }

    /// 登记删除/墓碑/后台上传等异步变更任务，确保账号切换前全部安全排空，杜绝跨账号脏写。
    func registerBackgroundMutationTask(_ task: Task<Void, Never>) {
        let token = UUID()
        let trackedCompletion = Task<Void, Never> { [self] in
            defer {
                self.backgroundMutationTasks.withLock { registry in
                    if registry.active.removeValue(forKey: token) == nil {
                        registry.preFinishedTokens.insert(token)
                    }
                }
            }
            await task.value
        }
        backgroundMutationTasks.withLock { registry in
            if registry.preFinishedTokens.remove(token) != nil {
                return
            }
            registry.active[token] = trackedCompletion
        }
    }

    private func nextUndrainedBackgroundMutationTasks(
        excluding drainedTokens: Set<UUID>
    ) -> [(token: UUID, task: Task<Void, Never>)]? {
        let entries = backgroundMutationTasks.withLock { registry in
            registry.active
                .filter { !drainedTokens.contains($0.key) }
                .map { (token: $0.key, task: $0.value) }
        }
        return entries.isEmpty ? nil : entries
    }

    private func drainBackgroundMutationTasks() async {
        var drainedTokens = Set<UUID>()
        while let entries = nextUndrainedBackgroundMutationTasks(excluding: drainedTokens) {
            for entry in entries {
                drainedTokens.insert(entry.token)
            }
            for entry in entries {
                await entry.task.value
            }
        }
    }

    /// 取消并排空当前在途的 `syncAll`、单条上传、后台删除/墓碑变更与轨迹拉取任务（用于账号切换前彻底隔离旧账号异步写回）。
    func cancelAndDrainActiveSync() async {
        cancelAllInFlightTrackFetches()
        var drainedSyncGenerations = Set<UInt64>()
        var hasPendingWork = true
        while hasPendingWork {
            let handleToDrain: ActiveSyncHandle? = activeSyncState.withLock { state in
                state.generation &+= 1
                guard let current = state.activeHandle,
                      !drainedSyncGenerations.contains(current.generation) else {
                    state.activeHandle?.cancel()
                    return nil
                }
                current.cancel()
                return current
            }
            if let handleToDrain {
                drainedSyncGenerations.insert(handleToDrain.generation)
                await handleToDrain.completion.value
            }
            await cancelAndDrainAllInFlightUploads()
            await drainBackgroundMutationTasks()
            hasPendingWork = activeSyncState.withLock { state in
                if let active = state.activeHandle {
                    return !drainedSyncGenerations.contains(active.generation)
                }
                return false
            }
                || !inFlightUploads.withLock { $0.active.isEmpty }
                || !backgroundMutationTasks.withLock { $0.active.isEmpty }
        }
        canonicalRedirectMap.withLock { $0.removeAll() }
    }

    private func isSyncStillValid(pinnedUserID: String, syncGeneration: UInt64) -> Bool {
        guard !Task.isCancelled else { return false }
        guard normalizedUserID() == pinnedUserID else { return false }
        return activeSyncState.withLock { $0.generation == syncGeneration }
    }

    private func setLastIncrementalSyncAt(_ date: Date, for userID: String? = nil) {
        let resolvedUserID = normalizedUserID(userID)
        lastSyncState.withLock { cache in
            cache[resolvedUserID] = date
            userDefaults.set(date.timeIntervalSince1970, forKey: StorageKey.lastIncrementalSyncAt(for: resolvedUserID))
        }
    }

    private static func profileSyncSignature(for settings: RideSettings) -> String {
        let rider = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), settings.riderWeightKg)
        let bike = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), settings.bikeWeightKg)
        let maxLocked = settings.isMaxHeartRateLockedManually ? "1" : "0"
        let restLocked = settings.isRestingHeartRateLockedManually ? "1" : "0"
        let drivetrain = settings.di2DrivetrainConfig.fingerprintToken
        return "\(settings.maxHeartRate)|\(settings.restingHeartRate)|\(maxLocked)|\(restLocked)|\(settings.bikeType.rawValue)|\(rider)|\(bike)|\(drivetrain)"
    }

    func needsUserProfileSync(settings: RideSettings) -> Bool {
        needsUserProfileSync(settings: settings, for: normalizedUserID())
    }

    private func needsUserProfileSync(settings: RideSettings, for userID: String) -> Bool {
        guard settings.hasConfiguredServer else { return false }
        let currentSignature = Self.profileSyncSignature(for: settings)
        let storedSignature = userDefaults.string(forKey: StorageKey.lastSyncedProfileSignature(for: userID))
        return storedSignature != currentSignature
    }

    private func recordSyncedUserProfile(_ settings: RideSettings, for userID: String) {
        userDefaults.set(
            Self.profileSyncSignature(for: settings),
            forKey: StorageKey.lastSyncedProfileSignature(for: userID)
        )
    }

    // MARK: - 单次上传

    func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt {
        let pinnedUserID = normalizedUserID()
        return try await uploadRide(payload, settings: settings, userID: pinnedUserID)
    }

    private func uploadRide(
        _ payload: RideUploadPayload,
        settings: RideSettings,
        userID: String
    ) async throws -> RideSyncReceipt {
        let body = try makeEncoder().encode(payload)
        let request = try makeRequest(path: "api/rides", method: "POST", settings: settings, userID: userID, body: body)
        let (data, response) = try await performRequest(request)

        guard (200..<300).contains(response.statusCode) else {
            throw RideSyncError.httpError(statusCode: response.statusCode)
        }
        return try makeDecoder().decode(RideSyncReceipt.self, from: data)
    }

    @MainActor
    func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool {
        await uploadReturningCanonicalID(ride: ride, trackPoints: trackPoints, settings: settings) != nil
    }

    @MainActor
    func uploadReturningCanonicalID(
        ride: RideRecord,
        trackPoints: [TrackPoint],
        settings: RideSettings
    ) async -> UUID? {
        guard settings.hasConfiguredServer else {
            return nil
        }
        guard !ride.isDeleted, let modelContext = ride.modelContext else {
            return nil
        }

        let rideID = ride.id
        let pinnedUserID = normalizedUserID()
        let payload = ride.makeUploadPayload(trackPoints: trackPoints)

        do {
            let receipt = try await runTrackedUpload(
                rideID: rideID,
                payload: payload,
                settings: settings,
                userID: pinnedUserID
            )
            guard !Task.isCancelled, normalizedUserID() == pinnedUserID, !ride.isDeleted, ride.modelContext != nil else {
                return nil
            }
            if let canonicalID = Self.parseCanonicalUUID(receipt.serverId), canonicalID != ride.id {
                await convergeRedirectedUpload(
                    localRide: ride,
                    canonicalID: canonicalID,
                    receipt: receipt,
                    trackPoints: trackPoints,
                    modelContext: modelContext,
                    activeUserID: pinnedUserID
                )
                return canonicalID
            } else {
                ride.syncStatus = .synced
                ride.serverId = receipt.serverId
                ride.syncedAt = receipt.syncedAt
                try? modelContext.save()
                return ride.id
            }
        } catch is CancellationError {
            return nil
        } catch {
            guard !Task.isCancelled, normalizedUserID() == pinnedUserID, !ride.isDeleted, ride.modelContext != nil else {
                return nil
            }
            ride.syncStatus = .failed
            try? ride.modelContext?.save()
            return nil
        }
    }

    private static func parseCanonicalUUID(_ raw: String?) -> UUID? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return UUID(uuidString: trimmed)
    }

    @MainActor
    private func convergeRedirectedUpload(
        localRide: RideRecord,
        canonicalID: UUID,
        receipt: RideSyncReceipt,
        trackPoints: [TrackPoint],
        modelContext: ModelContext,
        activeUserID: String
    ) async {
        guard normalizedUserID() == activeUserID, !localRide.isDeleted, localRide.modelContext != nil else {
            return
        }
        let oldID = localRide.id
        let oldTrackPath = localRide.trackFileRelativePath
        let oldCanonicalPath = trackStore.relativePath(for: oldID)

        let existingDescriptor = FetchDescriptor<RideRecord>(
            predicate: #Predicate<RideRecord> { record in
                record.id == canonicalID
            }
        )
        let existingCanonical = ((try? modelContext.fetch(existingDescriptor)) ?? [])
            .first(where: { !$0.isDeleted })
        if let existingCanonical {
            existingCanonical.syncStatus = .synced
            existingCanonical.serverId = receipt.serverId
            existingCanonical.syncedAt = receipt.syncedAt
            if existingCanonical.healthKitWorkoutUUID == nil {
                existingCanonical.healthKitWorkoutUUID = localRide.healthKitWorkoutUUID
            }
            // 原生 VeloPro 记录（importAlgorithmVersion == nil）绝不被重定向的导入记录反向污染；
            // 仅当规范记录本身已为 HealthKit 导入记录时保留更高导入算法版本。
            if let existingVersion = existingCanonical.importAlgorithmVersion,
               let localVersion = localRide.importAlgorithmVersion {
                existingCanonical.importAlgorithmVersion = max(existingVersion, localVersion)
            }
            if (existingCanonical.locationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty,
               let loc = localRide.locationName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !loc.isEmpty {
                existingCanonical.locationName = loc
            }
            modelContext.delete(localRide)
            do {
                try modelContext.save()
            } catch {
                modelContext.rollback()
                return
            }
        } else {
            var didWriteCanonicalTrackFile = false
            let canonicalTrackPath: String
            if !trackPoints.isEmpty {
                do {
                    canonicalTrackPath = try await trackStore.saveTrackPoints(trackPoints, for: canonicalID)
                    didWriteCanonicalTrackFile = true
                } catch {
                    return
                }
            } else {
                canonicalTrackPath = trackStore.relativePath(for: canonicalID)
            }

            guard normalizedUserID() == activeUserID, !localRide.isDeleted, localRide.modelContext != nil else {
                if didWriteCanonicalTrackFile, canonicalTrackPath != oldTrackPath {
                    try? await trackStore.deleteTrackFile(relativePath: canonicalTrackPath)
                }
                return
            }

            let canonicalRecord = RideRecord(
                id: canonicalID,
                title: localRide.title,
                startDate: localRide.startDate,
                endDate: localRide.endDate,
                totalDistance: localRide.totalDistance,
                movingTime: localRide.movingTime,
                elapsedTime: localRide.elapsedTime,
                totalElevationGain: localRide.totalElevationGain,
                totalElevationLoss: localRide.totalElevationLoss,
                averageMovingSpeed: localRide.averageMovingSpeed,
                maxSpeed: localRide.maxSpeed,
                averageHeartRate: localRide.averageHeartRate,
                maxHeartRate: localRide.maxHeartRate,
                averagePower: localRide.averagePower,
                maxPower: localRide.maxPower,
                normalizedPowerWatts: localRide.normalizedPowerWatts,
                activeCalories: localRide.activeCalories,
                heartRateZoneSeconds: localRide.heartRateZoneSeconds,
                trackFileRelativePath: canonicalTrackPath,
                trackPointCount: localRide.trackPointCount,
                healthKitWorkoutUUID: localRide.healthKitWorkoutUUID,
                importAlgorithmVersion: localRide.importAlgorithmVersion,
                syncStatus: .synced,
                serverId: receipt.serverId,
                updatedAt: localRide.updatedAt,
                syncedAt: receipt.syncedAt,
                locationName: localRide.locationName,
                averageCadence: localRide.averageCadence,
                maxCadence: localRide.maxCadence
            )
            modelContext.delete(localRide)
            modelContext.insert(canonicalRecord)
            do {
                try modelContext.save()
            } catch {
                modelContext.rollback()
                if didWriteCanonicalTrackFile, canonicalTrackPath != oldTrackPath {
                    try? await trackStore.deleteTrackFile(relativePath: canonicalTrackPath)
                }
                return
            }
        }

        guard normalizedUserID() == activeUserID else {
            return
        }
        recordCanonicalRedirect(from: oldID, to: canonicalID)
        await cleanupSupersededLocalRideArtifacts(
            rideID: oldID,
            previousPath: oldTrackPath,
            canonicalPath: oldCanonicalPath,
            activeUserID: activeUserID
        )
    }

    private func cleanupSupersededLocalRideArtifacts(
        rideID: UUID,
        previousPath: String,
        canonicalPath: String,
        activeUserID: String
    ) async {
        cancelInFlightTrackFetch(for: rideID)
        if !previousPath.isEmpty {
            try? await trackStore.deleteTrackFile(relativePath: previousPath)
        }
        if canonicalPath != previousPath, !canonicalPath.isEmpty {
            try? await trackStore.deleteTrackFile(relativePath: canonicalPath)
        }
        await RideRouteSnapshotStore.shared.removeSnapshots(for: rideID)
        if analysisCacheStore === RideAnalysisCacheStore.shared {
            await RideAnalysisService.shared.deleteCachedReport(for: rideID)
        } else {
            await analysisCacheStore.delete(for: rideID, userID: activeUserID)
        }
    }

    // MARK: - 双向合并同步与老用户首次迁移

    /// 升级版首次生成同步身份码时，将本地已有 `.synced` 记录平滑标记为 `.pendingUpload`，
    /// 确保老用户历史自动安全上传至自己的独立云端目录；全新安装（0 条本地记录）直接拥有空白独立库。
    @MainActor
    @discardableResult
    func migrateLegacySyncedRidesIfNeeded(modelContext: ModelContext) throws -> Int {
        _ = identityStore.currentUserID()
        guard identityStore.isNewlyProvisionedOnUpgrade else {
            return 0
        }

        let localRides = try modelContext.fetch(FetchDescriptor<RideRecord>())
        var migratedCount = 0
        for ride in localRides where ride.syncStatus == .synced {
            ride.syncStatus = .pendingUpload
            ride.syncedAt = nil
            migratedCount += 1
        }
        if migratedCount > 0 {
            try modelContext.save()
        }
        clearIncrementalSyncCursor()
        identityStore.markUpgradeMigrationCompleted()
        return migratedCount
    }

    @MainActor
    func syncAll(modelContext: ModelContext, settings: RideSettings) async throws -> RideSyncSummary {
        try await syncAll(
            modelContext: modelContext,
            settings: settings,
            forceFullSync: false,
            onRemoteProfileMerged: nil
        )
    }

    @MainActor
    func syncAll(
        modelContext: ModelContext,
        settings: RideSettings,
        forceFullSync: Bool
    ) async throws -> RideSyncSummary {
        try await syncAll(
            modelContext: modelContext,
            settings: settings,
            forceFullSync: forceFullSync,
            onRemoteProfileMerged: nil
        )
    }

    @MainActor
    func syncAll(
        modelContext: ModelContext,
        settings: RideSettings,
        forceFullSync: Bool,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)?
    ) async throws -> RideSyncSummary {
        guard settings.hasConfiguredServer else {
            throw RideSyncError.invalidServerURL
        }

        // 通过单槽世代号串行化全部 syncAll，并在账号切换时可由 cancelAndDrainActiveSync 彻底取消并排空
        var assignedGeneration: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let priorCompletion: Task<Void, Never>? = activeSyncState.withLock { state in
                if let active = state.activeHandle {
                    return active.completion
                }
                state.generation &+= 1
                assignedGeneration = state.generation
                return nil
            }
            if let priorCompletion {
                await priorCompletion.value
                continue
            }
            break
        }

        let pinnedUserID = normalizedUserID()
        let syncGeneration = assignedGeneration
        let summaryTask = Task<RideSyncSummary, Error> { @MainActor in
            defer {
                self.activeSyncState.withLock { state in
                    if state.activeHandle?.generation == syncGeneration {
                        state.activeHandle = nil
                    }
                }
            }
            return try await self.performSyncAll(
                modelContext: modelContext,
                settings: settings,
                forceFullSync: forceFullSync,
                pinnedUserID: pinnedUserID,
                syncGeneration: syncGeneration,
                onRemoteProfileMerged: onRemoteProfileMerged
            )
        }
        let completionTask = Task<Void, Never> {
            _ = try? await summaryTask.value
        }

        let installed = activeSyncState.withLock { state -> Bool in
            guard state.generation == syncGeneration, state.activeHandle == nil else {
                return false
            }
            state.activeHandle = ActiveSyncHandle(
                generation: syncGeneration,
                cancel: { summaryTask.cancel() },
                completion: completionTask
            )
            return true
        }
        guard installed else {
            summaryTask.cancel()
            await completionTask.value
            throw CancellationError()
        }

        return try await withTaskCancellationHandler {
            try await summaryTask.value
        } onCancel: {
            summaryTask.cancel()
        }
    }

    @MainActor
    private func performSyncAll(
        modelContext: ModelContext,
        settings: RideSettings,
        forceFullSync: Bool,
        pinnedUserID: String,
        syncGeneration: UInt64,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)?
    ) async throws -> RideSyncSummary {
        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            throw CancellationError()
        }

        // ⓪ 升级版首次建 ID 时平滑迁移本地旧 `.synced` 记录至待上传队列
        try migrateLegacySyncedRidesIfNeeded(modelContext: modelContext)
        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            throw CancellationError()
        }

        // ① 严格按顺序第一步：先清空离线待删队列（向服务器发 DELETE）
        let pendingDeletes = tombstoneStore.pendingDeleteRideIDs(for: pinnedUserID).sorted { $0.uuidString < $1.uuidString }
        for rideID in pendingDeletes {
            guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                throw CancellationError()
            }
            switch await deleteRemoteRideWithStatus(rideID: rideID, settings: settings, userID: pinnedUserID) {
            case .deleted:
                guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                    throw CancellationError()
                }
                tombstoneStore.removePendingDeleteRideID(rideID, userID: pinnedUserID)
            case .unauthorized:
                throw RideSyncError.unauthorized
            case .failed:
                break
            }
        }

        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            throw CancellationError()
        }

        // ② 有序逐条上传本地 pendingUpload / failed 记录（排除无效短测试记录与待删队列；单条失败不中断后续上传）
        let localRides = try modelContext.fetch(FetchDescriptor<RideRecord>())
        let pendingRides = localRides
            .filter { ride in
                guard ride.syncStatus == .pendingUpload || ride.syncStatus == .failed else {
                    return false
                }
                guard !tombstoneStore.pendingDeleteRideIDs(for: pinnedUserID).contains(ride.id) else {
                    return false
                }
                return !RideRecord.shouldExcludeFromCloudSync(
                    totalDistance: ride.totalDistance,
                    movingTime: ride.movingTime,
                    trackPointCount: ride.trackPointCount
                )
            }
            .sorted { $0.startDate < $1.startDate }

        var uploadedCount = 0
        var failedCount = 0

        for ride in pendingRides {
            guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                throw CancellationError()
            }
            guard !ride.isDeleted, ride.modelContext != nil else {
                continue
            }
            let rideID = ride.id
            let points: [TrackPoint]
            do {
                let loadedPoints = try await trackStore.loadTrackPoints(relativePath: ride.trackFileRelativePath)
                guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                    throw CancellationError()
                }
                guard !ride.isDeleted, ride.modelContext != nil else {
                    continue
                }
                if ride.trackPointCount > 0, loadedPoints.isEmpty {
                    ride.syncStatus = .failed
                    failedCount += 1
                    continue
                }
                points = loadedPoints
            } catch {
                if error is CancellationError { throw error }
                guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                    throw CancellationError()
                }
                guard !ride.isDeleted, ride.modelContext != nil else {
                    continue
                }
                if ride.trackPointCount == 0 {
                    points = []
                } else {
                    ride.syncStatus = .failed
                    failedCount += 1
                    continue
                }
            }

            let payload = ride.makeUploadPayload(trackPoints: points)
            do {
                let receipt = try await runTrackedUpload(
                    rideID: rideID,
                    payload: payload,
                    settings: settings,
                    userID: pinnedUserID
                )
                guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                    throw CancellationError()
                }
                guard !ride.isDeleted, ride.modelContext != nil else {
                    continue
                }
                if let canonicalID = Self.parseCanonicalUUID(receipt.serverId), canonicalID != ride.id {
                    await convergeRedirectedUpload(
                        localRide: ride,
                        canonicalID: canonicalID,
                        receipt: receipt,
                        trackPoints: points,
                        modelContext: modelContext,
                        activeUserID: pinnedUserID
                    )
                } else {
                    ride.syncStatus = .synced
                    ride.serverId = receipt.serverId
                    ride.syncedAt = receipt.syncedAt
                }
                uploadedCount += 1
            } catch RideSyncError.unauthorized {
                if isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration),
                   !ride.isDeleted, ride.modelContext != nil {
                    ride.syncStatus = .failed
                    try? modelContext.save()
                }
                throw RideSyncError.unauthorized
            } catch {
                if error is CancellationError {
                    guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                        throw error
                    }
                    // 若仅被单条删除触发的 cancelAndWaitInFlightUpload 取消，跳过该条继续同步其余记录
                    continue
                }
                guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                    throw CancellationError()
                }
                if !ride.isDeleted, ride.modelContext != nil {
                    ride.syncStatus = .failed
                }
                failedCount += 1
            }
        }

        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            throw CancellationError()
        }

        if !pendingRides.isEmpty {
            try? modelContext.save()
        }

        // 并行同步云端 HealthKit 忽略名单与双向合并用户档案（互不依赖，全程钉死 pinnedUserID）
        async let ignoredSyncTask: Void = syncIgnoredHealthKitUUIDs(
            settings: settings,
            userID: pinnedUserID,
            syncGeneration: syncGeneration
        )
        async let profileReconcileTask = reconcileUserProfileInternal(
            settings: settings,
            pinnedUserID: pinnedUserID,
            syncGeneration: syncGeneration,
            onRemoteProfileMerged: onRemoteProfileMerged
        )
        _ = await ignoredSyncTask
        let effectiveSettings = await profileReconcileTask

        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            throw CancellationError()
        }

        // ③ 拉取云端记录：本地非空且存在增量游标时极速增量拉取，本地为空（换机/重装）或强制全量时全量恢复
        let shouldUseIncremental = !forceFullSync && !localRides.isEmpty
        var queryItems: [URLQueryItem] = []
        let pinnedCursor = lastSyncState.withLock { cache in
            loadIncrementalSyncCursorLocked(for: pinnedUserID, cache: &cache)
        }
        if shouldUseIncremental, let lastSyncDate = pinnedCursor {
            queryItems.append(
                URLQueryItem(name: "since", value: Self.formatISO8601UTC(lastSyncDate))
            )
        }

        let listRequest = try makeRequest(
            path: "api/rides",
            method: "GET",
            queryItems: queryItems,
            settings: effectiveSettings,
            userID: pinnedUserID
        )
        let (listData, listResponse) = try await performRequest(listRequest)
        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            throw CancellationError()
        }
        guard (200..<300).contains(listResponse.statusCode) else {
            throw RideSyncError.httpError(statusCode: listResponse.statusCode)
        }

        let decoder = makeDecoder()
        let remoteRides: [RemoteRideSummary]
        let envelopeServerCursor: Date?
        let envelopeDeletedRideIDs: [UUID]
        if let decodedArray = try? decoder.decode([RemoteRideSummary].self, from: listData) {
            remoteRides = decodedArray
            envelopeServerCursor = nil
            envelopeDeletedRideIDs = []
        } else {
            let envelope = try decoder.decode(RemoteRideListEnvelope.self, from: listData)
            remoteRides = envelope.rides
            envelopeServerCursor = envelope.serverCursor
            envelopeDeletedRideIDs = envelope.deletedRideIds ?? []
        }
        let headerServerCursor = listResponse
            .value(forHTTPHeaderField: "X-Server-Cursor")
            .flatMap(Self.parseISO8601Date)
        let headerDeletedRideIDs: [UUID] = (listResponse.value(forHTTPHeaderField: "X-Deleted-Ride-Ids") ?? "")
            .split(separator: ",")
            .compactMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let liveRemoteRideIDs = Set(remoteRides.map(\.id))
        let remoteDeletedRideIDs = Set(headerDeletedRideIDs + envelopeDeletedRideIDs)
            .subtracting(liveRemoteRideIDs)

        let refreshedLocalRides = (try? modelContext.fetch(FetchDescriptor<RideRecord>())) ?? localRides
        var localByID: [UUID: RideRecord] = [:]
        var localByServerCanonicalID: [UUID: [RideRecord]] = [:]
        var localByHealthKitUUID: [UUID: [RideRecord]] = [:]
        localByID.reserveCapacity(refreshedLocalRides.count)
        for record in refreshedLocalRides where !record.isDeleted && record.modelContext != nil {
            if localByID[record.id] == nil {
                localByID[record.id] = record
            }
            if let redirectedID = Self.parseCanonicalUUID(record.serverId) {
                localByServerCanonicalID[redirectedID, default: []].append(record)
            }
            if let hkUUID = record.healthKitWorkoutUUID {
                localByHealthKitUUID[hkUUID, default: []].append(record)
            }
        }
        var downloadedCount = 0
        var metricUpdatedRideIDs: [UUID] = []
        var metadataOnlyRebinds: [(rideID: UUID, updatedAt: Date)] = []
        var snapshotUpdatedAtRebinds: [(rideID: UUID, previousUpdatedAt: Date, updatedAt: Date)] = []
        var staleTrackInvalidations: [(rideID: UUID, previousPath: String, canonicalPath: String)] = []
        var remotelyDeletedCleanups: [(rideID: UUID, previousPath: String, canonicalPath: String)] = []

        for remote in remoteRides {
            if tombstoneStore.pendingDeleteRideIDs(for: pinnedUserID).contains(remote.id) {
                continue
            }

            // O(1) 哈希索引识别服务端 HealthKit 去重重定向或同源健康记录导致的本地重复壳，统一收敛至 canonical remote.id
            var aliasDuplicates: [RideRecord] = []
            var seenAliasIDs: Set<UUID> = []
            if let redirectedMatches = localByServerCanonicalID[remote.id] {
                for candidate in redirectedMatches
                where candidate.id != remote.id
                    && !candidate.isDeleted
                    && candidate.modelContext != nil
                    && localByID[candidate.id] != nil
                    && seenAliasIDs.insert(candidate.id).inserted {
                    aliasDuplicates.append(candidate)
                }
            }
            if let remoteHK = remote.healthKitWorkoutUUID,
               let hkMatches = localByHealthKitUUID[remoteHK] {
                for candidate in hkMatches
                where candidate.id != remote.id
                    && !candidate.isDeleted
                    && candidate.modelContext != nil
                    && localByID[candidate.id] != nil
                    && seenAliasIDs.insert(candidate.id).inserted {
                    aliasDuplicates.append(candidate)
                }
            }

            if let existing = localByID[remote.id] {
                for dup in aliasDuplicates {
                    if (existing.locationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty,
                       let dupLoc = dup.locationName?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !dupLoc.isEmpty {
                        existing.locationName = dupLoc
                    }
                    remotelyDeletedCleanups.append(
                        (
                            rideID: dup.id,
                            previousPath: dup.trackFileRelativePath,
                            canonicalPath: trackStore.relativePath(for: dup.id)
                        )
                    )
                    modelContext.delete(dup)
                    localByID.removeValue(forKey: dup.id)
                }

                if existing.syncStatus == .synced, remote.updatedAt > existing.updatedAt {
                    let previousUpdatedAt = existing.updatedAt
                    let previousTrackPath = existing.trackFileRelativePath
                    let canonicalTrackPath = trackStore.relativePath(for: remote.id)
                    let remoteAvgHR = remote.averageHeartRate.flatMap { $0 > 0 ? $0 : nil }
                    let remoteMaxHR = remote.maxHeartRate.flatMap { $0 > 0 ? $0 : nil }
                    let remoteAvgCad = remote.averageCadence.flatMap { $0 > 0 ? $0 : nil }
                    let remoteMaxCad = remote.maxCadence.flatMap { $0 > 0 ? $0 : nil }
                    let remoteZones = HeartRateZoneCodec.normalize(remote.heartRateZoneSeconds)
                    let localZones = HeartRateZoneCodec.normalize(existing.heartRateZoneSeconds)

                    // 仅当轨迹几何本身发生变化（起止时间/里程/移动时间/点数变更，如远端裁剪或合并）时才失效本地轨迹与缩略图；
                    // 纯元数据改动（标题/地名）或纯衍生指标重算（功率/卡路里/心率区间）绝不无故删除完好的本地轨迹文件。
                    let didTrackGeometryChange = Self.hasTrackGeometryDifference(
                        local: existing,
                        remote: remote
                    )
                    let didMetricsChange = didTrackGeometryChange || Self.hasDerivedMetricDifference(
                        local: existing,
                        localZones: localZones,
                        remote: remote,
                        remoteAvgHR: remoteAvgHR,
                        remoteMaxHR: remoteMaxHR,
                        remoteAvgCad: remoteAvgCad,
                        remoteMaxCad: remoteMaxCad,
                        remoteZones: remoteZones
                    )

                    existing.title = remote.title
                    existing.locationName = remote.locationName ?? existing.locationName
                    existing.startDate = remote.startDate
                    existing.endDate = remote.endDate
                    existing.totalDistance = remote.totalDistance
                    existing.movingTime = remote.movingTime
                    existing.elapsedTime = remote.elapsedTime
                    existing.totalElevationGain = remote.totalElevationGain
                    existing.totalElevationLoss = remote.totalElevationLoss
                    existing.averageMovingSpeed = remote.averageMovingSpeed
                    existing.maxSpeed = remote.maxSpeed
                    existing.averagePower = remote.averagePower
                    existing.maxPower = remote.maxPower
                    existing.normalizedPowerWatts = remote.normalizedPowerWatts
                    existing.activeCalories = remote.activeCalories
                    existing.averageHeartRate = remoteAvgHR
                    existing.maxHeartRate = remoteMaxHR
                    existing.averageCadence = remoteAvgCad
                    existing.maxCadence = remoteMaxCad
                    existing.heartRateZoneSeconds = remoteZones
                    existing.trackPointCount = max(0, remote.trackPointCount)
                    if didTrackGeometryChange {
                        existing.trackFileRelativePath = canonicalTrackPath
                    }
                    existing.healthKitWorkoutUUID = remote.healthKitWorkoutUUID ?? existing.healthKitWorkoutUUID
                    // 原生 VeloPro 记录（importAlgorithmVersion == nil）在同步合并中恒为 nil；
                    // 仅已导入记录可随远端记录升级导入算法版本。
                    if let existingVersion = existing.importAlgorithmVersion,
                       let remoteImportVersion = remote.importAlgorithmVersion {
                        existing.importAlgorithmVersion = max(existingVersion, remoteImportVersion)
                    }
                    existing.updatedAt = remote.updatedAt
                    existing.syncedAt = remote.syncedAt
                    existing.serverId = remote.serverId

                    if didTrackGeometryChange {
                        staleTrackInvalidations.append(
                            (rideID: remote.id, previousPath: previousTrackPath, canonicalPath: canonicalTrackPath)
                        )
                    } else if RideRouteSnapshotStore.versionTimestamp(for: previousUpdatedAt)
                        != RideRouteSnapshotStore.versionTimestamp(for: remote.updatedAt) {
                        snapshotUpdatedAtRebinds.append(
                            (rideID: remote.id, previousUpdatedAt: previousUpdatedAt, updatedAt: remote.updatedAt)
                        )
                    }

                    if didMetricsChange {
                        metricUpdatedRideIDs.append(remote.id)
                    } else {
                        metadataOnlyRebinds.append((rideID: remote.id, updatedAt: remote.updatedAt))
                    }
                }
            } else {
                let fallbackLocation = remote.locationName ?? aliasDuplicates.compactMap(\.locationName).first(where: {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })
                let restored = RideRecord(
                    id: remote.id,
                    title: remote.title,
                    startDate: remote.startDate,
                    endDate: remote.endDate,
                    totalDistance: remote.totalDistance,
                    movingTime: remote.movingTime,
                    elapsedTime: remote.elapsedTime,
                    totalElevationGain: remote.totalElevationGain,
                    totalElevationLoss: remote.totalElevationLoss,
                    averageMovingSpeed: remote.averageMovingSpeed,
                    maxSpeed: remote.maxSpeed,
                    averageHeartRate: remote.averageHeartRate.flatMap { $0 > 0 ? $0 : nil },
                    maxHeartRate: remote.maxHeartRate.flatMap { $0 > 0 ? $0 : nil },
                    averagePower: remote.averagePower,
                    maxPower: remote.maxPower,
                    normalizedPowerWatts: remote.normalizedPowerWatts,
                    activeCalories: remote.activeCalories,
                    heartRateZoneSeconds: remote.heartRateZoneSeconds,
                    trackFileRelativePath: trackStore.relativePath(for: remote.id),
                    trackPointCount: remote.trackPointCount,
                    healthKitWorkoutUUID: remote.healthKitWorkoutUUID,
                    importAlgorithmVersion: remote.importAlgorithmVersion,
                    syncStatus: .synced,
                    serverId: remote.serverId,
                    updatedAt: remote.updatedAt,
                    syncedAt: remote.syncedAt,
                    locationName: fallbackLocation,
                    averageCadence: remote.averageCadence.flatMap { $0 > 0 ? $0 : nil },
                    maxCadence: remote.maxCadence.flatMap { $0 > 0 ? $0 : nil }
                )
                for dup in aliasDuplicates {
                    remotelyDeletedCleanups.append(
                        (
                            rideID: dup.id,
                            previousPath: dup.trackFileRelativePath,
                            canonicalPath: trackStore.relativePath(for: dup.id)
                        )
                    )
                    modelContext.delete(dup)
                    localByID.removeValue(forKey: dup.id)
                }
                modelContext.insert(restored)
                localByID[remote.id] = restored
                if aliasDuplicates.isEmpty {
                    downloadedCount += 1
                }
            }
        }

        // 同步清理服务端已删除（含 /admin 删除或合并吞并旧段）的本地残留骑行，
        // 严格保护本地新建/编辑待上传（.pendingUpload）及本地隔离短记录（.localOnly）不被误删。
        for deletedID in remoteDeletedRideIDs {
            guard let existing = localByID[deletedID],
                  !existing.isDeleted,
                  existing.modelContext != nil,
                  existing.syncStatus != .pendingUpload,
                  existing.syncStatus != .localOnly,
                  existing.syncStatus == .synced || existing.serverId != nil else {
                continue
            }
            remotelyDeletedCleanups.append(
                (
                    rideID: existing.id,
                    previousPath: existing.trackFileRelativePath,
                    canonicalPath: trackStore.relativePath(for: existing.id)
                )
            )
            modelContext.delete(existing)
            localByID.removeValue(forKey: deletedID)
        }

        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            modelContext.rollback()
            throw CancellationError()
        }

        try modelContext.save()

        for item in remotelyDeletedCleanups {
            guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                throw CancellationError()
            }
            await cleanupSupersededLocalRideArtifacts(
                rideID: item.rideID,
                previousPath: item.previousPath,
                canonicalPath: item.canonicalPath,
                activeUserID: pinnedUserID
            )
        }

        for item in staleTrackInvalidations {
            guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                throw CancellationError()
            }
            if !item.previousPath.isEmpty {
                try? await trackStore.deleteTrackFile(relativePath: item.previousPath)
            }
            if item.canonicalPath != item.previousPath, !item.canonicalPath.isEmpty {
                try? await trackStore.deleteTrackFile(relativePath: item.canonicalPath)
            }
            await RideRouteSnapshotStore.shared.removeSnapshots(for: item.rideID)
        }

        for item in snapshotUpdatedAtRebinds {
            guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
                throw CancellationError()
            }
            await RideRouteSnapshotStore.shared.rebindSnapshotsUpdatedAt(
                for: item.rideID,
                from: item.previousUpdatedAt,
                to: item.updatedAt
            )
        }

        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            throw CancellationError()
        }

        if forceFullSync {
            if analysisCacheStore === RideAnalysisCacheStore.shared {
                await RideAnalysisService.shared.clearCachedReports(forUserID: pinnedUserID)
            } else {
                await analysisCacheStore.clearUser(pinnedUserID)
            }
        } else {
            for rideID in metricUpdatedRideIDs {
                if analysisCacheStore === RideAnalysisCacheStore.shared {
                    await RideAnalysisService.shared.deleteCachedReport(for: rideID)
                } else {
                    await analysisCacheStore.delete(for: rideID, userID: pinnedUserID)
                }
            }
            for item in metadataOnlyRebinds {
                if analysisCacheStore === RideAnalysisCacheStore.shared {
                    await RideAnalysisService.shared.rebindCachedReportUpdatedAt(
                        for: item.rideID,
                        to: item.updatedAt
                    )
                } else if let cached = await analysisCacheStore.load(for: item.rideID, userID: pinnedUserID) {
                    try? await analysisCacheStore.save(cached.withRideUpdatedAt(item.updatedAt), for: pinnedUserID)
                }
            }
        }

        guard isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration) else {
            throw CancellationError()
        }

        let nextCursor = headerServerCursor
            ?? envelopeServerCursor
            ?? remoteRides.compactMap(\.serverCursor).max()
            ?? remoteRides.map(\.syncedAt).max()
            ?? (shouldUseIncremental ? pinnedCursor : nil)
            ?? Date()
        setLastIncrementalSyncAt(nextCursor, for: pinnedUserID)

        return RideSyncSummary(
            uploadedCount: uploadedCount,
            downloadedCount: downloadedCount,
            failedCount: failedCount
        )
    }

    /// 双向合并本地与远端用户档案（先拉取比较 `updatedAt`，远端较新时合并本地并回调，本地较新或远端明确 404/缺字段时主动推送；瞬时网络/5xx/超时绝不反向覆盖）。
    @MainActor
    func reconcileUserProfile(
        settings: RideSettings,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)? = nil
    ) async -> RideSettings {
        let pinnedUserID = normalizedUserID()
        return await reconcileUserProfileInternal(
            settings: settings,
            pinnedUserID: pinnedUserID,
            syncGeneration: nil,
            onRemoteProfileMerged: onRemoteProfileMerged
        )
    }

    @MainActor
    private func reconcileUserProfileInternal(
        settings: RideSettings,
        pinnedUserID: String,
        syncGeneration: UInt64?,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)?
    ) async -> RideSettings {
        guard settings.hasConfiguredServer else { return settings }
        let isStillValid: () -> Bool = { [self] in
            if let syncGeneration {
                return self.isSyncStillValid(pinnedUserID: pinnedUserID, syncGeneration: syncGeneration)
            }
            return !Task.isCancelled && self.normalizedUserID() == pinnedUserID
        }
        guard isStillValid() else { return settings }

        let fetchResult = await fetchUserProfileResult(settings: settings, userID: pinnedUserID)
        guard isStillValid() else { return settings }

        let remoteProfile: RemoteUserProfile?
        switch fetchResult {
        case .found(let profile):
            remoteProfile = profile
        case .notFound:
            remoteProfile = nil
        case .transientFailure:
            // 瞬时网络/5xx/超时故障绝不误判为远端空档案，绝不反向 pushLocal 覆盖云端真实档案
            return settings
        }

        let localNeedsSync = needsUserProfileSync(settings: settings, for: pinnedUserID)

        switch RideUserProfileMerger.resolve(
            local: settings,
            remote: remoteProfile,
            localNeedsSync: localNeedsSync
        ) {
        case .pullRemote(let merged):
            guard isStillValid() else { return settings }
            recordSyncedUserProfile(merged, for: pinnedUserID)
            onRemoteProfileMerged?(merged)
            return merged
        case .pullRemoteAndPushBackfill(let merged):
            guard isStillValid() else { return settings }
            onRemoteProfileMerged?(merged)
            _ = await syncUserProfile(settings: merged, userID: pinnedUserID)
            return merged
        case .pushLocal:
            guard isStillValid() else { return settings }
            _ = await syncUserProfile(settings: settings, userID: pinnedUserID)
            return settings
        case .upToDate:
            guard isStillValid() else { return settings }
            recordSyncedUserProfile(settings, for: pinnedUserID)
            return settings
        }
    }

    /// 判定远端同步记录的轨迹几何本身是否发生实质变更（例如远端裁剪或合并）。
    /// 仅当起止时间、里程、移动时间或轨迹点数发生变化时返回 `true`。
    static func hasTrackGeometryDifference(
        local: RideRecord,
        remote: RemoteRideSummary
    ) -> Bool {
        guard abs(local.startDate.timeIntervalSince(remote.startDate)) <= 1.0,
              abs(local.endDate.timeIntervalSince(remote.endDate)) <= 1.0,
              abs(local.totalDistance - remote.totalDistance) <= 0.5,
              abs(local.movingTime - remote.movingTime) <= 0.5,
              local.trackPointCount == max(0, remote.trackPointCount) else {
            return true
        }
        return false
    }

    /// 判定衍生运动指标（速度/爬升/心率/功率/卡路里/踏频/心率区间）是否发生变化，用于决定是否失效 AI 分析缓存。
    private static func hasDerivedMetricDifference(
        local: RideRecord,
        localZones: [String: TimeInterval],
        remote: RemoteRideSummary,
        remoteAvgHR: Int?,
        remoteMaxHR: Int?,
        remoteAvgCad: Int?,
        remoteMaxCad: Int?,
        remoteZones: [String: TimeInterval]
    ) -> Bool {
        func approxEqual(_ a: Double, _ b: Double, eps: Double = 1e-2) -> Bool {
            abs(a - b) <= eps
        }
        func approxEqualOpt(_ a: Double?, _ b: Double?, eps: Double = 1e-2) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case let (x?, y?): return abs(x - y) <= eps
            default: return false
            }
        }
        guard approxEqual(local.elapsedTime, remote.elapsedTime, eps: 0.5),
              approxEqual(local.totalElevationGain, remote.totalElevationGain, eps: 0.5),
              approxEqual(local.totalElevationLoss, remote.totalElevationLoss, eps: 0.5),
              approxEqual(local.averageMovingSpeed, remote.averageMovingSpeed, eps: 0.05),
              approxEqual(local.maxSpeed, remote.maxSpeed, eps: 0.05),
              local.averageHeartRate == remoteAvgHR,
              local.maxHeartRate == remoteMaxHR,
              approxEqualOpt(local.averagePower, remote.averagePower, eps: 0.5),
              approxEqualOpt(local.maxPower, remote.maxPower, eps: 0.5),
              approxEqualOpt(local.normalizedPowerWatts, remote.normalizedPowerWatts, eps: 0.5),
              approxEqual(local.activeCalories, remote.activeCalories, eps: 0.5),
              local.averageCadence == remoteAvgCad,
              local.maxCadence == remoteMaxCad else {
            return true
        }
        for zone in HeartRateZone.allCases {
            let lv = localZones[zone.rawValue] ?? 0
            let rv = remoteZones[zone.rawValue] ?? 0
            if abs(lv - rv) > 0.5 {
                return true
            }
        }
        return false
    }

    // MARK: - 按需拉取轨迹并缓存

    func fetchTracksIfNeeded(
        rideID: UUID,
        trackRelativePath: String,
        expectedPointCount: Int,
        settings: RideSettings
    ) async throws -> [TrackPoint] {
        let canonicalPath = trackStore.relativePath(for: rideID)

        if !trackRelativePath.isEmpty,
           let localPoints = try? await trackStore.loadTrackPoints(relativePath: trackRelativePath),
           (!localPoints.isEmpty || expectedPointCount == 0) {
            return localPoints
        }

        if canonicalPath != trackRelativePath,
           let canonicalPoints = try? await trackStore.loadTrackPoints(relativePath: canonicalPath),
           (!canonicalPoints.isEmpty || expectedPointCount == 0) {
            return canonicalPoints
        }

        guard settings.hasConfiguredServer else {
            throw RideSyncError.invalidServerURL
        }

        let pinnedUserID = normalizedUserID()

        // 按 rideID 合并并发拉取，防止列表缩略图与详情页同时请求同一条轨迹产生重复流量与写盘竞争
        let fetchTask: Task<[TrackPoint], Error> = inFlightTrackFetches.withLock { tasks in
            if let existing = tasks[rideID] {
                return existing.task
            }
            let token = UUID()
            let created = Task<[TrackPoint], Error> { [self] in
                defer {
                    self.inFlightTrackFetches.withLock { active in
                        if active[rideID]?.token == token {
                            active.removeValue(forKey: rideID)
                        }
                    }
                }
                let request = try self.makeRequest(
                    path: "api/rides/\(rideID.uuidString)/tracks",
                    method: "GET",
                    settings: settings,
                    userID: pinnedUserID
                )
                let (data, response) = try await self.performRequest(request)
                guard !Task.isCancelled, self.normalizedUserID() == pinnedUserID else {
                    throw CancellationError()
                }
                guard (200..<300).contains(response.statusCode) else {
                    throw RideSyncError.httpError(statusCode: response.statusCode)
                }

                // 统一使用支持整秒与毫秒/微秒小数秒 ISO-8601 的 TrackDateCoding 解码器
                let points = try TrackDateCoding.makeDecoder().decode([TrackPoint].self, from: data)
                guard !Task.isCancelled, self.normalizedUserID() == pinnedUserID else {
                    throw CancellationError()
                }
                _ = try await self.trackStore.saveTrackPoints(points, for: rideID)
                return points
            }
            tasks[rideID] = (token: token, task: created)
            return created
        }

        return try await fetchTask.value
    }

    @MainActor
    func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint] {
        let pinnedUserID = normalizedUserID()
        let points = try await fetchTracksIfNeeded(
            rideID: ride.id,
            trackRelativePath: ride.trackFileRelativePath,
            expectedPointCount: ride.trackPointCount,
            settings: settings
        )
        guard normalizedUserID() == pinnedUserID else {
            throw CancellationError()
        }
        let canonicalPath = trackStore.relativePath(for: ride.id)
        if !ride.isDeleted, ride.modelContext != nil {
            var didChange = false
            if ride.trackFileRelativePath != canonicalPath {
                ride.trackFileRelativePath = canonicalPath
                didChange = true
            }
            if ride.trackPointCount != points.count {
                ride.trackPointCount = points.count
                didChange = true
            }
            if didChange {
                try? ride.modelContext?.save()
            }
        }
        return points
    }

    // MARK: - 标题更新、档案同步与删除同步

    private func sendJSONStatusRequest<Body: Encodable>(
        path: String,
        method: String,
        settings: RideSettings,
        userID: String,
        body: Body? = nil
    ) async -> Bool {
        guard settings.hasConfiguredServer else { return false }
        do {
            let encodedBody = try body.map { try makeEncoder().encode($0) }
            let request = try makeRequest(
                path: path,
                method: method,
                settings: settings,
                userID: userID,
                body: encodedBody
            )
            let (_, response) = try await performRequest(request)
            return (200..<300).contains(response.statusCode)
        } catch {
            return false
        }
    }

    func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool {
        let pinnedUserID = normalizedUserID()
        return await sendJSONStatusRequest(
            path: "api/rides/\(rideID.uuidString)",
            method: "PATCH",
            settings: settings,
            userID: pinnedUserID,
            body: TitleUpdateRequestBody(title: title, updatedAt: updatedAt)
        )
    }

    func updateRemoteLocationName(
        rideID: UUID,
        locationName: String,
        updatedAt: Date,
        settings: RideSettings
    ) async -> Bool {
        let cleaned = locationName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return false }
        let pinnedUserID = normalizedUserID()
        return await sendJSONStatusRequest(
            path: "api/rides/\(rideID.uuidString)",
            method: "PATCH",
            settings: settings,
            userID: pinnedUserID,
            body: LocationNameUpdateRequestBody(locationName: cleaned, updatedAt: updatedAt)
        )
    }

    func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool {
        let pinnedUserID = normalizedUserID()
        return await deleteRemoteRide(rideID: rideID, settings: settings, userID: pinnedUserID)
    }

    func deleteRemoteRide(rideID: UUID, settings: RideSettings, userID: String) async -> Bool {
        await deleteRemoteRideWithStatus(rideID: rideID, settings: settings, userID: normalizedUserID(userID)) == .deleted
    }

    func syncUserProfile(settings: RideSettings) async -> Bool {
        let pinnedUserID = normalizedUserID()
        return await syncUserProfile(settings: settings, userID: pinnedUserID)
    }

    private func syncUserProfile(settings: RideSettings, userID: String) async -> Bool {
        let sensor = settings.pairedCadenceSensor
        let di2 = settings.pairedDi2Device
        let ok = await sendJSONStatusRequest(
            path: "api/user/profile",
            method: "PUT",
            settings: settings,
            userID: userID,
            body: UserProfileSyncRequestBody(
                maxHr: settings.maxHeartRate,
                restHr: settings.restingHeartRate,
                maxHrLocked: settings.isMaxHeartRateLockedManually,
                restHrLocked: settings.isRestingHeartRateLockedManually,
                bikeType: settings.bikeType.rawValue,
                riderWeightKg: settings.riderWeightKg,
                bikeWeightKg: settings.bikeWeightKg,
                cadenceSensorName: sensor?.displayName,
                cadenceSensorBattery: sensor?.lastBatteryLevel,
                cadenceSensorBatteryUpdatedAt: sensor?.lastBatteryUpdatedAt,
                di2DeviceName: di2?.displayName,
                di2Battery: di2?.lastBatteryLevel,
                di2BatteryUpdatedAt: di2?.lastBatteryUpdatedAt,
                di2Drivetrain: settings.di2DrivetrainConfig,
                updatedAt: settings.profileUpdatedAt ?? Date()
            )
        )
        if ok && normalizedUserID() == userID {
            recordSyncedUserProfile(settings, for: userID)
        }
        return ok
    }

    func fetchUserProfile(settings: RideSettings) async -> RemoteUserProfile? {
        switch await fetchUserProfileResult(settings: settings) {
        case .found(let profile):
            return profile
        case .notFound, .transientFailure:
            return nil
        }
    }

    func fetchUserProfileResult(settings: RideSettings) async -> RemoteUserProfileFetchResult {
        let pinnedUserID = normalizedUserID()
        return await fetchUserProfileResult(settings: settings, userID: pinnedUserID)
    }

    private func fetchUserProfileResult(
        settings: RideSettings,
        userID: String
    ) async -> RemoteUserProfileFetchResult {
        guard settings.hasConfiguredServer else { return .transientFailure }
        do {
            let request = try makeRequest(
                path: "api/user/profile",
                method: "GET",
                settings: settings,
                userID: userID
            )
            let (data, response) = try await performRequest(request)
            if response.statusCode == 404 {
                return .notFound
            }
            guard (200..<300).contains(response.statusCode) else {
                return .transientFailure
            }
            let decoded = try makeDecoder().decode(RemoteUserProfile.self, from: data)
            return .found(decoded)
        } catch {
            return .transientFailure
        }
    }

    func reportIgnoredHealthKitWorkoutUUID(_ workoutUUID: UUID, settings: RideSettings) async -> Bool {
        let pinnedUserID = normalizedUserID()
        return await reportIgnoredHealthKitWorkoutUUID(workoutUUID, settings: settings, userID: pinnedUserID)
    }

    func reportIgnoredHealthKitWorkoutUUID(
        _ workoutUUID: UUID,
        settings: RideSettings,
        userID: String
    ) async -> Bool {
        let resolvedUserID = normalizedUserID(userID)
        let normalized = workoutUUID.uuidString.uppercased()
        let ok = await sendJSONStatusRequest(
            path: "api/ignored-healthkit",
            method: "POST",
            settings: settings,
            userID: resolvedUserID,
            body: IgnoredHealthKitRequestBody(uuids: [normalized])
        )
        if ok {
            tombstoneStore.markIgnoredHealthKitWorkoutUUIDsSynced([normalized], userID: resolvedUserID)
        }
        return ok
    }

    func clearRemoteIgnoredHealthKitWorkoutUUIDs(settings: RideSettings) async -> Bool {
        let pinnedUserID = normalizedUserID()
        return await sendJSONStatusRequest(
            path: "api/ignored-healthkit",
            method: "DELETE",
            settings: settings,
            userID: pinnedUserID,
            body: Optional<IgnoredHealthKitRequestBody>.none
        )
    }

    /// 清空当前同步身份码在云端服务器上的全部记录、轨迹与墓碑。
    func clearRemoteUserData(settings: RideSettings) async throws {
        guard settings.hasConfiguredServer else {
            throw RideSyncError.invalidServerURL
        }

        let pinnedUserID = normalizedUserID()
        let request = try makeRequest(
            path: "api/user/data",
            method: "DELETE",
            settings: settings,
            userID: pinnedUserID
        )
        let (_, response) = try await performRequest(request)
        guard (200..<300).contains(response.statusCode) else {
            throw RideSyncError.httpError(statusCode: response.statusCode)
        }
        guard normalizedUserID() == pinnedUserID else {
            throw CancellationError()
        }
        clearIncrementalSyncCursor()
        tombstoneStore.clearPendingDeleteRideIDs(userID: pinnedUserID)
        tombstoneStore.clearIgnoredHealthKitWorkoutUUIDs(userID: pinnedUserID)

        userDefaults.removeObject(forKey: StorageKey.lastSyncedProfileSignature(for: pinnedUserID))
        await analysisCacheStore.clearUser(pinnedUserID)
        if analysisCacheStore === RideAnalysisCacheStore.shared {
            await RideAnalysisService.shared.clearCachedReports(forUserID: pinnedUserID)
        }
    }

    /// 清空当前身份在云端的全部备份与墓碑，并可选将本地记录重置为 `.pendingUpload`（保留全部本地数据）。
    @MainActor
    func clearRemoteUserData(
        modelContext: ModelContext,
        settings: RideSettings,
        resetLocalSyncStatus: Bool = true
    ) async throws {
        let pinnedUserID = normalizedUserID()
        try await clearRemoteUserData(settings: settings)
        guard resetLocalSyncStatus, normalizedUserID() == pinnedUserID else { return }

        let localRides = try modelContext.fetch(FetchDescriptor<RideRecord>())
        var changed = false
        for ride in localRides where ride.syncStatus == .synced || ride.syncStatus == .failed {
            ride.syncStatus = .pendingUpload
            ride.serverId = nil
            ride.syncedAt = nil
            changed = true
        }
        if changed {
            try modelContext.save()
        }
    }

    private enum RemoteDeleteOutcome {
        case deleted
        case unauthorized
        case failed
    }

    private func deleteRemoteRideWithStatus(
        rideID: UUID,
        settings: RideSettings,
        userID: String
    ) async -> RemoteDeleteOutcome {
        guard settings.hasConfiguredServer else { return .failed }

        do {
            let request = try makeRequest(
                path: "api/rides/\(rideID.uuidString)",
                method: "DELETE",
                settings: settings,
                userID: userID
            )
            let (_, response) = try await performRequest(request)
            if (200..<300).contains(response.statusCode) || response.statusCode == 404 {
                return .deleted
            }
            return .failed
        } catch RideSyncError.unauthorized {
            return .unauthorized
        } catch {
            return .failed
        }
    }

    private func syncIgnoredHealthKitUUIDs(
        settings: RideSettings,
        userID: String,
        syncGeneration: UInt64
    ) async {
        guard settings.hasConfiguredServer else { return }
        guard isSyncStillValid(pinnedUserID: userID, syncGeneration: syncGeneration) else { return }

        // 必须先成功获取服务端权威快照，再对账与仅推送未确认的 pending UUID；
        // GET 失败绝不回推本地历史集合，避免把服务端已清空的黑名单反向复活。
        guard let getRequest = try? makeRequest(path: "api/ignored-healthkit", method: "GET", settings: settings, userID: userID),
              let (data, response) = try? await performRequest(getRequest),
              isSyncStillValid(pinnedUserID: userID, syncGeneration: syncGeneration),
              (200..<300).contains(response.statusCode),
              let decoded = try? makeDecoder().decode(IgnoredHealthKitListResponse.self, from: data) else {
            return
        }

        let sortedToPush = tombstoneStore.reconcileRemoteIgnoredHealthKitWorkoutUUIDs(
            decoded.uuids,
            userID: userID
        )

        guard isSyncStillValid(pinnedUserID: userID, syncGeneration: syncGeneration) else { return }

        if !sortedToPush.isEmpty {
            if let body = try? makeEncoder().encode(IgnoredHealthKitRequestBody(uuids: sortedToPush)),
               let postRequest = try? makeRequest(
                   path: "api/ignored-healthkit",
                   method: "POST",
                   settings: settings,
                   userID: userID,
                   body: body
               ),
               let (postData, postResponse) = try? await performRequest(postRequest),
               isSyncStillValid(pinnedUserID: userID, syncGeneration: syncGeneration),
               (200..<300).contains(postResponse.statusCode) {
                tombstoneStore.markIgnoredHealthKitWorkoutUUIDsSynced(sortedToPush, userID: userID)
                if let merged = try? makeDecoder().decode(IgnoredHealthKitListResponse.self, from: postData) {
                    tombstoneStore.mergeIgnoredHealthKitWorkoutUUIDs(merged.uuids, userID: userID)
                }
            }
        }
    }

    // MARK: - HTTP 与编解码辅助

    private func makeRequest(
        path: String,
        method: String,
        queryItems: [URLQueryItem] = [],
        settings: RideSettings,
        userID: String,
        body: Data? = nil
    ) throws -> URLRequest {
        guard let baseURL = settings.resolvedServerBaseURL else {
            throw RideSyncError.invalidServerURL
        }
        return VeloAuthenticatedRequestBuilder.makeRequest(
            baseURL: baseURL,
            path: path,
            method: method,
            queryItems: queryItems,
            apiKey: settings.serverAPIKey,
            userID: userID,
            timeoutInterval: Self.requestTimeoutSeconds,
            body: body
        )
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw RideSyncError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw RideSyncError.invalidResponse
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            throw RideSyncError.unauthorized
        }

        return (data, httpResponse)
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Self.formatISO8601UTCPreservingMillis(date))
        }
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        TrackDateCoding.makeDecoder()
    }

    private static func formatISO8601UTC(_ date: Date) -> String {
        date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: false))
    }

    nonisolated static func formatISO8601UTCPreservingMillis(_ date: Date) -> String {
        let wholeMillis = Int64((date.timeIntervalSince1970 * 1000.0).rounded())
        if wholeMillis % 1000 == 0 {
            return Date(timeIntervalSince1970: Double(wholeMillis) / 1000.0)
                .ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: false))
        }
        return Date(timeIntervalSince1970: Double(wholeMillis) / 1000.0)
            .ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private static func parseISO8601Date(_ string: String) -> Date? {
        TrackDateCoding.parseISO8601Date(string)
    }
}

private nonisolated struct RemoteRideListEnvelope: Decodable, Sendable {
    let rides: [RemoteRideSummary]
    let serverCursor: Date?
    let deletedRideIds: [UUID]?
}

private nonisolated struct TitleUpdateRequestBody: Encodable, Sendable {
    let title: String
    let updatedAt: Date
}

private nonisolated struct LocationNameUpdateRequestBody: Encodable, Sendable {
    let locationName: String
    let updatedAt: Date
}

private nonisolated struct IgnoredHealthKitRequestBody: Encodable, Sendable {
    let uuids: [String]
}

private nonisolated struct IgnoredHealthKitListResponse: Decodable, Sendable {
    let uuids: [String]
}

private nonisolated struct UserProfileSyncRequestBody: Encodable, Sendable {
    let maxHr: Int
    let restHr: Int
    let maxHrLocked: Bool
    let restHrLocked: Bool
    let bikeType: String
    let riderWeightKg: Double
    let bikeWeightKg: Double
    let cadenceSensorName: String?
    let cadenceSensorBattery: Int?
    let cadenceSensorBatteryUpdatedAt: Date?
    let di2DeviceName: String?
    let di2Battery: Int?
    let di2BatteryUpdatedAt: Date?
    let di2Drivetrain: Di2DrivetrainConfig
    let updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case maxHr, restHr, maxHrLocked, restHrLocked
        case bikeType, riderWeightKg, bikeWeightKg
        case cadenceSensorName, cadenceSensorBattery, cadenceSensorBatteryUpdatedAt
        case di2DeviceName, di2Battery, di2BatteryUpdatedAt, di2Drivetrain
        case updatedAt
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(maxHr, forKey: .maxHr)
        try container.encode(restHr, forKey: .restHr)
        try container.encode(maxHrLocked, forKey: .maxHrLocked)
        try container.encode(restHrLocked, forKey: .restHrLocked)
        try container.encode(bikeType, forKey: .bikeType)
        try container.encode(riderWeightKg, forKey: .riderWeightKg)
        try container.encode(bikeWeightKg, forKey: .bikeWeightKg)
        // 显式编码 null，确保解绑踏频传感器或 Di2 设备时服务端能够清空旧只读摘要，而非保留脏设备名
        try container.encode(cadenceSensorName, forKey: .cadenceSensorName)
        try container.encode(cadenceSensorBattery, forKey: .cadenceSensorBattery)
        try container.encode(cadenceSensorBatteryUpdatedAt, forKey: .cadenceSensorBatteryUpdatedAt)
        try container.encode(di2DeviceName, forKey: .di2DeviceName)
        try container.encode(di2Battery, forKey: .di2Battery)
        try container.encode(di2BatteryUpdatedAt, forKey: .di2BatteryUpdatedAt)
        try container.encode(di2Drivetrain, forKey: .di2Drivetrain)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

/// 逆地理编码补全 `locationName` 与标题编辑后的本地持久化 + 轻量云端回传协调器（供列表页与详情页共用，便于单测）。
/// 严格护栏：仅当记录在修改前本身已是 `.synced` 时才发送轻量元数据 `PATCH` 并在 200 时恢复 `.synced`；
/// 若记录原本处于 `.pendingUpload` 或 `.failed`（如刚裁剪完路线尚未上传），仅更新本地字段并保留其待全量上传状态，绝不提前标记 `.synced`。
@MainActor
enum RideLocationPersistenceCoordinator {
    @discardableResult
    static func persistAndSyncLocationName(
        _ rawLocationName: String,
        for ride: RideRecord,
        modelContext: ModelContext,
        settings: RideSettings,
        syncService: any RideSyncServiceProtocol,
        analysisService: RideAnalysisService? = RideAnalysisService.shared,
        now: Date = Date()
    ) async -> Bool {
        let cleaned = rawLocationName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return false }
        guard !ride.isDeleted, ride.modelContext != nil else { return false }
        guard (ride.locationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty else {
            return false
        }

        let wasAlreadySynced = ride.syncStatus == .synced
        let previousUpdatedAt = ride.updatedAt
        ride.locationName = cleaned
        ride.updatedAt = now
        let shouldSyncRemotely = ride.syncStatus != .localOnly
            && !RideRecord.shouldExcludeFromCloudSync(
                totalDistance: ride.totalDistance,
                movingTime: ride.movingTime,
                trackPointCount: ride.trackPointCount
            )
        let canPatchMetadata = wasAlreadySynced && shouldSyncRemotely
        if canPatchMetadata {
            ride.syncStatus = .pendingUpload
        }
        try? modelContext.save()

        let rideID = ride.id
        await RideRouteSnapshotStore.shared.rebindSnapshotsUpdatedAt(
            for: rideID,
            from: previousUpdatedAt,
            to: now
        )
        if let analysisService {
            await analysisService.rebindCachedReportUpdatedAt(for: rideID, to: now)
        }

        guard canPatchMetadata, settings.hasConfiguredServer else {
            return true
        }

        let synced = await syncService.updateRemoteLocationName(
            rideID: rideID,
            locationName: cleaned,
            updatedAt: now,
            settings: settings
        )
        if synced,
           !ride.isDeleted,
           ride.modelContext != nil,
           ride.updatedAt == now,
           ride.syncStatus == .pendingUpload {
            ride.syncStatus = .synced
            ride.syncedAt = Date()
            try? modelContext.save()
        }
        return true
    }

    @discardableResult
    static func persistAndSyncTitle(
        _ rawTitle: String,
        for ride: RideRecord,
        modelContext: ModelContext,
        settings: RideSettings,
        syncService: any RideSyncServiceProtocol,
        analysisService: RideAnalysisService? = RideAnalysisService.shared,
        now: Date = Date()
    ) async -> Bool {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ride.title else { return false }
        guard !ride.isDeleted, ride.modelContext != nil else { return false }

        let wasAlreadySynced = ride.syncStatus == .synced
        let previousUpdatedAt = ride.updatedAt
        ride.title = trimmed
        ride.updatedAt = now
        let shouldSyncRemotely = ride.syncStatus != .localOnly
            && !RideRecord.shouldExcludeFromCloudSync(
                totalDistance: ride.totalDistance,
                movingTime: ride.movingTime,
                trackPointCount: ride.trackPointCount
            )
        let canPatchMetadata = wasAlreadySynced && shouldSyncRemotely
        if canPatchMetadata {
            ride.syncStatus = .pendingUpload
        }
        try? modelContext.save()

        let rideID = ride.id
        await RideRouteSnapshotStore.shared.rebindSnapshotsUpdatedAt(
            for: rideID,
            from: previousUpdatedAt,
            to: now
        )
        if let analysisService {
            await analysisService.rebindCachedReportUpdatedAt(for: rideID, to: now)
        }

        guard canPatchMetadata, settings.hasConfiguredServer else {
            return true
        }

        let synced = await syncService.updateRemoteTitle(
            rideID: rideID,
            title: trimmed,
            updatedAt: now,
            settings: settings
        )
        if synced,
           !ride.isDeleted,
           ride.modelContext != nil,
           ride.updatedAt == now,
           ride.syncStatus == .pendingUpload {
            ride.syncStatus = .synced
            ride.syncedAt = Date()
            try? modelContext.save()
        }
        return true
    }
}

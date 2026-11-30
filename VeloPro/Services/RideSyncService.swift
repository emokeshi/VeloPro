//
//  RideSyncService.swift
//  VeloPro
//

import Foundation
import SwiftData
import Synchronization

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

    private let session: URLSession
    private let trackStore: any TrackFileStoreProtocol
    private let tombstoneStore: RideSyncTombstoneStore
    private let identityStore: any RideUserIdentityStoreProtocol
    private let analysisCacheStore: RideAnalysisCacheStore
    private nonisolated(unsafe) let userDefaults: UserDefaults
    private let lastSyncState: Mutex<[String: Date?]>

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
        return "\(settings.maxHeartRate)|\(settings.restingHeartRate)|\(settings.bikeType.rawValue)|\(rider)|\(bike)"
    }

    func needsUserProfileSync(settings: RideSettings) -> Bool {
        guard settings.hasConfiguredServer else { return false }
        let userID = normalizedUserID()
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

    // MARK: - 健康检查与单次上传

    func checkHealth(settings: RideSettings) async -> RideSyncHealthStatus {
        guard let request = try? makeRequest(path: "api/health", method: "GET", settings: settings) else {
            return .unreachable
        }

        do {
            let (data, response) = try await performRequest(request)
            guard (200..<300).contains(response.statusCode) else {
                return .unreachable
            }
            let decoded = try makeDecoder().decode(HealthCheckResponse.self, from: data)
            return decoded.status == "ok" ? .healthy : .unreachable
        } catch RideSyncError.unauthorized {
            return .unauthorized
        } catch {
            return .unreachable
        }
    }

    func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt {
        let body = try makeEncoder().encode(payload)
        let request = try makeRequest(path: "api/rides", method: "POST", settings: settings, body: body)
        let (data, response) = try await performRequest(request)

        guard (200..<300).contains(response.statusCode) else {
            throw RideSyncError.httpError(statusCode: response.statusCode)
        }
        return try makeDecoder().decode(RideSyncReceipt.self, from: data)
    }

    @MainActor
    func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool {
        guard settings.hasConfiguredServer else {
            return false
        }
        guard !ride.isDeleted, ride.modelContext != nil else {
            return false
        }

        let payload = ride.makeUploadPayload(trackPoints: trackPoints)
        do {
            let receipt = try await uploadRide(payload, settings: settings)
            guard !ride.isDeleted, ride.modelContext != nil else {
                return false
            }
            ride.syncStatus = .synced
            ride.serverId = receipt.serverId
            ride.syncedAt = receipt.syncedAt
            try? ride.modelContext?.save()
            return true
        } catch {
            guard !ride.isDeleted, ride.modelContext != nil else {
                return false
            }
            ride.syncStatus = .failed
            try? ride.modelContext?.save()
            return false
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
        try await syncAll(modelContext: modelContext, settings: settings, forceFullSync: false)
    }

    @MainActor
    func syncAll(
        modelContext: ModelContext,
        settings: RideSettings,
        forceFullSync: Bool
    ) async throws -> RideSyncSummary {
        guard settings.hasConfiguredServer else {
            throw RideSyncError.invalidServerURL
        }

        // ⓪ 升级版首次建 ID 时平滑迁移本地旧 `.synced` 记录至待上传队列
        try migrateLegacySyncedRidesIfNeeded(modelContext: modelContext)

        // ① 严格按顺序第一步：先清空离线待删队列（向服务器发 DELETE）
        let pendingDeletes = tombstoneStore.pendingDeleteRideIDs.sorted { $0.uuidString < $1.uuidString }
        for rideID in pendingDeletes {
            switch await deleteRemoteRideWithStatus(rideID: rideID, settings: settings) {
            case .deleted:
                tombstoneStore.removePendingDeleteRideID(rideID)
            case .unauthorized:
                throw RideSyncError.unauthorized
            case .failed:
                break
            }
        }

        // ② 有序逐条上传本地 pendingUpload / failed 记录（排除无效短测试记录与待删队列；单条失败不中断后续上传）
        let localRides = try modelContext.fetch(FetchDescriptor<RideRecord>())
        let pendingRides = localRides
            .filter { ride in
                guard ride.syncStatus == .pendingUpload || ride.syncStatus == .failed else {
                    return false
                }
                guard !tombstoneStore.pendingDeleteRideIDs.contains(ride.id) else {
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
            guard !ride.isDeleted, ride.modelContext != nil else {
                continue
            }
            let points: [TrackPoint]
            do {
                let loadedPoints = try await trackStore.loadTrackPoints(relativePath: ride.trackFileRelativePath)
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
                let receipt = try await uploadRide(payload, settings: settings)
                guard !ride.isDeleted, ride.modelContext != nil else {
                    continue
                }
                ride.syncStatus = .synced
                ride.serverId = receipt.serverId
                ride.syncedAt = receipt.syncedAt
                uploadedCount += 1
            } catch RideSyncError.unauthorized {
                if !ride.isDeleted, ride.modelContext != nil {
                    ride.syncStatus = .failed
                    try? modelContext.save()
                }
                throw RideSyncError.unauthorized
            } catch {
                if !ride.isDeleted, ride.modelContext != nil {
                    ride.syncStatus = .failed
                }
                failedCount += 1
            }
        }

        if !pendingRides.isEmpty {
            try? modelContext.save()
        }

        // 双向同步云端 HealthKit 忽略名单（先推送离线新增的本地忽略 UUID，再拉取合并云端墓碑）
        await syncIgnoredHealthKitUUIDs(settings: settings)

        // 若本地生理/车型档案尚未与云端对齐（如离线修改过），静默补传一次
        if needsUserProfileSync(settings: settings) {
            _ = await syncUserProfile(settings: settings)
        }

        let activeUserID = identityStore.currentUserID()

        // ③ 拉取云端记录：本地非空且存在增量游标时极速增量拉取，本地为空（换机/重装）或强制全量时全量恢复
        let shouldUseIncremental = !forceFullSync && !localRides.isEmpty
        var queryItems: [URLQueryItem] = []
        if shouldUseIncremental, let lastSyncDate = lastIncrementalSyncAt {
            queryItems.append(
                URLQueryItem(name: "since", value: Self.formatISO8601UTC(lastSyncDate))
            )
        }

        let listRequest = try makeRequest(
            path: "api/rides",
            method: "GET",
            queryItems: queryItems,
            settings: settings
        )
        let (listData, listResponse) = try await performRequest(listRequest)
        guard (200..<300).contains(listResponse.statusCode) else {
            throw RideSyncError.httpError(statusCode: listResponse.statusCode)
        }

        let decoder = makeDecoder()
        let remoteRides: [RemoteRideSummary]
        let envelopeServerCursor: Date?
        if let decodedArray = try? decoder.decode([RemoteRideSummary].self, from: listData) {
            remoteRides = decodedArray
            envelopeServerCursor = nil
        } else {
            let envelope = try decoder.decode(RemoteRideListEnvelope.self, from: listData)
            remoteRides = envelope.rides
            envelopeServerCursor = envelope.serverCursor
        }
        let headerServerCursor = listResponse
            .value(forHTTPHeaderField: "X-Server-Cursor")
            .flatMap(Self.parseISO8601Date)

        var localByID = Dictionary(uniqueKeysWithValues: localRides.map { ($0.id, $0) })
        var downloadedCount = 0
        var updatedRideIDs: [UUID] = []
        var staleTrackInvalidations: [(rideID: UUID, previousPath: String, canonicalPath: String)] = []

        for remote in remoteRides {
            if tombstoneStore.pendingDeleteRideIDs.contains(remote.id) {
                continue
            }
            if let existing = localByID[remote.id] {
                if existing.syncStatus == .synced, remote.updatedAt > existing.updatedAt {
                    let previousTrackPath = existing.trackFileRelativePath
                    let canonicalTrackPath = trackStore.relativePath(for: remote.id)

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
                    existing.averageHeartRate = remote.averageHeartRate.flatMap { $0 > 0 ? $0 : nil }
                    existing.maxHeartRate = remote.maxHeartRate.flatMap { $0 > 0 ? $0 : nil }
                    existing.averageCadence = remote.averageCadence.flatMap { $0 > 0 ? $0 : nil }
                    existing.maxCadence = remote.maxCadence.flatMap { $0 > 0 ? $0 : nil }
                    existing.heartRateZoneSeconds = HeartRateZoneCodec.normalize(remote.heartRateZoneSeconds)
                    existing.trackPointCount = max(0, remote.trackPointCount)
                    existing.trackFileRelativePath = canonicalTrackPath
                    existing.healthKitWorkoutUUID = remote.healthKitWorkoutUUID ?? existing.healthKitWorkoutUUID
                    existing.updatedAt = remote.updatedAt
                    existing.syncedAt = remote.syncedAt
                    existing.serverId = remote.serverId
                    updatedRideIDs.append(remote.id)
                    staleTrackInvalidations.append(
                        (rideID: remote.id, previousPath: previousTrackPath, canonicalPath: canonicalTrackPath)
                    )
                }
            } else {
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
                    averageHeartRate: remote.averageHeartRate,
                    maxHeartRate: remote.maxHeartRate,
                    averagePower: remote.averagePower,
                    maxPower: remote.maxPower,
                    normalizedPowerWatts: remote.normalizedPowerWatts,
                    activeCalories: remote.activeCalories,
                    heartRateZoneSeconds: remote.heartRateZoneSeconds,
                    trackFileRelativePath: trackStore.relativePath(for: remote.id),
                    trackPointCount: remote.trackPointCount,
                    healthKitWorkoutUUID: remote.healthKitWorkoutUUID,
                    syncStatus: .synced,
                    serverId: remote.serverId,
                    updatedAt: remote.updatedAt,
                    syncedAt: remote.syncedAt,
                    locationName: remote.locationName,
                    averageCadence: remote.averageCadence.flatMap { $0 > 0 ? $0 : nil },
                    maxCadence: remote.maxCadence.flatMap { $0 > 0 ? $0 : nil }
                )
                modelContext.insert(restored)
                localByID[remote.id] = restored
                downloadedCount += 1
            }
        }

        try modelContext.save()

        for item in staleTrackInvalidations {
            if !item.previousPath.isEmpty {
                try? await trackStore.deleteTrackFile(relativePath: item.previousPath)
            }
            if item.canonicalPath != item.previousPath, !item.canonicalPath.isEmpty {
                try? await trackStore.deleteTrackFile(relativePath: item.canonicalPath)
            }
            await RideRouteSnapshotStore.shared.removeSnapshots(for: item.rideID)
        }

        if forceFullSync {
            await analysisCacheStore.clearUser(activeUserID)
            if analysisCacheStore === RideAnalysisCacheStore.shared {
                await RideAnalysisService.shared.clearCachedReports(forUserID: activeUserID)
            }
        } else if !updatedRideIDs.isEmpty {
            for rideID in updatedRideIDs {
                await analysisCacheStore.delete(for: rideID, userID: activeUserID)
                if analysisCacheStore === RideAnalysisCacheStore.shared {
                    await RideAnalysisService.shared.deleteCachedReport(for: rideID)
                }
            }
        }

        let nextCursor = headerServerCursor
            ?? envelopeServerCursor
            ?? remoteRides.compactMap(\.serverCursor).max()
            ?? remoteRides.map(\.syncedAt).max()
            ?? (shouldUseIncremental ? lastIncrementalSyncAt : nil)
            ?? Date()
        setLastIncrementalSyncAt(nextCursor, for: activeUserID)

        return RideSyncSummary(
            uploadedCount: uploadedCount,
            downloadedCount: downloadedCount,
            failedCount: failedCount
        )
    }

    // MARK: - 按需拉取轨迹并缓存

    @MainActor
    func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint] {
        if let localPoints = try? await trackStore.loadTrackPoints(relativePath: ride.trackFileRelativePath) {
            return localPoints
        }

        let request = try makeRequest(
            path: "api/rides/\(ride.id.uuidString)/tracks",
            method: "GET",
            settings: settings
        )
        let (data, response) = try await performRequest(request)
        guard (200..<300).contains(response.statusCode) else {
            throw RideSyncError.httpError(statusCode: response.statusCode)
        }

        let points = try makeDecoder().decode([TrackPoint].self, from: data)
        let savedPath = try await trackStore.saveTrackPoints(points, for: ride.id)
        if !ride.isDeleted, ride.modelContext != nil {
            ride.trackFileRelativePath = savedPath
            ride.trackPointCount = points.count
            try? ride.modelContext?.save()
        }
        return points
    }

    // MARK: - 标题更新与删除同步

    func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool {
        guard settings.hasConfiguredServer else { return false }

        do {
            let body = try makeEncoder().encode(
                TitleUpdateRequestBody(title: title, updatedAt: updatedAt)
            )
            let request = try makeRequest(
                path: "api/rides/\(rideID.uuidString)",
                method: "PATCH",
                settings: settings,
                body: body
            )
            let (_, response) = try await performRequest(request)
            return (200..<300).contains(response.statusCode)
        } catch {
            return false
        }
    }

    func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool {
        await deleteRemoteRideWithStatus(rideID: rideID, settings: settings) == .deleted
    }

    func syncUserProfile(settings: RideSettings) async -> Bool {
        guard settings.hasConfiguredServer else { return false }
        let activeUserID = normalizedUserID()
        do {
            let body = try makeEncoder().encode(
                UserProfileSyncRequestBody(
                    maxHr: settings.maxHeartRate,
                    restHr: settings.restingHeartRate,
                    bikeType: settings.bikeType.rawValue,
                    riderWeightKg: settings.riderWeightKg,
                    bikeWeightKg: settings.bikeWeightKg
                )
            )
            let request = try makeRequest(
                path: "api/user/profile",
                method: "PUT",
                settings: settings,
                body: body
            )
            let (_, response) = try await performRequest(request)
            let ok = (200..<300).contains(response.statusCode)
            if ok {
                recordSyncedUserProfile(settings, for: activeUserID)
            }
            return ok
        } catch {
            return false
        }
    }

    func fetchUserProfile(settings: RideSettings) async -> RemoteUserProfile? {
        guard settings.hasConfiguredServer else { return nil }
        do {
            let request = try makeRequest(
                path: "api/user/profile",
                method: "GET",
                settings: settings
            )
            let (data, response) = try await performRequest(request)
            guard (200..<300).contains(response.statusCode) else {
                return nil
            }
            return try makeDecoder().decode(RemoteUserProfile.self, from: data)
        } catch {
            return nil
        }
    }

    func reportIgnoredHealthKitWorkoutUUID(_ workoutUUID: UUID, settings: RideSettings) async -> Bool {
        guard settings.hasConfiguredServer else { return false }
        let normalized = workoutUUID.uuidString.uppercased()

        do {
            let body = try makeEncoder().encode(
                IgnoredHealthKitRequestBody(uuids: [normalized])
            )
            let request = try makeRequest(
                path: "api/ignored-healthkit",
                method: "POST",
                settings: settings,
                body: body
            )
            let (_, response) = try await performRequest(request)
            let ok = (200..<300).contains(response.statusCode)
            if ok {
                tombstoneStore.markIgnoredHealthKitWorkoutUUIDsSynced([normalized])
            }
            return ok
        } catch {
            return false
        }
    }

    func clearRemoteIgnoredHealthKitWorkoutUUIDs(settings: RideSettings) async -> Bool {
        guard settings.hasConfiguredServer else { return false }

        do {
            let request = try makeRequest(
                path: "api/ignored-healthkit",
                method: "DELETE",
                settings: settings
            )
            let (_, response) = try await performRequest(request)
            return (200..<300).contains(response.statusCode)
        } catch {
            return false
        }
    }

    /// 清空当前同步身份码在云端服务器上的全部记录、轨迹与墓碑。
    func clearRemoteUserData(settings: RideSettings) async throws {
        guard settings.hasConfiguredServer else {
            throw RideSyncError.invalidServerURL
        }

        let request = try makeRequest(
            path: "api/user/data",
            method: "DELETE",
            settings: settings
        )
        let (_, response) = try await performRequest(request)
        guard (200..<300).contains(response.statusCode) else {
            throw RideSyncError.httpError(statusCode: response.statusCode)
        }
        clearIncrementalSyncCursor()
        tombstoneStore.clearPendingDeleteRideIDs()
        tombstoneStore.clearIgnoredHealthKitWorkoutUUIDs()

        let activeUserID = identityStore.currentUserID()
        await analysisCacheStore.clearUser(activeUserID)
        if analysisCacheStore === RideAnalysisCacheStore.shared {
            await RideAnalysisService.shared.clearCachedReports(forUserID: activeUserID)
        }
    }

    /// 清空当前身份在云端的全部备份与墓碑，并可选将本地记录重置为 `.pendingUpload`（保留全部本地数据）。
    @MainActor
    func clearRemoteUserData(
        modelContext: ModelContext,
        settings: RideSettings,
        resetLocalSyncStatus: Bool = true
    ) async throws {
        try await clearRemoteUserData(settings: settings)
        guard resetLocalSyncStatus else { return }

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

    private func deleteRemoteRideWithStatus(rideID: UUID, settings: RideSettings) async -> RemoteDeleteOutcome {
        guard settings.hasConfiguredServer else { return .failed }

        do {
            let request = try makeRequest(
                path: "api/rides/\(rideID.uuidString)",
                method: "DELETE",
                settings: settings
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

    private func syncIgnoredHealthKitUUIDs(settings: RideSettings) async {
        guard settings.hasConfiguredServer else { return }

        var remoteSet: Set<String> = []
        if let getRequest = try? makeRequest(path: "api/ignored-healthkit", method: "GET", settings: settings),
           let (data, response) = try? await performRequest(getRequest),
           (200..<300).contains(response.statusCode),
           let decoded = try? makeDecoder().decode(IgnoredHealthKitListResponse.self, from: data) {
            remoteSet = Set(decoded.uuids.map { $0.uppercased() })
            tombstoneStore.mergeIgnoredHealthKitWorkoutUUIDs(decoded.uuids)
        }

        // 推送本地尚未同步到云端的忽略 UUID（覆盖离线删除健康记录后重新联网的场景）
        let localOnly = tombstoneStore.ignoredHealthKitWorkoutUUIDs.subtracting(remoteSet)
        if !localOnly.isEmpty {
            let sortedToPush = localOnly.sorted()
            if let body = try? makeEncoder().encode(IgnoredHealthKitRequestBody(uuids: sortedToPush)),
               let postRequest = try? makeRequest(
                   path: "api/ignored-healthkit",
                   method: "POST",
                   settings: settings,
                   body: body
               ),
               let (postData, postResponse) = try? await performRequest(postRequest),
               (200..<300).contains(postResponse.statusCode) {
                tombstoneStore.markIgnoredHealthKitWorkoutUUIDsSynced(sortedToPush)
                if let merged = try? makeDecoder().decode(IgnoredHealthKitListResponse.self, from: postData) {
                    tombstoneStore.mergeIgnoredHealthKitWorkoutUUIDs(merged.uuids)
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
        body: Data? = nil
    ) throws -> URLRequest {
        guard let baseURL = settings.resolvedServerBaseURL else {
            throw RideSyncError.invalidServerURL
        }

        var targetURL = baseURL.appending(path: path)
        if !queryItems.isEmpty,
           var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) {
            components.queryItems = queryItems
            if let composedURL = components.url {
                targetURL = composedURL
            }
        }
        var request = URLRequest(url: targetURL)
        request.httpMethod = method
        request.timeoutInterval = Self.requestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            settings.serverAPIKey.trimmingCharacters(in: .whitespacesAndNewlines),
            forHTTPHeaderField: "X-API-Key"
        )
        request.setValue(
            identityStore.currentUserID(),
            forHTTPHeaderField: "X-User-Id"
        )
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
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
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = Self.parseISO8601Date(string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date string: \(string)"
            )
        }
        return decoder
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
        if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
            return date
        }
        return try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false))
    }
}

private nonisolated struct RemoteRideListEnvelope: Decodable, Sendable {
    let rides: [RemoteRideSummary]
    let serverCursor: Date?
}

private nonisolated struct HealthCheckResponse: Decodable, Sendable {
    let status: String
}

private nonisolated struct TitleUpdateRequestBody: Encodable, Sendable {
    let title: String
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
    let bikeType: String
    let riderWeightKg: Double
    let bikeWeightKg: Double
}

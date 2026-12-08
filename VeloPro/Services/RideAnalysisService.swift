//
//  RideAnalysisService.swift
//  VeloPro
//
//  多用户严格隔离的双端缓存骑行分析服务：
//  - 本地文件按用户分目录缓存：Application Support/VeloPro/Reports/<user_id>/<ride_id>.json
//  - 校验 userID 归属、schemaVersion == 4 与 rideUpdatedAt 新鲜度；自动淘汰并清理旧版缓存
//  - 支持活动页后台低优先级静默预拉取最近 5 条有效骑行，打开详情页本地命中 0 延迟无感渲染
//  - 自动携带当前用户最大心率、静息心率与车型上下文，使有氧/无氧分析因人而异
//

import Foundation
import Synchronization

/// 骑行分析报告按用户分目录本地文件缓存存储（`Application Support/VeloPro/Reports/<user_id>/<ride_id>.json`）。
actor RideAnalysisCacheStore {
    static let shared = RideAnalysisCacheStore()

    private let reportsDirectoryName = "VeloPro/Reports"
    private let baseDirectoryURL: URL?
    private var hasCleanedLegacyFlatFiles = false

    init(baseDirectoryURL: URL? = nil) {
        self.baseDirectoryURL = baseDirectoryURL
    }

    nonisolated static func sanitizedUserDirectoryName(for rawUserID: String) -> String {
        let trimmed = rawUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else {
            return "default"
        }
        let isSafe = trimmed.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (0x61...0x7A).contains(v)
                || (0x41...0x5A).contains(v)
                || (0x30...0x39).contains(v)
                || v == 0x5F // '_'
                || v == 0x2D // '-'
        }
        return isSafe ? trimmed : "default"
    }

    nonisolated func reportsRootDirectoryURL() throws -> URL {
        let baseURL = try resolveBaseDirectoryURL()
        return baseURL.appending(path: reportsDirectoryName, directoryHint: .isDirectory)
    }

    nonisolated func userDirectoryURL(for userID: String) throws -> URL {
        let rootURL = try reportsRootDirectoryURL()
        let folderName = Self.sanitizedUserDirectoryName(for: userID)
        return rootURL.appending(path: folderName, directoryHint: .isDirectory)
    }

    nonisolated func fileURL(for rideID: UUID, userID: String) throws -> URL {
        try userDirectoryURL(for: userID)
            .appending(path: "\(rideID.uuidString).json", directoryHint: .notDirectory)
    }

    /// 后台 actor 内安全读取本地已落盘的 `v4` 有效缓存（校验用户归属与 Schema 版本，不在 `@MainActor` 同步调用）。
    private func readFromDisk(for rideID: UUID, userID: String) -> RideAnalysisReport? {
        guard let url = try? fileURL(for: rideID, userID: userID),
              FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        guard let decoded = try? RideAnalysisDateCoding.makeDecoder().decode(RideAnalysisReport.self, from: data),
              decoded.rideID == rideID,
              decoded.userID == userID,
              decoded.schemaVersion == RideAnalysisReport.currentSchemaVersion else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return decoded
    }

    private nonisolated func resolveBaseDirectoryURL() throws -> URL {
        if let customBase = baseDirectoryURL {
            return customBase
        }
        if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            return appSupport
        }
        throw TrackStorageError.applicationSupportUnavailable
    }

    private func cleanupLegacyFlatFilesIfNeeded() {
        guard !hasCleanedLegacyFlatFiles else { return }
        hasCleanedLegacyFlatFiles = true
        performLegacyFlatFilesCleanup()
    }

    private func performLegacyFlatFilesCleanup() {
        guard let rootURL = try? reportsRootDirectoryURL(),
              FileManager.default.fileExists(atPath: rootURL.path(percentEncoded: false)),
              let items = try? FileManager.default.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else {
            return
        }

        for itemURL in items where itemURL.pathExtension.lowercased() == "json" {
            let values = try? itemURL.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                try? FileManager.default.removeItem(at: itemURL)
            }
        }
    }

    func cleanupLegacyFlatFiles() {
        hasCleanedLegacyFlatFiles = true
        performLegacyFlatFilesCleanup()
    }

    func load(for rideID: UUID, userID: String) -> RideAnalysisReport? {
        cleanupLegacyFlatFilesIfNeeded()
        return readFromDisk(for: rideID, userID: userID)
    }

    func save(_ report: RideAnalysisReport, for userID: String) throws {
        cleanupLegacyFlatFilesIfNeeded()
        let stamped = report.stamped(userID: userID)
        let url = try fileURL(for: stamped.rideID, userID: userID)
        let directoryURL = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let data = try RideAnalysisDateCoding.makeEncoder().encode(stamped)
        try data.write(to: url, options: [.atomic])
    }

    func delete(for rideID: UUID, userID: String) {
        guard let url = try? fileURL(for: rideID, userID: userID),
              FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    func clearUser(_ userID: String) {
        performLegacyFlatFilesCleanup()
        guard let userDir = try? userDirectoryURL(for: userID),
              FileManager.default.fileExists(atPath: userDir.path(percentEncoded: false)) else {
            return
        }
        try? FileManager.default.removeItem(at: userDir)
    }
}

/// 骑行分析报告 ISO-8601 UTC 编解码辅助。
nonisolated enum RideAnalysisDateCoding: Sendable {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let rawString = try container.decode(String.self)

            if let wholeSecondDate = try? Date(
                rawString,
                strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false)
            ) {
                return wholeSecondDate
            }
            if let fractionalDate = try? Date(
                rawString,
                strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            ) {
                return fractionalDate
            }

            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(rawString)"
            )
        }
        return decoder
    }
}

private nonisolated struct PrefetchRideSnapshot: Sendable {
    let rideID: UUID
    let updatedAt: Date
    let endDate: Date
    let averageCadence: Int?
    let maxCadence: Int?
}

/// 多用户严格隔离的双端缓存骑行分析服务实现。
nonisolated final class RideAnalysisService: RideAnalysisServiceProtocol, Sendable {
    static let shared = RideAnalysisService()

    static let maxPrefetchCount = 5
    /// 骑行结束后 3.5 分钟（210 秒）缓冲期：覆盖 Apple 健康 3 分钟训练后心率恢复窗口，
    /// 避免刚结束骑行尚未采集到恢复心率时就被静默预热锁死无恢复心率的缓存。
    static let postWorkoutRecoveryGracePeriodSeconds: TimeInterval = 210.0
    private static let requestTimeoutSeconds: TimeInterval = 55
    private static let resourceTimeoutSeconds: TimeInterval = 65

    private let session: URLSession
    private let cacheStore: RideAnalysisCacheStore
    private let trackStore: any TrackFileStoreProtocol
    private let syncService: any RideSyncServiceProtocol
    private let identityStore: any RideUserIdentityStoreProtocol
    private let postWorkoutHeartRateFetcher: any PostWorkoutHeartRateFetching
    private let nowProvider: @Sendable () -> Date
    private let memoryCache = Mutex<[String: RideAnalysisReport]>([:])
    private let inflightPrefetchKeys = Mutex<Set<String>>([])
    private let activePrefetchTasks = Mutex<[UUID: Task<Void, Never>]>([:])

    static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = requestTimeoutSeconds
        configuration.timeoutIntervalForResource = resourceTimeoutSeconds
        return URLSession(configuration: configuration)
    }

    static func isEligibleForBackgroundPrefetch(endDate: Date, now: Date) -> Bool {
        now.timeIntervalSince(endDate) >= postWorkoutRecoveryGracePeriodSeconds
    }

    init(
        session: URLSession = RideAnalysisService.makeDefaultSession(),
        cacheStore: RideAnalysisCacheStore = .shared,
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared,
        postWorkoutHeartRateFetcher: any PostWorkoutHeartRateFetching = HealthKitWorkoutService.shared,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.session = session
        self.cacheStore = cacheStore
        self.trackStore = trackStore
        self.syncService = syncService
        self.identityStore = identityStore
        self.postWorkoutHeartRateFetcher = postWorkoutHeartRateFetcher
        self.nowProvider = nowProvider
    }

    func currentUserID() -> String {
        identityStore.currentUserID()
    }

    private func compositeKey(userID: String, rideID: UUID) -> String {
        "\(userID)|\(rideID.uuidString)"
    }

    private func memoryCachedReport(for rideID: UUID, userID: String) -> RideAnalysisReport? {
        let key = compositeKey(userID: userID, rideID: rideID)
        return memoryCache.withLock { $0[key] }
    }

    private func storeInMemoryCache(_ report: RideAnalysisReport, userID: String) {
        let key = compositeKey(userID: userID, rideID: report.rideID)
        let stamped = report.stamped(userID: userID)
        memoryCache.withLock { $0[key] = stamped }
    }

    private func removeFromMemoryCache(rideID: UUID, userID: String) {
        let key = compositeKey(userID: userID, rideID: rideID)
        memoryCache.withLock { _ = $0.removeValue(forKey: key) }
    }

    private func clearMemoryCache(forUserID userID: String) {
        let prefix = "\(userID)|"
        memoryCache.withLock { cache in
            cache = cache.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    @MainActor
    func memoryCachedReportIfAvailable(for ride: RideRecord) -> RideAnalysisReport? {
        let activeUserID = identityStore.currentUserID()
        if let inMemory = memoryCachedReport(for: ride.id, userID: activeUserID),
           inMemory.isValidCache(forUserID: activeUserID, rideUpdatedAt: ride.updatedAt) {
            return inMemory
        }
        return nil
    }

    @MainActor
    func loadCachedReport(
        for ride: RideRecord,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil,
        gearUsageSummary: RideGearUsageSummary? = nil
    ) async -> RideAnalysisReport? {
        let activeUserID = identityStore.currentUserID()
        let expectedFingerprint = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: postWorkoutRecovery,
            averageCadence: ride.averageCadence,
            maxCadence: ride.maxCadence,
            gearSummary: gearUsageSummary
        )
        if let inMemory = memoryCachedReport(for: ride.id, userID: activeUserID),
           inMemory.isValidCache(
               forUserID: activeUserID,
               rideUpdatedAt: ride.updatedAt,
               expectedContextFingerprint: expectedFingerprint
           ) {
            return inMemory
        }
        if let onDisk = await cacheStore.load(for: ride.id, userID: activeUserID),
           onDisk.isValidCache(
               forUserID: activeUserID,
               rideUpdatedAt: ride.updatedAt,
               expectedContextFingerprint: expectedFingerprint
           ) {
            storeInMemoryCache(onDisk, userID: activeUserID)
            return onDisk
        }
        return nil
    }

    func loadCachedReport(for rideID: UUID) async -> RideAnalysisReport? {
        let activeUserID = identityStore.currentUserID()
        if let inMemory = memoryCachedReport(for: rideID, userID: activeUserID),
           inMemory.userID == activeUserID,
           inMemory.schemaVersion == RideAnalysisReport.currentSchemaVersion {
            return inMemory
        }
        if let onDisk = await cacheStore.load(for: rideID, userID: activeUserID) {
            storeInMemoryCache(onDisk, userID: activeUserID)
            return onDisk
        }
        return nil
    }

    func deleteCachedReport(for rideID: UUID) async {
        let activeUserID = identityStore.currentUserID()
        removeFromMemoryCache(rideID: rideID, userID: activeUserID)
        await cacheStore.delete(for: rideID, userID: activeUserID)
    }

    /// 仅在修改标题或逆地理编码补全地名时对齐本地 AI 报告缓存的 `rideUpdatedAt`，避免无谓销毁有效缓存。
    func rebindCachedReportUpdatedAt(for rideID: UUID, to newUpdatedAt: Date) async {
        let activeUserID = identityStore.currentUserID()
        if let inMemory = memoryCachedReport(for: rideID, userID: activeUserID),
           inMemory.userID == activeUserID,
           inMemory.schemaVersion == RideAnalysisReport.currentSchemaVersion {
            let rebound = inMemory.withRideUpdatedAt(newUpdatedAt)
            storeInMemoryCache(rebound, userID: activeUserID)
            try? await cacheStore.save(rebound, for: activeUserID)
            return
        }
        if let onDisk = await cacheStore.load(for: rideID, userID: activeUserID),
           onDisk.userID == activeUserID,
           onDisk.schemaVersion == RideAnalysisReport.currentSchemaVersion {
            let rebound = onDisk.withRideUpdatedAt(newUpdatedAt)
            storeInMemoryCache(rebound, userID: activeUserID)
            try? await cacheStore.save(rebound, for: activeUserID)
        }
    }

    func clearCachedReports(forUserID userID: String) async {
        clearMemoryCache(forUserID: userID)
        await cacheStore.clearUser(userID)
    }

    func cleanupLegacyFlatCache() async {
        await cacheStore.cleanupLegacyFlatFiles()
    }

    func cancelAllPrefetches() {
        let tasksToCancel = activePrefetchTasks.withLock { tasks -> [Task<Void, Never>] in
            let current = Array(tasks.values)
            tasks.removeAll()
            return current
        }
        for task in tasksToCancel {
            task.cancel()
        }
        inflightPrefetchKeys.withLock { $0.removeAll() }
    }

    @MainActor
    func fetchAnalysis(
        for ride: RideRecord,
        settings: RideSettings,
        forceRefresh: Bool = false,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil,
        gearUsageSummary: RideGearUsageSummary? = nil
    ) async throws -> RideAnalysisReport {
        let requestUserID = identityStore.currentUserID()
        let expectedFingerprint = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: postWorkoutRecovery,
            averageCadence: ride.averageCadence,
            maxCadence: ride.maxCadence,
            gearSummary: gearUsageSummary
        )

        // 1. 优先命中当前用户本地 v4 缓存（校验 userID 归属、rideUpdatedAt 与上下文指纹）
        if !forceRefresh {
            if let inMemory = memoryCachedReport(for: ride.id, userID: requestUserID),
               inMemory.isValidCache(
                   forUserID: requestUserID,
                   rideUpdatedAt: ride.updatedAt,
                   expectedContextFingerprint: expectedFingerprint
               ) {
                return inMemory
            }
            if let cached = await cacheStore.load(for: ride.id, userID: requestUserID),
               cached.isValidCache(
                   forUserID: requestUserID,
                   rideUpdatedAt: ride.updatedAt,
                   expectedContextFingerprint: expectedFingerprint
               ) {
                storeInMemoryCache(cached, userID: requestUserID)
                return cached
            }
        }

        guard settings.hasConfiguredServer else {
            throw RideAnalysisError.invalidServerURL
        }

        let isTooShort = RideRecord.shouldExcludeFromCloudSync(
            totalDistance: ride.totalDistance,
            movingTime: ride.movingTime,
            trackPointCount: ride.trackPointCount
        )

        // 2. 若有效记录尚未同步至云端（.pendingUpload / .failed），先无感上传再拉取分析；
        //    若记录预期有轨迹（trackPointCount > 0）但本地文件缺失/为空且无法只读拉取恢复，严禁以空轨迹数组 [] 覆写云端。
        var didAttemptUpload = false
        var skippedDestructiveUpload = false
        if !isTooShort, ride.syncStatus == .pendingUpload || ride.syncStatus == .failed {
            didAttemptUpload = true
            switch await uploadRideBeforeAnalysis(ride: ride, settings: settings) {
            case .uploaded:
                break
            case .failed:
                throw RideAnalysisError.uploadRequiredFailed
            case .skippedMissingExpectedTrack:
                skippedDestructiveUpload = true
            }
        }

        // 3. 拉取云端 v4 分析报告（服务端返回 404 且本地记录有效时兜底补传一次后重试）
        do {
            let report = try await requestRemoteAnalysis(
                rideID: ride.id,
                userID: requestUserID,
                forceRefresh: forceRefresh,
                settings: settings,
                postWorkoutRecovery: postWorkoutRecovery,
                expectedFingerprint: expectedFingerprint
            )
            await persistIfUserStillActive(report, expectedUserID: requestUserID)
            return report
        } catch RideAnalysisError.rideNotFound {
            if skippedDestructiveUpload {
                throw RideAnalysisError.uploadRequiredFailed
            }
            guard !didAttemptUpload, !isTooShort, ride.syncStatus != .localOnly else {
                throw RideAnalysisError.rideNotFound
            }
            switch await uploadRideBeforeAnalysis(ride: ride, settings: settings) {
            case .uploaded:
                let report = try await requestRemoteAnalysis(
                    rideID: ride.id,
                    userID: requestUserID,
                    forceRefresh: forceRefresh,
                    settings: settings,
                    postWorkoutRecovery: postWorkoutRecovery,
                    expectedFingerprint: expectedFingerprint
                )
                await persistIfUserStillActive(report, expectedUserID: requestUserID)
                return report
            case .failed, .skippedMissingExpectedTrack:
                throw RideAnalysisError.rideNotFound
            }
        }
    }

    /// 活动页加载或下拉同步完成后，后台低优先级串行为当前用户最近最多 5 条尚无本地 v4 缓存的有效已同步骑行静默落盘。
    /// 对于结束距今不足 210 秒（3.5 分钟）的新骑行自动延后跳过，避免在 3 分钟恢复心率落位前提前锁死无恢复心率的缓存。
    @MainActor
    func prefetchRecentReports(
        for rides: [RideRecord],
        settings: RideSettings
    ) async {
        guard settings.hasConfiguredServer else { return }
        let activeUserID = identityStore.currentUserID()
        let now = nowProvider()

        let candidates = rides
            .filter { ride in
                ride.syncStatus == .synced
                    && !RideRecord.shouldExcludeFromCloudSync(
                        totalDistance: ride.totalDistance,
                        movingTime: ride.movingTime,
                        trackPointCount: ride.trackPointCount
                    )
                    && Self.isEligibleForBackgroundPrefetch(endDate: ride.endDate, now: now)
            }
            .sorted { $0.startDate > $1.startDate }
            .prefix(Self.maxPrefetchCount)
            .map {
                PrefetchRideSnapshot(
                    rideID: $0.id,
                    updatedAt: $0.updatedAt,
                    endDate: $0.endDate,
                    averageCadence: $0.averageCadence,
                    maxCadence: $0.maxCadence
                )
            }

        guard !candidates.isEmpty else { return }

        let batchID = UUID()
        let snapshotList = Array(candidates)
        let prefetchTask = Task<Void, Never> { [self] in
            defer {
                self.activePrefetchTasks.withLock { _ = $0.removeValue(forKey: batchID) }
            }
            await self.runSerialPrefetch(
                snapshots: snapshotList,
                userID: activeUserID,
                settings: settings
            )
        }
        activePrefetchTasks.withLock { $0[batchID] = prefetchTask }
        await withTaskCancellationHandler {
            await prefetchTask.value
        } onCancel: {
            prefetchTask.cancel()
        }
    }

    private func runSerialPrefetch(
        snapshots: [PrefetchRideSnapshot],
        userID: String,
        settings: RideSettings
    ) async {
        for snapshot in snapshots {
            guard !Task.isCancelled else { return }
            guard identityStore.currentUserID() == userID else { return }

            // 预热前先查询该条骑行的真实训练后 3 分钟恢复心率，避免以 nil 预热造成详情页指纹失配与二次计费
            let recovery = await postWorkoutHeartRateFetcher.fetchPostWorkoutHeartRateRecovery(
                endDate: snapshot.endDate
            )
            guard !Task.isCancelled else { return }
            guard identityStore.currentUserID() == userID else { return }

            let expectedFingerprint = RideAnalysisContextFingerprint(
                settings: settings,
                postWorkoutRecovery: recovery,
                averageCadence: snapshot.averageCadence,
                maxCadence: snapshot.maxCadence
            )

            if let inMemory = memoryCachedReport(for: snapshot.rideID, userID: userID),
               inMemory.isValidCache(
                   forUserID: userID,
                   rideUpdatedAt: snapshot.updatedAt,
                   expectedContextFingerprint: expectedFingerprint
               ) {
                continue
            }
            if let onDisk = await cacheStore.load(for: snapshot.rideID, userID: userID),
               onDisk.isValidCache(
                   forUserID: userID,
                   rideUpdatedAt: snapshot.updatedAt,
                   expectedContextFingerprint: expectedFingerprint
               ) {
                storeInMemoryCache(onDisk, userID: userID)
                continue
            }

            let dedupeKey = compositeKey(userID: userID, rideID: snapshot.rideID)
            let inserted = inflightPrefetchKeys.withLock { keys -> Bool in
                if keys.contains(dedupeKey) {
                    return false
                }
                keys.insert(dedupeKey)
                return true
            }
            guard inserted else { continue }
            defer {
                inflightPrefetchKeys.withLock { _ = $0.remove(dedupeKey) }
            }

            do {
                let fetched = try await requestRemoteAnalysis(
                    rideID: snapshot.rideID,
                    userID: userID,
                    forceRefresh: false,
                    settings: settings,
                    postWorkoutRecovery: recovery,
                    expectedFingerprint: expectedFingerprint
                )
                await persistIfUserStillActive(fetched, expectedUserID: userID)
            } catch {
                // 后台静默预缓存失败绝不打扰用户，继续处理下一条
                continue
            }
        }
    }

    private func persistIfUserStillActive(
        _ report: RideAnalysisReport,
        expectedUserID: String
    ) async {
        guard identityStore.currentUserID() == expectedUserID else { return }
        let owned = report.stamped(userID: expectedUserID)
        storeInMemoryCache(owned, userID: expectedUserID)
        try? await cacheStore.save(owned, for: expectedUserID)
    }

    private enum PreAnalysisUploadOutcome: Sendable, Equatable {
        case uploaded
        case failed
        case skippedMissingExpectedTrack
    }

    @MainActor
    private func uploadRideBeforeAnalysis(
        ride: RideRecord,
        settings: RideSettings
    ) async -> PreAnalysisUploadOutcome {
        let points: [TrackPoint]
        if let loaded = try? await trackStore.loadTrackPoints(relativePath: ride.trackFileRelativePath),
           (!loaded.isEmpty || ride.trackPointCount == 0) {
            points = loaded
        } else if ride.trackPointCount == 0 {
            points = []
        } else if let recovered = try? await syncService.fetchTracksIfNeeded(for: ride, settings: settings),
                  !recovered.isEmpty {
            points = recovered
        } else {
            return .skippedMissingExpectedTrack
        }

        let succeeded = await syncService.upload(ride: ride, trackPoints: points, settings: settings)
        return succeeded ? .uploaded : .failed
    }

    private func requestRemoteAnalysis(
        rideID: UUID,
        userID: String,
        forceRefresh: Bool,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil,
        expectedFingerprint: RideAnalysisContextFingerprint? = nil
    ) async throws -> RideAnalysisReport {
        let request = try makeAnalysisRequest(
            rideID: rideID,
            userID: userID,
            forceRefresh: forceRefresh,
            settings: settings,
            postWorkoutRecovery: postWorkoutRecovery
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RideAnalysisError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw RideAnalysisError.invalidResponse
        }

        switch httpResponse.statusCode {
        case 200..<300:
            break
        case 401, 403:
            throw RideAnalysisError.unauthorized
        case 404:
            throw RideAnalysisError.rideNotFound
        case 503:
            throw RideAnalysisError.serviceUnavailable
        case 502, 504:
            throw RideAnalysisError.upstreamFailure
        default:
            throw RideAnalysisError.httpError(statusCode: httpResponse.statusCode)
        }

        let decoded: RideAnalysisReport
        do {
            decoded = try RideAnalysisDateCoding.makeDecoder().decode(RideAnalysisReport.self, from: data)
        } catch {
            throw RideAnalysisError.invalidResponse
        }

        guard decoded.schemaVersion == RideAnalysisReport.currentSchemaVersion else {
            throw RideAnalysisError.invalidResponse
        }
        if !decoded.userID.isEmpty, decoded.userID != userID {
            throw RideAnalysisError.invalidResponse
        }
        let resolvedFingerprint = decoded.contextFingerprint ?? expectedFingerprint?.rawValue
        return decoded.stamped(userID: userID, contextFingerprint: resolvedFingerprint)
    }

    private func makeAnalysisRequest(
        rideID: UUID,
        userID: String,
        forceRefresh: Bool,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil
    ) throws -> URLRequest {
        guard let baseURL = settings.resolvedServerBaseURL else {
            throw RideAnalysisError.invalidServerURL
        }

        var targetURL = baseURL.appending(path: "api/rides/\(rideID.uuidString)/analysis")
        if var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) {
            let bounds = RideAnalysisContextFingerprint.canonicalHeartRateBounds(
                maxHeartRate: settings.maxHeartRate,
                restingHeartRate: settings.restingHeartRate
            )
            var items: [URLQueryItem] = [
                URLQueryItem(name: "force", value: forceRefresh ? "true" : "false"),
                URLQueryItem(name: "max_hr", value: String(bounds.maxHeartRate)),
                URLQueryItem(name: "rest_hr", value: String(bounds.restingHeartRate)),
                URLQueryItem(name: "bike_type", value: settings.bikeType.rawValue),
            ]
            if let riderKg = RideAnalysisContextFingerprint.canonicalWeight(
                settings.riderWeightKg,
                in: PhysiologyBounds.validRiderWeightKgRange
            ) {
                items.append(
                    URLQueryItem(
                        name: "rider_weight_kg",
                        value: String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), riderKg)
                    )
                )
            }
            if let bikeKg = RideAnalysisContextFingerprint.canonicalWeight(
                settings.bikeWeightKg,
                in: PhysiologyBounds.validBikeWeightKgRange
            ) {
                items.append(
                    URLQueryItem(
                        name: "bike_weight_kg",
                        value: String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), bikeKg)
                    )
                )
            }
            if let drivetrainData = try? JSONEncoder().encode(settings.di2DrivetrainConfig),
               let drivetrainJSON = String(data: drivetrainData, encoding: .utf8) {
                items.append(URLQueryItem(name: "di2_drivetrain", value: drivetrainJSON))
            }
            if let cleanRecovery = RideAnalysisContextFingerprint.canonicalRecoveryValues(from: postWorkoutRecovery) {
                if let drop = cleanRecovery.drop1m {
                    items.append(URLQueryItem(name: "recovery_drop_1m", value: String(drop)))
                }
                if let startHR = cleanRecovery.startHR {
                    items.append(URLQueryItem(name: "recovery_start_hr", value: String(startHR)))
                }
                if let endHR = cleanRecovery.endHR {
                    items.append(URLQueryItem(name: "recovery_end_hr", value: String(endHR)))
                }
            }
            components.queryItems = items
            if let composed = components.url {
                targetURL = composed
            }
        }

        var request = URLRequest(url: targetURL)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            settings.serverAPIKey.trimmingCharacters(in: .whitespacesAndNewlines),
            forHTTPHeaderField: "X-API-Key"
        )
        request.setValue(
            userID,
            forHTTPHeaderField: "X-User-Id"
        )
        return request
    }
}

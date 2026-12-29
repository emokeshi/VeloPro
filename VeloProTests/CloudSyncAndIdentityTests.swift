//
//  CloudSyncAndIdentityTests.swift
//  VeloProTests
//
//  云端同步与零感知一人一库身份码测试套件：
//  - Keychain 身份码格式校验、自动生成、降级兜底与导入切号
//  - 幂等上传、401 鉴权失败、并发删除防崩溃与单条失败隔离
//  - 双向 syncAll（先删再传后拉）、离线删除墓碑防复活、?since= 与 X-Server-Cursor 按账号隔离游标
//  - 账号切换全状态清空复位与新账号拉取、UserProfile 按 updatedAt 双向合并（不覆盖本地 BLE UUID）
//  - 远端裁剪/衍生指标/标题地名更新分级策略、locationName PATCH、轨迹毫秒精度/并发去重/Di2 档位往返
//

import Foundation
import SwiftData
import Synchronization
import Testing
@testable import VeloPro

private nonisolated final class InMemoryKeychainBackend: RideUserIdentityKeychainBackend, Sendable {
    private let storage = Mutex<[String: String]>([:])
    private let shouldFail: Bool

    init(initialValue: String? = nil, shouldFail: Bool = false) {
        self.shouldFail = shouldFail
        if let initialValue {
            storage.withLock { $0["\(RideUserIdentityStore.defaultKeychainService)::\(RideUserIdentityStore.defaultKeychainAccount)"] = initialValue }
        }
    }

    func readString(service: String, account: String) -> Result<String?, Error> {
        if shouldFail { return .failure(RideUserIdentityKeychainError.osStatus(-34018)) }
        return .success(storage.withLock { $0["\(service)::\(account)"] })
    }

    func writeString(_ value: String, service: String, account: String) -> Result<Void, Error> {
        if shouldFail { return .failure(RideUserIdentityKeychainError.osStatus(-34018)) }
        storage.withLock { $0["\(service)::\(account)"] = value }
        return .success(())
    }
}

@Suite("云端同步、多用户隔离与身份码管理", .serialized)
struct CloudSyncAndIdentityTests {
    private let baseSettings = RideSettings(
        serverBaseURL: "http://127.0.0.1:8765",
        serverAPIKey: "test-api-key",
        enableAutoSync: true
    )

    private func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private func makeRemoteSummary(
        id: UUID,
        title: String = "云端骑行",
        start: Date,
        duration: TimeInterval = 1800,
        distance: Double = 12_000,
        averagePower: Double? = 185,
        activeCalories: Double = 350,
        zones: [String: TimeInterval] = ["Z1": 100, "Z2": 1200, "Z3": 400, "Z4": 0, "Z5": 0],
        trackPointCount: Int = 2,
        updatedAt: Date? = nil,
        syncedAt: Date? = nil,
        locationName: String? = nil,
        averageCadence: Int? = nil,
        maxCadence: Int? = nil
    ) -> RemoteRideSummary {
        let end = start.addingTimeInterval(duration)
        return RemoteRideSummary(
            id: id, serverId: id.uuidString, title: title, startDate: start, endDate: end,
            totalDistance: distance, movingTime: duration - 100, elapsedTime: duration,
            totalElevationGain: 50, totalElevationLoss: 45, averageMovingSpeed: distance / max(1, duration - 100),
            maxSpeed: 11.2, averageHeartRate: 145, maxHeartRate: 168,
            averagePower: averagePower, maxPower: 310, normalizedPowerWatts: 192,
            activeCalories: activeCalories, heartRateZoneSeconds: zones, trackPointCount: trackPointCount,
            healthKitWorkoutUUID: nil, updatedAt: updatedAt ?? end, syncedAt: syncedAt ?? end,
            locationName: locationName, averageCadence: averageCadence, maxCadence: maxCadence
        )
    }

    // MARK: - 1. Keychain 身份码存储与校验

    @Test("同步身份码格式校验、Keychain 自动生成与重装复用、不可用降级与合法切号导入")
    func userIdentityValidationPersistenceFallbackAndImport() {
        #expect(RideUserIdentityStore.isValidUserID("u_a8f3k9m2x4p1"))
        #expect(RideUserIdentityStore.isValidUserID("  u_12345678  "))
        for bad in ["", "a8f3k9m2x4p1", "u_1234567", "u_A8f3k9m2x4p1", "../u_a8f3k9m2x4p1", "u_../etc/passwd"] {
            #expect(!RideUserIdentityStore.isValidUserID(bad))
        }

        let keychain = InMemoryKeychainBackend()
        let (defaults1, suite1) = TestSupport.makeIsolatedUserDefaults(prefix: "ID1")
        let (defaults2, suite2) = TestSupport.makeIsolatedUserDefaults(prefix: "ID2")
        defer {
            defaults1.removePersistentDomain(forName: suite1)
            defaults2.removePersistentDomain(forName: suite2)
        }

        let store = RideUserIdentityStore(keychainBackend: keychain, userDefaults: defaults1)
        let generated = store.currentUserID()
        #expect(generated.hasPrefix("u_") && generated.count == 14 && store.isNewlyProvisionedOnUpgrade)
        #expect(store.currentUserID() == generated)

        store.markUpgradeMigrationCompleted()
        let reinstalled = RideUserIdentityStore(keychainBackend: keychain, userDefaults: defaults2)
        #expect(reinstalled.currentUserID() == generated && !reinstalled.isNewlyProvisionedOnUpgrade)

        // Keychain 不可用安全降级 UserDefaults
        let (defaults3, suite3) = TestSupport.makeIsolatedUserDefaults(prefix: "ID3")
        defer { defaults3.removePersistentDomain(forName: suite3) }
        let failKC = InMemoryKeychainBackend(shouldFail: true)
        let fallback1 = RideUserIdentityStore(keychainBackend: failKC, userDefaults: defaults3)
        let fallback2 = RideUserIdentityStore(keychainBackend: failKC, userDefaults: defaults3)
        #expect(fallback1.currentUserID() == fallback2.currentUserID())

        // 合法 importUserID 切换并清除升级标记，非法输入被拒
        #expect(store.importUserID("INVALID") == false && store.currentUserID() == generated)
        #expect(store.importUserID("  u_legacy987654 \n") == true && store.currentUserID() == "u_legacy987654" && !store.isNewlyProvisionedOnUpgrade)
    }

    // MARK: - 2. 上传、鉴权、双向同步、墓碑隔离与游标

    @Test("401 鉴权失败、幂等上传、上传中删除本地记录防崩溃、X-User-Id 透传与 clearRemoteUserData")
    @MainActor
    func uploadAuthIdempotencyMidFlightDeleteAndClearRemoteUserData() async throws {
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "SyncUpload")
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = StubUserIdentityStore(userID: "u_uploadtest01")
        let trackStore = StubTrackFileStore()
        let context = try TestSupport.makeInMemoryModelContext()

        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let service = RideSyncService(
            session: mock.session, trackStore: trackStore,
            tombstoneStore: RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity),
            identityStore: identity, userDefaults: defaults
        )

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_765_000_000)
        let pts = [TestSupport.makeTrackPoint(timestamp: start), TestSupport.makeTrackPoint(timestamp: start.addingTimeInterval(10), distanceFromStart: 80)]
        _ = try await trackStore.saveTrackPoints(pts, for: rideID)
        let record = TestSupport.makeRideRecord(id: rideID, startDate: start, trackPointCount: pts.count, syncStatus: .pendingUpload)
        context.insert(record)
        try context.save()

        // 1. 401 鉴权失败抛出 .unauthorized 且本地标记 .failed
        mock.setHandler { req, _ in MockURLProtocol.jsonResponse(url: req.url!, statusCode: 401) }
        await #expect(throws: RideSyncError.unauthorized) {
            _ = try await service.uploadRide(record.makeUploadPayload(trackPoints: pts), settings: baseSettings)
        }
        #expect(await service.upload(ride: record, trackPoints: pts, settings: baseSettings) == false && record.syncStatus == .failed)

        // 2. 幂等上传成功并携带 X-User-Id / X-API-Key
        mock.setHandler { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/rides" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"serverId":"\#(rideID.uuidString)","syncedAt":"2026-12-01T08:00:00Z"}"#.utf8))
            }
            if req.httpMethod == "DELETE", req.url?.path == "/api/user/data" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404)
        }
        mock.clearRequests()
        #expect(await service.upload(ride: record, trackPoints: pts, settings: baseSettings) == true)
        #expect(record.syncStatus == .synced && record.serverId == rideID.uuidString)
        let postReq = try #require(mock.recordedRequests().first?.request)
        #expect(postReq.value(forHTTPHeaderField: "X-User-Id") == "u_uploadtest01" && postReq.value(forHTTPHeaderField: "X-API-Key") == "test-api-key")

        // 3. clearRemoteUserData 调用 DELETE /api/user/data 并重置本地状态
        try await service.clearRemoteUserData(modelContext: context, settings: baseSettings, resetLocalSyncStatus: true)
        #expect(mock.recordedRequests().contains { $0.request.httpMethod == "DELETE" && $0.request.url?.path == "/api/user/data" })
        #expect(record.syncStatus == .pendingUpload)

        // 4. 上传途中本地记录被删：安全中止不崩溃
        mock.setHandler { req, _ in
            Thread.sleep(forTimeInterval: 0.08)
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"serverId":"\#(rideID.uuidString)","syncedAt":"2026-12-01T08:00:00Z"}"#.utf8))
        }
        let deleteTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(20))
            context.delete(record)
            try? context.save()
        }
        let inFlightResult = await service.upload(ride: record, trackPoints: pts, settings: baseSettings)
        await deleteTask.value
        let remainingRecords = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(inFlightResult == false && remainingRecords.isEmpty)
    }

    @Test("双向 syncAll 严格先删再传后拉、离线删不复活、?since= 与 X-Server-Cursor 按账号隔离游标及墓碑隔离")
    @MainActor
    func bidirectionalSyncOrderTombstonesIncrementalCursorAndAccountIsolation() async throws {
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "SyncBidirectional")
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. TombstoneStore 按账号隔离 & 旧版全局键一次性迁移
        let legacyIgnored = UUID()
        let legacyDel = UUID()
        defaults.set([legacyIgnored.uuidString], forKey: "VeloPro.RideSync.IgnoredHealthKitWorkoutUUIDs")
        defaults.set([legacyDel.uuidString], forKey: "VeloPro.RideSync.PendingDeleteRideIDs")

        let identity = StubUserIdentityStore(userID: "u_cursoruser01")
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)
        #expect(tombstoneStore.isHealthKitWorkoutIgnored(legacyIgnored) && tombstoneStore.pendingDeleteRideIDs.contains(legacyDel))
        #expect(defaults.object(forKey: "VeloPro.RideSync.PendingDeleteRideIDs") == nil)
        #expect(identity.importUserID("u_cursoruser02"))
        #expect(tombstoneStore.ignoredHealthKitWorkoutUUIDs.isEmpty && tombstoneStore.pendingDeleteRideIDs.isEmpty)
        #expect(identity.importUserID("u_cursoruser01"))
        tombstoneStore.removePendingDeleteRideID(legacyDel)

        // 2. 双向 syncAll：离线待删 -> 上传待传（单条失败不中断后续）-> 拉取远端 -> 采信 X-Server-Cursor 并支持 ?since=
        let trackStore = StubTrackFileStore()
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let service = RideSyncService(session: mock.session, trackStore: trackStore, tombstoneStore: tombstoneStore, identityStore: identity, userDefaults: defaults)
        let context = try TestSupport.makeInMemoryModelContext()

        let start = Date(timeIntervalSince1970: 1_700_500_000)
        let deletedID = UUID()
        let failedDeleteID = UUID()
        let failUploadID = UUID()
        let okUploadID = UUID()
        let remoteOnlyID = UUID()
        tombstoneStore.addPendingDeleteRideID(deletedID)
        tombstoneStore.addPendingDeleteRideID(failedDeleteID)

        for rid in [failUploadID, okUploadID] {
            _ = try await trackStore.saveTrackPoints([TestSupport.makeTrackPoint(timestamp: start)], for: rid)
            context.insert(TestSupport.makeRideRecord(id: rid, startDate: start, trackPointCount: 1, syncStatus: .pendingUpload))
        }
        try context.save()

        let serverCursor = start.addingTimeInterval(9_000)
        let serverCursorStr = serverCursor.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: false))
        let remoteSummaryData = try makeEncoder().encode([
            makeRemoteSummary(id: failedDeleteID, title: "离线删失败不复活", start: start),
            makeRemoteSummary(id: remoteOnlyID, title: "远端历史", start: start.addingTimeInterval(3600), averageCadence: nil, maxCadence: nil)
        ])

        let callOrder = Mutex<[String]>([])
        mock.setHandler { req, _ in
            let m = req.httpMethod ?? ""
            let p = req.url?.path ?? ""
            if m == "DELETE", p == "/api/rides/\(deletedID.uuidString)" {
                callOrder.withLock { $0.append("DELETE") }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
            }
            if m == "DELETE", p == "/api/rides/\(failedDeleteID.uuidString)" {
                callOrder.withLock { $0.append("DELETE_FAIL") }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 500)
            }
            if m == "POST", p == "/api/rides" {
                callOrder.withLock { $0.append("POST") }
                if let body = req.httpBody ?? nil, let s = String(data: body, encoding: .utf8), s.contains(failUploadID.uuidString) {
                    return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 500)
                }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"serverId":"\#(okUploadID.uuidString)","syncedAt":"2026-12-01T08:00:00Z"}"#.utf8))
            }
            if m == "GET", p == "/api/rides" {
                callOrder.withLock { $0.append("GET") }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: remoteSummaryData, headers: ["X-Server-Cursor": serverCursorStr])
            }
            if p == "/api/ignored-healthkit" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8)) }
            if p == "/api/user/profile" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8)) }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404)
        }

        let summary = try await service.syncAll(modelContext: context, settings: baseSettings)
        #expect(summary.uploadedCount >= 1 && summary.downloadedCount == 1)
        let order = callOrder.withLock { $0 }
        #expect((order.first == "DELETE" || order.first == "DELETE_FAIL") && order.last == "GET")
        #expect(!tombstoneStore.pendingDeleteRideIDs.contains(deletedID))
        #expect(tombstoneStore.pendingDeleteRideIDs.contains(failedDeleteID))

        let allLocal = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(!allLocal.contains { $0.id == deletedID })
        #expect(!allLocal.contains { $0.id == failedDeleteID })
        #expect(allLocal.contains { $0.id == remoteOnlyID })
        #expect(abs((service.lastIncrementalSyncAt ?? .distantPast).timeIntervalSince(serverCursor)) < 0.5)

        // 二次增量同步应携带 ?since= 查询参数；切号后游标隔离归 nil
        mock.clearRequests()
        _ = try await service.syncAll(modelContext: context, settings: baseSettings, forceFullSync: false)
        let secondGet = mock.recordedRequests().first { $0.request.httpMethod == "GET" && $0.request.url?.path == "/api/rides" }
        #expect(secondGet?.request.url?.query?.contains("since=") == true)

        #expect(identity.importUserID("u_cursoruser02"))
        #expect(service.lastIncrementalSyncAt == nil)
    }

    // MARK: - 3. 账号切换、档案双向合并与冷启动时序

    @Test("切换同步 ID 彻底清空旧账号本地记录/轨迹/AI 缓存并全量拉取新账号数据与档案，冷启动先拉云再导健康")
    @MainActor
    func accountSwitchFullWipeUserProfileMergeAndStartupOrder() async throws {
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "AccountSwitch")
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempDir = try TestSupport.makeTempDirectory(prefix: "AccountSwitch")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let oldUID = "u_oldaccount01"
        let newUID = "u_newaccount02"
        let identity = StubUserIdentityStore(userID: oldUID)
        let trackStore = StubTrackFileStore()
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)

        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let syncService = RideSyncService(session: mock.session, trackStore: trackStore, tombstoneStore: tombstoneStore, identityStore: identity, analysisCacheStore: cacheStore, userDefaults: defaults)
        let analysisService = RideAnalysisService(session: mock.session, cacheStore: cacheStore, trackStore: trackStore, syncService: syncService, identityStore: identity)

        let context = try TestSupport.makeInMemoryModelContext()
        let t0 = Date(timeIntervalSince1970: 1_765_100_000)
        let oldRideID = UUID()
        let newRideID = UUID()
        _ = try await trackStore.saveTrackPoints([TestSupport.makeTrackPoint(timestamp: t0)], for: oldRideID)
        context.insert(TestSupport.makeRideRecord(id: oldRideID, title: "旧账号骑行", startDate: t0, trackPointCount: 1))
        try context.save()
        try await cacheStore.save(RideAnalysisReport(rideID: oldRideID, userID: oldUID, schemaVersion: RideAnalysisReport.currentSchemaVersion, tag: "旧报告", summary: "s", highlights: ["a"], advice: "b", visual: RideAnalysisVisual(), rideUpdatedAt: t0, generatedAt: t0, model: "glm-4.7-flash"), for: oldUID)

        let newListData = try makeEncoder().encode([makeRemoteSummary(id: newRideID, title: "新账号云端骑行", start: t0)])
        mock.setHandler { req, _ in
            let p = req.url?.path ?? ""
            let uid = req.value(forHTTPHeaderField: "X-User-Id")
            if req.httpMethod == "GET", p == "/api/user/profile", uid == newUID {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"maxHr":194,"restHr":51,"bikeType":"gravel","riderWeightKg":68.5,"bikeWeightKg":9.5,"hasCustomHr":true}"#.utf8))
            }
            if req.httpMethod == "GET", p == "/api/rides", uid == newUID {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: newListData)
            }
            if p == "/api/ignored-healthkit" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8)) }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8))
        }

        let settingsStore = RideSettingsStore(userDefaults: defaults)
        settingsStore.settings = baseSettings
        let switchRes = try await RideAccountSwitchCoordinator.switchAccount(
            to: newUID, modelContext: context, settingsStore: settingsStore,
            identityStore: identity, syncService: syncService, trackStore: trackStore, analysisService: analysisService
        )
        #expect(switchRes.previousUserID == oldUID && switchRes.newUserID == newUID && switchRes.clearedLocalRideCount == 1 && switchRes.didApplyRemoteProfile)
        let oldTrack = await trackStore.savedTracks[oldRideID]
        let oldCached = await cacheStore.load(for: oldRideID, userID: oldUID)
        #expect(oldTrack == nil && oldCached == nil)
        #expect(try context.fetch(FetchDescriptor<RideRecord>()).map(\.id) == [newRideID])
        #expect(settingsStore.settings.bikeType == .gravel && settingsStore.settings.riderWeightKg == 68.5 && settingsStore.settings.maxHeartRate == 194)

        // UserProfile 双向合并按 updatedAt 裁决，且绝不覆盖手机本地 BLE 踏频 UUID
        let iso = ISO8601DateFormatter()
        let tRemote = t0.addingTimeInterval(120)
        var localSettings = baseSettings
        localSettings.profileUpdatedAt = t0
        localSettings.pairedCadenceSensor = CadenceSensorBinding(peripheralUUID: "LOCAL-UUID-KEEP", name: "XOSS", lastBatteryLevel: 85, lastBatteryUpdatedAt: t0)
        let remoteProfile = try JSONSerialization.data(withJSONObject: [
            "maxHr": 186, "restHr": 52, "maxHrLocked": true, "bikeType": "mountain",
            "riderWeightKg": 88.0, "bikeWeightKg": 13.5, "cadenceSensorName": "OTHER", "updatedAt": iso.string(from: tRemote)
        ])
        mock.setHandler { req, _ in
            let p = req.url?.path ?? ""
            if p == "/api/user/profile", req.httpMethod == "GET" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: remoteProfile) }
            if p == "/api/rides" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("[]".utf8)) }
            if p == "/api/ignored-healthkit" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8)) }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8))
        }
        var mergedProfile: RideSettings?
        _ = try await syncService.syncAll(modelContext: context, settings: localSettings, forceFullSync: false, onRemoteProfileMerged: { mergedProfile = $0 })
        #expect(mergedProfile?.bikeType == .mountain && mergedProfile?.riderWeightKg == 88.0 && mergedProfile?.pairedCadenceSensor?.peripheralUUID == "LOCAL-UUID-KEEP")

        // 冷启动顺序：空库先 syncAll 再 HealthKit 导入，且回前台 30s 冷却防重复
        let emptyContext = try TestSupport.makeInMemoryModelContext()
        let events = Mutex<[String]>([])
        let orderSync = StubSyncService(onSyncAll: { events.withLock { $0.append("syncAll") } })
        let didRestore = await RideStartupSyncCoordinator.runStartupCloudRestoreThenHealthKitImport(modelContext: emptyContext, settings: baseSettings, syncService: orderSync) {
            events.withLock { $0.append("healthKitImport") }
        }
        #expect(didRestore && events.withLock { $0 } == ["syncAll", "healthKitImport"])
    }

    // MARK: - 4. 远端更新分级缓存策略、locationName PATCH 与 Di2/毫秒轨迹拉取去重

    @Test("远端裁剪/衍生指标/标题地名更新分级保留或失效本地轨迹与 AI 缓存，locationName PATCH 透传，轨迹毫秒与 Di2 档位往返及并发去重")
    @MainActor
    func remoteMergeGranularityLocationPatchTrackDedupAndDi2RoundTrip() async throws {
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "SyncGranularity")
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempDir = try TestSupport.makeTempDirectory(prefix: "SyncGranularity")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let identity = StubUserIdentityStore(userID: "u_granularity1")
        let trackStore = StubTrackFileStore()
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let service = RideSyncService(session: mock.session, trackStore: trackStore, tombstoneStore: RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity), identityStore: identity, analysisCacheStore: cacheStore, userDefaults: defaults)
        let analysisService = RideAnalysisService(session: mock.session, cacheStore: cacheStore, trackStore: trackStore, syncService: service, identityStore: identity)

        let context = try TestSupport.makeInMemoryModelContext()
        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_765_300_000)
        let end = start.addingTimeInterval(1800)
        let gearPts = [
            TestSupport.makeTrackPoint(timestamp: start, speed: 8.4, cadence: 86, frontGearIndex: nil, rearGearIndex: 7, frontGearTeeth: 52, rearGearTeeth: 17),
            TestSupport.makeTrackPoint(timestamp: start.addingTimeInterval(300), speed: 7.2, distanceFromStart: 2500, cadence: 78, frontGearIndex: 2, rearGearIndex: 4, frontGearTeeth: 52, rearGearTeeth: 24)
        ]
        _ = try await trackStore.saveTrackPoints(gearPts, for: rideID)
        let localRide = TestSupport.makeRideRecord(id: rideID, title: "旧标题", startDate: start, duration: 1800, totalDistance: 12_000, movingTime: 1700, totalElevationGain: 50, totalElevationLoss: 45, averageMovingSpeed: 12_000 / 1700, maxSpeed: 11.2, averageHeartRate: 145, maxHeartRate: 168, averagePower: 185, maxPower: 310, normalizedPowerWatts: 192, activeCalories: 350, heartRateZoneSeconds: ["Z1": 100, "Z2": 1200, "Z3": 400, "Z4": 0, "Z5": 0], trackPointCount: 2, updatedAt: end, syncedAt: end)
        context.insert(localRide)
        try context.save()

        try await cacheStore.save(RideAnalysisReport(rideID: rideID, userID: identity.currentUserID(), schemaVersion: RideAnalysisReport.currentSchemaVersion, tag: "巡航", summary: "稳", highlights: ["a"], advice: "b", visual: RideAnalysisVisual(), rideUpdatedAt: end, generatedAt: end, model: "glm-4.7-flash"), for: identity.currentUserID())

        // 1. 远端仅改标题/地名：保留本地轨迹并对齐 AI 缓存时间戳
        let tMeta = end.addingTimeInterval(60)
        let metaList = try makeEncoder().encode([makeRemoteSummary(id: rideID, title: "新标题", start: start, updatedAt: tMeta, syncedAt: tMeta, locationName: "无锡滨湖")])
        mock.setHandler { req, _ in
            if req.url?.path == "/api/rides" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: metaList) }
            if req.url?.path == "/api/ignored-healthkit" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8)) }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404)
        }
        _ = try await service.syncAll(modelContext: context, settings: baseSettings)
        #expect(localRide.title == "新标题" && localRide.locationName == "无锡滨湖")
        #expect((await trackStore.savedTracks[rideID]) != nil)
        #expect((await cacheStore.load(for: rideID, userID: identity.currentUserID()))?.matches(rideUpdatedAt: tMeta) == true)

        // 2. 远端仅改衍生指标（功率/千卡）：保留本地轨迹但失效 AI 缓存
        let tMetric = end.addingTimeInterval(120)
        let metricList = try makeEncoder().encode([makeRemoteSummary(id: rideID, title: "新标题", start: start, averagePower: 205, activeCalories: 390, updatedAt: tMetric, syncedAt: tMetric, locationName: nil)])
        mock.setHandler { req, _ in
            if req.url?.path == "/api/rides" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: metricList) }
            if req.url?.path == "/api/ignored-healthkit" { return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8)) }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404)
        }
        _ = try await service.syncAll(modelContext: context, settings: baseSettings)
        let keptTrack = await trackStore.savedTracks[rideID]
        #expect(localRide.averagePower == 205 && keptTrack != nil)
        #expect((await cacheStore.load(for: rideID, userID: identity.currentUserID())) == nil)

        // 3. 本地补全缺失 locationName 通过 PATCH 同步并重绑 AI 缓存
        localRide.locationName = nil
        try context.save()
        let tLoc = end.addingTimeInterval(240)
        let patchCaptured = Mutex<Bool>(false)
        mock.setHandler { req, _ in
            if req.httpMethod == "PATCH", req.url?.path == "/api/rides/\(rideID.uuidString)" {
                patchCaptured.withLock { $0 = true }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404)
        }
        let didPatch = await RideLocationPersistenceCoordinator.persistAndSyncLocationName("滨湖区, 中国", for: localRide, modelContext: context, settings: baseSettings, syncService: service, analysisService: analysisService, now: tLoc)
        #expect(didPatch && patchCaptured.withLock { $0 } && localRide.locationName == "滨湖区, 中国")

        // 4. 并发 fetchTracksIfNeeded 去重合并、空本地坏轨恢复、毫秒/微秒时间戳解析与 Di2 4 字段往返
        _ = try await trackStore.saveTrackPoints([], for: rideID)
        let tracksPayload = try TrackDateCoding.makeEncoder().encode(gearPts)
        let fetchCount = Mutex<Int>(0)
        mock.setHandler { req, _ in
            if req.url?.path == "/api/rides/\(rideID.uuidString)/tracks" {
                fetchCount.withLock { $0 += 1 }
                Thread.sleep(forTimeInterval: 0.04)
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: tracksPayload)
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404)
        }
        let trackPath = trackStore.relativePath(for: rideID)
        async let callA = service.fetchTracksIfNeeded(rideID: rideID, trackRelativePath: trackPath, expectedPointCount: 2, settings: baseSettings)
        async let callB = service.fetchTracksIfNeeded(rideID: rideID, trackRelativePath: trackPath, expectedPointCount: 2, settings: baseSettings)
        let (ptsA, ptsB) = try await (callA, callB)
        #expect(ptsA.count == 2 && ptsB.count == 2 && fetchCount.withLock { $0 } == 1)
        #expect(ptsA[0].rearGearIndex == 7 && ptsA[0].rearGearTeeth == 17 && ptsA[1].frontGearIndex == 2 && ptsA[1].rearGearTeeth == 24)
    }

    @Test("Di2 设备摘要与传动齿比双向云同步（解绑传 null、保留本地 UUID）及 /admin 删骑行增量墓碑自动清理")
    @MainActor
    func di2DrivetrainProfileBidirectionalSyncAndAdminDeletedRideIncrementalCleanup() async throws {
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "Di2SyncAndDelTombstone")
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempDir = try TestSupport.makeTempDirectory(prefix: "Di2SyncAndDelTombstone")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let identity = StubUserIdentityStore(userID: "u_di2sync001")
        let trackStore = StubTrackFileStore()
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let service = RideSyncService(
            session: mock.session,
            trackStore: trackStore,
            tombstoneStore: RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity),
            identityStore: identity,
            analysisCacheStore: cacheStore,
            userDefaults: defaults
        )

        // 1. hasSameSyncedProfile / resetUserProfileForAccountSwitch & PUT /api/user/profile 完整携带 Di2 字段（解绑显式 null）
        let tBat = Date(timeIntervalSince1970: 1_765_400_000)
        let customDrivetrain = Di2DrivetrainConfig(
            chainring: .double2x(smallTeeth: 34, largeTeeth: 50),
            cassettePreset: .shimano12s11to30
        )
        var s1 = baseSettings
        s1.pairedDi2Device = Di2DeviceBinding(peripheralUUID: "DI2-LOCAL-UUID", name: "SHIMANO 105 Di2", lastBatteryLevel: 75, lastBatteryUpdatedAt: tBat)
        s1.di2DrivetrainConfig = customDrivetrain
        #expect(!baseSettings.hasSameSyncedProfile(as: s1))

        var switched = s1
        switched.resetUserProfileForAccountSwitch()
        #expect(switched.di2DrivetrainConfig == .default1x52 && switched.pairedDi2Device?.peripheralUUID == "DI2-LOCAL-UUID")

        let capturedProfileBodies = Mutex<[Data]>([])
        mock.setHandler { req, body in
            if req.httpMethod == "PUT", req.url?.path == "/api/user/profile",
               let body {
                capturedProfileBodies.withLock { $0.append(body) }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
        }

        let putOk = await service.syncUserProfile(settings: s1)
        #expect(putOk)
        let firstData = try #require(capturedProfileBodies.withLock { $0.first })
        let firstBody = try #require(try JSONSerialization.jsonObject(with: firstData) as? [String: Any])
        #expect((firstBody["di2DeviceName"] as? String) == "SHIMANO 105 Di2")
        #expect((firstBody["di2Battery"] as? Int) == 75)
        let sentDrivetrain = try #require(firstBody["di2Drivetrain"] as? [String: Any])
        #expect((sentDrivetrain["cassettePreset"] as? String) == "shimano12s11to30")

        var unbound = s1
        unbound.pairedDi2Device = nil
        _ = await service.syncUserProfile(settings: unbound)
        let secondData = try #require(capturedProfileBodies.withLock { $0.last })
        let secondBody = try #require(try JSONSerialization.jsonObject(with: secondData) as? [String: Any])
        #expect(secondBody["di2DeviceName"] is NSNull && secondBody["di2Battery"] is NSNull)

        // 2. RideUserProfileMerger 双向拉回远端 di2Drivetrain，但绝不覆盖手机本地 Di2 UUID
        let remoteDrivetrain = Di2DrivetrainConfig(chainring: .single1x(teeth: 48), cassettePreset: .shimano12s11to36)
        let merged = RideUserProfileMerger.applyRemoteProfile(
            RemoteUserProfile(
                maxHr: 190,
                restHr: 58,
                di2DeviceName: "OTHER-DEVICE",
                di2Battery: 20,
                di2Drivetrain: remoteDrivetrain,
                updatedAt: tBat.addingTimeInterval(300)
            ),
            to: s1
        )
        #expect(merged.didChange && merged.settings.di2DrivetrainConfig == remoteDrivetrain)
        #expect(merged.settings.pairedDi2Device?.peripheralUUID == "DI2-LOCAL-UUID" && merged.settings.pairedDi2Device?.lastBatteryLevel == 75)

        // 3. /admin 删除骑行后，客户端增量同步收到 X-Deleted-Ride-Ids 自动清理本地 .synced 记录+轨迹+AI 缓存，同时保护 .pendingUpload / .localOnly
        let context = try TestSupport.makeInMemoryModelContext()
        let start = Date(timeIntervalSince1970: 1_765_500_000)
        let end = start.addingTimeInterval(1200)
        let syncedDeletedID = UUID()
        let pendingProtectedID = UUID()
        let localOnlyProtectedID = UUID()

        _ = try await trackStore.saveTrackPoints([TestSupport.makeTrackPoint(timestamp: start, speed: 7.0)], for: syncedDeletedID)
        _ = try await trackStore.saveTrackPoints([TestSupport.makeTrackPoint(timestamp: start, speed: 7.0)], for: pendingProtectedID)
        try await cacheStore.save(
            RideAnalysisReport(rideID: syncedDeletedID, userID: identity.currentUserID(), schemaVersion: RideAnalysisReport.currentSchemaVersion, tag: "巡航", summary: "ok", highlights: ["a"], advice: "b", visual: RideAnalysisVisual(), rideUpdatedAt: end, generatedAt: end, model: "glm-4.7-flash"),
            for: identity.currentUserID()
        )

        context.insert(TestSupport.makeRideRecord(id: syncedDeletedID, title: "已被后台删除", startDate: start, duration: 1200, totalDistance: 8000, trackPointCount: 1, syncStatus: .synced, serverId: syncedDeletedID.uuidString, updatedAt: end, syncedAt: end))
        context.insert(TestSupport.makeRideRecord(id: pendingProtectedID, title: "本地新建待传", startDate: start.addingTimeInterval(2000), duration: 1200, totalDistance: 8000, trackPointCount: 1, syncStatus: .pendingUpload, serverId: nil, updatedAt: end))
        context.insert(TestSupport.makeRideRecord(id: localOnlyProtectedID, title: "短测试", startDate: start.addingTimeInterval(4000), duration: 10, totalDistance: 20, trackPointCount: 1, syncStatus: .localOnly, serverId: nil, updatedAt: end))
        try context.save()

        let deletedHeader = [syncedDeletedID, pendingProtectedID, localOnlyProtectedID].map(\.uuidString).joined(separator: ",")
        mock.setHandler { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/rides" {
                // 模拟新建待上传记录本轮上传失败，保持 .failed 且 serverId == nil（验证新建态/未入云保护）
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 503, body: Data(#"{"detail":"busy"}"#.utf8))
            }
            if req.httpMethod == "GET", req.url?.path == "/api/rides" {
                return MockURLProtocol.jsonResponse(
                    url: req.url!,
                    statusCode: 200,
                    body: Data("[]".utf8),
                    headers: [
                        "X-Server-Cursor": "2026-12-06T12:10:00Z",
                        "X-Deleted-Ride-Ids": deletedHeader,
                    ]
                )
            }
            if req.url?.path == "/api/ignored-healthkit" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8))
            }
            if req.url?.path == "/api/user/profile" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"maxHr":190,"restHr":60,"hasCustomHr":false}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
        }

        _ = try await service.syncAll(modelContext: context, settings: baseSettings)
        let remaining = try context.fetch(FetchDescriptor<RideRecord>())
        let remainingIDs = Set(remaining.map(\.id))
        #expect(!remainingIDs.contains(syncedDeletedID))
        #expect(remainingIDs.contains(pendingProtectedID))
        #expect(remainingIDs.contains(localOnlyProtectedID))
        #expect((await trackStore.savedTracks[syncedDeletedID]) == nil)
        #expect((await cacheStore.load(for: syncedDeletedID, userID: identity.currentUserID())) == nil)
    }

    @Test("只读外设电量更新绝不推进 profileUpdatedAt，HealthKit 重定向合并收敛本地双份记录且清空云端对称清档案签名")
    @MainActor
    func peripheralTelemetryDoesNotBumpProfileAndHealthKitRedirectDedupes() async throws {
        // 1. 踏频/电变只读电量变化不影响 hasSameSyncedProfile，也不推进 RideSettingsStore.profileUpdatedAt
        let suiteName = "VeloPro.BatchA.Profile.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let t0 = Date(timeIntervalSince1970: 1_766_000_000)
        var s0 = RideSettings.default
        s0.pairedCadenceSensor = CadenceSensorBinding(peripheralUUID: "CAD-1", name: "CAD", lastBatteryLevel: 85, lastBatteryUpdatedAt: t0)
        s0.pairedDi2Device = Di2DeviceBinding(peripheralUUID: "DI2-1", name: "RD-R7150", lastBatteryLevel: 90, lastBatteryUpdatedAt: t0)

        var sBatteryOnly = s0
        sBatteryOnly.pairedCadenceSensor?.lastBatteryLevel = 62
        sBatteryOnly.pairedCadenceSensor?.lastBatteryUpdatedAt = t0.addingTimeInterval(3600)
        sBatteryOnly.pairedCadenceSensor?.alias = "冬季车踏频"
        sBatteryOnly.pairedCadenceSensor?.isEnabled = false
        sBatteryOnly.pairedDi2Device?.lastBatteryLevel = 45
        sBatteryOnly.pairedDi2Device?.lastBatteryUpdatedAt = t0.addingTimeInterval(3600)
        sBatteryOnly.pairedDi2Device?.alias = "主车电变"
        sBatteryOnly.pairedDi2Device?.isEnabled = false
        #expect(s0.hasSameSyncedProfile(as: sBatteryOnly))

        let store = RideSettingsStore(userDefaults: defaults)
        store.settings = s0
        let tsBeforeBattery = store.settings.profileUpdatedAt
        store.settings = sBatteryOnly
        #expect(store.settings.profileUpdatedAt == tsBeforeBattery)

        // 2. 上传触发服务端 HealthKit canonical_ride_id 重定向时，收敛本地双份记录并清理旧轨迹/AI 缓存
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let identity = StubUserIdentityStore(userID: "u_dedup00001")
        let trackStore = StubTrackFileStore(loadThrowsOnMissing: false)
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: try TestSupport.makeTempDirectory(prefix: "DedupAI"))
        let service = RideSyncService(
            session: mock.session,
            trackStore: trackStore,
            tombstoneStore: RideSyncTombstoneStore(userDefaults: defaults),
            identityStore: identity,
            analysisCacheStore: cacheStore,
            userDefaults: defaults
        )

        let context = try TestSupport.makeInMemoryModelContext()
        let hkUUID = UUID()
        let canonicalID = UUID()
        let localDupID = UUID()
        let start = Date(timeIntervalSince1970: 1_766_100_000)
        let end = start.addingTimeInterval(1800)

        _ = try await trackStore.saveTrackPoints([TestSupport.makeTrackPoint(timestamp: start, speed: 8.0)], for: localDupID)
        _ = try await trackStore.saveTrackPoints([TestSupport.makeTrackPoint(timestamp: start, speed: 8.0)], for: canonicalID)
        context.insert(TestSupport.makeRideRecord(id: canonicalID, title: "标准云端记录", startDate: start, duration: 1800, totalDistance: 14_000, trackPointCount: 1, syncStatus: .synced, serverId: canonicalID.uuidString, updatedAt: end, syncedAt: end, healthKitWorkoutUUID: hkUUID))
        context.insert(TestSupport.makeRideRecord(id: localDupID, title: "本地重复副本", startDate: start, duration: 1800, totalDistance: 14_000, trackPointCount: 1, syncStatus: .pendingUpload, serverId: nil, updatedAt: end.addingTimeInterval(10), healthKitWorkoutUUID: hkUUID))
        try context.save()

        let profilePutCount = Mutex<Int>(0)
        mock.setHandler { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/rides" {
                let body = """
                {"id":"\(canonicalID.uuidString)","serverId":"\(canonicalID.uuidString)","title":"标准云端记录","startDate":"2026-12-13T00:00:00Z","endDate":"2026-12-13T00:30:00Z","totalDistance":14000,"movingTime":1800,"elapsedTime":1800,"totalElevationGain":0,"averageMovingSpeed":7.78,"maxSpeed":10.0,"activeCalories":300,"heartRateZoneSeconds":{},"trackPointCount":1,"healthKitWorkoutUUID":"\(hkUUID.uuidString)","updatedAt":"2026-12-13T00:30:10Z","syncedAt":"2026-12-13T00:30:10Z"}
                """
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(body.utf8))
            }
            if req.httpMethod == "GET", req.url?.path == "/api/rides" {
                let listBody = """
                [{"id":"\(canonicalID.uuidString)","serverId":"\(canonicalID.uuidString)","title":"标准云端记录","startDate":"2026-12-13T00:00:00Z","endDate":"2026-12-13T00:30:00Z","totalDistance":14000,"movingTime":1800,"elapsedTime":1800,"totalElevationGain":0,"averageMovingSpeed":7.78,"maxSpeed":10.0,"activeCalories":300,"heartRateZoneSeconds":{},"trackPointCount":1,"healthKitWorkoutUUID":"\(hkUUID.uuidString)","updatedAt":"2026-12-13T00:30:10Z","syncedAt":"2026-12-13T00:30:10Z"}]
                """
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(listBody.utf8), headers: ["X-Server-Cursor": "2026-12-13T00:30:10Z"])
            }
            if req.url?.path == "/api/ignored-healthkit" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8))
            }
            if req.httpMethod == "GET", req.url?.path == "/api/user/profile" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"maxHr":190,"restHr":60,"hasCustomHr":false}"#.utf8))
            }
            if req.httpMethod == "PUT", req.url?.path == "/api/user/profile" {
                profilePutCount.withLock { $0 += 1 }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8))
            }
            if req.httpMethod == "DELETE", req.url?.path == "/api/user/data" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"cleared"}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
        }

        _ = try await service.syncAll(modelContext: context, settings: baseSettings)

        let afterDedup = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(afterDedup.count == 1 && afterDedup[0].id == canonicalID)
        #expect((await trackStore.savedTracks[localDupID]) == nil)

        // 3. clearRemoteUserData 对称清理 lastSyncedProfileSignature，随后再次同步档案不再被陈旧签名跳过
        _ = await service.syncUserProfile(settings: baseSettings)
        let putsBeforeClear = profilePutCount.withLock { $0 }
        try await service.clearRemoteUserData(settings: baseSettings)
        _ = await service.syncUserProfile(settings: baseSettings)
        #expect(profilePutCount.withLock { $0 } == putsBeforeClear + 1)

        // 4. 开源纯本地模式容错：Info.plist 未注入地址/密钥或残留占位符时安全解析为空串，RideSettings 正常初始化且不触发同步
        #expect(BuiltInServerConfig.resolvedBaseURL(from: nil).isEmpty)
        #expect(BuiltInServerConfig.resolvedBaseURL(from: [BuiltInServerConfig.baseURLInfoPlistKey: "$(VELOPRO_SERVER_BASE_URL)"]).isEmpty)
        #expect(BuiltInServerConfig.resolvedBaseURL(from: [BuiltInServerConfig.baseURLInfoPlistKey: "https://ride.example.com"]).isEmpty)
        #expect(BuiltInServerConfig.resolvedBaseURL(from: [BuiltInServerConfig.baseURLInfoPlistKey: "https://sync.velopro.local:8765"]) == "https://sync.velopro.local:8765")
        #expect(BuiltInServerConfig.resolvedAPIKey(from: nil).isEmpty)
        #expect(BuiltInServerConfig.resolvedAPIKey(from: [BuiltInServerConfig.apiKeyInfoPlistKey: "$(VELOPRO_SYNC_API_KEY)"]).isEmpty)
        #expect(BuiltInServerConfig.resolvedAPIKey(from: [BuiltInServerConfig.apiKeyInfoPlistKey: "your-sync-key"]).isEmpty)
        #expect(BuiltInServerConfig.resolvedAPIKey(from: [BuiltInServerConfig.apiKeyInfoPlistKey: "  local_sync_token  "]) == "local_sync_token")

        let localOnlySettings = RideSettings(serverBaseURL: "", serverAPIKey: "", enableAutoSync: false)
        #expect(!localOnlySettings.hasConfiguredServer)
        #expect(localOnlySettings.resolvedServerBaseURL == nil)
        #expect(localOnlySettings.audioCueMode == .soundEffect)
    }

    @Test("RideSyncService pinnedUserID / account-switch drain, transient 5xx profile guard, and metadata PATCH preserving pendingUpload")
    @MainActor
    func syncPinnedUserIDIsolationTransientProfileGuardAndMetadataPatchStatusPreservation() async throws {
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "SyncP0Guard")
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempDir = try TestSupport.makeTempDirectory(prefix: "SyncP0Guard")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let identity = StubUserIdentityStore(userID: "u_useralpha01")
        let trackStore = StubTrackFileStore()
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let service = RideSyncService(
            session: mock.session,
            trackStore: trackStore,
            tombstoneStore: RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity),
            identityStore: identity,
            analysisCacheStore: cacheStore,
            userDefaults: defaults
        )

        // 1. P0-6: transient 503 on GET /api/user/profile MUST return .transientFailure and NEVER trigger PUT .pushLocal
        let profilePutCount = Mutex<Int>(0)
        mock.setHandler { req, _ in
            if req.httpMethod == "GET", req.url?.path == "/api/user/profile" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 503, body: Data(#"{"detail":"unavailable"}"#.utf8))
            }
            if req.httpMethod == "PUT", req.url?.path == "/api/user/profile" {
                profilePutCount.withLock { $0 += 1 }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404)
        }
        #expect(await service.fetchUserProfileResult(settings: baseSettings) == .transientFailure)
        _ = await service.reconcileUserProfile(settings: baseSettings, onRemoteProfileMerged: nil)
        #expect(profilePutCount.withLock { $0 } == 0)

        // 404 explicitly signals .notFound
        mock.setHandler { req, _ in
            if req.httpMethod == "GET", req.url?.path == "/api/user/profile" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404, body: Data(#"{"detail":"not found"}"#.utf8))
            }
            if req.httpMethod == "PUT", req.url?.path == "/api/user/profile" {
                profilePutCount.withLock { $0 += 1 }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404)
        }
        #expect(await service.fetchUserProfileResult(settings: baseSettings) == .notFound)

        // 2. P0-8: metadata PATCH MUST NOT fire or flip .pendingUpload / .failed to .synced
        let context = try TestSupport.makeInMemoryModelContext()
        let start = Date(timeIntervalSince1970: 1_766_000_000)
        let pendingRide = TestSupport.makeRideRecord(
            title: "Cropped Ride",
            startDate: start,
            duration: 1200,
            totalDistance: 9_000,
            trackPointCount: 100,
            syncStatus: .pendingUpload,
            serverId: UUID().uuidString,
            updatedAt: start.addingTimeInterval(1200)
        )
        let failedRide = TestSupport.makeRideRecord(
            title: "Failed Upload Ride",
            startDate: start.addingTimeInterval(3600),
            duration: 1200,
            totalDistance: 9_000,
            trackPointCount: 100,
            syncStatus: .failed,
            serverId: UUID().uuidString,
            updatedAt: start.addingTimeInterval(4800)
        )
        context.insert(pendingRide)
        context.insert(failedRide)
        try context.save()

        let patchCalls = Mutex<Int>(0)
        mock.setHandler { req, _ in
            if req.httpMethod == "PATCH" {
                patchCalls.withLock { $0 += 1 }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
        }

        _ = await RideLocationPersistenceCoordinator.persistAndSyncTitle(
            "Renamed Cropped Ride",
            for: pendingRide,
            modelContext: context,
            settings: baseSettings,
            syncService: service,
            analysisService: nil,
            now: start.addingTimeInterval(1300)
        )
        _ = await RideLocationPersistenceCoordinator.persistAndSyncLocationName(
            "West Lake",
            for: pendingRide,
            modelContext: context,
            settings: baseSettings,
            syncService: service,
            analysisService: nil,
            now: start.addingTimeInterval(1310)
        )
        _ = await RideLocationPersistenceCoordinator.persistAndSyncTitle(
            "Renamed Failed Ride",
            for: failedRide,
            modelContext: context,
            settings: baseSettings,
            syncService: service,
            analysisService: nil,
            now: start.addingTimeInterval(4900)
        )
        #expect(patchCalls.withLock { $0 } == 0)
        #expect(pendingRide.syncStatus == .pendingUpload && pendingRide.title == "Renamed Cropped Ride" && pendingRide.locationName == "West Lake")
        #expect(failedRide.syncStatus == .failed && failedRide.title == "Renamed Failed Ride")

        // 3. P0-5: in-flight syncAll pins userID and aborts cleanly via cancelAndDrainActiveSync on account switch
        let switchContext = try TestSupport.makeInMemoryModelContext()
        let userARemoteID = UUID()
        let enteredListFetch = Mutex<Bool>(false)
        let capturedUserHeaders = Mutex<[String]>([])
        mock.setHandler { req, _ in
            if let uid = req.value(forHTTPHeaderField: "X-User-Id") {
                capturedUserHeaders.withLock { $0.append(uid) }
            }
            if req.url?.path == "/api/rides" {
                enteredListFetch.withLock { $0 = true }
                Thread.sleep(forTimeInterval: 0.12)
                let body = """
                [{"id":"\(userARemoteID.uuidString)","serverId":"\(userARemoteID.uuidString)","title":"Alpha Remote","startDate":"2026-12-14T00:00:00Z","endDate":"2026-12-14T00:30:00Z","totalDistance":12000,"movingTime":1800,"elapsedTime":1800,"totalElevationGain":0,"averageMovingSpeed":6.67,"maxSpeed":10.0,"activeCalories":250,"heartRateZoneSeconds":{},"trackPointCount":10,"updatedAt":"2026-12-14T00:30:00Z","syncedAt":"2026-12-14T00:30:00Z"}]
                """
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(body.utf8))
            }
            if req.url?.path == "/api/ignored-healthkit" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8))
            }
            if req.url?.path == "/api/user/profile" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"maxHr":190,"restHr":60,"hasCustomHr":false}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
        }

        let inFlightTask = Task { @MainActor in
            try? await service.syncAll(modelContext: switchContext, settings: baseSettings, forceFullSync: true)
        }
        // Wait briefly until user A's GET /api/rides is in flight, then cancel & drain and switch to user B
        for _ in 0..<40 where !enteredListFetch.withLock({ $0 }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        await service.cancelAndDrainActiveSync()
        _ = identity.importUserID("u_userbeta002")
        _ = await inFlightTask.value

        let contaminatedRides = try switchContext.fetch(FetchDescriptor<RideRecord>())
        #expect(contaminatedRides.isEmpty)
        let headers = capturedUserHeaders.withLock { $0 }
        #expect(!headers.isEmpty && headers.allSatisfy { $0 == "u_useralpha01" })
    }

    @Test("P1-6 & P1-7: ignored-healthkit 仅推未确认 pending 并同步远端清空；无本地时间戳时先合并部分远端档案再补推")
    @MainActor
    func ignoredHealthKitPendingOnlyPushAndPartialRemoteProfileMerge() async throws {
        // 1. P1-7: 本地 profileUpdatedAt == nil（出厂默认 190/60/road）遇到缺字段的已持久化远端档案时，
        //    必须先保留远端字段（184/49/gravel）再补推缺失字段，绝不直接 pushLocal 覆写云端
        let tRemote = Date(timeIntervalSince1970: 1_766_500_000)
        var localDefault = RideSettings.default
        localDefault.profileUpdatedAt = nil
        let partialRemote = RemoteUserProfile(
            maxHr: 184,
            restHr: 49,
            bikeType: "gravel",
            riderWeightKg: 71.0,
            bikeWeightKg: nil,
            hasCustomHr: true,
            updatedAt: tRemote
        )
        let resolution = RideUserProfileMerger.resolve(
            local: localDefault,
            remote: partialRemote,
            localNeedsSync: true
        )
        guard case .pullRemoteAndPushBackfill(let mergedSettings) = resolution else {
            Issue.record("Expected pullRemoteAndPushBackfill, got \(resolution)")
            return
        }
        #expect(mergedSettings.maxHeartRate == 184)
        #expect(mergedSettings.restingHeartRate == 49)
        #expect(mergedSettings.bikeType == .gravel)
        #expect(mergedSettings.riderWeightKg == 71.0)

        // 2. P1-6: GET /api/ignored-healthkit 返回空集（服务端已清空）时：
        //    - 本地先前已同步的旧条目被清掉（绝不回推复活）；
        //    - 本地离线新删的 pending 条目照常推送并确认；
        //    - GET 失败（500）时绝不推送任何条目。
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "IgnoredHKPending")
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = StubUserIdentityStore(userID: "u_ignoredhk01")
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)
        let trackStore = StubTrackFileStore()
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let service = RideSyncService(
            session: mock.session,
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            identityStore: identity,
            userDefaults: defaults
        )
        let context = try TestSupport.makeInMemoryModelContext()

        let previouslySyncedUUID = UUID()
        let offlinePendingUUID = UUID()
        tombstoneStore.addIgnoredHealthKitWorkoutUUID(previouslySyncedUUID, userID: "u_ignoredhk01")
        tombstoneStore.markIgnoredHealthKitWorkoutUUIDsSynced([previouslySyncedUUID.uuidString], userID: "u_ignoredhk01")
        tombstoneStore.addIgnoredHealthKitWorkoutUUID(offlinePendingUUID, userID: "u_ignoredhk01")

        let postedBodies = Mutex<[Data]>([])
        let getFails = Mutex<Bool>(true)
        mock.setHandler { req, body in
            let p = req.url?.path ?? ""
            if p == "/api/ignored-healthkit", req.httpMethod == "GET" {
                if getFails.withLock({ $0 }) {
                    return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 500, body: Data(#"{"detail":"err"}"#.utf8))
                }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8))
            }
            if p == "/api/ignored-healthkit", req.httpMethod == "POST" {
                if let body { postedBodies.withLock { $0.append(body) } }
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":["\#(offlinePendingUUID.uuidString.uppercased())"]}"#.utf8))
            }
            if p == "/api/rides" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("[]".utf8))
            }
            if p == "/api/user/profile" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"maxHr":190,"restHr":60,"hasCustomHr":false}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
        }

        // GET 500 -> 绝不推送
        _ = try await service.syncAll(modelContext: context, settings: baseSettings)
        #expect(postedBodies.withLock { $0 }.isEmpty)

        // GET 200 [] -> 仅推送 offlinePendingUUID，并移除远端已清空的 previouslySyncedUUID
        getFails.withLock { $0 = false }
        _ = try await service.syncAll(modelContext: context, settings: baseSettings)
        let bodies = postedBodies.withLock { $0 }
        #expect(bodies.count == 1)
        let pushedJSON = try #require(try JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        let pushedUUIDs = try #require(pushedJSON["uuids"] as? [String])
        #expect(pushedUUIDs == [offlinePendingUUID.uuidString.uppercased()])
        #expect(!tombstoneStore.isHealthKitWorkoutIgnored(previouslySyncedUUID, userID: "u_ignoredhk01"))
        #expect(tombstoneStore.isHealthKitWorkoutIgnored(offlinePendingUUID, userID: "u_ignoredhk01"))
        #expect(tombstoneStore.pendingIgnoredHealthKitWorkoutUUIDs(for: "u_ignoredhk01").isEmpty)
    }

    @Test("A1/A2: 原生记录在重定向收敛与同步合并中恒保持 importAlgorithmVersion == nil；在途上传取消透传底层网络且不驱逐新上传")
    @MainActor
    func nativeImportVersionInvariantAndUploadCancellationPropagation() async throws {
        // 1. A1: 原生规范记录（nil + healthKitWorkoutUUID）在重定向收敛和远端同步合并中绝不被非 nil 导入版本污染
        let (defaults, suite) = TestSupport.makeIsolatedUserDefaults(prefix: "NativeVerCancel")
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = StubUserIdentityStore(userID: "u_a1a2_001")
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)
        let trackStore = StubTrackFileStore()
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let service = RideSyncService(
            session: mock.session,
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            identityStore: identity,
            userDefaults: defaults
        )
        let context = try TestSupport.makeInMemoryModelContext()
        let baseSettings = RideSettings(serverBaseURL: "http://127.0.0.1:8765", serverAPIKey: "k")
        let start = Date(timeIntervalSince1970: 1_767_500_000)
        let hkUUID = UUID()
        let nativeID = UUID()
        let dupImportedID = UUID()
        let importedUpgradeID = UUID()

        let nativeRecord = TestSupport.makeRideRecord(
            id: nativeID,
            title: "原生骑行",
            startDate: start,
            duration: 600,
            totalDistance: 5000,
            movingTime: 600,
            trackPointCount: 10,
            syncStatus: .synced,
            serverId: nativeID.uuidString,
            updatedAt: start.addingTimeInterval(700),
            healthKitWorkoutUUID: hkUUID,
            importAlgorithmVersion: nil
        )
        let dupImported = TestSupport.makeRideRecord(
            id: dupImportedID,
            title: "重定向导入副本",
            startDate: start,
            duration: 600,
            totalDistance: 5000,
            movingTime: 600,
            trackPointCount: 10,
            syncStatus: .pendingUpload,
            updatedAt: start.addingTimeInterval(800),
            healthKitWorkoutUUID: hkUUID,
            importAlgorithmVersion: HealthKitImportAlgorithm.currentVersion
        )
        let importedUpgrade = TestSupport.makeRideRecord(
            id: importedUpgradeID,
            title: "旧版导入骑行",
            startDate: start.addingTimeInterval(3600),
            duration: 600,
            totalDistance: 4000,
            movingTime: 500,
            trackPointCount: 8,
            syncStatus: .synced,
            serverId: importedUpgradeID.uuidString,
            updatedAt: start.addingTimeInterval(4300),
            healthKitWorkoutUUID: UUID(),
            importAlgorithmVersion: 2
        )
        context.insert(nativeRecord)
        context.insert(dupImported)
        context.insert(importedUpgrade)
        try context.save()

        mock.setHandler { req, _ in
            let p = req.url?.path ?? ""
            if p == "/api/rides", req.httpMethod == "POST" {
                let body = #"{"serverId":"\#(nativeID.uuidString)","syncedAt":"2026-12-28T01:00:00Z"}"#
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(body.utf8))
            }
            if p == "/api/rides", req.httpMethod == "GET" {
                let list = """
                [
                  {
                    "id":"\(nativeID.uuidString)","title":"原生骑行-远端改名",
                    "startDate":"2025-12-31T10:13:20Z","endDate":"2025-12-31T10:23:20Z",
                    "totalDistance":5000,"movingTime":600,"elapsedTime":600,
                    "totalElevationGain":50,"totalElevationLoss":50,
                    "averageMovingSpeed":8.33,"maxSpeed":10.0,"activeCalories":120,
                    "heartRateZoneSeconds":{},"trackPointCount":10,
                    "healthKitWorkoutUUID":"\(hkUUID.uuidString)","importAlgorithmVersion":3,
                    "updatedAt":"2026-12-28T02:00:00Z","syncedAt":"2026-12-28T02:00:00Z",
                    "serverId":"\(nativeID.uuidString)"
                  },
                  {
                    "id":"\(importedUpgradeID.uuidString)","title":"旧版导入骑行-已升级",
                    "startDate":"2025-12-31T11:13:20Z","endDate":"2025-12-31T11:23:20Z",
                    "totalDistance":4000,"movingTime":500,"elapsedTime":500,
                    "totalElevationGain":40,"totalElevationLoss":40,
                    "averageMovingSpeed":8.0,"maxSpeed":10.0,"activeCalories":100,
                    "heartRateZoneSeconds":{},"trackPointCount":8,
                    "importAlgorithmVersion":3,
                    "updatedAt":"2026-12-28T02:00:00Z","syncedAt":"2026-12-28T02:00:00Z",
                    "serverId":"\(importedUpgradeID.uuidString)"
                  }
                ]
                """
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(list.utf8))
            }
            if p == "/api/ignored-healthkit" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"uuids":[]}"#.utf8))
            }
            if p == "/api/user/profile" {
                return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data(#"{"maxHr":190,"restHr":60,"hasCustomHr":false}"#.utf8))
            }
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: Data("{}".utf8))
        }

        // 重定向收敛：imported dup -> native canonical，native 必须保持 nil
        let convergedID = await service.uploadReturningCanonicalID(
            ride: dupImported,
            trackPoints: [TestSupport.makeTrackPoint(timestamp: start)],
            settings: baseSettings
        )
        #expect(convergedID == nativeID)
        #expect(nativeRecord.importAlgorithmVersion == nil)

        // 远端拉取合并：native 仍保持 nil，已导入记录 2 -> 3 正常升级
        _ = try await service.syncAll(modelContext: context, settings: baseSettings)
        #expect(nativeRecord.title == "原生骑行-远端改名")
        #expect(nativeRecord.importAlgorithmVersion == nil)
        #expect(importedUpgrade.importAlgorithmVersion == HealthKitImportAlgorithm.currentVersion)

        // 2. A2: 取消在途上传立即透传至底层 URLSession，不自旋等待，且新上传可正常完成
        let cancelRideID = UUID()
        let cancelRide = TestSupport.makeRideRecord(
            id: cancelRideID,
            title: "取消传播测试",
            startDate: start,
            duration: 300,
            totalDistance: 2000,
            movingTime: 300,
            trackPointCount: 5,
            syncStatus: .pendingUpload
        )
        context.insert(cancelRide)
        try context.save()

        BlockingCancelURLProtocol.reset(responseServerID: cancelRideID.uuidString)
        let cancelConfig = URLSessionConfiguration.ephemeral
        cancelConfig.protocolClasses = [BlockingCancelURLProtocol.self]
        let cancelSession = URLSession(configuration: cancelConfig)
        defer { cancelSession.invalidateAndCancel() }

        let cancelService = RideSyncService(
            session: cancelSession,
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            identityStore: identity,
            userDefaults: defaults
        )
        let firstUpload = Task { @MainActor in
            await cancelService.uploadReturningCanonicalID(
                ride: cancelRide,
                trackPoints: [TestSupport.makeTrackPoint(timestamp: start)],
                settings: baseSettings
            )
        }
        for _ in 0..<200 {
            if BlockingCancelURLProtocol.snapshot().started >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(BlockingCancelURLProtocol.snapshot().started == 1)

        await cancelService.cancelAndWaitInFlightUpload(for: cancelRideID)
        let firstResult = await firstUpload.value
        #expect(firstResult == nil)
        #expect(BlockingCancelURLProtocol.snapshot().stopped >= 1)
        #expect(cancelRide.syncStatus == .pendingUpload)

        // 取消自注销后，同一 rideID 的后续新上传正常完成且不被陈旧令牌误驱逐
        let secondResult = await cancelService.uploadReturningCanonicalID(
            ride: cancelRide,
            trackPoints: [TestSupport.makeTrackPoint(timestamp: start)],
            settings: baseSettings
        )
        #expect(secondResult == cancelRideID)
        #expect(cancelRide.syncStatus == .synced)
    }
}

private nonisolated final class BlockingCancelURLProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var started: Int = 0
        var stopped: Int = 0
        var shouldHoldFirst: Bool = true
        var responseServerID: String = ""
    }

    private static let state = Mutex<State>(State())

    static func reset(responseServerID: String) {
        state.withLock {
            $0 = State(started: 0, stopped: 0, shouldHoldFirst: true, responseServerID: responseServerID)
        }
    }

    static func snapshot() -> State {
        state.withLock { $0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (hold, serverID) = Self.state.withLock { s -> (Bool, String) in
            s.started += 1
            if s.shouldHoldFirst {
                s.shouldHoldFirst = false
                return (true, s.responseServerID)
            }
            return (false, s.responseServerID)
        }
        if hold {
            // 挂起等待 URLSession 任务取消触发 stopLoading()
            return
        }
        let url = request.url ?? URL(string: "http://127.0.0.1:8765/api/rides")!
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        let body = Data(#"{"serverId":"\#(serverID)","syncedAt":"2026-12-28T03:00:00Z"}"#.utf8)
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.state.withLock { $0.stopped += 1 }
    }
}

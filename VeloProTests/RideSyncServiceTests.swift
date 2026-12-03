//
//  RideSyncServiceTests.swift
//  VeloProTests
//

import Foundation
import SwiftData
import Synchronization
import Testing
@testable import VeloPro

// MARK: - URLProtocol 测试桩（Swift 6.4 并发安全）

private final class MockHTTPStubStore: @unchecked Sendable {
    static let shared = MockHTTPStubStore()

    private let lock = NSLock()
    private var handler: (@Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data))?
    private var requests: [(request: URLRequest, body: Data?)] = []

    func reset(
        handler: @escaping @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)
    ) {
        lock.lock()
        self.handler = handler
        self.requests.removeAll()
        lock.unlock()
    }

    func clear() {
        lock.lock()
        self.handler = nil
        self.requests.removeAll()
        lock.unlock()
    }

    func recordAndHandle(_ request: URLRequest, body: Data?) throws -> (HTTPURLResponse, Data) {
        lock.lock()
        requests.append((request, body))
        let currentHandler = handler
        lock.unlock()

        guard let currentHandler else {
            throw URLError(.badServerResponse)
        }
        return try currentHandler(request, body)
    }

    func recordedRequests() -> [(request: URLRequest, body: Data?)] {
        lock.lock()
        let copy = requests
        lock.unlock()
        return copy
    }
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let bodyData = Self.readBody(from: request)
        do {
            let (response, data) = try MockHTTPStubStore.shared.recordAndHandle(request, body: bodyData)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }
}

// MARK: - 测试用隔离本地轨迹存储

private actor InMemorySyncTrackStore: TrackFileStoreProtocol {
    private var storage: [UUID: [TrackPoint]] = [:]

    nonisolated func relativePath(for rideID: UUID) -> String {
        "VeloPro/Tracks/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        URL(filePath: "/tmp/\(relativePath)")
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        storage[rideID] = points
        return relativePath(for: rideID)
    }

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] {
        guard let matched = storage.first(where: { self.relativePath(for: $0.key) == relativePath }) else {
            throw TrackStorageError.fileNotFound(relativePath)
        }
        return matched.value
    }

    func deleteTrackFile(relativePath: String) async throws {
        if let matched = storage.first(where: { self.relativePath(for: $0.key) == relativePath }) {
            storage.removeValue(forKey: matched.key)
        }
    }

    func containsTrack(for rideID: UUID) -> Bool {
        storage[rideID] != nil
    }
}

// MARK: - 测试用隔离用户身份存储

private nonisolated final class StubUserIdentityStore: RideUserIdentityStoreProtocol, Sendable {
    private struct State: Sendable {
        var userID: String
        var isNewlyProvisionedOnUpgrade: Bool
    }

    private let state: Mutex<State>

    init(userID: String = "u_testuser0001", isNewlyProvisionedOnUpgrade: Bool = false) {
        self.state = Mutex(State(userID: userID, isNewlyProvisionedOnUpgrade: isNewlyProvisionedOnUpgrade))
    }

    var isNewlyProvisionedOnUpgrade: Bool {
        state.withLock { $0.isNewlyProvisionedOnUpgrade }
    }

    func currentUserID() -> String {
        state.withLock { $0.userID }
    }

    @discardableResult
    func importUserID(_ rawUserID: String) -> Bool {
        guard let valid = RideUserIdentityStore.normalizedValidUserID(from: rawUserID) else {
            return false
        }
        state.withLock { current in
            current.userID = valid
            current.isNewlyProvisionedOnUpgrade = false
        }
        return true
    }

    func markUpgradeMigrationCompleted() {
        state.withLock { $0.isNewlyProvisionedOnUpgrade = false }
    }
}

// MARK: - 测试套件

@Suite("个人服务器双向云端同步服务测试", .serialized)
struct RideSyncServiceTests {
    private let baseSettings = RideSettings(
        serverBaseURL: "http://YOUR_SERVER_IP:8765/",
        serverAPIKey: "test-secret-key-2026",
        enableAutoSync: true
    )

    private func makeMockedService(
        trackStore: InMemorySyncTrackStore = InMemorySyncTrackStore(),
        identityStore: any RideUserIdentityStoreProtocol = StubUserIdentityStore(),
        analysisCacheStore: RideAnalysisCacheStore = .shared
    ) -> RideSyncService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        let suiteName = "com.aaron.VeloProTests.sync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return RideSyncService(
            session: session,
            trackStore: trackStore,
            tombstoneStore: RideSyncTombstoneStore(userDefaults: defaults, identityStore: identityStore),
            identityStore: identityStore,
            analysisCacheStore: analysisCacheStore,
            userDefaults: defaults
        )
    }

    private func makeInMemoryModelContext() throws -> ModelContext {
        let schema = Schema([RideRecord.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return ModelContext(container)
    }

    private func makeSampleTrackPoints(start: Date) -> [TrackPoint] {
        [
            TrackPoint(
                timestamp: start,
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 15.0,
                horizontalAccuracy: 4.0,
                speed: 7.5,
                heartRate: 145,
                estimatedPower: 185.0,
                grade: 1.2,
                distanceFromStart: 0.0
            ),
            TrackPoint(
                timestamp: start.addingTimeInterval(1),
                latitude: 31.2305,
                longitude: 121.4738,
                altitude: 15.5,
                horizontalAccuracy: 4.5,
                speed: 8.0,
                heartRate: 148,
                estimatedPower: 195.0,
                grade: 1.5,
                distanceFromStart: 8.0
            ),
        ]
    }

    private static func makeHTTPResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    @Test("Info.plist 已配置 ATS 允许访问内置服务器，内置配置与旧版 UserDefaults 解码平滑兼容")
    func verifiesATSConfigurationAndSettingsBackwardCompatibility() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        let ats = info["NSAppTransportSecurity"] as? [String: Any]
        let allowsArbitraryLoads = ats?["NSAllowsArbitraryLoads"] as? Bool
        #expect(allowsArbitraryLoads == true)

        // 验证默认内置服务器配置与自动同步开箱即用
        let defaults = RideSettings.default
        #expect(defaults.serverBaseURL == BuiltInServerConfig.baseURL)
        #expect(defaults.serverAPIKey == BuiltInServerConfig.apiKey)
        #expect(defaults.enableAutoSync == true)
        #expect(defaults.hasConfiguredServer == true)
        #expect(defaults.audioCueMode == .soundEffect)
        #expect(defaults.isScreenLockEnabled == false)

        // 场景一：旧版未包含 serverAPIKey 与 audioCueMode，且开启了旧语音开关 -> 平滑升级为内置密钥与清脆提示音
        let legacyEnabledJSON = """
        {
            "riderWeightKg": 68.5,
            "bikeWeightKg": 8.2,
            "bikeType": "road",
            "rollingResistanceCoefficient": 0.004,
            "dragAreaCdA": 0.32,
            "maxHeartRate": 188,
            "isAutoPauseEnabled": true,
            "autoPauseSpeedThresholdKmh": 3.0,
            "autoResumeSpeedThresholdKmh": 5.0,
            "autoPauseDelaySeconds": 3.0,
            "autoResumeDistanceMeters": 12.0,
            "isVoiceAnnouncementEnabled": true,
            "serverBaseURL": "http://YOUR_SERVER_IP:8765",
            "enableAutoSync": true
        }
        """.data(using: .utf8)!

        let decodedEnabled = try JSONDecoder().decode(RideSettings.self, from: legacyEnabledJSON)
        #expect(decodedEnabled.riderWeightKg == 68.5)
        #expect(decodedEnabled.serverBaseURL == "http://YOUR_SERVER_IP:8765")
        #expect(decodedEnabled.serverAPIKey == BuiltInServerConfig.apiKey)
        #expect(decodedEnabled.enableAutoSync == true)
        #expect(decodedEnabled.audioCueMode == .soundEffect)
        #expect(decodedEnabled.isScreenLockEnabled == false)

        // 场景二：旧版空服务器配置且关闭语音 -> 迁移至内置服务器 + 自动同步开启 + 保持声音关闭
        let legacyEmptyServerJSON = """
        {
            "riderWeightKg": 72.0,
            "bikeWeightKg": 9.5,
            "bikeType": "gravel",
            "isVoiceAnnouncementEnabled": false,
            "serverBaseURL": "",
            "serverAPIKey": "",
            "enableAutoSync": false
        }
        """.data(using: .utf8)!

        let decodedMigrated = try JSONDecoder().decode(RideSettings.self, from: legacyEmptyServerJSON)
        #expect(decodedMigrated.bikeType == .gravel)
        #expect(decodedMigrated.serverBaseURL == BuiltInServerConfig.baseURL)
        #expect(decodedMigrated.serverAPIKey == BuiltInServerConfig.apiKey)
        #expect(decodedMigrated.enableAutoSync == true)
        #expect(decodedMigrated.audioCueMode == .off)
    }

    @Test("健康检查正确校验 X-API-Key 与 15 秒超时并区分正常/密钥无效/无法连接")
    func checkHealthHandlesHealthyUnauthorizedAndUnreachable() async {
        let service = makeMockedService()

        // 1. 连接正常
        MockHTTPStubStore.shared.reset { request, _ in
            let response = Self.makeHTTPResponse(url: request.url!, statusCode: 200)
            let data = #"{"status":"ok"}"#.data(using: .utf8)!
            return (response, data)
        }

        let healthyStatus = await service.checkHealth(settings: baseSettings)
        #expect(healthyStatus == .healthy)
        #expect(healthyStatus.displayMessage == "连接正常")

        let recorded = MockHTTPStubStore.shared.recordedRequests()
        #expect(recorded.count == 1)
        #expect(recorded[0].request.httpMethod == "GET")
        #expect(recorded[0].request.url?.absoluteString == "http://YOUR_SERVER_IP:8765/api/health")
        #expect(recorded[0].request.value(forHTTPHeaderField: "X-API-Key") == "test-secret-key-2026")
        #expect(recorded[0].request.timeoutInterval == 15)

        // 2. 401 密钥无效
        MockHTTPStubStore.shared.reset { request, _ in
            let response = Self.makeHTTPResponse(url: request.url!, statusCode: 401)
            return (response, Data(#"{"detail":"Invalid API key"}"#.utf8))
        }
        let unauthorizedStatus = await service.checkHealth(settings: baseSettings)
        #expect(unauthorizedStatus == .unauthorized)
        #expect(unauthorizedStatus.displayMessage == "密钥无效")

        // 3. 网络异常 -> 无法连接
        MockHTTPStubStore.shared.reset { _, _ in
            throw URLError(.cannotConnectToHost)
        }
        let unreachableStatus = await service.checkHealth(settings: baseSettings)
        #expect(unreachableStatus == .unreachable)
        #expect(unreachableStatus.displayMessage == "无法连接")

        MockHTTPStubStore.shared.clear()
    }

    @Test("401 鉴权失败时 uploadRide 抛出 unauthorized 且本地记录标记为 failed")
    @MainActor
    func unauthorizedUploadMarksRecordAsFailed() async throws {
        let context = try makeInMemoryModelContext()
        let trackStore = InMemorySyncTrackStore()
        let service = makeMockedService(trackStore: trackStore)

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let points = makeSampleTrackPoints(start: start)
        let relPath = try await trackStore.saveTrackPoints(points, for: rideID)

        let record = RideRecord(
            id: rideID,
            title: "上午骑行",
            startDate: start,
            endDate: start.addingTimeInterval(600),
            totalDistance: 4_500,
            movingTime: 580,
            elapsedTime: 600,
            totalElevationGain: 45,
            averageMovingSpeed: 7.75,
            maxSpeed: 11.2,
            trackFileRelativePath: relPath,
            trackPointCount: points.count,
            syncStatus: .pendingUpload,
            updatedAt: start.addingTimeInterval(600)
        )
        context.insert(record)
        try context.save()

        MockHTTPStubStore.shared.reset { request, _ in
            let response = Self.makeHTTPResponse(url: request.url!, statusCode: 401)
            return (response, Data(#"{"detail":"Unauthorized"}"#.utf8))
        }

        await #expect(throws: RideSyncError.unauthorized) {
            _ = try await service.uploadRide(
                record.makeUploadPayload(trackPoints: points),
                settings: baseSettings
            )
        }

        let succeeded = await service.upload(ride: record, trackPoints: points, settings: baseSettings)
        #expect(succeeded == false)
        #expect(record.syncStatus == .failed)

        MockHTTPStubStore.shared.clear()
    }

    @Test("幂等上传正确序列化载荷并更新本地 serverId、syncedAt 与 syncStatus")
    @MainActor
    func idempotentUploadUpdatesRecordMetadata() async throws {
        let context = try makeInMemoryModelContext()
        let trackStore = InMemorySyncTrackStore()
        let service = makeMockedService(trackStore: trackStore)

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_700_010_000)
        let points = makeSampleTrackPoints(start: start)
        let relPath = try await trackStore.saveTrackPoints(points, for: rideID)

        let record = RideRecord(
            id: rideID,
            title: "傍晚骑行",
            startDate: start,
            endDate: start.addingTimeInterval(1_200),
            totalDistance: 9_600,
            movingTime: 1_150,
            elapsedTime: 1_200,
            totalElevationGain: 120,
            totalElevationLoss: 110,
            averageMovingSpeed: 8.34,
            maxSpeed: 13.5,
            averageHeartRate: 152,
            maxHeartRate: 176,
            averagePower: 205,
            maxPower: 380,
            activeCalories: 310,
            heartRateZoneSeconds: ["Z1": 60, "Z2": 400, "Z3": 500, "Z4": 190, "Z5": 0],
            trackFileRelativePath: relPath,
            trackPointCount: points.count,
            syncStatus: .pendingUpload,
            updatedAt: start.addingTimeInterval(1_200)
        )
        context.insert(record)
        try context.save()

        let expectedSyncedAtString = "2026-11-22T08:15:00Z"
        MockHTTPStubStore.shared.reset { request, body in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "http://YOUR_SERVER_IP:8765/api/rides")
            #expect(request.value(forHTTPHeaderField: "X-API-Key") == "test-secret-key-2026")
            #expect(body != nil)

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let payload = try decoder.decode(RideUploadPayload.self, from: body!)
            #expect(payload.id == rideID)
            #expect(payload.title == "傍晚骑行")
            #expect(payload.trackPoints.count == 2)
            #expect(payload.averageHeartRate == 152)

            let responseJSON = """
            {
                "serverId": "\(rideID.uuidString)",
                "syncedAt": "\(expectedSyncedAtString)"
            }
            """
            return (
                Self.makeHTTPResponse(url: request.url!, statusCode: 200),
                Data(responseJSON.utf8)
            )
        }

        let uploadedFirst = await service.upload(ride: record, trackPoints: points, settings: baseSettings)
        #expect(uploadedFirst == true)
        #expect(record.syncStatus == .synced)
        #expect(record.serverId == rideID.uuidString)
        #expect(record.syncedAt != nil)

        // 幂等重复上传保持一致
        let uploadedSecond = await service.upload(ride: record, trackPoints: points, settings: baseSettings)
        #expect(uploadedSecond == true)
        #expect(record.syncStatus == .synced)
        #expect(MockHTTPStubStore.shared.recordedRequests().count == 2)

        MockHTTPStubStore.shared.clear()
    }

    @Test("双向 syncAll 先上传本地待同步/失败记录，再拉取并写入本地缺失历史记录")
    @MainActor
    func syncAllUploadsPendingAndRestoresMissingRemoteRides() async throws {
        let context = try makeInMemoryModelContext()
        let trackStore = InMemorySyncTrackStore()
        let service = makeMockedService(trackStore: trackStore)

        let pendingID = UUID()
        let failedID = UUID()
        let existingSyncedID = UUID()
        let remoteMissingID = UUID()

        let t0 = Date(timeIntervalSince1970: 1_700_020_000)
        let pendingPoints = makeSampleTrackPoints(start: t0)
        let failedPoints = makeSampleTrackPoints(start: t0.addingTimeInterval(3_600))
        let pendingPath = try await trackStore.saveTrackPoints(pendingPoints, for: pendingID)
        let failedPath = try await trackStore.saveTrackPoints(failedPoints, for: failedID)

        let pendingRide = RideRecord(
            id: pendingID,
            title: "待上传骑行",
            startDate: t0,
            endDate: t0.addingTimeInterval(500),
            totalDistance: 3_200,
            movingTime: 480,
            elapsedTime: 500,
            totalElevationGain: 25,
            averageMovingSpeed: 6.67,
            maxSpeed: 10.0,
            trackFileRelativePath: pendingPath,
            trackPointCount: pendingPoints.count,
            syncStatus: .pendingUpload,
            updatedAt: t0.addingTimeInterval(500)
        )
        let failedRide = RideRecord(
            id: failedID,
            title: "重试上传骑行",
            startDate: t0.addingTimeInterval(3_600),
            endDate: t0.addingTimeInterval(4_200),
            totalDistance: 4_800,
            movingTime: 590,
            elapsedTime: 600,
            totalElevationGain: 60,
            averageMovingSpeed: 8.13,
            maxSpeed: 12.0,
            trackFileRelativePath: failedPath,
            trackPointCount: failedPoints.count,
            syncStatus: .failed,
            updatedAt: t0.addingTimeInterval(4_200)
        )
        let existingSyncedRide = RideRecord(
            id: existingSyncedID,
            title: "已同步本地记录",
            startDate: t0.addingTimeInterval(-3_600),
            endDate: t0.addingTimeInterval(-3_000),
            totalDistance: 5_000,
            movingTime: 600,
            elapsedTime: 600,
            totalElevationGain: 30,
            averageMovingSpeed: 8.33,
            maxSpeed: 11.0,
            trackFileRelativePath: trackStore.relativePath(for: existingSyncedID),
            trackPointCount: 10,
            syncStatus: .synced,
            serverId: existingSyncedID.uuidString,
            updatedAt: t0.addingTimeInterval(-3_000),
            syncedAt: t0.addingTimeInterval(-2_900)
        )

        context.insert(pendingRide)
        context.insert(failedRide)
        context.insert(existingSyncedRide)
        try context.save()

        MockHTTPStubStore.shared.reset { request, body in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""

            if method == "POST", path == "/api/rides" {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let payload = try decoder.decode(RideUploadPayload.self, from: body!)
                let receiptJSON = """
                {
                    "serverId": "\(payload.id.uuidString)",
                    "syncedAt": "2026-11-22T08:20:00Z"
                }
                """
                return (
                    Self.makeHTTPResponse(url: request.url!, statusCode: 200),
                    Data(receiptJSON.utf8)
                )
            }

            if method == "GET", path == "/api/rides" {
                let listJSON = """
                [
                    {
                        "id": "\(remoteMissingID.uuidString)",
                        "serverId": "\(remoteMissingID.uuidString)",
                        "title": "云端恢复夜骑",
                        "startDate": "2026-11-20T12:00:00Z",
                        "endDate": "2026-11-20T13:00:00Z",
                        "totalDistance": 28500.0,
                        "movingTime": 3400.0,
                        "elapsedTime": 3600.0,
                        "totalElevationGain": 320.0,
                        "totalElevationLoss": 315.0,
                        "averageMovingSpeed": 8.38,
                        "maxSpeed": 14.2,
                        "averageHeartRate": 155,
                        "maxHeartRate": 181,
                        "averagePower": 212.0,
                        "maxPower": 410.0,
                        "activeCalories": 680.0,
                        "heartRateZoneSeconds": {"Z1": 100, "Z2": 1200, "Z3": 1400, "Z4": 600, "Z5": 100},
                        "trackPointCount": 3400,
                        "updatedAt": "2026-11-20T13:01:00Z",
                        "syncedAt": "2026-11-20T13:02:00Z"
                    },
                    {
                        "id": "\(existingSyncedID.uuidString)",
                        "serverId": "\(existingSyncedID.uuidString)",
                        "title": "已同步本地记录",
                        "startDate": "2026-11-19T08:00:00Z",
                        "endDate": "2026-11-19T08:10:00Z",
                        "totalDistance": 5000.0,
                        "movingTime": 600.0,
                        "elapsedTime": 600.0,
                        "totalElevationGain": 30.0,
                        "totalElevationLoss": 28.0,
                        "averageMovingSpeed": 8.33,
                        "maxSpeed": 11.0,
                        "averageHeartRate": null,
                        "maxHeartRate": null,
                        "averagePower": null,
                        "maxPower": null,
                        "activeCalories": 120.0,
                        "heartRateZoneSeconds": {"Z1": 0, "Z2": 0, "Z3": 0, "Z4": 0, "Z5": 0},
                        "trackPointCount": 10,
                        "updatedAt": "2026-11-19T08:11:00Z",
                        "syncedAt": "2026-11-19T08:12:00Z"
                    }
                ]
                """
                return (
                    Self.makeHTTPResponse(url: request.url!, statusCode: 200),
                    Data(listJSON.utf8)
                )
            }

            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let summary = try await service.syncAll(modelContext: context, settings: baseSettings)

        #expect(summary.uploadedCount == 2)
        #expect(summary.downloadedCount == 1)
        #expect(summary.failedCount == 0)

        #expect(pendingRide.syncStatus == .synced)
        #expect(failedRide.syncStatus == .synced)

        let allRecords = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(allRecords.count == 4)

        let restored = try #require(allRecords.first { $0.id == remoteMissingID })
        #expect(restored.title == "云端恢复夜骑")
        #expect(restored.syncStatus == .synced)
        #expect(restored.serverId == remoteMissingID.uuidString)
        #expect(restored.totalDistance == 28_500.0)
        #expect(restored.trackPointCount == 3_400)
        #expect(restored.averageHeartRate == 155)
        #expect(await trackStore.containsTrack(for: remoteMissingID) == false)

        // 确认执行顺序：先 POST 上传待同步/失败记录，再 GET 拉取远端列表
        let rideRequests = MockHTTPStubStore.shared.recordedRequests().filter {
            $0.request.url?.path == "/api/rides"
        }
        #expect(rideRequests.count == 3)
        #expect(rideRequests[0].request.httpMethod == "POST")
        #expect(rideRequests[1].request.httpMethod == "POST")
        #expect(rideRequests[2].request.httpMethod == "GET")

        MockHTTPStubStore.shared.clear()
    }

    @Test("fetchTracksIfNeeded 在本地缺失轨迹时按需从云端拉取并缓存到本地，二次读取不走网络")
    @MainActor
    func fetchTracksIfNeededDownloadsCachesAndHitsLocalCache() async throws {
        let context = try makeInMemoryModelContext()
        let trackStore = InMemorySyncTrackStore()
        let service = makeMockedService(trackStore: trackStore)

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_700_030_000)
        let restoredRide = RideRecord(
            id: rideID,
            title: "云端恢复骑行",
            startDate: start,
            endDate: start.addingTimeInterval(600),
            totalDistance: 4_200,
            movingTime: 550,
            elapsedTime: 600,
            totalElevationGain: 40,
            averageMovingSpeed: 7.6,
            maxSpeed: 11.0,
            trackFileRelativePath: trackStore.relativePath(for: rideID),
            trackPointCount: 2,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: start.addingTimeInterval(600),
            syncedAt: start.addingTimeInterval(610)
        )
        context.insert(restoredRide)
        try context.save()

        MockHTTPStubStore.shared.reset { request, _ in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/api/rides/\(rideID.uuidString)/tracks")
            #expect(request.value(forHTTPHeaderField: "X-API-Key") == "test-secret-key-2026")

            let tracksJSON = """
            [
                {
                    "timestamp": "2026-11-21T08:00:00Z",
                    "latitude": 31.2304,
                    "longitude": 121.4737,
                    "altitude": 12.0,
                    "horizontalAccuracy": 4.2,
                    "speed": 7.5,
                    "heartRate": 144,
                    "estimatedPower": 180.0,
                    "grade": 0.5,
                    "distanceFromStart": 0.0
                },
                {
                    "timestamp": "2026-11-21T08:00:01Z",
                    "latitude": 31.2305,
                    "longitude": 121.4738,
                    "altitude": 12.4,
                    "horizontalAccuracy": 4.0,
                    "speed": 8.1,
                    "heartRate": 147,
                    "estimatedPower": 192.0,
                    "grade": 0.8,
                    "distanceFromStart": 8.0
                }
            ]
            """
            return (
                Self.makeHTTPResponse(url: request.url!, statusCode: 200),
                Data(tracksJSON.utf8)
            )
        }

        // 首次拉取：本地无文件 -> 请求云端并缓存
        let firstLoad = try await service.fetchTracksIfNeeded(for: restoredRide, settings: baseSettings)
        #expect(firstLoad.count == 2)
        #expect(firstLoad[0].heartRate == 144)
        #expect(firstLoad[1].distanceFromStart == 8.0)
        #expect(await trackStore.containsTrack(for: rideID) == true)
        #expect(MockHTTPStubStore.shared.recordedRequests().count == 1)

        // 二次读取：命中本地缓存，不发起任何网络请求
        let secondLoad = try await service.fetchTracksIfNeeded(for: restoredRide, settings: baseSettings)
        #expect(secondLoad == firstLoad)
        #expect(MockHTTPStubStore.shared.recordedRequests().count == 1)

        MockHTTPStubStore.shared.clear()
    }

    @Test("标题更新与远端删除在正常与离线场景下均不阻塞本地")
    func updateRemoteTitleAndDeleteRemoteRideHandleSuccessAndOffline() async throws {
        let service = makeMockedService()
        let rideID = UUID()
        let updateDate = Date(timeIntervalSince1970: 1_700_040_000)

        MockHTTPStubStore.shared.reset { request, body in
            if request.httpMethod == "PATCH", request.url?.path == "/api/rides/\(rideID.uuidString)" {
                let jsonObject = try JSONSerialization.jsonObject(with: body!) as? [String: Any]
                #expect(jsonObject?["title"] as? String == "重命名骑行")
                #expect(jsonObject?["updatedAt"] as? String != nil)
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{}"#.utf8))
            }
            if request.httpMethod == "DELETE", request.url?.path == "/api/rides/\(rideID.uuidString)" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"deleted"}"#.utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let titleUpdated = await service.updateRemoteTitle(
            rideID: rideID,
            title: "重命名骑行",
            updatedAt: updateDate,
            settings: baseSettings
        )
        #expect(titleUpdated == true)

        let remoteDeleted = await service.deleteRemoteRide(rideID: rideID, settings: baseSettings)
        #expect(remoteDeleted == true)

        // 离线失败时静默返回 false
        MockHTTPStubStore.shared.reset { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        let offlineUpdate = await service.updateRemoteTitle(
            rideID: rideID,
            title: "离线修改",
            updatedAt: updateDate,
            settings: baseSettings
        )
        let offlineDelete = await service.deleteRemoteRide(rideID: rideID, settings: baseSettings)
        #expect(offlineUpdate == false)
        #expect(offlineDelete == false)

        MockHTTPStubStore.shared.clear()
    }

    @Test("离线删除进入 pendingDeleteRideIDs，syncAll 严格按先删、再传、后拉顺序执行且不回弹")
    @MainActor
    func syncAllProcessesPendingDeletesBeforeUploadAndPullWithoutResurrection() async throws {
        let suiteName = "VeloProTests.SyncOrder.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let tombstoneStore = RideSyncTombstoneStore(userDefaults: isolatedDefaults)
        let trackStore = InMemorySyncTrackStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let service = RideSyncService(
            session: URLSession(configuration: config),
            trackStore: trackStore,
            tombstoneStore: tombstoneStore
        )

        let context = try makeInMemoryModelContext()
        let now = Date(timeIntervalSince1970: 1_700_050_000)

        let deletedRideID = UUID()
        let pendingUploadRideID = UUID()
        let invalidShortRideID = UUID()
        let validRemoteRideID = UUID()

        // 离线删除记录进入待删队列
        tombstoneStore.addPendingDeleteRideID(deletedRideID)

        // 本地一条有效待上传记录
        let pendingRide = RideRecord(
            id: pendingUploadRideID,
            title: "待上传骑行",
            startDate: now,
            endDate: now.addingTimeInterval(600),
            totalDistance: 4_500,
            movingTime: 600,
            elapsedTime: 600,
            totalElevationGain: 45,
            averageMovingSpeed: 7.5,
            maxSpeed: 11.0,
            trackFileRelativePath: trackStore.relativePath(for: pendingUploadRideID),
            trackPointCount: 2,
            syncStatus: .pendingUpload,
            updatedAt: now
        )
        _ = try await trackStore.saveTrackPoints(makeSampleTrackPoints(start: now), for: pendingUploadRideID)
        context.insert(pendingRide)

        // 本地一条 < 50m 且 < 15s 的无效测试记录（标记为 .localOnly，不应上传）
        let shortLocalRide = RideRecord(
            id: invalidShortRideID,
            title: "误触测试",
            startDate: now.addingTimeInterval(-300),
            endDate: now.addingTimeInterval(-290),
            totalDistance: 20,
            movingTime: 10,
            elapsedTime: 10,
            totalElevationGain: 0,
            averageMovingSpeed: 2.0,
            maxSpeed: 2.5,
            trackFileRelativePath: trackStore.relativePath(for: invalidShortRideID),
            trackPointCount: 0,
            syncStatus: .localOnly,
            updatedAt: now
        )
        context.insert(shortLocalRide)
        try context.save()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let remoteSummaries = [
            // 模拟服务器在 DELETE 之前还残留 deletedRideID（若未先删或未过滤则会回弹）
            RemoteRideSummary(
                id: validRemoteRideID,
                serverId: validRemoteRideID.uuidString,
                title: "云端已有骑行",
                startDate: now.addingTimeInterval(-7200),
                endDate: now.addingTimeInterval(-3600),
                totalDistance: 18_000,
                movingTime: 3_600,
                elapsedTime: 3_600,
                totalElevationGain: 120,
                totalElevationLoss: 115,
                averageMovingSpeed: 5.0,
                maxSpeed: 9.5,
                averageHeartRate: 142,
                maxHeartRate: 168,
                averagePower: 170,
                maxPower: 290,
                normalizedPowerWatts: 182,
                activeCalories: 420,
                heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
                trackPointCount: 0,
                healthKitWorkoutUUID: nil,
                updatedAt: now.addingTimeInterval(-3600),
                syncedAt: now.addingTimeInterval(-3600)
            )
        ]
        let listData = try encoder.encode(remoteSummaries)

        MockHTTPStubStore.shared.reset { request, _ in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""

            if method == "DELETE", path == "/api/rides/\(deletedRideID.uuidString)" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"deleted"}"#.utf8))
            }
            if method == "POST", path == "/api/rides" {
                let receipt = RideSyncReceipt(serverId: pendingUploadRideID.uuidString, syncedAt: now)
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), try encoder.encode(receipt))
            }
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "GET", path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), listData)
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let summary = try await service.syncAll(modelContext: context, settings: baseSettings)

        #expect(summary.uploadedCount == 1)
        #expect(summary.downloadedCount == 1)
        #expect(summary.failedCount == 0)
        #expect(tombstoneStore.pendingDeleteRideIDs.isEmpty)

        let recorded = MockHTTPStubStore.shared.recordedRequests()
        let signatures = recorded.map { "\($0.request.httpMethod ?? "") \($0.request.url?.path ?? "")" }

        let deleteIndex = signatures.firstIndex(of: "DELETE /api/rides/\(deletedRideID.uuidString)")
        let uploadIndex = signatures.firstIndex(of: "POST /api/rides")
        let pullIndex = signatures.firstIndex(of: "GET /api/rides")

        #expect(deleteIndex != nil)
        #expect(uploadIndex != nil)
        #expect(pullIndex != nil)
        #expect(deleteIndex! < uploadIndex!)
        #expect(uploadIndex! < pullIndex!)

        // 验证本地最终只有 pendingUploadRide 和 validRemoteRide + shortLocalRide（共 3 条，不含 deletedRideID）
        let fetched = try context.fetch(FetchDescriptor<RideRecord>())
        let fetchedIDs = Set(fetched.map(\.id))
        #expect(fetchedIDs == Set([pendingUploadRideID, invalidShortRideID, validRemoteRideID]))
        #expect(shortLocalRide.syncStatus == .localOnly)

        MockHTTPStubStore.shared.clear()
    }

    @Test("本地非空且存在增量游标时发起 ?since= 增量请求，本地为空或强制全量时自动全量恢复")
    @MainActor
    func syncAllUsesIncrementalSinceWhenLocalNonEmptyAndFallsBackToFullWhenEmpty() async throws {
        let suiteName = "VeloProTests.IncrementalSync.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let trackStore = InMemorySyncTrackStore()
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: isolatedDefaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let service = RideSyncService(
            session: URLSession(configuration: config),
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            userDefaults: isolatedDefaults
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let baseDate = Date(timeIntervalSince1970: 1_700_100_000)

        let remoteSummary = RemoteRideSummary(
            id: UUID(),
            serverId: UUID().uuidString,
            title: "云端恢复骑行",
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(1800),
            totalDistance: 12_000,
            movingTime: 1800,
            elapsedTime: 1800,
            totalElevationGain: 80,
            totalElevationLoss: 75,
            averageMovingSpeed: 6.67,
            maxSpeed: 10.5,
            averageHeartRate: 140,
            maxHeartRate: 165,
            averagePower: 175,
            maxPower: 280,
            normalizedPowerWatts: 185,
            activeCalories: 350,
            heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
            trackPointCount: 0,
            healthKitWorkoutUUID: nil,
            updatedAt: baseDate.addingTimeInterval(1800),
            syncedAt: baseDate.addingTimeInterval(1800)
        )
        let listData = try encoder.encode([remoteSummary])

        MockHTTPStubStore.shared.reset { request, _ in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "GET", path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), listData)
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        // 1. 本地为空：即使先同步过也应发起全量请求（不带 since），并记录 lastIncrementalSyncAt
        let context = try makeInMemoryModelContext()
        _ = try await service.syncAll(modelContext: context, settings: baseSettings)
        #expect(service.lastIncrementalSyncAt != nil)

        let firstGetRides = MockHTTPStubStore.shared.recordedRequests()
            .first { $0.request.httpMethod == "GET" && $0.request.url?.path == "/api/rides" }
        #expect(firstGetRides?.request.url?.query == nil)

        // 2. 本地非空且存在游标：应发起带 ?since= 的增量请求
        MockHTTPStubStore.shared.reset { request, _ in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "GET", path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data("[]".utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        _ = try await service.syncAll(modelContext: context, settings: baseSettings)
        let secondGetRides = MockHTTPStubStore.shared.recordedRequests()
            .first { $0.request.httpMethod == "GET" && $0.request.url?.path == "/api/rides" }
        let components = secondGetRides.flatMap { URLComponents(url: $0.request.url!, resolvingAgainstBaseURL: false) }
        let sinceParam = components?.queryItems?.first(where: { $0.name == "since" })?.value
        #expect(sinceParam != nil && !sinceParam!.isEmpty)

        // 3. 换机/重装（新空库但 UserDefaults 仍保留游标）：应自动退回全量恢复（不带 since）
        let freshEmptyContext = try makeInMemoryModelContext()
        _ = try await service.syncAll(modelContext: freshEmptyContext, settings: baseSettings)
        let thirdGetRides = MockHTTPStubStore.shared.recordedRequests()
            .last { $0.request.httpMethod == "GET" && $0.request.url?.path == "/api/rides" }
        #expect(thirdGetRides?.request.url?.query == nil)

        MockHTTPStubStore.shared.clear()
    }

    @Test("多条待上传记录中单条失败不中断后续记录继续上传")
    @MainActor
    func syncAllContinuesUploadingRemainingRidesWhenOneUploadFails() async throws {
        let suiteName = "VeloProTests.UploadResilience.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let trackStore = InMemorySyncTrackStore()
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: isolatedDefaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let service = RideSyncService(
            session: URLSession(configuration: config),
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            userDefaults: isolatedDefaults
        )

        let context = try makeInMemoryModelContext()
        let t1 = Date(timeIntervalSince1970: 1_700_200_000)
        let t2 = t1.addingTimeInterval(3600)

        let failingRideID = UUID()
        let succeedingRideID = UUID()

        let failingRide = RideRecord(
            id: failingRideID,
            title: "弱网失败骑行",
            startDate: t1,
            endDate: t1.addingTimeInterval(600),
            totalDistance: 3_000,
            movingTime: 600,
            elapsedTime: 600,
            totalElevationGain: 20,
            averageMovingSpeed: 5.0,
            maxSpeed: 8.0,
            trackFileRelativePath: trackStore.relativePath(for: failingRideID),
            trackPointCount: 2,
            syncStatus: .pendingUpload,
            updatedAt: t1
        )
        let succeedingRide = RideRecord(
            id: succeedingRideID,
            title: "后续成功骑行",
            startDate: t2,
            endDate: t2.addingTimeInterval(900),
            totalDistance: 5_000,
            movingTime: 900,
            elapsedTime: 900,
            totalElevationGain: 40,
            averageMovingSpeed: 5.5,
            maxSpeed: 9.0,
            trackFileRelativePath: trackStore.relativePath(for: succeedingRideID),
            trackPointCount: 2,
            syncStatus: .pendingUpload,
            updatedAt: t2
        )

        _ = try await trackStore.saveTrackPoints(makeSampleTrackPoints(start: t1), for: failingRideID)
        _ = try await trackStore.saveTrackPoints(makeSampleTrackPoints(start: t2), for: succeedingRideID)
        context.insert(failingRide)
        context.insert(succeedingRide)
        try context.save()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        MockHTTPStubStore.shared.reset { request, body in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""

            if method == "POST", path == "/api/rides" {
                let bodyText = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if bodyText.contains(failingRideID.uuidString) {
                    return (Self.makeHTTPResponse(url: request.url!, statusCode: 500), Data(#"{"detail":"server error"}"#.utf8))
                }
                let receipt = RideSyncReceipt(serverId: succeedingRideID.uuidString, syncedAt: t2)
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), try encoder.encode(receipt))
            }
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "GET", path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data("[]".utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let summary = try await service.syncAll(modelContext: context, settings: baseSettings)

        #expect(summary.uploadedCount == 1)
        #expect(summary.failedCount == 1)
        #expect(failingRide.syncStatus == .failed)
        #expect(succeedingRide.syncStatus == .synced)

        MockHTTPStubStore.shared.clear()
    }

    @Test("所有云端同步请求自动附加 X-User-Id 请求头，且 clearRemoteUserData 调用 DELETE /api/user/data 并重置本地状态")
    @MainActor
    func attachesUserIDHeaderAndClearsRemoteUserData() async throws {
        let trackStore = InMemorySyncTrackStore()
        let identityStore = StubUserIdentityStore(userID: "u_cyclist2026a", isNewlyProvisionedOnUpgrade: false)
        let service = makeMockedService(trackStore: trackStore, identityStore: identityStore)
        let context = try makeInMemoryModelContext()

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_760_100_000)
        let syncedRide = RideRecord(
            id: rideID,
            title: "环太湖骑行",
            startDate: start,
            endDate: start.addingTimeInterval(3600),
            totalDistance: 25_000,
            movingTime: 3500,
            elapsedTime: 3600,
            totalElevationGain: 180,
            averageMovingSpeed: 7.1,
            maxSpeed: 11.2,
            trackFileRelativePath: trackStore.relativePath(for: rideID),
            trackPointCount: 2,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: start,
            syncedAt: start
        )
        context.insert(syncedRide)
        try context.save()

        MockHTTPStubStore.shared.reset { request, _ in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "GET", path == "/api/health" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
            }
            if method == "DELETE", path == "/api/user/data" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"cleared","userId":"u_cyclist2026a"}"#.utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let health = await service.checkHealth(settings: baseSettings)
        #expect(health == .healthy)

        try await service.clearRemoteUserData(
            modelContext: context,
            settings: baseSettings,
            resetLocalSyncStatus: true
        )

        let recorded = MockHTTPStubStore.shared.recordedRequests()
        #expect(recorded.count == 2)
        for entry in recorded {
            #expect(entry.request.value(forHTTPHeaderField: "X-User-Id") == "u_cyclist2026a")
            #expect(entry.request.value(forHTTPHeaderField: "X-API-Key") == baseSettings.serverAPIKey)
        }
        #expect(recorded[1].request.httpMethod == "DELETE")
        #expect(recorded[1].request.url?.path == "/api/user/data")

        // 本地记录完整保留，但状态重置为 .pendingUpload
        #expect(syncedRide.syncStatus == .pendingUpload)
        #expect(syncedRide.syncedAt == nil)
        #expect(syncedRide.serverId == nil)

        MockHTTPStubStore.shared.clear()
    }

    @Test("老用户升级首次建 ID 时自动将本地 .synced 记录标记为 .pendingUpload 并上传至独立云端目录")
    @MainActor
    func migratesLegacySyncedRidesOnUpgradeProvisioning() async throws {
        let trackStore = InMemorySyncTrackStore()
        let identityStore = StubUserIdentityStore(userID: "u_upgradeuser01", isNewlyProvisionedOnUpgrade: true)
        let service = makeMockedService(trackStore: trackStore, identityStore: identityStore)
        let context = try makeInMemoryModelContext()

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_760_200_000)
        let legacySyncedRide = RideRecord(
            id: rideID,
            title: "旧版已同步骑行",
            startDate: start,
            endDate: start.addingTimeInterval(1800),
            totalDistance: 12_000,
            movingTime: 1800,
            elapsedTime: 1800,
            totalElevationGain: 90,
            averageMovingSpeed: 6.6,
            maxSpeed: 10.5,
            trackFileRelativePath: trackStore.relativePath(for: rideID),
            trackPointCount: 2,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: start,
            syncedAt: start
        )
        _ = try await trackStore.saveTrackPoints(makeSampleTrackPoints(start: start), for: rideID)
        context.insert(legacySyncedRide)
        try context.save()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        MockHTTPStubStore.shared.reset { request, _ in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "POST", path == "/api/rides" {
                let receipt = RideSyncReceipt(serverId: rideID.uuidString, syncedAt: Date())
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), try encoder.encode(receipt))
            }
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "GET", path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data("[]".utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let summary = try await service.syncAll(modelContext: context, settings: baseSettings)

        #expect(summary.uploadedCount == 1)
        #expect(summary.failedCount == 0)
        #expect(legacySyncedRide.syncStatus == .synced)
        #expect(identityStore.isNewlyProvisionedOnUpgrade == false)

        let postRequests = MockHTTPStubStore.shared.recordedRequests().filter {
            $0.request.httpMethod == "POST" && $0.request.url?.path == "/api/rides"
        }
        #expect(postRequests.count == 1)
        #expect(postRequests[0].request.value(forHTTPHeaderField: "X-User-Id") == "u_upgradeuser01")

        MockHTTPStubStore.shared.clear()
    }

    @Test("云端 updatedAt 晚于本地时，syncAll 完整更新心率区间、功率、速度、卡路里并清除旧本地 AI 报告缓存")
    @MainActor
    func syncAllUpdatesMetricsAndInvalidatesLocalAnalysisCacheWhenRemoteIsNewer() async throws {
        let trackStore = InMemorySyncTrackStore()
        let identityStore = StubUserIdentityStore(userID: "u_washedsync01")
        let tempCacheDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "VeloProSyncCacheTest-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: tempCacheDir) }
        let analysisCacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempCacheDir)

        let service = makeMockedService(
            trackStore: trackStore,
            identityStore: identityStore,
            analysisCacheStore: analysisCacheStore
        )
        let context = try makeInMemoryModelContext()

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_763_900_000)
        let localUpdatedAt = start.addingTimeInterval(3600)
        let remoteUpdatedAt = start.addingTimeInterval(7200)

        let localRide = RideRecord(
            id: rideID,
            title: "旧版骑行",
            startDate: start,
            endDate: start.addingTimeInterval(3600),
            totalDistance: 23_930,
            movingTime: 3600,
            elapsedTime: 3600,
            totalElevationGain: 120,
            averageMovingSpeed: 6.5,
            maxSpeed: 10.0,
            averageHeartRate: 121,
            maxHeartRate: 151,
            averagePower: 47.5,
            maxPower: 337.7,
            normalizedPowerWatts: 69.8,
            activeCalories: 260,
            heartRateZoneSeconds: ["Z1": 3600, "Z2": 0, "Z3": 0, "Z4": 0, "Z5": 0],
            trackFileRelativePath: trackStore.relativePath(for: rideID),
            trackPointCount: 2,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: localUpdatedAt,
            syncedAt: localUpdatedAt
        )
        context.insert(localRide)
        try context.save()

        // 预埋一条基于旧数据生成的本地 AI 报告缓存
        let staleReport = RideAnalysisReport(
            rideID: rideID,
            userID: "u_washedsync01",
            schemaVersion: RideAnalysisReport.currentSchemaVersion,
            tag: "旧报告",
            tagTone: .neutral,
            summary: "旧版偏低功率总结",
            highlights: ["旧洞察1", "旧洞察2", "旧洞察3"],
            advice: "旧建议",
            visual: RideAnalysisVisual(intensityBreakdown: nil, paceComparison: nil, quickStats: []),
            rideUpdatedAt: localUpdatedAt,
            generatedAt: localUpdatedAt,
            model: "glm-4.7-flash"
        )
        try await analysisCacheStore.save(staleReport, for: "u_washedsync01")
        #expect(await analysisCacheStore.load(for: rideID, userID: "u_washedsync01") != nil)

        let isoFormatter = ISO8601DateFormatter()
        let remoteJSON: [[String: Any]] = [
            [
                "id": rideID.uuidString,
                "serverId": rideID.uuidString,
                "title": "洗白重算骑行",
                "startDate": isoFormatter.string(from: start),
                "endDate": isoFormatter.string(from: start.addingTimeInterval(3600)),
                "totalDistance": 23_930.0,
                "movingTime": 3600.0,
                "elapsedTime": 3600.0,
                "totalElevationGain": 120.0,
                "totalElevationLoss": 115.0,
                "averageMovingSpeed": 6.65,
                "maxSpeed": 11.2,
                "averageHeartRate": 122,
                "maxHeartRate": 152,
                "averagePower": 88.4,
                "maxPower": 462.0,
                "normalizedPowerWatts": 112.5,
                "activeCalories": 380.0,
                "heartRateZoneSeconds": ["Z1": 2800.0, "Z2": 620.0, "Z3": 180.0, "Z4": 0.0, "Z5": 0.0],
                "trackPointCount": 2,
                "updatedAt": isoFormatter.string(from: remoteUpdatedAt),
                "syncedAt": isoFormatter.string(from: remoteUpdatedAt),
            ]
        ]
        let remoteData = try JSONSerialization.data(withJSONObject: remoteJSON)

        MockHTTPStubStore.shared.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), remoteData)
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        _ = try await service.syncAll(modelContext: context, settings: baseSettings)

        #expect(localRide.title == "洗白重算骑行")
        #expect(localRide.averagePower == 88.4)
        #expect(localRide.maxPower == 462.0)
        #expect(localRide.normalizedPowerWatts == 112.5)
        #expect(localRide.activeCalories == 380.0)
        #expect(localRide.averageMovingSpeed == 6.65)
        #expect(localRide.maxSpeed == 11.2)
        #expect(localRide.averageHeartRate == 122)
        #expect(localRide.maxHeartRate == 152)
        #expect(localRide.heartRateZoneSeconds["Z2"] == 620.0)
        #expect(localRide.heartRateZoneSeconds["Z3"] == 180.0)
        #expect(abs(localRide.updatedAt.timeIntervalSince(remoteUpdatedAt)) < 1.0)
        #expect(await analysisCacheStore.load(for: rideID, userID: "u_washedsync01") == nil)

        MockHTTPStubStore.shared.clear()
    }

    @Test("远端裁剪或修改后增量同步完整合并时间/距离/海拔/点数/指标，保留本地健康字段并失效旧本地轨迹以触发懒拉取")
    @MainActor
    func syncAllMergesAllCroppedFieldsPreservesLocalFieldsAndInvalidatesStaleTrackFile() async throws {
        let trackStore = InMemorySyncTrackStore()
        let identityStore = StubUserIdentityStore(userID: "u_cropsync001")
        let service = makeMockedService(trackStore: trackStore, identityStore: identityStore)
        let context = try makeInMemoryModelContext()

        let rideID = UUID()
        let hkUUID = UUID()
        let originalStart = Date(timeIntervalSince1970: 1_764_000_000)
        let originalEnd = originalStart.addingTimeInterval(3600)
        let localUpdatedAt = originalEnd
        let croppedStart = originalStart.addingTimeInterval(600)
        let croppedEnd = originalStart.addingTimeInterval(2400)
        let remoteUpdatedAt = originalEnd.addingTimeInterval(900)
        let remoteSyncedAt = remoteUpdatedAt.addingTimeInterval(15)

        let oldPoints = makeSampleTrackPoints(start: originalStart)
        let oldTrackPath = try await trackStore.saveTrackPoints(oldPoints, for: rideID)
        #expect(await trackStore.containsTrack(for: rideID) == true)

        let localRide = RideRecord(
            id: rideID,
            title: "裁剪前整段骑行",
            startDate: originalStart,
            endDate: originalEnd,
            totalDistance: 28_000,
            movingTime: 3_400,
            elapsedTime: 3_600,
            totalElevationGain: 210,
            totalElevationLoss: 195,
            averageMovingSpeed: 8.23,
            maxSpeed: 13.8,
            averageHeartRate: 150,
            maxHeartRate: 178,
            averagePower: 190,
            maxPower: 380,
            normalizedPowerWatts: 204,
            activeCalories: 640,
            heartRateZoneSeconds: ["Z1": 200, "Z2": 1800, "Z3": 1100, "Z4": 300, "Z5": 0],
            trackFileRelativePath: oldTrackPath,
            trackPointCount: 120,
            healthKitWorkoutUUID: hkUUID,
            importAlgorithmVersion: 3,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: localUpdatedAt,
            syncedAt: localUpdatedAt,
            locationName: "旧地名"
        )
        context.insert(localRide)
        try context.save()

        let isoFormatter = ISO8601DateFormatter()
        let croppedRemoteJSON: [[String: Any]] = [
            [
                "id": rideID.uuidString,
                "serverId": rideID.uuidString,
                "title": "裁剪后核心路段",
                "locationName": "滨江绿道",
                "startDate": isoFormatter.string(from: croppedStart),
                "endDate": isoFormatter.string(from: croppedEnd),
                "totalDistance": 14_250.0,
                "movingTime": 1_720.0,
                "elapsedTime": 1_800.0,
                "totalElevationGain": 92.5,
                "totalElevationLoss": 84.0,
                "averageMovingSpeed": 8.28,
                "maxSpeed": 12.6,
                "averageHeartRate": 154,
                "maxHeartRate": 173,
                "averagePower": 202.5,
                "maxPower": 355.0,
                "normalizedPowerWatts": 211.0,
                "activeCalories": 345.0,
                "heartRateZoneSeconds": ["Z1": 80.0, "Z2": 720.0, "Z3": 740.0, "Z4": 180.0, "Z5": 0.0],
                "trackPointCount": 42,
                "healthKitWorkoutUUID": NSNull(),
                "updatedAt": isoFormatter.string(from: remoteUpdatedAt),
                "syncedAt": isoFormatter.string(from: remoteSyncedAt),
            ]
        ]
        let remoteListData = try JSONSerialization.data(withJSONObject: croppedRemoteJSON)

        let freshTracksJSON = """
        [
            {
                "timestamp": "\(isoFormatter.string(from: croppedStart))",
                "latitude": 31.2350,
                "longitude": 121.4800,
                "altitude": 15.0,
                "horizontalAccuracy": 4.0,
                "speed": 8.2,
                "heartRate": 153,
                "estimatedPower": 200.0,
                "grade": 0.4,
                "distanceFromStart": 0.0
            },
            {
                "timestamp": "\(isoFormatter.string(from: croppedStart.addingTimeInterval(5)))",
                "latitude": 31.2354,
                "longitude": 121.4802,
                "altitude": 15.6,
                "horizontalAccuracy": 4.0,
                "speed": 8.4,
                "heartRate": 155,
                "estimatedPower": 205.0,
                "grade": 0.5,
                "distanceFromStart": 41.0
            }
        ]
        """

        MockHTTPStubStore.shared.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), remoteListData)
            }
            if path == "/api/rides/\(rideID.uuidString)/tracks" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(freshTracksJSON.utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        _ = try await service.syncAll(modelContext: context, settings: baseSettings)

        // 全部远端汇总字段完整合并
        #expect(localRide.title == "裁剪后核心路段")
        #expect(localRide.locationName == "滨江绿道")
        #expect(abs(localRide.startDate.timeIntervalSince(croppedStart)) < 1.0)
        #expect(abs(localRide.endDate.timeIntervalSince(croppedEnd)) < 1.0)
        #expect(localRide.totalDistance == 14_250.0)
        #expect(localRide.movingTime == 1_720.0)
        #expect(localRide.elapsedTime == 1_800.0)
        #expect(localRide.totalElevationGain == 92.5)
        #expect(localRide.totalElevationLoss == 84.0)
        #expect(localRide.averageMovingSpeed == 8.28)
        #expect(localRide.maxSpeed == 12.6)
        #expect(localRide.averageHeartRate == 154)
        #expect(localRide.maxHeartRate == 173)
        #expect(localRide.averagePower == 202.5)
        #expect(localRide.maxPower == 355.0)
        #expect(localRide.normalizedPowerWatts == 211.0)
        #expect(localRide.activeCalories == 345.0)
        #expect(localRide.heartRateZoneSeconds["Z2"] == 720.0)
        #expect(localRide.heartRateZoneSeconds["Z3"] == 740.0)
        #expect(localRide.trackPointCount == 42)
        #expect(abs(localRide.updatedAt.timeIntervalSince(remoteUpdatedAt)) < 1.0)
        #expect(abs((localRide.syncedAt ?? .distantPast).timeIntervalSince(remoteSyncedAt)) < 1.0)

        // 仅存在于本地的字段受到保护，不被远端误清空
        #expect(localRide.healthKitWorkoutUUID == hkUUID)
        #expect(localRide.importAlgorithmVersion == 3)

        // 旧本地轨迹文件已被彻底失效清理
        #expect(await trackStore.containsTrack(for: rideID) == false)

        // 后续懒加载自动从远端拉取最新裁剪后轨迹并重新落盘
        let fetchedTracks = try await service.fetchTracksIfNeeded(for: localRide, settings: baseSettings)
        #expect(fetchedTracks.count == 2)
        #expect(abs(fetchedTracks[0].latitude - 31.2350) < 1e-6)
        #expect(await trackStore.containsTrack(for: rideID) == true)

        MockHTTPStubStore.shared.clear()
    }

    // MARK: - Batch B 回归测试

    @Test("RideSyncTombstoneStore 按 X-User-Id 严格隔离，且仅向首个账号一次性迁移旧版全局墓碑")
    func tombstoneStoreIsolatesByAccountAndMigratesLegacyKeysOnce() {
        let suiteName = "VeloProTests.TombstoneIsolation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyIgnoredUUID = UUID()
        let legacyPendingDeleteID = UUID()
        defaults.set([legacyIgnoredUUID.uuidString], forKey: "VeloPro.RideSync.IgnoredHealthKitWorkoutUUIDs")
        defaults.set([legacyPendingDeleteID.uuidString], forKey: "VeloPro.RideSync.PendingDeleteRideIDs")

        let identity = StubUserIdentityStore(userID: "u_accountaaaa1")
        let store = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)

        // 账号 A 首次读取自动兼容迁移旧全局键
        #expect(store.isHealthKitWorkoutIgnored(legacyIgnoredUUID))
        #expect(store.pendingDeleteRideIDs.contains(legacyPendingDeleteID))
        // 旧全局键迁移后已被清理
        #expect(defaults.object(forKey: "VeloPro.RideSync.IgnoredHealthKitWorkoutUUIDs") == nil)
        #expect(defaults.object(forKey: "VeloPro.RideSync.PendingDeleteRideIDs") == nil)

        // 账号 A 新增本地忽略 UUID，同时进入待推送队列
        let accountAIgnored = UUID()
        store.addIgnoredHealthKitWorkoutUUID(accountAIgnored)
        #expect(store.pendingIgnoredHealthKitWorkoutUUIDs.contains(accountAIgnored.uuidString.uppercased()))

        // 切换至账号 B：完全看不到账号 A 的忽略名单与待删队列
        #expect(identity.importUserID("u_accountbbbb2"))
        #expect(store.ignoredHealthKitWorkoutUUIDs.isEmpty)
        #expect(store.pendingDeleteRideIDs.isEmpty)
        #expect(store.pendingIgnoredHealthKitWorkoutUUIDs.isEmpty)

        // 账号 B 独立写入自己的墓碑
        let accountBDelete = UUID()
        store.addPendingDeleteRideID(accountBDelete)
        #expect(store.pendingDeleteRideIDs == Set([accountBDelete]))

        // 切回账号 A：账号 A 原有数据完整保留，且不包含账号 B 的数据
        #expect(identity.importUserID("u_accountaaaa1"))
        #expect(store.isHealthKitWorkoutIgnored(legacyIgnoredUUID))
        #expect(store.isHealthKitWorkoutIgnored(accountAIgnored))
        #expect(store.pendingDeleteRideIDs == Set([legacyPendingDeleteID]))
        #expect(!store.pendingDeleteRideIDs.contains(accountBDelete))
    }

    @Test("syncAll 优先采信服务端 X-Server-Cursor 推进按账号隔离游标，且远端 nil 可清空本地旧踏频")
    @MainActor
    func syncAllAdvancesAccountScopedCursorFromServerCursorHeaderAndClearsStaleCadenceOnRemoteNil() async throws {
        let suiteName = "VeloProTests.ServerCursorAndCadence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let identity = StubUserIdentityStore(userID: "u_cursoruser01")
        let trackStore = InMemorySyncTrackStore()
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let service = RideSyncService(
            session: URLSession(configuration: config),
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            identityStore: identity,
            userDefaults: defaults
        )

        let context = try makeInMemoryModelContext()
        let rideID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_500_000)
        let localRide = RideRecord(
            id: rideID,
            title: "旧含踏频骑行",
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(1800),
            totalDistance: 12_000,
            movingTime: 1800,
            elapsedTime: 1800,
            totalElevationGain: 60,
            averageMovingSpeed: 6.67,
            maxSpeed: 10.0,
            trackFileRelativePath: trackStore.relativePath(for: rideID),
            trackPointCount: 2,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: baseDate.addingTimeInterval(1800),
            syncedAt: baseDate.addingTimeInterval(1800),
            averageCadence: 86,
            maxCadence: 108
        )
        context.insert(localRide)
        try context.save()

        let remoteUpdatedAt = baseDate.addingTimeInterval(3600)
        let remoteSyncedAt = baseDate.addingTimeInterval(7200)
        let serverCursorDate = baseDate.addingTimeInterval(9000)
        let serverCursorString = serverCursorDate.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: false))

        let remoteSummary = RemoteRideSummary(
            id: rideID,
            serverId: rideID.uuidString,
            title: "裁剪后无踏频骑行",
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(1200),
            totalDistance: 8_000,
            movingTime: 1200,
            elapsedTime: 1200,
            totalElevationGain: 40,
            totalElevationLoss: 35,
            averageMovingSpeed: 6.67,
            maxSpeed: 9.5,
            averageHeartRate: 144,
            maxHeartRate: 162,
            averagePower: 170,
            maxPower: 260,
            normalizedPowerWatts: 175,
            activeCalories: 240,
            heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
            trackPointCount: 2,
            healthKitWorkoutUUID: nil,
            updatedAt: remoteUpdatedAt,
            syncedAt: remoteSyncedAt,
            averageCadence: nil,
            maxCadence: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let listData = try encoder.encode([remoteSummary])

        MockHTTPStubStore.shared.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if path == "/api/user/profile" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
            }
            if path == "/api/rides" {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "X-Server-Cursor": serverCursorString,
                    ]
                )!
                return (response, listData)
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        _ = try await service.syncAll(modelContext: context, settings: baseSettings)

        // 1. 远端 nil 允许覆盖清空本地旧踏频
        #expect(localRide.title == "裁剪后无踏频骑行")
        #expect(localRide.averageCadence == nil)
        #expect(localRide.maxCadence == nil)

        // 2. 增量游标优先采信服务端 X-Server-Cursor
        #expect(service.lastIncrementalSyncAt != nil)
        #expect(abs((service.lastIncrementalSyncAt ?? .distantPast).timeIntervalSince(serverCursorDate)) < 0.5)

        // 3. 切换至新账号 B 后，增量游标完全隔离（为 nil），绝不沿用账号 A 的游标
        #expect(identity.importUserID("u_cursoruser02"))
        #expect(service.lastIncrementalSyncAt == nil)

        MockHTTPStubStore.shared.clear()
    }

    @Test("RideSyncService 上传与拉回轨迹保留毫秒精度，消除同秒双点时间戳塌缩")
    @MainActor
    func uploadRidePreservesMillisecondPrecisionInTrackPoints() async throws {
        let trackStore = InMemorySyncTrackStore()
        let service = makeMockedService(trackStore: trackStore)
        let rideID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_600_000.000)
        let t1 = Date(timeIntervalSince1970: 1_700_600_000.250)
        let t2 = Date(timeIntervalSince1970: 1_700_600_000.750)

        let points = [
            TrackPoint(timestamp: t0, latitude: 31.2304, longitude: 121.4737, altitude: 10, horizontalAccuracy: 4, speed: 8.0, distanceFromStart: 0),
            TrackPoint(timestamp: t1, latitude: 31.23042, longitude: 121.4737, altitude: 10.1, horizontalAccuracy: 4, speed: 8.1, distanceFromStart: 2),
            TrackPoint(timestamp: t2, latitude: 31.23046, longitude: 121.4737, altitude: 10.2, horizontalAccuracy: 4, speed: 8.2, distanceFromStart: 6),
        ]

        let ride = RideRecord(
            id: rideID,
            title: "高频毫秒轨迹",
            startDate: t0,
            endDate: t2,
            totalDistance: 6,
            movingTime: 0.75,
            elapsedTime: 0.75,
            totalElevationGain: 0.2,
            averageMovingSpeed: 8.0,
            maxSpeed: 8.2,
            trackFileRelativePath: trackStore.relativePath(for: rideID),
            trackPointCount: 3,
            syncStatus: .pendingUpload,
            updatedAt: t2
        )

        let capturedTracksMutex = Mutex<Data?>(nil)
        MockHTTPStubStore.shared.reset { request, body in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "POST", path == "/api/rides" {
                if let body,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let trackPoints = json["trackPoints"],
                   let trackData = try? JSONSerialization.data(withJSONObject: trackPoints) {
                    capturedTracksMutex.withLock { $0 = trackData }
                }
                let receipt = #"{"serverId":"\#(rideID.uuidString)","syncedAt":"2023-11-21T20:53:21Z"}"#
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(receipt.utf8))
            }
            if method == "GET", path == "/api/rides/\(rideID.uuidString)/tracks" {
                let stored = capturedTracksMutex.withLock { $0 } ?? Data("[]".utf8)
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), stored)
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let payload = ride.makeUploadPayload(trackPoints: points)
        _ = try await service.uploadRide(payload, settings: baseSettings)

        // 校验上传 JSON 保留 .250Z 与 .750Z 毫秒精度
        let uploadedTrackData = try #require(capturedTracksMutex.withLock { $0 })
        let uploadedTrackJSON = String(decoding: uploadedTrackData, as: UTF8.self)
        #expect(uploadedTrackJSON.contains(".250Z") || uploadedTrackJSON.contains(".25Z"))
        #expect(uploadedTrackJSON.contains(".750Z") || uploadedTrackJSON.contains(".75Z"))

        // 拉回后三个点时间戳仍互不相同，无 dt == 0 冲突
        let roundtripped = try await service.fetchTracksIfNeeded(for: ride, settings: baseSettings)
        #expect(roundtripped.count == 3)
        #expect(abs(roundtripped[1].timestamp.timeIntervalSince(roundtripped[0].timestamp) - 0.25) < 0.005)
        #expect(abs(roundtripped[2].timestamp.timeIntervalSince(roundtripped[1].timestamp) - 0.50) < 0.005)
        #expect(Set(roundtripped.map(\.id)).count == 3)

        MockHTTPStubStore.shared.clear()
    }

    @Test("syncAll 补推离线本地 HealthKit 忽略名单并重试未同步的用户档案（含体重车重）")
    @MainActor
    func syncAllPushesOfflineIgnoredHealthKitUUIDsAndRetriesUnsyncedUserProfile() async throws {
        let suiteName = "VeloProTests.OfflinePush.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let identity = StubUserIdentityStore(userID: "u_offlinepush1")
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)
        let offlineIgnored = UUID()
        tombstoneStore.addIgnoredHealthKitWorkoutUUID(offlineIgnored)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let service = RideSyncService(
            session: URLSession(configuration: config),
            trackStore: InMemorySyncTrackStore(),
            tombstoneStore: tombstoneStore,
            identityStore: identity,
            userDefaults: defaults
        )

        var customSettings = baseSettings
        customSettings.riderWeightKg = 72.5
        customSettings.bikeWeightKg = 8.5
        #expect(service.needsUserProfileSync(settings: customSettings))

        let pushedIgnoredMutex = Mutex<[String]>([])
        let pushedProfileBodyMutex = Mutex<Data?>(nil)

        MockHTTPStubStore.shared.reset { request, body in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "POST", path == "/api/ignored-healthkit" {
                if let body,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let uuids = json["uuids"] as? [String] {
                    pushedIgnoredMutex.withLock { $0 = uuids }
                }
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":["\#(offlineIgnored.uuidString.uppercased())"]}"#.utf8))
            }
            if method == "PUT", path == "/api/user/profile" {
                pushedProfileBodyMutex.withLock { $0 = body }
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
            }
            if method == "GET", path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data("[]".utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let context = try makeInMemoryModelContext()
        _ = try await service.syncAll(modelContext: context, settings: customSettings)

        #expect(pushedIgnoredMutex.withLock { $0 } == [offlineIgnored.uuidString.uppercased()])
        #expect(tombstoneStore.pendingIgnoredHealthKitWorkoutUUIDs.isEmpty)
        #expect(!service.needsUserProfileSync(settings: customSettings))

        let profileData = try #require(pushedProfileBodyMutex.withLock { $0 })
        let profileJSON = try #require(try JSONSerialization.jsonObject(with: profileData) as? [String: Any])
        #expect((profileJSON["riderWeightKg"] as? Double) == 72.5)
        #expect((profileJSON["bikeWeightKg"] as? Double) == 8.5)

        MockHTTPStubStore.shared.clear()
    }

    @Test("重装空库首启严格先完成云端全量拉取再导入 HealthKit，且回前台带 30 秒冷却自动重传待同步任务")
    @MainActor
    func startupCoordinatorRestoresCloudBeforeHealthKitImportAndAutoRetriesWithCooldown() async throws {
        final class OrderRecordingSyncService: RideSyncServiceProtocol, @unchecked Sendable {
            var events: [String] = []
            var forceFullFlags: [Bool] = []
            var profileNeedsSync = false

            func checkHealth(settings: RideSettings) async -> RideSyncHealthStatus { .healthy }
            func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt {
                RideSyncReceipt(serverId: payload.id.uuidString, syncedAt: Date())
            }
            @MainActor func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool { true }
            @MainActor func syncAll(modelContext: ModelContext, settings: RideSettings) async throws -> RideSyncSummary {
                try await syncAll(modelContext: modelContext, settings: settings, forceFullSync: false)
            }
            @MainActor func syncAll(modelContext: ModelContext, settings: RideSettings, forceFullSync: Bool) async throws -> RideSyncSummary {
                events.append("syncAll(full:\(forceFullSync))")
                forceFullFlags.append(forceFullSync)
                return RideSyncSummary(uploadedCount: 0, downloadedCount: 0, failedCount: 0)
            }
            @MainActor func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint] { [] }
            func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool { true }
            func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool { true }
            func needsUserProfileSync(settings: RideSettings) -> Bool { profileNeedsSync }
        }

        let context = try makeInMemoryModelContext()
        let spySync = OrderRecordingSyncService()

        // 1. 空库启动：必须先 syncAll(forceFullSync: true)，再执行 HealthKit 导入
        let didRestore = await RideStartupSyncCoordinator.runStartupCloudRestoreThenHealthKitImport(
            modelContext: context,
            settings: baseSettings,
            syncService: spySync
        ) {
            spySync.events.append("healthKitImport")
        }
        #expect(didRestore == true)
        #expect(spySync.events == ["syncAll(full:true)", "healthKitImport"])

        // 2. 回前台自动重传：有离线待删墓碑时触发一次，30s 冷却内不重复触发，超过 30s 后再次允许触发
        let suiteName = "VeloProTests.AutoRetry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let identity = StubUserIdentityStore(userID: "u_retryuser001")
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)
        tombstoneStore.addPendingDeleteRideID(UUID())

        var lastAttempt: Date?
        let t0 = Date(timeIntervalSince1970: 1_700_700_000)
        let firstAttempt = await RideStartupSyncCoordinator.triggerPendingAutoRetrySyncIfNeeded(
            modelContext: context,
            settings: baseSettings,
            isIdle: true,
            lastAttemptDate: lastAttempt,
            now: t0,
            syncService: spySync,
            tombstoneStore: tombstoneStore
        )
        #expect(firstAttempt == t0)
        lastAttempt = firstAttempt

        let withinCooldownAttempt = await RideStartupSyncCoordinator.triggerPendingAutoRetrySyncIfNeeded(
            modelContext: context,
            settings: baseSettings,
            isIdle: true,
            lastAttemptDate: lastAttempt,
            now: t0.addingTimeInterval(10),
            syncService: spySync,
            tombstoneStore: tombstoneStore
        )
        #expect(withinCooldownAttempt == nil)

        let afterCooldownAttempt = await RideStartupSyncCoordinator.triggerPendingAutoRetrySyncIfNeeded(
            modelContext: context,
            settings: baseSettings,
            isIdle: true,
            lastAttemptDate: lastAttempt,
            now: t0.addingTimeInterval(35),
            syncService: spySync,
            tombstoneStore: tombstoneStore
        )
        #expect(afterCooldownAttempt == t0.addingTimeInterval(35))
        #expect(spySync.events.filter { $0 == "syncAll(full:false)" }.count == 2)
    }

    @Test("切换同步 ID 彻底清空旧账号本地记录、轨迹文件与 AI 缓存，并全量拉取新账号数据与档案")
    @MainActor
    func accountSwitchCoordinatorWipesOldLocalDataTracksAICacheAndPullsNewAccount() async throws {
        let suiteName = "VeloProTests.AccountSwitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProSwitchTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let oldUserID = "u_oldaccount01"
        let newUserID = "u_newaccount02"
        let identity = StubUserIdentityStore(userID: oldUserID)
        let trackStore = InMemorySyncTrackStore()
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults, identityStore: identity)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let syncService = RideSyncService(
            session: URLSession(configuration: config),
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            identityStore: identity,
            analysisCacheStore: cacheStore,
            userDefaults: defaults
        )
        let analysisService = RideAnalysisService(
            session: URLSession(configuration: config),
            cacheStore: cacheStore,
            trackStore: trackStore,
            syncService: syncService,
            identityStore: identity
        )

        let context = try makeInMemoryModelContext()
        let oldRideID = UUID()
        let newRideID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_800_000)

        let oldTrackPath = try await trackStore.saveTrackPoints(makeSampleTrackPoints(start: t0), for: oldRideID)
        let oldRide = RideRecord(
            id: oldRideID,
            title: "旧账号骑行",
            startDate: t0,
            endDate: t0.addingTimeInterval(1800),
            totalDistance: 10_000,
            movingTime: 1800,
            elapsedTime: 1800,
            totalElevationGain: 50,
            averageMovingSpeed: 5.5,
            maxSpeed: 9.0,
            trackFileRelativePath: oldTrackPath,
            trackPointCount: 2,
            syncStatus: .synced,
            updatedAt: t0
        )
        context.insert(oldRide)
        try context.save()

        // 预置旧账号 AI 分析缓存
        let oldReport = RideAnalysisReport(
            rideID: oldRideID,
            userID: oldUserID,
            schemaVersion: RideAnalysisReport.currentSchemaVersion,
            tag: "旧账号报告",
            summary: "旧账号分析摘要。",
            highlights: ["要点一", "要点二", "要点三"],
            advice: "旧账号建议。",
            visual: RideAnalysisVisual(),
            rideUpdatedAt: t0,
            generatedAt: t0,
            model: "glm-4.7-flash"
        )
        try await cacheStore.save(oldReport, for: oldUserID)
        #expect(await cacheStore.load(for: oldRideID, userID: oldUserID) != nil)

        let newAccountSummary = RemoteRideSummary(
            id: newRideID,
            serverId: newRideID.uuidString,
            title: "新账号云端骑行",
            startDate: t0,
            endDate: t0.addingTimeInterval(2400),
            totalDistance: 18_000,
            movingTime: 2400,
            elapsedTime: 2400,
            totalElevationGain: 120,
            totalElevationLoss: 110,
            averageMovingSpeed: 7.5,
            maxSpeed: 11.2,
            averageHeartRate: 150,
            maxHeartRate: 174,
            averagePower: 195,
            maxPower: 310,
            normalizedPowerWatts: 202,
            activeCalories: 460,
            heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
            trackPointCount: 10,
            healthKitWorkoutUUID: nil,
            updatedAt: t0.addingTimeInterval(2400),
            syncedAt: t0.addingTimeInterval(2400)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let newAccountListData = try encoder.encode([newAccountSummary])

        MockHTTPStubStore.shared.reset { request, _ in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            let headerUserID = request.value(forHTTPHeaderField: "X-User-Id")
            if method == "GET", path == "/api/user/profile", headerUserID == newUserID {
                let profileJSON = #"{"maxHr":194,"restHr":51,"bikeType":"gravel","riderWeightKg":68.5,"bikeWeightKg":9.5,"hasCustomHr":true}"#
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(profileJSON.utf8))
            }
            if method == "PUT", path == "/api/user/profile" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
            }
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "GET", path == "/api/rides", headerUserID == newUserID {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), newAccountListData)
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let settingsStore = RideSettingsStore(userDefaults: defaults)
        settingsStore.settings = baseSettings

        let result = try await RideAccountSwitchCoordinator.switchAccount(
            to: newUserID,
            modelContext: context,
            settingsStore: settingsStore,
            identityStore: identity,
            syncService: syncService,
            trackStore: trackStore,
            analysisService: analysisService
        )

        #expect(result.previousUserID == oldUserID)
        #expect(result.newUserID == newUserID)
        #expect(result.clearedLocalRideCount == 1)
        #expect(result.didSyncRemotely == true)
        #expect(result.didApplyRemoteProfile == true)
        #expect(identity.currentUserID() == newUserID)

        // 旧账号本地轨迹与 AI 缓存已彻底清除
        #expect(await trackStore.containsTrack(for: oldRideID) == false)
        #expect(await cacheStore.load(for: oldRideID, userID: oldUserID) == nil)

        // 本地 SwiftData 仅剩新账号拉回的记录
        let remainingRides = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(remainingRides.count == 1)
        #expect(remainingRides.first?.id == newRideID)
        #expect(remainingRides.first?.title == "新账号云端骑行")

        // 新账号远端档案已应用
        #expect(settingsStore.settings.maxHeartRate == 194)
        #expect(settingsStore.settings.restingHeartRate == 51)
        #expect(settingsStore.settings.bikeType == .gravel)
        #expect(settingsStore.settings.riderWeightKg == 68.5)
        #expect(settingsStore.settings.bikeWeightKg == 9.5)

        MockHTTPStubStore.shared.clear()
    }

    @Test("上传途中本地 RideRecord 被删除时，回调安全中止写回且不崩溃")
    @MainActor
    func uploadSkipsWritebackWhenRideDeletedInFlight() async throws {
        let context = try makeInMemoryModelContext()
        let trackStore = InMemorySyncTrackStore()
        let service = makeMockedService(trackStore: trackStore)

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_700_050_000)
        let points = makeSampleTrackPoints(start: start)
        let relPath = try await trackStore.saveTrackPoints(points, for: rideID)

        let record = RideRecord(
            id: rideID,
            title: "将被删除的骑行",
            startDate: start,
            endDate: start.addingTimeInterval(600),
            totalDistance: 4_500,
            movingTime: 580,
            elapsedTime: 600,
            totalElevationGain: 40,
            totalElevationLoss: 38,
            averageMovingSpeed: 7.75,
            maxSpeed: 10.5,
            averagePower: 180,
            maxPower: 290,
            activeCalories: 150,
            heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
            trackFileRelativePath: relPath,
            trackPointCount: points.count,
            syncStatus: .pendingUpload,
            updatedAt: start.addingTimeInterval(600)
        )
        context.insert(record)
        try context.save()

        MockHTTPStubStore.shared.reset { request, _ in
            Thread.sleep(forTimeInterval: 0.12)
            let responseJSON = #"{"serverId":"\#(rideID.uuidString)","syncedAt":"2026-11-30T12:00:00Z"}"#
            return (
                Self.makeHTTPResponse(url: request.url!, statusCode: 200),
                Data(responseJSON.utf8)
            )
        }

        let deleteTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(30))
            context.delete(record)
            try? context.save()
        }

        let result = await service.upload(ride: record, trackPoints: points, settings: baseSettings)
        await deleteTask.value
        #expect(result == false)
        #expect(try context.fetch(FetchDescriptor<RideRecord>()).isEmpty)

        MockHTTPStubStore.shared.clear()
    }

    @Test("UserProfile 全字段双向同步按 updatedAt 裁决新旧，合并远端车种/体重/心率锁定态且不覆盖本地踏频 UUID")
    @MainActor
    func syncAllPerformsBidirectionalUserProfileReconciliationByUpdatedAt() async throws {
        let context = try makeInMemoryModelContext()
        let service = makeMockedService()

        let tOld = Date(timeIntervalSince1970: 1_765_100_000)
        let tNew = tOld.addingTimeInterval(120)
        let tNewerLocal = tNew.addingTimeInterval(120)
        let iso = ISO8601DateFormatter()

        // 场景 1：远端 updatedAt 晚于本地（如 /admin 修改了车种、体重与心率锁定态），syncAll 拉取合并到本地且保留本地 BLE UUID
        var localSettings = baseSettings
        localSettings.applyBikeTypeDefaults(.road)
        localSettings.riderWeightKg = 70.0
        localSettings.bikeWeightKg = 9.0
        localSettings.maxHeartRate = 190
        localSettings.restingHeartRate = 60
        localSettings.isMaxHeartRateLockedManually = false
        localSettings.isRestingHeartRateLockedManually = false
        localSettings.profileUpdatedAt = tOld
        localSettings.pairedCadenceSensor = CadenceSensorBinding(
            peripheralUUID: "LOCAL-UUID-KEEP-ME",
            name: "XOSS ARENA",
            lastBatteryLevel: 85,
            lastBatteryUpdatedAt: tOld
        )

        let remoteNewerProfileJSON: [String: Any] = [
            "maxHr": 186,
            "restHr": 52,
            "maxHrLocked": true,
            "restHrLocked": false,
            "bikeType": "mountain",
            "riderWeightKg": 88.0,
            "bikeWeightKg": 13.5,
            "cadenceSensorName": "OTHER-DEVICE-SHOULD-NOT-OVERWRITE-UUID",
            "cadenceSensorBattery": 50,
            "hasCustomHr": true,
            "updatedAt": iso.string(from: tNew),
        ]
        let remoteProfileData = try JSONSerialization.data(withJSONObject: remoteNewerProfileJSON)
        let putCountMutex = Mutex<Int>(0)

        MockHTTPStubStore.shared.reset { request, _ in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "GET", path == "/api/user/profile" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), remoteProfileData)
            }
            if method == "PUT", path == "/api/user/profile" {
                putCountMutex.withLock { $0 += 1 }
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
            }
            if method == "GET", path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data("[]".utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        var mergedFromRemote: RideSettings?
        _ = try await service.syncAll(
            modelContext: context,
            settings: localSettings,
            forceFullSync: false,
            onRemoteProfileMerged: { merged in
                mergedFromRemote = merged
            }
        )

        let merged = try #require(mergedFromRemote)
        #expect(merged.bikeType == .mountain)
        #expect(merged.rollingResistanceCoefficient == BikeType.mountain.defaultRollingResistance)
        #expect(merged.dragAreaCdA == BikeType.mountain.defaultDragArea)
        #expect(merged.riderWeightKg == 88.0)
        #expect(merged.bikeWeightKg == 13.5)
        #expect(merged.maxHeartRate == 186)
        #expect(merged.restingHeartRate == 52)
        #expect(merged.isMaxHeartRateLockedManually == true)
        #expect(merged.isRestingHeartRateLockedManually == false)
        // 绝不反向覆盖手机本地绑定的 BLE 踏频传感器 UUID
        #expect(merged.pairedCadenceSensor?.peripheralUUID == "LOCAL-UUID-KEEP-ME")
        #expect(putCountMutex.withLock { $0 } == 0)

        // 场景 2：本地 updatedAt 晚于远端（如手机离线修改车种/体重/心率锁定态），syncAll 主动推给服务端而非被远端旧值冲掉
        var newerLocal = merged
        newerLocal.applyBikeTypeDefaults(.gravel)
        newerLocal.riderWeightKg = 74.5
        newerLocal.bikeWeightKg = 9.5
        newerLocal.isRestingHeartRateLockedManually = true
        newerLocal.profileUpdatedAt = tNewerLocal

        let capturedPutBody = Mutex<Data?>(nil)
        MockHTTPStubStore.shared.reset { request, body in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "GET", path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if method == "GET", path == "/api/user/profile" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), remoteProfileData)
            }
            if method == "PUT", path == "/api/user/profile" {
                capturedPutBody.withLock { $0 = body }
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
            }
            if method == "GET", path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data("[]".utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        var unexpectedMerge = false
        _ = try await service.syncAll(
            modelContext: context,
            settings: newerLocal,
            forceFullSync: false,
            onRemoteProfileMerged: { _ in unexpectedMerge = true }
        )
        #expect(unexpectedMerge == false)

        let bodyData = try #require(capturedPutBody.withLock { $0 })
        let putJSON = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect((putJSON["bikeType"] as? String) == "gravel")
        #expect((putJSON["riderWeightKg"] as? Double) == 74.5)
        #expect((putJSON["bikeWeightKg"] as? Double) == 9.5)
        #expect((putJSON["maxHrLocked"] as? Bool) == true)
        #expect((putJSON["restHrLocked"] as? Bool) == true)
        #expect((putJSON["cadenceSensorName"] as? String) == "XOSS ARENA")
        #expect((putJSON["cadenceSensorBattery"] as? Int) == 85)
        #expect((putJSON["updatedAt"] as? String) != nil)

        MockHTTPStubStore.shared.clear()
    }

    @Test("逆地理编码补全 locationName 后推进时间戳、保留本地 AI 缓存并通过 PATCH 轻量同步上云")
    @MainActor
    func resolvedLocationNamePersistsRebindsAICacheAndSyncsRemotely() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProLocationSyncTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let identity = StubUserIdentityStore(userID: "u_locsync00001")
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let trackStore = InMemorySyncTrackStore()
        let service = makeMockedService(
            trackStore: trackStore,
            identityStore: identity,
            analysisCacheStore: cacheStore
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let analysisService = RideAnalysisService(
            session: URLSession(configuration: config),
            cacheStore: cacheStore,
            trackStore: trackStore,
            syncService: service,
            identityStore: identity
        )

        let context = try makeInMemoryModelContext()
        let rideID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let tLoc = t0.addingTimeInterval(300)

        let record = RideRecord(
            id: rideID,
            title: "清晨骑行",
            startDate: t0,
            endDate: t0.addingTimeInterval(1800),
            totalDistance: 12_500,
            movingTime: 1_700,
            elapsedTime: 1_800,
            totalElevationGain: 45,
            averageMovingSpeed: 7.35,
            maxSpeed: 10.8,
            trackFileRelativePath: trackStore.relativePath(for: rideID),
            trackPointCount: 60,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: t0.addingTimeInterval(1800),
            syncedAt: t0.addingTimeInterval(1805),
            locationName: nil
        )
        context.insert(record)
        try context.save()

        // 预置本地 v4 AI 分析缓存
        let cachedReport = RideAnalysisReport(
            rideID: rideID,
            userID: identity.currentUserID(),
            schemaVersion: RideAnalysisReport.currentSchemaVersion,
            tag: "有氧巡航",
            summary: "配速平稳。",
            highlights: ["配速稳", "心率稳", "路况顺"],
            advice: "保持轻松节奏。",
            visual: RideAnalysisVisual(),
            rideUpdatedAt: record.updatedAt,
            generatedAt: record.updatedAt,
            model: "glm-4.7-flash"
        )
        try await cacheStore.save(cachedReport, for: identity.currentUserID())

        let patchBodyMutex = Mutex<Data?>(nil)
        MockHTTPStubStore.shared.reset { request, body in
            if request.httpMethod == "PATCH",
               request.url?.path == "/api/rides/\(rideID.uuidString)" {
                patchBodyMutex.withLock { $0 = body }
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let didPersist = await RideLocationPersistenceCoordinator.persistAndSyncLocationName(
            "滨湖区, 中国",
            for: record,
            modelContext: context,
            settings: baseSettings,
            syncService: service,
            analysisService: analysisService,
            now: tLoc
        )
        #expect(didPersist == true)
        #expect(record.locationName == "滨湖区, 中国")
        #expect(record.updatedAt == tLoc)
        #expect(record.syncStatus == .synced)

        // 验证发出了 PATCH /api/rides/{id} 携带 locationName 与 updatedAt
        let patchData = try #require(patchBodyMutex.withLock { $0 })
        let patchJSON = try #require(try JSONSerialization.jsonObject(with: patchData) as? [String: Any])
        #expect((patchJSON["locationName"] as? String) == "滨湖区, 中国")
        #expect((patchJSON["updatedAt"] as? String) != nil)

        // 验证本地 AI 缓存已被无缝对齐新时间戳而未丢失
        let reboundReport = await analysisService.loadCachedReport(for: record, settings: baseSettings)
        #expect(reboundReport != nil)
        #expect(reboundReport?.matches(rideUpdatedAt: tLoc) == true)

        // 离线场景：PATCH 失败时保持 .pendingUpload 以便下次联网自动回传
        let offlineRideID = UUID()
        let offlineRecord = RideRecord(
            id: offlineRideID,
            title: "离线地名骑行",
            startDate: t0,
            endDate: t0.addingTimeInterval(1200),
            totalDistance: 8_000,
            movingTime: 1_150,
            elapsedTime: 1_200,
            totalElevationGain: 25,
            averageMovingSpeed: 6.95,
            maxSpeed: 9.8,
            trackFileRelativePath: trackStore.relativePath(for: offlineRideID),
            trackPointCount: 40,
            syncStatus: .synced,
            serverId: offlineRideID.uuidString,
            updatedAt: t0.addingTimeInterval(1200),
            locationName: nil
        )
        context.insert(offlineRecord)
        try context.save()

        MockHTTPStubStore.shared.reset { request, _ in
            (Self.makeHTTPResponse(url: request.url!, statusCode: 503), Data())
        }

        _ = await RideLocationPersistenceCoordinator.persistAndSyncLocationName(
            "徐汇区, 中国",
            for: offlineRecord,
            modelContext: context,
            settings: baseSettings,
            syncService: service,
            analysisService: analysisService,
            now: tLoc
        )
        #expect(offlineRecord.locationName == "徐汇区, 中国")
        #expect(offlineRecord.syncStatus == .pendingUpload)

        MockHTTPStubStore.shared.clear()
    }

    @Test("云端仅修改标题或地名时，syncAll 保留本地轨迹文件并无损对齐 AI 报告缓存时间戳")
    @MainActor
    func syncAllMetadataOnlyRemoteUpdatePreservesTrackAndRebindsAICache() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProMetaSyncTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let identity = StubUserIdentityStore(userID: "u_metasync0001")
        let trackStore = InMemorySyncTrackStore()
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let service = makeMockedService(
            trackStore: trackStore,
            identityStore: identity,
            analysisCacheStore: cacheStore
        )
        let context = try makeInMemoryModelContext()

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_765_300_000)
        let end = start.addingTimeInterval(1800)
        let remoteUpdatedAt = end.addingTimeInterval(120)
        let points = makeSampleTrackPoints(start: start)
        let trackPath = try await trackStore.saveTrackPoints(points, for: rideID)

        let localRide = RideRecord(
            id: rideID,
            title: "旧标题",
            startDate: start,
            endDate: end,
            totalDistance: 12_000,
            movingTime: 1_700,
            elapsedTime: 1_800,
            totalElevationGain: 50,
            totalElevationLoss: 45,
            averageMovingSpeed: 7.06,
            maxSpeed: 11.2,
            averageHeartRate: 145,
            maxHeartRate: 168,
            averagePower: 185,
            maxPower: 310,
            normalizedPowerWatts: 192,
            activeCalories: 350,
            heartRateZoneSeconds: ["Z1": 100, "Z2": 1200, "Z3": 400, "Z4": 0, "Z5": 0],
            trackFileRelativePath: trackPath,
            trackPointCount: points.count,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: end,
            syncedAt: end,
            locationName: nil
        )
        context.insert(localRide)
        try context.save()

        let cachedReport = RideAnalysisReport(
            rideID: rideID,
            userID: identity.currentUserID(),
            schemaVersion: RideAnalysisReport.currentSchemaVersion,
            tag: "稳态巡航",
            summary: "输出稳定。",
            highlights: ["配速稳", "心率稳", "路况顺"],
            advice: "保持节奏。",
            visual: RideAnalysisVisual(),
            rideUpdatedAt: end,
            generatedAt: end,
            model: "glm-4.7-flash"
        )
        try await cacheStore.save(cachedReport, for: identity.currentUserID())

        let remoteSummary = RemoteRideSummary(
            id: rideID,
            serverId: rideID.uuidString,
            title: "后台新标题",
            startDate: start,
            endDate: end,
            totalDistance: 12_000,
            movingTime: 1_700,
            elapsedTime: 1_800,
            totalElevationGain: 50,
            totalElevationLoss: 45,
            averageMovingSpeed: 7.06,
            maxSpeed: 11.2,
            averageHeartRate: 145,
            maxHeartRate: 168,
            averagePower: 185,
            maxPower: 310,
            normalizedPowerWatts: 192,
            activeCalories: 350,
            heartRateZoneSeconds: ["Z1": 100, "Z2": 1200, "Z3": 400, "Z4": 0, "Z5": 0],
            trackPointCount: points.count,
            healthKitWorkoutUUID: nil,
            updatedAt: remoteUpdatedAt,
            syncedAt: remoteUpdatedAt,
            locationName: "无锡滨湖"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let listData = try encoder.encode([remoteSummary])

        MockHTTPStubStore.shared.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), listData)
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        _ = try await service.syncAll(modelContext: context, settings: baseSettings)

        #expect(localRide.title == "后台新标题")
        #expect(localRide.locationName == "无锡滨湖")
        #expect(await trackStore.containsTrack(for: rideID) == true)
        let rebound = await cacheStore.load(for: rideID, userID: identity.currentUserID())
        #expect(rebound != nil)
        #expect(rebound?.matches(rideUpdatedAt: remoteUpdatedAt) == true)

        MockHTTPStubStore.shared.clear()
    }

    @Test("fetchTracksIfNeeded 兼容毫秒/微秒小数秒与整秒 ISO-8601，并发按 rideID 合并去重，并在本地空轨文件损坏时从云端恢复")
    @MainActor
    func fetchTracksIfNeededDecodesFractionalSecondsDeduplicatesAndRecoversEmptyLocalTrack() async throws {
        let trackStore = InMemorySyncTrackStore()
        let service = makeMockedService(trackStore: trackStore)
        let rideID = UUID()

        // 模拟本地存在损坏的空轨迹文件，但元数据声明有 3 个轨迹点
        _ = try await trackStore.saveTrackPoints([], for: rideID)
        let trackPath = trackStore.relativePath(for: rideID)

        let tracksJSON = """
        [
            {
                "timestamp": "2026-12-01T10:20:30.250Z",
                "latitude": 31.5501,
                "longitude": 120.2601,
                "altitude": 14.0,
                "horizontalAccuracy": 4.0,
                "speed": 7.8,
                "heartRate": 142,
                "estimatedPower": 190.0,
                "grade": 0.5,
                "distanceFromStart": 0.0
            },
            {
                "timestamp": "2026-12-01T10:20:31.123456+00:00",
                "latitude": 31.5502,
                "longitude": 120.2602,
                "altitude": 14.2,
                "horizontalAccuracy": 4.0,
                "speed": 8.0,
                "heartRate": 144,
                "estimatedPower": 195.0,
                "grade": 0.6,
                "distanceFromStart": 8.0
            },
            {
                "timestamp": "2026-12-01T10:20:32Z",
                "latitude": 31.5503,
                "longitude": 120.2603,
                "altitude": 14.4,
                "horizontalAccuracy": 4.0,
                "speed": 8.2,
                "heartRate": 146,
                "estimatedPower": 200.0,
                "grade": 0.7,
                "distanceFromStart": 16.0
            }
        ]
        """

        let requestCount = Mutex<Int>(0)
        MockHTTPStubStore.shared.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/api/rides/\(rideID.uuidString)/tracks" {
                requestCount.withLock { $0 += 1 }
                Thread.sleep(forTimeInterval: 0.05)
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(tracksJSON.utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        // 模拟列表缩略图与详情页同时并发拉取同一条轨迹：应合并为 1 次 HTTP 请求
        async let firstCall = service.fetchTracksIfNeeded(
            rideID: rideID,
            trackRelativePath: trackPath,
            expectedPointCount: 3,
            settings: baseSettings
        )
        async let secondCall = service.fetchTracksIfNeeded(
            rideID: rideID,
            trackRelativePath: trackPath,
            expectedPointCount: 3,
            settings: baseSettings
        )
        let (pointsA, pointsB) = try await (firstCall, secondCall)

        #expect(pointsA.count == 3)
        #expect(pointsB.count == 3)
        #expect(requestCount.withLock { $0 } == 1)
        #expect(abs(pointsA[1].timestamp.timeIntervalSince(pointsA[0].timestamp) - 0.873456) < 0.01)
        #expect(abs(pointsA[2].timestamp.timeIntervalSince(pointsA[0].timestamp) - 1.75) < 0.01)

        // 落盘后再次读取应直接命中本地缓存，不再请求网络
        let thirdCall = try await service.fetchTracksIfNeeded(
            rideID: rideID,
            trackRelativePath: trackPath,
            expectedPointCount: 3,
            settings: baseSettings
        )
        #expect(thirdCall.count == 3)
        #expect(requestCount.withLock { $0 } == 1)

        MockHTTPStubStore.shared.clear()
    }

    @Test("syncAll 远端仅更新衍生指标（功率/卡路里/心率区间）而轨迹几何未变时，保留本地完好轨迹文件并仅失效 AI 缓存")
    @MainActor
    func syncAllDerivedMetricOnlyUpdatePreservesIntactLocalTrackFile() async throws {
        let trackStore = InMemorySyncTrackStore()
        let identity = StubUserIdentityStore(userID: "u_metricpreserve")
        let tempReportsDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProMetricPreserve-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempReportsDir) }
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempReportsDir)
        let service = makeMockedService(
            trackStore: trackStore,
            identityStore: identity,
            analysisCacheStore: cacheStore
        )
        let context = try makeInMemoryModelContext()

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_764_610_000)
        let end = start.addingTimeInterval(1_800)
        let remoteUpdatedAt = end.addingTimeInterval(120)
        let points = makeSampleTrackPoints(start: start)
        let trackPath = try await trackStore.saveTrackPoints(points, for: rideID)

        let localRide = RideRecord(
            id: rideID,
            title: "太湖晨骑",
            startDate: start,
            endDate: end,
            totalDistance: 12_000,
            movingTime: 1_700,
            elapsedTime: 1_800,
            totalElevationGain: 50,
            totalElevationLoss: 45,
            averageMovingSpeed: 7.06,
            maxSpeed: 11.2,
            averageHeartRate: 145,
            maxHeartRate: 168,
            averagePower: 180,
            maxPower: 300,
            normalizedPowerWatts: 188,
            activeCalories: 340,
            heartRateZoneSeconds: ["Z1": 100, "Z2": 1_200, "Z3": 400, "Z4": 0, "Z5": 0],
            trackFileRelativePath: trackPath,
            trackPointCount: points.count,
            syncStatus: .synced,
            serverId: rideID.uuidString,
            updatedAt: end,
            syncedAt: end,
            locationName: "无锡滨湖"
        )
        context.insert(localRide)
        try context.save()

        let cachedReport = RideAnalysisReport(
            rideID: rideID,
            userID: identity.currentUserID(),
            schemaVersion: RideAnalysisReport.currentSchemaVersion,
            tag: "稳态巡航",
            summary: "旧档案估算。",
            highlights: ["配速稳", "心率稳", "路况顺"],
            advice: "保持节奏。",
            visual: RideAnalysisVisual(),
            rideUpdatedAt: end,
            generatedAt: end,
            model: "glm-4.7-flash"
        )
        try await cacheStore.save(cachedReport, for: identity.currentUserID())

        // 模拟服务端修改体重/最大心率后重算功率与心率区间，但轨迹起止时间/距离/移动时间/点数完全不变
        let remoteSummary = RemoteRideSummary(
            id: rideID,
            serverId: rideID.uuidString,
            title: "太湖晨骑",
            startDate: start,
            endDate: end,
            totalDistance: 12_000,
            movingTime: 1_700,
            elapsedTime: 1_800,
            totalElevationGain: 50,
            totalElevationLoss: 45,
            averageMovingSpeed: 7.06,
            maxSpeed: 11.2,
            averageHeartRate: 145,
            maxHeartRate: 168,
            averagePower: 196,
            maxPower: 325,
            normalizedPowerWatts: 204,
            activeCalories: 372,
            heartRateZoneSeconds: ["Z1": 80, "Z2": 1_100, "Z3": 520, "Z4": 0, "Z5": 0],
            trackPointCount: points.count,
            healthKitWorkoutUUID: nil,
            updatedAt: remoteUpdatedAt,
            syncedAt: remoteUpdatedAt,
            locationName: "无锡滨湖"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let listData = try encoder.encode([remoteSummary])

        MockHTTPStubStore.shared.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/api/ignored-healthkit" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(#"{"uuids":[]}"#.utf8))
            }
            if path == "/api/rides" {
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), listData)
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        _ = try await service.syncAll(modelContext: context, settings: baseSettings)

        // 衍生指标已更新
        #expect(localRide.averagePower == 196)
        #expect(localRide.activeCalories == 372)
        #expect(localRide.heartRateZoneSeconds["Z3"] == 520)
        // 轨迹几何未变：绝不误删本地完好轨迹文件！
        #expect(await trackStore.containsTrack(for: rideID) == true)
        // AI 分析缓存因衍生指标变化仍正确失效
        #expect(await cacheStore.load(for: rideID, userID: identity.currentUserID()) == nil)

        MockHTTPStubStore.shared.clear()
    }

    @Test("Di2 档位轨迹上传与拉取双向无损往返，旧轨迹缺省 4 个档位字段时解码为 nil")
    @MainActor
    func uploadAndFetchTracksRoundTripDi2GearTelemetryAndLegacyNilCompatibility() async throws {
        let trackStore = InMemorySyncTrackStore()
        let identity = StubUserIdentityStore(userID: "u_di2gear001")
        let service = makeMockedService(trackStore: trackStore, identityStore: identity)

        let rideID = UUID()
        let start = Date(timeIntervalSince1970: 1_765_000_000)
        let end = start.addingTimeInterval(600)
        let gearPoints = [
            TrackPoint(
                timestamp: start,
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 12.0,
                horizontalAccuracy: 4.0,
                speed: 8.4,
                heartRate: 146,
                estimatedPower: 195,
                grade: 0.4,
                distanceFromStart: 0,
                cadence: 86,
                frontGearIndex: nil,
                rearGearIndex: 7,
                frontGearTeeth: 52,
                rearGearTeeth: 17
            ),
            TrackPoint(
                timestamp: start.addingTimeInterval(300),
                latitude: 31.2404,
                longitude: 121.4837,
                altitude: 15.0,
                horizontalAccuracy: 4.0,
                speed: 7.2,
                heartRate: 154,
                estimatedPower: 220,
                grade: 3.5,
                distanceFromStart: 2_500,
                cadence: 78,
                frontGearIndex: 2,
                rearGearIndex: 4,
                frontGearTeeth: 52,
                rearGearTeeth: 24
            ),
        ]
        let trackPath = try await trackStore.saveTrackPoints(gearPoints, for: rideID)
        let localRide = RideRecord(
            id: rideID,
            title: "Di2 档位云同步测试",
            startDate: start,
            endDate: end,
            totalDistance: 2_500,
            movingTime: 580,
            elapsedTime: 600,
            totalElevationGain: 20,
            totalElevationLoss: 5,
            averageMovingSpeed: 7.8,
            maxSpeed: 10.5,
            averageHeartRate: 150,
            maxHeartRate: 162,
            averagePower: 208,
            maxPower: 260,
            activeCalories: 180,
            trackFileRelativePath: trackPath,
            trackPointCount: gearPoints.count,
            syncStatus: .pendingUpload,
            updatedAt: end
        )

        let capturedTrackData = Mutex<Data?>(nil)
        MockHTTPStubStore.shared.reset { request, body in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST", path == "/api/rides" {
                if let body,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let trackPoints = json["trackPoints"],
                   let trackData = try? JSONSerialization.data(withJSONObject: trackPoints) {
                    capturedTrackData.withLock { $0 = trackData }
                }
                let receipt = #"{"serverId":"\#(rideID.uuidString)","syncedAt":"2026-12-01T08:10:00Z"}"#
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(receipt.utf8))
            }
            if request.httpMethod == "GET", path == "/api/rides/\(rideID.uuidString)/tracks" {
                let stored = capturedTrackData.withLock { $0 } ?? Data("[]".utf8)
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), stored)
            }
            if request.httpMethod == "GET", path.hasSuffix("/tracks") {
                // 模拟服务端旧轨迹 JSON：完全不含 4 个档位键
                let legacyJSON = """
                [{"timestamp":"2025-12-06T00:00:00Z","latitude":31.23,"longitude":121.47,"altitude":10,"horizontalAccuracy":5,"speed":7.5,"estimatedPower":160,"grade":0.0,"distanceFromStart":0}]
                """
                return (Self.makeHTTPResponse(url: request.url!, statusCode: 200), Data(legacyJSON.utf8))
            }
            return (Self.makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        // 1. 上传并校验请求体完整携带 4 个可选档位字段
        let payload = localRide.makeUploadPayload(trackPoints: gearPoints)
        _ = try await service.uploadRide(payload, settings: baseSettings)
        let uploadedTrackData = try #require(capturedTrackData.withLock { $0 })
        let uploadedPoints = try TrackDateCoding.makeDecoder().decode([TrackPoint].self, from: uploadedTrackData)
        #expect(uploadedPoints.count == 2)
        #expect(uploadedPoints[0].frontGearIndex == nil)
        #expect(uploadedPoints[0].rearGearIndex == 7)
        #expect(uploadedPoints[0].frontGearTeeth == 52)
        #expect(uploadedPoints[0].rearGearTeeth == 17)
        #expect(uploadedPoints[1].frontGearIndex == 2)
        #expect(uploadedPoints[1].rearGearIndex == 4)
        #expect(uploadedPoints[1].frontGearTeeth == 52)
        #expect(uploadedPoints[1].rearGearTeeth == 24)

        // 2. 删除本地冷轨迹后通过 fetchTracksIfNeeded 拉回，确认 4 个字段完整往返
        try await trackStore.deleteTrackFile(relativePath: trackPath)
        let downloaded = try await service.fetchTracksIfNeeded(
            rideID: rideID,
            trackRelativePath: trackPath,
            expectedPointCount: gearPoints.count,
            settings: baseSettings
        )
        #expect(downloaded.count == 2)
        #expect(downloaded[0].frontGearIndex == nil)
        #expect(downloaded[0].rearGearIndex == 7)
        #expect(downloaded[0].frontGearTeeth == 52)
        #expect(downloaded[0].rearGearTeeth == 17)
        #expect(downloaded[1].frontGearIndex == 2)
        #expect(downloaded[1].rearGearIndex == 4)
        #expect(downloaded[1].frontGearTeeth == 52)
        #expect(downloaded[1].rearGearTeeth == 24)

        // 3. 旧轨迹缺省 4 个档位字段时解码为 nil
        let legacyRideID = UUID()
        let legacyDownloaded = try await service.fetchTracksIfNeeded(
            rideID: legacyRideID,
            trackRelativePath: "Tracks/\(legacyRideID.uuidString).json",
            expectedPointCount: 1,
            settings: baseSettings
        )
        #expect(legacyDownloaded.count == 1)
        #expect(legacyDownloaded[0].frontGearIndex == nil)
        #expect(legacyDownloaded[0].rearGearIndex == nil)
        #expect(legacyDownloaded[0].frontGearTeeth == nil)
        #expect(legacyDownloaded[0].rearGearTeeth == nil)

        MockHTTPStubStore.shared.clear()
    }
}

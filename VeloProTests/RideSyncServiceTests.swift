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
            tombstoneStore: RideSyncTombstoneStore(userDefaults: defaults),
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
}

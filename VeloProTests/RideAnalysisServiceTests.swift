//
//  RideAnalysisServiceTests.swift
//  VeloProTests
//
//  覆盖骑行分析报告 v2 拉取、按用户分目录本地文件缓存严格隔离、切号不串读、
//  v1 自动升级与旧版扁平缓存清理、裁剪后 rideUpdatedAt 变更失效、force=true 刷新、
//  未同步记录自动先上传、后台静默预缓存去重与上限控制，以及各类服务端错误处理。
//

import Foundation
import SwiftData
import Synchronization
import Testing
@testable import VeloPro

// MARK: - 独立 URLProtocol 测试桩（Swift 6.4 并发安全）

private nonisolated final class AnalysisMockHTTPStore: @unchecked Sendable {
    static let shared = AnalysisMockHTTPStore()

    private let lock = NSLock()
    private var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    private var requests: [URLRequest] = []

    func reset(handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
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

    func recordAndHandle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        lock.lock()
        requests.append(request)
        let currentHandler = handler
        lock.unlock()

        guard let currentHandler else {
            throw URLError(.badServerResponse)
        }
        return try currentHandler(request)
    }

    func recordedRequests() -> [URLRequest] {
        lock.lock()
        let snapshot = requests
        lock.unlock()
        return snapshot
    }
}

private nonisolated final class AnalysisMockURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        do {
            let (response, data) = try AnalysisMockHTTPStore.shared.recordAndHandle(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - 测试用隔离存储与依赖桩

private actor AnalysisStubTrackStore: TrackFileStoreProtocol {
    private var pointsByID: [UUID: [TrackPoint]] = [:]

    nonisolated func relativePath(for rideID: UUID) -> String {
        "VeloPro/Tracks/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        URL(filePath: "/tmp/\(relativePath)")
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        pointsByID[rideID] = points
        return relativePath(for: rideID)
    }

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] {
        guard let matched = pointsByID.first(where: { self.relativePath(for: $0.key) == relativePath }) else {
            throw TrackStorageError.fileNotFound(relativePath)
        }
        return matched.value
    }

    func deleteTrackFile(relativePath: String) async throws {
        if let matched = pointsByID.first(where: { self.relativePath(for: $0.key) == relativePath }) {
            pointsByID.removeValue(forKey: matched.key)
        }
    }
}

private nonisolated final class AnalysisStubIdentityStore: RideUserIdentityStoreProtocol, Sendable {
    private let currentID: Mutex<String>

    init(userID: String = "u_analysis0001") {
        self.currentID = Mutex(userID)
    }

    var isNewlyProvisionedOnUpgrade: Bool { false }

    func currentUserID() -> String {
        currentID.withLock { $0 }
    }

    @discardableResult
    func importUserID(_ rawUserID: String) -> Bool {
        guard let valid = RideUserIdentityStore.normalizedValidUserID(from: rawUserID) else {
            return false
        }
        currentID.withLock { $0 = valid }
        return true
    }

    func markUpgradeMigrationCompleted() {}
}

private nonisolated final class AnalysisStubSyncService: RideSyncServiceProtocol, Sendable {
    private struct State: Sendable {
        var shouldSucceedUpload: Bool
        var uploadedRideIDs: [UUID] = []
        var uploadedTrackPointCounts: [Int] = []
    }

    private let state: Mutex<State>

    init(shouldSucceedUpload: Bool = true) {
        self.state = Mutex(State(shouldSucceedUpload: shouldSucceedUpload))
    }

    var uploadedRideIDs: [UUID] {
        state.withLock { $0.uploadedRideIDs }
    }

    var uploadedTrackPointCounts: [Int] {
        state.withLock { $0.uploadedTrackPointCounts }
    }

    func checkHealth(settings: RideSettings) async -> RideSyncHealthStatus { .healthy }

    func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt {
        RideSyncReceipt(serverId: payload.id.uuidString, syncedAt: Date())
    }

    @MainActor
    func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool {
        let shouldSucceed = state.withLock { current -> Bool in
            current.uploadedRideIDs.append(ride.id)
            current.uploadedTrackPointCounts.append(trackPoints.count)
            return current.shouldSucceedUpload
        }
        if shouldSucceed {
            ride.syncStatus = .synced
            ride.serverId = ride.id.uuidString
            ride.syncedAt = Date()
        } else {
            ride.syncStatus = .failed
        }
        return shouldSucceed
    }

    @MainActor
    func syncAll(modelContext: ModelContext, settings: RideSettings) async throws -> RideSyncSummary {
        RideSyncSummary(uploadedCount: 0, downloadedCount: 0, failedCount: 0)
    }

    @MainActor
    func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint] {
        []
    }

    func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool {
        true
    }

    func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool {
        true
    }
}

private nonisolated final class StubPostWorkoutHeartRateFetcher: PostWorkoutHeartRateFetching, Sendable {
    private let handler: @Sendable (Date) -> PostWorkoutHeartRateRecovery?

    init(handler: @escaping @Sendable (Date) -> PostWorkoutHeartRateRecovery? = { _ in nil }) {
        self.handler = handler
    }

    func fetchPostWorkoutHeartRateRecovery(endDate: Date) async -> PostWorkoutHeartRateRecovery? {
        handler(endDate)
    }
}

// MARK: - 测试套件

@Suite("骑行分析报告 v2 多用户隔离与预缓存测试", .serialized)
struct RideAnalysisServiceTests {
    private let baseSettings = RideSettings(
        bikeType: .road,
        maxHeartRate: 188,
        restingHeartRate: 56,
        serverBaseURL: "http://YOUR_SERVER_IP:8765/",
        serverAPIKey: "test-analysis-key-2026",
        enableAutoSync: true
    )

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProAnalysisTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeService(
        cacheDir: URL,
        syncService: any RideSyncServiceProtocol = AnalysisStubSyncService(),
        trackStore: any TrackFileStoreProtocol = AnalysisStubTrackStore(),
        identityStore: any RideUserIdentityStoreProtocol = AnalysisStubIdentityStore(),
        postWorkoutHeartRateFetcher: any PostWorkoutHeartRateFetching = StubPostWorkoutHeartRateFetcher(),
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) -> RideAnalysisService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AnalysisMockURLProtocol.self]
        let session = URLSession(configuration: config)
        return RideAnalysisService(
            session: session,
            cacheStore: RideAnalysisCacheStore(baseDirectoryURL: cacheDir),
            trackStore: trackStore,
            syncService: syncService,
            identityStore: identityStore,
            postWorkoutHeartRateFetcher: postWorkoutHeartRateFetcher,
            nowProvider: nowProvider
        )
    }

    @MainActor
    private func makeSampleRide(
        id: UUID = UUID(),
        startDate: Date? = nil,
        updatedAt: Date = Date(timeIntervalSince1970: 1_795_500_000.42),
        totalDistance: Double = 23_930,
        movingTime: TimeInterval = 3_120,
        syncStatus: RideSyncStatus = .synced
    ) -> RideRecord {
        let resolvedStart = startDate ?? updatedAt.addingTimeInterval(-3600)
        return RideRecord(
            id: id,
            title: "下午环湖骑行",
            startDate: resolvedStart,
            endDate: updatedAt,
            totalDistance: totalDistance,
            movingTime: movingTime,
            elapsedTime: movingTime + 220,
            totalElevationGain: 120,
            totalElevationLoss: 118,
            averageMovingSpeed: 7.67,
            maxSpeed: 10.8,
            averageHeartRate: 148,
            maxHeartRate: 171,
            averagePower: 176,
            maxPower: 312,
            normalizedPowerWatts: 184,
            activeCalories: 540,
            heartRateZoneSeconds: ["Z1": 120, "Z2": 1800, "Z3": 900, "Z4": 300, "Z5": 0],
            trackFileRelativePath: "VeloPro/Tracks/\(id.uuidString).json",
            trackPointCount: 2,
            syncStatus: syncStatus,
            serverId: syncStatus == .synced ? id.uuidString : nil,
            updatedAt: updatedAt,
            syncedAt: syncStatus == .synced ? updatedAt : nil,
            locationName: "无锡市滨湖区"
        )
    }

    private func makeReportV4JSONData(
        rideID: UUID,
        userID: String = "u_analysis0001",
        rideUpdatedAt: Date,
        schemaVersion: Int = 4,
        tag: String = "有氧耐力",
        tagTone: String = "green",
        summary: String = "这趟 23.93 公里均速 27.6 km/h，全程节奏拉得很顺，比近 30 天均距多跑出四成以上。心率主要落在有氧区间，后半程提速的同时心率几乎没飘，体能留有明显余量。",
        highlights: [String] = [
            "配速与路况：前半程 27.2 km/h、后半程提到 28.0 km/h，停顿占比只有 6.6%，平路巡航连贯度相当好，几乎没有被红绿灯打断节奏。",
            "心肺与恢复：有氧与节奏区间占比超过八成，结束后 1 分钟心率回落 24 次/分，从 139 顺畅降到 108，属于恢复正常区间。",
            "近期趋势：本次里程较近 30 天均值高出 42%，说明有氧底座正在稳步加厚，但近 7 天骑行负荷仍处在可控范围内。",
        ],
        advice: String = "正常补水拉伸即可，明天腿感轻松的话可以安排半小时低心率放松骑，下一次长距离可继续保持这种前稳后顺的分配方式。",
        model: String = "glm-4.7-flash",
        cached: Bool = false,
        contextFingerprint: String? = nil,
        includeCadenceVisual: Bool = false
    ) throws -> Data {
        let updatedISO = RideAnalysisReport.canonicalSecondStamp(rideUpdatedAt)
        let generatedISO = RideAnalysisReport.canonicalSecondStamp(rideUpdatedAt.addingTimeInterval(30))
        var visual: [String: Any] = [
            "intensity_breakdown": [
                "recovery": 8,
                "aerobic": 56,
                "tempo": 28,
                "anaerobic": 8,
                "recovery_minutes": 4.2,
                "aerobic_minutes": 29.1,
                "tempo_minutes": 14.6,
                "anaerobic_minutes": 4.1,
            ],
            "pace_comparison": [
                "first_half_kmh": 27.2,
                "second_half_kmh": 28.0,
                "label": "后程更快",
                "first_half_hr_bpm": 146.0,
                "second_half_hr_bpm": 150.0,
                "speed_diff_pct": 2.9,
            ],
            "quick_stats": [
                ["label": "负荷", "value": "适中", "tone": "green"],
                ["label": "较30天距离", "value": "+42%", "tone": "green"],
                ["label": "功重比", "value": "2.51 W/kg", "tone": "green"],
            ],
            "baseline_deltas": [
                ["label": "距离", "value_text": "+42%", "delta_pct": 42.0, "direction": "positive", "tone": "green"],
                ["label": "均速", "value_text": "+1.4 km/h", "delta_pct": 5.3, "direction": "positive", "tone": "green"],
                ["label": "心率", "value_text": "-4 次/分", "delta_pct": -2.6, "direction": "negative", "tone": "blue"],
            ],
        ]
        if includeCadenceVisual {
            visual["cadence_visual"] = [
                "avg_rpm": 84,
                "max_rpm": 102,
                "coasting_pct": 11.5,
                "low_heavy_pct": 14.0,
                "efficient_pct": 74.0,
                "high_pct": 12.0,
            ]
        }
        var payload: [String: Any] = [
            "rideId": rideID.uuidString,
            "userId": userID,
            "schemaVersion": schemaVersion,
            "tag": tag,
            "tagTone": tagTone,
            "summary": summary,
            "insights": [
                [
                    "category": "配速与路况",
                    "headline": "后半程提速且心率稳定",
                    "metric": "+0.8 km/h",
                    "metricLabel": "后半程提速",
                    "detail": "前半程 27.2 km/h、后半程提到 28.0 km/h，停顿占比只有 6.6%，平路巡航连贯度相当好。",
                    "tone": "green",
                ],
                [
                    "category": "心肺与恢复",
                    "headline": "有氧占比高且 1 分钟回落顺畅",
                    "metric": "-24 次/分",
                    "metricLabel": "1 分钟回落",
                    "detail": "有氧与节奏区间占比超过八成，结束后 1 分钟心率从 139 降到 115，恢复正常。",
                    "tone": "blue",
                ],
                [
                    "category": "近期趋势",
                    "headline": "里程较近 30 天明显拉长",
                    "metric": "+42%",
                    "metricLabel": "较近 30 天距离",
                    "detail": "本次里程较近 30 天均值高出 42%，说明有氧底座正在稳步加厚且近 7 天负荷可控。",
                    "tone": "orange",
                ],
            ],
            "highlights": highlights,
            "nextRideTarget": [
                "title": "下次骑行目标",
                "target": "保持 82–90 RPM 连续稳态巡航 45 分钟",
                "tone": "orange",
            ],
            "advice": advice,
            "visual": visual,
            "rideUpdatedAt": updatedISO,
            "generatedAt": generatedISO,
            "model": model,
            "cached": cached,
        ]
        if let contextFingerprint {
            payload["contextFingerprint"] = contextFingerprint
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    @Test("拉取 v4 报告、解析结构化 insights 与 visual 并透传 recovery_drop_1m 等恢复参数，二次拉取直接命中按用户分目录缓存")
    @MainActor
    func fetchReportAndHitPerUserLocalCache() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_795_500_123.789)
        let ride = makeSampleRide(id: rideID, updatedAt: updatedAt, syncStatus: .synced)
        let responseData = try makeReportV4JSONData(
            rideID: rideID,
            userID: "u_analysis0001",
            rideUpdatedAt: updatedAt,
            includeCadenceVisual: true
        )
        let recovery = try #require(
            PostWorkoutHeartRateRecovery.build(
                endDate: ride.endDate,
                rawSamples: [
                    (ride.endDate.addingTimeInterval(5), 139),
                    (ride.endDate.addingTimeInterval(60), 115),
                    (ride.endDate.addingTimeInterval(175), 108),
                ],
                officialOneMinuteDropBpm: 24
            )
        )

        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, responseData)
        }

        let service = makeService(cacheDir: tempDir)

        let firstReport = try await service.fetchAnalysis(
            for: ride,
            settings: baseSettings,
            forceRefresh: false,
            postWorkoutRecovery: recovery
        )
        #expect(firstReport.rideID == rideID)
        #expect(firstReport.userID == "u_analysis0001")
        #expect(firstReport.schemaVersion == 4)
        #expect(firstReport.tag == "有氧耐力")
        #expect(firstReport.tagTone == .green)
        #expect(firstReport.insights.count == 3)
        #expect(firstReport.insights[0].metric == "+0.8 km/h")
        #expect(firstReport.nextRideTarget?.title == "下次骑行目标")
        #expect(firstReport.highlights.count == 3)
        #expect(firstReport.parsedHighlights.map(\.title) == ["配速与路况", "心肺与恢复", "近期趋势"])
        #expect(firstReport.parsedHighlights.allSatisfy { !$0.body.isEmpty })
        #expect(firstReport.visual.intensityBreakdown?.total == 100)
        #expect(firstReport.visual.intensityBreakdown?.aerobicMinutes == 29.1)
        #expect(firstReport.visual.paceComparison?.firstHalfHrBpm == 146.0)
        #expect(firstReport.visual.baselineDeltas.count == 3)
        #expect(firstReport.visual.cadenceVisual?.avgRpm == 84)
        #expect(firstReport.visual.quickStats.count == 3)

        let firstRequests = AnalysisMockHTTPStore.shared.recordedRequests()
        #expect(firstRequests.count == 1)
        #expect(firstRequests[0].httpMethod == "GET")
        #expect(firstRequests[0].url?.path.hasSuffix("/api/rides/\(rideID.uuidString)/analysis") == true)
        let queryItems = URLComponents(url: firstRequests[0].url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let queryMap = Dictionary(uniqueKeysWithValues: queryItems.compactMap { item in
            item.value.map { (item.name, $0) }
        })
        #expect(queryMap["force"] == "false")
        #expect(queryMap["max_hr"] == "188")
        #expect(queryMap["rest_hr"] == "56")
        #expect(queryMap["bike_type"] == "road")
        #expect(queryMap["recovery_drop_1m"] == "24")
        #expect(queryMap["recovery_start_hr"] == "139")
        #expect(queryMap["recovery_end_hr"] == "108")
        #expect(firstRequests[0].value(forHTTPHeaderField: "X-API-Key") == baseSettings.serverAPIKey)
        #expect(firstRequests[0].value(forHTTPHeaderField: "X-User-Id") == "u_analysis0001")

        // 验证磁盘路径为 Reports/<user_id>/<ride_id>.json
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let expectedFileURL = try cacheStore.fileURL(for: rideID, userID: "u_analysis0001")
        #expect(expectedFileURL.path(percentEncoded: false).contains("VeloPro/Reports/u_analysis0001/\(rideID.uuidString).json"))
        #expect(FileManager.default.fileExists(atPath: expectedFileURL.path(percentEncoded: false)))

        // 0 延迟同步读取命中
        let syncHit = service.cachedReportIfAvailable(for: ride)
        #expect(syncHit == firstReport)

        // 二次离线拉取直接命中本地缓存
        AnalysisMockHTTPStore.shared.reset { _ in
            throw URLError(.notConnectedToInternet)
        }
        let cachedReport = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(cachedReport == firstReport)
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().isEmpty)
    }

    @Test("多用户严格隔离：用户 A 与用户 B 同 rideID 分目录互不串读，切号不命中旧用户缓存")
    @MainActor
    func multiUserCacheIsolationAndIdentitySwitch() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let sharedRideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_795_505_000)
        let ride = makeSampleRide(id: sharedRideID, updatedAt: updatedAt, syncStatus: .synced)

        let userA = "u_useralpha001"
        let userB = "u_userbravo002"
        let reportAData = try makeReportV4JSONData(
            rideID: sharedRideID,
            userID: userA,
            rideUpdatedAt: updatedAt,
            tag: "用户A有氧"
        )
        let reportBData = try makeReportV4JSONData(
            rideID: sharedRideID,
            userID: userB,
            rideUpdatedAt: updatedAt,
            tag: "用户B冲刺",
            tagTone: "red"
        )

        let identityStore = AnalysisStubIdentityStore(userID: userA)
        let service = makeService(cacheDir: tempDir, identityStore: identityStore)

        // 1. 用户 A 拉取并落盘
        AnalysisMockHTTPStore.shared.reset { request in
            let headerUser = request.value(forHTTPHeaderField: "X-User-Id")
            let data = headerUser == userB ? reportBData : reportAData
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, data)
        }

        let fetchedA = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(fetchedA.userID == userA)
        #expect(fetchedA.tag == "用户A有氧")

        // 2. 切换为用户 B：绝不能命中用户 A 的内存或磁盘缓存
        #expect(identityStore.importUserID(userB))
        #expect(service.cachedReportIfAvailable(for: ride) == nil)
        #expect(await service.loadCachedReport(for: sharedRideID) == nil)

        let fetchedB = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(fetchedB.userID == userB)
        #expect(fetchedB.tag == "用户B冲刺")
        #expect(fetchedB.tagTone == .red)

        // 验证两个用户独立目录均存在且互不干扰
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let fileA = try cacheStore.fileURL(for: sharedRideID, userID: userA)
        let fileB = try cacheStore.fileURL(for: sharedRideID, userID: userB)
        #expect(fileA != fileB)
        #expect(FileManager.default.fileExists(atPath: fileA.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: fileB.path(percentEncoded: false)))

        // 3. 清理用户 B 的缓存，不应删除用户 A 的缓存
        await service.clearCachedReports(forUserID: userB)
        #expect(!FileManager.default.fileExists(atPath: fileB.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: fileA.path(percentEncoded: false)))

        // 4. 切回用户 A 仍可离线读取用户 A 自己的报告
        #expect(identityStore.importUserID(userA))
        let reloadedA = await service.loadCachedReport(for: sharedRideID)
        #expect(reloadedA?.tag == "用户A有氧")
        #expect(reloadedA?.userID == userA)
    }

    @Test("旧版 v3 报告自动淘汰升级 v4，且顺手清理旧版扁平路径缓存")
    @MainActor
    func autoUpgradesV1CacheAndCleansLegacyFlatFiles() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let rideID = UUID()
        let userID = "u_legacyuser01"
        let updatedAt = Date(timeIntervalSince1970: 1_795_508_000)
        let ride = makeSampleRide(id: rideID, updatedAt: updatedAt, syncStatus: .synced)

        // 构造旧版扁平文件 Reports/<ride_id>.json 与旧版 v3 用户文件
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let reportsRoot = try cacheStore.reportsRootDirectoryURL()
        let userDir = try cacheStore.userDirectoryURL(for: userID)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

        let legacyFlatFile = reportsRoot.appending(path: "\(rideID.uuidString).json")
        let legacyV3Data = try makeReportV4JSONData(
            rideID: rideID,
            userID: userID,
            rideUpdatedAt: updatedAt,
            schemaVersion: 3,
            tag: "旧版v3标签"
        )
        try legacyV3Data.write(to: legacyFlatFile)

        let userV3File = try cacheStore.fileURL(for: rideID, userID: userID)
        try legacyV3Data.write(to: userV3File)

        let v4Data = try makeReportV4JSONData(
            rideID: rideID,
            userID: userID,
            rideUpdatedAt: updatedAt,
            schemaVersion: 4,
            tag: "新版轻松巡航",
            tagTone: "blue"
        )
        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, v4Data)
        }

        let service = makeService(
            cacheDir: tempDir,
            identityStore: AnalysisStubIdentityStore(userID: userID)
        )

        // 旧版 v3 不应命中缓存，应自动拉取并升级为 v4，同时清理旧扁平文件
        #expect(service.cachedReportIfAvailable(for: ride) == nil)
        let upgraded = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(upgraded.schemaVersion == 4)
        #expect(upgraded.tag == "新版轻松巡航")
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().count == 1)
        #expect(!FileManager.default.fileExists(atPath: legacyFlatFile.path(percentEncoded: false)))
    }

    @Test("prefetchRecentReports 仅预缓存最近 5 条有效已同步骑行，且自动跳过已缓存与重复并发请求")
    @MainActor
    func prefetchCapsToFiveAndDeduplicates() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let userID = "u_prefetch0001"
        let baseDate = Date(timeIntervalSince1970: 1_795_600_000)

        // 构造 7 条有效已同步骑行 + 1 条未同步 + 1 条短测试骑行
        var validRides: [RideRecord] = []
        for idx in 0..<7 {
            let start = baseDate.addingTimeInterval(TimeInterval(-idx * 7200))
            validRides.append(
                makeSampleRide(
                    startDate: start,
                    updatedAt: start.addingTimeInterval(3600),
                    syncStatus: .synced
                )
            )
        }
        let unsyncedRide = makeSampleRide(
            startDate: baseDate.addingTimeInterval(600),
            updatedAt: baseDate.addingTimeInterval(1200),
            syncStatus: .pendingUpload
        )
        let shortRide = makeSampleRide(
            startDate: baseDate.addingTimeInterval(300),
            updatedAt: baseDate.addingTimeInterval(310),
            totalDistance: 20,
            movingTime: 8,
            syncStatus: .synced
        )
        let allRides = [unsyncedRide, shortRide] + validRides

        // 预先把最新第 1 条落盘，验证预加载自动跳过它
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let preCachedRide = validRides[0]
        let preCachedReport = RideAnalysisReport(
            rideID: preCachedRide.id,
            userID: userID,
            schemaVersion: 4,
            tag: "已预缓存",
            tagTone: .blue,
            summary: "已经缓存过，不需要再拉一次。",
            highlights: ["配速与路况：要点一。", "心肺与恢复：要点二。", "近期趋势：要点三。"],
            advice: "保持轻松节奏即可。",
            visual: RideAnalysisVisual(
                intensityBreakdown: RideAnalysisIntensityBreakdown(recovery: 70, aerobic: 30, tempo: 0, anaerobic: 0),
                paceComparison: nil,
                quickStats: [
                    RideAnalysisQuickStat(label: "负荷", value: "轻松", tone: .blue),
                    RideAnalysisQuickStat(label: "节奏", value: "配速均匀", tone: .blue),
                    RideAnalysisQuickStat(label: "对比", value: "停顿占比 5%", tone: .blue),
                ]
            ),
            rideUpdatedAt: preCachedRide.updatedAt,
            generatedAt: preCachedRide.updatedAt,
            model: "glm-4.7-flash"
        )
        try await cacheStore.save(preCachedReport, for: userID)

        let updatedAtByRideID = Dictionary(uniqueKeysWithValues: validRides.map { ($0.id.uuidString, $0.updatedAt) })
        AnalysisMockHTTPStore.shared.reset { request in
            let components = request.url!.pathComponents
            // /api/rides/<uuid>/analysis
            let rideIDStr = components.count >= 2 ? components[components.count - 2] : ""
            let rideUUID = UUID(uuidString: rideIDStr) ?? UUID()
            let updatedAt = updatedAtByRideID[rideUUID.uuidString] ?? baseDate
            let data = try makeReportV4JSONData(
                rideID: rideUUID,
                userID: userID,
                rideUpdatedAt: updatedAt,
                tag: "静默预生成"
            )
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, data)
        }

        let service = makeService(
            cacheDir: tempDir,
            identityStore: AnalysisStubIdentityStore(userID: userID)
        )

        // 并发发起两次 prefetchRecentReports，验证去重且最多只拉取前 5 条中未缓存的 4 条
        let firstTask = Task { @MainActor in
            await service.prefetchRecentReports(for: allRides, settings: baseSettings)
        }
        let secondTask = Task { @MainActor in
            await service.prefetchRecentReports(for: allRides, settings: baseSettings)
        }
        await firstTask.value
        await secondTask.value

        let requests = AnalysisMockHTTPStore.shared.recordedRequests()
        #expect(requests.count == 4)

        // 前 5 条均应支持 0 延迟秒开，第 6、7 条与短测试、未同步记录不应被预拉取
        for idx in 0..<5 {
            #expect(service.cachedReportIfAvailable(for: validRides[idx]) != nil)
        }
        #expect(service.cachedReportIfAvailable(for: validRides[5]) == nil)
        #expect(service.cachedReportIfAvailable(for: validRides[6]) == nil)
        #expect(service.cachedReportIfAvailable(for: unsyncedRide) == nil)
        #expect(service.cachedReportIfAvailable(for: shortRide) == nil)
    }

    @Test("路线裁剪后 rideUpdatedAt 变更时自动失效本地缓存并重新拉取")
    @MainActor
    func cacheInvalidatesWhenRideUpdatedAtChanges() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let rideID = UUID()
        let initialUpdatedAt = Date(timeIntervalSince1970: 1_795_510_000)
        let croppedUpdatedAt = initialUpdatedAt.addingTimeInterval(120)
        let ride = makeSampleRide(id: rideID, updatedAt: initialUpdatedAt, syncStatus: .synced)

        let v1Data = try makeReportV4JSONData(
            rideID: rideID,
            rideUpdatedAt: initialUpdatedAt,
            tag: "裁剪前有氧"
        )
        let v2Data = try makeReportV4JSONData(
            rideID: rideID,
            rideUpdatedAt: croppedUpdatedAt,
            tag: "裁剪后节奏"
        )

        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, v1Data)
        }

        let service = makeService(cacheDir: tempDir)
        let reportInitial = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(reportInitial.tag == "裁剪前有氧")

        ride.updatedAt = croppedUpdatedAt
        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, v2Data)
        }

        let reportCropped = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(reportCropped.tag == "裁剪后节奏")
        #expect(reportCropped.matches(rideUpdatedAt: croppedUpdatedAt))
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().count == 1)
    }

    @Test("force=true 绕过本地缓存强制刷新并覆盖写入最新缓存")
    @MainActor
    func forceRefreshBypassesCacheAndUpdatesDisk() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_795_520_000)
        let ride = makeSampleRide(id: rideID, updatedAt: updatedAt, syncStatus: .synced)

        let initialData = try makeReportV4JSONData(rideID: rideID, rideUpdatedAt: updatedAt, tag: "初版标签")
        let refreshedData = try makeReportV4JSONData(rideID: rideID, rideUpdatedAt: updatedAt, tag: "重算新版")

        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, initialData)
        }

        let service = makeService(cacheDir: tempDir)
        let initial = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(initial.tag == "初版标签")

        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, refreshedData)
        }

        let refreshed = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: true)
        #expect(refreshed.tag == "重算新版")
        let requests = AnalysisMockHTTPStore.shared.recordedRequests()
        #expect(requests.count == 1)
        let queryItems = URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(queryItems.first(where: { $0.name == "force" })?.value == "true")

        let reloadedFromDisk = await service.loadCachedReport(for: rideID)
        #expect(reloadedFromDisk?.tag == "重算新版")
    }

    @Test("尚未上传云端的有效记录在拉取分析前自动无感上传")
    @MainActor
    func autoUploadsPendingRideBeforeFetchingAnalysis() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_795_530_000)
        let ride = makeSampleRide(id: rideID, updatedAt: updatedAt, syncStatus: .pendingUpload)
        let trackStore = AnalysisStubTrackStore()
        _ = try await trackStore.saveTrackPoints(
            [
                TrackPoint(
                    timestamp: ride.startDate,
                    latitude: 31.2304,
                    longitude: 121.4737,
                    altitude: 12.0,
                    horizontalAccuracy: 4.0,
                    speed: 7.5
                ),
                TrackPoint(
                    timestamp: ride.startDate.addingTimeInterval(5),
                    latitude: 31.2308,
                    longitude: 121.4737,
                    altitude: 12.4,
                    horizontalAccuracy: 4.0,
                    speed: 7.8
                ),
            ],
            for: rideID
        )
        let stubSync = AnalysisStubSyncService(shouldSucceedUpload: true)
        let responseData = try makeReportV4JSONData(rideID: rideID, rideUpdatedAt: updatedAt)

        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, responseData)
        }

        let service = makeService(cacheDir: tempDir, syncService: stubSync, trackStore: trackStore)
        let report = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(report.rideID == rideID)
        #expect(stubSync.uploadedRideIDs == [rideID])
        #expect(stubSync.uploadedTrackPointCounts == [2])
        #expect(ride.syncStatus == .synced)
    }

    @Test("trackPointCount > 0 但本地轨迹缺失或为空时，AI 前置补传绝不以空轨迹数组覆写云端")
    @MainActor
    func neverUploadsEmptyTrackPointsWhenExpectedLocalTrackIsMissing() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        // 1. pendingUpload 且 trackPointCount > 0，本地轨迹文件缺失，但云端已有该记录 -> 跳过破坏性补传直接拉取分析成功
        let existingRemoteRideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_795_540_000)
        let pendingMissingTrackRide = makeSampleRide(
            id: existingRemoteRideID,
            updatedAt: updatedAt,
            syncStatus: .pendingUpload
        )
        pendingMissingTrackRide.trackPointCount = 48
        let stubSync1 = AnalysisStubSyncService(shouldSucceedUpload: true)
        let reportData = try makeReportV4JSONData(rideID: existingRemoteRideID, rideUpdatedAt: updatedAt)

        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, reportData)
        }

        let service1 = makeService(cacheDir: tempDir, syncService: stubSync1, trackStore: AnalysisStubTrackStore())
        let report = try await service1.fetchAnalysis(
            for: pendingMissingTrackRide,
            settings: baseSettings,
            forceRefresh: false
        )
        #expect(report.rideID == existingRemoteRideID)
        #expect(stubSync1.uploadedRideIDs.isEmpty)

        // 2. pendingUpload 且 trackPointCount > 0，本地轨迹为空数组且远端返回 404 -> 抛明确错误且绝不上传 []
        let remoteMissingRideID = UUID()
        let emptyFileTrackStore = AnalysisStubTrackStore()
        _ = try await emptyFileTrackStore.saveTrackPoints([], for: remoteMissingRideID)
        let emptyFileRide = makeSampleRide(
            id: remoteMissingRideID,
            updatedAt: updatedAt,
            syncStatus: .pendingUpload
        )
        emptyFileRide.trackPointCount = 30
        let stubSync2 = AnalysisStubSyncService(shouldSucceedUpload: true)

        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 404,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(#"{"detail":"Ride not found"}"#.utf8))
        }

        let service2 = makeService(cacheDir: tempDir, syncService: stubSync2, trackStore: emptyFileTrackStore)
        await #expect(throws: RideAnalysisError.uploadRequiredFailed) {
            _ = try await service2.fetchAnalysis(for: emptyFileRide, settings: baseSettings, forceRefresh: false)
        }
        #expect(stubSync2.uploadedRideIDs.isEmpty)

        // 3. synced 记录遭遇 404 且本地轨迹缺失 -> 绝不以空轨迹数组兜底上传
        let syncedMissingRide = makeSampleRide(updatedAt: updatedAt, syncStatus: .synced)
        syncedMissingRide.trackPointCount = 60
        let stubSync3 = AnalysisStubSyncService(shouldSucceedUpload: true)
        let service3 = makeService(cacheDir: tempDir, syncService: stubSync3, trackStore: AnalysisStubTrackStore())
        await #expect(throws: RideAnalysisError.rideNotFound) {
            _ = try await service3.fetchAnalysis(for: syncedMissingRide, settings: baseSettings, forceRefresh: false)
        }
        #expect(stubSync3.uploadedRideIDs.isEmpty)

        // 4. 本就无轨迹（trackPointCount == 0）的待上传记录仍允许正常上传空轨迹并拉取分析
        let tracklessRideID = UUID()
        let tracklessRide = makeSampleRide(id: tracklessRideID, updatedAt: updatedAt, syncStatus: .pendingUpload)
        tracklessRide.trackPointCount = 0
        let stubSync4 = AnalysisStubSyncService(shouldSucceedUpload: true)
        let tracklessReportData = try makeReportV4JSONData(rideID: tracklessRideID, rideUpdatedAt: updatedAt)

        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, tracklessReportData)
        }

        let service4 = makeService(cacheDir: tempDir, syncService: stubSync4, trackStore: AnalysisStubTrackStore())
        let tracklessReport = try await service4.fetchAnalysis(
            for: tracklessRide,
            settings: baseSettings,
            forceRefresh: false
        )
        #expect(tracklessReport.rideID == tracklessRideID)
        #expect(stubSync4.uploadedRideIDs == [tracklessRideID])
        #expect(stubSync4.uploadedTrackPointCounts == [0])
    }

    @Test("正确映射 401/404/503/502 服务端错误与网络异常")
    @MainActor
    func mapsServerErrorsCleanly() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let cases: [(Int, RideAnalysisError)] = [
            (401, .unauthorized),
            (503, .serviceUnavailable),
            (502, .upstreamFailure),
            (500, .httpError(statusCode: 500)),
        ]

        let service = makeService(cacheDir: tempDir)
        for (statusCode, expectedError) in cases {
            let ride = makeSampleRide(syncStatus: .synced)
            AnalysisMockHTTPStore.shared.reset { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: statusCode,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data("{\"detail\":\"error\"}".utf8))
            }

            await #expect(throws: expectedError) {
                _ = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
            }
        }

        let failingSync = AnalysisStubSyncService(shouldSucceedUpload: false)
        let serviceWithFailingSync = makeService(cacheDir: tempDir, syncService: failingSync)
        let missingRide = makeSampleRide(syncStatus: .synced)
        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 404,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data("{\"detail\":\"Ride not found\"}".utf8))
        }
        await #expect(throws: RideAnalysisError.rideNotFound) {
            _ = try await serviceWithFailingSync.fetchAnalysis(for: missingRide, settings: baseSettings, forceRefresh: false)
        }
    }

    @Test("刚结束不足 210 秒的新骑行自动延后后台预热，满 210 秒后正常预热")
    @MainActor
    func prefetchDefersRecentlyFinishedRidesWithinRecoveryWindow() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let now = Date(timeIntervalSince1970: 1_795_900_000)
        let freshRide = makeSampleRide(
            startDate: now.addingTimeInterval(-1860),
            updatedAt: now.addingTimeInterval(-60), // 结束仅 60s (< 210s)
            syncStatus: .synced
        )
        let matureRide = makeSampleRide(
            startDate: now.addingTimeInterval(-3600),
            updatedAt: now.addingTimeInterval(-240), // 结束 240s (>= 210s)
            syncStatus: .synced
        )

        let updatedAtByID = [
            freshRide.id.uuidString: freshRide.updatedAt,
            matureRide.id.uuidString: matureRide.updatedAt,
        ]
        AnalysisMockHTTPStore.shared.reset { request in
            let components = request.url!.pathComponents
            let idStr = components.count >= 2 ? components[components.count - 2] : ""
            let rid = UUID(uuidString: idStr) ?? UUID()
            let data = try makeReportV4JSONData(
                rideID: rid,
                rideUpdatedAt: updatedAtByID[rid.uuidString] ?? now,
                tag: "已满窗预热"
            )
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, data)
        }

        let service = makeService(cacheDir: tempDir, nowProvider: { now })
        await service.prefetchRecentReports(for: [freshRide, matureRide], settings: baseSettings)

        let requests = AnalysisMockHTTPStore.shared.recordedRequests()
        #expect(requests.count == 1)
        #expect(requests[0].url?.path.contains(matureRide.id.uuidString) == true)
        #expect(service.cachedReportIfAvailable(for: matureRide) != nil)
        #expect(service.cachedReportIfAvailable(for: freshRide) == nil)
    }

    @Test("3 分钟恢复心率就绪或用户心率基线变更时缓存自动失效重算，无恢复参数的读取不降级完整报告")
    @MainActor
    func cacheInvalidatesWhenRecoveryHeartRateArrivesOrHRBaselineChanges() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_795_800_000)
        let ride = makeSampleRide(id: rideID, updatedAt: updatedAt, syncStatus: .synced)

        // 1. 先在恢复心率未就绪时拉取一次（rec=none）
        let noRecoveryData = try makeReportV4JSONData(
            rideID: rideID,
            rideUpdatedAt: updatedAt,
            tag: "无恢复初版"
        )
        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, noRecoveryData)
        }

        let service = makeService(cacheDir: tempDir)
        let first = try await service.fetchAnalysis(
            for: ride,
            settings: baseSettings,
            forceRefresh: false,
            postWorkoutRecovery: nil
        )
        #expect(first.tag == "无恢复初版")
        #expect(first.contextFingerprint == "mhr=188|rhr=56|rec=none")

        // 2. 3 分钟后恢复心率就绪 -> 缓存失效并携带 recovery_drop_1m 自动重算
        let recovery = try #require(
            PostWorkoutHeartRateRecovery.build(
                endDate: ride.endDate,
                rawSamples: [
                    (ride.endDate.addingTimeInterval(5), 140),
                    (ride.endDate.addingTimeInterval(60), 116),
                    (ride.endDate.addingTimeInterval(175), 108),
                ],
                officialOneMinuteDropBpm: 24
            )
        )
        let withRecoveryData = try makeReportV4JSONData(
            rideID: rideID,
            rideUpdatedAt: updatedAt,
            tag: "含恢复心率完整版"
        )
        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, withRecoveryData)
        }

        let second = try await service.fetchAnalysis(
            for: ride,
            settings: baseSettings,
            forceRefresh: false,
            postWorkoutRecovery: recovery
        )
        #expect(second.tag == "含恢复心率完整版")
        #expect(second.contextFingerprint == "mhr=188|rhr=56|rec=d24-s140-e108")
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().count == 1)

        // 3. 随后不传 recovery 的离线/预热读取不应降级已含恢复心率的完整报告（0 次网络请求）
        AnalysisMockHTTPStore.shared.reset { _ in
            throw URLError(.notConnectedToInternet)
        }
        let preserved = try await service.fetchAnalysis(
            for: ride,
            settings: baseSettings,
            forceRefresh: false,
            postWorkoutRecovery: nil
        )
        #expect(preserved.tag == "含恢复心率完整版")
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().isEmpty)

        // 4. 用户修改最大/静息心率基线后 -> 缓存失效并触发重算
        var updatedSettings = baseSettings
        updatedSettings.maxHeartRate = 196
        updatedSettings.restingHeartRate = 50
        let baselineUpdatedData = try makeReportV4JSONData(
            rideID: rideID,
            rideUpdatedAt: updatedAt,
            tag: "新心率基线重算版"
        )
        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, baselineUpdatedData)
        }

        let third = try await service.fetchAnalysis(
            for: ride,
            settings: updatedSettings,
            forceRefresh: false,
            postWorkoutRecovery: recovery
        )
        #expect(third.tag == "新心率基线重算版")
        #expect(third.contextFingerprint == "mhr=196|rhr=50|rec=d24-s140-e108")
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().count == 1)
    }

    @Test("同步读取接口仅命中 Mutex 内存缓存不触碰主线程磁盘 I/O，异步水合后才命中内存")
    @MainActor
    func syncCacheReadNeverTouchesDiskUntilAsyncHydration() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let userID = "u_memonly0001"
        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_795_810_000)
        let ride = makeSampleRide(id: rideID, updatedAt: updatedAt, syncStatus: .synced)

        // 直接将有效报告写入磁盘缓存，但不经过 RideAnalysisService 内存缓存
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let diskReport = RideAnalysisReport(
            rideID: rideID,
            userID: userID,
            schemaVersion: 4,
            tag: "磁盘待水合报告",
            tagTone: .green,
            summary: "仅存于磁盘缓存的测试报告。",
            highlights: ["配速与路况：要点一。", "心肺与恢复：要点二。", "近期趋势：要点三。"],
            advice: "保持稳定踏频。",
            visual: RideAnalysisVisual(quickStats: []),
            rideUpdatedAt: updatedAt,
            generatedAt: updatedAt,
            model: "glm-4.7-flash",
            contextFingerprint: RideAnalysisContextFingerprint(settings: baseSettings).rawValue
        )
        try await cacheStore.save(diskReport, for: userID)

        // 新建空内存服务实例：同步读取绝不触碰主线程磁盘 I/O，应返回 nil
        let freshService = makeService(
            cacheDir: tempDir,
            identityStore: AnalysisStubIdentityStore(userID: userID)
        )
        #expect(freshService.cachedReportIfAvailable(for: ride) == nil)
        #expect(freshService.memoryCachedReportIfAvailable(for: ride) == nil)

        // 通过后台 actor 异步水合后，报告加载成功并写入内存缓存，后续同步命中 0 延迟
        let hydrated = await freshService.loadCachedReport(
            for: ride,
            settings: baseSettings,
            postWorkoutRecovery: nil
        )
        #expect(hydrated?.tag == "磁盘待水合报告")
        #expect(freshService.cachedReportIfAvailable(for: ride)?.tag == "磁盘待水合报告")
        #expect(freshService.memoryCachedReportIfAvailable(for: ride)?.tag == "磁盘待水合报告")
    }

    // MARK: - Batch B 回归测试

    @Test("prefetchRecentReports 预热携带真实恢复心率，进入详情页直接命中缓存零二次 LLM 请求")
    @MainActor
    func prefetchRecentReportsAttachesRealPostWorkoutHeartRateRecoveryAndMatchesDetailCache() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let rideEnd = now.addingTimeInterval(-600) // 已超过 210s 缓冲期
        let ride = makeSampleRide(startDate: rideEnd.addingTimeInterval(-3600), updatedAt: rideEnd)
        let userID = "u_prefetchrec1"

        let realRecovery = PostWorkoutHeartRateRecovery(
            workoutEndDate: rideEnd,
            samples: [
                PostWorkoutHeartRateSample(timestamp: rideEnd, offsetSeconds: 0, bpm: 146),
                PostWorkoutHeartRateSample(timestamp: rideEnd.addingTimeInterval(60), offsetSeconds: 60, bpm: 120),
                PostWorkoutHeartRateSample(timestamp: rideEnd.addingTimeInterval(180), offsetSeconds: 180, bpm: 104),
            ],
            startHeartRate: 146,
            endHeartRate: 104,
            peakHeartRate: 146,
            oneMinuteDropBpm: 26,
            isOfficialOneMinuteMetric: true
        )
        let expectedFP = RideAnalysisContextFingerprint(
            settings: baseSettings,
            postWorkoutRecovery: realRecovery
        )
        #expect(expectedFP.rawValue == "mhr=188|rhr=56|rec=d26-s146-e104")

        let fetcher = StubPostWorkoutHeartRateFetcher { queriedEndDate in
            abs(queriedEndDate.timeIntervalSince(rideEnd)) < 1.0 ? realRecovery : nil
        }

        let service = makeService(
            cacheDir: tempDir,
            identityStore: AnalysisStubIdentityStore(userID: userID),
            postWorkoutHeartRateFetcher: fetcher,
            nowProvider: { now }
        )

        let responseData = try makeReportV4JSONData(
            rideID: ride.id,
            userID: userID,
            rideUpdatedAt: ride.updatedAt,
            tag: "含恢复心率预热报告",
            contextFingerprint: expectedFP.rawValue
        )
        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, responseData)
        }

        await service.prefetchRecentReports(for: [ride], settings: baseSettings)

        let prefetchRequests = AnalysisMockHTTPStore.shared.recordedRequests()
        #expect(prefetchRequests.count == 1)
        let queryItems = URLComponents(url: try #require(prefetchRequests.first?.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        let queryMap = Dictionary(uniqueKeysWithValues: queryItems.compactMap { item in item.value.map { (item.name, $0) } })
        #expect(queryMap["recovery_drop_1m"] == "26")
        #expect(queryMap["recovery_start_hr"] == "146")
        #expect(queryMap["recovery_end_hr"] == "104")

        // 随后详情页携带同一真实恢复心率拉取：应直接命中本地缓存，不再发任何网络请求
        let detailReport = try await service.fetchAnalysis(
            for: ride,
            settings: baseSettings,
            forceRefresh: false,
            postWorkoutRecovery: realRecovery
        )
        #expect(detailReport.tag == "含恢复心率预热报告")
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().count == 1)

        AnalysisMockHTTPStore.shared.clear()
    }

    @Test("极端手动静息/最大心率与越界恢复心率在双端指纹夹逼口径完全一致，杜绝缓存死循环")
    @MainActor
    func contextFingerprintClampsExtremeHeartRatesAndMatchesBackendWithoutCacheLoop() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 极端静息心率（35 < 38 与 103 > 85）均应与后端 _sanitize_profile_inputs 一致夹逼为 65
        var lowRestSettings = baseSettings
        lowRestSettings.maxHeartRate = 190
        lowRestSettings.restingHeartRate = 35
        #expect(RideAnalysisContextFingerprint(settings: lowRestSettings).rawValue == "mhr=190|rhr=65|rec=none")

        var highRestSettings = baseSettings
        highRestSettings.maxHeartRate = 190
        highRestSettings.restingHeartRate = 103
        #expect(RideAnalysisContextFingerprint(settings: highRestSettings).rawValue == "mhr=190|rhr=65|rec=none")

        // 极端高最大心率（250 > 230）回退至默认 190
        var extremeMaxSettings = baseSettings
        extremeMaxSettings.maxHeartRate = 250
        extremeMaxSettings.restingHeartRate = 55
        #expect(RideAnalysisContextFingerprint(settings: extremeMaxSettings).rawValue == "mhr=190|rhr=55|rec=none")

        // 恢复心率样本值越出后端有效范围（start=25 < 30, end=245 > 240, drop=nil）-> 归一化为 rec=none
        let invalidRecovery = PostWorkoutHeartRateRecovery(
            workoutEndDate: Date(),
            samples: [],
            startHeartRate: 25,
            endHeartRate: 245,
            peakHeartRate: 245,
            oneMinuteDropBpm: nil,
            isOfficialOneMinuteMetric: false
        )
        #expect(
            RideAnalysisContextFingerprint(settings: lowRestSettings, postWorkoutRecovery: invalidRecovery).rawValue
                == "mhr=190|rhr=65|rec=none"
        )

        // 端到端验证：后端返回夹逼后的 mhr=190|rhr=65|rec=none 后，二次打开详情页直接命中缓存
        let userID = "u_clampfp00001"
        let ride = makeSampleRide()
        let service = makeService(
            cacheDir: tempDir,
            identityStore: AnalysisStubIdentityStore(userID: userID)
        )
        let backendData = try makeReportV4JSONData(
            rideID: ride.id,
            userID: userID,
            rideUpdatedAt: ride.updatedAt,
            tag: "夹逼指纹报告",
            contextFingerprint: "mhr=190|rhr=65|rec=none"
        )
        AnalysisMockHTTPStore.shared.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, backendData)
        }

        let first = try await service.fetchAnalysis(for: ride, settings: lowRestSettings, forceRefresh: false)
        #expect(first.tag == "夹逼指纹报告")
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().count == 1)

        // 验证请求参数也发送规范化后的 rest_hr=65
        let reqURL = try #require(AnalysisMockHTTPStore.shared.recordedRequests().first?.url)
        let qItems = URLComponents(url: reqURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(qItems.first(where: { $0.name == "rest_hr" })?.value == "65")

        // 二次请求直接命中缓存（总网络请求仍为 1）
        let second = try await service.fetchAnalysis(for: ride, settings: lowRestSettings, forceRefresh: false)
        #expect(second.tag == "夹逼指纹报告")
        #expect(AnalysisMockHTTPStore.shared.recordedRequests().count == 1)

        AnalysisMockHTTPStore.shared.clear()
    }

    // MARK: - AI v4 契约解码、旧缓存淘汰、内存跨号隔离与微可视化纯逻辑测试

    @Test("v4 完整 JSON 解码、缺省可选字段向后容错，且 stamped / withRideUpdatedAt 完整保留 v4 字段")
    func decodesFullV4ContractAndPreservesFieldsAcrossMutations() throws {
        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_796_100_000)
        let fullData = try makeReportV4JSONData(
            rideID: rideID,
            userID: "u_v4decode0001",
            rideUpdatedAt: updatedAt,
            includeCadenceVisual: true
        )
        let decoded = try RideAnalysisDateCoding.makeDecoder().decode(RideAnalysisReport.self, from: fullData)

        #expect(decoded.schemaVersion == 4)
        #expect(decoded.insights.count == 3)
        #expect(decoded.insights[0].category == "配速与路况")
        #expect(decoded.insights[0].headline == "后半程提速且心率稳定")
        #expect(decoded.insights[0].metric == "+0.8 km/h")
        #expect(decoded.insights[0].metricLabel == "后半程提速")
        #expect(decoded.insights[0].tone == .green)

        let target = try #require(decoded.nextRideTarget)
        #expect(target.title == "下次骑行目标")
        #expect(target.target == "保持 82–90 RPM 连续稳态巡航 45 分钟")
        #expect(target.tone == .orange)

        let intensity = try #require(decoded.visual.intensityBreakdown)
        #expect(intensity.recoveryMinutes == 4.2)
        #expect(intensity.aerobicMinutes == 29.1)
        #expect(intensity.tempoMinutes == 14.6)
        #expect(intensity.anaerobicMinutes == 4.1)

        let pace = try #require(decoded.visual.paceComparison)
        #expect(pace.firstHalfHrBpm == 146.0)
        #expect(pace.secondHalfHrBpm == 150.0)
        #expect(pace.speedDiffPct == 2.9)

        #expect(decoded.visual.baselineDeltas.count == 3)
        #expect(decoded.visual.baselineDeltas[0].direction == .positive)
        #expect(decoded.visual.baselineDeltas[2].direction == .negative)
        #expect(decoded.visual.baselineDeltas[2].valueText == "-4 次/分")

        let cadence = try #require(decoded.visual.cadenceVisual)
        #expect(cadence.avgRpm == 84)
        #expect(cadence.maxRpm == 102)
        #expect(cadence.coastingPct == 11.5)
        #expect(cadence.lowHeavyPct == 14.0)
        #expect(cadence.efficientPct == 74.0)
        #expect(cadence.highPct == 12.0)

        // stamped 与 withRideUpdatedAt 必须完整保留 insights、nextRideTarget 与 visual
        let stamped = decoded.stamped(userID: "u_v4stamped002", contextFingerprint: "mhr=190|rhr=55|rec=none")
        #expect(stamped.userID == "u_v4stamped002")
        #expect(stamped.insights == decoded.insights)
        #expect(stamped.nextRideTarget == decoded.nextRideTarget)
        #expect(stamped.visual == decoded.visual)

        let reboundDate = updatedAt.addingTimeInterval(90)
        let rebound = stamped.withRideUpdatedAt(reboundDate)
        #expect(rebound.matches(rideUpdatedAt: reboundDate))
        #expect(rebound.insights == decoded.insights)
        #expect(rebound.nextRideTarget == decoded.nextRideTarget)

        // 缺省可选字段（兼容 v3 精简 JSON）仍可无报错解码
        let minimalJSON = """
        {
            "rideId": "\(rideID.uuidString)",
            "userId": "u_v4decode0001",
            "schemaVersion": 4,
            "tag": "轻松巡航",
            "summary": "简短总结。",
            "highlights": ["配速：均匀"],
            "advice": "继续保持。",
            "visual": {
                "quick_stats": [{"label": "负荷", "value": "轻松", "tone": "blue"}]
            },
            "rideUpdatedAt": "\(RideAnalysisReport.canonicalSecondStamp(updatedAt))",
            "generatedAt": "\(RideAnalysisReport.canonicalSecondStamp(updatedAt))",
            "model": "glm-4.7-flash"
        }
        """.data(using: .utf8)!
        let minimalDecoded = try RideAnalysisDateCoding.makeDecoder().decode(RideAnalysisReport.self, from: minimalJSON)
        #expect(minimalDecoded.insights.isEmpty)
        #expect(minimalDecoded.nextRideTarget == nil)
        #expect(minimalDecoded.visual.baselineDeltas.isEmpty)
        #expect(minimalDecoded.visual.cadenceVisual == nil)
    }

    @Test("跨 userID 同 rideID 内存缓存 100% 隔离不串读，且单用户清理互不影响")
    @MainActor
    func memoryCacheIsolatesIdenticalRideIDAcrossUsersWithoutDiskRead() async throws {
        let tempDir = try makeTempDirectory()
        defer {
            AnalysisMockHTTPStore.shared.clear()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let sharedRideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_796_200_000)
        let ride = makeSampleRide(id: sharedRideID, updatedAt: updatedAt, syncStatus: .synced)

        let userA = "u_memisoalpha1"
        let userB = "u_memisobravo2"
        let dataA = try makeReportV4JSONData(rideID: sharedRideID, userID: userA, rideUpdatedAt: updatedAt, tag: "内存用户A")
        let dataB = try makeReportV4JSONData(rideID: sharedRideID, userID: userB, rideUpdatedAt: updatedAt, tag: "内存用户B", tagTone: "orange")

        let identityStore = AnalysisStubIdentityStore(userID: userA)
        let service = makeService(cacheDir: tempDir, identityStore: identityStore)

        AnalysisMockHTTPStore.shared.reset { request in
            let uid = request.value(forHTTPHeaderField: "X-User-Id")
            let data = uid == userB ? dataB : dataA
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, data)
        }

        // 1. 分别拉取 A 与 B 的同 rideID 报告，使两位用户的报告同时驻留内存缓存
        _ = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(identityStore.importUserID(userB))
        _ = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)

        // 2. 删除全部磁盘缓存文件并断网，证明后续命中 100% 来自内存缓存
        try? FileManager.default.removeItem(at: tempDir)
        AnalysisMockHTTPStore.shared.reset { _ in throw URLError(.notConnectedToInternet) }

        #expect(service.memoryCachedReportIfAvailable(for: ride)?.tag == "内存用户B")
        #expect(service.memoryCachedReportIfAvailable(for: ride)?.userID == userB)

        #expect(identityStore.importUserID(userA))
        #expect(service.memoryCachedReportIfAvailable(for: ride)?.tag == "内存用户A")
        #expect(service.memoryCachedReportIfAvailable(for: ride)?.userID == userA)

        // 3. 清理用户 B 的缓存，用户 A 内存缓存丝毫不受影响
        await service.clearCachedReports(forUserID: userB)
        #expect(service.memoryCachedReportIfAvailable(for: ride)?.tag == "内存用户A")
        #expect(identityStore.importUserID(userB))
        #expect(service.memoryCachedReportIfAvailable(for: ride) == nil)
    }

    @Test("微可视化纯几何助手正确归一化双向零轴基线、前后半程速度条、强度四段与踏频三档比例")
    func visualGeometryNormalizesMicroVisualProportionsCleanly() throws {
        // 1. 双向零轴基线比例与量程
        let deltas = [
            RideAnalysisBaselineDelta(label: "距离", valueText: "+40%", deltaPct: 40.0, direction: .positive, tone: .green),
            RideAnalysisBaselineDelta(label: "均速", valueText: "+10%", deltaPct: 10.0, direction: .positive, tone: .green),
            RideAnalysisBaselineDelta(label: "心率", valueText: "-2 次/分", deltaPct: -1.5, direction: .negative, tone: .blue),
        ]
        let ref = RideAnalysisVisualGeometry.baselineScaleReference(for: deltas)
        #expect(ref == 40.0)
        #expect(RideAnalysisVisualGeometry.baselineDeltaFillFraction(deltaPct: 40.0, scaleReferencePct: ref) == 1.0)
        #expect(abs(RideAnalysisVisualGeometry.baselineDeltaFillFraction(deltaPct: 10.0, scaleReferencePct: ref) - 0.25) < 0.0001)
        // 微小非零值保底 0.08 可见宽度，0 与 NaN 为 0
        #expect(RideAnalysisVisualGeometry.baselineDeltaFillFraction(deltaPct: -1.5, scaleReferencePct: ref) == 0.08)
        #expect(RideAnalysisVisualGeometry.baselineDeltaFillFraction(deltaPct: 0.0, scaleReferencePct: ref) == 0.0)
        #expect(RideAnalysisVisualGeometry.baselineDeltaFillFraction(deltaPct: .nan, scaleReferencePct: ref) == 0.0)
        // 小波动列表量程保底 25%
        let smallDeltas = [
            RideAnalysisBaselineDelta(label: "均速", valueText: "+5%", deltaPct: 5.0, direction: .neutral, tone: .neutral),
        ]
        #expect(RideAnalysisVisualGeometry.baselineScaleReference(for: smallDeltas) == 25.0)
        #expect(RideAnalysisVisualGeometry.resolvedBaselineDirection(for: smallDeltas[0]) == .positive)

        // 2. 前后半程速度对比条比例
        let paceBars = RideAnalysisVisualGeometry.paceComparisonBarFractions(firstHalfKmh: 25.0, secondHalfKmh: 28.0)
        #expect(paceBars.second == 1.0)
        #expect(abs(paceBars.first - (25.0 / 28.0)) < 0.0001)
        let extremePace = RideAnalysisVisualGeometry.paceComparisonBarFractions(firstHalfKmh: 2.0, secondHalfKmh: 40.0)
        #expect(extremePace.first == 0.18)
        #expect(extremePace.second == 1.0)
        let zeroPace = RideAnalysisVisualGeometry.paceComparisonBarFractions(firstHalfKmh: 0, secondHalfKmh: 0)
        #expect(zeroPace.first == 0 && zeroPace.second == 0)

        // 3. 强度 4 段比例归一化
        let breakdown = RideAnalysisIntensityBreakdown(recovery: 10, aerobic: 50, tempo: 30, anaerobic: 10)
        let segs = RideAnalysisVisualGeometry.intensitySegmentFractions(for: breakdown)
        #expect(abs(segs.recovery - 0.1) < 0.0001)
        #expect(abs(segs.aerobic - 0.5) < 0.0001)
        #expect(abs(segs.tempo - 0.3) < 0.0001)
        #expect(abs(segs.anaerobic - 0.1) < 0.0001)
        #expect(RideAnalysisVisualGeometry.formattedMinutesLabel(28.4) == "28分")
        #expect(RideAnalysisVisualGeometry.formattedMinutesLabel(0.4) == "<1分")
        #expect(RideAnalysisVisualGeometry.formattedMinutesLabel(0) == nil)

        // 4. 踏频三档区间归一化
        let cadence = RideAnalysisCadenceVisual(
            avgRpm: 82,
            maxRpm: 98,
            coastingPct: 12.0,
            lowHeavyPct: 20.0,
            efficientPct: 65.0,
            highPct: 15.0
        )
        let cadFracs = try #require(RideAnalysisVisualGeometry.cadenceZoneFractions(for: cadence))
        #expect(abs(cadFracs.lowHeavy - 0.20) < 0.0001)
        #expect(abs(cadFracs.efficient - 0.65) < 0.0001)
        #expect(abs(cadFracs.high - 0.15) < 0.0001)
        #expect(RideAnalysisVisualGeometry.cadenceZoneFractions(for: RideAnalysisCadenceVisual(avgRpm: 80)) == nil)
    }

    @Test("RideAnalysisContextFingerprint 无档位记录字符串 100% 不变，有档位时精准追加且不降级已缓存档位报告")
    func contextFingerprintPreservesLegacyStringAndHandlesDi2GearCompatibility() throws {
        var settings = RideSettings.default
        settings.maxHeartRate = 190
        settings.restingHeartRate = 55

        // 1. 无档位历史记录指纹与既有格式 100% 一致（绝不使历史 47 份 v4 报告失效）
        let legacyFP = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: nil,
            averageCadence: nil,
            maxCadence: nil,
            gearSummary: nil
        )
        #expect(legacyFP.rawValue == "mhr=190|rhr=55|rec=none")
        #expect(legacyFP.hasGear == false)
        #expect(legacyFP.gearToken == "none")

        // 2. 含 Di2 档位汇总时追加 |gear=s<shifts>-g<front>x<rear>
        let mostUsedCog = RideGearCogStat(
            frontGearIndex: nil,
            rearGearIndex: 7,
            frontTeeth: 52,
            rearTeeth: 17,
            gearRatio: 52.0 / 17.0,
            durationSeconds: 700,
            usagePercentage: 38.9,
            averageSpeedKmh: 30.6,
            averageCadenceRpm: 86
        )
        let gearSummary = RideGearUsageSummary(
            totalShifts: 42,
            frontShifts: 0,
            rearShifts: 42,
            isSingleChainring: true,
            frontTeethSummary: "52T",
            cassetteLabel: "52T · 11-34T",
            totalGearMovingSeconds: 1800,
            groups: [],
            mostUsedCog: mostUsedCog,
            weightedAverageRatio: 2.95
        )
        let gearFP = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: nil,
            averageCadence: 86,
            maxCadence: 102,
            gearSummary: gearSummary
        )
        #expect(gearFP.rawValue == "mhr=190|rhr=55|rec=none|cad=a86-m102|gear=s42-g52x17")
        #expect(gearFP.hasGear == true)
        #expect(RideAnalysisContextFingerprint(rawValue: gearFP.rawValue) == gearFP)

        // 3. 匹配兼容矩阵：
        // - 老缓存无 gear，当前有 gear -> 不匹配（触发自动刷新融合齿比分析）
        let cachedLegacyWithoutGear = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: nil,
            averageCadence: 86,
            maxCadence: 102,
            gearSummary: nil
        )
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: cachedLegacyWithoutGear.rawValue, expected: gearFP) == false)

        // - 缓存已有 gear，当前轨迹尚未加载完成（gearSummary == nil）-> 命中且绝不降级
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: gearFP.rawValue, expected: cachedLegacyWithoutGear) == true)

        // - 裁剪后换挡数变化 -> 精准失效重算
        let croppedGearSummary = RideGearUsageSummary(
            totalShifts: 18,
            frontShifts: 0,
            rearShifts: 18,
            isSingleChainring: true,
            frontTeethSummary: "52T",
            cassetteLabel: "52T · 11-34T",
            totalGearMovingSeconds: 900,
            groups: [],
            mostUsedCog: mostUsedCog,
            weightedAverageRatio: 3.06
        )
        let croppedGearFP = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: nil,
            averageCadence: 86,
            maxCadence: 102,
            gearSummary: croppedGearSummary
        )
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: gearFP.rawValue, expected: croppedGearFP) == false)
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: croppedGearFP.rawValue, expected: croppedGearFP) == true)
    }
}

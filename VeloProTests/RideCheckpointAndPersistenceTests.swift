//
//  RideCheckpointAndPersistenceTests.swift
//  VeloProTests
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import VeloPro

// MARK: - 专用测试替身

private actor TestLocationService: LocationTrackingServiceProtocol {
    private var continuation: AsyncStream<LocationTelemetrySample>.Continuation?
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func requestAuthorization() async -> Bool { true }

    func startTracking() async throws -> AsyncStream<LocationTelemetrySample> {
        startCount += 1
        let (stream, continuation) = AsyncStream.makeStream(of: LocationTelemetrySample.self)
        self.continuation = continuation
        return stream
    }

    func stopTracking() async {
        stopCount += 1
        continuation?.finish()
        continuation = nil
    }

    func emit(_ sample: LocationTelemetrySample) {
        continuation?.yield(sample)
    }
}

private actor TestAltimeterService: AltimeterServiceProtocol {
    nonisolated let isRelativeAltitudeAvailable: Bool

    init(isRelativeAltitudeAvailable: Bool = false) {
        self.isRelativeAltitudeAvailable = isRelativeAltitudeAvailable
    }

    func startUpdates() async throws -> AsyncStream<AltimeterSample> {
        AsyncStream { $0.finish() }
    }

    func stopUpdates() async {}
}

private actor TestWorkoutService: HeartRateWorkoutServiceProtocol {
    enum StubError: Error {
        case saveFailed
    }

    let recoveredWorkoutUUID: UUID?
    let shouldFailRecoveredSave: Bool
    private(set) var recoveredSaveCalls: [(startDate: Date, endDate: Date, distance: Double, calories: Double, routeCount: Int)] = []

    init(
        recoveredWorkoutUUID: UUID? = nil,
        shouldFailRecoveredSave: Bool = false
    ) {
        self.recoveredWorkoutUUID = recoveredWorkoutUUID
        self.shouldFailRecoveredSave = shouldFailRecoveredSave
    }

    func requestAuthorization() async throws -> Bool { true }

    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
        AsyncStream { $0.finish() }
    }

    func pauseWorkout() async throws {}
    func resumeWorkout() async throws {}

    func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID? {
        nil
    }

    func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        routeLocations: [CLLocation]
    ) async throws -> UUID? {
        recoveredSaveCalls.append((startDate, endDate, totalDistanceMeters, activeCaloriesKcal, routeLocations.count))
        if shouldFailRecoveredSave {
            throw StubError.saveFailed
        }
        return recoveredWorkoutUUID
    }

    func discardWorkout() async {}
}

private actor TestVoiceService: VoiceAnnouncementServiceProtocol {
    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {}
}

private actor TestLiveActivityService: RideLiveActivityServiceProtocol {
    func start(rideID: UUID, startDate: Date, initialState: RideActivityAttributes.ContentState) async {}
    func update(state: RideActivityAttributes.ContentState, timestamp: Date, force: Bool) async {}
    func end(finalState: RideActivityAttributes.ContentState?) async {}
}

private nonisolated final class TestSyncService: RideSyncServiceProtocol, Sendable {
    func checkHealth(settings: RideSettings) async -> RideSyncHealthStatus { .healthy }
    func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt {
        RideSyncReceipt(serverId: payload.id.uuidString, syncedAt: Date())
    }
    @MainActor func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool { true }
    @MainActor func syncAll(modelContext: ModelContext, settings: RideSettings) async throws -> RideSyncSummary {
        RideSyncSummary(uploadedCount: 0, downloadedCount: 0, failedCount: 0)
    }
    @MainActor func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint] { [] }
    func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool { true }
    func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool { true }
}

private actor SlowTrackFileStore: TrackFileStoreProtocol {
    private(set) var saveCallCount = 0
    private(set) var savedTracks: [UUID: [TrackPoint]] = [:]
    private let delay: Duration

    init(delay: Duration = .milliseconds(120)) {
        self.delay = delay
    }

    nonisolated func relativePath(for rideID: UUID) -> String {
        "VeloPro/Tracks/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        URL(filePath: "/tmp/\(relativePath)")
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        saveCallCount += 1
        try await Task.sleep(for: delay)
        savedTracks[rideID] = points
        return relativePath(for: rideID)
    }

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] {
        guard let matched = savedTracks.first(where: { self.relativePath(for: $0.key) == relativePath }) else {
            throw TrackStorageError.fileNotFound(relativePath)
        }
        return matched.value
    }

    func deleteTrackFile(relativePath: String) async throws {}
}

private final class MutableCheckpointTestClock: @unchecked Sendable {
    var currentDate: Date

    init(_ initialDate: Date) {
        self.currentDate = initialDate
    }

    func advance(by seconds: TimeInterval) -> Date {
        currentDate = currentDate.addingTimeInterval(seconds)
        return currentDate
    }
}

@Suite("断点恢复、增量纠偏、小数秒存储与保存防重测试")
struct RideCheckpointAndPersistenceTests {
    private func makeInMemoryModelContext() throws -> ModelContext {
        let schema = Schema([RideRecord.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return ModelContext(container)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. RideCheckpointStore 原子写入、读取与清理

    @Test("RideCheckpointStore 支持原子写入、读取与完成后清理")
    func checkpointStoreAtomicWriteLoadAndClear() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let store = RideCheckpointStore(fileURL: checkpointURL)

        let emptyLoad = try await store.loadCheckpoint()
        #expect(emptyLoad == nil)

        let startDate = Date(timeIntervalSince1970: 1_760_000_000.250)
        let checkpoint = RideCheckpoint(
            rideID: UUID(),
            startDate: startDate,
            savedAt: startDate.addingTimeInterval(30.5),
            state: .riding,
            trackPoints: [
                TrackPoint(
                    timestamp: startDate.addingTimeInterval(1.125),
                    latitude: 31.2304,
                    longitude: 121.4737,
                    altitude: 15.0,
                    horizontalAccuracy: 4.0,
                    speed: 7.5,
                    heartRate: 148,
                    estimatedPower: 185,
                    grade: 1.2,
                    distanceFromStart: 7.5
                )
            ],
            movingTime: 30,
            elapsedTime: 30,
            totalDistance: 225,
            totalElevationGain: 12,
            totalElevationLoss: 4,
            currentAltitude: 15.0,
            maxSpeed: 8.5,
            heartRateStats: HeartRateCheckpointStats(
                lastReceivedHeartRate: 148,
                lastHeartRateTimestamp: startDate.addingTimeInterval(1.125),
                maxHeartRate: 155,
                zoneSeconds: ["Z1": 10, "Z2": 20, "Z3": 0, "Z4": 0, "Z5": 0],
                effectiveDuration: 30,
                weightedHeartRateSum: 145 * 30,
                fallbackSampleSum: 145,
                fallbackSampleCount: 1
            ),
            powerStats: PowerCheckpointStats(
                maxPower: 220,
                totalMechanicalWorkJoules: 5400,
                activePowerDuration: 30,
                powerEstimatedCalories: 5.4,
                latestHealthKitCalories: nil,
                activeCalories: 5.4,
                hasActivePowerData: true,
                ridingElapsedClock: 30,
                lastHealthKitUpdateClock: nil,
                activeCaloriesAtLastHealthKitUpdate: 0,
                powerCaloriesAtLastHealthKitUpdate: 0
            ),
            settings: .default
        )

        try await store.saveCheckpoint(checkpoint)
        let loaded = try await store.loadCheckpoint()
        #expect(loaded != nil)
        #expect(loaded?.rideID == checkpoint.rideID)
        #expect(loaded?.trackPoints.count == 1)
        #expect(abs((loaded?.savedAt.timeIntervalSince(checkpoint.savedAt) ?? 99)) < 0.01)
        #expect(loaded?.isRecoverable == true)

        try await store.clearCheckpoint()
        let afterClear = try await store.loadCheckpoint()
        #expect(afterClear == nil)
        let trackLogURL = try await store.resolveTrackLogURL(for: checkpoint.rideID)
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: trackLogURL.path(percentEncoded: false)))
    }

    @Test("RideCheckpointStore 多次增量追加 JSONL 无重复且元数据文件始终保持轻量不内嵌轨迹点")
    func checkpointStoreIncrementalJSONLAppendsWithoutDuplicates() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let store = RideCheckpointStore(fileURL: checkpointURL)

        let rideID = UUID()
        let trackLogURL = try await store.resolveTrackLogURL(for: rideID)
        let startDate = Date(timeIntervalSince1970: 1_760_600_000.125)

        func makePoints(range: Range<Int>) -> [TrackPoint] {
            range.map { idx in
                TrackPoint(
                    timestamp: startDate.addingTimeInterval(Double(idx) + 0.25),
                    latitude: 31.2304 + Double(idx) * 0.00008,
                    longitude: 121.4737,
                    altitude: 12.0 + Double(idx) * 0.1,
                    horizontalAccuracy: 4.5,
                    speed: 7.5,
                    heartRate: 145 + (idx % 5),
                    estimatedPower: 180.0,
                    grade: 0.5,
                    distanceFromStart: Double(idx) * 7.5
                )
            }
        }

        func makeMetadata(count: Int, elapsed: TimeInterval) -> RideCheckpointMetadata {
            RideCheckpointMetadata(
                rideID: rideID,
                startDate: startDate,
                savedAt: startDate.addingTimeInterval(elapsed),
                state: .riding,
                trackPointCount: count,
                movingTime: elapsed,
                elapsedTime: elapsed,
                totalDistance: Double(count) * 7.5,
                totalElevationGain: 5.0,
                totalElevationLoss: 1.0,
                currentAltitude: 15.0,
                maxSpeed: 8.2,
                heartRateStats: HeartRateCheckpointStats(
                    lastReceivedHeartRate: 148,
                    lastHeartRateTimestamp: startDate.addingTimeInterval(elapsed),
                    maxHeartRate: 152,
                    zoneSeconds: ["Z1": 0, "Z2": elapsed, "Z3": 0, "Z4": 0, "Z5": 0],
                    effectiveDuration: elapsed,
                    weightedHeartRateSum: 148 * elapsed,
                    fallbackSampleSum: 148,
                    fallbackSampleCount: 1
                ),
                powerStats: PowerCheckpointStats(
                    maxPower: 220,
                    totalMechanicalWorkJoules: 180 * elapsed,
                    activePowerDuration: elapsed,
                    powerEstimatedCalories: 0.18 * elapsed,
                    latestHealthKitCalories: nil,
                    activeCalories: 0.18 * elapsed,
                    hasActivePowerData: true,
                    ridingElapsedClock: elapsed,
                    lastHealthKitUpdateClock: nil,
                    activeCaloriesAtLastHealthKitUpdate: 0,
                    powerCaloriesAtLastHealthKitUpdate: 0
                ),
                settings: .default
            )
        }

        let batch1 = makePoints(range: 0..<15)
        let batch2 = makePoints(range: 15..<30)
        let batch3 = makePoints(range: 30..<45)

        try await store.saveCheckpoint(metadata: makeMetadata(count: 15, elapsed: 15), appendingTrackPoints: batch1, resetTrackLog: true)
        try await store.saveCheckpoint(metadata: makeMetadata(count: 30, elapsed: 30), appendingTrackPoints: batch2, resetTrackLog: false)
        // 空增量（如暂停切换）不应重复写轨迹点
        try await store.saveCheckpoint(metadata: makeMetadata(count: 30, elapsed: 32), appendingTrackPoints: [], resetTrackLog: false)
        try await store.saveCheckpoint(metadata: makeMetadata(count: 45, elapsed: 45), appendingTrackPoints: batch3, resetTrackLog: false)

        // 元数据文件不含全量 trackPoints 且体积保持轻量（< 4 KB）
        let metadataData = try Data(contentsOf: checkpointURL)
        #expect(metadataData.count < 4096)
        let metadataText = try #require(String(data: metadataData, encoding: .utf8))
        #expect(!metadataText.contains("\"trackPoints\""))
        #expect(FileManager.default.fileExists(atPath: trackLogURL.path(percentEncoded: false)))

        let loaded = try #require(try await store.loadCheckpoint())
        #expect(loaded.rideID == rideID)
        #expect(loaded.trackPoints.count == 45)
        let expectedAll = batch1 + batch2 + batch3
        for idx in expectedAll.indices {
            #expect(abs(loaded.trackPoints[idx].timestamp.timeIntervalSince(expectedAll[idx].timestamp)) < 0.002)
            #expect(abs(loaded.trackPoints[idx].distanceFromStart - expectedAll[idx].distanceFromStart) < 1e-6)
        }

        try await store.clearCheckpoint()
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: trackLogURL.path(percentEncoded: false)))
    }

    @Test("ActiveRideTrack.jsonl 末尾存在崩溃截断脏行时安全忽略尾行并完整恢复前面全部轨迹点")
    func checkpointStoreToleratesCorruptedTrailingJSONLLine() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let store = RideCheckpointStore(fileURL: checkpointURL)

        let rideID = UUID()
        let trackLogURL = try await store.resolveTrackLogURL(for: rideID)
        let startDate = Date(timeIntervalSince1970: 1_760_700_000.5)
        let validPoints = (0..<5).map { idx in
            TrackPoint(
                timestamp: startDate.addingTimeInterval(Double(idx)),
                latitude: 31.2304 + Double(idx) * 0.0001,
                longitude: 121.4737,
                altitude: 18.0,
                horizontalAccuracy: 4.0,
                speed: 8.0,
                distanceFromStart: Double(idx) * 8.0
            )
        }

        let checkpoint = RideCheckpoint(
            rideID: rideID,
            startDate: startDate,
            savedAt: startDate.addingTimeInterval(5),
            state: .riding,
            trackPoints: validPoints,
            movingTime: 5,
            elapsedTime: 5,
            totalDistance: 32,
            totalElevationGain: 0,
            totalElevationLoss: 0,
            currentAltitude: 18,
            maxSpeed: 8.0,
            heartRateStats: HeartRateCheckpointStats(
                lastReceivedHeartRate: nil,
                lastHeartRateTimestamp: nil,
                maxHeartRate: nil,
                zoneSeconds: HeartRateZone.zeroRawDistribution,
                effectiveDuration: 0,
                weightedHeartRateSum: 0,
                fallbackSampleSum: 0,
                fallbackSampleCount: 0
            ),
            powerStats: PowerCheckpointStats(
                maxPower: 0,
                totalMechanicalWorkJoules: 0,
                activePowerDuration: 0,
                powerEstimatedCalories: 0,
                latestHealthKitCalories: nil,
                activeCalories: 0,
                hasActivePowerData: false,
                ridingElapsedClock: 5,
                lastHealthKitUpdateClock: nil,
                activeCaloriesAtLastHealthKitUpdate: 0,
                powerCaloriesAtLastHealthKitUpdate: 0
            ),
            settings: .default
        )
        try await store.saveCheckpoint(checkpoint)

        // 模拟杀进程/断电导致最后一行写入一半被截断（无换行符 + 半截 JSON）
        let corruptTail = Data("{\"timestamp\":\"2025-10-17T00:00:06.000Z\",\"latitude\":31.23".utf8)
        let handle = try FileHandle(forWritingTo: trackLogURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: corruptTail)
        try handle.close()

        let recovered = try #require(try await store.loadCheckpoint())
        #expect(recovered.rideID == rideID)
        #expect(recovered.trackPoints.count == 5)
        #expect(recovered.trackPoints.last?.distanceFromStart == 32.0)

        // 恢复后续写第 6 个点时应先自动修复脏尾行，确保 6 个点完整可读
        let sixthPoint = TrackPoint(
            timestamp: startDate.addingTimeInterval(6),
            latitude: 31.2310,
            longitude: 121.4737,
            altitude: 18.0,
            horizontalAccuracy: 4.0,
            speed: 8.0,
            distanceFromStart: 40.0
        )
        let updatedMeta = RideCheckpointMetadata(
            rideID: rideID,
            startDate: startDate,
            savedAt: startDate.addingTimeInterval(6),
            state: .riding,
            trackPointCount: 6,
            movingTime: 6,
            elapsedTime: 6,
            totalDistance: 40,
            totalElevationGain: 0,
            totalElevationLoss: 0,
            currentAltitude: 18,
            maxSpeed: 8.0,
            heartRateStats: checkpoint.heartRateStats,
            powerStats: checkpoint.powerStats,
            settings: .default
        )
        try await store.saveCheckpoint(metadata: updatedMeta, appendingTrackPoints: [sixthPoint], resetTrackLog: false)

        let reloaded = try #require(try await store.loadCheckpoint())
        #expect(reloaded.trackPoints.count == 6)
        #expect(reloaded.trackPoints.last?.distanceFromStart == 40.0)
    }

    @Test("向后兼容旧版内嵌全量 trackPoints 的 ActiveRideCheckpoint.json（无 JSONL 文件）")
    func checkpointStoreLoadsLegacyEmbeddedTrackPointsCheckpoint() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let store = RideCheckpointStore(fileURL: checkpointURL)

        let rideID = UUID()
        let trackLogURL = try await store.resolveTrackLogURL(for: rideID)
        let startDate = Date(timeIntervalSince1970: 1_760_800_000)
        let legacyPoints = [
            TrackPoint(
                timestamp: startDate,
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 10,
                horizontalAccuracy: 5,
                speed: 6.5,
                distanceFromStart: 0
            ),
            TrackPoint(
                timestamp: startDate.addingTimeInterval(10),
                latitude: 31.2310,
                longitude: 121.4737,
                altitude: 12,
                horizontalAccuracy: 5,
                speed: 6.5,
                distanceFromStart: 65
            ),
        ]
        let legacyCheckpoint = RideCheckpoint(
            rideID: rideID,
            startDate: startDate,
            savedAt: startDate.addingTimeInterval(10),
            state: .riding,
            trackPoints: legacyPoints,
            movingTime: 10,
            elapsedTime: 10,
            totalDistance: 65,
            totalElevationGain: 2,
            totalElevationLoss: 0,
            currentAltitude: 12,
            maxSpeed: 7.0,
            heartRateStats: HeartRateCheckpointStats(
                lastReceivedHeartRate: 142,
                lastHeartRateTimestamp: startDate.addingTimeInterval(10),
                maxHeartRate: 146,
                zoneSeconds: ["Z1": 0, "Z2": 10, "Z3": 0, "Z4": 0, "Z5": 0],
                effectiveDuration: 10,
                weightedHeartRateSum: 1420,
                fallbackSampleSum: 142,
                fallbackSampleCount: 1
            ),
            powerStats: PowerCheckpointStats(
                maxPower: 190,
                totalMechanicalWorkJoules: 1700,
                activePowerDuration: 10,
                powerEstimatedCalories: 1.7,
                latestHealthKitCalories: nil,
                activeCalories: 1.7,
                hasActivePowerData: true,
                ridingElapsedClock: 10,
                lastHealthKitUpdateClock: nil,
                activeCaloriesAtLastHealthKitUpdate: 0,
                powerCaloriesAtLastHealthKitUpdate: 0
            ),
            settings: .default
        )

        // 直接以旧版单文件 JSON 格式写入 ActiveRideCheckpoint.json（且不创建 ActiveRideTrack.jsonl）
        let legacyData = try TrackDateCoding.makeEncoder().encode(legacyCheckpoint)
        try legacyData.write(to: checkpointURL, options: [.atomic])
        #expect(!FileManager.default.fileExists(atPath: trackLogURL.path(percentEncoded: false)))

        let loaded = try #require(try await store.loadCheckpoint())
        #expect(loaded.rideID == rideID)
        #expect(loaded.trackPoints.count == 2)
        #expect(loaded.trackPoints[1].distanceFromStart == 65)

        // 恢复后再增量追加第 3 个点，应无缝迁移为 WAL 且保留前 2 个旧点
        let thirdPoint = TrackPoint(
            timestamp: startDate.addingTimeInterval(20),
            latitude: 31.2316,
            longitude: 121.4737,
            altitude: 14,
            horizontalAccuracy: 5,
            speed: 6.5,
            distanceFromStart: 130
        )
        let updatedMeta = RideCheckpointMetadata(
            rideID: rideID,
            startDate: startDate,
            savedAt: startDate.addingTimeInterval(20),
            state: .riding,
            trackPointCount: 3,
            movingTime: 20,
            elapsedTime: 20,
            totalDistance: 130,
            totalElevationGain: 4,
            totalElevationLoss: 0,
            currentAltitude: 14,
            maxSpeed: 7.0,
            heartRateStats: legacyCheckpoint.heartRateStats,
            powerStats: legacyCheckpoint.powerStats,
            settings: .default
        )
        try await store.saveCheckpoint(metadata: updatedMeta, appendingTrackPoints: [thirdPoint], resetTrackLog: false)

        let afterAppend = try #require(try await store.loadCheckpoint())
        #expect(afterAppend.trackPoints.count == 3)
        #expect(afterAppend.trackPoints[0].distanceFromStart == 0)
        #expect(afterAppend.trackPoints[2].distanceFromStart == 130)
        #expect(FileManager.default.fileExists(atPath: trackLogURL.path(percentEncoded: false)))
    }

    // MARK: - 2. CyclingSessionManager 每 15 秒断点落盘、模拟重启恢复与自动清理

    @Test("CyclingSessionManager 每 15 秒与暂停切换落盘断点，支持模拟重启热恢复并在保存后清理")
    @MainActor
    func sessionManagerCheckpointPeriodicSaveResumeAndCleanup() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let checkpointStore = RideCheckpointStore(fileURL: checkpointURL)
        let trackStore = RideTrackFileStore(baseDirectoryURL: tempDir)
        let clock = MutableCheckpointTestClock(Date(timeIntervalSince1970: 1_760_100_000))
        let locationService = TestLocationService()

        let manager1 = CyclingSessionManager(
            locationService: locationService,
            altimeterService: TestAltimeterService(),
            workoutService: TestWorkoutService(),
            voiceService: TestVoiceService(),
            liveActivityService: TestLiveActivityService(),
            trackStore: trackStore,
            checkpointStore: checkpointStore,
            syncService: TestSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        await manager1.startRide(settings: .default)
        let initialRideID = manager1.liveState.rideID

        // 注入定位点并推进 16 秒触发至少一次 15 秒周期断点落盘
        for sec in 1...16 {
            let tickTime = clock.advance(by: 1)
            let lat = 31.2304 + Double(sec) * (7.0 / 110_874.0)
            await locationService.emit(
                LocationTelemetrySample(
                    timestamp: tickTime,
                    latitude: lat,
                    longitude: 121.4737,
                    gpsAltitude: 20 + Double(sec) * 0.2,
                    horizontalAccuracy: 4.0,
                    verticalAccuracy: 5.0,
                    dopplerSpeed: 7.0
                )
            )
            await Task.yield()
            manager1.stepTick(at: tickTime)
        }
        await manager1.flushPendingEffects()

        // 验证 15 秒断点已落盘
        let savedAfter16s = try await checkpointStore.loadCheckpoint()
        #expect(savedAfter16s != nil)
        #expect(savedAfter16s?.rideID == initialRideID)
        #expect((savedAfter16s?.movingTime ?? 0) >= 15)
        #expect((savedAfter16s?.totalDistance ?? 0) > 50)
        #expect(!(savedAfter16s?.trackPoints.isEmpty ?? true))

        // 模拟 App 崩溃后冷启动：新建 CyclingSessionManager 实例检查断点并热恢复
        let locationService2 = TestLocationService()
        let manager2 = CyclingSessionManager(
            locationService: locationService2,
            altimeterService: TestAltimeterService(),
            workoutService: TestWorkoutService(),
            voiceService: TestVoiceService(),
            liveActivityService: TestLiveActivityService(),
            trackStore: trackStore,
            checkpointStore: checkpointStore,
            syncService: TestSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        let pending = await manager2.checkPendingCheckpoint()
        #expect(pending != nil)
        #expect(pending?.rideID == initialRideID)

        if let pending {
            await manager2.resumeFromCheckpoint(pending)
        }
        #expect(manager2.liveState.state == .riding)
        #expect(manager2.liveState.rideID == initialRideID)
        #expect(manager2.liveState.movingTime == pending?.movingTime)
        #expect(manager2.liveState.totalDistance == pending?.totalDistance)
        #expect(manager2.liveState.trackPoints.count == pending?.trackPoints.count)

        // 恢复后继续骑行 5 秒（持续输入有效移动定位）并结束保存
        for step in 1...5 {
            let nextTick = clock.advance(by: 1)
            let lat = 31.2304 + Double(16 + step) * (7.0 / 110_874.0)
            await locationService2.emit(
                LocationTelemetrySample(
                    timestamp: nextTick,
                    latitude: lat,
                    longitude: 121.4737,
                    gpsAltitude: 24.0,
                    horizontalAccuracy: 4.0,
                    verticalAccuracy: 5.0,
                    dopplerSpeed: 7.0
                )
            )
            await Task.yield()
            manager2.stepTick(at: nextTick)
        }
        let context = try makeInMemoryModelContext()
        let record = try await manager2.finishRide(modelContext: context, customTitle: "恢复后完成")
        #expect(record.id == initialRideID)
        #expect(record.movingTime >= 20)

        // 保存成功后断点文件应自动删除
        let afterFinish = try await checkpointStore.loadCheckpoint()
        #expect(afterFinish == nil)
    }

    @Test("finishFromCheckpoint 直接整理断点保存为 RideRecord 并清理断点文件")
    @MainActor
    func finishFromCheckpointSavesRecordAndClearsCheckpoint() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let checkpointStore = RideCheckpointStore(fileURL: checkpointURL)
        let trackStore = RideTrackFileStore(baseDirectoryURL: tempDir)

        let startDate = Date(timeIntervalSince1970: 1_760_200_000)
        let points = [
            TrackPoint(
                timestamp: startDate,
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 10,
                horizontalAccuracy: 5,
                speed: 6.0,
                distanceFromStart: 0
            ),
            TrackPoint(
                timestamp: startDate.addingTimeInterval(100),
                latitude: 31.2354,
                longitude: 121.4737,
                altitude: 18,
                horizontalAccuracy: 5,
                speed: 6.0,
                distanceFromStart: 600
            )
        ]

        let checkpoint = RideCheckpoint(
            rideID: UUID(),
            startDate: startDate,
            savedAt: startDate.addingTimeInterval(100),
            state: .riding,
            trackPoints: points,
            movingTime: 100,
            elapsedTime: 100,
            totalDistance: 600,
            totalElevationGain: 8,
            totalElevationLoss: 0,
            currentAltitude: 18,
            maxSpeed: 7.2,
            heartRateStats: HeartRateCheckpointStats(
                lastReceivedHeartRate: 150,
                lastHeartRateTimestamp: startDate.addingTimeInterval(100),
                maxHeartRate: 160,
                zoneSeconds: ["Z1": 0, "Z2": 60, "Z3": 40, "Z4": 0, "Z5": 0],
                effectiveDuration: 100,
                weightedHeartRateSum: 15000,
                fallbackSampleSum: 150,
                fallbackSampleCount: 1
            ),
            powerStats: PowerCheckpointStats(
                maxPower: 210,
                totalMechanicalWorkJoules: 16_000,
                activePowerDuration: 100,
                powerEstimatedCalories: 16,
                latestHealthKitCalories: nil,
                activeCalories: 16,
                hasActivePowerData: true,
                ridingElapsedClock: 100,
                lastHealthKitUpdateClock: nil,
                activeCaloriesAtLastHealthKitUpdate: 0,
                powerCaloriesAtLastHealthKitUpdate: 0
            ),
            settings: .default
        )
        try await checkpointStore.saveCheckpoint(checkpoint)

        let manager = CyclingSessionManager(
            locationService: TestLocationService(),
            altimeterService: TestAltimeterService(),
            workoutService: TestWorkoutService(),
            voiceService: TestVoiceService(),
            liveActivityService: TestLiveActivityService(),
            trackStore: trackStore,
            checkpointStore: checkpointStore,
            syncService: TestSyncService(),
            nowProvider: { startDate.addingTimeInterval(120) },
            autoStartTickLoop: false
        )

        let context = try makeInMemoryModelContext()
        let record = try await manager.finishFromCheckpoint(checkpoint, modelContext: context, customTitle: "断点直存")

        #expect(record.id == checkpoint.rideID)
        #expect(record.title == "断点直存")
        #expect(record.totalDistance == 600)
        #expect(record.movingTime == 100)
        #expect(abs(record.averageMovingSpeed - 6.0) < 1e-9)
        #expect(record.trackPointCount == 2)

        let remaining = try await checkpointStore.loadCheckpoint()
        #expect(remaining == nil)
    }

    @Test("finishFromCheckpoint 写入 HealthKit 并回写 healthKitWorkoutUUID，HealthKit 失败时降级绝不阻塞本地保存")
    @MainActor
    func finishFromCheckpointSavesHealthKitWorkoutUUIDAndDegradesGracefullyOnError() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let checkpointStore = RideCheckpointStore(fileURL: checkpointURL)
        let trackStore = RideTrackFileStore(baseDirectoryURL: tempDir)
        let startDate = Date(timeIntervalSince1970: 1_760_250_000)

        let points: [TrackPoint] = (0..<3).map { idx -> TrackPoint in
            let offsetSeconds = Double(idx * 30)
            let lat = 31.2304 + Double(idx) * 0.002
            let alt = 12.0 + Double(idx)
            let dist = Double(idx * 210)
            return TrackPoint(
                timestamp: startDate.addingTimeInterval(offsetSeconds),
                latitude: lat,
                longitude: 121.4737,
                altitude: alt,
                horizontalAccuracy: 5.0,
                speed: 7.0,
                distanceFromStart: dist
            )
        }

        let makeCP: (UUID) -> RideCheckpoint = { rid in
            RideCheckpoint(
                rideID: rid,
                startDate: startDate,
                savedAt: startDate.addingTimeInterval(60),
                state: .riding,
                trackPoints: points,
                movingTime: 60,
                elapsedTime: 60,
                totalDistance: 420,
                totalElevationGain: 2,
                totalElevationLoss: 0,
                currentAltitude: 14,
                maxSpeed: 7.5,
                heartRateStats: HeartRateCheckpointStats(
                    lastReceivedHeartRate: 145,
                    lastHeartRateTimestamp: startDate.addingTimeInterval(60),
                    maxHeartRate: 150,
                    zoneSeconds: ["Z1": 0, "Z2": 60, "Z3": 0, "Z4": 0, "Z5": 0],
                    effectiveDuration: 60,
                    weightedHeartRateSum: 8700,
                    fallbackSampleSum: 145,
                    fallbackSampleCount: 1
                ),
                powerStats: PowerCheckpointStats(
                    maxPower: 200,
                    totalMechanicalWorkJoules: 11_000,
                    activePowerDuration: 60,
                    powerEstimatedCalories: 11,
                    latestHealthKitCalories: nil,
                    activeCalories: 11,
                    hasActivePowerData: true,
                    ridingElapsedClock: 60,
                    lastHealthKitUpdateClock: nil,
                    activeCaloriesAtLastHealthKitUpdate: 0,
                    powerCaloriesAtLastHealthKitUpdate: 0
                ),
                settings: .default
            )
        }

        // 场景 A：HealthKit 可用且写入成功 -> 回写 healthKitWorkoutUUID
        let expectedHKUUID = UUID()
        let okWorkoutService = TestWorkoutService(recoveredWorkoutUUID: expectedHKUUID)
        let managerOK = CyclingSessionManager(
            locationService: TestLocationService(),
            altimeterService: TestAltimeterService(),
            workoutService: okWorkoutService,
            voiceService: TestVoiceService(),
            liveActivityService: TestLiveActivityService(),
            trackStore: trackStore,
            checkpointStore: checkpointStore,
            syncService: TestSyncService(),
            nowProvider: { startDate.addingTimeInterval(90) },
            autoStartTickLoop: false
        )
        let cp1 = makeCP(UUID())
        try await checkpointStore.saveCheckpoint(cp1)
        let context1 = try makeInMemoryModelContext()
        let saved1 = try await managerOK.finishFromCheckpoint(cp1, modelContext: context1, customTitle: "断点健康写入")
        #expect(saved1.healthKitWorkoutUUID == expectedHKUUID)
        let callsOK = await okWorkoutService.recoveredSaveCalls
        #expect(callsOK.count == 1)
        #expect(callsOK[0].routeCount == 3)
        #expect(callsOK[0].distance == 420)

        // 场景 B：HealthKit 写入抛错 -> 降级不阻塞本地保存，healthKitWorkoutUUID 为 nil 且断点已清
        let failingWorkoutService = TestWorkoutService(shouldFailRecoveredSave: true)
        let managerFail = CyclingSessionManager(
            locationService: TestLocationService(),
            altimeterService: TestAltimeterService(),
            workoutService: failingWorkoutService,
            voiceService: TestVoiceService(),
            liveActivityService: TestLiveActivityService(),
            trackStore: trackStore,
            checkpointStore: checkpointStore,
            syncService: TestSyncService(),
            nowProvider: { startDate.addingTimeInterval(95) },
            autoStartTickLoop: false
        )
        let cp2 = makeCP(UUID())
        try await checkpointStore.saveCheckpoint(cp2)
        let context2 = try makeInMemoryModelContext()
        let saved2 = try await managerFail.finishFromCheckpoint(cp2, modelContext: context2, customTitle: "断点降级直存")
        #expect(saved2.id == cp2.rideID)
        #expect(saved2.healthKitWorkoutUUID == nil)
        #expect(saved2.trackPointCount == 3)
        #expect(try await checkpointStore.loadCheckpoint() == nil)
    }

    // MARK: - 3. IncrementalDisplayRouteBuffer 增量纠偏与长数组抽稀

    @Test("IncrementalDisplayRouteBuffer 增量追加结果与全量纠偏平滑完全一致且长数组抽稀稳定")
    func incrementalDisplayRouteBufferMatchesFullAndCompactsLongRoutes() {
        let baseDate = Date(timeIntervalSince1970: 1_760_300_000)
        var points: [TrackPoint] = []
        for i in 0..<40 {
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(i)),
                    latitude: 31.2304 + Double(i) * 0.00012,
                    longitude: 121.4737 + sin(Double(i) * 0.2) * 0.0001,
                    altitude: 15,
                    horizontalAccuracy: 4,
                    speed: 7.5,
                    distanceFromStart: Double(i) * 10
                )
            )
        }

        var buffer = IncrementalDisplayRouteBuffer(maxRenderedPoints: 3_000)
        var incrementalOutput: [CLLocationCoordinate2D] = []
        for count in 1...points.count {
            incrementalOutput = buffer.update(with: Array(points.prefix(count)))
        }

        let fullConverted = points.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) }
        let fullExpected = RouteSmoothing.smooth(fullConverted)

        #expect(incrementalOutput.count == fullExpected.count)
        for index in fullExpected.indices {
            #expect(abs(incrementalOutput[index].latitude - fullExpected[index].latitude) < 1e-12)
            #expect(abs(incrementalOutput[index].longitude - fullExpected[index].longitude) < 1e-12)
        }

        // 长数组抽稀稳定性测试（5,000 点，预算上限 400 点）
        var compactBuffer = IncrementalDisplayRouteBuffer(maxRenderedPoints: 400)
        var longPoints: [TrackPoint] = []
        longPoints.reserveCapacity(5_000)
        for i in 0..<5_000 {
            longPoints.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(i)),
                    latitude: 31.2304 + Double(i) * 0.00005,
                    longitude: 121.4737 + Double(i) * 0.00003,
                    altitude: 20,
                    horizontalAccuracy: 5,
                    speed: 8.0,
                    distanceFromStart: Double(i) * 8
                )
            )
        }

        // 分批增量追加，模拟数小时骑行
        var lastResult: [CLLocationCoordinate2D] = []
        for batchEnd in stride(from: 250, through: 5_000, by: 250) {
            lastResult = compactBuffer.update(with: Array(longPoints.prefix(batchEnd)))
            #expect(lastResult.count <= 400)
            #expect(lastResult.count >= 2)
        }

        let expectedFirst = ChinaCoordinateConverter.wgs84ToGcj02(longPoints.first!.coordinate)
        let expectedLast = ChinaCoordinateConverter.wgs84ToGcj02(longPoints.last!.coordinate)
        #expect(abs(lastResult.first!.latitude - expectedFirst.latitude) < 1e-9)
        #expect(abs(lastResult.last!.latitude - expectedLast.latitude) < 1e-9)
        #expect(lastResult.allSatisfy { $0.latitude.isFinite && $0.longitude.isFinite })
    }

    // MARK: - 4. RideTrackFileStore 小数秒精度与旧版整秒 ISO-8601 向下兼容

    @Test("RideTrackFileStore 保留小数秒时间戳精度并向下兼容旧版整秒 ISO-8601 文件")
    func rideTrackFileStorePreservesFractionalSecondsAndDecodesLegacyISO8601() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RideTrackFileStore(baseDirectoryURL: tempDir)
        let rideID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_400_000.345)
        let t1 = Date(timeIntervalSince1970: 1_760_400_001.789)

        let points = [
            TrackPoint(
                timestamp: t0,
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 10,
                horizontalAccuracy: 4,
                speed: 6.5,
                distanceFromStart: 0
            ),
            TrackPoint(
                timestamp: t1,
                latitude: 31.2305,
                longitude: 121.4738,
                altitude: 10.5,
                horizontalAccuracy: 4,
                speed: 7.0,
                distanceFromStart: 12
            )
        ]

        let relPath = try await store.saveTrackPoints(points, for: rideID)
        let loaded = try await store.loadTrackPoints(relativePath: relPath)
        #expect(loaded.count == 2)
        #expect(abs(loaded[0].timestamp.timeIntervalSince(t0)) < 0.002)
        #expect(abs(loaded[1].timestamp.timeIntervalSince(t1)) < 0.002)

        // 验证旧版整秒 ISO-8601 JSON 仍可平滑读取
        let legacyRideID = UUID()
        let legacyRelPath = store.relativePath(for: legacyRideID)
        let legacyFileURL = try store.resolveFileURL(relativePath: legacyRelPath)
        let legacyJSON = """
        [
          {
            "timestamp": "2025-10-14T08:00:00Z",
            "latitude": 31.2304,
            "longitude": 121.4737,
            "altitude": 12.0,
            "horizontalAccuracy": 5.0,
            "speed": 7.2,
            "heartRate": 145,
            "estimatedPower": 180.0,
            "grade": 0.5,
            "distanceFromStart": 0.0
          }
        ]
        """
        try Data(legacyJSON.utf8).write(to: legacyFileURL, options: [.atomic])

        let legacyLoaded = try await store.loadTrackPoints(relativePath: legacyRelPath)
        #expect(legacyLoaded.count == 1)
        #expect(legacyLoaded[0].heartRate == 145)
        #expect(legacyLoaded[0].latitude == 31.2304)
    }

    // MARK: - 5. CyclingSessionManager 连续触发保存防重保护

    @Test("CyclingSessionManager 连续触发 finishRide 时受 isSaving 状态锁保护，杜绝生成重复记录")
    @MainActor
    func sessionManagerPreventsDuplicateFinishSaves() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointStore = RideCheckpointStore(
            fileURL: tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        )
        let slowTrackStore = SlowTrackFileStore(delay: .milliseconds(150))
        let clock = MutableCheckpointTestClock(Date(timeIntervalSince1970: 1_760_500_000))

        let manager = CyclingSessionManager(
            locationService: TestLocationService(),
            altimeterService: TestAltimeterService(),
            workoutService: TestWorkoutService(),
            voiceService: TestVoiceService(),
            liveActivityService: TestLiveActivityService(),
            trackStore: slowTrackStore,
            checkpointStore: checkpointStore,
            syncService: TestSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        await manager.startRide(settings: .default)
        let tickTime = clock.advance(by: 10)
        manager.stepTick(at: tickTime)

        let context = try makeInMemoryModelContext()

        let firstTask = Task { @MainActor () -> Bool in
            do {
                _ = try await manager.finishRide(modelContext: context, customTitle: "单次骑行")
                return true
            } catch {
                return false
            }
        }

        // 等待一个微小的让步，确保 firstTask 已进入 isSaving = true
        await Task.yield()

        let secondTask = Task { @MainActor () -> Bool in
            do {
                _ = try await manager.finishRide(modelContext: context, customTitle: "重复点击")
                return true
            } catch {
                return false
            }
        }

        let r1 = await firstTask.value
        let r2 = await secondTask.value

        let successCount = [r1, r2].filter { $0 }.count
        let failureCount = [r1, r2].filter { !$0 }.count

        #expect(successCount == 1)
        #expect(failureCount == 1)
        #expect(manager.isSaving == false)

        let fetchDescriptor = FetchDescriptor<RideRecord>()
        let storedRecords = try context.fetch(fetchDescriptor)
        #expect(storedRecords.count == 1)
    }

    @Test("WAL 写盘瞬态失败时绝不静默跳过增量点，下次落盘全量补齐并保持零丢点")
    @MainActor
    func checkpointSaveFailureDoesNotAdvanceIndexAndRetriesAllPointsOnNextSave() async throws {
        enum SimulatedWALError: Error { case diskBusy }

        actor FlakyCheckpointStore: RideCheckpointStoreProtocol {
            var remainingFailures: Int
            private(set) var attemptCount = 0
            private(set) var lastSavedPoints: [TrackPoint] = []
            private(set) var lastResetFlag: Bool?
            private(set) var lastMetadata: RideCheckpointMetadata?

            init(failCount: Int) {
                self.remainingFailures = failCount
            }

            func saveCheckpoint(_ checkpoint: RideCheckpoint) async throws {
                try await saveCheckpoint(
                    metadata: checkpoint.metadata,
                    appendingTrackPoints: checkpoint.trackPoints,
                    resetTrackLog: true
                )
            }

            func saveCheckpoint(
                metadata: RideCheckpointMetadata,
                appendingTrackPoints newPoints: [TrackPoint],
                resetTrackLog: Bool
            ) async throws {
                attemptCount += 1
                if remainingFailures > 0 {
                    remainingFailures -= 1
                    throw SimulatedWALError.diskBusy
                }
                lastMetadata = metadata
                lastResetFlag = resetTrackLog
                if resetTrackLog {
                    lastSavedPoints = newPoints
                } else {
                    lastSavedPoints.append(contentsOf: newPoints)
                }
            }

            func loadCheckpoint() async throws -> RideCheckpoint? { nil }
            func clearCheckpoint() async throws {}
        }

        let flakyCheckpoint = FlakyCheckpointStore(failCount: 1)
        let locationService = TestLocationService()
        let clock = MutableCheckpointTestClock(Date(timeIntervalSince1970: 1_760_900_000))
        let manager = CyclingSessionManager(
            locationService: locationService,
            altimeterService: TestAltimeterService(),
            workoutService: TestWorkoutService(),
            voiceService: TestVoiceService(),
            liveActivityService: TestLiveActivityService(),
            trackStore: RideTrackFileStore(baseDirectoryURL: try makeTempDirectory()),
            checkpointStore: flakyCheckpoint,
            syncService: TestSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        var settings = RideSettings.default
        settings.enableAutoSync = false
        await manager.startRide(settings: settings)

        // 1. 前 15 秒触发第 1 次周期落盘（模拟磁盘失败）
        for sec in 1...15 {
            let t = clock.advance(by: 1)
            await locationService.emit(
                LocationTelemetrySample(
                    timestamp: t,
                    latitude: 31.2304 + Double(sec) * 0.00008,
                    longitude: 121.4737,
                    gpsAltitude: 20,
                    horizontalAccuracy: 4,
                    verticalAccuracy: 5,
                    dopplerSpeed: 7.5
                )
            )
            await Task.yield()
            manager.stepTick(at: t)
        }
        await manager.flushPendingEffects()
        #expect(await flakyCheckpoint.attemptCount == 1)
        #expect((await flakyCheckpoint.lastSavedPoints).isEmpty)

        // 2. 再骑 5 秒后手动暂停触发第 2 次落盘（磁盘恢复）：必须全量补齐 1~20 秒全部轨迹点，零丢点
        for sec in 16...20 {
            let t = clock.advance(by: 1)
            await locationService.emit(
                LocationTelemetrySample(
                    timestamp: t,
                    latitude: 31.2304 + Double(sec) * 0.00008,
                    longitude: 121.4737,
                    gpsAltitude: 20,
                    horizontalAccuracy: 4,
                    verticalAccuracy: 5,
                    dopplerSpeed: 7.5
                )
            )
            await Task.yield()
            manager.stepTick(at: t)
        }
        manager.manualPause()
        await manager.flushPendingEffects()

        #expect(await flakyCheckpoint.attemptCount == 2)
        #expect(await flakyCheckpoint.lastResetFlag == true)
        #expect((await flakyCheckpoint.lastSavedPoints).count == manager.liveState.trackPoints.count)
        #expect(manager.liveState.trackPoints.count >= 18)

        await manager.discardRide()
    }

    @Test("RideCheckpointStore 按 rideID 隔离 WAL、对齐截断超额未提交尾点、兼容旧文件名且 clearCheckpoint 彻底清扫")
    func checkpointStoreIsolatesWALByRideIDTruncatesExcessPointsAndSweepsLegacyFiles() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let store = RideCheckpointStore(fileURL: checkpointURL)
        let startDate = Date(timeIntervalSince1970: 1_760_950_000)

        let rideA = UUID()
        let rideB = UUID()

        func makePoint(_ idx: Int, latOffset: Double = 0) -> TrackPoint {
            TrackPoint(
                timestamp: startDate.addingTimeInterval(Double(idx)),
                latitude: 31.2304 + latOffset + Double(idx) * 0.0001,
                longitude: 121.4737,
                altitude: 15,
                horizontalAccuracy: 4,
                speed: 8.0,
                distanceFromStart: Double(idx) * 8.0
            )
        }

        func makeMeta(rideID: UUID, count: Int) -> RideCheckpointMetadata {
            RideCheckpointMetadata(
                rideID: rideID,
                startDate: startDate,
                savedAt: startDate.addingTimeInterval(Double(count)),
                state: .riding,
                trackPointCount: count,
                movingTime: Double(count),
                elapsedTime: Double(count),
                totalDistance: Double(count) * 8.0,
                totalElevationGain: 0,
                totalElevationLoss: 0,
                currentAltitude: 15,
                maxSpeed: 8.0,
                heartRateStats: HeartRateMetricsProcessor().exportCheckpointStats(),
                powerStats: PowerCalorieEstimator().exportCheckpointStats(),
                settings: .default
            )
        }

        // 1. 写入骑行 A 的 WAL（3 点）
        try await store.saveCheckpoint(
            metadata: makeMeta(rideID: rideA, count: 3),
            appendingTrackPoints: [makePoint(0), makePoint(1), makePoint(2)],
            resetTrackLog: true
        )
        let rideAWAL = try await store.resolveTrackLogURL(for: rideA)
        #expect(FileManager.default.fileExists(atPath: rideAWAL.path(percentEncoded: false)))

        // 2. 写入骑行 B（resetTrackLog: true）后应仅存骑行 B 的隔离 WAL，自动清扫骑行 A 旧 WAL，绝不跨骑行串档
        try await store.saveCheckpoint(
            metadata: makeMeta(rideID: rideB, count: 2),
            appendingTrackPoints: [makePoint(0, latOffset: 1.0), makePoint(1, latOffset: 1.0)],
            resetTrackLog: true
        )
        let rideBWAL = try await store.resolveTrackLogURL(for: rideB)
        #expect(FileManager.default.fileExists(atPath: rideBWAL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: rideAWAL.path(percentEncoded: false)))

        // 3. 模拟 WAL 已追加第 3~4 个点但元数据尚未更新（trackPointCount 仍为 2）时崩溃 -> loadCheckpoint 必须按 metadata.trackPointCount 对齐截断为 2 点
        let encoder = TrackDateCoding.makeEncoder()
        var extraData = Data()
        for extraIdx in 2...3 {
            extraData.append(try encoder.encode(makePoint(extraIdx, latOffset: 1.0)))
            extraData.append(UInt8(ascii: "\n"))
        }
        let handle = try FileHandle(forWritingTo: rideBWAL)
        try handle.seekToEnd()
        try handle.write(contentsOf: extraData)
        try handle.close()

        let loadedB = try #require(try await store.loadCheckpoint())
        #expect(loadedB.rideID == rideB)
        #expect(loadedB.trackPoints.count == 2)
        #expect(abs(loadedB.trackPoints[0].latitude - 32.2304) < 1e-6)

        // 4. 在目录中放置旧版固定文件名 ActiveRideTrack.jsonl 与额外残留 ActiveRideTrack_<UUID>.jsonl，clearCheckpoint 必须一并清扫
        let legacyURL = try await store.resolveTrackLogURL()
        let orphanURL = try await store.resolveTrackLogURL(for: UUID())
        try Data("orphan\n".utf8).write(to: legacyURL)
        try Data("orphan\n".utf8).write(to: orphanURL)

        try await store.clearCheckpoint()
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: rideBWAL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: orphanURL.path(percentEncoded: false)))
    }

    @Test("VeloProModelContainerFactory 遇到损坏 SQLite 主库与 wal/shm 时隔离备份并无损重建全新持久化容器，绝不 fatalError")
    @MainActor
    func modelContainerFactoryQuarantinesCorruptedStoreAndRebuildsPersistentContainer() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appending(path: "VeloProCorrupted.store", directoryHint: .notDirectory)
        let walURL = URL(fileURLWithPath: storeURL.path(percentEncoded: false) + "-wal")
        let shmURL = URL(fileURLWithPath: storeURL.path(percentEncoded: false) + "-shm")
        let quarantineBase = tempDir.appending(path: "CorruptedStores", directoryHint: .isDirectory)

        // 构造彻底损坏的 SQLite 主库及 -wal / -shm 伴生文件
        try Data("NOT_A_VALID_SQLITE_DATABASE_HEADER_0000000000".utf8).write(to: storeURL)
        try Data("CORRUPT_WAL_DATA".utf8).write(to: walURL)
        try Data("CORRUPT_SHM_DATA".utf8).write(to: shmURL)

        let outcome = VeloProModelContainerFactory.makeContainer(
            storeURL: storeURL,
            quarantineBaseDirectory: quarantineBase,
            recordDiagnostics: false
        )

        #expect(outcome.didRecoverFromCorruption == true)
        #expect(outcome.isInMemoryFallback == false)

        let quarantinedDir = try #require(outcome.quarantinedDirectoryURL)
        let quarantinedFiles = try FileManager.default.contentsOfDirectory(atPath: quarantinedDir.path(percentEncoded: false))
        #expect(quarantinedFiles.contains("VeloProCorrupted.store"))
        #expect(quarantinedFiles.contains("VeloProCorrupted.store-wal"))
        #expect(quarantinedFiles.contains("VeloProCorrupted.store-shm"))

        // 验证重建后的全新持久化容器可正常读写 RideRecord
        let context = ModelContext(outcome.container)
        let record = RideRecord(
            title: "恢复后新记录",
            startDate: Date(timeIntervalSince1970: 1_761_000_000),
            endDate: Date(timeIntervalSince1970: 1_761_001_200),
            totalDistance: 8_500,
            movingTime: 1_200,
            elapsedTime: 1_200,
            totalElevationGain: 45,
            averageMovingSpeed: 7.08,
            maxSpeed: 10.2,
            trackFileRelativePath: "VeloPro/Tracks/test.json",
            trackPointCount: 1200
        )
        context.insert(record)
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(fetched.count == 1)
        #expect(fetched.first?.title == "恢复后新记录")
    }
}

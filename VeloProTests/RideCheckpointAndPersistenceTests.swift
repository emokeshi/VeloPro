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
    func requestAuthorization() async throws -> Bool { true }

    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
        AsyncStream { $0.finish() }
    }

    func pauseWorkout() async throws {}
    func resumeWorkout() async throws {}

    func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID? {
        nil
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
}

//
//  RideLiveActivityManagerTests.swift
//  VeloProTests
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import VeloPro

private actor MockLiveActivityTransport: RideLiveActivityTransportProtocol {
    nonisolated let areActivitiesEnabled: Bool

    private(set) var requestedAttributes: [RideActivityAttributes] = []
    private(set) var publishedStates: [RideActivityAttributes.ContentState] = []
    private(set) var endedIDs: [String] = []
    private(set) var endAllCount: Int = 0
    private var nextID: Int = 1

    init(areActivitiesEnabled: Bool = true) {
        self.areActivitiesEnabled = areActivitiesEnabled
    }

    func requestActivity(
        attributes: RideActivityAttributes,
        initialState: RideActivityAttributes.ContentState
    ) async -> String? {
        guard areActivitiesEnabled else { return nil }
        requestedAttributes.append(attributes)
        publishedStates.append(initialState)
        defer { nextID += 1 }
        return "mock-activity-\(nextID)"
    }

    func updateActivity(
        id: String,
        state: RideActivityAttributes.ContentState
    ) async {
        publishedStates.append(state)
    }

    func endActivity(
        id: String,
        finalState: RideActivityAttributes.ContentState?
    ) async {
        endedIDs.append(id)
    }

    func endAllActivities(
        finalState: RideActivityAttributes.ContentState?
    ) async {
        endAllCount += 1
    }
}

private actor StubLocationService: LocationTrackingServiceProtocol {
    private var continuation: AsyncStream<LocationTelemetrySample>.Continuation?

    func requestAuthorization() async -> Bool { true }

    func startTracking() async throws -> AsyncStream<LocationTelemetrySample> {
        let (stream, continuation) = AsyncStream.makeStream(of: LocationTelemetrySample.self)
        self.continuation = continuation
        return stream
    }

    func stopTracking() async {
        continuation?.finish()
        continuation = nil
    }
}

private actor StubAltimeterService: AltimeterServiceProtocol {
    nonisolated let isRelativeAltitudeAvailable: Bool = false
    func startUpdates() async throws -> AsyncStream<AltimeterSample> {
        AsyncStream { $0.finish() }
    }
    func stopUpdates() async {}
}

private actor StubWorkoutService: HeartRateWorkoutServiceProtocol {
    func requestAuthorization() async throws -> Bool { true }
    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
        AsyncStream { $0.finish() }
    }
    func pauseWorkout() async throws {}
    func resumeWorkout() async throws {}
    func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID? { nil }
    func discardWorkout() async {}
}

private actor StubVoiceService: VoiceAnnouncementServiceProtocol {
    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {}
}

private nonisolated final class StubLiveActivitySyncService: RideSyncServiceProtocol, Sendable {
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

private actor StubTrackStore: TrackFileStoreProtocol {
    nonisolated func relativePath(for rideID: UUID) -> String {
        "Tracks/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        URL(filePath: "/tmp/\(relativePath)")
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        relativePath(for: rideID)
    }
    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] { [] }
    func deleteTrackFile(relativePath: String) async throws {}
}

struct RideLiveActivityManagerTests {
    @Test("ContentState 格式化输出符合码表规范（含心率断流与精简距离）")
    func contentStateFormatting() {
        let activeState = RideActivityAttributes.ContentState(
            currentSpeedKmh: 28.44,
            averageSpeedKmh: 23.66,
            heartRateBpm: 154,
            isHeartRateValid: true,
            heartRateZone: .z4,
            distanceKm: 12.456,
            movingTimeSeconds: 3725,
            estimatedPowerWatts: 215,
            status: .riding
        )
        #expect(activeState.formattedSpeed == "28.4")
        #expect(activeState.formattedMinimalSpeed == "28")
        #expect(activeState.formattedAverageSpeed == "23.7")
        #expect(activeState.formattedMinimalAverageSpeed == "24")
        #expect(activeState.formattedHeartRate == "154")
        #expect(activeState.formattedDistance == "12.46")
        #expect(activeState.formattedCompactDistance == "12.5k")
        #expect(activeState.formattedMovingTime == "01:02:05")
        #expect(activeState.formattedCompactMovingTime == "1:02:05")
        #expect(activeState.formattedPower == "215")
        #expect(activeState.status.statusTitle == "骑行")
        #expect(!activeState.status.isPaused)

        let staleHRState = RideActivityAttributes.ContentState(
            currentSpeedKmh: 0,
            heartRateBpm: 150,
            isHeartRateValid: false,
            heartRateZone: .z3,
            distanceKm: 12.4,
            movingTimeSeconds: 10,
            estimatedPowerWatts: 0,
            status: .autoPaused
        )
        #expect(staleHRState.heartRateBpm == nil)
        #expect(staleHRState.heartRateZone == nil)
        #expect(staleHRState.formattedHeartRate == "--")
        #expect(staleHRState.formattedCompactDistance == "12.4k")
        #expect(staleHRState.formattedCompactMovingTime == "00:10")
        #expect(staleHRState.status.statusTitle == "已自动暂停")
        #expect(staleHRState.status.isPaused)
        #expect(RideActivityStatus.manualPaused.statusTitle == "已暂停")
        #expect(RideActivityStatus.manualPaused.isPaused)
    }

    @Test("系统关闭实时活动权限时优雅降级且不请求活动")
    func gracefulDegradationWhenDisabled() async {
        let transport = MockLiveActivityTransport(areActivitiesEnabled: false)
        let manager = RideLiveActivityManager(transport: transport, throttleInterval: 2.0)
        let startDate = Date(timeIntervalSince1970: 1_700_000_000)

        await manager.start(
            rideID: UUID(),
            startDate: startDate,
            initialState: .init(status: .riding)
        )
        await manager.update(
            state: .init(currentSpeedKmh: 25.0, status: .riding),
            timestamp: startDate.addingTimeInterval(3),
            force: false
        )
        await manager.end(finalState: nil)

        #expect(await transport.requestedAttributes.isEmpty)
        #expect(await transport.publishedStates.isEmpty)
    }

    @Test("常规更新执行 2 秒节流，状态切换立即穿透推送，结束时立即清理")
    func throttleAndImmediateStatusTransition() async {
        let transport = MockLiveActivityTransport(areActivitiesEnabled: true)
        let manager = RideLiveActivityManager(transport: transport, throttleInterval: 2.0)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        await manager.start(
            rideID: UUID(),
            startDate: t0,
            initialState: .init(currentSpeedKmh: 0, movingTimeSeconds: 0, status: .riding)
        )

        // +1s 常规更新应被节流忽略
        await manager.update(
            state: .init(currentSpeedKmh: 22.0, movingTimeSeconds: 1, status: .riding),
            timestamp: t0.addingTimeInterval(1),
            force: false
        )
        #expect(await transport.publishedStates.count == 1)

        // +2s 到达节流窗口，应推送
        await manager.update(
            state: .init(currentSpeedKmh: 24.5, movingTimeSeconds: 2, status: .riding),
            timestamp: t0.addingTimeInterval(2),
            force: false
        )
        #expect(await transport.publishedStates.count == 2)

        // +2.5s 虽然未满 2s，但状态切换为自动暂停，应立即推送
        await manager.update(
            state: .init(currentSpeedKmh: 0, movingTimeSeconds: 2, status: .autoPaused),
            timestamp: t0.addingTimeInterval(2.5),
            force: false
        )
        #expect(await transport.publishedStates.count == 3)
        #expect(await transport.publishedStates.last?.status == .autoPaused)

        await manager.end(finalState: nil)
        #expect(await transport.endedIDs == ["mock-activity-1"])
        #expect(await transport.endAllCount == 2)
    }

    @Test("CyclingSessionManager 与 Live Activity 完整生命周期联动（开始、暂停、结束与舍弃）")
    @MainActor
    func sessionManagerLifecycleIntegration() async throws {
        let transport = MockLiveActivityTransport(areActivitiesEnabled: true)
        let liveActivityManager = RideLiveActivityManager(transport: transport, throttleInterval: 2.0)

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clockBox = LockedDateBox(baseDate)

        let manager = CyclingSessionManager(
            locationService: StubLocationService(),
            altimeterService: StubAltimeterService(),
            workoutService: StubWorkoutService(),
            voiceService: StubVoiceService(),
            liveActivityService: liveActivityManager,
            trackStore: StubTrackStore(),
            syncService: StubLiveActivitySyncService(),
            nowProvider: { clockBox.now },
            autoStartTickLoop: false
        )

        await manager.startRide()
        await manager.flushPendingEffects()
        #expect(await transport.requestedAttributes.count == 1)

        // +1s 节流不推，+2s 推送一次
        clockBox.now = baseDate.addingTimeInterval(1)
        manager.stepTick(at: clockBox.now)
        clockBox.now = baseDate.addingTimeInterval(2)
        manager.stepTick(at: clockBox.now)
        await manager.flushPendingEffects()
        #expect(await transport.publishedStates.count == 2)

        // 手动暂停立即推送
        clockBox.now = baseDate.addingTimeInterval(2.5)
        manager.manualPause()
        await manager.flushPendingEffects()
        #expect(await transport.publishedStates.last?.status == .manualPaused)

        // 舍弃骑行立即终止清理
        await manager.discardRide()
        #expect(await transport.endedIDs.count == 1)

        // 再次开始并保存结束，同样立即清理
        clockBox.now = baseDate.addingTimeInterval(10)
        await manager.startRide()
        await manager.flushPendingEffects()
        #expect(await transport.requestedAttributes.count == 2)

        let schema = Schema([RideRecord.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        clockBox.now = baseDate.addingTimeInterval(15)
        _ = try await manager.finishRide(modelContext: container.mainContext)

        #expect(await transport.endedIDs.count == 2)
    }
}

private final class LockedDateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date

    init(_ date: Date) {
        self.storage = date
    }

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}

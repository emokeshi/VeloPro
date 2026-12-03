//
//  ShimanoDi2Tests.swift
//  VeloProTests
//
//  Shimano 105 Di2（RD-R7150 / ST-R7170）第 1 步全量单测与会话集成测试：
//  - ShimanoDi2ButtonParser 边界解析（首包建基线、Ch1/Ch2 单双击/长按、0xF0/0x00 忽略、低 4 位递增连按、短包忽略、重置基线）；
//  - Di2ButtonActionMap 默认预设（仅 Ch1 单击播报、其余无操作）、仅含两项动作、旧版 RideSettings JSON 兼容；
//  - CoreBluetoothDi2Service 惰性初始化、非骑行态退后台强断连、骑行态退后台保活、非骑行断连清零 connectionMode 防幽灵重连；
//  - VoiceCueService 实时数据短句智能省略与低电量播报（不依赖里程开关静默、零 Apple Music 权限）；
//  - CyclingSessionManager 集成测试（未绑定 0 连接、已绑定开骑定向连接、按键命中播报与 1.5s 防抖、<= 20% 低电量仅提醒一次、finish/checkpoint/discard 物理断连）。
//

import CoreBluetooth
import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import VeloPro

// MARK: - 轻量测试替身

private actor Di2TestLocationService: LocationTrackingServiceProtocol {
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

    func emit(_ sample: LocationTelemetrySample) {
        continuation?.yield(sample)
    }
}

private actor Di2TestAltimeterService: AltimeterServiceProtocol {
    nonisolated let isRelativeAltitudeAvailable: Bool = false

    func startUpdates() async throws -> AsyncStream<AltimeterSample> {
        AsyncStream { $0.finish() }
    }

    func stopUpdates() async {}
}

private actor Di2TestWorkoutService: HeartRateWorkoutServiceProtocol {
    private var continuation: AsyncStream<WorkoutMetricsSample>.Continuation?

    func requestAuthorization() async throws -> Bool { true }

    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
        let (stream, continuation) = AsyncStream.makeStream(of: WorkoutMetricsSample.self)
        self.continuation = continuation
        return stream
    }

    func pauseWorkout() async throws {}
    func resumeWorkout() async throws {}
    func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID? { nil }
    func discardWorkout() async {
        continuation?.finish()
        continuation = nil
    }

    func emit(_ sample: WorkoutMetricsSample) {
        continuation?.yield(sample)
    }
}

private struct RecordedLiveMetricsAnnouncement: Sendable, Equatable {
    let distanceMeters: Double
    let averageSpeedKmh: Double
    let heartRateBpm: Int?
    let cadenceRpm: Int?
}

private actor Di2TestVoiceService: VoiceAnnouncementServiceProtocol {
    private(set) var announcedCues: [(VoiceCue, AudioCueMode)] = []
    private(set) var liveMetricsAnnouncements: [RecordedLiveMetricsAnnouncement] = []
    private(set) var lowBatteryAnnouncements: [Int] = []

    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {
        announcedCues.append((cue, mode))
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) async {
        liveMetricsAnnouncements.append(
            RecordedLiveMetricsAnnouncement(
                distanceMeters: distanceMeters,
                averageSpeedKmh: averageSpeedKmh,
                heartRateBpm: heartRateBpm,
                cadenceRpm: cadenceRpm
            )
        )
    }

    func announceLowDi2Battery(percent: Int) async {
        lowBatteryAnnouncements.append(percent)
    }
}

@MainActor
private final class RecordingSpeechAudioDriver: SpeechAudioDriverProtocol {
    private(set) var spokenTexts: [String] = []
    private(set) var playedEffects: [SoundEffectCueSpec] = []

    func playSoundEffect(_ spec: SoundEffectCueSpec) {
        playedEffects.append(spec)
    }

    func speak(_ text: String, languageCode: String) {
        spokenTexts.append(text)
    }

    func stopAll() {}
}

private actor Di2TestCadenceService: CadenceSensorServiceProtocol {
    func startScanning() async -> AsyncStream<[DiscoveredCadenceSensor]> {
        AsyncStream { $0.finish() }
    }
    func stopScanning() async {}
    func connect(to sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample> {
        AsyncStream { $0.finish() }
    }
    func startSessionMonitoring(for sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample> {
        AsyncStream { $0.finish() }
    }
    func disconnect() async {}
    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async {}
    func readBatteryLevel() async -> Int? { nil }
    func currentConnectionState() async -> CadenceSensorConnectionState { .disconnected }
    func resetCadenceAnchor() async {}
}

private actor StubDi2ControllerService: Di2ControllerServiceProtocol {
    private(set) var startScanningCount = 0
    private(set) var stopScanningCount = 0
    private(set) var connectCount = 0
    private(set) var startSessionMonitoringCount = 0
    private(set) var disconnectCount = 0
    private(set) var monitoredDevices: [Di2DeviceBinding] = []
    private(set) var rawProbeEnabledHistory: [Bool] = []

    private var connectionState: Di2ConnectionState = .disconnected
    private var telemetryContinuation: AsyncStream<Di2TelemetrySample>.Continuation?
    private var batteryHandler: (@Sendable (Int, Date) -> Void)?
    private var cachedBattery: Int?

    func startScanning() async -> AsyncStream<[DiscoveredDi2Device]> {
        startScanningCount += 1
        return AsyncStream { $0.finish() }
    }

    func stopScanning() async {
        stopScanningCount += 1
    }

    func connect(to device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample> {
        connectCount += 1
        monitoredDevices.append(device)
        connectionState = .connected
        let (stream, continuation) = AsyncStream.makeStream(of: Di2TelemetrySample.self)
        telemetryContinuation = continuation
        return stream
    }

    func startSessionMonitoring(for device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample> {
        startSessionMonitoringCount += 1
        monitoredDevices.append(device)
        connectionState = .connected
        let (stream, continuation) = AsyncStream.makeStream(of: Di2TelemetrySample.self)
        telemetryContinuation = continuation
        return stream
    }

    func disconnect() async {
        disconnectCount += 1
        connectionState = .disconnected
        telemetryContinuation?.finish()
        telemetryContinuation = nil
    }

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async {
        batteryHandler = handler
    }

    func readBatteryLevel() async -> Int? {
        cachedBattery
    }

    func currentConnectionState() async -> Di2ConnectionState {
        connectionState
    }

    func setRawTelemetryProbeEnabled(_ enabled: Bool) async {
        rawProbeEnabledHistory.append(enabled)
    }

    // MARK: - 测试驱动入口

    func emitSample(_ sample: Di2TelemetrySample) {
        connectionState = sample.connectionState
        telemetryContinuation?.yield(sample)
    }

    func emitBattery(_ level: Int, at date: Date) {
        cachedBattery = level
        batteryHandler?(level, date)
    }
}

private actor Di2TestLiveActivityService: RideLiveActivityServiceProtocol {
    func start(rideID: UUID, startDate: Date, initialState: RideActivityAttributes.ContentState) async {}
    func update(state: RideActivityAttributes.ContentState, timestamp: Date, force: Bool) async {}
    func end(finalState: RideActivityAttributes.ContentState?) async {}
}

private actor Di2TestTrackFileStore: TrackFileStoreProtocol {
    private(set) var savedTracks: [UUID: [TrackPoint]] = [:]

    nonisolated func relativePath(for rideID: UUID) -> String {
        "VeloPro/Tracks/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        FileManager.default.temporaryDirectory.appending(path: relativePath)
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        savedTracks[rideID] = points
        return relativePath(for: rideID)
    }

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] { [] }
    func deleteTrackFile(relativePath: String) async throws {}
}

private actor Di2TestCheckpointStore: RideCheckpointStoreProtocol {
    private var stored: RideCheckpoint?

    func saveCheckpoint(_ checkpoint: RideCheckpoint) async throws { stored = checkpoint }
    func loadCheckpoint() async throws -> RideCheckpoint? { stored }
    func clearCheckpoint() async throws { stored = nil }
}

private nonisolated final class Di2TestNoOpSyncService: RideSyncServiceProtocol, Sendable {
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
    func clearRemoteUserData(settings: RideSettings) async throws {}
}

private nonisolated final class Di2TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func set(_ date: Date) {
        lock.lock()
        current = date
        lock.unlock()
    }
}

@Suite("Shimano 105 Di2 协议解析、蓝牙生命周期、语音播报与骑行集成测试", .serialized)
struct ShimanoDi2Tests {
    private let baseDate = Date(timeIntervalSince1970: 1_796_200_000)

    @MainActor
    private func makeModelContext() throws -> ModelContext {
        let schema = Schema(versionedSchema: VeloProSchemaV2.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        return ModelContext(container)
    }

    @MainActor
    private func makeManager(
        clock: Di2TestClock,
        location: Di2TestLocationService,
        workout: Di2TestWorkoutService = Di2TestWorkoutService(),
        voice: Di2TestVoiceService,
        di2: StubDi2ControllerService
    ) -> CyclingSessionManager {
        CyclingSessionManager(
            liveState: LiveRideState(),
            locationService: location,
            altimeterService: Di2TestAltimeterService(),
            workoutService: workout,
            voiceService: voice,
            cadenceService: Di2TestCadenceService(),
            di2Service: di2,
            liveActivityService: Di2TestLiveActivityService(),
            trackStore: Di2TestTrackFileStore(),
            checkpointStore: Di2TestCheckpointStore(),
            syncService: Di2TestNoOpSyncService(),
            nowProvider: { clock.now },
            autoStartTickLoop: false
        )
    }

    private func waitForMainActorStreamDelivery() async {
        for _ in 0..<8 {
            await Task.yield()
        }
    }

    // MARK: - 1. ShimanoDi2ButtonParser 全边界解析测试

    @Test("ShimanoDi2ButtonParser 首包仅建基线不触发，完整解析 Ch1/Ch2 单双击与长按")
    func parserEstablishesBaselineAndParsesSingleDoubleLongPresses() {
        var parser = ShimanoDi2ButtonParser()
        let t0 = baseDate

        // 首包哪怕带有非零高 4 位也仅建基线，绝不误触发历史按键
        let baselineEvents = parser.parse(Data([0x01, 0x11, 0x41, 0xF0, 0xF0]), at: t0)
        #expect(baselineEvents.isEmpty)

        // 相同通道值重复到达不触发
        let repeatEvents = parser.parse(Data([0x02, 0x11, 0x41, 0xF0, 0xF0]), at: t0.addingTimeInterval(1))
        #expect(repeatEvents.isEmpty)

        // Ch1 单击（低 4 位计数器递增 0x11 -> 0x12）
        let ch1Single = parser.parse(Data([0x03, 0x12, 0x41, 0xF0, 0xF0]), at: t0.addingTimeInterval(2))
        #expect(ch1Single.count == 1)
        #expect(ch1Single.first?.channel == .ch1)
        #expect(ch1Single.first?.pressType == .single)

        // Ch1 双击（0x40）
        let ch1Double = parser.parse(Data([0x04, 0x43, 0x41, 0xF0, 0xF0]), at: t0.addingTimeInterval(3))
        #expect(ch1Double.count == 1)
        #expect(ch1Double.first?.channel == .ch1)
        #expect(ch1Double.first?.pressType == .double)

        // Ch1 长按（0x20）
        let ch1Long = parser.parse(Data([0x05, 0x24, 0x41, 0xF0, 0xF0]), at: t0.addingTimeInterval(4))
        #expect(ch1Long.count == 1)
        #expect(ch1Long.first?.channel == .ch1)
        #expect(ch1Long.first?.pressType == .long)

        // Ch2 单击（0x10）、双击（0x40）、长按（0x20）
        let ch2Single = parser.parse(Data([0x06, 0x24, 0x12, 0xF0, 0xF0]), at: t0.addingTimeInterval(5))
        #expect(ch2Single.count == 1)
        #expect(ch2Single.first?.channel == .ch2)
        #expect(ch2Single.first?.pressType == .single)

        let ch2Double = parser.parse(Data([0x07, 0x24, 0x43, 0xF0, 0xF0]), at: t0.addingTimeInterval(6))
        #expect(ch2Double.count == 1)
        #expect(ch2Double.first?.channel == .ch2)
        #expect(ch2Double.first?.pressType == .double)

        let ch2Long = parser.parse(Data([0x08, 0x24, 0x24, 0xF0, 0xF0]), at: t0.addingTimeInterval(7))
        #expect(ch2Long.count == 1)
        #expect(ch2Long.first?.channel == .ch2)
        #expect(ch2Long.first?.pressType == .long)
    }

    @Test("ShimanoDi2ButtonParser 忽略未映射 0xF0 与释放态 0x00，兼容归零再按、低 4 位递增连按、3 字节短帧与基线重置")
    func parserIgnoresUnmappedReleasedShortPacketsAndHandlesReset() {
        var parser = ShimanoDi2ButtonParser()
        let t0 = baseDate

        // 短包（< 3 字节）直接忽略且不建立脏基线
        #expect(parser.parse(Data(), at: t0).isEmpty)
        #expect(parser.parse(Data([0x01]), at: t0).isEmpty)
        #expect(parser.parse(Data([0x01, 0x11]), at: t0).isEmpty)

        // 合法 3 字节首包建立 Ch1/Ch2 基线
        #expect(parser.parse(Data([0x01, 0x00, 0x00]), at: t0).isEmpty)

        // 连续低 4 位递增连按：0x11 -> 0x12 -> 0x13 每次都必须触发
        let p1 = parser.parse(Data([0x02, 0x11, 0xF0, 0xF0, 0xF0]), at: t0.addingTimeInterval(1))
        #expect(p1.map(\.pressType) == [.single])
        let p2 = parser.parse(Data([0x03, 0x12, 0xF1, 0xF2, 0xF3]), at: t0.addingTimeInterval(2))
        #expect(p2.count == 1)
        #expect(p2.first?.channel == .ch1)
        #expect(p2.first?.pressType == .single)

        // 释放态 0x00 不触发事件，但刷新基线；随后再次收到相同字节 0x12 可正常触发
        let released = parser.parse(Data([0x04, 0x00, 0xF1, 0xF2, 0xF3]), at: t0.addingTimeInterval(3))
        #expect(released.isEmpty)

        let repressed = parser.parse(Data([0x05, 0x12, 0xF1, 0xF2, 0xF3]), at: t0.addingTimeInterval(4))
        #expect(repressed.count == 1)
        #expect(repressed.first?.channel == .ch1)
        #expect(repressed.first?.pressType == .single)

        // 中途异常 2 字节短包不影响既有基线
        #expect(parser.parse(Data([0x06, 0x20]), at: t0.addingTimeInterval(5)).isEmpty)
        let afterShort = parser.parse(Data([0x07, 0x13, 0xF1, 0xF2, 0xF3]), at: t0.addingTimeInterval(6))
        #expect(afterShort.count == 1)
        #expect(afterShort.first?.pressType == .single)

        // 重置基线后，下一包重新作为基线绝不触发，再下一包正常触发
        parser.resetBaseline()
        let postResetBaseline = parser.parse(Data([0x08, 0x14, 0x21, 0xF0, 0xF0]), at: t0.addingTimeInterval(7))
        #expect(postResetBaseline.isEmpty)

        let postResetPress = parser.parse(Data([0x09, 0x15, 0x21, 0xF0, 0xF0]), at: t0.addingTimeInterval(8))
        #expect(postResetPress.count == 1)
        #expect(postResetPress.first?.channel == .ch1)
        #expect(postResetPress.first?.pressType == .single)
    }

    // MARK: - 2. Di2ButtonActionMap 与旧版 RideSettings JSON 兼容测试

    @Test("Di2ButtonActionMap 仅含无操作与播报实时数据两项，默认仅 Ch1 单击播报且 100% 兼容旧版 RideSettings JSON")
    func actionMapDefaultsMutationAndLegacyRideSettingsDecoding() throws {
        // 严禁引入 Apple Music 或多余动作：Di2Action 仅包含 .none 与 .announceRideMetrics
        #expect(Di2Action.allCases == [.none, .announceRideMetrics])

        let defaultMap = Di2ButtonActionMap.default
        #expect(defaultMap.action(for: .ch1, pressType: .single) == .announceRideMetrics)
        #expect(defaultMap.action(for: .ch1, pressType: .double) == .none)
        #expect(defaultMap.action(for: .ch1, pressType: .long) == .none)
        #expect(defaultMap.action(for: .ch2, pressType: .single) == .none)
        #expect(defaultMap.action(for: .ch2, pressType: .double) == .none)
        #expect(defaultMap.action(for: .ch2, pressType: .long) == .none)
        #expect(defaultMap.action(for: .ch3, pressType: .single) == .none)
        #expect(defaultMap.action(for: .ch4, pressType: .long) == .none)

        var customMap = defaultMap
        customMap.setAction(.none, for: .ch1, pressType: .single)
        customMap.setAction(.announceRideMetrics, for: .ch2, pressType: .long)
        #expect(customMap.action(for: .ch1, pressType: .single) == .none)
        #expect(customMap.action(for: .ch2, pressType: .long) == .announceRideMetrics)

        let encodedMap = try JSONEncoder().encode(customMap)
        let decodedMap = try JSONDecoder().decode(Di2ButtonActionMap.self, from: encodedMap)
        #expect(decodedMap == customMap)

        // 旧版 RideSettings JSON（不含 pairedDi2Device / di2ActionMap）无损解码
        let legacyJSON = """
        {
          "riderWeightKg": 68.5,
          "bikeWeightKg": 8.2,
          "bikeType": "road",
          "maxHeartRate": 192,
          "restingHeartRate": 54,
          "audioCueMode": "soundEffect"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(RideSettings.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.pairedDi2Device == nil)
        #expect(decodedLegacy.di2ActionMap == .default)
        #expect(decodedLegacy.riderWeightKg == 68.5)

        // 含 Di2 绑定与自定义按键映射的 RideSettings 往返持久化
        var withDi2 = decodedLegacy
        withDi2.pairedDi2Device = Di2DeviceBinding(
            peripheralUUID: UUID().uuidString,
            name: "RD-R7150",
            lastBatteryLevel: 85,
            lastBatteryUpdatedAt: baseDate
        )
        withDi2.di2ActionMap = customMap
        let reEncoded = try JSONEncoder().encode(withDi2)
        let reDecoded = try JSONDecoder().decode(RideSettings.self, from: reEncoded)
        #expect(reDecoded.pairedDi2Device == withDi2.pairedDi2Device)
        #expect(reDecoded.di2ActionMap == customMap)
    }

    // MARK: - 3. CoreBluetoothDi2Service 惰性初始化与双层退后台防漏电测试

    @Test("CoreBluetoothDi2Service 惰性初始化，非骑行态退后台强断连且骑行态 .rideSession 退后台 100% 保活")
    func di2ServiceLazyInitAndBackgroundDisconnectPolicy() async throws {
        let token = UUID()

        // 纯逻辑守卫矩阵验证
        let nonRideBg = Di2BLEConnectionGuard.actionForDidEnterBackground(
            activeScope: .settingsVerification(token: token),
            isUserScanning: true
        )
        #expect(nonRideBg.shouldDisconnectNonRidingSession == true)
        #expect(nonRideBg.shouldStopUserScan == true)

        let rideBg = Di2BLEConnectionGuard.actionForDidEnterBackground(
            activeScope: .rideSession(token: token),
            isUserScanning: false
        )
        #expect(rideBg.shouldDisconnectNonRidingSession == false)
        #expect(rideBg.shouldStopUserScan == false)

        // 退避阶梯 1s -> 2s -> 5s
        #expect(Di2BLEConnectionGuard.reconnectBackoffDelay(forFailureCount: 1) == 1.0)
        #expect(Di2BLEConnectionGuard.reconnectBackoffDelay(forFailureCount: 2) == 2.0)
        #expect(Di2BLEConnectionGuard.reconnectBackoffDelay(forFailureCount: 3) == 5.0)
        #expect(Di2BLEConnectionGuard.reconnectBackoffDelay(forFailureCount: 6) == 5.0)

        // 未绑定且未扫描前绝不初始化 CBCentralManager
        let service = CoreBluetoothDi2Service()
        #expect(await service.hasInitializedCentralManager == false)
        await service.handleApplicationDidEnterBackground()
        #expect(await service.hasInitializedCentralManager == false)
        #expect(await service.currentConnectionState() == .disconnected)
        #expect(await service.readBatteryLevel() == nil)
        await service.disconnect()
        #expect(await service.hasInitializedCentralManager == false)

        let device = Di2DeviceBinding(
            peripheralUUID: UUID().uuidString,
            name: "RD-R7150",
            lastBatteryLevel: 80
        )

        // 非骑行设置页验证态退后台 -> 强制物理断连并清零作用域
        let verificationToken = UUID()
        _ = try await service.connect(to: device, sessionToken: verificationToken)
        #expect(await service.activeSessionScopeForTesting == .settingsVerification(token: verificationToken))

        await service.handleApplicationDidEnterBackground()
        #expect(await service.activeSessionScopeForTesting == .none)
        let stateAfterBg = await service.currentConnectionState()
        #expect(stateAfterBg == .disconnected || stateAfterBg == .bluetoothUnavailable)

        // 活跃骑行态 .rideSession 退后台 -> 保持活跃绝不被误断
        _ = try await service.startSessionMonitoring(for: device)
        let activeRideScope = await service.activeSessionScopeForTesting
        guard case .rideSession = activeRideScope else {
            Issue.record("Expected active rideSession scope before background transition")
            return
        }

        await service.handleApplicationDidEnterBackground()
        #expect(await service.activeSessionScopeForTesting == activeRideScope)

        await service.disconnect()
        #expect(await service.activeSessionScopeForTesting == .none)
    }

    @Test("CoreBluetoothDi2Service 非骑行态断连清零 connectionMode 杜绝幽灵重连，骑行态不受影响")
    func di2NonRideTerminalDisconnectClearsConnectionMode() async throws {
        let token = UUID()
        #expect(Di2BLEConnectionGuard.scopeAfterNonRideTerminalEvent(activeScope: .settingsVerification(token: token)) == .none)
        #expect(Di2BLEConnectionGuard.scopeAfterNonRideTerminalEvent(activeScope: .none) == .none)
        #expect(Di2BLEConnectionGuard.scopeAfterNonRideTerminalEvent(activeScope: .rideSession(token: token)) == .rideSession(token: token))

        let service = CoreBluetoothDi2Service()
        let device = Di2DeviceBinding(
            peripheralUUID: UUID().uuidString,
            name: "RD-R7150"
        )

        // 1. 设置页验证态断连 -> connectionMode 必须清零为 .none
        let verificationToken = UUID()
        _ = try await service.connect(to: device, sessionToken: verificationToken)
        #expect(await service.activeSessionScopeForTesting == .settingsVerification(token: verificationToken))

        await service.simulateNonRideTerminalDisconnectForTesting()
        #expect(await service.activeSessionScopeForTesting == .none)
        let stateAfterTerminal = await service.currentConnectionState()
        #expect(stateAfterTerminal == .disconnected || stateAfterTerminal == .bluetoothUnavailable)

        // 2. 骑行态不受非骑行终态清理影响
        _ = try await service.startSessionMonitoring(for: device)
        let rideScope = await service.activeSessionScopeForTesting
        await service.simulateNonRideTerminalDisconnectForTesting()
        #expect(await service.activeSessionScopeForTesting == rideScope)

        await service.disconnect()
    }

    // MARK: - 4. 语音短句格式、设置页状态徽章、权限红线检查

    @Test("VoiceCueService 实时数据语音短句智能省略缺失指标，且主动播报不受声音模式关闭限制，Info.plist 零 Apple Music 权限")
    @MainActor
    func speechFormattingVoiceDriverAndNoAppleMusicPermission() async {
        // 全指标完整短句
        let fullText = RideMetricsSpeechFormatter.liveRideMetricsText(
            distanceMeters: 24_500,
            averageSpeedKmh: 28.4,
            heartRateBpm: 152,
            cadenceRpm: 88
        )
        #expect(fullText == "24.5 公里，均速 28.4，心率 152，踏频 88")

        // 无心率无踏频智能省略
        let minimalText = RideMetricsSpeechFormatter.liveRideMetricsText(
            distanceMeters: 12_340,
            averageSpeedKmh: 25.0,
            heartRateBpm: nil,
            cadenceRpm: nil
        )
        #expect(minimalText == "12.3 公里，均速 25.0")

        // 0 RPM 滑行同样省略踏频
        let coastingText = RideMetricsSpeechFormatter.liveRideMetricsText(
            distanceMeters: 5_000,
            averageSpeedKmh: 22.0,
            heartRateBpm: 140,
            cadenceRpm: 0
        )
        #expect(coastingText == "5.0 公里，均速 22.0，心率 140")

        #expect(RideMetricsSpeechFormatter.lowDi2BatteryText(percent: 20) == "电变电量偏低，剩余 20%")

        // VoiceCueService 主动按键播报与低电量提醒直接调用 speak，不受 .off 静默
        let driver = RecordingSpeechAudioDriver()
        let voiceService = VoiceCueService(driverFactory: { driver })
        await voiceService.announce(.rideStarted, mode: .off)
        #expect(driver.spokenTexts.isEmpty)

        await voiceService.announceLiveRideMetrics(
            distanceMeters: 24_500,
            averageSpeedKmh: 28.4,
            heartRateBpm: 152,
            cadenceRpm: 88
        )
        await voiceService.announceLowDi2Battery(percent: 15)
        #expect(driver.spokenTexts == [
            "24.5 公里，均速 28.4，心率 152，踏频 88",
            "电变电量偏低，剩余 15%",
        ])

        // 严格确认未加入 Apple Music 权限声明
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSAppleMusicUsageDescription") == nil)

        // 设置页 8 秒待唤醒徽章状态机
        #expect(
            Di2SettingsBadgeState.resolve(
                connectionState: .connecting,
                isAwaitingWakeup: false,
                isRidingSessionActive: false
            ) == .connecting
        )
        #expect(
            Di2SettingsBadgeState.resolve(
                connectionState: .connecting,
                isAwaitingWakeup: true,
                isRidingSessionActive: false
            ) == .awaitingWakeup
        )
        #expect(
            Di2SettingsBadgeState.resolve(
                connectionState: .connected,
                isAwaitingWakeup: true,
                isRidingSessionActive: false
            ) == .connected
        )
    }

    // MARK: - 5. CyclingSessionManager 端到端集成测试

    @Test("未绑定 Di2 设备开骑时 0 连接、0 扫描，完全不触碰蓝牙")
    @MainActor
    func unpairedDi2NeverConnectsOrScansDuringRide() async {
        let clock = Di2TestClock(baseDate)
        let location = Di2TestLocationService()
        let voice = Di2TestVoiceService()
        let di2 = StubDi2ControllerService()
        let manager = makeManager(clock: clock, location: location, voice: voice, di2: di2)

        var settings = RideSettings.default
        settings.pairedDi2Device = nil
        settings.enableAutoSync = false

        await manager.startRide(settings: settings)

        #expect(await di2.startScanningCount == 0)
        #expect(await di2.connectCount == 0)
        #expect(await di2.startSessionMonitoringCount == 0)
        #expect(manager.liveState.di2ConnectionState == .disconnected)
        #expect(manager.liveState.di2BatteryLevel == nil)
        #expect(manager.liveState.lastDi2ButtonEvent == nil)

        await manager.discardRide()
    }

    @Test("已绑定 Di2 开骑定向连接、按键命中播报实时数据与 1.5s 防抖、<= 20% 低电量仅提醒一次，结束骑行第一时间物理断连")
    @MainActor
    func pairedDi2RideLifecycleAnnouncementThrottleLowBatteryAndDisconnect() async throws {
        let clock = Di2TestClock(baseDate)
        let location = Di2TestLocationService()
        let workout = Di2TestWorkoutService()
        let voice = Di2TestVoiceService()
        let di2 = StubDi2ControllerService()
        let manager = makeManager(
            clock: clock,
            location: location,
            workout: workout,
            voice: voice,
            di2: di2
        )
        let modelContext = try makeModelContext()

        var persistedSettings: [RideSettings] = []
        manager.onSettingsCalibrated = { updated in
            persistedSettings.append(updated)
        }

        let boundUUID = UUID().uuidString
        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.audioCueMode = .off
        settings.pairedDi2Device = Di2DeviceBinding(
            peripheralUUID: boundUUID,
            name: "RD-R7150",
            lastBatteryLevel: 50,
            lastBatteryUpdatedAt: baseDate.addingTimeInterval(-3600)
        )
        settings.di2ActionMap = .default

        await manager.startRide(settings: settings)

        // 1. 仅按唯一 boundUUID 定向建连，零盲扫
        #expect(await di2.startScanningCount == 0)
        #expect(await di2.connectCount == 0)
        #expect(await di2.startSessionMonitoringCount == 1)
        #expect(await di2.monitoredDevices.map(\.peripheralUUID) == [boundUUID])
        #expect(manager.liveState.di2BatteryLevel == 50)

        // 2. 构造实时骑行数据（距离、均速、活跃心率、踏频）
        manager.liveState.totalDistance = 24_500
        manager.liveState.averageMovingSpeed = 28.4 / 3.6
        manager.liveState.currentCadence = 88
        await workout.emit(WorkoutMetricsSample(timestamp: baseDate.addingTimeInterval(1), heartRate: 152, activeCalories: nil))
        await waitForMainActorStreamDelivery()

        // 3. 按下 Ch1 单击（默认映射为 .announceRideMetrics）-> 触发实时语音播报
        let tPress1 = baseDate.addingTimeInterval(5.0)
        let press1 = Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: tPress1)
        await di2.emitSample(
            Di2TelemetrySample(
                timestamp: tPress1,
                connectionState: .connected,
                buttonEvents: [press1]
            )
        )
        await waitForMainActorStreamDelivery()
        await manager.flushPendingEffects()

        #expect(manager.liveState.di2ConnectionState == .connected)
        #expect(manager.liveState.lastDi2ButtonEvent == press1)
        let firstBatch = await voice.liveMetricsAnnouncements
        #expect(firstBatch.count == 1)
        #expect(firstBatch.first?.distanceMeters == 24_500)
        #expect(abs((firstBatch.first?.averageSpeedKmh ?? 0) - 28.4) < 0.01)
        #expect(firstBatch.first?.heartRateBpm == 152)
        #expect(firstBatch.first?.cadenceRpm == 88)

        // 4. 0.8s 内连按 Ch1 单击 -> 被 1.5s 防抖节流拦截，不重复播报
        let tPressBounce = tPress1.addingTimeInterval(0.8)
        await di2.emitSample(
            Di2TelemetrySample(
                timestamp: tPressBounce,
                connectionState: .connected,
                buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: tPressBounce)]
            )
        )
        await waitForMainActorStreamDelivery()
        await manager.flushPendingEffects()
        #expect((await voice.liveMetricsAnnouncements).count == 1)

        // 5. 按下默认映射为 .none 的 Ch2 单击 -> 不触发播报
        let tPressCh2 = tPress1.addingTimeInterval(2.0)
        await di2.emitSample(
            Di2TelemetrySample(
                timestamp: tPressCh2,
                connectionState: .connected,
                buttonEvents: [Di2ButtonEvent(channel: .ch2, pressType: .single, timestamp: tPressCh2)]
            )
        )
        await waitForMainActorStreamDelivery()
        await manager.flushPendingEffects()
        #expect((await voice.liveMetricsAnnouncements).count == 1)

        // 6. 超过 1.5s 后再次按下 Ch1 单击 -> 正常触发第二次播报
        let tPress2 = tPress1.addingTimeInterval(2.5)
        await di2.emitSample(
            Di2TelemetrySample(
                timestamp: tPress2,
                connectionState: .connected,
                buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: tPress2)]
            )
        )
        await waitForMainActorStreamDelivery()
        await manager.flushPendingEffects()
        #expect((await voice.liveMetricsAnnouncements).count == 2)

        // 7. 首次收到 <= 20% 电变电量 -> 刷新 liveState、持久化至 RideSettings 且触发一次低电量提醒
        let tBattery1 = baseDate.addingTimeInterval(10.0)
        await di2.emitBattery(20, at: tBattery1)
        await waitForMainActorStreamDelivery()
        await manager.flushPendingEffects()

        #expect(manager.liveState.di2BatteryLevel == 20)
        #expect(manager.currentSettings.pairedDi2Device?.lastBatteryLevel == 20)
        #expect(persistedSettings.last?.pairedDi2Device?.lastBatteryLevel == 20)
        #expect(await voice.lowBatteryAnnouncements == [20])

        // 同场骑行再次收到 15% 低电量 -> 更新电量显示，但绝不重复播报低电量语音
        let tBattery2 = baseDate.addingTimeInterval(80.0)
        await di2.emitBattery(15, at: tBattery2)
        await waitForMainActorStreamDelivery()
        await manager.flushPendingEffects()

        #expect(manager.liveState.di2BatteryLevel == 15)
        #expect(await voice.lowBatteryAnnouncements == [20])

        // 8. finishRide 第一时间物理断连
        clock.set(baseDate.addingTimeInterval(90.0))
        _ = try await manager.finishRide(modelContext: modelContext)
        #expect(await di2.disconnectCount == 1)
        #expect(manager.liveState.di2ConnectionState == .disconnected)
        #expect(manager.liveState.lastDi2ButtonEvent == nil)
    }

    @Test("discardRide、resumeFromCheckpoint 与 finishFromCheckpoint 完整管理 Di2 物理断连与恢复连接")
    @MainActor
    func discardAndCheckpointFlowsManageDi2ConnectionCleanly() async throws {
        let clock = Di2TestClock(baseDate)
        let location = Di2TestLocationService()
        let voice = Di2TestVoiceService()
        let di2 = StubDi2ControllerService()
        let manager = makeManager(clock: clock, location: location, voice: voice, di2: di2)
        let modelContext = try makeModelContext()

        let boundUUID = UUID().uuidString
        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.pairedDi2Device = Di2DeviceBinding(
            peripheralUUID: boundUUID,
            name: "RD-R7150",
            lastBatteryLevel: 70
        )

        // 1. 开骑后放弃骑行 -> 第一时间物理断连
        await manager.startRide(settings: settings)
        #expect(await di2.startSessionMonitoringCount == 1)
        await manager.discardRide()
        #expect(await di2.disconnectCount == 1)
        #expect(manager.liveState.di2ConnectionState == .disconnected)

        // 2. 断点恢复 -> 无感重连唯一 boundUUID
        let checkpoint = RideCheckpoint(
            rideID: UUID(),
            startDate: baseDate,
            savedAt: baseDate.addingTimeInterval(30),
            state: .riding,
            trackPoints: [
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(10),
                    latitude: 31.57,
                    longitude: 120.28,
                    altitude: 10,
                    horizontalAccuracy: 5,
                    speed: 8,
                    distanceFromStart: 80
                )
            ],
            movingTime: 30,
            elapsedTime: 30,
            totalDistance: 240,
            totalElevationGain: 0,
            totalElevationLoss: 0,
            currentAltitude: 10,
            maxSpeed: 8,
            heartRateStats: HeartRateMetricsProcessor().exportCheckpointStats(),
            powerStats: PowerCalorieEstimator().exportCheckpointStats(),
            settings: settings
        )

        await manager.resumeFromCheckpoint(checkpoint)
        #expect(await di2.startSessionMonitoringCount == 2)
        #expect(await di2.monitoredDevices.last?.peripheralUUID == boundUUID)
        await manager.discardRide()
        #expect(await di2.disconnectCount == 2)

        // 3. 断点直存 finishFromCheckpoint -> 第一时间物理断连
        _ = try await manager.finishFromCheckpoint(checkpoint, modelContext: modelContext)
        #expect(await di2.disconnectCount == 3)
    }
}

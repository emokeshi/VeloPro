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

    @Test("ShimanoDi2ButtonParser 首包真实按键立即触发不吞键，完整解析 Ch1/Ch2 单双击与长按并去重同态帧")
    func parserEstablishesBaselineAndParsesSingleDoubleLongPresses() {
        var parser = ShimanoDi2ButtonParser()
        let t0 = baseDate

        // 首包若已是真实按压（0x11 / 0x41），第 1 下立刻触发绝不吞键
        let firstPressEvents = parser.parse(Data([0x01, 0x11, 0x41, 0xF0, 0xF0]), at: t0)
        #expect(firstPressEvents.count == 2)
        #expect(firstPressEvents[0].channel == .ch1)
        #expect(firstPressEvents[0].pressType == .single)
        #expect(firstPressEvents[1].channel == .ch2)
        #expect(firstPressEvents[1].pressType == .double)

        // 相同通道值重复到达正常去重不重复触发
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

    @Test("ShimanoDi2ButtonParser 兼容 2 字节报文（含 15 03 -> 16 03 -> 17 03）、忽略 0xF0/0x00 与重连首下即响")
    func parserIgnoresUnmappedReleasedShortPacketsAndHandlesReset() {
        var parser = ShimanoDi2ButtonParser()
        let t0 = baseDate

        // 0/1 字节异常短包直接忽略且不建立脏基线
        #expect(parser.parse(Data(), at: t0).isEmpty)
        #expect(parser.parse(Data([0x01]), at: t0).isEmpty)

        // 2 字节空闲（0x00）与未映射（0xF0）仅静默建基线，不触发
        #expect(parser.parse(Data([0x01, 0x00]), at: t0).isEmpty)
        #expect(parser.parse(Data([0x02, 0xF0]), at: t0).isEmpty)

        // 2 字节标准高 4 位按键首下立即触发，且同态重复去重
        let twoByteSingle = parser.parse(Data([0x03, 0x11]), at: t0.addingTimeInterval(0.5))
        #expect(twoByteSingle.count == 1)
        #expect(twoByteSingle.first?.channel == .ch1)
        #expect(twoByteSingle.first?.pressType == .single)
        #expect(parser.parse(Data([0x04, 0x11]), at: t0.addingTimeInterval(0.6)).isEmpty)

        // 实车 2 字节紧缩按键帧 15 03 -> 16 03 -> 17 03 每次均触发，完全相同帧去重
        var compactParser = ShimanoDi2ButtonParser()
        let c1 = compactParser.parse(Data([0x15, 0x03]), at: t0)
        #expect(c1.count == 1)
        #expect(c1.first?.channel == .ch1)
        #expect(c1.first?.pressType == .single)
        #expect(compactParser.parse(Data([0x15, 0x03]), at: t0.addingTimeInterval(0.1)).isEmpty)
        let c2 = compactParser.parse(Data([0x16, 0x03]), at: t0.addingTimeInterval(1))
        #expect(c2.count == 1)
        let c3 = compactParser.parse(Data([0x17, 0x03]), at: t0.addingTimeInterval(2))
        #expect(c3.count == 1)

        // 合法 3 字节空闲首包建立 Ch1/Ch2 基线
        parser.resetBaseline()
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

        // 重置基线（模拟重连）后，第 1 下真实按键立即触发绝不吞键，随后同态重复去重
        parser.resetBaseline()
        let postResetFirstPress = parser.parse(Data([0x08, 0x14, 0x00, 0xF0, 0xF0]), at: t0.addingTimeInterval(7))
        #expect(postResetFirstPress.count == 1)
        #expect(postResetFirstPress.first?.channel == .ch1)
        #expect(postResetFirstPress.first?.pressType == .single)
        #expect(parser.parse(Data([0x09, 0x14, 0x00, 0xF0, 0xF0]), at: t0.addingTimeInterval(8)).isEmpty)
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
        #expect(decodedLegacy.di2SpeedAnnouncementMode == .averageSpeed)
        #expect(decodedLegacy.riderWeightKg == 68.5)

        // 含 Di2 绑定、播报速度模式与自定义按键映射的 RideSettings 往返持久化
        var withDi2 = decodedLegacy
        withDi2.pairedDi2Device = Di2DeviceBinding(
            peripheralUUID: UUID().uuidString,
            name: "RD-R7150",
            lastBatteryLevel: 85,
            lastBatteryUpdatedAt: baseDate
        )
        withDi2.di2ActionMap = customMap
        withDi2.di2SpeedAnnouncementMode = .currentSpeed
        let reEncoded = try JSONEncoder().encode(withDi2)
        let reDecoded = try JSONDecoder().decode(RideSettings.self, from: reEncoded)
        #expect(reDecoded.pairedDi2Device == withDi2.pairedDi2Device)
        #expect(reDecoded.di2ActionMap == customMap)
        #expect(reDecoded.di2SpeedAnnouncementMode == .currentSpeed)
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
        // 全指标完整短句（平均速度 vs 当前时速）
        let fullText = RideMetricsSpeechFormatter.liveRideMetricsText(
            distanceMeters: 24_500,
            averageSpeedKmh: 28.4,
            heartRateBpm: 152,
            cadenceRpm: 88
        )
        #expect(fullText == "24.5 公里，均速 28.4，心率 152，踏频 88")

        let currentSpeedText = RideMetricsSpeechFormatter.liveRideMetricsText(
            distanceMeters: 24_500,
            averageSpeedKmh: 28.4,
            currentSpeedKmh: 31.2,
            speedMode: .currentSpeed,
            heartRateBpm: 152,
            cadenceRpm: 88
        )
        #expect(currentSpeedText == "24.5 公里，时速 31.2，心率 152，踏频 88")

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

        #expect(RideMetricsSpeechFormatter.lowDi2BatteryText() == "电变主电池电量偏低")
        #expect(RideMetricsSpeechFormatter.lowDi2BatteryText(percent: 18) == "电变主电池电量偏低")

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
            "电变主电池电量偏低",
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

        // 4. 1.2s 内连按 Ch1 单击 -> 被 2.0s 防抖节流拦截，保护在途合成不被误取消
        #expect(CyclingSessionManager.di2AnnouncementThrottleSeconds == 2.0)
        let tPressBounce = tPress1.addingTimeInterval(1.2)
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
        let tPressCh2 = tPress1.addingTimeInterval(1.0)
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

        // 6. 超过 2.0s 后再次按下 Ch1 单击 -> 正常触发第二次播报
        let tPress2 = tPress1.addingTimeInterval(2.2)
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

    // MARK: - 6. 0x2AC1 实时档位解码、传动配置与 5Hz 心跳去重测试

    @Test("ShimanoDi2GearParser 精确解析实车 17 字节样本、1档=34T、12档=11T、双盘样本与畸形越界防护")
    func gearParserDecodesRealBikeSampleCassetteMappingAndDoubleChainring() throws {
        // 实车 RD-R7150 967 抓包 17 字节真实样本：00 00 03 FF FF 04 0C 80 80 80 FC EE 12 FF FF 12 00
        let realBikeSample = Data([
            0x00, 0x00, 0x03, 0xFF, 0xFF, 0x04, 0x0C,
            0x80, 0x80, 0x80, 0xFC, 0xEE, 0x12, 0xFF, 0xFF, 0x12, 0x00,
        ])
        let parsedReal = ShimanoDi2GearParser.parse(data: realBikeSample)
        #expect(parsedReal == Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12))

        // 默认传动配置：单盘 52T + 11-34T 12 速飞轮
        let defaultDrivetrain = Di2DrivetrainConfig.default1x52
        #expect(defaultDrivetrain.specSummaryLabel == "52T · 11-34T")

        // 0x01 = 最轻最大飞轮 34T，0x04 = 24T，0x0C = 最重最小飞轮 11T
        let gear1Packet = Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x01, 0x0C, 0x80])
        let parsedGear1 = try #require(ShimanoDi2GearParser.parse(data: gear1Packet))
        let resolvedGear1 = try #require(
            defaultDrivetrain.resolveGear(
                frontIndex: parsedGear1.frontGearIndex,
                rearIndex: parsedGear1.rearGearIndex
            )
        )
        #expect(resolvedGear1.frontTeeth == 52)
        #expect(resolvedGear1.rearTeeth == 34)
        #expect(abs(resolvedGear1.ratio - (52.0 / 34.0)) < 1e-6)

        let resolvedGear4 = try #require(
            defaultDrivetrain.resolveGear(
                frontIndex: parsedReal?.frontGearIndex,
                rearIndex: parsedReal?.rearGearIndex ?? 0
            )
        )
        #expect(resolvedGear4.frontTeeth == 52)
        #expect(resolvedGear4.rearTeeth == 24)

        let gear12Packet = Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x0C, 0x0C, 0x80])
        let parsedGear12 = try #require(ShimanoDi2GearParser.parse(data: gear12Packet))
        let resolvedGear12 = try #require(
            defaultDrivetrain.resolveGear(
                frontIndex: parsedGear12.frontGearIndex,
                rearIndex: parsedGear12.rearGearIndex
            )
        )
        #expect(resolvedGear12.frontTeeth == 52)
        #expect(resolvedGear12.rearTeeth == 11)
        #expect(abs(resolvedGear12.ratio - (52.0 / 11.0)) < 1e-6)

        // 双盘 2x（52-36T + 11-30T）：front=1 小盘 36T，front=2 大盘 52T
        let doubleDrivetrain = Di2DrivetrainConfig(
            chainring: .double2x(smallTeeth: 36, largeTeeth: 52),
            cassettePreset: .shimano12s11to30
        )
        let doubleSmallPacket = Data([0x00, 0x00, 0x03, 0x01, 0x02, 0x01, 0x0C])
        let parsedDoubleSmall = try #require(ShimanoDi2GearParser.parse(data: doubleSmallPacket))
        #expect(parsedDoubleSmall == Di2GearState(frontGearIndex: 1, rearGearIndex: 1, maxRearGears: 12))
        let resolvedDoubleSmall = try #require(
            doubleDrivetrain.resolveGear(
                frontIndex: parsedDoubleSmall.frontGearIndex,
                rearIndex: parsedDoubleSmall.rearGearIndex
            )
        )
        #expect(resolvedDoubleSmall.frontTeeth == 36)
        #expect(resolvedDoubleSmall.rearTeeth == 30)

        let doubleLargePacket = Data([0x00, 0x00, 0x03, 0x02, 0x02, 0x07, 0x0C])
        let parsedDoubleLarge = try #require(ShimanoDi2GearParser.parse(data: doubleLargePacket))
        let resolvedDoubleLarge = try #require(
            doubleDrivetrain.resolveGear(
                frontIndex: parsedDoubleLarge.frontGearIndex,
                rearIndex: parsedDoubleLarge.rearGearIndex
            )
        )
        #expect(resolvedDoubleLarge.frontTeeth == 52)
        #expect(resolvedDoubleLarge.rearTeeth == 16)

        // 畸形与越界包必须安全返回 nil
        #expect(ShimanoDi2GearParser.parse(data: Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x04])) == nil) // < 7 字节
        #expect(ShimanoDi2GearParser.parse(data: Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x00, 0x0C])) == nil) // rear == 0
        #expect(ShimanoDi2GearParser.parse(data: Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x0D, 0x0C])) == nil) // rear > max
        #expect(ShimanoDi2GearParser.parse(data: Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x04, 0x07])) == nil) // max < 8
        #expect(ShimanoDi2GearParser.parse(data: Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x04, 0x0E])) == nil) // max > 13
        #expect(ShimanoDi2GearParser.parse(data: Data([0x00, 0x00, 0x03, 0x05, 0x02, 0x04, 0x0C])) == nil) // front 越界
    }

    @Test("CoreBluetoothDi2Service 对 0x2AC1 5Hz 重复相同心跳底层去重仅发一次，真实换挡立即下发")
    func di2ServiceDeduplicates5HzGearHeartbeatsAndEmitsShiftsImmediately() async throws {
        let gear4Frame = Data([
            0x00, 0x00, 0x03, 0xFF, 0xFF, 0x04, 0x0C,
            0x80, 0x80, 0x80, 0xFC, 0xEE, 0x12, 0xFF, 0xFF, 0x12, 0x00,
        ])
        let gear5Frame = Data([
            0x00, 0x00, 0x03, 0xFF, 0xFF, 0x05, 0x0C,
            0x80, 0x80, 0x80, 0xFC, 0xEE, 0x12, 0xFF, 0xFF, 0x12, 0x00,
        ])
        let gear7Frame = Data([
            0x00, 0x00, 0x03, 0xFF, 0xFF, 0x07, 0x0C,
            0x80, 0x80, 0x80, 0xFC, 0xEE, 0x12, 0xFF, 0xFF, 0x12, 0x00,
        ])
        let malformedFrame = Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x00, 0x0C])

        // 1. 纯值类型去重器确定性验证：连续 50 帧相同 5Hz 心跳仅放行 1 次，断连 reset 后重新放行首帧
        var deduplicator = ShimanoDi2GearDeduplicator()
        var directEmitted: [Di2GearState] = []
        for _ in 0..<50 {
            if let gear = deduplicator.ingest(gear4Frame) {
                directEmitted.append(gear)
            }
        }
        #expect(deduplicator.ingest(malformedFrame) == nil)
        #expect(deduplicator.ingest(gear4Frame) == nil)
        if let shifted = deduplicator.ingest(gear5Frame) {
            directEmitted.append(shifted)
        }
        deduplicator.reset()
        if let afterReconnect = deduplicator.ingest(gear5Frame) {
            directEmitted.append(afterReconnect)
        }
        #expect(directEmitted == [
            Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12),
            Di2GearState(frontGearIndex: nil, rearGearIndex: 5, maxRearGears: 12),
            Di2GearState(frontGearIndex: nil, rearGearIndex: 5, maxRearGears: 12),
        ])

        // 2. CoreBluetoothDi2Service 驱动层 bleQueue -> AsyncStream 端到端去重验证
        let service = CoreBluetoothDi2Service()
        let device = Di2DeviceBinding(
            peripheralUUID: UUID().uuidString,
            name: "RDR7150 967"
        )
        let stream = try await service.startSessionMonitoring(for: device)

        // 等待模拟器 CBCentralManager 初始 XPC 状态回调落定（避免异步 .unsupported 回调在中途重置去重器）
        let deadline = Date().addingTimeInterval(0.3)
        while await service.currentConnectionState() == .connecting, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let collector = Task { () -> [Di2GearState] in
            var received: [Di2GearState] = []
            for await sample in stream {
                if let gear = sample.gearState {
                    received.append(gear)
                }
            }
            return received
        }

        // 模拟 5Hz 连续 20 帧相同的 4 档心跳：仅首帧放行
        for i in 0..<20 {
            await service.simulateGearNotificationForTesting(
                gear4Frame,
                at: baseDate.addingTimeInterval(Double(i) * 0.2)
            )
        }
        // 畸形帧被忽略且不破坏去重状态
        await service.simulateGearNotificationForTesting(malformedFrame, at: baseDate.addingTimeInterval(4.1))
        await service.simulateGearNotificationForTesting(gear4Frame, at: baseDate.addingTimeInterval(4.2))

        // 真实换至 5 档（再重复 5 帧）
        for i in 0..<5 {
            await service.simulateGearNotificationForTesting(
                gear5Frame,
                at: baseDate.addingTimeInterval(5.0 + Double(i) * 0.2)
            )
        }

        // 真实换至 7 档，随后切回 4 档
        await service.simulateGearNotificationForTesting(gear7Frame, at: baseDate.addingTimeInterval(7.0))
        await service.simulateGearNotificationForTesting(gear4Frame, at: baseDate.addingTimeInterval(8.0))

        await service.disconnect()
        let emitted = await collector.value

        #expect(emitted == [
            Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12),
            Di2GearState(frontGearIndex: nil, rearGearIndex: 5, maxRearGears: 12),
            Di2GearState(frontGearIndex: nil, rearGearIndex: 7, maxRearGears: 12),
            Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12),
        ])
    }

    @Test("CoreBluetoothDi2Service 对 0x2A19 主电池 100→99/90 真实直读不卡滞并过滤越界异常字节")
    func di2MainBatteryDirectReadDoesNotLagAt100() async throws {
        final class BatteryRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var levels: [Int] = []

            func record(_ level: Int) {
                lock.lock()
                levels.append(level)
                lock.unlock()
            }

            func snapshot() -> [Int] {
                lock.lock()
                defer { lock.unlock() }
                return levels
            }
        }

        let service = CoreBluetoothDi2Service()
        let recorder = BatteryRecorder()
        await service.setBatteryLevelHandler { level, _ in
            recorder.record(level)
        }

        let device = Di2DeviceBinding(
            peripheralUUID: UUID().uuidString,
            name: "RDR7150 967",
            lastBatteryLevel: 100
        )
        let stream = try await service.startSessionMonitoring(for: device)

        let deadline = Date().addingTimeInterval(0.3)
        while await service.currentConnectionState() == .connecting, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let collector = Task { () -> [Int] in
            var received: [Int] = []
            for await sample in stream {
                if let battery = sample.batteryLevel {
                    received.append(battery)
                }
            }
            return received
        }

        await service.simulateBatteryValueForTesting(Data([99]), at: baseDate.addingTimeInterval(1.8))
        await service.simulateBatteryValueForTesting(Data([101]), at: baseDate.addingTimeInterval(2.0))
        await service.simulateBatteryValueForTesting(Data([90]), at: baseDate.addingTimeInterval(3.0))

        await service.disconnect()
        let streamLevels = await collector.value

        #expect(recorder.snapshot() == [99, 90])
        #expect(streamLevels == [99, 90])
    }

    // MARK: - 7. E-TUBE 齿比分析引擎（RideGearAnalyticsProcessor）测试

    @Test("RideGearAnalyticsProcessor 精准计算换挡防抖、主力齿比、12 档占比、剔除红灯静止点并联动均速与非零均踏频")
    func gearAnalyticsComputesShiftsMostUsedRatioExcludesStationaryAndLinksSpeedCadence() throws {
        // 历史无档位轨迹返回 nil
        let legacyPoints = [
            TrackPoint(
                timestamp: baseDate,
                latitude: 31.57,
                longitude: 120.28,
                altitude: 10,
                horizontalAccuracy: 5,
                speed: 8.0,
                distanceFromStart: 0
            ),
        ]
        #expect(RideGearAnalyticsProcessor.analyze(trackPoints: legacyPoints) == nil)

        var points: [TrackPoint] = []
        var t = baseDate
        var dist = 0.0

        func appendPoint(
            speedMps: Double,
            rearIndex: Int,
            rearTeeth: Int,
            cadence: Int?
        ) {
            points.append(
                TrackPoint(
                    timestamp: t,
                    latitude: 31.57,
                    longitude: 120.28 + dist * 1e-5,
                    altitude: 10,
                    horizontalAccuracy: 5,
                    speed: speedMps,
                    estimatedPower: 180,
                    distanceFromStart: dist,
                    cadence: cadence,
                    frontGearIndex: nil,
                    rearGearIndex: rearIndex,
                    frontGearTeeth: 52,
                    rearGearTeeth: rearTeeth
                )
            )
            t = t.addingTimeInterval(1.0)
            dist += max(0, speedMps)
        }

        // 阶段 1：6 拍在 7 档（52×17T），其中第 3 拍插入 1 拍孤立毛刺跳 8 档再跳回 7 档 -> 防抖不计换挡
        // 速度统一 8.0 m/s（28.8 km/h），踏频包含 90、0（滑行，必须剔除）、90、80、80
        appendPoint(speedMps: 8.0, rearIndex: 7, rearTeeth: 17, cadence: 90)
        appendPoint(speedMps: 8.0, rearIndex: 7, rearTeeth: 17, cadence: 0)
        appendPoint(speedMps: 8.0, rearIndex: 8, rearTeeth: 15, cadence: 90) // 单拍毛刺
        appendPoint(speedMps: 8.0, rearIndex: 7, rearTeeth: 17, cadence: 90)
        appendPoint(speedMps: 8.0, rearIndex: 7, rearTeeth: 17, cadence: 80)
        appendPoint(speedMps: 8.0, rearIndex: 7, rearTeeth: 17, cadence: 80)

        // 阶段 2：红灯静止 10 拍在 1 档（52×34T，speed = 0.2 m/s < 0.7 m/s）-> 必须完全剔除，绝不虚增 1 档占比
        for _ in 0..<10 {
            appendPoint(speedMps: 0.2, rearIndex: 1, rearTeeth: 34, cadence: 0)
        }

        // 阶段 3：4 拍在 9 档（52×14T），速度 10.0 m/s（36.0 km/h），踏频 95 RPM（1 次有效后拨换挡）
        for _ in 0..<4 {
            appendPoint(speedMps: 10.0, rearIndex: 9, rearTeeth: 14, cadence: 95)
        }

        let summary = try #require(
            RideGearAnalyticsProcessor.analyze(
                trackPoints: points,
                fallbackDrivetrain: .default1x52
            )
        )

        #expect(summary.isSingleChainring == true)
        #expect(summary.frontTeethSummary == "52T")
        #expect(summary.cassetteLabel == "52T · 11-34T")
        #expect(summary.frontShifts == 0)
        #expect(summary.rearShifts == 1)
        #expect(summary.totalShifts == 1)
        #expect(summary.groups.count == 1)
        #expect(summary.groups[0].cogs.count == 12)
        #expect(summary.groups[0].cogs.first?.rearTeeth == 34)
        #expect(summary.groups[0].cogs.last?.rearTeeth == 11)

        // 红灯静止的 1 档时长必须为 0
        let cog1 = try #require(summary.groups[0].cogs.first(where: { $0.rearGearIndex == 1 }))
        #expect(cog1.durationSeconds == 0)
        #expect(cog1.usagePercentage == 0)

        // 主力齿比必须是 7 档（52×17T，5s 有效移动时长；8 档 1s；9 档 4s；总计 10s）
        #expect(summary.mostUsedCog.rearGearIndex == 7)
        #expect(summary.mostUsedCog.frontTeeth == 52)
        #expect(summary.mostUsedCog.rearTeeth == 17)
        #expect(abs(summary.mostUsedCog.durationSeconds - 5.0) < 1e-6)
        #expect(abs(summary.mostUsedCog.usagePercentage - 50.0) < 1e-6)
        #expect(abs((summary.mostUsedCog.averageSpeedKmh ?? 0) - 28.8) < 0.05)
        // 7 档有效非零踏频点：[90, 90, 80, 80]（0 RPM 已排除）-> 均值 85 RPM
        #expect(summary.mostUsedCog.averageCadenceRpm == 85)

        let cog9 = try #require(summary.groups[0].cogs.first(where: { $0.rearGearIndex == 9 }))
        #expect(abs(cog9.durationSeconds - 4.0) < 1e-6)
        #expect(abs(cog9.usagePercentage - 40.0) < 1e-6)
        #expect(abs((cog9.averageSpeedKmh ?? 0) - 36.0) < 0.05)
        #expect(cog9.averageCadenceRpm == 95)

        // 明细格式化文案（含踏频 / 省略踏频）
        let detailWithCadence = RideGearDetailFormatter.selectedCogLine(for: cog9)
        #expect(detailWithCadence.contains("52×14T (9档)"))
        #expect(detailWithCadence.contains("40%"))
        #expect(detailWithCadence.contains("均速 36.0 km/h"))
        #expect(detailWithCadence.contains("踏频 95 RPM"))

        let cogWithoutCadence = RideGearCogStat(
            frontGearIndex: nil,
            rearGearIndex: 7,
            frontTeeth: 52,
            rearTeeth: 17,
            gearRatio: 52.0 / 17.0,
            durationSeconds: 1104,
            usagePercentage: 26.0,
            averageSpeedKmh: 29.4,
            averageCadenceRpm: nil
        )
        let detailWithoutCadence = RideGearDetailFormatter.selectedCogLine(for: cogWithoutCadence)
        #expect(detailWithoutCadence == "52×17T (7档) · 18分24秒 (26%) · 均速 29.4 km/h")

        // 双盘 2x 分组统计（大盘 52T / 小盘 36T，各含 12 槽且正确区分前拨与后拨换挡）
        let doublePoints: [TrackPoint] = [
            TrackPoint(timestamp: baseDate, latitude: 31.57, longitude: 120.28, altitude: 10, horizontalAccuracy: 5, speed: 9.0, distanceFromStart: 0, cadence: 90, frontGearIndex: 2, rearGearIndex: 7, frontGearTeeth: 52, rearGearTeeth: 17),
            TrackPoint(timestamp: baseDate.addingTimeInterval(1), latitude: 31.5701, longitude: 120.28, altitude: 10, horizontalAccuracy: 5, speed: 9.0, distanceFromStart: 9, cadence: 90, frontGearIndex: 2, rearGearIndex: 7, frontGearTeeth: 52, rearGearTeeth: 17),
            TrackPoint(timestamp: baseDate.addingTimeInterval(2), latitude: 31.5702, longitude: 120.28, altitude: 10, horizontalAccuracy: 5, speed: 5.5, distanceFromStart: 14.5, cadence: 82, frontGearIndex: 1, rearGearIndex: 3, frontGearTeeth: 36, rearGearTeeth: 27),
            TrackPoint(timestamp: baseDate.addingTimeInterval(3), latitude: 31.5703, longitude: 120.28, altitude: 10, horizontalAccuracy: 5, speed: 5.5, distanceFromStart: 20, cadence: 82, frontGearIndex: 1, rearGearIndex: 3, frontGearTeeth: 36, rearGearTeeth: 27),
        ]
        let doubleSummary = try #require(
            RideGearAnalyticsProcessor.analyze(
                trackPoints: doublePoints,
                fallbackDrivetrain: Di2DrivetrainConfig(
                    chainring: .double2x(smallTeeth: 36, largeTeeth: 52),
                    cassettePreset: .shimano12s11to34
                )
            )
        )
        #expect(doubleSummary.isSingleChainring == false)
        #expect(doubleSummary.groups.count == 2)
        #expect(doubleSummary.groups[0].title == "大盘 52T")
        #expect(doubleSummary.groups[1].title == "小盘 36T")
        #expect(doubleSummary.frontShifts == 1)
        #expect(doubleSummary.rearShifts == 1)
        #expect(doubleSummary.totalShifts == 2)
    }

    // MARK: - 8. TrackPoint 向后兼容、裁剪与心率补捞全链路档位透传测试

    @Test("TrackPoint 旧版 JSON 无档位无损解码，RideSettings 缺齿比配置平滑回退，且裁剪/心率补捞/图表快照 100% 保留档位")
    func trackPointLegacyDecodingAndPipelinePreservation() throws {
        // 1. 旧版 TrackPoint JSON（不含 4 个档位键）无损解码
        let legacyTrackJSON = """
        {
          "timestamp": 1796200000,
          "latitude": 31.57,
          "longitude": 120.28,
          "altitude": 12.5,
          "horizontalAccuracy": 5.0,
          "speed": 8.5,
          "heartRate": 148,
          "estimatedPower": 195.0,
          "grade": 1.2,
          "distanceFromStart": 250.0,
          "cadence": 88
        }
        """
        let decodedLegacyPoint = try JSONDecoder().decode(TrackPoint.self, from: Data(legacyTrackJSON.utf8))
        #expect(decodedLegacyPoint.frontGearIndex == nil)
        #expect(decodedLegacyPoint.rearGearIndex == nil)
        #expect(decodedLegacyPoint.frontGearTeeth == nil)
        #expect(decodedLegacyPoint.rearGearTeeth == nil)
        #expect(decodedLegacyPoint.cadence == 88)

        // 旧版 RideSettings JSON 缺 di2DrivetrainConfig -> 平滑回退 .default1x52
        let legacySettingsJSON = """
        {
          "riderWeightKg": 70.0,
          "bikeWeightKg": 9.0,
          "bikeType": "road"
        }
        """
        let decodedSettings = try JSONDecoder().decode(RideSettings.self, from: Data(legacySettingsJSON.utf8))
        #expect(decodedSettings.di2DrivetrainConfig == .default1x52)

        // 2. 构造带档位轨迹点，验证 RideCropProcessor 与 RideHeartRateBackfillProcessor 100% 透传
        let gearPoints: [TrackPoint] = (0..<8).map { idx in
            TrackPoint(
                timestamp: baseDate.addingTimeInterval(Double(idx)),
                latitude: 31.57 + Double(idx) * 0.0001,
                longitude: 120.28 + Double(idx) * 0.0001,
                altitude: 10.0 + Double(idx) * 0.5,
                horizontalAccuracy: 5.0,
                speed: 8.5,
                heartRate: nil,
                estimatedPower: 185,
                grade: 1.0,
                distanceFromStart: Double(idx) * 8.5,
                cadence: 86,
                frontGearIndex: nil,
                rearGearIndex: 7,
                frontGearTeeth: 52,
                rearGearTeeth: 17
            )
        }

        // RideCropProcessor 裁剪保留档位
        let cropped = try RideCropProcessor.crop(
            trackPoints: gearPoints,
            startIndex: 1,
            endIndex: 6,
            settings: .default
        )
        #expect(cropped.trackPoints.count == 6)
        #expect(cropped.trackPoints.allSatisfy {
            $0.frontGearIndex == nil
                && $0.rearGearIndex == 7
                && $0.frontGearTeeth == 52
                && $0.rearGearTeeth == 17
        })

        // RideHeartRateBackfillProcessor.applyBackfill 回填心率时保留档位
        let rawHRSamples = [
            HeartRateRawSample(timestamp: baseDate, bpm: 142),
            HeartRateRawSample(timestamp: baseDate.addingTimeInterval(7), bpm: 156),
        ]
        let backfill = RideHeartRateBackfillProcessor.applyBackfill(
            trackPoints: gearPoints,
            rawSamples: rawHRSamples,
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(7),
            settings: .default
        )
        #expect(backfill.didBackfill == true)
        #expect(backfill.trackPoints.allSatisfy {
            $0.rearGearIndex == 7
                && $0.frontGearTeeth == 52
                && $0.rearGearTeeth == 17
        })

        // RideAnalyticsSnapshot.build 清洗路径保留档位
        let snapshot = RideAnalyticsSnapshot.build(from: gearPoints)
        #expect(snapshot.trackPoints.allSatisfy {
            $0.rearGearIndex == 7
                && $0.frontGearTeeth == 52
                && $0.rearGearTeeth == 17
        })
    }

    // MARK: - 9. CyclingSessionManager 实时档位写入与断连防污染集成测试

    @Test("CyclingSessionManager 骑行中按传动配置将实时档位写入轨迹点，断连后立即清零绝不污染后续轨迹")
    @MainActor
    func sessionManagerRecordsLiveGearsAndClearsOnDisconnect() async throws {
        let clock = Di2TestClock(baseDate)
        let location = Di2TestLocationService()
        let voice = Di2TestVoiceService()
        let di2 = StubDi2ControllerService()
        let manager = makeManager(clock: clock, location: location, voice: voice, di2: di2)

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.audioCueMode = .off
        settings.isAutoPauseEnabled = false
        settings.pairedDi2Device = Di2DeviceBinding(
            peripheralUUID: UUID().uuidString,
            name: "RDR7150 967"
        )
        settings.di2DrivetrainConfig = .default1x52

        await manager.startRide(settings: settings)

        // 先送入有效位置使 GPS 新鲜
        let t1 = baseDate.addingTimeInterval(1)
        clock.set(t1)
        await location.emit(
            LocationTelemetrySample(
                timestamp: t1,
                latitude: 31.5700,
                longitude: 120.2800,
                gpsAltitude: 10,
                horizontalAccuracy: 5,
                dopplerSpeed: 8.5,
                speedAccuracy: 0.5
            )
        )
        await waitForMainActorStreamDelivery()

        // 1. 收到 Di2 连接 + 4 档（52×24T）
        await di2.emitSample(
            Di2TelemetrySample(
                timestamp: t1,
                connectionState: .connected,
                gearState: Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentDi2Gear == Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12))

        manager.stepTick(at: t1)
        let firstPoint = try #require(manager.liveState.trackPoints.last)
        #expect(firstPoint.frontGearIndex == nil)
        #expect(firstPoint.rearGearIndex == 4)
        #expect(firstPoint.frontGearTeeth == 52)
        #expect(firstPoint.rearGearTeeth == 24)

        // 2. 换至 7 档（52×17T）并推进一步
        let t2 = baseDate.addingTimeInterval(2)
        clock.set(t2)
        await location.emit(
            LocationTelemetrySample(
                timestamp: t2,
                latitude: 31.5701,
                longitude: 120.2800,
                gpsAltitude: 10,
                horizontalAccuracy: 5,
                dopplerSpeed: 9.0,
                speedAccuracy: 0.5
            )
        )
        await di2.emitSample(
            Di2TelemetrySample(
                timestamp: t2,
                connectionState: .connected,
                gearState: Di2GearState(frontGearIndex: nil, rearGearIndex: 7, maxRearGears: 12)
            )
        )
        await waitForMainActorStreamDelivery()

        manager.stepTick(at: t2)
        let secondPoint = try #require(manager.liveState.trackPoints.last)
        #expect(secondPoint.rearGearIndex == 7)
        #expect(secondPoint.frontGearTeeth == 52)
        #expect(secondPoint.rearGearTeeth == 17)

        // 3. 电变中途断连 -> currentDi2Gear 立即清零，后续轨迹点档位必须为 nil 绝不残留 7 档
        let t3 = baseDate.addingTimeInterval(3)
        clock.set(t3)
        await location.emit(
            LocationTelemetrySample(
                timestamp: t3,
                latitude: 31.5702,
                longitude: 120.2800,
                gpsAltitude: 10,
                horizontalAccuracy: 5,
                dopplerSpeed: 9.0,
                speedAccuracy: 0.5
            )
        )
        await di2.emitSample(
            Di2TelemetrySample(
                timestamp: t3,
                connectionState: .connecting
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentDi2Gear == nil)

        manager.stepTick(at: t3)
        let thirdPoint = try #require(manager.liveState.trackPoints.last)
        #expect(thirdPoint.frontGearIndex == nil)
        #expect(thirdPoint.rearGearIndex == nil)
        #expect(thirdPoint.frontGearTeeth == nil)
        #expect(thirdPoint.rearGearTeeth == nil)

        await manager.discardRide()
        #expect(manager.liveState.currentDi2Gear == nil)
    }

    // MARK: - 8. 省电白名单红线与骑行快捷态电变状态展示测试

    @Test("Di2BLEConnectionGuard 全场景严格仅订阅 0x2AC1 与 0x2AC2，Di2QuickStatusFormatter 精准渲染档位与电变电量")
    func rideSessionCharacteristicWhitelistAndQuickStatusFormatter() {
        // 1. 无论是骑行态还是设置页验证态，均严格只发现并订阅 0x2AC1（档位）与 0x2AC2（按键），绝不触碰 0x2AC0/0x2AC3/0x2AC4
        #expect(Di2BLEConnectionGuard.targetShimanoCharacteristicUUIDs == [
            ShimanoDi2UUIDs.gearStateCharacteristic,
            ShimanoDi2UUIDs.dFlyButtonCharacteristic,
        ])
        // 后台蓝牙扫描与系统已连接检索必须显式携带非空 Shimano 主服务 UUID（禁止传 nil）
        #expect(Di2BLEConnectionGuard.targetScanServiceUUIDs == [
            ShimanoDi2UUIDs.shimanoService,
        ])

        // 2. 骑行快捷面板电变状态格式化
        let connected = Di2QuickStatusFormatter.format(
            connectionState: .connected,
            currentGear: Di2GearState(frontGearIndex: nil, rearGearIndex: 7, maxRearGears: 12),
            drivetrainConfig: .default1x52,
            liveBatteryLevel: 82,
            cachedBatteryLevel: 80
        )
        #expect(connected == .init(detailText: "52×17T · 主电池 82%", tone: .connected))

        // 低电量（<= 20%）触发红警标记
        let lowBattery = Di2QuickStatusFormatter.format(
            connectionState: .connected,
            currentGear: Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12),
            drivetrainConfig: .default1x52,
            liveBatteryLevel: 18,
            cachedBatteryLevel: 50
        )
        #expect(lowBattery == .init(detailText: "52×24T · 主电池 18%", tone: .lowBattery))

        // 未连上时回退上次缓存电量，不显示虚假实时档位
        let disconnectedWithCache = Di2QuickStatusFormatter.format(
            connectionState: .disconnected,
            currentGear: nil,
            drivetrainConfig: .default1x52,
            liveBatteryLevel: nil,
            cachedBatteryLevel: 65
        )
        #expect(disconnectedWithCache == .init(detailText: "主电池 65%", tone: .neutral))

        let btUnavailable = Di2QuickStatusFormatter.format(
            connectionState: .bluetoothUnavailable,
            currentGear: nil,
            drivetrainConfig: .default1x52,
            liveBatteryLevel: nil,
            cachedBatteryLevel: nil
        )
        #expect(btUnavailable == .init(detailText: "蓝牙不可用", tone: .warning))
    }

    @Test("非骑行态（idle / finished）下残留 Di2 按键与电量事件绝不触发语音播报、不污染状态、不创建任何骑行记录")
    @MainActor
    func idleAndPostFinishDi2EventsProduceZeroSideEffects() async throws {
        let clock = Di2TestClock(baseDate)
        let location = Di2TestLocationService()
        let voice = Di2TestVoiceService()
        let di2 = StubDi2ControllerService()
        let manager = makeManager(clock: clock, location: location, voice: voice, di2: di2)
        let modelContext = try makeModelContext()

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.audioCueMode = .off
        settings.pairedDi2Device = Di2DeviceBinding(
            peripheralUUID: UUID().uuidString,
            name: "RD-R7150",
            lastBatteryLevel: 80
        )
        settings.di2ActionMap = .default

        // 1. 未开始骑行（.idle）时：绝不连接 Di2、零记录、零播报
        #expect(manager.liveState.state == .idle)
        #expect(await di2.startSessionMonitoringCount == 0)
        let initialCount = try modelContext.fetchCount(FetchDescriptor<RideRecord>())
        #expect(initialCount == 0)

        // 2. 开骑后结束骑行（进入 .finished / .idle）-> 立即物理断连，后续残留按键或低电事件完全静默
        await manager.startRide(settings: settings)
        clock.set(baseDate.addingTimeInterval(20))
        _ = try await manager.finishRide(modelContext: modelContext)
        let countAfterFinish = try modelContext.fetchCount(FetchDescriptor<RideRecord>())
        #expect(countAfterFinish == 1)

        // 模拟结束后仍有延迟按键/低电回调到达
        let strayTime = baseDate.addingTimeInterval(25)
        await di2.emitSample(
            Di2TelemetrySample(
                timestamp: strayTime,
                connectionState: .connected,
                batteryLevel: 15,
                gearState: Di2GearState(frontGearIndex: nil, rearGearIndex: 5, maxRearGears: 12),
                buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: strayTime)]
            )
        )
        await di2.emitBattery(12, at: strayTime)
        await waitForMainActorStreamDelivery()
        await manager.flushPendingEffects()

        #expect(manager.liveState.state == .finished || manager.liveState.state == .idle)
        #expect(manager.liveState.lastDi2ButtonEvent == nil)
        #expect(manager.liveState.currentDi2Gear == nil)
        #expect((await voice.liveMetricsAnnouncements).isEmpty)
        #expect((await voice.lowBatteryAnnouncements).isEmpty)
        #expect(try modelContext.fetchCount(FetchDescriptor<RideRecord>()) == countAfterFinish)
    }

    @Test("无论声音提示设置为默认提示音（.soundEffect）还是语音（.voice），按下 Di2 左握把均无条件触发实时播报")
    @MainActor
    func di2ButtonAnnouncementTriggersUnconditionallyInSoundEffectAndVoiceModes() async {
        for mode in [AudioCueMode.soundEffect, AudioCueMode.voice] {
            let clock = Di2TestClock(baseDate)
            let location = Di2TestLocationService()
            let voice = Di2TestVoiceService()
            let di2 = StubDi2ControllerService()
            let manager = makeManager(clock: clock, location: location, voice: voice, di2: di2)

            var settings = RideSettings.default
            settings.enableAutoSync = false
            settings.audioCueMode = mode
            settings.pairedDi2Device = Di2DeviceBinding(
                peripheralUUID: UUID().uuidString,
                name: "RD-R7150"
            )
            settings.di2ActionMap = .default

            await manager.startRide(settings: settings)
            manager.liveState.totalDistance = 12_300
            manager.liveState.averageMovingSpeed = 27.0 / 3.6

            let pressTime = baseDate.addingTimeInterval(4.0)
            await di2.emitSample(
                Di2TelemetrySample(
                    timestamp: pressTime,
                    connectionState: .connected,
                    buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: pressTime)]
                )
            )
            await waitForMainActorStreamDelivery()
            await manager.flushPendingEffects()

            let announcements = await voice.liveMetricsAnnouncements
            #expect(announcements.count == 1)
            #expect(announcements.first?.distanceMeters == 12_300)

            await manager.discardRide()
        }
    }
}

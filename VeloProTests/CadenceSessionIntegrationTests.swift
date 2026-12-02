//
//  CadenceSessionIntegrationTests.swift
//  VeloProTests
//
//  第 5B 步专项集成测试：
//  - 未绑定踏频器 0 蓝牙打扰与 CoreBluetoothCadenceService 惰性初始化验证；
//  - 已绑定踏频器骑行完整闭环（唯一 boundUUID 定向连接 -> 曲柄包 RPM -> TrackPoint.cadence -> 3s 停脚归零 -> 暂停/恢复重锚 -> 骑完物理断连 & RideRecord 落盘）；
//  - 电量回调与 RideSettings.pairedCadenceSensor 持久化同步；
//  - 速度模式防呆（.wrongModeSpeedOnly）；
//  - 放弃骑行 / 断点直存物理断连与非零均踏频重算；
//  - 防串连 UUID 过滤、RSSI 排序、0x2A19 电量字节解析与 Info.plist 蓝牙后台保活配置校验。
//

import CoreBluetooth
import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import VeloPro

// MARK: - 轻量测试替身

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

    func emit(_ sample: LocationTelemetrySample) {
        continuation?.yield(sample)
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
        AsyncStream { _ in }
    }

    func pauseWorkout() async throws {}
    func resumeWorkout() async throws {}
    func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID? { nil }
    func discardWorkout() async {}
}

private actor StubVoiceService: VoiceAnnouncementServiceProtocol {
    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {}
}

private actor StubLiveActivityService: RideLiveActivityServiceProtocol {
    func start(rideID: UUID, startDate: Date, initialState: RideActivityAttributes.ContentState) async {}
    func update(state: RideActivityAttributes.ContentState, timestamp: Date, force: Bool) async {}
    func end(finalState: RideActivityAttributes.ContentState?) async {}
}

private actor InMemoryTrackFileStore: TrackFileStoreProtocol {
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

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] {
        for (id, points) in savedTracks where relativePath.contains(id.uuidString) {
            return points
        }
        return []
    }

    func deleteTrackFile(relativePath: String) async throws {}
}

private actor InMemoryCheckpointStore: RideCheckpointStoreProtocol {
    private var stored: RideCheckpoint?

    func saveCheckpoint(_ checkpoint: RideCheckpoint) async throws {
        stored = checkpoint
    }

    func loadCheckpoint() async throws -> RideCheckpoint? {
        stored
    }

    func clearCheckpoint() async throws {
        stored = nil
    }
}

private nonisolated final class NoOpSyncService: RideSyncServiceProtocol, Sendable {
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

/// 可控标准 BLE CSC 踏频服务替身：完整记录所有扫描/连接/断连/重锚调用及电量回调。
private actor StubCadenceSensorService: CadenceSensorServiceProtocol {
    private(set) var startScanningCount = 0
    private(set) var stopScanningCount = 0
    private(set) var connectCount = 0
    private(set) var startSessionMonitoringCount = 0
    private(set) var disconnectCount = 0
    private(set) var resetAnchorCount = 0
    private(set) var monitoredSensors: [CadenceSensorBinding] = []

    private var connectionState: CadenceSensorConnectionState = .disconnected
    private var telemetryContinuation: AsyncStream<CadenceTelemetrySample>.Continuation?
    private var batteryHandler: (@Sendable (Int, Date) -> Void)?
    private var cachedBattery: Int?

    func startScanning() async -> AsyncStream<[DiscoveredCadenceSensor]> {
        startScanningCount += 1
        return AsyncStream { $0.finish() }
    }

    func stopScanning() async {
        stopScanningCount += 1
    }

    func connect(to sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample> {
        connectCount += 1
        monitoredSensors.append(sensor)
        connectionState = .connected
        let (stream, continuation) = AsyncStream.makeStream(of: CadenceTelemetrySample.self)
        telemetryContinuation = continuation
        return stream
    }

    func startSessionMonitoring(for sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample> {
        startSessionMonitoringCount += 1
        monitoredSensors.append(sensor)
        connectionState = .connected
        let (stream, continuation) = AsyncStream.makeStream(of: CadenceTelemetrySample.self)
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

    func currentConnectionState() async -> CadenceSensorConnectionState {
        connectionState
    }

    func resetCadenceAnchor() async {
        resetAnchorCount += 1
    }

    // MARK: - 测试驱动方法

    func emitSample(_ sample: CadenceTelemetrySample) {
        connectionState = sample.connectionState
        telemetryContinuation?.yield(sample)
    }

    func emitBattery(_ level: Int, at date: Date) {
        cachedBattery = level
        batteryHandler?(level, date)
    }
}

private nonisolated final class MutableClock: @unchecked Sendable {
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

@Suite("第 5B 步：CoreBluetooth BLE 踏频服务、骑行引擎集成与防串连休眠测试", .serialized)
struct CadenceSessionIntegrationTests {
    private let baseDate = Date(timeIntervalSince1970: 1_796_100_000)

    @MainActor
    private func makeModelContext() throws -> ModelContext {
        let schema = Schema(versionedSchema: VeloProSchemaV2.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        return ModelContext(container)
    }

    @MainActor
    private func makeManager(
        clock: MutableClock,
        location: StubLocationService,
        cadence: StubCadenceSensorService,
        trackStore: InMemoryTrackFileStore
    ) -> CyclingSessionManager {
        CyclingSessionManager(
            liveState: LiveRideState(),
            locationService: location,
            altimeterService: StubAltimeterService(),
            workoutService: StubWorkoutService(),
            voiceService: StubVoiceService(),
            cadenceService: cadence,
            liveActivityService: StubLiveActivityService(),
            trackStore: trackStore,
            checkpointStore: InMemoryCheckpointStore(),
            syncService: NoOpSyncService(),
            nowProvider: { clock.now },
            autoStartTickLoop: false
        )
    }

    private func makeLocationSample(at date: Date, latOffset: Double = 0) -> LocationTelemetrySample {
        LocationTelemetrySample(
            timestamp: date,
            latitude: 31.5700 + latOffset,
            longitude: 120.2800,
            gpsAltitude: 12.0,
            horizontalAccuracy: 6.0,
            verticalAccuracy: 8.0,
            dopplerSpeed: 8.5,
            speedAccuracy: 0.5
        )
    }

    private func waitForMainActorStreamDelivery() async {
        for _ in 0..<8 {
            await Task.yield()
        }
    }

    // MARK: - 1. 未绑定踏频器：零蓝牙打扰 & 惰性初始化

    @Test("未绑定踏频传感器开始骑行时，绝不调用连接或扫描接口，且生产服务不初始化 CBCentralManager")
    @MainActor
    func unpairedRideNeverTouchesBluetoothScanningOrConnection() async throws {
        let clock = MutableClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)

        var settings = RideSettings.default
        settings.pairedCadenceSensor = nil
        settings.enableAutoSync = false

        await manager.startRide(settings: settings)
        await location.emit(makeLocationSample(at: baseDate.addingTimeInterval(1)))
        await waitForMainActorStreamDelivery()

        clock.set(baseDate.addingTimeInterval(2))
        manager.stepTick(at: clock.now)

        #expect(await cadence.startScanningCount == 0)
        #expect(await cadence.connectCount == 0)
        #expect(await cadence.startSessionMonitoringCount == 0)
        #expect(manager.liveState.currentCadence == nil)
        #expect(manager.liveState.cadenceConnectionState == .disconnected)

        // 同时验证独立生产 CoreBluetoothCadenceService 实例在未扫描未连接前绝不初始化 CBCentralManager
        let lazyService = CoreBluetoothCadenceService()
        #expect(await lazyService.hasInitializedCentralManager == false)
        #expect(await lazyService.currentConnectionState() == .disconnected)
        #expect(await lazyService.readBatteryLevel() == nil)
        await lazyService.disconnect()
        await lazyService.stopScanning()
        #expect(await lazyService.hasInitializedCentralManager == false)

        await manager.discardRide()
    }

    // MARK: - 2. 已绑定踏频器完整骑行闭环

    @Test("已绑定踏频器完整骑行闭环：定向连接唯一 UUID、计算 RPM、写 TrackPoint、3s 停脚归零、暂停重锚防 64s 回绕、骑完立即物理断连并落盘")
    @MainActor
    func boundCadenceSensorFullRideLifecycleAndSleepSafeDisconnect() async throws {
        let clock = MutableClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)
        let modelContext = try makeModelContext()

        let boundUUID = UUID().uuidString
        let binding = CadenceSensorBinding(
            peripheralUUID: boundUUID,
            name: "XOSS ARENA C5368",
            lastBatteryLevel: 90,
            lastBatteryUpdatedAt: baseDate.addingTimeInterval(-3600)
        )
        var settings = RideSettings.default
        settings.pairedCadenceSensor = binding
        settings.enableAutoSync = false

        await manager.startRide(settings: settings)

        // 严格校验仅发起唯一 boundUUID 定向会话监控，且未盲扫
        #expect(await cadence.startScanningCount == 0)
        #expect(await cadence.connectCount == 0)
        #expect(await cadence.startSessionMonitoringCount == 1)
        #expect(await cadence.monitoredSensors.map(\.peripheralUUID) == [boundUUID])
        #expect(manager.liveState.cadenceBatteryLevel == 90)

        // 注入定位点确保 TrackPoint 正常写入
        await location.emit(makeLocationSample(at: baseDate.addingTimeInterval(0.5)))
        await waitForMainActorStreamDelivery()

        // 曲柄包 1：首包仅建立锚点（t+1s）
        let t1 = baseDate.addingTimeInterval(1.0)
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: t1,
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 100, lastCrankEventTime: 10_000)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.cadenceConnectionState == .connected)
        #expect(manager.liveState.currentCadence == nil)

        // 曲柄包 2：3 圈 / 2048 ticks (2.0s) => 90 RPM（t+3s）
        let t3 = baseDate.addingTimeInterval(3.0)
        clock.set(t3)
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: t3,
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 103, lastCrankEventTime: 12_048)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentCadence == 90)
        #expect(manager.liveState.averageCadence == 90)
        #expect(manager.liveState.maxCadence == 90)

        // 1Hz stepTick 写入含踏频的 TrackPoint
        manager.stepTick(at: t3)
        #expect(manager.liveState.trackPoints.last?.cadence == 90)

        // 停脚滑行 3.2 秒（无新曲柄包，同时保持道路 GPS 刷新）：stepTick 自动归零为 0 RPM，且非零均踏频保持 90 RPM
        let tCoast = t3.addingTimeInterval(3.2)
        clock.set(tCoast)
        await location.emit(makeLocationSample(at: tCoast, latOffset: 0.0002))
        await waitForMainActorStreamDelivery()
        manager.stepTick(at: tCoast)
        #expect(manager.liveState.currentCadence == 0)
        #expect(manager.liveState.averageCadence == 90)
        #expect(manager.liveState.maxCadence == 90)
        #expect(manager.liveState.trackPoints.last?.cadence == 0)

        // 手动暂停 -> 等待 90 秒（跨过 64 秒 UInt16 时间回绕周期）-> 手动恢复
        clock.set(tCoast.addingTimeInterval(1.0))
        manager.manualPause()
        await manager.flushPendingEffects()
        #expect(await cadence.resetAnchorCount >= 1)
        #expect(manager.liveState.currentCadence == nil)

        let tResume = tCoast.addingTimeInterval(91.0)
        clock.set(tResume)
        manager.manualResume()
        await manager.flushPendingEffects()
        #expect(await cadence.resetAnchorCount >= 2)

        // 恢复后首包：即使累计转数跳涨 40 圈、时间差很小，由于已重锚绝不产生上千 RPM 假飙升
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: tResume.addingTimeInterval(1.0),
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 143, lastCrankEventTime: 12_200)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentCadence == nil)
        #expect(manager.liveState.maxCadence == 90)

        // 恢复后第二包：2 圈 / 1280 ticks (1.25s) => 96 RPM
        let tAfterResume = tResume.addingTimeInterval(2.25)
        clock.set(tAfterResume)
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: tAfterResume,
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 145, lastCrankEventTime: 13_480)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentCadence == 96)
        #expect(manager.liveState.maxCadence == 96)
        // 加权均值：(90 * 2.0 + 96 * 1.25) / 3.25 = 92.31 -> 92 RPM
        #expect(manager.liveState.averageCadence == 92)

        // 结束骑行：第一时间物理断连并写入 RideRecord.averageCadence / maxCadence
        clock.set(tAfterResume.addingTimeInterval(1.0))
        let record = try await manager.finishRide(modelContext: modelContext)
        #expect(await cadence.disconnectCount == 1)
        #expect(manager.liveState.cadenceConnectionState == .disconnected)
        #expect(record.averageCadence == 92)
        #expect(record.maxCadence == 96)

        let savedPoints = await trackStore.savedTracks[record.id] ?? []
        #expect(savedPoints.contains(where: { $0.cadence == 90 }))
        #expect(savedPoints.contains(where: { $0.cadence == 0 }))
    }

    // MARK: - 3. 电池电量回调与 RideSettings 持久化同步

    @Test("收到电量回调后准确同步 liveState.cadenceBatteryLevel 与 RideSettings.pairedCadenceSensor 缓存")
    @MainActor
    func batteryCallbackSynchronizesLiveStateAndPersistedSettings() async {
        let clock = MutableClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)

        var persistedSettings: [RideSettings] = []
        manager.onSettingsCalibrated = { updated in
            persistedSettings.append(updated)
        }

        let binding = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "XOSS ARENA C5368"
        )
        var settings = RideSettings.default
        settings.pairedCadenceSensor = binding
        settings.enableAutoSync = false

        await manager.startRide(settings: settings)

        let batteryTime = baseDate.addingTimeInterval(5)
        await cadence.emitBattery(83, at: batteryTime)
        await waitForMainActorStreamDelivery()

        #expect(manager.liveState.cadenceBatteryLevel == 83)
        #expect(manager.currentSettings.pairedCadenceSensor?.lastBatteryLevel == 83)
        #expect(manager.currentSettings.pairedCadenceSensor?.lastBatteryUpdatedAt == batteryTime)
        #expect(persistedSettings.last?.pairedCadenceSensor?.lastBatteryLevel == 83)
        #expect(persistedSettings.last?.pairedCadenceSensor?.lastBatteryUpdatedAt == batteryTime)

        await manager.discardRide()
        #expect(await cadence.disconnectCount == 1)
    }

    // MARK: - 4. 速度模式防呆

    @Test("传感器处于速度模式时正确映射 liveState.cadenceConnectionState 为 .wrongModeSpeedOnly")
    @MainActor
    func speedOnlyModePropagatesToLiveRideState() async {
        let clock = MutableClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)

        var settings = RideSettings.default
        settings.pairedCadenceSensor = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "XOSS ARENA C5368"
        )
        settings.enableAutoSync = false

        await manager.startRide(settings: settings)

        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: baseDate.addingTimeInterval(2),
                connectionState: .wrongModeSpeedOnly
            )
        )
        await waitForMainActorStreamDelivery()

        #expect(manager.liveState.cadenceConnectionState == .wrongModeSpeedOnly)
        #expect(manager.liveState.currentCadence == nil)

        await manager.discardRide()
    }

    // MARK: - 5. 断点直接保存：立即物理断连 + 非零踏频统计重算

    @Test("finishFromCheckpoint 立即物理断开蓝牙并从恢复轨迹精确重算非零均踏频与峰值踏频")
    @MainActor
    func finishFromCheckpointDisconnectsAndRecomputesNonZeroCadence() async throws {
        let clock = MutableClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)
        let modelContext = try makeModelContext()

        let trackPoints: [TrackPoint] = [
            TrackPoint(timestamp: baseDate.addingTimeInterval(1), latitude: 31.57, longitude: 120.28, altitude: 10, horizontalAccuracy: 5, speed: 8, cadence: 80),
            TrackPoint(timestamp: baseDate.addingTimeInterval(2), latitude: 31.5701, longitude: 120.28, altitude: 10, horizontalAccuracy: 5, speed: 8, cadence: 100),
            TrackPoint(timestamp: baseDate.addingTimeInterval(3), latitude: 31.5702, longitude: 120.28, altitude: 10, horizontalAccuracy: 5, speed: 6, cadence: 0),
            TrackPoint(timestamp: baseDate.addingTimeInterval(4), latitude: 31.5703, longitude: 120.28, altitude: 10, horizontalAccuracy: 5, speed: 9, cadence: nil),
        ]

        var settings = RideSettings.default
        settings.enableAutoSync = false

        let checkpoint = RideCheckpoint(
            rideID: UUID(),
            startDate: baseDate,
            savedAt: baseDate.addingTimeInterval(4),
            state: .riding,
            trackPoints: trackPoints,
            movingTime: 4,
            elapsedTime: 4,
            totalDistance: 35,
            totalElevationGain: 0,
            totalElevationLoss: 0,
            currentAltitude: 10,
            maxSpeed: 9,
            heartRateStats: HeartRateMetricsProcessor().exportCheckpointStats(),
            powerStats: PowerCalorieEstimator().exportCheckpointStats(),
            settings: settings
        )

        let record = try await manager.finishFromCheckpoint(checkpoint, modelContext: modelContext)
        #expect(await cadence.disconnectCount == 1)
        // 仅统计非零踩踏点（80 与 100），排除 0 RPM 滑行与 nil：均值 90，峰值 100
        #expect(record.averageCadence == 90)
        #expect(record.maxCadence == 100)
    }

    // MARK: - 6. 防串连纯逻辑、RSSI 排序、0x2A19 电量解析与 Info.plist 校验

    @Test("防串连 UUID 过滤、RSSI 由近到远排序与 0x2A19 电量字节解析精确无误")
    func discoveryFilterAndBatteryParsingAreAccurate() {
        let myUUID = UUID()
        let friendUUID = UUID()

        #expect(CadenceDiscoveryFilter.matchesTargetPeripheral(discoveredUUID: myUUID, boundUUID: myUUID))
        #expect(!CadenceDiscoveryFilter.matchesTargetPeripheral(discoveredUUID: friendUUID, boundUUID: myUUID))

        let sensors = [
            DiscoveredCadenceSensor(peripheralUUID: "C", name: "Sensor Far", rssi: -88),
            DiscoveredCadenceSensor(peripheralUUID: "A", name: "Sensor Unknown", rssi: 127),
            DiscoveredCadenceSensor(peripheralUUID: "B", name: "XOSS ARENA C5368", rssi: -52),
            DiscoveredCadenceSensor(peripheralUUID: "D", name: "Sensor Mid", rssi: -70),
        ]
        let sorted = CadenceDiscoveryFilter.sortDiscoveredSensors(sensors)
        #expect(sorted.map(\.name) == ["XOSS ARENA C5368", "Sensor Mid", "Sensor Far", "Sensor Unknown"])

        #expect(CadenceDiscoveryFilter.parseBatteryLevel(Data()) == nil)
        #expect(CadenceDiscoveryFilter.parseBatteryLevel(Data([0])) == 0)
        #expect(CadenceDiscoveryFilter.parseBatteryLevel(Data([85])) == 85)
        #expect(CadenceDiscoveryFilter.parseBatteryLevel(Data([100])) == 100)
        #expect(CadenceDiscoveryFilter.parseBatteryLevel(Data([101])) == nil)
        #expect(CadenceDiscoveryFilter.parseBatteryLevel(Data([120])) == nil)
        #expect(CadenceDiscoveryFilter.parseBatteryLevel(Data([255])) == nil)
    }

    @Test("Info.plist 已配置蓝牙权限说明与 bluetooth-central 后台保活模式")
    func infoPlistContainsBluetoothPermissionAndBackgroundMode() {
        let usage = Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") as? String
        #expect(usage != nil && !(usage?.isEmpty ?? true))

        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        #expect(modes.contains("location"))
        #expect(!modes.contains("processing"))
        #expect(modes.contains("bluetooth-central"))
    }

    @Test("实时骑行中踏频器在线且停脚 0 RPM 门控功率与兜底千卡，断连后自动回退 Martin 物理估算")
    @MainActor
    func liveSessionGatesPowerOnZeroCadenceAndFallsBackWhenDisconnected() async throws {
        let clock = MutableClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)
        let modelContext = try makeModelContext()

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.pairedCadenceSensor = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "XOSS ARENA C5368"
        )

        await manager.startRide(settings: settings)
        await waitForMainActorStreamDelivery()

        // 1. 踏频器在线并上报 0 RPM 滑行，同时以 8.5 m/s 高速移动：机械功率与兜底千卡保持为 0
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: baseDate.addingTimeInterval(1),
                currentCadence: 0,
                connectionState: .connected
            )
        )
        await waitForMainActorStreamDelivery()

        for sec in 1...4 {
            let t = baseDate.addingTimeInterval(Double(sec))
            clock.set(t)
            await location.emit(makeLocationSample(at: t, latOffset: Double(sec) * 0.00008))
            await waitForMainActorStreamDelivery()
            manager.stepTick(at: t)
        }

        #expect(manager.liveState.currentSpeed > 7.0)
        #expect(manager.liveState.currentCadence == 0)
        #expect(manager.liveState.currentPower == 0)
        #expect(manager.liveState.activeCalories == 0)

        // 2. 踏频器断开连接后：回退 cadence == nil，Martin (1998) 物理功率与兜底千卡恢复正常估算
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: baseDate.addingTimeInterval(5),
                connectionState: .disconnected
            )
        )
        await waitForMainActorStreamDelivery()

        for sec in 5...7 {
            let t = baseDate.addingTimeInterval(Double(sec))
            clock.set(t)
            await location.emit(makeLocationSample(at: t, latOffset: Double(sec) * 0.00008))
            await waitForMainActorStreamDelivery()
            manager.stepTick(at: t)
        }

        #expect(manager.liveState.currentPower > 100.0)
        #expect(manager.liveState.activeCalories > 0)

        clock.set(baseDate.addingTimeInterval(8))
        let record = try await manager.finishRide(modelContext: modelContext)
        let avgP = try #require(record.averagePower)
        let np = try #require(record.normalizedPowerWatts)
        let maxP = try #require(record.maxPower)
        #expect(avgP <= np + 1e-6)
        #expect(np <= maxP + 1e-6)
    }

    @Test("断点恢复 resumeFromCheckpoint 完整回填前半程非零踏频统计并与后半程实时踩踏无缝合并")
    @MainActor
    func resumeFromCheckpointPreservesFirstHalfCadenceAndCombinesWithSecondHalf() async throws {
        let clock = MutableClock(baseDate.addingTimeInterval(10))
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)
        let modelContext = try makeModelContext()

        // 前半程：4 秒 @ 80 RPM + 2 秒 0 RPM 滑行（应排除滑行，恢复出 activeSeconds=4s, avg=80, max=80）
        let firstHalfPoints: [TrackPoint] = [
            TrackPoint(timestamp: baseDate.addingTimeInterval(1), latitude: 31.5700, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 8.0, estimatedPower: 180, distanceFromStart: 8, cadence: 80),
            TrackPoint(timestamp: baseDate.addingTimeInterval(2), latitude: 31.5701, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 8.0, estimatedPower: 180, distanceFromStart: 16, cadence: 80),
            TrackPoint(timestamp: baseDate.addingTimeInterval(3), latitude: 31.5702, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 8.0, estimatedPower: 180, distanceFromStart: 24, cadence: 80),
            TrackPoint(timestamp: baseDate.addingTimeInterval(4), latitude: 31.5703, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 8.0, estimatedPower: 180, distanceFromStart: 32, cadence: 80),
            TrackPoint(timestamp: baseDate.addingTimeInterval(5), latitude: 31.5704, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 7.5, estimatedPower: 0, distanceFromStart: 40, cadence: 0),
            TrackPoint(timestamp: baseDate.addingTimeInterval(6), latitude: 31.5705, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 7.5, estimatedPower: 0, distanceFromStart: 48, cadence: 0),
        ]

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.pairedCadenceSensor = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "XOSS_ARENA_C5368"
        )

        let checkpoint = RideCheckpoint(
            rideID: UUID(),
            startDate: baseDate,
            savedAt: baseDate.addingTimeInterval(6),
            state: .riding,
            trackPoints: firstHalfPoints,
            movingTime: 6,
            elapsedTime: 6,
            totalDistance: 48,
            totalElevationGain: 0,
            totalElevationLoss: 0,
            currentAltitude: 10,
            maxSpeed: 8,
            heartRateStats: HeartRateMetricsProcessor().exportCheckpointStats(),
            powerStats: PowerCalorieEstimator().exportCheckpointStats(),
            settings: settings
        )

        await manager.resumeFromCheckpoint(checkpoint)
        #expect(manager.liveState.averageCadence == 80)
        #expect(manager.liveState.maxCadence == 80)
        #expect(manager.liveState.currentCadence == nil)

        // 后半程：首包重锚，第二包 4.0 秒（4096 ticks）内踩 6.6667 -> 用 4.0s @ 100 RPM? 6 revs / 3.6s (3686.4 -> 3686) 或 2.0s @ 120 RPM (4 revs / 2048 ticks)
        // 用 4.0 秒 @ 120 RPM（8 revs / 4096 ticks）=> 合并均踏频 = (80*4 + 120*4) / 8 = 100 RPM，峰值 120 RPM
        let tAnchor = baseDate.addingTimeInterval(11)
        clock.set(tAnchor)
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: tAnchor,
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 500, lastCrankEventTime: 2_000)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentCadence == nil)

        let tPedal = baseDate.addingTimeInterval(15)
        clock.set(tPedal)
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: tPedal,
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 508, lastCrankEventTime: 6_096)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentCadence == 120)
        #expect(manager.liveState.averageCadence == 100)
        #expect(manager.liveState.maxCadence == 120)

        let record = try await manager.finishRide(modelContext: modelContext)
        #expect(record.averageCadence == 100)
        #expect(record.maxCadence == 120)
    }

    @Test("骑行中途踏频器断连时立刻清空瞬时踏频，绝不写入假 0 RPM 污染轨迹功率与 NP，重连后正常恢复")
    @MainActor
    func midRideDisconnectClearsCurrentCadenceAndNeverWritesFakeZeroToTrackPoints() async throws {
        let clock = MutableClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)
        let modelContext = try makeModelContext()

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.pairedCadenceSensor = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "XOSS_ARENA_C5368"
        )

        await manager.startRide(settings: settings)
        await location.emit(makeLocationSample(at: baseDate.addingTimeInterval(0.5)))
        await waitForMainActorStreamDelivery()

        // 建立锚点并踩踏 90 RPM（3 revs / 2048 ticks = 2.0s）
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: baseDate.addingTimeInterval(1),
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 10, lastCrankEventTime: 1_000)
            )
        )
        let t3 = baseDate.addingTimeInterval(3)
        clock.set(t3)
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: t3,
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 13, lastCrankEventTime: 3_048)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentCadence == 90)
        manager.stepTick(at: t3)
        #expect(manager.liveState.trackPoints.last?.cadence == 90)

        // 中途发生蓝牙断连并进入重连中（.connecting）
        let tDisconnect = baseDate.addingTimeInterval(4)
        clock.set(tDisconnect)
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: tDisconnect,
                connectionState: .connecting
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentCadence == nil)

        // 断连持续超过 5 秒：必须保持 currentCadence == nil，轨迹点 cadence == nil（绝不能误写 0 RPM），且功率走 Martin 正常估算
        for sec in 4...9 {
            let t = baseDate.addingTimeInterval(Double(sec))
            clock.set(t)
            await location.emit(makeLocationSample(at: t, latOffset: Double(sec) * 0.00008))
            await waitForMainActorStreamDelivery()
            manager.stepTick(at: t)
            #expect(manager.liveState.currentCadence == nil)
            #expect(manager.liveState.trackPoints.last?.cadence == nil)
            #expect(manager.liveState.currentPower > 100.0)
        }

        // 重连恢复（即使未标记 didReconnect），首包仅重锚不产生跳变且不误传 0 RPM
        let tReconn1 = baseDate.addingTimeInterval(10)
        clock.set(tReconn1)
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: tReconn1,
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 25, lastCrankEventTime: 10_000)
            )
        )
        await waitForMainActorStreamDelivery()
        #expect(manager.liveState.currentCadence == nil)

        let record = try await manager.finishRide(modelContext: modelContext)
        #expect(record.averageCadence == 90)
        #expect(record.maxCadence == 90)
        let saved = await trackStore.savedTracks[record.id] ?? []
        #expect(!saved.contains(where: { $0.cadence == 0 }))
    }

    @Test("设置页状态解析器正确区分连接中、待唤醒与模式不符，杜绝休眠无限转圈")
    func cadenceSettingsBadgeResolverTransitionsCleanlyToAwaitingWakeup() {
        let connecting = CadenceSettingsBadgeState.resolve(
            connectionState: .connecting,
            isAwaitingWakeup: false,
            isRidingSessionActive: false
        )
        #expect(connecting == .connecting)
        #expect(connecting.label == "连接中")
        #expect(connecting.showsSpinner == true)

        let wakeup = CadenceSettingsBadgeState.resolve(
            connectionState: .connecting,
            isAwaitingWakeup: true,
            isRidingSessionActive: false
        )
        #expect(wakeup == .awaitingWakeup)
        #expect(wakeup.label == "待唤醒")
        #expect(wakeup.showsSpinner == false)

        let connected = CadenceSettingsBadgeState.resolve(
            connectionState: .connected,
            isAwaitingWakeup: true,
            isRidingSessionActive: false
        )
        #expect(connected == .connected)
        #expect(connected.label == "已连接")
        #expect(connected.showsSpinner == false)

        let wrongMode = CadenceSettingsBadgeState.resolve(
            connectionState: .wrongModeSpeedOnly,
            isAwaitingWakeup: false,
            isRidingSessionActive: false
        )
        #expect(wrongMode == .wrongModeSpeedOnly)
        #expect(wrongMode.label == "模式不符")
        #expect(wrongMode.showsSpinner == false)

        let ridingDisconnected = CadenceSettingsBadgeState.resolve(
            connectionState: .disconnected,
            isAwaitingWakeup: false,
            isRidingSessionActive: true
        )
        #expect(ridingDisconnected == .disconnected)
        #expect(ridingDisconnected.label == "未连接")
    }

    @Test("隧道丢星期间已连接踏频器持续踩踏不被误锁 autoPaused，且 autoPaused 后连续踩踏 2 秒可自动唤醒")
    @MainActor
    func cadenceKeepsTunnelRideAwakeAndResumesAutoPausedSession() async {
        let clock = MutableClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = InMemoryTrackFileStore()
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.isAutoPauseEnabled = true
        settings.autoPauseDelaySeconds = 3.0
        settings.pairedCadenceSensor = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "XOSS_ARENA_C5368"
        )

        await manager.startRide(settings: settings)
        await location.emit(makeLocationSample(at: baseDate, latOffset: 0))
        await waitForMainActorStreamDelivery()

        // 1. 建立曲柄锚点并持续 90 RPM 踩踏（2 秒 +3 圈 / 2048 ticks）
        var revs: UInt16 = 100
        var eventTime: UInt16 = 1_000
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: baseDate,
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: revs, lastCrankEventTime: eventTime)
            )
        )
        await waitForMainActorStreamDelivery()

        // 隧道 GPS 彻底断流 12 秒（第 6 秒起 GPS 过期且速度归零），但每 2 秒持续上报 90 RPM 有效踩踏
        for sec in 1...12 {
            let t = baseDate.addingTimeInterval(Double(sec))
            clock.set(t)
            if sec % 2 == 0 {
                revs &+= 3
                eventTime &+= 2_048
                await cadence.emitSample(
                    CadenceTelemetrySample(
                        timestamp: t,
                        connectionState: .connected,
                        crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: revs, lastCrankEventTime: eventTime)
                    )
                )
                await waitForMainActorStreamDelivery()
            }
            manager.stepTick(at: t)
            #expect(manager.liveState.state == .riding)
        }

        // 2. 停止踩踏 -> 3 秒滑行归零 + 3 秒低速防抖 -> 正常进入 .autoPaused
        var didAutoPause = false
        for sec in 13...22 {
            let t = baseDate.addingTimeInterval(Double(sec))
            clock.set(t)
            manager.stepTick(at: t)
            if manager.liveState.state == .autoPaused {
                didAutoPause = true
                break
            }
        }
        #expect(didAutoPause)
        #expect(manager.liveState.state == .autoPaused)

        // 3. 在隧道内仍无 GPS 信号，重新开始踩踏 90 RPM 连续 2–3 秒 -> 踏频辅助唤醒回到 .riding
        let resumeBase = clock.now
        revs &+= 10
        eventTime &+= 5_000
        await cadence.emitSample(
            CadenceTelemetrySample(
                timestamp: resumeBase.addingTimeInterval(1.0),
                connectionState: .connected,
                crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: revs, lastCrankEventTime: eventTime)
            )
        )
        await waitForMainActorStreamDelivery()

        var didCadenceWakeup = false
        for offset in 2...6 {
            let t = resumeBase.addingTimeInterval(Double(offset))
            clock.set(t)
            if offset % 2 == 0 {
                revs &+= 3
                eventTime &+= 2_048
                await cadence.emitSample(
                    CadenceTelemetrySample(
                        timestamp: t,
                        connectionState: .connected,
                        crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: revs, lastCrankEventTime: eventTime)
                    )
                )
                await waitForMainActorStreamDelivery()
            }
            manager.stepTick(at: t)
            if manager.liveState.state == .riding {
                didCadenceWakeup = true
                break
            }
        }
        #expect(didCadenceWakeup)
        #expect(manager.liveState.state == .riding)

        await manager.discardRide()
    }

    @Test("BLE 竞态与退避守卫：旧外设 didDisconnect 不误杀新连接、会话令牌不误杀骑行连接、退避 1s->2s->5s 与 resetting 广播 connecting")
    func bleConnectionGuardPreventsStaleDisconnectRacesAndEnforcesBackoffAndResettingBroadcast() {
        let oldPeripheralUUID = UUID()
        let newPeripheralUUID = UUID()

        // 1. 旧外设 didDisconnect / didFailToConnect 绝不误杀已切换的新活跃外设
        #expect(!CadenceBLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: oldPeripheralUUID,
            activePeripheralUUID: newPeripheralUUID
        ))
        #expect(!CadenceBLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: oldPeripheralUUID,
            activePeripheralUUID: nil
        ))
        #expect(CadenceBLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: newPeripheralUUID,
            activePeripheralUUID: newPeripheralUUID
        ))

        // 2. 设置页清理/旧验证任务取消仅断开匹配的 settingsVerification，绝不误杀 rideSession 或新令牌
        let tokenA = UUID()
        let tokenB = UUID()
        #expect(CadenceBLEConnectionGuard.shouldDisconnectSettingsVerification(
            activeScope: .settingsVerification(token: tokenA),
            requestedToken: tokenA
        ))
        #expect(!CadenceBLEConnectionGuard.shouldDisconnectSettingsVerification(
            activeScope: .settingsVerification(token: tokenB),
            requestedToken: tokenA
        ))
        #expect(!CadenceBLEConnectionGuard.shouldDisconnectSettingsVerification(
            activeScope: .rideSession(token: tokenA),
            requestedToken: nil
        ))
        #expect(!CadenceBLEConnectionGuard.shouldDisconnectSettingsVerification(
            activeScope: .rideSession(token: tokenA),
            requestedToken: tokenA
        ))
        #expect(!CadenceBLEConnectionGuard.shouldDisconnectSettingsVerification(
            activeScope: .none,
            requestedToken: nil
        ))

        // 3. didFailToConnect 指数退避阶梯：1s -> 2s -> 5s（上限 5s）
        #expect(CadenceBLEConnectionGuard.reconnectBackoffDelay(forFailureCount: 1) == 1.0)
        #expect(CadenceBLEConnectionGuard.reconnectBackoffDelay(forFailureCount: 2) == 2.0)
        #expect(CadenceBLEConnectionGuard.reconnectBackoffDelay(forFailureCount: 3) == 5.0)
        #expect(CadenceBLEConnectionGuard.reconnectBackoffDelay(forFailureCount: 8) == 5.0)

        // 4. centralManagerDidUpdateState(.resetting) 立即广播 .connecting（防 3 秒后假 0 RPM 门控功率）
        let resettingAction = CadenceBLEConnectionGuard.actionForCentralState(
            .resetting,
            hasTargetConnection: true,
            isUserScanning: false
        )
        #expect(resettingAction.nextConnectionState == .connecting)
        #expect(resettingAction.shouldEmitTelemetry == true)
        #expect(resettingAction.shouldCancelPendingReconnect == true)

        // 5. 蓝牙关闭/未授权立即标记不可用并结束扫描流（杜绝无限转圈）
        let poweredOffScanAction = CadenceBLEConnectionGuard.actionForCentralState(
            .poweredOff,
            hasTargetConnection: false,
            isUserScanning: true
        )
        #expect(poweredOffScanAction.nextConnectionState == .bluetoothUnavailable)
        #expect(poweredOffScanAction.shouldFinishUserScan == true)
    }

    @Test("CadenceBatteryLevelSmoother 平滑 CR2032 电压抖动并抑制高频重复落盘")
    func batterySmootherSuppressesVoltageJitterAndHighFreqWrites() {
        var smoother = CadenceBatteryLevelSmoother(persistenceCooldownSeconds: 60)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 20 -> 30 -> 10 -> 25 剧烈抖动应被滑窗中位数平稳吸收，绝不骤跌到 10% 或乱跳到 30%
        let r1 = smoother.ingest(20, at: t0)
        #expect(r1?.smoothedLevel == 20)
        #expect(r1?.shouldPersist == true)

        let r2 = smoother.ingest(30, at: t0.addingTimeInterval(2))
        #expect(r2?.smoothedLevel == 25)

        let r3 = smoother.ingest(10, at: t0.addingTimeInterval(4))
        #expect(r3?.smoothedLevel == 20)

        let r4 = smoother.ingest(25, at: t0.addingTimeInterval(6))
        #expect(r4?.smoothedLevel == 23)
        #expect(r4?.didDetectBatteryReplacement == false)

        // 同值高频 Notify 在 60 秒冷却期内不重复触发落盘
        let r5 = smoother.ingest(23, at: t0.addingTimeInterval(8))
        #expect(r5?.smoothedLevel == 23)
        #expect(r5?.didChangeDisplayLevel == false)
        #expect(r5?.shouldPersist == false)

        // 超过 60 秒冷却期允许刷新更新时间
        let r6 = smoother.ingest(23, at: t0.addingTimeInterval(70))
        #expect(r6?.shouldPersist == true)
    }

    @Test("CadenceBatteryLevelSmoother 支持正常缓降与换新电池即时放行并过滤越界值")
    func batterySmootherHandlesGradualDrainAndNewBatteryFastPass() {
        var smoother = CadenceBatteryLevelSmoother()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 过滤越界值
        #expect(smoother.ingest(-1, at: t0) == nil)
        #expect(smoother.ingest(101, at: t0) == nil)
        #expect(smoother.ingest(255, at: t0) == nil)

        // 正常缓降：80 -> 79 -> 78 -> 77 -> 76 -> 75 保持单调平稳下降
        let drainInputs = [80, 79, 78, 77, 76, 75]
        var smoothedSeries: [Int] = []
        for (idx, level) in drainInputs.enumerated() {
            if let res = smoother.ingest(level, at: t0.addingTimeInterval(Double(idx) * 30)) {
                smoothedSeries.append(res.smoothedLevel)
            }
        }
        #expect(smoothedSeries.first == 80)
        #expect(smoothedSeries.last == 77)
        for i in 1..<smoothedSeries.count {
            #expect(smoothedSeries[i] <= smoothedSeries[i - 1])
        }

        // 换新电池：从低电量 15% 跃升至 98%（+83% 且 >= 70%）立即重置窗口并放行
        smoother.reset(initialStableLevel: 15)
        let replaced = smoother.ingest(98, at: t0.addingTimeInterval(300))
        #expect(replaced?.smoothedLevel == 98)
        #expect(replaced?.didDetectBatteryReplacement == true)
        #expect(replaced?.didChangeDisplayLevel == true)
        #expect(replaced?.shouldPersist == true)
        #expect(smoother.window == [98])
    }

    @Test("CadenceBatteryLevelSmoother 跨会话单点预热抑制低温单拍骤降，连续低读数如实收敛且换新电池 38->99 立即秒放行")
    func batterySmootherBuffersCrossSessionSingleDipConvergesOnSustainedLowAndFastPassesReplacement() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. 满电 99% 新会话预热窗口为 [99]，遭遇单次低温/建连压降 86% 时温和缓冲至 93%，随后回弹 95% 平滑恢复
        var coldStartSmoother = CadenceBatteryLevelSmoother()
        coldStartSmoother.reset(initialStableLevel: 99)
        #expect(coldStartSmoother.window == [99])

        let singleDip = coldStartSmoother.ingest(86, at: t0)
        #expect(singleDip?.smoothedLevel == 93)
        #expect(singleDip?.didDetectBatteryReplacement == false)

        let rebound = coldStartSmoother.ingest(95, at: t0.addingTimeInterval(10))
        #expect(rebound?.smoothedLevel == 95)

        // 2. 若连续收到真实低电量 86%（连续 3 次），中位数窗口如实收敛至 86%，绝不虚报高电
        var sustainedLowSmoother = CadenceBatteryLevelSmoother(initialStableLevel: 99)
        let low1 = sustainedLowSmoother.ingest(86, at: t0)
        let low2 = sustainedLowSmoother.ingest(86, at: t0.addingTimeInterval(5))
        let low3 = sustainedLowSmoother.ingest(86, at: t0.addingTimeInterval(10))
        #expect(low1?.smoothedLevel == 93)
        #expect(low2?.smoothedLevel == 86)
        #expect(low3?.smoothedLevel == 86)

        // 3. 旧电池 38% 更换新电池 99%（+61% 且 >= 70%）立即清空旧窗口秒放行
        var replacementSmoother = CadenceBatteryLevelSmoother()
        replacementSmoother.reset(initialStableLevel: 38)
        #expect(replacementSmoother.window == [38])
        let replaced = replacementSmoother.ingest(99, at: t0.addingTimeInterval(20))
        #expect(replaced?.smoothedLevel == 99)
        #expect(replaced?.didDetectBatteryReplacement == true)
        #expect(replaced?.didChangeDisplayLevel == true)
        #expect(replaced?.shouldPersist == true)
        #expect(replacementSmoother.window == [99])
    }

    @Test("App 退后台守卫：非骑行态强制停扫断连并归零 connectionMode，骑行态（.rideSession）退后台完全不受影响")
    func backgroundTransitionDisconnectsNonRidingSessionsWhilePreservingRideSession() async throws {
        let token = UUID()

        // 1. 纯逻辑策略矩阵验证
        let idleAction = CadenceBLEConnectionGuard.actionForDidEnterBackground(
            activeScope: .none,
            isUserScanning: true
        )
        #expect(idleAction.shouldDisconnectNonRidingSession == true)
        #expect(idleAction.shouldStopUserScan == true)

        let verificationAction = CadenceBLEConnectionGuard.actionForDidEnterBackground(
            activeScope: .settingsVerification(token: token),
            isUserScanning: false
        )
        #expect(verificationAction.shouldDisconnectNonRidingSession == true)

        let rideAction = CadenceBLEConnectionGuard.actionForDidEnterBackground(
            activeScope: .rideSession(token: token),
            isUserScanning: false
        )
        #expect(rideAction.shouldDisconnectNonRidingSession == false)
        #expect(rideAction.shouldStopUserScan == false)

        // 2. 真实驱动级验证：未初始化时退后台绝不触碰 CBCentralManager
        let service = CoreBluetoothCadenceService()
        await service.handleApplicationDidEnterBackground()
        #expect(await service.hasInitializedCentralManager == false)

        let sensor = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "XOSS_ARENA_C5368",
            lastBatteryLevel: 99
        )

        // 3. 设置页验证态退后台 -> 强制断开并清零作用域
        let verificationToken = UUID()
        _ = try await service.connect(to: sensor, sessionToken: verificationToken)
        #expect(await service.activeSessionScopeForTesting == .settingsVerification(token: verificationToken))

        await service.handleApplicationDidEnterBackground()
        #expect(await service.activeSessionScopeForTesting == .none)
        let stateAfterBackground = await service.currentConnectionState()
        #expect(stateAfterBackground == .disconnected || stateAfterBackground == .bluetoothUnavailable)

        // 4. 活跃骑行态退后台 -> 100% 保持 .rideSession 不被误断
        _ = try await service.startSessionMonitoring(for: sensor)
        let rideScopeBeforeBackground = await service.activeSessionScopeForTesting
        guard case .rideSession = rideScopeBeforeBackground else {
            Issue.record("Expected active rideSession scope before backgrounding")
            return
        }

        await service.handleApplicationDidEnterBackground()
        #expect(await service.activeSessionScopeForTesting == rideScopeBeforeBackground)

        // 清理收尾
        await service.disconnect()
        #expect(await service.activeSessionScopeForTesting == .none)
    }

    @Test("非骑行态连接失败或断连后立即归零 connectionMode，杜绝后续蓝牙 .poweredOn 幽灵重连")
    func nonRideTerminalDisconnectClearsConnectionModeAndPreventsGhostReconnect() async throws {
        let token = UUID()
        #expect(CadenceBLEConnectionGuard.scopeAfterNonRideTerminalEvent(activeScope: .settingsVerification(token: token)) == .none)
        #expect(CadenceBLEConnectionGuard.scopeAfterNonRideTerminalEvent(activeScope: .none) == .none)
        #expect(CadenceBLEConnectionGuard.scopeAfterNonRideTerminalEvent(activeScope: .rideSession(token: token)) == .rideSession(token: token))

        let service = CoreBluetoothCadenceService()
        let sensor = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "XOSS_ARENA_C5368"
        )

        // 1. 设置页验证态经历连接失败/外设自休眠断开后，connectionMode 必须归零为 .none（不再残留 targetUUID）
        let verificationToken = UUID()
        _ = try await service.connect(to: sensor, sessionToken: verificationToken)
        #expect(await service.activeSessionScopeForTesting == .settingsVerification(token: verificationToken))

        await service.simulateNonRideTerminalDisconnectForTesting()
        #expect(await service.activeSessionScopeForTesting == .none)
        let stateAfterTerminal = await service.currentConnectionState()
        #expect(stateAfterTerminal == .disconnected || stateAfterTerminal == .bluetoothUnavailable)

        // 2. 活跃骑行态不受非骑行终态清理影响
        _ = try await service.startSessionMonitoring(for: sensor)
        let activeRideScope = await service.activeSessionScopeForTesting
        await service.simulateNonRideTerminalDisconnectForTesting()
        #expect(await service.activeSessionScopeForTesting == activeRideScope)

        await service.disconnect()
    }
}

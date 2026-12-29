//
//  BLECadenceAndDi2Tests.swift
//  VeloProTests
//
//  BLE CSC 踏频传感器与 Shimano 105 Di2 电子变速测试套件：
//  - CSC 0x2A5B 解析、16-bit 回绕、3s 归零、64s 重锚、防毛刺、低踏频重复包与平滑电量
//  - 踏频非骑行退后台防漏电、竞态退避守卫、骑行闭环 0 RPM 门控与隧道唤醒
//  - Di2 0x2AC2（含 2 字节与首按即响）、0x2AC1（5Hz 去重与 11-34T/双盘）、0x2A19 主电池直读
//  - Di2 省电白名单（仅 0x2AC1/0x2AC2）、齿比分析引擎与骑行会话集成
//

import CoreBluetooth
import CoreLocation
import Foundation
import SwiftData
import Synchronization
import Testing
@testable import VeloPro

@Suite("BLE 踏频传感器与 Shimano Di2 电变协议及会话集成", .serialized)
struct BLECadenceAndDi2Tests {
    private let baseDate = Date(timeIntervalSince1970: 1_796_100_000)

    private func makeCrankOnlyPacket(revs: UInt16, eventTime: UInt16) -> Data {
        Data([0x02, UInt8(revs & 0xFF), UInt8(revs >> 8), UInt8(eventTime & 0xFF), UInt8(eventTime >> 8)])
    }

    private func makeWheelAndCrankPacket(wheelRevs: UInt32, wheelEventTime: UInt16, crankRevs: UInt16, crankEventTime: UInt16) -> Data {
        Data([
            0x03,
            UInt8(wheelRevs & 0xFF), UInt8((wheelRevs >> 8) & 0xFF), UInt8((wheelRevs >> 16) & 0xFF), UInt8((wheelRevs >> 24) & 0xFF),
            UInt8(wheelEventTime & 0xFF), UInt8(wheelEventTime >> 8),
            UInt8(crankRevs & 0xFF), UInt8(crankRevs >> 8),
            UInt8(crankEventTime & 0xFF), UInt8(crankEventTime >> 8)
        ])
    }

    private func makeSpeedOnlyPacket(wheelRevs: UInt32, wheelEventTime: UInt16) -> Data {
        Data([
            0x01,
            UInt8(wheelRevs & 0xFF), UInt8((wheelRevs >> 8) & 0xFF), UInt8((wheelRevs >> 16) & 0xFF), UInt8((wheelRevs >> 24) & 0xFF),
            UInt8(wheelEventTime & 0xFF), UInt8(wheelEventTime >> 8)
        ])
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

    @MainActor
    private func makeManager(
        clock: MutableTestClock,
        location: StubLocationService,
        workout: StubWorkoutService? = nil,
        voice: StubVoiceService? = nil,
        cadence: StubCadenceSensorService? = nil,
        di2: StubDi2ControllerService? = nil,
        trackStore: StubTrackFileStore? = nil
    ) -> CyclingSessionManager {
        CyclingSessionManager(
            liveState: LiveRideState(),
            locationService: location,
            altimeterService: StubAltimeterService(),
            workoutService: workout ?? StubWorkoutService(),
            voiceService: voice ?? StubVoiceService(),
            cadenceService: cadence ?? StubCadenceSensorService(),
            di2Service: di2 ?? StubDi2ControllerService(),
            liveActivityService: StubLiveActivityService(),
            trackStore: trackStore ?? StubTrackFileStore(loadThrowsOnMissing: false),
            checkpointStore: StubCheckpointStore(),
            syncService: StubSyncService(),
            nowProvider: { clock.now },
            autoStartTickLoop: false
        )
    }

    private func drainMainActor() async {
        for _ in 0..<8 { await Task.yield() }
    }

    // MARK: - 1. BLE CSC 0x2A5B 解析与 CadenceMetricsProcessor 算法

    @Test("BLE CSC 解析仅踏频/混合/切片/速度模式与畸形包，支持 16-bit 回绕、3s 归零、64s 重锚、防毛刺与低踏频重复包")
    func cscParserAndCadenceProcessorCoreAlgorithms() throws {
        // 1. 解析器：仅踏频、混合包、非零 startIndex 子切片、纯速度模式与畸形包
        let crankOnly = makeCrankOnlyPacket(revs: 0x1234, eventTime: 0xABCD)
        #expect(BLECSCCadenceParser.parse(crankOnly) == .crank(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 0x1234, lastCrankEventTime: 0xABCD)))
        let combined = makeWheelAndCrankPacket(wheelRevs: 0x0012_3456, wheelEventTime: 0x2211, crankRevs: 0x4567, crankEventTime: 0x89AB)
        #expect(BLECSCCadenceParser.parse(combined) == .crank(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 0x4567, lastCrankEventTime: 0x89AB)))
        var prefixed = Data([0xFF, 0xEE]); prefixed.append(crankOnly)
        #expect(BLECSCCadenceParser.parse(prefixed[2..<prefixed.count]) == .crank(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 0x1234, lastCrankEventTime: 0xABCD)))
        #expect(BLECSCCadenceParser.parse(makeSpeedOnlyPacket(wheelRevs: 12_345, wheelEventTime: 4_096)) == .speedModeOnly)
        for bad in [Data(), Data([0x00, 1, 2, 3, 4]), Data([0x02, 1, 0, 2]), Data([0x03, 1, 2, 3, 4, 5, 6, 7, 8, 9]), Data([0x01, 0x10, 0x20])] {
            #expect(BLECSCCadenceParser.parse(bad) == .malformed)
        }

        // 2. 首包锚定 + 85~95 RPM 精确计算 + 16-bit 双重回绕
        var proc = CadenceMetricsProcessor()
        #expect(proc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 100, lastCrankEventTime: 10_000), at: baseDate).currentCadence == nil)
        #expect(proc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 103, lastCrankEventTime: 12_168), at: baseDate.addingTimeInterval(2.12)).currentCadence == 85)
        #expect(proc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 106, lastCrankEventTime: 14_216), at: baseDate.addingTimeInterval(4.12)).currentCadence == 90)
        let s3 = proc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 109, lastCrankEventTime: 16_156), at: baseDate.addingTimeInterval(6.02))
        #expect(s3.currentCadence == 95 && s3.averageCadence == 90 && s3.maxCadence == 95)

        var wrapProc = CadenceMetricsProcessor()
        _ = wrapProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 65_534, lastCrankEventTime: 65_000), at: baseDate)
        #expect(wrapProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 1, lastCrankEventTime: 1_512), at: baseDate.addingTimeInterval(2.0)).currentCadence == 90)

        // 3. 拦截零时间差与 >220 RPM 毛刺，随后正常恢复
        var glitchProc = CadenceMetricsProcessor()
        _ = glitchProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 10, lastCrankEventTime: 1_000), at: baseDate)
        #expect(glitchProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 13, lastCrankEventTime: 3_048), at: baseDate.addingTimeInterval(2.0)).currentCadence == 90)
        #expect(glitchProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 15, lastCrankEventTime: 3_048), at: baseDate.addingTimeInterval(2.5)).currentCadence == 90)
        #expect(glitchProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 17, lastCrankEventTime: 3_448), at: baseDate.addingTimeInterval(2.9)).maxCadence == 90)
        #expect(glitchProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 19, lastCrankEventTime: 4_984), at: baseDate.addingTimeInterval(4.4)).currentCadence == 80)

        // 4. 3s 停脚归零、非零均踏频排除 0 RPM、64s 暂停重锚不假飙升、低踏频重复包不闪零
        var coastProc = CadenceMetricsProcessor()
        _ = coastProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 50, lastCrankEventTime: 2_000), at: baseDate)
        _ = coastProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 54, lastCrankEventTime: 5_072), at: baseDate.addingTimeInterval(3.0))
        let active = coastProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 56, lastCrankEventTime: 6_096), at: baseDate.addingTimeInterval(4.0))
        #expect(active.averageCadence == 90 && active.maxCadence == 120)
        #expect(coastProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 56, lastCrankEventTime: 6_096), at: baseDate.addingTimeInterval(6.9)).currentCadence == 120)
        let zeroed = coastProc.tick(at: baseDate.addingTimeInterval(7.1))
        #expect(zeroed.currentCadence == 0 && zeroed.averageCadence == 90)

        coastProc.resetAnchorForResumeOrReconnect()
        #expect(coastProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 120, lastCrankEventTime: 6_400), at: baseDate.addingTimeInterval(95.0)).currentCadence == nil)
        #expect(coastProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 122, lastCrankEventTime: 7_680), at: baseDate.addingTimeInterval(96.25)).currentCadence == 96)

        var lowCadProc = CadenceMetricsProcessor()
        _ = lowCadProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 20, lastCrankEventTime: 10_000), at: baseDate)
        #expect(lowCadProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 21, lastCrankEventTime: 11_365), at: baseDate.addingTimeInterval(1.33)).currentCadence == 45)
        #expect(lowCadProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 21, lastCrankEventTime: 12_389), at: baseDate.addingTimeInterval(2.33)).currentCadence == 45)
        #expect(lowCadProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 22, lastCrankEventTime: 12_730), at: baseDate.addingTimeInterval(2.67)).currentCadence == 45)
        #expect(lowCadProc.ingest(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 24, lastCrankEventTime: 15_290), at: baseDate.addingTimeInterval(5.17)).currentCadence == 48)

        // 5. 跨模块非零均踏频与峰值踏频 100% 自洽
        let crossPts = [80, 90, 0, nil, 100].enumerated().map { idx, cad in
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(Double(idx)), latitude: 31.57 + Double(idx) * 0.0001, speed: 8.5, distanceFromStart: Double(idx * 8), cadence: cad)
        }
        let direct = CadenceMetricsProcessor.summarize(trackPoints: crossPts)
        let analytics = RideAnalyticsSnapshot.build(from: crossPts)
        let cropped = try RideCropProcessor.crop(trackPoints: crossPts, startIndex: 0, endIndex: crossPts.count - 1, settings: .default)
        #expect(direct.averageCadence == 90 && direct.maxCadence == 100)
        #expect(analytics.robustAverageCadence == 90 && cropped.averageCadence == 90 && cropped.maxCadence == 100)
    }

    @Test("踏频发现过滤、0x2A19 电量解析、滑窗平滑、BLE 竞态退避守卫与非骑行退后台防漏电")
    func cadenceFilterBatterySmootherGuardsAndBackgroundProtection() async throws {
        // 1. UUID 防串连、RSSI 排序去重、电量字节边界解析与徽章状态机
        let myUUID = UUID()
        #expect(BLEDeviceConnectionGuard.matchesTargetPeripheral(discoveredUUID: myUUID, boundUUID: myUUID))
        #expect(!BLEDeviceConnectionGuard.matchesTargetPeripheral(discoveredUUID: UUID(), boundUUID: myUUID))
        let sorted = BLEDeviceConnectionGuard.sortDiscovered([
            DiscoveredCadenceSensor(peripheralUUID: "C", name: "Far", rssi: -88),
            DiscoveredCadenceSensor(peripheralUUID: "A", name: "Unknown", rssi: 127),
            DiscoveredCadenceSensor(peripheralUUID: "B", name: "NearWeak", rssi: -70),
            DiscoveredCadenceSensor(peripheralUUID: "B", name: "Near", rssi: -52)
        ])
        #expect(sorted.map(\.name) == ["Near", "Far", "Unknown"])
        #expect(BLEDeviceConnectionGuard.resolvedDiscoveredRSSI(rawRSSI: 127, existingRSSI: -61) == -61)
        #expect(BLEDeviceConnectionGuard.resolvedDiscoveredRSSI(rawRSSI: 127, existingRSSI: nil) == -127)
        #expect(BLEDeviceConnectionGuard.parseBatteryLevel(Data([85])) == 85 && BLEDeviceConnectionGuard.parseBatteryLevel(Data([101])) == nil && BLEDeviceConnectionGuard.parseBatteryLevel(Data()) == nil)
        #expect(BLEDeviceConnectionGuard.parseCSCFeature(Data([0x01, 0x00]))?.wheelSupported == true && BLEDeviceConnectionGuard.parseCSCFeature(Data([0x01, 0x00]))?.crankSupported == false)
        #expect(BLEDeviceConnectionGuard.parseCSCFeature(Data([0x02, 0x00]))?.crankSupported == true)
        #expect(BLEDeviceConnectionGuard.shortIdentifier(for: "12345678-1234-1234-1234-12345678ab9f") == "AB9F")

        // 统一传感器徽标状态机：准确区分停用/连接中/待唤醒/未连接/蓝牙关闭/模式不符，非骑行默认未连接绝不一刀切待唤醒
        #expect(ExternalSensorBadgeState.resolve(isEnabled: false, connectionState: .connected, isAwaitingWakeup: false, isRidingSessionActive: false) == .disabled)
        #expect(ExternalSensorBadgeState.resolve(isEnabled: true, connectionState: .disconnected, isAwaitingWakeup: false, isRidingSessionActive: false) == .disconnected)
        #expect(ExternalSensorBadgeState.resolve(isEnabled: true, connectionState: .disconnected, isAwaitingWakeup: true, isRidingSessionActive: false) == .awaitingWakeup)
        #expect(ExternalSensorBadgeState.resolve(isEnabled: true, connectionState: .connecting, isAwaitingWakeup: false, isRidingSessionActive: false) == .connecting)
        #expect(ExternalSensorBadgeState.resolve(isEnabled: true, connectionState: .connecting, isAwaitingWakeup: true, isRidingSessionActive: false) == .awaitingWakeup)
        #expect(ExternalSensorBadgeState.resolve(isEnabled: true, connectionState: .wrongModeSpeedOnly, isAwaitingWakeup: false, isRidingSessionActive: false) == .wrongModeSpeedOnly)
        #expect(ExternalSensorBadgeState.resolve(isEnabled: true, connectionState: .bluetoothUnavailable, isAwaitingWakeup: false, isRidingSessionActive: false) == .bluetoothUnavailable)

        // 扫描自动超时与实连协议握手防误绑校验（纯速度模式拒绑、协议就绪通过）
        let scanTimeoutService = CoreBluetoothCadenceService()
        let timedStream = await scanTimeoutService.startScanning(timeoutSeconds: 0.08)
        for await _ in timedStream {}
        #expect(await scanTimeoutService.activeSessionScopeForTesting == .none)

        let speedOnlyStub = StubCadenceSensorService()
        let speedVerifyTask = Task {
            await ExternalSensorPairingVerifier.verifyCadence(
                peripheralUUID: UUID().uuidString,
                name: "SPD-ONLY",
                service: speedOnlyStub,
                timeoutSeconds: 1.5
            )
        }
        while await speedOnlyStub.connectCount == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        await speedOnlyStub.emitSample(CadenceTelemetrySample(timestamp: baseDate, connectionState: .wrongModeSpeedOnly))
        #expect(await speedVerifyTask.value == .wrongModeSpeedOnly)

        let validCadStub = StubCadenceSensorService()
        let validVerifyTask = Task {
            await ExternalSensorPairingVerifier.verifyCadence(
                peripheralUUID: UUID().uuidString,
                name: "CAD-OK",
                service: validCadStub,
                timeoutSeconds: 1.5
            )
        }
        while await validCadStub.connectCount == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        await validCadStub.emitSample(CadenceTelemetrySample(timestamp: baseDate, connectionState: .connected, batteryLevel: 88, isProtocolVerified: true))
        #expect(await validVerifyTask.value == .verified(batteryLevel: 88))

        // 外接设备入口摘要：已绑定外设时不吞掉心率状态，停用态与连接态准确反映
        let summaryWithHRAndBoth = ExternalDevicesEntrySummary.resolve(
            isHeartRateActive: false,
            isHeartRateAuthorized: true,
            pairedCadence: CadenceSensorBinding(peripheralUUID: "C1", name: "XOSS", isEnabled: true, lastBatteryLevel: 85),
            cadenceBattery: 85,
            cadenceState: .disconnected,
            pairedDi2: Di2DeviceBinding(peripheralUUID: "D1", name: "RDR7150", isEnabled: true, lastBatteryLevel: 90),
            di2Battery: 90,
            di2State: .disconnected,
            isRidingSessionActive: false
        )
        #expect(summaryWithHRAndBoth.isHighlighted && summaryWithHRAndBoth.subtitle.contains("心率"))
        let summaryAllDisabled = ExternalDevicesEntrySummary.resolve(
            isHeartRateActive: false,
            isHeartRateAuthorized: false,
            pairedCadence: CadenceSensorBinding(peripheralUUID: "C1", name: "XOSS", isEnabled: false),
            cadenceBattery: nil,
            cadenceState: .disconnected,
            pairedDi2: nil,
            di2Battery: nil,
            di2State: .disconnected,
            isRidingSessionActive: false
        )
        #expect(!summaryAllDisabled.isHighlighted)

        // 2. CadenceBatteryLevelSmoother：抖动吸收、冷却节流、跨会话预热防单拍骤降、换新电池秒放行
        var smoother = CadenceBatteryLevelSmoother(persistenceCooldownSeconds: 60)
        #expect(smoother.ingest(-1, at: baseDate) == nil && smoother.ingest(101, at: baseDate) == nil)
        #expect(smoother.ingest(20, at: baseDate)?.smoothedLevel == 20)
        #expect(smoother.ingest(30, at: baseDate.addingTimeInterval(2))?.smoothedLevel == 25)
        #expect(smoother.ingest(10, at: baseDate.addingTimeInterval(4))?.smoothedLevel == 20)
        let r4 = smoother.ingest(25, at: baseDate.addingTimeInterval(6))
        #expect(r4?.smoothedLevel == 23 && smoother.ingest(23, at: baseDate.addingTimeInterval(8))?.shouldPersist == false)
        // B5: 整数电量未变化时即使超过冷却窗口也不再重复写盘，仅在真实变化时落盘
        #expect(smoother.ingest(23, at: baseDate.addingTimeInterval(70))?.shouldPersist == false)
        #expect(smoother.ingest(20, at: baseDate.addingTimeInterval(72))?.shouldPersist == true)

        var cold = CadenceBatteryLevelSmoother(initialStableLevel: 99)
        #expect(cold.ingest(86, at: baseDate)?.smoothedLevel == 93)
        #expect(cold.ingest(86, at: baseDate.addingTimeInterval(5))?.smoothedLevel == 86)
        cold.reset(initialStableLevel: 38)
        let replaced = cold.ingest(99, at: baseDate.addingTimeInterval(20))
        #expect(replaced?.smoothedLevel == 99 && replaced?.didDetectBatteryReplacement == true && cold.window == [99])

        // 3. 共享 BLE 竞态与退避守卫
        let oldID = UUID(); let newID = UUID(); let tokA = UUID(); let tokB = UUID()
        #expect(!BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(peripheralUUID: oldID, activePeripheralUUID: newID))
        #expect(BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(peripheralUUID: newID, activePeripheralUUID: newID))
        #expect(BLEDeviceConnectionGuard.shouldDisconnectSettingsVerification(activeScope: .settingsVerification(token: tokA), requestedToken: tokA))
        #expect(!BLEDeviceConnectionGuard.shouldDisconnectSettingsVerification(activeScope: .settingsVerification(token: tokB), requestedToken: tokA))
        #expect(!BLEDeviceConnectionGuard.shouldDisconnectSettingsVerification(activeScope: .rideSession(token: tokA), requestedToken: tokA))
        #expect(BLEDeviceConnectionGuard.reconnectBackoffDelay(forFailureCount: 1) == 1.0)
        #expect(BLEDeviceConnectionGuard.reconnectBackoffDelay(forFailureCount: 2) == 2.0)
        #expect(BLEDeviceConnectionGuard.reconnectBackoffDelay(forFailureCount: 5) == 5.0)
        let resetting = BLEDeviceConnectionGuard.actionForCentralState(
            .resetting,
            hasTargetConnection: true,
            isUserScanning: false,
            unavailableState: CadenceSensorConnectionState.bluetoothUnavailable,
            connectingState: CadenceSensorConnectionState.connecting
        )
        #expect(resetting.nextConnectionState == .connecting && resetting.shouldEmitTelemetry)

        // 4. 真实 CoreBluetoothCadenceService：惰性初始化 + 非骑行退后台/终态强断连 + 骑行态保活
        let service = CoreBluetoothCadenceService()
        #expect(await service.hasInitializedCentralManager == false)
        await service.handleApplicationDidEnterBackground()
        #expect(await service.hasInitializedCentralManager == false)

        let sensor = CadenceSensorBinding(peripheralUUID: UUID().uuidString, name: "XOSS_ARENA")
        let vToken = UUID()
        _ = try await service.connect(to: sensor, sessionToken: vToken)
        #expect(await service.activeSessionScopeForTesting == .settingsVerification(token: vToken))
        await service.handleApplicationDidEnterBackground()
        #expect(await service.activeSessionScopeForTesting == .none)

        _ = try await service.connect(to: sensor, sessionToken: vToken)
        await service.simulateNonRideTerminalDisconnectForTesting()
        #expect(await service.activeSessionScopeForTesting == .none)

        _ = try await service.startSessionMonitoring(for: sensor)
        let rideScope = await service.activeSessionScopeForTesting
        await service.handleApplicationDidEnterBackground()
        await service.simulateNonRideTerminalDisconnectForTesting()
        #expect(await service.activeSessionScopeForTesting == rideScope)
        await service.disconnect()
    }

    @Test("踏频骑行完整闭环：未绑定零触碰、定向连接、0 RPM 门控、中途断连防假零、断点合并与隧道唤醒")
    @MainActor
    func cadenceFullSessionLifecycleZeroRpmGatingAndTunnelWakeup() async throws {
        // 1. 未绑定零触碰
        let clock = MutableTestClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let trackStore = StubTrackFileStore(loadThrowsOnMissing: false)
        let manager = makeManager(clock: clock, location: location, cadence: cadence, trackStore: trackStore)
        let context = try TestSupport.makeInMemoryModelContext()

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.pairedCadenceSensor = nil
        await manager.startRide(settings: settings)
        let scanCount = await cadence.startScanningCount
        let monitorCount = await cadence.startSessionMonitoringCount
        #expect(scanCount == 0 && monitorCount == 0)
        await manager.discardRide()

        // 1B. 已绑定但停用（isEnabled == false）同样零 BLE 唤醒，且骑行中途停用立即断连
        settings.pairedCadenceSensor = CadenceSensorBinding(
            peripheralUUID: UUID().uuidString,
            name: "TRAINER_CAD",
            alias: "骑行台踏频",
            isEnabled: false
        )
        await manager.startRide(settings: settings)
        #expect(await cadence.startSessionMonitoringCount == 0)
        await manager.discardRide()

        // 2. 已绑定闭环：定向连接、3s 停脚归零、暂停 90s 重锚防回绕、速度模式防呆、电量同步、断连防假 0、0 RPM 门控
        let boundID = UUID().uuidString
        settings.pairedCadenceSensor = CadenceSensorBinding(peripheralUUID: boundID, name: "XOSS", lastBatteryLevel: 90)
        var persistedSettings: [RideSettings] = []
        manager.onSettingsCalibrated = { persistedSettings.append($0) }

        await manager.startRide(settings: settings)
        let boundMonitorCount = await cadence.startSessionMonitoringCount
        let monitoredUUIDs = await cadence.monitoredSensors.map(\.peripheralUUID)
        #expect(boundMonitorCount == 1 && monitoredUUIDs == [boundID])

        await cadence.emitBattery(83, at: baseDate.addingTimeInterval(0.5))
        await location.emit(makeLocationSample(at: baseDate.addingTimeInterval(0.5)))
        await drainMainActor()
        #expect(manager.liveState.cadenceBatteryLevel == 83 && persistedSettings.last?.pairedCadenceSensor?.lastBatteryLevel == 83)

        // 锚定 + 90 RPM 踩踏
        await cadence.emitSample(CadenceTelemetrySample(timestamp: baseDate.addingTimeInterval(1), connectionState: .connected, crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 100, lastCrankEventTime: 10_000)))
        clock.set(baseDate.addingTimeInterval(3))
        await cadence.emitSample(CadenceTelemetrySample(timestamp: clock.now, connectionState: .connected, crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 103, lastCrankEventTime: 12_048)))
        await drainMainActor()
        manager.stepTick(at: clock.now)
        #expect(manager.liveState.currentCadence == 90 && manager.liveState.trackPoints.last?.cadence == 90)

        // 停脚 3.2s 归零 + 0 RPM 门控机械功率
        let tCoast = baseDate.addingTimeInterval(6.2)
        clock.set(tCoast)
        await location.emit(makeLocationSample(at: tCoast, latOffset: 0.0002))
        await drainMainActor()
        manager.stepTick(at: tCoast)
        #expect(manager.liveState.currentCadence == 0 && manager.liveState.averageCadence == 90)

        // 中途蓝牙断连 -> 立刻清空瞬时踏频，绝不写假 0 RPM，功率回退 Martin 估算
        let tDisc = baseDate.addingTimeInterval(8)
        clock.set(tDisc)
        await cadence.emitSample(CadenceTelemetrySample(timestamp: tDisc, connectionState: .connecting))
        await location.emit(makeLocationSample(at: tDisc, latOffset: 0.0004))
        await drainMainActor()
        manager.stepTick(at: tDisc)
        #expect(manager.liveState.currentCadence == nil && manager.liveState.trackPoints.last?.cadence == nil && manager.liveState.currentPower > 50)

        // 速度模式防呆映射
        await cadence.emitSample(CadenceTelemetrySample(timestamp: baseDate.addingTimeInterval(9), connectionState: .wrongModeSpeedOnly))
        await drainMainActor()
        #expect(manager.liveState.cadenceConnectionState == .wrongModeSpeedOnly)

        // 手动暂停 90s 重锚后恢复 96 RPM
        clock.set(baseDate.addingTimeInterval(10))
        manager.manualPause()
        await manager.flushPendingEffects()
        clock.set(baseDate.addingTimeInterval(100))
        manager.manualResume()
        await manager.flushPendingEffects()
        #expect(await cadence.resetAnchorCount >= 2)

        await cadence.emitSample(CadenceTelemetrySample(timestamp: clock.now.addingTimeInterval(1), connectionState: .connected, crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 143, lastCrankEventTime: 12_200)))
        clock.set(baseDate.addingTimeInterval(102.25))
        await cadence.emitSample(CadenceTelemetrySample(timestamp: clock.now, connectionState: .connected, crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 145, lastCrankEventTime: 13_480)))
        await drainMainActor()
        #expect(manager.liveState.currentCadence == 96 && manager.liveState.averageCadence == 92)

        let record = try await manager.finishRide(modelContext: context)
        let finalDiscCount = await cadence.disconnectCount
        #expect(finalDiscCount >= 1 && record.averageCadence == 92 && record.maxCadence == 96)

        // 3. 断点恢复合并前半程与后半程踏频 + 隧道踏频防误锁与唤醒
        let cpClock = MutableTestClock(baseDate.addingTimeInterval(10))
        let cpCadence = StubCadenceSensorService()
        let cpLoc = StubLocationService()
        let cpManager = makeManager(clock: cpClock, location: cpLoc, cadence: cpCadence)
        let firstHalf = [80, 80, 80, 80, 0, 0].enumerated().map { idx, cad in
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(Double(idx + 1)), latitude: 31.57 + Double(idx) * 0.0001, speed: 8.0, distanceFromStart: Double((idx + 1) * 8), cadence: cad)
        }
        let cp = RideCheckpoint(
            rideID: UUID(), startDate: baseDate, savedAt: baseDate.addingTimeInterval(6), state: .riding,
            trackPoints: firstHalf, movingTime: 6, elapsedTime: 6, totalDistance: 48,
            totalElevationGain: 0, totalElevationLoss: 0, currentAltitude: 10, maxSpeed: 8,
            heartRateStats: HeartRateMetricsProcessor().exportCheckpointStats(),
            powerStats: PowerCalorieEstimator().exportCheckpointStats(),
            settings: settings
        )
        await cpManager.resumeFromCheckpoint(cp, latestSettings: settings)
        #expect(cpManager.liveState.averageCadence == 80 && cpManager.liveState.maxCadence == 80)
        await cpCadence.emitSample(CadenceTelemetrySample(timestamp: baseDate.addingTimeInterval(11), connectionState: .connected, crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 500, lastCrankEventTime: 2_000)))
        cpClock.set(baseDate.addingTimeInterval(15))
        await cpCadence.emitSample(CadenceTelemetrySample(timestamp: cpClock.now, connectionState: .connected, crankMeasurement: BLECSCCrankMeasurement(cumulativeCrankRevolutions: 508, lastCrankEventTime: 6_096)))
        await drainMainActor()
        #expect(cpManager.liveState.averageCadence == 100 && cpManager.liveState.maxCadence == 120)
        await cpManager.discardRide()

        let finishedFromCP = try await cpManager.finishFromCheckpoint(cp, modelContext: context)
        #expect(finishedFromCP.averageCadence == 80 && finishedFromCP.maxCadence == 80)
    }

    // MARK: - 2. Shimano 105 Di2 协议解析、5Hz 去重、主电池直读与省电白名单

    @Test("Shimano Di2 0x2AC2 按键解析（含 2 字节与首按即响）、0x2AC1 档位解码（11-34T 与双盘）及省电白名单")
    func di2ButtonAndGearParsersActionMapAndWhitelist() throws {
        // 1. 0x2AC2 按键解析：首包即响、Ch1/Ch2 单双击长按、2 字节紧凑帧 15 03->16 03->17 03 与重连首按即响
        var btnParser = ShimanoDi2ButtonParser()
        let first = btnParser.parse(Data([0x01, 0x11, 0x41, 0xF0, 0xF0]), at: baseDate)
        #expect(first.count == 2 && first[0].channel == .ch1 && first[0].pressType == .single && first[1].channel == .ch2 && first[1].pressType == .double)
        #expect(btnParser.parse(Data([0x02, 0x11, 0x41, 0xF0, 0xF0]), at: baseDate.addingTimeInterval(1)).isEmpty)
        #expect(btnParser.parse(Data([0x03, 0x24, 0x41, 0xF0, 0xF0]), at: baseDate.addingTimeInterval(2)).first?.pressType == .long)

        var compact = ShimanoDi2ButtonParser()
        #expect(compact.parse(Data([0x15, 0x03]), at: baseDate).map(\.pressType) == [.single])
        #expect(compact.parse(Data([0x15, 0x03]), at: baseDate.addingTimeInterval(0.1)).isEmpty)
        #expect(compact.parse(Data([0x16, 0x03]), at: baseDate.addingTimeInterval(1)).count == 1)
        #expect(compact.parse(Data([0x17, 0x03]), at: baseDate.addingTimeInterval(2)).count == 1)
        // P2-2: forwardDelta > 16 静默重锚（本帧不误触发），紧接着 counter + 1 立刻恢复响应，杜绝 240 拍死锁
        #expect(compact.parse(Data([0x40, 0x03]), at: baseDate.addingTimeInterval(3)).isEmpty)
        #expect(compact.parse(Data([0x40, 0x03]), at: baseDate.addingTimeInterval(3.1)).isEmpty)
        #expect(compact.parse(Data([0x41, 0x03]), at: baseDate.addingTimeInterval(4)).map(\.pressType) == [.single])
        // 8-bit 回绕越界同样平滑重锚并立即恢复
        #expect(compact.parse(Data([0xF8, 0x03]), at: baseDate.addingTimeInterval(5)).isEmpty)
        #expect(compact.parse(Data([0xF9, 0x03]), at: baseDate.addingTimeInterval(6)).map(\.pressType) == [.single])
        // 未知 2 字节心跳/状态帧（非已核实 0x03 载荷）绝不误触发按键
        #expect(compact.parse(Data([0x18, 0x05]), at: baseDate.addingTimeInterval(7)).isEmpty)
        #expect(compact.parse(Data([0x19, 0x02]), at: baseDate.addingTimeInterval(8)).isEmpty)
        // 重连降频策略与电池读电策略表
        #expect(BLEDeviceConnectionGuard.reconnectBackoffDelay(forFailureCount: 1) == 1.0)
        #expect(BLEDeviceConnectionGuard.reconnectBackoffDelay(forFailureCount: 6) == 5.0)
        #expect(BLEDeviceConnectionGuard.reconnectBackoffDelay(forFailureCount: 7) == 30.0)
        #expect(BLEDeviceConnectionGuard.reconnectBackoffDelay(forFailureCount: 13) == 60.0)
        #expect(BLEDeviceConnectionGuard.BatteryReadPolicy.coinCellSmoothed.smoothingWindowSize > 1)
        #expect(BLEDeviceConnectionGuard.BatteryReadPolicy.directPrimary.smoothingWindowSize == 1)

        btnParser.resetBaseline()
        #expect(btnParser.parse(Data([0x01, 0x00, 0x00]), at: baseDate).isEmpty)
        #expect(btnParser.parse(Data([0x02, 0x14, 0x00, 0xF0, 0xF0]), at: baseDate.addingTimeInterval(1)).first?.pressType == .single)

        // 2. ActionMap 支持全通道 ch1...ch4 可扩展策略表与旧版 6 键 JSON 向下兼容
        #expect(Di2Action.allCases == [.none, .announceRideMetrics])
        #expect(Di2ButtonActionMap.default.action(for: .ch1, pressType: .single) == .announceRideMetrics)
        #expect(Di2ButtonActionMap.default.action(for: .ch2, pressType: .single) == .none)
        var extendedMap = Di2ButtonActionMap.default
        extendedMap.setAction(.announceRideMetrics, for: .ch3, pressType: .double)
        extendedMap.setAction(.announceRideMetrics, for: .ch4, pressType: .long)
        let encodedMap = try JSONEncoder().encode(extendedMap)
        let decodedMap = try JSONDecoder().decode(Di2ButtonActionMap.self, from: encodedMap)
        #expect(decodedMap.action(for: .ch3, pressType: .double) == .announceRideMetrics)
        #expect(decodedMap.action(for: .ch4, pressType: .long) == .announceRideMetrics)
        let legacyMapJSON = Data(#"{"ch1Single":"none","ch2Long":"announceRideMetrics"}"#.utf8)
        let legacyMap = try JSONDecoder().decode(Di2ButtonActionMap.self, from: legacyMapJSON)
        #expect(legacyMap.action(for: .ch1, pressType: .single) == .none && legacyMap.action(for: .ch2, pressType: .long) == .announceRideMetrics)

        // 自定义飞轮序列文本解析与边界校验
        #expect(Di2DrivetrainConfig.parseCustomCassetteText("10, 12, 13, 15, 17, 19, 22, 25, 28, 32, 36, 40, 46") == [46, 40, 36, 32, 28, 25, 22, 19, 17, 15, 13, 12, 10])
        #expect(Di2DrivetrainConfig.parseCustomCassetteText("11, 12, 13") == nil)
        #expect(Di2DrivetrainConfig.parseCustomCassetteText("11, 11, 12, 13, 14, 15, 17, 19") == nil)

        // 3. 0x2AC1 实车 17 字节样本、1档=34T / 4档=24T / 12档=11T、双盘 2x 与畸形包防护
        let real17 = Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x04, 0x0C, 0x80, 0x80, 0x80, 0xFC, 0xEE, 0x12, 0xFF, 0xFF, 0x12, 0x00])
        let parsed4 = try #require(ShimanoDi2GearParser.parse(data: real17))
        #expect(parsed4 == Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12))
        let dt = Di2DrivetrainConfig.default1x52
        #expect(dt.resolveGear(frontIndex: nil, rearIndex: 1)?.rearTeeth == 34)
        #expect(dt.resolveGear(frontIndex: nil, rearIndex: 4)?.rearTeeth == 24)
        #expect(dt.resolveGear(frontIndex: nil, rearIndex: 12)?.rearTeeth == 11)

        let doubleDT = Di2DrivetrainConfig(chainring: .double2x(smallTeeth: 36, largeTeeth: 52), cassettePreset: .shimano12s11to30)
        let pDouble = try #require(ShimanoDi2GearParser.parse(data: Data([0x00, 0x00, 0x03, 0x02, 0x02, 0x07, 0x0C])))
        let rDouble = try #require(doubleDT.resolveGear(frontIndex: pDouble.frontGearIndex, rearIndex: pDouble.rearGearIndex))
        #expect(rDouble.frontTeeth == 52 && rDouble.rearTeeth == 16)

        for bad in [Data([0, 0, 3, 0xFF, 0xFF, 4]), Data([0, 0, 3, 0xFF, 0xFF, 0, 12]), Data([0, 0, 3, 0xFF, 0xFF, 13, 12]), Data([0, 0, 3, 5, 2, 4, 12])] {
            #expect(ShimanoDi2GearParser.parse(data: bad) == nil)
        }

        // 4. 省电白名单与快捷状态色阶
        #expect(ShimanoDi2UUIDs.targetShimanoCharacteristicUUIDs == [ShimanoDi2UUIDs.gearStateCharacteristic, ShimanoDi2UUIDs.dFlyButtonCharacteristic])
        #expect(ShimanoDi2UUIDs.targetScanServiceUUIDs == [ShimanoDi2UUIDs.shimanoService])
        let quickOK = Di2QuickStatusFormatter.format(connectionState: .connected, currentGear: parsed4, drivetrainConfig: dt, liveBatteryLevel: 82, cachedBatteryLevel: 80)
        #expect(quickOK.tone == .connected && quickOK.detailText.contains("52×24T") && quickOK.detailText.contains("82%"))
        let quickLow = Di2QuickStatusFormatter.format(connectionState: .connected, currentGear: parsed4, drivetrainConfig: dt, liveBatteryLevel: 18, cachedBatteryLevel: 50)
        #expect(quickLow.tone == .lowBattery)
    }

    @Test("CoreBluetoothDi2Service：惰性初始化、0x2AC1 5Hz 去重、0x2A19 主电池直读与非骑行退后台强断连")
    func di2Service5HzDedupBatteryDirectReadAndBackgroundProtection() async throws {
        let gear4 = Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x04, 0x0C, 0x80, 0x80, 0x80, 0xFC, 0xEE, 0x12, 0xFF, 0xFF, 0x12, 0x00])
        let gear5 = Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x05, 0x0C, 0x80, 0x80, 0x80, 0xFC, 0xEE, 0x12, 0xFF, 0xFF, 0x12, 0x00])
        let gear7 = Data([0x00, 0x00, 0x03, 0xFF, 0xFF, 0x07, 0x0C, 0x80, 0x80, 0x80, 0xFC, 0xEE, 0x12, 0xFF, 0xFF, 0x12, 0x00])

        // 1. 惰性初始化与非骑行退后台/终态清零
        let service = CoreBluetoothDi2Service()
        #expect(await service.hasInitializedCentralManager == false)
        await service.handleApplicationDidEnterBackground()
        #expect(await service.hasInitializedCentralManager == false)

        let device = Di2DeviceBinding(peripheralUUID: UUID().uuidString, name: "RDR7150", lastBatteryLevel: 100)
        let vTok = UUID()
        _ = try await service.connect(to: device, sessionToken: vTok)
        await service.handleApplicationDidEnterBackground()
        #expect(await service.activeSessionScopeForTesting == .none)

        _ = try await service.connect(to: device, sessionToken: vTok)
        await service.simulateNonRideTerminalDisconnectForTesting()
        #expect(await service.activeSessionScopeForTesting == .none)

        // 2. 骑行态 5Hz 相同档位去重 + 0x2A19 主电池 100->99/90 直读不卡滞 + 退后台保活
        let batteryLevels = Mutex<[Int]>([])
        await service.setBatteryLevelHandler { level, _ in batteryLevels.withLock { $0.append(level) } }
        let stream = try await service.startSessionMonitoring(for: device)
        let deadline = Date().addingTimeInterval(0.3)
        while await service.currentConnectionState() == .connecting, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let rideScope = await service.activeSessionScopeForTesting
        await service.handleApplicationDidEnterBackground()
        #expect(await service.activeSessionScopeForTesting == rideScope)

        let collector = Task { () -> ([Di2GearState], [Int]) in
            var gears: [Di2GearState] = []
            var bats: [Int] = []
            for await s in stream {
                if let g = s.gearState { gears.append(g) }
                if let b = s.batteryLevel { bats.append(b) }
            }
            return (gears, bats)
        }

        for i in 0..<10 { await service.simulateGearNotificationForTesting(gear4, at: baseDate.addingTimeInterval(Double(i) * 0.2)) }
        for i in 0..<5 { await service.simulateGearNotificationForTesting(gear5, at: baseDate.addingTimeInterval(3.0 + Double(i) * 0.2)) }
        await service.simulateGearNotificationForTesting(gear7, at: baseDate.addingTimeInterval(5.0))
        await service.simulateBatteryValueForTesting(Data([99]), at: baseDate.addingTimeInterval(5.2))
        await service.simulateBatteryValueForTesting(Data([101]), at: baseDate.addingTimeInterval(5.4))
        await service.simulateBatteryValueForTesting(Data([90]), at: baseDate.addingTimeInterval(5.6))
        await service.simulateSecondaryBatteryValueForTesting(Data([80]), serviceIndex: 1, at: baseDate.addingTimeInterval(5.7))
        await service.simulateSecondaryBatteryValueForTesting(Data([70]), serviceIndex: 2, at: baseDate.addingTimeInterval(5.8))
        #expect(await service.currentSecondaryBatteryLevels() == [80, 70])

        await service.disconnect()
        let (gears, streamBats) = await collector.value
        #expect(gears.map(\.rearGearIndex) == [4, 5, 7])
        #expect(batteryLevels.withLock { $0 } == [99, 90] && streamBats == [99, 90])
    }

    @Test("Di2 齿比分析引擎、全链路档位透传、按键 2s 防抖播报、低电单次提醒与非骑行静默")
    @MainActor
    func di2GearAnalyticsPipelineAndSessionIntegration() async throws {
        // 1. 齿比分析引擎：防抖单拍毛刺、剔除红灯静止、联动均速与非零均踏频、双盘 2x 分组
        var gearPts: [TrackPoint] = []
        var t = baseDate
        var dist = 0.0
        func addGear(_ speed: Double, _ rearIdx: Int, _ rearTeeth: Int, _ cad: Int?) {
            gearPts.append(TestSupport.makeTrackPoint(timestamp: t, speed: speed, distanceFromStart: dist, cadence: cad, rearGearIndex: rearIdx, frontGearTeeth: 52, rearGearTeeth: rearTeeth))
            t = t.addingTimeInterval(1); dist += max(0, speed)
        }
        addGear(8, 7, 17, 90); addGear(8, 7, 17, 0); addGear(8, 8, 15, 90)
        addGear(8, 7, 17, 90); addGear(8, 7, 17, 80); addGear(8, 7, 17, 80)
        for _ in 0..<10 { addGear(0.2, 1, 34, 0) }
        for _ in 0..<4 { addGear(10, 9, 14, 95) }

        let summary = try #require(RideGearAnalyticsProcessor.analyze(trackPoints: gearPts, fallbackDrivetrain: .default1x52))
        #expect(summary.rearShifts == 1 && summary.frontShifts == 0)
        #expect(summary.mostUsedCog.rearGearIndex == 7 && abs(summary.mostUsedCog.usagePercentage - 50.0) < 1e-6 && summary.mostUsedCog.averageCadenceRpm == 85)
        #expect(summary.groups[0].cogs.first(where: { $0.rearGearIndex == 1 })?.durationSeconds == 0)

        // 1B. 越界档位索引与未配双盘严禁臆造虚假齿数或齿比，仅如实展示档位索引
        let outOfRangePts = (0..<4).map { idx in
            TestSupport.makeTrackPoint(
                timestamp: baseDate.addingTimeInterval(Double(idx)),
                speed: 9.0,
                distanceFromStart: Double(idx * 9),
                rearGearIndex: 13
            )
        }
        let outOfRangeSummary = try #require(RideGearAnalyticsProcessor.analyze(trackPoints: outOfRangePts, fallbackDrivetrain: .default1x52))
        #expect(outOfRangeSummary.mostUsedCog.rearGearIndex == 13)
        #expect(outOfRangeSummary.mostUsedCog.rearTeeth == nil && outOfRangeSummary.mostUsedCog.gearRatio == nil)
        #expect(outOfRangeSummary.mostUsedCog.combinationText == "13档" && outOfRangeSummary.mostUsedCog.cogAxisLabel == "13档")
        #expect(outOfRangeSummary.weightedAverageRatio == nil)

        let unconfigured2xPts = [
            TestSupport.makeTrackPoint(timestamp: baseDate, speed: 8.5, distanceFromStart: 0, frontGearIndex: 1, rearGearIndex: 7),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(1), speed: 8.5, distanceFromStart: 8.5, frontGearIndex: 1, rearGearIndex: 7),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(2), speed: 9.5, distanceFromStart: 18, frontGearIndex: 2, rearGearIndex: 7),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(3), speed: 9.5, distanceFromStart: 27.5, frontGearIndex: 2, rearGearIndex: 7),
        ]
        let unconfigured2xSummary = try #require(RideGearAnalyticsProcessor.analyze(trackPoints: unconfigured2xPts, fallbackDrivetrain: .default1x52))
        #expect(!unconfigured2xSummary.isSingleChainring)
        #expect(unconfigured2xSummary.groups.allSatisfy { $0.frontTeeth == nil })
        #expect(unconfigured2xSummary.mostUsedCog.gearRatio == nil && unconfigured2xSummary.weightedAverageRatio == nil)
        // 无 fallbackDrivetrain 时不臆造 52T，双盘前拨 nil 时不硬猜大盘，且支持 1x 24..62T 与自定义 13 速飞轮
        let noFallbackSummary = try #require(RideGearAnalyticsProcessor.analyze(trackPoints: outOfRangePts, fallbackDrivetrain: nil))
        #expect(noFallbackSummary.mostUsedCog.frontTeeth == nil && noFallbackSummary.mostUsedCog.rearTeeth == nil)
        #expect(Di2ChainringConfig.double2x(smallTeeth: 34, largeTeeth: 50).frontTeeth(for: nil) == nil)
        let custom13s = Di2DrivetrainConfig(
            chainring: .single1x(teeth: 28),
            cassettePreset: .shimano12s11to34,
            customCassetteCogs: [46, 40, 36, 32, 28, 25, 22, 19, 17, 15, 13, 12, 10]
        )
        let custom13sSummary = try #require(RideGearAnalyticsProcessor.analyze(trackPoints: outOfRangePts, fallbackDrivetrain: custom13s))
        #expect(custom13sSummary.mostUsedCog.frontTeeth == 28 && custom13sSummary.mostUsedCog.rearTeeth == 10)

        // 1C. 结算页附加指标对称成对构建（Di2 主力齿比/总换挡；无数据隐藏）
        let finishRows = RideFinishExtraMetricsBuilder.buildRows(trackPoints: gearPts, fallbackDrivetrain: .default1x52)
        #expect(finishRows.count == 1)
        #expect(finishRows[0].leading.value == "52×17" && finishRows[0].trailing?.value == "1")
        #expect(RideFinishExtraMetricsBuilder.buildRows(trackPoints: []).isEmpty)

        // 裁剪/心率补捞/图表快照 100% 透传档位
        let cropped = try RideCropProcessor.crop(trackPoints: gearPts, startIndex: 0, endIndex: 5, settings: .default)
        #expect(cropped.trackPoints.first?.rearGearIndex == 7 && cropped.trackPoints.first?.rearGearTeeth == 17)
        let analytics = RideAnalyticsSnapshot.build(from: gearPts)
        #expect(analytics.trackPoints.contains { $0.rearGearIndex == 9 && $0.rearGearTeeth == 14 })

        // 2. CyclingSessionManager 端到端集成：档位写轨、断连清零、按键 2s 防抖、低电提醒一次、声音模式无关、结束/非骑行静默
        let clock = MutableTestClock(baseDate)
        let location = StubLocationService()
        let workout = StubWorkoutService()
        let voice = StubVoiceService()
        let di2 = StubDi2ControllerService()
        let manager = makeManager(clock: clock, location: location, workout: workout, voice: voice, di2: di2)
        let context = try TestSupport.makeInMemoryModelContext()

        let boundID = UUID().uuidString
        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.audioCueMode = .soundEffect
        settings.isAutoPauseEnabled = false
        settings.pairedDi2Device = Di2DeviceBinding(peripheralUUID: boundID, name: "RD-R7150", lastBatteryLevel: 50)
        settings.di2ActionMap = .default

        await manager.startRide(settings: settings)
        let di2MonitorCount = await di2.startSessionMonitoringCount
        let monitoredDi2IDs = await di2.monitoredDevices.map(\.peripheralUUID)
        #expect(di2MonitorCount == 1 && monitoredDi2IDs == [boundID])

        let t1 = baseDate.addingTimeInterval(1)
        clock.set(t1)
        await location.emit(makeLocationSample(at: t1))
        await workout.emit(WorkoutMetricsSample(timestamp: t1, heartRate: 152, activeCalories: nil))
        await di2.emitSample(Di2TelemetrySample(timestamp: t1, connectionState: .connected, gearState: Di2GearState(frontGearIndex: nil, rearGearIndex: 4, maxRearGears: 12)))
        await drainMainActor()
        manager.stepTick(at: t1)
        #expect(manager.liveState.trackPoints.last?.rearGearIndex == 4 && manager.liveState.trackPoints.last?.rearGearTeeth == 24)

        // 按下 Ch1 单击播报 -> 1.2s 内连按被 2s 防抖拦截 -> 2.2s 后再次触发
        manager.liveState.totalDistance = 24_500
        manager.liveState.averageMovingSpeed = 28.4 / 3.6
        let p1Time = baseDate.addingTimeInterval(5)
        await di2.emitSample(Di2TelemetrySample(timestamp: p1Time, connectionState: .connected, buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: p1Time)]))
        await drainMainActor(); await manager.flushPendingEffects()
        #expect(await voice.liveMetricsAnnouncements.count == 1)

        await di2.emitSample(Di2TelemetrySample(timestamp: p1Time.addingTimeInterval(1.2), connectionState: .connected, buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: p1Time.addingTimeInterval(1.2))]))
        await drainMainActor(); await manager.flushPendingEffects()
        #expect(await voice.liveMetricsAnnouncements.count == 1)

        await di2.emitSample(Di2TelemetrySample(timestamp: p1Time.addingTimeInterval(2.2), connectionState: .connected, buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: p1Time.addingTimeInterval(2.2))]))
        await drainMainActor(); await manager.flushPendingEffects()
        #expect(await voice.liveMetricsAnnouncements.count == 2)

        // 低电量 <= 20% 仅提醒一次
        await di2.emitBattery(20, at: baseDate.addingTimeInterval(10))
        await di2.emitBattery(15, at: baseDate.addingTimeInterval(40))
        await drainMainActor(); await manager.flushPendingEffects()
        #expect(await voice.lowBatteryAnnouncements.map(\.percent) == [20])

        // 断连清零档位绝不污染后续轨迹
        let tDisc = baseDate.addingTimeInterval(45)
        clock.set(tDisc)
        await location.emit(makeLocationSample(at: tDisc, latOffset: 0.0003))
        await di2.emitSample(Di2TelemetrySample(timestamp: tDisc, connectionState: .connecting))
        await drainMainActor()
        manager.stepTick(at: tDisc)
        #expect(manager.liveState.currentDi2Gear == nil && manager.liveState.trackPoints.last?.rearGearIndex == nil)

        // finishRide 第一时间断连，结束后残留按键/低电零副作用
        clock.set(baseDate.addingTimeInterval(50))
        _ = try await manager.finishRide(modelContext: context)
        #expect(await di2.disconnectCount == 1)
        await di2.emitSample(Di2TelemetrySample(timestamp: baseDate.addingTimeInterval(55), connectionState: .connected, buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: baseDate.addingTimeInterval(55))]))
        await drainMainActor(); await manager.flushPendingEffects()
        #expect(await voice.liveMetricsAnnouncements.count == 2)
    }

    @Test("P2-5: RideGearAnalyticsProcessor.inferCassetteCogs 全快速预设零矛盾匹配，冲突时绝不臆造齿数")
    func gearAnalyticsZeroContradictionCassetteInference() throws {
        // 1. SRAM 12s 10-33T（[33,28,24,21,19,17,15,14,13,12,11,10]）：观测到 (1,33T) 与 (12,10T)，
        //    即使 fallback 为 11-34T，也应零矛盾匹配 cassetteQuickOptions 中的 10-33T，并准确推算第 3 档为 24T
        let sramPts: [TrackPoint] = [
            TestSupport.makeTrackPoint(timestamp: baseDate, speed: 8.0, distanceFromStart: 0, rearGearIndex: 1, rearGearTeeth: 33),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(1), speed: 8.0, distanceFromStart: 8, rearGearIndex: 12, rearGearTeeth: 10),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(2), speed: 8.0, distanceFromStart: 16, rearGearIndex: 3, rearGearTeeth: nil),
        ]
        let sramSummary = try #require(RideGearAnalyticsProcessor.analyze(trackPoints: sramPts, fallbackDrivetrain: .default1x52))
        let sramCog3 = try #require(sramSummary.groups.first?.cogs.first(where: { $0.rearGearIndex == 3 }))
        #expect(sramCog3.rearTeeth == 24)

        // 2. 自定义非标飞轮与所有预设均矛盾（(1, 42T) + (12, 11T)）：绝不套用冲突预设，未观测档位保持 nil
        let customPts: [TrackPoint] = [
            TestSupport.makeTrackPoint(timestamp: baseDate, speed: 8.0, distanceFromStart: 0, rearGearIndex: 1, rearGearTeeth: 42),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(1), speed: 8.0, distanceFromStart: 8, rearGearIndex: 12, rearGearTeeth: 11),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(2), speed: 8.0, distanceFromStart: 16, rearGearIndex: 5, rearGearTeeth: nil),
        ]
        let customSummary = try #require(RideGearAnalyticsProcessor.analyze(trackPoints: customPts, fallbackDrivetrain: .default1x52))
        let customCog5 = try #require(customSummary.groups.first?.cogs.first(where: { $0.rearGearIndex == 5 }))
        #expect(customCog5.rearTeeth == nil)
    }

    @Test("B4 & B5: BLE 策略 3 占空比状态机与对称清理，及踏频/Di2 电量同值去重防重复落盘")
    @MainActor
    func strategy3DutyCycleAndBatteryPersistenceDeduplication() async throws {
        // 1. B4: Strategy-3 10s/45s 占空比循环、过期世代拦截与对称 stop() 清理
        #expect(BLEDeviceConnectionGuard.strategy3ReconnectScanActiveSeconds == 10.0)
        #expect(BLEDeviceConnectionGuard.strategy3ReconnectScanSleepSeconds == 45.0)

        var cycle = BLEDeviceConnectionGuard.Strategy3ReconnectScanDutyCycle()
        #expect(cycle.phase == .idle && !cycle.isEnabled && !cycle.isActivelyScanning)

        let startAction = cycle.begin()
        #expect(startAction == .startScan(generation: 1, activeDuration: 10.0))
        #expect(cycle.isEnabled && cycle.isActivelyScanning)

        let sleepAction = cycle.handleActiveWindowExpired(generation: 1)
        #expect(sleepAction == .stopScanAndSleep(generation: 1, sleepDuration: 45.0))
        #expect(cycle.isEnabled && !cycle.isActivelyScanning)

        // 过期世代回调完全忽略
        #expect(cycle.handleSleepWindowExpired(generation: 99) == .none)
        let resumeScanAction = cycle.handleSleepWindowExpired(generation: 1)
        #expect(resumeScanAction == .startScan(generation: 1, activeDuration: 10.0))
        #expect(cycle.isActivelyScanning)

        // 对称清理（建连/断连/关开关/结束骑行）：幂等 stop 并作废旧世代全部定时器
        #expect(cycle.stop() == .stopAll)
        #expect(cycle.phase == .idle && !cycle.isEnabled && !cycle.isActivelyScanning)
        #expect(cycle.stop() == .none)
        #expect(cycle.handleActiveWindowExpired(generation: 1) == .none)
        #expect(cycle.handleSleepWindowExpired(generation: 1) == .none)

        // 2. B5: 踏频与 Di2 主电池仅在整数百分比变化（含 nil -> 有效值）时触发持久化，同值重复上报零写入，且次级手变电池完整保留
        let (defaults, suiteName) = TestSupport.makeIsolatedUserDefaults(prefix: "BatteryDedup")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableTestClock(baseDate)
        let location = StubLocationService()
        let cadence = StubCadenceSensorService()
        let di2 = StubDi2ControllerService()
        let settingsStore = RideSettingsStore(userDefaults: defaults, syncService: StubSyncService(), autoSyncProfileOnChange: false)

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.pairedCadenceSensor = CadenceSensorBinding(peripheralUUID: UUID().uuidString, name: "XOSS_ARENA_C5368", lastBatteryLevel: nil)
        settings.pairedDi2Device = Di2DeviceBinding(peripheralUUID: UUID().uuidString, name: "RD-R7150", lastBatteryLevel: nil)
        settingsStore.settings = settings

        var calibrationCallbacks = 0
        let manager = makeManager(clock: clock, location: location, cadence: cadence, di2: di2)
        manager.onSettingsCalibrated = { updated in
            calibrationCallbacks += 1
            settingsStore.settings = updated
        }

        await manager.startRide(settings: settingsStore.settings)

        // nil -> 85%（踏频）与 nil -> 90%（Di2）各持久化 1 次
        await cadence.emitBattery(85, at: baseDate.addingTimeInterval(2))
        await di2.emitBattery(90, at: baseDate.addingTimeInterval(3))
        await drainMainActor()
        #expect(calibrationCallbacks == 2)
        #expect(settingsStore.settings.pairedCadenceSensor?.lastBatteryLevel == 85)
        #expect(settingsStore.settings.pairedDi2Device?.lastBatteryLevel == 90)

        // 超过 60s 冷却窗后重复上报相同电量（85% / 90%）：零 onSettingsCalibrated / 零 UserDefaults 重写
        await cadence.emitBattery(85, at: baseDate.addingTimeInterval(120))
        await cadence.emitBattery(85, at: baseDate.addingTimeInterval(240))
        await di2.emitBattery(90, at: baseDate.addingTimeInterval(120))
        await di2.emitBattery(90, at: baseDate.addingTimeInterval(240))
        await drainMainActor()
        #expect(calibrationCallbacks == 2)

        // 电量真实变化（85 -> 84，90 -> 80）立即落盘；次级手变电池正常同步更新
        await cadence.emitBattery(84, at: baseDate.addingTimeInterval(300))
        await di2.emitBattery(80, at: baseDate.addingTimeInterval(301))
        await di2.emitSample(Di2TelemetrySample(timestamp: baseDate.addingTimeInterval(302), connectionState: .connected, secondaryBatteryLevels: [80, 70]))
        await drainMainActor()
        #expect(calibrationCallbacks == 4)
        #expect(settingsStore.settings.pairedCadenceSensor?.lastBatteryLevel == 84)
        #expect(settingsStore.settings.pairedDi2Device?.lastBatteryLevel == 80)
        #expect(manager.liveState.di2SecondaryBatteryLevels == [80, 70])

        await manager.discardRide()
    }
}

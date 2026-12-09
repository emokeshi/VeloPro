//
//  ExternalDevicesSettingsView.swift
//  VeloPro
//
//  外接设备管理中心（对标 Garmin / Wahoo / Hammerhead 专业码表信息架构）：
//  - 一级总览页：心率系统通道状态行 + 统一「我的传感器」卡片流（含启用开关）+ 克制添加入口；
//  - 统一扫描配对弹窗：广播名 + UUID 末 4 位短 ID + 信号格 + 15s 自动停扫 + 实连协议握手验证防误绑；
//  - 统一传感器详情页：共享 `ExternalSensorDetailSessionController` 消除双份状态机，完整呈现主/次级电池、
//    语义准确的连接/断开/刷新操作、别名/启停管理，以及同页内嵌不断连的「握把按键」全通道实时检测配置。
//

import Foundation
import Observation
import SwiftUI

// MARK: - 统一传感器状态徽标、入口副标题与配对握手验证纯逻辑

/// 统一外接 BLE 传感器状态徽标（准确区分已连接 / 连接中 / 待唤醒 / 已停用 / 蓝牙关闭 / 未连接）。
nonisolated enum ExternalSensorBadgeState: Equatable, Sendable {
    case disabled
    case connected
    case connecting
    case scanning
    case awaitingWakeup
    case disconnected
    case wrongModeSpeedOnly
    case bluetoothUnavailable

    var label: String {
        switch self {
        case .disabled: "已停用"
        case .connected: "已连接"
        case .connecting: "连接中"
        case .scanning: "搜索中"
        case .awaitingWakeup: "待唤醒"
        case .disconnected: "未连接"
        case .wrongModeSpeedOnly: "模式不符"
        case .bluetoothUnavailable: "蓝牙关闭"
        }
    }

    var showsSpinner: Bool {
        self == .connecting || self == .scanning
    }

    static func resolve(
        isEnabled: Bool,
        connectionState: ExternalSensorConnectionState,
        isAwaitingWakeup: Bool,
        isRidingSessionActive: Bool
    ) -> ExternalSensorBadgeState {
        guard isEnabled else { return .disabled }
        switch connectionState {
        case .connected:
            return .connected
        case .connecting:
            return (!isRidingSessionActive && isAwaitingWakeup) ? .awaitingWakeup : .connecting
        case .scanning:
            return .scanning
        case .wrongModeSpeedOnly:
            return .wrongModeSpeedOnly
        case .bluetoothUnavailable:
            return .bluetoothUnavailable
        case .disconnected:
            return (!isRidingSessionActive && isAwaitingWakeup) ? .awaitingWakeup : .disconnected
        }
    }
}

/// 设置首页「外接设备」瓷砖副标题格式化器（同时兼顾 Apple 健康心率通道与已启用 BLE 传感器状态）。
nonisolated enum ExternalDevicesEntrySummary: Sendable {
    struct DisplaySummary: Equatable, Sendable {
        let subtitle: String
        let isHighlighted: Bool
    }

    static func resolve(
        isHeartRateActive: Bool,
        isHeartRateAuthorized: Bool,
        pairedCadence: CadenceSensorBinding?,
        cadenceBattery: Int?,
        cadenceState: CadenceSensorConnectionState,
        pairedDi2: Di2DeviceBinding?,
        di2Battery: Int?,
        di2State: Di2ConnectionState,
        isRidingSessionActive: Bool
    ) -> DisplaySummary {
        let activeCadence = pairedCadence?.isEnabled == true ? pairedCadence : nil
        let activeDi2 = pairedDi2?.isEnabled == true ? pairedDi2 : nil
        let hasDisabledSensor = (pairedCadence?.isEnabled == false) || (pairedDi2?.isEnabled == false)

        let hrCompactLabel: String? = if isHeartRateActive {
            "心率在线"
        } else if isHeartRateAuthorized {
            "心率就绪"
        } else {
            nil
        }

        let enabledCount = (activeCadence != nil ? 1 : 0) + (activeDi2 != nil ? 1 : 0)
        let isHighlighted = isHeartRateActive || isHeartRateAuthorized || enabledCount > 0

        if enabledCount == 0 {
            if isHeartRateActive {
                let text = hasDisabledSensor ? "心率在线 · 外设停用" : "心率已连接"
                return DisplaySummary(subtitle: text, isHighlighted: true)
            }
            if isHeartRateAuthorized {
                let text = hasDisabledSensor ? "心率就绪 · 外设停用" : "心率已就绪"
                return DisplaySummary(subtitle: text, isHighlighted: true)
            }
            return DisplaySummary(
                subtitle: hasDisabledSensor ? "外设已停用" : "未连接",
                isHighlighted: false
            )
        }

        if enabledCount == 1 {
            let sensorSegment: String
            if activeCadence != nil {
                if isRidingSessionActive {
                    if cadenceState == .connected {
                        sensorSegment = cadenceBattery.map { "踏频 \($0)%" } ?? "踏频在线"
                    } else {
                        sensorSegment = "踏频\(cadenceState.displayName)"
                    }
                } else {
                    sensorSegment = cadenceBattery.map { "踏频 \($0)%" } ?? "踏频"
                }
            } else {
                if isRidingSessionActive {
                    if di2State == .connected {
                        sensorSegment = di2Battery.map { "电变 \($0)%" } ?? "电变在线"
                    } else {
                        sensorSegment = "电变\(di2State.displayName)"
                    }
                } else {
                    sensorSegment = di2Battery.map { "电变 \($0)%" } ?? "电变"
                }
            }

            if let hrCompactLabel {
                return DisplaySummary(
                    subtitle: "\(hrCompactLabel) · \(sensorSegment)",
                    isHighlighted: isHighlighted
                )
            }
            return DisplaySummary(subtitle: sensorSegment, isHighlighted: isHighlighted)
        }

        // 同时启用踏频与电变
        if isRidingSessionActive {
            let connectedBLECount = (cadenceState == .connected ? 1 : 0) + (di2State == .connected ? 1 : 0)
            let bleSegment = connectedBLECount > 0
                ? "\(connectedBLECount)/\(enabledCount) 外设在线"
                : "2 项外设连接中"
            if let hrCompactLabel {
                return DisplaySummary(
                    subtitle: "\(hrCompactLabel) · \(bleSegment)",
                    isHighlighted: true
                )
            }
            return DisplaySummary(subtitle: bleSegment, isHighlighted: true)
        }

        if let hrCompactLabel {
            return DisplaySummary(
                subtitle: "\(hrCompactLabel) · 踏频 · 电变",
                isHighlighted: true
            )
        }
        var parts: [String] = []
        parts.append(cadenceBattery.map { "踏频 \($0)%" } ?? "踏频")
        parts.append(di2Battery.map { "电变 \($0)%" } ?? "电变")
        return DisplaySummary(subtitle: parts.joined(separator: " · "), isHighlighted: true)
    }
}

/// 扫描配对前实连协议握手验证结果。
nonisolated enum ExternalSensorPairingResult: Equatable, Sendable {
    case verified(batteryLevel: Int?)
    case wrongModeSpeedOnly
    case bluetoothUnavailable
    case timedOut
    case failed

    var errorMessage: String? {
        switch self {
        case .verified:
            nil
        case .wrongModeSpeedOnly:
            "检测到速度模式，请切换为踏频模式后重试"
        case .bluetoothUnavailable:
            "请在系统设置中开启蓝牙"
        case .timedOut:
            "连接验证超时，请唤醒设备后重试"
        case .failed:
            "无法完成设备协议握手，请靠近设备重试"
        }
    }
}

/// 扫描候选设备配对前的实际连接与协议握手校验器（防误绑纯速度传感器或无效广播外设）。
nonisolated enum ExternalSensorPairingVerifier: Sendable {
    static func verifyCadence(
        peripheralUUID: String,
        name: String,
        service: any CadenceSensorServiceProtocol,
        timeoutSeconds: TimeInterval = BLEDeviceConnectionGuard.pairingHandshakeTimeoutSeconds
    ) async -> ExternalSensorPairingResult {
        let token = UUID()
        let candidate = CadenceSensorBinding(peripheralUUID: peripheralUUID, name: name)
        guard let stream = try? await service.connect(to: candidate, sessionToken: token) else {
            return .failed
        }
        defer {
            Task { await service.disconnectSettingsVerification(sessionToken: token) }
        }

        let effectiveTimeout = max(0.2, timeoutSeconds)
        return await withTaskGroup(of: ExternalSensorPairingResult?.self) { group in
            group.addTask {
                var latestBattery: Int?
                for await sample in stream {
                    if let level = sample.batteryLevel {
                        latestBattery = level
                    }
                    switch sample.connectionState {
                    case .wrongModeSpeedOnly:
                        return .wrongModeSpeedOnly
                    case .bluetoothUnavailable:
                        return .bluetoothUnavailable
                    case .connected:
                        if sample.isProtocolVerified || sample.crankMeasurement != nil {
                            return .verified(batteryLevel: latestBattery)
                        }
                    case .disconnected, .connecting, .scanning:
                        break
                    }
                }
                return .failed
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(effectiveTimeout))
                return .timedOut
            }

            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first ?? .timedOut
        }
    }

    static func verifyDi2(
        peripheralUUID: String,
        name: String,
        service: any Di2ControllerServiceProtocol,
        timeoutSeconds: TimeInterval = BLEDeviceConnectionGuard.pairingHandshakeTimeoutSeconds
    ) async -> ExternalSensorPairingResult {
        let token = UUID()
        let candidate = Di2DeviceBinding(peripheralUUID: peripheralUUID, name: name)
        guard let stream = try? await service.connect(to: candidate, sessionToken: token) else {
            return .failed
        }
        defer {
            Task { await service.disconnectSettingsVerification(sessionToken: token) }
        }

        let effectiveTimeout = max(0.2, timeoutSeconds)
        return await withTaskGroup(of: ExternalSensorPairingResult?.self) { group in
            group.addTask {
                var latestBattery: Int?
                for await sample in stream {
                    if let level = sample.batteryLevel {
                        latestBattery = level
                    }
                    switch sample.connectionState {
                    case .bluetoothUnavailable:
                        return .bluetoothUnavailable
                    case .connected:
                        if sample.isProtocolVerified || sample.gearState != nil || !sample.buttonEvents.isEmpty {
                            return .verified(batteryLevel: latestBattery)
                        }
                    case .disconnected, .connecting, .scanning:
                        break
                    }
                }
                return .failed
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(effectiveTimeout))
                return .timedOut
            }

            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first ?? .timedOut
        }
    }
}

// MARK: - 共享详情页验证会话控制器（踏频与电变唯一状态机，彻底消除重复逻辑）

@MainActor
@Observable
final class ExternalSensorDetailSessionController {
    private let cadenceService: any CadenceSensorServiceProtocol
    private let di2Service: any Di2ControllerServiceProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol

    var verificationConnectionState: ExternalSensorConnectionState = .disconnected
    var isAwaitingWakeup = false
    var isRefreshingTelemetry = false
    var userDidDisconnectManually = false
    var verificationCadence: Int?
    var verificationBatteryLevel: Int?
    var verificationSecondaryBatteryLevels: [Int] = []
    var verificationGearState: Di2GearState?
    var highlightedButtonEvent: Di2ButtonEvent?

    @ObservationIgnored private var activeVerificationToken: UUID?
    @ObservationIgnored private var didDisconnectForBackground = false
    @ObservationIgnored private var cadenceProcessor = CadenceMetricsProcessor()
    @ObservationIgnored private var hasReceivedCrankPacket = false
    @ObservationIgnored private var lastButtonToneDate: Date?
    @ObservationIgnored private var verificationTask: Task<Void, Never>?
    @ObservationIgnored private var coastingTickTask: Task<Void, Never>?
    @ObservationIgnored private var wakeupTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var buttonHighlightResetTask: Task<Void, Never>?

    init(
        cadenceService: any CadenceSensorServiceProtocol,
        di2Service: any Di2ControllerServiceProtocol,
        voiceService: any VoiceAnnouncementServiceProtocol
    ) {
        self.cadenceService = cadenceService
        self.di2Service = di2Service
        self.voiceService = voiceService
    }

    var hasActiveVerification: Bool {
        activeVerificationToken != nil
    }

    func startVerificationIfEligible(
        for kind: ExternalSensorKind,
        settingsStore: RideSettingsStore,
        isRidingSessionActive: Bool,
        forceManualConnect: Bool = false
    ) {
        guard !isRidingSessionActive else { return }
        guard isSensorEnabled(kind: kind, in: settingsStore.settings) else {
            teardown(for: kind, awaitingWakeup: false, stopScan: false, respectRideSession: false, isRidingSessionActive: false)
            return
        }
        if !forceManualConnect && (activeVerificationToken != nil || userDidDisconnectManually) {
            return
        }

        stopTasks()
        let sessionToken = UUID()
        activeVerificationToken = sessionToken
        userDidDisconnectManually = false
        didDisconnectForBackground = false
        verificationConnectionState = .connecting
        isAwaitingWakeup = false
        isRefreshingTelemetry = false
        verificationCadence = nil
        verificationBatteryLevel = nil
        verificationSecondaryBatteryLevels = []
        verificationGearState = nil
        cadenceProcessor.reset()
        hasReceivedCrankPacket = false

        wakeupTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(BLEDeviceConnectionGuard.verificationWakeupTimeoutSeconds))
            guard let self,
                  !Task.isCancelled,
                  self.activeVerificationToken == sessionToken,
                  self.verificationConnectionState == .connecting else {
                return
            }
            self.teardown(
                for: kind,
                awaitingWakeup: true,
                stopScan: false,
                respectRideSession: false,
                isRidingSessionActive: false
            )
        }

        switch kind {
        case .cadence:
            guard let sensor = settingsStore.settings.pairedCadenceSensor, sensor.isEnabled else { return }
            runCadenceVerification(sensor: sensor, sessionToken: sessionToken, settingsStore: settingsStore)
        case .electronicShifting:
            guard let device = settingsStore.settings.pairedDi2Device, device.isEnabled else { return }
            runDi2Verification(device: device, sessionToken: sessionToken, settingsStore: settingsStore)
        }
    }

    func disconnectManually(for kind: ExternalSensorKind, isRidingSessionActive: Bool) {
        userDidDisconnectManually = true
        didDisconnectForBackground = false
        teardown(
            for: kind,
            awaitingWakeup: false,
            stopScan: false,
            respectRideSession: false,
            isRidingSessionActive: isRidingSessionActive
        )
    }

    func refreshLiveReadings(
        for kind: ExternalSensorKind,
        settingsStore: RideSettingsStore,
        isRidingSessionActive: Bool
    ) {
        guard !isRefreshingTelemetry else { return }
        isRefreshingTelemetry = true
        let cadenceSvc = cadenceService
        let di2Svc = di2Service
        Task { @MainActor [weak self] in
            defer { self?.isRefreshingTelemetry = false }
            let now = Date()
            switch kind {
            case .cadence:
                if let level = await cadenceSvc.readBatteryLevel(), (0...100).contains(level) {
                    self?.verificationBatteryLevel = level
                    if var current = settingsStore.settings.pairedCadenceSensor {
                        current.lastBatteryLevel = level
                        current.lastBatteryUpdatedAt = now
                        settingsStore.settings.pairedCadenceSensor = current
                    }
                }
            case .electronicShifting:
                if let level = await di2Svc.readBatteryLevel(), (0...100).contains(level) {
                    self?.verificationBatteryLevel = level
                    if var current = settingsStore.settings.pairedDi2Device {
                        current.lastBatteryLevel = level
                        current.lastBatteryUpdatedAt = now
                        settingsStore.settings.pairedDi2Device = current
                    }
                }
                let secondary = await di2Svc.currentSecondaryBatteryLevels()
                if !secondary.isEmpty {
                    self?.verificationSecondaryBatteryLevels = secondary
                }
            }
            if isRidingSessionActive {
                // 骑行态由 CyclingSessionManager 主流更新，此处仅做按需读电补充
            }
        }
    }

    func handleScenePhaseChange(
        to newPhase: ScenePhase,
        kind: ExternalSensorKind,
        settingsStore: RideSettingsStore,
        isRidingSessionActive: Bool,
        dismissScanner: () -> Void
    ) {
        guard !isRidingSessionActive else { return }
        switch newPhase {
        case .background:
            dismissScanner()
            didDisconnectForBackground = (activeVerificationToken != nil) && !userDidDisconnectManually
            teardown(
                for: kind,
                awaitingWakeup: false,
                stopScan: true,
                respectRideSession: false,
                isRidingSessionActive: false
            )
        case .active:
            if didDisconnectForBackground, !userDidDisconnectManually, activeVerificationToken == nil {
                didDisconnectForBackground = false
                startVerificationIfEligible(
                    for: kind,
                    settingsStore: settingsStore,
                    isRidingSessionActive: false
                )
            }
        default:
            break
        }
    }

    func teardown(
        for kind: ExternalSensorKind,
        awaitingWakeup: Bool,
        stopScan: Bool,
        respectRideSession: Bool,
        isRidingSessionActive: Bool
    ) {
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        stopTasks()
        verificationConnectionState = .disconnected
        isAwaitingWakeup = awaitingWakeup
        isRefreshingTelemetry = false
        verificationCadence = nil
        verificationGearState = nil
        verificationSecondaryBatteryLevels = []
        cadenceProcessor.reset()
        hasReceivedCrankPacket = false

        let keepSessionAlive = respectRideSession && isRidingSessionActive
        let cadenceSvc = cadenceService
        let di2Svc = di2Service
        Task {
            switch kind {
            case .cadence:
                if stopScan { await cadenceSvc.stopScanning() }
                if !keepSessionAlive {
                    await cadenceSvc.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
                }
            case .electronicShifting:
                if stopScan { await di2Svc.stopScanning() }
                if !keepSessionAlive {
                    await di2Svc.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
                }
            }
        }
    }

    // MARK: - 传感器协议流监听实现

    private func isSensorEnabled(kind: ExternalSensorKind, in settings: RideSettings) -> Bool {
        switch kind {
        case .cadence:
            return settings.pairedCadenceSensor?.isEnabled == true
        case .electronicShifting:
            return settings.pairedDi2Device?.isEnabled == true
        }
    }

    private func runCadenceVerification(
        sensor: CadenceSensorBinding,
        sessionToken: UUID,
        settingsStore: RideSettingsStore
    ) {
        let service = cadenceService
        let expectedUUID = sensor.peripheralUUID
        verificationTask = Task { @MainActor [weak self] in
            defer {
                self?.coastingTickTask?.cancel(); self?.coastingTickTask = nil
                self?.wakeupTimeoutTask?.cancel(); self?.wakeupTimeoutTask = nil
            }
            guard let self, !Task.isCancelled else { return }

            await service.setBatteryLevelHandler { level, updatedAt in
                let clamped = min(100, max(0, level))
                Task { @MainActor in
                    guard var current = settingsStore.settings.pairedCadenceSensor,
                          current.peripheralUUID == expectedUUID else {
                        return
                    }
                    if current.lastBatteryLevel != clamped || current.lastBatteryUpdatedAt != updatedAt {
                        current.lastBatteryLevel = clamped
                        current.lastBatteryUpdatedAt = updatedAt
                        settingsStore.settings.pairedCadenceSensor = current
                    }
                }
            }
            guard !Task.isCancelled else { return }

            do {
                let stream = try await service.connect(to: sensor, sessionToken: sessionToken)
                if Task.isCancelled {
                    await service.disconnectSettingsVerification(sessionToken: sessionToken)
                    return
                }
                self.startCoastingTickTask()
                for await sample in stream {
                    guard !Task.isCancelled else { break }
                    self.handleCadenceSample(sample, expectedUUID: expectedUUID, settingsStore: settingsStore)
                }
            } catch {
                if !Task.isCancelled {
                    self.verificationConnectionState = .disconnected
                    self.isAwaitingWakeup = false
                    self.verificationCadence = nil
                }
            }
        }
    }

    private func handleCadenceSample(
        _ sample: CadenceTelemetrySample,
        expectedUUID: String,
        settingsStore: RideSettingsStore
    ) {
        verificationConnectionState = sample.connectionState.unifiedState
        if let battery = sample.batteryLevel, (0...100).contains(battery) {
            verificationBatteryLevel = battery
            if var current = settingsStore.settings.pairedCadenceSensor,
               current.peripheralUUID == expectedUUID {
                let changed = current.lastBatteryLevel != battery
                let cooldown = BLEDeviceConnectionGuard.BatteryReadPolicy.coinCellSmoothed.persistenceCooldownSeconds
                let cooled = current.lastBatteryUpdatedAt.map { sample.timestamp.timeIntervalSince($0) >= cooldown } ?? true
                if changed || cooled {
                    current.lastBatteryLevel = battery
                    current.lastBatteryUpdatedAt = sample.timestamp
                    settingsStore.settings.pairedCadenceSensor = current
                }
            }
        }

        switch sample.connectionState {
        case .connected:
            isAwaitingWakeup = false
            wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
        case .connecting:
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            verificationCadence = nil
            hasReceivedCrankPacket = false
            return
        case .wrongModeSpeedOnly, .bluetoothUnavailable, .disconnected, .scanning:
            isAwaitingWakeup = false
            wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            verificationCadence = nil
            hasReceivedCrankPacket = false
            return
        }

        if let crank = sample.crankMeasurement {
            hasReceivedCrankPacket = true
            verificationCadence = cadenceProcessor.ingest(crank, at: sample.timestamp).currentCadence
        } else if !hasReceivedCrankPacket, let rpm = sample.currentCadence {
            verificationCadence = rpm
        }
    }

    private func startCoastingTickTask() {
        coastingTickTask?.cancel()
        coastingTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self,
                      !Task.isCancelled,
                      self.verificationConnectionState == .connected,
                      self.hasReceivedCrankPacket else {
                    continue
                }
                self.verificationCadence = self.cadenceProcessor.tick(at: Date()).currentCadence
            }
        }
    }

    private func runDi2Verification(
        device: Di2DeviceBinding,
        sessionToken: UUID,
        settingsStore: RideSettingsStore
    ) {
        let service = di2Service
        let expectedUUID = device.peripheralUUID
        verificationTask = Task { @MainActor [weak self] in
            defer {
                self?.wakeupTimeoutTask?.cancel(); self?.wakeupTimeoutTask = nil
            }
            guard let self, !Task.isCancelled else { return }

            await service.setBatteryLevelHandler { level, updatedAt in
                let clamped = min(100, max(0, level))
                Task { @MainActor in
                    guard var current = settingsStore.settings.pairedDi2Device,
                          current.peripheralUUID == expectedUUID else {
                        return
                    }
                    if current.lastBatteryLevel != clamped || current.lastBatteryUpdatedAt != updatedAt {
                        current.lastBatteryLevel = clamped
                        current.lastBatteryUpdatedAt = updatedAt
                        settingsStore.settings.pairedDi2Device = current
                    }
                }
            }
            guard !Task.isCancelled else { return }

            do {
                let stream = try await service.connect(to: device, sessionToken: sessionToken)
                if Task.isCancelled {
                    await service.disconnectSettingsVerification(sessionToken: sessionToken)
                    return
                }
                for await sample in stream {
                    guard !Task.isCancelled else { break }
                    self.handleDi2Sample(sample, expectedUUID: expectedUUID, settingsStore: settingsStore)
                }
            } catch {
                if !Task.isCancelled {
                    self.verificationConnectionState = .disconnected
                    self.isAwaitingWakeup = false
                }
            }
        }
    }

    private func handleDi2Sample(
        _ sample: Di2TelemetrySample,
        expectedUUID: String,
        settingsStore: RideSettingsStore
    ) {
        verificationConnectionState = sample.connectionState.unifiedState
        if sample.connectionState != .connected {
            verificationGearState = nil
            verificationSecondaryBatteryLevels = []
        } else {
            if let gear = sample.gearState {
                verificationGearState = gear
            }
            if !sample.secondaryBatteryLevels.isEmpty {
                verificationSecondaryBatteryLevels = sample.secondaryBatteryLevels
            }
        }

        if let battery = sample.batteryLevel, (0...100).contains(battery) {
            verificationBatteryLevel = battery
            if var current = settingsStore.settings.pairedDi2Device,
               current.peripheralUUID == expectedUUID {
                if current.lastBatteryLevel != battery || current.lastBatteryUpdatedAt != sample.timestamp {
                    current.lastBatteryLevel = battery
                    current.lastBatteryUpdatedAt = sample.timestamp
                    settingsStore.settings.pairedDi2Device = current
                }
            }
        }

        for event in sample.buttonEvents {
            handleLiveHardwareButtonPress(event)
        }

        switch sample.connectionState {
        case .connected, .bluetoothUnavailable, .disconnected, .scanning:
            isAwaitingWakeup = false
            wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
        case .connecting:
            break
        }
    }

    /// 握把按键实时触发反馈：在详情页内直接高亮物理通道与手势并播放 `.buttonConfirmation` 轻音。
    func handleLiveHardwareButtonPress(_ event: Di2ButtonEvent) {
        highlightedButtonEvent = event
        HapticFeedback.light()

        buttonHighlightResetTask?.cancel()
        let eventID = event.id
        buttonHighlightResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard let self, !Task.isCancelled, self.highlightedButtonEvent?.id == eventID else { return }
            self.highlightedButtonEvent = nil
        }

        let now = event.timestamp
        if let lastDate = lastButtonToneDate, now.timeIntervalSince(lastDate) < 0.35 {
            return
        }
        lastButtonToneDate = now
        let voice = voiceService
        Task {
            await voice.announce(.buttonConfirmation, mode: .soundEffect)
        }
    }

    private func stopTasks() {
        verificationTask?.cancel(); verificationTask = nil
        coastingTickTask?.cancel(); coastingTickTask = nil
        wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
        buttonHighlightResetTask?.cancel(); buttonHighlightResetTask = nil
    }
}

// MARK: - 一级页面：「外接设备」总览页

struct ExternalDevicesSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    private let cadenceService: any CadenceSensorServiceProtocol
    private let di2Service: any Di2ControllerServiceProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol
    private let healthKitService: HealthKitWorkoutService

    private struct ScannerPresentation: Identifiable {
        let kind: ExternalSensorKind
        let isReplacing: Bool

        var id: String { "\(kind.rawValue)-\(isReplacing)" }
    }

    @State private var isHeartRateAuthorized = false
    @State private var isRequestingHealthAuth = false
    @State private var activeScanner: ScannerPresentation?
    @State private var detailNavigationKindAfterPairing: ExternalSensorKind?

    init(
        cadenceService: any CadenceSensorServiceProtocol = CoreBluetoothCadenceService.shared,
        di2Service: any Di2ControllerServiceProtocol = CoreBluetoothDi2Service.shared,
        voiceService: any VoiceAnnouncementServiceProtocol = VoiceCueService.shared,
        healthKitService: HealthKitWorkoutService = .shared
    ) {
        self.cadenceService = cadenceService
        self.di2Service = di2Service
        self.voiceService = voiceService
        self.healthKitService = healthKitService
    }

    private var isRidingSessionActive: Bool {
        sessionManager.liveState.state.isActiveSession
    }

    private var pairedKinds: [ExternalSensorKind] {
        var kinds: [ExternalSensorKind] = []
        if settingsStore.settings.pairedCadenceSensor != nil {
            kinds.append(.cadence)
        }
        if settingsStore.settings.pairedDi2Device != nil {
            kinds.append(.electronicShifting)
        }
        return kinds
    }

    private var unconfiguredKinds: [ExternalSensorKind] {
        ExternalSensorKind.allCases.filter { !pairedKinds.contains($0) }
    }

    private func isPaired(_ kind: ExternalSensorKind) -> Bool {
        pairedKinds.contains(kind)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                heartRateChannelSection
                mySensorsSection
                if !unconfiguredKinds.isEmpty {
                    addSensorsSection
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .navigationTitle("外接设备")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(ExternalSensorKind.allCases) { kind in
                        let replacing = isPaired(kind)
                        Button {
                            HapticFeedback.light()
                            activeScanner = ScannerPresentation(kind: kind, isReplacing: replacing)
                        } label: {
                            Label(
                                replacing ? kind.replaceActionTitle : kind.addActionTitle,
                                systemImage: kind.systemImage
                            )
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(isRidingSessionActive ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.cyclingOrange)
                }
                .accessibilityLabel("添加或更换传感器")
                .disabled(isRidingSessionActive)
            }
        }
        .task {
            isHeartRateAuthorized = await healthKitService.isWorkoutAuthorized()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background, !isRidingSessionActive {
                activeScanner = nil
            }
        }
        .navigationDestination(item: $detailNavigationKindAfterPairing) { kind in
            ExternalSensorDetailView(
                kind: kind,
                cadenceService: cadenceService,
                di2Service: di2Service,
                voiceService: voiceService
            )
        }
        .sheet(item: $activeScanner) { presentation in
            scannerSheet(for: presentation.kind, isReplacing: presentation.isReplacing)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .presentationBackground(VeloPalette.canvas)
        }
    }

    // MARK: - 1. 心率系统通道（克制状态行 + 一键授权，绝不伪装假硬件详情页）

    private var heartRateChannelSection: some View {
        let isActive = sessionManager.liveState.heartRateSignalStatus == .active
        let liveBpm = isActive ? sessionManager.liveState.currentHeartRate : nil
        let style: DeviceBadgeStyle = {
            if isActive {
                return .init(label: "已连接", showsSpinner: false, dotColor: VeloPalette.statusGreen, textColor: VeloPalette.statusGreen)
            }
            if isHeartRateAuthorized {
                return .init(label: "已就绪", showsSpinner: false, dotColor: VeloPalette.cyclingOrange, textColor: VeloPalette.cyclingOrange)
            }
            return .init(label: "未授权", showsSpinner: false, dotColor: VeloPalette.secondaryText.opacity(0.45), textColor: VeloPalette.secondaryText)
        }()

        return VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: "心率通道")
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "heart")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(isActive ? VeloPalette.semanticHeartRate : VeloPalette.primaryText)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple 健康")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(VeloPalette.primaryText)
                        if let liveBpm {
                            Text("实时心率 \(liveBpm) bpm")
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(VeloPalette.secondaryText)
                        } else {
                            Text("系统心率实时通道")
                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(VeloPalette.secondaryText)
                        }
                    }

                    Spacer(minLength: 8)
                    DeviceStatusBadgeView(style: style)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 56)

                if !isHeartRateAuthorized {
                    HairlineDivider(axis: .horizontal).padding(.leading, 52)
                    Button(action: requestHealthAuthorization) {
                        HStack {
                            Text("授权访问")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(VeloPalette.cyclingOrange)
                            Spacer()
                            if isRequestingHealthAuth {
                                ProgressView().scaleEffect(0.8).tint(VeloPalette.cyclingOrange)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                    .disabled(isRequestingHealthAuth)
                }
            }
            .veloCardChrome(cornerRadius: 20)
        }
    }

    // MARK: - 2. 我的传感器统一卡片流

    @ViewBuilder
    private var mySensorsSection: some View {
        if !pairedKinds.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                DeviceSectionEyebrow(title: "我的传感器")

                ForEach(pairedKinds) { kind in
                    sensorOverviewCard(for: kind)
                }
            }
        }
    }

    private func sensorOverviewCard(for kind: ExternalSensorKind) -> some View {
        let info = sensorOverviewInfo(for: kind)
        return VStack(spacing: 0) {
            NavigationLink {
                ExternalSensorDetailView(
                    kind: kind,
                    cadenceService: cadenceService,
                    di2Service: di2Service,
                    voiceService: voiceService
                )
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: kind.systemImage)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(info.isEnabled ? VeloPalette.primaryText : VeloPalette.secondaryText.opacity(0.6))
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(info.displayName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(info.isEnabled ? VeloPalette.primaryText : VeloPalette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(info.subtitle)
                            .font(.system(size: 13, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)
                    DeviceStatusBadgeView(style: DeviceBadgeStyle.unified(info.badge))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))

            HairlineDivider(axis: .horizontal).padding(.leading, 52)

            HStack(spacing: 12) {
                Text(info.isEnabled ? "骑行时自动连接" : "已停用")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)
                Spacer(minLength: 8)
                Toggle(
                    "",
                    isOn: sensorEnabledBinding(for: kind)
                )
                .labelsHidden()
                .tint(VeloPalette.cyclingOrange)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 46)
        }
        .veloCardChrome(cornerRadius: 20)
    }

    // MARK: - 3. 添加传感器入口

    private var addSensorsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: pairedKinds.isEmpty ? "我的传感器" : "添加传感器")

            VStack(spacing: 0) {
                ForEach(Array(unconfiguredKinds.enumerated()), id: \.element.id) { index, kind in
                    if index > 0 {
                        HairlineDivider(axis: .horizontal).padding(.leading, 52)
                    }
                    let color = isRidingSessionActive ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.cyclingOrange
                    Button {
                        HapticFeedback.light()
                        activeScanner = ScannerPresentation(kind: kind, isReplacing: false)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: kind.systemImage)
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(color)
                                .frame(width: 24)
                            Text(kind.addActionTitle)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(color)
                            Spacer()
                            Image(systemName: "plus")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(color)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 54)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
                    .disabled(isRidingSessionActive)
                }
            }
            .veloCardChrome(cornerRadius: 20)
        }
    }

    // MARK: - 辅助计算与绑定

    private struct SensorOverviewInfo {
        let displayName: String
        let subtitle: String
        let isEnabled: Bool
        let badge: ExternalSensorBadgeState
    }

    private func sensorOverviewInfo(for kind: ExternalSensorKind) -> SensorOverviewInfo {
        switch kind {
        case .cadence:
            guard let sensor = settingsStore.settings.pairedCadenceSensor else {
                return SensorOverviewInfo(displayName: kind.displayName, subtitle: kind.shortName, isEnabled: false, badge: .disabled)
            }
            let rawState: ExternalSensorConnectionState = isRidingSessionActive
                ? sessionManager.liveState.cadenceConnectionState.unifiedState
                : .disconnected
            let badge = ExternalSensorBadgeState.resolve(
                isEnabled: sensor.isEnabled,
                connectionState: rawState,
                isAwaitingWakeup: false,
                isRidingSessionActive: isRidingSessionActive
            )
            let battery = isRidingSessionActive
                ? (sessionManager.liveState.cadenceBatteryLevel ?? sensor.lastBatteryLevel)
                : sensor.lastBatteryLevel
            var parts: [String] = [kind.shortName]
            if sensor.isEnabled, isRidingSessionActive, rawState == .connected, let rpm = sessionManager.liveState.currentCadence {
                parts.append("\(rpm) RPM")
            }
            if let battery {
                parts.append("电量 \(battery)%")
            }
            return SensorOverviewInfo(
                displayName: sensor.displayName,
                subtitle: parts.joined(separator: " · "),
                isEnabled: sensor.isEnabled,
                badge: badge
            )

        case .electronicShifting:
            guard let device = settingsStore.settings.pairedDi2Device else {
                return SensorOverviewInfo(displayName: kind.displayName, subtitle: kind.shortName, isEnabled: false, badge: .disabled)
            }
            let rawState: ExternalSensorConnectionState = isRidingSessionActive
                ? sessionManager.liveState.di2ConnectionState.unifiedState
                : .disconnected
            let badge = ExternalSensorBadgeState.resolve(
                isEnabled: device.isEnabled,
                connectionState: rawState,
                isAwaitingWakeup: false,
                isRidingSessionActive: isRidingSessionActive
            )
            let battery = isRidingSessionActive
                ? (sessionManager.liveState.di2BatteryLevel ?? device.lastBatteryLevel)
                : device.lastBatteryLevel
            var parts: [String] = [kind.shortName]
            if device.isEnabled, isRidingSessionActive, rawState == .connected, let gear = sessionManager.liveState.currentDi2Gear {
                if let resolved = settingsStore.settings.di2DrivetrainConfig.resolveGear(
                    frontIndex: gear.frontGearIndex,
                    rearIndex: gear.rearGearIndex
                ) {
                    parts.append(resolved.combinationText)
                } else {
                    parts.append("\(gear.rearGearIndex)档")
                }
            }
            if let battery {
                parts.append("主电池 \(battery)%")
            }
            return SensorOverviewInfo(
                displayName: device.displayName,
                subtitle: parts.joined(separator: " · "),
                isEnabled: device.isEnabled,
                badge: badge
            )
        }
    }

    private func sensorEnabledBinding(for kind: ExternalSensorKind) -> Binding<Bool> {
        Binding(
            get: {
                switch kind {
                case .cadence:
                    return settingsStore.settings.pairedCadenceSensor?.isEnabled ?? false
                case .electronicShifting:
                    return settingsStore.settings.pairedDi2Device?.isEnabled ?? false
                }
            },
            set: { newValue in
                HapticFeedback.selection()
                switch kind {
                case .cadence:
                    settingsStore.settings.pairedCadenceSensor?.isEnabled = newValue
                case .electronicShifting:
                    settingsStore.settings.pairedDi2Device?.isEnabled = newValue
                }
                sessionManager.syncPreferences(settingsStore.settings)
            }
        )
    }

    private func requestHealthAuthorization() {
        guard !isRequestingHealthAuth else { return }
        HapticFeedback.light()
        isRequestingHealthAuth = true
        let service = healthKitService
        Task { @MainActor in
            defer { isRequestingHealthAuth = false }
            let granted = (try? await service.requestAuthorization()) ?? false
            let authorized = granted ? true : await service.isWorkoutAuthorized()
            isHeartRateAuthorized = authorized
            if authorized {
                let profile = await service.fetchBodyProfile()
                settingsStore.applyHealthKitBodyProfile(profile)
                await service.prewarmAndCleanupOrphanedSessions()
            }
        }
    }

    private func scannerSheet(for kind: ExternalSensorKind, isReplacing: Bool) -> some View {
        let cadenceSvc = cadenceService
        let di2Svc = di2Service
        let boundUUID: String? = switch kind {
        case .cadence: settingsStore.settings.pairedCadenceSensor?.peripheralUUID
        case .electronicShifting: settingsStore.settings.pairedDi2Device?.peripheralUUID
        }

        return BLEDeviceScannerSheet(
            kind: kind,
            title: isReplacing ? kind.replaceActionTitle : kind.addActionTitle,
            boundPeripheralUUID: boundUUID,
            isDisabled: isRidingSessionActive,
            startScanning: {
                switch kind {
                case .cadence:
                    let stream = await cadenceSvc.startScanning()
                    return Self.mapScanStream(stream) {
                        ScannedBLEDeviceItem(
                            peripheralUUID: $0.peripheralUUID,
                            name: $0.name,
                            normalizedRSSI: BLEDeviceConnectionGuard.normalizedRSSI($0.rssi)
                        )
                    }
                case .electronicShifting:
                    let stream = await di2Svc.startScanning()
                    return Self.mapScanStream(stream) {
                        ScannedBLEDeviceItem(
                            peripheralUUID: $0.peripheralUUID,
                            name: $0.name,
                            normalizedRSSI: BLEDeviceConnectionGuard.normalizedRSSI($0.rssi)
                        )
                    }
                }
            },
            stopScanning: {
                switch kind {
                case .cadence: await cadenceSvc.stopScanning()
                case .electronicShifting: await di2Svc.stopScanning()
                }
            },
            isBluetoothUnavailable: {
                switch kind {
                case .cadence: return await cadenceSvc.currentConnectionState() == .bluetoothUnavailable
                case .electronicShifting: return await di2Svc.currentConnectionState() == .bluetoothUnavailable
                }
            },
            verifyCandidate: { item in
                switch kind {
                case .cadence:
                    return await ExternalSensorPairingVerifier.verifyCadence(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        service: cadenceSvc
                    )
                case .electronicShifting:
                    return await ExternalSensorPairingVerifier.verifyDi2(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        service: di2Svc
                    )
                }
            },
            onVerifiedSelect: { item, verifiedBattery in
                guard !isRidingSessionActive else { return }
                let now = Date()
                switch kind {
                case .cadence:
                    let existing = settingsStore.settings.pairedCadenceSensor
                    let isSame = existing?.peripheralUUID == item.peripheralUUID
                    settingsStore.settings.pairedCadenceSensor = CadenceSensorBinding(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        alias: isSame ? existing?.alias : nil,
                        isEnabled: true,
                        lastBatteryLevel: verifiedBattery ?? (isSame ? existing?.lastBatteryLevel : nil),
                        lastBatteryUpdatedAt: verifiedBattery != nil ? now : (isSame ? existing?.lastBatteryUpdatedAt : nil)
                    )
                case .electronicShifting:
                    let existing = settingsStore.settings.pairedDi2Device
                    let isSame = existing?.peripheralUUID == item.peripheralUUID
                    settingsStore.settings.pairedDi2Device = Di2DeviceBinding(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        alias: isSame ? existing?.alias : nil,
                        isEnabled: true,
                        lastBatteryLevel: verifiedBattery ?? (isSame ? existing?.lastBatteryLevel : nil),
                        lastBatteryUpdatedAt: verifiedBattery != nil ? now : (isSame ? existing?.lastBatteryUpdatedAt : nil)
                    )
                }
                activeScanner = nil
                detailNavigationKindAfterPairing = kind
            }
        )
    }

    fileprivate static func mapScanStream<Element: Sendable>(
        _ stream: AsyncStream<[Element]>,
        transform: @escaping @Sendable (Element) -> ScannedBLEDeviceItem
    ) -> AsyncStream<[ScannedBLEDeviceItem]> {
        AsyncStream { continuation in
            let task = Task {
                for await list in stream {
                    continuation.yield(list.map(transform))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - 统一传感器详情页（消除踏频/电变双份详情页与冗余第 4 级按键子页）

private struct ExternalSensorDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    let kind: ExternalSensorKind
    private let cadenceService: any CadenceSensorServiceProtocol
    private let di2Service: any Di2ControllerServiceProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol

    @State private var controller: ExternalSensorDetailSessionController
    @State private var selectedDi2Channel: Di2Channel = .ch1
    @State private var isScannerPresented = false
    @State private var isAliasAlertPresented = false
    @State private var aliasDraft = ""
    @State private var isRemoveAlertPresented = false

    init(
        kind: ExternalSensorKind,
        cadenceService: any CadenceSensorServiceProtocol,
        di2Service: any Di2ControllerServiceProtocol,
        voiceService: any VoiceAnnouncementServiceProtocol
    ) {
        self.kind = kind
        self.cadenceService = cadenceService
        self.di2Service = di2Service
        self.voiceService = voiceService
        self._controller = State(
            initialValue: ExternalSensorDetailSessionController(
                cadenceService: cadenceService,
                di2Service: di2Service,
                voiceService: voiceService
            )
        )
    }

    private var isRidingSessionActive: Bool {
        sessionManager.liveState.state.isActiveSession
    }

    private var currentSensorInfo: (
        peripheralUUID: String,
        hardwareName: String,
        alias: String?,
        displayName: String,
        shortID: String,
        isEnabled: Bool,
        lastBatteryLevel: Int?,
        lastBatteryUpdatedAt: Date?
    )? {
        switch kind {
        case .cadence:
            guard let s = settingsStore.settings.pairedCadenceSensor else { return nil }
            return (s.peripheralUUID, s.name, s.alias, s.displayName, s.shortIdentifier, s.isEnabled, s.lastBatteryLevel, s.lastBatteryUpdatedAt)
        case .electronicShifting:
            guard let d = settingsStore.settings.pairedDi2Device else { return nil }
            return (d.peripheralUUID, d.name, d.alias, d.displayName, d.shortIdentifier, d.isEnabled, d.lastBatteryLevel, d.lastBatteryUpdatedAt)
        }
    }

    private var activeConnectionState: ExternalSensorConnectionState {
        if isRidingSessionActive {
            switch kind {
            case .cadence: return sessionManager.liveState.cadenceConnectionState.unifiedState
            case .electronicShifting: return sessionManager.liveState.di2ConnectionState.unifiedState
            }
        }
        return controller.verificationConnectionState
    }

    private var badgeState: ExternalSensorBadgeState {
        ExternalSensorBadgeState.resolve(
            isEnabled: currentSensorInfo?.isEnabled ?? false,
            connectionState: activeConnectionState,
            isAwaitingWakeup: controller.isAwaitingWakeup,
            isRidingSessionActive: isRidingSessionActive
        )
    }

    private var displayedCadence: Int? {
        isRidingSessionActive ? sessionManager.liveState.currentCadence : controller.verificationCadence
    }

    private var displayedBatteryLevel: Int? {
        guard let info = currentSensorInfo else { return nil }
        if isRidingSessionActive {
            switch kind {
            case .cadence: return sessionManager.liveState.cadenceBatteryLevel ?? info.lastBatteryLevel
            case .electronicShifting: return sessionManager.liveState.di2BatteryLevel ?? info.lastBatteryLevel
            }
        }
        return controller.verificationBatteryLevel ?? info.lastBatteryLevel
    }

    private var displayedSecondaryBatteryLevels: [Int] {
        guard kind == .electronicShifting else { return [] }
        return isRidingSessionActive
            ? sessionManager.liveState.di2SecondaryBatteryLevels
            : controller.verificationSecondaryBatteryLevels
    }

    private var displayedGearState: Di2GearState? {
        guard kind == .electronicShifting, activeConnectionState == .connected else { return nil }
        return isRidingSessionActive ? sessionManager.liveState.currentDi2Gear : controller.verificationGearState
    }

    private var displayedResolvedGear: Di2ResolvedGear? {
        guard let gear = displayedGearState else { return nil }
        return settingsStore.settings.di2DrivetrainConfig.resolveGear(
            frontIndex: gear.frontGearIndex,
            rearIndex: gear.rearGearIndex
        )
    }

    var body: some View {
        ScrollView {
            if let info = currentSensorInfo {
                VStack(alignment: .leading, spacing: 22) {
                    telemetryCard(info: info)

                    if !isRidingSessionActive && info.isEnabled {
                        connectionControlCard
                    }

                    if kind == .electronicShifting {
                        di2HoodButtonsEmbeddedSection
                    }

                    managementSection(info: info)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 36)
            }
        }
        .scrollIndicators(.hidden)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .navigationTitle(kind.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
        .onAppear {
            guard currentSensorInfo != nil else { dismiss(); return }
            if scenePhase == .active {
                controller.startVerificationIfEligible(
                    for: kind,
                    settingsStore: settingsStore,
                    isRidingSessionActive: isRidingSessionActive
                )
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            controller.handleScenePhaseChange(
                to: newPhase,
                kind: kind,
                settingsStore: settingsStore,
                isRidingSessionActive: isRidingSessionActive,
                dismissScanner: { isScannerPresented = false }
            )
        }
        .onChange(of: controller.highlightedButtonEvent?.id) { _, _ in
            if let event = controller.highlightedButtonEvent {
                withAnimation(.easeOut(duration: 0.18)) {
                    selectedDi2Channel = event.channel
                }
            }
        }
        .onDisappear {
            controller.teardown(
                for: kind,
                awaitingWakeup: false,
                stopScan: true,
                respectRideSession: true,
                isRidingSessionActive: isRidingSessionActive
            )
        }
        .sheet(isPresented: $isScannerPresented, onDismiss: {
            if !isRidingSessionActive, scenePhase == .active, !controller.hasActiveVerification,
               !controller.userDidDisconnectManually, !controller.isAwaitingWakeup {
                controller.startVerificationIfEligible(
                    for: kind,
                    settingsStore: settingsStore,
                    isRidingSessionActive: false
                )
            }
        }) {
            replaceScannerSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .presentationBackground(VeloPalette.canvas)
        }
        .alert("设备别名", isPresented: $isAliasAlertPresented) {
            TextField(currentSensorInfo?.hardwareName ?? "输入别名", text: $aliasDraft)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("保存") {
                commitAliasUpdate()
            }
        } message: {
            Text("留空将恢复为硬件默认名称。")
        }
        .alert("移除\(kind.displayName)", isPresented: $isRemoveAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                removeCurrentSensor()
            }
        } message: {
            Text("移除后需重新扫描配对。")
        }
    }

    // MARK: - 1. 顶部遥测卡（主读数 + 主电池 + 全部次级电池 + 唤醒指引）

    private func telemetryCard(
        info: (
            peripheralUUID: String,
            hardwareName: String,
            alias: String?,
            displayName: String,
            shortID: String,
            isEnabled: Bool,
            lastBatteryLevel: Int?,
            lastBatteryUpdatedAt: Date?
        )
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(info.displayName)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(
                        info.alias != nil
                            ? "\(info.hardwareName) · ID \(info.shortID)"
                            : "ID \(info.shortID)"
                    )
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                DeviceStatusBadgeView(style: DeviceBadgeStyle.unified(badgeState))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 15)

            if badgeState == .wrongModeSpeedOnly {
                DeviceInlineWarningRow(
                    icon: "exclamationmark.triangle",
                    message: "当前为速度模式，请切换为踏频模式",
                    tint: VeloPalette.statusAmber
                )
            } else if badgeState == .bluetoothUnavailable {
                DeviceInlineWarningRow(
                    icon: "exclamationmark.circle",
                    message: "请在系统设置中开启蓝牙",
                    tint: VeloPalette.secondaryText
                )
            } else if badgeState == .disabled {
                DeviceInlineWarningRow(
                    icon: "pause.circle",
                    message: "已停用，骑行与待机态均不会发起蓝牙连接",
                    tint: VeloPalette.secondaryText
                )
            } else if badgeState == .awaitingWakeup {
                DeviceInlineWarningRow(
                    icon: "hand.tap",
                    message: "设备可能处于休眠状态，请\(kind.wakeupGuidanceText)后点击「连接」",
                    tint: VeloPalette.secondaryText
                )
            }

            HairlineDivider(axis: .horizontal)

            HStack(alignment: .top, spacing: 0) {
                primaryTelemetryColumn
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)

                HairlineDivider(axis: .vertical).padding(.vertical, 14)

                DeviceBatteryMetricColumn(
                    title: kind.primaryBatteryTitle,
                    level: displayedBatteryLevel,
                    updatedAt: info.lastBatteryUpdatedAt,
                    lowThreshold: kind.lowBatteryWarningThreshold
                )
            }

            // 全部已发现次级电池（如 Di2 无线手变电池）清晰展示
            if !displayedSecondaryBatteryLevels.isEmpty {
                HairlineDivider(axis: .horizontal).padding(.leading, 16)

                HStack(spacing: 16) {
                    ForEach(Array(displayedSecondaryBatteryLevels.enumerated()), id: \.offset) { index, level in
                        HStack(spacing: 6) {
                            Text(displayedSecondaryBatteryLevels.count == 1 ? "手柄电池" : "手柄电池 \(index + 1)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(VeloPalette.secondaryText)
                            Text("\(level)%")
                                .font(.system(size: 14, weight: .bold))
                                .fontWidth(.condensed)
                                .monospacedDigit()
                                .foregroundStyle(batteryTint(for: level, threshold: kind.lowBatteryWarningThreshold))
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .veloCardChrome(cornerRadius: 20)
    }

    @ViewBuilder
    private var primaryTelemetryColumn: some View {
        switch kind {
        case .cadence:
            VStack(alignment: .leading, spacing: 6) {
                Text("踏频")
                    .font(.system(size: 12, weight: .medium))
                    .tracking(0.6)
                    .foregroundStyle(VeloPalette.secondaryText)
                VeloMetricValueText(
                    value: RideMetricsFormatter.cadence(displayedCadence),
                    unit: "RPM",
                    valueFontSize: 30,
                    valueWeight: .bold,
                    unitFontSize: 13,
                    unitWeight: .medium,
                    valueColor: displayedCadence == nil ? VeloPalette.secondaryText.opacity(0.6) : VeloPalette.primaryText,
                    unitSpacing: 3
                )
            }
        case .electronicShifting:
            VStack(alignment: .leading, spacing: 6) {
                Text("档位")
                    .font(.system(size: 12, weight: .medium))
                    .tracking(0.6)
                    .foregroundStyle(VeloPalette.secondaryText)

                if let gear = displayedGearState, let resolved = displayedResolvedGear {
                    VeloMetricValueText(
                        value: "\(resolved.frontTeeth)×\(resolved.rearTeeth)",
                        unit: "T",
                        valueFontSize: 30,
                        valueWeight: .bold,
                        unitFontSize: 14,
                        unitWeight: .medium,
                        valueColor: VeloPalette.cyclingOrange,
                        unitColor: VeloPalette.cyclingOrange.opacity(0.85),
                        unitSpacing: 2
                    )
                    Text(liveGearSubtitleText(gear: gear, resolved: resolved))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)
                } else if let gear = displayedGearState {
                    VeloMetricValueText(
                        value: "\(gear.rearGearIndex)",
                        unit: "档",
                        valueFontSize: 30,
                        valueWeight: .bold,
                        unitFontSize: 14,
                        unitWeight: .medium,
                        valueColor: VeloPalette.cyclingOrange,
                        unitColor: VeloPalette.cyclingOrange.opacity(0.85),
                        unitSpacing: 2
                    )
                } else {
                    VeloMetricValueText(
                        value: "--",
                        valueFontSize: 30,
                        valueWeight: .bold,
                        valueColor: VeloPalette.secondaryText.opacity(0.6)
                    )
                }
            }
        }
    }

    // MARK: - 2. 语义准确的连接控制区（连接 / 取消连接 / 刷新读数 + 断开连接）

    private var connectionControlCard: some View {
        VStack(spacing: 0) {
            switch badgeState {
            case .connecting, .scanning:
                actionButtonRow(
                    title: "取消连接",
                    color: VeloPalette.secondaryText
                ) {
                    HapticFeedback.light()
                    controller.disconnectManually(for: kind, isRidingSessionActive: isRidingSessionActive)
                }

            case .connected:
                Button {
                    HapticFeedback.light()
                    controller.refreshLiveReadings(
                        for: kind,
                        settingsStore: settingsStore,
                        isRidingSessionActive: isRidingSessionActive
                    )
                } label: {
                    HStack {
                        Text("刷新读数")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(VeloPalette.cyclingOrange)
                        Spacer()
                        if controller.isRefreshingTelemetry {
                            ProgressView().scaleEffect(0.8).tint(VeloPalette.cyclingOrange)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                .disabled(controller.isRefreshingTelemetry)

                HairlineDivider(axis: .horizontal).padding(.leading, 16)

                actionButtonRow(
                    title: "断开连接",
                    color: VeloPalette.primaryText
                ) {
                    HapticFeedback.light()
                    controller.disconnectManually(for: kind, isRidingSessionActive: isRidingSessionActive)
                }

            case .disconnected, .awaitingWakeup, .wrongModeSpeedOnly, .bluetoothUnavailable, .disabled:
                actionButtonRow(
                    title: "连接",
                    color: VeloPalette.cyclingOrange
                ) {
                    HapticFeedback.light()
                    controller.startVerificationIfEligible(
                        for: kind,
                        settingsStore: settingsStore,
                        isRidingSessionActive: isRidingSessionActive,
                        forceManualConnect: true
                    )
                }
            }
        }
        .veloCardChrome(cornerRadius: 20)
    }

    // MARK: - 3. 同页内嵌「握把按键」模块（全通道 ch1...ch4，实时连接不断连，按下即高亮与轻音确认）

    private var di2HoodButtonsEmbeddedSection: some View {
        let actionMap = settingsStore.settings.di2ActionMap
        let activeSlots = actionMap.activeSlots
        let pressOrder: [Di2PressType] = [.single, .double, .long]

        return VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: "握把按键")

            VStack(spacing: 0) {
                // 实时通道检测状态条
                HStack(spacing: 8) {
                    Circle()
                        .fill(
                            controller.highlightedButtonEvent != nil
                                ? VeloPalette.cyclingOrange
                                : (badgeState == .connected ? VeloPalette.statusGreen : VeloPalette.secondaryText.opacity(0.4))
                        )
                        .frame(width: 7, height: 7)

                    if let triggered = controller.highlightedButtonEvent {
                        Text("已检测：\(triggered.channel.displayName) · \(triggered.pressType.displayName)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeloPalette.cyclingOrange)
                    } else if badgeState == .connected {
                        Text("按下任意握把按键可实时检测对应通道")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(VeloPalette.secondaryText)
                    } else {
                        Text("连接电变后可现场按键检测通道")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(VeloPalette.secondaryText)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)

                HairlineDivider(axis: .horizontal).padding(.leading, 16)

                // 全通道选择器（ch1...ch4，无“左握把”硬锁）
                Picker("按键通道", selection: $selectedDi2Channel) {
                    ForEach(Di2Channel.allCases) { channel in
                        let hasBinding = actionMap.hasActiveAction(on: channel)
                        Text(hasBinding ? "\(channel.displayName)·" : channel.displayName)
                            .tag(channel)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .onChange(of: selectedDi2Channel) { _, _ in
                    HapticFeedback.selection()
                }

                // 当前通道 3 手势直观开关（消除 6 个 2 选 1 假下拉菜单）
                ForEach(pressOrder) { pressType in
                    HairlineDivider(axis: .horizontal).padding(.leading, 16)

                    let isHighlighted = controller.highlightedButtonEvent?.channel == selectedDi2Channel
                        && controller.highlightedButtonEvent?.pressType == pressType
                    let isAnnounceEnabled = actionMap.action(for: selectedDi2Channel, pressType: pressType) == .announceRideMetrics

                    HStack(spacing: 12) {
                        Text(pressType.displayName)
                            .font(.system(size: 15, weight: isHighlighted ? .semibold : .medium))
                            .foregroundStyle(isHighlighted ? VeloPalette.cyclingOrange : VeloPalette.primaryText)

                        if isHighlighted {
                            Text("已触发")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(VeloPalette.cyclingOrange)
                        }

                        Spacer(minLength: 8)

                        Text("实时播报")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isAnnounceEnabled ? VeloPalette.cyclingOrange : VeloPalette.secondaryText)

                        Toggle(
                            "",
                            isOn: Binding(
                                get: {
                                    settingsStore.settings.di2ActionMap.action(
                                        for: selectedDi2Channel,
                                        pressType: pressType
                                    ) == .announceRideMetrics
                                },
                                set: { enabled in
                                    HapticFeedback.selection()
                                    settingsStore.settings.di2ActionMap.setAction(
                                        enabled ? .announceRideMetrics : .none,
                                        for: selectedDi2Channel,
                                        pressType: pressType
                                    )
                                    sessionManager.syncPreferences(settingsStore.settings)
                                }
                            )
                        )
                        .labelsHidden()
                        .tint(VeloPalette.cyclingOrange)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .background(isHighlighted ? VeloPalette.cyclingOrange.opacity(0.08) : Color.clear)
                    .animation(.easeOut(duration: 0.2), value: isHighlighted)
                }
            }
            .veloCardChrome(cornerRadius: 20)

            Text(
                activeSlots.isEmpty
                    ? "当前未绑定按键动作"
                    : "已绑定实时播报：" + activeSlots.map(\.displayLabel).joined(separator: " · ")
            )
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(VeloPalette.secondaryText)
            .padding(.horizontal, 4)
        }
    }

    // MARK: - 4. 设备管理区（别名 / 启用开关 / 更换设备 / 移除设备）

    private func managementSection(
        info: (
            peripheralUUID: String,
            hardwareName: String,
            alias: String?,
            displayName: String,
            shortID: String,
            isEnabled: Bool,
            lastBatteryLevel: Int?,
            lastBatteryUpdatedAt: Date?
        )
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: "设备管理")

            VStack(spacing: 0) {
                Button {
                    HapticFeedback.light()
                    aliasDraft = info.alias ?? ""
                    isAliasAlertPresented = true
                } label: {
                    HStack(spacing: 12) {
                        Text("设备别名")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(VeloPalette.primaryText)
                        Spacer(minLength: 8)
                        Text(info.alias ?? "未设置")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))

                HairlineDivider(axis: .horizontal).padding(.leading, 16)

                HStack(spacing: 12) {
                    Text("启用传感器")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                    Spacer(minLength: 8)
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { info.isEnabled },
                            set: { newValue in
                                HapticFeedback.selection()
                                setSensorEnabled(newValue)
                            }
                        )
                    )
                    .labelsHidden()
                    .tint(VeloPalette.cyclingOrange)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)

                if !isRidingSessionActive {
                    HairlineDivider(axis: .horizontal).padding(.leading, 16)
                    actionButtonRow(
                        title: "更换设备",
                        color: VeloPalette.primaryText
                    ) {
                        HapticFeedback.light()
                        controller.teardown(
                            for: kind,
                            awaitingWakeup: false,
                            stopScan: false,
                            respectRideSession: false,
                            isRidingSessionActive: false
                        )
                        isScannerPresented = true
                    }
                }

                HairlineDivider(axis: .horizontal).padding(.leading, 16)
                actionButtonRow(
                    title: "移除设备",
                    color: isRidingSessionActive ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.destructiveRed,
                    disabled: isRidingSessionActive
                ) {
                    HapticFeedback.light()
                    isRemoveAlertPresented = true
                }
            }
            .veloCardChrome(cornerRadius: 20)
        }
    }

    // MARK: - 更换设备扫描弹窗

    private var replaceScannerSheet: some View {
        let cadenceSvc = cadenceService
        let di2Svc = di2Service
        return BLEDeviceScannerSheet(
            kind: kind,
            title: kind.replaceActionTitle,
            boundPeripheralUUID: currentSensorInfo?.peripheralUUID,
            isDisabled: isRidingSessionActive,
            startScanning: {
                switch kind {
                case .cadence:
                    let stream = await cadenceSvc.startScanning()
                    return ExternalDevicesSettingsView.mapScanStream(stream) {
                        ScannedBLEDeviceItem(
                            peripheralUUID: $0.peripheralUUID,
                            name: $0.name,
                            normalizedRSSI: BLEDeviceConnectionGuard.normalizedRSSI($0.rssi)
                        )
                    }
                case .electronicShifting:
                    let stream = await di2Svc.startScanning()
                    return ExternalDevicesSettingsView.mapScanStream(stream) {
                        ScannedBLEDeviceItem(
                            peripheralUUID: $0.peripheralUUID,
                            name: $0.name,
                            normalizedRSSI: BLEDeviceConnectionGuard.normalizedRSSI($0.rssi)
                        )
                    }
                }
            },
            stopScanning: {
                switch kind {
                case .cadence: await cadenceSvc.stopScanning()
                case .electronicShifting: await di2Svc.stopScanning()
                }
            },
            isBluetoothUnavailable: {
                switch kind {
                case .cadence: return await cadenceSvc.currentConnectionState() == .bluetoothUnavailable
                case .electronicShifting: return await di2Svc.currentConnectionState() == .bluetoothUnavailable
                }
            },
            verifyCandidate: { item in
                switch kind {
                case .cadence:
                    return await ExternalSensorPairingVerifier.verifyCadence(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        service: cadenceSvc
                    )
                case .electronicShifting:
                    return await ExternalSensorPairingVerifier.verifyDi2(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        service: di2Svc
                    )
                }
            },
            onVerifiedSelect: { item, verifiedBattery in
                guard !isRidingSessionActive else { return }
                let now = Date()
                switch kind {
                case .cadence:
                    let existing = settingsStore.settings.pairedCadenceSensor
                    let isSame = existing?.peripheralUUID == item.peripheralUUID
                    settingsStore.settings.pairedCadenceSensor = CadenceSensorBinding(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        alias: isSame ? existing?.alias : nil,
                        isEnabled: true,
                        lastBatteryLevel: verifiedBattery ?? (isSame ? existing?.lastBatteryLevel : nil),
                        lastBatteryUpdatedAt: verifiedBattery != nil ? now : (isSame ? existing?.lastBatteryUpdatedAt : nil)
                    )
                case .electronicShifting:
                    let existing = settingsStore.settings.pairedDi2Device
                    let isSame = existing?.peripheralUUID == item.peripheralUUID
                    settingsStore.settings.pairedDi2Device = Di2DeviceBinding(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        alias: isSame ? existing?.alias : nil,
                        isEnabled: true,
                        lastBatteryLevel: verifiedBattery ?? (isSame ? existing?.lastBatteryLevel : nil),
                        lastBatteryUpdatedAt: verifiedBattery != nil ? now : (isSame ? existing?.lastBatteryUpdatedAt : nil)
                    )
                }
                isScannerPresented = false
                controller.startVerificationIfEligible(
                    for: kind,
                    settingsStore: settingsStore,
                    isRidingSessionActive: false,
                    forceManualConnect: true
                )
            }
        )
    }

    // MARK: - 业务操作

    private func setSensorEnabled(_ enabled: Bool) {
        switch kind {
        case .cadence:
            settingsStore.settings.pairedCadenceSensor?.isEnabled = enabled
        case .electronicShifting:
            settingsStore.settings.pairedDi2Device?.isEnabled = enabled
        }
        sessionManager.syncPreferences(settingsStore.settings)
        if !enabled {
            controller.disconnectManually(for: kind, isRidingSessionActive: isRidingSessionActive)
        } else if !isRidingSessionActive {
            controller.startVerificationIfEligible(
                for: kind,
                settingsStore: settingsStore,
                isRidingSessionActive: false,
                forceManualConnect: true
            )
        }
    }

    private func commitAliasUpdate() {
        switch kind {
        case .cadence:
            guard var sensor = settingsStore.settings.pairedCadenceSensor else { return }
            sensor.alias = CadenceSensorBinding.normalizedAlias(aliasDraft, hardwareName: sensor.name)
            settingsStore.settings.pairedCadenceSensor = sensor
        case .electronicShifting:
            guard var device = settingsStore.settings.pairedDi2Device else { return }
            device.alias = Di2DeviceBinding.normalizedAlias(aliasDraft, hardwareName: device.name)
            settingsStore.settings.pairedDi2Device = device
        }
    }

    private func removeCurrentSensor() {
        guard !isRidingSessionActive else { return }
        switch kind {
        case .cadence:
            settingsStore.settings.pairedCadenceSensor = nil
        case .electronicShifting:
            settingsStore.settings.pairedDi2Device = nil
        }
        controller.teardown(
            for: kind,
            awaitingWakeup: false,
            stopScan: true,
            respectRideSession: false,
            isRidingSessionActive: false
        )
        dismiss()
    }

    private func actionButtonRow(
        title: String,
        color: Color,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(color)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
        .disabled(disabled)
    }

    private func liveGearSubtitleText(gear: Di2GearState, resolved: Di2ResolvedGear) -> String {
        let ratioText = String(format: "%.2f", resolved.ratio)
        if let frontIndex = gear.frontGearIndex {
            return "前\(frontIndex) · 后\(gear.rearGearIndex)档 · \(ratioText)"
        }
        return "\(gear.rearGearIndex)档 · \(ratioText)"
    }

    private func batteryTint(for level: Int, threshold: Int) -> Color {
        if level <= threshold { return VeloPalette.destructiveRed }
        if level <= threshold + 10 { return VeloPalette.statusAmber }
        return VeloPalette.primaryText
    }
}

// MARK: - 通用 BLE 扫描配对弹窗（短 ID + 信号格 + 15s 自动超时 + 实连握手确认 + 唤醒指引）

struct ScannedBLEDeviceItem: Identifiable, Sendable {
    let peripheralUUID: String
    let name: String
    let normalizedRSSI: Int

    var id: String { peripheralUUID }
    var shortIdentifier: String {
        BLEDeviceConnectionGuard.shortIdentifier(for: peripheralUUID)
    }
}

private struct BLEDeviceScannerSheet: View {
    let kind: ExternalSensorKind
    let title: String
    let boundPeripheralUUID: String?
    let isDisabled: Bool
    let startScanning: () async -> AsyncStream<[ScannedBLEDeviceItem]>
    let stopScanning: () async -> Void
    let isBluetoothUnavailable: () async -> Bool
    let verifyCandidate: (ScannedBLEDeviceItem) async -> ExternalSensorPairingResult
    let onVerifiedSelect: (ScannedBLEDeviceItem, Int?) -> Void

    @State private var isScanning = false
    @State private var bluetoothOff = false
    @State private var items: [ScannedBLEDeviceItem] = []
    @State private var verifyingItemUUID: String?
    @State private var verificationErrorMessage: String?
    @State private var scanTask: Task<Void, Never>?
    @State private var scanTimeoutTask: Task<Void, Never>?
    @State private var verificationTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title)
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(VeloPalette.primaryText)
                Spacer()
                if verifyingItemUUID != nil {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.8).tint(VeloPalette.cyclingOrange)
                        Text("验证中")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeloPalette.cyclingOrange)
                    }
                } else if isScanning {
                    ProgressView().scaleEffect(0.85).tint(VeloPalette.cyclingOrange)
                } else {
                    Button("重新扫描") {
                        HapticFeedback.light()
                        beginScan()
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeloPalette.cyclingOrange)
                    .buttonStyle(.plain)
                    .disabled(isDisabled)
                }
            }
            .padding(.horizontal, 4)

            if let errorMessage = verificationErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VeloPalette.statusAmber)
                    Text(errorMessage)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .veloCardChrome(cornerRadius: 14)
            }

            ScrollView {
                VStack(spacing: 0) {
                    if items.isEmpty {
                        HStack(spacing: 8) {
                            if bluetoothOff {
                                Image(systemName: "exclamationmark.circle")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(VeloPalette.statusAmber)
                                Text("请在系统设置中开启蓝牙")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(VeloPalette.secondaryText)
                            } else {
                                Text(isScanning ? "正在搜索附近设备…" : "未发现附近设备")
                                    .font(.system(size: 14, weight: .regular))
                                    .foregroundStyle(VeloPalette.secondaryText)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 54)
                    } else {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                HairlineDivider(axis: .horizontal).padding(.leading, 16)
                            }
                            let isVerifyingThis = verifyingItemUUID == item.peripheralUUID
                            Button {
                                handleCandidateTap(item)
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(.system(size: 16, weight: .medium))
                                            .foregroundStyle(VeloPalette.primaryText)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Text("ID \(item.shortIdentifier)")
                                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                                            .foregroundStyle(VeloPalette.secondaryText)
                                    }
                                    Spacer(minLength: 8)
                                    if isVerifyingThis {
                                        ProgressView().scaleEffect(0.8).tint(VeloPalette.cyclingOrange)
                                    } else if boundPeripheralUUID == item.peripheralUUID {
                                        Text("已绑定")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(VeloPalette.cyclingOrange)
                                    } else {
                                        DeviceSignalBarsIndicator(normalizedRSSI: item.normalizedRSSI)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .frame(minHeight: 54)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                            .disabled(isDisabled || verifyingItemUUID != nil)
                        }
                    }
                }
                .veloCardChrome(cornerRadius: 20)
            }
            .scrollIndicators(.hidden)

            Text("若未发现设备，请\(kind.wakeupGuidanceText)。")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(VeloPalette.secondaryText)
                .padding(.horizontal, 4)
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 16)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .task { beginScan() }
        .onDisappear { cleanupAllTasks() }
    }

    private func beginScan() {
        guard !isDisabled, verifyingItemUUID == nil else { return }
        bluetoothOff = false
        verificationErrorMessage = nil
        isScanning = true
        items = []
        scanTask?.cancel()
        scanTimeoutTask?.cancel()

        // 15 秒兜底自动停扫，与底层协调器对称收敛并恢复「重新扫描」可点击态
        scanTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(BLEDeviceConnectionGuard.userScanTimeoutSeconds))
            guard !Task.isCancelled, isScanning else { return }
            endScan()
        }

        scanTask = Task { @MainActor in
            let stream = await startScanning()
            for await list in stream {
                guard !Task.isCancelled else { break }
                items = list
                if !list.isEmpty { bluetoothOff = false }
            }
            if !Task.isCancelled {
                scanTimeoutTask?.cancel()
                scanTimeoutTask = nil
                isScanning = false
                if await isBluetoothUnavailable() { bluetoothOff = true }
            }
        }
    }

    private func handleCandidateTap(_ item: ScannedBLEDeviceItem) {
        guard !isDisabled, verifyingItemUUID == nil else { return }
        HapticFeedback.medium()
        endScan()
        verificationErrorMessage = nil
        verifyingItemUUID = item.peripheralUUID

        verificationTask?.cancel()
        verificationTask = Task { @MainActor in
            let result = await verifyCandidate(item)
            guard !Task.isCancelled else { return }
            verifyingItemUUID = nil
            switch result {
            case .verified(let batteryLevel):
                HapticFeedback.light()
                onVerifiedSelect(item, batteryLevel)
            default:
                verificationErrorMessage = result.errorMessage ?? "验证失败，请重试"
            }
        }
    }

    private func endScan() {
        isScanning = false
        scanTask?.cancel(); scanTask = nil
        scanTimeoutTask?.cancel(); scanTimeoutTask = nil
        Task { await stopScanning() }
    }

    private func cleanupAllTasks() {
        verificationTask?.cancel(); verificationTask = nil
        verifyingItemUUID = nil
        endScan()
    }
}

// MARK: - 共享极简视觉组件

private struct DeviceBadgeStyle {
    let label: String
    let showsSpinner: Bool
    let dotColor: Color
    let textColor: Color

    static func unified(_ badge: ExternalSensorBadgeState) -> DeviceBadgeStyle {
        switch badge {
        case .connected:
            .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.statusGreen, textColor: VeloPalette.statusGreen)
        case .connecting, .scanning:
            .init(label: badge.label, showsSpinner: true, dotColor: VeloPalette.cyclingOrange, textColor: VeloPalette.cyclingOrange)
        case .wrongModeSpeedOnly, .bluetoothUnavailable:
            .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.statusAmber, textColor: VeloPalette.statusAmber)
        case .awaitingWakeup:
            .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.statusAmber, textColor: VeloPalette.secondaryText)
        case .disabled, .disconnected:
            .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.secondaryText.opacity(0.45), textColor: VeloPalette.secondaryText)
        }
    }
}

private struct DeviceSectionEyebrow: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(VeloPalette.secondaryText)
            .padding(.horizontal, 4)
    }
}

private struct DeviceStatusBadgeView: View {
    let style: DeviceBadgeStyle
    var body: some View {
        HStack(spacing: 6) {
            if style.showsSpinner {
                ProgressView().scaleEffect(0.76).tint(VeloPalette.cyclingOrange)
            } else {
                Circle().fill(style.dotColor).frame(width: 7, height: 7)
            }
            Text(style.label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(style.textColor)
                .lineLimit(1)
        }
    }
}

private struct DeviceInlineWarningRow: View {
    let icon: String
    let message: String
    let tint: Color

    var body: some View {
        VStack(spacing: 0) {
            HairlineDivider(axis: .horizontal).padding(.leading, 16)
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint == VeloPalette.statusAmber ? VeloPalette.statusAmber : VeloPalette.secondaryText)
                Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(tint)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }
}

private struct DeviceBatteryMetricColumn: View {
    let title: String
    let level: Int?
    let updatedAt: Date?
    let lowThreshold: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .tracking(0.6)
                .foregroundStyle(VeloPalette.secondaryText)

            VeloMetricValueText(
                value: level.map(String.init) ?? "--",
                unit: level != nil ? "%" : nil,
                valueFontSize: 30,
                valueWeight: .bold,
                unitFontSize: 14,
                unitWeight: .medium,
                valueColor: valueColor,
                unitSpacing: 2
            )

            if let syncLabel = Self.syncSubtitle(for: updatedAt) {
                Text(syncLabel)
                    .font(.system(size: 11, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    private var valueColor: Color {
        guard let level else { return VeloPalette.secondaryText.opacity(0.6) }
        if level <= lowThreshold { return VeloPalette.destructiveRed }
        if level <= lowThreshold + 10 { return VeloPalette.statusAmber }
        return VeloPalette.primaryText
    }

    private static func syncSubtitle(for updatedAt: Date?) -> String? {
        guard let updatedAt else { return nil }
        let calendar = Calendar.current
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: updatedAt)
        guard let hour = c.hour, let minute = c.minute else { return nil }
        let timeText = String(format: "%02d:%02d", hour, minute)
        if calendar.isDateInToday(updatedAt) {
            return "上次同步 \(timeText)"
        }
        if let month = c.month, let day = c.day {
            return "上次同步 \(month)月\(day)日 \(timeText)"
        }
        return "上次同步 \(timeText)"
    }
}

private struct DeviceSignalBarsIndicator: View {
    let normalizedRSSI: Int

    private var level: Int {
        if normalizedRSSI >= -65 { return 3 }
        if normalizedRSSI >= -82 { return 2 }
        return 1
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2.5) {
            ForEach(1...3, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(index <= level ? VeloPalette.cyclingOrange : VeloPalette.hairline)
                    .frame(width: 3.5, height: CGFloat(5 + index * 4))
            }
        }
        .accessibilityHidden(true)
    }
}

#Preview {
    NavigationStack {
        ExternalDevicesSettingsView()
            .environment(RideSettingsStore())
            .environment(CyclingSessionManager())
    }
}

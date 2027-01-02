//
//  ExternalDevicesSettingsView.swift
//  VeloPro
//
//  外接设备管理中心：
//  - 一级总览页：心率（「Apple 健康」单行状态/授权）+ 统一「传感器」分组（已配对详情入口 + 未配对原生添加操作）；
//  - 统一扫描配对弹窗：广播名 + UUID 末 4 位短 ID + 信号格 + 15s 自动停扫 + 实连协议握手验证防误绑；
//  - 统一传感器详情页：共享 `ExternalSensorDetailSessionController` 消除双份状态机，原生键值行呈现状态/实时遥测/主次电池，
//    并拆分独立 Di2「握把按键」二级配置页（跨页不断连实按检测）。
//

import Foundation
import Observation
import SwiftUI
import UIKit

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
            "请切至踏频模式"
        case .bluetoothUnavailable:
            "请开启蓝牙"
        case .timedOut:
            "连接超时"
        case .failed:
            "连接校验失败"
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
        return await verifyCandidate(
            timeoutSeconds: timeoutSeconds,
            connect: { try await service.connect(to: candidate, sessionToken: token) },
            disconnect: { await service.disconnectSettingsVerification(sessionToken: token) },
            inspect: { sample in
                (
                    connectionState: sample.connectionState.unifiedState,
                    batteryLevel: sample.batteryLevel,
                    isProtocolVerified: sample.isProtocolVerified || sample.crankMeasurement != nil,
                    isWrongModeSpeedOnly: sample.connectionState == .wrongModeSpeedOnly
                )
            }
        )
    }

    static func verifyDi2(
        peripheralUUID: String,
        name: String,
        service: any Di2ControllerServiceProtocol,
        timeoutSeconds: TimeInterval = BLEDeviceConnectionGuard.pairingHandshakeTimeoutSeconds
    ) async -> ExternalSensorPairingResult {
        let token = UUID()
        let candidate = Di2DeviceBinding(peripheralUUID: peripheralUUID, name: name)
        return await verifyCandidate(
            timeoutSeconds: timeoutSeconds,
            connect: { try await service.connect(to: candidate, sessionToken: token) },
            disconnect: { await service.disconnectSettingsVerification(sessionToken: token) },
            inspect: { sample in
                (
                    connectionState: sample.connectionState.unifiedState,
                    batteryLevel: sample.batteryLevel,
                    isProtocolVerified: sample.isProtocolVerified || sample.gearState != nil || !sample.buttonEvents.isEmpty,
                    isWrongModeSpeedOnly: false
                )
            }
        )
    }

    private static func verifyCandidate<Sample: Sendable>(
        timeoutSeconds: TimeInterval,
        connect: () async throws -> AsyncStream<Sample>,
        disconnect: @escaping @Sendable () async -> Void,
        inspect: @escaping @Sendable (Sample) -> (
            connectionState: ExternalSensorConnectionState,
            batteryLevel: Int?,
            isProtocolVerified: Bool,
            isWrongModeSpeedOnly: Bool
        )
    ) async -> ExternalSensorPairingResult {
        guard let stream = try? await connect() else {
            return .failed
        }
        defer {
            Task { await disconnect() }
        }

        let effectiveTimeout = max(0.2, timeoutSeconds)
        return await withTaskGroup(of: ExternalSensorPairingResult?.self) { group in
            group.addTask {
                var latestBattery: Int?
                for await sample in stream {
                    let info = inspect(sample)
                    if let level = info.batteryLevel {
                        latestBattery = level
                    }
                    if info.isWrongModeSpeedOnly {
                        return .wrongModeSpeedOnly
                    }
                    switch info.connectionState {
                    case .wrongModeSpeedOnly:
                        return .wrongModeSpeedOnly
                    case .bluetoothUnavailable:
                        return .bluetoothUnavailable
                    case .connected:
                        if info.isProtocolVerified {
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
    var userDidDisconnectManually = false
    var verificationCadence: Int?
    var verificationBatteryLevel: Int?
    var verificationSecondaryBatteryLevels: [Int] = []
    var verificationGearState: Di2GearState?
    var highlightedButtonEvent: Di2ButtonEvent?

    @ObservationIgnored private var activeVerificationToken: UUID?
    @ObservationIgnored private var activeSubscriberCount = 0
    @ObservationIgnored private var pendingTeardownTask: Task<Void, Never>?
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

    func retainVerificationScope(
        for kind: ExternalSensorKind,
        settingsStore: RideSettingsStore,
        isRidingSessionActive: Bool,
        isSceneActive: Bool
    ) {
        pendingTeardownTask?.cancel()
        pendingTeardownTask = nil
        activeSubscriberCount += 1
        if isSceneActive {
            startVerificationIfEligible(
                for: kind,
                settingsStore: settingsStore,
                isRidingSessionActive: isRidingSessionActive
            )
        }
    }

    func releaseVerificationScope(
        for kind: ExternalSensorKind,
        isRidingSessionActive: Bool
    ) {
        activeSubscriberCount = max(0, activeSubscriberCount - 1)
        guard activeSubscriberCount == 0 else { return }
        pendingTeardownTask?.cancel()
        pendingTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, self.activeSubscriberCount == 0 else { return }
            self.teardown(
                for: kind,
                awaitingWakeup: false,
                stopScan: true,
                respectRideSession: true,
                isRidingSessionActive: isRidingSessionActive
            )
        }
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
        pendingTeardownTask?.cancel()
        pendingTeardownTask = nil
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        stopTasks()
        verificationConnectionState = .disconnected
        isAwaitingWakeup = awaitingWakeup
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
                    await cadenceSvc.setBatteryLevelHandler(nil)
                    await cadenceSvc.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
                }
            case .electronicShifting:
                if stopScan { await di2Svc.stopScanning() }
                if !keepSessionAlive {
                    await di2Svc.setBatteryLevelHandler(nil)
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
               current.peripheralUUID == expectedUUID,
               current.lastBatteryLevel != battery {
                current.lastBatteryLevel = battery
                current.lastBatteryUpdatedAt = sample.timestamp
                settingsStore.settings.pairedCadenceSensor = current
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
               current.peripheralUUID == expectedUUID,
               current.lastBatteryLevel != battery {
                current.lastBatteryLevel = battery
                current.lastBatteryUpdatedAt = sample.timestamp
                settingsStore.settings.pairedDi2Device = current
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
    @Environment(\.openURL) private var openURL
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
    @State private var healthAuthAlertMessage: String?
    @State private var healthAuthAlertShowsSettingsAction = false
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

    var body: some View {
        List {
            heartRateSection
            sensorsSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(VeloPalette.canvasBackground.ignoresSafeArea())
        .navigationTitle("外接设备")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isHeartRateAuthorized = await healthKitService.isWorkoutAuthorized()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background, !isRidingSessionActive {
                activeScanner = nil
            } else if newPhase == .active {
                Task { @MainActor in
                    isHeartRateAuthorized = await healthKitService.isWorkoutAuthorized()
                }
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
                .presentationBackground(VeloPalette.canvasBackground)
        }
        .alert(
            "Apple 健康",
            isPresented: Binding(
                get: { healthAuthAlertMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        healthAuthAlertMessage = nil
                        healthAuthAlertShowsSettingsAction = false
                    }
                }
            )
        ) {
            if healthAuthAlertShowsSettingsAction {
                Button("前往设置") {
                    healthAuthAlertMessage = nil
                    healthAuthAlertShowsSettingsAction = false
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
            }
            Button("好", role: .cancel) {
                healthAuthAlertMessage = nil
                healthAuthAlertShowsSettingsAction = false
            }
        } message: {
            Text(healthAuthAlertMessage ?? "")
        }
    }

    // MARK: - 1. 心率

    private var heartRateSection: some View {
        let isActive = sessionManager.liveState.heartRateSignalStatus == .active
        let liveBpm = isActive ? sessionManager.liveState.currentHeartRate : nil
        let statusText: String = {
            if isHeartRateAuthorized {
                if let liveBpm {
                    return "\(liveBpm) bpm"
                }
                return "已开启"
            }
            return "未开启"
        }()

        return Section("心率") {
            if isHeartRateAuthorized {
                HStack(spacing: 8) {
                    Text("Apple 健康")
                        .font(.body)
                        .foregroundStyle(VeloPalette.primaryText)
                    Spacer(minLength: 8)
                    Text(statusText)
                        .font(.body)
                        .foregroundStyle(VeloPalette.secondaryText)
                }
                .listRowBackground(VeloPalette.cardSurface)
            } else {
                Button(action: requestHealthAuthorization) {
                    HStack(spacing: 8) {
                        Text("Apple 健康")
                            .font(.body)
                            .foregroundStyle(VeloPalette.primaryText)
                        Spacer(minLength: 8)
                        if isRequestingHealthAuth {
                            ProgressView()
                        } else {
                            Text(statusText)
                                .font(.body)
                                .foregroundStyle(VeloPalette.secondaryText)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRequestingHealthAuth)
                .listRowBackground(VeloPalette.cardSurface)
            }
        }
    }

    // MARK: - 2. 传感器（已配对 + 添加入口合并为单一分组）

    private var sensorsSection: some View {
        Section {
            ForEach(pairedKinds) { kind in
                let info = sensorOverviewInfo(for: kind)
                NavigationLink {
                    ExternalSensorDetailView(
                        kind: kind,
                        cadenceService: cadenceService,
                        di2Service: di2Service,
                        voiceService: voiceService
                    )
                } label: {
                    HStack(spacing: 8) {
                        Text(info.displayName)
                            .font(.body)
                            .foregroundStyle(info.isEnabled ? VeloPalette.primaryText : VeloPalette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 8)

                        if let trailingText = info.trailingText {
                            Text(trailingText)
                                .font(.body)
                                .foregroundStyle(VeloPalette.secondaryText)
                                .lineLimit(1)
                        }
                    }
                }
                .listRowBackground(VeloPalette.cardSurface)
            }

            ForEach(unconfiguredKinds) { kind in
                Button {
                    HapticFeedback.light()
                    activeScanner = ScannerPresentation(kind: kind, isReplacing: false)
                } label: {
                    HStack {
                        Text(kind.addActionTitle)
                            .font(.body)
                            .foregroundStyle(
                                isRidingSessionActive
                                    ? VeloPalette.secondaryText.opacity(0.45)
                                    : VeloPalette.athleticBlue
                            )
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRidingSessionActive)
                .listRowBackground(VeloPalette.cardSurface)
            }
        } header: {
            Text("传感器")
        } footer: {
            if isRidingSessionActive {
                Text("骑行结束后可添加或移除设备")
                    .font(.footnote)
                    .foregroundStyle(VeloPalette.secondaryText)
            }
        }
    }

    // MARK: - 辅助计算与绑定

    private struct SensorOverviewInfo {
        let displayName: String
        let trailingText: String?
        let isEnabled: Bool
    }

    private func sensorOverviewInfo(for kind: ExternalSensorKind) -> SensorOverviewInfo {
        switch kind {
        case .cadence:
            guard let sensor = settingsStore.settings.pairedCadenceSensor else {
                return SensorOverviewInfo(displayName: kind.displayName, trailingText: nil, isEnabled: false)
            }
            guard sensor.isEnabled else {
                return SensorOverviewInfo(displayName: sensor.displayName, trailingText: "已停用", isEnabled: false)
            }
            let rawState: ExternalSensorConnectionState = isRidingSessionActive
                ? sessionManager.liveState.cadenceConnectionState.unifiedState
                : .disconnected
            let battery = isRidingSessionActive
                ? (sessionManager.liveState.cadenceBatteryLevel ?? sensor.lastBatteryLevel)
                : sensor.lastBatteryLevel
            let trailingText: String? = {
                if isRidingSessionActive, rawState == .connected {
                    if let rpm = sessionManager.liveState.currentCadence {
                        return "\(rpm) RPM"
                    }
                    if let battery {
                        return "电量 \(battery)%"
                    }
                    return "已连接"
                }
                if let battery {
                    return "电量 \(battery)%"
                }
                return nil
            }()
            return SensorOverviewInfo(
                displayName: sensor.displayName,
                trailingText: trailingText,
                isEnabled: true
            )

        case .electronicShifting:
            guard let device = settingsStore.settings.pairedDi2Device else {
                return SensorOverviewInfo(displayName: kind.displayName, trailingText: nil, isEnabled: false)
            }
            guard device.isEnabled else {
                return SensorOverviewInfo(displayName: device.displayName, trailingText: "已停用", isEnabled: false)
            }
            let rawState: ExternalSensorConnectionState = isRidingSessionActive
                ? sessionManager.liveState.di2ConnectionState.unifiedState
                : .disconnected
            let battery = isRidingSessionActive
                ? (sessionManager.liveState.di2BatteryLevel ?? device.lastBatteryLevel)
                : device.lastBatteryLevel
            let trailingText: String? = {
                if isRidingSessionActive, rawState == .connected {
                    if let gear = sessionManager.liveState.currentDi2Gear {
                        if let resolved = settingsStore.settings.di2DrivetrainConfig.resolveGear(
                            frontIndex: gear.frontGearIndex,
                            rearIndex: gear.rearGearIndex
                        ) {
                            return resolved.combinationText
                        }
                        return "\(gear.rearGearIndex)档"
                    }
                    if let battery {
                        return "电量 \(battery)%"
                    }
                    return "已连接"
                }
                if let battery {
                    return "电量 \(battery)%"
                }
                return nil
            }()
            return SensorOverviewInfo(
                displayName: device.displayName,
                trailingText: trailingText,
                isEnabled: true
            )
        }
    }

    private func requestHealthAuthorization() {
        guard !isRequestingHealthAuth else { return }
        HapticFeedback.light()
        isRequestingHealthAuth = true
        let service = healthKitService
        Task { @MainActor in
            defer { isRequestingHealthAuth = false }
            let outcome = await service.requestAuthorizationOutcome()
            switch outcome {
            case .authorized:
                isHeartRateAuthorized = true
                let profile = await service.fetchBodyProfile()
                settingsStore.applyHealthKitBodyProfile(profile)
                await service.prewarmAndCleanupOrphanedSessions()
            case .missingEntitlement:
                isHeartRateAuthorized = false
                healthAuthAlertShowsSettingsAction = false
                healthAuthAlertMessage = "当前版本暂不支持访问 Apple 健康"
            case .deniedOrNeedsSettings:
                isHeartRateAuthorized = false
                healthAuthAlertShowsSettingsAction = true
                healthAuthAlertMessage = "请前往「健康 → 共享 → App → VeloPro」开启权限"
            case .unavailable:
                isHeartRateAuthorized = false
                healthAuthAlertShowsSettingsAction = false
                healthAuthAlertMessage = "当前设备不支持 Apple 健康"
            case .failed:
                isHeartRateAuthorized = false
                healthAuthAlertShowsSettingsAction = false
                healthAuthAlertMessage = "健康授权失败"
            }
        }
    }

    private func scannerSheet(for kind: ExternalSensorKind, isReplacing: Bool) -> some View {
        ExternalSensorScannerAdapterSheet(
            kind: kind,
            isReplacing: isReplacing,
            isDisabled: isRidingSessionActive,
            cadenceService: cadenceService,
            di2Service: di2Service,
            onPaired: { pairedKind in
                activeScanner = nil
                detailNavigationKindAfterPairing = pairedKind
            }
        )
    }
}

// MARK: - 统一传感器详情页（原生分组列表）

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
        isEnabled: Bool,
        lastBatteryLevel: Int?
    )? {
        switch kind {
        case .cadence:
            guard let s = settingsStore.settings.pairedCadenceSensor else { return nil }
            return (s.peripheralUUID, s.name, s.alias, s.displayName, s.isEnabled, s.lastBatteryLevel)
        case .electronicShifting:
            guard let d = settingsStore.settings.pairedDi2Device else { return nil }
            return (d.peripheralUUID, d.name, d.alias, d.displayName, d.isEnabled, d.lastBatteryLevel)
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

    private var statusDisplayText: String {
        switch badgeState {
        case .connected: "已连接"
        case .connecting, .scanning: "连接中…"
        case .disabled: "已停用"
        case .wrongModeSpeedOnly: "模式不符"
        case .disconnected, .awaitingWakeup, .bluetoothUnavailable: "未连接"
        }
    }

    private var statusFooterHint: String? {
        switch badgeState {
        case .wrongModeSpeedOnly:
            return "请将传感器切换至踏频模式"
        case .bluetoothUnavailable:
            return "请开启系统蓝牙"
        case .awaitingWakeup:
            return "\(kind.wakeupGuidanceText)后点击连接"
        case .connected, .connecting, .scanning, .disconnected, .disabled:
            return nil
        }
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

    private var displayedGearText: String {
        guard let gear = displayedGearState else { return "--" }
        if let resolved = settingsStore.settings.di2DrivetrainConfig.resolveGear(
            frontIndex: gear.frontGearIndex,
            rearIndex: gear.rearGearIndex
        ) {
            return resolved.combinationText
        }
        return "\(gear.rearGearIndex)档"
    }

    var body: some View {
        List {
            if let info = currentSensorInfo {
                overviewSection(info: info)

                if kind == .electronicShifting {
                    di2HoodButtonsSection
                }

                controlsSection(info: info)
                removeSection
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(VeloPalette.canvasBackground.ignoresSafeArea())
        .navigationTitle(kind.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard currentSensorInfo != nil else { dismiss(); return }
            controller.retainVerificationScope(
                for: kind,
                settingsStore: settingsStore,
                isRidingSessionActive: isRidingSessionActive,
                isSceneActive: scenePhase == .active
            )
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
        .onDisappear {
            controller.releaseVerificationScope(
                for: kind,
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
                .presentationBackground(VeloPalette.canvasBackground)
        }
        .alert("名称", isPresented: $isAliasAlertPresented) {
            TextField(currentSensorInfo?.hardwareName ?? "默认名称", text: $aliasDraft)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("保存") {
                commitAliasUpdate()
            }
        }
        .alert("移除\(kind.displayName)", isPresented: $isRemoveAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                removeCurrentSensor()
            }
        }
    }

    // MARK: - 1. 状态、遥测、电量与连接操作

    @ViewBuilder
    private func overviewSection(
        info: (
            peripheralUUID: String,
            hardwareName: String,
            alias: String?,
            displayName: String,
            isEnabled: Bool,
            lastBatteryLevel: Int?
        )
    ) -> some View {
        Section {
            Button {
                HapticFeedback.light()
                aliasDraft = info.alias ?? ""
                isAliasAlertPresented = true
            } label: {
                HStack(spacing: 8) {
                    Text("名称")
                        .font(.body)
                        .foregroundStyle(VeloPalette.primaryText)
                    Spacer(minLength: 8)
                    Text(info.displayName)
                        .font(.body)
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(VeloPalette.cardSurface)

            keyValueRow(title: "状态", value: statusDisplayText)
                .listRowBackground(VeloPalette.cardSurface)

            if activeConnectionState == .connected {
                switch kind {
                case .cadence:
                    keyValueRow(
                        title: "实时踏频",
                        value: "\(RideMetricsFormatter.cadence(displayedCadence)) RPM"
                    )
                    .listRowBackground(VeloPalette.cardSurface)
                case .electronicShifting:
                    keyValueRow(title: "当前档位", value: displayedGearText)
                        .listRowBackground(VeloPalette.cardSurface)
                }
            }

            keyValueRow(
                title: kind == .electronicShifting ? "主电池" : "电量",
                value: displayedBatteryLevel.map { "\($0)%" } ?? "--",
                valueColor: batteryValueColor(for: displayedBatteryLevel)
            )
            .listRowBackground(VeloPalette.cardSurface)

            ForEach(Array(displayedSecondaryBatteryLevels.enumerated()), id: \.offset) { index, level in
                keyValueRow(
                    title: displayedSecondaryBatteryLevels.count == 1 ? "手柄电池" : "手柄电池 \(index + 1)",
                    value: "\(level)%",
                    valueColor: batteryValueColor(for: level)
                )
                .listRowBackground(VeloPalette.cardSurface)
            }

            if !isRidingSessionActive && info.isEnabled {
                connectionActionRow
                    .listRowBackground(VeloPalette.cardSurface)
            }
        } footer: {
            if let hint = statusFooterHint {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(VeloPalette.secondaryText)
            }
        }
    }

    @ViewBuilder
    private var connectionActionRow: some View {
        switch badgeState {
        case .connecting, .scanning:
            actionButtonRow(
                title: "取消连接",
                color: VeloPalette.athleticBlue
            ) {
                HapticFeedback.light()
                controller.disconnectManually(for: kind, isRidingSessionActive: isRidingSessionActive)
            }

        case .connected:
            actionButtonRow(
                title: "断开连接",
                color: VeloPalette.athleticBlue
            ) {
                HapticFeedback.light()
                controller.disconnectManually(for: kind, isRidingSessionActive: isRidingSessionActive)
            }

        case .disconnected, .awaitingWakeup, .wrongModeSpeedOnly, .bluetoothUnavailable, .disabled:
            actionButtonRow(
                title: "连接",
                color: VeloPalette.athleticBlue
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

    // MARK: - 2. Di2 握把按键入口

    private var di2HoodButtonsSection: some View {
        Section {
            NavigationLink("握把按键") {
                Di2HoodButtonsSettingsView(controller: controller)
            }
            .font(.body)
            .foregroundStyle(VeloPalette.primaryText)
            .listRowBackground(VeloPalette.cardSurface)
        }
    }

    // MARK: - 3. 启用与更换设备

    private func controlsSection(
        info: (
            peripheralUUID: String,
            hardwareName: String,
            alias: String?,
            displayName: String,
            isEnabled: Bool,
            lastBatteryLevel: Int?
        )
    ) -> some View {
        Section {
            Toggle(
                "启用",
                isOn: Binding(
                    get: { info.isEnabled },
                    set: { newValue in
                        HapticFeedback.selection()
                        setSensorEnabled(newValue)
                    }
                )
            )
            .font(.body)
            .foregroundStyle(VeloPalette.primaryText)
            .listRowBackground(VeloPalette.cardSurface)

            actionButtonRow(
                title: "更换设备",
                color: isRidingSessionActive ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.athleticBlue,
                disabled: isRidingSessionActive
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
            .listRowBackground(VeloPalette.cardSurface)
        }
    }

    // MARK: - 4. 移除设备（独立底部危险区）

    private var removeSection: some View {
        Section {
            Button(role: .destructive) {
                HapticFeedback.light()
                isRemoveAlertPresented = true
            } label: {
                HStack {
                    Text("移除设备")
                        .font(.body)
                        .foregroundStyle(isRidingSessionActive ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.destructiveRed)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isRidingSessionActive)
            .listRowBackground(VeloPalette.cardSurface)
        }
    }

    // MARK: - 更换设备扫描弹窗

    private var replaceScannerSheet: some View {
        ExternalSensorScannerAdapterSheet(
            kind: kind,
            isReplacing: true,
            isDisabled: isRidingSessionActive,
            cadenceService: cadenceService,
            di2Service: di2Service,
            onPaired: { pairedKind in
                isScannerPresented = false
                controller.startVerificationIfEligible(
                    for: pairedKind,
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
        guard !isRidingSessionActive else { return }
        if !enabled {
            controller.disconnectManually(for: kind, isRidingSessionActive: false)
        } else {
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

    private func keyValueRow(
        title: String,
        value: String,
        valueColor: Color = VeloPalette.secondaryText
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.body)
                .foregroundStyle(VeloPalette.primaryText)
            Spacer(minLength: 8)
            Text(value)
                .font(.body)
                .foregroundStyle(valueColor)
                .lineLimit(1)
        }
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
                    .font(.body)
                    .foregroundStyle(color)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func batteryValueColor(for level: Int?) -> Color {
        guard let level else { return VeloPalette.secondaryText }
        if level <= kind.lowBatteryWarningThreshold { return VeloPalette.destructiveRed }
        return VeloPalette.secondaryText
    }
}

// MARK: - 独立二级页：Di2「握把按键」配置页

private struct Di2HoodButtonsSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    let controller: ExternalSensorDetailSessionController

    @State private var selectedChannel: Di2Channel = .ch1

    private var isRidingSessionActive: Bool {
        sessionManager.liveState.state.isActiveSession
    }

    private var isConnected: Bool {
        let state: ExternalSensorConnectionState = isRidingSessionActive
            ? sessionManager.liveState.di2ConnectionState.unifiedState
            : controller.verificationConnectionState
        return state == .connected
    }

    var body: some View {
        let actionMap = settingsStore.settings.di2ActionMap
        let activeSlots = actionMap.activeSlots
        let pressOrder: [Di2PressType] = [.single, .double, .long]

        List {
            Section {
                Picker("通道", selection: $selectedChannel) {
                    ForEach(Di2Channel.allCases) { channel in
                        Text(channel.displayName).tag(channel)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } footer: {
                if let triggered = controller.highlightedButtonEvent {
                    Text("已检测到 \(triggered.channel.displayName) · \(triggered.pressType.displayName)")
                        .font(.footnote)
                        .foregroundStyle(VeloPalette.athleticBlue)
                } else if isConnected {
                    Text("按下手变按键可实时检测对应通道")
                        .font(.footnote)
                        .foregroundStyle(VeloPalette.secondaryText)
                } else {
                    Text("连接电子变速后可实按检测按键通道")
                        .font(.footnote)
                        .foregroundStyle(VeloPalette.secondaryText)
                }
            }

            Section {
                ForEach(pressOrder) { pressType in
                    let isHighlighted = controller.highlightedButtonEvent?.channel == selectedChannel
                        && controller.highlightedButtonEvent?.pressType == pressType

                    Toggle(
                        pressType.displayName,
                        isOn: Binding(
                            get: {
                                settingsStore.settings.di2ActionMap.action(
                                    for: selectedChannel,
                                    pressType: pressType
                                ) == .announceRideMetrics
                            },
                            set: { enabled in
                                HapticFeedback.selection()
                                settingsStore.settings.di2ActionMap.setAction(
                                    enabled ? .announceRideMetrics : .none,
                                    for: selectedChannel,
                                    pressType: pressType
                                )
                                sessionManager.syncPreferences(settingsStore.settings)
                            }
                        )
                    )
                    .font(.body)
                    .foregroundStyle(VeloPalette.primaryText)
                    .accessibilityLabel("\(selectedChannel.displayName) \(pressType.displayName) 实时播报")
                    .listRowBackground(
                        isHighlighted ? VeloPalette.athleticBlue.opacity(0.08) : VeloPalette.cardSurface
                    )
                    .animation(.easeOut(duration: 0.2), value: isHighlighted)
                }
            } header: {
                Text("实时播报")
            } footer: {
                if !activeSlots.isEmpty {
                    Text("已开启：\(activeSlots.map(\.displayLabel).joined(separator: " · "))")
                        .font(.footnote)
                        .foregroundStyle(VeloPalette.secondaryText)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(VeloPalette.canvasBackground.ignoresSafeArea())
        .navigationTitle("握把按键")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let triggered = controller.highlightedButtonEvent {
                selectedChannel = triggered.channel
            }
            controller.retainVerificationScope(
                for: .electronicShifting,
                settingsStore: settingsStore,
                isRidingSessionActive: isRidingSessionActive,
                isSceneActive: scenePhase == .active
            )
        }
        .onChange(of: scenePhase) { _, newPhase in
            controller.handleScenePhaseChange(
                to: newPhase,
                kind: .electronicShifting,
                settingsStore: settingsStore,
                isRidingSessionActive: isRidingSessionActive,
                dismissScanner: {}
            )
        }
        .onChange(of: controller.highlightedButtonEvent?.id) { _, _ in
            if let event = controller.highlightedButtonEvent {
                withAnimation(.easeOut(duration: 0.18)) {
                    selectedChannel = event.channel
                }
            }
        }
        .onDisappear {
            controller.releaseVerificationScope(
                for: .electronicShifting,
                isRidingSessionActive: isRidingSessionActive
            )
        }
    }
}

// MARK: - 通用 BLE 扫描配对弹窗与统一策略适配器（短 ID + 信号格 + 15s 自动超时 + 实连握手确认）

struct ScannedBLEDeviceItem: Identifiable, Sendable {
    let peripheralUUID: String
    let name: String
    let normalizedRSSI: Int

    var id: String { peripheralUUID }
    var shortIdentifier: String {
        BLEDeviceConnectionGuard.shortIdentifier(for: peripheralUUID)
    }
}

private struct ExternalSensorScannerAdapterSheet: View {
    @Environment(RideSettingsStore.self) private var settingsStore

    let kind: ExternalSensorKind
    let isReplacing: Bool
    let isDisabled: Bool
    let cadenceService: any CadenceSensorServiceProtocol
    let di2Service: any Di2ControllerServiceProtocol
    let onPaired: (ExternalSensorKind) -> Void

    private var boundPeripheralUUID: String? {
        switch kind {
        case .cadence: settingsStore.settings.pairedCadenceSensor?.peripheralUUID
        case .electronicShifting: settingsStore.settings.pairedDi2Device?.peripheralUUID
        }
    }

    var body: some View {
        let cadenceSvc = cadenceService
        let di2Svc = di2Service

        BLEDeviceScannerSheet(
            kind: kind,
            title: isReplacing ? kind.replaceActionTitle : kind.addActionTitle,
            boundPeripheralUUID: boundPeripheralUUID,
            isDisabled: isDisabled,
            startScanning: {
                switch kind {
                case .cadence:
                    return Self.mapScanStream(await cadenceSvc.startScanning()) {
                        ($0.peripheralUUID, $0.name, $0.rssi)
                    }
                case .electronicShifting:
                    return Self.mapScanStream(await di2Svc.startScanning()) {
                        ($0.peripheralUUID, $0.name, $0.rssi)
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
                guard !isDisabled else { return }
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
                onPaired(kind)
            }
        )
    }

    private static func mapScanStream<Element: Sendable>(
        _ stream: AsyncStream<[Element]>,
        extract: @escaping @Sendable (Element) -> (peripheralUUID: String, name: String, rssi: Int)
    ) -> AsyncStream<[ScannedBLEDeviceItem]> {
        AsyncStream { continuation in
            let task = Task {
                for await list in stream {
                    continuation.yield(
                        list.map { item in
                            let fields = extract(item)
                            return ScannedBLEDeviceItem(
                                peripheralUUID: fields.peripheralUUID,
                                name: fields.name,
                                normalizedRSSI: BLEDeviceConnectionGuard.normalizedRSSI(fields.rssi)
                            )
                        }
                    )
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct BLEDeviceScannerSheet: View {
    @Environment(\.dismiss) private var dismiss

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
        NavigationStack {
            List {
                if let errorMessage = verificationErrorMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(VeloPalette.statusAmber)
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(VeloPalette.primaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .listRowBackground(VeloPalette.cardSurface)
                    }
                }

                Section {
                    if items.isEmpty {
                        VStack(spacing: 10) {
                            if bluetoothOff {
                                Image(systemName: "exclamationmark.circle")
                                    .font(.system(size: 24, weight: .regular))
                                    .foregroundStyle(VeloPalette.statusAmber)
                                Text("请开启蓝牙")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(VeloPalette.secondaryText)
                            } else if isScanning {
                                ProgressView()
                                    .controlSize(.regular)
                                    .tint(VeloPalette.athleticBlue)
                                Text("正在搜索附近设备…")
                                    .font(.subheadline)
                                    .foregroundStyle(VeloPalette.secondaryText)
                            } else {
                                Image(systemName: kind.systemImage)
                                    .font(.system(size: 24, weight: .light))
                                    .foregroundStyle(VeloPalette.secondaryText.opacity(0.7))
                                Text("未发现附近设备")
                                    .font(.subheadline)
                                    .foregroundStyle(VeloPalette.secondaryText)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                        .listRowBackground(VeloPalette.cardSurface)
                    } else {
                        ForEach(items) { item in
                            let isVerifyingThis = verifyingItemUUID == item.peripheralUUID
                            Button {
                                handleCandidateTap(item)
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(.body)
                                            .foregroundStyle(VeloPalette.primaryText)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Text("ID \(item.shortIdentifier)")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(VeloPalette.secondaryText)
                                    }
                                    Spacer(minLength: 8)
                                    if isVerifyingThis {
                                        ProgressView()
                                    } else if boundPeripheralUUID == item.peripheralUUID {
                                        Text("已绑定")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(VeloPalette.primaryText)
                                    } else {
                                        DeviceSignalBarsIndicator(normalizedRSSI: item.normalizedRSSI)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isDisabled || verifyingItemUUID != nil)
                            .listRowBackground(VeloPalette.cardSurface)
                        }
                    }
                } footer: {
                    Text(kind.wakeupGuidanceText)
                        .font(.footnote)
                        .foregroundStyle(VeloPalette.secondaryText)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(VeloPalette.canvasBackground.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        cleanupAllTasks()
                        dismiss()
                    }
                    .foregroundStyle(VeloPalette.secondaryText)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if verifyingItemUUID != nil {
                        HStack(spacing: 6) {
                            ProgressView()
                            Text("验证中")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(VeloPalette.primaryText)
                        }
                    } else if isScanning {
                        ProgressView()
                    } else {
                        Button("重新扫描") {
                            HapticFeedback.light()
                            beginScan()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .disabled(isDisabled)
                    }
                }
            }
            .task { beginScan() }
            .onDisappear { cleanupAllTasks() }
        }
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
                verificationErrorMessage = result.errorMessage ?? "连接校验失败"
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

// MARK: - 扫描信号强度指示器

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
                    .fill(index <= level ? VeloPalette.primaryText : VeloPalette.hairline)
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

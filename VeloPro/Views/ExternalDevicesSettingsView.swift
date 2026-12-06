//
//  ExternalDevicesSettingsView.swift
//  VeloPro
//
//  外接设备管理中心（心率 / 踏频 / 电子变速）：
//  - 对称两级架构：一级总览页轻量展示零射频，点进二级详情页按需验证连接；
//  - 8 秒休眠超时转「待唤醒」并同步收口底层 BLE 挂起态，离页与退后台立即物理断连停扫；
//  - 严格遵循石膏纸白 #F4F3EE / 哑光碳黑 #0B0B0D + 唯一品牌橙 #FC4C02 极简原生设置美学。
//

import Foundation
import SwiftData
import SwiftUI

// MARK: - 顶部状态标签与首页副标题纯逻辑（供集成测试与设置首页共用）

/// 踏频传感器状态标签解析器。
nonisolated enum CadenceSettingsBadgeState: Equatable, Sendable {
    case connected, connecting, awaitingWakeup, disconnected, wrongModeSpeedOnly, bluetoothUnavailable, scanning

    var label: String {
        switch self {
        case .connected: "已连接"
        case .connecting: "连接中"
        case .awaitingWakeup: "待唤醒"
        case .disconnected: "未连接"
        case .wrongModeSpeedOnly: "模式不符"
        case .bluetoothUnavailable: "蓝牙不可用"
        case .scanning: "搜索中"
        }
    }

    var showsSpinner: Bool { self == .connecting || self == .scanning }

    static func resolve(
        connectionState: CadenceSensorConnectionState,
        isAwaitingWakeup: Bool,
        isRidingSessionActive: Bool
    ) -> CadenceSettingsBadgeState {
        switch connectionState {
        case .connected: .connected
        case .connecting: (!isRidingSessionActive && isAwaitingWakeup) ? .awaitingWakeup : .connecting
        case .scanning: .scanning
        case .wrongModeSpeedOnly: .wrongModeSpeedOnly
        case .bluetoothUnavailable: .bluetoothUnavailable
        case .disconnected: isRidingSessionActive ? .disconnected : .awaitingWakeup
        }
    }
}

/// 电子变速状态标签解析器。
nonisolated enum Di2SettingsBadgeState: Equatable, Sendable {
    case connected, connecting, awaitingWakeup, disconnected, bluetoothUnavailable, scanning

    var label: String {
        switch self {
        case .connected: "已连接"
        case .connecting: "连接中"
        case .awaitingWakeup: "待唤醒"
        case .disconnected: "未连接"
        case .bluetoothUnavailable: "蓝牙不可用"
        case .scanning: "搜索中"
        }
    }

    var showsSpinner: Bool { self == .connecting || self == .scanning }

    static func resolve(
        connectionState: Di2ConnectionState,
        isAwaitingWakeup: Bool,
        isRidingSessionActive: Bool
    ) -> Di2SettingsBadgeState {
        switch connectionState {
        case .connected: .connected
        case .connecting: (!isRidingSessionActive && isAwaitingWakeup) ? .awaitingWakeup : .connecting
        case .scanning: .scanning
        case .bluetoothUnavailable: .bluetoothUnavailable
        case .disconnected: isRidingSessionActive ? .disconnected : .awaitingWakeup
        }
    }
}

/// 设置首页「外接设备」入口副标题格式化。
nonisolated enum ExternalDevicesEntrySummary: Sendable {
    static func subtitle(
        pairedCadence: CadenceSensorBinding?,
        cadenceBattery: Int?,
        cadenceState: CadenceSensorConnectionState,
        pairedDi2: Di2DeviceBinding?,
        di2Battery: Int?,
        di2State: Di2ConnectionState,
        isRidingSessionActive: Bool
    ) -> String {
        var parts: [String] = []
        if pairedCadence != nil {
            if let cadenceBattery {
                parts.append("踏频 \(cadenceBattery)%")
            } else if isRidingSessionActive {
                parts.append("踏频 \(cadenceState.displayName)")
            } else {
                parts.append("踏频 已绑定")
            }
        }
        if pairedDi2 != nil {
            if let di2Battery {
                let prefix = pairedCadence == nil ? "电变主电池" : "主电池"
                parts.append("\(prefix) \(di2Battery)%")
            } else if isRidingSessionActive {
                parts.append("电变 \(di2State.displayName)")
            } else {
                parts.append("电变 已绑定")
            }
        }
        return parts.isEmpty ? "未连接" : parts.joined(separator: " · ")
    }
}

// MARK: - 共享心率基准卡片与二级设置页

/// 心率基准设置卡片（供「身体与车辆」与「外接设备 -> 心率」共同复用）。
struct HeartRateBaselineSectionCard: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore
    let healthKitService: HealthKitWorkoutService

    @State private var isResettingHeartRateCalibration = false

    private enum HeartRateLimits {
        static let maxRange: ClosedRange<Int> = PhysiologyBounds.validMaxHeartRateRange
        static let restingRange: ClosedRange<Int> = PhysiologyBounds.validRestingHeartRateRange
    }

    private var hasManualHeartRateLock: Bool {
        settingsStore.settings.isMaxHeartRateLockedManually
            || settingsStore.settings.isRestingHeartRateLockedManually
    }

    var body: some View {
        VStack(spacing: 0) {
            heartRateStepperRow(
                title: "最大心率",
                isManual: settingsStore.settings.isMaxHeartRateLockedManually,
                value: settingsStore.settings.maxHeartRate,
                range: HeartRateLimits.maxRange,
                binding: maxHeartRateBinding
            )

            HairlineDivider(axis: .horizontal).padding(.leading, 16)

            heartRateStepperRow(
                title: "静息心率",
                isManual: settingsStore.settings.isRestingHeartRateLockedManually,
                value: settingsStore.settings.restingHeartRate,
                range: HeartRateLimits.restingRange,
                binding: restingHeartRateBinding
            )

            if hasManualHeartRateLock {
                HairlineDivider(axis: .horizontal).padding(.leading, 16)

                Button(action: restoreAutomaticHeartRateCalibration) {
                    HStack {
                        Text("恢复自动校准")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(VeloPalette.cyclingOrange)
                        Spacer()
                        if isResettingHeartRateCalibration {
                            ProgressView().tint(VeloPalette.cyclingOrange)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress(scale: 0.98, opacity: 0.9))
                .disabled(isResettingHeartRateCalibration)
            }
        }
        .veloCardChrome(cornerRadius: 20)
    }

    private func heartRateStepperRow(
        title: String,
        isManual: Bool,
        value: Int,
        range: ClosedRange<Int>,
        binding: Binding<Int>
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)
                Text(isManual ? "手动锁定" : "自动校准")
                    .font(.system(size: 12, weight: .medium))
                    .tracking(0.4)
                    .foregroundStyle(isManual ? VeloPalette.cyclingOrange : VeloPalette.secondaryText)
            }
            Spacer(minLength: 8)
            VeloMetricValueText(
                value: "\(value)",
                unit: "bpm",
                valueFontSize: 20,
                valueWeight: .bold,
                unitFontSize: 12,
                unitWeight: .medium,
                unitSpacing: 2
            )
            Stepper("", value: binding, in: range, step: 1).labelsHidden()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var maxHeartRateBinding: Binding<Int> {
        Binding(
            get: { min(max(settingsStore.settings.maxHeartRate, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound) },
            set: { newValue in
                let clamped = min(max(newValue, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound)
                var updated = settingsStore.settings
                updated.maxHeartRate = clamped
                updated.isMaxHeartRateLockedManually = true
                if updated.restingHeartRate > clamped - PhysiologyBounds.minHeartRateReserveSpread {
                    updated.restingHeartRate = max(
                        HeartRateLimits.restingRange.lowerBound,
                        clamped - PhysiologyBounds.minHeartRateReserveSpread
                    )
                }
                settingsStore.settings = updated
            }
        )
    }

    private var restingHeartRateBinding: Binding<Int> {
        Binding(
            get: { min(max(settingsStore.settings.restingHeartRate, HeartRateLimits.restingRange.lowerBound), HeartRateLimits.restingRange.upperBound) },
            set: { newValue in
                let clamped = min(max(newValue, HeartRateLimits.restingRange.lowerBound), HeartRateLimits.restingRange.upperBound)
                var updated = settingsStore.settings
                updated.restingHeartRate = min(
                    clamped,
                    max(HeartRateLimits.restingRange.lowerBound, updated.maxHeartRate - PhysiologyBounds.minHeartRateReserveSpread)
                )
                updated.isRestingHeartRateLockedManually = true
                settingsStore.settings = updated
            }
        )
    }

    private func restoreAutomaticHeartRateCalibration() {
        guard !isResettingHeartRateCalibration else { return }
        HapticFeedback.light()
        isResettingHeartRateCalibration = true
        let service = healthKitService
        Task { @MainActor in
            let profile = await service.fetchBodyProfile()
            settingsStore.resetHeartRateCalibrationToAutomatic(bodyProfile: profile)
            _ = await settingsStore.runHistoricalHeartRateCalibrationIfNeeded(modelContext: modelContext, force: true)
            isResettingHeartRateCalibration = false
        }
    }
}

/// 心率区间与基准设置二级页。
struct HeartRateBaselineSettingsView: View {
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    let healthKitService: HealthKitWorkoutService
    @Binding var isHeartRateAuthorized: Bool

    @State private var isRequestingAuthorization = false

    private var sourceStatusDisplay: DeviceBadgeStyle {
        if sessionManager.liveState.heartRateSignalStatus == .active {
            return .init(label: "已连接", showsSpinner: false, dotColor: VeloPalette.statusGreen, textColor: VeloPalette.statusGreen)
        }
        if isHeartRateAuthorized {
            return .init(label: "已就绪", showsSpinner: false, dotColor: VeloPalette.cyclingOrange, textColor: VeloPalette.cyclingOrange)
        }
        return .init(label: "未授权", showsSpinner: false, dotColor: VeloPalette.secondaryText.opacity(0.45), textColor: VeloPalette.secondaryText)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    DeviceSectionEyebrow(title: "心率来源")
                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            Text("Apple 健康")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(VeloPalette.primaryText)
                            Spacer(minLength: 8)
                            DeviceStatusBadgeView(style: sourceStatusDisplay)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 52)

                        if !isHeartRateAuthorized {
                            HairlineDivider(axis: .horizontal).padding(.leading, 16)
                            Button(action: requestHealthAuthorization) {
                                HStack {
                                    Text("授权访问")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(VeloPalette.cyclingOrange)
                                    Spacer()
                                    if isRequestingAuthorization {
                                        ProgressView().scaleEffect(0.8).tint(VeloPalette.cyclingOrange)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 50)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                            .disabled(isRequestingAuthorization)
                        }
                    }
                    .veloCardChrome(cornerRadius: 20)
                }

                VStack(alignment: .leading, spacing: 8) {
                    DeviceSectionEyebrow(title: "心率基准")
                    HeartRateBaselineSectionCard(healthKitService: healthKitService)
                }

                VStack(alignment: .leading, spacing: 8) {
                    DeviceSectionEyebrow(title: "心率区间")
                    VStack(spacing: 0) {
                        ForEach(Array(HeartRateZone.allCases.enumerated()), id: \.element.id) { index, zone in
                            if index > 0 {
                                HairlineDivider(axis: .horizontal).padding(.leading, 16)
                            }
                            HStack(spacing: 10) {
                                Circle().fill(VeloPalette.heartRateZoneColor(zone)).frame(width: 8, height: 8)
                                Text(zone.displayName)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(VeloPalette.primaryText)
                                Spacer(minLength: 8)
                                Text(zone.bpmRangeText(for: settingsStore.settings))
                                    .font(.system(size: 14, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(VeloPalette.secondaryText)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 46)
                        }
                    }
                    .veloCardChrome(cornerRadius: 20)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .navigationTitle("心率")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
        .task {
            isHeartRateAuthorized = await healthKitService.isWorkoutAuthorized()
            let profile = await healthKitService.fetchBodyProfile()
            settingsStore.applyHealthKitBodyProfile(profile)
        }
    }

    private func requestHealthAuthorization() {
        guard !isRequestingAuthorization else { return }
        HapticFeedback.light()
        isRequestingAuthorization = true
        let service = healthKitService
        Task { @MainActor in
            defer { isRequestingAuthorization = false }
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
}

// MARK: - 一级页面：「外接设备」极简对称总览页

struct ExternalDevicesSettingsView: View {
    private enum ScannerKind: String, Identifiable {
        case cadence, di2
        var id: String { rawValue }
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    private let cadenceService: any CadenceSensorServiceProtocol
    private let di2Service: any Di2ControllerServiceProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol
    private let healthKitService: HealthKitWorkoutService

    @State private var isHeartRateAuthorized = false
    @State private var activeScanner: ScannerKind?
    @State private var openCadenceDetailAfterPairing = false
    @State private var openDi2DetailAfterPairing = false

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

    private var isRidingSessionActive: Bool { sessionManager.liveState.state.isActiveSession }
    private var pairedCadence: CadenceSensorBinding? { settingsStore.settings.pairedCadenceSensor }
    private var pairedDi2: Di2DeviceBinding? { settingsStore.settings.pairedDi2Device }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                heartRateSection
                cadenceSection
                di2Section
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
        .task {
            isHeartRateAuthorized = await healthKitService.isWorkoutAuthorized()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background, !isRidingSessionActive {
                activeScanner = nil
            }
        }
        .navigationDestination(isPresented: $openCadenceDetailAfterPairing) {
            CadenceDeviceDetailView(cadenceService: cadenceService)
        }
        .navigationDestination(isPresented: $openDi2DetailAfterPairing) {
            Di2DeviceDetailView(di2Service: di2Service, voiceService: voiceService)
        }
        .sheet(item: $activeScanner) { kind in
            scannerSheet(for: kind)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .presentationBackground(VeloPalette.canvas)
        }
    }

    // MARK: - 3 个对称分组卡片

    private var heartRateSection: some View {
        let style: DeviceBadgeStyle = {
            if sessionManager.liveState.heartRateSignalStatus == .active {
                return .init(label: "已连接", showsSpinner: false, dotColor: VeloPalette.statusGreen, textColor: VeloPalette.statusGreen)
            }
            if isHeartRateAuthorized {
                return .init(label: "已就绪", showsSpinner: false, dotColor: VeloPalette.cyclingOrange, textColor: VeloPalette.cyclingOrange)
            }
            return .init(label: "未授权", showsSpinner: false, dotColor: VeloPalette.secondaryText.opacity(0.45), textColor: VeloPalette.secondaryText)
        }()

        return VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: "心率")
            NavigationLink {
                HeartRateBaselineSettingsView(
                    healthKitService: healthKitService,
                    isHeartRateAuthorized: $isHeartRateAuthorized
                )
            } label: {
                DeviceOverviewNavigationRow(title: "Apple 健康", subtitle: nil, style: style)
            }
            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
        }
    }

    private var cadenceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: "踏频")
            if let sensor = pairedCadence {
                let state = isRidingSessionActive ? sessionManager.liveState.cadenceConnectionState : .disconnected
                let badge = CadenceSettingsBadgeState.resolve(
                    connectionState: state,
                    isAwaitingWakeup: false,
                    isRidingSessionActive: isRidingSessionActive
                )
                NavigationLink {
                    CadenceDeviceDetailView(cadenceService: cadenceService)
                } label: {
                    DeviceOverviewNavigationRow(
                        title: sensor.name,
                        subtitle: cadenceOverviewSubtitle(for: sensor, state: state),
                        style: DeviceBadgeStyle.cadence(badge)
                    )
                }
                .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
            } else {
                DeviceAddRowCard(title: "添加踏频", disabled: isRidingSessionActive) {
                    HapticFeedback.light()
                    activeScanner = .cadence
                }
            }
        }
    }

    private var di2Section: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: "电子变速")
            if let device = pairedDi2 {
                let state = isRidingSessionActive ? sessionManager.liveState.di2ConnectionState : .disconnected
                let badge = Di2SettingsBadgeState.resolve(
                    connectionState: state,
                    isAwaitingWakeup: false,
                    isRidingSessionActive: isRidingSessionActive
                )
                NavigationLink {
                    Di2DeviceDetailView(di2Service: di2Service, voiceService: voiceService)
                } label: {
                    DeviceOverviewNavigationRow(
                        title: device.name,
                        subtitle: di2OverviewSubtitle(for: device, state: state),
                        style: DeviceBadgeStyle.di2(badge)
                    )
                }
                .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
            } else {
                DeviceAddRowCard(title: "添加电变", disabled: isRidingSessionActive) {
                    HapticFeedback.light()
                    activeScanner = .di2
                }
            }
        }
    }

    // MARK: - 扫描与绑定

    @ViewBuilder
    private func scannerSheet(for kind: ScannerKind) -> some View {
        switch kind {
        case .cadence:
            let service = cadenceService
            BLEDeviceScannerSheet(
                title: "添加踏频",
                boundPeripheralUUID: pairedCadence?.peripheralUUID,
                isDisabled: isRidingSessionActive,
                startScanning: {
                    let stream = await service.startScanning()
                    return AsyncStream { continuation in
                        let task = Task {
                            for await list in stream {
                                continuation.yield(list.map {
                                    ScannedBLEDeviceItem(
                                        peripheralUUID: $0.peripheralUUID,
                                        name: $0.name,
                                        normalizedRSSI: CadenceDiscoveryFilter.normalizedRSSI($0.rssi)
                                    )
                                })
                            }
                            continuation.finish()
                        }
                        continuation.onTermination = { _ in task.cancel() }
                    }
                },
                stopScanning: { await service.stopScanning() },
                isBluetoothUnavailable: { await service.currentConnectionState() == .bluetoothUnavailable },
                onSelect: { item in
                    guard !isRidingSessionActive else { return }
                    let existing = settingsStore.settings.pairedCadenceSensor
                    settingsStore.settings.pairedCadenceSensor = CadenceSensorBinding(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        lastBatteryLevel: existing?.peripheralUUID == item.peripheralUUID ? existing?.lastBatteryLevel : nil,
                        lastBatteryUpdatedAt: existing?.peripheralUUID == item.peripheralUUID ? existing?.lastBatteryUpdatedAt : nil
                    )
                    activeScanner = nil
                    openCadenceDetailAfterPairing = true
                }
            )
        case .di2:
            let service = di2Service
            BLEDeviceScannerSheet(
                title: "添加电变",
                boundPeripheralUUID: pairedDi2?.peripheralUUID,
                isDisabled: isRidingSessionActive,
                startScanning: {
                    let stream = await service.startScanning()
                    return AsyncStream { continuation in
                        let task = Task {
                            for await list in stream {
                                continuation.yield(list.map {
                                    ScannedBLEDeviceItem(
                                        peripheralUUID: $0.peripheralUUID,
                                        name: $0.name,
                                        normalizedRSSI: Di2DiscoveryFilter.normalizedRSSI($0.rssi)
                                    )
                                })
                            }
                            continuation.finish()
                        }
                        continuation.onTermination = { _ in task.cancel() }
                    }
                },
                stopScanning: { await service.stopScanning() },
                isBluetoothUnavailable: { await service.currentConnectionState() == .bluetoothUnavailable },
                onSelect: { item in
                    guard !isRidingSessionActive else { return }
                    let existing = settingsStore.settings.pairedDi2Device
                    settingsStore.settings.pairedDi2Device = Di2DeviceBinding(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        lastBatteryLevel: existing?.peripheralUUID == item.peripheralUUID ? existing?.lastBatteryLevel : nil,
                        lastBatteryUpdatedAt: existing?.peripheralUUID == item.peripheralUUID ? existing?.lastBatteryUpdatedAt : nil
                    )
                    activeScanner = nil
                    openDi2DetailAfterPairing = true
                }
            )
        }
    }

    private func cadenceOverviewSubtitle(for sensor: CadenceSensorBinding, state: CadenceSensorConnectionState) -> String? {
        let battery = isRidingSessionActive ? (sessionManager.liveState.cadenceBatteryLevel ?? sensor.lastBatteryLevel) : sensor.lastBatteryLevel
        var parts: [String] = []
        if isRidingSessionActive, state == .connected, let rpm = sessionManager.liveState.currentCadence {
            parts.append("\(rpm) RPM")
        }
        if let battery { parts.append("电量 \(battery)%") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func di2OverviewSubtitle(for device: Di2DeviceBinding, state: Di2ConnectionState) -> String? {
        let battery = isRidingSessionActive ? (sessionManager.liveState.di2BatteryLevel ?? device.lastBatteryLevel) : device.lastBatteryLevel
        var parts: [String] = []
        if isRidingSessionActive, state == .connected, let gear = sessionManager.liveState.currentDi2Gear {
            if let resolved = settingsStore.settings.di2DrivetrainConfig.resolveGear(
                frontIndex: gear.frontGearIndex,
                rearIndex: gear.rearGearIndex
            ) {
                parts.append(resolved.combinationText)
            } else {
                parts.append("\(gear.rearGearIndex)档")
            }
        }
        if let battery { parts.append("主电池 \(battery)%") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - 二级页面 A：「踏频」详情页

private struct CadenceDeviceDetailView: View {
    private static let wakeupTimeoutSeconds: Duration = .seconds(8)

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    let cadenceService: any CadenceSensorServiceProtocol

    @State private var verificationConnectionState: CadenceSensorConnectionState = .disconnected
    @State private var activeVerificationToken: UUID?
    @State private var isAwaitingWakeup = false
    @State private var userDidCancelVerification = false
    @State private var didDisconnectForBackground = false
    @State private var verificationCadence: Int?
    @State private var verificationBatteryLevel: Int?
    @State private var cadenceProcessor = CadenceMetricsProcessor()
    @State private var hasReceivedCrankPacket = false
    @State private var verificationTask: Task<Void, Never>?
    @State private var coastingTickTask: Task<Void, Never>?
    @State private var wakeupTimeoutTask: Task<Void, Never>?
    @State private var isScannerPresented = false
    @State private var isRemoveAlertPresented = false

    private var pairedSensor: CadenceSensorBinding? { settingsStore.settings.pairedCadenceSensor }
    private var isRidingSessionActive: Bool { sessionManager.liveState.state.isActiveSession }
    private var activeConnectionState: CadenceSensorConnectionState {
        isRidingSessionActive ? sessionManager.liveState.cadenceConnectionState : verificationConnectionState
    }
    private var badgeState: CadenceSettingsBadgeState {
        CadenceSettingsBadgeState.resolve(
            connectionState: activeConnectionState,
            isAwaitingWakeup: isAwaitingWakeup,
            isRidingSessionActive: isRidingSessionActive
        )
    }
    private var displayedCadence: Int? {
        isRidingSessionActive ? sessionManager.liveState.currentCadence : verificationCadence
    }
    private var displayedBatteryLevel: Int? {
        isRidingSessionActive
            ? (sessionManager.liveState.cadenceBatteryLevel ?? pairedSensor?.lastBatteryLevel)
            : (verificationBatteryLevel ?? pairedSensor?.lastBatteryLevel)
    }

    var body: some View {
        ScrollView {
            if let sensor = pairedSensor {
                VStack(alignment: .leading, spacing: 22) {
                    telemetryCard(for: sensor)
                    DeviceActionGroupCard(
                        isRidingSessionActive: isRidingSessionActive,
                        isConnecting: badgeState == .connecting,
                        onToggleConnection: {
                            HapticFeedback.light()
                            if badgeState == .connecting {
                                userDidCancelVerification = true
                                didDisconnectForBackground = false
                                teardownVerification(awaitingWakeup: false, stopScan: false)
                            } else {
                                startVerificationConnection(to: sensor)
                            }
                        },
                        onReplaceDevice: {
                            HapticFeedback.light()
                            teardownVerification(awaitingWakeup: false, stopScan: false)
                            isScannerPresented = true
                        },
                        onRemoveDevice: {
                            HapticFeedback.light()
                            isRemoveAlertPresented = true
                        }
                    )
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 36)
            }
        }
        .scrollIndicators(.hidden)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .navigationTitle("踏频")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
        .onAppear {
            guard let sensor = pairedSensor else { dismiss(); return }
            if !isRidingSessionActive, scenePhase == .active, activeVerificationToken == nil, !userDidCancelVerification {
                startVerificationConnection(to: sensor)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(to: newPhase)
        }
        .onDisappear {
            didDisconnectForBackground = false
            teardownVerification(awaitingWakeup: false, stopScan: true, respectRideSession: true)
        }
        .sheet(isPresented: $isScannerPresented, onDismiss: {
            if !isRidingSessionActive, scenePhase == .active, activeVerificationToken == nil,
               !userDidCancelVerification, !isAwaitingWakeup, let sensor = pairedSensor {
                startVerificationConnection(to: sensor)
            }
        }) {
            let service = cadenceService
            BLEDeviceScannerSheet(
                title: "更换踏频",
                boundPeripheralUUID: pairedSensor?.peripheralUUID,
                isDisabled: isRidingSessionActive,
                startScanning: {
                    let stream = await service.startScanning()
                    return AsyncStream { continuation in
                        let task = Task {
                            for await list in stream {
                                continuation.yield(list.map {
                                    ScannedBLEDeviceItem(
                                        peripheralUUID: $0.peripheralUUID,
                                        name: $0.name,
                                        normalizedRSSI: CadenceDiscoveryFilter.normalizedRSSI($0.rssi)
                                    )
                                })
                            }
                            continuation.finish()
                        }
                        continuation.onTermination = { _ in task.cancel() }
                    }
                },
                stopScanning: { await service.stopScanning() },
                isBluetoothUnavailable: { await service.currentConnectionState() == .bluetoothUnavailable },
                onSelect: { item in
                    guard !isRidingSessionActive else { return }
                    let existing = settingsStore.settings.pairedCadenceSensor
                    let binding = CadenceSensorBinding(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        lastBatteryLevel: existing?.peripheralUUID == item.peripheralUUID ? existing?.lastBatteryLevel : nil,
                        lastBatteryUpdatedAt: existing?.peripheralUUID == item.peripheralUUID ? existing?.lastBatteryUpdatedAt : nil
                    )
                    settingsStore.settings.pairedCadenceSensor = binding
                    isScannerPresented = false
                    startVerificationConnection(to: binding)
                }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            .presentationBackground(VeloPalette.canvas)
        }
        .alert("移除踏频传感器", isPresented: $isRemoveAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                guard !isRidingSessionActive else { return }
                userDidCancelVerification = false
                didDisconnectForBackground = false
                verificationBatteryLevel = nil
                settingsStore.settings.pairedCadenceSensor = nil
                teardownVerification(awaitingWakeup: false, stopScan: true)
                dismiss()
            }
        }
    }

    private func telemetryCard(for sensor: CadenceSensorBinding) -> some View {
        VStack(spacing: 0) {
            DeviceMetricCardHeader(name: sensor.name, style: DeviceBadgeStyle.cadence(badgeState))

            if activeConnectionState == .wrongModeSpeedOnly {
                DeviceInlineWarningRow(icon: "exclamationmark.triangle", message: "当前为速度模式，请切换为踏频模式", tint: VeloPalette.statusAmber)
            } else if activeConnectionState == .bluetoothUnavailable {
                DeviceInlineWarningRow(icon: "exclamationmark.circle", message: "请在系统设置中开启蓝牙", tint: VeloPalette.secondaryText)
            }

            HairlineDivider(axis: .horizontal)

            HStack(alignment: .top, spacing: 0) {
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
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)

                HairlineDivider(axis: .vertical).padding(.vertical, 14)

                DeviceBatteryMetricColumn(
                    title: "电池",
                    level: displayedBatteryLevel,
                    updatedAt: sensor.lastBatteryUpdatedAt,
                    lowThreshold: 15
                )
            }
        }
        .veloCardChrome(cornerRadius: 20)
    }

    private func startVerificationConnection(to sensor: CadenceSensorBinding) {
        guard !isRidingSessionActive else { return }
        stopTasks()

        let sessionToken = UUID()
        activeVerificationToken = sessionToken
        userDidCancelVerification = false
        didDisconnectForBackground = false
        verificationConnectionState = .connecting
        isAwaitingWakeup = false
        verificationCadence = nil
        verificationBatteryLevel = nil
        cadenceProcessor.reset()
        hasReceivedCrankPacket = false

        wakeupTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: Self.wakeupTimeoutSeconds)
            guard !Task.isCancelled, activeVerificationToken == sessionToken, verificationConnectionState == .connecting else { return }
            teardownVerification(awaitingWakeup: true, stopScan: false)
        }

        let service = cadenceService
        let store = settingsStore
        let expectedUUID = sensor.peripheralUUID
        verificationTask = Task { @MainActor in
            defer {
                coastingTickTask?.cancel(); coastingTickTask = nil
                wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
            }
            guard !Task.isCancelled else { return }

            await service.setBatteryLevelHandler { level, updatedAt in
                let clamped = min(100, max(0, level))
                Task { @MainActor in
                    guard var current = store.settings.pairedCadenceSensor, current.peripheralUUID == expectedUUID else { return }
                    if current.lastBatteryLevel != clamped || current.lastBatteryUpdatedAt != updatedAt {
                        current.lastBatteryLevel = clamped
                        current.lastBatteryUpdatedAt = updatedAt
                        store.settings.pairedCadenceSensor = current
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
                startCoastingTickTask()
                for await sample in stream {
                    guard !Task.isCancelled else { break }
                    handleVerificationSample(sample, expectedUUID: expectedUUID)
                }
            } catch {
                if !Task.isCancelled {
                    verificationConnectionState = .disconnected
                    isAwaitingWakeup = false
                    verificationCadence = nil
                }
            }
        }
    }

    private func handleVerificationSample(_ sample: CadenceTelemetrySample, expectedUUID: String) {
        verificationConnectionState = sample.connectionState
        if let battery = sample.batteryLevel, (0...100).contains(battery) {
            verificationBatteryLevel = battery
            if var current = settingsStore.settings.pairedCadenceSensor, current.peripheralUUID == expectedUUID {
                let changed = current.lastBatteryLevel != battery
                let cooled = current.lastBatteryUpdatedAt.map { sample.timestamp.timeIntervalSince($0) >= 60 } ?? true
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
        coastingTickTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, verificationConnectionState == .connected, hasReceivedCrankPacket else { continue }
                verificationCadence = cadenceProcessor.tick(at: Date()).currentCadence
            }
        }
    }

    private func handleScenePhaseChange(to newPhase: ScenePhase) {
        guard !isRidingSessionActive else { return }
        switch newPhase {
        case .background:
            isScannerPresented = false
            didDisconnectForBackground = (activeVerificationToken != nil) && !userDidCancelVerification
            teardownVerification(awaitingWakeup: false, stopScan: true)
        case .active:
            if didDisconnectForBackground, !userDidCancelVerification, activeVerificationToken == nil, let sensor = pairedSensor {
                didDisconnectForBackground = false
                startVerificationConnection(to: sensor)
            }
        default:
            break
        }
    }

    private func teardownVerification(
        awaitingWakeup: Bool,
        stopScan: Bool,
        respectRideSession: Bool = false
    ) {
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        stopTasks()
        verificationConnectionState = .disconnected
        isAwaitingWakeup = awaitingWakeup
        verificationCadence = nil
        cadenceProcessor.reset()
        hasReceivedCrankPacket = false

        let keepSessionAlive = respectRideSession && isRidingSessionActive
        let service = cadenceService
        Task {
            if stopScan { await service.stopScanning() }
            if !keepSessionAlive {
                await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
            }
        }
    }

    private func stopTasks() {
        verificationTask?.cancel(); verificationTask = nil
        coastingTickTask?.cancel(); coastingTickTask = nil
        wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
    }
}

// MARK: - 二级页面 B：「电子变速」详情页

private struct Di2DeviceDetailView: View {
    private static let wakeupTimeoutSeconds: Duration = .seconds(8)
    private static let previewFeedbackThrottleSeconds: TimeInterval = 1.5
    private static let commonSingle1xTeethOptions: [Int] = [46, 48, 50, 52, 54, 56]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    let di2Service: any Di2ControllerServiceProtocol
    let voiceService: any VoiceAnnouncementServiceProtocol

    @State private var verificationConnectionState: Di2ConnectionState = .disconnected
    @State private var activeVerificationToken: UUID?
    @State private var isAwaitingWakeup = false
    @State private var userDidCancelVerification = false
    @State private var didDisconnectForBackground = false
    @State private var verificationBatteryLevel: Int?
    @State private var verificationGearState: Di2GearState?
    @State private var lastPreviewFeedbackDate: Date?
    @State private var verificationTask: Task<Void, Never>?
    @State private var wakeupTimeoutTask: Task<Void, Never>?
    @State private var isScannerPresented = false
    @State private var isRemoveAlertPresented = false

    private var pairedDevice: Di2DeviceBinding? { settingsStore.settings.pairedDi2Device }
    private var isRidingSessionActive: Bool { sessionManager.liveState.state.isActiveSession }
    private var activeConnectionState: Di2ConnectionState {
        isRidingSessionActive ? sessionManager.liveState.di2ConnectionState : verificationConnectionState
    }
    private var badgeState: Di2SettingsBadgeState {
        Di2SettingsBadgeState.resolve(
            connectionState: activeConnectionState,
            isAwaitingWakeup: isAwaitingWakeup,
            isRidingSessionActive: isRidingSessionActive
        )
    }
    private var displayedBatteryLevel: Int? {
        isRidingSessionActive
            ? (sessionManager.liveState.di2BatteryLevel ?? pairedDevice?.lastBatteryLevel)
            : (verificationBatteryLevel ?? pairedDevice?.lastBatteryLevel)
    }
    private var displayedGearState: Di2GearState? {
        guard activeConnectionState == .connected else { return nil }
        return isRidingSessionActive ? sessionManager.liveState.currentDi2Gear : verificationGearState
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
            if let device = pairedDevice {
                VStack(alignment: .leading, spacing: 22) {
                    telemetryCard(for: device)
                    settingsGroupCard
                    DeviceActionGroupCard(
                        isRidingSessionActive: isRidingSessionActive,
                        isConnecting: badgeState == .connecting,
                        onToggleConnection: {
                            HapticFeedback.light()
                            if badgeState == .connecting {
                                userDidCancelVerification = true
                                didDisconnectForBackground = false
                                teardownVerification(awaitingWakeup: false, stopScan: false)
                            } else {
                                startVerificationConnection(to: device)
                            }
                        },
                        onReplaceDevice: {
                            HapticFeedback.light()
                            teardownVerification(awaitingWakeup: false, stopScan: false)
                            isScannerPresented = true
                        },
                        onRemoveDevice: {
                            HapticFeedback.light()
                            isRemoveAlertPresented = true
                        }
                    )
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 36)
            }
        }
        .scrollIndicators(.hidden)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .navigationTitle("电子变速")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
        .onAppear {
            guard let device = pairedDevice else { dismiss(); return }
            if !isRidingSessionActive, scenePhase == .active, activeVerificationToken == nil, !userDidCancelVerification {
                startVerificationConnection(to: device)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(to: newPhase)
        }
        .onDisappear {
            didDisconnectForBackground = false
            teardownVerification(awaitingWakeup: false, stopScan: true, respectRideSession: true)
        }
        .sheet(isPresented: $isScannerPresented, onDismiss: {
            if !isRidingSessionActive, scenePhase == .active, activeVerificationToken == nil,
               !userDidCancelVerification, !isAwaitingWakeup, let device = pairedDevice {
                startVerificationConnection(to: device)
            }
        }) {
            let service = di2Service
            BLEDeviceScannerSheet(
                title: "更换电变",
                boundPeripheralUUID: pairedDevice?.peripheralUUID,
                isDisabled: isRidingSessionActive,
                startScanning: {
                    let stream = await service.startScanning()
                    return AsyncStream { continuation in
                        let task = Task {
                            for await list in stream {
                                continuation.yield(list.map {
                                    ScannedBLEDeviceItem(
                                        peripheralUUID: $0.peripheralUUID,
                                        name: $0.name,
                                        normalizedRSSI: Di2DiscoveryFilter.normalizedRSSI($0.rssi)
                                    )
                                })
                            }
                            continuation.finish()
                        }
                        continuation.onTermination = { _ in task.cancel() }
                    }
                },
                stopScanning: { await service.stopScanning() },
                isBluetoothUnavailable: { await service.currentConnectionState() == .bluetoothUnavailable },
                onSelect: { item in
                    guard !isRidingSessionActive else { return }
                    let existing = settingsStore.settings.pairedDi2Device
                    let binding = Di2DeviceBinding(
                        peripheralUUID: item.peripheralUUID,
                        name: item.name,
                        lastBatteryLevel: existing?.peripheralUUID == item.peripheralUUID ? existing?.lastBatteryLevel : nil,
                        lastBatteryUpdatedAt: existing?.peripheralUUID == item.peripheralUUID ? existing?.lastBatteryUpdatedAt : nil
                    )
                    settingsStore.settings.pairedDi2Device = binding
                    isScannerPresented = false
                    startVerificationConnection(to: binding)
                }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            .presentationBackground(VeloPalette.canvas)
        }
        .alert("移除电子变速", isPresented: $isRemoveAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                guard !isRidingSessionActive else { return }
                userDidCancelVerification = false
                didDisconnectForBackground = false
                verificationBatteryLevel = nil
                settingsStore.settings.pairedDi2Device = nil
                teardownVerification(awaitingWakeup: false, stopScan: true)
                dismiss()
            }
        }
    }

    // MARK: - 遥测卡（档位 | 主电池）

    private func telemetryCard(for device: Di2DeviceBinding) -> some View {
        VStack(spacing: 0) {
            DeviceMetricCardHeader(name: device.name, style: DeviceBadgeStyle.di2(badgeState))

            if activeConnectionState == .bluetoothUnavailable {
                DeviceInlineWarningRow(icon: "exclamationmark.circle", message: "请在系统设置中开启蓝牙", tint: VeloPalette.secondaryText)
            }

            HairlineDivider(axis: .horizontal)

            HStack(alignment: .top, spacing: 0) {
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
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)

                HairlineDivider(axis: .vertical).padding(.vertical, 14)

                DeviceBatteryMetricColumn(
                    title: "主电池",
                    level: displayedBatteryLevel,
                    updatedAt: device.lastBatteryUpdatedAt,
                    lowThreshold: 20
                )
            }
        }
        .veloCardChrome(cornerRadius: 20)
    }

    // MARK: - 统一原生设置组（牙盘 / 飞轮 / 左握把按键）

    private var settingsGroupCard: some View {
        let config = settingsStore.settings.di2DrivetrainConfig

        return VStack(spacing: 0) {
            chainringMenuRow(config: config)
            HairlineDivider(axis: .horizontal).padding(.leading, 16)
            cassetteMenuRow(config: config)
            HairlineDivider(axis: .horizontal).padding(.leading, 16)

            NavigationLink {
                Di2LeftHoodButtonsSettingsView()
            } label: {
                HStack(spacing: 12) {
                    Text("左握把按键")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                    Spacer(minLength: 8)
                    Text(leftHoodSummaryText)
                        .font(.system(size: 14, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
        }
        .veloCardChrome(cornerRadius: 20)
    }

    private func chainringMenuRow(config: Di2DrivetrainConfig) -> some View {
        var singleOptions = Self.commonSingle1xTeethOptions
        if case .single1x(let teeth) = config.chainring {
            let clamped = Di2ChainringConfig.clampedSingleTeeth(teeth)
            if !singleOptions.contains(clamped) {
                singleOptions.append(clamped)
                singleOptions.sort()
            }
        }
        let currentLabel = config.chainring.isSingle1x
            ? "单盘 \(config.chainring.displayLabel)"
            : "双盘 \(config.chainring.displayLabel)"

        return HStack(spacing: 12) {
            Text("牙盘")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)
            Spacer(minLength: 8)
            Menu {
                Section("单盘") {
                    ForEach(singleOptions, id: \.self) { teeth in
                        let target = Di2ChainringConfig.single1x(teeth: teeth)
                        Button {
                            HapticFeedback.selection()
                            settingsStore.settings.di2DrivetrainConfig.chainring = target
                        } label: {
                            if config.chainring == target {
                                Label("单盘 \(teeth)T", systemImage: "checkmark")
                            } else {
                                Text("单盘 \(teeth)T")
                            }
                        }
                    }
                }
                Section("双盘") {
                    ForEach(Di2ChainringConfig.double2xPresets) { preset in
                        Button {
                            HapticFeedback.selection()
                            settingsStore.settings.di2DrivetrainConfig.chainring = preset.config
                        } label: {
                            if config.chainring == preset.config {
                                Label("双盘 \(preset.displayLabel)", systemImage: "checkmark")
                            } else {
                                Text("双盘 \(preset.displayLabel)")
                            }
                        }
                    }
                }
            } label: {
                DeviceMenuValueLabel(text: currentLabel, isHighlighted: false)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
    }

    private func cassetteMenuRow(config: Di2DrivetrainConfig) -> some View {
        HStack(spacing: 12) {
            Text("飞轮")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)
            Spacer(minLength: 8)
            Menu {
                ForEach(Di2CassettePreset.allCases) { preset in
                    Button {
                        HapticFeedback.selection()
                        settingsStore.settings.di2DrivetrainConfig.cassettePreset = preset
                    } label: {
                        if config.cassettePreset == preset {
                            Label(preset.displayLabel, systemImage: "checkmark")
                        } else {
                            Text(preset.displayLabel)
                        }
                    }
                }
            } label: {
                DeviceMenuValueLabel(text: config.cassettePreset.displayLabel, isHighlighted: false)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
    }

    private var leftHoodSummaryText: String {
        let map = settingsStore.settings.di2ActionMap
        let slots: [(Di2Channel, Di2PressType)] = [
            (.ch1, .single), (.ch1, .double), (.ch1, .long),
            (.ch2, .single), (.ch2, .double), (.ch2, .long),
        ]
        let enabled = slots.filter { map.action(for: $0.0, pressType: $0.1) != .none }
        if enabled.isEmpty { return "未设置" }
        if enabled.count == 1, let only = enabled.first {
            return "\(only.0.leftHoodTitle)\(only.1.displayName)"
        }
        return "已设 \(enabled.count) 项"
    }

    private func liveGearSubtitleText(gear: Di2GearState, resolved: Di2ResolvedGear) -> String {
        let ratioText = String(format: "%.2f", resolved.ratio)
        if let frontIndex = gear.frontGearIndex {
            return "前\(frontIndex) · 后\(gear.rearGearIndex)档 · \(ratioText)"
        }
        return "\(gear.rearGearIndex)档 · \(ratioText)"
    }

    // MARK: - BLE 验证生命周期与 8s 干净收口

    private func startVerificationConnection(to device: Di2DeviceBinding) {
        guard !isRidingSessionActive else { return }
        stopTasks()

        let sessionToken = UUID()
        activeVerificationToken = sessionToken
        userDidCancelVerification = false
        didDisconnectForBackground = false
        verificationConnectionState = .connecting
        isAwaitingWakeup = false
        verificationBatteryLevel = nil
        verificationGearState = nil

        wakeupTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: Self.wakeupTimeoutSeconds)
            guard !Task.isCancelled, activeVerificationToken == sessionToken, verificationConnectionState == .connecting else { return }
            teardownVerification(awaitingWakeup: true, stopScan: false)
        }

        let service = di2Service
        let store = settingsStore
        let expectedUUID = device.peripheralUUID
        verificationTask = Task { @MainActor in
            defer {
                wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
            }
            guard !Task.isCancelled else { return }

            await service.setBatteryLevelHandler { level, updatedAt in
                let clamped = min(100, max(0, level))
                Task { @MainActor in
                    guard var current = store.settings.pairedDi2Device, current.peripheralUUID == expectedUUID else { return }
                    if current.lastBatteryLevel != clamped || current.lastBatteryUpdatedAt != updatedAt {
                        current.lastBatteryLevel = clamped
                        current.lastBatteryUpdatedAt = updatedAt
                        store.settings.pairedDi2Device = current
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
                    handleVerificationSample(sample, expectedUUID: expectedUUID)
                }
            } catch {
                if !Task.isCancelled {
                    verificationConnectionState = .disconnected
                    isAwaitingWakeup = false
                }
            }
        }
    }

    private func handleVerificationSample(_ sample: Di2TelemetrySample, expectedUUID: String) {
        verificationConnectionState = sample.connectionState
        if sample.connectionState != .connected {
            verificationGearState = nil
        } else if let gear = sample.gearState {
            verificationGearState = gear
        }

        if let battery = sample.batteryLevel, (0...100).contains(battery) {
            verificationBatteryLevel = battery
            if var current = settingsStore.settings.pairedDi2Device, current.peripheralUUID == expectedUUID {
                if current.lastBatteryLevel != battery || current.lastBatteryUpdatedAt != sample.timestamp {
                    current.lastBatteryLevel = battery
                    current.lastBatteryUpdatedAt = sample.timestamp
                    settingsStore.settings.pairedDi2Device = current
                }
            }
        }

        for event in sample.buttonEvents {
            triggerPreviewFeedbackIfConfigured(for: event)
        }

        switch sample.connectionState {
        case .connected, .bluetoothUnavailable, .disconnected, .scanning:
            isAwaitingWakeup = false
            wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
        case .connecting:
            break
        }
    }

    private func triggerPreviewFeedbackIfConfigured(for event: Di2ButtonEvent) {
        guard !isRidingSessionActive,
              settingsStore.settings.di2ActionMap.action(for: event.channel, pressType: event.pressType) == .announceRideMetrics else {
            return
        }
        if let lastDate = lastPreviewFeedbackDate,
           event.timestamp.timeIntervalSince(lastDate) < Self.previewFeedbackThrottleSeconds {
            return
        }
        lastPreviewFeedbackDate = event.timestamp
        let voice = voiceService
        Task { await voice.announce(.autoResumed, mode: .soundEffect) }
    }

    private func handleScenePhaseChange(to newPhase: ScenePhase) {
        guard !isRidingSessionActive else { return }
        switch newPhase {
        case .background:
            isScannerPresented = false
            didDisconnectForBackground = (activeVerificationToken != nil) && !userDidCancelVerification
            teardownVerification(awaitingWakeup: false, stopScan: true)
        case .active:
            if didDisconnectForBackground, !userDidCancelVerification, activeVerificationToken == nil, let device = pairedDevice {
                didDisconnectForBackground = false
                startVerificationConnection(to: device)
            }
        default:
            break
        }
    }

    private func teardownVerification(
        awaitingWakeup: Bool,
        stopScan: Bool,
        respectRideSession: Bool = false
    ) {
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        stopTasks()
        verificationConnectionState = .disconnected
        isAwaitingWakeup = awaitingWakeup
        verificationGearState = nil

        let keepSessionAlive = respectRideSession && isRidingSessionActive
        let service = di2Service
        Task {
            if stopScan { await service.stopScanning() }
            if !keepSessionAlive {
                await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
            }
        }
    }

    private func stopTasks() {
        verificationTask?.cancel(); verificationTask = nil
        wakeupTimeoutTask?.cancel(); wakeupTimeoutTask = nil
    }
}

// MARK: - 独立子页：「左握把按键」6 槽位映射

private struct Di2LeftHoodButtonsSettingsView: View {
    @Environment(RideSettingsStore.self) private var settingsStore
    private let pressOrder: [Di2PressType] = [.single, .double, .long]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                speedModeSection
                channelSection(.ch1)
                channelSection(.ch2)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .navigationTitle("左握把按键")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
    }

    private var speedModeSection: some View {
        let currentMode = settingsStore.settings.di2SpeedAnnouncementMode
        return VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: "实时播报")
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("播报速度")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                    Spacer(minLength: 8)
                    Menu {
                        ForEach(Di2SpeedAnnouncementMode.allCases) { option in
                            Button {
                                HapticFeedback.selection()
                                settingsStore.settings.di2SpeedAnnouncementMode = option
                            } label: {
                                if option == currentMode {
                                    Label(option.displayName, systemImage: "checkmark")
                                } else {
                                    Text(option.displayName)
                                }
                            }
                        }
                    } label: {
                        DeviceMenuValueLabel(text: currentMode.displayName, isHighlighted: true)
                    }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
            }
            .veloCardChrome(cornerRadius: 20)
        }
    }

    private func channelSection(_ channel: Di2Channel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            DeviceSectionEyebrow(title: channel.leftHoodTitle)
            VStack(spacing: 0) {
                ForEach(Array(pressOrder.enumerated()), id: \.element.id) { index, pressType in
                    if index > 0 {
                        HairlineDivider(axis: .horizontal).padding(.leading, 16)
                    }
                    let currentAction = settingsStore.settings.di2ActionMap.action(for: channel, pressType: pressType)
                    HStack(spacing: 12) {
                        Text(pressType.displayName)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(VeloPalette.primaryText)
                        Spacer(minLength: 8)
                        Menu {
                            ForEach(Di2Action.allCases) { option in
                                Button {
                                    HapticFeedback.selection()
                                    settingsStore.settings.di2ActionMap.setAction(option, for: channel, pressType: pressType)
                                } label: {
                                    if option == currentAction {
                                        Label(option.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(option.displayName)
                                    }
                                }
                            }
                        } label: {
                            DeviceMenuValueLabel(text: currentAction.displayName, isHighlighted: currentAction != .none)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                }
            }
            .veloCardChrome(cornerRadius: 20)
        }
    }
}

// MARK: - 通用 BLE 扫描选择弹窗与共享 UI 组件

private struct ScannedBLEDeviceItem: Identifiable, Sendable {
    let peripheralUUID: String
    let name: String
    let normalizedRSSI: Int
    var id: String { peripheralUUID }
}

private struct BLEDeviceScannerSheet: View {
    let title: String
    let boundPeripheralUUID: String?
    let isDisabled: Bool
    let startScanning: () async -> AsyncStream<[ScannedBLEDeviceItem]>
    let stopScanning: () async -> Void
    let isBluetoothUnavailable: () async -> Bool
    let onSelect: (ScannedBLEDeviceItem) -> Void

    @State private var isScanning = false
    @State private var bluetoothOff = false
    @State private var items: [ScannedBLEDeviceItem] = []
    @State private var scanTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title)
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(VeloPalette.primaryText)
                Spacer()
                if isScanning {
                    ProgressView().scaleEffect(0.85).tint(VeloPalette.cyclingOrange)
                } else {
                    Button("重新扫描") {
                        HapticFeedback.light()
                        beginScan()
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeloPalette.cyclingOrange)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)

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
                            Button {
                                HapticFeedback.medium()
                                endScan()
                                onSelect(item)
                            } label: {
                                HStack(spacing: 12) {
                                    Text(item.name)
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(VeloPalette.primaryText)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 8)
                                    if boundPeripheralUUID == item.peripheralUUID {
                                        Text("已绑定")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(VeloPalette.cyclingOrange)
                                    } else {
                                        DeviceSignalBarsIndicator(normalizedRSSI: item.normalizedRSSI)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 52)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                            .disabled(isDisabled)
                        }
                    }
                }
                .veloCardChrome(cornerRadius: 20)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 16)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .task { beginScan() }
        .onDisappear { endScan() }
    }

    private func beginScan() {
        guard !isDisabled else { return }
        bluetoothOff = false
        isScanning = true
        items = []
        scanTask?.cancel()
        scanTask = Task { @MainActor in
            let stream = await startScanning()
            for await list in stream {
                guard !Task.isCancelled else { break }
                items = list
                if !list.isEmpty { bluetoothOff = false }
            }
            if !Task.isCancelled {
                isScanning = false
                if await isBluetoothUnavailable() { bluetoothOff = true }
            }
        }
    }

    private func endScan() {
        isScanning = false
        scanTask?.cancel()
        scanTask = nil
        Task { await stopScanning() }
    }
}

private struct DeviceBadgeStyle {
    let label: String
    let showsSpinner: Bool
    let dotColor: Color
    let textColor: Color

    static func cadence(_ badge: CadenceSettingsBadgeState) -> DeviceBadgeStyle {
        switch badge {
        case .connected: .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.statusGreen, textColor: VeloPalette.statusGreen)
        case .connecting, .scanning: .init(label: badge.label, showsSpinner: true, dotColor: VeloPalette.cyclingOrange, textColor: VeloPalette.cyclingOrange)
        case .wrongModeSpeedOnly, .bluetoothUnavailable: .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.statusAmber, textColor: VeloPalette.statusAmber)
        case .awaitingWakeup, .disconnected: .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.secondaryText.opacity(0.45), textColor: VeloPalette.secondaryText)
        }
    }

    static func di2(_ badge: Di2SettingsBadgeState) -> DeviceBadgeStyle {
        switch badge {
        case .connected: .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.statusGreen, textColor: VeloPalette.statusGreen)
        case .connecting, .scanning: .init(label: badge.label, showsSpinner: true, dotColor: VeloPalette.cyclingOrange, textColor: VeloPalette.cyclingOrange)
        case .bluetoothUnavailable: .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.statusAmber, textColor: VeloPalette.statusAmber)
        case .awaitingWakeup, .disconnected: .init(label: badge.label, showsSpinner: false, dotColor: VeloPalette.secondaryText.opacity(0.45), textColor: VeloPalette.secondaryText)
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

private struct DeviceOverviewNavigationRow: View {
    let title: String
    let subtitle: String?
    let style: DeviceBadgeStyle

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 8)
            DeviceStatusBadgeView(style: style)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, subtitle == nil ? 0 : 12)
        .frame(minHeight: 54)
        .veloCardChrome(cornerRadius: 20)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct DeviceAddRowCard: View {
    let title: String
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        let color = disabled ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.cyclingOrange
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(color)
                Spacer()
                Image(systemName: "plus").font(.system(size: 14, weight: .semibold)).foregroundStyle(color)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 54)
            .veloCardChrome(cornerRadius: 20)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
        .disabled(disabled)
    }
}

private struct DeviceMetricCardHeader: View {
    let name: String
    let style: DeviceBadgeStyle

    var body: some View {
        HStack(spacing: 12) {
            Text(name)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            DeviceStatusBadgeView(style: style)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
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
                    .foregroundStyle(VeloPalette.statusAmber)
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

    /// 精确展示上次同步时钟时间，彻底避免误导性的「刚刚」缓存字样。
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

private struct DeviceMenuValueLabel: View {
    let text: String
    let isHighlighted: Bool

    var body: some View {
        HStack(spacing: 5) {
            Text(text)
                .font(.system(size: 14, weight: isHighlighted ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(isHighlighted ? VeloPalette.cyclingOrange : VeloPalette.secondaryText)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

private struct DeviceActionGroupCard: View {
    let isRidingSessionActive: Bool
    let isConnecting: Bool
    let onToggleConnection: () -> Void
    let onReplaceDevice: () -> Void
    let onRemoveDevice: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if !isRidingSessionActive {
                actionRow(
                    title: isConnecting ? "取消连接" : "重新连接",
                    color: isConnecting ? VeloPalette.secondaryText : VeloPalette.cyclingOrange,
                    action: onToggleConnection
                )
                HairlineDivider(axis: .horizontal).padding(.leading, 16)
                actionRow(title: "更换设备", color: VeloPalette.primaryText, action: onReplaceDevice)
                HairlineDivider(axis: .horizontal).padding(.leading, 16)
            }
            actionRow(
                title: "移除设备",
                color: isRidingSessionActive ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.destructiveRed,
                disabled: isRidingSessionActive,
                action: onRemoveDevice
            )
        }
        .veloCardChrome(cornerRadius: 20)
    }

    private func actionRow(title: String, color: Color, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(color)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
        .disabled(disabled)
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

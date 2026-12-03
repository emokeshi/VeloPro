//
//  ExternalDevicesSettingsView.swift
//  VeloPro
//
//  三合一极简「外接设备」中心（心率来源 + BLE 踏频传感器 + Shimano Di2 电子变速）：
//  - 严格遵循 VeloPro 石膏纸白 #F4F3EE / 哑光碳黑 #0B0B0D + 唯一品牌橙 #FC4C02 极简克制美学；
//  - 已绑定态 8 秒休眠超时自动转为「待唤醒」，杜绝无限转圈；
//  - 双层 BLE 防漏电守卫：非骑行态退后台与离页立即物理断连停扫，骑行进行中绝不误断骑行连接。
//

import Foundation
import SwiftData
import SwiftUI

// MARK: - 顶部状态标签纯逻辑解析器（保留供集成测试复用）

/// 踏频传感器顶部状态标签解析器。
nonisolated enum CadenceSettingsBadgeState: Equatable, Sendable {
    case connected
    case connecting
    case awaitingWakeup
    case disconnected
    case wrongModeSpeedOnly
    case bluetoothUnavailable
    case scanning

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

    var showsSpinner: Bool {
        self == .connecting || self == .scanning
    }

    static func resolve(
        connectionState: CadenceSensorConnectionState,
        isAwaitingWakeup: Bool,
        isRidingSessionActive: Bool
    ) -> CadenceSettingsBadgeState {
        switch connectionState {
        case .connected:
            return .connected
        case .connecting:
            if !isRidingSessionActive && isAwaitingWakeup {
                return .awaitingWakeup
            }
            return .connecting
        case .scanning:
            return .scanning
        case .wrongModeSpeedOnly:
            return .wrongModeSpeedOnly
        case .bluetoothUnavailable:
            return .bluetoothUnavailable
        case .disconnected:
            return isRidingSessionActive ? .disconnected : .awaitingWakeup
        }
    }
}

/// 电子变速顶部状态标签解析器。
nonisolated enum Di2SettingsBadgeState: Equatable, Sendable {
    case connected
    case connecting
    case awaitingWakeup
    case disconnected
    case bluetoothUnavailable
    case scanning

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

    var showsSpinner: Bool {
        self == .connecting || self == .scanning
    }

    static func resolve(
        connectionState: Di2ConnectionState,
        isAwaitingWakeup: Bool,
        isRidingSessionActive: Bool
    ) -> Di2SettingsBadgeState {
        switch connectionState {
        case .connected:
            return .connected
        case .connecting:
            if !isRidingSessionActive && isAwaitingWakeup {
                return .awaitingWakeup
            }
            return .connecting
        case .scanning:
            return .scanning
        case .bluetoothUnavailable:
            return .bluetoothUnavailable
        case .disconnected:
            return isRidingSessionActive ? .disconnected : .awaitingWakeup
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
                parts.append("电变 \(di2Battery)%")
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
        static let maxRange: ClosedRange<Int> = HeartRateBaselineCalibrator.minPhysiologicalMaxHeartRate...HeartRateBaselineCalibrator.maxPhysiologicalMaxHeartRate
        static let restingRange: ClosedRange<Int> = HeartRateBaselineCalibrator.minValidRestingHeartRate...HeartRateBaselineCalibrator.maxValidRestingHeartRate
    }

    private var hasManualHeartRateLock: Bool {
        settingsStore.settings.isMaxHeartRateLockedManually
            || settingsStore.settings.isRestingHeartRateLockedManually
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("最大心率")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                    Text(settingsStore.settings.isMaxHeartRateLockedManually ? "手动锁定" : "自动校准")
                        .font(.system(size: 12, weight: .medium))
                        .tracking(0.4)
                        .foregroundStyle(
                            settingsStore.settings.isMaxHeartRateLockedManually
                                ? VeloPalette.cyclingOrange
                                : VeloPalette.secondaryText
                        )
                }

                Spacer(minLength: 8)

                VeloMetricValueText(
                    value: "\(settingsStore.settings.maxHeartRate)",
                    unit: "bpm",
                    valueFontSize: 20,
                    valueWeight: .bold,
                    unitFontSize: 12,
                    unitWeight: .medium,
                    unitSpacing: 2
                )

                Stepper(
                    "",
                    value: maxHeartRateBinding,
                    in: HeartRateLimits.maxRange,
                    step: 1
                )
                .labelsHidden()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            HairlineDivider(axis: .horizontal)
                .padding(.leading, 16)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("静息心率")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                    Text(settingsStore.settings.isRestingHeartRateLockedManually ? "手动锁定" : "自动校准")
                        .font(.system(size: 12, weight: .medium))
                        .tracking(0.4)
                        .foregroundStyle(
                            settingsStore.settings.isRestingHeartRateLockedManually
                                ? VeloPalette.cyclingOrange
                                : VeloPalette.secondaryText
                        )
                }

                Spacer(minLength: 8)

                VeloMetricValueText(
                    value: "\(settingsStore.settings.restingHeartRate)",
                    unit: "bpm",
                    valueFontSize: 20,
                    valueWeight: .bold,
                    unitFontSize: 12,
                    unitWeight: .medium,
                    unitSpacing: 2
                )

                Stepper(
                    "",
                    value: restingHeartRateBinding,
                    in: HeartRateLimits.restingRange,
                    step: 1
                )
                .labelsHidden()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if hasManualHeartRateLock {
                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                Button {
                    restoreAutomaticHeartRateCalibration()
                } label: {
                    HStack {
                        Text("恢复自动校准")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(VeloPalette.cyclingOrange)

                        Spacer()

                        if isResettingHeartRateCalibration {
                            ProgressView()
                                .tint(VeloPalette.cyclingOrange)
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

    private var maxHeartRateBinding: Binding<Int> {
        Binding(
            get: { min(max(settingsStore.settings.maxHeartRate, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound) },
            set: { newValue in
                let clamped = min(max(newValue, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound)
                var updated = settingsStore.settings
                updated.maxHeartRate = clamped
                updated.isMaxHeartRateLockedManually = true
                if updated.restingHeartRate >= clamped - 10 {
                    updated.restingHeartRate = max(HeartRateLimits.restingRange.lowerBound, clamped - 15)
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
                updated.restingHeartRate = min(clamped, max(HeartRateLimits.restingRange.lowerBound, updated.maxHeartRate - 15))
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
            _ = await settingsStore.runHistoricalHeartRateCalibrationIfNeeded(
                modelContext: modelContext,
                force: true
            )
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

    private var sourceStatusDisplay: (label: String, dotColor: Color, textColor: Color) {
        if sessionManager.liveState.heartRateSignalStatus == .active {
            return ("已连接", VeloPalette.statusGreen, VeloPalette.statusGreen)
        }
        if isHeartRateAuthorized {
            return ("已就绪", VeloPalette.cyclingOrange, VeloPalette.cyclingOrange)
        }
        return ("未授权", VeloPalette.secondaryText.opacity(0.45), VeloPalette.secondaryText)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("心率来源")
                        .font(.system(size: 13, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(VeloPalette.secondaryText)
                        .padding(.horizontal, 4)

                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            Text("Apple 健康")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(VeloPalette.primaryText)

                            Spacer(minLength: 8)

                            let status = sourceStatusDisplay
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(status.dotColor)
                                    .frame(width: 7, height: 7)

                                Text(status.label)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(status.textColor)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 52)

                        if !isHeartRateAuthorized {
                            HairlineDivider(axis: .horizontal)
                                .padding(.leading, 16)

                            Button {
                                requestHealthAuthorization()
                            } label: {
                                HStack {
                                    Text("授权访问")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(VeloPalette.cyclingOrange)

                                    Spacer()

                                    if isRequestingAuthorization {
                                        ProgressView()
                                            .scaleEffect(0.8)
                                            .tint(VeloPalette.cyclingOrange)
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
                    Text("心率基准")
                        .font(.system(size: 13, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(VeloPalette.secondaryText)
                        .padding(.horizontal, 4)

                    HeartRateBaselineSectionCard(healthKitService: healthKitService)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("心率区间")
                        .font(.system(size: 13, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(VeloPalette.secondaryText)
                        .padding(.horizontal, 4)

                    VStack(spacing: 0) {
                        ForEach(Array(HeartRateZone.allCases.enumerated()), id: \.element.id) { index, zone in
                            if index > 0 {
                                HairlineDivider(axis: .horizontal)
                                    .padding(.leading, 16)
                            }

                            HStack(spacing: 10) {
                                Circle()
                                    .fill(VeloPalette.heartRateZoneColor(zone))
                                    .frame(width: 8, height: 8)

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
        .navigationTitle("心率基准")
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
            let authorized: Bool = if granted {
                true
            } else {
                await service.isWorkoutAuthorized()
            }
            isHeartRateAuthorized = authorized
            if authorized {
                let profile = await service.fetchBodyProfile()
                settingsStore.applyHealthKitBodyProfile(profile)
                await service.prewarmAndCleanupOrphanedSessions()
            }
        }
    }
}

// MARK: - 统一「外接设备」中心

struct ExternalDevicesSettingsView: View {
    private static let wakeupTimeoutSeconds: Duration = .seconds(8)
    private static let previewFeedbackThrottleSeconds: TimeInterval = 1.5

    private enum ActiveScannerKind: String, Identifiable {
        case cadence
        case di2

        var id: String { rawValue }
    }

    private enum RemoveTargetKind: String, Identifiable {
        case cadence
        case di2

        var id: String { rawValue }
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    private let cadenceService: any CadenceSensorServiceProtocol
    private let di2Service: any Di2ControllerServiceProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol
    private let healthKitService: HealthKitWorkoutService

    // 心率授权状态
    @State private var isHeartRateAuthorized = false

    // 扫描弹窗状态
    @State private var activeScannerKind: ActiveScannerKind?
    @State private var removeAlertTarget: RemoveTargetKind?

    // 踏频传感器验证态
    @State private var isScanningCadence = false
    @State private var isCadenceScanBluetoothUnavailable = false
    @State private var discoveredCadenceSensors: [DiscoveredCadenceSensor] = []
    @State private var cadenceVerificationConnectionState: CadenceSensorConnectionState = .disconnected
    @State private var activeCadenceVerificationToken: UUID?
    @State private var isCadenceAwaitingWakeup = false
    @State private var userDidCancelCadenceVerification = false
    @State private var didDisconnectCadenceForBackground = false
    @State private var verificationCadence: Int?
    @State private var verificationCadenceBatteryLevel: Int?
    @State private var cadenceVerificationProcessor = CadenceMetricsProcessor()
    @State private var hasReceivedVerificationCrankPacket = false
    @State private var cadenceScanTask: Task<Void, Never>?
    @State private var cadenceVerificationTask: Task<Void, Never>?
    @State private var cadenceCoastingTickTask: Task<Void, Never>?
    @State private var cadenceWakeupTimeoutTask: Task<Void, Never>?

    // 电变验证与折叠状态
    @State private var isScanningDi2 = false
    @State private var isDi2ScanBluetoothUnavailable = false
    @State private var discoveredDi2Devices: [DiscoveredDi2Device] = []
    @State private var di2VerificationConnectionState: Di2ConnectionState = .disconnected
    @State private var activeDi2VerificationToken: UUID?
    @State private var isDi2AwaitingWakeup = false
    @State private var userDidCancelDi2Verification = false
    @State private var didDisconnectDi2ForBackground = false
    @State private var verificationDi2BatteryLevel: Int?
    @State private var verificationDi2GearState: Di2GearState?
    @State private var verificationLastDi2ButtonEvent: Di2ButtonEvent?
    @State private var lastDi2PreviewFeedbackDate: Date?
    @State private var isDrivetrainExpanded = false
    @State private var di2ScanTask: Task<Void, Never>?
    @State private var di2VerificationTask: Task<Void, Never>?
    @State private var di2WakeupTimeoutTask: Task<Void, Never>?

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

    private var pairedCadence: CadenceSensorBinding? {
        settingsStore.settings.pairedCadenceSensor
    }

    private var pairedDi2: Di2DeviceBinding? {
        settingsStore.settings.pairedDi2Device
    }

    private var isRidingSessionActive: Bool {
        sessionManager.liveState.state.isActiveSession
    }

    // MARK: - 踏频派生显示

    private var activeCadenceConnectionState: CadenceSensorConnectionState {
        isRidingSessionActive ? sessionManager.liveState.cadenceConnectionState : cadenceVerificationConnectionState
    }

    private var cadenceBadgeState: CadenceSettingsBadgeState {
        CadenceSettingsBadgeState.resolve(
            connectionState: activeCadenceConnectionState,
            isAwaitingWakeup: isCadenceAwaitingWakeup,
            isRidingSessionActive: isRidingSessionActive
        )
    }

    private var displayedCadence: Int? {
        isRidingSessionActive ? sessionManager.liveState.currentCadence : verificationCadence
    }

    private var displayedCadenceBatteryLevel: Int? {
        if isRidingSessionActive {
            return sessionManager.liveState.cadenceBatteryLevel ?? pairedCadence?.lastBatteryLevel
        }
        return verificationCadenceBatteryLevel ?? pairedCadence?.lastBatteryLevel
    }

    // MARK: - 电变派生显示

    private var activeDi2ConnectionState: Di2ConnectionState {
        isRidingSessionActive ? sessionManager.liveState.di2ConnectionState : di2VerificationConnectionState
    }

    private var di2BadgeState: Di2SettingsBadgeState {
        Di2SettingsBadgeState.resolve(
            connectionState: activeDi2ConnectionState,
            isAwaitingWakeup: isDi2AwaitingWakeup,
            isRidingSessionActive: isRidingSessionActive
        )
    }

    private var displayedDi2BatteryLevel: Int? {
        if isRidingSessionActive {
            return sessionManager.liveState.di2BatteryLevel ?? pairedDi2?.lastBatteryLevel
        }
        return verificationDi2BatteryLevel ?? pairedDi2?.lastBatteryLevel
    }

    private var displayedDi2GearState: Di2GearState? {
        guard activeDi2ConnectionState == .connected else { return nil }
        return isRidingSessionActive ? sessionManager.liveState.currentDi2Gear : verificationDi2GearState
    }

    private var displayedResolvedGear: Di2ResolvedGear? {
        guard let gear = displayedDi2GearState else { return nil }
        return settingsStore.settings.di2DrivetrainConfig.resolveGear(
            frontIndex: gear.frontGearIndex,
            rearIndex: gear.rearGearIndex
        )
    }

    private var displayedLastDi2ButtonEvent: Di2ButtonEvent? {
        isRidingSessionActive ? sessionManager.liveState.lastDi2ButtonEvent : verificationLastDi2ButtonEvent
    }

    // MARK: - Body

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
            if !isRidingSessionActive, scenePhase == .active {
                if let sensor = pairedCadence {
                    startCadenceVerificationConnection(to: sensor)
                }
                if let device = pairedDi2 {
                    startDi2VerificationConnection(to: device)
                }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(to: newPhase)
        }
        .onDisappear {
            cleanupOnDisappear()
        }
        .sheet(item: $activeScannerKind) { kind in
            scannerSheet(for: kind)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .presentationBackground(VeloPalette.canvas)
        }
        .alert(
            removeAlertTarget == .cadence ? "移除踏频传感器" : "移除电子变速",
            isPresented: Binding(
                get: { removeAlertTarget != nil },
                set: { if !$0 { removeAlertTarget = nil } }
            )
        ) {
            Button("取消", role: .cancel) {
                removeAlertTarget = nil
            }
            Button("移除", role: .destructive) {
                let target = removeAlertTarget
                removeAlertTarget = nil
                if target == .cadence {
                    unbindPairedCadence()
                } else if target == .di2 {
                    unbindPairedDi2()
                }
            }
        }
    }

    // MARK: - 区块 1：心率

    private var heartRateSection: some View {
        let status: (label: String, dot: Color, text: Color) = {
            if sessionManager.liveState.heartRateSignalStatus == .active {
                return ("已连接", VeloPalette.statusGreen, VeloPalette.statusGreen)
            }
            if isHeartRateAuthorized {
                return ("已就绪", VeloPalette.cyclingOrange, VeloPalette.cyclingOrange)
            }
            return ("未授权", VeloPalette.secondaryText.opacity(0.45), VeloPalette.secondaryText)
        }()

        return VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("心率")

            NavigationLink {
                HeartRateBaselineSettingsView(
                    healthKitService: healthKitService,
                    isHeartRateAuthorized: $isHeartRateAuthorized
                )
            } label: {
                HStack(spacing: 12) {
                    Text("Apple 健康")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        Circle()
                            .fill(status.dot)
                            .frame(width: 7, height: 7)

                        Text(status.label)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(status.text)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .veloCardChrome(cornerRadius: 20)
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
        }
    }

    // MARK: - 区块 2：踏频传感器

    private var cadenceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("踏频传感器")

            if let sensor = pairedCadence {
                pairedCadenceCard(sensor)
            } else {
                addDeviceRowCard(
                    title: "添加踏频传感器",
                    disabled: isRidingSessionActive
                ) {
                    HapticFeedback.light()
                    activeScannerKind = .cadence
                }
            }
        }
    }

    private func pairedCadenceCard(_ sensor: CadenceSensorBinding) -> some View {
        let badge = cadenceBadgeState
        let style = cadenceBadgeStyle(for: badge)

        return VStack(spacing: 0) {
            deviceCardHeader(
                name: sensor.name,
                badgeLabel: badge.label,
                showsSpinner: badge.showsSpinner,
                dotColor: style.dotColor,
                textColor: style.textColor
            )

            if activeCadenceConnectionState == .wrongModeSpeedOnly {
                inlineWarningRow(icon: "exclamationmark.triangle", message: "当前为速度模式，请切换为踏频模式", tint: VeloPalette.statusAmber)
            } else if activeCadenceConnectionState == .bluetoothUnavailable {
                inlineWarningRow(icon: "exclamationmark.circle", message: "请在系统设置中开启蓝牙", tint: VeloPalette.secondaryText)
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
                        valueColor: displayedCadence == nil
                            ? VeloPalette.secondaryText.opacity(0.6)
                            : VeloPalette.primaryText,
                        unitSpacing: 3
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)

                HairlineDivider(axis: .vertical)
                    .padding(.vertical, 14)

                batteryColumn(
                    level: displayedCadenceBatteryLevel,
                    updatedAt: sensor.lastBatteryUpdatedAt,
                    lowThreshold: 15
                )
            }

            HairlineDivider(axis: .horizontal)

            if !isRidingSessionActive {
                let isActivelyConnecting = (badge == .connecting)
                cardActionRow(
                    title: isActivelyConnecting ? "取消连接" : "重新连接",
                    color: isActivelyConnecting ? VeloPalette.secondaryText : VeloPalette.cyclingOrange
                ) {
                    HapticFeedback.light()
                    if isActivelyConnecting {
                        cancelCadenceVerificationConnection()
                    } else {
                        startCadenceVerificationConnection(to: sensor)
                    }
                }

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                cardActionRow(
                    title: "更换传感器",
                    color: VeloPalette.primaryText
                ) {
                    HapticFeedback.light()
                    activeScannerKind = .cadence
                }

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)
            }

            cardActionRow(
                title: "移除",
                color: isRidingSessionActive ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.destructiveRed,
                disabled: isRidingSessionActive
            ) {
                HapticFeedback.light()
                removeAlertTarget = .cadence
            }
        }
        .veloCardChrome(cornerRadius: 20)
    }

    // MARK: - 区块 3：电子变速

    private var di2Section: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("电子变速")

            if let device = pairedDi2 {
                pairedDi2Card(device)
                di2LeftHoodButtonsCard
            } else {
                addDeviceRowCard(
                    title: "添加电变",
                    disabled: isRidingSessionActive
                ) {
                    HapticFeedback.light()
                    activeScannerKind = .di2
                }
            }
        }
    }

    private func pairedDi2Card(_ device: Di2DeviceBinding) -> some View {
        let badge = di2BadgeState
        let style = di2BadgeStyle(for: badge)
        let config = settingsStore.settings.di2DrivetrainConfig

        return VStack(spacing: 0) {
            deviceCardHeader(
                name: device.name,
                badgeLabel: badge.label,
                showsSpinner: badge.showsSpinner,
                dotColor: style.dotColor,
                textColor: style.textColor
            )

            if activeDi2ConnectionState == .bluetoothUnavailable {
                inlineWarningRow(icon: "exclamationmark.circle", message: "请在系统设置中开启蓝牙", tint: VeloPalette.secondaryText)
            }

            HairlineDivider(axis: .horizontal)

            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("档位")
                        .font(.system(size: 12, weight: .medium))
                        .tracking(0.6)
                        .foregroundStyle(VeloPalette.secondaryText)

                    if let gear = displayedDi2GearState, let resolved = displayedResolvedGear {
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
                    } else if let gear = displayedDi2GearState {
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

                HairlineDivider(axis: .vertical)
                    .padding(.vertical, 14)

                batteryColumn(
                    level: displayedDi2BatteryLevel,
                    updatedAt: device.lastBatteryUpdatedAt,
                    lowThreshold: 20
                )
            }

            HairlineDivider(axis: .horizontal)
                .padding(.leading, 16)

            HStack(spacing: 12) {
                Text("最近按键")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)

                Spacer(minLength: 8)

                Text(displayedLastDi2ButtonEvent?.displayText ?? "--")
                    .font(.system(size: 15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(
                        displayedLastDi2ButtonEvent == nil
                            ? VeloPalette.secondaryText.opacity(0.6)
                            : VeloPalette.primaryText
                    )
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 46)

            HairlineDivider(axis: .horizontal)
                .padding(.leading, 16)

            // 折叠行：传动齿比（默认折叠显示如 52T · 11-34T）
            Button {
                HapticFeedback.light()
                withAnimation(.easeInOut(duration: 0.2)) {
                    isDrivetrainExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text("传动齿比")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)

                    Spacer(minLength: 8)

                    Text("\(config.chainring.displayLabel) · \(config.cassettePreset.displayLabel)")
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.cyclingOrange)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                        .rotationEffect(.degrees(isDrivetrainExpanded ? 180 : 0))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))

            if isDrivetrainExpanded {
                drivetrainConfigRows(config: config)
            }

            HairlineDivider(axis: .horizontal)

            if !isRidingSessionActive {
                let isActivelyConnecting = (badge == .connecting)
                cardActionRow(
                    title: isActivelyConnecting ? "取消连接" : "重新连接",
                    color: isActivelyConnecting ? VeloPalette.secondaryText : VeloPalette.cyclingOrange
                ) {
                    HapticFeedback.light()
                    if isActivelyConnecting {
                        cancelDi2VerificationConnection()
                    } else {
                        startDi2VerificationConnection(to: device)
                    }
                }

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                cardActionRow(
                    title: "更换设备",
                    color: VeloPalette.primaryText
                ) {
                    HapticFeedback.light()
                    activeScannerKind = .di2
                }

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)
            }

            cardActionRow(
                title: "移除",
                color: isRidingSessionActive ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.destructiveRed,
                disabled: isRidingSessionActive
            ) {
                HapticFeedback.light()
                removeAlertTarget = .di2
            }
        }
        .veloCardChrome(cornerRadius: 20)
    }

    @ViewBuilder
    private func drivetrainConfigRows(config: Di2DrivetrainConfig) -> some View {
        let isSingle = config.chainring.isSingle1x

        HairlineDivider(axis: .horizontal)
            .padding(.leading, 16)

        HStack(spacing: 12) {
            Text("牙盘类型")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)

            Spacer(minLength: 8)

            Picker(
                "牙盘类型",
                selection: Binding(
                    get: { isSingle },
                    set: { selectSingle in
                        HapticFeedback.selection()
                        var updated = settingsStore.settings.di2DrivetrainConfig
                        if selectSingle {
                            if !updated.chainring.isSingle1x {
                                updated.chainring = .default1x
                            }
                        } else {
                            if updated.chainring.isSingle1x {
                                updated.chainring = .default2x
                            }
                        }
                        settingsStore.settings.di2DrivetrainConfig = updated
                    }
                )
            ) {
                Text("单盘 1x").tag(true)
                Text("双盘 2x").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 156)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)

        HairlineDivider(axis: .horizontal)
            .padding(.leading, 16)

        switch config.chainring {
        case .single1x(let teeth):
            let currentTeeth = Di2ChainringConfig.clampedSingleTeeth(teeth)
            let minTeeth = Di2ChainringConfig.single1xTeethRange.lowerBound
            let maxTeeth = Di2ChainringConfig.single1xTeethRange.upperBound

            HStack(spacing: 12) {
                Text("牙盘齿数")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)

                Spacer(minLength: 8)

                HStack(spacing: 10) {
                    Button {
                        guard currentTeeth > minTeeth else { return }
                        HapticFeedback.selection()
                        var updated = settingsStore.settings.di2DrivetrainConfig
                        updated.chainring = .single1x(teeth: currentTeeth - 1)
                        settingsStore.settings.di2DrivetrainConfig = updated
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(
                                currentTeeth > minTeeth
                                    ? VeloPalette.primaryText
                                    : VeloPalette.secondaryText.opacity(0.35)
                            )
                            .frame(width: 30, height: 30)
                            .background(VeloPalette.secondaryControlFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(currentTeeth <= minTeeth)
                    .accessibilityLabel("减少牙盘齿数")

                    Menu {
                        ForEach(Array(Di2ChainringConfig.single1xTeethRange), id: \.self) { option in
                            Button {
                                HapticFeedback.selection()
                                var updated = settingsStore.settings.di2DrivetrainConfig
                                updated.chainring = .single1x(teeth: option)
                                settingsStore.settings.di2DrivetrainConfig = updated
                            } label: {
                                if option == currentTeeth {
                                    Label("\(option)T", systemImage: "checkmark")
                                } else {
                                    Text("\(option)T")
                                }
                            }
                        }
                    } label: {
                        Text("\(currentTeeth)T")
                            .font(.system(size: 15, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(VeloPalette.cyclingOrange)
                            .frame(minWidth: 44, alignment: .center)
                    }

                    Button {
                        guard currentTeeth < maxTeeth else { return }
                        HapticFeedback.selection()
                        var updated = settingsStore.settings.di2DrivetrainConfig
                        updated.chainring = .single1x(teeth: currentTeeth + 1)
                        settingsStore.settings.di2DrivetrainConfig = updated
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(
                                currentTeeth < maxTeeth
                                    ? VeloPalette.primaryText
                                    : VeloPalette.secondaryText.opacity(0.35)
                            )
                            .frame(width: 30, height: 30)
                            .background(VeloPalette.secondaryControlFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(currentTeeth >= maxTeeth)
                    .accessibilityLabel("增加牙盘齿数")
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)

        case .double2x:
            HStack(spacing: 12) {
                Text("牙盘规格")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)

                Spacer(minLength: 8)

                Menu {
                    ForEach(Di2ChainringConfig.double2xPresets) { preset in
                        Button {
                            HapticFeedback.selection()
                            var updated = settingsStore.settings.di2DrivetrainConfig
                            updated.chainring = preset.config
                            settingsStore.settings.di2DrivetrainConfig = updated
                        } label: {
                            if config.chainring == preset.config {
                                Label(preset.displayLabel, systemImage: "checkmark")
                            } else {
                                Text(preset.displayLabel)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(config.chainring.displayLabel)
                            .font(.system(size: 14, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(VeloPalette.cyclingOrange)

                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
        }

        HairlineDivider(axis: .horizontal)
            .padding(.leading, 16)

        HStack(spacing: 12) {
            Text("飞轮")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)

            Spacer(minLength: 8)

            Menu {
                ForEach(Di2CassettePreset.allCases) { preset in
                    Button {
                        HapticFeedback.selection()
                        var updated = settingsStore.settings.di2DrivetrainConfig
                        updated.cassettePreset = preset
                        settingsStore.settings.di2DrivetrainConfig = updated
                    } label: {
                        if config.cassettePreset == preset {
                            Label(preset.displayLabel, systemImage: "checkmark")
                        } else {
                            Text(preset.displayLabel)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(config.cassettePreset.displayLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.cyclingOrange)

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
    }

    private var di2LeftHoodButtonsCard: some View {
        let slots: [(channel: Di2Channel, pressType: Di2PressType)] = [
            (.ch1, .single),
            (.ch1, .double),
            (.ch1, .long),
            (.ch2, .single),
            (.ch2, .double),
            (.ch2, .long),
        ]

        return VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("左握把按键")
                .padding(.top, 6)

            VStack(spacing: 0) {
                ForEach(Array(slots.enumerated()), id: \.offset) { index, slot in
                    if index > 0 {
                        HairlineDivider(axis: .horizontal)
                            .padding(.leading, 16)
                    }
                    di2ActionMappingRow(channel: slot.channel, pressType: slot.pressType)
                }
            }
            .veloCardChrome(cornerRadius: 20)
        }
    }

    private func di2ActionMappingRow(channel: Di2Channel, pressType: Di2PressType) -> some View {
        let currentAction = settingsStore.settings.di2ActionMap.action(
            for: channel,
            pressType: pressType
        )

        return HStack(spacing: 12) {
            Text("\(channel.leftHoodTitle) · \(pressType.displayName)")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)

            Spacer(minLength: 8)

            Menu {
                ForEach(Di2Action.allCases) { option in
                    Button {
                        HapticFeedback.light()
                        var updatedMap = settingsStore.settings.di2ActionMap
                        updatedMap.setAction(option, for: channel, pressType: pressType)
                        settingsStore.settings.di2ActionMap = updatedMap
                    } label: {
                        if option == currentAction {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(option.displayName)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(currentAction.displayName)
                        .font(.system(size: 14, weight: currentAction == .none ? .regular : .semibold))
                        .foregroundStyle(
                            currentAction == .none
                                ? VeloPalette.secondaryText
                                : VeloPalette.cyclingOrange
                        )

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 46)
    }

    // MARK: - 紧凑扫描选择弹窗

    private func scannerSheet(for kind: ActiveScannerKind) -> some View {
        let isCadence = (kind == .cadence)
        let title = isCadence ? "添加踏频传感器" : "添加电变"
        let isScanning = isCadence ? isScanningCadence : isScanningDi2
        let isBluetoothOff = isCadence ? isCadenceScanBluetoothUnavailable : isDi2ScanBluetoothUnavailable

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                Text(title)
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(VeloPalette.primaryText)

                Spacer()

                if isScanning {
                    ProgressView()
                        .scaleEffect(0.85)
                        .tint(VeloPalette.cyclingOrange)
                } else {
                    Button("重新扫描") {
                        HapticFeedback.light()
                        if isCadence {
                            startCadenceScanning()
                        } else {
                            startDi2Scanning()
                        }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeloPalette.cyclingOrange)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)

            ScrollView {
                VStack(spacing: 0) {
                    if isCadence {
                        if discoveredCadenceSensors.isEmpty {
                            scannerPlaceholderRow(isScanning: isScanning, isBluetoothOff: isBluetoothOff)
                        } else {
                            ForEach(Array(discoveredCadenceSensors.enumerated()), id: \.element.id) { index, sensor in
                                if index > 0 {
                                    HairlineDivider(axis: .horizontal)
                                        .padding(.leading, 16)
                                }
                                discoveredDeviceRow(
                                    name: sensor.name,
                                    isBound: pairedCadence?.peripheralUUID == sensor.peripheralUUID,
                                    rssiBars: signalStrengthBars(for: CadenceDiscoveryFilter.normalizedRSSI(sensor.rssi))
                                ) {
                                    HapticFeedback.medium()
                                    pairAndConnectCadence(sensor)
                                    activeScannerKind = nil
                                }
                            }
                        }
                    } else {
                        if discoveredDi2Devices.isEmpty {
                            scannerPlaceholderRow(isScanning: isScanning, isBluetoothOff: isBluetoothOff)
                        } else {
                            ForEach(Array(discoveredDi2Devices.enumerated()), id: \.element.id) { index, device in
                                if index > 0 {
                                    HairlineDivider(axis: .horizontal)
                                        .padding(.leading, 16)
                                }
                                discoveredDeviceRow(
                                    name: device.name,
                                    isBound: pairedDi2?.peripheralUUID == device.peripheralUUID,
                                    rssiBars: signalStrengthBars(for: Di2DiscoveryFilter.normalizedRSSI(device.rssi))
                                ) {
                                    HapticFeedback.medium()
                                    pairAndConnectDi2(device)
                                    activeScannerKind = nil
                                }
                            }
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
        .task {
            if isCadence {
                startCadenceScanning()
            } else {
                startDi2Scanning()
            }
        }
        .onDisappear {
            if isCadence {
                stopCadenceScanning()
            } else {
                stopDi2Scanning()
            }
        }
    }

    @ViewBuilder
    private func scannerPlaceholderRow(isScanning: Bool, isBluetoothOff: Bool) -> some View {
        if isBluetoothOff {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeloPalette.statusAmber)

                Text("请在系统设置中开启蓝牙")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 54)
        } else {
            HStack {
                Text(isScanning ? "正在搜索附近设备…" : "未发现附近设备")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(VeloPalette.secondaryText)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 54)
        }
    }

    private func discoveredDeviceRow(
        name: String,
        isBound: Bool,
        rssiBars: Int,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(name)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                if isBound {
                    Text("已绑定")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.cyclingOrange)
                } else {
                    DeviceSignalBarsIndicator(level: rssiBars)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
        .disabled(isRidingSessionActive)
    }

    // MARK: - 共享卡片组件

    private func sectionEyebrow(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(VeloPalette.secondaryText)
            .padding(.horizontal, 4)
    }

    private func addDeviceRowCard(
        title: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(
                        disabled
                            ? VeloPalette.secondaryText.opacity(0.45)
                            : VeloPalette.cyclingOrange
                    )

                Spacer()

                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(
                        disabled
                            ? VeloPalette.secondaryText.opacity(0.45)
                            : VeloPalette.cyclingOrange
                    )
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 54)
            .veloCardChrome(cornerRadius: 20)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
        .disabled(disabled)
    }

    private func deviceCardHeader(
        name: String,
        badgeLabel: String,
        showsSpinner: Bool,
        dotColor: Color,
        textColor: Color
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(name)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if showsSpinner {
                    ProgressView()
                        .scaleEffect(0.78)
                        .tint(VeloPalette.cyclingOrange)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                }

                Text(badgeLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    private func inlineWarningRow(icon: String, message: String, tint: Color) -> some View {
        VStack(spacing: 0) {
            HairlineDivider(axis: .horizontal)
                .padding(.leading, 16)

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

    private func batteryColumn(level: Int?, updatedAt: Date?, lowThreshold: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("电量")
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
                valueColor: batteryValueColor(level, lowThreshold: lowThreshold),
                unitSpacing: 2
            )

            if let updatedLabel = batteryUpdatedText(for: updatedAt) {
                Text(updatedLabel)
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

    private func cardActionRow(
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
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
        .disabled(disabled)
    }

    // MARK: - 踏频 BLE 扫描、验证与防漏电

    private func startCadenceScanning() {
        guard !isRidingSessionActive else { return }
        stopCadenceVerificationTasks()
        activeCadenceVerificationToken = nil
        cadenceVerificationConnectionState = .disconnected
        isCadenceAwaitingWakeup = false
        verificationCadence = nil
        hasReceivedVerificationCrankPacket = false

        isCadenceScanBluetoothUnavailable = false
        isScanningCadence = true
        discoveredCadenceSensors = []

        let service = cadenceService
        cadenceScanTask?.cancel()
        cadenceScanTask = Task { @MainActor in
            let stream = await service.startScanning()
            for await list in stream {
                guard !Task.isCancelled else { break }
                discoveredCadenceSensors = list
                if !list.isEmpty {
                    isCadenceScanBluetoothUnavailable = false
                }
            }
            if !Task.isCancelled {
                isScanningCadence = false
                let currentState = await service.currentConnectionState()
                if currentState == .bluetoothUnavailable {
                    isCadenceScanBluetoothUnavailable = true
                }
            }
        }
    }

    private func stopCadenceScanning() {
        isScanningCadence = false
        cadenceScanTask?.cancel()
        cadenceScanTask = nil
        let service = cadenceService
        Task {
            await service.stopScanning()
        }
    }

    private func pairAndConnectCadence(_ discovered: DiscoveredCadenceSensor) {
        guard !isRidingSessionActive else { return }
        stopCadenceScanning()

        let existing = settingsStore.settings.pairedCadenceSensor
        let newBinding = CadenceSensorBinding(
            peripheralUUID: discovered.peripheralUUID,
            name: discovered.name,
            lastBatteryLevel: existing?.peripheralUUID == discovered.peripheralUUID ? existing?.lastBatteryLevel : nil,
            lastBatteryUpdatedAt: existing?.peripheralUUID == discovered.peripheralUUID ? existing?.lastBatteryUpdatedAt : nil
        )
        settingsStore.settings.pairedCadenceSensor = newBinding
        startCadenceVerificationConnection(to: newBinding)
    }

    private func startCadenceVerificationConnection(to sensor: CadenceSensorBinding) {
        guard !isRidingSessionActive else { return }
        stopCadenceVerificationTasks()

        let sessionToken = UUID()
        activeCadenceVerificationToken = sessionToken
        userDidCancelCadenceVerification = false
        didDisconnectCadenceForBackground = false
        cadenceVerificationConnectionState = .connecting
        isCadenceAwaitingWakeup = false
        verificationCadence = nil
        verificationCadenceBatteryLevel = sensor.lastBatteryLevel
        cadenceVerificationProcessor.reset()
        hasReceivedVerificationCrankPacket = false
        scheduleCadenceWakeupTimeout()

        let service = cadenceService
        let store = settingsStore
        let expectedUUID = sensor.peripheralUUID
        cadenceVerificationTask = Task { @MainActor in
            defer {
                cadenceCoastingTickTask?.cancel()
                cadenceCoastingTickTask = nil
                cadenceWakeupTimeoutTask?.cancel()
                cadenceWakeupTimeoutTask = nil
            }

            guard !Task.isCancelled else { return }

            await service.setBatteryLevelHandler { level, updatedAt in
                let clamped = min(100, max(0, level))
                Task { @MainActor in
                    guard var current = store.settings.pairedCadenceSensor,
                          current.peripheralUUID == expectedUUID else {
                        return
                    }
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
                startCadenceCoastingTickTask()
                for await sample in stream {
                    guard !Task.isCancelled else { break }
                    handleCadenceVerificationSample(sample, expectedUUID: expectedUUID)
                }
            } catch {
                if !Task.isCancelled {
                    cadenceVerificationConnectionState = .disconnected
                    isCadenceAwaitingWakeup = false
                    verificationCadence = nil
                }
            }
        }
    }

    private func cancelCadenceVerificationConnection() {
        guard !isRidingSessionActive else { return }
        userDidCancelCadenceVerification = true
        didDisconnectCadenceForBackground = false
        let tokenToDisconnect = activeCadenceVerificationToken
        activeCadenceVerificationToken = nil
        stopCadenceVerificationTasks()
        cadenceVerificationConnectionState = .disconnected
        isCadenceAwaitingWakeup = false
        verificationCadence = nil
        cadenceVerificationProcessor.reset()
        hasReceivedVerificationCrankPacket = false

        let service = cadenceService
        Task {
            await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
        }
    }

    private func scheduleCadenceWakeupTimeout() {
        cadenceWakeupTimeoutTask?.cancel()
        cadenceWakeupTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: Self.wakeupTimeoutSeconds)
            guard !Task.isCancelled else { return }
            if cadenceVerificationConnectionState == .connecting {
                isCadenceAwaitingWakeup = true
            }
        }
    }

    private func handleCadenceVerificationSample(
        _ sample: CadenceTelemetrySample,
        expectedUUID: String
    ) {
        cadenceVerificationConnectionState = sample.connectionState
        if let battery = sample.batteryLevel {
            persistCadenceBatteryLevel(battery, updatedAt: sample.timestamp, expectedUUID: expectedUUID)
        }

        switch sample.connectionState {
        case .connected:
            isCadenceAwaitingWakeup = false
            cadenceWakeupTimeoutTask?.cancel()
            cadenceWakeupTimeoutTask = nil
        case .connecting:
            cadenceVerificationProcessor.resetAnchorForResumeOrReconnect()
            verificationCadence = nil
            hasReceivedVerificationCrankPacket = false
            return
        case .wrongModeSpeedOnly, .bluetoothUnavailable, .disconnected, .scanning:
            isCadenceAwaitingWakeup = false
            cadenceWakeupTimeoutTask?.cancel()
            cadenceWakeupTimeoutTask = nil
            cadenceVerificationProcessor.resetAnchorForResumeOrReconnect()
            verificationCadence = nil
            hasReceivedVerificationCrankPacket = false
            return
        }

        if let crank = sample.crankMeasurement {
            hasReceivedVerificationCrankPacket = true
            let snapshot = cadenceVerificationProcessor.ingest(crank, at: sample.timestamp)
            verificationCadence = snapshot.currentCadence
        } else if !hasReceivedVerificationCrankPacket, let rpm = sample.currentCadence {
            verificationCadence = rpm
        }
    }

    private func startCadenceCoastingTickTask() {
        cadenceCoastingTickTask?.cancel()
        cadenceCoastingTickTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                guard cadenceVerificationConnectionState == .connected,
                      hasReceivedVerificationCrankPacket else {
                    continue
                }
                let snapshot = cadenceVerificationProcessor.tick(at: Date())
                verificationCadence = snapshot.currentCadence
            }
        }
    }

    private func persistCadenceBatteryLevel(
        _ level: Int,
        updatedAt: Date,
        expectedUUID: String
    ) {
        guard (0...100).contains(level) else { return }
        verificationCadenceBatteryLevel = level
        guard var current = settingsStore.settings.pairedCadenceSensor,
              current.peripheralUUID == expectedUUID else {
            return
        }
        let levelChanged = current.lastBatteryLevel != level
        let cooldownElapsed = current.lastBatteryUpdatedAt.map {
            updatedAt.timeIntervalSince($0) >= 60
        } ?? true
        if levelChanged || cooldownElapsed {
            current.lastBatteryLevel = level
            current.lastBatteryUpdatedAt = updatedAt
            settingsStore.settings.pairedCadenceSensor = current
        }
    }

    private func unbindPairedCadence() {
        guard !isRidingSessionActive else { return }
        userDidCancelCadenceVerification = false
        didDisconnectCadenceForBackground = false
        let tokenToDisconnect = activeCadenceVerificationToken
        activeCadenceVerificationToken = nil
        stopCadenceScanning()
        stopCadenceVerificationTasks()
        cadenceVerificationConnectionState = .disconnected
        isCadenceAwaitingWakeup = false
        verificationCadence = nil
        verificationCadenceBatteryLevel = nil
        hasReceivedVerificationCrankPacket = false
        settingsStore.settings.pairedCadenceSensor = nil

        let service = cadenceService
        Task {
            await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
        }
    }

    private func stopCadenceVerificationTasks() {
        cadenceVerificationTask?.cancel()
        cadenceVerificationTask = nil
        cadenceCoastingTickTask?.cancel()
        cadenceCoastingTickTask = nil
        cadenceWakeupTimeoutTask?.cancel()
        cadenceWakeupTimeoutTask = nil
    }

    // MARK: - 电变 BLE 扫描、验证与防漏电

    private func startDi2Scanning() {
        guard !isRidingSessionActive else { return }
        stopDi2VerificationTasks()
        activeDi2VerificationToken = nil
        di2VerificationConnectionState = .disconnected
        isDi2AwaitingWakeup = false
        verificationDi2GearState = nil
        verificationLastDi2ButtonEvent = nil

        isDi2ScanBluetoothUnavailable = false
        isScanningDi2 = true
        discoveredDi2Devices = []

        let service = di2Service
        di2ScanTask?.cancel()
        di2ScanTask = Task { @MainActor in
            let stream = await service.startScanning()
            for await list in stream {
                guard !Task.isCancelled else { break }
                discoveredDi2Devices = list
                if !list.isEmpty {
                    isDi2ScanBluetoothUnavailable = false
                }
            }
            if !Task.isCancelled {
                isScanningDi2 = false
                let currentState = await service.currentConnectionState()
                if currentState == .bluetoothUnavailable {
                    isDi2ScanBluetoothUnavailable = true
                }
            }
        }
    }

    private func stopDi2Scanning() {
        isScanningDi2 = false
        di2ScanTask?.cancel()
        di2ScanTask = nil
        let service = di2Service
        Task {
            await service.stopScanning()
        }
    }

    private func pairAndConnectDi2(_ discovered: DiscoveredDi2Device) {
        guard !isRidingSessionActive else { return }
        stopDi2Scanning()

        let existing = settingsStore.settings.pairedDi2Device
        let newBinding = Di2DeviceBinding(
            peripheralUUID: discovered.peripheralUUID,
            name: discovered.name,
            lastBatteryLevel: existing?.peripheralUUID == discovered.peripheralUUID ? existing?.lastBatteryLevel : nil,
            lastBatteryUpdatedAt: existing?.peripheralUUID == discovered.peripheralUUID ? existing?.lastBatteryUpdatedAt : nil
        )
        settingsStore.settings.pairedDi2Device = newBinding
        startDi2VerificationConnection(to: newBinding)
    }

    private func startDi2VerificationConnection(to device: Di2DeviceBinding) {
        guard !isRidingSessionActive else { return }
        stopDi2VerificationTasks()

        let sessionToken = UUID()
        activeDi2VerificationToken = sessionToken
        userDidCancelDi2Verification = false
        didDisconnectDi2ForBackground = false
        di2VerificationConnectionState = .connecting
        isDi2AwaitingWakeup = false
        verificationDi2BatteryLevel = device.lastBatteryLevel
        verificationDi2GearState = nil
        verificationLastDi2ButtonEvent = nil
        scheduleDi2WakeupTimeout()

        let service = di2Service
        let store = settingsStore
        let expectedUUID = device.peripheralUUID
        di2VerificationTask = Task { @MainActor in
            defer {
                di2WakeupTimeoutTask?.cancel()
                di2WakeupTimeoutTask = nil
            }

            guard !Task.isCancelled else { return }

            await service.setBatteryLevelHandler { level, updatedAt in
                let clamped = min(100, max(0, level))
                Task { @MainActor in
                    guard var current = store.settings.pairedDi2Device,
                          current.peripheralUUID == expectedUUID else {
                        return
                    }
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
                    handleDi2VerificationSample(sample, expectedUUID: expectedUUID)
                }
            } catch {
                if !Task.isCancelled {
                    di2VerificationConnectionState = .disconnected
                    isDi2AwaitingWakeup = false
                }
            }
        }
    }

    private func cancelDi2VerificationConnection() {
        guard !isRidingSessionActive else { return }
        userDidCancelDi2Verification = true
        didDisconnectDi2ForBackground = false
        let tokenToDisconnect = activeDi2VerificationToken
        activeDi2VerificationToken = nil
        stopDi2VerificationTasks()
        di2VerificationConnectionState = .disconnected
        isDi2AwaitingWakeup = false
        verificationDi2GearState = nil

        let service = di2Service
        Task {
            await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
        }
    }

    private func scheduleDi2WakeupTimeout() {
        di2WakeupTimeoutTask?.cancel()
        di2WakeupTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: Self.wakeupTimeoutSeconds)
            guard !Task.isCancelled else { return }
            if di2VerificationConnectionState == .connecting {
                isDi2AwaitingWakeup = true
            }
        }
    }

    private func handleDi2VerificationSample(
        _ sample: Di2TelemetrySample,
        expectedUUID: String
    ) {
        di2VerificationConnectionState = sample.connectionState
        if sample.connectionState != .connected {
            verificationDi2GearState = nil
        } else if let gear = sample.gearState {
            verificationDi2GearState = gear
        }

        if let battery = sample.batteryLevel {
            persistDi2BatteryLevel(battery, updatedAt: sample.timestamp, expectedUUID: expectedUUID)
        }

        for event in sample.buttonEvents {
            verificationLastDi2ButtonEvent = event
            triggerDi2PreviewFeedbackIfConfigured(for: event)
        }

        switch sample.connectionState {
        case .connected:
            isDi2AwaitingWakeup = false
            di2WakeupTimeoutTask?.cancel()
            di2WakeupTimeoutTask = nil
        case .connecting:
            break
        case .bluetoothUnavailable, .disconnected, .scanning:
            isDi2AwaitingWakeup = false
            di2WakeupTimeoutTask?.cancel()
            di2WakeupTimeoutTask = nil
        }
    }

    private func triggerDi2PreviewFeedbackIfConfigured(for event: Di2ButtonEvent) {
        guard !isRidingSessionActive else { return }
        let action = settingsStore.settings.di2ActionMap.action(
            for: event.channel,
            pressType: event.pressType
        )
        guard action == .announceRideMetrics else { return }
        if let lastDate = lastDi2PreviewFeedbackDate,
           event.timestamp.timeIntervalSince(lastDate) < Self.previewFeedbackThrottleSeconds {
            return
        }
        lastDi2PreviewFeedbackDate = event.timestamp
        let voice = voiceService
        Task {
            await voice.announce(.autoResumed, mode: .soundEffect)
        }
    }

    private func persistDi2BatteryLevel(
        _ level: Int,
        updatedAt: Date,
        expectedUUID: String
    ) {
        guard (0...100).contains(level) else { return }
        verificationDi2BatteryLevel = level
        guard var current = settingsStore.settings.pairedDi2Device,
              current.peripheralUUID == expectedUUID else {
            return
        }
        let levelChanged = current.lastBatteryLevel != level
        let cooldownElapsed = current.lastBatteryUpdatedAt.map {
            updatedAt.timeIntervalSince($0) >= 60
        } ?? true
        if levelChanged || cooldownElapsed {
            current.lastBatteryLevel = level
            current.lastBatteryUpdatedAt = updatedAt
            settingsStore.settings.pairedDi2Device = current
        }
    }

    private func unbindPairedDi2() {
        guard !isRidingSessionActive else { return }
        userDidCancelDi2Verification = false
        didDisconnectDi2ForBackground = false
        let tokenToDisconnect = activeDi2VerificationToken
        activeDi2VerificationToken = nil
        stopDi2Scanning()
        stopDi2VerificationTasks()
        di2VerificationConnectionState = .disconnected
        isDi2AwaitingWakeup = false
        verificationDi2BatteryLevel = nil
        verificationDi2GearState = nil
        verificationLastDi2ButtonEvent = nil
        settingsStore.settings.pairedDi2Device = nil

        let service = di2Service
        Task {
            await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
        }
    }

    private func stopDi2VerificationTasks() {
        di2VerificationTask?.cancel()
        di2VerificationTask = nil
        di2WakeupTimeoutTask?.cancel()
        di2WakeupTimeoutTask = nil
    }

    // MARK: - 双设备协同退后台 / 离页双层防漏电守卫

    private func handleScenePhaseChange(to newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            guard !isRidingSessionActive else { return }
            activeScannerKind = nil

            let shouldResumeCadence = (activeCadenceVerificationToken != nil)
                && !userDidCancelCadenceVerification
                && !isScanningCadence
            didDisconnectCadenceForBackground = shouldResumeCadence

            let shouldResumeDi2 = (activeDi2VerificationToken != nil)
                && !userDidCancelDi2Verification
                && !isScanningDi2
            didDisconnectDi2ForBackground = shouldResumeDi2

            isScanningCadence = false
            cadenceScanTask?.cancel()
            cadenceScanTask = nil
            let cadenceToken = activeCadenceVerificationToken
            activeCadenceVerificationToken = nil
            stopCadenceVerificationTasks()
            cadenceVerificationConnectionState = .disconnected
            isCadenceAwaitingWakeup = false
            verificationCadence = nil
            cadenceVerificationProcessor.reset()
            hasReceivedVerificationCrankPacket = false

            isScanningDi2 = false
            di2ScanTask?.cancel()
            di2ScanTask = nil
            let di2Token = activeDi2VerificationToken
            activeDi2VerificationToken = nil
            stopDi2VerificationTasks()
            di2VerificationConnectionState = .disconnected
            isDi2AwaitingWakeup = false
            verificationDi2GearState = nil

            let cService = cadenceService
            let dService = di2Service
            Task {
                await cService.stopScanning()
                await cService.disconnectSettingsVerification(sessionToken: cadenceToken)
                await dService.stopScanning()
                await dService.disconnectSettingsVerification(sessionToken: di2Token)
            }

        case .active:
            guard !isRidingSessionActive else { return }

            if !userDidCancelCadenceVerification,
               !isScanningCadence,
               activeCadenceVerificationToken == nil,
               didDisconnectCadenceForBackground,
               let sensor = pairedCadence {
                didDisconnectCadenceForBackground = false
                startCadenceVerificationConnection(to: sensor)
            }

            if !userDidCancelDi2Verification,
               !isScanningDi2,
               activeDi2VerificationToken == nil,
               didDisconnectDi2ForBackground,
               let device = pairedDi2 {
                didDisconnectDi2ForBackground = false
                startDi2VerificationConnection(to: device)
            }

        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private func cleanupOnDisappear() {
        didDisconnectCadenceForBackground = false
        didDisconnectDi2ForBackground = false

        isScanningCadence = false
        cadenceScanTask?.cancel()
        cadenceScanTask = nil
        let cadenceToken = activeCadenceVerificationToken
        activeCadenceVerificationToken = nil
        stopCadenceVerificationTasks()

        isScanningDi2 = false
        di2ScanTask?.cancel()
        di2ScanTask = nil
        let di2Token = activeDi2VerificationToken
        activeDi2VerificationToken = nil
        verificationDi2GearState = nil
        stopDi2VerificationTasks()

        let keepSessionAlive = isRidingSessionActive
        let cService = cadenceService
        let dService = di2Service
        Task {
            await cService.stopScanning()
            await dService.stopScanning()
            if !keepSessionAlive {
                await cService.disconnectSettingsVerification(sessionToken: cadenceToken)
                await dService.disconnectSettingsVerification(sessionToken: di2Token)
            }
        }
    }

    // MARK: - 视觉辅助

    private func cadenceBadgeStyle(
        for badge: CadenceSettingsBadgeState
    ) -> (dotColor: Color, textColor: Color) {
        switch badge {
        case .connected:
            return (VeloPalette.statusGreen, VeloPalette.statusGreen)
        case .connecting, .scanning:
            return (VeloPalette.cyclingOrange, VeloPalette.cyclingOrange)
        case .wrongModeSpeedOnly, .bluetoothUnavailable:
            return (VeloPalette.statusAmber, VeloPalette.statusAmber)
        case .awaitingWakeup, .disconnected:
            return (VeloPalette.secondaryText.opacity(0.45), VeloPalette.secondaryText)
        }
    }

    private func di2BadgeStyle(
        for badge: Di2SettingsBadgeState
    ) -> (dotColor: Color, textColor: Color) {
        switch badge {
        case .connected:
            return (VeloPalette.statusGreen, VeloPalette.statusGreen)
        case .connecting, .scanning:
            return (VeloPalette.cyclingOrange, VeloPalette.cyclingOrange)
        case .bluetoothUnavailable:
            return (VeloPalette.statusAmber, VeloPalette.statusAmber)
        case .awaitingWakeup, .disconnected:
            return (VeloPalette.secondaryText.opacity(0.45), VeloPalette.secondaryText)
        }
    }

    private func liveGearSubtitleText(
        gear: Di2GearState,
        resolved: Di2ResolvedGear
    ) -> String {
        let ratioText = String(format: "%.2f", resolved.ratio)
        if let frontIndex = gear.frontGearIndex {
            return "前\(frontIndex) · 后\(gear.rearGearIndex)档 · \(ratioText)"
        }
        return "\(gear.rearGearIndex)档 · \(ratioText)"
    }

    private func batteryValueColor(_ level: Int?, lowThreshold: Int) -> Color {
        guard let level else {
            return VeloPalette.secondaryText.opacity(0.6)
        }
        if level <= lowThreshold {
            return VeloPalette.destructiveRed
        }
        if level <= lowThreshold + 10 {
            return VeloPalette.statusAmber
        }
        return VeloPalette.primaryText
    }

    private func batteryUpdatedText(for updatedAt: Date?) -> String? {
        guard let updatedAt else { return nil }
        let elapsed = Date().timeIntervalSince(updatedAt)
        if elapsed >= -5 && elapsed < 60 {
            return "刚刚"
        }
        return RideMetricsFormatter.relativeRideDate(updatedAt)
    }

    private func signalStrengthBars(for normalizedRSSI: Int) -> Int {
        if normalizedRSSI >= -65 {
            return 3
        }
        if normalizedRSSI >= -82 {
            return 2
        }
        return 1
    }
}

/// 极简三格信号强度指示条。
private struct DeviceSignalBarsIndicator: View {
    let level: Int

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

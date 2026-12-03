//
//  Di2SettingsView.swift
//  VeloPro
//
//  Shimano 105 Di2（RD-R7150 / ST-R7170）配对、电量、实时档位、齿比配置与左握把按键动作自定义页：
//  - 严格遵循 VeloPro 石膏纸白 / 哑光碳黑 + 唯一品牌橙 #FC4C02 极简克制美学（零嵌套灰盒、零双菊花、零 Emoji）；
//  - 已绑定态 8 秒休眠超时自动转为「待唤醒」；
//  - 非骑行态按左键仅验证按键响应并播放轻脆提示音，绝不播报硬编码虚假骑行数据；
//  - 退后台（scenePhase == .background）与离页（.onDisappear）时非骑行态立即物理断连停扫。
//

import Foundation
import SwiftUI

/// 设置页电变控制顶部状态标签解析器（纯逻辑，便于单元测试验证 8 秒待唤醒转换）。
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

struct Di2SettingsView: View {
    private static let wakeupTimeoutSeconds: Duration = .seconds(8)
    private static let previewFeedbackThrottleSeconds: TimeInterval = 1.5

    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    private let di2Service: any Di2ControllerServiceProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol

    @State private var isScanning = false
    @State private var isScanBluetoothUnavailable = false
    @State private var isReplacementScannerExpanded = false
    @State private var discoveredDevices: [DiscoveredDi2Device] = []

    @State private var verificationConnectionState: Di2ConnectionState = .disconnected
    @State private var activeVerificationToken: UUID?
    @State private var isAwaitingWakeup = false
    @State private var userDidCancelVerification = false
    @State private var didDisconnectForBackground = false
    @State private var verificationBatteryLevel: Int?
    @State private var verificationGearState: Di2GearState?
    @State private var verificationLastButtonEvent: Di2ButtonEvent?
    @State private var lastPreviewFeedbackDate: Date?

    @State private var isRemoveAlertPresented = false

    @State private var scanTask: Task<Void, Never>?
    @State private var verificationTask: Task<Void, Never>?
    @State private var wakeupTimeoutTask: Task<Void, Never>?

    init(
        di2Service: any Di2ControllerServiceProtocol = CoreBluetoothDi2Service.shared,
        voiceService: any VoiceAnnouncementServiceProtocol = VoiceCueService.shared
    ) {
        self.di2Service = di2Service
        self.voiceService = voiceService
    }

    private var pairedDevice: Di2DeviceBinding? {
        settingsStore.settings.pairedDi2Device
    }

    private var isRidingSessionActive: Bool {
        sessionManager.liveState.state.isActiveSession
    }

    private var activeConnectionState: Di2ConnectionState {
        if isRidingSessionActive {
            return sessionManager.liveState.di2ConnectionState
        }
        return verificationConnectionState
    }

    private var badgeState: Di2SettingsBadgeState {
        Di2SettingsBadgeState.resolve(
            connectionState: activeConnectionState,
            isAwaitingWakeup: isAwaitingWakeup,
            isRidingSessionActive: isRidingSessionActive
        )
    }

    private var displayedLastButtonEvent: Di2ButtonEvent? {
        if isRidingSessionActive {
            return sessionManager.liveState.lastDi2ButtonEvent
        }
        return verificationLastButtonEvent
    }

    private var displayedBatteryLevel: Int? {
        if isRidingSessionActive {
            return sessionManager.liveState.di2BatteryLevel ?? pairedDevice?.lastBatteryLevel
        }
        return verificationBatteryLevel ?? pairedDevice?.lastBatteryLevel
    }

    private var displayedGearState: Di2GearState? {
        guard activeConnectionState == .connected else { return nil }
        if isRidingSessionActive {
            return sessionManager.liveState.currentDi2Gear
        }
        return verificationGearState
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
            VStack(alignment: .leading, spacing: 20) {
                if let device = pairedDevice {
                    pairedDeviceSection(device)
                    drivetrainConfigSection
                    buttonActionSection

                    if !isRidingSessionActive {
                        if isReplacementScannerExpanded {
                            scannerSection(title: "更换设备", allowCollapse: true)
                        } else {
                            replaceDeviceEntryCard
                        }
                    }
                } else {
                    scannerSection(title: "附近设备", allowCollapse: false)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .navigationTitle("电变控制")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
        .task {
            if let device = pairedDevice, !isRidingSessionActive, scenePhase == .active {
                startVerificationConnection(to: device)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(to: newPhase)
        }
        .onDisappear {
            cleanupOnDisappear()
        }
        .alert("移除电变设备", isPresented: $isRemoveAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                unbindPairedDevice()
            }
        } message: {
            Text("移除后骑行将不再自动连接该设备。")
        }
    }

    // MARK: - 已绑定设备卡片

    private func pairedDeviceSection(_ device: Di2DeviceBinding) -> some View {
        let currentBadge = badgeState
        let statusStyle = badgeDisplayStyle(for: currentBadge)

        return VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("已绑定")

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 12) {
                    Text(device.name)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if currentBadge.showsSpinner {
                            ProgressView()
                                .scaleEffect(0.78)
                                .tint(VeloPalette.cyclingOrange)
                        } else {
                            Circle()
                                .fill(statusStyle.dotColor)
                                .frame(width: 7, height: 7)
                        }

                        Text(currentBadge.label)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(statusStyle.textColor)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)

                if activeConnectionState == .bluetoothUnavailable {
                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)

                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(VeloPalette.statusAmber)

                        Text("请在系统设置中开启蓝牙")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

                HairlineDivider(axis: .horizontal)

                // 双列大数字：当前档位 ｜ 电量
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("当前档位")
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

                    HairlineDivider(axis: .vertical)
                        .padding(.vertical, 14)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("电变电量")
                            .font(.system(size: 12, weight: .medium))
                            .tracking(0.6)
                            .foregroundStyle(VeloPalette.secondaryText)

                        VeloMetricValueText(
                            value: displayedBatteryLevel.map(String.init) ?? "--",
                            unit: displayedBatteryLevel != nil ? "%" : nil,
                            valueFontSize: 30,
                            valueWeight: .bold,
                            unitFontSize: 14,
                            unitWeight: .medium,
                            valueColor: batteryValueColor(displayedBatteryLevel),
                            unitSpacing: 2
                        )

                        if let updatedLabel = batteryUpdatedText(for: device.lastBatteryUpdatedAt) {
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

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                HStack(spacing: 12) {
                    Text("最近按键")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)

                    Spacer(minLength: 8)

                    Text(displayedLastButtonEvent?.displayText ?? "--")
                        .font(.system(size: 15, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(
                            displayedLastButtonEvent == nil
                                ? VeloPalette.secondaryText.opacity(0.6)
                                : VeloPalette.primaryText
                        )
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 46)

                HairlineDivider(axis: .horizontal)

                if !isRidingSessionActive {
                    let isActivelyConnecting = (currentBadge == .connecting)

                    Button {
                        HapticFeedback.light()
                        if isActivelyConnecting {
                            cancelVerificationConnection()
                        } else {
                            startVerificationConnection(to: device)
                        }
                    } label: {
                        HStack {
                            Text(isActivelyConnecting ? "取消连接" : "重新连接")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(
                                    isActivelyConnecting
                                        ? VeloPalette.secondaryText
                                        : VeloPalette.cyclingOrange
                                )

                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))

                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)
                }

                Button(role: .destructive) {
                    guard !isRidingSessionActive else { return }
                    HapticFeedback.light()
                    isRemoveAlertPresented = true
                } label: {
                    HStack {
                        Text("移除设备")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(
                                isRidingSessionActive
                                    ? VeloPalette.secondaryText.opacity(0.45)
                                    : VeloPalette.destructiveRed
                            )

                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                .disabled(isRidingSessionActive)
            }
            .veloCardChrome(cornerRadius: 20)

            sectionFooter(
                isRidingSessionActive
                    ? "骑行结束后可更换或移除设备。"
                    : "按任意变速键唤醒，离开页面自动断开。"
            )
        }
    }

    // MARK: - 传动齿比配置区（单盘 1x / 双盘 2x + 12 速飞轮）

    private var drivetrainConfigSection: some View {
        let config = settingsStore.settings.di2DrivetrainConfig
        let isSingle = config.chainring.isSingle1x

        return VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("传动齿比")

            VStack(spacing: 0) {
                // 1. 牙盘类型切换（单盘 1x / 双盘 2x）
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
                .frame(minHeight: 52)

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                // 2. 牙盘齿数 / 预设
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

                // 3. 12 速飞轮规格
                HStack(spacing: 12) {
                    Text("12 速飞轮")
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
            .veloCardChrome(cornerRadius: 20)

            sectionFooter("用于换算实时齿比与骑行后飞轮使用分布。")
        }
    }

    // MARK: - 按键动作自定义区（左键上 ch1 / 左键下 ch2 × 单击 / 双击 / 长按）

    private var buttonActionSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            channelActionCard(channel: .ch1)
            channelActionCard(channel: .ch2, footer: "已连接时按下左键，可验证按键响应（骑行中触发实时数据播报）。")
        }
    }

    private func channelActionCard(channel: Di2Channel, footer: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow(channel.leftHoodTitle)

            VStack(spacing: 0) {
                ForEach(Array(Di2PressType.allCases.enumerated()), id: \.element.id) { index, pressType in
                    if index > 0 {
                        HairlineDivider(axis: .horizontal)
                            .padding(.leading, 16)
                    }
                    actionMappingRow(channel: channel, pressType: pressType)
                }
            }
            .veloCardChrome(cornerRadius: 20)

            if let footer {
                sectionFooter(footer)
            }
        }
    }

    private func actionMappingRow(channel: Di2Channel, pressType: Di2PressType) -> some View {
        let currentAction = settingsStore.settings.di2ActionMap.action(
            for: channel,
            pressType: pressType
        )

        return HStack(spacing: 12) {
            Text(pressType.displayName)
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
        .frame(minHeight: 50)
    }

    // MARK: - 已绑定态轻量「更换设备」入口

    private var replaceDeviceEntryCard: some View {
        Button {
            HapticFeedback.light()
            withAnimation(.easeInOut(duration: 0.2)) {
                isReplacementScannerExpanded = true
            }
            startScanning()
        } label: {
            HStack {
                Text("更换设备")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .veloCardChrome(cornerRadius: 20)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.92))
    }

    // MARK: - 扫描设备卡片

    private func scannerSection(title: String, allowCollapse: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionEyebrow(title)
                Spacer()
                if allowCollapse {
                    Button {
                        HapticFeedback.light()
                        stopScanning()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isReplacementScannerExpanded = false
                        }
                    } label: {
                        Text("收起")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(spacing: 0) {
                Button {
                    HapticFeedback.light()
                    if isScanning {
                        stopScanning()
                    } else {
                        startScanning()
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text(isScanning ? "停止扫描" : "扫描设备")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(VeloPalette.cyclingOrange)

                        Spacer()

                        if isScanning {
                            ProgressView()
                                .scaleEffect(0.82)
                                .tint(VeloPalette.cyclingOrange)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                .disabled(isRidingSessionActive)

                if !discoveredDevices.isEmpty {
                    ForEach(discoveredDevices) { device in
                        HairlineDivider(axis: .horizontal)
                            .padding(.leading, 16)

                        discoveredDeviceRow(device)
                    }
                } else if isScanning {
                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)

                    HStack {
                        Text("正在搜索附近设备…")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(VeloPalette.secondaryText)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                } else if isScanBluetoothUnavailable {
                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)

                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(VeloPalette.statusAmber)

                        Text("请在系统设置中开启蓝牙并允许访问")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .veloCardChrome(cornerRadius: 20)

            sectionFooter("按住后拨功能键至蓝灯闪烁，选择设备配对。")
        }
    }

    private func discoveredDeviceRow(_ device: DiscoveredDi2Device) -> some View {
        let isAlreadyBound = pairedDevice?.peripheralUUID == device.peripheralUUID
        let signalBars = signalStrengthBars(for: device.rssi)

        return Button {
            HapticFeedback.medium()
            pairAndConnect(device)
        } label: {
            HStack(spacing: 12) {
                Text(device.name)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                if isAlreadyBound {
                    Text("已绑定")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.cyclingOrange)
                } else {
                    Di2SignalBarsIndicator(level: signalBars)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
        .disabled(isRidingSessionActive)
    }

    // MARK: - 业务动作与省电生命周期管理

    private func startScanning() {
        guard !isRidingSessionActive else { return }
        stopVerificationTasks()
        activeVerificationToken = nil
        verificationConnectionState = .disconnected
        isAwaitingWakeup = false
        verificationGearState = nil
        verificationLastButtonEvent = nil

        isScanBluetoothUnavailable = false
        isScanning = true
        discoveredDevices = []

        let service = di2Service
        scanTask?.cancel()
        scanTask = Task { @MainActor in
            let stream = await service.startScanning()
            for await list in stream {
                guard !Task.isCancelled else { break }
                discoveredDevices = list
                if !list.isEmpty {
                    isScanBluetoothUnavailable = false
                }
            }
            if !Task.isCancelled {
                isScanning = false
                let currentState = await service.currentConnectionState()
                if currentState == .bluetoothUnavailable {
                    isScanBluetoothUnavailable = true
                }
            }
        }
    }

    private func stopScanning() {
        isScanning = false
        scanTask?.cancel()
        scanTask = nil
        let service = di2Service
        Task {
            await service.stopScanning()
        }
    }

    private func pairAndConnect(_ discovered: DiscoveredDi2Device) {
        guard !isRidingSessionActive else { return }
        stopScanning()
        isReplacementScannerExpanded = false

        let existing = settingsStore.settings.pairedDi2Device
        let newBinding = Di2DeviceBinding(
            peripheralUUID: discovered.peripheralUUID,
            name: discovered.name,
            lastBatteryLevel: existing?.peripheralUUID == discovered.peripheralUUID ? existing?.lastBatteryLevel : nil,
            lastBatteryUpdatedAt: existing?.peripheralUUID == discovered.peripheralUUID ? existing?.lastBatteryUpdatedAt : nil
        )
        settingsStore.settings.pairedDi2Device = newBinding
        startVerificationConnection(to: newBinding)
    }

    private func startVerificationConnection(to device: Di2DeviceBinding) {
        guard !isRidingSessionActive else { return }
        stopVerificationTasks()

        let sessionToken = UUID()
        activeVerificationToken = sessionToken
        userDidCancelVerification = false
        didDisconnectForBackground = false
        verificationConnectionState = .connecting
        isAwaitingWakeup = false
        verificationBatteryLevel = device.lastBatteryLevel
        verificationGearState = nil
        verificationLastButtonEvent = nil
        scheduleWakeupTimeout()

        let service = di2Service
        let store = settingsStore
        let expectedUUID = device.peripheralUUID
        verificationTask = Task { @MainActor in
            defer {
                wakeupTimeoutTask?.cancel()
                wakeupTimeoutTask = nil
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

    private func cancelVerificationConnection() {
        guard !isRidingSessionActive else { return }
        userDidCancelVerification = true
        didDisconnectForBackground = false
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        stopVerificationTasks()
        verificationConnectionState = .disconnected
        isAwaitingWakeup = false
        verificationGearState = nil

        let service = di2Service
        Task {
            await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
        }
    }

    private func scheduleWakeupTimeout() {
        wakeupTimeoutTask?.cancel()
        wakeupTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: Self.wakeupTimeoutSeconds)
            guard !Task.isCancelled else { return }
            if verificationConnectionState == .connecting {
                isAwaitingWakeup = true
            }
        }
    }

    private func handleVerificationSample(
        _ sample: Di2TelemetrySample,
        expectedUUID: String
    ) {
        verificationConnectionState = sample.connectionState
        if sample.connectionState != .connected {
            verificationGearState = nil
        } else if let gear = sample.gearState {
            verificationGearState = gear
        }

        if let battery = sample.batteryLevel {
            persistBatteryLevel(battery, updatedAt: sample.timestamp, expectedUUID: expectedUUID)
        }

        for event in sample.buttonEvents {
            verificationLastButtonEvent = event
            triggerPreviewFeedbackIfConfigured(for: event)
        }

        switch sample.connectionState {
        case .connected:
            isAwaitingWakeup = false
            wakeupTimeoutTask?.cancel()
            wakeupTimeoutTask = nil
        case .connecting:
            break
        case .bluetoothUnavailable, .disconnected, .scanning:
            isAwaitingWakeup = false
            wakeupTimeoutTask?.cancel()
            wakeupTimeoutTask = nil
        }
    }

    private func triggerPreviewFeedbackIfConfigured(for event: Di2ButtonEvent) {
        guard !isRidingSessionActive else { return }
        let action = settingsStore.settings.di2ActionMap.action(
            for: event.channel,
            pressType: event.pressType
        )
        guard action == .announceRideMetrics else { return }
        if let lastDate = lastPreviewFeedbackDate,
           event.timestamp.timeIntervalSince(lastDate) < Self.previewFeedbackThrottleSeconds {
            return
        }
        lastPreviewFeedbackDate = event.timestamp
        // 非骑行态仅播放极简提示音确认按键响应，绝不播报硬编码虚假骑行数据
        let voice = voiceService
        Task {
            await voice.announce(.autoResumed, mode: .soundEffect)
        }
    }

    private func persistBatteryLevel(
        _ level: Int,
        updatedAt: Date,
        expectedUUID: String
    ) {
        guard (0...100).contains(level) else { return }
        verificationBatteryLevel = level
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

    private func unbindPairedDevice() {
        guard !isRidingSessionActive else { return }
        userDidCancelVerification = false
        didDisconnectForBackground = false
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        stopScanning()
        stopVerificationTasks()
        isReplacementScannerExpanded = false
        verificationConnectionState = .disconnected
        isAwaitingWakeup = false
        verificationBatteryLevel = nil
        verificationGearState = nil
        verificationLastButtonEvent = nil
        settingsStore.settings.pairedDi2Device = nil

        let service = di2Service
        Task {
            await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
        }
    }

    private func stopVerificationTasks() {
        verificationTask?.cancel()
        verificationTask = nil
        wakeupTimeoutTask?.cancel()
        wakeupTimeoutTask = nil
    }

    private func handleScenePhaseChange(to newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            guard !isRidingSessionActive else { return }
            let shouldResumeOnForeground = (activeVerificationToken != nil)
                && !userDidCancelVerification
                && !isReplacementScannerExpanded
                && !isScanning
            didDisconnectForBackground = shouldResumeOnForeground

            isScanning = false
            scanTask?.cancel()
            scanTask = nil
            let tokenToDisconnect = activeVerificationToken
            activeVerificationToken = nil
            stopVerificationTasks()
            verificationConnectionState = .disconnected
            isAwaitingWakeup = false
            verificationGearState = nil

            let service = di2Service
            Task {
                await service.stopScanning()
                await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
            }
        case .active:
            guard !isRidingSessionActive,
                  !userDidCancelVerification,
                  !isScanning,
                  !isReplacementScannerExpanded,
                  activeVerificationToken == nil,
                  didDisconnectForBackground,
                  let device = pairedDevice else {
                return
            }
            didDisconnectForBackground = false
            startVerificationConnection(to: device)
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private func cleanupOnDisappear() {
        didDisconnectForBackground = false
        isScanning = false
        scanTask?.cancel()
        scanTask = nil
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        verificationGearState = nil
        stopVerificationTasks()

        let keepSessionAlive = isRidingSessionActive
        let service = di2Service
        Task {
            await service.stopScanning()
            if !keepSessionAlive {
                await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
            }
        }
    }

    // MARK: - 视觉辅助

    private func sectionEyebrow(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(VeloPalette.secondaryText)
            .padding(.horizontal, 4)
    }

    private func sectionFooter(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(VeloPalette.secondaryText)
            .lineSpacing(3)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }

    private func badgeDisplayStyle(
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

    private func batteryValueColor(_ level: Int?) -> Color {
        guard let level else {
            return VeloPalette.secondaryText.opacity(0.6)
        }
        if level <= 20 {
            return VeloPalette.destructiveRed
        }
        if level <= 30 {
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

    private func signalStrengthBars(for rssi: Int) -> Int {
        let normalized = Di2DiscoveryFilter.normalizedRSSI(rssi)
        if normalized >= -65 {
            return 3
        }
        if normalized >= -82 {
            return 2
        }
        return 1
    }
}

/// 极简三格信号强度指示条。
private struct Di2SignalBarsIndicator: View {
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
        Di2SettingsView()
            .environment(RideSettingsStore())
            .environment(CyclingSessionManager())
    }
}

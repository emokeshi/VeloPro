//
//  CadenceSensorSettingsView.swift
//  VeloPro
//
//  标准 BLE CSC 踏频传感器配对、电量与实时踏频验证页：
//  - 严格遵循 VeloPro 石膏纸白 / 哑光碳黑 + 唯一品牌橙 #FC4C02 极简克制美学；
//  - 已绑定态仅在顶部右侧展示唯一状态标签，休眠超时 8 秒自动转为「待唤醒」杜绝无限双菊花；
//  - 已绑定态默认收起附近扫描，仅保留轻量「更换传感器」入口；
//  - 离开页面时：骑行进行中绝不断开骑行蓝牙连接，非骑行中立即停扫并物理断连。
//

import Foundation
import SwiftUI

/// 设置页踏频传感器顶部状态标签解析器（纯逻辑，便于单元测试验证去双菊花与休眠待唤醒转换）。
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

struct CadenceSensorSettingsView: View {
    private static let wakeupTimeoutSeconds: Duration = .seconds(8)

    @Environment(\.scenePhase) private var scenePhase
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    private let cadenceService: any CadenceSensorServiceProtocol

    @State private var isScanning = false
    @State private var isScanBluetoothUnavailable = false
    @State private var isReplacementScannerExpanded = false
    @State private var discoveredSensors: [DiscoveredCadenceSensor] = []
    @State private var verificationConnectionState: CadenceSensorConnectionState = .disconnected
    @State private var activeVerificationToken: UUID?
    @State private var isAwaitingWakeup = false
    @State private var userDidCancelVerification = false
    @State private var didDisconnectForBackground = false
    @State private var verificationCadence: Int?
    @State private var verificationBatteryLevel: Int?
    @State private var verificationProcessor = CadenceMetricsProcessor()
    @State private var hasReceivedVerificationCrankPacket = false
    @State private var isRemoveAlertPresented = false

    @State private var scanTask: Task<Void, Never>?
    @State private var verificationTask: Task<Void, Never>?
    @State private var coastingTickTask: Task<Void, Never>?
    @State private var wakeupTimeoutTask: Task<Void, Never>?

    init(cadenceService: any CadenceSensorServiceProtocol = CoreBluetoothCadenceService.shared) {
        self.cadenceService = cadenceService
    }

    private var pairedSensor: CadenceSensorBinding? {
        settingsStore.settings.pairedCadenceSensor
    }

    private var isRidingSessionActive: Bool {
        sessionManager.liveState.state.isActiveSession
    }

    private var activeConnectionState: CadenceSensorConnectionState {
        if isRidingSessionActive {
            return sessionManager.liveState.cadenceConnectionState
        }
        return verificationConnectionState
    }

    private var badgeState: CadenceSettingsBadgeState {
        CadenceSettingsBadgeState.resolve(
            connectionState: activeConnectionState,
            isAwaitingWakeup: isAwaitingWakeup,
            isRidingSessionActive: isRidingSessionActive
        )
    }

    private var displayedCadence: Int? {
        if isRidingSessionActive {
            return sessionManager.liveState.currentCadence
        }
        return verificationCadence
    }

    private var displayedBatteryLevel: Int? {
        if isRidingSessionActive {
            return sessionManager.liveState.cadenceBatteryLevel ?? pairedSensor?.lastBatteryLevel
        }
        return verificationBatteryLevel ?? pairedSensor?.lastBatteryLevel
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let sensor = pairedSensor {
                    pairedSensorSection(sensor)

                    if !isRidingSessionActive {
                        if isReplacementScannerExpanded {
                            scannerSection(title: "更换传感器", allowCollapse: true)
                        } else {
                            replaceSensorEntryCard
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
        .navigationTitle("踏频传感器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
        .task {
            if let sensor = pairedSensor, !isRidingSessionActive, scenePhase == .active {
                startVerificationConnection(to: sensor)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(to: newPhase)
        }
        .onDisappear {
            cleanupOnDisappear()
        }
        .alert("移除踏频传感器", isPresented: $isRemoveAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                unbindPairedSensor()
            }
        } message: {
            Text("移除后骑行将不再自动连接该设备。")
        }
    }

    // MARK: - 已绑定传感器卡片

    private func pairedSensorSection(_ sensor: CadenceSensorBinding) -> some View {
        let currentBadge = badgeState
        let statusStyle = badgeDisplayStyle(for: currentBadge)

        return VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("已绑定")

            VStack(spacing: 0) {
                // 顶部：设备名 + 右侧唯一状态标签
                HStack(alignment: .center, spacing: 12) {
                    Text(sensor.name)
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

                if activeConnectionState == .wrongModeSpeedOnly {
                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)

                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(VeloPalette.statusAmber)

                        Text("当前为速度模式，请切换为踏频模式")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.statusAmber)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                } else if activeConnectionState == .bluetoothUnavailable {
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

                // 中部双列：踏频 ｜ 电量
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("踏频")
                            .font(.system(size: 12, weight: .medium))
                            .tracking(0.6)
                            .foregroundStyle(VeloPalette.secondaryText)

                        VeloMetricValueText(
                            value: RideMetricsFormatter.cadence(displayedCadence),
                            unit: "RPM",
                            valueFontSize: 32,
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

                    VStack(alignment: .leading, spacing: 6) {
                        Text("电量")
                            .font(.system(size: 12, weight: .medium))
                            .tracking(0.6)
                            .foregroundStyle(VeloPalette.secondaryText)

                        VeloMetricValueText(
                            value: displayedBatteryLevel.map(String.init) ?? "--",
                            unit: displayedBatteryLevel != nil ? "%" : nil,
                            valueFontSize: 32,
                            valueWeight: .bold,
                            unitFontSize: 14,
                            unitWeight: .medium,
                            valueColor: batteryValueColor(displayedBatteryLevel),
                            unitSpacing: 2
                        )

                        if let updatedLabel = batteryUpdatedText(for: sensor.lastBatteryUpdatedAt) {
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

                // 底部操作行：非连接中显示「重新连接」，连接中显示「取消连接」（绝不重复第二处转圈）
                if !isRidingSessionActive {
                    let isActivelyConnecting = (currentBadge == .connecting)

                    Button {
                        HapticFeedback.light()
                        if isActivelyConnecting {
                            cancelVerificationConnection()
                        } else {
                            startVerificationConnection(to: sensor)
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
                    : "转动曲柄唤醒，离开页面自动断开。"
            )
        }
    }

    // MARK: - 已绑定态轻量「更换传感器」入口

    private var replaceSensorEntryCard: some View {
        Button {
            HapticFeedback.light()
            withAnimation(.easeInOut(duration: 0.2)) {
                isReplacementScannerExpanded = true
            }
            startScanning()
        } label: {
            HStack {
                Text("更换传感器")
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

    // MARK: - 扫描设备卡片（未绑定直接展示；已绑定仅在点击「更换传感器」后展开）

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

                if !discoveredSensors.isEmpty {
                    ForEach(discoveredSensors) { sensor in
                        HairlineDivider(axis: .horizontal)
                            .padding(.leading, 16)

                        discoveredSensorRow(sensor)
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

            sectionFooter("转动曲柄后选择设备绑定。")
        }
    }

    private func discoveredSensorRow(_ sensor: DiscoveredCadenceSensor) -> some View {
        let isAlreadyBound = pairedSensor?.peripheralUUID == sensor.peripheralUUID
        let signalBars = signalStrengthBars(for: sensor.rssi)

        return Button {
            HapticFeedback.medium()
            pairAndConnect(sensor)
        } label: {
            HStack(spacing: 12) {
                Text(sensor.name)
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
                    SignalBarsIndicator(level: signalBars)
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
        verificationCadence = nil
        hasReceivedVerificationCrankPacket = false

        isScanBluetoothUnavailable = false
        isScanning = true
        discoveredSensors = []

        let service = cadenceService
        scanTask?.cancel()
        scanTask = Task { @MainActor in
            let stream = await service.startScanning()
            for await list in stream {
                guard !Task.isCancelled else { break }
                discoveredSensors = list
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
        let service = cadenceService
        Task {
            await service.stopScanning()
        }
    }

    private func pairAndConnect(_ discovered: DiscoveredCadenceSensor) {
        guard !isRidingSessionActive else { return }
        stopScanning()
        isReplacementScannerExpanded = false

        let existing = settingsStore.settings.pairedCadenceSensor
        let newBinding = CadenceSensorBinding(
            peripheralUUID: discovered.peripheralUUID,
            name: discovered.name,
            lastBatteryLevel: existing?.peripheralUUID == discovered.peripheralUUID ? existing?.lastBatteryLevel : nil,
            lastBatteryUpdatedAt: existing?.peripheralUUID == discovered.peripheralUUID ? existing?.lastBatteryUpdatedAt : nil
        )
        settingsStore.settings.pairedCadenceSensor = newBinding
        startVerificationConnection(to: newBinding)
    }

    private func startVerificationConnection(to sensor: CadenceSensorBinding) {
        guard !isRidingSessionActive else { return }
        stopVerificationTasks()

        let sessionToken = UUID()
        activeVerificationToken = sessionToken
        userDidCancelVerification = false
        didDisconnectForBackground = false
        verificationConnectionState = .connecting
        isAwaitingWakeup = false
        verificationCadence = nil
        verificationBatteryLevel = sensor.lastBatteryLevel
        verificationProcessor.reset()
        hasReceivedVerificationCrankPacket = false
        scheduleWakeupTimeout()

        let service = cadenceService
        let store = settingsStore
        let expectedUUID = sensor.peripheralUUID
        verificationTask = Task { @MainActor in
            defer {
                coastingTickTask?.cancel()
                coastingTickTask = nil
                wakeupTimeoutTask?.cancel()
                wakeupTimeoutTask = nil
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
                    // 仅按本次验证令牌精准断开，绝不误杀随后启动的骑行会话、新扫描或新验证连接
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

    private func cancelVerificationConnection() {
        guard !isRidingSessionActive else { return }
        userDidCancelVerification = true
        didDisconnectForBackground = false
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        stopVerificationTasks()
        verificationConnectionState = .disconnected
        isAwaitingWakeup = false
        verificationCadence = nil
        verificationProcessor.reset()
        hasReceivedVerificationCrankPacket = false

        let service = cadenceService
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
        _ sample: CadenceTelemetrySample,
        expectedUUID: String
    ) {
        verificationConnectionState = sample.connectionState
        if let battery = sample.batteryLevel {
            persistBatteryLevel(battery, updatedAt: sample.timestamp, expectedUUID: expectedUUID)
        }

        switch sample.connectionState {
        case .connected:
            isAwaitingWakeup = false
            wakeupTimeoutTask?.cancel()
            wakeupTimeoutTask = nil
        case .connecting:
            verificationProcessor.resetAnchorForResumeOrReconnect()
            verificationCadence = nil
            hasReceivedVerificationCrankPacket = false
            return
        case .wrongModeSpeedOnly, .bluetoothUnavailable, .disconnected, .scanning:
            isAwaitingWakeup = false
            wakeupTimeoutTask?.cancel()
            wakeupTimeoutTask = nil
            verificationProcessor.resetAnchorForResumeOrReconnect()
            verificationCadence = nil
            hasReceivedVerificationCrankPacket = false
            return
        }

        if let crank = sample.crankMeasurement {
            hasReceivedVerificationCrankPacket = true
            let snapshot = verificationProcessor.ingest(crank, at: sample.timestamp)
            verificationCadence = snapshot.currentCadence
        } else if !hasReceivedVerificationCrankPacket, let rpm = sample.currentCadence {
            verificationCadence = rpm
        }
    }

    private func startCoastingTickTask() {
        coastingTickTask?.cancel()
        coastingTickTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                guard verificationConnectionState == .connected,
                      hasReceivedVerificationCrankPacket else {
                    continue
                }
                let snapshot = verificationProcessor.tick(at: Date())
                verificationCadence = snapshot.currentCadence
            }
        }
    }

    private func persistBatteryLevel(
        _ level: Int,
        updatedAt: Date,
        expectedUUID: String
    ) {
        guard (0...100).contains(level) else { return }
        verificationBatteryLevel = level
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

    private func unbindPairedSensor() {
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
        verificationCadence = nil
        verificationBatteryLevel = nil
        hasReceivedVerificationCrankPacket = false
        settingsStore.settings.pairedCadenceSensor = nil

        let service = cadenceService
        Task {
            await service.disconnectSettingsVerification(sessionToken: tokenToDisconnect)
        }
    }

    private func stopVerificationTasks() {
        verificationTask?.cancel()
        verificationTask = nil
        coastingTickTask?.cancel()
        coastingTickTask = nil
        wakeupTimeoutTask?.cancel()
        wakeupTimeoutTask = nil
    }

    /// 退后台/锁屏保护与回前台按需恢复：
    /// - 进入 `.background` 且非骑行态时立即停扫、取消所有定时任务并按令牌释放 GATT 连接与挂起连接；
    /// - 回到 `.active` 时仅在已绑定且用户未主动点击「取消连接」的前提下按需恢复验证连接；
    /// - 骑行进行中全程不干涉骑行 BLE 会话。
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
            verificationCadence = nil
            verificationProcessor.reset()
            hasReceivedVerificationCrankPacket = false

            let service = cadenceService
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
                  let sensor = pairedSensor else {
                return
            }
            didDisconnectForBackground = false
            startVerificationConnection(to: sensor)
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    /// 离页清理：仅按设置页验证令牌精准断开自身会话，骑行进行中或新扫描绝不被误杀。
    private func cleanupOnDisappear() {
        didDisconnectForBackground = false
        isScanning = false
        scanTask?.cancel()
        scanTask = nil
        let tokenToDisconnect = activeVerificationToken
        activeVerificationToken = nil
        stopVerificationTasks()

        let keepSessionAlive = isRidingSessionActive
        let service = cadenceService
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

    private func batteryValueColor(_ level: Int?) -> Color {
        guard let level else {
            return VeloPalette.secondaryText.opacity(0.6)
        }
        if level <= 15 {
            return VeloPalette.destructiveRed
        }
        if level <= 25 {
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
        let normalized = CadenceDiscoveryFilter.normalizedRSSI(rssi)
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
private struct SignalBarsIndicator: View {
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
        CadenceSensorSettingsView()
            .environment(RideSettingsStore())
            .environment(CyclingSessionManager())
    }
}

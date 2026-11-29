//
//  CadenceSensorSettingsView.swift
//  VeloPro
//
//  标准 BLE CSC 踏频传感器配对、精准电量（0–100%）与实时踏频校验页面：
//  - 遵循 VeloPro 石膏纸白 / 哑光碳黑 + 唯一品牌橙 #FC4C02 精密仪器美学；
//  - 严禁 Emoji、紫色星星、霓虹渐变、卡片内嵌灰盒与营销废话；
//  - 扫描列表按信号强度由近到远排序，绝不自动绑定，必须手动点选；
//  - 离开页面时若当前不在活跃骑行，立即停止扫描并强制物理断开 BLE 连接，保障传感器休眠。
//

import Foundation
import SwiftUI
import UIKit

struct CadenceSensorSettingsView: View {
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    private let cadenceService: any CadenceSensorServiceProtocol

    @State private var isScanning = false
    @State private var discoveredSensors: [DiscoveredCadenceSensor] = []
    @State private var verificationConnectionState: CadenceSensorConnectionState = .disconnected
    @State private var verificationCadence: Int?
    @State private var verificationBatteryLevel: Int?
    @State private var verificationProcessor = CadenceMetricsProcessor()
    @State private var isUnbindAlertPresented = false

    @State private var scanTask: Task<Void, Never>?
    @State private var verificationTask: Task<Void, Never>?
    @State private var coastingTickTask: Task<Void, Never>?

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
            VStack(alignment: .leading, spacing: 22) {
                if let sensor = pairedSensor {
                    pairedSensorSection(sensor)
                }

                nearbySensorsSection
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
            // 仅当已绑定且当前不在活跃骑行时，进入页面自动做一次定向校验与电量刷新；
            // 未绑定用户进入本页绝不自动初始化蓝牙，需手动点击扫描。
            if let sensor = pairedSensor, !isRidingSessionActive {
                startVerificationConnection(to: sensor)
            }
        }
        .onDisappear {
            cleanupOnDisappear()
        }
        .alert("解除踏频传感器绑定", isPresented: $isUnbindAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("解除绑定", role: .destructive) {
                unbindPairedSensor()
            }
        } message: {
            Text("解除后骑行将不再自动连接该踏频传感器，可随时重新扫描配对。")
        }
    }

    // MARK: - 已绑定传感器卡片

    private func pairedSensorSection(_ sensor: CadenceSensorBinding) -> some View {
        let status = connectionStatusDisplay(for: activeConnectionState)

        return VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("已绑定传感器")

            VStack(spacing: 0) {
                // 标题与实时连接态
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(sensor.name)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(VeloPalette.primaryText)
                            .lineLimit(1)

                        Text(isRidingSessionActive ? "骑行会话监控中" : "定向专属绑定")
                            .font(.system(size: 12, weight: .medium))
                            .tracking(0.4)
                            .foregroundStyle(VeloPalette.secondaryText)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if activeConnectionState == .connecting {
                            ProgressView()
                                .scaleEffect(0.8)
                                .tint(VeloPalette.cyclingOrange)
                        } else {
                            Circle()
                                .fill(status.dotColor)
                                .frame(width: 7, height: 7)
                        }

                        Text(status.text)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(status.textColor)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)

                if activeConnectionState == .wrongModeSpeedOnly {
                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(VeloPalette.statusAmber)
                            .padding(.top, 1)

                        Text("检测到当前为速度模式，请切换为踏频模式")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(VeloPalette.statusAmber)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                } else if activeConnectionState == .bluetoothUnavailable {
                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(VeloPalette.statusAmber)
                            .padding(.top, 1)

                        Text("系统蓝牙未开启或未授予蓝牙权限，请在系统设置中开启后重试")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                }

                HairlineDivider(axis: .horizontal)

                // 核心读数双列：实时踏频校验 ｜ 精准电池电量（0–100%）
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("实时踏频")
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

                        Text("手转曲柄即时验证")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)

                    HairlineDivider(axis: .vertical)
                        .padding(.vertical, 14)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("电池电量")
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

                        Text(batteryUpdatedText(for: sensor.lastBatteryUpdatedAt))
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                }

                HairlineDivider(axis: .horizontal)

                // 操作行：重新连接 / 解除绑定
                if !isRidingSessionActive {
                    Button {
                        HapticFeedback.light()
                        startVerificationConnection(to: sensor)
                    } label: {
                        HStack {
                            Text(activeConnectionState == .connecting ? "正在连接" : "重新连接")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(VeloPalette.cyclingOrange)

                            Spacer()

                            if activeConnectionState == .connecting {
                                ProgressView()
                                    .tint(VeloPalette.cyclingOrange)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                    .disabled(activeConnectionState == .connecting)

                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)
                }

                Button(role: .destructive) {
                    HapticFeedback.light()
                    isUnbindAlertPresented = true
                } label: {
                    HStack {
                        Text("解除绑定")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(VeloPalette.destructiveRed)

                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
            }
            .veloCardChrome(cornerRadius: 20)

            sectionFooter("转动曲柄即可实时核验踏频与精准电量；离开此页面后将自动断开蓝牙连接，保障传感器正常休眠。")
        }
    }

    // MARK: - 扫描附近踏频传感器卡片

    private var nearbySensorsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionEyebrow("附近踏频传感器")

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
                        Image(systemName: isScanning ? "stop.circle" : "dot.radiowaves.left.and.right")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(VeloPalette.cyclingOrange)
                            .frame(width: 24)

                        Text(isScanning ? "停止扫描" : "扫描附近传感器")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(VeloPalette.primaryText)

                        Spacer()

                        if isScanning {
                            ProgressView()
                                .tint(VeloPalette.cyclingOrange)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 54)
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
                } else {
                    HairlineDivider(axis: .horizontal)
                        .padding(.leading, 16)

                    HStack {
                        Text(scanPlaceholderText)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineSpacing(3)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                }
            }
            .veloCardChrome(cornerRadius: 20)

            sectionFooter("仅列出广播标准 BLE 踏频服务（0x1816）的设备并按距离从近到远排序；必须手动点击才会绑定，骑行时绝不误连他人传感器。")
        }
    }

    private func discoveredSensorRow(_ sensor: DiscoveredCadenceSensor) -> some View {
        let isAlreadyBound = pairedSensor?.peripheralUUID == sensor.peripheralUUID
        let signal = signalStrengthDescription(for: sensor.rssi)

        return Button {
            HapticFeedback.medium()
            pairAndConnect(sensor)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(sensor.name)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                        .lineLimit(1)

                    Text("\(signal.label) · \(sensor.rssi) dBm")
                        .font(.system(size: 12, weight: .medium))
                        .fontWidth(.condensed)
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.secondaryText)
                }

                Spacer(minLength: 8)

                if isAlreadyBound {
                    Text("已绑定")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.cyclingOrange)
                } else {
                    SignalBarsIndicator(level: signal.bars)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
        .disabled(isRidingSessionActive)
    }

    private var scanPlaceholderText: String {
        if isRidingSessionActive {
            return "骑行进行中暂不支持更换踏频传感器，请结束当前骑行后操作。"
        }
        if isScanning {
            return "正在搜索附近踏频传感器，请先转动曲柄唤醒设备。"
        }
        return "点击上方按钮搜索附近踏频传感器，按信号强弱自动排序。"
    }

    // MARK: - 业务动作与省电生命周期管理

    private func startScanning() {
        guard !isRidingSessionActive else { return }
        stopVerificationTasks()
        isScanning = true
        discoveredSensors = []

        let service = cadenceService
        scanTask?.cancel()
        scanTask = Task { @MainActor in
            let stream = await service.startScanning()
            for await list in stream {
                guard !Task.isCancelled else { break }
                discoveredSensors = list
            }
            if !Task.isCancelled {
                isScanning = false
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

        verificationConnectionState = .connecting
        verificationCadence = nil
        verificationBatteryLevel = sensor.lastBatteryLevel
        verificationProcessor.reset()

        let service = cadenceService
        let store = settingsStore
        let expectedUUID = sensor.peripheralUUID
        verificationTask = Task { @MainActor in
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

            do {
                let stream = try await service.connect(to: sensor)
                startCoastingTickTask()
                for await sample in stream {
                    guard !Task.isCancelled else { break }
                    handleVerificationSample(sample, expectedUUID: expectedUUID)
                }
            } catch {
                if !Task.isCancelled {
                    verificationConnectionState = .disconnected
                }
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

        if sample.connectionState == .wrongModeSpeedOnly {
            verificationProcessor.resetAnchorForResumeOrReconnect()
            verificationCadence = nil
            return
        }

        if let crank = sample.crankMeasurement {
            let snapshot = verificationProcessor.ingest(crank, at: sample.timestamp)
            verificationCadence = snapshot.currentCadence
        } else if let rpm = sample.currentCadence {
            verificationCadence = rpm
        }
    }

    private func startCoastingTickTask() {
        coastingTickTask?.cancel()
        coastingTickTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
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
        let clamped = min(100, max(0, level))
        verificationBatteryLevel = clamped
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

    private func unbindPairedSensor() {
        stopScanning()
        stopVerificationTasks()
        verificationConnectionState = .disconnected
        verificationCadence = nil
        verificationBatteryLevel = nil
        settingsStore.settings.pairedCadenceSensor = nil

        let service = cadenceService
        Task {
            await service.setBatteryLevelHandler(nil)
            await service.disconnect()
        }
    }

    private func stopVerificationTasks() {
        verificationTask?.cancel()
        verificationTask = nil
        coastingTickTask?.cancel()
        coastingTickTask = nil
    }

    /// 休眠保护铁律：离开页面时立即停扫；若当前未在活跃骑行，强制物理断开 BLE 连接，绝不后台挂链阻碍休眠。
    private func cleanupOnDisappear() {
        isScanning = false
        scanTask?.cancel()
        scanTask = nil
        stopVerificationTasks()

        let keepSessionAlive = isRidingSessionActive
        let service = cadenceService
        Task {
            await service.stopScanning()
            if !keepSessionAlive {
                await service.setBatteryLevelHandler(nil)
                await service.disconnect()
            }
        }
    }

    // MARK: - 文案与视觉辅助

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

    private func connectionStatusDisplay(
        for state: CadenceSensorConnectionState
    ) -> (text: String, dotColor: Color, textColor: Color) {
        switch state {
        case .connected:
            return ("已连接", VeloPalette.statusGreen, VeloPalette.statusGreen)
        case .connecting:
            return ("连接中", VeloPalette.cyclingOrange, VeloPalette.cyclingOrange)
        case .scanning:
            return ("搜索中", VeloPalette.cyclingOrange, VeloPalette.cyclingOrange)
        case .wrongModeSpeedOnly:
            return ("速度模式", VeloPalette.statusAmber, VeloPalette.statusAmber)
        case .bluetoothUnavailable:
            return ("蓝牙不可用", VeloPalette.statusAmber, VeloPalette.statusAmber)
        case .disconnected:
            return ("未连接", VeloPalette.secondaryText.opacity(0.45), VeloPalette.secondaryText)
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

    private func batteryUpdatedText(for updatedAt: Date?) -> String {
        guard let updatedAt else { return "连接后读取电量" }
        let elapsed = Date().timeIntervalSince(updatedAt)
        if elapsed >= -5 && elapsed < 60 {
            return "刚刚更新"
        }
        return "更新于 \(RideMetricsFormatter.relativeRideDate(updatedAt))"
    }

    private func signalStrengthDescription(for rssi: Int) -> (label: String, bars: Int) {
        let normalized = CadenceDiscoveryFilter.normalizedRSSI(rssi)
        if normalized >= -65 {
            return ("信号强", 3)
        }
        if normalized >= -82 {
            return ("信号中", 2)
        }
        return ("信号弱", 1)
    }
}

/// 极简三格信号强度指示条（无花哨特效）。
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

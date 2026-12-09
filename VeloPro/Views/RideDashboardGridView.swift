//
//  RideDashboardGridView.swift
//  VeloPro
//
//  全屏大字码表（顶部移动时间与收起/锁屏按钮、中央主速度与下方指标网格）。
//

import Foundation
import SwiftUI

/// 码表主速度位显示模式（默认展示移动平均速度，轻点可切换查看实时瞬时速度）。
nonisolated enum RideSpeedDisplayMode: Equatable, Sendable {
    case average
    case current

    static let defaultMode: RideSpeedDisplayMode = .average

    var label: String {
        switch self {
        case .average:
            "平均速度 km/h"
        case .current:
            "实时速度 km/h"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .average:
            "平均速度，轻点切换实时速度"
        case .current:
            "实时速度，轻点切换平均速度"
        }
    }

    mutating func toggle() {
        self = (self == .average) ? .current : .average
    }

    func resolvedSpeedMetersPerSecond(
        averageMovingSpeed: Double,
        currentSpeed: Double
    ) -> Double {
        switch self {
        case .average:
            averageMovingSpeed
        case .current:
            currentSpeed
        }
    }
}

struct RideDashboardGridView: View {
    let liveState: LiveRideState
    let settings: RideSettings
    let isScreenLocked: Bool
    let onCollapseToMap: () -> Void
    let onLockScreen: () -> Void
    let onOpenSettings: () -> Void

    @State private var speedDisplayMode: RideSpeedDisplayMode = .defaultMode

    init(
        liveState: LiveRideState,
        settings: RideSettings,
        isScreenLocked: Bool = false,
        onCollapseToMap: @escaping () -> Void = {},
        onLockScreen: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.liveState = liveState
        self.settings = settings
        self.isScreenLocked = isScreenLocked
        self.onCollapseToMap = onCollapseToMap
        self.onLockScreen = onLockScreen
        self.onOpenSettings = onOpenSettings
    }

    private var currentHeartRateZone: HeartRateZone? {
        guard liveState.heartRateSignalStatus == .active,
              let hr = liveState.currentHeartRate else {
            return nil
        }
        return settings.heartRateZone(for: hr)
    }

    private var displayedSpeed: Double {
        speedDisplayMode.resolvedSpeedMetersPerSecond(
            averageMovingSpeed: liveState.averageMovingSpeed,
            currentSpeed: liveState.currentSpeed
        )
    }

    private var pausedStatusText: String? {
        switch liveState.state {
        case .autoPaused:
            return "自动暂停"
        case .manualPaused:
            return "已暂停"
        case .idle, .riding, .finished:
            return nil
        }
    }

    private var shouldShowCadenceRow: Bool {
        settings.activeCadenceSensor != nil || liveState.currentCadence != nil
    }

    var body: some View {
        GeometryReader { proxy in
            let isCompactHeight = proxy.size.height < 560
            let showCadence = shouldShowCadenceRow
            let heroFontSize: CGFloat = if showCadence {
                isCompactHeight ? 82 : 98
            } else {
                isCompactHeight ? 96 : 112
            }
            let metricFontSize: CGFloat = if showCadence {
                isCompactHeight ? 38 : 48
            } else {
                isCompactHeight ? 44 : 54
            }
            let rowSpacing: CGFloat = if showCadence {
                isCompactHeight ? 20 : 32
            } else {
                isCompactHeight ? 30 : 44
            }

            VStack(spacing: 0) {
                topBar
                    .padding(.top, 8)

                Spacer(minLength: isCompactHeight ? 14 : (showCadence ? 24 : 40))

                heroSpeedBlock(fontSize: heroFontSize)

                Spacer(minLength: isCompactHeight ? 18 : (showCadence ? 30 : 48))

                VStack(spacing: rowSpacing) {
                    // 第一行：距离 km ｜ 心率 次/分
                    HStack(alignment: .top, spacing: 20) {
                        largeMetricColumn(
                            value: RideMetricsFormatter.distanceKm(liveState.totalDistance),
                            label: "距离 km",
                            fontSize: metricFontSize
                        )

                        heartRateMetricColumn(fontSize: metricFontSize)
                    }

                    // 第二行：估算功率 W ｜ 海拔爬升 m
                    HStack(alignment: .top, spacing: 20) {
                        largeMetricColumn(
                            value: RideMetricsFormatter.powerWatts(liveState.currentPower),
                            label: "估算功率 W",
                            fontSize: metricFontSize
                        )

                        largeMetricColumn(
                            value: RideMetricsFormatter.elevationMeters(liveState.totalElevationGain),
                            label: "海拔爬升 m",
                            fontSize: metricFontSize
                        )
                    }

                    // 第三行（仅已绑定踏频传感器或存在踏频读数时展示）：实时踏频 ｜ 平均踏频
                    if showCadence {
                        HStack(alignment: .top, spacing: 20) {
                            cadenceMetricColumn(fontSize: metricFontSize)
                            averageCadenceMetricColumn(fontSize: metricFontSize)
                        }
                    }
                }
                .padding(.horizontal, 24)

                Spacer(minLength: isCompactHeight ? 14 : (showCadence ? 24 : 36))
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background(VeloPalette.canvas)
        }
    }

    // MARK: - 顶部栏：左上角平时留白（暂停态低调橙字）｜ 居中 28pt 00:00:00 ｜ 右上角 ↙↗ 收起与锁屏

    private var topBar: some View {
        ZStack {
            HStack(spacing: 0) {
                if let pausedStatusText {
                    Text(pausedStatusText)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.cyclingOrange)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    if liveState.state.isActiveSession {
                        if !isScreenLocked {
                            Button {
                                HapticFeedback.light()
                                onOpenSettings()
                            } label: {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Color.secondary)
                                    .frame(width: 34, height: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.veloTactilePress)
                            .accessibilityLabel("打开设置")
                        }

                        Button {
                            guard !isScreenLocked else { return }
                            onLockScreen()
                        } label: {
                            Image(systemName: isScreenLocked ? "lock.fill" : "lock.open")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(isScreenLocked ? VeloPalette.cyclingOrange : Color.secondary)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.veloTactilePress)
                        .disabled(isScreenLocked)
                        .accessibilityLabel(isScreenLocked ? "屏幕已锁定" : "锁定防误触")
                    }

                    Button {
                        guard !isScreenLocked else { return }
                        HapticFeedback.light()
                        onCollapseToMap()
                    } label: {
                        DiagonalResizeGlyph(mode: .collapse, size: 18)
                            .foregroundStyle(isScreenLocked ? Color.secondary.opacity(0.45) : Color.primary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.veloTactilePress)
                    .disabled(isScreenLocked)
                    .accessibilityLabel("收起回地图视图")
                }
            }

            Text(RideMetricsFormatter.duration(liveState.movingTime))
                .font(.system(size: 28, weight: .bold, design: .default))
                .fontWidth(.condensed)
                .monospacedDigit()
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 44)
    }

    // MARK: - 中央主速度（轻点切换均速与实时速度）

    private func heroSpeedBlock(fontSize: CGFloat) -> some View {
        Button {
            guard !isScreenLocked else { return }
            HapticFeedback.light()
            withAnimation(.easeInOut(duration: 0.18)) {
                speedDisplayMode.toggle()
            }
        } label: {
            VStack(spacing: 5) {
                Text(RideMetricsFormatter.speedKmh(displayedSpeed))
                    .font(.system(size: fontSize, weight: .bold, design: .default))
                    .fontWidth(.condensed)
                    .monospacedDigit()
                    .tracking(-1.5)
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text(speedDisplayMode.label)
                    .font(.system(size: 13, weight: .regular))
                    .tracking(0.6)
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isScreenLocked)
        .accessibilityLabel(speedDisplayMode.accessibilityLabel)
    }

    // MARK: - 两列指标网格

    private func largeMetricColumn(
        value: String,
        label: String,
        fontSize: CGFloat
    ) -> some View {
        VStack(spacing: 5) {
            Text(value)
                .font(.system(size: fontSize, weight: .bold, design: .default))
                .fontWidth(.condensed)
                .monospacedDigit()
                .tracking(-0.5)
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.65)

            Text(label)
                .font(.system(size: 13, weight: .regular))
                .tracking(0.6)
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
    }

    private func heartRateMetricColumn(fontSize: CGFloat) -> some View {
        let displayHR: Int? = liveState.heartRateSignalStatus == .active ? liveState.currentHeartRate : nil
        let zoneColor = currentHeartRateZone.map { VeloPalette.heartRateZoneColor($0) }

        return VStack(spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                if let zoneColor {
                    Circle()
                        .fill(zoneColor)
                        .frame(width: 6, height: 6)
                }

                Text(RideMetricsFormatter.heartRate(displayHR))
                    .font(.system(size: fontSize, weight: .bold, design: .default))
                    .fontWidth(.condensed)
                    .monospacedDigit()
                    .tracking(-0.5)
                    .foregroundStyle(
                        displayHR == nil
                            ? VeloPalette.secondaryText.opacity(0.55)
                            : VeloPalette.primaryText
                    )
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
            }

            Text("心率 次/分")
                .font(.system(size: 13, weight: .regular))
                .tracking(0.6)
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
    }

    private func cadenceMetricColumn(fontSize: CGFloat) -> some View {
        let cadenceValue = liveState.currentCadence
        let isSpeedModeError = liveState.cadenceConnectionState == .wrongModeSpeedOnly
        let labelText: String = switch liveState.cadenceConnectionState {
        case .wrongModeSpeedOnly:
            "模式不符"
        case .bluetoothUnavailable:
            "踏频 · 蓝牙不可用"
        case .connecting where cadenceValue == nil:
            "踏频 · 连接中"
        default:
            "踏频 RPM"
        }
        let labelColor: Color = isSpeedModeError
            ? VeloPalette.statusAmber
            : VeloPalette.secondaryText

        return VStack(spacing: 5) {
            VeloMetricValueText(
                value: RideMetricsFormatter.cadence(cadenceValue),
                unit: nil,
                valueFontSize: fontSize,
                valueWeight: .bold,
                valueColor: cadenceValue == nil
                    ? VeloPalette.secondaryText.opacity(0.55)
                    : VeloPalette.primaryText
            )

            Text(labelText)
                .font(.system(size: 13, weight: isSpeedModeError ? .semibold : .regular))
                .tracking(0.6)
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
    }

    private func averageCadenceMetricColumn(fontSize: CGFloat) -> some View {
        let avgCadence = liveState.averageCadence

        return VStack(spacing: 5) {
            VeloMetricValueText(
                value: RideMetricsFormatter.cadence(avgCadence),
                unit: nil,
                valueFontSize: fontSize,
                valueWeight: .bold,
                valueColor: avgCadence == nil
                    ? VeloPalette.secondaryText.opacity(0.55)
                    : VeloPalette.primaryText
            )

            Text("平均踏频 RPM")
                .font(.system(size: 13, weight: .regular))
                .tracking(0.6)
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    let state = LiveRideState()
    state.state = .riding
    state.currentSpeed = 31.4 / 3.6
    state.movingTime = 4328
    state.elapsedTime = 4610
    state.totalDistance = 35_420
    state.currentHeartRate = 158
    state.averageHeartRate = 148
    state.maxHeartRate = 176
    state.heartRateSignalStatus = .active
    state.currentPower = 214
    state.averagePower = 188
    state.averageMovingSpeed = 29.5 / 3.6
    state.maxSpeed = 46.8 / 3.6
    state.currentGrade = 3.4
    state.totalElevationGain = 412
    state.activeCalories = 684

    return RideDashboardGridView(liveState: state, settings: .default)
}

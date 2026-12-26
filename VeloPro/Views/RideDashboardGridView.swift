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
    @Binding var speedDisplayMode: RideSpeedDisplayMode
    let isScreenLocked: Bool
    let onCollapseToMap: () -> Void
    let onLockScreen: () -> Void
    let onLockedTap: () -> Void
    let onOpenSettings: () -> Void

    init(
        liveState: LiveRideState,
        settings: RideSettings,
        speedDisplayMode: Binding<RideSpeedDisplayMode> = .constant(.defaultMode),
        isScreenLocked: Bool = false,
        onCollapseToMap: @escaping () -> Void = {},
        onLockScreen: @escaping () -> Void = {},
        onLockedTap: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.liveState = liveState
        self.settings = settings
        self._speedDisplayMode = speedDisplayMode
        self.isScreenLocked = isScreenLocked
        self.onCollapseToMap = onCollapseToMap
        self.onLockScreen = onLockScreen
        self.onLockedTap = onLockedTap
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
            let showCadence = shouldShowCadenceRow
            let isUltraCompactCadence = showCadence && proxy.size.height < 540
            let isCompactHeight = showCadence ? (proxy.size.height < 620) : (proxy.size.height < 560)
            let heroFontSize: CGFloat = if showCadence {
                if isUltraCompactCadence { 68 } else { isCompactHeight ? 80 : 96 }
            } else {
                isCompactHeight ? 94 : 112
            }
            let metricFontSize: CGFloat = if showCadence {
                if isUltraCompactCadence { 34 } else { isCompactHeight ? 38 : 46 }
            } else {
                isCompactHeight ? 44 : 54
            }
            let cellVerticalPadding: CGFloat = if showCadence {
                if isUltraCompactCadence { 10 } else { isCompactHeight ? 14 : 20 }
            } else {
                isCompactHeight ? 18 : 26
            }
            let topSpacerMin: CGFloat = if isUltraCompactCadence { 6 } else if isCompactHeight { 8 } else { showCadence ? 12 : 24 }
            let midSpacerMin: CGFloat = if isUltraCompactCadence { 6 } else if isCompactHeight { 10 } else { showCadence ? 14 : 24 }

            VStack(spacing: 0) {
                if pausedStatusText != nil {
                    Rectangle()
                        .fill(VeloPalette.pausedYellow)
                        .frame(height: 3)
                        .accessibilityHidden(true)
                }

                topBar
                    .padding(.top, pausedStatusText != nil ? 5 : 8)
                    .padding(.bottom, 6)

                HairlineDivider(axis: .horizontal)

                Spacer(minLength: topSpacerMin)

                heroSpeedBlock(fontSize: heroFontSize)

                Spacer(minLength: midSpacerMin)

                HairlineDivider(axis: .horizontal)

                VStack(spacing: 0) {
                    // 第一行：距离 km ｜ 心率 次/分
                    HStack(spacing: 0) {
                        largeMetricColumn(
                            value: RideMetricsFormatter.distanceKm(liveState.totalDistance),
                            label: "距离 km",
                            fontSize: metricFontSize
                        )
                        .padding(.vertical, cellVerticalPadding)

                        HairlineDivider(axis: .vertical)

                        heartRateMetricColumn(fontSize: metricFontSize, isCompactHeight: isCompactHeight)
                            .padding(.vertical, cellVerticalPadding)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    HairlineDivider(axis: .horizontal)

                    // 第二行：估算功率 W ｜ 累计爬升 m
                    HStack(spacing: 0) {
                        largeMetricColumn(
                            value: RideMetricsFormatter.powerWatts(liveState.currentPower),
                            label: "估算功率 W",
                            fontSize: metricFontSize
                        )
                        .padding(.vertical, cellVerticalPadding)

                        HairlineDivider(axis: .vertical)

                        largeMetricColumn(
                            value: RideMetricsFormatter.elevationMeters(liveState.totalElevationGain),
                            label: "累计爬升 m",
                            fontSize: metricFontSize
                        )
                        .padding(.vertical, cellVerticalPadding)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    // 第三行（仅已绑定踏频传感器或存在踏频读数时展示）：实时踏频 ｜ 平均踏频
                    if showCadence {
                        HairlineDivider(axis: .horizontal)

                        HStack(spacing: 0) {
                            cadenceMetricColumn(fontSize: metricFontSize)
                                .padding(.vertical, cellVerticalPadding)

                            HairlineDivider(axis: .vertical)

                            averageCadenceMetricColumn(fontSize: metricFontSize)
                                .padding(.vertical, cellVerticalPadding)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HairlineDivider(axis: .horizontal)

                Spacer(minLength: isCompactHeight ? 8 : 14)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background(Color(uiColor: .systemBackground))
        }
    }

    // MARK: - 顶部栏：左上角平时留白（暂停态亮黄高对比徽标）｜ 居中 28pt 00:00:00 ｜ 右上角设置、锁屏与收起

    private var topBar: some View {
        HStack(spacing: 6) {
            Group {
                if let pausedStatusText {
                    Text(pausedStatusText)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(VeloPalette.pausedYellow, in: Capsule())
                        .lineLimit(1)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            Text(RideMetricsFormatter.duration(liveState.movingTime))
                .font(VeloTypography.liveTimerMetric(size: 28, weight: .semibold))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.62)
                .layoutPriority(1)

            HStack(spacing: 0) {
                if liveState.state.isActiveSession {
                    if !isScreenLocked {
                        Button {
                            HapticFeedback.light()
                            onOpenSettings()
                        } label: {
                            Image(systemName: "gearshape")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(VeloPalette.primaryText)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.veloTactilePress)
                        .accessibilityLabel("打开设置")
                    }

                    Button {
                        if isScreenLocked {
                            onLockedTap()
                        } else {
                            onLockScreen()
                        }
                    } label: {
                        Image(systemName: isScreenLocked ? "lock.fill" : "lock.open")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isScreenLocked ? VeloPalette.statusAmber : VeloPalette.primaryText)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.veloTactilePress)
                    .accessibilityLabel(isScreenLocked ? "屏幕已锁定，长按底部解锁" : "锁定防误触")
                }

                Button {
                    guard !isScreenLocked else { return }
                    HapticFeedback.light()
                    onCollapseToMap()
                } label: {
                    DiagonalResizeGlyph(mode: .collapse, size: 17)
                        .foregroundStyle(isScreenLocked ? VeloPalette.secondaryText.opacity(0.4) : VeloPalette.primaryText)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress)
                .disabled(isScreenLocked)
                .accessibilityLabel("收起回地图视图")
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 12)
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
                    .font(VeloTypography.liveTimerMetric(size: fontSize, weight: .semibold))
                    .tracking(-1.0)
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text(speedDisplayMode.label)
                    .font(.system(size: 13, weight: .medium))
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
        VeloLabeledMetricBlock(
            label: label,
            value: value,
            order: .valueAboveLabel,
            alignment: .center,
            valueSize: fontSize,
            valueWeight: .semibold,
            valueTracking: -0.4,
            labelWeight: .regular,
            valueColor: VeloPalette.primaryText,
            isLiveTicking: true
        )
        .padding(.horizontal, 12)
    }

    private func heartRateMetricColumn(fontSize: CGFloat, isCompactHeight: Bool) -> some View {
        let displayHR: Int? = liveState.heartRateSignalStatus == .active ? liveState.currentHeartRate : nil
        let activeZone = currentHeartRateZone
        let zoneColor = activeZone.map { VeloPalette.heartRateZoneColor($0) }
        let dotSize: CGFloat = isCompactHeight ? 9 : 10

        return VStack(alignment: .center, spacing: 5) {
            HStack(alignment: .center, spacing: 7) {
                if let zoneColor {
                    Circle()
                        .fill(zoneColor)
                        .frame(width: dotSize, height: dotSize)
                }

                VeloCondensedValueText(
                    text: RideMetricsFormatter.heartRate(displayHR),
                    size: fontSize,
                    weight: .semibold,
                    tracking: -0.4,
                    color: displayHR == nil
                        ? VeloPalette.secondaryText.opacity(0.55)
                        : VeloPalette.primaryText,
                    minimumScaleFactor: 0.65,
                    isLiveTicking: true
                )
            }

            HStack(alignment: .center, spacing: 5) {
                VeloMetricCaptionText(
                    text: "心率 bpm",
                    size: 12.5,
                    weight: .regular,
                    color: VeloPalette.secondaryText,
                    useSystemFont: true
                )

                if let activeZone, let zoneColor {
                    Text(activeZone.rawValue)
                        .font(.system(size: 11, weight: .bold, design: .default))
                        .foregroundStyle(zoneColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(zoneColor.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 12)
    }

    private func cadenceMetricColumn(fontSize: CGFloat) -> some View {
        let cadenceValue = liveState.currentCadence
        let isSpeedModeError = liveState.cadenceConnectionState == .wrongModeSpeedOnly
        let labelText: String = switch liveState.cadenceConnectionState {
        case .wrongModeSpeedOnly:
            "模式不符"
        case .bluetoothUnavailable:
            "踏频 · 蓝牙关闭"
        case .connecting where cadenceValue == nil:
            "踏频 · 连接中"
        default:
            "踏频 RPM"
        }
        let labelColor: Color = isSpeedModeError
            ? VeloPalette.statusAmber
            : VeloPalette.secondaryText

        return VeloLabeledMetricBlock(
            label: labelText,
            value: RideMetricsFormatter.cadence(cadenceValue),
            order: .valueAboveLabel,
            alignment: .center,
            valueSize: fontSize,
            valueWeight: .semibold,
            labelWeight: isSpeedModeError ? .semibold : .regular,
            labelColor: labelColor,
            placeholderDimOpacity: 0.55,
            isLiveTicking: true
        )
        .padding(.horizontal, 12)
    }

    private func averageCadenceMetricColumn(fontSize: CGFloat) -> some View {
        VeloLabeledMetricBlock(
            label: "平均踏频 RPM",
            value: RideMetricsFormatter.cadence(liveState.averageCadence),
            order: .valueAboveLabel,
            alignment: .center,
            valueSize: fontSize,
            valueWeight: .semibold,
            labelWeight: .regular,
            placeholderDimOpacity: 0.55,
            isLiveTicking: true
        )
        .padding(.horizontal, 12)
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

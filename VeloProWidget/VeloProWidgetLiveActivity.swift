//
//  VeloProWidgetLiveActivity.swift
//  VeloProWidget
//

import ActivityKit
import SwiftUI
import WidgetKit

/// 1:1 对齐 Strava 灵动岛与锁屏实时活动的高对比纯色色板（零渐变、零阴影、零 Emoji）。
private enum LiveActivityPalette {
    static let cyclingOrange = Color(red: 252.0 / 255.0, green: 76.0 / 255.0, blue: 2.0 / 255.0)
    static let stravaYellow = Color(red: 1.0, green: 208.0 / 255.0, blue: 0.0)
    static let pureBlack = Color.black
    static let titleGray = Color(white: 0.72)
    static let labelGray = Color(white: 0.68)
}

struct VeloProWidgetLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RideActivityAttributes.self) { context in
            RideLockScreenBannerView(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(LiveActivityPalette.pureBlack)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.trailing) {
                    expandedTrailingBadge(for: context.state.status)
                        .padding(.top, 2)
                        .padding(.trailing, 6)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        expandedStatusTitle(for: context.state.status, isStale: context.isStale)
                        StravaRideMetricsRow(
                            state: context.state,
                            isCompactCanvas: true,
                            isStale: context.isStale
                        )
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                }
            } compactLeading: {
                Group {
                    if context.state.status.isPaused {
                        StravaPausedBadge(diameter: 18)
                    } else {
                        Image(systemName: "bicycle")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(LiveActivityPalette.cyclingOrange)
                    }
                }
                .padding(.leading, 2)
            } compactTrailing: {
                Text(context.state.formattedAverageSpeed)
                    .font(.system(size: 14, weight: .bold, design: .default))
                    .fontWidth(.condensed)
                    .monospacedDigit()
                    .foregroundStyle(context.isStale ? LiveActivityPalette.titleGray : .white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .allowsTightening(true)
                    .padding(.trailing, 2)
            } minimal: {
                if context.state.status.isPaused {
                    StravaPausedBadge(diameter: 18)
                } else {
                    Image(systemName: "bicycle")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(LiveActivityPalette.cyclingOrange)
                }
            }
            .keylineTint(
                context.state.status.isPaused
                    ? LiveActivityPalette.stravaYellow
                    : LiveActivityPalette.cyclingOrange
            )
        }
    }

    @ViewBuilder
    private func expandedTrailingBadge(for status: RideActivityStatus) -> some View {
        if status.isPaused {
            StravaPausedBadge(diameter: 26)
        } else {
            Image(systemName: "bicycle")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(LiveActivityPalette.cyclingOrange)
        }
    }

    @ViewBuilder
    private func expandedStatusTitle(for status: RideActivityStatus, isStale: Bool) -> some View {
        if isStale {
            Text("等待数据同步")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(LiveActivityPalette.titleGray)
                .lineLimit(1)
        } else if status.isPaused {
            Text(status.statusTitle)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(LiveActivityPalette.stravaYellow)
                .lineLimit(1)
        } else {
            Text(status.statusTitle)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(LiveActivityPalette.titleGray)
                .lineLimit(1)
        }
    }
}

// MARK: - Strava 实心亮黄圆形暂停标（#FFD000 圆底 + 黑色粗双竖线）

private struct StravaPausedBadge: View {
    let diameter: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(LiveActivityPalette.stravaYellow)
                .frame(width: diameter, height: diameter)

            HStack(spacing: max(1.8, diameter * 0.13)) {
                RoundedRectangle(cornerRadius: max(0.8, diameter * 0.04), style: .continuous)
                    .fill(LiveActivityPalette.pureBlack)
                    .frame(width: max(2.2, diameter * 0.145), height: diameter * 0.44)
                RoundedRectangle(cornerRadius: max(0.8, diameter * 0.04), style: .continuous)
                    .fill(LiveActivityPalette.pureBlack)
                    .frame(width: max(2.2, diameter * 0.145), height: diameter * 0.44)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 锁屏实时活动横幅（骑行中纯黑高对比 / 暂停态两段式亮黄撞色通栏）

private struct RideLockScreenBannerView: View {
    let state: RideActivityAttributes.ContentState
    var isStale: Bool = false

    var body: some View {
        if state.status.isPaused {
            pausedBanner
        } else {
            ridingBanner
        }
    }

    private var pausedBanner: some View {
        VStack(spacing: 0) {
            // 顶部通栏 Strava 亮黄顶条（约 40pt）：居中纯黑 Semibold 文案 + 最右侧纯黑极简单车标
            ZStack {
                Text(isStale ? "\(state.status.statusTitle) · 等待同步" : state.status.statusTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(LiveActivityPalette.pureBlack)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 44)

                HStack {
                    Spacer(minLength: 0)
                    Image(systemName: "bicycle")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(LiveActivityPalette.pureBlack)
                }
                .padding(.horizontal, 18)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(LiveActivityPalette.stravaYellow)

            // 下半区纯黑底高对比 3 列大字
            StravaRideMetricsRow(state: state, isCompactCanvas: false, isStale: isStale)
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 18)
                .frame(maxWidth: .infinity)
                .background(LiveActivityPalette.pureBlack)
        }
        .frame(maxWidth: .infinity)
        .background(LiveActivityPalette.pureBlack)
    }

    private var ridingBanner: some View {
        VStack(spacing: 12) {
            ZStack {
                Text(isStale ? "等待数据同步" : state.status.statusTitle)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(LiveActivityPalette.titleGray)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 36)

                HStack {
                    Spacer(minLength: 0)
                    Image(systemName: "bicycle")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(LiveActivityPalette.cyclingOrange)
                }
            }
            .frame(height: 24)

            StravaRideMetricsRow(state: state, isCompactCanvas: false, isStale: isStale)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity)
        .background(LiveActivityPalette.pureBlack)
    }
}

// MARK: - 统一核心 3 列大字指标行（时间 ｜ 平均速度 (km/h) ｜ 距离 (公里)）

private struct StravaRideMetricsRow: View {
    let state: RideActivityAttributes.ContentState
    var isCompactCanvas: Bool = false
    var isStale: Bool = false

    var body: some View {
        let sideValueSize: CGFloat = isCompactCanvas ? 24 : 26
        let centerValueSize: CGFloat = isCompactCanvas ? 34 : 38
        let labelSize: CGFloat = isCompactCanvas ? 11 : 12
        let labelTracking: CGFloat = isCompactCanvas ? 0.3 : 0.6

        VStack(spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                movingTimeCell(size: sideValueSize, minScale: 0.65)

                metricValueCell(
                    state.formattedAverageSpeed,
                    size: centerValueSize,
                    minScale: 0.72,
                    tracking: -0.8
                )

                metricValueCell(
                    state.formattedDistance,
                    size: sideValueSize,
                    minScale: 0.65
                )
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                metricLabelCell("时间", size: labelSize, tracking: labelTracking)
                metricLabelCell("平均速度 (km/h)", size: labelSize, tracking: labelTracking)
                metricLabelCell("距离 (公里)", size: labelSize, tracking: labelTracking)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func movingTimeCell(size: CGFloat, minScale: CGFloat) -> some View {
        if !state.status.isPaused, !isStale, let timerStart = state.movingTimerStartDate {
            Text(timerStart, style: .timer)
                .font(.system(size: size, weight: .bold, design: .default))
                .fontWidth(.condensed)
                .monospacedDigit()
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(1)
                .minimumScaleFactor(minScale)
                .allowsTightening(true)
                .frame(maxWidth: .infinity)
        } else {
            metricValueCell(
                state.formattedCompactMovingTime,
                size: size,
                minScale: minScale
            )
        }
    }

    private func metricValueCell(
        _ value: String,
        size: CGFloat,
        minScale: CGFloat,
        tracking: CGFloat = 0
    ) -> some View {
        Text(value)
            .font(.system(size: size, weight: .bold, design: .default))
            .fontWidth(.condensed)
            .monospacedDigit()
            .tracking(tracking)
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(minScale)
            .allowsTightening(true)
            .frame(maxWidth: .infinity)
    }

    private func metricLabelCell(
        _ label: String,
        size: CGFloat,
        tracking: CGFloat
    ) -> some View {
        Text(label)
            .font(.system(size: size, weight: .regular))
            .tracking(tracking)
            .foregroundStyle(LiveActivityPalette.labelGray)
            .lineLimit(1)
            .minimumScaleFactor(0.72)
            .allowsTightening(true)
            .frame(maxWidth: .infinity)
    }
}

// MARK: - 预览（无 Emoji，覆盖骑行中、自动暂停与手动暂停）

extension RideActivityAttributes {
    fileprivate static var preview: RideActivityAttributes {
        RideActivityAttributes(rideID: UUID(), startDate: .now)
    }
}

extension RideActivityAttributes.ContentState {
    fileprivate static var ridingSample: RideActivityAttributes.ContentState {
        RideActivityAttributes.ContentState(
            currentSpeedKmh: 28.4,
            averageSpeedKmh: 21.7,
            heartRateBpm: 154,
            isHeartRateValid: true,
            heartRateZone: .z4,
            distanceKm: 23.93,
            movingTimeSeconds: 5345,
            estimatedPowerWatts: 218,
            status: .riding
        )
    }

    fileprivate static var autoPausedSample: RideActivityAttributes.ContentState {
        RideActivityAttributes.ContentState(
            currentSpeedKmh: 0,
            averageSpeedKmh: 0.0,
            heartRateBpm: nil,
            isHeartRateValid: false,
            heartRateZone: nil,
            distanceKm: 0.00,
            movingTimeSeconds: 10,
            estimatedPowerWatts: 0,
            status: .autoPaused
        )
    }

    fileprivate static var manualPausedSample: RideActivityAttributes.ContentState {
        RideActivityAttributes.ContentState(
            currentSpeedKmh: 0,
            averageSpeedKmh: 24.3,
            heartRateBpm: 132,
            isHeartRateValid: true,
            heartRateZone: .z2,
            distanceKm: 12.40,
            movingTimeSeconds: 1840,
            estimatedPowerWatts: 0,
            status: .manualPaused
        )
    }
}

#Preview("锁屏横幅", as: .content, using: RideActivityAttributes.preview) {
    VeloProWidgetLiveActivity()
} contentStates: {
    RideActivityAttributes.ContentState.ridingSample
    RideActivityAttributes.ContentState.autoPausedSample
    RideActivityAttributes.ContentState.manualPausedSample
}

#Preview("灵动岛展开态", as: .dynamicIsland(.expanded), using: RideActivityAttributes.preview) {
    VeloProWidgetLiveActivity()
} contentStates: {
    RideActivityAttributes.ContentState.ridingSample
    RideActivityAttributes.ContentState.autoPausedSample
    RideActivityAttributes.ContentState.manualPausedSample
}

#Preview("灵动岛紧凑态", as: .dynamicIsland(.compact), using: RideActivityAttributes.preview) {
    VeloProWidgetLiveActivity()
} contentStates: {
    RideActivityAttributes.ContentState.ridingSample
    RideActivityAttributes.ContentState.autoPausedSample
}

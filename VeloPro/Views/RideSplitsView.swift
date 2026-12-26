//
//  RideSplitsView.swift
//  VeloPro
//
//  分段卡片（前 5 公里预览）与完整分段 Sheet。
//

import Foundation
import SwiftUI

struct RideSplitsView: View {
    let splits: [RideSplit]
    let isLoading: Bool

    @State private var isShowingAllSplits = false

    private var previewSplits: [RideSplit] {
        Array(splits.prefix(5))
    }

    private var canOpenSheet: Bool {
        !isLoading && !splits.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerButton

            if isLoading {
                RideDetailCard {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .frame(height: 64)
                }
            } else if splits.isEmpty {
                RideDetailCard {
                    Text("暂无分段数据")
                        .font(VeloTypography.body(size: 14, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Button {
                    HapticFeedback.light()
                    isShowingAllSplits = true
                } label: {
                    RideDetailCard {
                        previewSplitsTable
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看全部 \(splits.count) 段公里数据")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $isShowingAllSplits) {
            AllRideSplitsSheetView(splits: splits)
        }
    }

    @ViewBuilder
    private var headerButton: some View {
        if canOpenSheet {
            Button {
                HapticFeedback.light()
                isShowingAllSplits = true
            } label: {
                RideDetailSectionHeader("分段") {
                    Spacer(minLength: 8)
                    if splits.count > 5 {
                        Text("共 \(splits.count) 段")
                            .font(VeloTypography.metricLabel(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.secondaryText)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("分段，点击查看全部")
        } else {
            RideDetailSectionHeader("分段")
        }
    }

    private var maxPreviewSpeed: Double {
        previewSplits
            .map(\.averageSpeed)
            .filter { $0.isFinite && $0 > 0 }
            .max() ?? 0
    }

    private var hasAnyHeartRate: Bool {
        splits.contains { $0.averageHeartRate != nil }
    }

    private var previewSplitsTable: some View {
        let peakSpeed = maxPreviewSpeed
        let showHeartRate = hasAnyHeartRate
        return VStack(alignment: .leading, spacing: 13) {
            // 极简灰字表头：左对齐等宽列
            HStack(alignment: .center, spacing: 8) {
                Color.clear
                    .frame(width: 32, height: 1)

                Text("时间")
                    .frame(width: 68, alignment: .leading)

                Text("平均速度")
                    .frame(maxWidth: .infinity, alignment: .leading)

                if showHeartRate {
                    Text("心率")
                        .frame(width: 78, alignment: .trailing)
                }
            }
            .font(VeloTypography.metricLabel(size: 12, weight: .medium))
            .foregroundStyle(VeloPalette.secondaryText)
            .padding(.bottom, 2)

            ForEach(previewSplits) { split in
                previewSplitRow(split, maxSpeed: peakSpeed, showHeartRate: showHeartRate)
            }
        }
    }

    private func previewSplitRow(_ split: RideSplit, maxSpeed: Double, showHeartRate: Bool) -> some View {
        let indexText: String
        if split.isPartial {
            let km = split.distanceMeters / 1000.0
            indexText = km < 0.1
                ? String(format: "%.2f", max(0.01, km))
                : String(format: "%.1f", km)
        } else {
            indexText = "\(split.index)"
        }
        let durationText = RideMetricsFormatter.compactDuration(split.duration)
        let speedText = "\(RideMetricsFormatter.speedKmh(split.averageSpeed)) km/h"
        let hrText: String = if let hr = split.averageHeartRate {
            "\(hr) bpm"
        } else {
            "--"
        }
        let speedRatio: Double = if maxSpeed > 0, split.averageSpeed.isFinite, split.averageSpeed > 0 {
            min(max(split.averageSpeed / maxSpeed, 0.08), 1.0)
        } else {
            0
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(indexText)
                    .font(VeloTypography.body(size: 15, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(width: 32, alignment: .leading)

                Text(durationText)
                    .font(VeloTypography.custom(size: 16, weight: .semibold))
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(width: 68, alignment: .leading)

                Text(speedText)
                    .font(VeloTypography.custom(size: 16, weight: .semibold))
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if showHeartRate {
                    Text(hrText)
                        .font(VeloTypography.custom(size: 16, weight: .semibold))
                        .foregroundStyle(split.averageHeartRate == nil ? VeloPalette.secondaryText : VeloPalette.semanticHeartRate)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(width: 78, alignment: .trailing)
                }
            }
            .frame(minHeight: 22)

            if speedRatio > 0 {
                let isPeakSplit = speedRatio >= 0.999
                let barGradient = LinearGradient(
                    colors: isPeakSplit
                        ? [VeloPalette.athleticBlue.opacity(0.82), VeloPalette.athleticBlue]
                        : [VeloPalette.athleticBlue.opacity(0.45), VeloPalette.athleticBlue.opacity(0.78)],
                    startPoint: .leading,
                    endPoint: .trailing
                )

                GeometryReader { proxy in
                    let trackWidth = max(1, proxy.size.width)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(VeloPalette.athleticBlue.opacity(0.11))
                            .frame(height: 4)

                        Capsule()
                            .fill(barGradient)
                            .frame(width: max(8, trackWidth * CGFloat(speedRatio)), height: 4)
                    }
                }
                .frame(height: 4)
                .padding(.leading, 40)
            }
        }
    }
}

/// 完整 1~N 公里分段原生 Sheet（含时间、平均速度、心率、功率与净海拔变化列）。
struct AllRideSplitsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    let splits: [RideSplit]

    private var hasAnyHeartRate: Bool {
        splits.contains { $0.averageHeartRate != nil }
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                RideDetailCard(innerPadding: 14) {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(Array(splits.enumerated()), id: \.element.id) { idx, split in
                                if idx > 0 {
                                    HairlineDivider(axis: .horizontal)
                                        .opacity(0.28)
                                }
                                sheetSplitRow(split)
                            }
                        } header: {
                            VStack(spacing: 0) {
                                sheetHeaderRow
                                    .padding(.top, 2)
                                    .padding(.bottom, 10)
                                HairlineDivider(axis: .horizontal)
                                    .opacity(0.45)
                            }
                            .background(VeloPalette.cardSurface)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .background(VeloPalette.canvasBackground)
            .navigationTitle("全部分段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        HapticFeedback.light()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var sheetHeaderRow: some View {
        HStack(alignment: .bottom, spacing: 4) {
            Text("公里")
                .frame(width: 48, alignment: .leading)

            Text("时间")
                .frame(width: 48, alignment: .leading)

            VStack(alignment: .trailing, spacing: 1) {
                Text("均速")
                Text("km/h")
                    .font(VeloTypography.caption(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            if hasAnyHeartRate {
                VStack(alignment: .trailing, spacing: 1) {
                    Text("心率")
                    Text("bpm")
                        .font(VeloTypography.caption(size: 10, weight: .regular))
                        .foregroundStyle(.secondary.opacity(0.8))
                }
                .frame(width: 42, alignment: .trailing)
            }

            VStack(alignment: .trailing, spacing: 1) {
                Text("功率")
                Text("W")
                    .font(VeloTypography.caption(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
            .frame(width: 42, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 1) {
                Text("海拔")
                Text("m")
                    .font(VeloTypography.caption(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
            .frame(width: 42, alignment: .trailing)
        }
        .font(VeloTypography.metricLabel(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
    }

    private func sheetSplitRow(_ split: RideSplit) -> some View {
        let kmText: String = if split.isPartial {
            String(format: "%.2f", split.distanceMeters / 1000.0)
        } else {
            "\(split.index)"
        }
        let durationText = RideMetricsFormatter.compactDuration(split.duration)
        let speedText = RideMetricsFormatter.speedKmh(split.averageSpeed)
        let hrText = RideMetricsFormatter.heartRate(split.averageHeartRate)
        let powerText: String = if let avgPower = split.averagePower, avgPower.isFinite, avgPower > 0 {
            RideMetricsFormatter.powerWatts(avgPower)
        } else {
            "--"
        }
        let elevationText = RideMetricsFormatter.signedElevationDelta(split.elevationDelta)

        return HStack(alignment: .center, spacing: 4) {
            HStack(spacing: 2) {
                Text(kmText)
                    .font(VeloTypography.custom(size: 14, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                if split.isPartial {
                    Text("余")
                        .font(VeloTypography.caption(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(width: 48, alignment: .leading)

            Text(durationText)
                .font(VeloTypography.custom(size: 14, weight: .semibold))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 48, alignment: .leading)

            Text(speedText)
                .font(VeloTypography.custom(size: 14, weight: .semibold))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .trailing)

            if hasAnyHeartRate {
                Text(hrText)
                    .font(VeloTypography.custom(size: 14, weight: .semibold))
                    .foregroundStyle(split.averageHeartRate == nil ? VeloPalette.secondaryText : VeloPalette.semanticHeartRate)
                    .lineLimit(1)
                    .frame(width: 42, alignment: .trailing)
            }

            Text(powerText)
                .font(VeloTypography.custom(size: 14, weight: .medium))
                .foregroundStyle(powerText == "--" ? Color.secondary : Color.primary)
                .lineLimit(1)
                .frame(width: 42, alignment: .trailing)

            Text(elevationText)
                .font(VeloTypography.custom(size: 14, weight: .medium))
                .foregroundStyle(Int(split.elevationDelta.rounded()) == 0 ? Color.secondary : Color.primary)
                .lineLimit(1)
                .frame(width: 42, alignment: .trailing)
        }
        .frame(height: 42)
    }
}

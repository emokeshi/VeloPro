//
//  RideSplitsView.swift
//  VeloPro
//
//  苹果健身 1:1 风格“分段 >”圆角卡片 + 完整分段 Sheet：
//  - 卡片外左对齐可点击标题“分段 >”（带 chevron.right）
//  - 卡片内部默认仅收敛展示前 5 公里：灰字表头（时间 / 平均速度 / 心率）+ 自适应语义色等宽数字行
//  - 点击“分段 >”标题或整张卡片弹出原生 Sheet AllRideSplitsSheetView，完整展示 1~N 公里（含功率与净海拔变化列）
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
                        .font(.system(size: 14, weight: .regular))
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
                    .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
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
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("分段，点击查看全部")
        } else {
            RideDetailSectionHeader("分段")
        }
    }

    private var previewSplitsTable: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 极简灰字表头：与参考图严格对齐（左对齐列）
            HStack(alignment: .center, spacing: 8) {
                Color.clear
                    .frame(width: 26, height: 1)

                Text("时间")
                    .frame(width: 68, alignment: .leading)

                Text("平均速度")
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text("心率")
                    .frame(width: 92, alignment: .leading)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.bottom, 2)

            ForEach(previewSplits) { split in
                previewSplitRow(split)
            }
        }
    }

    private func previewSplitRow(_ split: RideSplit) -> some View {
        let indexText: String = if split.isPartial {
            String(format: "%.1f", split.distanceMeters / 1000.0)
        } else {
            "\(split.index)"
        }
        let durationText = RideMetricsFormatter.compactDuration(split.duration)
        let speedText = "\(RideMetricsFormatter.speedKmh(split.averageSpeed)) km/h"
        let hrText: String = if let hr = split.averageHeartRate {
            "\(hr) 次/分"
        } else {
            "--"
        }

        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(indexText)
                .font(.system(size: 15, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 26, alignment: .leading)

            Text(durationText)
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(VeloPalette.splitTimeText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 68, alignment: .leading)

            Text(speedText)
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(VeloPalette.splitSpeedText)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(hrText)
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(split.averageHeartRate == nil ? Color.secondary : VeloPalette.splitHeartRateText)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(width: 92, alignment: .leading)
        }
        .frame(minHeight: 24)
    }
}

/// 完整 1~N 公里分段原生 Sheet（含时间、平均速度、心率、功率与净海拔变化列）。
struct AllRideSplitsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    let splits: [RideSplit]

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    RideDetailCard {
                        VStack(spacing: 0) {
                            sheetHeaderRow
                                .padding(.bottom, 10)

                            HairlineDivider(axis: .horizontal)
                                .opacity(0.45)

                            ForEach(Array(splits.enumerated()), id: \.element.id) { idx, split in
                                if idx > 0 {
                                    HairlineDivider(axis: .horizontal)
                                        .opacity(0.28)
                                }
                                sheetSplitRow(split)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .background(VeloPalette.detailCanvas)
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
        HStack(alignment: .bottom, spacing: 6) {
            Text("公里")
                .frame(width: 34, alignment: .leading)

            Text("时间")
                .frame(width: 48, alignment: .leading)

            VStack(alignment: .trailing, spacing: 1) {
                Text("均速")
                Text("km/h")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 1) {
                Text("心率")
                Text("次/分")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
            .frame(width: 46, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 1) {
                Text("功率")
                Text("W")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
            .frame(width: 46, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 1) {
                Text("海拔")
                Text("m")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
            .frame(width: 46, alignment: .trailing)
        }
        .font(.system(size: 12, weight: .medium))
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

        return HStack(alignment: .center, spacing: 6) {
            HStack(spacing: 2) {
                Text(kmText)
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(split.isPartial ? Color.secondary : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                if split.isPartial {
                    Text("余")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 34, alignment: .leading)

            Text(durationText)
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(VeloPalette.splitTimeText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 48, alignment: .leading)

            Text(speedText)
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(VeloPalette.splitSpeedText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .trailing)

            Text(hrText)
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(split.averageHeartRate == nil ? Color.secondary : VeloPalette.splitHeartRateText)
                .lineLimit(1)
                .frame(width: 46, alignment: .trailing)

            Text(powerText)
                .font(.system(size: 14, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(powerText == "--" ? Color.secondary : Color.primary)
                .lineLimit(1)
                .frame(width: 46, alignment: .trailing)

            Text(elevationText)
                .font(.system(size: 14, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Int(split.elevationDelta.rounded()) == 0 ? Color.secondary : Color.primary)
                .lineLimit(1)
                .frame(width: 46, alignment: .trailing)
        }
        .frame(height: 42)
    }
}

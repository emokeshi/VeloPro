//
//  PostWorkoutHeartRateCardView.swift
//  VeloPro
//
//  苹果健身同款圆角“体能训练后心率”卡片：
//  - 卡片外左对齐 20pt Bold 标题“体能训练后心率”
//  - 卡片内使用 Swift Charts 绘制 0~3 分钟鲜红色恢复竖条/圆点趋势图，右上角标峰值，横轴标 结束 / 1分 / 2分 / 3分
//  - 底部清爽一行展示“1 分钟心率回落”（如 -24 次/分）与客观状态胶囊（恢复偏慢 / 恢复正常 / 恢复较快）
//

import Charts
import Foundation
import SwiftUI

struct PostWorkoutHeartRateCardView: View {
    @Environment(\.colorScheme) private var colorScheme

    let recovery: PostWorkoutHeartRateRecovery
    private let chartBins: [RecoveryChartBin]
    private let yDomain: ClosedRange<Double>

    private struct RecoveryChartBin: Identifiable {
        let id: Int
        let centerSeconds: Double
        let minBpm: Int
        let maxBpm: Int
    }

    init(recovery: PostWorkoutHeartRateRecovery) {
        self.recovery = recovery
        self.chartBins = Self.buildChartBins(from: recovery)
        self.yDomain = Self.buildYDomain(from: recovery)
    }

    /// 将 0~180s 原始恢复样本按 5 秒分桶（还原苹果健身竖条/圆点节奏，同时稀疏采样时保留每个点）。
    private static func buildChartBins(from recovery: PostWorkoutHeartRateRecovery) -> [RecoveryChartBin] {
        guard !recovery.samples.isEmpty else { return [] }
        let bucketSize = 5.0
        var grouped: [Int: (minBpm: Int, maxBpm: Int, sumOffset: Double, count: Int)] = [:]

        for sample in recovery.samples {
            let bucket = min(35, max(0, Int(floor(sample.offsetSeconds / bucketSize))))
            if let existing = grouped[bucket] {
                grouped[bucket] = (
                    minBpm: min(existing.minBpm, sample.bpm),
                    maxBpm: max(existing.maxBpm, sample.bpm),
                    sumOffset: existing.sumOffset + sample.offsetSeconds,
                    count: existing.count + 1
                )
            } else {
                grouped[bucket] = (
                    minBpm: sample.bpm,
                    maxBpm: sample.bpm,
                    sumOffset: sample.offsetSeconds,
                    count: 1
                )
            }
        }

        return grouped
            .keys
            .sorted()
            .compactMap { bucket in
                guard let entry = grouped[bucket] else { return nil }
                let center = min(180.0, max(0.0, entry.sumOffset / Double(entry.count)))
                return RecoveryChartBin(
                    id: bucket,
                    centerSeconds: center,
                    minBpm: entry.minBpm,
                    maxBpm: entry.maxBpm
                )
            }
    }

    private static func buildYDomain(from recovery: PostWorkoutHeartRateRecovery) -> ClosedRange<Double> {
        let bpms = recovery.samples.map(\.bpm)
        let minVal = Double(bpms.min() ?? recovery.endHeartRate)
        let maxVal = Double(bpms.max() ?? recovery.peakHeartRate)
        let span = max(12.0, maxVal - minVal)
        let lower = max(35.0, (minVal - max(6.0, span * 0.20)).rounded(.down))
        let upper = (maxVal + max(5.0, span * 0.16)).rounded(.up)
        return lower...max(lower + 15.0, upper)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader("体能训练后心率")

            RideDetailCard {
                VStack(alignment: .leading, spacing: 14) {
                    if !chartBins.isEmpty {
                        // 右上角初始/窗口峰值标注（如 139）
                        HStack {
                            Spacer()
                            Text("\(recovery.peakHeartRate)")
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .padding(.bottom, -6)

                        recoveryChart

                        HairlineDivider(axis: .horizontal)
                            .opacity(0.45)
                    }

                    summaryFooterRow
                }
            }
        }
    }

    private var recoveryChart: some View {
        let bins = chartBins
        let domain = yDomain
        let hrColor = VeloPalette.semanticHeartRate
        let axisTicks: [Double] = [0.0, 60.0, 120.0, 180.0]
        let minSegmentHalfSpan = max(1.2, (domain.upperBound - domain.lowerBound) * 0.035)

        return Chart {
            ForEach(bins) { bin in
                if bin.maxBpm > bin.minBpm {
                    RuleMark(
                        x: .value("时间", bin.centerSeconds),
                        yStart: .value("最低心率", Double(bin.minBpm)),
                        yEnd: .value("最高心率", Double(bin.maxBpm))
                    )
                    .foregroundStyle(hrColor)
                    .lineStyle(StrokeStyle(lineWidth: 3.5, lineCap: .round))
                } else {
                    let center = Double(bin.maxBpm)
                    RuleMark(
                        x: .value("时间", bin.centerSeconds),
                        yStart: .value("下界", max(domain.lowerBound, center - minSegmentHalfSpan)),
                        yEnd: .value("上界", min(domain.upperBound, center + minSegmentHalfSpan))
                    )
                    .foregroundStyle(hrColor)
                    .lineStyle(StrokeStyle(lineWidth: 3.5, lineCap: .round))

                    PointMark(
                        x: .value("时间", bin.centerSeconds),
                        y: .value("心率", center)
                    )
                    .symbolSize(24)
                    .foregroundStyle(hrColor)
                }
            }
        }
        .chartXScale(domain: 0.0...180.0)
        .chartYScale(domain: domain)
        .chartLegend(.hidden)
        .chartYAxis(.hidden)
        .chartXAxis {
            AxisMarks(values: axisTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(VeloPalette.chartGridLine)
                AxisValueLabel(anchor: axisLabelAnchor(for: value.as(Double.self) ?? 0)) {
                    if let sec = value.as(Double.self) {
                        Text(xAxisLabel(for: sec))
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 118)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityChartSummary)
    }

    @ViewBuilder
    private var summaryFooterRow: some View {
        if let drop = recovery.oneMinuteDropBpm, let status = recovery.recoveryStatus {
            let badgeColor = statusColor(for: status)
            HStack(alignment: .center, spacing: 10) {
                Text("1 分钟心率回落")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Text("-\(drop) 次/分")
                    .font(.system(size: 16, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(VeloPalette.semanticHeartRate)

                Text(status.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        badgeColor.opacity(colorScheme == .dark ? 0.18 : 0.12),
                        in: Capsule()
                    )
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                Text("3 分钟心率变化")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Text("\(recovery.startHeartRate) → \(recovery.endHeartRate) 次/分")
                    .font(.system(size: 15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(VeloPalette.semanticHeartRate)
            }
        }
    }

    private func xAxisLabel(for seconds: Double) -> String {
        switch Int(seconds.rounded()) {
        case 0: return "结束"
        case 60: return "1分"
        case 120: return "2分"
        case 180: return "3分"
        default: return ""
        }
    }

    private func axisLabelAnchor(for seconds: Double) -> UnitPoint {
        if seconds <= 1 {
            return .topLeading
        }
        if seconds >= 179 {
            return .topTrailing
        }
        return .top
    }

    private func statusColor(for status: HeartRateRecoveryStatus) -> Color {
        switch status {
        case .slow:
            return VeloPalette.statusAmber
        case .normal:
            return VeloPalette.mapRouteBlue
        case .fast:
            return VeloPalette.statusGreen
        }
    }

    private var accessibilityChartSummary: String {
        if let drop = recovery.oneMinuteDropBpm, let status = recovery.recoveryStatus {
            if recovery.peakHeartRate > 0 {
                return "体能训练后心率峰值 \(recovery.peakHeartRate) 次/分，1 分钟心率回落 \(drop) 次/分，\(status.displayName)"
            }
            return "体能训练后 1 分钟心率回落 \(drop) 次/分，\(status.displayName)"
        }
        return "体能训练后心率从 \(recovery.startHeartRate) 回落至 \(recovery.endHeartRate) 次/分"
    }
}

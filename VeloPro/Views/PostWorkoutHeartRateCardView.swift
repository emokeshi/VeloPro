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
    private let allYTicks: [Double]

    private struct RecoveryChartBin: Identifiable {
        let id: Int
        let centerSeconds: Double
        let minBpm: Int
        let maxBpm: Int
    }

    init(recovery: PostWorkoutHeartRateRecovery) {
        self.recovery = recovery
        self.chartBins = Self.buildChartBins(from: recovery)
        let domain = Self.buildYDomain(from: recovery)
        self.yDomain = domain
        let interiorTicks = ChartAxisTicks.yAxisTicks(domain: domain, desiredCount: 3)
        self.allYTicks = [domain.lowerBound] + interiorTicks + [domain.upperBound]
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
        let minSpan = 30.0
        var lower = max(35.0, minVal - 6.0)
        var upper = maxVal + 6.0
        if upper - lower < minSpan {
            let center = (minVal + maxVal) * 0.5
            lower = max(35.0, center - minSpan * 0.5)
            upper = max(upper, lower + minSpan)
        }
        lower = max(35.0, (lower / 5.0).rounded(.down) * 5.0)
        upper = max(lower + minSpan, (upper / 5.0).rounded(.up) * 5.0)
        return lower...upper
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader("体能训练后心率")

            RideDetailCard {
                VStack(alignment: .leading, spacing: 14) {
                    if !chartBins.isEmpty {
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
        .chartYAxis {
            AxisMarks(position: .leading, values: allYTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(VeloPalette.chartGridLine)
                AxisValueLabel {
                    if let num = value.as(Double.self) {
                        if abs(num - domain.lowerBound) < 1e-4 {
                            Text("bpm")
                                .font(VeloTypography.caption(size: 11, weight: .regular))
                                .foregroundStyle(.secondary)
                        } else if abs(num - domain.upperBound) >= 1e-4 {
                            Text("\(Int(num.rounded()))")
                                .font(VeloTypography.caption(size: 11, weight: .regular))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: axisTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(VeloPalette.chartGridLine)
                AxisValueLabel(anchor: axisLabelAnchor(for: value.as(Double.self) ?? 0)) {
                    if let sec = value.as(Double.self) {
                        Text(xAxisLabel(for: sec))
                            .font(VeloTypography.caption(size: 11, weight: .regular))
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

    /// 1 分钟恢复汇总行纯逻辑文案规格（诚实处理回落、持平与心率继续上升，支持单元测试）。
    nonisolated struct OneMinuteSummaryDisplay: Sendable, Equatable {
        let title: String
        let valueText: String
        let badgeText: String
        let status: HeartRateRecoveryStatus
    }

    nonisolated static func oneMinuteSummaryDisplay(
        for recovery: PostWorkoutHeartRateRecovery
    ) -> OneMinuteSummaryDisplay? {
        guard let drop = recovery.oneMinuteDropBpm,
              let status = recovery.recoveryStatus else {
            return nil
        }
        if drop > 0 {
            return OneMinuteSummaryDisplay(
                title: "1 分钟心率回落",
                valueText: "-\(drop) bpm",
                badgeText: status.displayName,
                status: status
            )
        }
        if drop == 0 {
            return OneMinuteSummaryDisplay(
                title: "1 分钟心率回落",
                valueText: "0 bpm",
                badgeText: status.displayName,
                status: status
            )
        }
        return OneMinuteSummaryDisplay(
            title: "1 分钟心率变化",
            valueText: "+\(-drop) bpm",
            badgeText: "未回落",
            status: .slow
        )
    }

    nonisolated static func accessibilitySummary(
        for recovery: PostWorkoutHeartRateRecovery
    ) -> String {
        if let drop = recovery.oneMinuteDropBpm, let status = recovery.recoveryStatus {
            let prefix = recovery.peakHeartRate > 0
                ? "体能训练后心率峰值 \(recovery.peakHeartRate) bpm，"
                : "体能训练后 "
            if drop > 0 {
                return "\(prefix)1 分钟心率回落 \(drop) bpm，\(status.displayName)"
            }
            if drop == 0 {
                return "\(prefix)1 分钟心率持平（0 bpm），\(status.displayName)"
            }
            return "\(prefix)1 分钟心率上升 \(-drop) bpm，未回落"
        }
        if recovery.endHeartRate < recovery.startHeartRate {
            return "体能训练后心率从 \(recovery.startHeartRate) 回落至 \(recovery.endHeartRate) bpm"
        }
        if recovery.endHeartRate > recovery.startHeartRate {
            return "体能训练后心率从 \(recovery.startHeartRate) 上升至 \(recovery.endHeartRate) bpm"
        }
        return "体能训练后心率维持在 \(recovery.startHeartRate) bpm"
    }

    @ViewBuilder
    private var summaryFooterRow: some View {
        if let summary = Self.oneMinuteSummaryDisplay(for: recovery) {
            let badgeTextColor = statusTextColor(for: summary.status)
            let badgeFillColor = statusFillColor(for: summary.status)
            HStack(alignment: .center, spacing: 10) {
                Text(summary.title)
                    .font(VeloTypography.body(size: 14, weight: .regular))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Text(summary.valueText)
                    .font(VeloTypography.custom(size: 16, weight: .semibold))
                    .foregroundStyle(VeloPalette.semanticHeartRate)

                Text(summary.badgeText)
                    .font(VeloTypography.caption(size: 12, weight: .semibold))
                    .foregroundStyle(badgeTextColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        badgeFillColor.opacity(colorScheme == .dark ? 0.18 : 0.12),
                        in: Capsule()
                    )
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                Text("3 分钟心率变化")
                    .font(VeloTypography.body(size: 14, weight: .regular))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Text("\(recovery.startHeartRate) → \(recovery.endHeartRate) bpm")
                    .font(VeloTypography.body(size: 15, weight: .semibold))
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

    private func statusTextColor(for status: HeartRateRecoveryStatus) -> Color {
        switch status {
        case .slow:
            return VeloPalette.amberText
        case .normal:
            return VeloPalette.mapRouteBlue
        case .fast:
            return VeloPalette.statusGreen
        }
    }

    private func statusFillColor(for status: HeartRateRecoveryStatus) -> Color {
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
        Self.accessibilitySummary(for: recovery)
    }
}

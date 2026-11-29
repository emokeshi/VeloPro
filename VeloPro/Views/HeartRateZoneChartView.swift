//
//  HeartRateZoneChartView.swift
//  VeloPro
//
//  1:1 复刻苹果健身 5 区间心率分布：
//  - 左：区间 1~区间 5（苹果五色双模式自适应文字）
//  - 中：圆角胶囊进度条（0 时长时显示一颗 8pt 对应色实心圆点）+ 紧贴其后的等宽时长（1:27:24 / 02:30 / 00:00）
//  - 右：基于当前 RideSettings Karvonen HRR 实时算出的精确心率范围（<145 次/分、146–157 次/分 … 183+ 次/分）
//  - 底部一行淡灰小字：每个心率区间的估计时间。
//

import Foundation
import SwiftUI

struct HeartRateZoneChartView: View {
    let heartRateZoneSeconds: [String: TimeInterval]
    let settings: RideSettings

    init(
        heartRateZoneSeconds: [String: TimeInterval],
        settings: RideSettings = .default
    ) {
        self.heartRateZoneSeconds = heartRateZoneSeconds
        self.settings = settings
    }

    private var entries: [HeartRateZoneEntry] {
        HeartRateZoneAnalyzer.buildEntries(from: heartRateZoneSeconds)
    }

    private var totalDuration: TimeInterval {
        entries.reduce(0.0) { $0 + $1.duration }
    }

    private var maxZoneDuration: TimeInterval {
        entries.map(\.duration).max() ?? 0.0
    }

    var body: some View {
        if totalDuration > 0 {
            VStack(alignment: .leading, spacing: 11) {
                ForEach(entries) { entry in
                    zoneRow(entry)
                }

                Text("每个心率区间的估计时间。")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func formattedZoneDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        if clamped >= 3600 {
            return RideMetricsFormatter.detailDuration(clamped)
        }
        return RideMetricsFormatter.minutesSeconds(clamped)
    }

    private func zoneRow(_ entry: HeartRateZoneEntry) -> some View {
        let zoneColor = VeloPalette.heartRateZoneColor(entry.zone)
        let durationText = formattedZoneDuration(entry.duration)
        let rangeText = entry.zone.bpmRangeText(for: settings)
        let relativeRatio: Double = maxZoneDuration > 0
            ? min(max(entry.duration / maxZoneDuration, 0.0), 1.0)
            : 0.0

        return HStack(alignment: .center, spacing: 8) {
            Text(entry.zone.appleFitnessTitle)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(zoneColor)
                .lineLimit(1)
                .frame(width: 48, alignment: .leading)

            // 中段：胶囊进度条（0 时长时显示 8pt 对应色实心圆点）+ 紧贴其后的等宽时长
            GeometryReader { proxy in
                let reservedDurationWidth: CGFloat = durationText.count > 5 ? 64 : 52
                let barSpacing: CGFloat = 8
                let maxBarWidth = max(8, proxy.size.width - reservedDurationWidth - barSpacing)
                let dotDiameter: CGFloat = 8

                HStack(alignment: .center, spacing: barSpacing) {
                    if entry.duration <= 0.5 {
                        Circle()
                            .fill(zoneColor)
                            .frame(width: dotDiameter, height: dotDiameter)
                    } else {
                        let computedWidth = max(dotDiameter, maxBarWidth * relativeRatio)
                        Capsule()
                            .fill(zoneColor)
                            .frame(width: computedWidth, height: dotDiameter)
                    }

                    Text(durationText)
                        .font(.system(size: 15, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .frame(height: 22)

            Text(rangeText)
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(width: 96, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.zone.appleFitnessTitle)，时长 \(durationText)，范围 \(rangeText)")
    }
}

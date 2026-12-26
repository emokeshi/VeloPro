//
//  RideGearUsageCardView.swift
//  VeloPro
//
//  档位与齿比详情卡片：3 列核心指标 + 飞轮使用率柱状图 + 点选单飞轮明细。
//

import Foundation
import SwiftUI

struct RideGearUsageCardView: View {
    private enum GearScrubAxisLock {
        case undecided
        case horizontal
        case rejected
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let summary: RideGearUsageSummary

    @State private var selectedCogID: String?
    @State private var hasAppeared = false
    @State private var scrubAxisLock: GearScrubAxisLock = .undecided
    @State private var groupRowWidths: [String: CGFloat] = [:]
    @GestureState private var isScrubGestureAlive = false

    private var selectedCog: RideGearCogStat? {
        guard let selectedCogID else { return nil }
        for group in summary.groups {
            if let match = group.cogs.first(where: { $0.id == selectedCogID }) {
                return match
            }
        }
        return nil
    }

    private var displayedCog: RideGearCogStat {
        selectedCog ?? summary.mostUsedCog
    }

    private var maxCogUsagePercentage: Double {
        summary.groups
            .flatMap(\.cogs)
            .map(\.usagePercentage)
            .max() ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader("档位与齿比") {
                Spacer(minLength: 8)

                Text(summary.cassetteLabel)
                    .font(VeloTypography.metricLabel(size: 13, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
            }

            RideDetailCard(innerPadding: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    threeColumnMetricsHeader

                    HairlineDivider(axis: .horizontal)

                    selectedCogDetailStrip(displayedCog)

                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(summary.groups) { group in
                            chainringGroupChart(group)
                        }
                    }

                    axisLegendFooter
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            guard !hasAppeared else { return }
            if reduceMotion {
                hasAppeared = true
            } else {
                withAnimation(.spring(response: 0.48, dampingFraction: 0.84)) {
                    hasAppeared = true
                }
            }
        }
        .onChange(of: summary.groups.flatMap(\.cogs).map(\.id)) { _, _ in
            if selectedCogID != nil && selectedCog == nil {
                selectedCogID = nil
            }
        }
        .onChange(of: isScrubGestureAlive) { _, alive in
            if !alive {
                scrubAxisLock = .undecided
            }
        }
    }

    // MARK: - 3 列无框核心速览（总换挡 ｜ 主力齿比 ｜ 平均齿比）

    private var threeColumnMetricsHeader: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .center, spacing: 5) {
                Text("总换挡")
                    .font(VeloTypography.metricLabel(size: 12, weight: .regular))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)

                VeloMetricValueText(
                    value: "\(summary.totalShifts)",
                    unit: "次",
                    valueFontSize: 22
                )
            }
            .frame(maxWidth: .infinity, alignment: .center)

            HairlineDivider(axis: .vertical)
                .frame(height: 40)
                .padding(.top, 2)

            VStack(alignment: .center, spacing: 5) {
                Text("主力齿比")
                    .font(VeloTypography.metricLabel(size: 12, weight: .regular))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)

                VStack(spacing: 2) {
                    if let frontTeeth = summary.mostUsedCog.frontTeeth,
                       let rearTeeth = summary.mostUsedCog.rearTeeth,
                       let ratio = summary.mostUsedCog.gearRatio {
                        VeloMetricValueText(
                            value: "\(frontTeeth)×\(rearTeeth)",
                            unit: "T",
                            valueFontSize: 22,
                            valueColor: VeloPalette.athleticBlue,
                            unitColor: VeloPalette.secondaryText
                        )

                        Text(String(format: "%.2f", ratio))
                            .font(VeloTypography.caption(size: 11.5, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                    } else {
                        VeloMetricValueText(
                            value: summary.mostUsedCog.combinationText,
                            valueFontSize: 22,
                            valueColor: VeloPalette.athleticBlue
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            HairlineDivider(axis: .vertical)
                .frame(height: 40)
                .padding(.top, 2)

            VStack(alignment: .center, spacing: 5) {
                Text("平均齿比")
                    .font(VeloTypography.metricLabel(size: 12, weight: .regular))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)

                VeloMetricValueText(
                    value: summary.weightedAverageRatio.map { String(format: "%.2f", $0) } ?? "--",
                    valueFontSize: 22
                )
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    // MARK: - 固定高度单行飞轮明细槽（默认展示主力齿比，点选或横向拖动零跳动切换）

    private func selectedCogDetailStrip(_ cog: RideGearCogStat) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(VeloPalette.athleticBlue)
                .frame(width: 2.5, height: 14)

            Text(RideGearDetailFormatter.selectedCogLine(for: cog))
                .font(VeloTypography.metricLabel(size: 12.5, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.76)

            Spacer(minLength: 0)
        }
        .frame(height: 22)
    }

    // MARK: - E-TUBE 12 速飞轮使用率柱状图（支持水平轴锁定拖选）

    private func chainringGroupChart(_ group: RideGearChainringGroup) -> some View {
        let totalCogs = group.cogs.count

        return VStack(alignment: .leading, spacing: 8) {
            if !summary.isSingleChainring {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(group.title)
                        .font(VeloTypography.metricLabel(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)

                    Text(RideGearDetailFormatter.percentageText(group.usagePercentage))
                        .font(VeloTypography.caption(size: 12, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)

                    Spacer(minLength: 0)
                }
            }

            HStack(alignment: .bottom, spacing: 4) {
                ForEach(Array(group.cogs.enumerated()), id: \.element.id) { index, cog in
                    cogBarColumn(cog, index: index, totalCount: totalCogs)
                }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if newWidth > 1, abs((groupRowWidths[group.id] ?? 0) - newWidth) > 0.5 {
                    groupRowWidths[group.id] = newWidth
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .local)
                    .updating($isScrubGestureAlive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        guard !group.cogs.isEmpty else { return }
                        if scrubAxisLock == .undecided {
                            let dx = abs(value.translation.width)
                            let dy = abs(value.translation.height)
                            if dx >= 8, dx > dy * 1.25 {
                                scrubAxisLock = .horizontal
                            } else if dy >= 8 {
                                scrubAxisLock = .rejected
                            } else {
                                return
                            }
                        }
                        guard scrubAxisLock == .horizontal else { return }
                        let width = max(1, groupRowWidths[group.id] ?? 300)
                        let fraction = min(max(value.location.x / width, 0), 0.9999)
                        let idx = min(max(0, Int(floor(fraction * Double(group.cogs.count)))), group.cogs.count - 1)
                        let cog = group.cogs[idx]
                        if selectedCogID != cog.id {
                            selectedCogID = cog.id
                            HapticFeedback.selection()
                        }
                    }
                    .onEnded { _ in
                        scrubAxisLock = .undecided
                    }
            )
        }
    }

    private func cogBarColumn(
        _ cog: RideGearCogStat,
        index: Int,
        totalCount: Int
    ) -> some View {
        let isMostUsed = cog.id == summary.mostUsedCog.id && cog.durationSeconds > 0
        let activeSelection = selectedCog
        let isSelected = activeSelection?.id == cog.id
        let hasSelection = activeSelection != nil
        let hasUsage = cog.durationSeconds > 0
        let showsPeakLabel = hasUsage && (isSelected || (!hasSelection && isMostUsed))
        let labelAlignment: Alignment = if index == 0 {
            .leading
        } else if index >= totalCount - 1 {
            .trailing
        } else {
            .center
        }

        let maxBarHeight: CGFloat = 104
        let normalizedRatio: Double = if maxCogUsagePercentage > 0 && hasUsage {
            min(1.0, max(0.0, cog.usagePercentage / maxCogUsagePercentage))
        } else {
            0
        }
        let targetBarHeight: CGFloat = hasUsage
            ? max(6.0, CGFloat(normalizedRatio) * maxBarHeight)
            : 3.0
        let animatedHeight: CGFloat = hasAppeared ? targetBarHeight : 3.0

        let barColor = resolveBarColor(
            isMostUsed: isMostUsed,
            isSelected: isSelected,
            hasSelection: hasSelection,
            hasUsage: hasUsage
        )
        let teethLabelColor: Color = if isSelected || isMostUsed {
            VeloPalette.athleticBlue
        } else if hasUsage {
            VeloPalette.primaryText
        } else {
            VeloPalette.secondaryText.opacity(0.50)
        }

        return Button {
            HapticFeedback.selection()
            withAnimation(.easeOut(duration: 0.16)) {
                if selectedCogID == cog.id {
                    selectedCogID = nil
                } else {
                    selectedCogID = cog.id
                }
            }
        } label: {
            VStack(spacing: 5) {
                // 仅在主力柱（默认）或当前选中柱上方展示清晰的 10.5pt 百分比标签，避免挤成微字
                Color.clear
                    .frame(height: 16)
                    .overlay(alignment: labelAlignment) {
                        if showsPeakLabel {
                            Text(RideGearDetailFormatter.percentageText(cog.usagePercentage))
                                .font(VeloTypography.caption(size: 10.5, weight: .semibold))
                                .foregroundStyle(VeloPalette.athleticBlue)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                // 固定高度柱槽（极淡刻度底槽 + 鲜活电光蓝/通透浅蓝飞轮柱，所有柱底严格齐平）
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(VeloPalette.athleticBlue.opacity(colorScheme == .dark ? 0.06 : 0.04))
                        .frame(height: maxBarHeight)

                    RoundedRectangle(cornerRadius: hasUsage ? 4 : 1.5, style: .continuous)
                        .fill(barColor)
                        .frame(height: animatedHeight)
                        .overlay {
                            if isSelected && hasUsage {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(
                                        VeloPalette.athleticBlue,
                                        lineWidth: isMostUsed ? 0 : 1.4
                                    )
                            }
                        }
                }

                // 底部飞轮齿数（或越界档位索引）标注
                Text(cog.cogAxisLabel)
                    .font(VeloTypography.caption(size: 10.5, weight: (isMostUsed || isSelected) ? .semibold : .medium))
                    .foregroundStyle(teethLabelColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(RideGearDetailFormatter.selectedCogLine(for: cog))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func resolveBarColor(
        isMostUsed: Bool,
        isSelected: Bool,
        hasSelection: Bool,
        hasUsage: Bool
    ) -> Color {
        guard hasUsage else {
            return VeloPalette.athleticBlue.opacity(colorScheme == .dark ? 0.16 : 0.12)
        }
        let normalOpacity: Double = colorScheme == .dark ? 0.48 : 0.38
        if isMostUsed {
            if hasSelection && !isSelected {
                return VeloPalette.athleticBlue.opacity(0.42)
            }
            return VeloPalette.athleticBlue
        }
        if isSelected {
            return VeloPalette.athleticBlue.opacity(colorScheme == .dark ? 0.78 : 0.72)
        }
        if hasSelection {
            return VeloPalette.athleticBlue.opacity(0.20)
        }
        return VeloPalette.athleticBlue.opacity(normalOpacity)
    }

    private var axisLegendFooter: some View {
        HStack {
            Text("轻 · 大飞轮")
            Spacer()
            Text("重 · 小飞轮")
        }
        .font(VeloTypography.caption(size: 10.5, weight: .regular))
        .foregroundStyle(VeloPalette.secondaryText)
    }
}

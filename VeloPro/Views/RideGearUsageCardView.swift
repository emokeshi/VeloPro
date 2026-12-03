//
//  RideGearUsageCardView.swift
//  VeloPro
//
//  1:1 Shimano E-TUBE 风格「档位与齿比」骑行详情卡片：
//  - 严格遵循 VeloPro 石膏纸白 / 哑光碳黑 + 唯一品牌橙 #FC4C02 视觉规范（零嵌套灰盒、零 Emoji、全数字 monospacedDigit）；
//  - 3 列无框核心速览（总换挡 ｜ 主力齿比 ｜ 平均齿比）+ 12 速飞轮使用率柱状图（34T 最轻大飞 -> 11T 最重小飞，双盘自动分大/小盘双组）；
//  - 轻点任意飞轮柱带轻触觉反馈，图上方展示精准单行明细（齿比/档位/时长占比/均速/非零踏频）。
//

import Foundation
import SwiftUI

struct RideGearUsageCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let summary: RideGearUsageSummary

    @State private var selectedCogID: String?
    @State private var hasAppeared = false

    private var selectedCog: RideGearCogStat? {
        guard let selectedCogID else { return nil }
        for group in summary.groups {
            if let match = group.cogs.first(where: { $0.id == selectedCogID }) {
                return match
            }
        }
        return nil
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
                    .font(.system(size: 13, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
            }

            RideDetailCard(innerPadding: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    threeColumnMetricsHeader

                    HairlineDivider(axis: .horizontal)

                    selectedCogDetailStrip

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
    }

    // MARK: - 3 列无框核心速览（总换挡 ｜ 主力齿比 ｜ 平均齿比）

    private var threeColumnMetricsHeader: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .center, spacing: 5) {
                Text("总换挡")
                    .font(.system(size: 12, weight: .regular))
                    .tracking(0.6)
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
                    .font(.system(size: 12, weight: .regular))
                    .tracking(0.6)
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)

                VStack(spacing: 2) {
                    VeloMetricValueText(
                        value: "\(summary.mostUsedCog.frontTeeth)×\(summary.mostUsedCog.rearTeeth)",
                        unit: "T",
                        valueFontSize: 22,
                        valueColor: VeloPalette.cyclingOrange,
                        unitColor: VeloPalette.cyclingOrange.opacity(0.85)
                    )

                    Text(String(format: "%.2f", summary.mostUsedCog.gearRatio))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            HairlineDivider(axis: .vertical)
                .frame(height: 40)
                .padding(.top, 2)

            VStack(alignment: .center, spacing: 5) {
                Text("平均齿比")
                    .font(.system(size: 12, weight: .regular))
                    .tracking(0.6)
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)

                VeloMetricValueText(
                    value: String(format: "%.2f", summary.weightedAverageRatio),
                    valueFontSize: 22
                )
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    // MARK: - 选中飞轮柱单行联动明细（无嵌套灰盒，极简排版）

    private var selectedCogDetailStrip: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(selectedCog != nil ? VeloPalette.cyclingOrange : VeloPalette.hairline)
                .frame(width: 2.5, height: 14)

            if let cog = selectedCog {
                Text(RideGearDetailFormatter.selectedCogLine(for: cog))
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.76)
            } else {
                Text("轻点任意飞轮柱，查看该档时长、均速与踏频明细")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Spacer(minLength: 0)
        }
        .frame(minHeight: 18)
        .animation(.easeOut(duration: 0.16), value: selectedCogID)
    }

    // MARK: - E-TUBE 12 速飞轮使用率柱状图

    private func chainringGroupChart(_ group: RideGearChainringGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !summary.isSingleChainring {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(group.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)

                    Text(RideGearDetailFormatter.percentageText(group.usagePercentage))
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.secondaryText)

                    Spacer(minLength: 0)
                }
            }

            HStack(alignment: .bottom, spacing: 4) {
                ForEach(group.cogs) { cog in
                    cogBarColumn(cog)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func cogBarColumn(_ cog: RideGearCogStat) -> some View {
        let isMostUsed = cog.id == summary.mostUsedCog.id && cog.durationSeconds > 0
        let isSelected = selectedCogID == cog.id
        let hasSelection = selectedCogID != nil
        let hasUsage = cog.durationSeconds > 0

        let maxBarHeight: CGFloat = 104
        let normalizedRatio: Double = if maxCogUsagePercentage > 0 && hasUsage {
            min(1.0, max(0.0, cog.usagePercentage / maxCogUsagePercentage))
        } else {
            0
        }
        let targetBarHeight: CGFloat = hasUsage
            ? max(6.0, CGFloat(normalizedRatio) * maxBarHeight)
            : 3.0
        let animatedHeight: CGFloat = hasAppeared ? targetBarHeight : (hasUsage ? 3.0 : 3.0)

        let barColor = resolveBarColor(
            isMostUsed: isMostUsed,
            isSelected: isSelected,
            hasSelection: hasSelection,
            hasUsage: hasUsage
        )
        let teethLabelColor: Color = if isSelected || isMostUsed {
            VeloPalette.cyclingOrange
        } else if hasUsage {
            VeloPalette.primaryText
        } else {
            VeloPalette.secondaryText.opacity(0.55)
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
                // 柱顶占比（克制仅在有使用时显示）
                Group {
                    if hasUsage {
                        Text(RideGearDetailFormatter.percentageText(cog.usagePercentage))
                            .font(.system(size: 9.5, weight: (isMostUsed || isSelected) ? .bold : .medium))
                            .monospacedDigit()
                            .foregroundStyle(
                                (isMostUsed || isSelected)
                                    ? VeloPalette.cyclingOrange
                                    : VeloPalette.secondaryText
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                    } else {
                        Text(" ")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                }
                .frame(height: 13)

                // 固定高度柱槽，确保所有柱底严格齐平
                ZStack(alignment: .bottom) {
                    Color.clear
                        .frame(height: maxBarHeight)

                    RoundedRectangle(cornerRadius: hasUsage ? 4 : 1.5, style: .continuous)
                        .fill(barColor)
                        .frame(height: animatedHeight)
                        .overlay {
                            if isSelected && hasUsage {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(
                                        VeloPalette.cyclingOrange,
                                        lineWidth: isMostUsed ? 0 : 1.25
                                    )
                            }
                        }
                }

                // 底部飞轮齿数标注
                Text("\(cog.rearTeeth)")
                    .font(.system(size: 10.5, weight: (isMostUsed || isSelected) ? .bold : .medium))
                    .monospacedDigit()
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
            return VeloPalette.hairline
        }
        let baseColor: Color
        if isMostUsed {
            baseColor = VeloPalette.cyclingOrange
        } else if colorScheme == .dark {
            baseColor = Color(red: 146.0 / 255.0, green: 146.0 / 255.0, blue: 154.0 / 255.0).opacity(0.78)
        } else {
            baseColor = Color(red: 36.0 / 255.0, green: 36.0 / 255.0, blue: 40.0 / 255.0).opacity(0.76)
        }

        if hasSelection && !isSelected {
            return baseColor.opacity(0.42)
        }
        return baseColor
    }

    private var axisLegendFooter: some View {
        HStack {
            Text("轻 · 大飞轮")
            Spacer()
            Text("重 · 小飞轮")
        }
        .font(.system(size: 10.5, weight: .regular))
        .foregroundStyle(VeloPalette.secondaryText.opacity(0.75))
    }
}

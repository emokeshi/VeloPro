//
//  RideAnalysisChartView.swift
//  VeloPro
//
//  统一苹果健身圆角卡片风格图表群组（心率 + 体能训练后心率 + 速度 + 踏频 + 功率 + 档位与齿比 + 海拔）：
//  - 全部装入统一 16pt 圆角卡片，区块标题 20pt Bold 置于各自卡片上方左对齐
//  - 心率卡片先呈现苹果五色精确 5 区间分布，紧接着呈现顺滑心率曲线、峰值标与红字“平均 xxx 次/分”
//  - 体能训练后心率卡片（若有有效恢复数据）紧贴心率卡片正下方展示
//  - 速度 / 踏频 / 功率 / 海拔保留实心平滑面积图、手指拖动十字准星与地图游标联动及左标右值汇总行
//

import Charts
import Foundation
import SwiftUI

struct RideAnalysisChartView: View {
    let ride: RideRecord
    let analytics: RideAnalyticsSnapshot
    let analyticsVersion: Int
    let precomputedDisplayMetrics: RideDisplayMetrics?
    let heartRateZoneSeconds: [String: TimeInterval]
    let settings: RideSettings
    let postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    let gearUsageSummary: RideGearUsageSummary?
    let isLoading: Bool
    let onSelectPoint: @MainActor (TrackPoint?) -> Void

    init(
        ride: RideRecord,
        analytics: RideAnalyticsSnapshot,
        analyticsVersion: Int = 0,
        precomputedDisplayMetrics: RideDisplayMetrics? = nil,
        heartRateZoneSeconds: [String: TimeInterval],
        settings: RideSettings = .default,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil,
        gearUsageSummary: RideGearUsageSummary? = nil,
        isLoading: Bool,
        onSelectPoint: @escaping @MainActor (TrackPoint?) -> Void
    ) {
        self.ride = ride
        self.analytics = analytics
        self.analyticsVersion = analyticsVersion
        self.precomputedDisplayMetrics = precomputedDisplayMetrics
        self.heartRateZoneSeconds = heartRateZoneSeconds
        self.settings = settings
        self.postWorkoutRecovery = postWorkoutRecovery
        self.gearUsageSummary = gearUsageSummary
        self.isLoading = isLoading
        self.onSelectPoint = onSelectPoint
    }

    private var displayMetrics: RideDisplayMetrics {
        if let precomputedDisplayMetrics {
            return precomputedDisplayMetrics
        }
        return analytics.resolvedDisplayMetrics(
            persistedAverageSpeed: ride.averageMovingSpeed,
            persistedMaxSpeed: ride.maxSpeed,
            persistedAverageHeartRate: ride.averageHeartRate,
            persistedMaxHeartRate: ride.maxHeartRate,
            persistedAveragePower: ride.averagePower,
            persistedNormalizedPower: ride.normalizedPowerWatts,
            persistedMaxPower: ride.maxPower,
            persistedAverageCadence: ride.averageCadence,
            persistedMaxCadence: ride.maxCadence
        )
    }

    private var totalHeartRateZoneDuration: TimeInterval {
        HeartRateZoneAnalyzer.totalDuration(of: heartRateZoneSeconds)
    }

    private var effectiveAverageHeartRate: Int? {
        displayMetrics.averageHeartRate
    }

    private var effectiveMaxHeartRate: Int? {
        displayMetrics.maxHeartRate
    }

    private var shouldShowHeartRateSection: Bool {
        analytics.hasHeartRateData
            || totalHeartRateZoneDuration > 0
            || effectiveAverageHeartRate != nil
            || effectiveMaxHeartRate != nil
    }

    private var effectiveAveragePower: Double? {
        displayMetrics.averagePower
    }

    private var effectiveMaxPower: Double? {
        displayMetrics.maxPower
    }

    private var effectiveNormalizedPower: Double? {
        displayMetrics.normalizedPower
    }

    private var shouldShowPowerSection: Bool {
        analytics.hasPowerData
            || effectiveAveragePower != nil
            || effectiveMaxPower != nil
    }

    private var effectiveAverageCadence: Int? {
        displayMetrics.averageCadence
    }

    private var effectiveMaxCadence: Int? {
        displayMetrics.maxCadence
    }

    private var shouldShowCadenceSection: Bool {
        analytics.hasCadenceData
            || effectiveAverageCadence != nil
            || effectiveMaxCadence != nil
    }

    private var speedSummaryRows: [(String, String)] {
        [
            ("平均速度", "\(RideMetricsFormatter.speedKmh(displayMetrics.averageMovingSpeed)) km/h"),
            ("最高速度", "\(RideMetricsFormatter.speedKmh(displayMetrics.maxSpeed)) km/h"),
            ("移动时间", RideMetricsFormatter.detailDuration(ride.movingTime)),
            ("全程耗时", RideMetricsFormatter.detailDuration(ride.elapsedTime)),
        ]
    }

    private var powerSummaryRows: [(String, String)] {
        var rows: [(String, String)] = []
        if let avgPower = effectiveAveragePower {
            rows.append(("平均功率", "\(RideMetricsFormatter.powerWatts(avgPower)) W"))
        }
        if let np = effectiveNormalizedPower {
            rows.append(("标准化功率", "\(RideMetricsFormatter.powerWatts(np)) W"))
        }
        if let maxPower = effectiveMaxPower {
            rows.append(("最大功率", "\(RideMetricsFormatter.powerWatts(maxPower)) W"))
        }
        return rows
    }

    private var cadenceSummaryRows: [(String, String)] {
        var rows: [(String, String)] = []
        if let avgCadence = effectiveAverageCadence {
            rows.append(("平均踏频", "\(avgCadence) RPM"))
        }
        if let maxCadence = effectiveMaxCadence {
            rows.append(("峰值踏频", "\(maxCadence) RPM"))
        }
        return rows
    }

    private var elevationSummaryRows: [(String, String)] {
        var rows: [(String, String)] = [
            ("累计爬升", "\(RideMetricsFormatter.elevationMeters(ride.totalElevationGain)) m"),
        ]
        if let maxAltitude = displayMetrics.maxAltitude {
            rows.append(("最高海拔", "\(RideMetricsFormatter.altitudeMeters(maxAltitude)) m"))
        }
        if let minAltitude = displayMetrics.minAltitude {
            rows.append(("最低海拔", "\(RideMetricsFormatter.altitudeMeters(minAltitude)) m"))
        }
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if shouldShowHeartRateSection {
                heartRateSection
            }

            if let postWorkoutRecovery, postWorkoutRecovery.isDisplayValid {
                PostWorkoutHeartRateCardView(recovery: postWorkoutRecovery)
            }

            metricChartCardSection(
                title: "速度",
                metric: .speed,
                fillColor: VeloPalette.chartSpeedFill,
                showElevationSilhouette: analytics.hasMeaningfulElevation,
                hasMetricData: true,
                summaryRows: speedSummaryRows
            )

            if shouldShowCadenceSection {
                metricChartCardSection(
                    title: "踏频",
                    metric: .cadence,
                    fillColor: VeloPalette.chartCadenceFill,
                    showElevationSilhouette: analytics.hasMeaningfulElevation,
                    hasMetricData: analytics.hasCadenceData,
                    summaryRows: cadenceSummaryRows
                )
            }

            if shouldShowPowerSection {
                metricChartCardSection(
                    title: "功率",
                    metric: .power,
                    fillColor: VeloPalette.chartPowerFill,
                    showElevationSilhouette: analytics.hasMeaningfulElevation,
                    hasMetricData: analytics.hasPowerData,
                    summaryRows: powerSummaryRows
                )
            }

            if let gearUsageSummary {
                RideGearUsageCardView(summary: gearUsageSummary)
            }

            if analytics.hasValidAltitude {
                elevationChartCardSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 卡片 1：统一苹果健身“心率”圆角卡片（上半区五色精确 5 区间 / 下半区顺滑心率曲线+峰值+红字平均）

    private var heartRateSection: some View {
        let hasZoneSection = totalHeartRateZoneDuration > 0
        let hasHeartRateChart = !isLoading
            && analytics.hasHeartRateData
            && analytics.preparedChart(for: .heartRate) != nil
        let hasCurveOrSummarySection = isLoading
            || hasHeartRateChart
            || effectiveAverageHeartRate != nil
            || effectiveMaxHeartRate != nil

        return MetricChartCardContainer(title: "心率") {
            VStack(alignment: .leading, spacing: 0) {
                if hasZoneSection {
                    HeartRateZoneChartView(
                        heartRateZoneSeconds: heartRateZoneSeconds,
                        settings: settings
                    )

                    if hasCurveOrSummarySection {
                        HairlineDivider(axis: .horizontal)
                            .opacity(0.45)
                            .padding(.vertical, 16)
                    }
                }

                metricChartArea(
                    metric: .heartRate,
                    fillColor: VeloPalette.chartHeartRateFill,
                    showElevationSilhouette: analytics.hasMeaningfulElevation,
                    hasMetricData: analytics.hasHeartRateData,
                    chartHeight: 176
                )

                if effectiveAverageHeartRate != nil || effectiveMaxHeartRate != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if let avgHR = effectiveAverageHeartRate {
                            Text("平均 \(avgHR) bpm")
                                .font(VeloTypography.body(size: 15, weight: .semibold))
                                .foregroundStyle(VeloPalette.semanticHeartRate)
                        }

                        Spacer(minLength: 8)

                        if let maxHR = effectiveMaxHeartRate {
                            Text("峰值 \(maxHR) bpm")
                                .font(VeloTypography.metricLabel(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, hasHeartRateChart ? 12 : 4)
                }
            }
        }
    }

    // MARK: - 海拔专属卡片（语义坡度着色 + 120Hz 坡度搓擦 + 按需自动爬坡列表）

    private var elevationChartCardSection: some View {
        let showsChart = isLoading || analytics.chartPoints(for: .altitude).count >= 2
        let climbs = isLoading ? [] : analytics.detectedClimbs

        return MetricChartCardContainer(title: "海拔") {
            VStack(alignment: .leading, spacing: 0) {
                metricChartArea(
                    metric: .altitude,
                    fillColor: VeloPalette.chartElevationFill,
                    showElevationSilhouette: false,
                    hasMetricData: true,
                    chartHeight: 195
                )

                if !climbs.isEmpty {
                    VStack(spacing: 12) {
                        ForEach(Array(climbs.enumerated()), id: \.element.id) { idx, climb in
                            if idx > 0 {
                                HairlineDivider(axis: .horizontal).opacity(0.28)
                            }
                            detectedClimbRow(climb)
                        }
                    }
                    .padding(.top, showsChart ? 16 : 0)

                    if !elevationSummaryRows.isEmpty {
                        HairlineDivider(axis: .horizontal)
                            .opacity(0.36)
                            .padding(.top, 14)
                    }
                }

                if !elevationSummaryRows.isEmpty {
                    VStack(spacing: 14) {
                        ForEach(Array(elevationSummaryRows.enumerated()), id: \.offset) { idx, row in
                            if idx > 0 {
                                HairlineDivider(axis: .horizontal).opacity(0.32)
                            }
                            metricSummaryRow(label: row.0, value: row.1)
                        }
                    }
                    .padding(.top, !climbs.isEmpty ? 14 : (showsChart ? 18 : 0))
                }
            }
        }
    }

    private func detectedClimbRow(_ climb: DetectedRideClimb) -> some View {
        let lengthText: String = climb.lengthMeters >= 1000.0
            ? String(format: "%.1f km", climb.lengthMeters / 1000.0)
            : "\(Int(climb.lengthMeters.rounded())) m"
        let rangeText = String(format: "%.1f–%.1f km", climb.startDistanceKm, climb.endDistanceKm)
        let gainText = "↑\(RideMetricsFormatter.elevationMeters(climb.elevationGainMeters)) m"
        let gradeText = String(format: "均 %.1f%%", climb.averageGradePercent)
        let gradeColor = Self.gradeTextColor(for: climb.gradeTier)

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 6) {
                    Text("爬坡 \(climb.index)")
                        .font(VeloTypography.body(size: 14.5, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .lineLimit(1)

                    if let category = climb.category {
                        Text(category.displayLabel)
                            .font(VeloTypography.caption(size: 10.5, weight: .semibold))
                            .foregroundStyle(gradeColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(gradeColor.opacity(0.45), lineWidth: 0.75)
                            )
                            .lineLimit(1)
                    }
                }

                Text(rangeText)
                    .font(VeloTypography.caption(size: 12, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(lengthText) · \(gainText) ·")
                    .font(VeloTypography.custom(size: 13.5, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)

                Text(gradeText)
                    .font(VeloTypography.custom(size: 13.5, weight: .semibold))
                    .foregroundStyle(gradeColor)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.82)
        }
        .accessibilityElement(children: .combine)
    }

    static func gradeStrokeColor(for tier: RideElevationGradeTier) -> Color {
        switch tier {
        case .gentle: VeloPalette.elevationGradeGentle
        case .moderate: VeloPalette.elevationGradeModerate
        case .steep: VeloPalette.elevationGradeSteep
        }
    }

    static func gradeTextColor(for tier: RideElevationGradeTier) -> Color {
        switch tier {
        case .gentle: VeloPalette.elevationGradeGentleText
        case .moderate: VeloPalette.amberText
        case .steep: VeloPalette.semanticHeartRate
        }
    }

    // MARK: - 统一标准图表卡片构建器（速度 / 功率 / 踏频 / 海拔）

    private func metricChartCardSection(
        title: String,
        metric: RideChartMetric,
        fillColor: Color,
        showElevationSilhouette: Bool,
        hasMetricData: Bool,
        summaryRows: [(String, String)]
    ) -> some View {
        let showsChart = isLoading || (hasMetricData && analytics.chartPoints(for: metric).count >= 2)
        return MetricChartCardContainer(title: title) {
            VStack(alignment: .leading, spacing: 0) {
                metricChartArea(
                    metric: metric,
                    fillColor: fillColor,
                    showElevationSilhouette: showElevationSilhouette,
                    hasMetricData: hasMetricData,
                    chartHeight: 195
                )

                if !summaryRows.isEmpty {
                    VStack(spacing: 14) {
                        ForEach(Array(summaryRows.enumerated()), id: \.offset) { idx, row in
                            if idx > 0 {
                                HairlineDivider(axis: .horizontal).opacity(0.32)
                            }
                            metricSummaryRow(label: row.0, value: row.1)
                        }
                    }
                    .padding(.top, showsChart ? 18 : 0)
                }
            }
        }
    }

    @ViewBuilder
    private func metricChartArea(
        metric: RideChartMetric,
        fillColor: Color,
        showElevationSilhouette: Bool,
        hasMetricData: Bool,
        chartHeight: CGFloat
    ) -> some View {
        if isLoading {
            chartLoadingPlaceholder
        } else if hasMetricData,
                  let preparedModel = analytics.preparedChart(for: metric) {
            StravaSolidAreaChart(
                metric: metric,
                dataVersion: analyticsVersion,
                preparedModel: preparedModel,
                fillColor: fillColor,
                showElevationSilhouette: showElevationSilhouette,
                chartHeight: chartHeight,
                onSelectPoint: onSelectPoint
            )
        }
    }

    // MARK: - 卡片内极简左标右值汇总行

    private func metricSummaryRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(VeloTypography.body(size: 15, weight: .regular))
                .foregroundStyle(.secondary)

            Spacer(minLength: 12)

            Text(value)
                .font(VeloTypography.custom(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .frame(minHeight: 22)
    }

    private var chartLoadingPlaceholder: some View {
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .frame(height: 185)
    }
}

private struct MetricChartCardContainer<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader(title)
            RideDetailCard(content: content)
        }
    }
}

// MARK: - 独立实心面积图渲染器（消费快照后台预计算模型，主线程零构建开销，支持拖动十字准星与地图游标联动）

/// 图表拖动悬浮读数气泡边缘钳位纯逻辑（支持确定性单元测试）。
nonisolated enum ChartScrubCalloutLayout {
    /// 计算悬浮读数气泡的水平中心 X 坐标，确保气泡完整落在 `[edgeInset, containerWidth - edgeInset]` 内，绝不左右裁切。
    static func clampedCenterX(
        anchorX: CGFloat,
        calloutWidth: CGFloat,
        containerWidth: CGFloat,
        edgeInset: CGFloat = 2
    ) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0 else { return 0 }
        let safeInset = max(0, edgeInset.isFinite ? edgeInset : 0)
        let safeCalloutWidth = max(0, calloutWidth.isFinite ? calloutWidth : 0)
        let availableWidth = max(0, containerWidth - safeInset * 2)
        if safeCalloutWidth >= availableWidth {
            return containerWidth * 0.5
        }
        let halfWidth = safeCalloutWidth * 0.5
        let minCenterX = safeInset + halfWidth
        let maxCenterX = containerWidth - safeInset - halfWidth
        let safeAnchor = anchorX.isFinite ? anchorX : containerWidth * 0.5
        return min(max(safeAnchor, minCenterX), maxCenterX)
    }

    /// 提取当前寻点轨迹的紧凑档位文本（有有效前后齿数时返回 `52×17T`，无齿数但有档位索引时返回 `7档` / `2-7档`，无档位返回 `nil`）。
    static func gearBadgeText(for point: TrackPoint) -> String? {
        if let front = point.frontGearTeeth, front > 0,
           let rear = point.rearGearTeeth, rear > 0 {
            return "\(front)×\(rear)T"
        }
        if let rearIdx = point.rearGearIndex, (1...13).contains(rearIdx) {
            if let frontIdx = point.frontGearIndex, (1...3).contains(frontIdx) {
                return "\(frontIdx)-\(rearIdx)档"
            }
            return "\(rearIdx)档"
        }
        return nil
    }

    /// 构造详情图表横向拖拽寻点浮标文本（当当前点具备有效档位数据时自动紧凑追加档位读数）。
    static func calloutText(
        distanceText: String,
        valueText: String,
        point: TrackPoint
    ) -> String {
        if let gearText = gearBadgeText(for: point) {
            return "\(distanceText) · \(valueText) · \(gearText)"
        }
        return "\(distanceText) · \(valueText)"
    }

    /// 格式化图表 Y 轴数值刻度（速度整数刻度去除冗余 `.0`，其余指标取整）。
    static func formatYAxisValue(_ value: Double, for metric: RideChartMetric) -> String {
        guard value.isFinite else { return "0" }
        switch metric {
        case .speed:
            let rounded = value.rounded()
            if abs(value - rounded) < 0.05 {
                return String(Int(rounded))
            }
            return String(format: "%.1f", value)
        case .heartRate, .power, .cadence, .altitude:
            return String(Int(value.rounded()))
        }
    }

    /// 格式化海拔图实时搓擦坡度读数（如 `+5.9%` / `-3.2%` / `0.0%`）。
    static func formatSignedGradePercent(_ gradePercent: Double) -> String {
        guard gradePercent.isFinite else { return "0.0%" }
        let clamped = min(
            RideElevationGradeAnalyzer.maxAbsGradePercent,
            max(-RideElevationGradeAnalyzer.maxAbsGradePercent, gradePercent)
        )
        if abs(clamped) < 0.05 {
            return "0.0%"
        }
        return String(format: "%+.1f%%", clamped)
    }

    /// 格式化图表悬浮气泡读数。
    @MainActor
    static func formatScrubValue(
        for point: TrackPoint,
        metric: RideChartMetric,
        gradePercent: Double? = nil
    ) -> String {
        switch metric {
        case .heartRate:
            if let hr = point.heartRate, PhysiologyBounds.isValidHeartRateSample(hr) {
                return "\(hr) bpm"
            }
            return "--"
        case .speed:
            return "\(RideMetricsFormatter.speedKmh(point.speed)) km/h"
        case .power:
            let effectivePower = point.cadence == 0 ? 0.0 : point.estimatedPower
            return "\(RideMetricsFormatter.powerWatts(effectivePower)) W"
        case .cadence:
            if let rpm = point.cadence, PhysiologyBounds.isValidCadenceRPM(rpm, allowZero: true) {
                return "\(rpm) RPM"
            }
            return "--"
        case .altitude:
            let altText = "\(RideMetricsFormatter.altitudeMeters(point.altitude)) m"
            if let gradePercent, gradePercent.isFinite {
                return "\(altText) · \(formatSignedGradePercent(gradePercent))"
            }
            return altText
        }
    }
}

/// 单张面积图局部搓擦隔离状态：仅由顶部读数槽与 `.chartOverlay` 子视图观测，避免 120Hz 手指拖动触发外层 `Chart` 520+ `AreaMark` 重 diff。
@MainActor
@Observable
private final class ChartScrubLocalState {
    var scrubbedDistanceKm: Double?
    var plotMinX: CGFloat = 0
    var plotWidth: CGFloat = 0
    @ObservationIgnored var lastHapticKilometer: Int?

    func reset() {
        if scrubbedDistanceKm != nil {
            scrubbedDistanceKm = nil
        }
        lastHapticKilometer = nil
    }
}

private struct StravaSolidAreaChart: View {
    let metric: RideChartMetric
    let dataVersion: Int
    let preparedModel: PreparedSolidAreaChartModel
    let fillColor: Color
    let showElevationSilhouette: Bool
    var chartHeight: CGFloat = 195
    let onSelectPoint: @MainActor (TrackPoint?) -> Void

    @State private var localScrub = ChartScrubLocalState()

    private var scrubSelectionBinding: Binding<Double?> {
        Binding(
            get: { localScrub.scrubbedDistanceKm },
            set: { newDistanceKm in
                guard localScrub.scrubbedDistanceKm != newDistanceKm else { return }
                localScrub.scrubbedDistanceKm = newDistanceKm
                if let km = newDistanceKm {
                    let wholeKm = Int(floor(max(0, km)))
                    if let prevKm = localScrub.lastHapticKilometer, wholeKm != prevKm {
                        HapticFeedback.selection()
                    }
                    localScrub.lastHapticKilometer = wholeKm
                    onSelectPoint(ChartDownsampler.nearestPoint(in: preparedModel.scrubSourcePoints, toDistanceKm: km))
                } else {
                    localScrub.lastHapticKilometer = nil
                    onSelectPoint(nil)
                }
            }
        )
    }

    var body: some View {
        let model = preparedModel
        let domain = model.domain
        let maxKm = model.maxDistanceKm

        let areaGradient = LinearGradient(
            colors: [
                fillColor.opacity(metric == .altitude ? 0.22 : 0.28),
                fillColor.opacity(0.02),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        let elevationGradeLineGradient: LinearGradient? = {
            guard metric == .altitude, !model.gradeColorStops.isEmpty else { return nil }
            let stops = model.gradeColorStops.map { stop in
                Gradient.Stop(
                    color: RideAnalysisChartView.gradeStrokeColor(for: stop.tier),
                    location: stop.location
                )
            }
            return LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
        }()

        VStack(alignment: .leading, spacing: 4) {
            ChartScrubHeaderPillView(
                localScrub: localScrub,
                metric: metric,
                preparedModel: model
            )
            .frame(height: 26)

            Chart {
                // 1. 底层浅灰海拔山影轮廓（仅在心率/速度/功率图且海拔极差 >= 1m 时显示）
                if showElevationSilhouette && model.hasMeaningfulElevation {
                    ForEach(model.elevationSilhouetteSeries, id: \.offset) { item in
                        AreaMark(
                            x: .value("距离", item.distanceKm),
                            yStart: .value("基线", domain.lowerBound),
                            yEnd: .value("海拔山影", item.mappedAlt),
                            series: .value("图层", "elevation_silhouette")
                        )
                        .foregroundStyle(VeloPalette.stravaElevationSilhouette.opacity(0.5))
                        .interpolationMethod(.monotone)
                    }
                }

                // 2. 通透线性渐变面积 + 顶部 2pt 清晰实线描边（纯静态图层，零搓擦 Mark 依赖，120Hz 搓擦不触发重 diff）
                if model.validMetricSeries.count == 1, let single = model.validMetricSeries.first {
                    PointMark(
                        x: .value("距离", single.distanceKm),
                        y: .value(metric.title, single.value)
                    )
                    .symbolSize(40)
                    .foregroundStyle(fillColor)
                } else {
                    ForEach(model.validMetricSeries, id: \.offset) { item in
                        AreaMark(
                            x: .value("距离", item.distanceKm),
                            yStart: .value("基线", domain.lowerBound),
                            yEnd: .value(metric.title, item.value),
                            series: .value("图层", "\(metric.rawValue)_area_\(item.segmentID)")
                        )
                        .foregroundStyle(areaGradient)
                        .interpolationMethod(.monotone)
                    }

                    ForEach(model.validMetricSeries, id: \.offset) { item in
                        LineMark(
                            x: .value("距离", item.distanceKm),
                            y: .value(metric.title, item.value),
                            series: .value("图层", "\(metric.rawValue)_line_\(item.segmentID)")
                        )
                        .foregroundStyle(
                            elevationGradeLineGradient
                                ?? LinearGradient(colors: [fillColor], startPoint: .leading, endPoint: .trailing)
                        )
                        .lineStyle(StrokeStyle(lineWidth: metric == .altitude ? 2.2 : 2.0, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                    }
                }
            }
            .chartXScale(domain: 0...maxKm)
            .chartYScale(domain: domain)
            .chartXSelection(value: scrubSelectionBinding)
            .chartOverlay { proxy in
                ChartScrubOverlayView(
                    proxy: proxy,
                    localScrub: localScrub,
                    metric: metric,
                    preparedModel: model,
                    fillColor: fillColor
                )
            }
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks(values: model.allXTicks) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(VeloPalette.chartGridLine)
                    AxisValueLabel(
                        anchor: ((value.as(Double.self) ?? 0) / max(maxKm, 1e-6)) > 0.86 ? .topTrailing : .top
                    ) {
                        if let km = value.as(Double.self),
                           km > 1e-4,
                           abs(km - maxKm) > 1e-4 {
                            Text(ChartAxisTicks.formatDistanceTick(km, step: model.xTickStep))
                                .font(VeloTypography.caption(size: 11, weight: .regular))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: model.allYTicks) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(VeloPalette.chartGridLine)
                    AxisValueLabel {
                        if let num = value.as(Double.self) {
                            if abs(num - domain.lowerBound) < 1e-4 {
                                Text(yAxisUnitLabel)
                                    .font(VeloTypography.caption(size: 11, weight: .regular))
                                    .foregroundStyle(.secondary)
                            } else if abs(num - domain.upperBound) >= 1e-4 {
                                Text(ChartScrubCalloutLayout.formatYAxisValue(num, for: metric))
                                    .font(VeloTypography.caption(size: 11, weight: .regular))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: chartHeight)
            .contentShape(Rectangle())
        }
        .onChange(of: dataVersion) { _, _ in
            localScrub.reset()
        }
    }

    private var yAxisUnitLabel: String {
        metric == .heartRate ? "bpm" : metric.unit
    }
}

/// 图表顶部预留 26pt 搓擦读数气泡槽：与 `plotFrame.minY` 物理分离，拖过峰值也绝不遮挡曲线高点，并保持 120Hz `Chart` 零重绘。
private struct ChartScrubHeaderPillView: View {
    private static let calloutUIFont = VeloTypography.uiFont(size: 12, weight: .semibold)

    let localScrub: ChartScrubLocalState
    let metric: RideChartMetric
    let preparedModel: PreparedSolidAreaChartModel

    @State private var measuredCalloutLabel: String = ""
    @State private var measuredCalloutWidth: CGFloat = 0

    var body: some View {
        let activePoint: TrackPoint? = {
            guard let km = localScrub.scrubbedDistanceKm else { return nil }
            return ChartDownsampler.nearestPoint(in: preparedModel.scrubSourcePoints, toDistanceKm: km)
        }()

        GeometryReader { geometry in
            if let point = activePoint {
                let maxKm = max(preparedModel.maxDistanceKm, 1e-6)
                let activeKm = point.distanceFromStart.isFinite ? max(0, point.distanceFromStart / 1000.0) : 0
                let clampedFraction = min(max(activeKm / maxKm, 0), 1)
                let anchorX: CGFloat = localScrub.plotWidth > 1
                    ? localScrub.plotMinX + localScrub.plotWidth * CGFloat(clampedFraction)
                    : geometry.size.width * CGFloat(clampedFraction)

                let distText = "\(RideMetricsFormatter.distanceKm(point.distanceFromStart)) km"
                let activeGrade: Double? = (metric == .altitude)
                    ? preparedModel.interpolatedGradePercent(atDistanceKm: activeKm)
                    : nil
                let valueText = ChartScrubCalloutLayout.formatScrubValue(
                    for: point,
                    metric: metric,
                    gradePercent: activeGrade
                )
                let labelText = ChartScrubCalloutLayout.calloutText(
                    distanceText: distText,
                    valueText: valueText,
                    point: point
                )
                let estimatedWidth = ((labelText as NSString).size(withAttributes: [.font: Self.calloutUIFont]).width).rounded(.up) + 22.0
                let effectiveWidth = labelText == measuredCalloutLabel
                    ? max(estimatedWidth, measuredCalloutWidth)
                    : estimatedWidth
                let clampedCenterX = ChartScrubCalloutLayout.clampedCenterX(
                    anchorX: anchorX,
                    calloutWidth: effectiveWidth,
                    containerWidth: geometry.size.width,
                    edgeInset: 2
                )

                Text(labelText)
                    .font(VeloTypography.caption(size: 12, weight: .semibold))
                    .foregroundStyle(VeloPalette.accentForeground)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(VeloPalette.accent, in: Capsule())
                    .shadow(color: VeloPalette.softShadow, radius: 6, x: 0, y: 2)
                    .fixedSize(horizontal: true, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { pillProxy in
                        pillProxy.size.width
                    } action: { newWidth in
                        if newWidth > 0, (measuredCalloutLabel != labelText || abs(newWidth - measuredCalloutWidth) > 0.5) {
                            measuredCalloutLabel = labelText
                            measuredCalloutWidth = newWidth
                        }
                    }
                    .position(x: clampedCenterX, y: geometry.size.height * 0.5)
            } else {
                Color.clear
            }
        }
        .allowsHitTesting(false)
    }
}

/// 独立 120Hz 搓擦覆盖层：仅在绘图区内渲染竖直准星与高亮点圆环（浮标已迁移至顶部独立预留槽），并同步 `plotFrame` 供顶部气泡对齐。
private struct ChartScrubOverlayView: View {
    private struct PlotBounds: Equatable {
        let minX: CGFloat
        let width: CGFloat
    }

    let proxy: ChartProxy
    let localScrub: ChartScrubLocalState
    let metric: RideChartMetric
    let preparedModel: PreparedSolidAreaChartModel
    let fillColor: Color

    var body: some View {
        let activePoint: TrackPoint? = {
            guard let km = localScrub.scrubbedDistanceKm else { return nil }
            return ChartDownsampler.nearestPoint(in: preparedModel.scrubSourcePoints, toDistanceKm: km)
        }()

        GeometryReader { geometry in
            let plotFrame: CGRect? = proxy.plotFrame.map { geometry[$0] }
            let plotBounds = plotFrame.map { PlotBounds(minX: $0.minX, width: $0.width) }

            ZStack {
                if let point = activePoint, let plotFrame {
                    let maxKm = preparedModel.maxDistanceKm
                    let domain = preparedModel.domain
                    let activeKm = point.distanceFromStart.isFinite ? max(0, point.distanceFromStart / 1000.0) : 0
                    let clampedActiveKm = min(max(activeKm, 0), maxKm)

                    if let xInPlot = proxy.position(forX: clampedActiveKm) {
                        let anchorX = plotFrame.minX + xInPlot

                        Rectangle()
                            .fill(VeloPalette.accent.opacity(0.75))
                            .frame(width: 1.0, height: plotFrame.height)
                            .position(x: anchorX, y: plotFrame.midY)

                        let resolvedDotValue: Double? = (metric == .heartRate)
                            ? (preparedModel.interpolatedValue(atDistanceKm: clampedActiveKm) ?? metric.value(from: point))
                            : metric.value(from: point)
                        if let rawVal = resolvedDotValue,
                           rawVal.isFinite,
                           let yInPlot = proxy.position(forY: min(max(rawVal, domain.lowerBound), domain.upperBound)) {
                            let dotY = plotFrame.minY + yInPlot
                            let dotFillColor: Color = {
                                if metric == .altitude,
                                   let grade = preparedModel.interpolatedGradePercent(atDistanceKm: clampedActiveKm) {
                                    return RideAnalysisChartView.gradeStrokeColor(
                                        for: RideElevationGradeTier.classify(gradePercent: grade)
                                    )
                                }
                                return fillColor
                            }()
                            Circle()
                                .fill(VeloPalette.cardSurface)
                                .frame(width: 10, height: 10)
                                .overlay {
                                    Circle()
                                        .fill(dotFillColor)
                                        .frame(width: 6.0, height: 6.0)
                                }
                                .position(x: anchorX, y: dotY)
                        }
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .allowsHitTesting(false)
            .onChange(of: plotBounds, initial: true) { _, newBounds in
                guard let newBounds, newBounds.width > 1 else { return }
                if abs(localScrub.plotMinX - newBounds.minX) > 0.5 {
                    localScrub.plotMinX = newBounds.minX
                }
                if abs(localScrub.plotWidth - newBounds.width) > 0.5 {
                    localScrub.plotWidth = newBounds.width
                }
            }
        }
    }
}

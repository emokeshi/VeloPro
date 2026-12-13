//
//  RideAnalysisChartView.swift
//  VeloPro
//
//  统一苹果健身圆角卡片风格图表群组（心率 + 体能训练后心率 + 速度 + 功率 + 海拔）：
//  - 全部装入统一 20pt 圆角卡片，区块标题 20pt Bold 置于各自卡片上方左对齐
//  - 心率卡片合并顺滑心率曲线、峰值标、红字“平均 xxx 次/分”与苹果五色精确 5 区间分布
//  - 体能训练后心率卡片（若有有效恢复数据）紧贴心率卡片正下方展示
//  - 速度 / 功率 / 海拔保留实心平滑面积图、手指拖动十字准星与地图游标联动及左标右值汇总行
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

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if shouldShowHeartRateSection {
                heartRateSection
            }

            if let postWorkoutRecovery {
                PostWorkoutHeartRateCardView(recovery: postWorkoutRecovery)
            }

            speedSection

            if shouldShowPowerSection {
                powerSection
            }

            if shouldShowCadenceSection {
                cadenceSection
            }

            if analytics.hasValidAltitude {
                elevationSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 卡片 1：统一苹果健身“心率”圆角卡片（上半区曲线+峰值+红字平均 / 下半区五色精确 5 区间）

    private var heartRateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader("心率")

            RideDetailCard {
                VStack(alignment: .leading, spacing: 0) {
                    if let maxHR = effectiveMaxHeartRate, !isLoading {
                        HStack {
                            Spacer()
                            Text("\(maxHR)")
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .padding(.bottom, 4)
                    }

                    if isLoading {
                        chartLoadingPlaceholder
                    } else if analytics.hasHeartRateData,
                              let preparedModel = analytics.preparedChart(for: .heartRate) {
                        StravaSolidAreaChart(
                            metric: .heartRate,
                            dataVersion: analyticsVersion,
                            preparedModel: preparedModel,
                            fillColor: VeloPalette.semanticHeartRate,
                            showElevationSilhouette: analytics.hasMeaningfulElevation,
                            chartHeight: 176,
                            onSelectPoint: onSelectPoint
                        )
                    }

                    if effectiveAverageHeartRate != nil || effectiveMaxHeartRate != nil {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            if let avgHR = effectiveAverageHeartRate {
                                Text("平均 \(avgHR) 次/分")
                                    .font(.system(size: 15, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(VeloPalette.semanticHeartRate)
                            }

                            Spacer(minLength: 8)

                            if let maxHR = effectiveMaxHeartRate {
                                Text("峰值 \(maxHR) 次/分")
                                    .font(.system(size: 13, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.top, analytics.hasHeartRateData && !isLoading ? 12 : 4)
                    }

                    if totalHeartRateZoneDuration > 0 {
                        HairlineDivider(axis: .horizontal)
                            .opacity(0.45)
                            .padding(.top, 16)

                        HeartRateZoneChartView(
                            heartRateZoneSeconds: heartRateZoneSeconds,
                            settings: settings
                        )
                        .padding(.top, 16)
                    }
                }
            }
        }
    }

    // MARK: - 卡片 2：速度（统一圆角卡片 + 实心平滑面积图 + 左标右值行）

    private var speedSection: some View {
        let showsSpeedChart = isLoading || analytics.chartPoints(for: .speed).count >= 2
        return VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader("速度")

            RideDetailCard {
                VStack(alignment: .leading, spacing: 0) {
                    if isLoading {
                        chartLoadingPlaceholder
                    } else if let preparedModel = analytics.preparedChart(for: .speed) {
                        StravaSolidAreaChart(
                            metric: .speed,
                            dataVersion: analyticsVersion,
                            preparedModel: preparedModel,
                            fillColor: VeloPalette.semanticSpeed,
                            showElevationSilhouette: analytics.hasMeaningfulElevation,
                            onSelectPoint: onSelectPoint
                        )
                    }

                    VStack(spacing: 14) {
                        metricSummaryRow(
                            label: "平均速度",
                            value: "\(RideMetricsFormatter.speedKmh(displayMetrics.averageMovingSpeed)) km/h"
                        )
                        HairlineDivider(axis: .horizontal).opacity(0.32)
                        metricSummaryRow(
                            label: "最大速度",
                            value: "\(RideMetricsFormatter.speedKmh(displayMetrics.maxSpeed)) km/h"
                        )
                        HairlineDivider(axis: .horizontal).opacity(0.32)
                        metricSummaryRow(
                            label: "移动时间",
                            value: RideMetricsFormatter.detailDuration(ride.movingTime)
                        )
                        HairlineDivider(axis: .horizontal).opacity(0.32)
                        metricSummaryRow(
                            label: "全程耗时",
                            value: RideMetricsFormatter.detailDuration(ride.elapsedTime)
                        )
                    }
                    .padding(.top, showsSpeedChart ? 18 : 0)
                }
            }
        }
    }

    // MARK: - 卡片 3：功率（统一圆角卡片 + 实心平滑面积图 + 左标右值行）

    private var powerSection: some View {
        let showsPowerChart = isLoading || (analytics.hasPowerData && analytics.chartPoints(for: .power).count >= 2)
        return VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader("功率")

            RideDetailCard {
                VStack(alignment: .leading, spacing: 0) {
                    if isLoading {
                        chartLoadingPlaceholder
                    } else if analytics.hasPowerData,
                              let preparedModel = analytics.preparedChart(for: .power) {
                        StravaSolidAreaChart(
                            metric: .power,
                            dataVersion: analyticsVersion,
                            preparedModel: preparedModel,
                            fillColor: VeloPalette.stravaPowerFill,
                            showElevationSilhouette: analytics.hasMeaningfulElevation,
                            onSelectPoint: onSelectPoint
                        )
                    }

                    let powerRows: [(String, String)] = {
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
                    }()

                    if !powerRows.isEmpty {
                        VStack(spacing: 14) {
                            ForEach(Array(powerRows.enumerated()), id: \.offset) { idx, row in
                                if idx > 0 {
                                    HairlineDivider(axis: .horizontal).opacity(0.32)
                                }
                                metricSummaryRow(label: row.0, value: row.1)
                            }
                        }
                        .padding(.top, showsPowerChart ? 18 : 0)
                    }
                }
            }
        }
    }

    // MARK: - 卡片 3B：踏频（条件展示，统一圆角卡片 + 实心平滑面积图 + 左标右值行）

    private var cadenceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader("踏频")

            RideDetailCard {
                VStack(alignment: .leading, spacing: 0) {
                    let showsCadenceChart = isLoading || (analytics.hasCadenceData && analytics.chartPoints(for: .cadence).count >= 2)
                    if isLoading {
                        chartLoadingPlaceholder
                    } else if analytics.hasCadenceData,
                              let preparedModel = analytics.preparedChart(for: .cadence) {
                        StravaSolidAreaChart(
                            metric: .cadence,
                            dataVersion: analyticsVersion,
                            preparedModel: preparedModel,
                            fillColor: VeloPalette.semanticCadence,
                            showElevationSilhouette: analytics.hasMeaningfulElevation,
                            onSelectPoint: onSelectPoint
                        )
                    }

                    let cadenceRows: [(String, String)] = {
                        var rows: [(String, String)] = []
                        if let avgCadence = effectiveAverageCadence {
                            rows.append(("平均踏频", "\(avgCadence) RPM"))
                        }
                        if let maxCadence = effectiveMaxCadence {
                            rows.append(("峰值踏频", "\(maxCadence) RPM"))
                        }
                        return rows
                    }()

                    if !cadenceRows.isEmpty {
                        VStack(spacing: 14) {
                            ForEach(Array(cadenceRows.enumerated()), id: \.offset) { idx, row in
                                if idx > 0 {
                                    HairlineDivider(axis: .horizontal).opacity(0.32)
                                }
                                metricSummaryRow(label: row.0, value: row.1)
                            }
                        }
                        .padding(.top, showsCadenceChart ? 18 : 0)
                    }
                }
            }
        }
    }

    // MARK: - 卡片 4：海拔（统一圆角卡片 + 实心暖灰面积图 + 爬升/最高/最低海拔）

    private var elevationSection: some View {
        let showsElevationChart = isLoading || analytics.chartPoints(for: .altitude).count >= 2
        return VStack(alignment: .leading, spacing: 10) {
            RideDetailSectionHeader("海拔")

            RideDetailCard {
                VStack(alignment: .leading, spacing: 0) {
                    if isLoading {
                        chartLoadingPlaceholder
                    } else if let preparedModel = analytics.preparedChart(for: .altitude) {
                        StravaSolidAreaChart(
                            metric: .altitude,
                            dataVersion: analyticsVersion,
                            preparedModel: preparedModel,
                            fillColor: VeloPalette.stravaElevationFill,
                            showElevationSilhouette: false,
                            onSelectPoint: onSelectPoint
                        )
                    }

                    let elevRows: [(String, String)] = {
                        var rows: [(String, String)] = [
                            ("爬升海拔", "\(RideMetricsFormatter.elevationMeters(ride.totalElevationGain)) m")
                        ]
                        if let maxAltitude = displayMetrics.maxAltitude {
                            rows.append(("最高海拔", "\(RideMetricsFormatter.altitudeMeters(maxAltitude)) m"))
                        }
                        if let minAltitude = displayMetrics.minAltitude {
                            rows.append(("最低海拔", "\(RideMetricsFormatter.altitudeMeters(minAltitude)) m"))
                        }
                        return rows
                    }()

                    VStack(spacing: 14) {
                        ForEach(Array(elevRows.enumerated()), id: \.offset) { idx, row in
                            if idx > 0 {
                                HairlineDivider(axis: .horizontal).opacity(0.32)
                            }
                            metricSummaryRow(label: row.0, value: row.1)
                        }
                    }
                    .padding(.top, showsElevationChart ? 18 : 0)
                }
            }
        }
    }

    // MARK: - 卡片内极简左标右值汇总行

    private func metricSummaryRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.secondary)

            Spacer(minLength: 12)

            Text(value)
                .font(.system(size: 16, weight: .bold))
                .monospacedDigit()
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
}

/// 单张面积图局部搓擦隔离状态：仅由 `.chartOverlay` 子视图观测，避免 120Hz 手指拖动触发外层 `Chart` 520+ `AreaMark` 重 diff。
@MainActor
@Observable
private final class ChartScrubLocalState {
    var scrubbedDistanceKm: Double?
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
                    .foregroundStyle(VeloPalette.stravaElevationSilhouette)
                    .interpolationMethod(.monotone)
                }
            }

            // 2. 饱满实心高饱和色主面积图（纯静态图层，零搓擦 Mark 依赖，120Hz 搓擦不触发重 diff）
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
                        series: .value("图层", metric.rawValue)
                    )
                    .foregroundStyle(fillColor)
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
                    .foregroundStyle(VeloPalette.stravaChartGridLine)
                AxisValueLabel {
                    if let km = value.as(Double.self),
                       km > 1e-4,
                       abs(km - maxKm) > 1e-4 {
                        Text(ChartAxisTicks.formatDistanceTick(km, step: model.xTickStep))
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: model.allYTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(VeloPalette.stravaChartGridLine)
                AxisValueLabel {
                    if let num = value.as(Double.self) {
                        if abs(num - domain.lowerBound) < 1e-4 {
                            Text(yAxisUnitLabel)
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(.secondary)
                        } else if abs(num - domain.upperBound) >= 1e-4 {
                            Text(formatYAxisValue(num, for: metric))
                                .font(.system(size: 11, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: chartHeight)
        .contentShape(Rectangle())
        .onChange(of: dataVersion) { _, _ in
            localScrub.reset()
        }
    }

    private var yAxisUnitLabel: String {
        metric == .heartRate ? "次/分" : metric.unit
    }

    private func formatYAxisValue(_ value: Double, for metric: RideChartMetric) -> String {
        switch metric {
        case .speed:
            return String(format: "%.1f", value)
        case .heartRate, .power, .cadence, .altitude:
            return String(Int(value.rounded()))
        }
    }
}

/// 独立 120Hz 搓擦覆盖层：将竖直准星、高亮点圆环与边缘钳位悬浮读数气泡完全隔离在 `.chartOverlay` 中绘制。
private struct ChartScrubOverlayView: View {
    let proxy: ChartProxy
    let localScrub: ChartScrubLocalState
    let metric: RideChartMetric
    let preparedModel: PreparedSolidAreaChartModel
    let fillColor: Color

    @State private var calloutWidth: CGFloat = 136

    var body: some View {
        let activePoint: TrackPoint? = {
            guard let km = localScrub.scrubbedDistanceKm else { return nil }
            return ChartDownsampler.nearestPoint(in: preparedModel.scrubSourcePoints, toDistanceKm: km)
        }()

        GeometryReader { geometry in
            if let point = activePoint,
               let plotAnchor = proxy.plotFrame {
                let plotFrame = geometry[plotAnchor]
                let maxKm = preparedModel.maxDistanceKm
                let domain = preparedModel.domain
                let activeKm = point.distanceFromStart.isFinite ? max(0, point.distanceFromStart / 1000.0) : 0
                let clampedActiveKm = min(max(activeKm, 0), maxKm)

                if let xInPlot = proxy.position(forX: clampedActiveKm) {
                    let anchorX = plotFrame.minX + xInPlot
                    let clampedCenterX = ChartScrubCalloutLayout.clampedCenterX(
                        anchorX: anchorX,
                        calloutWidth: calloutWidth,
                        containerWidth: geometry.size.width,
                        edgeInset: 2
                    )
                    let pillCenterY = max(14, plotFrame.minY + 12)

                    ZStack {
                        Rectangle()
                            .fill(VeloPalette.primaryText.opacity(0.65))
                            .frame(width: 1.0, height: plotFrame.height)
                            .position(x: anchorX, y: plotFrame.midY)

                        if let rawVal = metric.value(from: point),
                           rawVal.isFinite,
                           let yInPlot = proxy.position(forY: min(max(rawVal, domain.lowerBound), domain.upperBound)) {
                            let dotY = plotFrame.minY + yInPlot
                            Circle()
                                .fill(VeloPalette.detailCardBackground)
                                .frame(width: 9.5, height: 9.5)
                                .overlay {
                                    Circle()
                                        .fill(fillColor)
                                        .frame(width: 6.0, height: 6.0)
                                }
                                .position(x: anchorX, y: dotY)
                        }

                        scrubCalloutPill(for: point)
                            .fixedSize(horizontal: true, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { pillProxy in
                                pillProxy.size.width
                            } action: { newWidth in
                                if newWidth > 0, abs(newWidth - calloutWidth) > 0.5 {
                                    calloutWidth = newWidth
                                }
                            }
                            .position(x: clampedCenterX, y: pillCenterY)
                    }
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private func scrubCalloutPill(for point: TrackPoint) -> some View {
        let distText = "\(RideMetricsFormatter.distanceKm(point.distanceFromStart)) km"
        let valueText = formatScrubValue(for: point)
        let labelText = ChartScrubCalloutLayout.calloutText(
            distanceText: distText,
            valueText: valueText,
            point: point
        )

        return Text(labelText)
            .font(.system(size: 12, weight: .semibold))
            .fontWidth(.condensed)
            .monospacedDigit()
            .foregroundStyle(VeloPalette.detailCardBackground)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(VeloPalette.primaryText, in: Capsule())
            .shadow(color: Color.black.opacity(0.16), radius: 6, x: 0, y: 2)
    }

    private func formatScrubValue(for point: TrackPoint) -> String {
        switch metric {
        case .heartRate:
            if let hr = point.heartRate, PhysiologyBounds.isValidHeartRateSample(hr) {
                return "\(hr) 次/分"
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
            return "\(RideMetricsFormatter.altitudeMeters(point.altitude)) m"
        }
    }
}

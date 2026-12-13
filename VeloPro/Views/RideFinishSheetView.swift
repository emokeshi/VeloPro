//
//  RideFinishSheetView.swift
//  VeloPro
//

import CoreLocation
import Foundation
import MapKit
import SwiftData
import SwiftUI
import UIKit

#if canImport(MAMapKit)
@preconcurrency import MAMapKit

/// 骑行结束结算页顶部静态高德路线预览封装（日夜自适应 + Apple Maps 经典蓝轨迹 + 柔和描边 + 起终点标注）。
private struct AmapRideFinishMapRepresentable: UIViewRepresentable {
    let coordinates: [CLLocationCoordinate2D]
    let colorScheme: ColorScheme

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MAMapView {
        let mapView = AmapMapStyleHelper.makeConfiguredMapView(interactive: false)
        mapView.delegate = context.coordinator
        AmapMapStyleHelper.applyAppearance(
            to: mapView,
            colorScheme: colorScheme,
            isSatelliteEnabled: false,
            is3DEnabled: false
        )
        return mapView
    }

    func updateUIView(_ mapView: MAMapView, context: Context) {
        let coordinator = context.coordinator

        AmapMapStyleHelper.applyAppearance(
            to: mapView,
            colorScheme: colorScheme,
            isSatelliteEnabled: false,
            is3DEnabled: false
        )

        let key = "\(coordinates.count)-\(coordinates.first?.latitude ?? 0)-\(coordinates.last?.longitude ?? 0)-\(colorScheme == .dark)"
        if coordinator.lastRouteKey != key {
            coordinator.lastRouteKey = key
            coordinator.rebuildContent(on: mapView, coordinates: coordinates, colorScheme: colorScheme)
            coordinator.fitRoute(on: mapView, coordinates: coordinates)
        } else if coordinator.pendingFit, !coordinates.isEmpty, mapView.bounds.width > 20, mapView.bounds.height > 20 {
            coordinator.fitRoute(on: mapView, coordinates: coordinates)
        }
    }

    static func dismantleUIView(_ uiView: MAMapView, coordinator: Coordinator) {
        coordinator.casingPolyline = nil
        coordinator.polyline = nil
        coordinator.startAnnotation = nil
        coordinator.endAnnotation = nil
        AmapMapStyleHelper.teardown(mapView: uiView)
    }

    @MainActor
    final class Coordinator: VeloAmapBaseCoordinator {
        var lastRouteKey: String = ""
        var pendingFit: Bool = false
        var casingPolyline: VeloStyledPolyline?
        var polyline: VeloStyledPolyline?
        var startAnnotation: VeloAmapPointAnnotation?
        var endAnnotation: VeloAmapPointAnnotation?

        func rebuildContent(
            on mapView: MAMapView,
            coordinates: [CLLocationCoordinate2D],
            colorScheme: ColorScheme
        ) {
            AmapMapStyleHelper.removeOverlay(&casingPolyline, on: mapView)
            AmapMapStyleHelper.removeOverlay(&polyline, on: mapView)

            if coordinates.count >= 2 {
                if let casing = VeloStyledPolyline.make(
                    coordinates: coordinates,
                    strokeColor: VeloAmapMarkerImages.mapRouteCasingUIColor(for: colorScheme),
                    lineWidth: 5.8
                ) {
                    casingPolyline = casing
                    mapView.add(casing, level: .aboveLabels)
                }
                if let line = VeloStyledPolyline.make(
                    coordinates: coordinates,
                    strokeColor: VeloAmapMarkerImages.mapRouteBlueUIColor(for: colorScheme),
                    lineWidth: 3.8
                ) {
                    polyline = line
                    mapView.add(line, level: .aboveLabels)
                }
            }

            AmapMapStyleHelper.upsertPointAnnotation(
                &startAnnotation,
                kind: .cropStartDot,
                coordinate: coordinates.first,
                on: mapView
            )
            AmapMapStyleHelper.upsertPointAnnotation(
                &endAnnotation,
                kind: .finishPreviewEndDot,
                coordinate: coordinates.count >= 2 ? coordinates.last : nil,
                on: mapView
            )
        }

        func fitRoute(on mapView: MAMapView, coordinates: [CLLocationCoordinate2D]) {
            AmapMapStyleHelper.fitMapRectWhenReady(
                on: mapView,
                coordinates: coordinates,
                edgePadding: { size in
                    let verticalInset = min(24, size.height * 0.375)
                    let horizontalInset = min(24, size.width * 0.375)
                    return UIEdgeInsets(
                        top: verticalInset,
                        left: horizontalInset,
                        bottom: verticalInset,
                        right: horizontalInset
                    )
                },
                animated: false
            ) { [weak self] didFit in
                self?.pendingFit = !didFit
            }
        }
    }
}
#endif

/// 骑行结束结算页轨迹预览纯逻辑预计算器（抽稀至上限 + `WGS-84 → GCJ-02` 纠偏 + 3 点平滑，便于单测）。
nonisolated enum RideFinishRoutePreviewBuilder: Sendable {
    static let defaultMaxRenderedPoints = 2_000

    static func buildDisplayCoordinates(
        from points: [TrackPoint],
        maxRenderedPoints: Int = defaultMaxRenderedPoints
    ) -> [CLLocationCoordinate2D] {
        guard !points.isEmpty else { return [] }

        let limit = max(2, maxRenderedPoints)
        let sampled = RouteUniformSampler.sample(points, maxCount: limit)
        let coords = sampled.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) }
        return RouteSmoothing.smooth(coords)
    }

    static func fittedRegion(for displayCoordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion? {
        CoordinateRegionFitter.fittedRegion(
            for: displayCoordinates,
            spanMultiplier: 1.4,
            minSpanDegrees: 0.004
        )
    }
}

/// 骑行结束结算页可扩展传感器附加指标项（踏频峰值与 Di2 档位/换挡汇总）。
nonisolated struct RideFinishExtraMetricItem: Equatable, Sendable, Identifiable {
    let id: String
    let label: String
    let value: String
    let unit: String?
}

/// 骑行结束结算页可扩展传感器指标成对构建器（消除底部单列 `Color.clear` 空洞，无数据时完全隐藏）。
nonisolated enum RideFinishExtraMetricsBuilder: Sendable {
    struct Row: Equatable, Sendable, Identifiable {
        let id: String
        let leading: RideFinishExtraMetricItem
        let trailing: RideFinishExtraMetricItem?
    }

    static func buildRows(
        averageCadence: Int?,
        maxCadence: Int?,
        trackPoints: [TrackPoint],
        fallbackDrivetrain: Di2DrivetrainConfig = .default1x52
    ) -> [Row] {
        let trackCadence = (averageCadence == nil || maxCadence == nil)
            ? CadenceMetricsProcessor.summarize(trackPoints: trackPoints)
            : nil

        let validAvgCadence: Int? = {
            if let avg = averageCadence, avg > 0, Double(avg) <= CadenceMetricsProcessor.maxValidRPM {
                return avg
            }
            if let fallback = trackCadence?.averageCadence, fallback > 0 {
                return fallback
            }
            return nil
        }()

        let validMaxCadence: Int? = {
            let candidate: Int?
            if let peak = maxCadence, peak > 0, Double(peak) <= CadenceMetricsProcessor.maxValidRPM {
                candidate = peak
            } else if let fallback = trackCadence?.maxCadence, fallback > 0 {
                candidate = fallback
            } else {
                candidate = nil
            }
            if let avg = validAvgCadence, let peak = candidate {
                return max(avg, peak)
            }
            return candidate
        }()

        let gearSummary = RideGearAnalyticsProcessor.analyze(
            trackPoints: trackPoints,
            fallbackDrivetrain: fallbackDrivetrain
        )

        var items: [RideFinishExtraMetricItem] = []
        if let validAvgCadence {
            items.append(
                RideFinishExtraMetricItem(
                    id: "avgCadence",
                    label: "平均踏频",
                    value: "\(validAvgCadence)",
                    unit: "RPM"
                )
            )
        }
        if let validMaxCadence {
            items.append(
                RideFinishExtraMetricItem(
                    id: "maxCadence",
                    label: "峰值踏频",
                    value: "\(validMaxCadence)",
                    unit: "RPM"
                )
            )
        }
        if let gearSummary {
            let cog = gearSummary.mostUsedCog
            if let frontTeeth = cog.frontTeeth, let rearTeeth = cog.rearTeeth, cog.hasResolvedTeeth {
                items.append(
                    RideFinishExtraMetricItem(
                        id: "dominantGear",
                        label: "主力齿比",
                        value: "\(frontTeeth)×\(rearTeeth)",
                        unit: "T"
                    )
                )
            } else {
                items.append(
                    RideFinishExtraMetricItem(
                        id: "dominantGear",
                        label: "主力档位",
                        value: cog.combinationText,
                        unit: nil
                    )
                )
            }
            items.append(
                RideFinishExtraMetricItem(
                    id: "totalShifts",
                    label: "总换挡",
                    value: "\(gearSummary.totalShifts)",
                    unit: "次"
                )
            )
        }

        var rows: [Row] = []
        var index = 0
        while index < items.count {
            let leading = items[index]
            let trailing = (index + 1 < items.count) ? items[index + 1] : nil
            rows.append(
                Row(
                    id: "\(leading.id)-\(trailing?.id ?? "none")",
                    leading: leading,
                    trailing: trailing
                )
            )
            index += 2
        }
        return rows
    }
}

/// Apple Fitness 质感骑行结束总结页：
/// 顶部轨迹预览 + 标题编辑 + 纯净成果卡片 + 底部纯黑白高反差“保存骑行”胶囊按钮。
struct RideFinishSheetView: View {
    @Environment(CyclingSessionManager.self) private var sessionManager
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    private let initialTrackPoints: [TrackPoint]?

    @State private var rideTitle: String = ""
    @State private var isSaving = false
    @State private var isDiscardConfirmPresented = false
    @State private var saveErrorMessage: String?
    @State private var cachedRouteCoordinates: [CLLocationCoordinate2D] = []
    @State private var hasPreparedRouteCoordinates = false
    @State private var cachedExtraMetricRows: [RideFinishExtraMetricsBuilder.Row] = []
    @State private var hasPreparedExtraMetricRows = false
    @FocusState private var isTitleFocused: Bool

    #if !canImport(MAMapKit)
    @State private var cameraPosition: MapCameraPosition = .automatic
    #endif

    init(initialTrackPoints: [TrackPoint]? = nil) {
        self.initialTrackPoints = initialTrackPoints
    }

    private var liveState: LiveRideState {
        sessionManager.liveState
    }

    private var defaultRideTitle: String {
        RideTitleGenerator.defaultTitle(for: liveState.startDate ?? Date())
    }

    private var formattedStartMetadata: String {
        let date = liveState.startDate ?? Date()
        let bikeName = sessionManager.currentSettings.bikeType.displayName
        return "\(RideMetricsFormatter.detailDateTime(date)) · \(bikeName)"
    }

    private var heartRateSummaryValue: String {
        switch (liveState.averageHeartRate, liveState.maxHeartRate) {
        case let (avg?, max?):
            return "\(avg) / \(max)"
        case let (avg?, nil):
            return "\(avg)"
        case let (nil, max?):
            return "-- / \(max)"
        case (nil, nil):
            return "--"
        }
    }

    private var estimatedPowerSummaryValue: String {
        guard liveState.averagePower.isFinite, liveState.averagePower > 0.5 else {
            return "--"
        }
        return RideMetricsFormatter.powerWatts(liveState.averagePower)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        routePreviewSection
                        titleEditorSection
                        coreSummarySection

                        if let saveErrorMessage {
                            errorNoticeBanner(message: saveErrorMessage)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)

                stickySaveButtonBar
            }
            .background(VeloPalette.canvas.ignoresSafeArea())
            .navigationTitle("保存骑行")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("丢弃") {
                        isTitleFocused = false
                        isDiscardConfirmPresented = true
                    }
                    .foregroundStyle(VeloPalette.destructiveRed)
                    .disabled(isSaving || sessionManager.isSaving)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("返回") {
                        isTitleFocused = false
                        dismiss()
                    }
                    .foregroundStyle(VeloPalette.secondaryText)
                    .disabled(isSaving || sessionManager.isSaving || sessionManager.hasPendingFinalizedRide)
                }

                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        isTitleFocused = false
                    }
                    .fontWeight(.semibold)
                    .tint(VeloPalette.athleticBlue)
                }
            }
            .interactiveDismissDisabled(isSaving || sessionManager.hasPendingFinalizedRide)
            .onAppear {
                if rideTitle.isEmpty {
                    rideTitle = defaultRideTitle
                }
            }
            .task {
                guard !hasPreparedRouteCoordinates || !hasPreparedExtraMetricRows else { return }
                let sourcePoints = initialTrackPoints ?? liveState.trackPoints
                let avgCadence = liveState.averageCadence
                let maxCadence = liveState.maxCadence
                let fallbackDrivetrain = sessionManager.currentSettings.di2DrivetrainConfig

                let prepared = await Task.detached(priority: .userInitiated) {
                    let routeCoords = RideFinishRoutePreviewBuilder.buildDisplayCoordinates(from: sourcePoints)
                    #if !canImport(MAMapKit)
                    let fittedRegion = RideFinishRoutePreviewBuilder.fittedRegion(for: routeCoords)
                    #else
                    let fittedRegion: MKCoordinateRegion? = nil
                    #endif
                    let extraRows = RideFinishExtraMetricsBuilder.buildRows(
                        averageCadence: avgCadence,
                        maxCadence: maxCadence,
                        trackPoints: sourcePoints,
                        fallbackDrivetrain: fallbackDrivetrain
                    )
                    return (routeCoords, fittedRegion, extraRows)
                }.value

                guard !Task.isCancelled else { return }
                cachedRouteCoordinates = prepared.0
                hasPreparedRouteCoordinates = true
                #if !canImport(MAMapKit)
                if let region = prepared.1 {
                    cameraPosition = .region(region)
                }
                #endif
                cachedExtraMetricRows = prepared.2
                hasPreparedExtraMetricRows = true
            }
            .confirmationDialog(
                "丢弃本次骑行记录？",
                isPresented: $isDiscardConfirmPresented,
                titleVisibility: .visible
            ) {
                Button("丢弃", role: .destructive) {
                    discardRide()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("丢弃后本次骑行将不会保存。")
            }
        }
        .presentationBackground(VeloPalette.canvas)
    }

    // MARK: - 顶部大块可视化路线预览图

    private var routePreviewSection: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let displayCoordinates = cachedRouteCoordinates

        return Group {
            if !hasPreparedRouteCoordinates, !(initialTrackPoints ?? liveState.trackPoints).isEmpty {
                VeloPalette.detailCardBackground
                    .frame(maxWidth: .infinity)
                    .frame(height: 196)
            } else if displayCoordinates.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "map")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(VeloPalette.secondaryText)
                    Text("暂无轨迹")
                        .font(VeloTypography.metricLabel(size: 13, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 196)
                .background(VeloPalette.cardSurface)
            } else {
                #if canImport(MAMapKit)
                AmapRideFinishMapRepresentable(
                    coordinates: displayCoordinates,
                    colorScheme: colorScheme
                )
                .frame(height: 196)
                #else
                Map(position: $cameraPosition, interactionModes: []) {
                    if displayCoordinates.count >= 2 {
                        let casingColor: Color = colorScheme == .dark
                            ? Color(white: 0.05).opacity(0.62)
                            : Color.white.opacity(0.84)
                        MapPolyline(coordinates: displayCoordinates)
                            .stroke(
                                casingColor,
                                style: StrokeStyle(
                                    lineWidth: 5.8,
                                    lineCap: .round,
                                    lineJoin: .round
                                )
                            )
                        MapPolyline(coordinates: displayCoordinates)
                            .stroke(
                                VeloPalette.mapRouteBlue,
                                style: StrokeStyle(
                                    lineWidth: 3.8,
                                    lineCap: .round,
                                    lineJoin: .round
                                )
                            )
                    }

                    if let start = displayCoordinates.first {
                        Annotation("起点", coordinate: start, anchor: .center) {
                            Image(uiImage: VeloAmapMarkerImages.cropStartDot)
                        }
                        .annotationTitles(.hidden)
                    }

                    if displayCoordinates.count >= 2, let end = displayCoordinates.last {
                        Annotation("终点", coordinate: end, anchor: .center) {
                            Image(uiImage: VeloAmapMarkerImages.finishPreviewEndDot)
                        }
                        .annotationTitles(.hidden)
                    }
                }
                .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
                .mapControlVisibility(.hidden)
                .frame(height: 196)
                #endif
            }
        }
        .clipShape(shape)
        .shadow(
            color: colorScheme == .light ? VeloPalette.cardAmbientShadow : .clear,
            radius: 8,
            x: 0,
            y: 2
        )
    }

    // MARK: - 干净的骑行标题输入框

    private var titleEditorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(formattedStartMetadata)
                .font(VeloTypography.metricLabel(size: 13, weight: .medium))
                .foregroundStyle(VeloPalette.secondaryText)

            HStack(spacing: 10) {
                TextField(defaultRideTitle, text: $rideTitle)
                    .font(VeloTypography.sectionTitle(size: 20))
                    .foregroundStyle(VeloPalette.primaryText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isTitleFocused)
                    .disabled(isSaving)
                    .submitLabel(.done)

                if !rideTitle.isEmpty && isTitleFocused {
                    Button {
                        rideTitle = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(VeloPalette.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空标题")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .veloCardChrome(cornerRadius: 16)
        }
    }

    // MARK: - 统一精工卡片材质的核心成果展示区

    private var coreSummarySection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline, spacing: 20) {
                heroMetricBlock(
                    label: "距离",
                    value: RideMetricsFormatter.distanceKm(liveState.totalDistance),
                    unit: "公里",
                    valueSize: 38
                )

                heroMetricBlock(
                    label: "移动时间",
                    value: RideMetricsFormatter.duration(liveState.movingTime),
                    unit: nil,
                    valueSize: 34
                )
            }

            HairlineDivider(axis: .horizontal)
                .opacity(0.6)

            HStack(alignment: .top, spacing: 20) {
                secondaryMetricBlock(
                    label: "平均速度",
                    value: RideMetricsFormatter.speedKmh(liveState.averageMovingSpeed),
                    unit: "km/h"
                )

                secondaryMetricBlock(
                    label: "海拔爬升",
                    value: RideMetricsFormatter.elevationMeters(liveState.totalElevationGain),
                    unit: "m"
                )
            }

            HStack(alignment: .top, spacing: 20) {
                secondaryMetricBlock(
                    label: "平均 / 最大心率",
                    value: heartRateSummaryValue,
                    unit: "bpm"
                )

                secondaryMetricBlock(
                    label: "估算功率",
                    value: estimatedPowerSummaryValue,
                    unit: "W"
                )
            }

            HStack(alignment: .top, spacing: 20) {
                secondaryMetricBlock(
                    label: "活跃千卡",
                    value: RideMetricsFormatter.calories(liveState.activeCalories),
                    unit: "kcal"
                )

                secondaryMetricBlock(
                    label: "最高速度",
                    value: RideMetricsFormatter.speedKmh(liveState.maxSpeed),
                    unit: "km/h"
                )
            }

            ForEach(cachedExtraMetricRows) { row in
                HStack(alignment: .top, spacing: 20) {
                    secondaryMetricBlock(
                        label: row.leading.label,
                        value: row.leading.value,
                        unit: row.leading.unit
                    )

                    if let trailing = row.trailing {
                        secondaryMetricBlock(
                            label: trailing.label,
                            value: trailing.value,
                            unit: trailing.unit
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .veloCardChrome(cornerRadius: 20)
    }

    private func heroMetricBlock(
        label: String,
        value: String,
        unit: String?,
        valueSize: CGFloat
    ) -> some View {
        VeloLabeledMetricBlock(
            label: label,
            value: value,
            unit: unit,
            order: .labelAboveValue,
            alignment: .leading,
            valueSize: valueSize,
            valueWeight: .semibold,
            valueTracking: -0.3,
            unitSize: 14,
            labelSize: 13,
            labelWeight: .medium,
            valueColor: VeloPalette.primaryText
        )
    }

    private func secondaryMetricBlock(
        label: String,
        value: String,
        unit: String?
    ) -> some View {
        VeloLabeledMetricBlock(
            label: label,
            value: value,
            unit: unit,
            order: .labelAboveValue,
            alignment: .leading,
            valueSize: 24,
            valueWeight: .semibold,
            unitSize: 13.5,
            labelSize: 13,
            labelWeight: .medium,
            placeholderDimOpacity: 0.60
        )
    }

    private func errorNoticeBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
            Text(message)
                .font(VeloTypography.body(size: 14, weight: .medium))
            Spacer()
        }
        .foregroundStyle(VeloPalette.destructiveRed)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(VeloPalette.destructiveRed.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 底部固定电光苹果蓝“保存骑行”胶囊主按钮

    private var stickySaveButtonBar: some View {
        VStack(spacing: 0) {
            HairlineDivider(axis: .horizontal)
                .opacity(0.6)

            Button {
                saveRide()
            } label: {
                HStack(spacing: 8) {
                    if isSaving {
                        ProgressView()
                            .tint(.white)
                    }
                    Text(isSaving ? "保存中" : "保存骑行")
                        .font(VeloTypography.sectionTitle(size: 17))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(VeloPalette.athleticBlue, in: Capsule())
            }
            .buttonStyle(.veloTactilePress)
            .disabled(isSaving || sessionManager.isSaving)
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 12)
        }
        .background(VeloPalette.canvas.ignoresSafeArea(edges: .bottom))
    }

    // MARK: - 业务操作

    private func saveRide() {
        guard !isSaving else { return }
        isTitleFocused = false
        isSaving = true
        saveErrorMessage = nil

        HapticFeedback.medium()

        let trimmedTitle = rideTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmedTitle.isEmpty ? defaultRideTitle : trimmedTitle

        Task { @MainActor in
            do {
                _ = try await sessionManager.finishRide(
                    modelContext: modelContext,
                    customTitle: finalTitle
                )
                HapticFeedback.success()
                sessionManager.resetToIdle()
                isSaving = false
                dismiss()
            } catch {
                isSaving = false
                saveErrorMessage = "保存失败，请重试"
            }
        }
    }

    private func discardRide() {
        guard !isSaving else { return }
        isTitleFocused = false
        isSaving = true

        Task { @MainActor in
            await sessionManager.discardRide()
            isSaving = false
            dismiss()
        }
    }
}

#Preview {
    let manager = CyclingSessionManager()
    manager.liveState.state = .manualPaused
    manager.liveState.startDate = Date()
    manager.liveState.totalDistance = 24_800
    manager.liveState.movingTime = 3_120
    manager.liveState.averageMovingSpeed = 28.6 / 3.6
    manager.liveState.maxSpeed = 46.2 / 3.6
    manager.liveState.totalElevationGain = 310
    manager.liveState.averageHeartRate = 151
    manager.liveState.maxHeartRate = 178
    manager.liveState.averagePower = 192
    manager.liveState.activeCalories = 540
    manager.liveState.trackPoints = [
        TrackPoint(
            timestamp: Date(),
            latitude: 31.5400,
            longitude: 120.2650,
            altitude: 12,
            horizontalAccuracy: 5,
            speed: 8.0,
            heartRate: 145,
            estimatedPower: 185,
            grade: 0.4,
            distanceFromStart: 0
        ),
        TrackPoint(
            timestamp: Date().addingTimeInterval(600),
            latitude: 31.5520,
            longitude: 120.2780,
            altitude: 28,
            horizontalAccuracy: 5,
            speed: 8.5,
            heartRate: 158,
            estimatedPower: 205,
            grade: 1.2,
            distanceFromStart: 2_500
        ),
        TrackPoint(
            timestamp: Date().addingTimeInterval(1200),
            latitude: 31.5610,
            longitude: 120.2690,
            altitude: 18,
            horizontalAccuracy: 5,
            speed: 7.9,
            heartRate: 152,
            estimatedPower: 190,
            grade: -0.5,
            distanceFromStart: 5_100
        )
    ]

    return RideFinishSheetView()
        .environment(manager)
        .modelContainer(for: RideRecord.self, inMemory: true)
}

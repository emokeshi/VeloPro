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

/// 骑行结束结算页顶部静态高德路线预览封装（日夜自适应 + 3.8pt 骑行橙轨迹 + 起终点标注）。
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

        let key = "\(coordinates.count)-\(coordinates.first?.latitude ?? 0)-\(coordinates.last?.longitude ?? 0)"
        if coordinator.lastRouteKey != key {
            coordinator.lastRouteKey = key
            coordinator.rebuildContent(on: mapView, coordinates: coordinates)
            coordinator.fitRoute(on: mapView, coordinates: coordinates)
        } else if coordinator.pendingFit, !coordinates.isEmpty, mapView.bounds.width > 20, mapView.bounds.height > 20 {
            coordinator.fitRoute(on: mapView, coordinates: coordinates)
        }
    }

    static func dismantleUIView(_ uiView: MAMapView, coordinator: Coordinator) {
        coordinator.polyline = nil
        coordinator.startAnnotation = nil
        coordinator.endAnnotation = nil
        AmapMapStyleHelper.teardown(mapView: uiView)
    }

    @MainActor
    final class Coordinator: NSObject, MAMapViewDelegate {
        var lastRouteKey: String = ""
        var pendingFit: Bool = false
        var polyline: VeloStyledPolyline?
        var startAnnotation: VeloAmapPointAnnotation?
        var endAnnotation: VeloAmapPointAnnotation?

        func rebuildContent(on mapView: MAMapView, coordinates: [CLLocationCoordinate2D]) {
            if let existing = polyline {
                mapView.remove(existing)
                polyline = nil
            }
            if let existing = startAnnotation {
                mapView.removeAnnotation(existing)
                startAnnotation = nil
            }
            if let existing = endAnnotation {
                mapView.removeAnnotation(existing)
                endAnnotation = nil
            }

            if coordinates.count >= 2,
               let line = VeloStyledPolyline.make(
                   coordinates: coordinates,
                   strokeColor: VeloAmapMarkerImages.cyclingOrangeUI,
                   lineWidth: 3.8
               ) {
                polyline = line
                mapView.add(line, level: .aboveLabels)
            }

            if let start = coordinates.first {
                let ann = VeloAmapPointAnnotation(kind: .cropStartDot, coordinate: start)
                startAnnotation = ann
                mapView.addAnnotation(ann)
            }

            if coordinates.count >= 2, let end = coordinates.last {
                let ann = VeloAmapPointAnnotation(kind: .finishPreviewEndDot, coordinate: end)
                endAnnotation = ann
                mapView.addAnnotation(ann)
            }
        }

        func fitRoute(on mapView: MAMapView, coordinates: [CLLocationCoordinate2D]) {
            guard let mapRect = AmapMapStyleHelper.boundingMapRect(for: coordinates) else { return }

            let apply: (MAMapView) -> Void = { [weak self] view in
                guard let self else { return }
                guard view.bounds.width > 20, view.bounds.height > 20 else {
                    self.pendingFit = true
                    return
                }
                self.pendingFit = false
                let verticalInset = min(24, view.bounds.height * 0.375)
                let horizontalInset = min(24, view.bounds.width * 0.375)
                view.setVisibleMapRect(
                    mapRect,
                    edgePadding: UIEdgeInsets(
                        top: verticalInset,
                        left: horizontalInset,
                        bottom: verticalInset,
                        right: horizontalInset
                    ),
                    animated: false
                )
            }

            if mapView.bounds.width > 20, mapView.bounds.height > 20 {
                apply(mapView)
            } else {
                pendingFit = true
                DispatchQueue.main.async { [weak mapView] in
                    guard let mapView else { return }
                    apply(mapView)
                }
            }
        }

        nonisolated func mapView(_ mapView: MAMapView!, rendererFor overlay: (any MAOverlay)!) -> MAOverlayRenderer! {
            guard let overlay else { return nil }
            return MainActor.assumeIsolated {
                AmapMapStyleHelper.makeOverlayRenderer(for: overlay)
            }
        }

        nonisolated func mapView(_ mapView: MAMapView!, viewFor annotation: (any MAAnnotation)!) -> MAAnnotationView! {
            guard let mapView, let veloAnnotation = annotation as? VeloAmapPointAnnotation else {
                return nil
            }
            return MainActor.assumeIsolated {
                AmapMapStyleHelper.makeBadgeAnnotationView(on: mapView, for: veloAnnotation)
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
        let coords: [CLLocationCoordinate2D]
        if points.count <= limit {
            coords = points.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) }
        } else {
            let step = max(1, points.count / limit)
            var sampled: [CLLocationCoordinate2D] = []
            sampled.reserveCapacity(limit + 2)
            var index = 0
            while index < points.count {
                sampled.append(ChinaCoordinateConverter.wgs84ToGcj02(points[index].coordinate))
                index += step
            }
            if let last = points.last {
                let lastDisplay = ChinaCoordinateConverter.wgs84ToGcj02(last.coordinate)
                if sampled.last?.latitude != lastDisplay.latitude || sampled.last?.longitude != lastDisplay.longitude {
                    sampled.append(lastDisplay)
                }
            }
            coords = sampled
        }
        return RouteSmoothing.smooth(coords)
    }

    static func fittedRegion(for displayCoordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion? {
        guard !displayCoordinates.isEmpty else { return nil }

        var minLat = Double.infinity
        var maxLat = -Double.infinity
        var minLon = Double.infinity
        var maxLon = -Double.infinity

        for coord in displayCoordinates {
            if coord.latitude.isFinite, coord.longitude.isFinite {
                minLat = min(minLat, coord.latitude)
                maxLat = max(maxLat, coord.latitude)
                minLon = min(minLon, coord.longitude)
                maxLon = max(maxLon, coord.longitude)
            }
        }

        guard minLat.isFinite, maxLat.isFinite, minLon.isFinite, maxLon.isFinite else {
            return nil
        }

        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) * 0.5,
            longitude: (minLon + maxLon) * 0.5
        )
        let latSpan = max((maxLat - minLat) * 1.4, 0.004)
        let lonSpan = max((maxLon - minLon) * 1.4, 0.004)
        return MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: latSpan, longitudeDelta: lonSpan)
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

/// Strava 风格骑行结束保存结算页：
/// 顶部高德可视化轨迹预览图 + 标题输入 + 大留白无网格核心成果展示 + 底部通栏骑行橙“保存活动”按钮。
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
                    Button("舍弃") {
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
                    .tint(VeloPalette.cyclingOrange)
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
                "舍弃本次骑行记录？",
                isPresented: $isDiscardConfirmPresented,
                titleVisibility: .visible
            ) {
                Button("舍弃", role: .destructive) {
                    discardRide()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("舍弃后本次骑行将不会保存。")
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
                        .font(.system(size: 13, weight: .medium))
                        .tracking(0.6)
                        .foregroundStyle(VeloPalette.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 196)
                .background(VeloPalette.detailCardBackground)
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
                        MapPolyline(coordinates: displayCoordinates)
                            .stroke(
                                VeloPalette.cyclingOrange,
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
        .overlay {
            shape.strokeBorder(
                VeloPalette.cardBorderGradient(for: colorScheme),
                lineWidth: 0.5
            )
        }
        .shadow(
            color: colorScheme == .light ? VeloPalette.cardAmbientShadow : .clear,
            radius: 10,
            x: 0,
            y: 2
        )
    }

    // MARK: - 干净的骑行标题输入框

    private var titleEditorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(formattedStartMetadata)
                .font(.system(size: 13, weight: .medium))
                .tracking(0.4)
                .monospacedDigit()
                .foregroundStyle(VeloPalette.secondaryText)

            HStack(spacing: 10) {
                TextField(defaultRideTitle, text: $rideTitle)
                    .font(.system(size: 20, weight: .bold))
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
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .tracking(0.6)
                .foregroundStyle(VeloPalette.secondaryText)

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value)
                    .font(.system(size: valueSize, weight: .bold))
                    .fontWidth(.condensed)
                    .monospacedDigit()
                    .tracking(-0.5)
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)

                if let unit {
                    Text(unit)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func secondaryMetricBlock(
        label: String,
        value: String,
        unit: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .tracking(0.6)
                .foregroundStyle(VeloPalette.secondaryText)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 26, weight: .bold))
                    .fontWidth(.condensed)
                    .monospacedDigit()
                    .foregroundStyle(
                        value == "--"
                            ? VeloPalette.secondaryText.opacity(0.60)
                            : VeloPalette.primaryText
                    )
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)

                if let unit {
                    Text(unit)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func errorNoticeBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
            Text(message)
                .font(.system(size: 14, weight: .medium))
            Spacer()
        }
        .foregroundStyle(VeloPalette.destructiveRed)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(VeloPalette.destructiveRed.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 底部固定通栏大号骑行橙“保存活动”主按钮

    private var stickySaveButtonBar: some View {
        VStack(spacing: 0) {
            HairlineDivider(axis: .horizontal)
                .opacity(0.75)

            Button {
                saveRide()
            } label: {
                HStack(spacing: 8) {
                    if isSaving {
                        ProgressView()
                            .tint(.white)
                    }
                    Text(isSaving ? "保存中" : "保存活动")
                        .font(.system(size: 17, weight: .bold))
                        .tracking(0.4)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(VeloPalette.cyclingOrange)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: VeloPalette.cyclingOrange.opacity(0.24), radius: 10, x: 0, y: 4)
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

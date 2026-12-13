//
//  RideCropView.swift
//  VeloPro
//
//  Strava 风格交互式骑行路线起终点裁剪视图：
//  - 顶部高德原生 3D 矢量地图实时区分保留段（3.8pt 骑行橙）与被裁掉前/后段（2.5pt 淡灰半透明）
//  - O(1) 前缀和实时对比预览裁剪后的距离、移动时间与平均速度
//  - 起点 / 终点双滑块自动约束至少保留 2 个有效点并支持细微触感反馈
//  - 保存后覆盖本地轨迹文件、更新 SwiftData 汇总、清理缩略图缓存并按配置静默云端同步
//

import CoreLocation
import Foundation
import MapKit
import SwiftData
import SwiftUI
import UIKit

#if canImport(MAMapKit)
@preconcurrency import MAMapKit

/// 路线裁剪交互式高德地图封装：拖动滑块实时平滑刷新保留段/裁掉段与起终点标记。
private struct AmapRideCropMapRepresentable: UIViewRepresentable {
    let fullCoordinates: [CLLocationCoordinate2D]
    let displayStartIndex: Int
    let displayEndIndex: Int
    let keptStartCoordinate: CLLocationCoordinate2D?
    let keptEndCoordinate: CLLocationCoordinate2D?
    let sliceRevisionKey: String
    let colorScheme: ColorScheme
    let refitTrigger: Int

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MAMapView {
        let mapView = AmapMapStyleHelper.makeConfiguredMapView(interactive: true)
        mapView.isRotateEnabled = false
        mapView.isRotateCameraEnabled = false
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

        if coordinator.lastSliceKey != sliceRevisionKey {
            coordinator.lastSliceKey = sliceRevisionKey
            coordinator.syncOverlays(
                on: mapView,
                fullCoordinates: fullCoordinates,
                displayStartIndex: displayStartIndex,
                displayEndIndex: displayEndIndex
            )
            coordinator.syncEndpoints(
                on: mapView,
                start: keptStartCoordinate,
                end: keptEndCoordinate
            )
        }

        if !fullCoordinates.isEmpty {
            if !coordinator.hasFittedInitially || coordinator.lastRefitTrigger != refitTrigger {
                let animated = coordinator.hasFittedInitially
                coordinator.lastRefitTrigger = refitTrigger
                coordinator.fitFullRoute(on: mapView, coordinates: fullCoordinates, animated: animated)
            } else if coordinator.pendingInitialFit, mapView.bounds.width > 20, mapView.bounds.height > 20 {
                coordinator.fitFullRoute(on: mapView, coordinates: fullCoordinates, animated: false)
            }
        }
    }

    static func dismantleUIView(_ uiView: MAMapView, coordinator: Coordinator) {
        coordinator.leadingPolyline = nil
        coordinator.trailingPolyline = nil
        coordinator.keptPolyline = nil
        coordinator.startAnnotation = nil
        coordinator.endAnnotation = nil
        AmapMapStyleHelper.teardown(mapView: uiView)
    }

    @MainActor
    final class Coordinator: NSObject, MAMapViewDelegate {
        var lastSliceKey: String = ""
        var lastCoordinatesCount: Int = -1
        var lastDisplayStartIndex: Int = -1
        var lastDisplayEndIndex: Int = -1
        var lastRefitTrigger: Int = -1
        var hasFittedInitially: Bool = false
        var pendingInitialFit: Bool = false

        var leadingPolyline: VeloStyledPolyline?
        var trailingPolyline: VeloStyledPolyline?
        var keptPolyline: VeloStyledPolyline?
        var startAnnotation: VeloAmapPointAnnotation?
        var endAnnotation: VeloAmapPointAnnotation?

        private let trimmedGrayColor = UIColor.systemGray2.withAlphaComponent(0.45)

        func syncOverlays(
            on mapView: MAMapView,
            fullCoordinates: [CLLocationCoordinate2D],
            displayStartIndex: Int,
            displayEndIndex: Int
        ) {
            let count = fullCoordinates.count
            let coordsChanged = count != lastCoordinatesCount
            let startChanged = coordsChanged || displayStartIndex != lastDisplayStartIndex
            let endChanged = coordsChanged || displayEndIndex != lastDisplayEndIndex

            if startChanged {
                let leading: ArraySlice<CLLocationCoordinate2D> = (displayStartIndex > 0 && displayStartIndex < count)
                    ? fullCoordinates[0...displayStartIndex]
                    : fullCoordinates[0..<0]
                leadingPolyline = updatePolyline(
                    existing: leadingPolyline,
                    on: mapView,
                    coordinates: leading,
                    color: trimmedGrayColor,
                    lineWidth: 2.5
                )
            }

            if endChanged {
                let trailing: ArraySlice<CLLocationCoordinate2D> = (displayEndIndex >= 0 && displayEndIndex < count - 1)
                    ? fullCoordinates[displayEndIndex..<count]
                    : fullCoordinates[0..<0]
                trailingPolyline = updatePolyline(
                    existing: trailingPolyline,
                    on: mapView,
                    coordinates: trailing,
                    color: trimmedGrayColor,
                    lineWidth: 2.5
                )
            }

            if startChanged || endChanged {
                let kept: ArraySlice<CLLocationCoordinate2D> = (displayStartIndex >= 0 && displayStartIndex < displayEndIndex && displayEndIndex < count)
                    ? fullCoordinates[displayStartIndex...displayEndIndex]
                    : fullCoordinates[0..<0]
                keptPolyline = updatePolyline(
                    existing: keptPolyline,
                    on: mapView,
                    coordinates: kept,
                    color: VeloAmapMarkerImages.cyclingOrangeUI,
                    lineWidth: 3.8
                )
            }

            lastCoordinatesCount = count
            lastDisplayStartIndex = displayStartIndex
            lastDisplayEndIndex = displayEndIndex
        }

        private func updatePolyline(
            existing: VeloStyledPolyline?,
            on mapView: MAMapView,
            coordinates: ArraySlice<CLLocationCoordinate2D>,
            color: UIColor,
            lineWidth: CGFloat
        ) -> VeloStyledPolyline? {
            guard coordinates.count >= 2 else {
                if let existing {
                    mapView.remove(existing)
                }
                return nil
            }
            var buffer = Array(coordinates)
            if let existing {
                existing.setPolylineWithCoordinates(&buffer, count: buffer.count)
                return existing
            }
            guard let created = VeloStyledPolyline.make(
                coordinates: buffer,
                strokeColor: color,
                lineWidth: lineWidth
            ) else {
                return nil
            }
            mapView.add(created, level: .aboveLabels)
            return created
        }

        func syncEndpoints(
            on mapView: MAMapView,
            start: CLLocationCoordinate2D?,
            end: CLLocationCoordinate2D?
        ) {
            if let start {
                if let existing = startAnnotation {
                    existing.coordinate = start
                } else {
                    let ann = VeloAmapPointAnnotation(kind: .cropStartDot, coordinate: start)
                    startAnnotation = ann
                    mapView.addAnnotation(ann)
                }
            } else if let existing = startAnnotation {
                mapView.removeAnnotation(existing)
                startAnnotation = nil
            }

            if let end {
                if let existing = endAnnotation {
                    existing.coordinate = end
                } else {
                    let ann = VeloAmapPointAnnotation(kind: .cropEndDot, coordinate: end)
                    endAnnotation = ann
                    mapView.addAnnotation(ann)
                }
            } else if let existing = endAnnotation {
                mapView.removeAnnotation(existing)
                endAnnotation = nil
            }
        }

        func fitFullRoute(
            on mapView: MAMapView,
            coordinates: [CLLocationCoordinate2D],
            animated: Bool
        ) {
            guard let mapRect = AmapMapStyleHelper.boundingMapRect(for: coordinates) else { return }

            let apply: (MAMapView) -> Void = { [weak self] view in
                guard let self else { return }
                guard view.bounds.width > 20, view.bounds.height > 20 else {
                    self.pendingInitialFit = true
                    return
                }
                self.pendingInitialFit = false
                self.hasFittedInitially = true
                view.setVisibleMapRect(
                    mapRect,
                    edgePadding: UIEdgeInsets(top: 26, left: 26, bottom: 26, right: 26),
                    animated: animated
                )
            }

            if mapView.bounds.width > 20, mapView.bounds.height > 20 {
                apply(mapView)
            } else {
                pendingInitialFit = true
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

struct RideCropView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(RideSettingsStore.self) private var settingsStore

    let ride: RideRecord
    let trackPoints: [TrackPoint]
    let trackStore: any TrackFileStoreProtocol
    let syncService: any RideSyncServiceProtocol
    let onCropSaved: () -> Void

    @State private var startIndex: Int = 0
    @State private var endIndex: Int = 1
    @State private var refitTrigger: Int = 0
    @State private var displayCoordinates: [CLLocationCoordinate2D] = []
    @State private var displayIndexScale: Double = 1.0
    @State private var previewPrefix: RideCropPreviewPrefix = .empty
    @State private var didInitializeState = false

    #if !canImport(MAMapKit)
    @State private var cameraPosition: MapCameraPosition = .automatic
    #endif

    @State private var showSaveConfirmation = false
    @State private var isSaving = false
    @State private var saveErrorMessage: String?

    init(
        ride: RideRecord,
        trackPoints: [TrackPoint],
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        onCropSaved: @escaping () -> Void
    ) {
        self.ride = ride
        self.trackPoints = trackPoints
        self.trackStore = trackStore
        self.syncService = syncService
        self.onCropSaved = onCropSaved
        self._startIndex = State(initialValue: 0)
        self._endIndex = State(initialValue: max(1, trackPoints.count - 1))
    }

    private var maxPointIndex: Int {
        max(1, trackPoints.count - 1)
    }

    private var hasCropChanges: Bool {
        startIndex > 0 || endIndex < maxPointIndex
    }

    private var previewMetrics: RideCropPreviewMetrics {
        previewPrefix.metrics(startIndex: startIndex, endIndex: endIndex)
    }

    private var previewDistance: Double {
        previewMetrics.distance
    }

    private var previewMovingTime: TimeInterval {
        previewMetrics.movingTime
    }

    private var previewAverageSpeed: Double {
        previewMetrics.averageMovingSpeed
    }

    private var displayStartIndex: Int {
        guard !displayCoordinates.isEmpty else { return 0 }
        let raw = Int((Double(startIndex) * displayIndexScale).rounded())
        return min(max(0, raw), max(0, displayCoordinates.count - 2))
    }

    private var displayEndIndex: Int {
        guard !displayCoordinates.isEmpty else { return 0 }
        let raw = Int((Double(endIndex) * displayIndexScale).rounded())
        return min(max(displayStartIndex + 1, raw), displayCoordinates.count - 1)
    }

    #if !canImport(MAMapKit)
    private var trimmedLeadingCoordinates: [CLLocationCoordinate2D] {
        guard displayStartIndex > 0, displayStartIndex < displayCoordinates.count else {
            return []
        }
        return Array(displayCoordinates[0...displayStartIndex])
    }

    private var keptCoordinates: [CLLocationCoordinate2D] {
        guard displayStartIndex < displayEndIndex,
              displayEndIndex < displayCoordinates.count else {
            return []
        }
        return Array(displayCoordinates[displayStartIndex...displayEndIndex])
    }

    private var trimmedTrailingCoordinates: [CLLocationCoordinate2D] {
        guard displayEndIndex < displayCoordinates.count - 1 else {
            return []
        }
        return Array(displayCoordinates[displayEndIndex..<displayCoordinates.count])
    }
    #endif

    private var keptStartCoordinate: CLLocationCoordinate2D? {
        if displayCoordinates.indices.contains(displayStartIndex) {
            return displayCoordinates[displayStartIndex]
        }
        guard trackPoints.indices.contains(startIndex) else { return nil }
        return ChinaCoordinateConverter.wgs84ToGcj02(trackPoints[startIndex].coordinate)
    }

    private var keptEndCoordinate: CLLocationCoordinate2D? {
        if displayCoordinates.indices.contains(displayEndIndex) {
            return displayCoordinates[displayEndIndex]
        }
        guard trackPoints.indices.contains(endIndex) else { return nil }
        return ChinaCoordinateConverter.wgs84ToGcj02(trackPoints[endIndex].coordinate)
    }

    private var sliceRevisionKey: String {
        "\(displayCoordinates.count)-\(displayStartIndex)-\(displayEndIndex)"
    }

    private var hapticStartBucket: Int {
        Int((Double(startIndex) / Double(maxPointIndex) * 40.0).rounded())
    }

    private var hapticEndBucket: Int {
        Int((Double(endIndex) / Double(maxPointIndex) * 40.0).rounded())
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                cropMapSection

                VStack(spacing: 18) {
                    previewMetricsBar

                    Divider()
                        .overlay(VeloPalette.hairline)

                    slidersSection

                    Spacer(minLength: 0)

                    saveButton
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 16)
                .background(VeloPalette.cardBackground)
            }
            .background(VeloPalette.groupedBackground)
            .navigationTitle("裁剪路线")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("重置") {
                        startIndex = 0
                        endIndex = maxPointIndex
                        resetCamera()
                    }
                    .disabled(!hasCropChanges || isSaving)
                }
            }
            .confirmationDialog(
                "保存裁剪",
                isPresented: $showSaveConfirmation,
                titleVisibility: .hidden
            ) {
                Button("保存裁剪", role: .destructive) {
                    Task {
                        await performSaveCrop()
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .alert(
                "裁剪保存失败",
                isPresented: Binding(
                    get: { saveErrorMessage != nil },
                    set: { isPresented in
                        if !isPresented {
                            saveErrorMessage = nil
                        }
                    }
                )
            ) {
                Button("确定", role: .cancel) {
                    saveErrorMessage = nil
                }
            } message: {
                Text(saveErrorMessage ?? "")
            }
            .task {
                await prepareIfNeededAsync()
            }
            .sensoryFeedback(.selection, trigger: hapticStartBucket)
            .sensoryFeedback(.selection, trigger: hapticEndBucket)
        }
    }

    // MARK: - 顶部实时交互地图

    private var cropMapSection: some View {
        ZStack(alignment: .bottomTrailing) {
            #if canImport(MAMapKit)
            AmapRideCropMapRepresentable(
                fullCoordinates: displayCoordinates,
                displayStartIndex: displayStartIndex,
                displayEndIndex: displayEndIndex,
                keptStartCoordinate: keptStartCoordinate,
                keptEndCoordinate: keptEndCoordinate,
                sliceRevisionKey: sliceRevisionKey,
                colorScheme: colorScheme,
                refitTrigger: refitTrigger
            )
            #else
            Map(position: $cameraPosition, interactionModes: [.pan, .zoom]) {
                if trimmedLeadingCoordinates.count >= 2 {
                    MapPolyline(coordinates: trimmedLeadingCoordinates)
                        .stroke(
                            Color(uiColor: .systemGray2).opacity(0.45),
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                        )
                }

                if trimmedTrailingCoordinates.count >= 2 {
                    MapPolyline(coordinates: trimmedTrailingCoordinates)
                        .stroke(
                            Color(uiColor: .systemGray2).opacity(0.45),
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                        )
                }

                if keptCoordinates.count >= 2 {
                    MapPolyline(coordinates: keptCoordinates)
                        .stroke(
                            VeloPalette.cyclingOrange,
                            style: StrokeStyle(lineWidth: 3.8, lineCap: .round, lineJoin: .round)
                        )
                }

                if let startCoord = keptStartCoordinate {
                    Annotation("", coordinate: startCoord, anchor: .center) {
                        Image(uiImage: VeloAmapMarkerImages.cropStartDot)
                    }
                    .annotationTitles(.hidden)
                }

                if let endCoord = keptEndCoordinate {
                    Annotation("", coordinate: endCoord, anchor: .center) {
                        Image(uiImage: VeloAmapMarkerImages.cropEndDot)
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
            .mapControlVisibility(.hidden)
            #endif

            Button {
                resetCamera()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .background(VeloPalette.floatingCard)
                    .clipShape(Circle())
                    .shadow(color: VeloPalette.softShadow, radius: 4, x: 0, y: 2)
            }
            .padding(12)
            .accessibilityLabel("重置地图视野")
        }
        .frame(height: 300)
        .background(VeloPalette.surface)
    }

    // MARK: - 实时对比指标栏

    private var previewMetricsBar: some View {
        HStack(spacing: 0) {
            previewMetricCell(
                label: "距离",
                value: RideMetricsFormatter.distanceKm(previewDistance),
                unit: "km"
            )

            verticalDivider

            previewMetricCell(
                label: "移动时间",
                value: RideMetricsFormatter.duration(previewMovingTime),
                unit: nil
            )

            verticalDivider

            previewMetricCell(
                label: "平均速度",
                value: RideMetricsFormatter.speedKmh(previewAverageSpeed),
                unit: "km/h"
            )
        }
    }

    private func previewMetricCell(
        label: String,
        value: String,
        unit: String?
    ) -> some View {
        VStack(alignment: .center, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 22, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                if let unit {
                    Text(unit)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var verticalDivider: some View {
        Rectangle()
            .fill(VeloPalette.hairline)
            .frame(width: 0.5, height: 34)
    }

    // MARK: - 起终点双滑块

    private var slidersSection: some View {
        VStack(spacing: 16) {
            sliderRow(
                title: "起点",
                accentColor: VeloPalette.statusGreen,
                timestamp: trackPoints.indices.contains(startIndex) ? trackPoints[startIndex].timestamp : ride.startDate,
                distanceMeters: trackPoints.indices.contains(startIndex) ? previewPrefix.distance(at: startIndex) : 0,
                value: Binding(
                    get: { Double(startIndex) },
                    set: { newValue in
                        let clamped = min(max(0, Int(newValue.rounded())), max(0, endIndex - 1))
                        if clamped != startIndex {
                            startIndex = clamped
                        }
                    }
                ),
                range: 0...Double(max(1, maxPointIndex - 1))
            )

            sliderRow(
                title: "终点",
                accentColor: VeloPalette.destructiveRed,
                timestamp: trackPoints.indices.contains(endIndex) ? trackPoints[endIndex].timestamp : ride.endDate,
                distanceMeters: trackPoints.indices.contains(endIndex) ? previewPrefix.distance(at: endIndex) : ride.totalDistance,
                value: Binding(
                    get: { Double(endIndex) },
                    set: { newValue in
                        let clamped = max(min(maxPointIndex, Int(newValue.rounded())), min(maxPointIndex, startIndex + 1))
                        if clamped != endIndex {
                            endIndex = clamped
                        }
                    }
                ),
                range: 1...Double(maxPointIndex)
            )
        }
    }

    private func sliderRow(
        title: String,
        accentColor: Color,
        timestamp: Date,
        distanceMeters: Double,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accentColor)
                    .frame(width: 8, height: 8)

                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer(minLength: 0)

                Text(timestamp, format: .dateTime.hour().minute().second())
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Text("·")
                    .foregroundStyle(.secondary)

                Text("\(RideMetricsFormatter.distanceKm(distanceMeters)) km")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Slider(value: value, in: range, step: 1)
                .tint(VeloPalette.cyclingOrange)
                .disabled(isSaving)
        }
    }

    // MARK: - 底部保存按钮

    private var saveButton: some View {
        Button {
            showSaveConfirmation = true
        } label: {
            HStack(spacing: 8) {
                if isSaving {
                    ProgressView()
                        .tint(.white)
                }
                Text(isSaving ? "正在保存" : "保存裁剪")
                    .font(.system(size: 16, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(
                hasCropChanges && !isSaving
                    ? VeloPalette.cyclingOrange
                    : VeloPalette.cyclingOrange.opacity(0.4)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!hasCropChanges || isSaving)
    }

    // MARK: - 数据预处理与保存流程

    private func prepareIfNeededAsync() async {
        guard !didInitializeState, trackPoints.count >= 2 else { return }
        didInitializeState = true

        startIndex = 0
        endIndex = trackPoints.count - 1

        let points = trackPoints
        let prepared = await Task.detached(priority: .userInitiated) {
            let prefix = RideCropProcessor.buildPreviewPrefix(from: points)
            let (coords, scale) = Self.buildPreDeduplicatedDisplayCoordinates(from: points)
            return (prefix, coords, scale)
        }.value

        guard !Task.isCancelled else { return }
        previewPrefix = prepared.0
        displayCoordinates = prepared.1
        displayIndexScale = prepared.2
        resetCamera()
    }

    nonisolated private static func buildPreDeduplicatedDisplayCoordinates(
        from points: [TrackPoint]
    ) -> ([CLLocationCoordinate2D], Double) {
        let maxDisplayPoints = 900
        let total = points.count
        let sampled: [TrackPoint]

        if total <= maxDisplayPoints {
            sampled = points
        } else {
            let step = Double(total - 1) / Double(maxDisplayPoints - 1)
            var items: [TrackPoint] = []
            items.reserveCapacity(maxDisplayPoints)
            for i in 0..<maxDisplayPoints {
                let idx = min(total - 1, Int((Double(i) * step).rounded()))
                items.append(points[idx])
            }
            sampled = items
        }

        let gcjCoords = sampled.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) }
        let smoothed = RouteSmoothing.smooth(gcjCoords)
        let deduped = AmapMapConfiguration.deduplicateConsecutiveCoordinates(smoothed)
        let scale = Double(max(0, deduped.count - 1)) / Double(max(1, total - 1))
        return (deduped, scale)
    }

    private func resetCamera() {
        refitTrigger &+= 1
        #if !canImport(MAMapKit)
        guard !displayCoordinates.isEmpty else { return }
        var minLat = Double.infinity
        var maxLat = -Double.infinity
        var minLon = Double.infinity
        var maxLon = -Double.infinity

        for coord in displayCoordinates {
            guard coord.latitude.isFinite, coord.longitude.isFinite else { continue }
            minLat = min(minLat, coord.latitude)
            maxLat = max(maxLat, coord.latitude)
            minLon = min(minLon, coord.longitude)
            maxLon = max(maxLon, coord.longitude)
        }

        guard minLat.isFinite, maxLat.isFinite, minLon.isFinite, maxLon.isFinite else { return }

        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) * 0.5,
            longitude: (minLon + maxLon) * 0.5
        )
        let latDelta = max((maxLat - minLat) * 1.38, 0.004)
        let lonDelta = max((maxLon - minLon) * 1.38, 0.004)
        cameraPosition = .region(
            MKCoordinateRegion(
                center: center,
                span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
            )
        )
        #endif
    }

    private func performSaveCrop() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }

        let points = trackPoints
        let start = startIndex
        let end = endIndex
        let settings = settingsStore.settings
        let origCalories = ride.activeCalories
        let hadRemoteCopy = ride.syncStatus == .synced || (ride.serverId?.isEmpty == false)

        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try RideCropProcessor.crop(
                    trackPoints: points,
                    startIndex: start,
                    endIndex: end,
                    settings: settings,
                    originalActiveCalories: origCalories
                )
            }.value

            let savedPath = try await trackStore.saveTrackPoints(result.trackPoints, for: ride.id)

            let didStartShiftSignificantly: Bool = {
                guard let oldStart = points.first,
                      let newStart = result.trackPoints.first,
                      oldStart.latitude.isFinite, oldStart.longitude.isFinite,
                      newStart.latitude.isFinite, newStart.longitude.isFinite else {
                    return false
                }
                let oldLocation = CLLocation(latitude: oldStart.latitude, longitude: oldStart.longitude)
                let newLocation = CLLocation(latitude: newStart.latitude, longitude: newStart.longitude)
                return oldLocation.distance(from: newLocation) > 500.0
            }()

            ride.startDate = result.startDate
            ride.endDate = result.endDate
            ride.totalDistance = result.totalDistance
            ride.movingTime = result.movingTime
            ride.elapsedTime = result.elapsedTime
            ride.averageMovingSpeed = result.averageMovingSpeed
            ride.maxSpeed = result.maxSpeed
            ride.totalElevationGain = result.totalElevationGain
            ride.totalElevationLoss = result.totalElevationLoss
            ride.averageHeartRate = result.averageHeartRate
            ride.maxHeartRate = result.maxHeartRate
            ride.heartRateZoneSeconds = result.heartRateZoneSeconds
            ride.averagePower = result.averagePower
            ride.maxPower = result.maxPower
            ride.normalizedPowerWatts = result.normalizedPowerWatts
            ride.activeCalories = result.activeCalories
            ride.averageCadence = result.averageCadence
            ride.maxCadence = result.maxCadence
            ride.trackFileRelativePath = savedPath
            ride.trackPointCount = result.trackPoints.count
            if didStartShiftSignificantly {
                ride.locationName = nil
            }
            ride.updatedAt = Date()

            let isTooShort = RideRecord.shouldExcludeFromCloudSync(
                totalDistance: result.totalDistance,
                movingTime: result.movingTime,
                trackPointCount: result.trackPoints.count
            )
            ride.syncStatus = isTooShort ? .localOnly : .pendingUpload
            if isTooShort {
                ride.serverId = nil
                ride.syncedAt = nil
            }

            try modelContext.save()

            let rideID = ride.id
            await RideRouteSnapshotStore.shared.removeSnapshots(for: rideID)
            await RideAnalysisService.shared.deleteCachedReport(for: rideID)

            if isTooShort, hadRemoteCopy, settings.hasConfiguredServer {
                // 原云端同步记录被裁至同步阈值以下时，对称入队远端删除墓碑并尝试立即清除云端未裁剪幽灵副本
                let tombstoneStore = RideSyncTombstoneStore.shared
                tombstoneStore.addPendingDeleteRideID(rideID)
                let service = syncService
                Task {
                    let deleted = await service.deleteRemoteRide(rideID: rideID, settings: settings)
                    if deleted {
                        tombstoneStore.removePendingDeleteRideID(rideID)
                    }
                }
            } else if settings.enableAutoSync, settings.hasConfiguredServer, !isTooShort {
                let targetRide = ride
                let croppedPoints = result.trackPoints
                let service = syncService
                Task { @MainActor in
                    _ = await service.upload(ride: targetRide, trackPoints: croppedPoints, settings: settings)
                }
            }

            onCropSaved()
            dismiss()
        } catch {
            saveErrorMessage = "无法保存裁剪后的路线，请重试。"
        }
    }
}

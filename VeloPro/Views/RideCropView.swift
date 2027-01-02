//
//  RideCropView.swift
//  VeloPro
//
//  交互式骑行路线起终点裁剪视图：
//  - 顶部高德原生 3D 矢量地图实时区分保留段（3.8pt 苹果蓝）与被裁掉前/后段（2.5pt 淡灰半透明）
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
        context.coordinator.attachLifecycleMapView(mapView)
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

        if coordinator.lastSliceKey != sliceRevisionKey || coordinator.lastColorScheme != colorScheme {
            coordinator.lastSliceKey = sliceRevisionKey
            coordinator.syncOverlays(
                on: mapView,
                fullCoordinates: fullCoordinates,
                displayStartIndex: displayStartIndex,
                displayEndIndex: displayEndIndex,
                colorScheme: colorScheme
            )
            coordinator.lastColorScheme = colorScheme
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
        coordinator.detachLifecycleMapView()
        coordinator.leadingPolyline = nil
        coordinator.trailingPolyline = nil
        coordinator.keptPolyline = nil
        coordinator.startAnnotation = nil
        coordinator.endAnnotation = nil
        AmapMapStyleHelper.teardown(mapView: uiView)
    }

    @MainActor
    final class Coordinator: VeloAmapBaseCoordinator {
        var lastSliceKey: String = ""
        var lastColorScheme: ColorScheme?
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

        private func trimmedStrokeColor(for colorScheme: ColorScheme) -> UIColor {
            colorScheme == .dark
                ? UIColor(white: 0.78, alpha: 0.68)
                : UIColor(white: 0.34, alpha: 0.68)
        }

        func syncOverlays(
            on mapView: MAMapView,
            fullCoordinates: [CLLocationCoordinate2D],
            displayStartIndex: Int,
            displayEndIndex: Int,
            colorScheme: ColorScheme
        ) {
            let count = fullCoordinates.count
            let schemeChanged = lastColorScheme != nil && lastColorScheme != colorScheme
            if schemeChanged {
                AmapMapStyleHelper.removeOverlay(&leadingPolyline, on: mapView)
                AmapMapStyleHelper.removeOverlay(&trailingPolyline, on: mapView)
                AmapMapStyleHelper.removeOverlay(&keptPolyline, on: mapView)
            }

            let coordsChanged = schemeChanged || count != lastCoordinatesCount
            let startChanged = coordsChanged || displayStartIndex != lastDisplayStartIndex
            let endChanged = coordsChanged || displayEndIndex != lastDisplayEndIndex

            if startChanged || endChanged || keptPolyline == nil {
                let kept: ArraySlice<CLLocationCoordinate2D> = (displayStartIndex >= 0 && displayStartIndex < displayEndIndex && displayEndIndex < count)
                    ? fullCoordinates[displayStartIndex...displayEndIndex]
                    : fullCoordinates[0..<0]
                AmapMapStyleHelper.upsertStyledPolyline(
                    &keptPolyline,
                    coordinates: kept,
                    strokeColor: VeloAmapMarkerImages.mapRouteBlueUIColor(for: colorScheme),
                    lineWidth: 3.8,
                    on: mapView
                )
            }

            let trimmedColor = trimmedStrokeColor(for: colorScheme)
            if startChanged {
                let leading: ArraySlice<CLLocationCoordinate2D> = (displayStartIndex > 0 && displayStartIndex < count)
                    ? fullCoordinates[0...displayStartIndex]
                    : fullCoordinates[0..<0]
                AmapMapStyleHelper.upsertStyledPolyline(
                    &leadingPolyline,
                    coordinates: leading,
                    strokeColor: trimmedColor,
                    lineWidth: 3.0,
                    lineDashType: kMALineDashTypeDot,
                    insertBelow: keptPolyline,
                    on: mapView
                )
            }

            if endChanged {
                let trailing: ArraySlice<CLLocationCoordinate2D> = (displayEndIndex >= 0 && displayEndIndex < count - 1)
                    ? fullCoordinates[displayEndIndex..<count]
                    : fullCoordinates[0..<0]
                AmapMapStyleHelper.upsertStyledPolyline(
                    &trailingPolyline,
                    coordinates: trailing,
                    strokeColor: trimmedColor,
                    lineWidth: 3.0,
                    lineDashType: kMALineDashTypeDot,
                    insertBelow: keptPolyline,
                    on: mapView
                )
            }

            lastCoordinatesCount = count
            lastDisplayStartIndex = displayStartIndex
            lastDisplayEndIndex = displayEndIndex
        }

        func syncEndpoints(
            on mapView: MAMapView,
            start: CLLocationCoordinate2D?,
            end: CLLocationCoordinate2D?
        ) {
            AmapMapStyleHelper.upsertPointAnnotation(
                &startAnnotation,
                kind: .cropStartDot,
                coordinate: start,
                on: mapView
            )
            AmapMapStyleHelper.upsertPointAnnotation(
                &endAnnotation,
                kind: .cropEndDot,
                coordinate: end,
                on: mapView
            )
        }

        func fitFullRoute(
            on mapView: MAMapView,
            coordinates: [CLLocationCoordinate2D],
            animated: Bool
        ) {
            AmapMapStyleHelper.fitMapRectWhenReady(
                on: mapView,
                coordinates: coordinates,
                edgePadding: { _ in UIEdgeInsets(top: 26, left: 26, bottom: 26, right: 26) },
                animated: animated
            ) { [weak self] didFit in
                guard let self else { return }
                self.pendingInitialFit = !didFit
                if didFit {
                    self.hasFittedInitially = true
                }
            }
        }
    }
}
#endif

/// 裁剪地图显示顶点与原始轨迹点索引的精确映射表（消除长静止停顿下线性 `displayIndexScale` 错位）。
nonisolated struct RideCropDisplayRouteMap: Sendable {
    let coordinates: [CLLocationCoordinate2D]
    let rawTrackIndices: [Int]

    static let empty = RideCropDisplayRouteMap(coordinates: [], rawTrackIndices: [])

    static func build(
        from points: [TrackPoint],
        maxSampledPoints: Int = 900
    ) -> RideCropDisplayRouteMap {
        guard !points.isEmpty else { return .empty }

        let targetCount = max(2, min(maxSampledPoints, points.count))
        var sampledRawIndices: [Int] = []
        sampledRawIndices.reserveCapacity(targetCount)
        var sampledCoords: [CLLocationCoordinate2D] = []
        sampledCoords.reserveCapacity(targetCount)

        let lastIndex = points.count - 1
        if points.count <= targetCount {
            for idx in 0..<points.count {
                let gcj = ChinaCoordinateConverter.wgs84ToGcj02(points[idx].coordinate)
                guard gcj.latitude.isFinite, gcj.longitude.isFinite,
                      abs(gcj.latitude) <= 90.0, abs(gcj.longitude) <= 180.0 else {
                    continue
                }
                sampledRawIndices.append(idx)
                sampledCoords.append(gcj)
            }
        } else {
            var lastRawIndex = -1
            for i in 0..<targetCount {
                let rawIndex: Int
                if i == 0 {
                    rawIndex = 0
                } else if i == targetCount - 1 {
                    rawIndex = lastIndex
                } else {
                    rawIndex = Int((Double(i) * Double(lastIndex) / Double(targetCount - 1)).rounded())
                }
                let clamped = min(max(rawIndex, 0), lastIndex)
                guard clamped != lastRawIndex else { continue }
                lastRawIndex = clamped
                let gcj = ChinaCoordinateConverter.wgs84ToGcj02(points[clamped].coordinate)
                guard gcj.latitude.isFinite, gcj.longitude.isFinite,
                      abs(gcj.latitude) <= 90.0, abs(gcj.longitude) <= 180.0 else {
                    continue
                }
                sampledRawIndices.append(clamped)
                sampledCoords.append(gcj)
            }
        }

        guard !sampledCoords.isEmpty else { return .empty }
        let smoothed = RouteSmoothing.smooth(sampledCoords)

        var dedupedCoords: [CLLocationCoordinate2D] = []
        var dedupedRawIndices: [Int] = []
        dedupedCoords.reserveCapacity(smoothed.count)
        dedupedRawIndices.reserveCapacity(smoothed.count)

        for (offset, coord) in smoothed.enumerated() {
            if let last = dedupedCoords.last,
               abs(last.latitude - coord.latitude) < 1e-8,
               abs(last.longitude - coord.longitude) < 1e-8 {
                continue
            }
            dedupedCoords.append(coord)
            dedupedRawIndices.append(sampledRawIndices[offset])
        }

        return RideCropDisplayRouteMap(
            coordinates: dedupedCoords,
            rawTrackIndices: dedupedRawIndices
        )
    }

    /// 二分查找 `rawTrackIndices[k] <= rawIndex` 的最大 `k`，保证长静止段与非均匀抽稀下精确落到真实顶点。
    func displayIndex(forRawIndex rawIndex: Int) -> Int {
        guard !rawTrackIndices.isEmpty else { return 0 }
        var low = 0
        var high = rawTrackIndices.count
        while low < high {
            let mid = (low + high) / 2
            if rawTrackIndices[mid] <= rawIndex {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return min(max(0, low - 1), rawTrackIndices.count - 1)
    }
}

/// 双端裁剪滑块范围与触控归属纯数学逻辑（支持确定性单元测试）。
nonisolated enum RideCropRangeSliderMath: Sendable {
    enum Thumb: Equatable, Sendable {
        case start
        case end
    }

    static func clampedStartIndex(proposed: Int, currentEnd: Int, maxIndex: Int) -> Int {
        let safeMax = max(1, maxIndex)
        let safeEnd = min(max(1, currentEnd), safeMax)
        return min(max(0, proposed), max(0, safeEnd - 1))
    }

    static func clampedEndIndex(proposed: Int, currentStart: Int, maxIndex: Int) -> Int {
        let safeMax = max(1, maxIndex)
        let safeStart = min(max(0, currentStart), safeMax - 1)
        return max(min(safeMax, proposed), safeStart + 1)
    }

    static func fraction(forIndex index: Int, maxIndex: Int) -> Double {
        let safeMax = max(1, maxIndex)
        return min(max(Double(index) / Double(safeMax), 0.0), 1.0)
    }

    static func index(forFraction fraction: Double, maxIndex: Int) -> Int {
        guard fraction.isFinite else { return 0 }
        let safeMax = max(1, maxIndex)
        let clamped = min(max(fraction, 0.0), 1.0)
        return Int((clamped * Double(safeMax)).rounded())
    }

    /// 选定距离手指最近的滑块；当两滑块几乎重合时，按触摸方向破局（左侧归起点、右侧归终点），防止死锁。
    static func preferredThumb(touchX: CGFloat, startX: CGFloat, endX: CGFloat) -> Thumb {
        let distStart = abs(touchX - startX)
        let distEnd = abs(touchX - endX)
        if abs(distStart - distEnd) < 0.5 {
            return touchX < startX ? .start : .end
        }
        return distStart < distEnd ? .start : .end
    }
}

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
    @State private var displayRouteMap: RideCropDisplayRouteMap = .empty
    @State private var previewPrefix: RideCropPreviewPrefix = .empty
    @State private var isPreviewReady = false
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

    private var displayCoordinates: [CLLocationCoordinate2D] {
        displayRouteMap.coordinates
    }

    private var previewDistance: Double {
        if !isPreviewReady && !hasCropChanges {
            return ride.totalDistance
        }
        return previewMetrics.distance
    }

    private var previewMovingTime: TimeInterval {
        if !isPreviewReady && !hasCropChanges {
            return ride.movingTime
        }
        return previewMetrics.movingTime
    }

    private var previewAverageSpeed: Double {
        if !isPreviewReady && !hasCropChanges {
            return ride.averageMovingSpeed
        }
        return previewMetrics.averageMovingSpeed
    }

    private var displayStartIndex: Int {
        guard !displayCoordinates.isEmpty else { return 0 }
        let mapped = displayRouteMap.displayIndex(forRawIndex: startIndex)
        return min(max(0, mapped), max(0, displayCoordinates.count - 2))
    }

    private var displayEndIndex: Int {
        guard !displayCoordinates.isEmpty else { return 0 }
        let mapped = displayRouteMap.displayIndex(forRawIndex: endIndex)
        return min(max(displayStartIndex + 1, mapped), displayCoordinates.count - 1)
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
        guard trackPoints.indices.contains(startIndex) else { return nil }
        return ChinaCoordinateConverter.wgs84ToGcj02(trackPoints[startIndex].coordinate)
    }

    private var keptEndCoordinate: CLLocationCoordinate2D? {
        guard trackPoints.indices.contains(endIndex) else { return nil }
        return ChinaCoordinateConverter.wgs84ToGcj02(trackPoints[endIndex].coordinate)
    }

    private var sliceRevisionKey: String {
        "\(displayCoordinates.count)-\(displayStartIndex)-\(displayEndIndex)-\(startIndex)-\(endIndex)"
    }

    private var hapticStartBucket: Int {
        Int((Double(startIndex) / Double(maxPointIndex) * 40.0).rounded())
    }

    private var hapticEndBucket: Int {
        Int((Double(endIndex) / Double(maxPointIndex) * 40.0).rounded())
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let mapHeight = min(300, max(170, proxy.size.height * 0.42))

                VStack(spacing: 0) {
                    cropMapSection(height: mapHeight)

                    VStack(spacing: 0) {
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(spacing: 18) {
                                previewMetricsBar

                                Divider()
                                    .overlay(VeloPalette.hairline)

                                slidersSection
                            }
                            .padding(.horizontal, 18)
                            .padding(.top, 18)
                            .padding(.bottom, 16)
                        }

                        saveButton
                            .padding(.horizontal, 18)
                            .padding(.top, 8)
                            .padding(.bottom, 16)
                    }
                    .background(VeloPalette.cardSurface)
                }
            }
            .background(VeloPalette.canvasBackground)
            .navigationTitle("裁剪路线")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isSaving)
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
                "保存裁剪路线？",
                isPresented: $showSaveConfirmation,
                titleVisibility: .visible
            ) {
                Button("保存裁剪", role: .destructive) {
                    Task {
                        await performSaveCrop()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将覆盖原路线并重算统计数据，无法撤销。")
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

    private func cropMapSection(height: CGFloat) -> some View {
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
                let trimmedCasingColor: Color = colorScheme == .dark
                    ? Color.black.opacity(0.55)
                    : Color.white.opacity(0.82)
                let trimmedDashColor: Color = colorScheme == .dark
                    ? Color(white: 0.78).opacity(0.68)
                    : Color(white: 0.34).opacity(0.68)

                if trimmedLeadingCoordinates.count >= 2 {
                    MapPolyline(coordinates: trimmedLeadingCoordinates)
                        .stroke(
                            trimmedCasingColor,
                            style: StrokeStyle(lineWidth: 4.8, lineCap: .round, lineJoin: .round)
                        )
                    MapPolyline(coordinates: trimmedLeadingCoordinates)
                        .stroke(
                            trimmedDashColor,
                            style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round, dash: [6, 5])
                        )
                }

                if trimmedTrailingCoordinates.count >= 2 {
                    MapPolyline(coordinates: trimmedTrailingCoordinates)
                        .stroke(
                            trimmedCasingColor,
                            style: StrokeStyle(lineWidth: 4.8, lineCap: .round, lineJoin: .round)
                        )
                    MapPolyline(coordinates: trimmedTrailingCoordinates)
                        .stroke(
                            trimmedDashColor,
                            style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round, dash: [6, 5])
                        )
                }

                if keptCoordinates.count >= 2 {
                    MapPolyline(coordinates: keptCoordinates)
                        .stroke(
                            VeloPalette.mapRouteBlue,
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
                    .foregroundStyle(VeloPalette.primaryText)
                    .veloFloatingGlassCircle(diameter: 36)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.veloTactilePress)
            .padding(8)
            .accessibilityLabel("重置地图视野")
        }
        .frame(height: height)
        .background(VeloPalette.secondarySurface)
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
                .font(VeloTypography.metricLabel(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)

            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(VeloTypography.heroMetric(size: 22))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                if let unit {
                    Text(unit)
                        .font(VeloTypography.metricUnit(size: 12, weight: .medium))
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

    // MARK: - 起终点单轨双滑块（蓝条高亮保留区间，绿/红端点对齐地图标记）

    private var slidersSection: some View {
        let startTimestamp = trackPoints.indices.contains(startIndex) ? trackPoints[startIndex].timestamp : ride.startDate
        let endTimestamp = trackPoints.indices.contains(endIndex) ? trackPoints[endIndex].timestamp : ride.endDate
        let startDistance = isPreviewReady
            ? (trackPoints.indices.contains(startIndex) ? previewPrefix.distance(at: startIndex) : 0)
            : 0
        let endDistance = isPreviewReady
            ? (trackPoints.indices.contains(endIndex) ? previewPrefix.distance(at: endIndex) : ride.totalDistance)
            : ride.totalDistance

        return VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                endpointSummaryLabel(
                    title: "起点",
                    accentColor: VeloPalette.statusGreen,
                    timestamp: startTimestamp,
                    distanceMeters: startDistance,
                    alignment: .leading
                )

                Spacer(minLength: 8)

                endpointSummaryLabel(
                    title: "终点",
                    accentColor: VeloPalette.destructiveRed,
                    timestamp: endTimestamp,
                    distanceMeters: endDistance,
                    alignment: .trailing
                )
            }

            RideCropDualThumbRangeSlider(
                startIndex: $startIndex,
                endIndex: $endIndex,
                maxIndex: maxPointIndex,
                isDisabled: isSaving,
                startAccessibilityValue: "\(RideMetricsFormatter.distanceKm(startDistance)) km",
                endAccessibilityValue: "\(RideMetricsFormatter.distanceKm(endDistance)) km"
            )
        }
    }

    private func endpointSummaryLabel(
        title: String,
        accentColor: Color,
        timestamp: Date,
        distanceMeters: Double,
        alignment: HorizontalAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: 3) {
            HStack(spacing: 6) {
                if alignment == .leading {
                    Circle()
                        .fill(accentColor)
                        .frame(width: 8, height: 8)
                    Text(title)
                        .font(VeloTypography.metricLabel(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                } else {
                    Text(title)
                        .font(VeloTypography.metricLabel(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Circle()
                        .fill(accentColor)
                        .frame(width: 8, height: 8)
                }
            }

            HStack(spacing: 4) {
                Text(timestamp, format: .dateTime.hour().minute().second())
                Text("·")
                Text("\(RideMetricsFormatter.distanceKm(distanceMeters)) km")
            }
            .font(VeloTypography.caption(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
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
                    .font(VeloTypography.body(size: 16, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(
                hasCropChanges && !isSaving
                    ? VeloPalette.athleticBlue
                    : VeloPalette.athleticBlue.opacity(0.32),
                in: Capsule()
            )
        }
        .buttonStyle(.veloTactilePress)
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
            let routeMap = RideCropDisplayRouteMap.build(from: points)
            return (prefix, routeMap)
        }.value

        guard !Task.isCancelled else { return }
        previewPrefix = prepared.0
        displayRouteMap = prepared.1
        isPreviewReady = true
        resetCamera()
    }

    private func resetCamera() {
        refitTrigger &+= 1
        #if !canImport(MAMapKit)
        if let region = CoordinateRegionFitter.fittedRegion(
            for: displayCoordinates,
            spanMultiplier: 1.38,
            minSpanDegrees: 0.004
        ) {
            cameraPosition = .region(region)
        }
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
        let pinnedUserID = RideUserIdentityStore.shared.currentUserID()

        var swapBackup: TrackFileSwapBackup?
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

            // 经由 RideTrackFileStore 在 modelContext.save() 前执行两阶段原子替换（保留原轨备份），
            // 若 SwiftData 提交失败则立刻 rollback 并无损还原原轨迹文件，彻底杜绝磁盘与数据库分叉。
            let (savedPath, backup) = try await trackStore.stageAndSwapTrackPoints(
                result.trackPoints,
                for: ride.id
            )
            swapBackup = backup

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
            ride.importAlgorithmVersion = RideCropProcessor.resolvedImportAlgorithmVersion(
                existing: ride.importAlgorithmVersion
            )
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

            do {
                try modelContext.save()
            } catch {
                modelContext.rollback()
                if let backup = swapBackup {
                    await trackStore.rollbackTrackSwap(backup)
                    swapBackup = nil
                }
                throw error
            }

            if let backup = swapBackup {
                await trackStore.commitTrackSwap(backup)
                swapBackup = nil
            }

            let rideID = ride.id
            HealthKitImportStateStore.shared.markRideManuallyCropped(
                rideID: rideID,
                healthKitWorkoutUUID: ride.healthKitWorkoutUUID,
                userID: pinnedUserID
            )
            if result.didTrimTail {
                HealthKitImportStateStore.shared.markRideTailCropped(
                    rideID: rideID,
                    userID: pinnedUserID
                )
            }
            await RideRouteSnapshotStore.shared.removeSnapshots(for: rideID)
            await RideAnalysisService.shared.deleteCachedReport(for: rideID)

            if isTooShort, hadRemoteCopy, settings.hasConfiguredServer {
                // 原云端同步记录被裁至同步阈值以下时，对称入队远端删除墓碑并注册至 syncService，切号前可安全排空
                let tombstoneStore = RideSyncTombstoneStore.shared
                tombstoneStore.addPendingDeleteRideID(rideID, userID: pinnedUserID)
                let service = syncService
                let deleteTask = Task<Void, Never> {
                    await service.cancelAndWaitInFlightUpload(for: rideID)
                    let deleted = await service.deleteRemoteRide(
                        rideID: rideID,
                        settings: settings,
                        userID: pinnedUserID
                    )
                    if deleted {
                        tombstoneStore.removePendingDeleteRideID(rideID, userID: pinnedUserID)
                    }
                }
                service.registerBackgroundMutationTask(deleteTask)
            } else if settings.enableAutoSync, settings.hasConfiguredServer, !isTooShort {
                let targetRide = ride
                let croppedPoints = result.trackPoints
                let service = syncService
                let uploadTask = Task<Void, Never> { @MainActor in
                    guard !Task.isCancelled,
                          RideUserIdentityStore.shared.currentUserID() == pinnedUserID,
                          !targetRide.isDeleted,
                          targetRide.modelContext != nil else {
                        return
                    }
                    _ = await service.upload(ride: targetRide, trackPoints: croppedPoints, settings: settings)
                }
                service.registerBackgroundMutationTask(uploadTask)
            }

            HapticFeedback.success()
            onCropSaved()
            dismiss()
        } catch {
            if let backup = swapBackup {
                await trackStore.rollbackTrackSwap(backup)
            }
            saveErrorMessage = "无法保存裁剪后的路线，请重试。"
        }
    }
}

// MARK: - 单轨双端裁剪滑块（蓝条高亮保留区间，绿/红端点对齐地图标记，>= 44pt 热区 + 边界触感 + VoiceOver）

private struct RideCropDualThumbRangeSlider: View {
    @Binding var startIndex: Int
    @Binding var endIndex: Int
    let maxIndex: Int
    let isDisabled: Bool
    let startAccessibilityValue: String
    let endAccessibilityValue: String

    @State private var activeThumb: RideCropRangeSliderMath.Thumb?
    @State private var hitBoundaryLastUpdate = false

    private let trackHeight: CGFloat = 6
    private let thumbDiameter: CGFloat = 26

    var body: some View {
        let safeMax = max(1, maxIndex)
        let startFraction = CGFloat(RideCropRangeSliderMath.fraction(forIndex: startIndex, maxIndex: safeMax))
        let endFraction = CGFloat(RideCropRangeSliderMath.fraction(forIndex: endIndex, maxIndex: safeMax))
        let stepSize = max(1, safeMax / 20)

        GeometryReader { proxy in
            let horizontalInset = thumbDiameter * 0.5
            let usableWidth = max(1, proxy.size.width - thumbDiameter)
            let startX = horizontalInset + usableWidth * startFraction
            let endX = horizontalInset + usableWidth * endFraction
            let spanWidth = max(0, endX - startX)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(VeloPalette.secondarySurface)
                    .frame(height: trackHeight)
                    .padding(.horizontal, horizontalInset)

                Capsule()
                    .fill(VeloPalette.athleticBlue)
                    .frame(width: spanWidth, height: trackHeight)
                    .offset(x: startX)

                thumbView(
                    color: VeloPalette.statusGreen,
                    isActive: activeThumb == .start
                )
                .position(x: startX, y: proxy.size.height * 0.5)
                .zIndex(activeThumb == .start ? 2 : 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("裁剪起点")
                .accessibilityValue(startAccessibilityValue)
                .accessibilityAdjustableAction { direction in
                    guard !isDisabled else { return }
                    let proposed = direction == .increment ? startIndex + stepSize : startIndex - stepSize
                    let clamped = RideCropRangeSliderMath.clampedStartIndex(
                        proposed: proposed,
                        currentEnd: endIndex,
                        maxIndex: safeMax
                    )
                    if clamped != startIndex {
                        startIndex = clamped
                        HapticFeedback.selection()
                    }
                }

                thumbView(
                    color: VeloPalette.destructiveRed,
                    isActive: activeThumb == .end
                )
                .position(x: endX, y: proxy.size.height * 0.5)
                .zIndex(activeThumb == .end ? 2 : 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("裁剪终点")
                .accessibilityValue(endAccessibilityValue)
                .accessibilityAdjustableAction { direction in
                    guard !isDisabled else { return }
                    let proposed = direction == .increment ? endIndex + stepSize : endIndex - stepSize
                    let clamped = RideCropRangeSliderMath.clampedEndIndex(
                        proposed: proposed,
                        currentStart: startIndex,
                        maxIndex: safeMax
                    )
                    if clamped != endIndex {
                        endIndex = clamped
                        HapticFeedback.selection()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !isDisabled else { return }
                        let currentThumb: RideCropRangeSliderMath.Thumb
                        if let existing = activeThumb {
                            currentThumb = existing
                        } else {
                            let picked = RideCropRangeSliderMath.preferredThumb(
                                touchX: value.startLocation.x,
                                startX: startX,
                                endX: endX
                            )
                            activeThumb = picked
                            hitBoundaryLastUpdate = false
                            currentThumb = picked
                        }

                        let rawFraction = Double((value.location.x - horizontalInset) / usableWidth)
                        let proposed = RideCropRangeSliderMath.index(forFraction: rawFraction, maxIndex: safeMax)

                        switch currentThumb {
                        case .start:
                            let clamped = RideCropRangeSliderMath.clampedStartIndex(
                                proposed: proposed,
                                currentEnd: endIndex,
                                maxIndex: safeMax
                            )
                            let atBoundary = proposed != clamped || clamped == 0 || clamped == max(0, endIndex - 1)
                            if clamped != startIndex {
                                startIndex = clamped
                            }
                            if atBoundary && !hitBoundaryLastUpdate {
                                HapticFeedback.medium()
                            }
                            hitBoundaryLastUpdate = atBoundary
                        case .end:
                            let clamped = RideCropRangeSliderMath.clampedEndIndex(
                                proposed: proposed,
                                currentStart: startIndex,
                                maxIndex: safeMax
                            )
                            let atBoundary = proposed != clamped || clamped == safeMax || clamped == min(safeMax, startIndex + 1)
                            if clamped != endIndex {
                                endIndex = clamped
                            }
                            if atBoundary && !hitBoundaryLastUpdate {
                                HapticFeedback.medium()
                            }
                            hitBoundaryLastUpdate = atBoundary
                        }
                    }
                    .onEnded { _ in
                        activeThumb = nil
                        hitBoundaryLastUpdate = false
                    }
            )
            .opacity(isDisabled ? 0.5 : 1.0)
        }
        .frame(height: 44)
    }

    private func thumbView(color: Color, isActive: Bool) -> some View {
        Circle()
            .fill(VeloPalette.cardSurface)
            .frame(width: thumbDiameter, height: thumbDiameter)
            .overlay {
                Circle()
                    .strokeBorder(color, lineWidth: 2.5)
            }
            .overlay {
                Circle()
                    .fill(color)
                    .frame(width: 10, height: 10)
            }
            .shadow(color: Color.black.opacity(0.16), radius: isActive ? 5 : 3, x: 0, y: 1.5)
            .scaleEffect(isActive ? 1.12 : 1.0)
            .animation(.spring(response: 0.2, dampingFraction: 0.72), value: isActive)
    }
}

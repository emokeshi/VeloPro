//
//  RideRouteMapView.swift
//  VeloPro
//
//  全出血交互式骑行轨迹地图（高德官方 3D 矢量引擎 + 原生 120Hz 多色渐变折线）：
//  - 边缘到边缘铺满屏幕顶部直通状态栏，日夜自适应标准/暗黑底图、卫星图与 3D 俯仰视角
//  - 原生高德 `MAMultiPolyline` + `MAMultiColoredPolylineRenderer`（开启 `isGradient = true`，4.0pt 圆角锐利细线）
//  - 原生矢量起终点标注（绿白边起点圆点 + 黑白方格终点旗圆形徽章）
//  - 智能可视区域居中算法，自动避开顶部悬浮按钮与底部三段式 Sheet
//  - 内置 60Hz 丝滑轨迹动态回放引擎与图表拖动游标联动
//

import CoreLocation
import Foundation
import MapKit
import Observation
import SwiftUI
import UIKit

#if canImport(MAMapKit)
@preconcurrency import MAMapKit
#endif

/// 轨迹动态回放的实时遥测快照（供顶部低调浮条显示当前回放距离与瞬时速度）。
nonisolated struct RoutePlaybackMetrics: Sendable, Equatable {
    let distanceMeters: Double
    let speedMps: Double
    let progress: Double
}

/// 路线 60Hz 动态回放隔离状态模型（`@MainActor @Observable`）：
/// - 由 `RideDetailView` 以 `@State` 持有引用，但 `RideDetailView.body` 与 `RideDetailSheetStage.body` 不读取其 60Hz 逐帧属性；
/// - 仅由回放悬浮读数 HUD、播放按钮与地图回放标注订阅，保证底栏卡片与图表树在回放期间 0Hz 零重建；
/// - 同时提供非 `@Observable` 坐标监听通道，供高德 `MAMapView` `Coordinator` 原地更新标注，零 `updateUIView` 穿透。
@MainActor
@Observable
final class RideRoutePlaybackModel {
    private(set) var isPlaying: Bool = false
    private(set) var metrics: RoutePlaybackMetrics?
    private(set) var coordinate: CLLocationCoordinate2D?

    @ObservationIgnored private var latestCoordinateStorage: CLLocationCoordinate2D?
    @ObservationIgnored private var coordinateListeners: [UUID: @MainActor (CLLocationCoordinate2D?) -> Void] = [:]

    /// 非观察型最新回放坐标读取（不会建立 SwiftUI Observation 依赖）。
    var latestCoordinate: CLLocationCoordinate2D? {
        latestCoordinateStorage
    }

    @discardableResult
    func addCoordinateListener(_ listener: @escaping @MainActor (CLLocationCoordinate2D?) -> Void) -> UUID {
        let token = UUID()
        coordinateListeners[token] = listener
        return token
    }

    func removeCoordinateListener(_ token: UUID) {
        coordinateListeners.removeValue(forKey: token)
    }

    func start() {
        guard !isPlaying else { return }
        isPlaying = true
    }

    func toggle() {
        if isPlaying {
            stop()
        } else {
            start()
        }
    }

    func updateFrame(coordinate newCoordinate: CLLocationCoordinate2D, metrics newMetrics: RoutePlaybackMetrics) {
        guard isPlaying else { return }
        latestCoordinateStorage = newCoordinate
        coordinate = newCoordinate
        metrics = newMetrics
        for listener in coordinateListeners.values {
            listener(newCoordinate)
        }
    }

    func stop() {
        let hadCoordinate = latestCoordinateStorage != nil || coordinate != nil
        latestCoordinateStorage = nil
        if coordinate != nil {
            coordinate = nil
        }
        if metrics != nil {
            metrics = nil
        }
        if isPlaying {
            isPlaying = false
        }
        if hadCoordinate {
            for listener in coordinateListeners.values {
                listener(nil)
            }
        }
    }
}

/// 详情图表 120Hz 搓擦游标隔离状态模型（与 `RideRoutePlaybackModel` 同构）：
/// - 真机通过非 `@Observable` 坐标回调直推高德 `MAMapView` `Coordinator` 原地挪动标注，零 SwiftUI 重绘与零 `updateUIView`；
/// - 模拟器仅由 `SimulatorFallbackRouteMapView` 观测 `coordinate`。
@MainActor
@Observable
final class RideDetailScrubState {
    private(set) var coordinate: CLLocationCoordinate2D?

    @ObservationIgnored private var latestCoordinateStorage: CLLocationCoordinate2D?
    @ObservationIgnored private var coordinateListeners: [UUID: @MainActor (CLLocationCoordinate2D?) -> Void] = [:]

    var latestCoordinate: CLLocationCoordinate2D? {
        latestCoordinateStorage
    }

    var isScrubbing: Bool {
        latestCoordinateStorage != nil
    }

    @discardableResult
    func addCoordinateListener(_ listener: @escaping @MainActor (CLLocationCoordinate2D?) -> Void) -> UUID {
        let token = UUID()
        coordinateListeners[token] = listener
        return token
    }

    func removeCoordinateListener(_ token: UUID) {
        coordinateListeners.removeValue(forKey: token)
    }

    func update(selectedPoint: TrackPoint?) {
        let nextCoordinate: CLLocationCoordinate2D? = selectedPoint.map {
            ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate)
        }
        if let prev = latestCoordinateStorage, let next = nextCoordinate,
           prev.latitude == next.latitude, prev.longitude == next.longitude {
            return
        }
        if latestCoordinateStorage == nil, nextCoordinate == nil {
            return
        }
        latestCoordinateStorage = nextCoordinate
        #if !canImport(MAMapKit)
        coordinate = nextCoordinate
        #endif
        for listener in coordinateListeners.values {
            listener(nextCoordinate)
        }
    }
}

/// 轨迹动态回放采样节点（坐标已对齐 GCJ-02 平滑折线）。
nonisolated struct RoutePlaybackWaypoint: Sendable {
    let coordinate: CLLocationCoordinate2D
    let distanceMeters: Double
    let speedMps: Double
    let arcFraction: Double
}

/// 轨迹地图可视区域拟合与回放插值纯逻辑引擎（`nonisolated Sendable`，支持单元测试）。
nonisolated enum RideRouteMapGeometry: Sendable {
    /// 计算适配底部 Sheet 遮挡与顶部留白后的最佳地图显示区域，确保整条轨迹完整居中于 Sheet 上方可视区域。
    static func fittedRegion(
        for coordinates: [CLLocationCoordinate2D],
        viewportSize: CGSize,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) -> MKCoordinateRegion? {
        let validCoords = coordinates.filter { $0.latitude.isFinite && $0.longitude.isFinite }
        guard !validCoords.isEmpty else { return nil }

        let totalWidth = max(Double(viewportSize.width), 320.0)
        let totalHeight = max(Double(viewportSize.height), 560.0)
        let safeTop = min(max(Double(topInset), 0.0), totalHeight * 0.40)
        let safeBottom = min(max(Double(bottomInset), 0.0), totalHeight * 0.72)

        let visibleTop = safeTop
        let visibleBottom = max(visibleTop + 96.0, totalHeight - safeBottom)
        let usableHeight = max(96.0, visibleBottom - visibleTop)
        let targetCenterY = (visibleTop + visibleBottom) * 0.5
        let screenCenterY = totalHeight * 0.5
        let upwardShiftRatio = (screenCenterY - targetCenterY) / totalHeight

        if validCoords.count == 1 {
            let baseLatDelta = 0.0055
            let shiftedCenterLat = clampLatitude(validCoords[0].latitude - baseLatDelta * upwardShiftRatio)
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: shiftedCenterLat, longitude: validCoords[0].longitude),
                span: MKCoordinateSpan(latitudeDelta: baseLatDelta, longitudeDelta: 0.0055)
            )
        }

        var minLat = Double.infinity
        var maxLat = -Double.infinity
        var minLon = Double.infinity
        var maxLon = -Double.infinity

        for coord in validCoords {
            minLat = min(minLat, coord.latitude)
            maxLat = max(maxLat, coord.latitude)
            minLon = min(minLon, coord.longitude)
            maxLon = max(maxLon, coord.longitude)
        }

        guard minLat.isFinite, maxLat.isFinite, minLon.isFinite, maxLon.isFinite else {
            return nil
        }

        let midLat = (minLat + maxLat) * 0.5
        let midLon = (minLon + maxLon) * 0.5
        let rawLatDelta = max(maxLat - minLat, 0.0004)
        let rawLonDelta = max(maxLon - minLon, 0.0004)

        let cosLat = max(0.2, cos(midLat * .pi / 180.0))
        let paddingFactor = 1.40

        let requiredFullLatDelta = (rawLatDelta * paddingFactor) * (totalHeight / usableHeight)
        let paddedLonDelta = max(rawLonDelta * 1.42, 0.0030)
        let latDeltaFromWidth = (paddedLonDelta * cosLat) * (totalHeight / totalWidth)

        let finalLatDelta = min(max(requiredFullLatDelta, latDeltaFromWidth, 0.0045), 140.0)
        let finalLonDelta = min(
            max(paddedLonDelta, (finalLatDelta / cosLat) * (totalWidth / totalHeight), 0.0045),
            180.0
        )

        let cameraCenterLat = clampLatitude(midLat - finalLatDelta * upwardShiftRatio)

        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: cameraCenterLat, longitude: midLon),
            span: MKCoordinateSpan(latitudeDelta: finalLatDelta, longitudeDelta: finalLonDelta)
        )
    }

    /// 按归一化进度 `progress`（`0.0 ... 1.0`）沿采样点序列执行平滑线性插值。
    static func interpolatePlayback(
        in waypoints: [RoutePlaybackWaypoint],
        progress: Double
    ) -> (coordinate: CLLocationCoordinate2D, metrics: RoutePlaybackMetrics)? {
        guard !waypoints.isEmpty else { return nil }
        let clamped = min(max(progress.isFinite ? progress : 0.0, 0.0), 1.0)

        if waypoints.count == 1 || clamped <= 0.0 {
            let first = waypoints[0]
            return (
                first.coordinate,
                RoutePlaybackMetrics(
                    distanceMeters: first.distanceMeters,
                    speedMps: first.speedMps,
                    progress: clamped
                )
            )
        }

        if clamped >= 1.0 {
            let last = waypoints[waypoints.count - 1]
            return (
                last.coordinate,
                RoutePlaybackMetrics(
                    distanceMeters: last.distanceMeters,
                    speedMps: last.speedMps,
                    progress: 1.0
                )
            )
        }

        var low = 0
        var high = waypoints.count - 1
        while low < high {
            let mid = low + (high - low) / 2
            if waypoints[mid].arcFraction < clamped {
                low = mid + 1
            } else {
                high = mid
            }
        }

        let upperIndex = max(1, low)
        let lowerIndex = upperIndex - 1
        let w0 = waypoints[lowerIndex]
        let w1 = waypoints[upperIndex]

        let span = w1.arcFraction - w0.arcFraction
        let localT = span > 1e-6 ? min(max((clamped - w0.arcFraction) / span, 0.0), 1.0) : 0.0

        let lat = w0.coordinate.latitude + (w1.coordinate.latitude - w0.coordinate.latitude) * localT
        let lon = w0.coordinate.longitude + (w1.coordinate.longitude - w0.coordinate.longitude) * localT
        let distance = w0.distanceMeters + (w1.distanceMeters - w0.distanceMeters) * localT
        let speed = w0.speedMps + (w1.speedMps - w0.speedMps) * localT

        return (
            CLLocationCoordinate2D(latitude: lat, longitude: lon),
            RoutePlaybackMetrics(
                distanceMeters: max(0.0, distance),
                speedMps: max(0.0, speed),
                progress: clamped
            )
        )
    }

    /// 将高德 `setVisibleMapRect` 的四向内边距安全夹逼在视口尺寸的 `<= 75%` 内，杜绝小尺寸过渡帧传入负可视宽高。
    static func clampedEdgePadding(
        for boundsSize: CGSize,
        topInset: CGFloat,
        bottomInset: CGFloat,
        horizontalPadding: CGFloat = 28,
        maxTotalAxisRatio: CGFloat = 0.75
    ) -> UIEdgeInsets {
        let safeWidth = boundsSize.width.isFinite ? max(0, boundsSize.width) : 0
        let safeHeight = boundsSize.height.isFinite ? max(0, boundsSize.height) : 0
        let safeRatio = min(max(maxTotalAxisRatio.isFinite ? maxTotalAxisRatio : 0.75, 0.1), 0.75)

        let maxTotalVertical = safeHeight * safeRatio
        let safeTopInput = topInset.isFinite ? max(0, topInset) : 0
        let safeBottomInput = bottomInset.isFinite ? max(0, bottomInset) : 0

        var top = min(max(safeTopInput + 18, 24), safeHeight * 0.35)
        var bottom = min(max(safeBottomInput + 18, 24), safeHeight * 0.72)
        let verticalSum = top + bottom
        if verticalSum > maxTotalVertical, verticalSum > 0 {
            let scale = maxTotalVertical / verticalSum
            top *= scale
            bottom *= scale
        }

        let maxTotalHorizontal = safeWidth * safeRatio
        let safeHorizontalInput = horizontalPadding.isFinite ? max(0, horizontalPadding) : 0
        let side = min(safeHorizontalInput, maxTotalHorizontal * 0.5)

        return UIEdgeInsets(
            top: max(0, top),
            left: max(0, side),
            bottom: max(0, bottom),
            right: max(0, side)
        )
    }

    private static func clampLatitude(_ value: Double) -> Double {
        min(max(value, -85.0), 85.0)
    }
}

/// 详情页轨迹地图相机自动拟合状态机（`nonisolated Sendable`，与平台解耦便于全量单测）：
/// - 轨迹为空时绝不提前锁定拟合签名，确保异步轨迹点到位后必触发首次拟合；
/// - 地图容器尺寸为 `.zero` 或高德原生引擎尚未触发 `mapInitComplete` 时保持待拟合挂起，待布局就绪及初始化完成后补齐权威居中缩放，彻底杜绝停在北京/默认坐标；
/// - 用户主动拖拽或缩放地图后自动放弃待执行自动归中，不与用户手势对抗。
nonisolated struct RideRouteMapFitStateMachine: Equatable, Sendable {
    enum FitAction: Equatable, Sendable {
        case fit(animated: Bool)
    }

    private(set) var lastRequestedGeometryKey: String = ""
    private(set) var lastCommittedGeometryKey: String = ""
    private(set) var lastHandledRefitTrigger: Int = 0
    private(set) var hasPendingFit: Bool = false
    private(set) var pendingFitAnimated: Bool = false
    private(set) var isMapInitialized: Bool = false
    private(set) var hasUserInteractedSincePendingFit: Bool = false

    static func isValidBounds(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 20 && size.height > 20
    }

    /// SwiftUI 状态刷新入口（轨迹变更、空转非空、显式重置或尺寸变更）。
    mutating func syncInput(
        geometryKey: String,
        hasCoordinates: Bool,
        refitTrigger: Int,
        boundsSize: CGSize
    ) -> FitAction? {
        guard hasCoordinates else {
            hasPendingFit = false
            pendingFitAnimated = false
            return nil
        }

        let boundsReady = Self.isValidBounds(boundsSize)
        let geometryChanged = lastRequestedGeometryKey != geometryKey
        let explicitRefit = lastHandledRefitTrigger != refitTrigger

        if geometryChanged {
            lastRequestedGeometryKey = geometryKey
            lastHandledRefitTrigger = refitTrigger
            hasUserInteractedSincePendingFit = false

            if boundsReady {
                if isMapInitialized {
                    lastCommittedGeometryKey = geometryKey
                    hasPendingFit = false
                    pendingFitAnimated = false
                    return .fit(animated: false)
                } else {
                    // 引擎尚未 mapInitComplete：先做一次无动画尽力定位，同时保留 pending 待 mapInitComplete 后权威补齐
                    hasPendingFit = true
                    pendingFitAnimated = false
                    return .fit(animated: false)
                }
            } else {
                hasPendingFit = true
                pendingFitAnimated = false
                return nil
            }
        }

        if explicitRefit {
            lastHandledRefitTrigger = refitTrigger
            hasUserInteractedSincePendingFit = false
            let shouldAnimate = lastCommittedGeometryKey == geometryKey && isMapInitialized

            if boundsReady {
                if isMapInitialized {
                    lastCommittedGeometryKey = geometryKey
                    hasPendingFit = false
                    pendingFitAnimated = false
                    return .fit(animated: shouldAnimate)
                } else {
                    hasPendingFit = true
                    pendingFitAnimated = false
                    return .fit(animated: false)
                }
            } else {
                hasPendingFit = true
                pendingFitAnimated = shouldAnimate
                return nil
            }
        }

        if hasPendingFit,
           !hasUserInteractedSincePendingFit,
           boundsReady,
           isMapInitialized {
            lastCommittedGeometryKey = geometryKey
            hasPendingFit = false
            let animated = pendingFitAnimated
            pendingFitAnimated = false
            return .fit(animated: animated)
        }

        return nil
    }

    /// 原生容器 `layoutSubviews` 首次获得有效宽高或尺寸变化回调。
    mutating func layoutBoundsDidChange(
        to boundsSize: CGSize,
        hasCoordinates: Bool
    ) -> FitAction? {
        guard hasCoordinates,
              Self.isValidBounds(boundsSize),
              !hasUserInteractedSincePendingFit else {
            return nil
        }

        let needsFit = hasPendingFit || (!lastRequestedGeometryKey.isEmpty && lastCommittedGeometryKey != lastRequestedGeometryKey)
        guard needsFit else { return nil }

        if isMapInitialized {
            lastCommittedGeometryKey = lastRequestedGeometryKey
            hasPendingFit = false
            let animated = pendingFitAnimated
            pendingFitAnimated = false
            return .fit(animated: animated)
        } else {
            hasPendingFit = true
            return .fit(animated: false)
        }
    }

    /// 高德 `MAMapViewDelegate.mapInitComplete(_:)` 回调：在此之后坐标系与投影矩阵完全就绪。
    mutating func mapDidFinishInit(
        boundsSize: CGSize,
        hasCoordinates: Bool
    ) -> FitAction? {
        isMapInitialized = true
        guard hasCoordinates,
              Self.isValidBounds(boundsSize),
              !hasUserInteractedSincePendingFit else {
            return nil
        }

        let needsFit = hasPendingFit || (!lastRequestedGeometryKey.isEmpty && lastCommittedGeometryKey != lastRequestedGeometryKey)
        guard needsFit else { return nil }

        lastCommittedGeometryKey = lastRequestedGeometryKey
        hasPendingFit = false
        let animated = pendingFitAnimated
        pendingFitAnimated = false
        return .fit(animated: animated)
    }

    /// 用户主动拖动或缩放地图：放弃尚未执行的自动拟合，避免与用户交互对抗。
    mutating func userDidInteractWithMap() {
        hasUserInteractedSincePendingFit = true
        hasPendingFit = false
        pendingFitAnimated = false
    }
}

#if !canImport(MAMapKit)
@MainActor
private final class MapCameraStateBox {
    var lastCamera: MapCamera?
}
#endif

/// 后台预计算的轨迹渲染数据包（零主线程阻塞）。
private nonisolated struct PreparedRouteRenderData: Sendable {
    let gradient: ColoredRouteGradient
    let smoothedCoords: [CLLocationCoordinate2D]
    let multiPolylineSpec: AmapGradientPolylineSpec?
    let segments: [RouteColorSegment]
    let playbackWaypoints: [RoutePlaybackWaypoint]

    static let empty = PreparedRouteRenderData(
        gradient: .empty(),
        smoothedCoords: [],
        multiPolylineSpec: nil,
        segments: [],
        playbackWaypoints: []
    )
}

#if canImport(MAMapKit)
/// 骑行详情大地图高德 3D 矢量引擎封装：
/// - 原生 `MAMultiPolyline` + `MAMultiColoredPolylineRenderer`（开启 `isGradient = true`，4.0pt 圆角锐利细线）；
/// - 完整支持日夜模式、卫星图层、3D 俯仰、底部留白智能居中、起终点徽章、图表游标联动与 60Hz 动态回放圆点。
private struct AmapRideRouteMapRepresentable: UIViewRepresentable {
    let smoothedCoords: [CLLocationCoordinate2D]
    let multiPolylineSpec: AmapGradientPolylineSpec?
    let effectiveMode: RouteColorMode
    let routeOverlayKey: String
    let geometryKey: String
    let colorScheme: ColorScheme
    let isSatelliteEnabled: Bool
    let is3DEnabled: Bool
    let playbackModel: RideRoutePlaybackModel
    let scrubState: RideDetailScrubState
    let viewportSize: CGSize
    let visibleTopInset: CGFloat
    let visibleBottomInset: CGFloat
    let refitTrigger: Int

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> VeloAmapLayoutObservingContainerView {
        let initialFrame: CGRect = RideRouteMapFitStateMachine.isValidBounds(viewportSize)
            ? CGRect(origin: .zero, size: viewportSize)
            : .zero
        let mapView = AmapMapStyleHelper.makeConfiguredMapView(
            interactive: true,
            initialFrame: initialFrame
        )
        mapView.delegate = context.coordinator
        let container = VeloAmapLayoutObservingContainerView(
            mapView: mapView,
            initialFrame: initialFrame
        )
        context.coordinator.mapView = mapView
        context.coordinator.attachPlaybackModel(playbackModel)
        context.coordinator.attachScrubState(scrubState)
        container.onBoundsSizeDidChange = { [weak coordinator = context.coordinator] newSize in
            coordinator?.handleBoundsDidChange(to: newSize)
        }
        AmapMapStyleHelper.applyAppearance(
            to: mapView,
            colorScheme: colorScheme,
            isSatelliteEnabled: isSatelliteEnabled,
            is3DEnabled: is3DEnabled
        )
        return container
    }

    func updateUIView(_ containerView: VeloAmapLayoutObservingContainerView, context: Context) {
        let mapView = containerView.mapView
        let coordinator = context.coordinator
        coordinator.mapView = mapView
        coordinator.latestCoordinates = smoothedCoords
        coordinator.latestTopInset = visibleTopInset
        coordinator.latestBottomInset = visibleBottomInset
        coordinator.latestIs3DEnabled = is3DEnabled
        coordinator.attachPlaybackModel(playbackModel)
        coordinator.attachScrubState(scrubState)

        AmapMapStyleHelper.applyAppearance(
            to: mapView,
            colorScheme: colorScheme,
            isSatelliteEnabled: isSatelliteEnabled,
            is3DEnabled: is3DEnabled
        )

        let appearanceTag = "\(colorScheme == .dark ? "d" : "l")-\(isSatelliteEnabled ? "s" : "n")"
        let fullOverlayKey = "\(routeOverlayKey)-\(appearanceTag)"
        if coordinator.lastOverlayKey != fullOverlayKey {
            coordinator.lastOverlayKey = fullOverlayKey
            coordinator.rebuildRouteOverlaysAndEndpoints(
                on: mapView,
                smoothedCoords: smoothedCoords,
                multiPolylineSpec: multiPolylineSpec,
                effectiveMode: effectiveMode,
                colorScheme: colorScheme,
                isSatelliteEnabled: isSatelliteEnabled
            )
        }

        // 就地更新回放圆点或图表联动游标（60Hz 回放与 120Hz 搓擦均经 Coordinator 直接回调，零折线重建）
        coordinator.syncDynamicMarker(
            on: mapView,
            playbackCoordinate: playbackModel.latestCoordinate,
            scrubCoordinate: scrubState.latestCoordinate
        )

        // 通过确定性拟合状态机调度居中缩放（覆盖空转非空、bounds 从 .zero 就绪及 mapInitComplete 延迟就绪）
        let effectiveBoundsSize = RideRouteMapFitStateMachine.isValidBounds(mapView.bounds.size)
            ? mapView.bounds.size
            : containerView.bounds.size
        if let action = coordinator.fitMachine.syncInput(
            geometryKey: geometryKey,
            hasCoordinates: !smoothedCoords.isEmpty,
            refitTrigger: refitTrigger,
            boundsSize: effectiveBoundsSize
        ) {
            switch action {
            case .fit(let animated):
                coordinator.applyRouteFit(on: mapView, animated: animated)
            }
        }

        if coordinator.last3DEnabled != is3DEnabled {
            let hadPrevious = coordinator.last3DEnabled != nil
            coordinator.last3DEnabled = is3DEnabled
            if hadPrevious, !smoothedCoords.isEmpty {
                coordinator.apply3DTransition(on: mapView, enabled: is3DEnabled)
            }
        }
    }

    static func dismantleUIView(_ uiView: VeloAmapLayoutObservingContainerView, coordinator: Coordinator) {
        uiView.onBoundsSizeDidChange = nil
        coordinator.detachPlaybackModel()
        coordinator.detachScrubState()
        coordinator.mapView = nil
        coordinator.casingOverlay = nil
        coordinator.routeOverlay = nil
        coordinator.startAnnotation = nil
        coordinator.endAnnotation = nil
        coordinator.playbackAnnotation = nil
        coordinator.scrubAnnotation = nil
        AmapMapStyleHelper.teardown(mapView: uiView.mapView)
    }

    @MainActor
    final class Coordinator: NSObject, MAMapViewDelegate {
        weak var mapView: MAMapView?
        var lastOverlayKey: String = ""
        var last3DEnabled: Bool?
        var fitMachine = RideRouteMapFitStateMachine()
        var latestCoordinates: [CLLocationCoordinate2D] = []
        var latestTopInset: CGFloat = 0
        var latestBottomInset: CGFloat = 0
        var latestIs3DEnabled: Bool = false

        var casingOverlay: VeloStyledPolyline?
        var routeOverlay: (any MAOverlay)?
        var startAnnotation: VeloAmapPointAnnotation?
        var endAnnotation: VeloAmapPointAnnotation?
        var playbackAnnotation: VeloAmapPointAnnotation?
        var scrubAnnotation: VeloAmapPointAnnotation?

        private weak var playbackModel: RideRoutePlaybackModel?
        private var playbackListenerToken: UUID?
        private weak var scrubState: RideDetailScrubState?
        private var scrubListenerToken: UUID?

        func attachPlaybackModel(_ model: RideRoutePlaybackModel) {
            if playbackModel === model, playbackListenerToken != nil {
                return
            }
            detachPlaybackModel()
            playbackModel = model
            playbackListenerToken = model.addCoordinateListener { [weak self] coord in
                guard let self, let mapView = self.mapView else { return }
                self.syncDynamicMarker(
                    on: mapView,
                    playbackCoordinate: coord,
                    scrubCoordinate: self.scrubState?.latestCoordinate
                )
            }
        }

        func detachPlaybackModel() {
            if let token = playbackListenerToken {
                playbackModel?.removeCoordinateListener(token)
            }
            playbackListenerToken = nil
            playbackModel = nil
        }

        func attachScrubState(_ state: RideDetailScrubState) {
            if scrubState === state, scrubListenerToken != nil {
                return
            }
            detachScrubState()
            scrubState = state
            scrubListenerToken = state.addCoordinateListener { [weak self] coord in
                guard let self, let mapView = self.mapView else { return }
                self.syncDynamicMarker(
                    on: mapView,
                    playbackCoordinate: self.playbackModel?.latestCoordinate,
                    scrubCoordinate: coord
                )
            }
        }

        func detachScrubState() {
            if let token = scrubListenerToken {
                scrubState?.removeCoordinateListener(token)
            }
            scrubListenerToken = nil
            scrubState = nil
        }

        func rebuildRouteOverlaysAndEndpoints(
            on mapView: MAMapView,
            smoothedCoords: [CLLocationCoordinate2D],
            multiPolylineSpec: AmapGradientPolylineSpec?,
            effectiveMode: RouteColorMode,
            colorScheme: ColorScheme,
            isSatelliteEnabled: Bool
        ) {
            if let existingCasing = casingOverlay {
                mapView.remove(existingCasing)
                casingOverlay = nil
            }
            if let existingRoute = routeOverlay {
                mapView.remove(existingRoute)
                routeOverlay = nil
            }

            if smoothedCoords.count >= 2 {
                let casingColor: UIColor
                if isSatelliteEnabled {
                    casingColor = UIColor.black.withAlphaComponent(0.45)
                } else if colorScheme == .dark {
                    casingColor = UIColor(white: 0.05, alpha: 0.55)
                } else {
                    casingColor = UIColor.white.withAlphaComponent(0.78)
                }

                if let casing = VeloStyledPolyline.make(
                    coordinates: smoothedCoords,
                    strokeColor: casingColor,
                    lineWidth: 5.4
                ) {
                    casingOverlay = casing
                    mapView.add(casing, level: .aboveLabels)
                }

                if effectiveMode == .classicOrange {
                    if let classic = VeloStyledPolyline.make(
                        coordinates: smoothedCoords,
                        strokeColor: VeloAmapMarkerImages.cyclingOrangeUI,
                        lineWidth: 4.0
                    ) {
                        routeOverlay = classic
                        mapView.add(classic, level: .aboveLabels)
                    }
                } else if let spec = multiPolylineSpec,
                          let multi = VeloGradientMultiPolyline.make(
                              from: spec,
                              lineWidth: 4.0,
                              isGradient: true
                          ) {
                    routeOverlay = multi
                    mapView.add(multi, level: .aboveLabels)
                }
            }

            // 起点 / 终点标注
            if let startCoord = smoothedCoords.first {
                if let existing = startAnnotation {
                    existing.coordinate = startCoord
                } else {
                    let ann = VeloAmapPointAnnotation(kind: .startDot, coordinate: startCoord)
                    startAnnotation = ann
                    mapView.addAnnotation(ann)
                }
            } else if let existing = startAnnotation {
                mapView.removeAnnotation(existing)
                startAnnotation = nil
            }

            if smoothedCoords.count >= 2, let endCoord = smoothedCoords.last {
                if let existing = endAnnotation {
                    existing.coordinate = endCoord
                } else {
                    let ann = VeloAmapPointAnnotation(kind: .finishFlag, coordinate: endCoord)
                    endAnnotation = ann
                    mapView.addAnnotation(ann)
                }
            } else if let existing = endAnnotation {
                mapView.removeAnnotation(existing)
                endAnnotation = nil
            }
        }

        func syncDynamicMarker(
            on mapView: MAMapView,
            playbackCoordinate: CLLocationCoordinate2D?,
            scrubCoordinate: CLLocationCoordinate2D?
        ) {
            if let playbackCoordinate {
                if let existingScrub = scrubAnnotation {
                    mapView.removeAnnotation(existingScrub)
                    scrubAnnotation = nil
                }
                if let existing = playbackAnnotation {
                    existing.coordinate = playbackCoordinate
                } else {
                    let ann = VeloAmapPointAnnotation(kind: .playbackDot, coordinate: playbackCoordinate)
                    playbackAnnotation = ann
                    mapView.addAnnotation(ann)
                }
            } else {
                if let existing = playbackAnnotation {
                    mapView.removeAnnotation(existing)
                    playbackAnnotation = nil
                }

                if let scrubCoordinate {
                    if let existing = scrubAnnotation {
                        existing.coordinate = scrubCoordinate
                    } else {
                        let ann = VeloAmapPointAnnotation(kind: .scrubCursorDot, coordinate: scrubCoordinate)
                        scrubAnnotation = ann
                        mapView.addAnnotation(ann)
                    }
                } else if let existing = scrubAnnotation {
                    mapView.removeAnnotation(existing)
                    scrubAnnotation = nil
                }
            }
        }

        func handleBoundsDidChange(to newSize: CGSize) {
            guard let mapView else { return }
            if let action = fitMachine.layoutBoundsDidChange(
                to: newSize,
                hasCoordinates: !latestCoordinates.isEmpty
            ) {
                switch action {
                case .fit(let animated):
                    applyRouteFit(on: mapView, animated: animated)
                }
            }
        }

        func handleMapInitComplete(on mapView: MAMapView) {
            if let action = fitMachine.mapDidFinishInit(
                boundsSize: mapView.bounds.size,
                hasCoordinates: !latestCoordinates.isEmpty
            ) {
                switch action {
                case .fit(let animated):
                    applyRouteFit(on: mapView, animated: animated)
                }
            }
        }

        func applyRouteFit(on mapView: MAMapView, animated: Bool) {
            guard RideRouteMapFitStateMachine.isValidBounds(mapView.bounds.size),
                  let mapRect = AmapMapStyleHelper.boundingMapRect(for: latestCoordinates) else {
                return
            }

            let insets = RideRouteMapGeometry.clampedEdgePadding(
                for: mapView.bounds.size,
                topInset: latestTopInset,
                bottomInset: latestBottomInset
            )
            mapView.setVisibleMapRect(mapRect, edgePadding: insets, animated: animated)
            let duration: CFTimeInterval = animated ? 0.34 : 0.0
            if latestIs3DEnabled {
                let degree: CGFloat = mapView.zoomLevel >= 16.0
                    ? AmapMapConfiguration.defaultLive3DCameraDegree
                    : AmapMapConfiguration.defaultDetail3DCameraDegree
                mapView.setCameraDegree(degree, animated: animated, duration: duration)
            } else if mapView.cameraDegree > 0.1 || mapView.rotationDegree > 0.1 {
                mapView.setCameraDegree(0, animated: animated, duration: duration)
                mapView.setRotationDegree(0, animated: animated, duration: duration)
            }
        }

        func apply3DTransition(on mapView: MAMapView, enabled: Bool) {
            if enabled {
                let degree: CGFloat = mapView.zoomLevel >= 16.0
                    ? AmapMapConfiguration.defaultLive3DCameraDegree
                    : AmapMapConfiguration.defaultDetail3DCameraDegree
                mapView.setCameraDegree(degree, animated: true, duration: 0.34)
            } else {
                mapView.setCameraDegree(0, animated: true, duration: 0.32)
                mapView.setRotationDegree(0, animated: true, duration: 0.32)
            }
        }

        // MARK: - MAMapViewDelegate（严格并发隔离）

        nonisolated func mapInitComplete(_ mapView: MAMapView!) {
            guard let mapView else { return }
            MainActor.assumeIsolated {
                self.handleMapInitComplete(on: mapView)
            }
        }

        nonisolated func mapView(_ mapView: MAMapView!, mapWillMoveByUser wasUserAction: Bool) {
            guard wasUserAction else { return }
            MainActor.assumeIsolated {
                self.fitMachine.userDidInteractWithMap()
            }
        }

        nonisolated func mapView(_ mapView: MAMapView!, mapWillZoomByUser wasUserAction: Bool) {
            guard wasUserAction else { return }
            MainActor.assumeIsolated {
                self.fitMachine.userDidInteractWithMap()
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

/// 骑行详情页全出血交互式轨迹地图视图。
struct RideRouteMapView: View {
    let trackPoints: [TrackPoint]
    let analyticsVersion: Int
    let maxHeartRate: Int
    var restingHeartRate: Int = RideSettings.default.restingHeartRate
    let colorMode: RouteColorMode
    let isSatelliteEnabled: Bool
    let is3DEnabled: Bool
    let scrubState: RideDetailScrubState
    let isLoading: Bool
    let viewportSize: CGSize
    let visibleTopInset: CGFloat
    let visibleBottomInset: CGFloat
    let refitTrigger: Int
    let playbackModel: RideRoutePlaybackModel

    @Environment(\.colorScheme) private var colorScheme

    @State private var cachedGradient: ColoredRouteGradient = .empty()
    @State private var cachedSmoothedCoords: [CLLocationCoordinate2D] = []
    @State private var cachedMultiPolylineSpec: AmapGradientPolylineSpec?
    @State private var cachedSegments: [RouteColorSegment] = []
    @State private var cachedPlaybackWaypoints: [RoutePlaybackWaypoint] = []
    @State private var lastGeometryKey: String = ""
    @State private var playbackTask: Task<Void, Never>?

    #if !canImport(MAMapKit)
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var cameraBox = MapCameraStateBox()
    #endif

    init(
        trackPoints: [TrackPoint],
        analyticsVersion: Int = 0,
        maxHeartRate: Int,
        restingHeartRate: Int = RideSettings.default.restingHeartRate,
        colorMode: RouteColorMode,
        isSatelliteEnabled: Bool,
        is3DEnabled: Bool,
        scrubState: RideDetailScrubState,
        isLoading: Bool,
        viewportSize: CGSize,
        visibleTopInset: CGFloat,
        visibleBottomInset: CGFloat,
        refitTrigger: Int,
        playbackModel: RideRoutePlaybackModel
    ) {
        self.trackPoints = trackPoints
        self.analyticsVersion = analyticsVersion
        self.maxHeartRate = maxHeartRate
        self.restingHeartRate = restingHeartRate
        self.colorMode = colorMode
        self.isSatelliteEnabled = isSatelliteEnabled
        self.is3DEnabled = is3DEnabled
        self.scrubState = scrubState
        self.isLoading = isLoading
        self.viewportSize = viewportSize
        self.visibleTopInset = visibleTopInset
        self.visibleBottomInset = visibleBottomInset
        self.refitTrigger = refitTrigger
        self.playbackModel = playbackModel
    }

    private var geometryKey: String {
        let firstTS = trackPoints.first?.timestamp.timeIntervalSince1970 ?? 0
        let lastTS = trackPoints.last?.timestamp.timeIntervalSince1970 ?? 0
        return "\(analyticsVersion)-\(trackPoints.count)-\(firstTS)-\(lastTS)"
    }

    private var gradientRebuildKey: String {
        "\(geometryKey)-\(colorMode.rawValue)-\(maxHeartRate)-\(restingHeartRate)"
    }

    var body: some View {
        ZStack(alignment: .top) {
            if isLoading || (!trackPoints.isEmpty && lastGeometryKey != geometryKey) {
                loadingPlaceholder
            } else if cachedGradient.samples.isEmpty {
                emptyPlaceholder
            } else {
                vectorRouteMap
            }

            // 顶部状态栏防撞车极轻柔渐隐遮罩（约 64pt，不拦截交互）
            topStatusBarScrim
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VeloPalette.surface)
        .onDisappear {
            stopPlayback(resetModel: true)
        }
        .task(id: gradientRebuildKey) {
            await rebuildGradientAsync()
        }
        .onChange(of: playbackModel.isPlaying) { _, newValue in
            if newValue {
                startPlayback()
            } else {
                stopPlayback(resetModel: false)
            }
        }
        #if !canImport(MAMapKit)
        .onChange(of: refitTrigger) { _, _ in
            guard !cachedSmoothedCoords.isEmpty else { return }
            fitRoute(animated: true)
        }
        .onChange(of: viewportSize) { oldSize, newSize in
            if !RideRouteMapFitStateMachine.isValidBounds(oldSize),
               RideRouteMapFitStateMachine.isValidBounds(newSize),
               !cachedSmoothedCoords.isEmpty {
                fitRoute(animated: false)
            }
        }
        .onChange(of: is3DEnabled) { _, newValue in
            apply3DCameraTransition(enabled: newValue)
        }
        #endif
    }

    // MARK: - 原生矢量地图层（真机高德 MAMultiPolyline / 模拟器 MapKit 回退）

    @ViewBuilder
    private var vectorRouteMap: some View {
        #if canImport(MAMapKit)
        AmapRideRouteMapRepresentable(
            smoothedCoords: cachedSmoothedCoords,
            multiPolylineSpec: cachedMultiPolylineSpec,
            effectiveMode: cachedGradient.effectiveMode,
            routeOverlayKey: gradientRebuildKey,
            geometryKey: geometryKey,
            colorScheme: colorScheme,
            isSatelliteEnabled: isSatelliteEnabled,
            is3DEnabled: is3DEnabled,
            playbackModel: playbackModel,
            scrubState: scrubState,
            viewportSize: viewportSize,
            visibleTopInset: visibleTopInset,
            visibleBottomInset: visibleBottomInset,
            refitTrigger: refitTrigger
        )
        #else
        SimulatorFallbackRouteMapView(
            cameraPosition: $cameraPosition,
            cameraBox: cameraBox,
            smoothedCoords: cachedSmoothedCoords,
            effectiveMode: cachedGradient.effectiveMode,
            segments: cachedSegments,
            casingStrokeColor: casingStrokeColor,
            mapStyle: currentMapStyle,
            playbackModel: playbackModel,
            scrubState: scrubState
        )
        #endif
    }

    #if !canImport(MAMapKit)
    private var casingStrokeColor: Color {
        if isSatelliteEnabled {
            return Color.black.opacity(0.42)
        }
        return colorScheme == .dark
            ? Color(white: 0.06).opacity(0.50)
            : Color.white.opacity(0.75)
    }

    private var currentMapStyle: MapStyle {
        let elevation: MapStyle.Elevation = is3DEnabled ? .realistic : .flat
        if isSatelliteEnabled {
            return .hybrid(elevation: elevation, pointsOfInterest: .excludingAll, showsTraffic: false)
        }
        return .standard(elevation: elevation, emphasis: .automatic, pointsOfInterest: .excludingAll, showsTraffic: false)
    }

    private func fitRoute(animated: Bool) {
        guard let region = RideRouteMapGeometry.fittedRegion(
            for: cachedSmoothedCoords,
            viewportSize: viewportSize,
            topInset: visibleTopInset,
            bottomInset: visibleBottomInset
        ) else {
            return
        }

        let targetPosition: MapCameraPosition
        if is3DEnabled {
            let distance = estimatedCameraDistance(for: region)
            targetPosition = .camera(
                MapCamera(
                    centerCoordinate: region.center,
                    distance: distance,
                    heading: cameraBox.lastCamera?.heading ?? 0,
                    pitch: 58
                )
            )
        } else {
            targetPosition = .region(region)
        }

        if animated {
            withAnimation(.easeInOut(duration: 0.34)) {
                cameraPosition = targetPosition
            }
        } else {
            cameraPosition = targetPosition
        }
    }

    private func apply3DCameraTransition(enabled: Bool) {
        guard !cachedSmoothedCoords.isEmpty else { return }

        if enabled {
            if let current = cameraBox.lastCamera {
                let updated = MapCamera(
                    centerCoordinate: current.centerCoordinate,
                    distance: max(350.0, current.distance * 0.92),
                    heading: current.heading,
                    pitch: 58
                )
                withAnimation(.easeInOut(duration: 0.34)) {
                    cameraPosition = .camera(updated)
                }
            } else {
                fitRoute(animated: true)
            }
        } else {
            if let current = cameraBox.lastCamera {
                let flattened = MapCamera(
                    centerCoordinate: current.centerCoordinate,
                    distance: max(400.0, current.distance * 1.05),
                    heading: 0,
                    pitch: 0
                )
                withAnimation(.easeInOut(duration: 0.32)) {
                    cameraPosition = .camera(flattened)
                }
            } else {
                fitRoute(animated: true)
            }
        }
    }

    private func estimatedCameraDistance(for region: MKCoordinateRegion) -> Double {
        let latMeters = region.span.latitudeDelta * 111_000.0
        let cosLat = max(0.2, cos(region.center.latitude * .pi / 180.0))
        let lonMeters = region.span.longitudeDelta * 111_000.0 * cosLat
        return max(480.0, max(latMeters, lonMeters) * 1.38)
    }
    #endif

    // MARK: - 顶部状态栏防撞车渐隐遮罩

    private var topStatusBarScrim: some View {
        let baseColor = colorScheme == .dark ? Color.black : Color.white
        let peakOpacity = colorScheme == .dark ? 0.65 : 0.75

        return VStack(spacing: 0) {
            LinearGradient(
                stops: [
                    .init(color: baseColor.opacity(peakOpacity), location: 0.0),
                    .init(color: baseColor.opacity(peakOpacity * 0.52), location: 0.55),
                    .init(color: baseColor.opacity(0.0), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 64)

            Spacer(minLength: 0)
        }
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }

    // MARK: - 占位状态

    private var loadingPlaceholder: some View {
        VStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("正在加载轨迹")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, max(0, visibleBottomInset - visibleTopInset) * 0.5)
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: 6) {
            Image(systemName: "map")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.secondary)
            Text("暂无轨迹数据")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, max(0, visibleBottomInset - visibleTopInset) * 0.5)
    }

    // MARK: - 梯度后台预计算

    private func rebuildGradientAsync() async {
        let currentGeometryKey = geometryKey
        let didChangeGeometry = lastGeometryKey != currentGeometryKey
        if didChangeGeometry {
            stopPlayback(resetModel: true)
        }

        if trackPoints.isEmpty {
            cachedGradient = .empty()
            cachedSmoothedCoords = []
            cachedMultiPolylineSpec = nil
            cachedSegments = []
            cachedPlaybackWaypoints = []
            lastGeometryKey = currentGeometryKey
            return
        }

        let pointsSnapshot = trackPoints
        let mode = colorMode
        let maxHR = maxHeartRate
        let restHR = restingHeartRate

        let prepared = await Task.detached(priority: .userInitiated) { () -> PreparedRouteRenderData in
            let gradient = RouteColorizer.buildGradient(
                from: pointsSnapshot,
                mode: mode,
                maxHeartRate: maxHR,
                restingHeartRate: restHR
            )
            let rawCoords = gradient.samples.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) }
            let smoothedCoords = RouteSmoothing.smooth(rawCoords)
            let multiSpec = gradient.effectiveMode == .classicOrange
                ? nil
                : AmapMapConfiguration.buildMultiPolylineGradientSpec(
                    from: gradient,
                    smoothedCoordinates: smoothedCoords,
                    maxColorAnchors: 80
                )
            let segments = gradient.effectiveMode == .classicOrange
                ? []
                : RouteColorizer.buildColorSegments(
                    from: gradient,
                    coordinates: smoothedCoords,
                    targetSegmentCount: 80
                )
            let waypoints = Self.buildPlaybackWaypoints(
                validPoints: pointsSnapshot.filter { $0.latitude.isFinite && $0.longitude.isFinite },
                samples: gradient.samples,
                smoothedCoords: smoothedCoords
            )
            return PreparedRouteRenderData(
                gradient: gradient,
                smoothedCoords: smoothedCoords,
                multiPolylineSpec: multiSpec,
                segments: segments,
                playbackWaypoints: waypoints
            )
        }.value

        guard !Task.isCancelled else { return }

        cachedGradient = prepared.gradient
        cachedSmoothedCoords = prepared.smoothedCoords
        cachedMultiPolylineSpec = prepared.multiPolylineSpec
        cachedSegments = prepared.segments
        cachedPlaybackWaypoints = prepared.playbackWaypoints

        if didChangeGeometry {
            lastGeometryKey = currentGeometryKey
            #if !canImport(MAMapKit)
            fitRoute(animated: false)
            #endif
        }
    }

    private nonisolated static func buildPlaybackWaypoints(
        validPoints: [TrackPoint],
        samples: [ColoredRouteSample],
        smoothedCoords: [CLLocationCoordinate2D]
    ) -> [RoutePlaybackWaypoint] {
        let count = min(samples.count, smoothedCoords.count)
        guard count > 0, !validPoints.isEmpty else { return [] }

        let lastSourceIndex = validPoints.count - 1
        var result: [RoutePlaybackWaypoint] = []
        result.reserveCapacity(count)

        for idx in 0..<count {
            let sourceIndex: Int
            if count == 1 {
                sourceIndex = 0
            } else {
                let rawIdx = Int((Double(idx) * Double(lastSourceIndex) / Double(count - 1)).rounded())
                sourceIndex = min(max(rawIdx, 0), lastSourceIndex)
            }
            let pt = validPoints[sourceIndex]
            let safeDist = pt.distanceFromStart.isFinite ? max(0.0, pt.distanceFromStart) : 0.0
            let safeSpeed = pt.speed.isFinite ? max(0.0, pt.speed) : 0.0
            result.append(
                RoutePlaybackWaypoint(
                    coordinate: smoothedCoords[idx],
                    distanceMeters: safeDist,
                    speedMps: safeSpeed,
                    arcFraction: samples[idx].location
                )
            )
        }
        return result
    }

    // MARK: - 60Hz 丝滑路线动态回放

    private func startPlayback() {
        stopPlayback(resetModel: false)
        guard cachedPlaybackWaypoints.count >= 2 else {
            playbackModel.stop()
            return
        }

        let waypoints = cachedPlaybackWaypoints
        let totalDistance = waypoints.last?.distanceMeters ?? 0.0
        let durationSeconds = min(max(totalDistance / 600.0, 7.0), 13.0)
        let startTime = Date()
        let model = playbackModel

        if let initial = RideRouteMapGeometry.interpolatePlayback(in: waypoints, progress: 0.0) {
            model.updateFrame(coordinate: initial.coordinate, metrics: initial.metrics)
        }

        playbackTask = Task { @MainActor in
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(startTime)
                let progress = min(1.0, max(0.0, elapsed / durationSeconds))

                if let sample = RideRouteMapGeometry.interpolatePlayback(in: waypoints, progress: progress) {
                    model.updateFrame(coordinate: sample.coordinate, metrics: sample.metrics)
                }

                if progress >= 1.0 {
                    try? await Task.sleep(for: .milliseconds(360))
                    guard !Task.isCancelled else { return }
                    model.stop()
                    playbackTask = nil
                    return
                }

                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func stopPlayback(resetModel: Bool) {
        playbackTask?.cancel()
        playbackTask = nil
        if resetModel {
            playbackModel.stop()
        }
    }
}

#if !canImport(MAMapKit)
/// 模拟器回退地图子视图：将 60Hz `playbackModel.coordinate` 观测严格隔离在此最小地图容器内。
private struct SimulatorFallbackRouteMapView: View {
    @Binding var cameraPosition: MapCameraPosition
    let cameraBox: MapCameraStateBox
    let smoothedCoords: [CLLocationCoordinate2D]
    let effectiveMode: RouteColorMode
    let segments: [RouteColorSegment]
    let casingStrokeColor: Color
    let mapStyle: MapStyle
    let playbackModel: RideRoutePlaybackModel
    let scrubState: RideDetailScrubState

    var body: some View {
        Map(position: $cameraPosition, interactionModes: [.pan, .zoom, .rotate, .pitch]) {
            if smoothedCoords.count >= 2 {
                MapPolyline(coordinates: smoothedCoords)
                    .stroke(
                        casingStrokeColor,
                        style: StrokeStyle(lineWidth: 5.2, lineCap: .round, lineJoin: .round)
                    )

                if effectiveMode == .classicOrange {
                    MapPolyline(coordinates: smoothedCoords)
                        .stroke(
                            VeloPalette.cyclingOrange,
                            style: StrokeStyle(lineWidth: 4.0, lineCap: .round, lineJoin: .round)
                        )
                } else {
                    ForEach(segments) { segment in
                        MapPolyline(coordinates: segment.coordinates)
                            .stroke(
                                segment.color.swiftUIColor,
                                style: StrokeStyle(lineWidth: 4.0, lineCap: .round, lineJoin: .round)
                            )
                    }
                }
            }

            if let startCoord = smoothedCoords.first {
                Annotation("", coordinate: startCoord, anchor: .center) {
                    Image(uiImage: VeloAmapMarkerImages.startDot)
                }
                .annotationTitles(.hidden)
            }

            if smoothedCoords.count >= 2, let endCoord = smoothedCoords.last {
                Annotation("", coordinate: endCoord, anchor: .center) {
                    Image(uiImage: VeloAmapMarkerImages.finishFlag)
                }
                .annotationTitles(.hidden)
            }

            if let playbackCoordinate = playbackModel.coordinate {
                Annotation("", coordinate: playbackCoordinate, anchor: .center) {
                    Image(uiImage: VeloAmapMarkerImages.playbackDot)
                }
                .annotationTitles(.hidden)
            } else if let cursorCoord = scrubState.coordinate {
                Annotation("", coordinate: cursorCoord, anchor: .center) {
                    Image(uiImage: VeloAmapMarkerImages.scrubCursorDot)
                }
                .annotationTitles(.hidden)
            }
        }
        .mapStyle(mapStyle)
        .mapControlVisibility(.hidden)
        .onMapCameraChange(frequency: .onEnd) { context in
            cameraBox.lastCamera = context.camera
        }
    }
}
#endif

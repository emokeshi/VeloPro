//
//  RideShareMapSnapshotService.swift
//  VeloPro
//
//  骑行海报专用零小区地址高清地图快照服务：
//  - 严格沿用 RideRouteSnapshotStore 已在线上真机验证严丝合缝的 MKMapSnapshotter 坐标规范：
//    底层 TrackPoint 保持原始 WGS-84，仅在构建 MKCoordinateRegion 与投影 mapSnapshot.point(for:)
//    时通过 ChinaCoordinateConverter.wgs84ToGcj02 执行单次显示层纠偏（绝不双次纠偏）
//  - 提供 2 种无杂乱楼盘/小区地址的高级实底：
//    1. `.satelliteNoLabels`：MKImageryMapConfiguration() 100% 零文字纯卫星航拍
//    2. `.midnightMinimal`：MKStandardMapConfiguration(.flat, .muted) + excludingAll POI + 暗黑碳黑压噪调色
//  - 内置 Mutex 保护内存 LRU 缓存并响应系统内存警告淘汰，无轨迹或离线失败时优雅返回 nil
//

import CoreGraphics
import CoreLocation
import Foundation
import MapKit
import Synchronization
import UIKit

/// 包装 `MKMapSnapshotter` 以支持 Swift 6.4 严格并发下的跨任务取消。
private nonisolated final class SendablePosterSnapshotterBox: @unchecked Sendable {
    let snapshotter: MKMapSnapshotter

    init(options: MKMapSnapshotter.Options) {
        self.snapshotter = MKMapSnapshotter(options: options)
    }

    func start() async throws -> MKMapSnapshotter.Snapshot {
        try await snapshotter.start()
    }

    func cancel() {
        snapshotter.cancel()
    }
}

/// 线程安全反注册 `NotificationCenter` 令牌。
private nonisolated final class PosterSnapshotNotificationToken: @unchecked Sendable {
    private let center: NotificationCenter
    private nonisolated(unsafe) let token: any NSObjectProtocol

    init(center: NotificationCenter, token: any NSObjectProtocol) {
        self.center = center
        self.token = token
    }

    deinit {
        center.removeObserver(token)
    }
}

/// 海报地图快照内存缓存键。
nonisolated struct RideShareMapSnapshotCacheKey: Sendable, Hashable {
    let rideID: UUID
    let updatedAtSeconds: Int64
    let style: RideShareMapSnapshotStyle
    let aspectRatio: RideShareAspectRatio
    let framing: RideShareMapFraming
    let widthPoints: Int
    let heightPoints: Int
    let scaleTenths: Int

    init(
        rideID: UUID,
        updatedAt: Date,
        style: RideShareMapSnapshotStyle,
        aspectRatio: RideShareAspectRatio,
        framing: RideShareMapFraming,
        targetSize: CGSize,
        scale: CGFloat
    ) {
        let secs = updatedAt.timeIntervalSince1970
        self.rideID = rideID
        self.updatedAtSeconds = secs.isFinite ? Int64(floor(secs)) : 0
        self.style = style
        self.aspectRatio = aspectRatio
        self.framing = framing
        self.widthPoints = max(1, Int(targetSize.width.rounded()))
        self.heightPoints = max(1, Int(targetSize.height.rounded()))
        self.scaleTenths = max(10, Int((scale * 10.0).rounded()))
    }
}

/// 由 `Mutex` 原子保护的海报地图位图内存 LRU 缓存。
private nonisolated final class PosterSnapshotMemoryCache: Sendable {
    private struct State {
        var images: [RideShareMapSnapshotCacheKey: UIImage] = [:]
        var accessOrder: [RideShareMapSnapshotCacheKey] = []
    }

    let maxEntries: Int
    private let storage = Mutex<State>(State())

    init(maxEntries: Int) {
        self.maxEntries = max(1, maxEntries)
    }

    var count: Int {
        storage.withLock { $0.images.count }
    }

    func image(forKey key: RideShareMapSnapshotCacheKey) -> UIImage? {
        storage.withLock { state in
            guard let image = state.images[key] else { return nil }
            state.accessOrder.removeAll { $0 == key }
            state.accessOrder.append(key)
            return image
        }
    }

    func insert(_ image: UIImage, forKey key: RideShareMapSnapshotCacheKey) {
        storage.withLock { state in
            state.images[key] = image
            state.accessOrder.removeAll { $0 == key }
            state.accessOrder.append(key)
            while state.accessOrder.count > maxEntries {
                let evicted = state.accessOrder.removeFirst()
                state.images[evicted] = nil
            }
        }
    }

    func removeEntries(for rideID: UUID) {
        storage.withLock { state in
            let matching = state.images.keys.filter { $0.rideID == rideID }
            for key in matching {
                state.images[key] = nil
            }
            state.accessOrder.removeAll { $0.rideID == rideID }
        }
    }

    func removeAll() {
        storage.withLock { state in
            state.images.removeAll(keepingCapacity: false)
            state.accessOrder.removeAll(keepingCapacity: false)
        }
    }
}

/// 零小区地址高清海报地图快照渲染服务。
nonisolated final class RideShareMapSnapshotService: Sendable {
    typealias SnapshotRenderer = @Sendable (
        [TrackPoint],
        RideShareMapSnapshotStyle,
        RideShareMapFraming,
        CGSize,
        CGFloat
    ) async -> UIImage?

    static let shared = RideShareMapSnapshotService()

    private let memoryCache: PosterSnapshotMemoryCache
    private let memoryWarningObserver: PosterSnapshotNotificationToken
    private let renderer: SnapshotRenderer

    init(
        notificationCenter: NotificationCenter = .default,
        maxMemoryEntries: Int = 16,
        renderer: @escaping SnapshotRenderer = RideShareMapSnapshotService.renderMapSnapshot
    ) {
        let cache = PosterSnapshotMemoryCache(maxEntries: maxMemoryEntries)
        self.memoryCache = cache
        self.renderer = renderer

        let token = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak cache] _ in
            cache?.removeAll()
        }
        self.memoryWarningObserver = PosterSnapshotNotificationToken(
            center: notificationCenter,
            token: token
        )
    }

    /// 当前内存缓存条目数（便于监控与单元测试）。
    var memoryCacheCount: Int {
        memoryCache.count
    }

    /// 清空所有海报地图快照内存缓存。
    func purgeMemoryCache() {
        memoryCache.removeAll()
    }

    /// 清除指定骑行记录的海报地图缓存。
    func removeCachedSnapshots(for rideID: UUID) {
        memoryCache.removeEntries(for: rideID)
    }

    /// 同步命中已缓存快照（零异步切换）。
    func cachedSnapshot(
        rideID: UUID,
        updatedAt: Date,
        style: RideShareMapSnapshotStyle,
        aspectRatio: RideShareAspectRatio,
        framing: RideShareMapFraming,
        targetSize: CGSize,
        scale: CGFloat = 3.0
    ) -> UIImage? {
        let key = RideShareMapSnapshotCacheKey(
            rideID: rideID,
            updatedAt: updatedAt,
            style: style,
            aspectRatio: aspectRatio,
            framing: framing,
            targetSize: targetSize,
            scale: scale
        )
        return memoryCache.image(forKey: key)
    }

    /// 获取或离屏渲染海报高清地图快照；若无有效轨迹或离线失败时返回 `nil` 触发海报矢量兜底。
    func snapshot(
        rideID: UUID,
        updatedAt: Date,
        trackPoints: [TrackPoint],
        style: RideShareMapSnapshotStyle,
        aspectRatio: RideShareAspectRatio,
        framing: RideShareMapFraming,
        targetSize: CGSize? = nil,
        scale: CGFloat = 3.0
    ) async -> UIImage? {
        let resolvedSize = targetSize ?? aspectRatio.canvasSize
        guard resolvedSize.width > 10, resolvedSize.height > 10 else {
            return nil
        }

        let validPoints = trackPoints.filter {
            $0.latitude.isFinite
                && $0.longitude.isFinite
                && abs($0.latitude) <= 90.0
                && abs($0.longitude) <= 180.0
        }
        guard validPoints.count >= 2 else {
            return nil
        }

        let safeScale = min(max(scale.isFinite ? scale : 3.0, 1.0), 3.0)
        let key = RideShareMapSnapshotCacheKey(
            rideID: rideID,
            updatedAt: updatedAt,
            style: style,
            aspectRatio: aspectRatio,
            framing: framing,
            targetSize: resolvedSize,
            scale: safeScale
        )

        if let cached = memoryCache.image(forKey: key) {
            return cached
        }

        guard !Task.isCancelled else { return nil }
        guard let rendered = await renderer(validPoints, style, framing, resolvedSize, safeScale) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }

        let prepared = rendered.preparingForDisplay() ?? rendered
        memoryCache.insert(prepared, forKey: key)
        return prepared
    }

    // MARK: - 坐标转换与安全视口计算（纯逻辑，支持单元测试）

    /// 将原始 WGS-84 轨迹单次转换为显示层 GCJ-02 坐标（境外原样返回），并按海报构图安全区计算视口区域。
    /// - 当 `bottomInsetFraction > topInsetFraction` 时，相机中心适当南移，使轨迹自然落在画布偏上视觉黄金区，不被底部文字遮挡。
    static func fittedRegion(
        for trackPoints: [TrackPoint],
        targetSize: CGSize,
        framing: RideShareMapFraming
    ) -> MKCoordinateRegion? {
        guard targetSize.width > 10, targetSize.height > 10 else {
            return nil
        }

        var minLat = Double.infinity
        var maxLat = -Double.infinity
        var minLon = Double.infinity
        var maxLon = -Double.infinity

        for point in trackPoints {
            guard point.latitude.isFinite, point.longitude.isFinite else { continue }
            let display = ChinaCoordinateConverter.wgs84ToGcj02(
                latitude: point.latitude,
                longitude: point.longitude
            )
            if display.latitude.isFinite, display.longitude.isFinite {
                minLat = min(minLat, display.latitude)
                maxLat = max(maxLat, display.latitude)
                minLon = min(minLon, display.longitude)
                maxLon = max(maxLon, display.longitude)
            }
        }

        guard minLat.isFinite, maxLat.isFinite, minLon.isFinite, maxLon.isFinite else {
            return nil
        }

        let routeCenterLat = (minLat + maxLat) * 0.5
        let routeCenterLon = (minLon + maxLon) * 0.5

        let availableVerticalFraction = max(0.25, 1.0 - framing.topInsetFraction - framing.bottomInsetFraction)
        let availableHorizontalFraction = max(0.25, 1.0 - framing.horizontalInsetFraction * 2.0)

        let rawLatSpan = max(maxLat - minLat, 0.0022)
        let rawLonSpan = max(maxLon - minLon, 0.0022)

        let cosLat = max(cos(routeCenterLat * .pi / 180.0), 0.08)
        let aspect = max(Double(targetSize.width / targetSize.height), 0.25)

        let latDeltaForHeight = rawLatSpan / availableVerticalFraction
        let lonDeltaForWidth = rawLonSpan / availableHorizontalFraction

        // 对齐快照宽高比，确保横竖方向均完全落在安全留白之内
        let effectiveLatDelta = min(
            max(latDeltaForHeight, (lonDeltaForWidth * cosLat) / aspect, 0.0038),
            120.0
        )
        let effectiveLonDelta = min(
            max(lonDeltaForWidth, (effectiveLatDelta * aspect) / cosLat, 0.0038),
            180.0
        )

        // 底部留白大于顶部时，将中心点微幅南移，使轨迹自然居中于顶部与底部文字区之间的开放区域
        let upwardShiftFraction = (framing.bottomInsetFraction - framing.topInsetFraction) * 0.5
        let shiftedCenterLat = min(max(routeCenterLat - upwardShiftFraction * effectiveLatDelta, -85.0), 85.0)

        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: shiftedCenterLat, longitude: routeCenterLon),
            span: MKCoordinateSpan(latitudeDelta: effectiveLatDelta, longitudeDelta: effectiveLonDelta)
        )
    }

    // MARK: - 默认 MKMapSnapshotter 渲染与 CoreGraphics 合成

    static func renderMapSnapshot(
        trackPoints: [TrackPoint],
        style: RideShareMapSnapshotStyle,
        framing: RideShareMapFraming,
        size: CGSize,
        scale: CGFloat
    ) async -> UIImage? {
        guard let region = fittedRegion(for: trackPoints, targetSize: size, framing: framing) else {
            return nil
        }

        let safeScale = min(max(scale, 1.0), 3.0)
        let traits = await MainActor.run {
            UITraitCollection { mutableTraits in
                mutableTraits.userInterfaceStyle = .dark
                mutableTraits.displayScale = safeScale
            }
        }

        let options = MKMapSnapshotter.Options()
        options.region = region
        options.size = size
        options.traitCollection = traits
        options.showsBuildings = false

        switch style {
        case .satelliteNoLabels:
            // 原生纯卫星影像：100% 零文字、零小区/道路/POI 标注
            options.preferredConfiguration = MKImageryMapConfiguration(elevationStyle: .flat)
        case .midnightMinimal:
            // 极简暗黑低噪路网：关闭全部 POI 与实时路况，仅保留克制路网与水系骨架
            let standardConfig = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
            standardConfig.pointOfInterestFilter = .excludingAll
            standardConfig.showsTraffic = false
            options.preferredConfiguration = standardConfig
        }

        var resolvedSnapshot: MKMapSnapshotter.Snapshot?
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            let snapshotterBox = SendablePosterSnapshotterBox(options: options)
            if let snapshot = try? await withTaskCancellationHandler(
                operation: {
                    try await snapshotterBox.start()
                },
                onCancel: {
                    snapshotterBox.cancel()
                }
            ) {
                resolvedSnapshot = snapshot
                break
            }
            if Task.isCancelled { return nil }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(300))
            }
        }

        guard !Task.isCancelled, let snapshot = resolvedSnapshot else {
            return nil
        }

        let sampled = downsamplePoints(trackPoints, maxCount: 420)
        // 单次 WGS-84 -> GCJ-02 显示层纠偏 + 轻度平滑（与 RideRouteSnapshotStore 完全一致）
        let displayCoords = sampled.map {
            ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate)
        }
        let smoothedCoords = RouteSmoothing.smooth(displayCoords)
        let projectedPoints = smoothedCoords.map { snapshot.point(for: $0) }

        return composeRouteOverlay(
            baseImage: snapshot.image,
            projectedPoints: projectedPoints,
            style: style,
            size: size,
            scale: safeScale
        )
    }

    private static func composeRouteOverlay(
        baseImage: UIImage,
        projectedPoints: [CGPoint],
        style: RideShareMapSnapshotStyle,
        size: CGSize,
        scale: CGFloat
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cg = context.cgContext
            let rect = CGRect(origin: .zero, size: size)

            // 1. 绘制高清底图
            baseImage.draw(in: rect)

            // 2. 叠加克制胶片压暗/碳黑压噪调色层，强化品牌橙轨迹与文字层次
            switch style {
            case .satelliteNoLabels:
                cg.setFillColor(
                    UIColor(red: 9.0 / 255.0, green: 11.0 / 255.0, blue: 14.0 / 255.0, alpha: 0.18).cgColor
                )
                cg.fill(rect)
            case .midnightMinimal:
                cg.setFillColor(
                    UIColor(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0, alpha: 0.44).cgColor
                )
                cg.fill(rect)
            }

            guard projectedPoints.count >= 2 else { return }

            let routePath = CGMutablePath()
            routePath.move(to: projectedPoints[0])
            for index in 1..<projectedPoints.count {
                routePath.addLine(to: projectedPoints[index])
            }

            // 3. 极细深色底描边，保障轨迹在明亮地形或公路纹理上依然锐利可读
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(5.4)
            cg.setStrokeColor(
                UIColor(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0, alpha: 0.72).cgColor
            )
            cg.addPath(routePath)
            cg.strokePath()
            cg.restoreGState()

            // 4. 锐利抗锯齿品牌骑行橙 `#FC4C02` 主轨迹线
            let brandOrange = UIColor(red: 252.0 / 255.0, green: 76.0 / 255.0, blue: 2.0 / 255.0, alpha: 1.0)
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(3.2)
            cg.setStrokeColor(brandOrange.cgColor)
            cg.addPath(routePath)
            cg.strokePath()
            cg.restoreGState()

            // 5. 极简起终点圆点（起点白环深心，终点白环橙心）
            if let startPoint = projectedPoints.first {
                drawEndpointDot(
                    in: cg,
                    center: startPoint,
                    outerRadius: 4.6,
                    innerRadius: 2.3,
                    innerColor: UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1.0)
                )
            }
            if let endPoint = projectedPoints.last {
                drawEndpointDot(
                    in: cg,
                    center: endPoint,
                    outerRadius: 5.2,
                    innerRadius: 3.0,
                    innerColor: brandOrange
                )
            }
        }
    }

    private static func drawEndpointDot(
        in cg: CGContext,
        center: CGPoint,
        outerRadius: CGFloat,
        innerRadius: CGFloat,
        innerColor: UIColor
    ) {
        cg.saveGState()
        cg.setFillColor(UIColor.white.cgColor)
        cg.fillEllipse(
            in: CGRect(
                x: center.x - outerRadius,
                y: center.y - outerRadius,
                width: outerRadius * 2,
                height: outerRadius * 2
            )
        )
        cg.setFillColor(innerColor.cgColor)
        cg.fillEllipse(
            in: CGRect(
                x: center.x - innerRadius,
                y: center.y - innerRadius,
                width: innerRadius * 2,
                height: innerRadius * 2
            )
        )
        cg.restoreGState()
    }

    private static func downsamplePoints(_ points: [TrackPoint], maxCount: Int) -> [TrackPoint] {
        guard points.count > maxCount, maxCount >= 2 else {
            return points
        }
        var result: [TrackPoint] = []
        result.reserveCapacity(maxCount)
        let lastIndex = points.count - 1
        for i in 0..<maxCount {
            let sourceIndex = Int((Double(i) * Double(lastIndex) / Double(maxCount - 1)).rounded())
            result.append(points[min(max(sourceIndex, 0), lastIndex)])
        }
        return result
    }
}

//
//  RideShareMapSnapshotService.swift
//  VeloPro
//
//  骑行海报专用零小区地址高清地图快照服务：
//  - 严格沿用 RideRouteSnapshotStore 已在线上真机验证严丝合缝的 MKMapSnapshotter 坐标规范：
//    底层 TrackPoint 保持原始 WGS-84，仅在构建 MKCoordinateRegion 与投影 mapSnapshot.point(for:)
//    时通过 ChinaCoordinateConverter.wgs84ToGcj02 执行单次显示层纠偏（绝不双次纠偏）
//  - 提供 3 种无杂乱楼盘/小区地址的高级实底（按明暗风格严格隔离缓存键）：
//    1. `.satelliteNoLabels`：MKImageryMapConfiguration() 100% 零文字纯卫星航拍
//    2. `.darkRoadNetwork`：MKStandardMapConfiguration(.flat, .muted) + excludingAll POI + 暗黑碳黑压噪调色
//    3. `.lightRoadNetwork`：MKStandardMapConfiguration(.flat, .muted) + excludingAll POI + 高调去色白纸银灰肌理
//  - 内置 Mutex 保护内存 LRU 缓存并响应系统内存警告淘汰，无轨迹或离线失败时优雅返回 nil
//

import CoreGraphics
import CoreImage
import CoreLocation
import Foundation
import MapKit
import Synchronization
import UIKit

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

    private let memoryCache: MutexLRUCache<RideShareMapSnapshotCacheKey, UIImage>
    private let memoryWarningObserver: SnapshotNotificationObserverToken
    private let renderer: SnapshotRenderer

    init(
        notificationCenter: NotificationCenter = .default,
        maxMemoryEntries: Int = 6,
        renderer: @escaping SnapshotRenderer = RideShareMapSnapshotService.renderMapSnapshot
    ) {
        let cache = MutexLRUCache<RideShareMapSnapshotCacheKey, UIImage>(maxEntries: maxMemoryEntries)
        self.memoryCache = cache
        self.renderer = renderer

        let token = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak cache] _ in
            cache?.removeAll()
        }
        self.memoryWarningObserver = SnapshotNotificationObserverToken(
            center: notificationCenter,
            token: token
        )
    }

    /// 当前内存缓存条目数（便于监控与单元测试）。
    var memoryCacheCount: Int {
        memoryCache.count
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
        return memoryCache.value(forKey: key, touchOnHit: true)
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

        if let cached = memoryCache.value(forKey: key, touchOnHit: true) {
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
        guard let box = CoordinateRegionFitter.boundingBoxForDisplay(trackPoints: trackPoints) else {
            return nil
        }

        let routeCenterLat = box.centerLatitude
        let routeCenterLon = box.centerLongitude

        let availableVerticalFraction = max(0.25, 1.0 - framing.topInsetFraction - framing.bottomInsetFraction)
        let availableHorizontalFraction = max(0.25, 1.0 - framing.horizontalInsetFraction * 2.0)

        let rawLatSpan = max(box.latSpan, 0.0022)
        let rawLonSpan = max(box.lonSpan, 0.0022)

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
        let interfaceStyle: UIUserInterfaceStyle = style == .lightRoadNetwork ? .light : .dark
        let traits = await MainActor.run {
            UITraitCollection { mutableTraits in
                mutableTraits.userInterfaceStyle = interfaceStyle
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
        case .darkRoadNetwork, .lightRoadNetwork:
            // 极简低噪路网：关闭全部 POI 与实时路况，仅保留克制路网与水系骨架
            let standardConfig = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
            standardConfig.pointOfInterestFilter = .excludingAll
            standardConfig.showsTraffic = false
            options.preferredConfiguration = standardConfig
        }

        var resolvedSnapshot: MKMapSnapshotter.Snapshot?
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            let snapshotterBox = SendableMapSnapshotterBox(options: options)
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

        let sampled = RouteUniformSampler.sample(trackPoints, maxCount: 420)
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

    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    private static func desaturateLightRoadImage(_ image: UIImage) -> UIImage {
        guard let ciImage = CIImage(image: image),
              let filter = CIFilter(name: "CIColorControls") else {
            return image
        }
        filter.setValue(ciImage, forKey: kCIInputImageKey)
        filter.setValue(0.05, forKey: kCIInputSaturationKey)
        filter.setValue(0.07, forKey: kCIInputBrightnessKey)
        filter.setValue(0.92, forKey: kCIInputContrastKey)

        guard let output = filter.outputImage,
              let cgImage = sharedCIContext.createCGImage(output, from: ciImage.extent) else {
            return image
        }
        return UIImage(cgImage: cgImage, scale: image.scale, orientation: image.imageOrientation)
    }

    private static func composeRouteOverlay(
        baseImage: UIImage,
        projectedPoints: [CGPoint],
        style: RideShareMapSnapshotStyle,
        size: CGSize,
        scale: CGFloat
    ) -> UIImage {
        let preparedBaseImage = style == .lightRoadNetwork ? desaturateLightRoadImage(baseImage) : baseImage
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cg = context.cgContext
            let rect = CGRect(origin: .zero, size: size)

            // 1. 绘制高清底图
            preparedBaseImage.draw(in: rect)

            // 2. 按风格叠加底图调色层（暗夜压噪 / 白色高调柔化）
            let casingColor: UIColor
            let routeColor: UIColor
            let startInnerColor: UIColor
            let endInnerColor: UIColor

            switch style {
            case .satelliteNoLabels:
                cg.setFillColor(
                    UIColor(red: 9.0 / 255.0, green: 11.0 / 255.0, blue: 14.0 / 255.0, alpha: 0.18).cgColor
                )
                cg.fill(rect)
                casingColor = UIColor(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0, alpha: 0.72)
                routeColor = .white
                startInnerColor = UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1.0)
                endInnerColor = UIColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)

            case .darkRoadNetwork:
                cg.setFillColor(
                    UIColor(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0, alpha: 0.44).cgColor
                )
                cg.fill(rect)
                casingColor = UIColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.78)
                routeColor = .white
                startInnerColor = UIColor(red: 28.0 / 255.0, green: 28.0 / 255.0, blue: 30.0 / 255.0, alpha: 1.0)
                endInnerColor = UIColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)

            case .lightRoadNetwork:
                // 亮白柔化遮罩：让淡雅银灰路网形成极简白纸肌理，杜绝杂色抢戏
                cg.setFillColor(UIColor(white: 1.0, alpha: 0.34).cgColor)
                cg.fill(rect)
                casingColor = UIColor(white: 1.0, alpha: 0.92)
                routeColor = UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1.0)
                startInnerColor = UIColor(red: 110.0 / 255.0, green: 110.0 / 255.0, blue: 115.0 / 255.0, alpha: 1.0)
                endInnerColor = routeColor
            }

            guard projectedPoints.count >= 2 else { return }

            let routePath = CGMutablePath()
            routePath.move(to: projectedPoints[0])
            for index in 1..<projectedPoints.count {
                routePath.addLine(to: projectedPoints[index])
            }

            // 3. 极细外描边，保障轨迹在亮暗纹理上依然锐利可读
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(5.4)
            cg.setStrokeColor(casingColor.cgColor)
            cg.addPath(routePath)
            cg.strokePath()
            cg.restoreGState()

            // 4. 锐利抗锯齿主轨迹线
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(3.2)
            cg.setStrokeColor(routeColor.cgColor)
            cg.addPath(routePath)
            cg.strokePath()
            cg.restoreGState()

            // 5. 极简起终点圆点
            if let startPoint = projectedPoints.first {
                VeloRouteBadgeRenderer.drawDot(
                    in: cg,
                    center: startPoint,
                    outerRadius: 4.6,
                    innerRadius: 2.3,
                    innerColor: startInnerColor,
                    shadow: style == .lightRoadNetwork ? (blur: 2.0, offsetY: 0.5, alpha: 0.16) : nil
                )
            }
            if let endPoint = projectedPoints.last {
                VeloRouteBadgeRenderer.drawDot(
                    in: cg,
                    center: endPoint,
                    outerRadius: 5.2,
                    innerRadius: 3.0,
                    innerColor: endInnerColor,
                    shadow: style == .lightRoadNetwork ? (blur: 2.2, offsetY: 0.5, alpha: 0.18) : nil
                )
            }
        }
    }
}

//
//  AmapMapHelpers.swift
//  VeloPro
//
//  高德 3D 地图共享 UIKit 矢量标注渲染器、外观样式工具、自定义蓝点雷达视图与视口拟合辅助。
//

import CoreGraphics
import CoreLocation
import SwiftUI
import UIKit

#if canImport(MAMapKit)
@preconcurrency import MAMapKit
#endif

// MARK: - 共享 CoreGraphics 矢量徽标绘制器（3x 离屏图标与后台快照共用，strict concurrency nonisolated）

nonisolated enum VeloRouteBadgeRenderer: Sendable {
    /// Apple Maps 经典蓝（浅色 `#007AFF` / 深色 `#0A84FF`），供高德矢量引擎与后台快照共用。
    static func routeBlueUIColor(isDarkMode: Bool) -> UIColor {
        isDarkMode
            ? UIColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 1.0)
            : UIColor(red: 0.0, green: 122.0 / 255.0, blue: 1.0, alpha: 1.0)
    }

    /// 路线柔和描边底座色（浅色白透 0.84 / 深色或卫星暗底 0.62）。
    static func routeCasingUIColor(isDarkMode: Bool, isSatellite: Bool = false) -> UIColor {
        if isDarkMode || isSatellite {
            return UIColor(white: 0.05, alpha: 0.62)
        }
        return UIColor.white.withAlphaComponent(0.84)
    }

    /// 起点圆点原生绿。
    static let startGreenUIColor = UIColor(red: 0.25, green: 0.78, blue: 0.22, alpha: 1.0)

    static func drawDot(
        in cg: CGContext,
        center: CGPoint,
        outerRadius: CGFloat,
        innerRadius: CGFloat,
        innerColor: UIColor,
        halo: (radius: CGFloat, alpha: CGFloat)? = nil,
        shadow: (blur: CGFloat, offsetY: CGFloat, alpha: CGFloat)? = nil
    ) {
        if let halo {
            let haloRect = CGRect(
                x: center.x - halo.radius,
                y: center.y - halo.radius,
                width: halo.radius * 2,
                height: halo.radius * 2
            )
            cg.setFillColor(innerColor.withAlphaComponent(halo.alpha).cgColor)
            cg.fillEllipse(in: haloRect)
        }

        let outerRect = CGRect(
            x: center.x - outerRadius,
            y: center.y - outerRadius,
            width: outerRadius * 2,
            height: outerRadius * 2
        )
        cg.saveGState()
        if let shadow {
            cg.setShadow(
                offset: CGSize(width: 0, height: shadow.offsetY),
                blur: shadow.blur,
                color: UIColor.black.withAlphaComponent(shadow.alpha).cgColor
            )
        }
        cg.setFillColor(UIColor.white.cgColor)
        cg.fillEllipse(in: outerRect)
        cg.restoreGState()

        let innerRect = CGRect(
            x: center.x - innerRadius,
            y: center.y - innerRadius,
            width: innerRadius * 2,
            height: innerRadius * 2
        )
        cg.setFillColor(innerColor.cgColor)
        cg.fillEllipse(in: innerRect)
    }

    static func drawCheckeredFinishBadge(
        in cg: CGContext,
        center: CGPoint,
        outerRadius: CGFloat,
        innerRadius: CGFloat,
        shadowBlur: CGFloat,
        shadowOffsetY: CGFloat = 1.0,
        shadowAlpha: CGFloat,
        strokeAlpha: CGFloat
    ) {
        let outerRect = CGRect(
            x: center.x - outerRadius,
            y: center.y - outerRadius,
            width: outerRadius * 2,
            height: outerRadius * 2
        )

        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: shadowOffsetY),
            blur: shadowBlur,
            color: UIColor.black.withAlphaComponent(shadowAlpha).cgColor
        )
        cg.setFillColor(UIColor.white.cgColor)
        cg.fillEllipse(in: outerRect)
        cg.restoreGState()

        let innerRect = CGRect(
            x: center.x - innerRadius,
            y: center.y - innerRadius,
            width: innerRadius * 2,
            height: innerRadius * 2
        )
        cg.saveGState()
        cg.addEllipse(in: innerRect)
        cg.clip()

        let grid = 4
        let cell = innerRect.width / CGFloat(grid)
        let darkColor = UIColor(white: 0.08, alpha: 1.0).cgColor
        let lightColor = UIColor.white.cgColor
        for row in 0..<grid {
            for col in 0..<grid {
                let isDark = (row + col).isMultiple(of: 2)
                cg.setFillColor(isDark ? darkColor : lightColor)
                cg.fill(
                    CGRect(
                        x: innerRect.minX + CGFloat(col) * cell,
                        y: innerRect.minY + CGFloat(row) * cell,
                        width: cell,
                        height: cell
                    )
                )
            }
        }
        cg.restoreGState()

        cg.saveGState()
        cg.setStrokeColor(UIColor.black.withAlphaComponent(strokeAlpha).cgColor)
        cg.setLineWidth(0.5)
        cg.strokeEllipse(in: innerRect.insetBy(dx: 0.25, dy: 0.25))
        cg.restoreGState()
    }
}

// MARK: - 统一坐标包围盒与 MKCoordinateRegion 拟合器

import MapKit

nonisolated enum CoordinateRegionFitter: Sendable {
    struct BoundingBox: Sendable {
        let minLat: Double
        let maxLat: Double
        let minLon: Double
        let maxLon: Double

        var centerLatitude: Double { (minLat + maxLat) * 0.5 }
        var centerLongitude: Double { (minLon + maxLon) * 0.5 }
        var latSpan: Double { maxLat - minLat }
        var lonSpan: Double { maxLon - minLon }
    }

    static func boundingBox(for coordinates: [CLLocationCoordinate2D]) -> BoundingBox? {
        var minLat = Double.infinity
        var maxLat = -Double.infinity
        var minLon = Double.infinity
        var maxLon = -Double.infinity

        for coord in coordinates where coord.latitude.isFinite && coord.longitude.isFinite {
            minLat = min(minLat, coord.latitude)
            maxLat = max(maxLat, coord.latitude)
            minLon = min(minLon, coord.longitude)
            maxLon = max(maxLon, coord.longitude)
        }

        guard minLat.isFinite, maxLat.isFinite, minLon.isFinite, maxLon.isFinite else {
            return nil
        }
        return BoundingBox(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
    }

    static func boundingBoxForDisplay(trackPoints: [TrackPoint]) -> BoundingBox? {
        var minLat = Double.infinity
        var maxLat = -Double.infinity
        var minLon = Double.infinity
        var maxLon = -Double.infinity

        for point in trackPoints where point.latitude.isFinite && point.longitude.isFinite {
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
        return BoundingBox(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
    }

    static func fittedRegion(
        for displayCoordinates: [CLLocationCoordinate2D],
        spanMultiplier: Double,
        minSpanDegrees: Double
    ) -> MKCoordinateRegion? {
        guard let box = boundingBox(for: displayCoordinates) else { return nil }
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: box.centerLatitude, longitude: box.centerLongitude),
            span: MKCoordinateSpan(
                latitudeDelta: max(box.latSpan * spanMultiplier, minSpanDegrees),
                longitudeDelta: max(box.lonSpan * spanMultiplier, minSpanDegrees)
            )
        )
    }
}

#if !canImport(MAMapKit)
enum VeloSimulatorMapStyleHelper {
    static func mapStyle(isSatelliteEnabled: Bool, is3DEnabled: Bool) -> MapStyle {
        let elevation: MapStyle.Elevation = is3DEnabled ? .realistic : .flat
        if isSatelliteEnabled {
            return .hybrid(elevation: elevation, pointsOfInterest: .excludingAll, showsTraffic: false)
        }
        return .standard(elevation: elevation, emphasis: .automatic, pointsOfInterest: .excludingAll, showsTraffic: false)
    }
}
#endif

// MARK: - 共享矢量标注图标缓存（3x 离屏矢量绘制）

@MainActor
enum VeloAmapMarkerImages {
    /// Apple Maps 经典蓝（浅色 `#007AFF` / 深色 `#0A84FF`）。
    static let mapRouteBlueUI = UIColor { traitCollection in
        traitCollection.userInterfaceStyle == .dark
            ? UIColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 1.0)
            : UIColor(red: 0.0, green: 122.0 / 255.0, blue: 1.0, alpha: 1.0)
    }
    static let startGreenUI = VeloRouteBadgeRenderer.startGreenUIColor
    static let destructiveRedUI = UIColor.systemRed

    static func mapRouteBlueUIColor(for colorScheme: ColorScheme) -> UIColor {
        VeloRouteBadgeRenderer.routeBlueUIColor(isDarkMode: colorScheme == .dark)
    }

    static func mapRouteCasingUIColor(for colorScheme: ColorScheme, isSatellite: Bool = false) -> UIColor {
        VeloRouteBadgeRenderer.routeCasingUIColor(isDarkMode: colorScheme == .dark, isSatellite: isSatellite)
    }

    static let startDot: UIImage = renderEndpointDot(
        canvasSize: 22,
        outerDiameter: 16,
        innerDiameter: 11.5,
        fillColor: startGreenUI
    )

    static let cropStartDot: UIImage = renderEndpointDot(
        canvasSize: 20,
        outerDiameter: 15,
        innerDiameter: 10,
        fillColor: startGreenUI
    )

    static let cropEndDot: UIImage = renderEndpointDot(
        canvasSize: 20,
        outerDiameter: 15,
        innerDiameter: 10,
        fillColor: destructiveRedUI
    )

    static let finishPreviewEndDot: UIImage = renderEndpointDot(
        canvasSize: 20,
        outerDiameter: 15,
        innerDiameter: 10,
        fillColor: mapRouteBlueUI
    )

    static let finishFlag: UIImage = renderCheckeredFinishBadge()

    static let playbackDot: UIImage = renderHaloDot(
        canvasSize: 36,
        haloDiameter: 30,
        haloAlpha: 0.24,
        outerDiameter: 19,
        innerDiameter: 12,
        fillColor: mapRouteBlueUI
    )

    static let scrubCursorDot: UIImage = renderHaloDot(
        canvasSize: 30,
        haloDiameter: 24,
        haloAlpha: 0.22,
        outerDiameter: 15,
        innerDiameter: 10,
        fillColor: mapRouteBlueUI
    )

    static let userCenterDot: UIImage = renderEndpointDot(
        canvasSize: 26,
        outerDiameter: 18,
        innerDiameter: 12,
        fillColor: mapRouteBlueUI
    )

    static let radarHeadingCone: UIImage = renderRadarHeadingCone(radius: 46, spreadDegrees: 65)

    private static func renderBadgeImage(
        canvasSize: CGFloat,
        draw: (CGContext, CGPoint) -> Void
    ) -> UIImage {
        let size = CGSize(width: canvasSize, height: canvasSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            draw(ctx.cgContext, CGPoint(x: size.width * 0.5, y: size.height * 0.5))
        }
    }

    private static func renderEndpointDot(
        canvasSize: CGFloat,
        outerDiameter: CGFloat,
        innerDiameter: CGFloat,
        fillColor: UIColor
    ) -> UIImage {
        renderBadgeImage(canvasSize: canvasSize) { cg, center in
            VeloRouteBadgeRenderer.drawDot(
                in: cg,
                center: center,
                outerRadius: outerDiameter * 0.5,
                innerRadius: innerDiameter * 0.5,
                innerColor: fillColor,
                shadow: (blur: 3.0, offsetY: 1.2, alpha: 0.26)
            )
        }
    }

    private static func renderHaloDot(
        canvasSize: CGFloat,
        haloDiameter: CGFloat,
        haloAlpha: CGFloat,
        outerDiameter: CGFloat,
        innerDiameter: CGFloat,
        fillColor: UIColor
    ) -> UIImage {
        renderBadgeImage(canvasSize: canvasSize) { cg, center in
            VeloRouteBadgeRenderer.drawDot(
                in: cg,
                center: center,
                outerRadius: outerDiameter * 0.5,
                innerRadius: innerDiameter * 0.5,
                innerColor: fillColor,
                halo: (radius: haloDiameter * 0.5, alpha: haloAlpha),
                shadow: (blur: 3.0, offsetY: 1.0, alpha: 0.28)
            )
        }
    }

    private static func renderCheckeredFinishBadge() -> UIImage {
        renderBadgeImage(canvasSize: 24) { cg, center in
            VeloRouteBadgeRenderer.drawCheckeredFinishBadge(
                in: cg,
                center: center,
                outerRadius: 9,
                innerRadius: 7,
                shadowBlur: 2.5,
                shadowOffsetY: 1.0,
                shadowAlpha: 0.28,
                strokeAlpha: 0.20
            )
        }
    }

    private static func renderRadarHeadingCone(radius: CGFloat, spreadDegrees: Double) -> UIImage {
        let diameter = radius * 2
        let size = CGSize(width: diameter, height: diameter)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let center = CGPoint(x: radius, y: radius)
            let halfSpreadRad = CGFloat(spreadDegrees * 0.5 * .pi / 180.0)
            let startAngle = -CGFloat.pi * 0.5 - halfSpreadRad
            let endAngle = -CGFloat.pi * 0.5 + halfSpreadRad

            cg.saveGState()
            cg.move(to: center)
            cg.addArc(
                center: center,
                radius: radius,
                startAngle: startAngle,
                endAngle: endAngle,
                clockwise: false
            )
            cg.closePath()
            cg.clip()

            let colors = [
                mapRouteBlueUI.withAlphaComponent(0.54).cgColor,
                mapRouteBlueUI.withAlphaComponent(0.28).cgColor,
                mapRouteBlueUI.withAlphaComponent(0.0).cgColor,
            ] as CFArray
            let locations: [CGFloat] = [0.0, 0.48, 1.0]
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: locations
            ) {
                cg.drawRadialGradient(
                    gradient,
                    startCenter: center,
                    startRadius: 4,
                    endCenter: center,
                    endRadius: radius,
                    options: []
                )
            }
            cg.restoreGState()
        }
    }
}

#if canImport(MAMapKit)

// MARK: - 高德标注与折线强类型子类

enum VeloAmapAnnotationKind: String {
    case userRadar = "velo.user.radar"
    case startDot = "velo.start.dot"
    case finishFlag = "velo.finish.flag"
    case cropStartDot = "velo.crop.start"
    case cropEndDot = "velo.crop.end"
    case finishPreviewEndDot = "velo.finish.preview.end"
    case playbackDot = "velo.playback.dot"
    case scrubCursorDot = "velo.scrub.cursor"

    var zIndex: Int {
        switch self {
        case .startDot, .cropStartDot: return 40
        case .finishFlag, .cropEndDot, .finishPreviewEndDot: return 50
        case .scrubCursorDot: return 80
        case .playbackDot: return 100
        case .userRadar: return 200
        }
    }

    @MainActor
    var badgeImage: UIImage {
        switch self {
        case .userRadar: return VeloAmapMarkerImages.userCenterDot
        case .startDot: return VeloAmapMarkerImages.startDot
        case .finishFlag: return VeloAmapMarkerImages.finishFlag
        case .cropStartDot: return VeloAmapMarkerImages.cropStartDot
        case .cropEndDot: return VeloAmapMarkerImages.cropEndDot
        case .finishPreviewEndDot: return VeloAmapMarkerImages.finishPreviewEndDot
        case .playbackDot: return VeloAmapMarkerImages.playbackDot
        case .scrubCursorDot: return VeloAmapMarkerImages.scrubCursorDot
        }
    }
}

nonisolated final class VeloAmapPointAnnotation: MAPointAnnotation {
    let kind: VeloAmapAnnotationKind

    init(kind: VeloAmapAnnotationKind, coordinate: CLLocationCoordinate2D) {
        self.kind = kind
        super.init()
        self.coordinate = coordinate
    }
}

/// Strava 同款高德地图用户蓝点 + 65° 径向渐变雷达朝向光束标注视图。
@MainActor
final class VeloUserRadarAnnotationView: MAAnnotationView {
    private let coneImageView = UIImageView(image: VeloAmapMarkerImages.radarHeadingCone)
    private let dotImageView = UIImageView(image: VeloAmapMarkerImages.userCenterDot)
    private var continuousAngleDegrees: Double?

    override init!(annotation: (any MAAnnotation)!, reuseIdentifier: String!) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        setupSubviews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupSubviews()
    }

    private func setupSubviews() {
        let size: CGFloat = 92
        bounds = CGRect(x: 0, y: 0, width: size, height: size)
        centerOffset = .zero
        canShowCallout = false
        isEnabled = false
        isUserInteractionEnabled = false
        zIndex = VeloAmapAnnotationKind.userRadar.zIndex
        backgroundColor = .clear

        coneImageView.frame = bounds
        coneImageView.contentMode = .center
        coneImageView.isHidden = true
        addSubview(coneImageView)

        let dotSize: CGFloat = 26
        dotImageView.frame = CGRect(
            x: (size - dotSize) * 0.5,
            y: (size - dotSize) * 0.5,
            width: dotSize,
            height: dotSize
        )
        dotImageView.contentMode = .center
        addSubview(dotImageView)
    }

    func updateHeading(relativeDegrees: Double?, animated: Bool) {
        guard let relativeDegrees, relativeDegrees.isFinite else {
            coneImageView.isHidden = true
            continuousAngleDegrees = nil
            return
        }

        let nextAngle = CompassHeadingTracker.nextContinuousAngle(
            from: continuousAngleDegrees,
            target: relativeDegrees
        )
        continuousAngleDegrees = nextAngle
        coneImageView.isHidden = false

        let radians = CGFloat(nextAngle * .pi / 180.0)
        let targetTransform = CGAffineTransform(rotationAngle: radians)
        if animated {
            UIView.animate(
                withDuration: 0.12,
                delay: 0,
                options: [.beginFromCurrentState, .curveLinear, .allowUserInteraction]
            ) {
                self.coneImageView.transform = targetTransform
            }
        } else {
            coneImageView.transform = targetTransform
        }
    }
}

/// 带样式属性的 `MAPolyline` 容器，便于在 `rendererForOverlay` 中精确还原线宽、虚线样式与颜色。
nonisolated final class VeloStyledPolyline: MAPolyline {
    var veloStrokeColor: UIColor = UIColor(red: 0.0, green: 122.0 / 255.0, blue: 1.0, alpha: 1.0)
    var veloLineWidth: CGFloat = 3.8
    var veloLineDashType: MALineDashType = kMALineDashTypeNone

    @MainActor
    static func make(
        coordinates: [CLLocationCoordinate2D],
        strokeColor: UIColor,
        lineWidth: CGFloat,
        lineDashType: MALineDashType = kMALineDashTypeNone
    ) -> VeloStyledPolyline? {
        var mutable = AmapMapConfiguration.deduplicateConsecutiveCoordinates(coordinates)
        guard mutable.count >= 2 else { return nil }
        guard let polyline = VeloStyledPolyline(coordinates: &mutable, count: UInt(mutable.count)) else {
            return nil
        }
        polyline.veloStrokeColor = strokeColor
        polyline.veloLineWidth = lineWidth
        polyline.veloLineDashType = lineDashType
        return polyline
    }
}

/// 带渐变颜色组的 `MAMultiPolyline` 容器，供高德原生 120Hz `MAMultiColoredPolylineRenderer` 矢量渲染。
nonisolated final class VeloGradientMultiPolyline: MAMultiPolyline {
    var veloStrokeColors: [UIColor] = []
    var veloLineWidth: CGFloat = 4.0
    var veloIsGradient: Bool = true

    @MainActor
    static func make(
        from spec: AmapGradientPolylineSpec,
        lineWidth: CGFloat = 4.0,
        isGradient: Bool = true
    ) -> VeloGradientMultiPolyline? {
        var mutableCoords = spec.coordinates
        guard mutableCoords.count >= 2 else { return nil }
        let indexes = spec.drawStyleIndexes.map { NSNumber(value: $0) }
        guard let multi = VeloGradientMultiPolyline(
            coordinates: &mutableCoords,
            count: UInt(mutableCoords.count),
            drawStyleIndexes: indexes
        ) else {
            return nil
        }
        multi.veloStrokeColors = spec.colors.map(\.uiColor)
        multi.veloLineWidth = lineWidth
        multi.veloIsGradient = isGradient
        return multi
    }
}

/// 监听真实 `layoutSubviews` 尺寸变化的高德地图容器视图（避免 SwiftUI 首次 `updateUIView` 时 `bounds == .zero` 导致相机拟合永久漏掉）。
@MainActor
final class VeloAmapLayoutObservingContainerView: UIView {
    let mapView: MAMapView
    var onBoundsSizeDidChange: ((CGSize) -> Void)?
    private var lastReportedSize: CGSize = .zero

    init(mapView: MAMapView, initialFrame: CGRect = .zero) {
        self.mapView = mapView
        super.init(frame: initialFrame)
        backgroundColor = .clear
        mapView.frame = bounds
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(mapView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if mapView.frame != bounds {
            mapView.frame = bounds
        }
        let currentSize = bounds.size
        guard currentSize.width.isFinite,
              currentSize.height.isFinite,
              currentSize.width > 20,
              currentSize.height > 20,
              currentSize != lastReportedSize else {
            return
        }
        lastReportedSize = currentSize
        onBoundsSizeDidChange?(currentSize)
    }
}

// MARK: - 共享高德地图外观、标注、渲染器与视口工具

@MainActor
enum AmapMapStyleHelper {
    static func makeConfiguredMapView(
        interactive: Bool,
        initialFrame: CGRect = .zero
    ) -> MAMapView {
        AmapMapInitializer.initializeIfNeeded()

        let mapView = MAMapView(frame: initialFrame)
        mapView.showsUserLocation = false
        mapView.isShowTraffic = false
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.isShowsIndoorMap = false
        mapView.isShowsIndoorMapControl = false
        mapView.touchPOIEnabled = false
        mapView.isShowsBuildings = true
        mapView.isShowsRoads = true
        mapView.isShowsLabels = true
        mapView.maxRenderFrame = 60
        mapView.isAllowDecreaseFrame = true
        mapView.zoomingInPivotsAroundAnchorPoint = false

        mapView.isScrollEnabled = interactive
        mapView.isZoomEnabled = interactive
        mapView.isRotateEnabled = interactive
        mapView.isRotateCameraEnabled = interactive

        return mapView
    }

    static func applyAppearance(
        to mapView: MAMapView,
        colorScheme: ColorScheme,
        isSatelliteEnabled: Bool,
        is3DEnabled: Bool
    ) {
        let desiredType: MAMapType
        if isSatelliteEnabled {
            desiredType = .satellite
        } else if colorScheme == .dark {
            desiredType = .standardNight
        } else {
            desiredType = .standard
        }

        if mapView.mapType != desiredType {
            mapView.mapType = desiredType
        }
        if mapView.isShowsBuildings != true {
            mapView.isShowsBuildings = true
        }
        if mapView.isShowTraffic {
            mapView.isShowTraffic = false
        }
        if mapView.isRotateCameraEnabled != true && mapView.isScrollEnabled {
            mapView.isRotateCameraEnabled = true
        }
        _ = is3DEnabled
    }

    static func makeOverlayRenderer(for overlay: any MAOverlay) -> MAOverlayRenderer? {
        if let multi = overlay as? VeloGradientMultiPolyline {
            let renderer = MAMultiColoredPolylineRenderer(multiPolyline: multi)
            renderer?.lineWidth = multi.veloLineWidth
            renderer?.strokeColors = multi.veloStrokeColors
            renderer?.isGradient = multi.veloIsGradient
            renderer?.lineJoinType = kMALineJoinRound
            renderer?.lineCapType = kMALineCapRound
            return renderer
        }

        if let styled = overlay as? VeloStyledPolyline {
            let renderer = MAPolylineRenderer(polyline: styled)
            renderer?.strokeColor = styled.veloStrokeColor
            renderer?.lineWidth = styled.veloLineWidth
            renderer?.lineDashType = styled.veloLineDashType
            renderer?.lineJoinType = kMALineJoinRound
            renderer?.lineCapType = kMALineCapRound
            return renderer
        }

        if let polyline = overlay as? MAPolyline {
            let renderer = MAPolylineRenderer(polyline: polyline)
            renderer?.strokeColor = VeloAmapMarkerImages.mapRouteBlueUI
            renderer?.lineWidth = 3.8
            renderer?.lineJoinType = kMALineJoinRound
            renderer?.lineCapType = kMALineCapRound
            return renderer
        }

        return nil
    }

    static func makeBadgeAnnotationView(
        on mapView: MAMapView,
        for annotation: VeloAmapPointAnnotation
    ) -> MAAnnotationView {
        let reuseID = annotation.kind.rawValue
        let view: MAAnnotationView
        if let dequeued = mapView.dequeueReusableAnnotationView(withIdentifier: reuseID) {
            view = dequeued
            view.annotation = annotation
        } else {
            view = MAAnnotationView(annotation: annotation, reuseIdentifier: reuseID)
        }
        view.image = annotation.kind.badgeImage
        view.centerOffset = .zero
        view.canShowCallout = false
        view.isEnabled = false
        view.isUserInteractionEnabled = false
        view.zIndex = annotation.kind.zIndex
        return view
    }

    static func boundingMapRect(for coordinates: [CLLocationCoordinate2D]) -> MAMapRect? {
        let valid = coordinates.filter {
            $0.latitude.isFinite && $0.longitude.isFinite &&
            abs($0.latitude) <= 90.0 && abs($0.longitude) <= 180.0
        }
        guard !valid.isEmpty else { return nil }

        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity
        var minLat = Double.infinity
        var maxLat = -Double.infinity

        for coord in valid {
            let pt = MAMapPointForCoordinate(coord)
            guard pt.x.isFinite, pt.y.isFinite else { continue }
            minX = min(minX, pt.x)
            minY = min(minY, pt.y)
            maxX = max(maxX, pt.x)
            maxY = max(maxY, pt.y)
            minLat = min(minLat, coord.latitude)
            maxLat = max(maxLat, coord.latitude)
        }

        guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else {
            return nil
        }

        let rawMidLat = (minLat.isFinite && maxLat.isFinite) ? (minLat + maxLat) * 0.5 : (valid.first?.latitude ?? 31.5)
        let clampedMidLat = min(max(rawMidLat, -85.0), 85.0)
        let pointsPerMeter = MAMapPointsPerMeterAtLatitude(clampedMidLat)
        let safePointsPerMeter = (pointsPerMeter.isFinite && pointsPerMeter > 0) ? pointsPerMeter : 10.0
        let minExtentPoints = 320.0 * safePointsPerMeter
        var width = maxX - minX
        var height = maxY - minY
        var originX = minX
        var originY = minY

        if width < minExtentPoints {
            let delta = (minExtentPoints - width) * 0.5
            originX -= delta
            width = minExtentPoints
        }
        if height < minExtentPoints {
            let delta = (minExtentPoints - height) * 0.5
            originY -= delta
            height = minExtentPoints
        }

        return MAMapRect(
            origin: MAMapPoint(x: originX, y: originY),
            size: MAMapSize(width: width, height: height)
        )
    }

    static func teardown(mapView: MAMapView) {
        mapView.delegate = nil
        mapView.showsUserLocation = false
        if let overlays = mapView.overlays, !overlays.isEmpty {
            mapView.removeOverlays(overlays)
        }
        if let annotations = mapView.annotations, !annotations.isEmpty {
            mapView.removeAnnotations(annotations)
        }
    }

    static func upsertPointAnnotation(
        _ slot: inout VeloAmapPointAnnotation?,
        kind: VeloAmapAnnotationKind,
        coordinate: CLLocationCoordinate2D?,
        on mapView: MAMapView
    ) {
        if let coordinate {
            if let existing = slot {
                existing.coordinate = coordinate
            } else {
                let ann = VeloAmapPointAnnotation(kind: kind, coordinate: coordinate)
                slot = ann
                mapView.addAnnotation(ann)
            }
        } else if let existing = slot {
            mapView.removeAnnotation(existing)
            slot = nil
        }
    }

    static func removeAnnotation(
        _ slot: inout VeloAmapPointAnnotation?,
        on mapView: MAMapView
    ) {
        if let existing = slot {
            mapView.removeAnnotation(existing)
            slot = nil
        }
    }

    static func upsertStyledPolyline(
        _ slot: inout VeloStyledPolyline?,
        coordinates: ArraySlice<CLLocationCoordinate2D>,
        strokeColor: UIColor,
        lineWidth: CGFloat,
        lineDashType: MALineDashType = kMALineDashTypeNone,
        insertBelow sibling: (any MAOverlay)? = nil,
        on mapView: MAMapView
    ) {
        guard coordinates.count >= 2 else {
            if let existing = slot {
                mapView.remove(existing)
                slot = nil
            }
            return
        }
        var buffer = Array(coordinates)
        if let existing = slot {
            existing.setPolylineWithCoordinates(&buffer, count: buffer.count)
            return
        }
        if let created = VeloStyledPolyline.make(
            coordinates: buffer,
            strokeColor: strokeColor,
            lineWidth: lineWidth,
            lineDashType: lineDashType
        ) {
            slot = created
            if let sibling {
                mapView.insert(created, below: sibling)
            } else {
                mapView.add(created, level: .aboveLabels)
            }
        }
    }

    static func removeOverlay<Overlay: MAOverlay>(
        _ slot: inout Overlay?,
        on mapView: MAMapView
    ) {
        if let existing = slot {
            mapView.remove(existing)
            slot = nil
        }
    }

    static func removeAnyOverlay(
        _ slot: inout (any MAOverlay)?,
        on mapView: MAMapView
    ) {
        if let existing = slot {
            mapView.remove(existing)
            slot = nil
        }
    }

    static func fitMapRectWhenReady(
        on mapView: MAMapView,
        coordinates: [CLLocationCoordinate2D],
        edgePadding: @escaping (CGSize) -> UIEdgeInsets,
        animated: Bool,
        onStateChange: @escaping @MainActor (_ didFit: Bool) -> Void
    ) {
        guard let mapRect = boundingMapRect(for: coordinates) else { return }

        let apply: @MainActor (MAMapView) -> Void = { view in
            guard view.bounds.width > 20, view.bounds.height > 20 else {
                onStateChange(false)
                return
            }
            onStateChange(true)
            view.setVisibleMapRect(
                mapRect,
                edgePadding: edgePadding(view.bounds.size),
                animated: animated
            )
        }

        if mapView.bounds.width > 20, mapView.bounds.height > 20 {
            apply(mapView)
        } else {
            onStateChange(false)
            DispatchQueue.main.async { [weak mapView] in
                guard let mapView else { return }
                apply(mapView)
            }
        }
    }
}

/// 高德地图共享 `MAMapViewDelegate` 基座：
/// - 统一 `rendererFor overlay` 与默认矢量徽标标注分发，消除各视图重复样板；
/// - 统一监听前后台生命周期通知，在 App 退入后台时自动置位 `mapView.renderringDisabled = true` 停止 OpenGL 后台绘制（防止后台 GPU 强杀），
///   回前台时按外部遮挡/隐藏语义恢复渲染状态。
@MainActor
class VeloAmapBaseCoordinator: NSObject, MAMapViewDelegate {
    private weak var lifecycleMapView: MAMapView?
    private var isAppInBackground = false
    private var isExternallyRenderingPaused = false
    private nonisolated(unsafe) var lifecycleObserverTokens: [NSObjectProtocol] = []

    deinit {
        for token in lifecycleObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func attachLifecycleMapView(_ mapView: MAMapView) {
        lifecycleMapView = mapView
        isAppInBackground = UIApplication.shared.applicationState == .background
        installLifecycleObserversIfNeeded()
        applyEffectiveRenderingPaused()
    }

    func setExternalRenderingPaused(_ paused: Bool) {
        isExternallyRenderingPaused = paused
        applyEffectiveRenderingPaused()
    }

    func detachLifecycleMapView() {
        lifecycleMapView = nil
        for token in lifecycleObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        lifecycleObserverTokens.removeAll()
    }

    private func installLifecycleObserversIfNeeded() {
        guard lifecycleObserverTokens.isEmpty else { return }
        let center = NotificationCenter.default
        let bgToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAppInBackground = true
                self.applyEffectiveRenderingPaused()
            }
        }
        let fgToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAppInBackground = false
                self.applyEffectiveRenderingPaused()
            }
        }
        lifecycleObserverTokens = [bgToken, fgToken]
    }

    private func applyEffectiveRenderingPaused() {
        guard let mapView = lifecycleMapView else { return }
        let shouldDisable = isAppInBackground || isExternallyRenderingPaused
        if mapView.renderringDisabled != shouldDisable {
            mapView.renderringDisabled = shouldDisable
        }
    }

    nonisolated func mapView(_ mapView: MAMapView!, rendererFor overlay: (any MAOverlay)!) -> MAOverlayRenderer! {
        guard let overlay else { return nil }
        return MainActor.assumeIsolated {
            AmapMapStyleHelper.makeOverlayRenderer(for: overlay)
        }
    }

    @MainActor
    func badgeAnnotationView(on mapView: MAMapView, for annotation: VeloAmapPointAnnotation) -> MAAnnotationView? {
        AmapMapStyleHelper.makeBadgeAnnotationView(on: mapView, for: annotation)
    }

    nonisolated func mapView(_ mapView: MAMapView!, viewFor annotation: (any MAAnnotation)!) -> MAAnnotationView! {
        guard let mapView, let veloAnnotation = annotation as? VeloAmapPointAnnotation else {
            return nil
        }
        return MainActor.assumeIsolated {
            self.badgeAnnotationView(on: mapView, for: veloAnnotation)
        }
    }
}
#endif

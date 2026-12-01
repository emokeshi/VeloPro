//
//  AmapMapHelpers.swift
//  VeloPro
//
//  高德 3D 地图共享 UIKit 矢量标注渲染器、外观样式工具、自定义蓝点雷达视图与视口拟合辅助。
//  严格遵循 Swift 6.4 并发安全、零 Emoji、骑行橙 #FC4C02 唯一品牌色规范。
//

import CoreGraphics
import CoreLocation
import SwiftUI
import UIKit

#if canImport(MAMapKit)
@preconcurrency import MAMapKit
#endif

// MARK: - 共享矢量标注图标缓存（零 Emoji，3x 高清离屏矢量绘制）

@MainActor
enum VeloAmapMarkerImages {
    static let cyclingOrangeUI = UIColor(red: 252.0 / 255.0, green: 76.0 / 255.0, blue: 2.0 / 255.0, alpha: 1.0)
    static let stravaBlueUI = UIColor(red: 10.0 / 255.0, green: 102.0 / 255.0, blue: 1.0, alpha: 1.0)
    static let startGreenUI = UIColor(red: 0.25, green: 0.78, blue: 0.22, alpha: 1.0)
    static let destructiveRedUI = UIColor.systemRed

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
        fillColor: cyclingOrangeUI
    )

    static let finishFlag: UIImage = renderCheckeredFinishBadge()

    static let playbackDot: UIImage = renderHaloDot(
        canvasSize: 36,
        haloDiameter: 30,
        haloAlpha: 0.24,
        outerDiameter: 19,
        innerDiameter: 12,
        fillColor: cyclingOrangeUI
    )

    static let scrubCursorDot: UIImage = renderHaloDot(
        canvasSize: 30,
        haloDiameter: 24,
        haloAlpha: 0.22,
        outerDiameter: 15,
        innerDiameter: 10,
        fillColor: cyclingOrangeUI
    )

    static let userCenterDot: UIImage = renderEndpointDot(
        canvasSize: 26,
        outerDiameter: 18,
        innerDiameter: 12,
        fillColor: stravaBlueUI
    )

    static let radarHeadingCone: UIImage = renderRadarHeadingCone(radius: 46, spreadDegrees: 65)

    private static func renderEndpointDot(
        canvasSize: CGFloat,
        outerDiameter: CGFloat,
        innerDiameter: CGFloat,
        fillColor: UIColor
    ) -> UIImage {
        let size = CGSize(width: canvasSize, height: canvasSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let outerRect = CGRect(
                x: center.x - outerDiameter * 0.5,
                y: center.y - outerDiameter * 0.5,
                width: outerDiameter,
                height: outerDiameter
            )

            cg.saveGState()
            cg.setShadow(
                offset: CGSize(width: 0, height: 1.2),
                blur: 3.0,
                color: UIColor.black.withAlphaComponent(0.26).cgColor
            )
            cg.setFillColor(UIColor.white.cgColor)
            cg.fillEllipse(in: outerRect)
            cg.restoreGState()

            let innerRect = CGRect(
                x: center.x - innerDiameter * 0.5,
                y: center.y - innerDiameter * 0.5,
                width: innerDiameter,
                height: innerDiameter
            )
            cg.setFillColor(fillColor.cgColor)
            cg.fillEllipse(in: innerRect)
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
        let size = CGSize(width: canvasSize, height: canvasSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)

            let haloRect = CGRect(
                x: center.x - haloDiameter * 0.5,
                y: center.y - haloDiameter * 0.5,
                width: haloDiameter,
                height: haloDiameter
            )
            cg.setFillColor(fillColor.withAlphaComponent(haloAlpha).cgColor)
            cg.fillEllipse(in: haloRect)

            let outerRect = CGRect(
                x: center.x - outerDiameter * 0.5,
                y: center.y - outerDiameter * 0.5,
                width: outerDiameter,
                height: outerDiameter
            )
            cg.saveGState()
            cg.setShadow(
                offset: CGSize(width: 0, height: 1.0),
                blur: 3.0,
                color: UIColor.black.withAlphaComponent(0.28).cgColor
            )
            cg.setFillColor(UIColor.white.cgColor)
            cg.fillEllipse(in: outerRect)
            cg.restoreGState()

            let innerRect = CGRect(
                x: center.x - innerDiameter * 0.5,
                y: center.y - innerDiameter * 0.5,
                width: innerDiameter,
                height: innerDiameter
            )
            cg.setFillColor(fillColor.cgColor)
            cg.fillEllipse(in: innerRect)
        }
    }

    private static func renderCheckeredFinishBadge() -> UIImage {
        let size = CGSize(width: 24, height: 24)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let outerRect = CGRect(x: center.x - 9, y: center.y - 9, width: 18, height: 18)

            cg.saveGState()
            cg.setShadow(
                offset: CGSize(width: 0, height: 1.0),
                blur: 2.5,
                color: UIColor.black.withAlphaComponent(0.28).cgColor
            )
            cg.setFillColor(UIColor.white.cgColor)
            cg.fillEllipse(in: outerRect)
            cg.restoreGState()

            let innerRect = CGRect(x: center.x - 7, y: center.y - 7, width: 14, height: 14)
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
                    let cellRect = CGRect(
                        x: innerRect.minX + CGFloat(col) * cell,
                        y: innerRect.minY + CGFloat(row) * cell,
                        width: cell,
                        height: cell
                    )
                    cg.fill(cellRect)
                }
            }
            cg.restoreGState()

            cg.setStrokeColor(UIColor.black.withAlphaComponent(0.20).cgColor)
            cg.setLineWidth(0.5)
            cg.strokeEllipse(in: innerRect.insetBy(dx: 0.25, dy: 0.25))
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
                stravaBlueUI.withAlphaComponent(0.56).cgColor,
                stravaBlueUI.withAlphaComponent(0.30).cgColor,
                stravaBlueUI.withAlphaComponent(0.0).cgColor,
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

/// 带样式属性的 `MAPolyline` 容器，便于在 `rendererForOverlay` 中精确还原线宽与颜色。
nonisolated final class VeloStyledPolyline: MAPolyline {
    var veloStrokeColor: UIColor = UIColor(red: 252.0 / 255.0, green: 76.0 / 255.0, blue: 2.0 / 255.0, alpha: 1.0)
    var veloLineWidth: CGFloat = 3.8

    @MainActor
    static func make(
        coordinates: [CLLocationCoordinate2D],
        strokeColor: UIColor,
        lineWidth: CGFloat
    ) -> VeloStyledPolyline? {
        var mutable = AmapMapConfiguration.deduplicateConsecutiveCoordinates(coordinates)
        guard mutable.count >= 2 else { return nil }
        guard let polyline = VeloStyledPolyline(coordinates: &mutable, count: UInt(mutable.count)) else {
            return nil
        }
        polyline.veloStrokeColor = strokeColor
        polyline.veloLineWidth = lineWidth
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
            renderer?.lineJoinType = kMALineJoinRound
            renderer?.lineCapType = kMALineCapRound
            return renderer
        }

        if let polyline = overlay as? MAPolyline {
            let renderer = MAPolylineRenderer(polyline: polyline)
            renderer?.strokeColor = VeloAmapMarkerImages.cyclingOrangeUI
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
}
#endif

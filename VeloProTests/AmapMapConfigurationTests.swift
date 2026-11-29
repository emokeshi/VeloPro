//
//  AmapMapConfigurationTests.swift
//  VeloProTests
//
//  验证高德 3D 地图纯逻辑配置：屏锚居中偏移、连续重复点去重、原生多彩渐变折线索引构建与初始化幂等性。
//

import CoreGraphics
import CoreLocation
import Foundation
import Testing
@testable import VeloPro

@Suite("高德 3D 地图配置与渐变折线构建")
struct AmapMapConfigurationTests {

    @Test("screenAnchorY 随底部悬浮面板高度将蓝点居中于可视带正中")
    func screenAnchorCentersRiderAboveFloatingCard() {
        let anchor = AmapMapConfiguration.screenAnchorY(
            viewportHeight: 874,
            topInset: 64,
            bottomInset: 260
        )
        // 可视区 [64, 614]，中点 339 / 874 ≈ 0.388
        #expect(abs(anchor - (339.0 / 874.0)) < 0.005)

        // 异常极小视口回退至 0.5
        #expect(AmapMapConfiguration.screenAnchorY(viewportHeight: 0, topInset: 64, bottomInset: 260) == 0.5)
    }

    @Test("跟随态缩放解析兼顾街道级默认比例与 3D 最低 16.0 级要求")
    func resolvedFollowZoomRespectsDefaultAnd3DFloor() {
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: nil, is3DEnabled: false, useDefaultZoom: true) == 16.2)
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: nil, is3DEnabled: true, useDefaultZoom: true) == 16.6)
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: 15.2, is3DEnabled: false, useDefaultZoom: false) == 15.2)
        // 3D 模式低于 16 级会自动抬升到 16.0 以保证 50° 俯仰生效
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: 15.2, is3DEnabled: true, useDefaultZoom: false) == 16.0)
        // 超出街道跟随范围时恢复默认缩放
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: 10.0, is3DEnabled: false, useDefaultZoom: false) == 16.2)
    }

    @Test("deduplicateConsecutiveCoordinates 去除连续重复点与非法坐标")
    func deduplicatesConsecutiveAndInvalidCoordinates() {
        let c1 = CLLocationCoordinate2D(latitude: 31.5500, longitude: 120.2600)
        let c2 = CLLocationCoordinate2D(latitude: 31.5500, longitude: 120.2600)
        let invalid = CLLocationCoordinate2D(latitude: .nan, longitude: 120.2610)
        let c3 = CLLocationCoordinate2D(latitude: 31.5520, longitude: 120.2620)
        let c4 = CLLocationCoordinate2D(latitude: 31.5500, longitude: 120.2600) // 非连续重复应保留

        let result = AmapMapConfiguration.deduplicateConsecutiveCoordinates([c1, c2, invalid, c3, c4])
        #expect(result.count == 3)
        #expect(result[0].latitude == c1.latitude)
        #expect(result[1].latitude == c3.latitude)
        #expect(result[2].latitude == c4.latitude)
    }

    @Test("buildMultiPolylineGradientSpec 生成严格递增索引且自动去重并封顶锚点数")
    func buildsValidMultiPolylineGradientSpec() {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        var points: [TrackPoint] = []
        for idx in 0..<240 {
            let progress = Double(idx) / 240.0
            points.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(idx) * 2),
                    latitude: 31.540 + progress * 0.03,
                    longitude: 120.260 + progress * 0.04,
                    altitude: 15,
                    horizontalAccuracy: 5,
                    speed: 4.0 + progress * 8.0
                )
            )
            // 穿插连续重复点验证自动去重
            if idx % 30 == 0 {
                points.append(points.last!)
            }
        }

        let gradient = RouteColorizer.buildGradient(from: points, mode: .speed)
        let gcjCoords = gradient.samples.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) }
        let spec = AmapMapConfiguration.buildMultiPolylineGradientSpec(
            from: gradient,
            smoothedCoordinates: gcjCoords,
            maxColorAnchors: 60
        )

        #expect(spec != nil)
        guard let spec else { return }
        #expect(spec.coordinates.count >= 200)
        #expect(spec.drawStyleIndexes.count == spec.colors.count)
        #expect(spec.drawStyleIndexes.count <= 61)
        #expect(spec.drawStyleIndexes.first == 1)
        #expect(spec.drawStyleIndexes.last == spec.coordinates.count - 1)

        // 索引严格单调递增
        for idx in 1..<spec.drawStyleIndexes.count {
            #expect(spec.drawStyleIndexes[idx] > spec.drawStyleIndexes[idx - 1])
        }
    }

    @Test("航向角度归一化与高德初始化器幂等")
    @MainActor
    func rotationNormalizationAndInitializerIdempotency() {
        #expect(AmapMapConfiguration.normalizedRotationDegree(-15) == 345)
        #expect(AmapMapConfiguration.normalizedRotationDegree(370) == 10)
        #expect(AmapMapConfiguration.normalizedRotationDegree(.nan) == 0)
        #expect(AmapMapConfiguration.apiKey == "YOUR_AMAP_API_KEY")

        AmapMapInitializer.initializeIfNeeded()
        AmapMapInitializer.initializeIfNeeded()
        #expect(AmapMapInitializer.isInitialized)
    }
}

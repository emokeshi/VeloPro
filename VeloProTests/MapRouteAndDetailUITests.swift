//
//  MapRouteAndDetailUITests.swift
//  VeloProTests
//
//  地图纠偏、路线着色与平滑、高德 3D 配置、地名隐私、详情页手势状态机与内存性能测试套件：
//  - ChinaCoordinateConverter WGS-84 → GCJ-02 显示层纠偏与境外/非法坐标保护
//  - RouteColorizer 5%~95% 分位鲁棒着色、HRR 心率着色与回退、classicOrange、buildColorSegments
//  - RouteSmoothing 轻度平滑与 IncrementalDisplayRouteBuffer 增量纠偏抽稀
//  - AmapMapConfiguration 屏锚/缩放/去重/多彩折线/初始化幂等与 LiveMapCameraController 防脱跟
//  - ForegroundStandbyLocationPolicy 待命定位门槛、RideSpeedDisplayMode 与 ChartScrubCalloutLayout
//  - RideLocationResolver 地名隐私清洗、RideRouteMapGeometry 视口居中/回放/边缘夹逼
//  - RideDetailSheetStateMachine / RideRouteMapFitStateMachine / RideDetailTitleEditGuard 防卡死防误触
//  - RideIdleTimerPolicy / CompassHeadingTracker / RideRoutePlaybackModel / RideFinishRoutePreviewBuilder / RideRouteSnapshotStore
//

import CoreGraphics
import CoreLocation
import Foundation
import MapKit
import Observation
import Synchronization
import Testing
import UIKit
@testable import VeloPro

private actor FailingTrackStore: TrackFileStoreProtocol {
    enum StubError: Error { case unavailable }

    nonisolated func relativePath(for rideID: UUID) -> String { "Tracks/\(rideID.uuidString).json" }
    nonisolated func resolveFileURL(relativePath: String) throws -> URL { throw StubError.unavailable }
    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String { throw StubError.unavailable }
    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] { throw StubError.unavailable }
    func deleteTrackFile(relativePath: String) async throws {}
}

@Suite("地图纠偏、路线着色平滑、详情手势状态机与内存性能")
struct MapRouteAndDetailUITests {
    private let baseDate = Date(timeIntervalSince1970: 1_764_300_000)

    private func makePoint(
        second: TimeInterval,
        latOffset: Double = 0.0,
        lonOffset: Double = 0.0,
        speed: Double = 8.0,
        heartRate: Int? = nil
    ) -> TrackPoint {
        TrackPoint(
            timestamp: baseDate.addingTimeInterval(second),
            latitude: 31.2304 + latOffset,
            longitude: 121.4737 + lonOffset,
            altitude: 25.0,
            horizontalAccuracy: 5.0,
            speed: speed,
            heartRate: heartRate,
            estimatedPower: 180.0,
            grade: 0.0,
            distanceFromStart: second * max(0.0, speed)
        )
    }

    private static func makeTinyImage() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).image { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    // MARK: - 1. WGS-84 → GCJ-02 坐标系纠偏

    @Test("WGS-84 → GCJ-02 境内纠偏生效，境外坐标与非有限值原样返回")
    func chinaCoordinateConverterMainlandOverseasAndNonFinite() {
        for coord in [
            CLLocationCoordinate2D(latitude: 31.2304, longitude: 121.4737),
            CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)
        ] {
            #expect(ChinaCoordinateConverter.isInChinaMainland(latitude: coord.latitude, longitude: coord.longitude))
            let gcj = ChinaCoordinateConverter.wgs84ToGcj02(coord)
            let shift = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                .distance(from: CLLocation(latitude: gcj.latitude, longitude: gcj.longitude))
            #expect(shift > 100.0 && shift < 800.0)
        }

        for overseas in [
            CLLocationCoordinate2D(latitude: 35.6762, longitude: 139.6503),
            CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)
        ] {
            #expect(!ChinaCoordinateConverter.isInChinaMainland(latitude: overseas.latitude, longitude: overseas.longitude))
            let converted = ChinaCoordinateConverter.wgs84ToGcj02(overseas)
            #expect(converted.latitude == overseas.latitude && converted.longitude == overseas.longitude)
        }

        let invalid = ChinaCoordinateConverter.wgs84ToGcj02(latitude: .nan, longitude: 121.4737)
        #expect(invalid.latitude.isNaN && invalid.longitude == 121.4737)
        #expect(!ChinaCoordinateConverter.isInChinaMainland(latitude: .infinity, longitude: 121.4737))
    }

    // MARK: - 2. 路线着色、平滑与增量显示缓冲

    @Test("RouteColorizer 5%~95% 分位鲁棒归一化、色阶亮度单调递减、零速浅色与 classicOrange")
    func routeColorizerQuantilesMonotonicityZeroSpeedAndClassicOrange() {
        // 1. 抗单点极速毛刺
        var speeds: [Double] = (0..<30).map { 4.0 + (Double($0) / 29.0) * 6.0 }
        speeds.append(45.0)
        let normalized = RouteColorizer.normalizeSpeeds(speeds)
        #expect(normalized[0] <= 0.05 && normalized[29] >= 0.90 && normalized[30] == 1.0)

        // 2. 匀速无 NaN
        let constant = RouteColorizer.normalizeSpeeds(Array(repeating: 8.5, count: 20))
        #expect(constant.allSatisfy { $0.isFinite && abs($0 - 0.5) < 1e-6 })

        // 3. 亮度随速度严格单调递减
        var prevLum = Double.infinity
        for i in 0...20 {
            let lum = RouteColorizer.color(forNormalized: Double(i) / 20.0, mode: .speed).relativeLuminance
            #expect(lum < prevLum)
            prevLum = lum
        }

        // 4. 加速轨迹高速段更深
        let accelPoints = (0..<40).map { makePoint(second: Double($0), latOffset: Double($0) * 0.0001, speed: 3.0 + Double($0) * 0.25) }
        let accelGrad = RouteColorizer.buildGradient(from: accelPoints, mode: .speed)
        #expect(accelGrad.effectiveMode == .speed)
        #expect(accelGrad.samples.first!.color.relativeLuminance > accelGrad.samples[20].color.relativeLuminance)
        #expect(accelGrad.samples[20].color.relativeLuminance > accelGrad.samples.last!.color.relativeLuminance)

        // 5. 全 0 / 极低速轨迹映射为清浅低速色，绝不涂成深红
        let zeroPoints = (0..<20).map { makePoint(second: Double($0), latOffset: Double($0) * 0.0001, speed: 0.0) }
        let zeroGrad = RouteColorizer.buildGradient(from: zeroPoints, mode: .speed)
        #expect(zeroGrad.samples.allSatisfy { $0.normalizedIntensity <= 0.20 && $0.color.relativeLuminance > 0.70 && $0.color.red < 0.70 })

        // 6. classicOrange 经典单色模式
        let classic = RouteColorizer.buildGradient(from: Array(accelPoints.prefix(2)), mode: .classicOrange)
        #expect(classic.effectiveMode == .classicOrange)
        #expect(classic.samples.allSatisfy { $0.color == RouteColorizer.classicOrangeRGBA })
    }

    @Test("RouteColorizer 心率 HRR 单调着色、短暂断流插值、无心率回退速度与分段/边界校验")
    func routeColorizerHeartRateInterpolationFallbackSegmentsAndBounds() {
        // 1. HRR 五区单调升温且不同 maxHR 体现相对强度
        var prevNorm = -1.0
        var prevLum = Double.infinity
        for hr in [125, 144, 158, 170, 182] {
            let norm = RouteColorizer.normalizeHeartRate(Double(hr), maxHeartRate: 190, restingHeartRate: 60)
            let lum = RouteColorizer.color(forNormalized: norm, mode: .heartRate).relativeLuminance
            #expect(norm > prevNorm && lum < prevLum)
            prevNorm = norm
            prevLum = lum
        }
        #expect(RouteColorizer.normalizeHeartRate(150, maxHeartRate: 165) > RouteColorizer.normalizeHeartRate(150, maxHeartRate: 205))

        // 2. 短暂断流插值
        let dropoutPoints = [
            makePoint(second: 0, latOffset: 0.0000, speed: 8, heartRate: 120),
            makePoint(second: 1, latOffset: 0.0001, speed: 8, heartRate: nil),
            makePoint(second: 2, latOffset: 0.0002, speed: 8, heartRate: nil),
            makePoint(second: 3, latOffset: 0.0003, speed: 8, heartRate: 180)
        ]
        let hrGrad = RouteColorizer.buildGradient(from: dropoutPoints, mode: .heartRate, maxHeartRate: 190)
        #expect(hrGrad.hasHeartRateData && hrGrad.effectiveMode == .heartRate)
        #expect(hrGrad.samples[1].normalizedIntensity > hrGrad.samples[0].normalizedIntensity)
        #expect(hrGrad.samples[2].normalizedIntensity > hrGrad.samples[1].normalizedIntensity)
        #expect(hrGrad.samples[3].normalizedIntensity > hrGrad.samples[2].normalizedIntensity)

        // 3. 无心率或全 0 心率优雅回退速度模式
        let noHR = (0..<15).map { makePoint(second: Double($0), latOffset: Double($0) * 0.0001, speed: 4.0 + Double($0) * 0.5, heartRate: nil) }
        let hrFallback = RouteColorizer.buildGradient(from: noHR, mode: .heartRate)
        let speedDirect = RouteColorizer.buildGradient(from: noHR, mode: .speed)
        #expect(!hrFallback.hasHeartRateData && hrFallback.effectiveMode == .speed && hrFallback.samples == speedDirect.samples)

        let zeroHR = noHR.map { makePoint(second: $0.timestamp.timeIntervalSince(baseDate), latOffset: $0.latitude - 31.2304, speed: $0.speed, heartRate: 0) }
        #expect(RouteColorizer.buildGradient(from: zeroHR, mode: .heartRate).effectiveMode == .speed)

        // 4. 空轨迹/单点/长轨迹色标递增与 buildColorSegments 连续微段
        #expect(RouteColorizer.buildGradient(from: [], mode: .speed).samples.isEmpty)
        let single = RouteColorizer.buildGradient(from: [makePoint(second: 0, speed: 9, heartRate: 145)], mode: .heartRate, maxHeartRate: 190)
        #expect(single.samples.count == 1 && single.gradientStops.first?.location == 0.0)

        let largePoints = (0..<3_000).map { i in
            makePoint(second: Double(i), latOffset: Double(i) * 0.00005, lonOffset: sin(Double(i) / 100.0) * 0.0002, speed: 6.0 + sin(Double(i) / 40.0) * 3.5, heartRate: 140 + (i % 35))
        }
        let largeGrad = RouteColorizer.buildGradient(from: largePoints, mode: .speed, maxRoutePoints: 800, maxStops: 120)
        #expect(largeGrad.samples.count <= 800 && largeGrad.gradientStops.count <= 120)
        #expect(largeGrad.gradientStops.first?.location == 0.0 && largeGrad.gradientStops.last?.location == 1.0)
        for idx in 1..<largeGrad.gradientStops.count {
            #expect(largeGrad.gradientStops[idx].location > largeGrad.gradientStops[idx - 1].location)
        }

        let segPoints = (0..<400).map { makePoint(second: Double($0), latOffset: Double($0) * 0.0001, speed: 5.0 + Double($0 % 20) * 0.4) }
        let segGrad = RouteColorizer.buildGradient(from: segPoints, mode: .speed)
        let segments = RouteColorizer.buildColorSegments(from: segGrad, coordinates: segGrad.samples.map(\.coordinate), targetSegmentCount: 80)
        #expect((60...100).contains(segments.count))
        for idx in 1..<segments.count {
            let prev = segments[idx - 1].coordinates.last!
            let curr = segments[idx].coordinates.first!
            #expect(prev.latitude == curr.latitude && prev.longitude == curr.longitude)
        }
    }

    @Test("RouteSmoothing 保留端点并切角平滑，IncrementalDisplayRouteBuffer 增量结果与全量一致且长途抽稀稳定")
    func routeSmoothingAndIncrementalDisplayRouteBuffer() {
        // 1. RouteSmoothing 边界与拐角平滑
        #expect(RouteSmoothing.smooth([]).isEmpty)
        let pair = [CLLocationCoordinate2D(latitude: 31.0, longitude: 121.0), CLLocationCoordinate2D(latitude: 31.1, longitude: 121.1)]
        #expect(RouteSmoothing.smooth(pair).count == 2)

        let corner = [
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 2),
            CLLocationCoordinate2D(latitude: 2, longitude: 2)
        ]
        let smoothed = RouteSmoothing.smooth(corner)
        #expect(smoothed.first?.latitude == 0 && smoothed.last?.latitude == 2)
        #expect(smoothed[1].latitude == 0.5 && smoothed[1].longitude == 1.5)

        // 2. IncrementalDisplayRouteBuffer 增量追加与全量一致
        let points = (0..<40).map { i in
            makePoint(second: Double(i), latOffset: Double(i) * 0.00012, lonOffset: sin(Double(i) * 0.2) * 0.0001, speed: 7.5)
        }
        var buffer = IncrementalDisplayRouteBuffer(maxRenderedPoints: 3_000)
        var incremental: [CLLocationCoordinate2D] = []
        for count in 1...points.count {
            incremental = buffer.update(with: Array(points.prefix(count)))
        }
        let expected = RouteSmoothing.smooth(points.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) })
        #expect(incremental.count == expected.count)
        for idx in expected.indices {
            #expect(abs(incremental[idx].latitude - expected[idx].latitude) < 1e-12)
            #expect(abs(incremental[idx].longitude - expected[idx].longitude) < 1e-12)
        }

        // 3. 长数组 5,000 点抽稀受控于 maxRenderedPoints=400 且保留起终点
        var compactBuffer = IncrementalDisplayRouteBuffer(maxRenderedPoints: 400)
        let longPoints = (0..<5_000).map { i in
            makePoint(second: Double(i), latOffset: Double(i) * 0.00005, lonOffset: Double(i) * 0.00003, speed: 8.0)
        }
        var lastResult: [CLLocationCoordinate2D] = []
        for batchEnd in stride(from: 250, through: 5_000, by: 250) {
            lastResult = compactBuffer.update(with: Array(longPoints.prefix(batchEnd)))
            #expect(lastResult.count <= 400 && lastResult.count >= 2)
        }
        let expFirst = ChinaCoordinateConverter.wgs84ToGcj02(longPoints.first!.coordinate)
        let expLast = ChinaCoordinateConverter.wgs84ToGcj02(longPoints.last!.coordinate)
        #expect(abs(lastResult.first!.latitude - expFirst.latitude) < 1e-9)
        #expect(abs(lastResult.last!.latitude - expLast.latitude) < 1e-9)
        #expect(lastResult.allSatisfy { $0.latitude.isFinite && $0.longitude.isFinite })
    }

    @Test("B6: 4 小时 14,400 点解锁积压先在 WGS-84 源域抽稀再转 GCJ-02，保留精确起终点且不改动全精度源轨迹")
    func backlogDownsamplesBeforeGcj02ConversionPreservingEndpoints() {
        let displayBudget = 3_000
        let conversionCounter = Mutex<Int>(0)
        var buffer = IncrementalDisplayRouteBuffer(maxRenderedPoints: displayBudget) { coord in
            conversionCounter.withLock { $0 += 1 }
            return ChinaCoordinateConverter.wgs84ToGcj02(coord)
        }

        let fourHourPoints = (0..<14_400).map { sec in
            makePoint(
                second: Double(sec),
                latOffset: Double(sec) * 0.00003,
                lonOffset: Double(sec) * 0.00002,
                speed: 8.0
            )
        }

        let displayed = buffer.update(with: fourHourPoints)
        let unlockConversions = conversionCounter.withLock { $0 }

        #expect(fourHourPoints.count == 14_400)
        #expect(buffer.processedSourceCount == 14_400)
        #expect(unlockConversions <= displayBudget)
        #expect(unlockConversions <= (displayBudget * 2) / 3)
        #expect(displayed.count <= displayBudget && displayed.count >= 2)

        let expectedFirst = ChinaCoordinateConverter.wgs84ToGcj02(fourHourPoints.first!.coordinate)
        let expectedLast = ChinaCoordinateConverter.wgs84ToGcj02(fourHourPoints.last!.coordinate)
        #expect(abs(displayed.first!.latitude - expectedFirst.latitude) < 1e-9)
        #expect(abs(displayed.first!.longitude - expectedFirst.longitude) < 1e-9)
        #expect(abs(displayed.last!.latitude - expectedLast.latitude) < 1e-9)
        #expect(abs(displayed.last!.longitude - expectedLast.longitude) < 1e-9)

        // 解锁后继续 1Hz 增量追加仅转换新增点（1 点 = 1 次纠偏）
        let extraPoint = makePoint(second: 14_400, latOffset: 14_400 * 0.00003, lonOffset: 14_400 * 0.00002, speed: 8.0)
        var extended = fourHourPoints
        extended.append(extraPoint)
        let afterExtra = buffer.update(with: extended)
        #expect(conversionCounter.withLock { $0 } == unlockConversions + 1)
        let expectedExtra = ChinaCoordinateConverter.wgs84ToGcj02(extraPoint.coordinate)
        #expect(abs(afterExtra.last!.latitude - expectedExtra.latitude) < 1e-9)
    }

    // MARK: - 3. 高德 3D 配置、相机防脱跟与待命定位门槛

    @Test("AmapMapConfiguration 屏锚偏移、3D 缩放底线、连续点去重、渐变折线与初始化幂等")
    @MainActor
    func amapConfigurationAnchorZoomDedupGradientAndInitIdempotency() {
        let anchor = AmapMapConfiguration.screenAnchorY(viewportHeight: 874, topInset: 64, bottomInset: 260)
        #expect(abs(anchor - (339.0 / 874.0)) < 0.005)
        #expect(AmapMapConfiguration.screenAnchorY(viewportHeight: 0, topInset: 64, bottomInset: 260) == 0.5)

        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: nil, is3DEnabled: false, useDefaultZoom: true) == 16.2)
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: nil, is3DEnabled: true, useDefaultZoom: true) == 16.6)
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: 12.5, is3DEnabled: false, useDefaultZoom: false) == 12.5)
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: 15.2, is3DEnabled: true, useDefaultZoom: false) == 16.0)
        #expect(AmapMapConfiguration.resolvedFollowZoomLevel(existingZoomLevel: 10.0, is3DEnabled: false, useDefaultZoom: false) == 16.2)

        let c1 = CLLocationCoordinate2D(latitude: 31.55, longitude: 120.26)
        let c3 = CLLocationCoordinate2D(latitude: 31.552, longitude: 120.262)
        let deduped = AmapMapConfiguration.deduplicateConsecutiveCoordinates([c1, c1, CLLocationCoordinate2D(latitude: .nan, longitude: 120.261), c3, c1])
        #expect(deduped.count == 3 && deduped[0].latitude == c1.latitude && deduped[1].latitude == c3.latitude && deduped[2].latitude == c1.latitude)

        var points: [TrackPoint] = []
        for idx in 0..<240 {
            let p = Double(idx) / 240.0
            points.append(makePoint(second: Double(idx) * 2, latOffset: p * 0.03, lonOffset: p * 0.04, speed: 4.0 + p * 8.0))
            if idx % 30 == 0 { points.append(points.last!) }
        }
        let grad = RouteColorizer.buildGradient(from: points, mode: .speed)
        let spec = AmapMapConfiguration.buildMultiPolylineGradientSpec(
            from: grad,
            smoothedCoordinates: grad.samples.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) },
            maxColorAnchors: 60
        )
        #expect(spec != nil)
        if let spec {
            #expect(spec.coordinates.count >= 200 && spec.drawStyleIndexes.count == spec.colors.count && spec.drawStyleIndexes.count <= 61)
            #expect(spec.drawStyleIndexes.first == 1 && spec.drawStyleIndexes.last == spec.coordinates.count - 1)
            for idx in 1..<spec.drawStyleIndexes.count {
                #expect(spec.drawStyleIndexes[idx] > spec.drawStyleIndexes[idx - 1])
            }
        }

        #expect(AmapMapConfiguration.normalizedRotationDegree(-15) == 345)
        #expect(AmapMapConfiguration.normalizedRotationDegree(370) == 10)
        #expect(AmapMapConfiguration.normalizedRotationDegree(.nan) == 0)

        // Info.plist 注入解析：空值、未展开占位符与示例值均安全过滤为空串，有效 Key 原样保留
        #expect(AmapMapConfiguration.resolvedAPIKey(from: nil).isEmpty)
        #expect(AmapMapConfiguration.resolvedAPIKey(from: [:]).isEmpty)
        #expect(AmapMapConfiguration.resolvedAPIKey(from: [AmapMapConfiguration.apiKeyInfoPlistKey: "$(VELOPRO_AMAP_API_KEY)"]).isEmpty)
        #expect(AmapMapConfiguration.resolvedAPIKey(from: [AmapMapConfiguration.apiKeyInfoPlistKey: "<YOUR_AMAP_KEY>"]).isEmpty)
        #expect(AmapMapConfiguration.resolvedAPIKey(from: [AmapMapConfiguration.apiKeyInfoPlistKey: "your-amap-api-key"]).isEmpty)
        #expect(AmapMapConfiguration.resolvedAPIKey(from: [AmapMapConfiguration.apiKeyInfoPlistKey: "  valid_amap_key_sample  "]) == "valid_amap_key_sample")

        AmapMapInitializer.initializeIfNeeded()
        AmapMapInitializer.initializeIfNeeded()
        #expect(AmapMapInitializer.isInitialized)
    }

    @Test("LiveMapCameraController 程序归中抑制、高速跟随防脱跟与漂移归中判定")
    func liveMapCameraControllerProgrammaticSuppressionHighSpeedAndRecenter() {
        var controller = LiveMapCameraController(programmaticSuppressionDuration: 0.75)
        let t0 = baseDate

        // 程序抑制窗内不误判为自由态，超窗后脱离跟随才转 .free
        controller.beginProgrammaticUpdate(at: t0)
        #expect(!controller.shouldTransitionToFree(currentMode: .followLocation, cameraFollowsUser: false, at: t0.addingTimeInterval(0.3)))
        #expect(controller.shouldTransitionToFree(currentMode: .followLocation, cameraFollowsUser: false, at: t0.addingTimeInterval(0.8)))

        // 用户手动拖拽立即解除抑制
        controller.beginProgrammaticUpdate(at: t0.addingTimeInterval(2.0))
        controller.userDragBegan()
        #expect(controller.shouldTransitionToFree(currentMode: .followLocation, cameraFollowsUser: false, at: t0.addingTimeInterval(2.05)))
        controller.userDragEnded()

        // 高速 54 km/h 连续程序跟随（positionedByUser == false）绝不误退回 .free
        controller.beginProgrammaticUpdate(at: t0.addingTimeInterval(10.0))
        for step in 1...10 {
            let tick = t0.addingTimeInterval(10.0 + Double(step))
            #expect(!controller.shouldTransitionToFree(currentMode: .followLocation, cameraFollowsUser: false, positionedByUser: false, at: tick))
            #expect(!controller.shouldTransitionToFree(currentMode: .followHeading, cameraFollowsUser: false, positionedByUser: false, at: tick))
        }
        #expect(controller.shouldTransitionToFree(currentMode: .followLocation, cameraFollowsUser: false, positionedByUser: true, at: t0.addingTimeInterval(12.0)))

        // GCJ-02 纠偏与漂移归中
        let wgs84 = CLLocationCoordinate2D(latitude: 31.558215, longitude: 120.280514)
        let gcj02 = LiveMapCameraController.displayCoordinate(fromWgs84: wgs84)
        #expect(abs(gcj02.latitude - wgs84.latitude) > 1e-4 || abs(gcj02.longitude - wgs84.longitude) > 1e-4)

        let drifted = CLLocationCoordinate2D(latitude: gcj02.latitude + 0.005, longitude: gcj02.longitude)
        #expect(LiveMapCameraController.shouldForceSnapRecenter(trackingMode: .followLocation, cameraCenter: drifted, targetDisplayCoordinate: gcj02))
        #expect(!LiveMapCameraController.shouldForceSnapRecenter(trackingMode: .free, cameraCenter: drifted, targetDisplayCoordinate: gcj02))

        let moved15m = CLLocationCoordinate2D(latitude: gcj02.latitude + 0.000135, longitude: gcj02.longitude)
        #expect(LiveMapCameraController.shouldForceSnapRecenter(
            trackingMode: .followLocation,
            cameraCenter: gcj02,
            targetDisplayCoordinate: moved15m,
            driftThresholdMeters: LiveMapCameraController.realtimeFollowThresholdMeters
        ))
        #expect(LiveMapCameraController.resolvedFollowDistance(existingDistance: 12_000, is3DEnabled: false, useDefaultZoom: false) == 1_100)
        #expect(LiveMapCameraController.resolvedFollowDistance(existingDistance: 3_200, is3DEnabled: false, useDefaultZoom: false) == 3_200)
        #expect(LiveMapCameraController.resolvedFollowDistance(existingDistance: 3_200, is3DEnabled: true, useDefaultZoom: false) == 900)
        #expect(LiveMapCameraController.resolvedFollowDistance(existingDistance: 720, is3DEnabled: false, useDefaultZoom: false) == 720)
        #expect(abs(LiveMapCameraController.headingDeltaDegrees(from: 358, to: 2) - 4.0) < 1e-6)

        // 5 秒自动吸回状态机：连续/并发手势重置定时、手动定位按钮立即吸回不锁死 .free、切回前台自动恢复跟随
        var snap = LiveMapAutoSnapBackStateMachine()
        #expect(snap.delaySeconds == LiveMapCameraController.autoSnapBackDelaySeconds)
        #expect(LiveMapCameraController.autoSnapBackDelaySeconds == 5.0)

        var mode: MapTrackingMode = .followLocation
        mode = snap.userInteractionBegan(currentMode: mode)
        #expect(mode == .free && snap.isInteracting && snap.resumeTargetMode == .followLocation)
        // 并发双指缩放叠加上拖拽：首手势结束不启动定时，直到最后手势结束才置起 5s 定时
        mode = snap.userInteractionBegan(currentMode: mode)
        #expect(snap.userInteractionEnded(currentMode: mode, at: t0) == nil)
        let firstSchedule = snap.userInteractionEnded(currentMode: mode, at: t0.addingTimeInterval(1.0))
        #expect(firstSchedule != nil && firstSchedule?.delaySeconds == 5.0 && snap.hasPendingSnapBack)

        // 未满 5 秒再次拖动，旧代际定时失效并重新计时
        mode = snap.userInteractionBegan(currentMode: mode)
        #expect(snap.fireTimer(generation: firstSchedule!.generation, currentMode: mode) == nil)
        let secondSchedule = snap.userInteractionEnded(currentMode: mode, at: t0.addingTimeInterval(3.0))
        #expect(secondSchedule != nil && secondSchedule!.generation != firstSchedule!.generation)
        #expect(snap.fireTimer(generation: firstSchedule!.generation, currentMode: mode) == nil)
        let snappedMode = snap.fireTimer(generation: secondSchedule!.generation, currentMode: mode)
        #expect(snappedMode == .followLocation && !snap.hasPendingSnapBack)

        // 定位按钮：临时浏览态立即取消定时并吸回；跟随态在正北/车头朝上间切换，绝不落入永久 .free
        mode = snap.userInteractionBegan(currentMode: .followLocation)
        let pendingForTap = snap.userInteractionEnded(currentMode: mode, at: t0.addingTimeInterval(10.0))
        let tapFromFree = snap.handleLocationButtonTap(currentMode: mode)
        #expect(tapFromFree.nextMode == .followLocation && !tapFromFree.forceDefaultZoom && !snap.hasPendingSnapBack)
        #expect(snap.fireTimer(generation: pendingForTap!.generation, currentMode: .free) == nil)
        #expect(snap.handleLocationButtonTap(currentMode: .followLocation).nextMode == .followHeading)
        #expect(snap.handleLocationButtonTap(currentMode: .followHeading).nextMode == .followLocation)

        // 切全屏码表/锁屏回前台：取消滞留定时并自动恢复跟随
        mode = snap.userInteractionBegan(currentMode: .followLocation)
        let pendingForResume = snap.userInteractionEnded(currentMode: mode, at: t0.addingTimeInterval(20.0))
        snap.cancelPendingTimer()
        #expect(snap.fireTimer(generation: pendingForResume!.generation, currentMode: .free) == nil)
        let resumed = snap.handleVisibilityOrForegroundResume(currentMode: .free)
        #expect(resumed == .followLocation && !snap.hasPendingSnapBack)
    }

    @Test("待命定位 5 分钟缓存与 35m/50m 精度门槛、速度模式切换与图表气泡边界钳位")
    func standbyPolicySpeedDisplayModeAndChartCalloutClamping() {
        let policy = ForegroundStandbyLocationPolicy.foregroundRealtime
        #expect(policy.desiredAccuracy == kCLLocationAccuracyBest && policy.activityType == .fitness && !policy.allowsBackgroundLocationUpdates)

        let now = baseDate
        #expect(ForegroundStandbyLocationPolicy.isUsableCachedLocation(timestamp: now.addingTimeInterval(-300), horizontalAccuracy: 35.0, now: now))
        #expect(!ForegroundStandbyLocationPolicy.isUsableCachedLocation(timestamp: now.addingTimeInterval(-301), horizontalAccuracy: 10.0, now: now))
        #expect(!ForegroundStandbyLocationPolicy.isUsableCachedLocation(timestamp: now.addingTimeInterval(-5), horizontalAccuracy: -1.0, now: now))

        #expect(ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: 35.0))
        #expect(!ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: 35.1))
        #expect(ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: 50.0))
        #expect(!ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: 50.1))

        // RideSpeedDisplayMode 状态与数值（不硬编码中文 UI 标签）
        var mode = RideSpeedDisplayMode.defaultMode
        #expect(mode == .average)
        #expect(abs(mode.resolvedSpeedMetersPerSecond(averageMovingSpeed: 18.5 / 3.6, currentSpeed: 0) * 3.6 - 18.5) < 1e-6)
        mode.toggle()
        #expect(mode == .current)
        #expect(abs(mode.resolvedSpeedMetersPerSecond(averageMovingSpeed: 18.5 / 3.6, currentSpeed: 26.2 / 3.6) * 3.6 - 26.2) < 1e-6)
        mode.toggle()
        #expect(mode == .average)

        // ChartScrubCalloutLayout 边缘钳位
        #expect(abs(ChartScrubCalloutLayout.clampedCenterX(anchorX: 24, calloutWidth: 140, containerWidth: 320, edgeInset: 2) - 72) < 1e-6)
        #expect(abs(ChartScrubCalloutLayout.clampedCenterX(anchorX: 318, calloutWidth: 140, containerWidth: 320, edgeInset: 2) - 248) < 1e-6)
        #expect(abs(ChartScrubCalloutLayout.clampedCenterX(anchorX: 165, calloutWidth: 140, containerWidth: 320, edgeInset: 2) - 165) < 1e-6)
        #expect(abs(ChartScrubCalloutLayout.clampedCenterX(anchorX: 10, calloutWidth: 200, containerWidth: 160, edgeInset: 4) - 80) < 1e-6)

        // StandbyWindPolicy: 气象来向角 -> 地图去向箭头角 (from + 180) % 360 + 冷却与位移重拉门控
        #expect(abs(StandbyWindPolicy.blowingTowardDegrees(fromMeteorologicalDegrees: 0) - 180) < 1e-6)
        #expect(abs(StandbyWindPolicy.blowingTowardDegrees(fromMeteorologicalDegrees: 90) - 270) < 1e-6)
        #expect(abs(StandbyWindPolicy.blowingTowardDegrees(fromMeteorologicalDegrees: 180) - 0) < 1e-6)
        #expect(abs(StandbyWindPolicy.blowingTowardDegrees(fromMeteorologicalDegrees: 270) - 90) < 1e-6)
        #expect(abs(StandbyWindPolicy.blowingTowardDegrees(fromMeteorologicalDegrees: 45) - 225) < 1e-6)
        #expect(StandbyWindPolicy.blowingTowardDegrees(fromMeteorologicalDegrees: .nan) == 0)
        #expect(StandbyWindPolicy.compactPillText(speedKmh: 14.4, cardinalZh: "东北风") == "14 km/h · 东北风")

        let windCoord = (latitude: 31.2300, longitude: 121.4700)
        #expect(!StandbyWindPolicy.shouldRefresh(lastFetchedAt: now.addingTimeInterval(-300), lastCoordinate: windCoord, currentCoordinate: (31.2350, 121.4700), now: now))
        #expect(StandbyWindPolicy.shouldRefresh(lastFetchedAt: now.addingTimeInterval(-900), lastCoordinate: windCoord, currentCoordinate: windCoord, now: now))
        #expect(StandbyWindPolicy.shouldRefresh(lastFetchedAt: now.addingTimeInterval(-60), lastCoordinate: windCoord, currentCoordinate: (31.2700, 121.4700), now: now))
    }

    // MARK: - 4. 地名隐私清洗与详情页地图几何

    @Test("RideLocationResolver 区县提取、小区名过滤、海外/非法坐标安全处理与详情时长清洗")
    func locationPrivacyFormattingAndRouteMapGeometry() async {
        let binhu = RideLocationComponents(district: nil, city: "无锡市", region: "中国大陆", cityWithContext: "无锡市", shortAddress: "梁清路", fullAddress: "中国江苏省无锡市滨湖区梁清路128号")
        #expect(RideLocationResolver.formatLocationName(from: binhu) == "滨湖区, 中国")

        let pudong = RideLocationComponents(city: "上海市", region: "中国大陆", fullAddress: "中国上海市浦东新区世纪大道1号")
        #expect(RideLocationResolver.formatLocationName(from: pudong) == "浦东新区, 中国")

        let kunshan = RideLocationComponents(city: "苏州市", region: "中国", fullAddress: "江苏省苏州市昆山市前进东路88号")
        #expect(RideLocationResolver.formatLocationName(from: kunshan) == "昆山市, 中国")

        let noRegion = RideLocationComponents(district: "滨湖区", city: "无锡市", region: nil)
        #expect(RideLocationResolver.formatLocationName(from: noRegion) == "无锡市 · 滨湖区")

        let communityOnly = RideLocationComponents(city: "无锡市", region: "中国大陆", shortAddress: "阳光小区南门", fullAddress: "中国江苏省无锡市阳光小区3栋")
        #expect(RideLocationResolver.formatLocationName(from: communityOnly) == "无锡市, 中国")

        let overseas = RideLocationComponents(city: nil, region: nil, cityWithContext: "Cupertino, CA")
        #expect(RideLocationResolver.formatLocationName(from: overseas) == "Cupertino, CA")

        #expect(RideLocationResolver.formatLocationName(from: RideLocationComponents(district: "  ", city: "", region: "\n")) == nil)
        #expect(!RideLocationResolver.isValidCoordinate(latitude: .nan, longitude: 120.0))
        #expect(await RideLocationResolver().resolveLocationName(latitude: .infinity, longitude: 120.0) == nil)

        // 详情页时长与地名清洗
        #expect(RideMetricsFormatter.detailDuration(442) == "7:22")
        #expect(RideMetricsFormatter.detailDuration(3_665) == "1:01:05")
        #expect(RideMetricsFormatter.cleanedLocationName("滨湖区, 中国") == "滨湖区")
        #expect(RideMetricsFormatter.cleanedLocationName("无锡市 · 滨湖区") == "无锡市 · 滨湖区")
        #expect(RideMetricsFormatter.cleanedLocationName("中国") == nil)

        // RideRouteMapGeometry 底部留白南移、回放插值与 75% 内边距夹逼
        let coords = [CLLocationCoordinate2D(latitude: 31.550, longitude: 120.260), CLLocationCoordinate2D(latitude: 31.560, longitude: 120.285)]
        let region = RideRouteMapGeometry.fittedRegion(for: coords, viewportSize: CGSize(width: 402, height: 874), topInset: 112, bottomInset: 500)
        #expect(region != nil && region!.center.latitude < 31.555 && region!.span.latitudeDelta > 0.01)

        let waypoints = [
            RoutePlaybackWaypoint(coordinate: CLLocationCoordinate2D(latitude: 31.550, longitude: 120.260), distanceMeters: 0, speedMps: 5, arcFraction: 0),
            RoutePlaybackWaypoint(coordinate: CLLocationCoordinate2D(latitude: 31.560, longitude: 120.280), distanceMeters: 2_000, speedMps: 9, arcFraction: 1)
        ]
        let mid = RideRouteMapGeometry.interpolatePlayback(in: waypoints, progress: 0.5)
        #expect(mid != nil && abs(mid!.coordinate.latitude - 31.555) < 1e-6 && abs(mid!.metrics.distanceMeters - 1_000) < 1e-6 && abs(mid!.metrics.speedMps - 7.0) < 1e-6)

        let tinyPadding = RideRouteMapGeometry.clampedEdgePadding(for: CGSize(width: 40, height: 40), topInset: 96, bottomInset: 420)
        #expect(tinyPadding.top + tinyPadding.bottom <= 30.0 + 1e-6 && tinyPadding.left + tinyPadding.right <= 30.0 + 1e-6)
        let normalPadding = RideRouteMapGeometry.clampedEdgePadding(for: CGSize(width: 390, height: 844), topInset: 90, bottomInset: 520)
        #expect(normalPadding.top + normalPadding.bottom <= 844.0 * 0.75 + 1e-6 && normalPadding.bottom > normalPadding.top)
    }

    // MARK: - 5. 详情页三段式 Sheet 状态机、地图拟合与防误触守卫

    @Test("RideDetailSheetStateMachine 半途取消、外部打断、顶部下拉与滚动接力不变量")
    func detailSheetStateMachineCancellationScrollHandoffAndAntiStuck() {
        let totalHeight: CGFloat = 874
        let safeBottom: CGFloat = 34

        // 1. 档位高度与吸附方向
        let expandedY = RideDetailSheetLayout.topY(for: .expanded, totalHeight: totalHeight, safeBottom: safeBottom)
        let mediumY = RideDetailSheetLayout.topY(for: .medium, totalHeight: totalHeight, safeBottom: safeBottom)
        let collapsedY = RideDetailSheetLayout.topY(for: .collapsed, totalHeight: totalHeight, safeBottom: safeBottom)
        #expect(expandedY == 0 && mediumY > expandedY && collapsedY > mediumY)
        #expect(RideDetailSheetLayout.targetDetent(from: .medium, translationY: 160, predictedEndTranslationY: 320, totalHeight: totalHeight, safeBottom: safeBottom) == .collapsed)
        #expect(RideDetailSheetLayout.targetDetent(from: .medium, translationY: -180, predictedEndTranslationY: -340, totalHeight: totalHeight, safeBottom: safeBottom) == .expanded)

        // 2. 半途点 v 收起归零并抑制旧手指残余事件，随后全新拖拽恢复响应
        var machine = RideDetailSheetStateMachine(initialDetent: .medium)
        let started1 = machine.dragChanged(source: .body, startLocationX: 180, translationX: 4, translationY: -180, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(started1)
        let collapseOutcome = machine.tapCollapseButton(isGestureCurrentlyAlive: true)
        #expect(collapseOutcome.detent == .medium && collapseOutcome.didCancelActiveDrag && collapseOutcome.shouldRefitCamera && machine.hasZeroResidualOffset)
        let strayChange = machine.dragChanged(source: .body, startLocationX: 180, translationX: 2, translationY: -260, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(!strayChange)
        let strayEnd = machine.dragEnded(source: .body, translationY: -300, predictedEndTranslationY: -450, totalHeight: totalHeight, safeBottom: safeBottom)
        #expect(strayEnd == nil)
        let nextStart = machine.dragChanged(source: .body, startLocationX: 180, translationX: 0, translationY: -120, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(nextStart)

        // 3. 半途点返回与外部取消归零幂等
        let backOutcome = machine.tapBackButton(isGestureCurrentlyAlive: true)
        #expect(backOutcome.didCancelActiveDrag && backOutcome.shouldStopPlayback && machine.hasZeroResidualOffset)

        var expMachine = RideDetailSheetStateMachine(initialDetent: .expanded)
        _ = expMachine.dragChanged(source: .header, startLocationX: 200, translationX: 0, translationY: 190, scrollOffsetY: 420, isChartScrubbing: false)
        let extCancel = expMachine.cancelGestureExternally(source: .header)
        #expect(extCancel?.didCancelActiveDrag == true && expMachine.hasZeroResidualOffset)
        let extCancel2 = expMachine.cancelGestureExternally(source: .header)
        #expect(extCancel2 == nil)

        // 4. 展开态头部任意滚动深度可下拉，内容区 offsetY > 1 不抢断、offsetY <= 1 零跳变接力，向上滚不抢断
        let upwardScroll = expMachine.dragChanged(source: .body, startLocationX: 190, translationX: 0, translationY: -90, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(!upwardScroll)
        _ = expMachine.dragEnded(source: .body, translationY: -90, predictedEndTranslationY: -120, totalHeight: totalHeight, safeBottom: safeBottom)

        let midScroll = expMachine.dragChanged(source: .body, startLocationX: 190, translationX: 1, translationY: 120, scrollOffsetY: 240, isChartScrubbing: false)
        #expect(!midScroll)
        let handoffStart = expMachine.dragChanged(source: .body, startLocationX: 190, translationX: 1, translationY: 240, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(handoffStart)
        #expect(expMachine.isScrollPullHandoffActive && expMachine.dragTranslation == 0)
        _ = expMachine.dragChanged(source: .body, startLocationX: 190, translationX: 1, translationY: 400, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(expMachine.dragTranslation == 160)
        let handoffEnd = expMachine.dragEnded(source: .body, translationY: 440, predictedEndTranslationY: 580, totalHeight: totalHeight, safeBottom: safeBottom)
        #expect(handoffEnd?.detent == .medium && handoffEnd?.shouldResetScrollToTop == true && expMachine.hasZeroResidualOffset)
    }

    @Test("Sheet 图表横滑/边缘返回拒收、单源互斥、地图拟合状态机与标题 250ms 防误触冷却")
    func detailSheetRejectionGuardsMapFitStateMachineAndTitleEditGuard() {
        // 1. 图表横滑、游标拖动、左边缘侧滑返回严格拒收
        var exp = RideDetailSheetStateMachine(initialDetent: .expanded)
        let horiz = exp.dragChanged(source: .body, startLocationX: 140, translationX: 48, translationY: 12, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(!horiz && exp.axisLock == .rejected)
        let drifted = exp.dragChanged(source: .body, startLocationX: 140, translationX: 60, translationY: 140, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(!drifted)
        _ = exp.cancelGestureExternally(source: .body)
        let scrubbing = exp.dragChanged(source: .body, startLocationX: 140, translationX: 0, translationY: 80, scrollOffsetY: 0, isChartScrubbing: true)
        #expect(!scrubbing)

        var med = RideDetailSheetStateMachine(initialDetent: .medium)
        let edgeSwipe = med.dragChanged(source: .body, startLocationX: 10, translationX: 28, translationY: 18, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(!edgeSwipe && med.axisLock == .rejected)

        // 2. 单源互斥与收起态点击恢复
        var col = RideDetailSheetStateMachine(initialDetent: .collapsed)
        _ = col.dragChanged(source: .header, startLocationX: 180, translationX: 0, translationY: -90, scrollOffsetY: 0, isChartScrubbing: false)
        _ = col.dragChanged(source: .body, startLocationX: 180, translationX: 0, translationY: 220, scrollOffsetY: 0, isChartScrubbing: false)
        #expect(col.activeSource == .header && col.dragTranslation == -90)
        let tap1 = col.tapCollapsedHeader(isGestureCurrentlyAlive: false)
        #expect(tap1?.detent == .medium)
        let tap2 = col.tapCollapsedHeader(isGestureCurrentlyAlive: false)
        #expect(tap2 == nil)

        // 3. RideRouteMapFitStateMachine 异步轨迹 -> bounds 就绪 -> mapInitComplete -> refit -> 用户手动接管放弃自动拟合
        var fit = RideRouteMapFitStateMachine()
        let emptyAct = fit.syncInput(geometryKey: "0-0", hasCoordinates: false, refitTrigger: 0, boundsSize: .zero)
        #expect(emptyAct == nil)
        let zeroAct = fit.syncInput(geometryKey: "1-500", hasCoordinates: true, refitTrigger: 0, boundsSize: .zero)
        #expect(zeroAct == nil && fit.hasPendingFit)
        let layoutAct = fit.layoutBoundsDidChange(to: CGSize(width: 402, height: 874), hasCoordinates: true)
        #expect(layoutAct == .fit(animated: false) && fit.hasPendingFit)
        let initAct = fit.mapDidFinishInit(boundsSize: CGSize(width: 402, height: 874), hasCoordinates: true)
        #expect(initAct == .fit(animated: false) && !fit.hasPendingFit)
        let idemAct = fit.syncInput(geometryKey: "1-500", hasCoordinates: true, refitTrigger: 0, boundsSize: CGSize(width: 402, height: 874))
        #expect(idemAct == nil)
        let refitAct = fit.syncInput(geometryKey: "1-500", hasCoordinates: true, refitTrigger: 1, boundsSize: CGSize(width: 402, height: 874))
        #expect(refitAct == .fit(animated: true))

        var overrideFit = RideRouteMapFitStateMachine()
        _ = overrideFit.syncInput(geometryKey: "1-300", hasCoordinates: true, refitTrigger: 0, boundsSize: CGSize(width: 402, height: 874))
        overrideFit.userDidInteractWithMap()
        let postOverrideAct = overrideFit.mapDidFinishInit(boundsSize: CGSize(width: 402, height: 874), hasCoordinates: true)
        #expect(postOverrideAct == nil)

        // 4. RideDetailTitleEditGuard 拖拽中与松手 250ms 冷却期内严格拦截
        var editGuard = RideDetailTitleEditGuard()
        #expect(editGuard.canBeginTitleEdit(at: baseDate))
        editGuard.dragBegan()
        #expect(!editGuard.canBeginTitleEdit(at: baseDate.addingTimeInterval(0.05)))
        let endTime = baseDate.addingTimeInterval(0.20)
        editGuard.dragEnded(at: endTime)
        #expect(!editGuard.canBeginTitleEdit(at: endTime.addingTimeInterval(0.24)))
        #expect(editGuard.canBeginTitleEdit(at: endTime.addingTimeInterval(0.26)))
    }

    @Test("B-6: 锁屏打断在途拖动/缩放手势时排空计数并启动 5s 自动吸回")
    func autoSnapBackDrainsInterruptedGesturesOnScreenLock() {
        var sm = LiveMapAutoSnapBackStateMachine()
        var mode: MapTrackingMode = .followLocation
        mode = sm.userInteractionBegan(currentMode: mode)
        #expect(mode == .free && sm.isInteracting)

        let schedule = sm.drainInterruptedGestures(currentMode: mode, at: baseDate)
        #expect(schedule != nil)
        #expect(!sm.isInteracting)
        #expect(sm.hasPendingSnapBack)

        let restored = sm.fireTimer(generation: schedule!.generation, currentMode: mode)
        #expect(restored == .followLocation)
        #expect(!sm.hasPendingSnapBack)
        #expect(sm.drainInterruptedGestures(currentMode: .followLocation, at: baseDate) == nil)
    }

    // MARK: - 6. 高频 UI 隔离、屏幕常亮、预览抽稀与快照 LRU/内存告警/补拉

    @Test("屏幕常亮策略、指南针/回放 60Hz Observation 隔离、惰性定位释放与结束页预览抽稀")
    @MainActor
    func idleTimerObservationIsolationLazyDeallocAndFinishPreview() {
        // 1. 仅活跃会话禁用休眠
        #expect(!RideState.idle.shouldDisableIdleTimer && !RideState.finished.shouldDisableIdleTimer)
        #expect(RideState.riding.shouldDisableIdleTimer && RideState.autoPaused.shouldDisableIdleTimer && RideState.manualPaused.shouldDisableIdleTimer)
        #expect(RideIdleTimerPolicy.shouldResetIdleTimerOnDisappear(for: .idle) && !RideIdleTimerPolicy.shouldResetIdleTimerOnDisappear(for: .riding))

        // 2. CompassHeadingTracker 非观测通道不触发 Observation 重建
        let compass = CompassHeadingTracker()
        var headings: [Double?] = []
        let hToken = compass.addHeadingListener { headings.append($0) }
        let didObserveHeading = Mutex<Bool>(false)
        withObservationTracking { _ = compass.latestHeadingDegrees } onChange: { didObserveHeading.withLock { $0 = true } }
        compass.publishHeading(128.5)
        #expect(compass.latestHeadingDegrees == 128.5 && headings == [128.5] && !didObserveHeading.withLock { $0 })
        compass.publishHeading(.nan)
        #expect(compass.latestHeadingDegrees == nil)
        compass.removeHeadingListener(hToken)
        compass.publishHeading(240.0)
        #expect(headings.count == 2)

        // 3. RideRoutePlaybackModel 隔离 60Hz 指标与 isPlaying
        let playback = RideRoutePlaybackModel()
        var coords: [CLLocationCoordinate2D?] = []
        let pToken = playback.addCoordinateListener { coords.append($0) }
        let c0 = CLLocationCoordinate2D(latitude: 31.54, longitude: 120.265)
        let m0 = RoutePlaybackMetrics(distanceMeters: 1_250, speedMps: 8.5, progress: 0.25)
        playback.updateFrame(coordinate: c0, metrics: m0)
        #expect(!playback.isPlaying && coords.isEmpty)

        playback.start()
        let isPlayingChanged = Mutex<Bool>(false)
        let metricsChanged = Mutex<Bool>(false)
        withObservationTracking { _ = playback.isPlaying; _ = playback.latestCoordinate } onChange: { isPlayingChanged.withLock { $0 = true } }
        withObservationTracking { _ = playback.metrics } onChange: { metricsChanged.withLock { $0 = true } }
        playback.updateFrame(coordinate: c0, metrics: m0)
        #expect(!isPlayingChanged.withLock { $0 } && metricsChanged.withLock { $0 } && coords.count == 1)
        playback.stop()
        #expect(!playback.isPlaying && playback.metrics == nil && coords.last! == nil)
        playback.removeCoordinateListener(pToken)

        // 4. 惰性初始化且无强引用环
        weak var weakStandby: ForegroundStandbyLocationTracker?
        weak var weakCompass: CompassHeadingTracker?
        do {
            let s = ForegroundStandbyLocationTracker()
            let c = CompassHeadingTracker()
            weakStandby = s; weakCompass = c
            #expect(!s.hasInitializedLocationManager && !c.hasInitializedLocationManager)
            s.stop(); c.stop()
        }
        #expect(weakStandby == nil && weakCompass == nil)

        // 5. RideFinishRoutePreviewBuilder 抽稀上限、GCJ-02 与拟合区域
        #expect(RideFinishRoutePreviewBuilder.buildDisplayCoordinates(from: []).isEmpty)
        let dense = (0..<5_000).map { i in
            let p = Double(i) / 4_999.0
            return makePoint(second: Double(i), latOffset: p * 0.05, lonOffset: p * 0.06, speed: 8.0)
        }
        let preview = RideFinishRoutePreviewBuilder.buildDisplayCoordinates(from: dense, maxRenderedPoints: 2_000)
        #expect(preview.count >= 1_500 && preview.count <= 2_505)
        let expEnd = ChinaCoordinateConverter.wgs84ToGcj02(dense.last!.coordinate)
        #expect(abs((preview.last?.latitude ?? 0) - expEnd.latitude) < 1e-6)
        let region = RideFinishRoutePreviewBuilder.fittedRegion(for: preview)
        #expect(region != nil && region!.span.latitudeDelta >= 0.004)
    }

    @Test("RideRouteSnapshotStore 内存警告清空 LRU 并保留 crisp_v10 磁盘、尺寸桶量化、updatedAt 清理旧文件与无负缓存")
    func snapshotStoreMemoryWarningLRUStaleCleanupBackfillAndNoNegativeCache() async throws {
        let tempDir = try TestSupport.makeTempDirectory(prefix: "SnapshotStore")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(RideRouteSnapshotStore.diskCacheVersionTag == "crisp_v10")

        // 0. 卡片宽度按 16pt 桶量化，保持真实高度 184pt
        let s375 = RideRouteSnapshotStore.quantizedSnapshotSize(containerWidth: 335, height: 184)
        let s393 = RideRouteSnapshotStore.quantizedSnapshotSize(containerWidth: 353, height: 184)
        let s440 = RideRouteSnapshotStore.quantizedSnapshotSize(containerWidth: 400, height: 184)
        #expect(s375 == CGSize(width: 336, height: 184))
        #expect(s393 == CGSize(width: 352, height: 184))
        #expect(s440 == CGSize(width: 400, height: 184))
        #expect(RideRouteSnapshotStore.sizeToken(for: s393) == "w352x184")
        #expect(RideRouteSnapshotStore.quantizedSnapshotSize(containerWidth: 180, height: 184).width == 240)
        #expect(RideRouteSnapshotStore.quantizedSnapshotSize(containerWidth: 500, height: 184).width == 440)

        // 1. 内存警告清空内存缓存但保留 crisp_v10 磁盘缓存，且命中磁盘恢复
        let center = NotificationCenter()
        let store = RideRouteSnapshotStore(notificationCenter: center, snapshotsDirectory: tempDir, maxMemoryEntries: 2)
        let rideID = UUID()
        let updatedAt = baseDate
        let img = Self.makeTinyImage()
        let testSize = CGSize(width: 352, height: 184)

        let diskURL = try #require(RideRouteSnapshotStore.cacheFileURL(for: rideID, updatedAt: updatedAt, isDarkMode: false, size: testSize, in: tempDir))
        try #require(img.pngData()).write(to: diskURL, options: [.atomic])
        store.storeInMemoryCache(img, for: rideID, updatedAt: updatedAt, isDarkMode: false, size: testSize)
        #expect(store.memoryCacheCount == 1)

        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(store.memoryCacheCount == 0 && FileManager.default.fileExists(atPath: diskURL.path))

        let recovered = await store.snapshot(
            for: rideID, updatedAt: updatedAt, trackRelativePath: "unused.json",
            trackStore: FailingTrackStore(), size: testSize, scale: 2.0, isDarkMode: false
        )
        #expect(recovered != nil && store.memoryCacheCount == 1)

        // 2. LRU 容量上限=2 淘汰最久未用
        let id2 = UUID(); let id3 = UUID()
        store.storeInMemoryCache(img, for: id2, updatedAt: updatedAt, isDarkMode: false, size: testSize)
        store.storeInMemoryCache(img, for: id3, updatedAt: updatedAt, isDarkMode: false, size: testSize)
        #expect(store.memoryCacheCount == 2)
        #expect(store.cachedSnapshotIfAvailable(for: rideID, updatedAt: updatedAt, isDarkMode: false, size: testSize) == nil)
        #expect(store.cachedSnapshotIfAvailable(for: id3, updatedAt: updatedAt, isDarkMode: false, size: testSize) != nil)

        // 3. updatedAt 整秒缓存键与旧代际（crisp_v9 / crisp_v8）文件自动清理
        let oldDate = Date(timeIntervalSince1970: 1_764_300_000.2)
        let newDate = Date(timeIntervalSince1970: 1_764_300_125.9)
        let oldName = RideRouteSnapshotStore.cacheFilename(for: id2, updatedAt: oldDate, isDarkMode: false, size: testSize)
        let newName = RideRouteSnapshotStore.cacheFilename(for: id2, updatedAt: newDate, isDarkMode: false, size: testSize)
        let legacyV9Name = "\(id2.uuidString)_u1764300125_crisp_v9.png"
        let legacyV8Name = "\(id2.uuidString)_crisp_v8.png"
        let otherName = RideRouteSnapshotStore.cacheFilename(for: id3, updatedAt: oldDate, isDarkMode: false, size: testSize)
        for name in [oldName, newName, legacyV9Name, legacyV8Name, otherName] {
            try Data([0x89, 0x50]).write(to: tempDir.appending(path: name))
        }
        RideRouteSnapshotStore.cleanupLegacyVersionSnapshots(in: tempDir)
        let afterLegacyCleanup = Set(try FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        #expect(!afterLegacyCleanup.contains(legacyV9Name) && !afterLegacyCleanup.contains(legacyV8Name) && afterLegacyCleanup.contains(newName))

        RideRouteSnapshotStore.cleanupStaleDiskSnapshots(for: id2, keepingFilenames: [newName], in: tempDir)
        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        #expect(!remaining.contains(oldName) && remaining.contains(newName) && remaining.contains(otherName))

        // 4. 本地轨缺失自动触发云端补拉 + rebindSnapshotsUpdatedAt 跨尺寸桶无损延续
        let samplePoints = [makePoint(second: 0, speed: 7), makePoint(second: 5, latOffset: 0.0015, lonOffset: 0.002, speed: 8)]
        let remoteCalls = Mutex<Int>(0)
        let attemptCounter = Mutex<Int>(0)
        let backfillStore = RideRouteSnapshotStore(
            notificationCenter: NotificationCenter(),
            snapshotsDirectory: tempDir,
            maxMemoryEntries: 8,
            routeRenderer: { _, _, _, _ in
                let attempt = attemptCounter.withLock { c -> Int in c += 1; return c }
                // 第 1 次模拟瞬时失败返回 nil（不写负缓存），后续返回成功图像
                return attempt == 1 ? nil : Self.makeTinyImage()
            }
        )
        let targetID = UUID()
        let firstFail = await backfillStore.snapshot(
            for: targetID, updatedAt: updatedAt, trackRelativePath: "missing.json",
            trackStore: FailingTrackStore(), size: testSize, scale: 2.0, isDarkMode: false,
            remoteTrackFetcher: { remoteCalls.withLock { $0 += 1 }; return samplePoints }
        )
        #expect(firstFail == nil && backfillStore.cachedSnapshotIfAvailable(for: targetID, updatedAt: updatedAt, isDarkMode: false, size: testSize) == nil)

        let secondOk = await backfillStore.snapshot(
            for: targetID, updatedAt: updatedAt, trackRelativePath: "missing.json",
            trackStore: FailingTrackStore(), size: testSize, scale: 2.0, isDarkMode: false,
            remoteTrackFetcher: { remoteCalls.withLock { $0 += 1 }; return samplePoints }
        )
        #expect(secondOk != nil && remoteCalls.withLock { $0 } == 2)

        let renamedAt = updatedAt.addingTimeInterval(60)
        await backfillStore.rebindSnapshotsUpdatedAt(for: targetID, from: updatedAt, to: renamedAt)
        #expect(backfillStore.cachedSnapshotIfAvailable(for: targetID, updatedAt: renamedAt, isDarkMode: false, size: testSize) != nil)

        // 5. 详情图表寻点浮标档位文本对齐（含齿数 / 仅索引 / 无档位）
        let gearPoint = TestSupport.makeTrackPoint(timestamp: updatedAt, speed: 9.0, rearGearIndex: 7, frontGearTeeth: 52, rearGearTeeth: 17)
        let indexOnlyGearPoint = TestSupport.makeTrackPoint(timestamp: updatedAt, speed: 9.0, rearGearIndex: 13)
        let plainPoint = TestSupport.makeTrackPoint(timestamp: updatedAt, speed: 9.0)
        #expect(ChartScrubCalloutLayout.calloutText(distanceText: "12.30 km", valueText: "32.4 km/h", point: gearPoint) == "12.30 km · 32.4 km/h · 52×17T")
        #expect(ChartScrubCalloutLayout.calloutText(distanceText: "12.30 km", valueText: "32.4 km/h", point: indexOnlyGearPoint) == "12.30 km · 32.4 km/h · 13档")
        #expect(ChartScrubCalloutLayout.calloutText(distanceText: "12.30 km", valueText: "32.4 km/h", point: plainPoint) == "12.30 km · 32.4 km/h")
    }

    @Test("RideCropRangeSliderMath 钳位与防死锁归属及速度 Y 轴整数去零")
    func cropRangeSliderMathAndSpeedYAxisFormatting() {
        #expect(RideCropRangeSliderMath.clampedStartIndex(proposed: -5, currentEnd: 20, maxIndex: 100) == 0)
        #expect(RideCropRangeSliderMath.clampedStartIndex(proposed: 25, currentEnd: 20, maxIndex: 100) == 19)
        #expect(RideCropRangeSliderMath.clampedEndIndex(proposed: 15, currentStart: 20, maxIndex: 100) == 21)
        #expect(RideCropRangeSliderMath.clampedEndIndex(proposed: 140, currentStart: 20, maxIndex: 100) == 100)

        #expect(RideCropRangeSliderMath.preferredThumb(touchX: 40, startX: 100, endX: 200) == .start)
        #expect(RideCropRangeSliderMath.preferredThumb(touchX: 260, startX: 100, endX: 200) == .end)
        #expect(RideCropRangeSliderMath.preferredThumb(touchX: 99, startX: 100, endX: 100) == .start)
        #expect(RideCropRangeSliderMath.preferredThumb(touchX: 101, startX: 100, endX: 100) == .end)

        #expect(RideCropRangeSliderMath.index(forFraction: 0.5, maxIndex: 100) == 50)
        #expect(RideCropRangeSliderMath.fraction(forIndex: 25, maxIndex: 100) == 0.25)

        #expect(ChartScrubCalloutLayout.formatYAxisValue(10.0, for: .speed) == "10")
        #expect(ChartScrubCalloutLayout.formatYAxisValue(20.02, for: .speed) == "20")
        #expect(ChartScrubCalloutLayout.formatYAxisValue(7.5, for: .speed) == "7.5")
        #expect(ChartScrubCalloutLayout.formatYAxisValue(148.4, for: .heartRate) == "148")
    }

    @Test("Figtree 4 个静态字重已正确注册且中英同字重级联可用")
    func figtreeFontsRegisteredAndCascadeConfigured() {
        #expect(UIFont(name: "Figtree-SemiBold", size: 20) != nil)
        #expect(VeloFontCascade.isFigtreeRegistered)

        for weight in VeloFontWeight.allCases {
            let font = UIFont(name: weight.figtreePostScriptName, size: 18)
            #expect(font != nil)

            let proportional = VeloFontCascade.uiFont(size: 18, weight: weight, tabularNumbers: false)
            #expect(proportional.fontName == weight.figtreePostScriptName)
            let cascade = proportional.fontDescriptor.object(forKey: .cascadeList) as? [UIFontDescriptor]
            #expect(cascade?.first?.postscriptName == weight.pingFangPostScriptName)

            let tabular = VeloFontCascade.uiFont(size: 18, weight: weight, tabularNumbers: true)
            #expect(tabular.fontName == weight.figtreePostScriptName)
        }
    }

    @Test("RideHistoryPeriodSummary 周一起算跨年/跨月/午夜分桶、搜索过滤及海拔坡度浮标格式")
    @MainActor
    func historyPeriodSummarySearchFilterAndAltitudeGradeScrubCallout() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        // 设定 Sunday 2026-01-04 20:00:00 CST 为参考日 -> 本周为 2025-12-29 00:00 (周一) ... 2026-01-05 00:00 (下周一)
        func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 8, _ min: Int = 0, _ s: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s))!
        }

        let reference = date(2026, 1, 4, 20, 0, 0)
        let samples = [
            // 上周日 23:59:59 -> 不属本周、本月、今年
            RideHistoryPeriodSample(startDate: date(2025, 12, 28, 23, 59, 59), distanceMeters: 50_000, elevationGainMeters: 600),
            // 本周一 00:00:00 (跨年但在本周内！不属 2026 本月/今年)
            RideHistoryPeriodSample(startDate: date(2025, 12, 29, 0, 0, 0), distanceMeters: 20_000, elevationGainMeters: 150),
            // 本周四 2026-01-01 00:00:00 (属本周、本月、今年)
            RideHistoryPeriodSample(startDate: date(2026, 1, 1, 0, 0, 0), distanceMeters: 30_000, elevationGainMeters: 240),
            // 本周日 2026-01-04 23:59:59 (属本周、本月、今年)
            RideHistoryPeriodSample(startDate: date(2026, 1, 4, 23, 59, 59), distanceMeters: 10_000, elevationGainMeters: 80),
            // 下周一 2026-01-05 00:00:00 (不属本周，属 2026-01 本月与今年)
            RideHistoryPeriodSample(startDate: date(2026, 1, 5, 0, 0, 0), distanceMeters: 40_000, elevationGainMeters: 310),
            // 2026-03-10 (仅属今年)
            RideHistoryPeriodSample(startDate: date(2026, 3, 10, 9, 0, 0), distanceMeters: 60_000, elevationGainMeters: 520),
        ]

        let week = RideHistoryPeriodSummary.calculate(samples: samples, period: .week, referenceDate: reference, calendar: calendar)
        #expect(week.rideCount == 3)
        #expect(abs(week.totalDistanceKm - 60.0) < 1e-6)
        #expect(abs(week.totalElevationGainMeters - 470.0) < 1e-6)

        let month = RideHistoryPeriodSummary.calculate(samples: samples, period: .month, referenceDate: reference, calendar: calendar)
        #expect(month.rideCount == 3)
        #expect(abs(month.totalDistanceKm - 80.0) < 1e-6)
        #expect(abs(month.totalElevationGainMeters - 630.0) < 1e-6)

        let year = RideHistoryPeriodSummary.calculate(samples: samples, period: .year, referenceDate: reference, calendar: calendar)
        #expect(year.rideCount == 4)
        #expect(abs(year.totalDistanceKm - 140.0) < 1e-6)
        #expect(abs(year.totalElevationGainMeters - 1_150.0) < 1e-6)

        // 搜索过滤：标题、地名、多格式月份匹配，并防止 "2月" 误命中 12 月记录
        let decDate = date(2026, 12, 18, 7, 30, 0)
        #expect(RideHistorySearchFilter.matches(query: "   ", title: "太湖环线", locationName: "滨湖区, 中国", startDate: decDate, calendar: calendar))
        #expect(RideHistorySearchFilter.matches(query: "太湖", title: "太湖环线", locationName: "滨湖区, 中国", startDate: decDate, calendar: calendar))
        #expect(RideHistorySearchFilter.matches(query: "滨湖区", title: "太湖环线", locationName: "滨湖区, 中国", startDate: decDate, calendar: calendar))
        #expect(RideHistorySearchFilter.matches(query: "2026-12", title: "太湖环线", locationName: nil, startDate: decDate, calendar: calendar))
        #expect(RideHistorySearchFilter.matches(query: "12月", title: "太湖环线", locationName: nil, startDate: decDate, calendar: calendar))
        #expect(RideHistorySearchFilter.matches(query: "2026年12月", title: "太湖环线", locationName: nil, startDate: decDate, calendar: calendar))
        #expect(RideHistorySearchFilter.matches(query: "太湖 12月", title: "太湖环线", locationName: "滨湖区", startDate: decDate, calendar: calendar))
        #expect(!RideHistorySearchFilter.matches(query: "2月", title: "太湖环线", locationName: "滨湖区", startDate: decDate, calendar: calendar))
        #expect(!RideHistorySearchFilter.matches(query: "2026-02", title: "太湖环线", locationName: "滨湖区", startDate: decDate, calendar: calendar))

        // 海拔搓擦浮标坡度格式化：1.0% 静音死区 + 中文“上坡/下坡”清晰读数
        let flatPoint = TestSupport.makeTrackPoint(timestamp: decDate, altitude: 42.1, speed: 6.0)
        let climbPoint = TestSupport.makeTrackPoint(timestamp: decDate, altitude: 128.2, speed: 6.0)
        let descentPoint = TestSupport.makeTrackPoint(timestamp: decDate, altitude: 95.0, speed: 6.0)
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(0.0) == nil)
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(0.1) == nil)
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(-0.7) == nil)
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(0.99) == nil)
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(.nan) == nil)
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(1.0) == "上坡 1.0%")
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(3.24) == "上坡 3.2%")
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(-2.41) == "下坡 2.4%")
        #expect(ChartScrubCalloutLayout.formatScrubGradeLabel(-30.0) == "下坡 25.0%")
        #expect(ChartScrubCalloutLayout.formatScrubValue(for: flatPoint, metric: .altitude, gradePercent: 0.1) == "42 m")
        #expect(ChartScrubCalloutLayout.formatScrubValue(for: flatPoint, metric: .altitude, gradePercent: -0.7) == "42 m")
        #expect(ChartScrubCalloutLayout.formatScrubValue(for: climbPoint, metric: .altitude, gradePercent: 3.2) == "128 m · 上坡 3.2%")
        #expect(ChartScrubCalloutLayout.formatScrubValue(for: descentPoint, metric: .altitude, gradePercent: -2.4) == "95 m · 下坡 2.4%")
        #expect(ChartScrubCalloutLayout.formatScrubValue(for: climbPoint, metric: .altitude) == "128 m")
    }
}

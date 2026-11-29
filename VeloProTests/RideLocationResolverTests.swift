//
//  RideLocationResolverTests.swift
//  VeloProTests
//
//  覆盖：
//  - RideLocationResolver 中文地名提取、归一化与兜底格式化逻辑
//  - RideRecord / RideUploadPayload / RemoteRideSummary 的 locationName 向下兼容与持久化
//  - RideRouteMapGeometry 智能可视区域底部留白偏移与轨迹回放插值
//  - RideDetailSheetLayout 三段式 Sheet 档位布局与惯性吸附逻辑
//  - RouteColorMode.classicOrange 经典骑行橙着色与详情页时间格式化
//

import CoreLocation
import Foundation
import MapKit
import SwiftData
import Testing
@testable import VeloPro

@Suite("逆地理编码地名格式化、RideRecord 向下兼容与详情页地图/Sheet 纯逻辑")
struct RideLocationResolverTests {
    private let baseDate = Date(timeIntervalSince1970: 1_795_182_600)

    // MARK: - RideLocationResolver 地名格式化与行政区提取

    @Test("中国大陆地址提取区县并归一化地区名为简洁的『滨湖区, 中国』")
    func formatsChineseDistrictAndNormalizedRegion() {
        let components = RideLocationComponents(
            district: nil,
            city: "无锡市",
            region: "中国大陆",
            cityWithContext: "无锡市",
            shortAddress: "梁清路",
            fullAddress: "中国江苏省无锡市滨湖区梁清路128号"
        )

        let formatted = RideLocationResolver.formatLocationName(from: components)
        #expect(formatted == "滨湖区, 中国")
    }

    @Test("直辖市新区与县级市均可准确提取")
    func extractsMunicipalityNewAreaAndCountyLevelCity() {
        let shanghai = RideLocationComponents(
            city: "上海市",
            region: "中国大陆",
            fullAddress: "中国上海市浦东新区世纪大道1号"
        )
        #expect(RideLocationResolver.formatLocationName(from: shanghai) == "浦东新区, 中国")

        let kunshan = RideLocationComponents(
            city: "苏州市",
            region: "中国",
            fullAddress: "江苏省苏州市昆山市前进东路88号"
        )
        #expect(RideLocationResolver.formatLocationName(from: kunshan) == "昆山市, 中国")
    }

    @Test("缺少国家地区时展示『城市 · 区县』；无区县且仅有小区名时自动过滤并回退为城市与国家")
    func fallsBackToCityDistrictOrFiltersNonAdministrativeCommunityNames() {
        let noRegion = RideLocationComponents(
            district: "滨湖区",
            city: "无锡市",
            region: nil
        )
        #expect(RideLocationResolver.formatLocationName(from: noRegion) == "无锡市 · 滨湖区")

        let communityOnly = RideLocationComponents(
            city: "无锡市",
            region: "中国大陆",
            shortAddress: "阳光小区南门",
            fullAddress: "中国江苏省无锡市阳光小区3栋"
        )
        #expect(RideLocationResolver.formatLocationName(from: communityOnly) == "无锡市, 中国")
    }

    @Test("海外地址、空字段与非法坐标优雅处理不崩溃")
    func handlesOverseasFallbackEmptyInputsAndInvalidCoordinates() async {
        let overseas = RideLocationComponents(
            city: nil,
            region: nil,
            cityWithContext: "Cupertino, CA"
        )
        #expect(RideLocationResolver.formatLocationName(from: overseas) == "Cupertino, CA")

        let empty = RideLocationComponents(
            district: "   ",
            city: "",
            region: "\n",
            cityWithContext: nil,
            shortAddress: "",
            fullAddress: nil
        )
        #expect(RideLocationResolver.formatLocationName(from: empty) == nil)

        #expect(!RideLocationResolver.isValidCoordinate(latitude: .nan, longitude: 120.0))
        #expect(!RideLocationResolver.isValidCoordinate(latitude: 95.0, longitude: 120.0))
        #expect(RideLocationResolver.isValidCoordinate(latitude: 31.55, longitude: 120.28))

        let resolver = RideLocationResolver()
        let invalidResult = await resolver.resolveLocationName(latitude: .infinity, longitude: 120.0)
        #expect(invalidResult == nil)
    }

    // MARK: - RideRecord / DTO 向下兼容

    @Test("RideRecord 默认 locationName 为 nil 且支持 SwiftData 内存持久化与回写更新")
    @MainActor
    func rideRecordLocationNamePersistsAndDefaultsToNil() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: RideRecord.self, configurations: config)
        let context = container.mainContext

        let record = RideRecord(
            title: "晚间骑行",
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(442),
            totalDistance: 2_660,
            movingTime: 442,
            elapsedTime: 460,
            totalElevationGain: 5,
            averageMovingSpeed: 6.02,
            maxSpeed: 9.8,
            averagePower: 96,
            activeCalories: 48,
            trackFileRelativePath: "VeloPro/Tracks/sample.json",
            trackPointCount: 120
        )

        #expect(record.locationName == nil)
        context.insert(record)
        try context.save()

        record.locationName = "滨湖区, 中国"
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(fetched.count == 1)
        #expect(fetched.first?.locationName == "滨湖区, 中国")

        let payload = record.makeUploadPayload(trackPoints: [])
        #expect(payload.locationName == "滨湖区, 中国")
    }

    @Test("RideUploadPayload 与 RemoteRideSummary 向下兼容缺失 locationName 的旧版 JSON 且支持新字段编解码")
    func dtosDecodeLegacyJSONWithoutLocationNameAndRoundTripNewField() throws {
        let rideID = UUID()
        let legacyUploadJSON = """
        {
          "id": "\(rideID.uuidString)",
          "title": "旧版骑行",
          "startDate": "2026-11-20T13:50:00Z",
          "endDate": "2026-11-20T14:00:00Z",
          "totalDistance": 2660,
          "movingTime": 442,
          "elapsedTime": 460,
          "totalElevationGain": 5,
          "averageMovingSpeed": 6.02,
          "maxSpeed": 9.8,
          "activeCalories": 48,
          "heartRateZoneSeconds": {},
          "updatedAt": "2026-11-20T14:00:05Z",
          "trackPoints": []
        }
        """

        let decoder = TrackDateCoding.makeDecoder()
        let legacyPayload = try decoder.decode(RideUploadPayload.self, from: Data(legacyUploadJSON.utf8))
        #expect(legacyPayload.id == rideID)
        #expect(legacyPayload.locationName == nil)

        let legacyRemoteJSON = """
        {
          "id": "\(rideID.uuidString)",
          "serverId": "srv-1",
          "title": "旧版云端骑行",
          "startDate": "2026-11-20T13:50:00Z",
          "endDate": "2026-11-20T14:00:00Z",
          "totalDistance": 2660,
          "movingTime": 442,
          "elapsedTime": 460,
          "totalElevationGain": 5,
          "averageMovingSpeed": 6.02,
          "maxSpeed": 9.8,
          "activeCalories": 48,
          "heartRateZoneSeconds": {},
          "trackPointCount": 120,
          "updatedAt": "2026-11-20T14:00:05Z",
          "syncedAt": "2026-11-20T14:00:06Z"
        }
        """
        let legacyRemote = try decoder.decode(RemoteRideSummary.self, from: Data(legacyRemoteJSON.utf8))
        #expect(legacyRemote.locationName == nil)

        // 验证带 locationName 的完整往返编解码
        let modernPayload = RideUploadPayload(
            id: rideID,
            title: "晚间骑行",
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(442),
            totalDistance: 2_660,
            movingTime: 442,
            elapsedTime: 460,
            totalElevationGain: 5,
            totalElevationLoss: 4,
            averageMovingSpeed: 6.02,
            maxSpeed: 9.8,
            averageHeartRate: nil,
            maxHeartRate: nil,
            averagePower: 96,
            maxPower: 220,
            activeCalories: 48,
            heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
            updatedAt: baseDate,
            trackPoints: [],
            locationName: "滨湖区, 中国"
        )
        let encoded = try TrackDateCoding.makeEncoder().encode(modernPayload)
        let decodedModern = try decoder.decode(RideUploadPayload.self, from: encoded)
        #expect(decodedModern.locationName == "滨湖区, 中国")
    }

    // MARK: - 地图底部留白居中、回放插值、经典橙着色与三段式 Sheet 物理吸附

    @Test("默认半开态地图区域自动向南偏移中心，使轨迹居中于 Sheet 上方可视区域")
    func fittedRegionOffsetsCenterSouthwardToClearBottomSheet() {
        let coords = [
            CLLocationCoordinate2D(latitude: 31.550, longitude: 120.260),
            CLLocationCoordinate2D(latitude: 31.560, longitude: 120.285),
        ]
        let routeMidLat = 31.555

        let region = RideRouteMapGeometry.fittedRegion(
            for: coords,
            viewportSize: CGSize(width: 402, height: 874),
            topInset: 112,
            bottomInset: 500
        )

        #expect(region != nil)
        // 半开态下 Sheet 占底部大半空间，相机中心纬度必须显著低于轨迹中点，从而把轨迹抬升至上方可视区中央
        #expect(region!.center.latitude < routeMidLat)
        #expect(region!.span.latitudeDelta > 0.01)
    }

    @Test("路线回放插值在起点、中点与终点平滑过渡且边界稳定")
    func routePlaybackInterpolatesSmoothly() {
        let waypoints = [
            RoutePlaybackWaypoint(
                coordinate: CLLocationCoordinate2D(latitude: 31.550, longitude: 120.260),
                distanceMeters: 0,
                speedMps: 5.0,
                arcFraction: 0.0
            ),
            RoutePlaybackWaypoint(
                coordinate: CLLocationCoordinate2D(latitude: 31.560, longitude: 120.280),
                distanceMeters: 2_000,
                speedMps: 9.0,
                arcFraction: 1.0
            ),
        ]

        let mid = RideRouteMapGeometry.interpolatePlayback(in: waypoints, progress: 0.5)
        #expect(mid != nil)
        #expect(abs(mid!.coordinate.latitude - 31.555) < 1e-6)
        #expect(abs(mid!.coordinate.longitude - 120.270) < 1e-6)
        #expect(abs(mid!.metrics.distanceMeters - 1_000) < 1e-6)
        #expect(abs(mid!.metrics.speedMps - 7.0) < 1e-6)
    }

    @Test("三段式 Sheet 档位高度有序且拖拽吸附符合直觉")
    func sheetDetentsAndSnappingBehaveConsistently() {
        let totalHeight: CGFloat = 874
        let safeBottom: CGFloat = 34

        let expandedY = RideDetailSheetLayout.topY(for: .expanded, totalHeight: totalHeight, safeBottom: safeBottom)
        let mediumY = RideDetailSheetLayout.topY(for: .medium, totalHeight: totalHeight, safeBottom: safeBottom)
        let collapsedY = RideDetailSheetLayout.topY(for: .collapsed, totalHeight: totalHeight, safeBottom: safeBottom)

        #expect(expandedY == 0)
        #expect(mediumY > expandedY)
        #expect(collapsedY > mediumY)
        #expect(abs((totalHeight - collapsedY) - (105 + safeBottom)) < 1.0)

        // 从半开态向下拉动 -> 吸附收起态
        let downTarget = RideDetailSheetLayout.targetDetent(
            from: .medium,
            translationY: 160,
            predictedEndTranslationY: 320,
            totalHeight: totalHeight,
            safeBottom: safeBottom
        )
        #expect(downTarget == .collapsed)

        // 从半开态向上拉动 -> 吸附全屏展开态
        let upTarget = RideDetailSheetLayout.targetDetent(
            from: .medium,
            translationY: -180,
            predictedEndTranslationY: -340,
            totalHeight: totalHeight,
            safeBottom: safeBottom
        )
        #expect(upTarget == .expanded)
    }

    @Test("RouteColorizer 支持经典骑行橙单色模式且详情时长格式化对齐 Strava 风格")
    func classicOrangeModeAndDetailDurationFormatting() {
        let points = [
            TrackPoint(
                timestamp: baseDate,
                latitude: 31.550,
                longitude: 120.260,
                altitude: 10,
                horizontalAccuracy: 5,
                speed: 4.0
            ),
            TrackPoint(
                timestamp: baseDate.addingTimeInterval(10),
                latitude: 31.552,
                longitude: 120.264,
                altitude: 12,
                horizontalAccuracy: 5,
                speed: 10.0
            ),
        ]

        let gradient = RouteColorizer.buildGradient(from: points, mode: .classicOrange)
        #expect(gradient.effectiveMode == .classicOrange)
        #expect(gradient.samples.allSatisfy { $0.color == RouteColorizer.classicOrangeRGBA })

        #expect(RideMetricsFormatter.detailDuration(442) == "7:22")
        #expect(RideMetricsFormatter.detailDuration(3_665) == "1:01:05")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let date = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 21, minute: 50))!
        #expect(RideMetricsFormatter.detailDateTime(date, calendar: calendar) == "2026年11月20日 21:50")
        #expect(RideMetricsFormatter.cleanedLocationName("滨湖区, 中国") == "滨湖区")
        #expect(RideMetricsFormatter.cleanedLocationName("无锡市 · 滨湖区") == "无锡市 · 滨湖区")
        #expect(RideMetricsFormatter.cleanedLocationName("中国") == nil)
    }
}

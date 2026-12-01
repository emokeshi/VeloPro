//
//  RideSharePosterTests.swift
//  VeloProTests
//
//  骑行海报工坊第 1 步专项单元测试：
//  1. RideShareGeometryBuilder：cos(lat) 经度等比投影校正、0/单点/重合/大点数抽稀与海拔剖面归一化
//  2. RideSharePosterPayload：含/不含踏频与心率的智能默认指标选择、日期星期与隐私区县格式化
//  3. RideShareMapSnapshotService：单次 GCJ-02 视口居中偏移、内存缓存与内存告警淘汰
//  4. RideSharePosterExporter：6 套模板 × (4:5 / 9:16) @3x 精确像素尺寸（1200×1500 / 1080×1920）与 PNG 头校验
//

import CoreGraphics
import CoreLocation
import Foundation
import MapKit
import Synchronization
import Testing
import UIKit
@testable import VeloPro

@Suite("骑行海报工坊引擎、地图快照与 @3x 导出")
struct RideSharePosterTests {

    // MARK: - 测试夹具

    private static func makeTrackPoint(
        offsetSeconds: TimeInterval,
        latitude: Double,
        longitude: Double,
        altitude: Double = 25.0,
        distanceFromStart: Double = 0.0
    ) -> TrackPoint {
        TrackPoint(
            timestamp: Date(timeIntervalSince1970: 1_796_081_520 + offsetSeconds),
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            horizontalAccuracy: 5.0,
            speed: 8.2,
            heartRate: 148,
            estimatedPower: 185.0,
            grade: 0.4,
            distanceFromStart: distanceFromStart,
            cadence: 86
        )
    }

    private static func makeLoopTrack(count: Int = 120) -> [TrackPoint] {
        let baseLat = 31.5400
        let baseLon = 120.2650
        return (0..<count).map { index in
            let progress = Double(index) / Double(max(1, count - 1))
            let angle = progress * 2.0 * .pi
            let lat = baseLat + sin(angle) * 0.012
            let lon = baseLon + cos(angle) * 0.018
            let altitude = 18.0 + sin(progress * .pi) * 65.0 + cos(progress * 3.0 * .pi) * 6.0
            return makeTrackPoint(
                offsetSeconds: Double(index) * 10.0,
                latitude: lat,
                longitude: lon,
                altitude: altitude,
                distanceFromStart: progress * 18_600.0
            )
        }
    }

    private static func makeFixedCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return calendar
    }

    private static func makeSolidUIImage(size: CGSize, color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    // MARK: - 1. 轨迹几何与海拔剖面归一化

    @Test("经纬度投影严格按 cos(meanLatitude) 校正东西向拉伸，绝不变形")
    func routeGeometryAppliesCosineLatitudeAspectCorrection() {
        // 在北纬 60° 附近构造经度跨度 = 纬度跨度 = 0.10° 的轨迹：cos(60°) = 0.5，真实宽高比应约等于 0.5
        let points = [
            Self.makeTrackPoint(offsetSeconds: 0, latitude: 59.95, longitude: 10.00),
            Self.makeTrackPoint(offsetSeconds: 10, latitude: 60.05, longitude: 10.10),
        ]

        let geometry = RideShareGeometryBuilder.buildRouteGeometry(from: points)

        #expect(geometry.hasDrawablePath)
        #expect(geometry.points.count == 2)
        #expect(abs(geometry.projectedAspectRatio - 0.5) < 0.01)
        #expect(abs(geometry.normalizedHeight - 1.0) < 1e-6)
        #expect(abs(geometry.normalizedWidth - 0.5) < 0.01)

        // 水平方向应在 [0, 1] 中居中（0.25 -> 0.75），且最北点 y = 0、最南点 y = 1
        let start = geometry.points[0]
        let end = geometry.points[1]
        #expect(abs(start.x - 0.25) < 0.01)
        #expect(abs(end.x - 0.75) < 0.01)
        #expect(abs(start.y - 1.0) < 1e-6)
        #expect(abs(end.y - 0.0) < 1e-6)
    }

    @Test("0 点、单点、完全重合点与大点数轨迹安全归一化且绝不除零")
    func routeGeometryHandlesEmptySingleCoincidentAndLargeTracksSafely() {
        // 0 点
        let empty = RideShareGeometryBuilder.buildRouteGeometry(from: [])
        #expect(empty.points.isEmpty)
        #expect(!empty.hasDrawablePath)
        #expect(!empty.isSinglePoint)

        // 单点
        let single = RideShareGeometryBuilder.buildRouteGeometry(from: [
            Self.makeTrackPoint(offsetSeconds: 0, latitude: 31.54, longitude: 120.26),
        ])
        #expect(single.points.count == 1)
        #expect(single.isSinglePoint)
        #expect(!single.hasDrawablePath)
        #expect(single.points[0] == RideShareNormalizedPoint(x: 0.5, y: 0.5))

        // 多点但全部坐标重合（防止 span == 0 除零产生 NaN）
        let coincident = RideShareGeometryBuilder.buildRouteGeometry(from: [
            Self.makeTrackPoint(offsetSeconds: 0, latitude: 31.54, longitude: 120.26),
            Self.makeTrackPoint(offsetSeconds: 5, latitude: 31.54, longitude: 120.26),
            Self.makeTrackPoint(offsetSeconds: 10, latitude: 31.54, longitude: 120.26),
        ])
        #expect(coincident.points.count == 1)
        #expect(coincident.isSinglePoint)
        #expect(coincident.points[0].x.isFinite && coincident.points[0].y.isFinite)

        // 超长 1200 点轨迹应抽稀至 <= 360 点，且全部归一化坐标合法
        let dense = Self.makeLoopTrack(count: 1_200)
        let normalizedDense = RideShareGeometryBuilder.buildRouteGeometry(from: dense)
        #expect(normalizedDense.hasDrawablePath)
        #expect(normalizedDense.points.count == RideShareGeometryBuilder.maxRoutePoints)
        for pt in normalizedDense.points {
            #expect(pt.x >= 0.0 && pt.x <= 1.0)
            #expect(pt.y >= 0.0 && pt.y <= 1.0)
        }
    }

    @Test("海拔剖面归一化上限 72 点，且平缓路况保持克制自然幅度")
    func elevationProfileNormalizesHillyAndFlatRoutesProperly() {
        // 空点与单点安全返回空剖面
        #expect(!RideShareGeometryBuilder.buildElevationProfile(from: []).isDrawable)
        #expect(!RideShareGeometryBuilder.buildElevationProfile(from: [
            Self.makeTrackPoint(offsetSeconds: 0, latitude: 31.54, longitude: 120.26, altitude: 12.0),
        ]).isDrawable)

        // 起伏山路（> 72 点）：抽稀至 72 点，y 处于 [0.14, 0.94] 且横轴从 0 单调到 1
        let hillyTrack = Self.makeLoopTrack(count: 300)
        let hillyProfile = RideShareGeometryBuilder.buildElevationProfile(from: hillyTrack)
        #expect(hillyProfile.isDrawable)
        #expect(hillyProfile.points.count == RideShareGeometryBuilder.maxElevationPoints)
        #expect(abs((hillyProfile.points.first?.x ?? -1) - 0.0) < 1e-6)
        #expect(abs((hillyProfile.points.last?.x ?? -1) - 1.0) < 1e-6)
        for pt in hillyProfile.points {
            #expect(pt.y >= 0.14 - 1e-6 && pt.y <= 0.94 + 1e-6)
        }

        // 平缓路况（仅 1.5m 微弱波动）：不应放大为 0.14...0.94 锯齿尖峰
        let flatTrack = (0..<40).map { index in
            Self.makeTrackPoint(
                offsetSeconds: Double(index) * 5.0,
                latitude: 31.54 + Double(index) * 0.0001,
                longitude: 120.26,
                altitude: 10.0 + (index.isMultiple(of: 2) ? 0.0 : 1.5),
                distanceFromStart: Double(index) * 40.0
            )
        }
        let flatProfile = RideShareGeometryBuilder.buildElevationProfile(from: flatTrack)
        #expect(flatProfile.isDrawable)
        let ys = flatProfile.points.map(\.y)
        let amplitude = (ys.max() ?? 0) - (ys.min() ?? 0)
        #expect(amplitude < 0.15)
    }

    // MARK: - 2. 智能指标选择、日期与隐私区县格式化

    @Test("载荷智能默认指标：含与不含踏频/心率时分别生成合理优选清单")
    func payloadSmartlySelectsMetricsWithAndWithoutCadenceAndHeartRate() {
        let calendar = Self.makeFixedCalendar()
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 7, minute: 32))!
        let track = Self.makeLoopTrack(count: 40)

        // 场景 A：同时拥有有效心率、踏频与功率
        let richSnapshot = RideShareRideSnapshot(
            title: "太湖晨骑",
            locationName: "滨湖区, 中国",
            startDate: startDate,
            totalDistance: 23_900,
            movingTime: 3_022,
            totalElevationGain: 312,
            averageMovingSpeed: 23_900.0 / 3_022.0,
            averagePower: 186,
            activeCalories: 540,
            averageCadence: 86,
            averageHeartRate: 152
        )
        let richPayload = RideSharePosterPayload.build(from: richSnapshot, trackPoints: track, calendar: calendar)

        #expect(richPayload.availableMetrics.contains(.averageCadence))
        #expect(richPayload.availableMetrics.contains(.averageHeartRate))
        #expect(richPayload.availableMetrics.contains(.averagePower))
        #expect(richPayload.defaultSelectedMetrics.count == 6)
        #expect(richPayload.defaultSelectedMetrics.contains(.averageCadence))
        #expect(richPayload.defaultSelectedMetrics.contains(.averageHeartRate))
        #expect(richPayload.metricItem(for: .averageCadence)?.formattedInline == "86 RPM")
        #expect(richPayload.metricItem(for: .averageHeartRate)?.formattedInline == "152 bpm")

        // 场景 B：无踏频、无心率、无功率
        let basicSnapshot = RideShareRideSnapshot(
            title: "城市通勤",
            locationName: "无锡市 · 滨湖区",
            startDate: startDate,
            totalDistance: 8_420,
            movingTime: 1_240,
            totalElevationGain: 42,
            averageMovingSpeed: 8_420.0 / 1_240.0,
            averagePower: nil,
            activeCalories: 198,
            averageCadence: nil,
            averageHeartRate: nil
        )
        let basicPayload = RideSharePosterPayload.build(from: basicSnapshot, trackPoints: track, calendar: calendar)

        #expect(!basicPayload.availableMetrics.contains(.averageCadence))
        #expect(!basicPayload.availableMetrics.contains(.averageHeartRate))
        #expect(!basicPayload.availableMetrics.contains(.averagePower))
        #expect(basicPayload.defaultSelectedMetrics.count >= 3 && basicPayload.defaultSelectedMetrics.count <= 6)
        #expect(!basicPayload.defaultSelectedMetrics.contains(.averageCadence))
        #expect(!basicPayload.defaultSelectedMetrics.contains(.averageHeartRate))
        #expect(basicPayload.defaultSelectedMetrics.contains(.calories))
    }

    @Test("日期星期与区县隐私格式化彻底剔除国家后缀、街道门牌与小区名")
    func payloadFormatsDateAndSanitizesPrivacyLocation() {
        let calendar = Self.makeFixedCalendar()
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 18, minute: 5))!

        let snapshot = RideShareRideSnapshot(
            title: "   ",
            locationName: "滨湖区, 中国",
            startDate: startDate,
            totalDistance: 12_000,
            movingTime: 1_800,
            totalElevationGain: 90,
            averageMovingSpeed: 6.67
        )
        let payload = RideSharePosterPayload.build(from: snapshot, trackPoints: [], calendar: calendar)

        #expect(payload.title == "户外骑行")
        #expect(payload.dateText == "2026.12.01")
        #expect(payload.weekdayText == "周二")
        #expect(payload.timeText == "18:05")
        #expect(payload.locationText == "滨湖区")
        #expect(payload.metaLine == "2026.12.01 周二 · 滨湖区")

        // 含街道门牌或小区名的极端输入必须脱敏至区县级
        #expect(RideSharePosterPayload.sanitizePrivacyLocation("江苏省无锡市滨湖区太湖大道188号") == "滨湖区")
        #expect(RideSharePosterPayload.sanitizePrivacyLocation("浦东新区 · 世纪大道100号某小区") == "浦东新区")
        #expect(RideSharePosterPayload.sanitizePrivacyLocation("无锡市 · 滨湖区") == "无锡市 · 滨湖区")
        #expect(RideSharePosterPayload.sanitizePrivacyLocation("  ") == nil)
        #expect(RideSharePosterPayload.sanitizePrivacyLocation(nil) == nil)
    }

    // MARK: - 3. 地图快照服务：坐标纠偏、构图偏移与内存告警淘汰

    @Test("海报地图视口严格遵循单次 GCJ-02 纠偏，并按底部留白自动南移相机中心")
    func mapSnapshotFittedRegionAppliesGcj02OnceAndShiftsCenterForBottomTypography() {
        let track = [
            Self.makeTrackPoint(offsetSeconds: 0, latitude: 31.5300, longitude: 120.2500),
            Self.makeTrackPoint(offsetSeconds: 60, latitude: 31.5500, longitude: 120.2800),
        ]
        let gcjStart = ChinaCoordinateConverter.wgs84ToGcj02(latitude: 31.5300, longitude: 120.2500)
        let gcjEnd = ChinaCoordinateConverter.wgs84ToGcj02(latitude: 31.5500, longitude: 120.2800)
        let expectedRouteMidLat = (gcjStart.latitude + gcjEnd.latitude) * 0.5
        let expectedRouteMidLon = (gcjStart.longitude + gcjEnd.longitude) * 0.5

        let centeredRegion = RideShareMapSnapshotService.fittedRegion(
            for: track,
            targetSize: RideShareAspectRatio.portrait4x5.canvasSize,
            framing: .centeredCard
        )
        let editorialRegion = RideShareMapSnapshotService.fittedRegion(
            for: track,
            targetSize: RideShareAspectRatio.portrait4x5.canvasSize,
            framing: .editorialBottomSafe
        )

        #expect(centeredRegion != nil)
        #expect(editorialRegion != nil)

        // 对称边距时，视口中心严格对齐单次 GCJ-02 轨迹中点
        #expect(abs((centeredRegion?.center.latitude ?? 0) - expectedRouteMidLat) < 1e-6)
        #expect(abs((centeredRegion?.center.longitude ?? 0) - expectedRouteMidLon) < 1e-6)

        // 底部留白大于顶部时，视口中心向南偏移（纬度更小），让轨迹落在画面偏上视觉黄金区
        #expect((editorialRegion?.center.latitude ?? 0) < expectedRouteMidLat - 0.002)
        #expect(abs((editorialRegion?.center.longitude ?? 0) - expectedRouteMidLon) < 1e-6)
    }

    @Test("地图快照服务支持内存缓存命中、内存警告淘汰与不足 2 点安全降级")
    func mapSnapshotServiceCachesEvictsOnMemoryWarningAndFallsBackGracefully() async {
        let center = NotificationCenter()
        let renderCalls = Mutex<Int>(0)
        let stubImage = Self.makeSolidUIImage(size: CGSize(width: 40, height: 50), color: .darkGray)

        let service = RideShareMapSnapshotService(
            notificationCenter: center,
            maxMemoryEntries: 8,
            renderer: { _, _, _, _, _ in
                renderCalls.withLock { $0 += 1 }
                return stubImage
            }
        )

        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_796_081_520)

        // 少于 2 个轨迹点直接返回 nil 且不触发渲染
        let emptyResult = await service.snapshot(
            rideID: rideID,
            updatedAt: updatedAt,
            trackPoints: [Self.makeTrackPoint(offsetSeconds: 0, latitude: 31.54, longitude: 120.26)],
            style: .satelliteNoLabels,
            aspectRatio: .portrait4x5,
            framing: .editorialBottomSafe
        )
        #expect(emptyResult == nil)
        #expect(renderCalls.withLock { $0 } == 0)

        let track = Self.makeLoopTrack(count: 24)
        let first = await service.snapshot(
            rideID: rideID,
            updatedAt: updatedAt,
            trackPoints: track,
            style: .satelliteNoLabels,
            aspectRatio: .portrait4x5,
            framing: .editorialBottomSafe
        )
        let second = await service.snapshot(
            rideID: rideID,
            updatedAt: updatedAt,
            trackPoints: track,
            style: .satelliteNoLabels,
            aspectRatio: .portrait4x5,
            framing: .editorialBottomSafe
        )
        #expect(first != nil)
        #expect(second != nil)
        #expect(renderCalls.withLock { $0 } == 1)
        #expect(service.memoryCacheCount == 1)

        // 模拟系统内存警告，内存缓存应立即清空
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(service.memoryCacheCount == 0)
    }

    // MARK: - 4. @3x 全模板渲染导出与 PNG 文件校验

    @Test("6 套模板分别在 4:5 (1200×1500) 与 9:16 (1080×1920) 导出精确像素尺寸与合法 PNG 头")
    @MainActor
    func exporterRendersAllTemplatesInBothAspectRatiosAtExact3xPixelDimensions() throws {
        let calendar = Self.makeFixedCalendar()
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 7, minute: 32))!
        let track = Self.makeLoopTrack(count: 100)
        let snapshot = RideShareRideSnapshot(
            title: "环太湖十八湾拉练",
            locationName: "滨湖区, 中国",
            startDate: startDate,
            totalDistance: 42_680,
            movingTime: 5_120,
            totalElevationGain: 486,
            averageMovingSpeed: 42_680.0 / 5_120.0,
            averagePower: 214,
            activeCalories: 1_045,
            averageCadence: 88,
            averageHeartRate: 156
        )
        let payload = RideSharePosterPayload.build(from: snapshot, trackPoints: track, calendar: calendar)
        let sampleMap = Self.makeSolidUIImage(size: CGSize(width: 400, height: 500), color: .darkGray)
        let samplePhoto = Self.makeSolidUIImage(size: CGSize(width: 400, height: 500), color: .brown)

        for template in RideSharePosterTemplate.allCases {
            for ratio in RideShareAspectRatio.allCases {
                let config = RideSharePosterConfiguration.defaultConfiguration(
                    for: payload,
                    template: template,
                    aspectRatio: ratio
                )
                let result = try RideSharePosterExporter.renderPoster(
                    payload: payload,
                    configuration: config,
                    mapImage: template.requiredMapSnapshotStyle != nil ? sampleMap : nil,
                    userPhoto: template == .photoStory ? samplePhoto : nil
                )

                #expect(result.pixelWidth == ratio.exportPixelWidth)
                #expect(result.pixelHeight == ratio.exportPixelHeight)
                #expect(result.image.scale == 3.0)
                #expect(result.image.cgImage?.width == ratio.exportPixelWidth)
                #expect(result.image.cgImage?.height == ratio.exportPixelHeight)
                #expect(result.pngData.count > 1_024)
                #expect(Array(result.pngData.prefix(8)) == RideSharePosterExporter.pngSignature)
            }
        }
    }

    @Test("碳黑藏书票、无图照片封面与临时 PNG 文件导出及相册权限文案配置完备")
    @MainActor
    func exporterHandlesCarbonToneFallbackPhotoTempFileAndInfoPlistKey() throws {
        let calendar = Self.makeFixedCalendar()
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 6, minute: 45))!
        let payload = RideSharePosterPayload.build(
            from: RideShareRideSnapshot(
                title: "夜骑巡航",
                locationName: "滨湖区",
                startDate: startDate,
                totalDistance: 15_200,
                movingTime: 2_100,
                totalElevationGain: 80,
                averageMovingSpeed: 7.24,
                activeCalories: 360
            ),
            trackPoints: Self.makeLoopTrack(count: 30),
            calendar: calendar
        )

        // 纸白藏书票切换碳黑画布 + 照片封面未选图回落碳黑底均应稳定输出精确尺寸
        let carbonPaperConfig = RideSharePosterConfiguration(
            template: .paperPrint,
            aspectRatio: .portrait4x5,
            surfaceTone: .carbonDark,
            selectedMetrics: payload.defaultSelectedMetrics,
            showsWatermark: false
        )
        let carbonResult = try RideSharePosterExporter.renderPoster(
            payload: payload,
            configuration: carbonPaperConfig
        )
        #expect(carbonResult.pixelWidth == 1_200)
        #expect(carbonResult.pixelHeight == 1_500)

        let fallbackPhotoConfig = RideSharePosterConfiguration(
            template: .photoStory,
            aspectRatio: .story9x16,
            surfaceTone: .carbonDark,
            selectedMetrics: payload.defaultSelectedMetrics,
            showsWatermark: true
        )
        let fallbackResult = try RideSharePosterExporter.renderPoster(
            payload: payload,
            configuration: fallbackPhotoConfig,
            userPhoto: nil
        )
        #expect(fallbackResult.pixelWidth == 1_080)
        #expect(fallbackResult.pixelHeight == 1_920)

        // 临时分享文件命名与原子落盘
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProPosterTests_\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let filename = RideSharePosterExporter.suggestedFilename(for: startDate, calendar: calendar)
        #expect(filename == "VeloPro_20261201_0645.png")

        let fileURL = try RideSharePosterExporter.writeTemporaryPNGFile(
            fallbackResult.pngData,
            date: startDate,
            calendar: calendar,
            directory: tempDir
        )
        #expect(fileURL.lastPathComponent == filename)
        let diskData = try Data(contentsOf: fileURL)
        #expect(diskData == fallbackResult.pngData)

        // 验证宿主包 Info.plist 已声明相册仅写入权限文案
        let usage = Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") as? String
        #expect(usage?.isEmpty == false)
    }
}

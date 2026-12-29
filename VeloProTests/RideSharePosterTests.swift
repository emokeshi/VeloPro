//
//  RideSharePosterTests.swift
//  VeloProTests
//
//  骑行海报工坊第 1 步专项单元测试：
//  1. RideShareGeometryBuilder：cos(lat) 经度等比投影校正、0/单点/重合/大点数抽稀与海拔剖面归一化
//  2. RideSharePosterPayload：含/不含踏频与心率的智能默认指标选择、日期星期与隐私区县格式化
//  3. RideShareMapSnapshotService：单次 GCJ-02 视口居中偏移、内存缓存与内存告警淘汰
//  4. RideSharePosterExporter：7 套模板 × (4:5 / 9:16) @3x 精确像素尺寸（1200×1500 / 1080×1920）与 PNG 头校验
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
        distanceFromStart: Double = 0.0,
        cadence: Int? = 86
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
            cadence: cadence
        )
    }

    private static func makeLoopTrack(count: Int = 120, cadence: Int? = 86) -> [TrackPoint] {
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
                distanceFromStart: progress * 18_600.0,
                cadence: cadence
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
        let basicPayload = RideSharePosterPayload.build(
            from: basicSnapshot,
            trackPoints: Self.makeLoopTrack(count: 40, cadence: nil),
            calendar: calendar
        )

        #expect(!basicPayload.availableMetrics.contains(.averageCadence))
        #expect(!basicPayload.availableMetrics.contains(.averageHeartRate))
        #expect(!basicPayload.availableMetrics.contains(.averagePower))
        #expect(!basicPayload.availableMetrics.contains(.dominantGear))
        #expect(!basicPayload.availableMetrics.contains(.totalShifts))
        #expect(basicPayload.defaultSelectedMetrics.count >= 3 && basicPayload.defaultSelectedMetrics.count <= 6)
        #expect(!basicPayload.defaultSelectedMetrics.contains(.averageCadence))
        #expect(!basicPayload.defaultSelectedMetrics.contains(.averageHeartRate))
        #expect(basicPayload.defaultSelectedMetrics.contains(.calories))

        // 场景 C：持久化 averageCadence 缺失时从轨迹兜底重算非零均踏频，并开放 Di2 主力齿比/换挡指标
        let di2AndCadenceTrack: [TrackPoint] = [
            TrackPoint(timestamp: startDate, latitude: 31.5400, longitude: 120.2600, altitude: 12, horizontalAccuracy: 5, speed: 8.5, distanceFromStart: 0, cadence: 84, rearGearIndex: 7, frontGearTeeth: 52, rearGearTeeth: 17),
            TrackPoint(timestamp: startDate.addingTimeInterval(1), latitude: 31.5401, longitude: 120.2601, altitude: 12, horizontalAccuracy: 5, speed: 8.5, distanceFromStart: 8.5, cadence: 0, rearGearIndex: 7, frontGearTeeth: 52, rearGearTeeth: 17),
            TrackPoint(timestamp: startDate.addingTimeInterval(2), latitude: 31.5402, longitude: 120.2602, altitude: 12, horizontalAccuracy: 5, speed: 9.0, distanceFromStart: 17.5, cadence: 92, rearGearIndex: 7, frontGearTeeth: 52, rearGearTeeth: 17),
            TrackPoint(timestamp: startDate.addingTimeInterval(3), latitude: 31.5403, longitude: 120.2603, altitude: 12, horizontalAccuracy: 5, speed: 9.5, distanceFromStart: 27.0, cadence: 94, rearGearIndex: 8, frontGearTeeth: 52, rearGearTeeth: 15),
        ]
        let fallbackPayload = RideSharePosterPayload.build(
            from: basicSnapshot,
            trackPoints: di2AndCadenceTrack,
            calendar: calendar
        )
        #expect(fallbackPayload.availableMetrics.contains(.averageCadence))
        #expect(fallbackPayload.metricItem(for: .averageCadence)?.value == "90")
        #expect(fallbackPayload.availableMetrics.contains(.dominantGear))
        #expect(fallbackPayload.availableMetrics.contains(.totalShifts))
        #expect(fallbackPayload.metricItem(for: .dominantGear)?.formattedInline == "52×17T")
        #expect(fallbackPayload.metricItem(for: .totalShifts)?.formattedInline == "1 次")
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

        #expect(!payload.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(payload.dateText == "2026.12.01")
        #expect(!payload.weekdayText.isEmpty)
        #expect(payload.timeText == "18:05")
        #expect(payload.locationText == "滨湖区")
        #expect(payload.metaLine.contains("2026.12.01") && payload.metaLine.contains("滨湖区"))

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

    @Test("地图快照服务支持内存缓存命中、黑白路网风格键严格隔离、内存警告淘汰与不足 2 点安全降级")
    func mapSnapshotServiceCachesEvictsOnMemoryWarningAndFallsBackGracefully() async {
        let center = NotificationCenter()
        let renderCalls = Mutex<Int>(0)
        let renderedStyles = Mutex<[RideShareMapSnapshotStyle]>([])

        let service = RideShareMapSnapshotService(
            notificationCenter: center,
            maxMemoryEntries: 8,
            renderer: { _, style, _, size, _ in
                renderCalls.withLock { $0 += 1 }
                renderedStyles.withLock { $0.append(style) }
                let color: UIColor = style == .lightRoadNetwork ? .white : .darkGray
                return Self.makeSolidUIImage(size: size, color: color)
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
            style: .darkRoadNetwork,
            aspectRatio: .portrait4x5,
            framing: .midnightBottomSafe
        )
        let second = await service.snapshot(
            rideID: rideID,
            updatedAt: updatedAt,
            trackPoints: track,
            style: .darkRoadNetwork,
            aspectRatio: .portrait4x5,
            framing: .midnightBottomSafe
        )
        #expect(first != nil)
        #expect(second != nil)
        #expect(renderCalls.withLock { $0 } == 1)
        #expect(service.memoryCacheCount == 1)

        // 同一骑行与尺寸下切换为「白色路网」(.lightRoadNetwork)，绝不串用午夜路网缓存
        let lightRoad = await service.snapshot(
            rideID: rideID,
            updatedAt: updatedAt,
            trackPoints: track,
            style: .lightRoadNetwork,
            aspectRatio: .portrait4x5,
            framing: .midnightBottomSafe
        )
        #expect(lightRoad != nil)
        #expect(first !== lightRoad)
        #expect(renderCalls.withLock { $0 } == 2)
        #expect(renderedStyles.withLock { $0 } == [.darkRoadNetwork, .lightRoadNetwork])
        #expect(service.memoryCacheCount == 2)

        // 模拟系统内存警告，内存缓存应立即清空
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(service.memoryCacheCount == 0)
    }

    // MARK: - 4. @3x 全模板渲染导出与 PNG 文件校验

    @Test("7 套模板（含白色路网与午夜路网双生）分别在 4:5 (1200×1500) 与 9:16 (1080×1920) 导出精确像素尺寸与合法 PNG 头")
    @MainActor
    func exporterRendersAllTemplatesInBothAspectRatiosAtExact3xPixelDimensions() throws {
        // 验证 7 套模板完整存在，且「白色路网」紧邻「午夜路网」呈现并严格区分快照风格
        let allTemplates = RideSharePosterTemplate.allCases
        #expect(allTemplates.count == 7)
        let midnightIndex = try #require(allTemplates.firstIndex(of: .midnightMinimalMap))
        let whiteIndex = try #require(allTemplates.firstIndex(of: .whiteMinimalMap))
        #expect(abs(whiteIndex - midnightIndex) == 1)
        #expect(RideSharePosterTemplate.midnightMinimalMap.requiredMapSnapshotStyle == .darkRoadNetwork)
        #expect(RideSharePosterTemplate.whiteMinimalMap.requiredMapSnapshotStyle == .lightRoadNetwork)
        #expect(RideSharePosterTemplate.whiteMinimalMap.defaultSurfaceTone == .paperLight)
        #expect(RideSharePosterTemplate.midnightMinimalMap.defaultSurfaceTone == .carbonDark)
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

    @Test("碳黑藏书票、无图照片封面与临时 PNG 文件导出稳定")
    @MainActor
    func exporterHandlesCarbonToneFallbackPhotoAndTempFile() throws {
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

        // 纸白藏书票切换碳黑画布 + 白色路网无图回落白底 + 照片封面未选图回落碳黑底均应稳定输出精确尺寸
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

        let whiteRoadFallbackConfig = RideSharePosterConfiguration(
            template: .whiteMinimalMap,
            aspectRatio: .portrait4x5,
            selectedMetrics: payload.defaultSelectedMetrics,
            showsWatermark: true
        )
        let whiteRoadFallbackResult = try RideSharePosterExporter.renderPoster(
            payload: payload,
            configuration: whiteRoadFallbackConfig,
            mapImage: nil
        )
        #expect(whiteRoadFallbackResult.pixelWidth == 1_200)
        #expect(whiteRoadFallbackResult.pixelHeight == 1_500)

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
    }

    // MARK: - 5. 照片构图手势换算、指标勾选边界与照片降采样（第 2 步）

    @Test("照片构图偏移按预览比例精确换算至逻辑画布，并严格夹逼缩放范围与防露边边界")
    func photoFramingConvertsPreviewDragClampsScaleAndResetsCleanly() {
        let canvasSize = RideShareAspectRatio.portrait4x5.canvasSize // 400 x 500
        let previewSize = CGSize(width: 200, height: 250) // 0.5x 预览尺寸

        // 1. 预览拖动 (30, -20) 应精确换算为逻辑画布 (60, -40)
        let canvasDelta = RideSharePhotoFraming.canvasTranslation(
            fromPreviewTranslation: CGSize(width: 30, height: -20),
            previewSize: previewSize,
            canvasSize: canvasSize
        )
        #expect(abs(canvasDelta.width - 60) < 1e-6)
        #expect(abs(canvasDelta.height - (-40)) < 1e-6)

        // 2. 缩放范围严格夹逼 [1.0, 3.0] 且拦截非有限值
        #expect(RideSharePhotoFraming.clampedScale(0.4) == 1.0)
        #expect(RideSharePhotoFraming.clampedScale(5.5) == 3.0)
        #expect(RideSharePhotoFraming.clampedScale(.nan) == 1.0)
        #expect(RideSharePhotoFraming.clampedScale(.infinity) == 1.0)

        // 3. 横屏 1600×1000 照片铺满 400×500 画布：scaledToFill 后为 800×500，scale=1.0 时最大横向偏移为 200，纵向为 0
        let landscapePhotoSize = CGSize(width: 1600, height: 1000)
        let maxAt1x = RideSharePhotoFraming.maxAllowedOffset(
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize,
            scale: 1.0
        )
        #expect(abs(maxAt1x.width - 200) < 1e-6)
        #expect(abs(maxAt1x.height - 0) < 1e-6)

        // 在 0.5x 预览上向右拖 30pt、向下拖 25pt -> 画布 (+60, +50)，夹逼后应为 (+60, 0)
        let draggedAt1x = RideSharePhotoFraming.applyingInteraction(
            base: .identity,
            previewTranslation: CGSize(width: 30, height: 25),
            magnification: 1.0,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        #expect(draggedAt1x.scale == 1.0)
        #expect(abs(draggedAt1x.offset.width - 60) < 1e-6)
        #expect(abs(draggedAt1x.offset.height - 0) < 1e-6)

        // 超过边界的大幅拖动应被夹逼在 +/-200 内，绝不露黑边
        let overDragged = RideSharePhotoFraming.applyingInteraction(
            base: .identity,
            previewTranslation: CGSize(width: 500, height: -500),
            magnification: 1.0,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        #expect(abs(overDragged.offset.width - 200) < 1e-6)
        #expect(abs(overDragged.offset.height - 0) < 1e-6)

        // 4. 双指放大到 2.0x 后纵向也允许平移，再缩回 1.0x 自动收拢纵向偏移至 0
        let zoomed = RideSharePhotoFraming.applyingInteraction(
            base: .identity,
            previewTranslation: CGSize(width: 20, height: -40),
            magnification: 2.0,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        #expect(abs(zoomed.scale - 2.0) < 1e-6)
        #expect(abs(zoomed.offset.width - 40) < 1e-6)
        #expect(abs(zoomed.offset.height - (-80)) < 1e-6)

        let zoomedBack = RideSharePhotoFraming.applyingInteraction(
            base: zoomed,
            previewTranslation: .zero,
            magnification: 0.2,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        #expect(zoomedBack.scale == 1.0)
        #expect(abs(zoomedBack.offset.height) < 1e-6)

        // 5. A4: 同步拖拽 + 双指缩放错峰抬指零二次烘焙与零视觉跳变
        let simultaneousTranslation = CGSize(width: 20, height: -40)
        let simultaneousMag: CGFloat = 2.0
        let preLiftLive = RideSharePhotoFraming.applyingInteraction(
            base: .identity,
            previewTranslation: simultaneousTranslation,
            magnification: simultaneousMag,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        // 5a. 拖拽先结束、缩放仍在进行：仅烘焙拖拽（不烘焙缩放），下一帧与抬指前完全一致
        let baseAfterDragEnd = RideSharePhotoFraming.bakingCompletedDrag(
            base: .identity,
            previewTranslation: simultaneousTranslation,
            activeMagnification: simultaneousMag,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        #expect(abs(baseAfterDragEnd.scale - 1.0) < 1e-6)
        let liveAfterDragEnd = RideSharePhotoFraming.applyingInteraction(
            base: baseAfterDragEnd,
            previewTranslation: .zero,
            magnification: simultaneousMag,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        #expect(abs(liveAfterDragEnd.scale - preLiftLive.scale) < 1e-6)
        #expect(abs(liveAfterDragEnd.offset.width - preLiftLive.offset.width) < 1e-6)
        #expect(abs(liveAfterDragEnd.offset.height - preLiftLive.offset.height) < 1e-6)

        // 5b. 缩放先结束、拖拽仍在进行：仅烘焙缩放（不烘焙拖拽），下一帧与抬指前完全一致
        let baseAfterPinchEnd = RideSharePhotoFraming.bakingCompletedMagnification(
            base: .identity,
            magnification: simultaneousMag,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        #expect(abs(baseAfterPinchEnd.scale - 2.0) < 1e-6)
        #expect(abs(baseAfterPinchEnd.offset.width) < 1e-6 && abs(baseAfterPinchEnd.offset.height) < 1e-6)
        let liveAfterPinchEnd = RideSharePhotoFraming.applyingInteraction(
            base: baseAfterPinchEnd,
            previewTranslation: simultaneousTranslation,
            magnification: 1.0,
            previewSize: previewSize,
            photoSize: landscapePhotoSize,
            canvasSize: canvasSize
        )
        #expect(abs(liveAfterPinchEnd.scale - preLiftLive.scale) < 1e-6)
        #expect(abs(liveAfterPinchEnd.offset.width - preLiftLive.offset.width) < 1e-6)
        #expect(abs(liveAfterPinchEnd.offset.height - preLiftLive.offset.height) < 1e-6)

        // 6. 配置复位归零
        var config = RideSharePosterConfiguration(
            template: .photoStory,
            aspectRatio: .portrait4x5,
            photoScale: zoomed.scale,
            photoOffset: zoomed.offset
        )
        config.resetPhotoFraming()
        #expect(config.photoScale == 1.0)
        #expect(config.photoOffset == .zero)
    }

    @Test("自定义指标勾选严格保证至少保留 1 项、过滤不可用指标，且切模板保持配置一致")
    func metricSelectionEnforcesMinimumOneFiltersUnavailableAndPersistsAcrossTemplates() {
        let calendar = Self.makeFixedCalendar()
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 8, minute: 0))!
        // 无心率、无踏频、无功率的基础骑行
        let basicPayload = RideSharePosterPayload.build(
            from: RideShareRideSnapshot(
                title: "平路放松骑",
                startDate: startDate,
                totalDistance: 12_500,
                movingTime: 1_850,
                totalElevationGain: 48,
                averageMovingSpeed: 6.75,
                averagePower: nil,
                activeCalories: 280,
                averageCadence: nil,
                averageHeartRate: nil
            ),
            trackPoints: Self.makeLoopTrack(count: 20, cadence: nil),
            calendar: calendar
        )

        var config = RideSharePosterConfiguration(
            template: .satelliteEditorial,
            aspectRatio: .story9x16,
            selectedMetrics: [.distance, .averageHeartRate, .averageCadence],
            showsWatermark: false,
            photoScale: 1.8,
            photoOffset: CGSize(width: 24, height: -16)
        )

        // 1. 尝试勾选不可用条件指标（踏频/心率）被拦截，并自动清掉已混入的不可用指标
        let toggledUnavailable = config.toggleMetric(.averageCadence, availableMetrics: basicPayload.availableMetrics)
        #expect(!toggledUnavailable)
        #expect(config.selectedMetrics == [.distance])

        // 2. 仅剩最后 1 项时拒绝取消勾选，防止空数据卡片
        let removedLast = config.toggleMetric(.distance, availableMetrics: basicPayload.availableMetrics)
        #expect(!removedLast)
        #expect(config.selectedMetrics == [.distance])

        // 3. 勾选新可用指标并移除第一项
        let addedSpeed = config.toggleMetric(.averageSpeed, availableMetrics: basicPayload.availableMetrics)
        #expect(addedSpeed)
        #expect(config.selectedMetrics == [.distance, .averageSpeed])
        let removedDistance = config.toggleMetric(.distance, availableMetrics: basicPayload.availableMetrics)
        #expect(removedDistance)
        #expect(config.selectedMetrics == [.averageSpeed])

        // 4. 连续切换模板时，已选指标、画幅、水印与照片构图参数全部保持一致，且纸白/碳黑色调正确应用
        config.selectTemplate(.paperPrint, preferredSurfaceTone: .paperLight)
        #expect(config.template == .paperPrint)
        #expect(config.surfaceTone == .paperLight)
        #expect(config.aspectRatio == .story9x16)
        #expect(config.showsWatermark == false)
        #expect(config.selectedMetrics == [.averageSpeed])
        #expect(config.photoScale == 1.8)
        #expect(config.photoOffset == CGSize(width: 24, height: -16))

        config.selectTemplate(.editorialReceipt, preferredSurfaceTone: .carbonDark)
        #expect(config.template == .editorialReceipt)
        #expect(config.surfaceTone == .carbonDark)
        #expect(config.selectedMetrics == [.averageSpeed])

        config.selectTemplate(.photoStory, preferredSurfaceTone: .paperLight)
        #expect(config.template == .photoStory)
        #expect(config.surfaceTone == .carbonDark)
        #expect(config.photoScale == 1.8)
        #expect(config.photoOffset == CGSize(width: 24, height: -16))
    }

    @Test("照片降采样工具将超大图像等比压缩至最长边 <= 2400px、修正方向且不放大小图")
    func photoDownsamplerCapsOversizedImagesPreservesAspectRatioAndNormalizesOrientation() throws {
        // 1. 构造 4800×3200（宽高比 1.5）的超大内存 UIImage，验证降采样后为 2400×1600
        let oversized = Self.makeSolidUIImage(size: CGSize(width: 4_800, height: 3_200), color: .systemOrange)
        let downsampled = RideSharePhotoDownsampler.downsampleAndNormalize(
            oversized,
            maxPixelDimension: RideSharePhotoDownsampler.defaultMaxPixelDimension
        )
        let downCG = try #require(downsampled.cgImage)
        #expect(max(downCG.width, downCG.height) <= 2_400)
        #expect(downCG.width == 2_400)
        #expect(downCG.height == 1_600)
        #expect(downsampled.imageOrientation == .up)
        #expect(downsampled.scale == 1.0)
        let ratio = Double(downCG.width) / Double(downCG.height)
        #expect(abs(ratio - 1.5) < 0.01)

        // 2. 带 .right 方向的图像（原始像素 3600×2400，显示尺寸 2400×3600）降采样并烘焙方向为 .up (1600×2400)
        let rawLandscape = Self.makeSolidUIImage(size: CGSize(width: 3_600, height: 2_400), color: .systemBlue)
        let rotated = UIImage(cgImage: try #require(rawLandscape.cgImage), scale: 1.0, orientation: .right)
        let normalizedRotated = RideSharePhotoDownsampler.downsampleAndNormalize(rotated, maxPixelDimension: 2_400)
        let rotCG = try #require(normalizedRotated.cgImage)
        #expect(normalizedRotated.imageOrientation == .up)
        #expect(max(rotCG.width, rotCG.height) <= 2_400)
        #expect(rotCG.width == 1_600)
        #expect(rotCG.height == 2_400)

        // 3. ImageIO Data 管线：大图严格 <= 2400px，小图（800×600）不被放大
        let oversizedJPEG = try #require(oversized.jpegData(compressionQuality: 0.7))
        let decodedLarge = try #require(RideSharePhotoDownsampler.decodeAndNormalize(from: oversizedJPEG))
        let decodedLargeCG = try #require(decodedLarge.cgImage)
        #expect(max(decodedLargeCG.width, decodedLargeCG.height) <= 2_400)
        #expect(decodedLarge.imageOrientation == .up)
        #expect(abs(Double(decodedLargeCG.width) / Double(decodedLargeCG.height) - 1.5) < 0.01)

        let smallImage = Self.makeSolidUIImage(size: CGSize(width: 800, height: 600), color: .darkGray)
        let smallJPEG = try #require(smallImage.jpegData(compressionQuality: 0.8))
        let decodedSmall = try #require(RideSharePhotoDownsampler.decodeAndNormalize(from: smallJPEG))
        let decodedSmallCG = try #require(decodedSmall.cgImage)
        #expect(decodedSmallCG.width == 800)
        #expect(decodedSmallCG.height == 600)

        // 4. 共享均匀抽稀与海报海拔剪影去单点毛刺
        let sampled = RouteUniformSampler.sample(Array(0..<100), maxCount: 12)
        #expect(sampled.count == 12 && sampled.first == 0 && sampled.last == 99)

        let spikeTrack: [TrackPoint] = (0..<12).map { idx in
            let alt = idx == 5 ? 950.0 : 20.0 + Double(idx)
            return Self.makeTrackPoint(offsetSeconds: Double(idx * 5), latitude: 31.54 + Double(idx) * 0.0002, longitude: 120.26, altitude: alt)
        }
        let profile = RideShareGeometryBuilder.buildElevationProfile(from: spikeTrack, maxPoints: 20)
        #expect(profile.isDrawable && profile.maxAltitudeMeters < 100.0)
    }

    @Test("海报指标选择器按模板上限截断有效项，取消 1 项后立即可替换且恢复默认对齐模板配额")
    func posterMetricCapEffectiveSelectionAndSingleUncheckReplacement() {
        let calendar = Self.makeFixedCalendar()
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 7, minute: 30))!
        let payload = RideSharePosterPayload.build(
            from: RideShareRideSnapshot(
                title: "晨骑",
                startDate: startDate,
                totalDistance: 25_000,
                movingTime: 3_000,
                totalElevationGain: 180,
                averageMovingSpeed: 25_000.0 / 3_000.0,
                averagePower: 190,
                activeCalories: 580,
                averageCadence: 86,
                averageHeartRate: 150
            ),
            trackPoints: Self.makeLoopTrack(count: 30),
            calendar: calendar
        )
        #expect(payload.defaultSelectedMetrics.count == 6)

        // 3 项模板从 6 项默认集合进入时，有效集合严格截断为 3 项
        let threeCap = RideSharePosterTemplate.satelliteEditorial.maxDisplayedMetrics
        #expect(threeCap == 3)
        let threeDefaults = RideSharePosterConfiguration.defaultSelectedMetrics(for: payload, template: .satelliteEditorial)
        #expect(threeDefaults.count == 3)

        var config = RideSharePosterConfiguration(
            template: .satelliteEditorial,
            selectedMetrics: payload.defaultSelectedMetrics
        )
        // 已满 3 项时阻止直接新增第 4 项
        let blockedAtCap = config.toggleMetric(.calories, availableMetrics: payload.availableMetrics, maxCount: threeCap)
        #expect(!blockedAtCap)
        // 取消 1 项后立即降为 2 项并允许新增替换 1 项
        let removed = threeDefaults[2]
        let didRemove = config.toggleMetric(removed, availableMetrics: payload.availableMetrics, maxCount: threeCap)
        #expect(didRemove)
        #expect(config.selectedMetrics.count == 2)
        let didReplace = config.toggleMetric(.calories, availableMetrics: payload.availableMetrics, maxCount: threeCap)
        #expect(didReplace)
        #expect(config.selectedMetrics.count == 3)
        #expect(config.selectedMetrics.contains(.calories))
        // 已满 3 项时再次尝试新增被阻止
        let blockedAgain = config.toggleMetric(.elevationGain, availableMetrics: payload.availableMetrics, maxCount: threeCap)
        #expect(!blockedAgain)

        // 4 项模板与 6 项小票模板默认配额分别对齐 4 与 6
        #expect(RideSharePosterConfiguration.defaultSelectedMetrics(for: payload, template: .midnightMinimalMap).count == 4)
        #expect(RideSharePosterConfiguration.defaultSelectedMetrics(for: payload, template: .editorialReceipt).count == 6)
    }
}

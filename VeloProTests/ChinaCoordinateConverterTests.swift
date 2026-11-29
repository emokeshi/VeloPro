//
//  ChinaCoordinateConverterTests.swift
//  VeloProTests
//
//  验证中国大陆 WGS-84 → GCJ-02 显示层纠偏算法：
//  - 中国大陆境内坐标正确纠偏（偏置约 100~700 米）
//  - 境外坐标及非法非有限坐标原样返回不变
//

import CoreLocation
import Foundation
import Testing
@testable import VeloPro

@Suite("中国大陆坐标系 WGS-84 → GCJ-02 显示纠偏")
struct ChinaCoordinateConverterTests {
    @Test("中国大陆境内坐标（上海、北京）纠偏生效且偏移量在合理范围内")
    func convertsChinaMainlandCoordinates() {
        let shanghaiWGS = CLLocationCoordinate2D(latitude: 31.2304, longitude: 121.4737)
        let shanghaiGCJ = ChinaCoordinateConverter.wgs84ToGcj02(shanghaiWGS)

        #expect(ChinaCoordinateConverter.isInChinaMainland(latitude: shanghaiWGS.latitude, longitude: shanghaiWGS.longitude))
        #expect(shanghaiGCJ.latitude != shanghaiWGS.latitude)
        #expect(shanghaiGCJ.longitude != shanghaiWGS.longitude)

        let shanghaiShiftMeters = CLLocation(latitude: shanghaiWGS.latitude, longitude: shanghaiWGS.longitude)
            .distance(from: CLLocation(latitude: shanghaiGCJ.latitude, longitude: shanghaiGCJ.longitude))
        #expect(shanghaiShiftMeters > 100.0 && shanghaiShiftMeters < 800.0)

        let beijingWGS = CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)
        let beijingGCJ = ChinaCoordinateConverter.wgs84ToGcj02(beijingWGS)
        let beijingShiftMeters = CLLocation(latitude: beijingWGS.latitude, longitude: beijingWGS.longitude)
            .distance(from: CLLocation(latitude: beijingGCJ.latitude, longitude: beijingGCJ.longitude))
        #expect(beijingShiftMeters > 100.0 && beijingShiftMeters < 800.0)
    }

    @Test("中国大陆境外坐标（东京、旧金山、伦敦）原样返回不变")
    func preservesOverseasCoordinatesUnchanged() {
        let overseasCoordinates = [
            CLLocationCoordinate2D(latitude: 35.6762, longitude: 139.6503), // 东京
            CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194), // 旧金山
            CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278), // 伦敦
        ]

        for coord in overseasCoordinates {
            #expect(!ChinaCoordinateConverter.isInChinaMainland(latitude: coord.latitude, longitude: coord.longitude))
            let converted = ChinaCoordinateConverter.wgs84ToGcj02(coord)
            #expect(converted.latitude == coord.latitude)
            #expect(converted.longitude == coord.longitude)
        }
    }

    @Test("非有限坐标安全返回原值，不产生 NaN 扩散")
    func handlesNonFiniteCoordinatesSafely() {
        let invalid = ChinaCoordinateConverter.wgs84ToGcj02(latitude: .nan, longitude: 121.4737)
        #expect(invalid.latitude.isNaN)
        #expect(invalid.longitude == 121.4737)
        #expect(!ChinaCoordinateConverter.isInChinaMainland(latitude: .infinity, longitude: 121.4737))
    }
}

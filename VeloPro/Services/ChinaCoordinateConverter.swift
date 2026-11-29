//
//  ChinaCoordinateConverter.swift
//  VeloPro
//
//  中国大陆 MapKit 火星坐标系（WGS-84 → GCJ-02）显示纠偏工具：
//  - 仅用于 MapKit 地图渲染显示层（折线、起终点标注、游标与包围盒），绝不修改底层存储的 WGS-84 坐标
//  - 先判断是否在中国大陆边界内（经度 72.004...137.8347，纬度 0.8293...55.8271），境外坐标原样返回
//

import CoreLocation
import Foundation

/// 中国大陆 WGS-84 → GCJ-02 显示层坐标转换器（`nonisolated Sendable` 纯逻辑）。
nonisolated enum ChinaCoordinateConverter: Sendable {
    private static let semiMajorAxis: Double = 6_378_245.0
    private static let eccentricitySquared: Double = 0.00669342162296594323

    /// 判断给定 WGS-84 坐标是否位于中国大陆纠偏边界内。
    static func isInChinaMainland(latitude: Double, longitude: Double) -> Bool {
        guard latitude.isFinite, longitude.isFinite else { return false }
        return longitude >= 72.004 && longitude <= 137.8347
            && latitude >= 0.8293 && latitude <= 55.8271
    }

    /// 将 WGS-84 坐标转换为 GCJ-02 显示坐标；境外或非法坐标原样返回。
    static func wgs84ToGcj02(
        latitude: Double,
        longitude: Double
    ) -> (latitude: Double, longitude: Double) {
        guard isInChinaMainland(latitude: latitude, longitude: longitude) else {
            return (latitude, longitude)
        }

        let offsetLon = longitude - 105.0
        let offsetLat = latitude - 35.0
        let dLat = transformLat(x: offsetLon, y: offsetLat)
        let dLon = transformLon(x: offsetLon, y: offsetLat)

        let radLat = latitude / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1.0 - eccentricitySquared * magic * magic
        let sqrtMagic = sqrt(magic)

        let adjustedLat = (dLat * 180.0)
            / ((semiMajorAxis * (1.0 - eccentricitySquared)) / (magic * sqrtMagic) * .pi)
        let adjustedLon = (dLon * 180.0)
            / (semiMajorAxis / sqrtMagic * cos(radLat) * .pi)

        return (latitude + adjustedLat, longitude + adjustedLon)
    }

    /// 将 `CLLocationCoordinate2D` 从 WGS-84 转换为 GCJ-02 显示坐标。
    static func wgs84ToGcj02(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let converted = wgs84ToGcj02(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return CLLocationCoordinate2D(latitude: converted.latitude, longitude: converted.longitude)
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
}

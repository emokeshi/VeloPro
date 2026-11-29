//
//  TrackPoint.swift
//  VeloPro
//

import CoreLocation
import Foundation

/// 每秒骑行轨迹切片模型（用于本地文件序列化、图表渲染、GPX 导出及云端上传）。
nonisolated struct TrackPoint: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// 采样时间戳。
    let timestamp: Date
    /// 纬度（WGS-84，度）。
    let latitude: Double
    /// 经度（WGS-84，度）。
    let longitude: Double
    /// 海拔高度（米，经气压融合或 GPS 校准）。
    let altitude: Double
    /// 水平定位精度半径（米）。
    let horizontalAccuracy: Double
    /// 平滑后瞬时速度（m/s）。
    let speed: Double
    /// 瞬时心率（bpm，无心率设备时为 nil）。
    let heartRate: Int?
    /// 物理模型估算瞬时功率（W）。
    let estimatedPower: Double
    /// 实时坡度（百分比 %，如 5.2 表示 5.2%）。
    let grade: Double
    /// 距起点累计水平里程（米）。
    let distanceFromStart: Double
    /// 瞬时踏频（RPM，未连接踏频传感器或旧版轨迹文件缺省时为 nil）。
    let cadence: Int?

    var id: TimeInterval {
        timestamp.timeIntervalSince1970
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    init(
        timestamp: Date,
        latitude: Double,
        longitude: Double,
        altitude: Double,
        horizontalAccuracy: Double,
        speed: Double,
        heartRate: Int? = nil,
        estimatedPower: Double = 0,
        grade: Double = 0,
        distanceFromStart: Double = 0,
        cadence: Int? = nil
    ) {
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.heartRate = heartRate
        self.estimatedPower = estimatedPower
        self.grade = grade
        self.distanceFromStart = distanceFromStart
        self.cadence = cadence
    }
}

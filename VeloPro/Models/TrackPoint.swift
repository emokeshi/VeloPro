//
//  TrackPoint.swift
//  VeloPro
//

import CoreLocation
import Foundation

/// 轨迹点功率数据来源标识（预留真实功率计扩展能力，旧版轨迹文件缺省自动解码为 `.estimated`）。
nonisolated enum TrackPowerSource: String, Codable, Sendable, Equatable, Hashable {
    /// 物理动力学模型估算功率（Martin et al. 1998）。
    case estimated
    /// 外接直测功率计（BLE Cycling Power Service 0x1818 等）。
    case meter
}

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
    /// 物理模型估算或功率计直测瞬时功率（W）。
    let estimatedPower: Double
    /// 功率来源标识（默认 `.estimated`，未来无缝支持 `.meter`）。
    let powerSource: TrackPowerSource
    /// 实时坡度（百分比 %，如 5.2 表示 5.2%）。
    let grade: Double
    /// 距起点累计水平里程（米）。
    let distanceFromStart: Double
    /// 瞬时踏频（RPM，未连接踏频传感器或旧版轨迹文件缺省时为 nil）。
    let cadence: Int?
    /// Shimano Di2 前拨当前档位索引（单盘无前拨或未连接电变时为 nil；双盘为 1...2）。
    let frontGearIndex: Int?
    /// Shimano Di2 后拨当前档位索引（1 = 最轻最大飞轮，12 = 最重 11T；未连接电变时为 nil）。
    let rearGearIndex: Int?
    /// Shimano Di2 前牙盘齿数（例如单盘 52T；未连接电变或旧版轨迹缺省时为 nil）。
    let frontGearTeeth: Int?
    /// Shimano Di2 后飞轮齿数（例如 34T...11T；未连接电变或旧版轨迹缺省时为 nil）。
    let rearGearTeeth: Int?

    var id: TimeInterval {
        timestamp.timeIntervalSince1970
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp
        case latitude
        case longitude
        case altitude
        case horizontalAccuracy
        case speed
        case heartRate
        case estimatedPower
        case powerSource
        case grade
        case distanceFromStart
        case cadence
        case frontGearIndex
        case rearGearIndex
        case frontGearTeeth
        case rearGearTeeth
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
        powerSource: TrackPowerSource = .estimated,
        grade: Double = 0,
        distanceFromStart: Double = 0,
        cadence: Int? = nil,
        frontGearIndex: Int? = nil,
        rearGearIndex: Int? = nil,
        frontGearTeeth: Int? = nil,
        rearGearTeeth: Int? = nil
    ) {
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.heartRate = heartRate
        self.estimatedPower = estimatedPower
        self.powerSource = powerSource
        self.grade = grade
        self.distanceFromStart = distanceFromStart
        self.cadence = cadence
        self.frontGearIndex = frontGearIndex
        self.rearGearIndex = rearGearIndex
        self.frontGearTeeth = frontGearTeeth
        self.rearGearTeeth = rearGearTeeth
    }

    /// 不可变字段更新拷贝（默认完整透传全部字段包括 `powerSource` 与电变档位，杜绝新增字段或功率来源静默丢失）。
    func updating(
        timestamp: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        altitude: Double? = nil,
        horizontalAccuracy: Double? = nil,
        speed: Double? = nil,
        heartRate: Int?? = nil,
        estimatedPower: Double? = nil,
        powerSource: TrackPowerSource? = nil,
        grade: Double? = nil,
        distanceFromStart: Double? = nil,
        cadence: Int?? = nil,
        frontGearIndex: Int?? = nil,
        rearGearIndex: Int?? = nil,
        frontGearTeeth: Int?? = nil,
        rearGearTeeth: Int?? = nil
    ) -> TrackPoint {
        TrackPoint(
            timestamp: timestamp ?? self.timestamp,
            latitude: latitude ?? self.latitude,
            longitude: longitude ?? self.longitude,
            altitude: altitude ?? self.altitude,
            horizontalAccuracy: horizontalAccuracy ?? self.horizontalAccuracy,
            speed: speed ?? self.speed,
            heartRate: heartRate ?? self.heartRate,
            estimatedPower: estimatedPower ?? self.estimatedPower,
            powerSource: powerSource ?? self.powerSource,
            grade: grade ?? self.grade,
            distanceFromStart: distanceFromStart ?? self.distanceFromStart,
            cadence: cadence ?? self.cadence,
            frontGearIndex: frontGearIndex ?? self.frontGearIndex,
            rearGearIndex: rearGearIndex ?? self.rearGearIndex,
            frontGearTeeth: frontGearTeeth ?? self.frontGearTeeth,
            rearGearTeeth: rearGearTeeth ?? self.rearGearTeeth
        )
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.timestamp = try container.decode(Date.self, forKey: .timestamp)
        self.latitude = try container.decode(Double.self, forKey: .latitude)
        self.longitude = try container.decode(Double.self, forKey: .longitude)
        self.altitude = try container.decode(Double.self, forKey: .altitude)
        self.horizontalAccuracy = try container.decode(Double.self, forKey: .horizontalAccuracy)
        self.speed = try container.decode(Double.self, forKey: .speed)
        self.heartRate = try container.decodeIfPresent(Int.self, forKey: .heartRate)
        self.estimatedPower = (try? container.decodeIfPresent(Double.self, forKey: .estimatedPower)) ?? 0
        self.powerSource = (try? container.decodeIfPresent(TrackPowerSource.self, forKey: .powerSource)) ?? .estimated
        self.grade = (try? container.decodeIfPresent(Double.self, forKey: .grade)) ?? 0
        self.distanceFromStart = (try? container.decodeIfPresent(Double.self, forKey: .distanceFromStart)) ?? 0
        self.cadence = try container.decodeIfPresent(Int.self, forKey: .cadence)
        self.frontGearIndex = try container.decodeIfPresent(Int.self, forKey: .frontGearIndex)
        self.rearGearIndex = try container.decodeIfPresent(Int.self, forKey: .rearGearIndex)
        self.frontGearTeeth = try container.decodeIfPresent(Int.self, forKey: .frontGearTeeth)
        self.rearGearTeeth = try container.decodeIfPresent(Int.self, forKey: .rearGearTeeth)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(latitude, forKey: .latitude)
        try container.encode(longitude, forKey: .longitude)
        try container.encode(altitude, forKey: .altitude)
        try container.encode(horizontalAccuracy, forKey: .horizontalAccuracy)
        try container.encode(speed, forKey: .speed)
        try container.encodeIfPresent(heartRate, forKey: .heartRate)
        try container.encode(estimatedPower, forKey: .estimatedPower)
        if powerSource != .estimated {
            try container.encode(powerSource, forKey: .powerSource)
        }
        try container.encode(grade, forKey: .grade)
        try container.encode(distanceFromStart, forKey: .distanceFromStart)
        try container.encodeIfPresent(cadence, forKey: .cadence)
        try container.encodeIfPresent(frontGearIndex, forKey: .frontGearIndex)
        try container.encodeIfPresent(rearGearIndex, forKey: .rearGearIndex)
        try container.encodeIfPresent(frontGearTeeth, forKey: .frontGearTeeth)
        try container.encodeIfPresent(rearGearTeeth, forKey: .rearGearTeeth)
    }
}

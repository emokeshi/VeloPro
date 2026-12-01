//
//  RideRecord.swift
//  VeloPro
//

import Foundation
import SwiftData

/// 单次骑行记录的云端同步状态。
nonisolated enum RideSyncStatus: String, Codable, CaseIterable, Sendable {
    case localOnly
    case pendingUpload
    case synced
    case failed

    var displayName: String {
        switch self {
        case .localOnly: "仅本地"
        case .pendingUpload: "待同步"
        case .synced: "已同步"
        case .failed: "同步失败"
        }
    }
}

// MARK: - SwiftData 版本化 Schema 与轻量迁移计划（V1 -> V2）

/// VeloPro SwiftData Schema V1：与真机线上既有未版本化 `RideRecord` 主表 100% 等价（严禁变更任何字段、类型或属性）。
nonisolated enum VeloProSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [RideRecord.self]
    }

    @Model
    final class RideRecord {
        @Attribute(.unique) var id: UUID
        var title: String
        var locationName: String? = nil
        var startDate: Date
        var endDate: Date

        var totalDistance: Double
        var movingTime: TimeInterval
        var elapsedTime: TimeInterval
        var totalElevationGain: Double
        var totalElevationLoss: Double
        var averageMovingSpeed: Double
        var maxSpeed: Double
        var averageHeartRate: Int?
        var maxHeartRate: Int?
        var averagePower: Double?
        var maxPower: Double?
        var normalizedPowerWatts: Double? = nil
        var activeCalories: Double
        var heartRateZoneSeconds: [String: TimeInterval]

        var trackFileRelativePath: String
        var trackPointCount: Int
        var healthKitWorkoutUUID: UUID?
        var importAlgorithmVersion: Int? = nil

        var syncStatusRaw: String
        var serverId: String?
        var updatedAt: Date
        var syncedAt: Date?

        init(
            id: UUID = UUID(),
            title: String,
            startDate: Date,
            endDate: Date,
            totalDistance: Double,
            movingTime: TimeInterval,
            elapsedTime: TimeInterval,
            totalElevationGain: Double,
            totalElevationLoss: Double = 0,
            averageMovingSpeed: Double,
            maxSpeed: Double,
            averageHeartRate: Int? = nil,
            maxHeartRate: Int? = nil,
            averagePower: Double? = nil,
            maxPower: Double? = nil,
            normalizedPowerWatts: Double? = nil,
            activeCalories: Double = 0,
            heartRateZoneSeconds: [String: TimeInterval] = HeartRateZone.zeroRawDistribution,
            trackFileRelativePath: String,
            trackPointCount: Int,
            healthKitWorkoutUUID: UUID? = nil,
            importAlgorithmVersion: Int? = nil,
            syncStatus: RideSyncStatus = .pendingUpload,
            serverId: String? = nil,
            updatedAt: Date = Date(),
            syncedAt: Date? = nil,
            locationName: String? = nil
        ) {
            self.id = id
            self.title = title
            self.locationName = locationName
            self.startDate = startDate
            self.endDate = endDate
            self.totalDistance = totalDistance
            self.movingTime = movingTime
            self.elapsedTime = elapsedTime
            self.totalElevationGain = totalElevationGain
            self.totalElevationLoss = totalElevationLoss
            self.averageMovingSpeed = averageMovingSpeed
            self.maxSpeed = maxSpeed
            self.averageHeartRate = averageHeartRate
            self.maxHeartRate = maxHeartRate
            self.averagePower = averagePower
            self.maxPower = maxPower
            self.normalizedPowerWatts = normalizedPowerWatts
            self.activeCalories = activeCalories
            self.heartRateZoneSeconds = HeartRateZoneCodec.normalize(heartRateZoneSeconds)
            self.trackFileRelativePath = trackFileRelativePath
            self.trackPointCount = trackPointCount
            self.healthKitWorkoutUUID = healthKitWorkoutUUID
            self.importAlgorithmVersion = importAlgorithmVersion
            self.syncStatusRaw = syncStatus.rawValue
            self.serverId = serverId
            self.updatedAt = updatedAt
            self.syncedAt = syncedAt
        }
    }
}

/// VeloPro SwiftData Schema V2：在 V1 基础上安全轻量新增可选踏频汇总字段（`averageCadence`、`maxCadence`）。
nonisolated enum VeloProSchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(2, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [RideRecord.self]
    }

    /// 单次骑行汇总记录（SwiftData 持久化主表）。
    /// 逐秒轨迹切片 `[TrackPoint]` 通过 `TrackFileStoreProtocol` 独立存于本地文件，避免主表膨胀卡顿。
    @Model
    final class RideRecord {
        /// 本地唯一标识，同时作为个人服务器云端同步的幂等键与本地轨迹文件名。
        @Attribute(.unique) var id: UUID
        /// 骑行标题（如“上午骑行”、“傍晚骑行”）。
        var title: String
        /// 骑行起点逆地理编码地名（如“滨湖区, 中国”，可选持久化字段，兼容 SwiftData 轻量迁移）。
        var locationName: String? = nil
        /// 开始时间。
        var startDate: Date
        /// 结束时间。
        var endDate: Date

        // MARK: - 核心骑行统计指标

        /// 累计骑行距离（米）。
        var totalDistance: Double
        /// 移动时间（秒）。
        var movingTime: TimeInterval
        /// 总时间（秒，含暂停时段）。
        var elapsedTime: TimeInterval
        /// 累计爬升（米）。
        var totalElevationGain: Double
        /// 累计下降（米）。
        var totalElevationLoss: Double
        /// 移动平均速度（m/s，严格基于 `movingTime` 计算）。
        var averageMovingSpeed: Double
        /// 最大速度（m/s）。
        var maxSpeed: Double
        /// 时间加权平均心率（bpm）。
        var averageHeartRate: Int?
        /// 最大心率（bpm）。
        var maxHeartRate: Int?
        /// 平均估算功率（W）。
        var averagePower: Double?
        /// 最大估算功率（W）。
        var maxPower: Double?
        /// Coggan 标准化功率（W，可选持久化字段，兼容 SwiftData 轻量迁移）。
        var normalizedPowerWatts: Double? = nil
        /// 活跃能量消耗（kcal）。
        var activeCalories: Double
        /// Z1~Z5 心率区间耗时字典（秒，键为 `"Z1"`...`"Z5"`）。
        var heartRateZoneSeconds: [String: TimeInterval]
        /// 专业非零均踏频（RPM，可选持久化字段，兼容 V1 -> V2 轻量迁移）。
        var averageCadence: Int? = nil
        /// 峰值踏频（RPM，可选持久化字段，兼容 V1 -> V2 轻量迁移）。
        var maxCadence: Int? = nil

        // MARK: - 轨迹文件与健康关联

        /// 轨迹文件相对 Application Support 目录的存储路径（如 `"VeloPro/Tracks/<UUID>.json"`）。
        var trackFileRelativePath: String
        /// 轨迹切片点总数（用于列表摘要与校验，无需读取轨迹文件）。
        var trackPointCount: Int
        /// 写入 Apple 健康后的体能训练 UUID。
        var healthKitWorkoutUUID: UUID?
        /// 外部 Apple 健康导入算法版本号（可选持久化字段，兼容 SwiftData 轻量迁移；仅外部导入记录写入版本号）。
        var importAlgorithmVersion: Int? = nil

        // MARK: - 离线优先云端同步预留字段

        /// 同步状态原始值（配合 `#Predicate` 查询使用）。
        var syncStatusRaw: String
        /// 个人服务器返回的远端记录 ID。
        var serverId: String?
        /// 本地记录最后更新时间。
        var updatedAt: Date
        /// 最近一次同步成功时间。
        var syncedAt: Date?

        /// 强类型同步状态访问器。
        var syncStatus: RideSyncStatus {
            get { RideSyncStatus(rawValue: syncStatusRaw) ?? .pendingUpload }
            set { syncStatusRaw = newValue.rawValue }
        }

        /// 强类型 Z1~Z5 心率区间耗时分布访问器。
        var zoneDurations: [HeartRateZone: TimeInterval] {
            get {
                let normalized = HeartRateZoneCodec.normalize(heartRateZoneSeconds)
                var result = HeartRateZone.zeroDistribution
                for zone in HeartRateZone.allCases {
                    result[zone] = normalized[zone.rawValue] ?? 0
                }
                return result
            }
            set {
                var encoded = HeartRateZone.zeroRawDistribution
                for (zone, seconds) in newValue {
                    encoded[zone.rawValue] = seconds.isFinite ? max(0, seconds) : 0
                }
                heartRateZoneSeconds = encoded
            }
        }

        init(
            id: UUID = UUID(),
            title: String,
            startDate: Date,
            endDate: Date,
            totalDistance: Double,
            movingTime: TimeInterval,
            elapsedTime: TimeInterval,
            totalElevationGain: Double,
            totalElevationLoss: Double = 0,
            averageMovingSpeed: Double,
            maxSpeed: Double,
            averageHeartRate: Int? = nil,
            maxHeartRate: Int? = nil,
            averagePower: Double? = nil,
            maxPower: Double? = nil,
            normalizedPowerWatts: Double? = nil,
            activeCalories: Double = 0,
            heartRateZoneSeconds: [String: TimeInterval] = HeartRateZone.zeroRawDistribution,
            trackFileRelativePath: String,
            trackPointCount: Int,
            healthKitWorkoutUUID: UUID? = nil,
            importAlgorithmVersion: Int? = nil,
            syncStatus: RideSyncStatus = .pendingUpload,
            serverId: String? = nil,
            updatedAt: Date = Date(),
            syncedAt: Date? = nil,
            locationName: String? = nil,
            averageCadence: Int? = nil,
            maxCadence: Int? = nil
        ) {
            self.id = id
            self.title = title
            self.locationName = locationName
            self.startDate = startDate
            self.endDate = endDate
            self.totalDistance = totalDistance
            self.movingTime = movingTime
            self.elapsedTime = elapsedTime
            self.totalElevationGain = totalElevationGain
            self.totalElevationLoss = totalElevationLoss
            self.averageMovingSpeed = averageMovingSpeed
            self.maxSpeed = maxSpeed
            self.averageHeartRate = averageHeartRate
            self.maxHeartRate = maxHeartRate
            self.averagePower = averagePower
            self.maxPower = maxPower
            self.normalizedPowerWatts = normalizedPowerWatts
            self.activeCalories = activeCalories
            self.heartRateZoneSeconds = HeartRateZoneCodec.normalize(heartRateZoneSeconds)
            self.averageCadence = averageCadence
            self.maxCadence = maxCadence
            self.trackFileRelativePath = trackFileRelativePath
            self.trackPointCount = trackPointCount
            self.healthKitWorkoutUUID = healthKitWorkoutUUID
            self.importAlgorithmVersion = importAlgorithmVersion
            self.syncStatusRaw = syncStatus.rawValue
            self.serverId = serverId
            self.updatedAt = updatedAt
            self.syncedAt = syncedAt
        }

        /// 读取指定心率区间的累计耗时（秒）。
        func duration(for zone: HeartRateZone) -> TimeInterval {
            HeartRateZoneCodec.normalize(heartRateZoneSeconds)[zone.rawValue] ?? 0
        }

        /// 判定单次骑行是否属于无效短测试或室内无 GPS 误触记录：
        /// - 距离 < 50 米且移动时间 < 15 秒；或
        /// - 距离 < 50 米且轨迹点数为 0（如室内无 GPS 误开超 15 秒）。
        /// 命中时仅本地保存，不自动上传云端。
        static func shouldExcludeFromCloudSync(
            totalDistance: Double,
            movingTime: TimeInterval,
            trackPointCount: Int? = nil
        ) -> Bool {
            let safeDistance = totalDistance.isFinite ? max(0, totalDistance) : 0
            let safeMovingTime = movingTime.isFinite ? max(0, movingTime) : 0
            if safeDistance < 50.0 && safeMovingTime < 15.0 {
                return true
            }
            if let trackPointCount, safeDistance < 50.0 && trackPointCount <= 0 {
                return true
            }
            return false
        }

        /// 根据当前记录与轨迹点构建个人服务器上传载荷。
        func makeUploadPayload(trackPoints: [TrackPoint]) -> RideUploadPayload {
            RideUploadPayload(
                id: id,
                title: title,
                startDate: startDate,
                endDate: endDate,
                totalDistance: totalDistance,
                movingTime: movingTime,
                elapsedTime: elapsedTime,
                totalElevationGain: totalElevationGain,
                totalElevationLoss: totalElevationLoss,
                averageMovingSpeed: averageMovingSpeed,
                maxSpeed: maxSpeed,
                averageHeartRate: averageHeartRate,
                maxHeartRate: maxHeartRate,
                averagePower: averagePower,
                maxPower: maxPower,
                normalizedPowerWatts: normalizedPowerWatts,
                activeCalories: activeCalories,
                heartRateZoneSeconds: HeartRateZoneCodec.normalize(heartRateZoneSeconds),
                healthKitWorkoutUUID: healthKitWorkoutUUID,
                updatedAt: updatedAt,
                trackPoints: trackPoints,
                locationName: locationName,
                averageCadence: averageCadence,
                maxCadence: maxCadence
            )
        }
    }
}

/// VeloPro SwiftData 正式版本迁移计划（保护真机历史库无损升级）。
nonisolated enum VeloProMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [VeloProSchemaV1.self, VeloProSchemaV2.self]
    }

    static var stages: [MigrationStage] {
        [migrateV1toV2]
    }

    static var migrateV1toV2: MigrationStage {
        MigrationStage.lightweight(
            fromVersion: VeloProSchemaV1.self,
            toVersion: VeloProSchemaV2.self
        )
    }
}

/// 全工程统一使用的当前活跃版本骑行记录类型别名。
typealias RideRecord = VeloProSchemaV2.RideRecord

// MARK: - 本地轨迹文件存储约定

nonisolated enum TrackStorageError: Error, Sendable {
    case applicationSupportUnavailable
    case invalidRelativePath
    case fileNotFound(String)
}

/// 轨迹点切片文件读写协议（与 SwiftData 主表解耦）。
nonisolated protocol TrackFileStoreProtocol: Sendable {
    func relativePath(for rideID: UUID) -> String
    func resolveFileURL(relativePath: String) throws -> URL
    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String
    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint]
    func deleteTrackFile(relativePath: String) async throws
}

/// 轨迹点切片 JSON 日期编解码策略（输出保留小数秒的 ISO-8601，解码向下兼容旧版整秒与多精度小数秒 ISO-8601）。
nonisolated enum TrackDateCoding: Sendable {
    static func parseISO8601Date(_ rawString: String) -> Date? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? fractionalStyle.parse(trimmed) {
            return date
        }

        let legacyStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        if let date = try? legacyStyle.parse(trimmed) {
            return date
        }

        // 兜底兼容任意位数小数秒与显式时区偏移（如服务端或外部工具生成的微秒 ISO-8601）
        let fallbackFormatter = ISO8601DateFormatter()
        fallbackFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fallbackFormatter.date(from: trimmed) {
            return date
        }
        fallbackFormatter.formatOptions = [.withInternetDateTime]
        return fallbackFormatter.date(from: trimmed)
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            var container = encoder.singleValueContainer()
            try container.encode(style.format(date))
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let rawString = try container.decode(String.self)

            if let date = Self.parseISO8601Date(rawString) {
                return date
            }

            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(rawString)"
            )
        }
        return decoder
    }
}

/// 基于 Application Support/VeloPro/Tracks/<UUID>.json 的默认本地轨迹存储实现。
actor RideTrackFileStore: TrackFileStoreProtocol {
    static let shared = RideTrackFileStore()

    private let tracksDirectoryName = "VeloPro/Tracks"
    private let baseDirectoryURL: URL?

    init(baseDirectoryURL: URL? = nil) {
        self.baseDirectoryURL = baseDirectoryURL
    }

    nonisolated func relativePath(for rideID: UUID) -> String {
        "\(tracksDirectoryName)/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("..") else {
            throw TrackStorageError.invalidRelativePath
        }
        let baseURL: URL
        if let customBase = baseDirectoryURL {
            baseURL = customBase
        } else if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            baseURL = appSupport
        } else {
            throw TrackStorageError.applicationSupportUnavailable
        }
        return baseURL.appending(path: trimmed, directoryHint: .notDirectory)
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        let relPath = relativePath(for: rideID)
        let fileURL = try resolveFileURL(relativePath: relPath)
        let directoryURL = fileURL.deletingLastPathComponent()

        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )

        let encoder = TrackDateCoding.makeEncoder()
        let data = try encoder.encode(points)
        try data.write(to: fileURL, options: [.atomic])
        return relPath
    }

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] {
        let fileURL = try resolveFileURL(relativePath: relativePath)
        guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else {
            throw TrackStorageError.fileNotFound(relativePath)
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = TrackDateCoding.makeDecoder()
        return try decoder.decode([TrackPoint].self, from: data)
    }

    func deleteTrackFile(relativePath: String) async throws {
        let fileURL = try resolveFileURL(relativePath: relativePath)
        guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else {
            return
        }
        try FileManager.default.removeItem(at: fileURL)
    }
}

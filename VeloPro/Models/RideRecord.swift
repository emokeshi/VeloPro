//
//  RideRecord.swift
//  VeloPro
//

import Foundation
import SwiftData
import Synchronization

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
                maxCadence: maxCadence,
                importAlgorithmVersion: importAlgorithmVersion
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

/// 轨迹文件原子替换的备份句柄（用于裁剪保存前先替换磁盘轨，若 SwiftData 保存失败可无损回滚）。
nonisolated struct TrackFileSwapBackup: Sendable {
    let rideID: UUID
    let targetRelativePath: String
    let backupFileURL: URL?
    let hadOriginalFile: Bool
    let previousTrackPoints: [TrackPoint]?
}

/// 轨迹点切片文件读写协议（与 SwiftData 主表解耦）。
nonisolated protocol TrackFileStoreProtocol: Sendable {
    func relativePath(for rideID: UUID) -> String
    func resolveFileURL(relativePath: String) throws -> URL
    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String
    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint]
    func deleteTrackFile(relativePath: String) async throws
    func stageAndSwapTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> (relativePath: String, backup: TrackFileSwapBackup)
    func commitTrackSwap(_ backup: TrackFileSwapBackup) async
    func rollbackTrackSwap(_ backup: TrackFileSwapBackup) async
}

nonisolated extension TrackFileStoreProtocol {
    func stageAndSwapTrackPoints(
        _ points: [TrackPoint],
        for rideID: UUID
    ) async throws -> (relativePath: String, backup: TrackFileSwapBackup) {
        let relPath = relativePath(for: rideID)
        let previous = try? await loadTrackPoints(relativePath: relPath)
        let savedPath = try await saveTrackPoints(points, for: rideID)
        let backup = TrackFileSwapBackup(
            rideID: rideID,
            targetRelativePath: savedPath,
            backupFileURL: nil,
            hadOriginalFile: previous != nil,
            previousTrackPoints: previous
        )
        return (savedPath, backup)
    }

    func commitTrackSwap(_ backup: TrackFileSwapBackup) async {}

    func rollbackTrackSwap(_ backup: TrackFileSwapBackup) async {
        if let previous = backup.previousTrackPoints {
            _ = try? await saveTrackPoints(previous, for: backup.rideID)
        } else if !backup.hadOriginalFile {
            try? await deleteTrackFile(relativePath: backup.targetRelativePath)
        }
    }
}

/// 轨迹点切片 JSON 日期编解码策略（输出保留小数秒的 ISO-8601，解码采用零堆分配纯 Swift UTF-8 快速路径并向下兼容罕见变体）。
nonisolated enum TrackDateCoding: Sendable {
    private static let encodingFormatStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private struct FallbackFormatterBox: @unchecked Sendable {
        let fractional: ISO8601DateFormatter
        let whole: ISO8601DateFormatter

        init() {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.fractional = f

            let w = ISO8601DateFormatter()
            w.formatOptions = [.withInternetDateTime]
            self.whole = w
        }
    }

    private static let fallbackFormatters = Mutex<FallbackFormatterBox>(FallbackFormatterBox())

    private enum FastUTF8ParseOutcome: Sendable {
        case parsed(Date)
        case invalidCalendarDate
        case unrecognizedFormat
    }

    static func parseISO8601Date(_ rawString: String) -> Date? {
        switch parseISO8601FastUTF8(rawString) {
        case .parsed(let fastDate):
            return fastDate
        case .invalidCalendarDate:
            return nil
        case .unrecognizedFormat:
            break
        }

        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 兜底兼容罕见非标准 ISO-8601 变体（复用单一静态缓存格式器）
        return fallbackFormatters.withLock { box in
            if let date = box.fractional.date(from: trimmed) {
                return date
            }
            return box.whole.date(from: trimmed)
        }
    }

    /// 零堆分配、零抛异常的纯 Swift UTF-8 ISO-8601 解析器：
    /// 精确覆盖 `YYYY-MM-DD[T|t| ]HH:MM:SS[.fff...][Z|z|±HH:MM|±HHMM|±HH]`（含任意位数小数秒与完整闰年/月天数校验）。
    private static func parseISO8601FastUTF8(_ rawString: String) -> FastUTF8ParseOutcome {
        let utf8 = rawString.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex

        while start < end && utf8[start] <= 0x20 {
            utf8.formIndex(after: &start)
        }
        while end > start {
            let prev = utf8.index(before: end)
            if utf8[prev] <= 0x20 {
                end = prev
            } else {
                break
            }
        }

        // 最短合法形式如 `2026-01-01T00:00:00Z` 共 20 字节
        let count = utf8.distance(from: start, to: end)
        guard count >= 20 else { return .unrecognizedFormat }

        var idx = start

        @inline(__always)
        func readDigit() -> Int? {
            guard idx < end else { return nil }
            let byte = utf8[idx]
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            utf8.formIndex(after: &idx)
            return Int(byte - 0x30)
        }

        @inline(__always)
        func readTwoDigits() -> Int? {
            guard let d1 = readDigit(), let d2 = readDigit() else { return nil }
            return d1 * 10 + d2
        }

        @inline(__always)
        func readFourDigits() -> Int? {
            guard let hi = readTwoDigits(), let lo = readTwoDigits() else { return nil }
            return hi * 100 + lo
        }

        @inline(__always)
        func consume(_ expected: UInt8) -> Bool {
            guard idx < end, utf8[idx] == expected else { return false }
            utf8.formIndex(after: &idx)
            return true
        }

        guard let year = readFourDigits(),
              consume(0x2D), // '-'
              let month = readTwoDigits(),
              consume(0x2D), // '-'
              let day = readTwoDigits() else {
            return .unrecognizedFormat
        }

        guard idx < end else { return .unrecognizedFormat }
        let sep = utf8[idx]
        guard sep == 0x54 || sep == 0x74 || sep == 0x20 else { return .unrecognizedFormat } // 'T', 't', ' '
        utf8.formIndex(after: &idx)

        guard let hour = readTwoDigits(),
              consume(0x3A), // ':'
              let minute = readTwoDigits(),
              consume(0x3A), // ':'
              let second = readTwoDigits() else {
            return .unrecognizedFormat
        }

        // 已精确匹配标准 `YYYY-MM-DDTHH:MM:SS` 语法结构，此处日历/时钟越界直接拒绝，不回落宽松格式器自动进位
        guard month >= 1 && month <= 12 else { return .invalidCalendarDate }
        let maxDay = daysInMonth(year: year, month: month)
        guard day >= 1 && day <= maxDay else { return .invalidCalendarDate }
        guard hour >= 0 && hour <= 23,
              minute >= 0 && minute <= 59,
              second >= 0 && second <= 59 else {
            return .invalidCalendarDate
        }

        // 可选小数秒（任意位数，兼容 `.` 或 `,`）
        var fractionalSeconds: Double = 0
        if idx < end && (utf8[idx] == 0x2E || utf8[idx] == 0x2C) {
            utf8.formIndex(after: &idx)
            var scale = 0.1
            var fracDigits = 0
            while idx < end {
                let byte = utf8[idx]
                if byte >= 0x30 && byte <= 0x39 {
                    if fracDigits < 15 {
                        fractionalSeconds += Double(byte - 0x30) * scale
                        scale *= 0.1
                    }
                    fracDigits += 1
                    utf8.formIndex(after: &idx)
                } else {
                    break
                }
            }
            guard fracDigits > 0 else { return .invalidCalendarDate }
        }

        // 时区：`Z`/`z` 或 `±HH:MM` / `±HHMM` / `±HH`
        guard idx < end else { return .unrecognizedFormat }
        let tzByte = utf8[idx]
        let tzOffsetSeconds: Int
        if tzByte == 0x5A || tzByte == 0x7A { // 'Z' or 'z'
            utf8.formIndex(after: &idx)
            guard idx == end else { return .unrecognizedFormat }
            tzOffsetSeconds = 0
        } else if tzByte == 0x2B || tzByte == 0x2D { // '+' or '-'
            let sign = tzByte == 0x2B ? 1 : -1
            utf8.formIndex(after: &idx)
            guard let tzHour = readTwoDigits(), tzHour <= 23 else { return .invalidCalendarDate }
            let tzMinute: Int
            if idx == end {
                tzMinute = 0
            } else {
                if utf8[idx] == 0x3A { // ':'
                    utf8.formIndex(after: &idx)
                }
                guard let parsedMin = readTwoDigits(), parsedMin <= 59, idx == end else {
                    return .invalidCalendarDate
                }
                tzMinute = parsedMin
            }
            tzOffsetSeconds = sign * (tzHour * 3600 + tzMinute * 60)
        } else {
            return .unrecognizedFormat
        }

        let days = daysFromCivil(year: year, month: month, day: day)
        let wholeSeconds = days * 86_400
            + Int64(hour * 3600 + minute * 60 + second)
            - Int64(tzOffsetSeconds)
        return .parsed(Date(timeIntervalSince1970: Double(wholeSeconds) + fractionalSeconds))
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12:
            return 31
        case 4, 6, 9, 11:
            return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default:
            return 0
        }
    }

    /// Howard Hinnant civil-to-days 算法：返回相对 1970-01-01 的精确天数。
    private static func daysFromCivil(year yInput: Int, month m: Int, day d: Int) -> Int64 {
        let y = Int64(yInput) - (m <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mAdj = Int64(m + (m > 2 ? -3 : 9))
        let doy = (153 * mAdj + 2) / 5 + Int64(d) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        let style = encodingFormatStyle
        encoder.dateEncodingStrategy = .custom { date, encoder in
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
        let baseURL = try VeloAppSupportDirectory.resolve(override: baseDirectoryURL)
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

    /// 两阶段原子轨迹替换：先编码写入同目录暂存文件并保留原轨迹备份，再原子替换目标文件；
    /// 调用方在 `modelContext.save()` 成功后调用 `commitTrackSwap` 清理备份，失败则调用 `rollbackTrackSwap` 无损还原。
    func stageAndSwapTrackPoints(
        _ points: [TrackPoint],
        for rideID: UUID
    ) async throws -> (relativePath: String, backup: TrackFileSwapBackup) {
        let relPath = relativePath(for: rideID)
        let targetURL = try resolveFileURL(relativePath: relPath)
        let directoryURL = targetURL.deletingLastPathComponent()
        let fileManager = FileManager.default

        try fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )

        let token = UUID().uuidString
        let stagedURL = directoryURL.appending(
            path: "\(rideID.uuidString).staged-\(token).tmp",
            directoryHint: .notDirectory
        )
        let backupURL = directoryURL.appending(
            path: "\(rideID.uuidString).backup-\(token).tmp",
            directoryHint: .notDirectory
        )

        let encoded = try TrackDateCoding.makeEncoder().encode(points)
        try encoded.write(to: stagedURL, options: [.atomic])

        let hadOriginal = fileManager.fileExists(atPath: targetURL.path(percentEncoded: false))
        do {
            if hadOriginal {
                try fileManager.copyItem(at: targetURL, to: backupURL)
                _ = try fileManager.replaceItemAt(targetURL, withItemAt: stagedURL)
            } else {
                try fileManager.moveItem(at: stagedURL, to: targetURL)
            }
        } catch {
            try? fileManager.removeItem(at: stagedURL)
            try? fileManager.removeItem(at: backupURL)
            throw error
        }

        let backup = TrackFileSwapBackup(
            rideID: rideID,
            targetRelativePath: relPath,
            backupFileURL: hadOriginal ? backupURL : nil,
            hadOriginalFile: hadOriginal,
            previousTrackPoints: nil
        )
        return (relPath, backup)
    }

    func commitTrackSwap(_ backup: TrackFileSwapBackup) async {
        guard let backupURL = backup.backupFileURL else { return }
        try? FileManager.default.removeItem(at: backupURL)
    }

    func rollbackTrackSwap(_ backup: TrackFileSwapBackup) async {
        let fileManager = FileManager.default
        guard let targetURL = try? resolveFileURL(relativePath: backup.targetRelativePath) else {
            return
        }
        if backup.hadOriginalFile,
           let backupURL = backup.backupFileURL,
           fileManager.fileExists(atPath: backupURL.path(percentEncoded: false)) {
            if fileManager.fileExists(atPath: targetURL.path(percentEncoded: false)) {
                _ = try? fileManager.replaceItemAt(targetURL, withItemAt: backupURL)
            } else {
                try? fileManager.moveItem(at: backupURL, to: targetURL)
            }
        } else if !backup.hadOriginalFile {
            try? fileManager.removeItem(at: targetURL)
        }
    }
}

//
//  RideCheckpointStore.swift
//  VeloPro
//
//  Strava 级本地断点快照持久化（轻量元数据原子落盘 + 追加式 JSONL 轨迹 WAL 日志，
//  每 15 秒及暂停/恢复切换仅增量追加新增轨迹点，彻底消除长途骑行高频兆级全量 JSON 序列化）。
//

import Foundation

/// 断点恢复所需的最小骑行设置快照（严格剔除服务器地址、API Key、蓝牙外设绑定与音频偏好，
/// 杜绝敏感凭据或无关外设状态落盘至 `ActiveRideCheckpoint.json`）。
nonisolated struct RideCheckpointSettingsSnapshot: Codable, Sendable, Equatable {
    let bikeType: BikeType
    let riderWeightKg: Double
    let bikeWeightKg: Double
    let rollingResistanceCoefficient: Double
    let dragAreaCdA: Double
    let isAutoPauseEnabled: Bool
    let autoPauseSpeedThresholdKmh: Double
    let autoResumeSpeedThresholdKmh: Double
    let maxHeartRate: Int
    let restingHeartRate: Int
    let isMaxHeartRateLockedManually: Bool
    let isRestingHeartRateLockedManually: Bool
    let di2DrivetrainConfig: Di2DrivetrainConfig

    init(from settings: RideSettings) {
        self.bikeType = settings.bikeType
        self.riderWeightKg = settings.riderWeightKg
        self.bikeWeightKg = settings.bikeWeightKg
        self.rollingResistanceCoefficient = settings.rollingResistanceCoefficient
        self.dragAreaCdA = settings.dragAreaCdA
        self.isAutoPauseEnabled = settings.isAutoPauseEnabled
        self.autoPauseSpeedThresholdKmh = settings.autoPauseSpeedThresholdKmh
        self.autoResumeSpeedThresholdKmh = settings.autoResumeSpeedThresholdKmh
        self.maxHeartRate = settings.maxHeartRate
        self.restingHeartRate = settings.restingHeartRate
        self.isMaxHeartRateLockedManually = settings.isMaxHeartRateLockedManually
        self.isRestingHeartRateLockedManually = settings.isRestingHeartRateLockedManually
        self.di2DrivetrainConfig = settings.di2DrivetrainConfig
    }

    static let `default` = RideCheckpointSettingsSnapshot(from: .default)

    private enum CodingKeys: String, CodingKey {
        case bikeType
        case riderWeightKg
        case bikeWeightKg
        case rollingResistanceCoefficient
        case dragAreaCdA
        case isAutoPauseEnabled
        case autoPauseSpeedThresholdKmh
        case autoResumeSpeedThresholdKmh
        case maxHeartRate
        case restingHeartRate
        case isMaxHeartRateLockedManually
        case isRestingHeartRateLockedManually
        case di2DrivetrainConfig
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RideSettings.default
        let decodedBikeType = (try? container.decodeIfPresent(BikeType.self, forKey: .bikeType)) ?? defaults.bikeType
        self.bikeType = decodedBikeType
        self.riderWeightKg = (try? container.decodeIfPresent(Double.self, forKey: .riderWeightKg)) ?? defaults.riderWeightKg
        self.bikeWeightKg = (try? container.decodeIfPresent(Double.self, forKey: .bikeWeightKg)) ?? defaults.bikeWeightKg
        self.rollingResistanceCoefficient = (try? container.decodeIfPresent(Double.self, forKey: .rollingResistanceCoefficient))
            ?? decodedBikeType.defaultRollingResistance
        self.dragAreaCdA = (try? container.decodeIfPresent(Double.self, forKey: .dragAreaCdA))
            ?? decodedBikeType.defaultDragArea
        self.isAutoPauseEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .isAutoPauseEnabled))
            ?? defaults.isAutoPauseEnabled
        self.autoPauseSpeedThresholdKmh = (try? container.decodeIfPresent(Double.self, forKey: .autoPauseSpeedThresholdKmh))
            ?? defaults.autoPauseSpeedThresholdKmh
        self.autoResumeSpeedThresholdKmh = (try? container.decodeIfPresent(Double.self, forKey: .autoResumeSpeedThresholdKmh))
            ?? defaults.autoResumeSpeedThresholdKmh
        self.maxHeartRate = (try? container.decodeIfPresent(Int.self, forKey: .maxHeartRate)) ?? defaults.maxHeartRate
        self.restingHeartRate = (try? container.decodeIfPresent(Int.self, forKey: .restingHeartRate)) ?? defaults.restingHeartRate
        self.isMaxHeartRateLockedManually = (try? container.decodeIfPresent(Bool.self, forKey: .isMaxHeartRateLockedManually))
            ?? defaults.isMaxHeartRateLockedManually
        self.isRestingHeartRateLockedManually = (try? container.decodeIfPresent(Bool.self, forKey: .isRestingHeartRateLockedManually))
            ?? defaults.isRestingHeartRateLockedManually
        self.di2DrivetrainConfig = (try? container.decodeIfPresent(Di2DrivetrainConfig.self, forKey: .di2DrivetrainConfig))
            ?? defaults.di2DrivetrainConfig
    }

    /// 将最小恢复快照投影到目标 `RideSettings`（保留宿主的云端凭据、外设绑定与音频设置）。
    func applying(to base: RideSettings) -> RideSettings {
        var resolved = base
        resolved.bikeType = bikeType
        resolved.riderWeightKg = riderWeightKg
        resolved.bikeWeightKg = bikeWeightKg
        resolved.rollingResistanceCoefficient = rollingResistanceCoefficient
        resolved.dragAreaCdA = dragAreaCdA
        resolved.isAutoPauseEnabled = isAutoPauseEnabled
        resolved.autoPauseSpeedThresholdKmh = autoPauseSpeedThresholdKmh
        resolved.autoResumeSpeedThresholdKmh = autoResumeSpeedThresholdKmh
        resolved.maxHeartRate = maxHeartRate
        resolved.restingHeartRate = restingHeartRate
        resolved.isMaxHeartRateLockedManually = isMaxHeartRateLockedManually
        resolved.isRestingHeartRateLockedManually = isRestingHeartRateLockedManually
        resolved.di2DrivetrainConfig = di2DrivetrainConfig
        return resolved
    }

    /// 导出无凭据、无外设绑定的标准 `RideSettings` 副本。
    func toRideSettings() -> RideSettings {
        applying(to: .default)
    }
}

/// 断点轻量元数据与状态机累计器快照（落盘于 `ActiveRideCheckpoint.json`，保持约 1–2 KB 原子写入，不内嵌全量轨迹点）。
nonisolated struct RideCheckpointMetadata: Codable, Sendable, Equatable {
    static let currentFormatVersion = 3

    let formatVersion: Int
    let rideID: UUID
    let startDate: Date
    let savedAt: Date
    let state: RideState
    let trackPointCount: Int
    let movingTime: TimeInterval
    let elapsedTime: TimeInterval
    let totalDistance: Double
    let totalElevationGain: Double
    let totalElevationLoss: Double
    let currentAltitude: Double
    let maxSpeed: Double
    let heartRateStats: HeartRateCheckpointStats
    let powerStats: PowerCheckpointStats
    let cadenceStats: CadenceCheckpointStats?
    let lastDi2Gear: Di2GearState?
    let settingsSnapshot: RideCheckpointSettingsSnapshot

    /// 便捷视图：将最小设置快照投影为无凭据 `RideSettings`。
    var settings: RideSettings {
        settingsSnapshot.toRideSettings()
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case rideID
        case startDate
        case savedAt
        case state
        case trackPointCount
        case movingTime
        case elapsedTime
        case totalDistance
        case totalElevationGain
        case totalElevationLoss
        case currentAltitude
        case maxSpeed
        case heartRateStats
        case powerStats
        case cadenceStats
        case lastDi2Gear
        case settingsSnapshot
        case legacySettings = "settings"
    }

    init(
        formatVersion: Int = RideCheckpointMetadata.currentFormatVersion,
        rideID: UUID,
        startDate: Date,
        savedAt: Date,
        state: RideState,
        trackPointCount: Int,
        movingTime: TimeInterval,
        elapsedTime: TimeInterval,
        totalDistance: Double,
        totalElevationGain: Double,
        totalElevationLoss: Double,
        currentAltitude: Double,
        maxSpeed: Double,
        heartRateStats: HeartRateCheckpointStats,
        powerStats: PowerCheckpointStats,
        cadenceStats: CadenceCheckpointStats? = nil,
        lastDi2Gear: Di2GearState? = nil,
        settingsSnapshot: RideCheckpointSettingsSnapshot
    ) {
        self.formatVersion = formatVersion
        self.rideID = rideID
        self.startDate = startDate
        self.savedAt = savedAt
        self.state = state
        self.trackPointCount = max(0, trackPointCount)
        self.movingTime = movingTime
        self.elapsedTime = elapsedTime
        self.totalDistance = totalDistance
        self.totalElevationGain = totalElevationGain
        self.totalElevationLoss = totalElevationLoss
        self.currentAltitude = currentAltitude
        self.maxSpeed = maxSpeed
        self.heartRateStats = heartRateStats
        self.powerStats = powerStats
        self.cadenceStats = cadenceStats
        self.lastDi2Gear = lastDi2Gear
        self.settingsSnapshot = settingsSnapshot
    }

    init(
        formatVersion: Int = RideCheckpointMetadata.currentFormatVersion,
        rideID: UUID,
        startDate: Date,
        savedAt: Date,
        state: RideState,
        trackPointCount: Int,
        movingTime: TimeInterval,
        elapsedTime: TimeInterval,
        totalDistance: Double,
        totalElevationGain: Double,
        totalElevationLoss: Double,
        currentAltitude: Double,
        maxSpeed: Double,
        heartRateStats: HeartRateCheckpointStats,
        powerStats: PowerCheckpointStats,
        cadenceStats: CadenceCheckpointStats? = nil,
        lastDi2Gear: Di2GearState? = nil,
        settings: RideSettings
    ) {
        self.init(
            formatVersion: formatVersion,
            rideID: rideID,
            startDate: startDate,
            savedAt: savedAt,
            state: state,
            trackPointCount: trackPointCount,
            movingTime: movingTime,
            elapsedTime: elapsedTime,
            totalDistance: totalDistance,
            totalElevationGain: totalElevationGain,
            totalElevationLoss: totalElevationLoss,
            currentAltitude: currentAltitude,
            maxSpeed: maxSpeed,
            heartRateStats: heartRateStats,
            powerStats: powerStats,
            cadenceStats: cadenceStats,
            lastDi2Gear: lastDi2Gear,
            settingsSnapshot: RideCheckpointSettingsSnapshot(from: settings)
        )
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formatVersion = (try? container.decodeIfPresent(Int.self, forKey: .formatVersion)) ?? 1
        self.rideID = try container.decode(UUID.self, forKey: .rideID)
        self.startDate = try container.decode(Date.self, forKey: .startDate)
        self.savedAt = (try? container.decodeIfPresent(Date.self, forKey: .savedAt)) ?? self.startDate
        self.state = (try? container.decodeIfPresent(RideState.self, forKey: .state)) ?? .riding
        self.trackPointCount = max(0, (try? container.decodeIfPresent(Int.self, forKey: .trackPointCount)) ?? 0)
        self.movingTime = (try? container.decodeIfPresent(TimeInterval.self, forKey: .movingTime)) ?? 0
        self.elapsedTime = (try? container.decodeIfPresent(TimeInterval.self, forKey: .elapsedTime)) ?? self.movingTime
        self.totalDistance = (try? container.decodeIfPresent(Double.self, forKey: .totalDistance)) ?? 0
        self.totalElevationGain = (try? container.decodeIfPresent(Double.self, forKey: .totalElevationGain)) ?? 0
        self.totalElevationLoss = (try? container.decodeIfPresent(Double.self, forKey: .totalElevationLoss)) ?? 0
        self.currentAltitude = (try? container.decodeIfPresent(Double.self, forKey: .currentAltitude)) ?? 0
        self.maxSpeed = (try? container.decodeIfPresent(Double.self, forKey: .maxSpeed)) ?? 0
        self.heartRateStats = (try? container.decodeIfPresent(HeartRateCheckpointStats.self, forKey: .heartRateStats)) ?? .empty
        self.powerStats = (try? container.decodeIfPresent(PowerCheckpointStats.self, forKey: .powerStats)) ?? .empty
        self.cadenceStats = try? container.decodeIfPresent(CadenceCheckpointStats.self, forKey: .cadenceStats)
        self.lastDi2Gear = try? container.decodeIfPresent(Di2GearState.self, forKey: .lastDi2Gear)
        if let snapshot = try? container.decodeIfPresent(RideCheckpointSettingsSnapshot.self, forKey: .settingsSnapshot) {
            self.settingsSnapshot = snapshot
        } else if let legacySnapshot = try? container.decodeIfPresent(RideCheckpointSettingsSnapshot.self, forKey: .legacySettings) {
            self.settingsSnapshot = legacySnapshot
        } else if let legacyFull = try? container.decodeIfPresent(RideSettings.self, forKey: .legacySettings) {
            self.settingsSnapshot = RideCheckpointSettingsSnapshot(from: legacyFull)
        } else {
            self.settingsSnapshot = .default
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(rideID, forKey: .rideID)
        try container.encode(startDate, forKey: .startDate)
        try container.encode(savedAt, forKey: .savedAt)
        try container.encode(state, forKey: .state)
        try container.encode(trackPointCount, forKey: .trackPointCount)
        try container.encode(movingTime, forKey: .movingTime)
        try container.encode(elapsedTime, forKey: .elapsedTime)
        try container.encode(totalDistance, forKey: .totalDistance)
        try container.encode(totalElevationGain, forKey: .totalElevationGain)
        try container.encode(totalElevationLoss, forKey: .totalElevationLoss)
        try container.encode(currentAltitude, forKey: .currentAltitude)
        try container.encode(maxSpeed, forKey: .maxSpeed)
        try container.encode(heartRateStats, forKey: .heartRateStats)
        try container.encode(powerStats, forKey: .powerStats)
        try container.encodeIfPresent(cadenceStats, forKey: .cadenceStats)
        try container.encodeIfPresent(lastDi2Gear, forKey: .lastDi2Gear)
        try container.encode(settingsSnapshot, forKey: .settingsSnapshot)
    }
}

/// 进行中骑行的完整恢复断点快照（由轻量元数据与 `ActiveRideTrack.jsonl` 重建，用于崩溃/意外终止后热恢复或直接保存）。
nonisolated struct RideCheckpoint: Codable, Sendable, Equatable {
    let rideID: UUID
    let startDate: Date
    let savedAt: Date
    let state: RideState
    let trackPoints: [TrackPoint]
    let movingTime: TimeInterval
    let elapsedTime: TimeInterval
    let totalDistance: Double
    let totalElevationGain: Double
    let totalElevationLoss: Double
    let currentAltitude: Double
    let maxSpeed: Double
    let heartRateStats: HeartRateCheckpointStats
    let powerStats: PowerCheckpointStats
    let cadenceStats: CadenceCheckpointStats?
    let lastDi2Gear: Di2GearState?
    let settingsSnapshot: RideCheckpointSettingsSnapshot

    /// 便捷视图：将最小设置快照投影为无凭据 `RideSettings`。
    var settings: RideSettings {
        settingsSnapshot.toRideSettings()
    }

    private enum CodingKeys: String, CodingKey {
        case rideID
        case startDate
        case savedAt
        case state
        case trackPoints
        case movingTime
        case elapsedTime
        case totalDistance
        case totalElevationGain
        case totalElevationLoss
        case currentAltitude
        case maxSpeed
        case heartRateStats
        case powerStats
        case cadenceStats
        case lastDi2Gear
        case settingsSnapshot
        case legacySettings = "settings"
    }

    init(
        rideID: UUID,
        startDate: Date,
        savedAt: Date,
        state: RideState,
        trackPoints: [TrackPoint],
        movingTime: TimeInterval,
        elapsedTime: TimeInterval,
        totalDistance: Double,
        totalElevationGain: Double,
        totalElevationLoss: Double,
        currentAltitude: Double,
        maxSpeed: Double,
        heartRateStats: HeartRateCheckpointStats,
        powerStats: PowerCheckpointStats,
        cadenceStats: CadenceCheckpointStats? = nil,
        lastDi2Gear: Di2GearState? = nil,
        settingsSnapshot: RideCheckpointSettingsSnapshot
    ) {
        self.rideID = rideID
        self.startDate = startDate
        self.savedAt = savedAt
        self.state = state
        self.trackPoints = trackPoints
        self.movingTime = movingTime
        self.elapsedTime = elapsedTime
        self.totalDistance = totalDistance
        self.totalElevationGain = totalElevationGain
        self.totalElevationLoss = totalElevationLoss
        self.currentAltitude = currentAltitude
        self.maxSpeed = maxSpeed
        self.heartRateStats = heartRateStats
        self.powerStats = powerStats
        self.cadenceStats = cadenceStats
        self.lastDi2Gear = lastDi2Gear
        self.settingsSnapshot = settingsSnapshot
    }

    init(
        rideID: UUID,
        startDate: Date,
        savedAt: Date,
        state: RideState,
        trackPoints: [TrackPoint],
        movingTime: TimeInterval,
        elapsedTime: TimeInterval,
        totalDistance: Double,
        totalElevationGain: Double,
        totalElevationLoss: Double,
        currentAltitude: Double,
        maxSpeed: Double,
        heartRateStats: HeartRateCheckpointStats,
        powerStats: PowerCheckpointStats,
        cadenceStats: CadenceCheckpointStats? = nil,
        lastDi2Gear: Di2GearState? = nil,
        settings: RideSettings
    ) {
        self.init(
            rideID: rideID,
            startDate: startDate,
            savedAt: savedAt,
            state: state,
            trackPoints: trackPoints,
            movingTime: movingTime,
            elapsedTime: elapsedTime,
            totalDistance: totalDistance,
            totalElevationGain: totalElevationGain,
            totalElevationLoss: totalElevationLoss,
            currentAltitude: currentAltitude,
            maxSpeed: maxSpeed,
            heartRateStats: heartRateStats,
            powerStats: powerStats,
            cadenceStats: cadenceStats,
            lastDi2Gear: lastDi2Gear,
            settingsSnapshot: RideCheckpointSettingsSnapshot(from: settings)
        )
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.rideID = try container.decode(UUID.self, forKey: .rideID)
        self.startDate = try container.decode(Date.self, forKey: .startDate)
        self.savedAt = (try? container.decodeIfPresent(Date.self, forKey: .savedAt)) ?? self.startDate
        self.state = (try? container.decodeIfPresent(RideState.self, forKey: .state)) ?? .riding
        self.trackPoints = (try? container.decodeIfPresent([TrackPoint].self, forKey: .trackPoints)) ?? []
        self.movingTime = (try? container.decodeIfPresent(TimeInterval.self, forKey: .movingTime)) ?? 0
        self.elapsedTime = (try? container.decodeIfPresent(TimeInterval.self, forKey: .elapsedTime)) ?? self.movingTime
        self.totalDistance = (try? container.decodeIfPresent(Double.self, forKey: .totalDistance)) ?? 0
        self.totalElevationGain = (try? container.decodeIfPresent(Double.self, forKey: .totalElevationGain)) ?? 0
        self.totalElevationLoss = (try? container.decodeIfPresent(Double.self, forKey: .totalElevationLoss)) ?? 0
        self.currentAltitude = (try? container.decodeIfPresent(Double.self, forKey: .currentAltitude)) ?? 0
        self.maxSpeed = (try? container.decodeIfPresent(Double.self, forKey: .maxSpeed)) ?? 0
        self.heartRateStats = (try? container.decodeIfPresent(HeartRateCheckpointStats.self, forKey: .heartRateStats)) ?? .empty
        self.powerStats = (try? container.decodeIfPresent(PowerCheckpointStats.self, forKey: .powerStats)) ?? .empty
        self.cadenceStats = try? container.decodeIfPresent(CadenceCheckpointStats.self, forKey: .cadenceStats)
        self.lastDi2Gear = try? container.decodeIfPresent(Di2GearState.self, forKey: .lastDi2Gear)
        if let snapshot = try? container.decodeIfPresent(RideCheckpointSettingsSnapshot.self, forKey: .settingsSnapshot) {
            self.settingsSnapshot = snapshot
        } else if let legacySnapshot = try? container.decodeIfPresent(RideCheckpointSettingsSnapshot.self, forKey: .legacySettings) {
            self.settingsSnapshot = legacySnapshot
        } else if let legacyFull = try? container.decodeIfPresent(RideSettings.self, forKey: .legacySettings) {
            self.settingsSnapshot = RideCheckpointSettingsSnapshot(from: legacyFull)
        } else {
            self.settingsSnapshot = .default
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rideID, forKey: .rideID)
        try container.encode(startDate, forKey: .startDate)
        try container.encode(savedAt, forKey: .savedAt)
        try container.encode(state, forKey: .state)
        try container.encode(trackPoints, forKey: .trackPoints)
        try container.encode(movingTime, forKey: .movingTime)
        try container.encode(elapsedTime, forKey: .elapsedTime)
        try container.encode(totalDistance, forKey: .totalDistance)
        try container.encode(totalElevationGain, forKey: .totalElevationGain)
        try container.encode(totalElevationLoss, forKey: .totalElevationLoss)
        try container.encode(currentAltitude, forKey: .currentAltitude)
        try container.encode(maxSpeed, forKey: .maxSpeed)
        try container.encode(heartRateStats, forKey: .heartRateStats)
        try container.encode(powerStats, forKey: .powerStats)
        try container.encodeIfPresent(cadenceStats, forKey: .cadenceStats)
        try container.encodeIfPresent(lastDi2Gear, forKey: .lastDi2Gear)
        try container.encode(settingsSnapshot, forKey: .settingsSnapshot)
    }

    init(metadata: RideCheckpointMetadata, trackPoints: [TrackPoint]) {
        self.init(
            rideID: metadata.rideID,
            startDate: metadata.startDate,
            savedAt: metadata.savedAt,
            state: metadata.state,
            trackPoints: trackPoints,
            movingTime: metadata.movingTime,
            elapsedTime: metadata.elapsedTime,
            totalDistance: metadata.totalDistance,
            totalElevationGain: metadata.totalElevationGain,
            totalElevationLoss: metadata.totalElevationLoss,
            currentAltitude: metadata.currentAltitude,
            maxSpeed: metadata.maxSpeed,
            heartRateStats: metadata.heartRateStats,
            powerStats: metadata.powerStats,
            cadenceStats: metadata.cadenceStats,
            lastDi2Gear: metadata.lastDi2Gear,
            settingsSnapshot: metadata.settingsSnapshot
        )
    }

    /// 导出不含全量轨迹点的轻量元数据快照。
    var metadata: RideCheckpointMetadata {
        RideCheckpointMetadata(
            rideID: rideID,
            startDate: startDate,
            savedAt: savedAt,
            state: state,
            trackPointCount: trackPoints.count,
            movingTime: movingTime,
            elapsedTime: elapsedTime,
            totalDistance: totalDistance,
            totalElevationGain: totalElevationGain,
            totalElevationLoss: totalElevationLoss,
            currentAltitude: currentAltitude,
            maxSpeed: maxSpeed,
            heartRateStats: heartRateStats,
            powerStats: powerStats,
            cadenceStats: cadenceStats,
            lastDi2Gear: lastDi2Gear,
            settingsSnapshot: settingsSnapshot
        )
    }

    /// 是否具备有效可恢复骑行数据（有效轨迹点数 > 0 或移动时长 > 5 秒）。
    var isRecoverable: Bool {
        !trackPoints.isEmpty || movingTime > 5.0
    }
}

/// 断点持久化存储协议（支持增量 WAL 追加、依赖注入与测试替身）。
nonisolated protocol RideCheckpointStoreProtocol: Sendable {
    func saveCheckpoint(_ checkpoint: RideCheckpoint) async throws
    func saveCheckpoint(
        metadata: RideCheckpointMetadata,
        appendingTrackPoints newPoints: [TrackPoint],
        resetTrackLog: Bool
    ) async throws
    func loadCheckpoint() async throws -> RideCheckpoint?
    func clearCheckpoint() async throws
}

nonisolated extension RideCheckpointStoreProtocol {
    func saveCheckpoint(
        metadata: RideCheckpointMetadata,
        appendingTrackPoints newPoints: [TrackPoint],
        resetTrackLog: Bool
    ) async throws {
        try await saveCheckpoint(
            RideCheckpoint(metadata: metadata, trackPoints: newPoints)
        )
    }
}

/// 内部双格式兼容解码载荷：同时兼容新版轻量元数据（无 `trackPoints`，最小 `settingsSnapshot`）与旧版内嵌 `trackPoints` / 完整 `settings` 断点文件。
private nonisolated struct StoredRideCheckpointFile: Decodable {
    let formatVersion: Int?
    let rideID: UUID
    let startDate: Date
    let savedAt: Date
    let state: RideState
    let trackPointCount: Int?
    let trackPoints: [TrackPoint]?
    let movingTime: TimeInterval
    let elapsedTime: TimeInterval
    let totalDistance: Double
    let totalElevationGain: Double
    let totalElevationLoss: Double
    let currentAltitude: Double
    let maxSpeed: Double
    let heartRateStats: HeartRateCheckpointStats
    let powerStats: PowerCheckpointStats
    let cadenceStats: CadenceCheckpointStats?
    let lastDi2Gear: Di2GearState?
    let settingsSnapshot: RideCheckpointSettingsSnapshot

    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case rideID
        case startDate
        case savedAt
        case state
        case trackPointCount
        case trackPoints
        case movingTime
        case elapsedTime
        case totalDistance
        case totalElevationGain
        case totalElevationLoss
        case currentAltitude
        case maxSpeed
        case heartRateStats
        case powerStats
        case cadenceStats
        case lastDi2Gear
        case settingsSnapshot
        case legacySettings = "settings"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formatVersion = try? container.decodeIfPresent(Int.self, forKey: .formatVersion)
        self.rideID = try container.decode(UUID.self, forKey: .rideID)
        self.startDate = try container.decode(Date.self, forKey: .startDate)
        self.savedAt = (try? container.decodeIfPresent(Date.self, forKey: .savedAt)) ?? self.startDate
        self.state = (try? container.decodeIfPresent(RideState.self, forKey: .state)) ?? .riding
        self.trackPointCount = try? container.decodeIfPresent(Int.self, forKey: .trackPointCount)
        self.trackPoints = try? container.decodeIfPresent([TrackPoint].self, forKey: .trackPoints)
        self.movingTime = (try? container.decodeIfPresent(TimeInterval.self, forKey: .movingTime)) ?? 0
        self.elapsedTime = (try? container.decodeIfPresent(TimeInterval.self, forKey: .elapsedTime)) ?? self.movingTime
        self.totalDistance = (try? container.decodeIfPresent(Double.self, forKey: .totalDistance)) ?? 0
        self.totalElevationGain = (try? container.decodeIfPresent(Double.self, forKey: .totalElevationGain)) ?? 0
        self.totalElevationLoss = (try? container.decodeIfPresent(Double.self, forKey: .totalElevationLoss)) ?? 0
        self.currentAltitude = (try? container.decodeIfPresent(Double.self, forKey: .currentAltitude)) ?? 0
        self.maxSpeed = (try? container.decodeIfPresent(Double.self, forKey: .maxSpeed)) ?? 0
        self.heartRateStats = (try? container.decodeIfPresent(HeartRateCheckpointStats.self, forKey: .heartRateStats)) ?? .empty
        self.powerStats = (try? container.decodeIfPresent(PowerCheckpointStats.self, forKey: .powerStats)) ?? .empty
        self.cadenceStats = try? container.decodeIfPresent(CadenceCheckpointStats.self, forKey: .cadenceStats)
        self.lastDi2Gear = try? container.decodeIfPresent(Di2GearState.self, forKey: .lastDi2Gear)
        if let snapshot = try? container.decodeIfPresent(RideCheckpointSettingsSnapshot.self, forKey: .settingsSnapshot) {
            self.settingsSnapshot = snapshot
        } else if let legacySnapshot = try? container.decodeIfPresent(RideCheckpointSettingsSnapshot.self, forKey: .legacySettings) {
            self.settingsSnapshot = legacySnapshot
        } else if let legacyFull = try? container.decodeIfPresent(RideSettings.self, forKey: .legacySettings) {
            self.settingsSnapshot = RideCheckpointSettingsSnapshot(from: legacyFull)
        } else {
            self.settingsSnapshot = .default
        }
    }

    func toMetadata(resolvedTrackPointCount: Int) -> RideCheckpointMetadata {
        RideCheckpointMetadata(
            formatVersion: formatVersion ?? 1,
            rideID: rideID,
            startDate: startDate,
            savedAt: savedAt,
            state: state,
            trackPointCount: resolvedTrackPointCount,
            movingTime: movingTime,
            elapsedTime: elapsedTime,
            totalDistance: totalDistance,
            totalElevationGain: totalElevationGain,
            totalElevationLoss: totalElevationLoss,
            currentAltitude: currentAltitude,
            maxSpeed: maxSpeed,
            heartRateStats: heartRateStats,
            powerStats: powerStats,
            cadenceStats: cadenceStats,
            lastDi2Gear: lastDi2Gear,
            settingsSnapshot: settingsSnapshot
        )
    }
}

/// 并发安全的双文件 WAL 断点管理器：
/// - `ActiveRideCheckpoint.json`：仅保存轻量元数据与累计器快照（~1–2 KB 原子覆盖写）
/// - `ActiveRideTrack_<rideID>.jsonl`：按 `rideID` 物理隔离的追加式 NDJSON/JSONL 日志（小数秒 `TrackDateCoding`），向后兼容读取旧版 `ActiveRideTrack.jsonl`
/// - 读取时兼容旧版内嵌 `trackPoints` 断点，按 `stored.trackPointCount` 对齐/截断，并对崩溃导致的损坏尾行宽容跳过，确保前面有效轨迹 100% 恢复。
actor RideCheckpointStore: RideCheckpointStoreProtocol {
    static let shared = RideCheckpointStore()
    static let trackLogFileName = "ActiveRideTrack.jsonl"
    static let trackLogFilePrefix = "ActiveRideTrack_"
    static let trackLogFileExtension = ".jsonl"

    private let customFileURL: URL?
    /// 当从旧版内嵌断点、旧文件名或含截断/超额尾行的 JSONL 恢复后，记住完整干净轨迹点，以便下次增量追加前先无损重写干净 WAL。
    private var pendingTrackLogRecovery: (rideID: UUID, points: [TrackPoint])?

    init(fileURL: URL? = nil) {
        self.customFileURL = fileURL
    }

    static func trackLogFileName(for rideID: UUID) -> String {
        "\(trackLogFilePrefix)\(rideID.uuidString)\(trackLogFileExtension)"
    }

    func resolveFileURL() throws -> URL {
        if let customFileURL {
            return customFileURL
        }
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw TrackStorageError.applicationSupportUnavailable
        }
        return appSupport
            .appending(path: "VeloPro", directoryHint: .isDirectory)
            .appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
    }

    /// 返回旧版固定 WAL 轨迹路径 `ActiveRideTrack.jsonl`（用于向后兼容读取与清扫）。
    func resolveTrackLogURL() throws -> URL {
        let metadataURL = try resolveFileURL()
        return metadataURL
            .deletingLastPathComponent()
            .appending(path: Self.trackLogFileName, directoryHint: .notDirectory)
    }

    /// 返回按 `rideID` 隔离的 WAL 轨迹路径 `ActiveRideTrack_<rideID>.jsonl`。
    func resolveTrackLogURL(for rideID: UUID) throws -> URL {
        let metadataURL = try resolveFileURL()
        return metadataURL
            .deletingLastPathComponent()
            .appending(path: Self.trackLogFileName(for: rideID), directoryHint: .notDirectory)
    }

    func saveCheckpoint(_ checkpoint: RideCheckpoint) async throws {
        try await saveCheckpoint(
            metadata: checkpoint.metadata,
            appendingTrackPoints: checkpoint.trackPoints,
            resetTrackLog: true
        )
    }

    func saveCheckpoint(
        metadata: RideCheckpointMetadata,
        appendingTrackPoints newPoints: [TrackPoint],
        resetTrackLog: Bool
    ) async throws {
        let metadataURL = try resolveFileURL()
        let trackLogURL = try resolveTrackLogURL(for: metadata.rideID)
        let directoryURL = metadataURL.deletingLastPathComponent()

        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )

        let encoder = TrackDateCoding.makeEncoder()

        // 1. 先落盘/追加按 rideID 隔离的 WAL 轨迹日志（仅在磁盘写入成功后才清空 pendingTrackLogRecovery）
        if resetTrackLog {
            let fullLogData = try Self.encodeJSONLLines(newPoints, encoder: encoder)
            try fullLogData.write(to: trackLogURL, options: [.atomic])
            pendingTrackLogRecovery = nil
        } else if let recovery = pendingTrackLogRecovery, recovery.rideID == metadata.rideID {
            var combined = recovery.points
            combined.append(contentsOf: newPoints)
            let repairedLogData = try Self.encodeJSONLLines(combined, encoder: encoder)
            try repairedLogData.write(to: trackLogURL, options: [.atomic])
            pendingTrackLogRecovery = nil
        } else if !newPoints.isEmpty {
            let chunkData = try Self.encodeJSONLLines(newPoints, encoder: encoder)
            try Self.appendDataToFile(chunkData, at: trackLogURL)
        }

        // 2. 原子更新约 1–2 KB 的轻量元数据快照（不内嵌全量轨迹点）
        let metadataData = try encoder.encode(metadata)
        try metadataData.write(to: metadataURL, options: [.atomic])

        // 3. 若本次为新骑行/全量重建，清理其他 rideID 或旧格式遗留的 WAL 文件防止跨骑行残留
        if resetTrackLog {
            cleanupObsoleteTrackLogs(in: directoryURL, keepingFileName: trackLogURL.lastPathComponent)
        }
    }

    func loadCheckpoint() async throws -> RideCheckpoint? {
        let metadataURL = try resolveFileURL()
        let metadataPath = metadataURL.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: metadataPath) else {
            return nil
        }

        let metadataData = try Data(contentsOf: metadataURL)
        let decoder = TrackDateCoding.makeDecoder()
        let stored = try decoder.decode(StoredRideCheckpointFile.self, from: metadataData)

        let scopedTrackLogURL = try resolveTrackLogURL(for: stored.rideID)
        let scopedTrackLogPath = scopedTrackLogURL.path(percentEncoded: false)
        let legacyTrackLogURL = try resolveTrackLogURL()
        let legacyTrackLogPath = legacyTrackLogURL.path(percentEncoded: false)

        let resolvedPoints: [TrackPoint]
        if FileManager.default.fileExists(atPath: scopedTrackLogPath) {
            let logData = try Data(contentsOf: scopedTrackLogURL)
            let parsed = Self.decodeJSONLLines(from: logData, decoder: decoder)
            let aligned = Self.alignParsedPoints(parsed.points, expectedCount: stored.trackPointCount)
            resolvedPoints = aligned.points
            if parsed.hadCorruptTail || !parsed.endsWithNewline || aligned.wasTruncated {
                pendingTrackLogRecovery = (rideID: stored.rideID, points: aligned.points)
            } else {
                pendingTrackLogRecovery = nil
            }
        } else if FileManager.default.fileExists(atPath: legacyTrackLogPath) {
            // 向后兼容旧版固定文件名 ActiveRideTrack.jsonl，并在下次追加前迁移至按 rideID 隔离的新 WAL
            let logData = try Data(contentsOf: legacyTrackLogURL)
            let parsed = Self.decodeJSONLLines(from: logData, decoder: decoder)
            let aligned = Self.alignParsedPoints(parsed.points, expectedCount: stored.trackPointCount)
            resolvedPoints = aligned.points
            pendingTrackLogRecovery = (rideID: stored.rideID, points: aligned.points)
        } else if let legacyEmbedded = stored.trackPoints, !legacyEmbedded.isEmpty {
            // 向后兼容旧版内嵌全量 trackPoints 的单文件断点
            resolvedPoints = legacyEmbedded
            pendingTrackLogRecovery = (rideID: stored.rideID, points: legacyEmbedded)
        } else {
            resolvedPoints = []
            pendingTrackLogRecovery = nil
        }

        let metadata = stored.toMetadata(resolvedTrackPointCount: resolvedPoints.count)
        return RideCheckpoint(metadata: metadata, trackPoints: resolvedPoints)
    }

    func clearCheckpoint() async throws {
        pendingTrackLogRecovery = nil

        let metadataURL = try resolveFileURL()
        let directoryURL = metadataURL.deletingLastPathComponent()
        let metadataPath = metadataURL.path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: metadataPath) {
            try FileManager.default.removeItem(at: metadataURL)
        }

        let legacyTrackLogURL = try resolveTrackLogURL()
        let legacyTrackLogPath = legacyTrackLogURL.path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: legacyTrackLogPath) {
            try FileManager.default.removeItem(at: legacyTrackLogURL)
        }

        if let contents = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) {
            for itemURL in contents {
                let name = itemURL.lastPathComponent
                if name.hasPrefix(Self.trackLogFilePrefix) && name.hasSuffix(Self.trackLogFileExtension) {
                    try FileManager.default.removeItem(at: itemURL)
                }
            }
        }
    }

    private func cleanupObsoleteTrackLogs(in directoryURL: URL, keepingFileName: String) {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for itemURL in contents {
            let name = itemURL.lastPathComponent
            guard name != keepingFileName else { continue }
            let isLegacy = (name == Self.trackLogFileName)
            let isScopedOtherRide = name.hasPrefix(Self.trackLogFilePrefix)
                && name.hasSuffix(Self.trackLogFileExtension)
            if isLegacy || isScopedOtherRide {
                try? FileManager.default.removeItem(at: itemURL)
            }
        }
    }

    /// 按元数据记录的 `expectedCount` 对齐/截断 WAL 解析点，防止 WAL 已追加但元数据未落盘导致的未提交尾点撕裂。
    private static func alignParsedPoints(
        _ points: [TrackPoint],
        expectedCount: Int?
    ) -> (points: [TrackPoint], wasTruncated: Bool) {
        guard let expectedCount, expectedCount >= 0 else {
            return (points, false)
        }
        if points.count > expectedCount {
            return (Array(points.prefix(expectedCount)), true)
        }
        return (points, false)
    }

    // MARK: - NDJSON / JSONL 编码、追加与崩溃尾行容错解析

    private static func encodeJSONLLines(
        _ points: [TrackPoint],
        encoder: JSONEncoder
    ) throws -> Data {
        guard !points.isEmpty else { return Data() }
        var output = Data()
        output.reserveCapacity(points.count * 220)
        let newline = UInt8(ascii: "\n")
        for point in points {
            let lineData = try encoder.encode(point)
            output.append(lineData)
            output.append(newline)
        }
        return output
    }

    private static func appendDataToFile(_ data: Data, at fileURL: URL) throws {
        guard !data.isEmpty else { return }
        let path = fileURL.path(percentEncoded: false)
        if !FileManager.default.fileExists(atPath: path) {
            try data.write(to: fileURL, options: [.atomic])
            return
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    private struct JSONLParseResult {
        let points: [TrackPoint]
        let hadCorruptTail: Bool
        let endsWithNewline: Bool
    }

    /// 逐行解析 `ActiveRideTrack.jsonl`：
    /// - 按原始字节 `0x0A` 分行，避免尾部截断的多字节 UTF-8 导致整文件解码失败；
    /// - 若最后一条非空记录因杀进程或断电被截断损坏，宽容跳过该损坏尾行，完整保留前面全部有效轨迹点。
    private static func decodeJSONLLines(
        from data: Data,
        decoder: JSONDecoder
    ) -> JSONLParseResult {
        guard !data.isEmpty else {
            return JSONLParseResult(points: [], hadCorruptTail: false, endsWithNewline: true)
        }

        let newlineByte = UInt8(ascii: "\n")
        let carriageReturnByte = UInt8(ascii: "\r")
        let endsWithNewline = data.last == newlineByte

        var nonEmptySlices: [Data] = []
        var lineStart = data.startIndex
        var cursor = data.startIndex

        while cursor < data.endIndex {
            if data[cursor] == newlineByte {
                var lineEnd = cursor
                if lineEnd > lineStart && data[data.index(before: lineEnd)] == carriageReturnByte {
                    lineEnd = data.index(before: lineEnd)
                }
                if lineEnd > lineStart {
                    let slice = data[lineStart..<lineEnd]
                    if slice.contains(where: { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") }) {
                        nonEmptySlices.append(Data(slice))
                    }
                }
                lineStart = data.index(after: cursor)
            }
            cursor = data.index(after: cursor)
        }

        if lineStart < data.endIndex {
            var lineEnd = data.endIndex
            if lineEnd > lineStart && data[data.index(before: lineEnd)] == carriageReturnByte {
                lineEnd = data.index(before: lineEnd)
            }
            if lineEnd > lineStart {
                let slice = data[lineStart..<lineEnd]
                if slice.contains(where: { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") }) {
                    nonEmptySlices.append(Data(slice))
                }
            }
        }

        var points: [TrackPoint] = []
        points.reserveCapacity(nonEmptySlices.count)
        var hadCorruptTail = false

        for (index, lineData) in nonEmptySlices.enumerated() {
            do {
                let point = try decoder.decode(TrackPoint.self, from: lineData)
                points.append(point)
            } catch {
                if index == nonEmptySlices.count - 1 {
                    // 崩溃/断电导致末尾行截断损坏：宽容忽略尾行，保住前面全部轨迹点
                    hadCorruptTail = true
                    break
                }
                // 极端情况下若中间行损坏，同样跳过脏行继续恢复其余有效轨迹点
                hadCorruptTail = true
                continue
            }
        }

        return JSONLParseResult(
            points: points,
            hadCorruptTail: hadCorruptTail,
            endsWithNewline: endsWithNewline
        )
    }
}

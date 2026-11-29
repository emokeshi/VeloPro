//
//  RideCheckpointStore.swift
//  VeloPro
//
//  Strava 级本地断点快照持久化（每 15 秒及暂停/恢复切换原子落盘，防崩溃/杀进程丢数据）。
//

import Foundation

/// 进行中骑行的本地断点快照（用于崩溃/意外终止后热恢复或直接保存）。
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
    let settings: RideSettings

    /// 是否具备有效可恢复骑行数据（有效轨迹点数 > 0 或移动时长 > 5 秒）。
    var isRecoverable: Bool {
        !trackPoints.isEmpty || movingTime > 5.0
    }
}

/// 断点持久化存储协议（支持依赖注入与测试替身）。
nonisolated protocol RideCheckpointStoreProtocol: Sendable {
    func saveCheckpoint(_ checkpoint: RideCheckpoint) async throws
    func loadCheckpoint() async throws -> RideCheckpoint?
    func clearCheckpoint() async throws
}

/// 并发安全的原子断点管理器，默认持久化于 `Application Support/VeloPro/ActiveRideCheckpoint.json`。
actor RideCheckpointStore: RideCheckpointStoreProtocol {
    static let shared = RideCheckpointStore()

    private let customFileURL: URL?

    init(fileURL: URL? = nil) {
        self.customFileURL = fileURL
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

    func saveCheckpoint(_ checkpoint: RideCheckpoint) async throws {
        let fileURL = try resolveFileURL()
        let directoryURL = fileURL.deletingLastPathComponent()

        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )

        let encoder = TrackDateCoding.makeEncoder()
        let data = try encoder.encode(checkpoint)
        try data.write(to: fileURL, options: [.atomic])
    }

    func loadCheckpoint() async throws -> RideCheckpoint? {
        let fileURL = try resolveFileURL()
        let path = fileURL.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = TrackDateCoding.makeDecoder()
        return try decoder.decode(RideCheckpoint.self, from: data)
    }

    func clearCheckpoint() async throws {
        let fileURL = try resolveFileURL()
        let path = fileURL.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else {
            return
        }
        try FileManager.default.removeItem(at: fileURL)
    }
}

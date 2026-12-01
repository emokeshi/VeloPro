//
//  RideSettingsStore.swift
//  VeloPro
//

import Foundation
import Observation
import SwiftData

/// 全局骑行参数持久化存储（主线程隔离），通过 SwiftUI Environment 注入各页面。
/// 统一托管 `profileUpdatedAt` 时间戳推进与防抖云端档案同步，杜绝散落漏推或被远端旧默认值覆盖。
@MainActor
@Observable
final class RideSettingsStore {
    var settings: RideSettings {
        didSet {
            guard !isApplyingInternalMutation else { return }
            let didChangeSyncedProfile = !oldValue.hasSameSyncedProfile(as: settings)
            if didChangeSyncedProfile {
                let stampedNow = nowProvider()
                let shouldAdvanceTimestamp: Bool
                if let currentStamp = settings.profileUpdatedAt,
                   let oldStamp = oldValue.profileUpdatedAt,
                   currentStamp > oldStamp {
                    shouldAdvanceTimestamp = false
                } else {
                    shouldAdvanceTimestamp = true
                }
                if shouldAdvanceTimestamp {
                    isApplyingInternalMutation = true
                    settings.profileUpdatedAt = stampedNow
                    isApplyingInternalMutation = false
                }
                save(settings)
                scheduleProfileSyncIfNeeded(for: settings)
            } else {
                save(settings)
            }
        }
    }

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let syncService: any RideSyncServiceProtocol
    @ObservationIgnored private let nowProvider: @Sendable () -> Date
    @ObservationIgnored private let profileSyncDebounce: Duration
    @ObservationIgnored private let autoSyncProfileOnChange: Bool
    @ObservationIgnored private var isApplyingInternalMutation = false
    @ObservationIgnored private var isRunningHistoricalCalibration = false
    @ObservationIgnored private var pendingProfileSyncTask: Task<Void, Never>?

    init(
        userDefaults: UserDefaults = .standard,
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        profileSyncDebounce: Duration = .milliseconds(450),
        autoSyncProfileOnChange: Bool = true
    ) {
        self.userDefaults = userDefaults
        self.syncService = syncService
        self.nowProvider = nowProvider
        self.profileSyncDebounce = profileSyncDebounce
        self.autoSyncProfileOnChange = autoSyncProfileOnChange
        let loaded = Self.load(from: userDefaults)
        self.isApplyingInternalMutation = true
        self.settings = loaded.settings
        self.isApplyingInternalMutation = false
        if loaded.didMigrate {
            save(loaded.settings)
        }
    }

    /// 静默写入远端双向合并后的最新档案（保留远端 `profileUpdatedAt`，不触发多余回推）。
    func applySynchronizedProfile(_ merged: RideSettings) {
        guard merged != settings else { return }
        pendingProfileSyncTask?.cancel()
        pendingProfileSyncTask = nil
        isApplyingInternalMutation = true
        settings = merged
        isApplyingInternalMutation = false
        save(merged)
    }

    /// 将 Apple 健康读取到的体重、最大心率与静息心率静默同步至设置（受手动锁定、实测高最大心率保护与静息心率防脏护栏约束）。
    /// 若同步字段发生变化，会自动推进 `profileUpdatedAt` 并静默触发防抖上云。
    @discardableResult
    func applyHealthKitBodyProfile(_ profile: HealthKitBodyProfile) -> Bool {
        let result = HeartRateBaselineCalibrator.applyBodyProfile(profile, to: settings)
        if result.didChange {
            settings = result.settings
        }
        return result.didChange
    }

    /// 基于实测骑行轨迹执行自适应心率基线校准（连续 5 秒实测突破上调最大心率 + 最低活跃心率反证校验静息心率）。
    /// 若心率基线变化，会自动推进 `profileUpdatedAt` 并静默触发防抖上云。
    @discardableResult
    func applyHeartRateCalibration(from trackPoints: [TrackPoint]) -> Bool {
        let result = HeartRateBaselineCalibrator.calibrate(settings: settings, trackPoints: trackPoints)
        if result.didChange {
            settings = result.settings
        }
        return result.didChangeHeartRateBounds
    }

    /// 首次升级或回溯时，基于本地已有历史有效骑行执行一次非阻塞自适应心率校准（严格尊重手动锁定，不覆盖用户锁定值）。
    @discardableResult
    func runHistoricalHeartRateCalibrationIfNeeded(
        modelContext: ModelContext,
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        force: Bool = false,
        maxRidesToScan: Int = 100
    ) async -> Bool {
        guard force || !settings.hasCompletedHistoricalHeartRateCalibration else {
            return false
        }
        guard !isRunningHistoricalCalibration else {
            return false
        }
        isRunningHistoricalCalibration = true
        defer { isRunningHistoricalCalibration = false }

        var descriptor = FetchDescriptor<RideRecord>(
            sortBy: [SortDescriptor(\RideRecord.startDate, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, maxRidesToScan)
        let records = (try? modelContext.fetch(descriptor)) ?? []

        let eligiblePaths: [String] = records.compactMap { record in
            guard record.trackPointCount >= 2,
                  !record.trackFileRelativePath.isEmpty,
                  !RideRecord.shouldExcludeFromCloudSync(
                      totalDistance: record.totalDistance,
                      movingTime: record.movingTime,
                      trackPointCount: record.trackPointCount
                  ) else {
                return nil
            }
            return record.trackFileRelativePath
        }

        let trackSets: [[TrackPoint]] = await Task.detached(priority: .utility) {
            var loadedSets: [[TrackPoint]] = []
            loadedSets.reserveCapacity(eligiblePaths.count)
            for relativePath in eligiblePaths {
                guard !Task.isCancelled else { break }
                if let points = try? await trackStore.loadTrackPoints(relativePath: relativePath),
                   points.count >= 2 {
                    loadedSets.append(points)
                }
            }
            return loadedSets
        }.value

        guard !Task.isCancelled else { return false }

        let calibration = HeartRateBaselineCalibrator.calibrateFromHistoricalRides(
            settings: settings,
            trackPointSets: trackSets
        )

        var updated = calibration.settings
        updated.hasCompletedHistoricalHeartRateCalibration = true
        if updated != settings {
            settings = updated
        }
        return calibration.didChangeHeartRateBounds
    }

    /// 解除手动锁定并恢复心率基准自动校准（结合最新健康档案与历史实测观测值重新收敛，并自动推进 `profileUpdatedAt` 同步上云）。
    func resetHeartRateCalibrationToAutomatic(
        bodyProfile: HealthKitBodyProfile? = nil,
        historicalTrackSets: [[TrackPoint]] = []
    ) {
        var updated = settings
        updated.isMaxHeartRateLockedManually = false
        updated.isRestingHeartRateLockedManually = false
        if !historicalTrackSets.isEmpty {
            let historical = HeartRateBaselineCalibrator.calibrateFromHistoricalRides(
                settings: updated,
                trackPointSets: historicalTrackSets
            )
            updated = historical.settings
        }
        if let bodyProfile {
            let result = HeartRateBaselineCalibrator.applyBodyProfile(bodyProfile, to: updated)
            updated = result.settings
        } else {
            updated.restingHeartRate = HeartRateBaselineCalibrator.sanitizeRestingHeartRate(
                updated.restingHeartRate,
                observedLowestActiveHeartRate: updated.observedLowestActiveHeartRate
            )
            if let observedPeak = updated.observedPeakHeartRate, observedPeak > updated.maxHeartRate {
                updated.maxHeartRate = min(observedPeak, HeartRateBaselineCalibrator.maxPhysiologicalMaxHeartRate)
            }
        }
        settings = updated
    }

    /// 等待当前排队的防抖档案上云任务执行完毕（供单元测试确定性断言）。
    func flushPendingProfileSync() async {
        await pendingProfileSyncTask?.value
    }

    private func scheduleProfileSyncIfNeeded(for updatedSettings: RideSettings) {
        guard autoSyncProfileOnChange, updatedSettings.hasConfiguredServer else {
            return
        }
        pendingProfileSyncTask?.cancel()
        let service = syncService
        let delay = profileSyncDebounce
        pendingProfileSyncTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            let latest = self.settings
            guard latest.hasConfiguredServer else { return }
            _ = await service.syncUserProfile(settings: latest)
        }
    }

    private static func load(from userDefaults: UserDefaults) -> (settings: RideSettings, didMigrate: Bool) {
        guard let data = userDefaults.data(forKey: RideSettings.userDefaultsKey),
              let decoded = try? JSONDecoder().decode(RideSettings.self, from: data) else {
            return (.default, false)
        }
        let rawObject = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
        let persistedVersion = rawObject?["physicsCalibrationVersion"] as? Int
        let persistedRestHR = rawObject?["restingHeartRate"] as? Int
        let didSanitizeRestingHR = persistedRestHR.map { $0 != decoded.restingHeartRate } ?? false
        let didMigrate = (persistedVersion ?? 1) < RideSettings.currentPhysicsCalibrationVersion || didSanitizeRestingHR
        return (decoded, didMigrate)
    }

    private func save(_ settings: RideSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        userDefaults.set(data, forKey: RideSettings.userDefaultsKey)
    }
}

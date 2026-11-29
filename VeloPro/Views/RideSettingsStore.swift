//
//  RideSettingsStore.swift
//  VeloPro
//

import Foundation
import Observation

/// 全局骑行参数持久化存储（主线程隔离），通过 SwiftUI Environment 注入各页面。
@MainActor
@Observable
final class RideSettingsStore {
    var settings: RideSettings {
        didSet {
            save(settings)
        }
    }

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let loaded = Self.load(from: userDefaults)
        self.settings = loaded.settings
        if loaded.didMigrate {
            save(loaded.settings)
        }
    }

    /// 将 Apple 健康读取到的体重、最大心率与静息心率静默同步至设置（受手动锁定、实测高最大心率保护与静息心率防脏护栏约束）。
    func applyHealthKitBodyProfile(_ profile: HealthKitBodyProfile) {
        let result = HeartRateBaselineCalibrator.applyBodyProfile(profile, to: settings)
        if result.didChange {
            settings = result.settings
        }
    }

    /// 基于实测骑行轨迹执行灵性自适应心率基线校准（连续 5 秒实测突破上调最大心率 + 最低活跃心率反证校验静息心率）。
    @discardableResult
    func applyHeartRateCalibration(from trackPoints: [TrackPoint]) -> Bool {
        let result = HeartRateBaselineCalibrator.calibrate(settings: settings, trackPoints: trackPoints)
        if result.didChange {
            settings = result.settings
        }
        return result.didChangeHeartRateBounds
    }

    /// 解除手动锁定并恢复心率基准自动校准（结合最新健康档案与历史实测观测值重新收敛）。
    func resetHeartRateCalibrationToAutomatic(bodyProfile: HealthKitBodyProfile? = nil) {
        var updated = settings
        updated.isMaxHeartRateLockedManually = false
        updated.isRestingHeartRateLockedManually = false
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

//
//  RideActivityAttributes.swift
//  VeloPro
//

import ActivityKit
import Foundation

/// 实时活动中的骑行状态（与主 App 状态机对齐）。
nonisolated enum RideActivityStatus: String, Codable, Hashable, Sendable {
    case riding
    case autoPaused
    case manualPaused

    /// 是否处于暂停状态。
    var isPaused: Bool {
        self != .riding
    }

    /// 紧凑中文状态标签（无 Emoji，与 Strava 灵动岛与锁屏横幅文案一致）。
    var statusTitle: String {
        switch self {
        case .riding:
            "骑行"
        case .autoPaused:
            "已自动暂停"
        case .manualPaused:
            "已暂停"
        }
    }
}

/// 实时活动中心率训练区间（Z1~Z5）。
nonisolated enum RideActivityHeartRateZone: String, Codable, Hashable, Sendable, CaseIterable {
    case z1 = "Z1"
    case z2 = "Z2"
    case z3 = "Z3"
    case z4 = "Z4"
    case z5 = "Z5"
}

/// 骑行锁屏实时活动（Live Activity）与灵动岛共享属性模型。
/// 由 `VeloPro` 主 App 与 `VeloProWidgetExtension` 两个 Target 共享编译。
nonisolated struct RideActivityAttributes: ActivityAttributes, Sendable {
    /// 动态实时刷新状态切片。
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        /// 当前速度（km/h）。
        var currentSpeedKmh: Double
        /// 移动平均速度（km/h）。
        var averageSpeedKmh: Double
        /// 当前心率（bpm），无信号或断流时为 `nil`。
        var heartRateBpm: Int?
        /// 心率信号是否有效（未断流且存在有效读数）。
        var isHeartRateValid: Bool
        /// 当前心率区间（Z1~Z5），心率无效时为 `nil`。
        var heartRateZone: RideActivityHeartRateZone?
        /// 累计骑行距离（km）。
        var distanceKm: Double
        /// 有效移动时间（秒）。
        var movingTimeSeconds: Int
        /// 当前估算功率（W）。
        var estimatedPowerWatts: Int
        /// 当前骑行状态（`riding` / `autoPaused` / `manualPaused`）。
        var status: RideActivityStatus
        /// 骑行活跃态计时锚点（`now - movingTime`）；供系统原生 `Text(_:style:.timer)` 零 IPC 自动跳秒，暂停态为 `nil`。
        var movingTimerStartDate: Date?

        init(
            currentSpeedKmh: Double = 0,
            averageSpeedKmh: Double = 0,
            heartRateBpm: Int? = nil,
            isHeartRateValid: Bool = false,
            heartRateZone: RideActivityHeartRateZone? = nil,
            distanceKm: Double = 0,
            movingTimeSeconds: Int = 0,
            estimatedPowerWatts: Int = 0,
            status: RideActivityStatus = .riding,
            movingTimerStartDate: Date? = nil
        ) {
            self.currentSpeedKmh = max(0, currentSpeedKmh.isFinite ? currentSpeedKmh : 0)
            self.averageSpeedKmh = max(0, averageSpeedKmh.isFinite ? averageSpeedKmh : 0)
            self.heartRateBpm = isHeartRateValid ? heartRateBpm : nil
            self.isHeartRateValid = isHeartRateValid && heartRateBpm != nil
            self.heartRateZone = self.isHeartRateValid ? heartRateZone : nil
            self.distanceKm = max(0, distanceKm.isFinite ? distanceKm : 0)
            self.movingTimeSeconds = max(0, movingTimeSeconds)
            self.estimatedPowerWatts = max(0, estimatedPowerWatts)
            self.status = status
            self.movingTimerStartDate = status.isPaused ? nil : movingTimerStartDate
        }

        /// 判断当前状态与上一次已发布状态相比，灵动岛与锁屏实际渲染字段是否发生可见变化。
        /// 忽略未渲染的瞬时速度/心率/功率波动及活跃计时锚点的 1.5 秒内微小抖动，杜绝无效 IPC。
        func hasVisibleChange(comparedTo previous: ContentState) -> Bool {
            if status != previous.status {
                return true
            }
            if formattedAverageSpeed != previous.formattedAverageSpeed {
                return true
            }
            if formattedDistance != previous.formattedDistance {
                return true
            }
            if !status.isPaused {
                switch (movingTimerStartDate, previous.movingTimerStartDate) {
                case (.some(let lhs), .some(let rhs)):
                    if abs(lhs.timeIntervalSince(rhs)) > 1.5 {
                        return true
                    }
                    return false
                case (.none, .none):
                    return formattedCompactMovingTime != previous.formattedCompactMovingTime
                default:
                    return true
                }
            }
            return formattedCompactMovingTime != previous.formattedCompactMovingTime
        }

        /// 格式化速度（一位小数，如 `28.4`）。
        var formattedSpeed: String {
            String(format: "%.1f", max(0, currentSpeedKmh))
        }

        /// 极简态速度整数（如 `28`）。
        var formattedMinimalSpeed: String {
            String(Int(max(0, currentSpeedKmh).rounded()))
        }

        /// 格式化平均速度（一位小数，如 `24.6`）。
        var formattedAverageSpeed: String {
            String(format: "%.1f", max(0, averageSpeedKmh))
        }

        /// 极简态平均速度整数（如 `25`）。
        var formattedMinimalAverageSpeed: String {
            String(Int(max(0, averageSpeedKmh).rounded()))
        }

        /// 格式化心率（如 `154`，无效/断流时返回 `--`）。
        var formattedHeartRate: String {
            guard isHeartRateValid, let heartRateBpm else {
                return "--"
            }
            return String(heartRateBpm)
        }

        /// 格式化距离（两位小数，如 `12.45`）。
        var formattedDistance: String {
            String(format: "%.2f", max(0, distanceKm))
        }

        /// 灵动岛紧凑态无心率时的精简距离文案（如 `12.4k`）。
        var formattedCompactDistance: String {
            String(format: "%.1fk", max(0, distanceKm))
        }

        /// 格式化移动时间（`HH:MM:SS`）。
        var formattedMovingTime: String {
            let clamped = max(0, movingTimeSeconds)
            let hours = clamped / 3600
            let minutes = (clamped % 3600) / 60
            let seconds = clamped % 60
            return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
        }

        /// 灵动岛与锁屏横幅紧凑移动时间：不足 1 小时显示 `MM:SS`（如 `00:10`），满 1 小时显示 `H:MM:SS`（如 `1:29:05`）。
        var formattedCompactMovingTime: String {
            let clamped = max(0, movingTimeSeconds)
            let hours = clamped / 3600
            let minutes = (clamped % 3600) / 60
            let seconds = clamped % 60
            if hours > 0 {
                return String(format: "%d:%02d:%02d", hours, minutes, seconds)
            }
            return String(format: "%02d:%02d", minutes, seconds)
        }

        /// 格式化估算功率（整数 W）。
        var formattedPower: String {
            String(max(0, estimatedPowerWatts))
        }
    }

    /// 骑行会话唯一标识。
    let rideID: UUID
    /// 骑行开始时间戳。
    let startDate: Date
}

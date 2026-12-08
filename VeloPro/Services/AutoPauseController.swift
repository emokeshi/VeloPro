//
//  AutoPauseController.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import CoreLocation
import Foundation

/// 地理坐标值类型（显式 `nonisolated` + `Sendable` + `Equatable`），用于停车锚点与位移校验。
nonisolated struct GeoCoordinate: Sendable, Equatable {
    let latitude: Double
    let longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ coordinate: CLLocationCoordinate2D) {
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
    }

    init(_ sample: LocationTelemetrySample) {
        self.latitude = sample.latitude
        self.longitude = sample.longitude
    }

    var clLocation: CLLocation {
        CLLocation(latitude: latitude, longitude: longitude)
    }

    /// 计算与另一坐标之间的 WGS-84 地表水平距离（米）。
    func distance(to other: GeoCoordinate) -> Double {
        max(0, clLocation.distance(from: other.clLocation))
    }
}

/// 自动启停控制器输出的状态转移指令。
nonisolated enum AutoPauseTransition: Sendable, Equatable {
    case none
    case autoPause(anchor: GeoCoordinate?)
    case autoResume
}

/// 自动启停滞回防抖配置参数。
nonisolated struct AutoPauseConfiguration: Sendable, Equatable {
    /// 是否启用自动启停。
    var isEnabled: Bool
    /// 触发自动暂停的速度阈值（m/s）。
    var pauseSpeedThresholdMetersPerSecond: Double
    /// 触发自动恢复的速度阈值（m/s，高于暂停阈值以构成滞回区间）。
    var resumeSpeedThresholdMetersPerSecond: Double
    /// 低于暂停阈值后的连续防抖时长（秒，默认 3 秒）。
    var pauseDelaySeconds: TimeInterval
    /// 高于恢复阈值后的连续防抖时长（秒，默认 2 秒）。
    var resumeDelaySeconds: TimeInterval
    /// 自动恢复需离开停车锚点的最小水平位移（米）。
    var resumeDistanceMeters: Double
    /// 踏频辅助唤醒及防误停的最低有效踩踏阈值（RPM，默认 30 RPM）。
    var cadenceResumeThresholdRPM: Int
    /// 踏频辅助唤醒所需的连续有效踩踏时长（秒，默认 2.0 秒）。
    var cadenceResumeDelaySeconds: TimeInterval

    static let defaultCadenceResumeThresholdRPM: Int = PhysiologyBounds.activePedalingCadenceThresholdRPM
    static let defaultCadenceResumeDelaySeconds: TimeInterval = 2.0
    static let `default` = AutoPauseConfiguration(settings: .default)

    init(
        isEnabled: Bool = true,
        pauseSpeedThresholdMetersPerSecond: Double = RideSettings.default.autoPauseSpeedMetersPerSecond,
        resumeSpeedThresholdMetersPerSecond: Double = RideSettings.default.autoResumeSpeedMetersPerSecond,
        pauseDelaySeconds: TimeInterval = RideSettings.default.autoPauseDelaySeconds,
        resumeDelaySeconds: TimeInterval = 2.0,
        resumeDistanceMeters: Double = RideSettings.default.autoResumeDistanceMeters,
        cadenceResumeThresholdRPM: Int = AutoPauseConfiguration.defaultCadenceResumeThresholdRPM,
        cadenceResumeDelaySeconds: TimeInterval = AutoPauseConfiguration.defaultCadenceResumeDelaySeconds
    ) {
        self.isEnabled = isEnabled
        let safePauseSpeed = max(0, pauseSpeedThresholdMetersPerSecond)
        self.pauseSpeedThresholdMetersPerSecond = safePauseSpeed
        self.resumeSpeedThresholdMetersPerSecond = max(safePauseSpeed, resumeSpeedThresholdMetersPerSecond)
        self.pauseDelaySeconds = max(0, pauseDelaySeconds)
        self.resumeDelaySeconds = max(0, resumeDelaySeconds)
        self.resumeDistanceMeters = max(0, resumeDistanceMeters)
        self.cadenceResumeThresholdRPM = max(1, cadenceResumeThresholdRPM)
        self.cadenceResumeDelaySeconds = max(0, cadenceResumeDelaySeconds)
    }

    init(
        settings: RideSettings,
        resumeDelaySeconds: TimeInterval = 2.0,
        cadenceResumeThresholdRPM: Int = AutoPauseConfiguration.defaultCadenceResumeThresholdRPM,
        cadenceResumeDelaySeconds: TimeInterval = AutoPauseConfiguration.defaultCadenceResumeDelaySeconds
    ) {
        self.init(
            isEnabled: settings.isAutoPauseEnabled,
            pauseSpeedThresholdMetersPerSecond: settings.autoPauseSpeedMetersPerSecond,
            resumeSpeedThresholdMetersPerSecond: settings.autoResumeSpeedMetersPerSecond,
            pauseDelaySeconds: settings.autoPauseDelaySeconds,
            resumeDelaySeconds: resumeDelaySeconds,
            resumeDistanceMeters: settings.autoResumeDistanceMeters,
            cadenceResumeThresholdRPM: cadenceResumeThresholdRPM,
            cadenceResumeDelaySeconds: cadenceResumeDelaySeconds
        )
    }
}

/// 纯逻辑自动启停滞回防抖控制器。
/// - `riding -> autoPaused`：平滑速度连续 `pauseDelaySeconds`（默认 3 秒）低于暂停阈值时触发自动暂停，并记录当前坐标作为停车锚点；
/// - `autoPaused -> riding`：需同时满足“速度连续 `resumeDelaySeconds`（默认 2 秒）高于恢复阈值”且“距停车锚点距离 >= `resumeDistanceMeters`”；
/// - `manualPaused` 优先级最高，绝不触发自动恢复。
nonisolated struct AutoPauseController: Sendable {
    private(set) var configuration: AutoPauseConfiguration
    private(set) var pauseAnchor: GeoCoordinate?

    private var lowSpeedStartTimestamp: Date?
    private var resumeSpeedStartTimestamp: Date?
    private var activeCadenceStartTimestamp: Date?
    private var lastEvaluatedTimestamp: Date?

    init(configuration: AutoPauseConfiguration = .default) {
        self.configuration = configuration
    }

    init(
        settings: RideSettings,
        resumeDelaySeconds: TimeInterval = 2.0
    ) {
        self.configuration = AutoPauseConfiguration(
            settings: settings,
            resumeDelaySeconds: resumeDelaySeconds
        )
    }

    /// 重置全部防抖计时器与停车锚点（例如用户手动暂停/手动继续时）。
    mutating func reset() {
        pauseAnchor = nil
        lowSpeedStartTimestamp = nil
        resumeSpeedStartTimestamp = nil
        activeCadenceStartTimestamp = nil
        lastEvaluatedTimestamp = nil
    }

    /// 动态更新自动启停配置。
    mutating func updateSettings(
        _ settings: RideSettings,
        resumeDelaySeconds: TimeInterval? = nil
    ) {
        configuration = AutoPauseConfiguration(
            settings: settings,
            resumeDelaySeconds: resumeDelaySeconds ?? configuration.resumeDelaySeconds,
            cadenceResumeThresholdRPM: configuration.cadenceResumeThresholdRPM,
            cadenceResumeDelaySeconds: configuration.cadenceResumeDelaySeconds
        )
    }

    /// 根据当前骑行状态、平滑速度、当前坐标、可选实时踏频（RPM）与时间戳评估是否应当触发自动暂停或自动恢复。
    /// - 当已连接踏频传感器且有效踩踏达到 `cadenceResumeThresholdRPM`（默认 30 RPM）时：
    ///   - `.riding` 态下（如长隧道 GPS 丢星速度归零但持续踩踏）不被误锁死进入 `.autoPaused`；
    ///   - `.autoPaused` 态下连续有效踩踏达到 `cadenceResumeDelaySeconds`（默认 2 秒）时允许作为辅助条件触发 `.autoResume`。
    mutating func evaluate(
        currentState: RideState,
        smoothedSpeed: Double,
        coordinate: GeoCoordinate?,
        timestamp: Date,
        cadenceRPM: Int? = nil
    ) -> AutoPauseTransition {
        guard configuration.isEnabled else {
            clearDebounceTimers()
            if currentState == .autoPaused {
                return .autoResume
            }
            return .none
        }

        guard smoothedSpeed.isFinite, smoothedSpeed >= 0 else {
            return .none
        }

        if let lastTimestamp = lastEvaluatedTimestamp, timestamp < lastTimestamp {
            return .none
        }
        lastEvaluatedTimestamp = timestamp

        let isActivelyPedaling: Bool = {
            guard let rpm = cadenceRPM else { return false }
            return rpm >= configuration.cadenceResumeThresholdRPM
        }()

        switch currentState {
        case .riding:
            resumeSpeedStartTimestamp = nil
            activeCadenceStartTimestamp = nil
            pauseAnchor = nil

            if isActivelyPedaling {
                // 隧道丢星但持续有效踩踏期间保持 .riding，避免被误锁死在 .autoPaused
                lowSpeedStartTimestamp = nil
                return .none
            }

            if smoothedSpeed < configuration.pauseSpeedThresholdMetersPerSecond {
                if lowSpeedStartTimestamp == nil {
                    lowSpeedStartTimestamp = timestamp
                }
                if let start = lowSpeedStartTimestamp,
                   timestamp.timeIntervalSince(start) >= configuration.pauseDelaySeconds {
                    pauseAnchor = coordinate
                    lowSpeedStartTimestamp = nil
                    return .autoPause(anchor: coordinate)
                }
            } else {
                lowSpeedStartTimestamp = nil
            }
            return .none

        case .autoPaused:
            lowSpeedStartTimestamp = nil
            if pauseAnchor == nil, let coordinate {
                pauseAnchor = coordinate
            }

            // 1. 常规 GPS 速度 + 离开停车锚点位移恢复条件
            if smoothedSpeed >= configuration.resumeSpeedThresholdMetersPerSecond {
                if resumeSpeedStartTimestamp == nil {
                    resumeSpeedStartTimestamp = timestamp
                }
                if let start = resumeSpeedStartTimestamp,
                   timestamp.timeIntervalSince(start) >= configuration.resumeDelaySeconds,
                   hasMovedPastResumeAnchor(currentCoordinate: coordinate) {
                    clearDebounceTimers()
                    return .autoResume
                }
            } else {
                resumeSpeedStartTimestamp = nil
            }

            // 2. 踏频辅助唤醒条件：已连接踏频器且连续 2–3 秒收到 >= 30 RPM 有效踩踏
            if isActivelyPedaling {
                if activeCadenceStartTimestamp == nil {
                    activeCadenceStartTimestamp = timestamp
                }
                if let start = activeCadenceStartTimestamp,
                   timestamp.timeIntervalSince(start) >= configuration.cadenceResumeDelaySeconds {
                    clearDebounceTimers()
                    return .autoResume
                }
            } else {
                activeCadenceStartTimestamp = nil
            }

            return .none

        case .manualPaused, .idle, .finished:
            // 手动暂停优先级最高，清空自动防抖状态且绝不触发自动恢复
            clearDebounceTimers()
            return .none
        }
    }

    // MARK: - 内部辅助方法

    private mutating func clearDebounceTimers() {
        lowSpeedStartTimestamp = nil
        resumeSpeedStartTimestamp = nil
        activeCadenceStartTimestamp = nil
        pauseAnchor = nil
    }

    private func hasMovedPastResumeAnchor(currentCoordinate: GeoCoordinate?) -> Bool {
        guard let anchor = pauseAnchor else {
            // 若暂停瞬间无可用定位，则仅依赖速度条件恢复
            return true
        }
        guard let currentCoordinate else {
            return false
        }
        return anchor.distance(to: currentCoordinate) >= configuration.resumeDistanceMeters
    }
}

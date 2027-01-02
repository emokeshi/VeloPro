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
    /// 触发自动暂停的速度阈值（m/s，默认 3.2 km/h ≈ 0.889 m/s）。
    var pauseSpeedThresholdMetersPerSecond: Double
    /// 已连接踏频传感器且上报 `0 RPM` 时的快速自动暂停速度阈值（m/s，默认 3.5 km/h ≈ 0.972 m/s）。
    var zeroCadencePauseSpeedThresholdMetersPerSecond: Double
    /// 触发自动恢复的速度阈值（m/s，高于暂停阈值以构成非对称施密特滞回区间，默认 7.8 km/h ≈ 2.167 m/s）。
    var resumeSpeedThresholdMetersPerSecond: Double
    /// 已连接踏频传感器且持续上报 `0 RPM`（推车步行防误启动 / 下坡滑行放行）时的严格 GPS 恢复速度阈值（m/s，默认 9.5 km/h ≈ 2.639 m/s）。
    var zeroCadenceResumeSpeedThresholdMetersPerSecond: Double
    /// 低于暂停阈值后的连续防抖时长（秒，默认 3.0 秒）。
    var pauseDelaySeconds: TimeInterval
    /// 高于恢复阈值后的连续防抖时长（秒，默认 2.0 秒）。
    var resumeDelaySeconds: TimeInterval
    /// GPS 自动恢复所需的连续有效达标定位点数量（默认 2 个）。
    var resumeConfirmationCount: Int
    /// 自动恢复需离开停车锚点的最小水平位移（米，默认 18.0 m）。
    var resumeDistanceMeters: Double
    /// 已连接踏频传感器且上报 `0 RPM` 时离开停车锚点的最小水平位移（米，默认 20.0 m）。
    var zeroCadenceResumeDistanceMeters: Double
    /// 踏频辅助唤醒及陡坡防误停的最低有效踩踏阈值（RPM，默认 25 RPM）。
    var cadenceResumeThresholdRPM: Int
    /// 踏频辅助唤醒所需的连续有效踩踏时长（秒，默认 1.5 秒，过滤单次无意碰曲柄）。
    var cadenceResumeDelaySeconds: TimeInterval
    /// 踏频辅助唤醒所需的连续有效踩踏采样数（默认 2 次）。
    var cadenceResumeConfirmationCount: Int

    static let defaultZeroCadencePauseSpeedMetersPerSecond: Double =
        RideMotionThresholds.autoPauseZeroCadenceSpeedThresholdKmh / 3.6
    static let defaultZeroCadenceResumeSpeedMetersPerSecond: Double =
        RideMotionThresholds.autoResumeZeroCadenceSpeedThresholdKmh / 3.6
    static let defaultZeroCadenceResumeDistanceMeters: Double =
        RideMotionThresholds.autoResumeZeroCadenceDistanceMeters
    static let defaultResumeDelaySeconds: TimeInterval = RideMotionThresholds.autoResumeDelaySeconds
    static let defaultResumeConfirmationCount: Int = RideMotionThresholds.autoResumeConfirmationCount
    static let defaultCadenceResumeThresholdRPM: Int = PhysiologyBounds.activePedalingCadenceThresholdRPM
    static let defaultCadenceResumeDelaySeconds: TimeInterval = RideMotionThresholds.autoResumeCadenceDelaySeconds
    static let defaultCadenceResumeConfirmationCount: Int = RideMotionThresholds.autoResumeCadenceConfirmationCount
    static let `default` = AutoPauseConfiguration(settings: .default)

    init(
        isEnabled: Bool = true,
        pauseSpeedThresholdMetersPerSecond: Double = RideSettings.default.autoPauseSpeedMetersPerSecond,
        zeroCadencePauseSpeedThresholdMetersPerSecond: Double = AutoPauseConfiguration.defaultZeroCadencePauseSpeedMetersPerSecond,
        resumeSpeedThresholdMetersPerSecond: Double = RideSettings.default.autoResumeSpeedMetersPerSecond,
        zeroCadenceResumeSpeedThresholdMetersPerSecond: Double = AutoPauseConfiguration.defaultZeroCadenceResumeSpeedMetersPerSecond,
        pauseDelaySeconds: TimeInterval = RideSettings.default.autoPauseDelaySeconds,
        resumeDelaySeconds: TimeInterval = AutoPauseConfiguration.defaultResumeDelaySeconds,
        resumeConfirmationCount: Int = AutoPauseConfiguration.defaultResumeConfirmationCount,
        resumeDistanceMeters: Double = RideSettings.default.autoResumeDistanceMeters,
        zeroCadenceResumeDistanceMeters: Double = AutoPauseConfiguration.defaultZeroCadenceResumeDistanceMeters,
        cadenceResumeThresholdRPM: Int = AutoPauseConfiguration.defaultCadenceResumeThresholdRPM,
        cadenceResumeDelaySeconds: TimeInterval = AutoPauseConfiguration.defaultCadenceResumeDelaySeconds,
        cadenceResumeConfirmationCount: Int = AutoPauseConfiguration.defaultCadenceResumeConfirmationCount
    ) {
        self.isEnabled = isEnabled
        let safePauseSpeed = max(0, pauseSpeedThresholdMetersPerSecond)
        self.pauseSpeedThresholdMetersPerSecond = safePauseSpeed
        self.zeroCadencePauseSpeedThresholdMetersPerSecond = max(safePauseSpeed, zeroCadencePauseSpeedThresholdMetersPerSecond)
        let safeResumeSpeed = max(safePauseSpeed, resumeSpeedThresholdMetersPerSecond)
        self.resumeSpeedThresholdMetersPerSecond = safeResumeSpeed
        self.zeroCadenceResumeSpeedThresholdMetersPerSecond = max(safeResumeSpeed, zeroCadenceResumeSpeedThresholdMetersPerSecond)
        self.pauseDelaySeconds = max(0, pauseDelaySeconds)
        self.resumeDelaySeconds = max(0, resumeDelaySeconds)
        self.resumeConfirmationCount = max(1, resumeConfirmationCount)
        let safeResumeDistance = max(0, resumeDistanceMeters)
        self.resumeDistanceMeters = safeResumeDistance
        self.zeroCadenceResumeDistanceMeters = max(safeResumeDistance, zeroCadenceResumeDistanceMeters)
        self.cadenceResumeThresholdRPM = max(1, cadenceResumeThresholdRPM)
        self.cadenceResumeDelaySeconds = max(0, cadenceResumeDelaySeconds)
        self.cadenceResumeConfirmationCount = max(1, cadenceResumeConfirmationCount)
    }

    init(
        settings: RideSettings,
        resumeDelaySeconds: TimeInterval = AutoPauseConfiguration.defaultResumeDelaySeconds,
        resumeConfirmationCount: Int = AutoPauseConfiguration.defaultResumeConfirmationCount,
        cadenceResumeThresholdRPM: Int = AutoPauseConfiguration.defaultCadenceResumeThresholdRPM,
        cadenceResumeDelaySeconds: TimeInterval = AutoPauseConfiguration.defaultCadenceResumeDelaySeconds,
        cadenceResumeConfirmationCount: Int = AutoPauseConfiguration.defaultCadenceResumeConfirmationCount
    ) {
        self.init(
            isEnabled: settings.isAutoPauseEnabled,
            pauseSpeedThresholdMetersPerSecond: settings.autoPauseSpeedMetersPerSecond,
            zeroCadencePauseSpeedThresholdMetersPerSecond: max(
                settings.autoPauseSpeedMetersPerSecond,
                Self.defaultZeroCadencePauseSpeedMetersPerSecond
            ),
            resumeSpeedThresholdMetersPerSecond: settings.autoResumeSpeedMetersPerSecond,
            zeroCadenceResumeSpeedThresholdMetersPerSecond: max(
                settings.autoResumeSpeedMetersPerSecond,
                Self.defaultZeroCadenceResumeSpeedMetersPerSecond
            ),
            pauseDelaySeconds: settings.autoPauseDelaySeconds,
            resumeDelaySeconds: resumeDelaySeconds,
            resumeConfirmationCount: resumeConfirmationCount,
            resumeDistanceMeters: settings.autoResumeDistanceMeters,
            zeroCadenceResumeDistanceMeters: max(
                settings.autoResumeDistanceMeters,
                Self.defaultZeroCadenceResumeDistanceMeters
            ),
            cadenceResumeThresholdRPM: cadenceResumeThresholdRPM,
            cadenceResumeDelaySeconds: cadenceResumeDelaySeconds,
            cadenceResumeConfirmationCount: cadenceResumeConfirmationCount
        )
    }
}

/// 纯逻辑自动启停滞回防抖控制器（非对称施密特触发器 + 停车锚点位移门控 + BLE 踏频快速通道）。
/// - `riding -> autoPaused`：平滑速度连续 `pauseDelaySeconds`（默认 3 秒）低于暂停阈值（默认 3.2 km/h，踏频 0 RPM 时 3.5 km/h）触发自动暂停并记录停车锚点；持续有效踩踏 `>= 25 RPM` 时绝不误暂停；
/// - `autoPaused -> riding`：
///   1. 纯 GPS 通道需同时满足：离开停车锚点 `>= 18m`（0 RPM 推车保护升级至 `>= 20m`）且连续有效定位（`>= 2` 点 / `>= 2.0s`）速度达标 `>= 7.8 km/h`（0 RPM 升级至 `>= 9.5 km/h`）；
///   2. BLE 踏频快通通道：持续有效踩踏 `>= 25 RPM` 满 `1.5s`（`>= 2` 拍，过滤单次无意碰曲柄）立即唤醒；
/// - `manualPaused` 优先级最高，绝不触发自动恢复。
nonisolated struct AutoPauseController: Sendable {
    private(set) var configuration: AutoPauseConfiguration
    private(set) var pauseAnchor: GeoCoordinate?

    private var lowSpeedStartTimestamp: Date?
    private var resumeSpeedStartTimestamp: Date?
    private var resumeFixConfirmationCount: Int = 0
    private var lastResumeFixTimestamp: Date?
    private var activeCadenceStartTimestamp: Date?
    private var activeCadenceConfirmationCount: Int = 0
    private var lastEvaluatedTimestamp: Date?

    init(configuration: AutoPauseConfiguration = .default) {
        self.configuration = configuration
    }

    init(
        settings: RideSettings,
        resumeDelaySeconds: TimeInterval = AutoPauseConfiguration.defaultResumeDelaySeconds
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
        resumeFixConfirmationCount = 0
        lastResumeFixTimestamp = nil
        activeCadenceStartTimestamp = nil
        activeCadenceConfirmationCount = 0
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
            resumeConfirmationCount: configuration.resumeConfirmationCount,
            cadenceResumeThresholdRPM: configuration.cadenceResumeThresholdRPM,
            cadenceResumeDelaySeconds: configuration.cadenceResumeDelaySeconds,
            cadenceResumeConfirmationCount: configuration.cadenceResumeConfirmationCount
        )
    }

    /// 根据当前骑行状态、平滑速度、当前坐标、可选定位时间戳、可选实时踏频（RPM）与评估时间戳判定是否触发自动暂停或自动恢复。
    /// - Parameters:
    ///   - locationTimestamp: 当前坐标对应的原始有效定位时间戳；传入 `nil` 时默认以 `timestamp` 作为独立定位点时间戳（兼容直接单测调用）。
    mutating func evaluate(
        currentState: RideState,
        smoothedSpeed: Double,
        coordinate: GeoCoordinate?,
        timestamp: Date,
        cadenceRPM: Int? = nil,
        locationTimestamp: Date? = nil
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
        let isConnectedZeroCadence = (cadenceRPM == 0)

        switch currentState {
        case .riding:
            resetResumeTrackers()
            pauseAnchor = nil

            if isActivelyPedaling {
                // 陡坡慢爬或隧道丢星但持续有效踩踏 (>= 25 RPM) 期间保持 .riding，绝不误暂停
                lowSpeedStartTimestamp = nil
                return .none
            }

            let effectivePauseThreshold = isConnectedZeroCadence
                ? configuration.zeroCadencePauseSpeedThresholdMetersPerSecond
                : configuration.pauseSpeedThresholdMetersPerSecond

            if smoothedSpeed < effectivePauseThreshold {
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

            let effectiveResumeSpeedThreshold = isConnectedZeroCadence
                ? configuration.zeroCadenceResumeSpeedThresholdMetersPerSecond
                : configuration.resumeSpeedThresholdMetersPerSecond
            let effectiveResumeDistance = isConnectedZeroCadence
                ? configuration.zeroCadenceResumeDistanceMeters
                : configuration.resumeDistanceMeters

            // 1. 常规 GPS 速度 + 连续有效定位确认 + 离开停车锚点净位移门控
            let fixTimestamp = locationTimestamp ?? timestamp
            if coordinate != nil, smoothedSpeed >= effectiveResumeSpeedThreshold {
                if resumeSpeedStartTimestamp == nil {
                    resumeSpeedStartTimestamp = timestamp
                    resumeFixConfirmationCount = 1
                    lastResumeFixTimestamp = fixTimestamp
                } else if let prevFix = lastResumeFixTimestamp, fixTimestamp > prevFix {
                    resumeFixConfirmationCount += 1
                    lastResumeFixTimestamp = fixTimestamp
                }
                if let start = resumeSpeedStartTimestamp,
                   resumeFixConfirmationCount >= configuration.resumeConfirmationCount,
                   timestamp.timeIntervalSince(start) >= configuration.resumeDelaySeconds,
                   hasMovedPastResumeAnchor(
                       currentCoordinate: coordinate,
                       requiredDistanceMeters: effectiveResumeDistance
                   ) {
                    clearDebounceTimers()
                    return .autoResume
                }
            } else {
                resumeSpeedStartTimestamp = nil
                resumeFixConfirmationCount = 0
                lastResumeFixTimestamp = nil
            }

            // 2. BLE 踏频快速唤醒通道：已连接踏频器且连续 >= 1.5s (>= 2 拍) 持续有效踩踏 >= 25 RPM，屏蔽单次误碰曲柄
            if isActivelyPedaling {
                if activeCadenceStartTimestamp == nil {
                    activeCadenceStartTimestamp = timestamp
                    activeCadenceConfirmationCount = 1
                } else {
                    activeCadenceConfirmationCount += 1
                }
                if let start = activeCadenceStartTimestamp,
                   activeCadenceConfirmationCount >= configuration.cadenceResumeConfirmationCount,
                   timestamp.timeIntervalSince(start) >= configuration.cadenceResumeDelaySeconds {
                    clearDebounceTimers()
                    return .autoResume
                }
            } else {
                activeCadenceStartTimestamp = nil
                activeCadenceConfirmationCount = 0
            }

            return .none

        case .manualPaused, .idle, .finished:
            // 手动暂停优先级最高，清空自动防抖状态且绝不触发自动恢复
            clearDebounceTimers()
            return .none
        }
    }

    // MARK: - 内部辅助方法

    private mutating func resetResumeTrackers() {
        resumeSpeedStartTimestamp = nil
        resumeFixConfirmationCount = 0
        lastResumeFixTimestamp = nil
        activeCadenceStartTimestamp = nil
        activeCadenceConfirmationCount = 0
    }

    private mutating func clearDebounceTimers() {
        lowSpeedStartTimestamp = nil
        resetResumeTrackers()
        pauseAnchor = nil
    }

    private func hasMovedPastResumeAnchor(
        currentCoordinate: GeoCoordinate?,
        requiredDistanceMeters: Double
    ) -> Bool {
        guard let anchor = pauseAnchor else {
            // 若暂停瞬间无可用定位，则仅依赖速度与连续有效定位条件恢复
            return true
        }
        guard let currentCoordinate else {
            return false
        }
        return anchor.distance(to: currentCoordinate) >= requiredDistanceMeters
    }
}

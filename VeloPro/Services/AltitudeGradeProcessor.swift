//
//  AltitudeGradeProcessor.swift
//  VeloPro
//

import Foundation

/// 海拔、累计爬升与实时坡度计算引擎配置参数。
nonisolated struct AltitudeGradeConfiguration: Sendable, Equatable {
    /// 用于锁定气压计绝对海拔基准的高置信度 GPS 垂直精度上限（米）。
    var maxCalibratedVerticalAccuracy: Double
    /// 气压计工作期间触发长途防漂移互补滤波的极高置信度 GPS 垂直精度上限（米）。
    var maxDriftCorrectionVerticalAccuracy: Double
    /// 气压计基准海拔慢速互补滤波系数（极小值以消除数小时天气气压漂移且不破坏短时坡度）。
    var barometerDriftCorrectionAlpha: Double
    /// 触发基准气压慢速校准所需连续极高置信度 GPS 样本数。
    var minConsecutiveDriftCorrectionSamples: Int
    /// 无气压计降级模式下允许参与滤波的 GPS 垂直精度上限（米）。
    var maxFallbackVerticalAccuracy: Double
    /// 无气压计降级模式下 GPS 海拔平滑时间常数（秒）。
    var gpsAltitudeSmoothingTimeConstant: TimeInterval
    /// 抗风噪爬升/下降滞回死区阈值（米，建议 1.5~2.0 m）。
    var elevationHysteresisMeters: Double
    /// 实时坡度计算的滑动距离窗口长度（米，建议 25~35 m）。
    var gradeWindowDistanceMeters: Double
    /// 输出有效坡度所需的最小覆盖水平距离（米，不足则输出 0%）。
    var minGradeWindowDistanceMeters: Double
    /// 输出有效坡度所需的最低速度阈值（m/s，低速时输出 0%）。
    var minGradeSpeedMetersPerSecond: Double
    /// 坡度限幅上限（%），对称限幅范围为 [-maxAbsGradePercent, +maxAbsGradePercent]。
    var maxAbsGradePercent: Double

    static let `default` = AltitudeGradeConfiguration()

    init(
        maxCalibratedVerticalAccuracy: Double = 15.0,
        maxDriftCorrectionVerticalAccuracy: Double = 10.0,
        barometerDriftCorrectionAlpha: Double = 0.015,
        minConsecutiveDriftCorrectionSamples: Int = 3,
        maxFallbackVerticalAccuracy: Double = 100.0,
        gpsAltitudeSmoothingTimeConstant: TimeInterval = 4.0,
        elevationHysteresisMeters: Double = 1.8,
        gradeWindowDistanceMeters: Double = 30.0,
        minGradeWindowDistanceMeters: Double = 15.0,
        minGradeSpeedMetersPerSecond: Double = 0.8,
        maxAbsGradePercent: Double = 30.0
    ) {
        self.maxCalibratedVerticalAccuracy = max(1.0, maxCalibratedVerticalAccuracy)
        self.maxDriftCorrectionVerticalAccuracy = max(1.0, min(self.maxCalibratedVerticalAccuracy, maxDriftCorrectionVerticalAccuracy))
        self.barometerDriftCorrectionAlpha = min(0.2, max(0.001, barometerDriftCorrectionAlpha))
        self.minConsecutiveDriftCorrectionSamples = max(1, minConsecutiveDriftCorrectionSamples)
        self.maxFallbackVerticalAccuracy = max(5.0, maxFallbackVerticalAccuracy)
        self.gpsAltitudeSmoothingTimeConstant = max(0.5, gpsAltitudeSmoothingTimeConstant)
        self.elevationHysteresisMeters = max(0.5, elevationHysteresisMeters)
        self.gradeWindowDistanceMeters = max(15.0, gradeWindowDistanceMeters)
        self.minGradeWindowDistanceMeters = max(5.0, min(minGradeWindowDistanceMeters, gradeWindowDistanceMeters))
        self.minGradeSpeedMetersPerSecond = max(0.0, minGradeSpeedMetersPerSecond)
        self.maxAbsGradePercent = max(1.0, maxAbsGradePercent)
    }
}

/// 海拔与坡度处理器的输出快照。
nonisolated struct AltitudeGradeSnapshot: Sendable, Equatable {
    let currentAltitude: Double
    let calibratedBaseAltitude: Double?
    let totalElevationGain: Double
    let totalElevationLoss: Double
    let currentGrade: Double
}

/// 纯逻辑气压计海拔校准、抗风噪滞回爬升统计与滑动窗口坡度引擎。
/// - 支持气压计模式：使用首个高置信度 GPS 海拔（`verticalAccuracy > 0 && <= 15`）作为基准海拔，叠加 `relativeAltitude` 增量；
/// - 降级模式（如模拟器）：自动对有效 GPS 海拔执行时间加权 EMA 平滑。
nonisolated struct AltitudeGradeProcessor: Sendable {
    let supportsBarometer: Bool
    let configuration: AltitudeGradeConfiguration

    private(set) var currentAltitude: Double = 0
    private(set) var calibratedBaseAltitude: Double?
    private(set) var totalElevationGain: Double = 0
    private(set) var totalElevationLoss: Double = 0
    private(set) var currentGrade: Double = 0

    private var provisionalBaseAltitude: Double?
    private var anchorRelativeAltitude: Double?
    private var latestRelativeAltitude: Double?
    private var lastAltimeterTimestamp: Date?
    private var consecutiveHighConfidenceGPSSamples: Int = 0

    private var fallbackFilteredAltitude: Double?
    private var lastFallbackTimestamp: Date?

    private var hysteresisTracker: ElevationHysteresisTracker
    private var gradeWindow: GradeSlidingWindow
    private var lastGradeSampleTimestamp: Date?

    private static let maxContinuousGradeGapSeconds: TimeInterval = RideMotionThresholds.offlinePauseGapSeconds
    private static let maxSingleStepBarometerJumpFloorMeters: Double = 15.0
    private static let maxSingleStepBarometerVerticalSpeedMps: Double = 10.0
    private static let maxSingleStepFallbackGPSJumpFloorMeters: Double = 15.0
    private static let maxSingleStepFallbackGPSVerticalSpeedMps: Double = 8.0

    var hasCalibratedBaseAltitude: Bool {
        calibratedBaseAltitude != nil
    }

    init(
        supportsBarometer: Bool,
        configuration: AltitudeGradeConfiguration = .default
    ) {
        self.supportsBarometer = supportsBarometer
        self.configuration = configuration
        self.hysteresisTracker = ElevationHysteresisTracker(
            threshold: configuration.elevationHysteresisMeters
        )
        self.gradeWindow = GradeSlidingWindow(
            windowDistance: configuration.gradeWindowDistanceMeters,
            minDistance: configuration.minGradeWindowDistanceMeters,
            minSpeed: configuration.minGradeSpeedMetersPerSecond,
            maxAbsGrade: configuration.maxAbsGradePercent
        )
    }

    /// 重置全部海拔校准、爬升统计与坡度窗口状态。
    mutating func reset() {
        currentAltitude = 0
        calibratedBaseAltitude = nil
        provisionalBaseAltitude = nil
        totalElevationGain = 0
        totalElevationLoss = 0
        currentGrade = 0
        anchorRelativeAltitude = nil
        latestRelativeAltitude = nil
        lastAltimeterTimestamp = nil
        consecutiveHighConfidenceGPSSamples = 0
        fallbackFilteredAltitude = nil
        lastFallbackTimestamp = nil
        hysteresisTracker.reset()
        gradeWindow.reset()
        lastGradeSampleTimestamp = nil
    }

    /// 暂停或恢复骑行时重置实时坡度滑动窗口，避免停车期间气压漂移在恢复后造成虚假陡坡毛刺。
    mutating func resetGradeWindow() {
        gradeWindow.reset()
        lastGradeSampleTimestamp = nil
        currentGrade = 0
    }

    /// 暂停或恢复骑行时保留累计爬升/下降与当前海拔，重新锚定滞回跟踪器、相对气压基准与坡度窗，
    /// 彻底杜绝停车/自动暂停期间的气压漂移或 GPS 高程跳变在恢复瞬间计入虚假爬升或导致海拔归零。
    mutating func resetAnchorForPauseOrResume() {
        if supportsBarometer {
            if calibratedBaseAltitude != nil {
                calibratedBaseAltitude = currentAltitude
            } else if provisionalBaseAltitude != nil || currentAltitude != 0 {
                provisionalBaseAltitude = currentAltitude
            }
            anchorRelativeAltitude = nil
            latestRelativeAltitude = nil
            lastAltimeterTimestamp = nil
            consecutiveHighConfidenceGPSSamples = 0
        } else {
            fallbackFilteredAltitude = nil
            lastFallbackTimestamp = nil
        }
        hysteresisTracker.restore(totalGain: totalElevationGain, totalLoss: totalElevationLoss)
        resetGradeWindow()
    }

    /// 从本地断点恢复累计爬升、下降与当前海拔（设置临时海拔基准，避免首个高置信度 GPS 到来前气压样本把海拔拉回 0.0 m）。
    mutating func restoreFromCheckpoint(
        totalElevationGain: Double,
        totalElevationLoss: Double,
        currentAltitude: Double
    ) {
        reset()
        let safeGain = totalElevationGain.isFinite ? max(0, totalElevationGain) : 0
        let safeLoss = totalElevationLoss.isFinite ? max(0, totalElevationLoss) : 0
        let safeAltitude = currentAltitude.isFinite ? currentAltitude : 0
        self.totalElevationGain = safeGain
        self.totalElevationLoss = safeLoss
        self.currentAltitude = safeAltitude
        self.provisionalBaseAltitude = safeAltitude
        hysteresisTracker.restore(totalGain: safeGain, totalLoss: safeLoss)
    }

    /// 输入气压计相对高度样本（仅在 `supportsBarometer == true` 时生效）。
    @discardableResult
    mutating func processAltimeterSample(_ sample: AltimeterSample) -> AltitudeGradeSnapshot {
        guard supportsBarometer, sample.relativeAltitude.isFinite else {
            return snapshot()
        }

        if let prevRel = latestRelativeAltitude, let prevTime = lastAltimeterTimestamp {
            let dt = sample.timestamp.timeIntervalSince(prevTime)
            if dt.isFinite, dt > 0 {
                let jump = abs(sample.relativeAltitude - prevRel)
                let maxAllowedJump = max(
                    Self.maxSingleStepBarometerJumpFloorMeters,
                    dt * Self.maxSingleStepBarometerVerticalSpeedMps
                )
                // 过滤气压计单步物理不可能的瞬态尖峰（例如单秒突跳 > 15m 或 > 10 m/s 垂直速度）
                if jump > maxAllowedJump {
                    return snapshot()
                }
            }
        }

        if anchorRelativeAltitude == nil {
            anchorRelativeAltitude = sample.relativeAltitude
        }
        latestRelativeAltitude = sample.relativeAltitude
        lastAltimeterTimestamp = sample.timestamp

        let relativeOffset = sample.relativeAltitude - (anchorRelativeAltitude ?? sample.relativeAltitude)
        currentAltitude = (calibratedBaseAltitude ?? provisionalBaseAltitude ?? 0) + relativeOffset

        hysteresisTracker.update(elevation: sample.relativeAltitude)
        totalElevationGain = hysteresisTracker.totalGain
        totalElevationLoss = hysteresisTracker.totalLoss

        return snapshot()
    }

    /// 输入定位遥测样本及其对应的累计水平里程与平滑速度。
    /// - Parameters:
    ///   - sample: 已通过或待检查垂直精度的定位遥测样本。
    ///   - totalDistance: 距起点的累计有效水平距离（米）。
    ///   - smoothedSpeed: 平滑后的当前骑行速度（m/s）；未传时尝试参考 `sample.dopplerSpeed`。
    @discardableResult
    mutating func processLocationSample(
        _ sample: LocationTelemetrySample,
        totalDistance: Double,
        smoothedSpeed: Double? = nil
    ) -> AltitudeGradeSnapshot {
        if supportsBarometer {
            if calibratedBaseAltitude == nil {
                if isHighConfidenceGPSAltitude(sample) {
                    calibratedBaseAltitude = sample.gpsAltitude
                    provisionalBaseAltitude = nil
                    if let latestRelativeAltitude {
                        // 将高置信度 GPS 海拔精准锚定到当前气压相对高度，避免海拔跳变影响爬升与坡度
                        anchorRelativeAltitude = latestRelativeAltitude
                        currentAltitude = sample.gpsAltitude
                    } else {
                        currentAltitude = sample.gpsAltitude
                    }
                    if isDriftCorrectionCandidate(sample) {
                        consecutiveHighConfidenceGPSSamples = 1
                    }
                }
            } else if let latestRelativeAltitude,
                      isDriftCorrectionCandidate(sample) {
                consecutiveHighConfidenceGPSSamples += 1
                if consecutiveHighConfidenceGPSSamples >= configuration.minConsecutiveDriftCorrectionSamples {
                    let relativeOffset = latestRelativeAltitude - (anchorRelativeAltitude ?? latestRelativeAltitude)
                    let impliedBaseAltitude = sample.gpsAltitude - relativeOffset
                    let currentBase = calibratedBaseAltitude ?? impliedBaseAltitude
                    let correctedBase = currentBase + configuration.barometerDriftCorrectionAlpha * (impliedBaseAltitude - currentBase)
                    calibratedBaseAltitude = correctedBase
                    currentAltitude = correctedBase + relativeOffset
                }
            } else {
                consecutiveHighConfidenceGPSSamples = 0
            }
        } else {
            updateFallbackGPSAltitude(with: sample)
        }

        let effectiveSpeed: Double? = if let smoothedSpeed {
            smoothedSpeed
        } else if sample.dopplerSpeed.isFinite && sample.dopplerSpeed >= 0 {
            sample.dopplerSpeed
        } else {
            nil
        }

        if totalDistance.isFinite && totalDistance >= 0 {
            if let lastTimestamp = lastGradeSampleTimestamp {
                let dt = sample.timestamp.timeIntervalSince(lastTimestamp)
                if !dt.isFinite || dt < 0 || dt > Self.maxContinuousGradeGapSeconds {
                    // 跨越长时间暂停/断流间隙后重置坡度窗口，防止停顿期间气压漂移导致虚假陡坡
                    gradeWindow.reset()
                }
            }
            if let gradeElevation = currentGradeReferenceElevation {
                lastGradeSampleTimestamp = sample.timestamp
                gradeWindow.recordSample(distance: totalDistance, elevation: gradeElevation)
                currentGrade = gradeWindow.computeGrade(speed: effectiveSpeed)
            } else {
                currentGrade = 0
            }
        }

        return snapshot()
    }

    /// 输出当前状态快照。
    func snapshot() -> AltitudeGradeSnapshot {
        AltitudeGradeSnapshot(
            currentAltitude: currentAltitude,
            calibratedBaseAltitude: calibratedBaseAltitude,
            totalElevationGain: totalElevationGain,
            totalElevationLoss: totalElevationLoss,
            currentGrade: currentGrade
        )
    }

    /// 基于给定海拔序列与滞回防抖阈值计算累计爬升与累计下降（米）。
    static func computeElevationGainLoss(
        from altitudes: [Double],
        hysteresisMeters: Double = AltitudeGradeConfiguration.default.elevationHysteresisMeters
    ) -> (gain: Double, loss: Double) {
        var tracker = ElevationHysteresisTracker(threshold: max(0.5, hysteresisMeters))
        for altitude in altitudes where altitude.isFinite {
            tracker.update(elevation: altitude)
        }
        return (tracker.totalGain, tracker.totalLoss)
    }

    /// 离线/展示层海拔单点毛刺清洗器：
    /// 识别并消除物理不可能的孤立单点海拔尖峰/深坑（双侧均突跳超过合理坡度 35% 或 3.5 m/s 垂直速度），
    /// 同时 100% 保留真实地形山峰、缓坡、桥梁与稀疏采样下的合法高低点。
    static func despikeAltitudes(
        _ altitudes: [Double],
        distances: [Double],
        timestamps: [Date],
        gapThresholdSeconds: TimeInterval = 30.0
    ) -> [Double] {
        guard altitudes.count >= 3,
              altitudes.count == distances.count,
              altitudes.count == timestamps.count else {
            return altitudes
        }

        let safeGap = max(5.0, gapThresholdSeconds)
        var result = altitudes

        // 1. 内部孤立单点海拔毛刺：仅当相对左右两侧形成同向极值尖峰且超出物理坡度/垂直速度上限时插值替代
        for idx in 1..<(altitudes.count - 1) {
            let prevAlt = result[idx - 1]
            let currAlt = altitudes[idx]
            let nextAlt = altitudes[idx + 1]
            guard prevAlt.isFinite, currAlt.isFinite, nextAlt.isFinite else { continue }

            let diffLeft = currAlt - prevAlt
            let diffRight = currAlt - nextAlt
            guard diffLeft * diffRight > 0 else { continue }

            let excursion = min(abs(diffLeft), abs(diffRight))
            let dsLeft = max(0, distances[idx] - distances[idx - 1])
            let dsRight = max(0, distances[idx + 1] - distances[idx])
            let maxDs = max(dsLeft, dsRight)
            let dtLeft = max(0, timestamps[idx].timeIntervalSince(timestamps[idx - 1]))
            let dtRight = max(0, timestamps[idx + 1].timeIntervalSince(timestamps[idx]))

            let impossibleGradeSpike = excursion > max(8.0, maxDs * 0.35)
            let impossibleVerticalSpeedSpike = dtLeft <= safeGap
                && dtRight <= safeGap
                && excursion > max(12.0, max(dtLeft, dtRight) * 3.5)

            if impossibleGradeSpike || impossibleVerticalSpeedSpike {
                let totalDs = dsLeft + dsRight
                let totalDt = dtLeft + dtRight
                let fraction: Double
                if totalDs > 1e-3 {
                    fraction = dsLeft / totalDs
                } else if totalDt > 1e-3 {
                    fraction = dtLeft / totalDt
                } else {
                    fraction = 0.5
                }
                result[idx] = prevAlt + (nextAlt - prevAlt) * fraction
            }
        }

        // 2. 首尾孤立极端海拔毛刺保护（如起终点 GPS 冷启动高程跳变）
        if result[0].isFinite, result[1].isFinite, result[2].isFinite {
            let ds01 = max(0, distances[1] - distances[0])
            let ds12 = max(0, distances[2] - distances[1])
            if abs(result[0] - result[1]) > max(12.0, ds01 * 0.40),
               abs(result[1] - result[2]) <= max(5.0, ds12 * 0.25) {
                result[0] = result[1]
            }
        }

        let last = result.count - 1
        if result[last].isFinite, result[last - 1].isFinite, result[last - 2].isFinite {
            let dsLast = max(0, distances[last] - distances[last - 1])
            let dsPrev = max(0, distances[last - 1] - distances[last - 2])
            if abs(result[last] - result[last - 1]) > max(12.0, dsLast * 0.40),
               abs(result[last - 1] - result[last - 2]) <= max(5.0, dsPrev * 0.25) {
                result[last] = result[last - 1]
            }
        }

        return result
    }

    // MARK: - 内部校准与降级逻辑

    private var currentGradeReferenceElevation: Double? {
        if supportsBarometer {
            // 仅使用真实气压计相对高度样本，禁止在首个气压样本到达前混入假 0 基准导致校准瞬间坡度跳变
            return latestRelativeAltitude
        }
        return fallbackFilteredAltitude
    }

    private func isHighConfidenceGPSAltitude(_ sample: LocationTelemetrySample) -> Bool {
        sample.gpsAltitude.isFinite
            && sample.verticalAccuracy.isFinite
            && sample.verticalAccuracy > 0
            && sample.verticalAccuracy <= configuration.maxCalibratedVerticalAccuracy
    }

    private func isDriftCorrectionCandidate(_ sample: LocationTelemetrySample) -> Bool {
        sample.gpsAltitude.isFinite
            && sample.verticalAccuracy.isFinite
            && sample.verticalAccuracy > 0
            && sample.verticalAccuracy <= configuration.maxDriftCorrectionVerticalAccuracy
    }

    private mutating func updateFallbackGPSAltitude(with sample: LocationTelemetrySample) {
        guard sample.gpsAltitude.isFinite,
              sample.verticalAccuracy.isFinite,
              sample.verticalAccuracy > 0,
              sample.verticalAccuracy <= configuration.maxFallbackVerticalAccuracy else {
            return
        }

        if let previousFiltered = fallbackFilteredAltitude {
            let dt = max(
                0.1,
                sample.timestamp.timeIntervalSince(lastFallbackTimestamp ?? sample.timestamp)
            )
            let rawDelta = sample.gpsAltitude - previousFiltered
            let maxRejectJump = max(20.0, dt * 10.0)
            // 低置信度 GPS 单点出现物理不可能的高程突跳时直接丢弃，防止污染当前海拔与累计爬升
            if abs(rawDelta) > maxRejectJump && sample.verticalAccuracy > configuration.maxDriftCorrectionVerticalAccuracy {
                return
            }

            let maxInnovation = max(
                Self.maxSingleStepFallbackGPSJumpFloorMeters,
                dt * Self.maxSingleStepFallbackGPSVerticalSpeedMps
            )
            let clampedDelta = min(maxInnovation, max(-maxInnovation, rawDelta))

            var alpha = 1.0 - exp(-dt / configuration.gpsAltitudeSmoothingTimeConstant)
            // 垂直精度较差时进一步收紧滤波权重，抑制 GPS 高程毛刺
            if sample.verticalAccuracy > configuration.maxCalibratedVerticalAccuracy {
                let accuracyScale = configuration.maxCalibratedVerticalAccuracy / sample.verticalAccuracy
                alpha *= max(0.2, min(1.0, accuracyScale))
            }
            let smoothed = previousFiltered + alpha * clampedDelta
            fallbackFilteredAltitude = smoothed
            lastFallbackTimestamp = sample.timestamp
            currentAltitude = smoothed
        } else {
            fallbackFilteredAltitude = sample.gpsAltitude
            lastFallbackTimestamp = sample.timestamp
            currentAltitude = sample.gpsAltitude
        }

        hysteresisTracker.update(elevation: currentAltitude)
        totalElevationGain = hysteresisTracker.totalGain
        totalElevationLoss = hysteresisTracker.totalLoss
    }
}

// MARK: - 抗风噪滞回爬升跟踪器

private nonisolated struct ElevationHysteresisTracker: Sendable {
    private enum TrendState: Sendable {
        case undetermined(anchor: Double)
        case ascending(peak: Double)
        case descending(valley: Double)
    }

    let threshold: Double
    private(set) var totalGain: Double = 0
    private(set) var totalLoss: Double = 0
    private var state: TrendState?

    init(threshold: Double) {
        self.threshold = threshold
    }

    mutating func reset() {
        totalGain = 0
        totalLoss = 0
        state = nil
    }

    mutating func restore(totalGain: Double, totalLoss: Double) {
        self.totalGain = max(0, totalGain)
        self.totalLoss = max(0, totalLoss)
        self.state = nil
    }

    mutating func update(elevation: Double) {
        guard elevation.isFinite else { return }

        guard let currentState = state else {
            state = .undetermined(anchor: elevation)
            return
        }

        switch currentState {
        case .undetermined(let anchor):
            if elevation - anchor >= threshold {
                totalGain += (elevation - anchor)
                state = .ascending(peak: elevation)
            } else if anchor - elevation >= threshold {
                totalLoss += (anchor - elevation)
                state = .descending(valley: elevation)
            }

        case .ascending(let peak):
            if elevation > peak {
                totalGain += (elevation - peak)
                state = .ascending(peak: elevation)
            } else if peak - elevation >= threshold {
                totalLoss += (peak - elevation)
                state = .descending(valley: elevation)
            }

        case .descending(let valley):
            if elevation < valley {
                totalLoss += (valley - elevation)
                state = .descending(valley: elevation)
            } else if elevation - valley >= threshold {
                totalGain += (elevation - valley)
                state = .ascending(peak: elevation)
            }
        }
    }
}

// MARK: - 滑动距离窗口坡度计算器

private nonisolated struct GradeSlidingWindow: Sendable {
    private struct SamplePoint: Sendable {
        var distance: Double
        var elevation: Double
    }

    let windowDistance: Double
    let minDistance: Double
    let minSpeed: Double
    let maxAbsGrade: Double

    private var samples: [SamplePoint] = []

    init(
        windowDistance: Double,
        minDistance: Double,
        minSpeed: Double,
        maxAbsGrade: Double
    ) {
        self.windowDistance = windowDistance
        self.minDistance = minDistance
        self.minSpeed = minSpeed
        self.maxAbsGrade = maxAbsGrade
    }

    mutating func reset() {
        samples.removeAll()
    }

    mutating func recordSample(distance: Double, elevation: Double) {
        guard distance.isFinite, elevation.isFinite else { return }

        if let last = samples.last {
            if distance < last.distance {
                return
            }
            if abs(distance - last.distance) < 1e-6 {
                samples[samples.count - 1].elevation = elevation
                return
            }
        }

        samples.append(SamplePoint(distance: distance, elevation: elevation))
        pruneOldSamples(currentDistance: distance)
    }

    func computeGrade(speed: Double?) -> Double {
        if let speed, speed.isFinite, speed < minSpeed {
            return 0
        }

        guard let latest = samples.last, let oldest = samples.first else {
            return 0
        }

        let coveredDistance = latest.distance - oldest.distance
        guard coveredDistance >= minDistance else {
            return 0
        }

        let startDistance = max(oldest.distance, latest.distance - windowDistance)
        let horizontalDelta = latest.distance - startDistance
        guard horizontalDelta >= minDistance else {
            return 0
        }

        let startElevation = interpolatedElevation(at: startDistance)
        let elevationDelta = latest.elevation - startElevation
        let rawGrade = (elevationDelta / horizontalDelta) * 100.0
        guard rawGrade.isFinite else { return 0 }

        return min(maxAbsGrade, max(-maxAbsGrade, rawGrade))
    }

    private mutating func pruneOldSamples(currentDistance: Double) {
        let targetStartDistance = currentDistance - windowDistance
        // 保留跨越 targetStartDistance 边界的前一个点以保证线性插值精确
        while samples.count >= 2 && samples[1].distance <= targetStartDistance {
            samples.removeFirst()
        }
    }

    private func interpolatedElevation(at targetDistance: Double) -> Double {
        guard let first = samples.first else { return 0 }
        if targetDistance <= first.distance {
            return first.elevation
        }

        for index in 1..<samples.count {
            let previous = samples[index - 1]
            let current = samples[index]
            if current.distance >= targetDistance {
                let span = current.distance - previous.distance
                guard span > 0 else { return current.elevation }
                let fraction = (targetDistance - previous.distance) / span
                return previous.elevation + fraction * (current.elevation - previous.elevation)
            }
        }

        return samples.last?.elevation ?? first.elevation
    }
}

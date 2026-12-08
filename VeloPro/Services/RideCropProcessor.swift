//
//  RideCropProcessor.swift
//  VeloPro
//
//  纯逻辑骑行路线起终点裁剪与全指标重算引擎：
//  - 校验切片范围与最小有效点数（至少保留 2 个有效点）
//  - 新起点距离归零并保证累计距离单调非递减
//  - 完整重算时间、移动时间、移动均速（严格等于 totalDistance / movingTime）、3 秒峰值极速、滞回爬升/下降、
//    时间加权心率与 Karvonen HRR Z1~Z5 区间、平均/峰值/标准化功率及活跃千卡
//

import CoreLocation
import Foundation

/// 骑行裁剪校验与执行错误。
nonisolated enum RideCropError: Error, Sendable, Equatable {
    /// 原始轨迹点数不足（至少需要 2 个点）。
    case insufficientPoints
    /// 起止索引范围非法（需满足 `0 <= startIndex < endIndex < count`）。
    case invalidIndexRange
    /// 裁剪后保留点数不足 2 个。
    case tooFewRemainingPoints
}

/// 裁剪滑块 O(1) 实时预览指标快照。
nonisolated struct RideCropPreviewMetrics: Sendable, Equatable {
    let distance: Double
    let movingTime: TimeInterval
    let averageMovingSpeed: Double
}

/// 裁剪滑块 O(1) 实时预览前缀和索引（与 `RideCropProcessor.crop` 共享唯一距离与移动时间算法口径）。
nonisolated struct RideCropPreviewPrefix: Sendable, Equatable {
    let distances: [Double]
    let movingTimes: [TimeInterval]

    static let empty = RideCropPreviewPrefix(distances: [], movingTimes: [])

    func distance(at index: Int) -> Double {
        guard distances.indices.contains(index) else { return 0 }
        return distances[index]
    }

    func metrics(startIndex: Int, endIndex: Int) -> RideCropPreviewMetrics {
        guard startIndex >= 0,
              endIndex < distances.count,
              endIndex < movingTimes.count,
              startIndex < endIndex else {
            return RideCropPreviewMetrics(distance: 0, movingTime: 0, averageMovingSpeed: 0)
        }
        let dist = max(0, distances[endIndex] - distances[startIndex])
        let moving = max(0, movingTimes[endIndex] - movingTimes[startIndex])
        let avgSpeed = moving > 0 ? (dist / moving) : 0
        return RideCropPreviewMetrics(
            distance: dist,
            movingTime: moving,
            averageMovingSpeed: avgSpeed
        )
    }
}

/// 裁剪重算后的完整结构化结果。
nonisolated struct RideCropResult: Sendable, Equatable {
    let trackPoints: [TrackPoint]
    let startDate: Date
    let endDate: Date
    let totalDistance: Double
    let movingTime: TimeInterval
    let elapsedTime: TimeInterval
    let averageMovingSpeed: Double
    let maxSpeed: Double
    let totalElevationGain: Double
    let totalElevationLoss: Double
    let averageHeartRate: Int?
    let maxHeartRate: Int?
    let heartRateZoneSeconds: [String: TimeInterval]
    let averagePower: Double?
    let maxPower: Double?
    let normalizedPowerWatts: Double?
    let activeCalories: Double
    let averageCadence: Int?
    let maxCadence: Int?
}

/// 纯逻辑骑行路线裁剪与全指标重算处理器。
nonisolated enum RideCropProcessor: Sendable {
    static let movingSpeedThresholdMetersPerSecond: Double = RideMotionThresholds.offlineMovingSpeedMetersPerSecond
    static let pauseGapThresholdSeconds: TimeInterval = RideMotionThresholds.offlinePauseGapSeconds
    private static let maxPowerIntegrationGapSeconds: TimeInterval = PhysiologyBounds.offlinePowerIntegrationMaxGapSeconds

    /// 构建供裁剪双滑块 O(1) 实时预览的前缀距离与移动时间数组，与正式 `crop(...)` 共享唯一口径。
    static func buildPreviewPrefix(from trackPoints: [TrackPoint]) -> RideCropPreviewPrefix {
        guard !trackPoints.isEmpty else { return .empty }
        let rebased = rebaseDistances(in: trackPoints)
        let count = rebased.count
        var distances = Array(repeating: 0.0, count: count)
        var movingTimes = Array(repeating: 0.0, count: count)

        for index in 0..<count {
            distances[index] = rebased[index].distanceFromStart
            if index > 0 {
                let prev = rebased[index - 1]
                let curr = rebased[index]
                let stepDist = max(0, distances[index] - distances[index - 1])
                let delta = movingSegmentDuration(from: prev, to: curr, stepDistance: stepDist)
                movingTimes[index] = movingTimes[index - 1] + delta
            }
        }
        return RideCropPreviewPrefix(distances: distances, movingTimes: movingTimes)
    }

    /// 按闭区间 `startIndex...endIndex` 裁剪轨迹并重算全部汇总指标。
    /// - Parameters:
    ///   - trackPoints: 原始完整轨迹点序列。
    ///   - startIndex: 保留段起始索引（含）。
    ///   - endIndex: 保留段结束索引（含）。
    ///   - settings: 当前用户骑行设置（用于心率储备区间计算）。
    ///   - originalActiveCalories: 原记录活跃千卡；提供时优先按保留段机械功/时长比例重算。
    static func crop(
        trackPoints: [TrackPoint],
        startIndex: Int,
        endIndex: Int,
        settings: RideSettings,
        originalActiveCalories: Double? = nil
    ) throws -> RideCropResult {
        guard trackPoints.count >= 2 else {
            throw RideCropError.insufficientPoints
        }
        guard startIndex >= 0,
              endIndex < trackPoints.count,
              startIndex < endIndex else {
            throw RideCropError.invalidIndexRange
        }

        let rawSlice = Array(trackPoints[startIndex...endIndex])
        guard rawSlice.count >= 2 else {
            throw RideCropError.tooFewRemainingPoints
        }

        let rebasedPoints = rebaseDistances(in: rawSlice)

        let startDate = rebasedPoints[0].timestamp
        let endDate = max(startDate, rebasedPoints[rebasedPoints.count - 1].timestamp)
        let elapsedTime = max(0, endDate.timeIntervalSince(startDate))
        let totalDistance = rebasedPoints[rebasedPoints.count - 1].distanceFromStart

        let movingTime = computeMovingTime(from: rebasedPoints)
        let averageMovingSpeed = movingTime > 0 ? (totalDistance / movingTime) : 0
        let maxSpeed = max(
            PeakSpeedTracker.computeSustainedPeak(
                from: rebasedPoints,
                gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds,
                despike: true
            ),
            averageMovingSpeed
        )

        let despikedAltitudes = AltitudeGradeProcessor.despikeAltitudes(
            rebasedPoints.map(\.altitude),
            distances: rebasedPoints.map(\.distanceFromStart),
            timestamps: rebasedPoints.map(\.timestamp)
        )
        let elevation = AltitudeGradeProcessor.computeElevationGainLoss(
            from: despikedAltitudes
        )

        let heartRateMetrics = computeHeartRateMetrics(
            from: rebasedPoints,
            endDate: endDate,
            settings: settings
        )

        let powerMetrics = computePowerAndCalories(
            croppedPoints: rebasedPoints,
            originalPoints: trackPoints,
            croppedElapsedTime: elapsedTime,
            originalActiveCalories: originalActiveCalories
        )

        let cadenceSummary = CadenceMetricsProcessor.summarize(trackPoints: rebasedPoints)

        return RideCropResult(
            trackPoints: rebasedPoints,
            startDate: startDate,
            endDate: endDate,
            totalDistance: totalDistance,
            movingTime: movingTime,
            elapsedTime: elapsedTime,
            averageMovingSpeed: averageMovingSpeed,
            maxSpeed: maxSpeed,
            totalElevationGain: elevation.gain,
            totalElevationLoss: elevation.loss,
            averageHeartRate: heartRateMetrics.averageHeartRate,
            maxHeartRate: heartRateMetrics.maxHeartRate,
            heartRateZoneSeconds: heartRateMetrics.zoneSeconds,
            averagePower: powerMetrics.averagePower,
            maxPower: powerMetrics.maxPower,
            normalizedPowerWatts: powerMetrics.normalizedPowerWatts,
            activeCalories: powerMetrics.activeCalories,
            averageCadence: cadenceSummary.averageCadence,
            maxCadence: cadenceSummary.maxCadence
        )
    }

    // MARK: - 内部纯逻辑计算

    private static func rebaseDistances(in slice: [TrackPoint]) -> [TrackPoint] {
        let hasRecordedDistance = slice.contains { $0.distanceFromStart.isFinite && $0.distanceFromStart > 0 }
        var result: [TrackPoint] = []
        result.reserveCapacity(slice.count)

        if hasRecordedDistance {
            let baseDistance = slice[0].distanceFromStart.isFinite ? max(0, slice[0].distanceFromStart) : 0
            var previousDistance = 0.0

            for point in slice {
                let raw = point.distanceFromStart.isFinite ? max(0, point.distanceFromStart) : baseDistance
                let rebased = max(previousDistance, max(0, raw - baseDistance))
                previousDistance = rebased
                result.append(point.withDistanceFromStart(rebased))
            }
        } else {
            var accumulated = 0.0
            for index in slice.indices {
                if index > 0 {
                    let prev = slice[index - 1]
                    let curr = slice[index]
                    let step = horizontalDistance(from: prev, to: curr)
                    accumulated += step
                }
                result.append(slice[index].withDistanceFromStart(accumulated))
            }
        }

        return result
    }

    private static func horizontalDistance(from a: TrackPoint, to b: TrackPoint) -> Double {
        guard a.latitude.isFinite, a.longitude.isFinite,
              b.latitude.isFinite, b.longitude.isFinite else {
            return 0
        }
        let locA = CLLocation(latitude: a.latitude, longitude: a.longitude)
        let locB = CLLocation(latitude: b.latitude, longitude: b.longitude)
        let dist = locB.distance(from: locA)
        return dist.isFinite ? max(0, dist) : 0
    }

    private static func movingSegmentDuration(
        from prev: TrackPoint,
        to curr: TrackPoint,
        stepDistance: Double
    ) -> TimeInterval {
        let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
        guard dt.isFinite, dt > 0 else { return 0 }

        let safeStepDist = max(0, stepDistance)
        let segmentSpeed = safeStepDist / dt

        // 过滤超出物理速度上限的瞬移跳点，防止异常 GPS 漂移虚增移动时长
        if !PhysiologyBounds.isValidSpeedMetersPerSecond(segmentSpeed) {
            return 0
        }

        // 剔除长时间停滞/暂停断档（与分段、HealthKit 导入保持统一离线移动阈值口径）
        if dt > pauseGapThresholdSeconds {
            if dt > PhysiologyBounds.offlinePowerIntegrationMaxGapSeconds
                || segmentSpeed < movingSpeedThresholdMetersPerSecond {
                return 0
            }
        }

        let prevSpeed = PhysiologyBounds.isValidSpeedMetersPerSecond(prev.speed) ? prev.speed : 0
        let currSpeed = PhysiologyBounds.isValidSpeedMetersPerSecond(curr.speed) ? curr.speed : 0
        let hasMovementSpeed = currSpeed >= movingSpeedThresholdMetersPerSecond
            || prevSpeed >= movingSpeedThresholdMetersPerSecond
            || segmentSpeed >= movingSpeedThresholdMetersPerSecond
        let hasMeaningfulMovement = safeStepDist > RideMotionThresholds.offlineMinimumMovementDistanceMeters
            || currSpeed >= movingSpeedThresholdMetersPerSecond
            || prevSpeed >= movingSpeedThresholdMetersPerSecond

        return (hasMovementSpeed && hasMeaningfulMovement) ? dt : 0
    }

    private static func computeMovingTime(from points: [TrackPoint]) -> TimeInterval {
        var moving: TimeInterval = 0
        for index in 1..<points.count {
            let prev = points[index - 1]
            let curr = points[index]
            let stepDist = max(0, curr.distanceFromStart - prev.distanceFromStart)
            moving += movingSegmentDuration(from: prev, to: curr, stepDistance: stepDist)
        }
        return moving
    }

    private static func computeHeartRateMetrics(
        from points: [TrackPoint],
        endDate: Date,
        settings: RideSettings
    ) -> (averageHeartRate: Int?, maxHeartRate: Int?, zoneSeconds: [String: TimeInterval]) {
        let rawValidSamples: [(timestamp: Date, bpm: Double)] = points.compactMap { point in
            guard let hr = point.heartRate, PhysiologyBounds.isValidHeartRateSample(hr) else { return nil }
            return (point.timestamp, Double(hr))
        }

        guard !rawValidSamples.isEmpty else {
            return (nil, nil, HeartRateZone.zeroRawDistribution)
        }

        let despikedSamples = HeartRateMetricsProcessor.despikeSamples(rawValidSamples)

        var processor = HeartRateMetricsProcessor(
            settings: settings,
            signalTimeoutSeconds: PhysiologyBounds.offlineHeartRateSignalTimeoutSeconds,
            maxAccumulationIntervalSeconds: PhysiologyBounds.offlineHeartRateMaxAccumulationGapSeconds
        )
        for sample in despikedSamples {
            processor.process(heartRate: Int(sample.bpm.rounded()), at: sample.timestamp)
        }
        let snapshot = processor.finalize(at: endDate)

        let zoneSeconds: [String: TimeInterval]
        if snapshot.effectiveDuration > 0 {
            zoneSeconds = snapshot.rawZoneSeconds
        } else {
            zoneSeconds = HeartRateZoneAnalyzer.calculateZoneSeconds(from: points, settings: settings)
        }

        return (snapshot.averageHeartRate, snapshot.maxHeartRate, zoneSeconds)
    }

    private static func effectiveEstimatedPower(for point: TrackPoint) -> Double {
        if point.cadence == 0 {
            return 0
        }
        return point.estimatedPower.isFinite ? max(0, point.estimatedPower) : 0
    }

    private static func despikedEffectivePowers(for points: [TrackPoint]) -> [Double] {
        let gated = points.map(effectiveEstimatedPower(for:))
        var despiked = PeakPowerTracker.despikePowerSeries(
            gated,
            timestamps: points.map(\.timestamp),
            gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds
        )
        for idx in points.indices where points[idx].cadence == 0 {
            despiked[idx] = 0
        }
        return despiked
    }

    private static func computePowerAndCalories(
        croppedPoints: [TrackPoint],
        originalPoints: [TrackPoint],
        croppedElapsedTime: TimeInterval,
        originalActiveCalories: Double?
    ) -> (averagePower: Double?, maxPower: Double?, normalizedPowerWatts: Double?, activeCalories: Double) {
        let despikedCroppedPowers = despikedEffectivePowers(for: croppedPoints)
        let croppedWork = computeMechanicalWork(from: croppedPoints, powers: despikedCroppedPowers)
        let hasPowerData = despikedCroppedPowers.contains { $0.isFinite && $0 > 0 }

        let averagePower: Double?
        let maxPower: Double?
        let normalizedPowerWatts: Double?

        if hasPowerData {
            let rawAvg: Double
            if croppedWork.activeDuration > 0 {
                rawAvg = croppedWork.joules / croppedWork.activeDuration
            } else {
                let validPowers = despikedCroppedPowers.filter { $0.isFinite && $0 >= 0 }
                rawAvg = validPowers.isEmpty ? 0 : (validPowers.reduce(0, +) / Double(validPowers.count))
            }

            let sustainedPeak = PeakPowerTracker.computeSustainedPeak(
                powers: despikedCroppedPowers,
                timestamps: croppedPoints.map(\.timestamp),
                gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds
            )

            let perSecondPowers = expandMovingPowersPerSecond(
                points: croppedPoints,
                powers: despikedCroppedPowers
            )
            let rawNP: Double
            if !perSecondPowers.isEmpty {
                rawNP = NormalizedPowerCalculator.calculate(from: perSecondPowers) ?? rawAvg
            } else {
                rawNP = NormalizedPowerCalculator.calculate(from: despikedCroppedPowers) ?? rawAvg
            }

            let enforced = PeakPowerTracker.enforceInvariants(
                averagePower: rawAvg,
                normalizedPower: rawNP,
                maxPower: sustainedPeak
            )
            averagePower = enforced.averagePower
            maxPower = enforced.maxPower
            normalizedPowerWatts = enforced.normalizedPower
        } else {
            averagePower = nil
            maxPower = nil
            normalizedPowerWatts = nil
        }

        let activeCalories: Double
        if let origCalories = originalActiveCalories, origCalories.isFinite, origCalories > 0 {
            let despikedOriginalPowers = despikedEffectivePowers(for: originalPoints)
            let originalWork = computeMechanicalWork(from: originalPoints, powers: despikedOriginalPowers)
            if originalWork.joules > 0 {
                let ratio = min(1.0, max(0.0, croppedWork.joules / originalWork.joules))
                activeCalories = origCalories * ratio
            } else {
                let origStart = originalPoints.first?.timestamp ?? Date()
                let origEnd = originalPoints.last?.timestamp ?? origStart
                let originalElapsed = max(0, origEnd.timeIntervalSince(origStart))
                if originalElapsed > 0 {
                    let ratio = min(1.0, max(0.0, croppedElapsedTime / originalElapsed))
                    activeCalories = origCalories * ratio
                } else {
                    activeCalories = max(0, croppedWork.joules / 1000.0)
                }
            }
        } else {
            activeCalories = max(0, croppedWork.joules / 1000.0)
        }

        return (averagePower, maxPower, normalizedPowerWatts, activeCalories)
    }

    private static func computeMechanicalWork(
        from points: [TrackPoint],
        powers: [Double]
    ) -> (joules: Double, activeDuration: TimeInterval) {
        guard points.count == powers.count else { return (0, 0) }
        var joules = 0.0
        var activeDuration: TimeInterval = 0

        for index in 1..<points.count {
            let prev = points[index - 1]
            let curr = points[index]
            let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
            guard dt.isFinite, dt > 0, dt <= maxPowerIntegrationGapSeconds else { continue }

            let power = powers[index].isFinite ? max(0, powers[index]) : 0
            joules += power * dt
            if power > 0 || (curr.speed.isFinite && curr.speed >= movingSpeedThresholdMetersPerSecond) {
                activeDuration += dt
            }
        }

        return (joules, activeDuration)
    }

    private static func expandMovingPowersPerSecond(
        points: [TrackPoint],
        powers: [Double]
    ) -> [Double] {
        guard points.count == powers.count, points.count >= 2 else { return [] }
        var expanded: [Double] = []
        expanded.reserveCapacity(points.count)

        for index in 1..<points.count {
            let prev = points[index - 1]
            let curr = points[index]
            let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
            guard dt.isFinite, dt > 0, dt <= maxPowerIntegrationGapSeconds else { continue }

            let power = powers[index].isFinite ? max(0, powers[index]) : 0
            let isActive = power > 0 || (curr.speed.isFinite && curr.speed >= movingSpeedThresholdMetersPerSecond)
            guard isActive else { continue }

            let seconds = min(60, max(1, Int(dt.rounded())))
            for _ in 0..<seconds {
                expanded.append(power)
            }
        }
        return expanded
    }
}

private extension TrackPoint {
    nonisolated func withDistanceFromStart(_ newDistance: Double) -> TrackPoint {
        TrackPoint(
            timestamp: timestamp,
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            horizontalAccuracy: horizontalAccuracy,
            speed: speed,
            heartRate: heartRate,
            estimatedPower: estimatedPower,
            powerSource: powerSource,
            grade: grade,
            distanceFromStart: newDistance,
            cadence: cadence,
            frontGearIndex: frontGearIndex,
            rearGearIndex: rearGearIndex,
            frontGearTeeth: frontGearTeeth,
            rearGearTeeth: rearGearTeeth
        )
    }
}

//
//  HealthKitWorkoutImportConverter.swift
//  VeloPro
//
//  Apple 健康（HealthKit）外部骑行记录纯逻辑转换与防重过滤器：
//  - 快照与导入载荷：`HealthKitExternalWorkoutSnapshot`、`HealthKitImportedRidePayload`
//  - 纯逻辑转换器 `HealthKitWorkoutImportConverter`：还原轨迹/速度/坡度、±20s 心率对齐、估算功率与 Z1~Z5 区间
//  - 三重严密防重过滤器 `HealthKitImportDeduplicator`：本机来源过滤 + UUID 匹配 + 起止时间/里程近似去重
//

import CoreLocation
import Foundation
import HealthKit
import SwiftData

// MARK: - 外部健康导入算法版本号

/// 外部 Apple 健康导入算法版本定义（单调递增，用于全量自动重算洗白旧版算法算坏的历史记录）。
nonisolated enum HealthKitImportAlgorithm: Sendable {
    /// v3：全指标抗毛刺与口径统一（功率 `PeakPowerTracker` 3 秒持续峰值 + 稀疏轨迹 3 点中值去毛刺 +
    /// `avgPower <= NP <= maxPower` 硬不变量；校准后 v2 车型阻力与中值动能项；光学心率孤立单点跳变过滤；
    /// GPS 海拔单点毛刺预清洗；速度 3 秒持续峰值与端点防毛刺）。
    static let currentVersion: Int = 3
}

// MARK: - 外部体能训练快照与导入载荷

/// 外部体能训练中的单段暂停区间（由 `HKWorkout.workoutEvents` 提取）。
nonisolated struct WorkoutPauseInterval: Sendable, Equatable {
    let startDate: Date
    let endDate: Date

    init(startDate: Date, endDate: Date) {
        self.startDate = startDate
        self.endDate = max(startDate, endDate)
    }

    var duration: TimeInterval {
        max(0, endDate.timeIntervalSince(startDate))
    }
}

/// 外部 Apple 健康骑行体能训练的纯值类型快照（用于脱离 `HKWorkout` 进行确定性转换与单元测试）。
nonisolated struct HealthKitExternalWorkoutSnapshot: Sendable, Equatable {
    let workoutUUID: UUID
    let sourceBundleIdentifier: String?
    let startDate: Date
    let endDate: Date
    let duration: TimeInterval
    let totalDistanceMeters: Double
    let activeCaloriesKcal: Double?
    let averageHeartRate: Int?
    let maxHeartRate: Int?
    let averageCadence: Int?
    let maxCadence: Int?
    let title: String?
    let pausedIntervals: [WorkoutPauseInterval]

    init(
        workoutUUID: UUID,
        sourceBundleIdentifier: String? = nil,
        startDate: Date,
        endDate: Date,
        duration: TimeInterval,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double? = nil,
        averageHeartRate: Int? = nil,
        maxHeartRate: Int? = nil,
        averageCadence: Int? = nil,
        maxCadence: Int? = nil,
        title: String? = nil,
        pausedIntervals: [WorkoutPauseInterval] = []
    ) {
        self.workoutUUID = workoutUUID
        self.sourceBundleIdentifier = sourceBundleIdentifier
        self.startDate = startDate
        self.endDate = endDate
        self.duration = duration
        self.totalDistanceMeters = totalDistanceMeters
        self.activeCaloriesKcal = activeCaloriesKcal
        self.averageHeartRate = averageHeartRate
        self.maxHeartRate = maxHeartRate
        self.averageCadence = averageCadence
        self.maxCadence = maxCadence
        self.title = title
        self.pausedIntervals = pausedIntervals
    }

    init(workout: HKWorkout) {
        let distanceType = HKQuantityType(.distanceCycling)
        let energyType = HKQuantityType(.activeEnergyBurned)
        let heartRateType = HKQuantityType(.heartRate)
        let cadenceType = HKQuantityType(.cyclingCadence)
        let perMinuteUnit = HKUnit.count().unitDivided(by: .minute())

        let distanceMeters = workout
            .statistics(for: distanceType)?
            .sumQuantity()?
            .doubleValue(for: .meter()) ?? 0

        let caloriesKcal = workout
            .statistics(for: energyType)?
            .sumQuantity()?
            .doubleValue(for: .kilocalorie())

        let hrStats = workout.statistics(for: heartRateType)
        let avgHR = (hrStats?.averageQuantity()?.doubleValue(for: perMinuteUnit))
            .flatMap { Self.validRoundedHeartRate($0) }
        let peakHR = (hrStats?.maximumQuantity()?.doubleValue(for: perMinuteUnit))
            .flatMap { Self.validRoundedHeartRate($0) }

        let cadenceStats = workout.statistics(for: cadenceType)
        let avgCadence = (cadenceStats?.averageQuantity()?.doubleValue(for: perMinuteUnit))
            .flatMap { Self.validRoundedCadence($0) }
        let peakCadence = (cadenceStats?.maximumQuantity()?.doubleValue(for: perMinuteUnit))
            .flatMap { Self.validRoundedCadence($0) }

        let safeEndDate = max(workout.startDate, workout.endDate)
        let pausedIntervals = Self.extractPauseIntervals(
            from: workout.workoutEvents,
            workoutStart: workout.startDate,
            workoutEnd: safeEndDate
        )

        self.init(
            workoutUUID: workout.uuid,
            sourceBundleIdentifier: workout.sourceRevision.source.bundleIdentifier,
            startDate: workout.startDate,
            endDate: workout.endDate,
            duration: workout.duration,
            totalDistanceMeters: distanceMeters,
            activeCaloriesKcal: caloriesKcal,
            averageHeartRate: avgHR,
            maxHeartRate: peakHR,
            averageCadence: avgCadence,
            maxCadence: peakCadence,
            title: nil,
            pausedIntervals: pausedIntervals
        )
    }

    /// 从 `HKWorkout.workoutEvents` 中提取暂停/恢复区间作为移动时间计算参考。
    static func extractPauseIntervals(
        from events: [HKWorkoutEvent]?,
        workoutStart: Date,
        workoutEnd: Date
    ) -> [WorkoutPauseInterval] {
        guard let events, !events.isEmpty, workoutEnd > workoutStart else {
            return []
        }

        let sortedEvents = events.sorted { lhs, rhs in
            if lhs.dateInterval.start != rhs.dateInterval.start {
                return lhs.dateInterval.start < rhs.dateInterval.start
            }
            return lhs.dateInterval.end < rhs.dateInterval.end
        }

        var intervals: [WorkoutPauseInterval] = []
        var activePauseStart: Date?

        for event in sortedEvents {
            switch event.type {
            case .pause:
                let clampedStart = min(max(event.dateInterval.start, workoutStart), workoutEnd)
                if event.dateInterval.duration > 0 {
                    let clampedEnd = min(max(event.dateInterval.end, clampedStart), workoutEnd)
                    if clampedEnd > clampedStart {
                        intervals.append(WorkoutPauseInterval(startDate: clampedStart, endDate: clampedEnd))
                    }
                } else if activePauseStart == nil {
                    activePauseStart = clampedStart
                }
            case .resume:
                if let pauseStart = activePauseStart {
                    let clampedEnd = min(max(event.dateInterval.start, pauseStart), workoutEnd)
                    if clampedEnd > pauseStart {
                        intervals.append(WorkoutPauseInterval(startDate: pauseStart, endDate: clampedEnd))
                    }
                    activePauseStart = nil
                }
            default:
                continue
            }
        }

        if let pauseStart = activePauseStart, workoutEnd > pauseStart {
            intervals.append(WorkoutPauseInterval(startDate: pauseStart, endDate: workoutEnd))
        }

        return HealthKitWorkoutImportConverter.mergePauseIntervals(intervals)
    }

    private static func validRoundedHeartRate(_ bpm: Double) -> Int? {
        guard PhysiologyBounds.isValidHeartRateSample(bpm) else { return nil }
        return Int(bpm.rounded())
    }

    private static func validRoundedCadence(_ rpm: Double) -> Int? {
        guard rpm.isFinite, rpm > 0, rpm <= Double(PhysiologyBounds.maxValidCadenceRPM) else { return nil }
        return Int(rpm.rounded())
    }
}

/// 转换后的可持久化骑行导入载荷（`nonisolated Sendable`，可在后台线程完成全部计算）。
nonisolated struct HealthKitImportedRidePayload: Sendable, Equatable {
    let recordID: UUID
    let healthKitWorkoutUUID: UUID
    let title: String
    let startDate: Date
    let endDate: Date
    let totalDistance: Double
    let movingTime: TimeInterval
    let elapsedTime: TimeInterval
    let totalElevationGain: Double
    let totalElevationLoss: Double
    let averageMovingSpeed: Double
    let maxSpeed: Double
    let averageHeartRate: Int?
    let maxHeartRate: Int?
    let averagePower: Double?
    let maxPower: Double?
    let normalizedPowerWatts: Double?
    let activeCalories: Double
    let heartRateZoneSeconds: [String: TimeInterval]
    let averageCadence: Int?
    let maxCadence: Int?
    let trackPoints: [TrackPoint]

    /// 在主线程构建 SwiftData `RideRecord` 持久化实体。
    @MainActor
    func makeRideRecord(trackFileRelativePath: String) -> RideRecord {
        let isTooShort = RideRecord.shouldExcludeFromCloudSync(
            totalDistance: totalDistance,
            movingTime: movingTime,
            trackPointCount: trackPoints.count
        )
        return RideRecord(
            id: recordID,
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
            heartRateZoneSeconds: heartRateZoneSeconds,
            trackFileRelativePath: trackFileRelativePath,
            trackPointCount: trackPoints.count,
            healthKitWorkoutUUID: healthKitWorkoutUUID,
            importAlgorithmVersion: HealthKitImportAlgorithm.currentVersion,
            syncStatus: isTooShort ? .localOnly : .pendingUpload,
            updatedAt: endDate,
            averageCadence: averageCadence,
            maxCadence: maxCadence
        )
    }
}

// MARK: - 纯逻辑外部骑行转换器

/// 基于轨迹段计算的移动时长、静止/停顿总时长与精确移动时段列表摘要。
nonisolated struct TrackMovingTimeSummary: Sendable, Equatable {
    let movingTime: TimeInterval
    let stationaryOrPausedTime: TimeInterval
    let movingIntervals: [DateInterval]

    init(
        movingTime: TimeInterval,
        stationaryOrPausedTime: TimeInterval,
        movingIntervals: [DateInterval] = []
    ) {
        self.movingTime = movingTime
        self.stationaryOrPausedTime = stationaryOrPausedTime
        self.movingIntervals = movingIntervals
    }
}

/// 将外部 HealthKit 骑行记录、GPS 轨迹与心率样本转换为标准 VeloPro 骑行记录与逐点轨迹切片。
nonisolated enum HealthKitWorkoutImportConverter: Sendable {
    private static let maxImportHorizontalAccuracyMeters: Double = 100.0
    private static let minPointIntervalSeconds: TimeInterval = 0.5
    private static let minValidDopplerSpeedMetersPerSecond: Double = 0.3
    private static let maxReasonableCyclingSpeedMetersPerSecond: Double = PhysiologyBounds.maxValidSpeedMetersPerSecond
    private static let maxReasonablePowerWatts: Double = PhysiologyBounds.maxValidPowerWatts
    private static let speedSmoothingHalfWindowSeconds: TimeInterval = 1.5
    private static let heartRateEdgeMatchWindowSeconds: TimeInterval = 20.0
    private static let heartRateMaxBridgeGapSeconds: TimeInterval = PhysiologyBounds.importedHeartRateMaxBridgeGapSeconds
    private static let cadenceEdgeMatchWindowSeconds: TimeInterval = 10.0
    private static let cadenceMaxBridgeGapSeconds: TimeInterval = 15.0
    /// 相邻轨迹点间隔大于 10 秒判定为暂停/停顿间隙，不计入移动时间与连续平滑（统一源自 `RideMotionThresholds.offlinePauseGapSeconds`）。
    static let pauseGapThresholdSeconds: TimeInterval = RideMotionThresholds.offlinePauseGapSeconds
    /// 区间速度低于 0.7 m/s（约 2.5 km/h）判定为红灯/停车静止段，不计入移动时间（统一源自 `RideMotionThresholds.offlineMovingSpeedMetersPerSecond`）。
    static let movingSpeedThresholdMetersPerSecond: Double = RideMotionThresholds.offlineMovingSpeedMetersPerSecond

    static func convert(
        snapshot: HealthKitExternalWorkoutSnapshot,
        locations: [CLLocation],
        heartRateSamples: [(Date, Double)],
        cadenceSamples: [(Date, Double)] = [],
        settings: RideSettings = .default,
        recordID: UUID = UUID()
    ) -> HealthKitImportedRidePayload {
        let safeEndDate = max(snapshot.startDate, snapshot.endDate)
        let wallClockElapsed = max(0, safeEndDate.timeIntervalSince(snapshot.startDate))
        let elapsedTime = max(wallClockElapsed, max(0, snapshot.duration))
        let mergedPauses = mergePauseIntervals(snapshot.pausedIntervals)

        let prepared = prepareLocationsForImport(
            locations,
            snapshot: snapshot,
            safeEndDate: safeEndDate
        )
        let sanitizedLocations = prepared.locations
        let effectiveGapThreshold = prepared.effectiveGapThreshold
        let rawSortedHeartRates = sanitizeAndSortHeartRates(heartRateSamples)
        let despikedHeartRateTuples = HeartRateMetricsProcessor.despikeSamples(
            rawSortedHeartRates.map { (timestamp: $0.timestamp, bpm: $0.bpm) }
        )
        let sortedHeartRates = despikedHeartRateTuples.map {
            HeartRateSamplePoint(timestamp: $0.timestamp, bpm: $0.bpm)
        }
        let rawHeartRateTuples = despikedHeartRateTuples
        let sortedCadences = sanitizeAndSortCadences(cadenceSamples)

        // 标题生成（优先使用外部指定标题，否则使用统一自然中文时段标题）
        let trimmedTitle = snapshot.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty
            ? RideTitleGenerator.defaultTitle(for: snapshot.startDate)
            : trimmedTitle

        let preferredHKCalories: Double? = if let hkCal = snapshot.activeCaloriesKcal,
                                             hkCal.isFinite,
                                             hkCal > 0 {
            hkCal
        } else {
            nil
        }

        // 1. 无 GPS 路线兜底（如室内骑行台）
        guard !sanitizedLocations.isEmpty else {
            let totalDistance = snapshot.totalDistanceMeters.isFinite ? max(0, snapshot.totalDistanceMeters) : 0
            let activeIntervals = subtractPauses(
                from: DateInterval(start: snapshot.startDate, end: safeEndDate),
                pauses: mergedPauses
            )
            let hrSnapshot = HeartRateMetricsProcessor.computeImportedMetrics(
                samples: rawHeartRateTuples,
                activeIntervals: activeIntervals,
                workoutStart: snapshot.startDate,
                workoutEnd: safeEndDate,
                settings: settings,
                maxBridgeGapSeconds: heartRateMaxBridgeGapSeconds
            )
            let resolvedAverageHeartRate = hrSnapshot.averageHeartRate ?? snapshot.averageHeartRate
            let rawMaxHeartRate = hrSnapshot.maxHeartRate ?? snapshot.maxHeartRate
            let resolvedMaxHeartRate: Int? = if let peak = rawMaxHeartRate, let avg = resolvedAverageHeartRate {
                max(peak, avg)
            } else {
                rawMaxHeartRate ?? resolvedAverageHeartRate
            }

            let totalEventPaused = mergedPauses.reduce(0.0) { $0 + $1.duration }
            let unpausedElapsed = max(0, elapsedTime - totalEventPaused)
            let fallbackDuration = snapshot.duration > 0 ? min(elapsedTime, snapshot.duration) : elapsedTime
            let movingTime = (totalEventPaused > 0 && unpausedElapsed > 0)
                ? min(fallbackDuration, unpausedElapsed)
                : fallbackDuration
            let avgSpeed = movingTime > 0 ? (totalDistance / movingTime) : 0
            let indoorCadence = summarizeCadenceSamples(
                sortedCadences,
                fallbackAverage: snapshot.averageCadence,
                fallbackMax: snapshot.maxCadence
            )

            return HealthKitImportedRidePayload(
                recordID: recordID,
                healthKitWorkoutUUID: snapshot.workoutUUID,
                title: resolvedTitle,
                startDate: snapshot.startDate,
                endDate: safeEndDate,
                totalDistance: totalDistance,
                movingTime: movingTime,
                elapsedTime: elapsedTime,
                totalElevationGain: 0,
                totalElevationLoss: 0,
                averageMovingSpeed: avgSpeed,
                maxSpeed: avgSpeed,
                averageHeartRate: resolvedAverageHeartRate,
                maxHeartRate: resolvedMaxHeartRate,
                averagePower: nil,
                maxPower: nil,
                normalizedPowerWatts: nil,
                activeCalories: preferredHKCalories ?? 0,
                heartRateZoneSeconds: hrSnapshot.rawZoneSeconds,
                averageCadence: indoorCadence.averageCadence,
                maxCadence: indoorCadence.maxCadence,
                trackPoints: []
            )
        }

        // 2. 有 GPS 路线：无削顶速度重建（3 点中值 + 3 秒时间加权平滑）、累计距离、海拔/坡度/爬升、心率对齐与物理功率估算
        var altitudeProcessor = AltitudeGradeProcessor(
            supportsBarometer: false,
            configuration: AltitudeGradeConfiguration(
                maxFallbackVerticalAccuracy: 500.0,
                gpsAltitudeSmoothingTimeConstant: 2.5
            )
        )
        var powerEstimator = PowerCalorieEstimator(settings: settings)

        let deltas = computeLocationDeltas(for: sanitizedLocations)
        let reconstructedSpeeds = reconstructSpeeds(
            locations: sanitizedLocations,
            deltas: deltas,
            effectiveGapThreshold: effectiveGapThreshold
        )
        let despikedGPSAltitudes = preDespikeImportGPSAltitudes(
            locations: sanitizedLocations,
            deltas: deltas,
            effectiveGapThreshold: effectiveGapThreshold
        )

        var trackPoints: [TrackPoint] = []
        trackPoints.reserveCapacity(sanitizedLocations.count)
        var pointPowerDts: [TimeInterval] = []
        pointPowerDts.reserveCapacity(sanitizedLocations.count)
        var pointHasValidAltitude: [Bool] = []
        pointHasValidAltitude.reserveCapacity(sanitizedLocations.count)

        var cumulativeDistance: Double = 0
        var hrCursor = 0
        var cadenceCursor = 0
        var latestAltitudeSnapshot = altitudeProcessor.snapshot()
        var firstValidAltitude: Double?

        for index in sanitizedLocations.indices {
            let location = sanitizedLocations[index]
            let dt = deltas[index].dt
            let rawDistanceDelta = deltas[index].distanceDelta
            let smoothedSpeed = max(0, reconstructedSpeeds[index])

            let isPauseGap = index > 0 && dt > effectiveGapThreshold
            let pausedOverlap: TimeInterval = if index > 0 {
                overlapDuration(
                    start: sanitizedLocations[index - 1].timestamp,
                    end: location.timestamp,
                    with: mergedPauses
                )
            } else {
                0
            }
            let activeDt = index > 0 ? max(0, dt - pausedOverlap) : 0

            // 剔除明显 GPS 瞬移跳变（> 25 m/s）与显式暂停期间的位置漂移对累计里程的污染
            let effectiveDistanceDelta: Double
            if index == 0 {
                effectiveDistanceDelta = 0
            } else if isPauseGap && pausedOverlap > 0 {
                effectiveDistanceDelta = 0
            } else if dt > 0,
                      !isPauseGap,
                      (rawDistanceDelta / dt) > maxReasonableCyclingSpeedMetersPerSecond {
                effectiveDistanceDelta = smoothedSpeed * dt
            } else {
                effectiveDistanceDelta = rawDistanceDelta
            }
            cumulativeDistance += effectiveDistanceDelta

            // 海拔与坡度计算：外部导入放宽垂直精度门槛，消除 0~0m 异常
            let hasValidImportAltitude = location.altitude.isFinite
                && (-500.0...9000.0).contains(location.altitude)
                && ((location.verticalAccuracy.isFinite && location.verticalAccuracy >= 0) || abs(location.altitude) > 1e-6)
            let effectiveVerticalAccuracy: Double
            if hasValidImportAltitude {
                if location.verticalAccuracy.isFinite && location.verticalAccuracy > 0 {
                    effectiveVerticalAccuracy = min(location.verticalAccuracy, 500.0)
                } else {
                    effectiveVerticalAccuracy = 25.0
                }
            } else {
                effectiveVerticalAccuracy = -1.0
            }

            let telemetrySample = LocationTelemetrySample(
                timestamp: location.timestamp,
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                gpsAltitude: hasValidImportAltitude ? despikedGPSAltitudes[index] : 0,
                horizontalAccuracy: location.horizontalAccuracy,
                verticalAccuracy: effectiveVerticalAccuracy,
                dopplerSpeed: smoothedSpeed
            )
            latestAltitudeSnapshot = altitudeProcessor.processLocationSample(
                telemetrySample,
                totalDistance: cumulativeDistance,
                smoothedSpeed: smoothedSpeed
            )

            if hasValidImportAltitude && firstValidAltitude == nil {
                firstValidAltitude = latestAltitudeSnapshot.currentAltitude
            }

            // 心率时间对齐：两样本之间（间隔 <= 6 分钟）无缝桥接避免稀疏采样断线；首尾单侧保持 ±20 秒边界
            let matchedHR = matchedHeartRate(
                at: location.timestamp,
                in: sortedHeartRates,
                cursor: &hrCursor,
                edgeWindowSeconds: heartRateEdgeMatchWindowSeconds,
                maxBridgeGapSeconds: heartRateMaxBridgeGapSeconds
            )

            // 踏频时间对齐：短间隔内（<= 15 秒）按时间戳线性对齐，首尾边界 ±10 秒，避免跨停顿凭空编造踏频
            let matchedCadence = matchedCadence(
                at: location.timestamp,
                in: sortedCadences,
                cursor: &cadenceCursor,
                edgeWindowSeconds: cadenceEdgeMatchWindowSeconds,
                maxBridgeGapSeconds: cadenceMaxBridgeGapSeconds
            )

            // 估算功率与机械功千卡计算：仅在有效移动段积分功率，红灯静止、暂停间隙与 0 RPM 滑行清零且不稀释平均功率
            let segmentDistanceSpeed = (dt > 0) ? (effectiveDistanceDelta / dt) : smoothedSpeed
            let isActiveMovingStep: Bool
            if index == 0 {
                isActiveMovingStep = smoothedSpeed >= movingSpeedThresholdMetersPerSecond
            } else {
                isActiveMovingStep = !isPauseGap
                    && activeDt > 0
                    && segmentDistanceSpeed >= movingSpeedThresholdMetersPerSecond
                    && smoothedSpeed >= movingSpeedThresholdMetersPerSecond
            }

            let pointEstimatedPower: Double
            let effectivePowerDt: TimeInterval
            if isActiveMovingStep {
                effectivePowerDt = activeDt
                let powerSnapshot = powerEstimator.updateRiding(
                    speedMetersPerSecond: smoothedSpeed,
                    gradePercent: latestAltitudeSnapshot.currentGrade,
                    altitudeMeters: latestAltitudeSnapshot.currentAltitude,
                    dt: effectivePowerDt
                )
                pointEstimatedPower = (matchedCadence == 0) ? 0 : powerSnapshot.currentPower
            } else {
                if index > 0 {
                    powerEstimator.pause()
                    powerEstimator.resume()
                }
                effectivePowerDt = 0
                pointEstimatedPower = 0
            }

            let point = TrackPoint(
                timestamp: location.timestamp,
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                altitude: latestAltitudeSnapshot.currentAltitude,
                horizontalAccuracy: location.horizontalAccuracy,
                speed: smoothedSpeed,
                heartRate: matchedHR,
                estimatedPower: pointEstimatedPower,
                grade: latestAltitudeSnapshot.currentGrade,
                distanceFromStart: cumulativeDistance,
                cadence: matchedCadence
            )
            trackPoints.append(point)
            pointPowerDts.append(effectivePowerDt)
            pointHasValidAltitude.append(hasValidImportAltitude)
        }

        // 若前导轨迹点缺少有效海拔而后续出现有效海拔，回填首段缺失海拔消除 0 -> 真实海拔假悬崖
        if let firstValidAltitude {
            for index in trackPoints.indices {
                if pointHasValidAltitude[index] {
                    break
                }
                trackPoints[index] = trackPoints[index].updating(altitude: firstValidAltitude)
            }
        }

        // 估算功率抗毛刺清洗：先剔除 >1500W 极端爆表点，再在连续段内做 3 点中值去孤立单点毛刺（覆盖 5~10s 稀疏导入轨迹）
        let rawPowers = trackPoints.map(\.estimatedPower)
        let pointTimestamps = trackPoints.map(\.timestamp)
        let sanitizedPowers = PeakPowerTracker.despikePowerSeries(
            rawPowers,
            timestamps: pointTimestamps,
            gapThresholdSeconds: effectiveGapThreshold
        )
        for index in trackPoints.indices where abs(sanitizedPowers[index] - trackPoints[index].estimatedPower) > 1e-6 {
            trackPoints[index] = trackPoints[index].updating(estimatedPower: sanitizedPowers[index])
        }

        let trackTiming = analyzeTrackMovingAndStationaryDuration(
            trackPoints: trackPoints,
            pausedIntervals: snapshot.pausedIntervals,
            gapThresholdSeconds: effectiveGapThreshold
        )

        let resolvedDistance: Double
        if cumulativeDistance > 0 {
            resolvedDistance = cumulativeDistance
        } else if snapshot.totalDistanceMeters.isFinite && snapshot.totalDistanceMeters > 0 {
            resolvedDistance = snapshot.totalDistanceMeters
        } else {
            resolvedDistance = 0
        }

        let resolvedMovingTime: TimeInterval
        if trackPoints.count >= 2, trackTiming.movingTime > 0 {
            resolvedMovingTime = min(elapsedTime, trackTiming.movingTime)
        } else if snapshot.duration > 0 {
            resolvedMovingTime = min(elapsedTime, snapshot.duration)
        } else {
            resolvedMovingTime = elapsedTime
        }

        let averageMovingSpeed = resolvedMovingTime > 0
            ? (resolvedDistance / resolvedMovingTime)
            : 0

        // 3 秒持续峰值极速（PeakSpeedTracker）+ 硬性数学不变量：maxSpeed >= averageMovingSpeed
        let sustainedPeakSpeed = PeakSpeedTracker.computeSustainedPeak(
            from: trackPoints,
            gapThresholdSeconds: effectiveGapThreshold,
            despike: true
        )
        let resolvedMaxSpeed = max(sustainedPeakSpeed, averageMovingSpeed)

        // 3. 结合精确移动时段统一计算时间加权平均心率、最大心率与 Karvonen HRR Z1~Z5 分布
        let effectiveHeartRateIntervals: [DateInterval] = if !trackTiming.movingIntervals.isEmpty {
            trackTiming.movingIntervals
        } else {
            subtractPauses(
                from: DateInterval(start: snapshot.startDate, end: safeEndDate),
                pauses: mergedPauses
            )
        }
        let hrSnapshot = HeartRateMetricsProcessor.computeImportedMetrics(
            samples: rawHeartRateTuples,
            activeIntervals: effectiveHeartRateIntervals,
            workoutStart: snapshot.startDate,
            workoutEnd: safeEndDate,
            settings: settings,
            maxBridgeGapSeconds: heartRateMaxBridgeGapSeconds
        )
        let resolvedAverageHeartRate = hrSnapshot.averageHeartRate ?? snapshot.averageHeartRate
        let rawMaxHeartRate = hrSnapshot.maxHeartRate ?? snapshot.maxHeartRate
        let resolvedMaxHeartRate: Int? = if let peak = rawMaxHeartRate, let avg = resolvedAverageHeartRate {
            max(peak, avg)
        } else {
            rawMaxHeartRate ?? resolvedAverageHeartRate
        }

        // 4. 基于去毛刺后的逐点功率统一重算：时间加权均功、3 秒持续峰值功率（PeakPowerTracker）与 1 秒展开 Coggan NP，
        //    并严格强制数学不变量：averagePower <= normalizedPowerWatts <= maxPower
        let finalAveragePower: Double?
        let finalMaxPower: Double?
        let normalizedPower: Double?
        let finalPowerCalories: Double
        if powerEstimator.hasActivePowerData {
            var weightedWork: Double = 0
            var activeDuration: TimeInterval = 0
            for index in trackPoints.indices {
                let p = trackPoints[index].estimatedPower
                let dt = pointPowerDts[index]
                if dt > 0 {
                    weightedWork += p * dt
                    activeDuration += dt
                }
            }
            let fallbackAvg = trackPoints.isEmpty
                ? 0
                : trackPoints.reduce(0.0) { $0 + $1.estimatedPower } / Double(trackPoints.count)
            let rawAvg = activeDuration > 0 ? (weightedWork / activeDuration) : fallbackAvg
            let sustainedPeakPower = PeakPowerTracker.computeSustainedPeak(
                powers: trackPoints.map(\.estimatedPower),
                timestamps: pointTimestamps,
                gapThresholdSeconds: effectiveGapThreshold
            )

            let perSecondMovingPowers = expandMovingPowerSamplesPerSecond(
                trackPoints: trackPoints,
                pointPowerDts: pointPowerDts
            )
            let rawNP: Double
            if !perSecondMovingPowers.isEmpty {
                rawNP = NormalizedPowerCalculator.calculate(from: perSecondMovingPowers) ?? rawAvg
            } else {
                rawNP = NormalizedPowerCalculator.calculate(from: trackPoints) ?? rawAvg
            }

            let enforced = PeakPowerTracker.enforceInvariants(
                averagePower: rawAvg,
                normalizedPower: rawNP,
                maxPower: sustainedPeakPower
            )
            finalAveragePower = enforced.averagePower
            normalizedPower = enforced.normalizedPower
            finalMaxPower = enforced.maxPower
            finalPowerCalories = weightedWork / 1000.0
        } else {
            finalAveragePower = nil
            finalMaxPower = nil
            normalizedPower = nil
            finalPowerCalories = 0
        }

        let resolvedCalories = preferredHKCalories ?? finalPowerCalories
        let trackCadenceSummary = CadenceMetricsProcessor.summarize(trackPoints: trackPoints)
        let fallbackCadence = summarizeCadenceSamples(
            sortedCadences,
            fallbackAverage: snapshot.averageCadence,
            fallbackMax: snapshot.maxCadence
        )
        let resolvedAverageCadence = trackCadenceSummary.averageCadence ?? fallbackCadence.averageCadence
        let rawMaxCadence = trackCadenceSummary.maxCadence ?? fallbackCadence.maxCadence
        let resolvedMaxCadence: Int? = if let peak = rawMaxCadence, let avg = resolvedAverageCadence {
            max(peak, avg)
        } else {
            rawMaxCadence ?? resolvedAverageCadence
        }

        return HealthKitImportedRidePayload(
            recordID: recordID,
            healthKitWorkoutUUID: snapshot.workoutUUID,
            title: resolvedTitle,
            startDate: snapshot.startDate,
            endDate: safeEndDate,
            totalDistance: resolvedDistance,
            movingTime: resolvedMovingTime,
            elapsedTime: elapsedTime,
            totalElevationGain: latestAltitudeSnapshot.totalElevationGain,
            totalElevationLoss: latestAltitudeSnapshot.totalElevationLoss,
            averageMovingSpeed: averageMovingSpeed,
            maxSpeed: resolvedMaxSpeed,
            averageHeartRate: resolvedAverageHeartRate,
            maxHeartRate: resolvedMaxHeartRate,
            averagePower: finalAveragePower,
            maxPower: finalMaxPower,
            normalizedPowerWatts: normalizedPower,
            activeCalories: resolvedCalories,
            heartRateZoneSeconds: hrSnapshot.rawZoneSeconds,
            averageCadence: resolvedAverageCadence,
            maxCadence: resolvedMaxCadence,
            trackPoints: trackPoints
        )
    }

    // MARK: - 精确移动时间与静止/停顿段分析

    /// 逐段遍历速度重建后的 `[TrackPoint]`，结合 `workout.workoutEvents` 暂停区间，精确计算移动时长、移动距离、静止/停顿总时长及移动时间段：
    /// - 剔除相邻点间隔 `dt > gapThresholdSeconds`（默认 10 秒）的暂停停顿段；
    /// - 剔除落入 `pausedIntervals` 的显式暂停时长；
    /// - 剔除区间速度 `< 0.7 m/s`（约 `2.5 km/h`）的红灯/停车静止段。
    static func analyzeTrackMovingAndStationaryDuration(
        trackPoints: [TrackPoint],
        pausedIntervals: [WorkoutPauseInterval] = [],
        gapThresholdSeconds: TimeInterval = pauseGapThresholdSeconds
    ) -> TrackMovingTimeSummary {
        guard trackPoints.count >= 2 else {
            return TrackMovingTimeSummary(
                movingTime: 0,
                stationaryOrPausedTime: 0,
                movingIntervals: []
            )
        }

        let effectiveGap = max(pauseGapThresholdSeconds, gapThresholdSeconds)
        let mergedPauses = mergePauseIntervals(pausedIntervals)
        var moving: TimeInterval = 0
        var stopped: TimeInterval = 0
        var movingIntervals: [DateInterval] = []

        for index in 1..<trackPoints.count {
            let prev = trackPoints[index - 1]
            let curr = trackPoints[index]
            let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
            guard dt.isFinite, dt > 0 else { continue }

            // 1. 相邻点间隔 > 10 秒视为暂停/停顿间隙
            if dt > effectiveGap {
                stopped += dt
                continue
            }

            // 2. 剔除与 workoutEvents 暂停区间重叠的部分
            let pausedOverlap = overlapDuration(
                start: prev.timestamp,
                end: curr.timestamp,
                with: mergedPauses
            )
            let activeDt = max(0, dt - pausedOverlap)
            stopped += pausedOverlap
            guard activeDt > 0 else { continue }

            // 3. 区间速度 < 0.7 m/s（约 2.5 km/h）判定为红灯/停车静止段
            let segmentDistance = max(0, curr.distanceFromStart - prev.distanceFromStart)
            let distanceSpeed = segmentDistance / dt
            let reconstructedSpeed = curr.speed.isFinite ? max(0, curr.speed) : 0

            if distanceSpeed >= movingSpeedThresholdMetersPerSecond
                && reconstructedSpeed >= movingSpeedThresholdMetersPerSecond {
                moving += activeDt

                let unpausedSegments = subtractPauses(
                    from: DateInterval(start: prev.timestamp, end: curr.timestamp),
                    pauses: mergedPauses
                )
                for seg in unpausedSegments {
                    if let last = movingIntervals.last, seg.start <= last.end.addingTimeInterval(1e-6) {
                        movingIntervals[movingIntervals.count - 1] = DateInterval(
                            start: last.start,
                            end: max(last.end, seg.end)
                        )
                    } else {
                        movingIntervals.append(seg)
                    }
                }
            } else {
                stopped += activeDt
            }
        }

        return TrackMovingTimeSummary(
            movingTime: moving,
            stationaryOrPausedTime: stopped,
            movingIntervals: movingIntervals
        )
    }

    static func mergePauseIntervals(_ intervals: [WorkoutPauseInterval]) -> [WorkoutPauseInterval] {
        let valid = intervals
            .filter { $0.duration > 0 }
            .sorted { $0.startDate < $1.startDate }
        guard !valid.isEmpty else { return [] }

        var merged: [WorkoutPauseInterval] = [valid[0]]
        for interval in valid.dropFirst() {
            let last = merged[merged.count - 1]
            if interval.startDate <= last.endDate {
                merged[merged.count - 1] = WorkoutPauseInterval(
                    startDate: last.startDate,
                    endDate: max(last.endDate, interval.endDate)
                )
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    private static func subtractPauses(
        from interval: DateInterval,
        pauses: [WorkoutPauseInterval]
    ) -> [DateInterval] {
        guard interval.duration > 0 else { return [] }
        guard !pauses.isEmpty else { return [interval] }

        var result: [DateInterval] = []
        var cursor = interval.start
        for pause in pauses {
            if pause.endDate <= cursor { continue }
            if pause.startDate >= interval.end { break }
            if pause.startDate > cursor {
                result.append(DateInterval(start: cursor, end: min(pause.startDate, interval.end)))
            }
            cursor = max(cursor, min(pause.endDate, interval.end))
            if cursor >= interval.end { break }
        }
        if cursor < interval.end {
            result.append(DateInterval(start: cursor, end: interval.end))
        }
        return result
    }

    private static func overlapDuration(
        start: Date,
        end: Date,
        with mergedPauses: [WorkoutPauseInterval]
    ) -> TimeInterval {
        guard end > start, !mergedPauses.isEmpty else { return 0 }
        var overlap: TimeInterval = 0
        for pause in mergedPauses {
            if pause.endDate <= start { continue }
            if pause.startDate >= end { break }
            let clampedStart = max(start, pause.startDate)
            let clampedEnd = min(end, pause.endDate)
            if clampedEnd > clampedStart {
                overlap += clampedEnd.timeIntervalSince(clampedStart)
            }
        }
        return min(overlap, end.timeIntervalSince(start))
    }

    // MARK: - 功率重采样与海拔预清洗辅助

    /// 预清洗外部导入 GPS 原始海拔中的孤立单点高程尖峰（如 `15m -> 75m -> 15m`），
    /// 避免进入 `AltitudeGradeProcessor` 后被 `dt = 5s` 的高 alpha 透传，继而同时污染最高海拔、累计爬升、坡度与估算功率。
    private static func preDespikeImportGPSAltitudes(
        locations: [CLLocation],
        deltas: [LocationDelta],
        effectiveGapThreshold: TimeInterval
    ) -> [Double] {
        guard !locations.isEmpty else { return [] }
        var validIndices: [Int] = []
        validIndices.reserveCapacity(locations.count)
        var validAlts: [Double] = []
        var validDists: [Double] = []
        var validTimes: [Date] = []

        var runningDist: Double = 0
        for idx in locations.indices {
            runningDist += deltas[idx].distanceDelta
            let loc = locations[idx]
            let isValid = loc.altitude.isFinite
                && (-500.0...9000.0).contains(loc.altitude)
                && ((loc.verticalAccuracy.isFinite && loc.verticalAccuracy >= 0) || abs(loc.altitude) > 1e-6)
            if isValid {
                validIndices.append(idx)
                validAlts.append(loc.altitude)
                validDists.append(runningDist)
                validTimes.append(loc.timestamp)
            }
        }

        var result = locations.map { $0.altitude.isFinite ? $0.altitude : 0.0 }
        guard validAlts.count >= 3 else { return result }

        let cleanedValidAlts = AltitudeGradeProcessor.despikeAltitudes(
            validAlts,
            distances: validDists,
            timestamps: validTimes,
            gapThresholdSeconds: max(30.0, effectiveGapThreshold)
        )
        for (pos, originalIdx) in validIndices.enumerated() {
            result[originalIdx] = cleanedValidAlts[pos]
        }
        return result
    }

    /// 将连续有效移动段的功率按 1 秒粒度展开，用于 Coggan 30 秒滚动标准化功率（NP）计算。
    private static func expandMovingPowerSamplesPerSecond(
        trackPoints: [TrackPoint],
        pointPowerDts: [TimeInterval]
    ) -> [Double] {
        guard trackPoints.count == pointPowerDts.count else { return [] }
        var samples: [Double] = []
        samples.reserveCapacity(trackPoints.count)

        for index in trackPoints.indices {
            let dt = pointPowerDts[index]
            guard dt.isFinite, dt > 0 else { continue }
            let power = trackPoints[index].estimatedPower.isFinite
                ? max(0, trackPoints[index].estimatedPower)
                : 0
            let seconds = min(60, max(1, Int(dt.rounded())))
            for _ in 0..<seconds {
                samples.append(power)
            }
        }
        return samples
    }

    // MARK: - 内部过滤与时间对齐辅助

    private struct LocationDelta: Sendable {
        let dt: TimeInterval
        let distanceDelta: Double
    }

    private struct HeartRateSamplePoint: Sendable {
        let timestamp: Date
        let bpm: Double
    }

    private struct PreparedLocations: Sendable {
        let locations: [CLLocation]
        let effectiveGapThreshold: TimeInterval
    }

    private static func computeLocationDeltas(for locations: [CLLocation]) -> [LocationDelta] {
        var deltas: [LocationDelta] = []
        deltas.reserveCapacity(locations.count)
        for index in locations.indices {
            if index == 0 {
                deltas.append(LocationDelta(dt: 0, distanceDelta: 0))
            } else {
                let prev = locations[index - 1]
                let curr = locations[index]
                let dt = max(0, curr.timestamp.timeIntervalSince(prev.timestamp))
                let rawDelta = prev.distance(from: curr)
                let distanceDelta = (rawDelta.isFinite && rawDelta > 0) ? rawDelta : 0
                deltas.append(LocationDelta(dt: dt, distanceDelta: distanceDelta))
            }
        }
        return deltas
    }

    /// 无削顶速度重建（对标 Strava）：
    /// 1. 绝不使用含停顿的全程总均速封顶、截断或按比例压低单点速度；
    /// 2. 若 `CLLocation.speed > 0.3` 且 `<= 25.0 m/s`（90 km/h）且与相邻位移速度无极端矛盾，优先采用硬件多普勒速度；
    ///    否则按 `segmentDistance / dt` 差分计算，仅剔除 `> 25.0 m/s` 的 GPS 瞬移跳变毛刺并线性插值；
    /// 3. 在连续非暂停路段内执行轻量 **3 点中值滤波（去单点毛刺）+ 3 秒时间加权平滑（±1.5s）**，保留真实冲刺波峰与加减速轮廓。
    private static func reconstructSpeeds(
        locations: [CLLocation],
        deltas: [LocationDelta],
        effectiveGapThreshold: TimeInterval
    ) -> [Double] {
        guard !locations.isEmpty else { return [] }

        var candidateSpeeds = Array<Double?>(repeating: nil, count: locations.count)
        for index in locations.indices {
            let location = locations[index]
            let dt = deltas[index].dt
            let segmentDistance = deltas[index].distanceDelta

            let derivedSpeed: Double? = if dt > 0, dt <= effectiveGapThreshold {
                segmentDistance / dt
            } else {
                nil
            }

            let hasValidDoppler = location.speed.isFinite
                && location.speed > minValidDopplerSpeedMetersPerSecond
                && location.speed <= maxReasonableCyclingSpeedMetersPerSecond

            let hasExtremeDopplerContradiction: Bool
            if hasValidDoppler,
               let derived = derivedSpeed,
               derived.isFinite,
               derived >= 0,
               derived <= maxReasonableCyclingSpeedMetersPerSecond {
                // 极端矛盾：例如原地红灯静止（位移速度 < 0.2 m/s）但硬件速度卡死在高值，
                // 或多普勒速度与位移差分速度相差超过 3 倍且绝对差值 > 6 m/s（21.6 km/h）
                let stuckWhileStopped = derived < 0.2 && segmentDistance < 1.0 && dt >= 2.0 && location.speed > 2.5
                let severeMismatch = abs(location.speed - derived) > 6.0
                    && (location.speed > derived * 3.0 + 3.0 || derived > location.speed * 3.0 + 3.0)
                hasExtremeDopplerContradiction = stuckWhileStopped || severeMismatch
            } else {
                hasExtremeDopplerContradiction = false
            }

            if hasValidDoppler && !hasExtremeDopplerContradiction {
                candidateSpeeds[index] = location.speed
            } else if let derived = derivedSpeed {
                if !derived.isFinite || derived < 0 {
                    candidateSpeeds[index] = 0
                } else if derived > maxReasonableCyclingSpeedMetersPerSecond {
                    // 仅剔除明显 GPS 瞬移跳变（> 25 m/s = 90 km/h）的孤立毛刺，后续由前后有效点线性插值
                    candidateSpeeds[index] = nil
                } else if location.speed.isFinite,
                          location.speed >= 0,
                          location.speed <= minValidDopplerSpeedMetersPerSecond,
                          derived <= minValidDopplerSpeedMetersPerSecond {
                    candidateSpeeds[index] = 0
                } else {
                    candidateSpeeds[index] = derived
                }
            } else {
                candidateSpeeds[index] = 0
            }
        }

        // 首点无前序时间差：若起点速度偏低且第 2 点在连续运动，继承第 2 点有效速度避免起跑掉零
        if locations.count > 1,
           let firstSpeed = candidateSpeeds[0],
           firstSpeed <= minValidDopplerSpeedMetersPerSecond,
           deltas[1].dt > 0,
           deltas[1].dt <= effectiveGapThreshold,
           let secondSpeed = candidateSpeeds[1],
           secondSpeed > minValidDopplerSpeedMetersPerSecond {
            candidateSpeeds[0] = secondSpeed
        }

        // 对被判定为 GPS 瞬移毛刺（nil）的孤立点使用前后有效速度线性插值（绝不用全程总均速兜底）
        let rawSpeeds = interpolateMissingSpeeds(candidateSpeeds, fallback: 0)

        // 1. 轻量 3 点中值滤波 + 首尾孤立极端跳变保护（仅在连续非暂停段内去除孤立单点毛刺，不削平冲刺波峰）
        let medianFiltered = PeakSpeedTracker.despikeSpeedSeries(
            rawSpeeds,
            timestamps: locations.map(\.timestamp),
            gapThresholdSeconds: effectiveGapThreshold
        )

        // 2. 轻量 3 秒时间加权中心平滑（半宽 ±1.5s，仅在连续非暂停段内加权，无相位滞后且保留真实冲刺轮廓）
        var smoothed = Array(repeating: 0.0, count: locations.count)
        let halfWindow = speedSmoothingHalfWindowSeconds
        for index in locations.indices {
            let centerTime = locations[index].timestamp
            var weightedSum = medianFiltered[index]
            var totalWeight = 1.0

            var left = index - 1
            while left >= 0 {
                if deltas[left + 1].dt > effectiveGapThreshold {
                    break
                }
                let timeDiff = centerTime.timeIntervalSince(locations[left].timestamp)
                if timeDiff > halfWindow {
                    break
                }
                let weight = max(0.0, 1.0 - (timeDiff / halfWindow) * 0.75)
                if weight > 0 {
                    weightedSum += medianFiltered[left] * weight
                    totalWeight += weight
                }
                left -= 1
            }

            var right = index + 1
            while right < locations.count {
                if deltas[right].dt > effectiveGapThreshold {
                    break
                }
                let timeDiff = locations[right].timestamp.timeIntervalSince(centerTime)
                if timeDiff > halfWindow {
                    break
                }
                let weight = max(0.0, 1.0 - (timeDiff / halfWindow) * 0.75)
                if weight > 0 {
                    weightedSum += medianFiltered[right] * weight
                    totalWeight += weight
                }
                right += 1
            }

            smoothed[index] = max(0, weightedSum / totalWeight)
        }

        return smoothed
    }

    private static func interpolateMissingSpeeds(_ values: [Double?], fallback: Double) -> [Double] {
        guard !values.isEmpty else { return [] }
        let validIndices = values.indices.filter { values[$0] != nil }
        guard let firstValid = validIndices.first, let lastValid = validIndices.last else {
            return Array(repeating: fallback, count: values.count)
        }

        var result = Array(repeating: 0.0, count: values.count)
        var cursor = 0
        for index in values.indices {
            if let direct = values[index] {
                result[index] = direct
                while cursor + 1 < validIndices.count && validIndices[cursor + 1] <= index {
                    cursor += 1
                }
            } else if index <= firstValid {
                result[index] = values[firstValid] ?? fallback
            } else if index >= lastValid {
                result[index] = values[lastValid] ?? fallback
            } else {
                while cursor + 1 < validIndices.count && validIndices[cursor + 1] < index {
                    cursor += 1
                }
                let leftIdx = validIndices[cursor]
                let rightIdx = validIndices[min(cursor + 1, validIndices.count - 1)]
                let leftVal = values[leftIdx] ?? fallback
                let rightVal = values[rightIdx] ?? fallback
                let span = Double(max(1, rightIdx - leftIdx))
                let fraction = Double(index - leftIdx) / span
                result[index] = leftVal + (rightVal - leftVal) * fraction
            }
        }
        return result
    }

    private static func prepareLocationsForImport(
        _ locations: [CLLocation],
        snapshot: HealthKitExternalWorkoutSnapshot,
        safeEndDate: Date
    ) -> PreparedLocations {
        let valid = locations.filter { location in
            let lat = location.coordinate.latitude
            let lon = location.coordinate.longitude
            guard lat.isFinite, lon.isFinite, abs(lat) <= 90.0, abs(lon) <= 180.0 else {
                return false
            }
            guard CLLocationCoordinate2DIsValid(location.coordinate) else {
                return false
            }
            let acc = location.horizontalAccuracy
            return acc.isFinite && acc >= 0 && acc <= maxImportHorizontalAccuracyMeters
        }

        guard valid.count > 1 else {
            return PreparedLocations(
                locations: valid,
                effectiveGapThreshold: pauseGapThresholdSeconds
            )
        }

        let sortedWithOffset = valid.enumerated().sorted { lhs, rhs in
            if lhs.element.timestamp != rhs.element.timestamp {
                return lhs.element.timestamp < rhs.element.timestamp
            }
            return lhs.offset < rhs.offset
        }
        var working = sortedWithOffset.map(\.element)

        let firstTS = working[0].timestamp
        let lastTS = working[working.count - 1].timestamp
        let routeSpan = max(0, lastTS.timeIntervalSince(firstTS))
        let targetEndDate = max(safeEndDate, snapshot.startDate.addingTimeInterval(max(0, snapshot.duration)))
        let targetDuration = max(snapshot.duration, targetEndDate.timeIntervalSince(snapshot.startDate))
        let remapDuration = snapshot.duration > 0 ? min(targetDuration, snapshot.duration) : targetDuration

        var segmentDistances: [Double] = Array(repeating: 0, count: working.count)
        var cumulativeDistances: [Double] = [0]
        cumulativeDistances.reserveCapacity(working.count)
        var positiveDts: [TimeInterval] = []
        positiveDts.reserveCapacity(working.count - 1)
        var totalDist: Double = 0

        for index in 1..<working.count {
            let d = working[index - 1].distance(from: working[index])
            let safeD = (d.isFinite && d > 0) ? d : 0
            segmentDistances[index] = safeD
            totalDist += safeD
            cumulativeDistances.append(totalDist)

            let dt = working[index].timestamp.timeIntervalSince(working[index - 1].timestamp)
            if dt > 1e-6 {
                positiveDts.append(dt)
            }
        }

        let medianPositiveDt: TimeInterval? = if !positiveDts.isEmpty {
            positiveDts.sorted()[positiveDts.count / 2]
        } else {
            nil
        }

        // 严格判定“时间戳是否真的发生异常塌陷”：
        // 仅当 routeSpan < workout.duration * 0.5 且时间戳本身确实异常压缩（总跨度 < 10s / 均速超过 25 m/s / 中位 dt < 0.5s）时才重映射，
        // 否则严格尊重真实 GPS 时间戳，避免把含长停顿的真实轨迹错误拉伸压扁成恒定均速！
        let spanAverageSpeed = routeSpan > 1e-3 ? (totalDist / routeSpan) : Double.infinity
        let hasCollapsedTimestamps = routeSpan < 10.0
            || spanAverageSpeed > maxReasonableCyclingSpeedMetersPerSecond
            || (medianPositiveDt != nil && (medianPositiveDt ?? 1.0) < minPointIntervalSeconds)
        let isSquashed = snapshot.duration > 10.0
            && routeSpan < snapshot.duration * 0.5
            && remapDuration > 0
            && hasCollapsedTimestamps

        var effectiveGapThreshold = pauseGapThresholdSeconds

        if isSquashed {
            let validDopplerCount = working.filter {
                $0.speed.isFinite
                    && $0.speed > minValidDopplerSpeedMetersPerSecond
                    && $0.speed <= maxReasonableCyclingSpeedMetersPerSecond
            }.count

            if validDopplerCount * 10 >= working.count * 3, totalDist > 1.0 {
                // 子场景 A：时间戳塌陷但保留了有效硬件多普勒速度，按 ds / speed 还原物理一致时间戳并保留速度轮廓
                let validSpeeds = working.compactMap { loc -> Double? in
                    guard loc.speed.isFinite,
                          loc.speed > minValidDopplerSpeedMetersPerSecond,
                          loc.speed <= maxReasonableCyclingSpeedMetersPerSecond else {
                        return nil
                    }
                    return loc.speed
                }
                let fallbackV = validSpeeds.isEmpty
                    ? max(1.0, totalDist / max(1.0, remapDuration))
                    : (validSpeeds.reduce(0, +) / Double(validSpeeds.count))

                var rawOffsets: [TimeInterval] = [0]
                rawOffsets.reserveCapacity(working.count)
                var accTime: TimeInterval = 0
                for index in 1..<working.count {
                    let loc = working[index]
                    let speed = (loc.speed.isFinite
                        && loc.speed > minValidDopplerSpeedMetersPerSecond
                        && loc.speed <= maxReasonableCyclingSpeedMetersPerSecond) ? loc.speed : fallbackV
                    let stepDt = max(minPointIntervalSeconds, segmentDistances[index] / max(0.5, speed))
                    accTime += stepDt
                    rawOffsets.append(accTime)
                }

                let scale = (accTime > remapDuration && accTime > 0) ? (remapDuration / accTime) : 1.0
                working = working.indices.map { index in
                    let loc = working[index]
                    let remappedDate = snapshot.startDate.addingTimeInterval(rawOffsets[index] * scale)
                    return CLLocation(
                        coordinate: loc.coordinate,
                        altitude: loc.altitude,
                        horizontalAccuracy: loc.horizontalAccuracy,
                        verticalAccuracy: loc.verticalAccuracy,
                        course: loc.course,
                        speed: loc.speed,
                        timestamp: remappedDate
                    )
                }
            } else {
                // 子场景 B：优先按均匀点索引重映射时间戳（保留真实变速波峰与停车段，杜绝距离比例重映射导致的恒速削平）
                let denom = Double(max(1, working.count - 1))
                let uniformDt = remapDuration / denom
                var movingSegments = 0
                var withinSpeedLimitSegments = 0
                for index in 1..<working.count where segmentDistances[index] > 0.5 {
                    movingSegments += 1
                    if uniformDt > 0, (segmentDistances[index] / uniformDt) <= maxReasonableCyclingSpeedMetersPerSecond {
                        withinSpeedLimitSegments += 1
                    }
                }
                let uniformPreservesPhysics = movingSegments == 0
                    || (Double(withinSpeedLimitSegments) / Double(movingSegments) >= 0.85)

                if uniformPreservesPhysics {
                    working = working.indices.map { index in
                        let loc = working[index]
                        let fraction = Double(index) / denom
                        let remappedDate = snapshot.startDate.addingTimeInterval(remapDuration * fraction)
                        return CLLocation(
                            coordinate: loc.coordinate,
                            altitude: loc.altitude,
                            horizontalAccuracy: loc.horizontalAccuracy,
                            verticalAccuracy: loc.verticalAccuracy,
                            course: loc.course,
                            speed: loc.speed,
                            timestamp: remappedDate
                        )
                    }
                    effectiveGapThreshold = max(pauseGapThresholdSeconds, uniformDt * 1.5)
                } else {
                    // 极端兜底：高度抽稀的非等时间距折线且无任何时间戳/多普勒速度，按距离比例映射并放宽间隙阈值避免误切 0 km/h 停顿槽
                    var maxRemappedStep: TimeInterval = 0
                    working = working.indices.map { index in
                        let loc = working[index]
                        let fraction = totalDist > 1.0
                            ? min(1.0, max(0.0, cumulativeDistances[index] / totalDist))
                            : Double(index) / denom
                        let remappedDate = snapshot.startDate.addingTimeInterval(remapDuration * fraction)
                        if index > 0 {
                            let prevFraction = totalDist > 1.0
                                ? min(1.0, max(0.0, cumulativeDistances[index - 1] / totalDist))
                                : Double(index - 1) / denom
                            maxRemappedStep = max(maxRemappedStep, remapDuration * (fraction - prevFraction))
                        }
                        return CLLocation(
                            coordinate: loc.coordinate,
                            altitude: loc.altitude,
                            horizontalAccuracy: loc.horizontalAccuracy,
                            verticalAccuracy: loc.verticalAccuracy,
                            course: loc.course,
                            speed: loc.speed,
                            timestamp: remappedDate
                        )
                    }
                    effectiveGapThreshold = max(pauseGapThresholdSeconds, maxRemappedStep * 1.2)
                }
            }
        }

        // 时间戳去重并合并间隔 < 0.5 秒的密集点，防止微小 dt 引起瞬时差分速度爆炸
        var merged: [CLLocation] = [working[0]]
        merged.reserveCapacity(working.count)

        for index in 1..<working.count {
            let candidate = working[index]
            let prev = merged[merged.count - 1]
            let dt = candidate.timestamp.timeIntervalSince(prev.timestamp)

            if dt <= 1e-6 {
                if candidate.horizontalAccuracy < prev.horizontalAccuracy {
                    merged[merged.count - 1] = candidate
                }
            } else if dt < minPointIntervalSeconds {
                // 尾点若满足与倒数第二点间隔 >= 0.5s，替换以严格保留终点位置
                if index == working.count - 1,
                   merged.count >= 2,
                   candidate.timestamp.timeIntervalSince(merged[merged.count - 2].timestamp) >= minPointIntervalSeconds {
                    merged[merged.count - 1] = candidate
                }
            } else {
                merged.append(candidate)
            }
        }

        return PreparedLocations(
            locations: merged,
            effectiveGapThreshold: effectiveGapThreshold
        )
    }

    private static func sanitizeAndSortHeartRates(_ samples: [(Date, Double)]) -> [HeartRateSamplePoint] {
        samples
            .compactMap { date, bpm -> HeartRateSamplePoint? in
                guard PhysiologyBounds.isValidHeartRateSample(bpm) else { return nil }
                return HeartRateSamplePoint(timestamp: date, bpm: bpm)
            }
            .sorted { $0.timestamp < $1.timestamp }
    }

    private static func matchedHeartRate(
        at targetDate: Date,
        in samples: [HeartRateSamplePoint],
        cursor: inout Int,
        edgeWindowSeconds: TimeInterval,
        maxBridgeGapSeconds: TimeInterval
    ) -> Int? {
        HealthKitTimestampedSampleMatcher.matchedRoundedValue(
            at: targetDate,
            in: samples,
            cursor: &cursor,
            edgeWindowSeconds: edgeWindowSeconds,
            maxBridgeGapSeconds: maxBridgeGapSeconds,
            timestamp: \.timestamp,
            value: \.bpm
        )
    }

    private struct CadenceSamplePoint {
        let timestamp: Date
        let rpm: Double
    }

    private static func sanitizeAndSortCadences(_ samples: [(Date, Double)]) -> [CadenceSamplePoint] {
        let maxRPM = Double(PhysiologyBounds.maxValidCadenceRPM)
        return samples
            .compactMap { date, rpm -> CadenceSamplePoint? in
                guard rpm.isFinite, rpm >= 0, rpm <= maxRPM else { return nil }
                return CadenceSamplePoint(timestamp: date, rpm: rpm)
            }
            .sorted { $0.timestamp < $1.timestamp }
    }

    private static func matchedCadence(
        at targetDate: Date,
        in samples: [CadenceSamplePoint],
        cursor: inout Int,
        edgeWindowSeconds: TimeInterval,
        maxBridgeGapSeconds: TimeInterval
    ) -> Int? {
        HealthKitTimestampedSampleMatcher.matchedRoundedValue(
            at: targetDate,
            in: samples,
            cursor: &cursor,
            edgeWindowSeconds: edgeWindowSeconds,
            maxBridgeGapSeconds: maxBridgeGapSeconds,
            timestamp: \.timestamp,
            value: \.rpm
        )
    }

    private static func summarizeCadenceSamples(
        _ samples: [CadenceSamplePoint],
        fallbackAverage: Int?,
        fallbackMax: Int?
    ) -> (averageCadence: Int?, maxCadence: Int?) {
        let positive = samples.map(\.rpm).filter { $0 > 0 }
        let avgFromSamples: Int? = positive.isEmpty
            ? nil
            : Int((positive.reduce(0, +) / Double(positive.count)).rounded())
        let maxFromSamples: Int? = positive.max().map { Int($0.rounded()) }

        let resolvedAvg = avgFromSamples ?? fallbackAverage
        let rawMax = maxFromSamples ?? fallbackMax
        let resolvedMax: Int? = if let peak = rawMax, let avg = resolvedAvg {
            max(peak, avg)
        } else {
            rawMax ?? resolvedAvg
        }
        return (resolvedAvg, resolvedMax)
    }
}

/// HealthKit 时间序列通用线性插值对齐器（统一服务心率导入、踏频导入与赛后心率补捞 3 处对齐）。
nonisolated enum HealthKitTimestampedSampleMatcher: Sendable {
    static func matchedRoundedValue<Sample>(
        at targetDate: Date,
        in samples: [Sample],
        cursor: inout Int,
        edgeWindowSeconds: TimeInterval,
        maxBridgeGapSeconds: TimeInterval,
        timestamp: (Sample) -> Date,
        value: (Sample) -> Double
    ) -> Int? {
        guard !samples.isEmpty else { return nil }

        while cursor + 1 < samples.count && timestamp(samples[cursor + 1]) <= targetDate {
            cursor += 1
        }

        let current = samples[cursor]
        let currentTime = timestamp(current)
        let currentVal = value(current)
        if targetDate < currentTime {
            return currentTime.timeIntervalSince(targetDate) <= edgeWindowSeconds
                ? Int(currentVal.rounded())
                : nil
        }

        if cursor + 1 < samples.count {
            let next = samples[cursor + 1]
            let nextTime = timestamp(next)
            let nextVal = value(next)
            let leftDiff = targetDate.timeIntervalSince(currentTime)
            let rightDiff = nextTime.timeIntervalSince(targetDate)
            let gap = nextTime.timeIntervalSince(currentTime)

            if gap <= maxBridgeGapSeconds {
                guard gap > 1e-6 else {
                    return Int(((currentVal + nextVal) * 0.5).rounded())
                }
                let fraction = min(1.0, max(0.0, leftDiff / gap))
                let interpolated = currentVal + (nextVal - currentVal) * fraction
                return Int(interpolated.rounded())
            }

            guard min(leftDiff, rightDiff) <= edgeWindowSeconds else { return nil }
            let chosenVal = leftDiff <= rightDiff ? currentVal : nextVal
            return Int(chosenVal.rounded())
        }

        return targetDate.timeIntervalSince(currentTime) <= edgeWindowSeconds
            ? Int(currentVal.rounded())
            : nil
    }
}

// MARK: - 三重防重过滤器

/// 本地已有骑行记录的轻量指纹（用于纯逻辑防重判定，无需跨线程传递 SwiftData `@Model`）。
nonisolated struct ExistingRideFingerprint: Sendable, Equatable {
    let healthKitWorkoutUUID: UUID?
    let startDate: Date
    let totalDistanceMeters: Double

    init(
        healthKitWorkoutUUID: UUID?,
        startDate: Date,
        totalDistanceMeters: Double
    ) {
        self.healthKitWorkoutUUID = healthKitWorkoutUUID
        self.startDate = startDate
        self.totalDistanceMeters = totalDistanceMeters
    }

    @MainActor
    init(record: RideRecord) {
        self.healthKitWorkoutUUID = record.healthKitWorkoutUUID
        self.startDate = record.startDate
        self.totalDistanceMeters = record.totalDistance
    }
}

/// 基于哈希集合 + 起止时间分桶的 O(1) 均摊健康导入去重索引，消除批量导入时的 O(N×M) 全表扫描。
nonisolated struct HealthKitImportDeduplicationIndex: Sendable {
    private let bucketSpanSeconds: TimeInterval
    private var workoutUUIDs: Set<UUID>
    private var timeBuckets: [Int64: [ExistingRideFingerprint]]

    init(
        existingRides: [ExistingRideFingerprint],
        startDateToleranceSeconds: TimeInterval = HealthKitImportDeduplicator.defaultStartDateToleranceSeconds
    ) {
        self.bucketSpanSeconds = max(1.0, startDateToleranceSeconds)
        self.workoutUUIDs = Set()
        self.workoutUUIDs.reserveCapacity(existingRides.count)
        self.timeBuckets = [:]
        self.timeBuckets.reserveCapacity(existingRides.count)
        for fingerprint in existingRides {
            insert(fingerprint)
        }
    }

    mutating func insert(_ fingerprint: ExistingRideFingerprint) {
        if let uuid = fingerprint.healthKitWorkoutUUID {
            workoutUUIDs.insert(uuid)
        }
        let bucket = Self.bucketIndex(for: fingerprint.startDate, span: bucketSpanSeconds)
        timeBuckets[bucket, default: []].append(fingerprint)
    }

    func shouldSkipImport(
        workoutUUID: UUID,
        sourceBundleIdentifier: String?,
        startDate: Date,
        totalDistanceMeters: Double,
        appBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        ignoredWorkoutUUIDs: Set<String> = [],
        startDateToleranceSeconds: TimeInterval = HealthKitImportDeduplicator.defaultStartDateToleranceSeconds
    ) -> Bool {
        if ignoredWorkoutUUIDs.contains(workoutUUID.uuidString.uppercased()) {
            return true
        }
        if let appBundleID = appBundleIdentifier,
           !appBundleID.isEmpty,
           let sourceBundleID = sourceBundleIdentifier,
           sourceBundleID == appBundleID {
            return true
        }
        if workoutUUIDs.contains(workoutUUID) {
            return true
        }

        let safeIncomingDistance = totalDistanceMeters.isFinite ? max(0, totalDistanceMeters) : 0
        let centerBucket = Self.bucketIndex(for: startDate, span: bucketSpanSeconds)
        let bucketRadius = max(1, Int64(ceil(max(0, startDateToleranceSeconds) / bucketSpanSeconds)))

        for bucket in (centerBucket - bucketRadius)...(centerBucket + bucketRadius) {
            guard let candidates = timeBuckets[bucket] else { continue }
            for existing in candidates {
                if HealthKitImportDeduplicator.matchesApproximateRide(
                    existing: existing,
                    startDate: startDate,
                    safeIncomingDistance: safeIncomingDistance,
                    startDateToleranceSeconds: startDateToleranceSeconds
                ) {
                    return true
                }
            }
        }
        return false
    }

    private static func bucketIndex(for date: Date, span: TimeInterval) -> Int64 {
        let ts = date.timeIntervalSince1970
        guard ts.isFinite else { return 0 }
        return Int64(floor(ts / span))
    }
}

/// 三重防重过滤器：
/// 1. 跳过本应用自己写入 HealthKit 的训练；
/// 2. 跳过本地已存在相同 `healthKitWorkoutUUID` 的记录；
/// 3. 跳过与本地已有记录 `startDate` 相差 `<= 30 秒` 且里程误差在合理范围内的近似记录。
nonisolated enum HealthKitImportDeduplicator: Sendable {
    static let defaultStartDateToleranceSeconds: TimeInterval = 30.0

    static func matchesApproximateRide(
        existing: ExistingRideFingerprint,
        startDate: Date,
        safeIncomingDistance: Double,
        startDateToleranceSeconds: TimeInterval = defaultStartDateToleranceSeconds
    ) -> Bool {
        let timeDiff = abs(existing.startDate.timeIntervalSince(startDate))
        guard timeDiff <= startDateToleranceSeconds else { return false }

        let safeExistingDistance = existing.totalDistanceMeters.isFinite ? max(0, existing.totalDistanceMeters) : 0
        let maxDistance = max(safeExistingDistance, safeIncomingDistance)
        let allowedDistanceDelta = maxDistance < 500.0 ? 100.0 : max(150.0, maxDistance * 0.05)

        return abs(safeExistingDistance - safeIncomingDistance) <= allowedDistanceDelta
    }

    static func shouldSkipImport(
        workoutUUID: UUID,
        sourceBundleIdentifier: String?,
        startDate: Date,
        totalDistanceMeters: Double,
        appBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        existingRides: [ExistingRideFingerprint],
        ignoredWorkoutUUIDs: Set<String> = [],
        startDateToleranceSeconds: TimeInterval = defaultStartDateToleranceSeconds
    ) -> Bool {
        let index = HealthKitImportDeduplicationIndex(
            existingRides: existingRides,
            startDateToleranceSeconds: startDateToleranceSeconds
        )
        return index.shouldSkipImport(
            workoutUUID: workoutUUID,
            sourceBundleIdentifier: sourceBundleIdentifier,
            startDate: startDate,
            totalDistanceMeters: totalDistanceMeters,
            appBundleIdentifier: appBundleIdentifier,
            ignoredWorkoutUUIDs: ignoredWorkoutUUIDs,
            startDateToleranceSeconds: startDateToleranceSeconds
        )
    }
}

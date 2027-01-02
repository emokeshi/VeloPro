//
//  HealthKitWorkoutService.swift
//  VeloPro
//

import CoreLocation
import Foundation
import HealthKit
import OSLog
import Synchronization

/// HealthKit 读写授权类型清单。
nonisolated enum HealthKitAuthorizationTypes: Sendable {
    /// 需要请求的读取权限：体能训练、体能训练路线、心率、静息心率、体能训练后 1 分钟心率恢复、活跃千卡、骑行距离、骑行踏频，以及可选的体重与出生日期。
    static func readTypes(includeBodyMass: Bool = true) -> Set<HKObjectType> {
        var types: Set<HKObjectType> = [
            HKWorkoutType.workoutType(),
            HKSeriesType.workoutRoute(),
            HKQuantityType(.heartRate),
            HKQuantityType(.restingHeartRate),
            HKQuantityType(.heartRateRecoveryOneMinute),
            HKQuantityType(.activeEnergyBurned),
            HKQuantityType(.distanceCycling),
            HKQuantityType(.cyclingCadence),
        ]
        if includeBodyMass {
            types.insert(HKQuantityType(.bodyMass))
            types.insert(HKCharacteristicType(.dateOfBirth))
        }
        return types
    }

    /// 需要请求的写入权限：体能训练、体能训练路线、活跃千卡、骑行距离、骑行踏频。
    static var shareTypes: Set<HKSampleType> {
        [
            HKWorkoutType.workoutType(),
            HKSeriesType.workoutRoute(),
            HKQuantityType(.activeEnergyBurned),
            HKQuantityType(.distanceCycling),
            HKQuantityType(.cyclingCadence),
        ]
    }
}

/// 将骑行轨迹 `[TrackPoint]` 中的有效踏频转换为可写入 Apple 健康的 `HKQuantitySample(.cyclingCadence)`（纯逻辑可单测）。
nonisolated enum WorkoutCadenceSampleConverter: Sendable {
    static let cadenceType = HKQuantityType(.cyclingCadence)
    static let rpmUnit = HKUnit.count().unitDivided(by: .minute())
    static let defaultBatchSize: Int = 500

    /// 过滤有效踏频（`0...PhysiologyBounds.maxValidCadenceRPM`）、按时间升序去重并生成 `HKQuantitySample` 序列。
    static func makeSamples(
        from trackPoints: [TrackPoint],
        startDate: Date? = nil,
        endDate: Date? = nil
    ) -> [HKQuantitySample] {
        guard !trackPoints.isEmpty else { return [] }
        if let startDate, let endDate, endDate < startDate {
            return []
        }

        let orderedPoints: [TrackPoint] = {
            guard trackPoints.count >= 2 else { return trackPoints }
            for idx in 1..<trackPoints.count where trackPoints[idx].timestamp < trackPoints[idx - 1].timestamp {
                return trackPoints.sorted { $0.timestamp < $1.timestamp }
            }
            return trackPoints
        }()

        let maxRPM = PhysiologyBounds.maxValidCadenceRPM
        var deduped: [(timestamp: Date, rpm: Int)] = []
        deduped.reserveCapacity(orderedPoints.count)

        for point in orderedPoints {
            guard let rpm = point.cadence,
                  rpm >= 0,
                  rpm <= maxRPM else {
                continue
            }
            let ts = point.timestamp
            if let startDate, ts < startDate { continue }
            if let endDate, ts > endDate { continue }

            if let last = deduped.last, abs(ts.timeIntervalSince(last.timestamp)) <= 1e-6 {
                deduped[deduped.count - 1] = (ts, rpm)
            } else {
                deduped.append((ts, rpm))
            }
        }

        return deduped.map { item in
            HKQuantitySample(
                type: cadenceType,
                quantity: HKQuantity(unit: rpmUnit, doubleValue: Double(item.rpm)),
                start: item.timestamp,
                end: item.timestamp
            )
        }
    }

    static func chunk(
        _ samples: [HKQuantitySample],
        batchSize: Int = defaultBatchSize
    ) -> [[HKQuantitySample]] {
        guard !samples.isEmpty else { return [] }
        let safeSize = max(1, batchSize)
        var batches: [[HKQuantitySample]] = []
        batches.reserveCapacity((samples.count + safeSize - 1) / safeSize)
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + safeSize)
            batches.append(Array(samples[start..<end]))
            start = end
        }
        return batches
    }
}

/// 从 Apple 健康读取的身体基础数据快照（缺失或未授权时各项均为 `nil`，静默回退默认值）。
nonisolated struct HealthKitBodyProfile: Sendable, Equatable {
    static let empty = HealthKitBodyProfile(bodyMassKg: nil, ageYears: nil, restingHeartRate: nil)

    let bodyMassKg: Double?
    let ageYears: Int?
    let restingHeartRate: Int?

    init(
        bodyMassKg: Double?,
        ageYears: Int?,
        restingHeartRate: Int? = nil
    ) {
        self.bodyMassKg = bodyMassKg
        self.ageYears = ageYears
        self.restingHeartRate = restingHeartRate
    }

    /// 通过 Tanaka 公式 `208 - 0.7 * 年龄` 自动推算最大心率（限定合理范围 `PhysiologyBounds.validMaxHeartRateRange`，即 100...230 bpm）。
    var estimatedMaxHeartRate: Int? {
        guard let ageYears, (5...110).contains(ageYears) else { return nil }
        let tanaka = Int((208.0 - 0.7 * Double(ageYears)).rounded())
        return min(
            max(tanaka, PhysiologyBounds.validMaxHeartRateRange.lowerBound),
            PhysiologyBounds.validMaxHeartRateRange.upperBound
        )
    }

    /// 从最近多条静息心率样本中过滤异常离群值（严格限定生理静息范围 `38...85 bpm`），
    /// 样本充足（>= 4 条）时取下半四分位（25th percentile）以过滤白天活动偏高读数，不足 4 条时取中位数，
    /// 防止异常偏高读数抬高 Karvonen HRR 基准导致 Z1 区间吞没中高强度骑行。
    static func sanitizedRestingHeartRate(from rawSamples: [Double]) -> Int? {
        let minHR = Double(HeartRateBaselineCalibrator.minValidRestingHeartRate)
        let maxHR = Double(HeartRateBaselineCalibrator.maxValidRestingHeartRate)
        let valid = rawSamples
            .filter { $0.isFinite && (minHR...maxHR).contains($0) }
            .sorted()
        guard !valid.isEmpty else { return nil }
        if valid.count >= 4 {
            let position = 0.25 * Double(valid.count - 1)
            let lowerIndex = Int(floor(position))
            let upperIndex = min(valid.count - 1, lowerIndex + 1)
            let fraction = position - Double(lowerIndex)
            let quartile = valid[lowerIndex] + (valid[upperIndex] - valid[lowerIndex]) * fraction
            return Int(quartile.rounded())
        }
        let mid = valid.count / 2
        let median: Double
        if valid.count.isMultiple(of: 2) {
            median = (valid[mid - 1] + valid[mid]) * 0.5
        } else {
            median = valid[mid]
        }
        return Int(median.rounded())
    }

    /// 根据出生日期组件计算当前周岁。
    static func age(
        from dateOfBirthComponents: DateComponents?,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> Int? {
        guard let dateOfBirthComponents,
              let birthDate = calendar.date(from: dateOfBirthComponents) else {
            return nil
        }
        let years = calendar.dateComponents([.year], from: birthDate, to: referenceDate).year
        guard let years, (5...110).contains(years) else { return nil }
        return years
    }
}

/// 待命态心率 HealthKit 权限与签名能力自检状态（纯逻辑可单测）：
/// 结合 `isHealthDataAvailable`、`statusForAuthorizationRequest(toShare:read:)`（捕获未授权与侧载剥离 HealthKit entitlement）
/// 及 `authorizationStatus(for: workoutType()) == .sharingDenied` 做真实可用性判定，不依赖无法反映读权限的 `authorizationStatus(for: heartRateType)`。
nonisolated enum HeartRateAccessCheckState: Sendable, Equatable {
    case authorized
    case needsAuthorizationRequest
    case denied
    case missingEntitlement
    case unavailable

    /// 仅在权限缺失、被拒绝或签名缺能力时于待命态展示；健康/已授权时完全隐藏。
    var shouldShowStandbyPill: Bool {
        self != .authorized
    }

    /// 是否可直接唤起系统健康授权弹窗（否则跳转 iOS 应用设置页）。
    var prefersDirectAuthorizationRequest: Bool {
        self == .needsAuthorizationRequest
    }

    /// 待命态极简单行提示文案（已授权返回 `nil`）。
    var standbyPillText: String? {
        switch self {
        case .authorized:
            return nil
        case .needsAuthorizationRequest:
            return "未获取心率权限 · 点此开启"
        case .denied, .missingEntitlement, .unavailable:
            return "心率权限不可用 · 查看设置"
        }
    }

    /// 纯逻辑状态映射函数（供 `HealthKitWorkoutService` 与单元测试共用唯一数据源）。
    static func resolve(
        isHealthDataAvailable: Bool,
        requestStatusResult: Result<HKAuthorizationRequestStatus, Error>,
        workoutAuthorizationStatus: HKAuthorizationStatus
    ) -> HeartRateAccessCheckState {
        guard isHealthDataAvailable else {
            return .unavailable
        }

        switch requestStatusResult {
        case .failure(let error):
            if HealthKitAuthorizationOutcome.isMissingEntitlementError(error) {
                return .missingEntitlement
            }
            if let hkError = error as? HKError, hkError.code == .errorHealthDataUnavailable {
                return .unavailable
            }
            return workoutAuthorizationStatus == .sharingDenied ? .denied : .unavailable

        case .success(let requestStatus):
            if workoutAuthorizationStatus == .sharingDenied {
                return .denied
            }
            switch requestStatus {
            case .shouldRequest:
                return .needsAuthorizationRequest
            case .unnecessary:
                return .authorized
            case .unknown:
                return workoutAuthorizationStatus == .sharingAuthorized
                    ? .authorized
                    : .needsAuthorizationRequest
            @unknown default:
                return workoutAuthorizationStatus == .sharingAuthorized
                    ? .authorized
                    : .needsAuthorizationRequest
            }
        }
    }
}

/// HealthKit 授权请求结果分类（区分已授权、签名缺能力、用户已拒绝需去设置、设备不支持与系统失败）。
nonisolated enum HealthKitAuthorizationOutcome: Sendable, Equatable {
    case authorized
    case missingEntitlement
    case deniedOrNeedsSettings
    case unavailable
    case failed(String)

    static func isMissingEntitlementError(_ error: Error) -> Bool {
        let description = error.localizedDescription.lowercased()
        if description.contains("entitlement") || description.contains("com.apple.developer.healthkit") {
            return true
        }
        let nsError = error as NSError
        if let reason = nsError.localizedFailureReason?.lowercased(),
           reason.contains("entitlement") || reason.contains("com.apple.developer.healthkit") {
            return true
        }
        return false
    }
}

/// HealthKit 体能训练服务错误类型。
nonisolated enum HealthKitWorkoutError: Error, Sendable, Equatable {
    case healthDataUnavailable
    case authorizationDenied
    case sessionNotActive
    case workoutSaveFailed(String)
    case routeSaveFailed(String)
}

/// HealthKit 降级原因（设备不支持、未授权或会话启动失败）。
nonisolated enum HealthKitDegradationReason: Sendable, Equatable {
    case healthDataUnavailable
    case authorizationDenied
    case sessionStartFailed(String)

    var userReadableMessage: String {
        switch self {
        case .healthDataUnavailable:
            "当前设备不支持健康数据"
        case .authorizationDenied:
            "未开启健康写入权限"
        case .sessionStartFailed(let detail):
            detail.isEmpty ? "健康体能会话启动失败" : detail
        }
    }
}

/// HealthKit 体能训练会话运行状态。
nonisolated enum HealthKitWorkoutSessionState: Sendable, Equatable {
    case idle
    case running
    case paused
    case degraded(HealthKitDegradationReason)
}

// MARK: - 1. 僵尸会话清理与启动失败自愈重试协调器（纯逻辑可单测）

/// 负责在启动新体能会话前清理残留会话，并在首次启动失败时自动等待 `retryDelay` 后重试一次。
nonisolated enum HealthKitSessionStartupCoordinator: Sendable {
    struct Outcome<Resource>: Sendable where Resource: Sendable {
        let resource: Resource?
        let status: HeartRateSessionStatus
        let attempts: Int
        let lastErrorDescription: String?
    }

    static func startWithRetry<Resource: Sendable>(
        retryDelay: Duration = .seconds(1),
        maxAttempts: Int = 2,
        isStillCurrent: @Sendable () async -> Bool = { true },
        cleanupBeforeAttempt: @Sendable () async -> Void,
        attemptStart: @Sendable (Int) async throws -> Resource
    ) async -> Outcome<Resource> {
        await startWithRetry(
            retryDelay: retryDelay,
            maxAttempts: maxAttempts,
            isStillCurrent: isStillCurrent,
            cleanupBeforeAttempt: { _, _ in
                await cleanupBeforeAttempt()
            },
            attemptStart: attemptStart
        )
    }

    static func startWithRetry<Resource: Sendable>(
        retryDelay: Duration = .seconds(1),
        maxAttempts: Int = 2,
        isStillCurrent: @Sendable () async -> Bool = { true },
        cleanupBeforeAttempt: @Sendable (_ attempt: Int, _ isFailureCleanup: Bool) async -> Void,
        attemptStart: @Sendable (Int) async throws -> Resource
    ) async -> Outcome<Resource> {
        let safeMaxAttempts = max(1, maxAttempts)
        var lastError: String?

        for attempt in 1...safeMaxAttempts {
            guard await isStillCurrent() else {
                return Outcome(
                    resource: nil,
                    status: .idle,
                    attempts: attempt - 1,
                    lastErrorDescription: lastError
                )
            }

            await cleanupBeforeAttempt(attempt, false)

            guard await isStillCurrent() else {
                return Outcome(
                    resource: nil,
                    status: .idle,
                    attempts: attempt - 1,
                    lastErrorDescription: lastError
                )
            }

            do {
                let resource = try await attemptStart(attempt)
                return Outcome(
                    resource: resource,
                    status: .active,
                    attempts: attempt,
                    lastErrorDescription: nil
                )
            } catch {
                lastError = error.localizedDescription
                guard await isStillCurrent() else {
                    return Outcome(
                        resource: nil,
                        status: .idle,
                        attempts: attempt,
                        lastErrorDescription: lastError
                    )
                }
                await cleanupBeforeAttempt(attempt, true)

                if attempt < safeMaxAttempts {
                    try? await Task.sleep(for: retryDelay)
                }
            }
        }

        let reason = lastError?.isEmpty == false ? (lastError ?? "体能会话启动失败") : "体能会话启动失败"
        return Outcome(
            resource: nil,
            status: .unavailable(reason),
            attempts: safeMaxAttempts,
            lastErrorDescription: reason
        )
    }
}

// MARK: - 2. 双通道实时心率去重合并器（HKLiveWorkoutBuilder + HKAnchoredObjectQuery）

/// 统一消费来自 `HKLiveWorkoutBuilder` 与 `HKAnchoredObjectQuery` 的实时心率采样，
/// 基于采样 `UUID` + 时间戳单调性 + 跨通道微偏移合并实现严格去重，防止双通道重复投喂或重启查询重放。
nonisolated struct HeartRateDualChannelDeduplicator: Sendable {
    enum Channel: Sendable, Equatable {
        case liveWorkoutBuilder
        case anchoredObjectQuery
    }

    static let minValidBPM: Double = PhysiologyBounds.validHeartRateSampleDoubleRange.lowerBound
    static let maxValidBPM: Double = PhysiologyBounds.validHeartRateSampleDoubleRange.upperBound
    static let defaultMaxTrackedUUIDs: Int = 2048
    static let defaultCrossChannelCoalesceWindow: TimeInterval = 0.5

    private let minimumSampleDate: Date
    private let maxTrackedUUIDs: Int
    private let crossChannelCoalesceWindow: TimeInterval

    private var seenUUIDSet: Set<UUID> = []
    private var seenUUIDQueue: [UUID] = []
    private(set) var lastEmittedTimestamp: Date?
    private(set) var lastEmittedBPM: Int?
    private(set) var lastEmittedChannel: Channel?

    init(
        sessionStartDate: Date,
        startToleranceSeconds: TimeInterval = 5.0,
        maxTrackedUUIDs: Int = defaultMaxTrackedUUIDs,
        crossChannelCoalesceWindow: TimeInterval = defaultCrossChannelCoalesceWindow
    ) {
        self.minimumSampleDate = sessionStartDate.addingTimeInterval(-max(0, startToleranceSeconds))
        self.maxTrackedUUIDs = max(64, maxTrackedUUIDs)
        self.crossChannelCoalesceWindow = max(0, crossChannelCoalesceWindow)
    }

    /// 评估并接收一条实时心率样本；若命中 UUID 重复、时间戳倒退/重复、跨通道同拍回波、用户手录或越界值则返回 `nil`。
    mutating func accept(
        uuid: UUID? = nil,
        bpm: Double,
        timestamp: Date,
        channel: Channel,
        wasUserEntered: Bool = false
    ) -> WorkoutMetricsSample? {
        guard !wasUserEntered,
              bpm.isFinite,
              bpm >= Self.minValidBPM,
              bpm <= Self.maxValidBPM,
              timestamp >= minimumSampleDate else {
            return nil
        }

        if let uuid, seenUUIDSet.contains(uuid) {
            return nil
        }

        let roundedBPM = Int(bpm.rounded())
        guard roundedBPM > 0 else { return nil }

        if let lastTS = lastEmittedTimestamp {
            let dt = timestamp.timeIntervalSince(lastTS)
            if dt <= 0 {
                if let uuid { rememberUUID(uuid) }
                return nil
            }
            // 跨通道同一拍微小时间戳偏移（例如 builder 区间末与 query 样本时间相差 <= 0.5s 且 BPM 相同）去重
            if let lastChannel = lastEmittedChannel,
               lastChannel != channel,
               dt <= crossChannelCoalesceWindow,
               lastEmittedBPM == roundedBPM {
                if let uuid { rememberUUID(uuid) }
                return nil
            }
        }

        if let uuid {
            rememberUUID(uuid)
        }
        lastEmittedTimestamp = timestamp
        lastEmittedBPM = roundedBPM
        lastEmittedChannel = channel

        return WorkoutMetricsSample(
            timestamp: timestamp,
            heartRate: roundedBPM,
            activeCalories: nil
        )
    }

    func hasSeen(uuid: UUID) -> Bool {
        seenUUIDSet.contains(uuid)
    }

    private mutating func rememberUUID(_ uuid: UUID) {
        guard seenUUIDSet.insert(uuid).inserted else { return }
        seenUUIDQueue.append(uuid)
        if seenUUIDQueue.count > maxTrackedUUIDs {
            let evicted = seenUUIDQueue.removeFirst()
            seenUUIDSet.remove(evicted)
        }
    }
}

// MARK: - 3. 骑行途中断流自检看门狗 & 结算前终极补捞器（纯逻辑可单测）

/// 骑行中实时心率断流/无信号看门狗：
/// 处于 `.riding` 状态累计达到 15 秒仍未收到任何心率样本（或距上次有效心率超过 15 秒）时，触发一次后台静默轻量数据源刷新唤醒。
nonisolated struct HeartRateStallWatchdog: Sendable, Equatable {
    static let defaultStallThresholdSeconds: TimeInterval = 15.0
    static let defaultCooldownSeconds: TimeInterval = 60.0

    let stallThresholdSeconds: TimeInterval
    let cooldownSeconds: TimeInterval

    private(set) var ridingDurationWithoutSignal: TimeInterval = 0
    private(set) var hasTriggeredForCurrentStall: Bool = false
    private(set) var lastWakeupDate: Date?
    private(set) var wakeupAttemptCount: Int = 0

    init(
        stallThresholdSeconds: TimeInterval = defaultStallThresholdSeconds,
        cooldownSeconds: TimeInterval = defaultCooldownSeconds
    ) {
        self.stallThresholdSeconds = max(5.0, stallThresholdSeconds)
        self.cooldownSeconds = max(self.stallThresholdSeconds, cooldownSeconds)
    }

    mutating func reset() {
        ridingDurationWithoutSignal = 0
        hasTriggeredForCurrentStall = false
        lastWakeupDate = nil
        wakeupAttemptCount = 0
    }

    mutating func recordHeartRateReceived() {
        ridingDurationWithoutSignal = 0
        hasTriggeredForCurrentStall = false
    }

    /// 在逐秒心跳时评估是否需要执行一次轻量唤醒刷新。
    mutating func evaluate(
        rideState: RideState,
        dt: TimeInterval,
        now: Date,
        lastHeartRateTimestamp: Date?
    ) -> Bool {
        guard rideState == .riding, dt.isFinite, dt > 0 else {
            return false
        }

        if let lastTS = lastHeartRateTimestamp {
            let gap = now.timeIntervalSince(lastTS)
            if gap < stallThresholdSeconds {
                ridingDurationWithoutSignal = 0
                hasTriggeredForCurrentStall = false
                return false
            }
            ridingDurationWithoutSignal += dt
        } else {
            ridingDurationWithoutSignal += dt
        }

        guard ridingDurationWithoutSignal >= stallThresholdSeconds,
              !hasTriggeredForCurrentStall else {
            return false
        }

        if let lastWakeupDate,
           now.timeIntervalSince(lastWakeupDate) < cooldownSeconds {
            return false
        }

        hasTriggeredForCurrentStall = true
        lastWakeupDate = now
        wakeupAttemptCount += 1
        return true
    }
}

/// 结算前终极心率补捞结果。
nonisolated struct RideHeartRateBackfillResult: Sendable, Equatable {
    let trackPoints: [TrackPoint]
    let averageHeartRate: Int?
    let maxHeartRate: Int?
    let zoneSeconds: [String: TimeInterval]
    let filledTrackPointCount: Int
    let didBackfill: Bool
}

/// 结算前 0 心率终极补捞纯逻辑处理器：
/// 当实时通道全程未采集到心率时，基于 Apple 健康中 `[startDate, endDate]` 时段已写入的心率样本，
/// 自动去毛刺、按时间线性对齐补全 `TrackPoint.heartRate` 并重算均心率、最大心率与 Karvonen HRR 五区间。
nonisolated enum RideHeartRateBackfillProcessor: Sendable {
    static let defaultEdgeWindowSeconds: TimeInterval = 20.0
    static let defaultMaxBridgeGapSeconds: TimeInterval = 360.0
    static let movingSegmentGapThresholdSeconds: TimeInterval = 15.0

    /// 判定本次骑行是否处于“实时采集全程 0 心率”需要终极补捞的状态。
    static func needsBackfill(
        averageHeartRate: Int?,
        maxHeartRate: Int?,
        trackPoints: [TrackPoint]
    ) -> Bool {
        if let avg = averageHeartRate, avg > 0 { return false }
        if let maxHR = maxHeartRate, maxHR > 0 { return false }
        return !trackPoints.contains { ($0.heartRate ?? 0) > 0 }
    }

    /// 用 Apple 健康查询到的原始心率样本回填轨迹点心率与全部统计指标。
    static func applyBackfill(
        trackPoints: [TrackPoint],
        rawSamples: [HeartRateRawSample],
        startDate: Date,
        endDate: Date,
        settings: RideSettings,
        edgeWindowSeconds: TimeInterval = defaultEdgeWindowSeconds,
        maxBridgeGapSeconds: TimeInterval = defaultMaxBridgeGapSeconds
    ) -> RideHeartRateBackfillResult {
        let safeEnd = max(startDate, endDate)
        let windowStart = startDate.addingTimeInterval(-30.0)
        let windowEnd = safeEnd.addingTimeInterval(30.0)

        // 1. 按 UUID 去重、过滤有效心率范围与窗口并按时间升序排序
        var seenUUIDs: Set<UUID> = []
        var filtered: [(timestamp: Date, bpm: Double)] = []
        filtered.reserveCapacity(rawSamples.count)

        for sample in rawSamples where seenUUIDs.insert(sample.uuid).inserted {
            guard sample.bpm.isFinite,
                  sample.bpm >= HeartRateDualChannelDeduplicator.minValidBPM,
                  sample.bpm <= HeartRateDualChannelDeduplicator.maxValidBPM,
                  sample.timestamp >= windowStart,
                  sample.timestamp <= windowEnd else {
                continue
            }
            filtered.append((timestamp: sample.timestamp, bpm: sample.bpm))
        }

        guard !filtered.isEmpty else {
            return RideHeartRateBackfillResult(
                trackPoints: trackPoints,
                averageHeartRate: nil,
                maxHeartRate: nil,
                zoneSeconds: HeartRateZone.zeroRawDistribution,
                filledTrackPointCount: 0,
                didBackfill: false
            )
        }

        filtered.sort { $0.timestamp < $1.timestamp }

        // 2. 合并同时间戳样本并清洗孤立光学单点毛刺
        var merged: [(timestamp: Date, bpm: Double)] = []
        merged.reserveCapacity(filtered.count)
        var idx = 0
        while idx < filtered.count {
            let ts = filtered[idx].timestamp
            var bpmSum = filtered[idx].bpm
            var count = 1.0
            var next = idx + 1
            while next < filtered.count && abs(filtered[next].timestamp.timeIntervalSince(ts)) <= 1e-6 {
                bpmSum += filtered[next].bpm
                count += 1.0
                next += 1
            }
            merged.append((timestamp: ts, bpm: bpmSum / count))
            idx = next
        }

        let cleanedSamples = HeartRateMetricsProcessor.despikeSamples(merged)

        // 3. 按时间对齐并回填每个 TrackPoint 的心率（区间内线性插值，首尾/超长断流仅在 ±20s 内匹配）
        var filledPoints: [TrackPoint] = []
        filledPoints.reserveCapacity(trackPoints.count)
        var cursor = 0
        var filledCount = 0

        for point in trackPoints {
            let matchedHR = matchedHeartRate(
                at: point.timestamp,
                in: cleanedSamples,
                cursor: &cursor,
                edgeWindowSeconds: edgeWindowSeconds,
                maxBridgeGapSeconds: maxBridgeGapSeconds
            )
            if matchedHR != nil {
                filledCount += 1
            }
            filledPoints.append(point.updating(heartRate: matchedHR))
        }

        // 4. 基于实际轨迹移动段计算统计指标（均心率、最大心率、Karvonen HRR Z1~Z5 区间）
        let activeIntervals = deriveActiveIntervals(
            from: filledPoints,
            fallbackStart: startDate,
            fallbackEnd: safeEnd
        )
        let hrSnapshot = HeartRateMetricsProcessor.computeImportedMetrics(
            samples: cleanedSamples,
            activeIntervals: activeIntervals,
            workoutStart: startDate,
            workoutEnd: safeEnd,
            settings: settings,
            maxBridgeGapSeconds: maxBridgeGapSeconds
        )

        let resolvedAverageHR = hrSnapshot.averageHeartRate
        let resolvedMaxHR: Int? = if let maxHR = hrSnapshot.maxHeartRate, let avgHR = resolvedAverageHR {
            max(maxHR, avgHR)
        } else {
            hrSnapshot.maxHeartRate ?? resolvedAverageHR
        }
        let resolvedZones = HeartRateZoneAnalyzer.resolveZoneSeconds(
            persisted: hrSnapshot.rawZoneSeconds,
            trackPoints: filledPoints,
            settings: settings
        )

        let didBackfill = resolvedAverageHR != nil || resolvedMaxHR != nil || filledCount > 0
        return RideHeartRateBackfillResult(
            trackPoints: filledPoints,
            averageHeartRate: resolvedAverageHR,
            maxHeartRate: resolvedMaxHR,
            zoneSeconds: resolvedZones,
            filledTrackPointCount: filledCount,
            didBackfill: didBackfill
        )
    }

    private static func deriveActiveIntervals(
        from trackPoints: [TrackPoint],
        fallbackStart: Date,
        fallbackEnd: Date
    ) -> [DateInterval] {
        guard trackPoints.count >= 2 else {
            guard fallbackEnd > fallbackStart else { return [] }
            return [DateInterval(start: fallbackStart, end: fallbackEnd)]
        }

        var intervals: [DateInterval] = []
        var segmentStart = trackPoints[0].timestamp
        var segmentEnd = trackPoints[0].timestamp

        for index in 1..<trackPoints.count {
            let prev = trackPoints[index - 1].timestamp
            let curr = trackPoints[index].timestamp
            let dt = curr.timeIntervalSince(prev)
            if dt > 0 && dt <= movingSegmentGapThresholdSeconds {
                segmentEnd = curr
            } else {
                if segmentEnd > segmentStart {
                    intervals.append(DateInterval(start: segmentStart, end: segmentEnd))
                }
                segmentStart = curr
                segmentEnd = curr
            }
        }
        if segmentEnd > segmentStart {
            intervals.append(DateInterval(start: segmentStart, end: segmentEnd))
        }

        if intervals.isEmpty, fallbackEnd > fallbackStart {
            return [DateInterval(start: fallbackStart, end: fallbackEnd)]
        }
        return intervals
    }

    private static func matchedHeartRate(
        at targetDate: Date,
        in samples: [(timestamp: Date, bpm: Double)],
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
}

/// 协议便捷扩展：直接接收 `[TrackPoint]` 完成过滤转换并保存锻炼与路线。
nonisolated extension HeartRateWorkoutServiceProtocol {
    func finishAndSave(
        endDate: Date = Date(),
        trackPoints: [TrackPoint]
    ) async throws -> UUID? {
        let routeLocations = WorkoutRouteBatchConverter.makeLocations(from: trackPoints)
        return try await finishWorkout(endDate: endDate, routeLocations: routeLocations)
    }

    func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        trackPoints: [TrackPoint]
    ) async throws -> UUID? {
        let routeLocations = WorkoutRouteBatchConverter.makeLocations(from: trackPoints)
        return try await saveRecoveredWorkout(
            startDate: startDate,
            endDate: endDate,
            totalDistanceMeters: totalDistanceMeters,
            activeCaloriesKcal: activeCaloriesKcal,
            routeLocations: routeLocations
        )
    }
}

// MARK: - HealthKit 体能训练与无感秒连心率服务

/// 基于 iOS 26/27 原生 `HKWorkoutSession` 与 `HKLiveWorkoutBuilder` 的室外骑行体能训练服务。
/// 具备三重无感高可靠保障：
/// 1. 启动静默预热与骑行结束异步清理系统遗留僵尸会话，点击“开始”零等待启动，异常失败时延迟 1 秒自动重连自愈；
/// 2. `HKLiveWorkoutBuilder` + `startDate - 5s` 实时 `HKAnchoredObjectQuery` 双通道并行挂载与 UUID/时间戳严格去重；
/// 3. 骑行中 15 秒后台静默断流自愈唤醒数据源 + 结算前 0 心率终极补捞。
actor HealthKitWorkoutService: HeartRateWorkoutServiceProtocol, PostWorkoutHeartRateFetching {
    static let shared = HealthKitWorkoutService()
    /// 双通道 `HKAnchoredObjectQuery` 提前回溯窗口（秒），加速首条实时心率到达。
    static let anchoredQueryPreWindowSeconds: TimeInterval = 5.0
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "HealthKitWorkout")

    private let availabilityCheck: @Sendable () -> Bool
    private let authorizationStatusOverride: (@Sendable (HKObjectType) -> HKAuthorizationStatus)?
    private let requestStatusCheckOverride: (@Sendable () async throws -> HKAuthorizationRequestStatus)?
    private let includeBodyMassRead: Bool
    private let routeConfiguration: WorkoutRouteBatchConfiguration
    private let startupRetryDelay: Duration

    private nonisolated struct AnchoredHeartRateQueryState: @unchecked Sendable {
        var sessionID: UUID?
        var anchor: HKQueryAnchor?
    }

    private var healthStore: HKHealthStore?
    private var activeSession: HKWorkoutSession?
    private var activeBuilder: HKLiveWorkoutBuilder?
    private var activeDataSource: HKLiveWorkoutDataSource?
    private var activeDelegateBridge: HealthKitSessionDelegateBridge?
    private var activeStreamContinuation: AsyncStream<WorkoutMetricsSample>.Continuation?
    private var activeHeartRateAnchoredQuery: HKAnchoredObjectQuery?
    private nonisolated let heartRateAnchorStorage = Mutex<AnchoredHeartRateQueryState>(AnchoredHeartRateQueryState())
    private var activeSessionID: UUID?
    private var activeStartDate: Date?
    private var startupGeneration: UInt64 = 0

    private(set) var sessionState: HealthKitWorkoutSessionState = .idle
    private(set) var heartRateSessionStatus: HeartRateSessionStatus = .idle
    private(set) var lastSessionErrorDescription: String?

    /// 当前设备是否支持 HealthKit。
    nonisolated var isHealthDataAvailable: Bool {
        availabilityCheck()
    }

    init(
        includeBodyMassRead: Bool = true,
        routeConfiguration: WorkoutRouteBatchConfiguration = .default,
        availabilityCheck: @escaping @Sendable () -> Bool = { HKHealthStore.isHealthDataAvailable() },
        authorizationStatusOverride: (@Sendable (HKObjectType) -> HKAuthorizationStatus)? = nil,
        requestStatusCheckOverride: (@Sendable () async throws -> HKAuthorizationRequestStatus)? = nil,
        startupRetryDelay: Duration = .seconds(1)
    ) {
        self.includeBodyMassRead = includeBodyMassRead
        self.routeConfiguration = routeConfiguration
        self.availabilityCheck = availabilityCheck
        self.authorizationStatusOverride = authorizationStatusOverride
        self.requestStatusCheckOverride = requestStatusCheckOverride
        self.startupRetryDelay = startupRetryDelay
    }

    /// 检查当前是否已具备 HealthKit 体能训练授权（供设置页展示心率传感器就绪态）。
    func isWorkoutAuthorized() -> Bool {
        guard isHealthDataAvailable else { return false }
        return currentAuthorizationStatus(for: HKWorkoutType.workoutType()) == .sharingAuthorized
    }

    /// 待命态静默自检心率 HealthKit 授权与签名能力（同时检测未授权、显式拒绝与侧载缺失 entitlement）。
    func checkHeartRateAccessState() async -> HeartRateAccessCheckState {
        guard isHealthDataAvailable else {
            return .unavailable
        }

        let workoutType = HKWorkoutType.workoutType()
        let workoutStatus = currentAuthorizationStatus(for: workoutType)

        if let requestStatusCheckOverride {
            let result: Result<HKAuthorizationRequestStatus, Error>
            do {
                result = .success(try await requestStatusCheckOverride())
            } catch {
                result = .failure(error)
            }
            return HeartRateAccessCheckState.resolve(
                isHealthDataAvailable: true,
                requestStatusResult: result,
                workoutAuthorizationStatus: workoutStatus
            )
        }

        if authorizationStatusOverride != nil {
            let syntheticRequestStatus: HKAuthorizationRequestStatus = workoutStatus == .notDetermined
                ? .shouldRequest
                : .unnecessary
            return HeartRateAccessCheckState.resolve(
                isHealthDataAvailable: true,
                requestStatusResult: .success(syntheticRequestStatus),
                workoutAuthorizationStatus: workoutStatus
            )
        }

        guard let store = ensureHealthStore() else {
            return .unavailable
        }

        let shareSet: Set<HKSampleType> = [workoutType]
        let readSet: Set<HKObjectType> = [workoutType, HKQuantityType(.heartRate)]
        let requestResult: Result<HKAuthorizationRequestStatus, Error>
        do {
            let status = try await store.statusForAuthorizationRequest(toShare: shareSet, read: readSet)
            requestResult = .success(status)
        } catch {
            requestResult = .failure(error)
        }

        return HeartRateAccessCheckState.resolve(
            isHealthDataAvailable: true,
            requestStatusResult: requestResult,
            workoutAuthorizationStatus: workoutStatus
        )
    }

    /// 返回当前可观测的心率体能会话连接状态。
    func currentHeartRateSessionStatus() async -> HeartRateSessionStatus {
        heartRateSessionStatus
    }

    /// 静默预热并异步清理系统侧遗留僵尸 `HKWorkoutSession`（在 App 启动与骑行结束清理阶段调用，绝不阻塞点击“开始”）。
    func prewarmAndCleanupOrphanedSessions() async {
        guard isHealthDataAvailable,
              authorizationStatusOverride == nil,
              activeSession == nil,
              sessionState == .idle,
              let store = ensureHealthStore() else {
            return
        }
        await recoverAndCleanupOrphanedWorkoutSession(in: store)
    }

    /// 静默从 Apple 健康读取最新体重（`bodyMass`）、出生日期（`dateOfBirth`）与静息心率（`restingHeartRate`），未授权或未填写时安全返回空值。
    func fetchBodyProfile() async -> HealthKitBodyProfile {
        guard isHealthDataAvailable,
              let store = ensureHealthStore() else {
            return .empty
        }

        let dobComponents = try? store.dateOfBirthComponents()
        let ageYears = HealthKitBodyProfile.age(from: dobComponents)

        let bodyMassDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(.bodyMass))],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 1
        )
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        let thirtyDaysAgo = Date().addingTimeInterval(-30.0 * 24.0 * 3600.0)
        let restingHRPredicate = HKQuery.predicateForSamples(
            withStart: thirtyDaysAgo,
            end: nil,
            options: []
        )
        let restingHRDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(.restingHeartRate), predicate: restingHRPredicate)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 14
        )

        async let bodyMassResult = try? bodyMassDescriptor.result(for: store)
        async let recentRestingResult = try? restingHRDescriptor.result(for: store)

        var bodyMassKg: Double?
        if let latestSample = (await bodyMassResult)?.first {
            let rawKg = latestSample.quantity.doubleValue(for: .gramUnit(with: .kilo))
            if rawKg.isFinite, PhysiologyBounds.validRiderWeightKgRange.contains(rawKg) {
                bodyMassKg = (rawKg * 2.0).rounded() / 2.0
            }
        }

        var restingHeartRate: Int?
        if let recentRestingSamples = await recentRestingResult,
           !recentRestingSamples.isEmpty {
            let rawValues = recentRestingSamples.map { $0.quantity.doubleValue(for: bpmUnit) }
            restingHeartRate = HealthKitBodyProfile.sanitizedRestingHeartRate(from: rawValues)
        }
        // 若近 30 天无有效静息心率样本（如近期未夜间佩戴手表），回退拉取近 180 天内最新有效样本，避免永远卡在默认 60 bpm
        if restingHeartRate == nil {
            let halfYearAgo = Date().addingTimeInterval(-180.0 * 24.0 * 3600.0)
            let fallbackPredicate = HKQuery.predicateForSamples(
                withStart: halfYearAgo,
                end: nil,
                options: []
            )
            let fallbackDescriptor = HKSampleQueryDescriptor(
                predicates: [.quantitySample(type: HKQuantityType(.restingHeartRate), predicate: fallbackPredicate)],
                sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
                limit: 14
            )
            if let fallbackSamples = try? await fallbackDescriptor.result(for: store),
               !fallbackSamples.isEmpty {
                let rawValues = fallbackSamples.map { $0.quantity.doubleValue(for: bpmUnit) }
                restingHeartRate = HealthKitBodyProfile.sanitizedRestingHeartRate(from: rawValues)
            }
        }

        return HealthKitBodyProfile(
            bodyMassKg: bodyMassKg,
            ageYears: ageYears,
            restingHeartRate: restingHeartRate
        )
    }

    /// 查询体能训练结束后 `[endDate - 5s, endDate + 180s]` 窗口内的心率样本与官方 `heartRateRecoveryOneMinute` 恢复指标。
    /// 只要存在有效心率样本或官方 1 分钟恢复指标即可构建；若设备不支持 HealthKit、未授权或两者皆无，优雅返回 `nil`。
    func fetchPostWorkoutHeartRateRecovery(endDate: Date) async -> PostWorkoutHeartRateRecovery? {
        guard isHealthDataAvailable,
              let store = ensureHealthStore() else {
            return nil
        }

        let windowStart = endDate.addingTimeInterval(-PostWorkoutHeartRateRecovery.preEndToleranceSeconds)
        let windowEnd = endDate.addingTimeInterval(PostWorkoutHeartRateRecovery.windowDurationSeconds)
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())

        let hrPredicate = HKQuery.predicateForSamples(
            withStart: windowStart,
            end: windowEnd,
            options: []
        )
        let hrDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(.heartRate), predicate: hrPredicate)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .forward)]
        )
        let recoveryPredicate = HKQuery.predicateForSamples(
            withStart: endDate.addingTimeInterval(-30.0),
            end: endDate.addingTimeInterval(300.0),
            options: []
        )
        let recoveryDescriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(.heartRateRecoveryOneMinute), predicate: recoveryPredicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)],
            limit: 4
        )

        async let hrSamplesResult = try? hrDescriptor.result(for: store)
        async let recoverySamplesResult = try? recoveryDescriptor.result(for: store)

        let hrSamples = await hrSamplesResult ?? []
        let rawInputs: [PostWorkoutRawHeartRateInput] = hrSamples.map { sample in
            PostWorkoutRawHeartRateInput(
                uuid: sample.uuid,
                timestamp: sample.endDate,
                bpm: sample.quantity.doubleValue(for: bpmUnit),
                wasUserEntered: (sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool) == true
            )
        }
        let rawSamples = PostWorkoutHeartRateRecovery.sanitizeHealthKitSamples(rawInputs)

        var officialDropBpm: Double?
        if let recoverySamples = await recoverySamplesResult {
            var seenRecoveryUUIDs: Set<UUID> = []
            let cleanRecoverySamples = recoverySamples.filter { sample in
                guard seenRecoveryUUIDs.insert(sample.uuid).inserted else { return false }
                return (sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool) != true
            }
            if let nearest = cleanRecoverySamples.min(by: {
                abs($0.startDate.timeIntervalSince(endDate)) < abs($1.startDate.timeIntervalSince(endDate))
            }) {
                let value = nearest.quantity.doubleValue(for: bpmUnit)
                if value.isFinite, value >= 0 {
                    officialDropBpm = value
                }
            }
        }

        guard !rawSamples.isEmpty || officialDropBpm != nil else {
            return nil
        }

        return PostWorkoutHeartRateRecovery.build(
            endDate: endDate,
            rawSamples: rawSamples,
            officialOneMinuteDropBpm: officialDropBpm
        )
    }

    /// 请求 HealthKit 读写授权并返回结构化结果（不吞错，供设置页与首次启动流程精准分流）。
    func requestAuthorizationOutcome() async -> HealthKitAuthorizationOutcome {
        guard isHealthDataAvailable else {
            return .unavailable
        }

        if let override = authorizationStatusOverride {
            return override(HKWorkoutType.workoutType()) == .sharingAuthorized
                ? .authorized
                : .deniedOrNeedsSettings
        }

        guard let store = ensureHealthStore() else {
            return .unavailable
        }

        let readTypes = HealthKitAuthorizationTypes.readTypes(includeBodyMass: includeBodyMassRead)
        let shareTypes = HealthKitAuthorizationTypes.shareTypes

        do {
            try await store.requestAuthorization(toShare: shareTypes, read: readTypes)
        } catch {
            if HealthKitAuthorizationOutcome.isMissingEntitlementError(error) {
                Self.logger.error("HealthKit authorization failed due to missing entitlement: \(error.localizedDescription, privacy: .public)")
                return .missingEntitlement
            }
            if let hkError = error as? HKError {
                switch hkError.code {
                case .errorHealthDataUnavailable:
                    return .unavailable
                case .errorAuthorizationDenied,
                     .errorAuthorizationNotDetermined:
                    return .deniedOrNeedsSettings
                default:
                    Self.logger.error("HealthKit authorization error: \(hkError.localizedDescription, privacy: .public)")
                    return .failed(hkError.localizedDescription)
                }
            }
            Self.logger.error("HealthKit authorization unexpected error: \(error.localizedDescription, privacy: .public)")
            return .failed(error.localizedDescription)
        }

        return store.authorizationStatus(for: HKWorkoutType.workoutType()) == .sharingAuthorized
            ? .authorized
            : .deniedOrNeedsSettings
    }

    /// 请求 HealthKit 读写授权；设备不支持或用户拒绝时优雅返回 `false`，绝不崩溃。
    func requestAuthorization() async throws -> Bool {
        let outcome = await requestAuthorizationOutcome()
        switch outcome {
        case .authorized:
            return true
        case .unavailable, .deniedOrNeedsSettings:
            return false
        case .missingEntitlement:
            throw HealthKitWorkoutError.authorizationDenied
        case .failed(let message):
            throw HealthKitWorkoutError.workoutSaveFailed(message)
        }
    }

    /// 启动 iPhone 端室外骑行 `HKWorkoutSession` 与 `HKLiveWorkoutBuilder`，并并行挂载 `startDate - 5s` 的 `HKAnchoredObjectQuery` 双通道采集心率。
    /// - 首次启动直接秒启，不在点击“开始”路径上阻塞调用 `recoverActiveWorkoutSession`（僵尸清理已提前至 App 启动与骑行结束后台异步执行）；
    /// - 若首次启动意外受残留会话冲突失败，自动清理系统遗留会话并延迟 1 秒重试一次自愈。
    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
        startupGeneration &+= 1
        let expectedGeneration = startupGeneration

        discardWorkoutInternal()
        lastSessionErrorDescription = nil
        heartRateSessionStatus = .connecting

        guard isHealthDataAvailable else {
            return makeDegradedStream(reason: .healthDataUnavailable)
        }

        var workoutAuthStatus = currentAuthorizationStatus(for: HKWorkoutType.workoutType())
        if workoutAuthStatus == .notDetermined {
            let granted = (try? await requestAuthorization()) ?? false
            guard startupGeneration == expectedGeneration else {
                return makeFinishedEmptyStream()
            }
            if !granted {
                return makeDegradedStream(reason: .authorizationDenied)
            }
            workoutAuthStatus = currentAuthorizationStatus(for: HKWorkoutType.workoutType())
        }

        guard workoutAuthStatus == .sharingAuthorized else {
            return makeDegradedStream(reason: .authorizationDenied)
        }

        guard let store = ensureHealthStore() else {
            return makeDegradedStream(reason: .healthDataUnavailable)
        }

        let (stream, continuation) = AsyncStream.makeStream(of: WorkoutMetricsSample.self)
        let sessionID = UUID()

        // 仅清理流引用，绝不因 UI 订阅取消而意外丢弃正在进行的骑行训练会话
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in
                await self?.clearStreamContinuation(ifSessionMatches: sessionID)
            }
        }

        let outcome = await HealthKitSessionStartupCoordinator.startWithRetry(
            retryDelay: startupRetryDelay,
            maxAttempts: 2,
            isStillCurrent: { [weak self] in
                guard let self else { return false }
                return await self.matchesStartupGeneration(expectedGeneration)
            },
            cleanupBeforeAttempt: { [weak self] attempt, isFailureCleanup in
                guard let self else { return }
                await self.cleanupBeforeWorkoutAttempt(
                    in: store,
                    preserveStream: true,
                    includeOrphanRecovery: isFailureCleanup || attempt > 1
                )
            },
            attemptStart: { [weak self] _ in
                guard let self else {
                    throw HealthKitWorkoutError.sessionNotActive
                }
                try await self.performSingleWorkoutStartAttempt(
                    in: store,
                    startDate: startDate,
                    sessionID: sessionID,
                    continuation: continuation
                )
                return sessionID
            }
        )

        guard startupGeneration == expectedGeneration else {
            continuation.finish()
            return stream
        }

        if outcome.resource != nil {
            sessionState = .running
            heartRateSessionStatus = .active
            lastSessionErrorDescription = nil
            return stream
        }

        let failureDescription = outcome.lastErrorDescription ?? "体能会话启动失败"
        lastSessionErrorDescription = failureDescription
        discardWorkoutInternal()
        continuation.finish()
        return makeDegradedStream(reason: .sessionStartFailed(failureDescription))
    }

    /// 暂停当前 HealthKit 骑行会话（降级或未启动时安全空操作）。
    func pauseWorkout() async throws {
        guard case .running = sessionState,
              let session = activeSession else {
            return
        }
        if session.state == .running {
            session.pause()
        }
        sessionState = .paused
    }

    /// 恢复已暂停的 HealthKit 骑行会话（降级或未暂停时安全空操作），同时确保实时心率监听存活。
    func resumeWorkout() async throws {
        guard case .paused = sessionState,
              let session = activeSession else {
            return
        }
        if session.state == .paused {
            session.resume()
        }
        sessionState = .running
        if activeHeartRateAnchoredQuery == nil,
           let store = ensureHealthStore(),
           let startDate = activeStartDate,
           let sessionID = activeSessionID,
           let bridge = activeDelegateBridge {
            let savedAnchor = heartRateAnchorStorage.withLock { state -> HKQueryAnchor? in
                state.sessionID == sessionID ? state.anchor : nil
            }
            startAnchoredHeartRateQuery(
                in: store,
                startDate: startDate,
                anchor: savedAnchor,
                sessionID: sessionID,
                bridge: bridge
            )
        }
    }

    /// 骑行中长时未收到心率信号或断流时，尝试轻量刷新唤醒数据源与实时心率查询一次。
    func refreshHeartRateCollectionIfStalled() async -> Bool {
        guard case .running = sessionState,
              let session = activeSession,
              let builder = activeBuilder,
              let store = ensureHealthStore(),
              let startDate = activeStartDate,
              let sessionID = activeSessionID,
              let bridge = activeDelegateBridge else {
            return false
        }

        // 若系统侧会话已意外终止，明确标记不可用状态避免静默假活
        if session.state == .ended {
            heartRateSessionStatus = .unavailable("健康体能会话已中断")
            stopAnchoredHeartRateQuery(in: store)
            return false
        }

        // 1. 轻量重申心率数据源采集订阅
        let heartRateType = HKQuantityType(.heartRate)
        if let existingDataSource = activeDataSource ?? builder.dataSource {
            existingDataSource.enableCollection(for: heartRateType, predicate: nil)
            activeDataSource = existingDataSource
        } else {
            let configuration = HKWorkoutConfiguration()
            configuration.activityType = .cycling
            configuration.locationType = .outdoor
            let refreshedSource = HKLiveWorkoutDataSource(
                healthStore: store,
                workoutConfiguration: configuration
            )
            refreshedSource.enableCollection(for: heartRateType, predicate: nil)
            refreshedSource.enableCollection(for: HKQuantityType(.activeEnergyBurned), predicate: nil)
            refreshedSource.enableCollection(for: HKQuantityType(.distanceCycling), predicate: nil)
            builder.dataSource = refreshedSource
            activeDataSource = refreshedSource
        }

        // 2. 主动拉取一次 builder 当前统计，防止遗漏未触发代理的新样本
        bridge.pullLatestHeartRate(from: builder)

        // 3. 重建实时 HKAnchoredObjectQuery（重置锚点扫描本场全部新写入样本，由 UUID 去重器严格防重）
        heartRateAnchorStorage.withLock { state in
            if state.sessionID == sessionID {
                state.anchor = nil
            }
        }
        startAnchoredHeartRateQuery(
            in: store,
            startDate: startDate,
            anchor: nil,
            sessionID: sessionID,
            bridge: bridge
        )
        return true
    }

    /// 查询 `[startDate, endDate]` 时段内已写入 Apple 健康的心率原始样本（供结算前 0 心率终极补捞使用）。
    func fetchHeartRateSamples(from startDate: Date, to endDate: Date) async -> [HeartRateRawSample] {
        guard isHealthDataAvailable,
              endDate >= startDate,
              let store = ensureHealthStore() else {
            return []
        }

        let heartRateType = HKQuantityType(.heartRate)
        let edgePadding = PhysiologyBounds.healthKitHeartRateBackfillEdgePaddingSeconds
        let predicate = HKQuery.predicateForSamples(
            withStart: startDate.addingTimeInterval(-edgePadding),
            end: endDate.addingTimeInterval(edgePadding),
            options: []
        )
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: heartRateType, predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .forward)]
        )

        guard let samples = try? await descriptor.result(for: store),
              !samples.isEmpty else {
            return []
        }

        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        var seenUUIDs: Set<UUID> = []
        var result: [HeartRateRawSample] = []
        result.reserveCapacity(samples.count)

        for sample in samples where seenUUIDs.insert(sample.uuid).inserted {
            if let wasUserEntered = sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool,
               wasUserEntered {
                continue
            }
            let bpm = sample.quantity.doubleValue(for: bpmUnit)
            guard bpm.isFinite,
                  bpm >= HeartRateDualChannelDeduplicator.minValidBPM,
                  bpm <= HeartRateDualChannelDeduplicator.maxValidBPM else {
                continue
            }
            result.append(
                HeartRateRawSample(
                    uuid: sample.uuid,
                    timestamp: sample.endDate,
                    bpm: bpm,
                    sourceBundleIdentifier: sample.sourceRevision.source.bundleIdentifier
                )
            )
        }

        return result
    }

    /// 结束当前骑行会话并保存至 Apple 健康，同时将有效路线坐标分批（默认每批 500 点）写入 `HKWorkoutRouteBuilder`。
    /// 处于降级或无活跃会话状态时优雅返回 `nil`。
    func finishWorkout(
        endDate: Date,
        routeLocations: [CLLocation]
    ) async throws -> UUID? {
        try await finishWorkout(
            endDate: endDate,
            routeLocations: routeLocations,
            cadenceSamples: []
        )
    }

    private func finishWorkout(
        endDate: Date,
        routeLocations: [CLLocation],
        cadenceSamples: [HKQuantitySample]
    ) async throws -> UUID? {
        startupGeneration &+= 1

        guard let session = activeSession,
              let builder = activeBuilder,
              let store = ensureHealthStore() else {
            stopAnchoredHeartRateQuery(in: healthStore)
            finishAndClearStream()
            sessionState = .idle
            heartRateSessionStatus = .idle
            return nil
        }

        let startDate = activeStartDate ?? endDate
        let safeEndDate = max(startDate, endDate)

        // 先停止并行心率查询并摘除代理引用，保证会话退出后零泄漏
        stopAnchoredHeartRateQuery(in: store)
        session.delegate = nil
        builder.delegate = nil
        activeSession = nil
        activeBuilder = nil
        activeDataSource = nil
        activeDelegateBridge = nil
        activeSessionID = nil
        activeStartDate = nil
        heartRateAnchorStorage.withLock { state in
            state.sessionID = nil
            state.anchor = nil
        }
        finishAndClearStream()
        sessionState = .idle
        heartRateSessionStatus = .idle

        defer {
            if session.state != .ended {
                session.end()
            }
        }

        if session.state == .running || session.state == .paused {
            session.stopActivity(with: safeEndDate)
        }

        let sanitizedLocations = WorkoutRouteBatchConverter.sanitizeLocations(
            routeLocations,
            configuration: routeConfiguration
        )

        await appendFallbackCyclingDistanceIfNeeded(
            to: builder,
            locations: sanitizedLocations,
            startDate: startDate,
            endDate: safeEndDate
        )

        await appendCadenceSamplesIfAuthorized(
            cadenceSamples,
            to: builder
        )

        let savedWorkout: HKWorkout?
        do {
            try await builder.endCollection(at: safeEndDate)
            savedWorkout = try await builder.finishWorkout()
        } catch {
            throw HealthKitWorkoutError.workoutSaveFailed(error.localizedDescription)
        }

        if session.state != .ended {
            session.end()
        }

        guard let workout = savedWorkout else {
            return nil
        }

        if !sanitizedLocations.isEmpty,
           currentAuthorizationStatus(for: HKSeriesType.workoutRoute()) == .sharingAuthorized {
            do {
                try await attachRoute(
                    locations: sanitizedLocations,
                    to: workout,
                    in: store
                )
            } catch {
                // Workout 本体已写入健康库，路线附加失败仅记日志并保住 workout.uuid，避免外部导入重复
                Self.logger.warning("Failed to attach route to HealthKit workout: \(error.localizedDescription, privacy: .public)")
            }
        }

        schedulePostRideOrphanCleanup()
        return workout.uuid
    }

    /// 使用本服务的路线配置直接基于 `[TrackPoint]` 结束并保存锻炼、踏频样本与路线。
    func finishAndSave(
        endDate: Date = Date(),
        trackPoints: [TrackPoint]
    ) async throws -> UUID? {
        let routeLocations = WorkoutRouteBatchConverter.makeLocations(
            from: trackPoints,
            configuration: routeConfiguration
        )
        let cadenceSamples = WorkoutCadenceSampleConverter.makeSamples(
            from: trackPoints,
            startDate: activeStartDate,
            endDate: activeStartDate.map { max($0, endDate) } ?? endDate
        )
        return try await finishWorkout(
            endDate: endDate,
            routeLocations: routeLocations,
            cadenceSamples: cadenceSamples
        )
    }

    /// 清理可能残留的僵尸 `HKWorkoutSession`，并将断点直接保存的室外骑行写入 Apple 健康
    /// （`HKWorkoutBuilder` + 500 点分批 `HKWorkoutRouteBuilder`）。
    /// 当设备不支持 HealthKit 或未授予体能训练写入权限时优雅返回 `nil`。
    func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        routeLocations: [CLLocation]
    ) async throws -> UUID? {
        try await saveRecoveredWorkout(
            startDate: startDate,
            endDate: endDate,
            totalDistanceMeters: totalDistanceMeters,
            activeCaloriesKcal: activeCaloriesKcal,
            routeLocations: routeLocations,
            cadenceSamples: []
        )
    }

    private func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        routeLocations: [CLLocation],
        cadenceSamples: [HKQuantitySample]
    ) async throws -> UUID? {
        startupGeneration &+= 1
        discardWorkoutInternal()
        sessionState = .idle
        heartRateSessionStatus = .idle

        guard isHealthDataAvailable else {
            return nil
        }

        // 先清扫系统侧因崩溃遗留的僵尸体能会话，释放传感器占用
        if authorizationStatusOverride == nil, let store = ensureHealthStore() {
            await recoverAndCleanupOrphanedWorkoutSession(in: store)
        }

        guard currentAuthorizationStatus(for: HKWorkoutType.workoutType()) == .sharingAuthorized,
              let store = ensureHealthStore() else {
            return nil
        }

        let safeEndDate = max(startDate, endDate)
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .cycling
        configuration.locationType = .outdoor

        let builder = HKWorkoutBuilder(healthStore: store, configuration: configuration, device: nil)
        let savedWorkout: HKWorkout?
        do {
            try await builder.beginCollection(at: startDate)

            if safeEndDate > startDate {
                var samples: [HKSample] = []
                let distanceType = HKQuantityType(.distanceCycling)
                if totalDistanceMeters.isFinite,
                   totalDistanceMeters > 0,
                   currentAuthorizationStatus(for: distanceType) == .sharingAuthorized {
                    samples.append(
                        HKQuantitySample(
                            type: distanceType,
                            quantity: HKQuantity(unit: .meter(), doubleValue: totalDistanceMeters),
                            start: startDate,
                            end: safeEndDate
                        )
                    )
                }

                let energyType = HKQuantityType(.activeEnergyBurned)
                if activeCaloriesKcal.isFinite,
                   activeCaloriesKcal > 0,
                   currentAuthorizationStatus(for: energyType) == .sharingAuthorized {
                    samples.append(
                        HKQuantitySample(
                            type: energyType,
                            quantity: HKQuantity(unit: .kilocalorie(), doubleValue: activeCaloriesKcal),
                            start: startDate,
                            end: safeEndDate
                        )
                    )
                }

                if !samples.isEmpty {
                    try await builder.addSamples(samples)
                }
            }

            await appendCadenceSamplesIfAuthorized(
                cadenceSamples,
                to: builder
            )

            try await builder.endCollection(at: safeEndDate)
            savedWorkout = try await builder.finishWorkout()
        } catch {
            builder.discardWorkout()
            throw HealthKitWorkoutError.workoutSaveFailed(error.localizedDescription)
        }

        guard let workout = savedWorkout else {
            return nil
        }

        let sanitizedLocations = WorkoutRouteBatchConverter.sanitizeLocations(
            routeLocations,
            configuration: routeConfiguration
        )
        if !sanitizedLocations.isEmpty,
           currentAuthorizationStatus(for: HKSeriesType.workoutRoute()) == .sharingAuthorized {
            do {
                try await attachRoute(
                    locations: sanitizedLocations,
                    to: workout,
                    in: store
                )
            } catch {
                // Workout 本体已落库，路线附加失败仅记日志不丢失 workout.uuid，避免外部导入重复
                Self.logger.error("Failed to attach recovered route to HealthKit workout: \(error.localizedDescription, privacy: .public)")
            }
        }

        return workout.uuid
    }

    /// 使用本服务的路线配置直接基于 `[TrackPoint]` 保存断点恢复的锻炼、踏频样本与路线。
    func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        trackPoints: [TrackPoint]
    ) async throws -> UUID? {
        let routeLocations = WorkoutRouteBatchConverter.makeLocations(
            from: trackPoints,
            configuration: routeConfiguration
        )
        let safeEndDate = max(startDate, endDate)
        let cadenceSamples = WorkoutCadenceSampleConverter.makeSamples(
            from: trackPoints,
            startDate: startDate,
            endDate: safeEndDate
        )
        return try await saveRecoveredWorkout(
            startDate: startDate,
            endDate: endDate,
            totalDistanceMeters: totalDistanceMeters,
            activeCaloriesKcal: activeCaloriesKcal,
            routeLocations: routeLocations,
            cadenceSamples: cadenceSamples
        )
    }

    /// 放弃本次骑行记录，不写入 Apple 健康数据库，并异步清扫系统遗留会话。
    func discardWorkout() async {
        startupGeneration &+= 1
        discardWorkoutInternal()
        sessionState = .idle
        heartRateSessionStatus = .idle
        schedulePostRideOrphanCleanup()
    }

    // MARK: - 内部生命周期、双通道查询与路线写入

    private func ensureHealthStore() -> HKHealthStore? {
        guard isHealthDataAvailable else { return nil }
        if let healthStore {
            return healthStore
        }
        let created = HKHealthStore()
        healthStore = created
        return created
    }

    private func currentAuthorizationStatus(for type: HKObjectType) -> HKAuthorizationStatus {
        if let override = authorizationStatusOverride {
            return override(type)
        }
        guard let store = ensureHealthStore() else {
            return .sharingDenied
        }
        return store.authorizationStatus(for: type)
    }

    private func matchesStartupGeneration(_ expectedGeneration: UInt64) -> Bool {
        startupGeneration == expectedGeneration
    }

    private func makeFinishedEmptyStream() -> AsyncStream<WorkoutMetricsSample> {
        let (stream, continuation) = AsyncStream.makeStream(of: WorkoutMetricsSample.self)
        continuation.finish()
        return stream
    }

    private func makeDegradedStream(
        reason: HealthKitDegradationReason
    ) -> AsyncStream<WorkoutMetricsSample> {
        sessionState = .degraded(reason)
        heartRateSessionStatus = .unavailable(reason.userReadableMessage)
        return makeFinishedEmptyStream()
    }

    private func schedulePostRideOrphanCleanup() {
        guard isHealthDataAvailable, authorizationStatusOverride == nil else { return }
        let expectedGeneration = startupGeneration
        Task(priority: .utility) { [weak self] in
            await self?.cleanupOrphanedSessionsIfGenerationUnchanged(expectedGeneration)
        }
    }

    private func cleanupOrphanedSessionsIfGenerationUnchanged(_ expectedGeneration: UInt64) async {
        guard startupGeneration == expectedGeneration,
              activeSession == nil,
              sessionState == .idle,
              let store = ensureHealthStore() else {
            return
        }
        await recoverAndCleanupOrphanedWorkoutSession(in: store)
    }

    private func cleanupBeforeWorkoutAttempt(
        in store: HKHealthStore,
        preserveStream: Bool,
        includeOrphanRecovery: Bool
    ) async {
        discardWorkoutInternal(finishStream: !preserveStream)
        if includeOrphanRecovery {
            await recoverAndCleanupOrphanedWorkoutSession(in: store)
        }
    }

    /// 清理因意外杀进程或异常中断遗留在系统侧的僵尸 `HKWorkoutSession`，释放传感器通道占用。
    private func recoverAndCleanupOrphanedWorkoutSession(in store: HKHealthStore) async {
        guard let recoveredSession = try? await store.recoverActiveWorkoutSession() else {
            return
        }
        recoveredSession.delegate = nil
        if recoveredSession.state == .running || recoveredSession.state == .paused {
            recoveredSession.stopActivity(with: Date())
        }
        if recoveredSession.state != .ended {
            recoveredSession.end()
        }
        let recoveredBuilder = recoveredSession.associatedWorkoutBuilder()
        recoveredBuilder.delegate = nil
        recoveredBuilder.discardWorkout()
    }

    private func performSingleWorkoutStartAttempt(
        in store: HKHealthStore,
        startDate: Date,
        sessionID: UUID,
        continuation: AsyncStream<WorkoutMetricsSample>.Continuation
    ) async throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .cycling
        configuration.locationType = .outdoor

        let session = try HKWorkoutSession(healthStore: store, configuration: configuration)
        let builder = session.associatedWorkoutBuilder()
        builder.shouldCollectWorkoutEvents = true

        let dataSource = HKLiveWorkoutDataSource(
            healthStore: store,
            workoutConfiguration: configuration
        )
        dataSource.enableCollection(for: HKQuantityType(.heartRate), predicate: nil)
        dataSource.enableCollection(for: HKQuantityType(.activeEnergyBurned), predicate: nil)
        dataSource.enableCollection(for: HKQuantityType(.distanceCycling), predicate: nil)
        builder.dataSource = dataSource

        let delegateBridge = HealthKitSessionDelegateBridge(
            sessionStartDate: startDate,
            startToleranceSeconds: Self.anchoredQueryPreWindowSeconds,
            continuation: continuation,
            onSessionStateChange: { [weak self] toState, _, _ in
                Task { [weak self] in
                    await self?.handleSessionStateChange(toState, sessionID: sessionID)
                }
            },
            onSessionFailure: { [weak self] description in
                Task { [weak self] in
                    await self?.handleSessionFailure(description, sessionID: sessionID)
                }
            }
        )

        session.delegate = delegateBridge
        builder.delegate = delegateBridge

        activeSession = session
        activeBuilder = builder
        activeDataSource = dataSource
        activeDelegateBridge = delegateBridge
        activeStreamContinuation = continuation
        activeSessionID = sessionID
        activeStartDate = startDate
        heartRateAnchorStorage.withLock { state in
            state.sessionID = sessionID
            state.anchor = nil
        }

        session.prepare()
        session.startActivity(with: startDate)

        // 双通道真正并行启动：在 beginCollection 之前立即挂载 startDate - 5s 的 HKAnchoredObjectQuery，缩短首条心率到达时间
        startAnchoredHeartRateQuery(
            in: store,
            startDate: startDate,
            anchor: nil,
            sessionID: sessionID,
            bridge: delegateBridge
        )

        try await builder.beginCollection(at: startDate)
    }

    private func startAnchoredHeartRateQuery(
        in store: HKHealthStore,
        startDate: Date,
        anchor: HKQueryAnchor?,
        sessionID: UUID,
        bridge: HealthKitSessionDelegateBridge
    ) {
        stopAnchoredHeartRateQuery(in: store)

        let heartRateType = HKQuantityType(.heartRate)
        let windowStart = startDate.addingTimeInterval(-Self.anchoredQueryPreWindowSeconds)
        let predicate = HKQuery.predicateForSamples(
            withStart: windowStart,
            end: nil,
            options: .strictStartDate
        )

        let query = HKAnchoredObjectQuery(
            type: heartRateType,
            predicate: predicate,
            anchor: anchor,
            limit: HKObjectQueryNoLimit
        ) { [weak self, weak bridge] _, addedSamples, _, newAnchor, error in
            if let newAnchor {
                self?.heartRateAnchorStorage.withLock { state in
                    guard state.sessionID == sessionID else { return }
                    state.anchor = newAnchor
                }
            }
            guard error == nil, let addedSamples, !addedSamples.isEmpty else { return }
            bridge?.handleAnchoredHeartRateSamples(addedSamples)
        }

        query.updateHandler = { [weak self, weak bridge] _, addedSamples, _, newAnchor, error in
            if let newAnchor {
                self?.heartRateAnchorStorage.withLock { state in
                    guard state.sessionID == sessionID else { return }
                    state.anchor = newAnchor
                }
            }
            guard error == nil, let addedSamples, !addedSamples.isEmpty else { return }
            bridge?.handleAnchoredHeartRateSamples(addedSamples)
        }

        activeHeartRateAnchoredQuery = query
        store.execute(query)
    }

    private func stopAnchoredHeartRateQuery(in store: HKHealthStore?) {
        guard let query = activeHeartRateAnchoredQuery else { return }
        activeHeartRateAnchoredQuery = nil
        store?.stop(query)
    }

    private func discardWorkoutInternal(finishStream: Bool = true) {
        let session = activeSession
        let builder = activeBuilder

        stopAnchoredHeartRateQuery(in: healthStore)
        session?.delegate = nil
        builder?.delegate = nil

        activeSession = nil
        activeBuilder = nil
        activeDataSource = nil
        activeDelegateBridge = nil
        activeSessionID = nil
        activeStartDate = nil
        heartRateAnchorStorage.withLock { state in
            state.sessionID = nil
            state.anchor = nil
        }

        if finishStream {
            finishAndClearStream()
        }

        if let session {
            if session.state == .running || session.state == .paused {
                session.stopActivity(with: Date())
            }
            if session.state != .ended {
                session.end()
            }
        }
        builder?.discardWorkout()
    }

    private func finishAndClearStream() {
        let continuation = activeStreamContinuation
        activeStreamContinuation = nil
        continuation?.finish()
    }

    private func clearStreamContinuation(ifSessionMatches expectedID: UUID) {
        guard activeSessionID == expectedID else { return }
        activeStreamContinuation = nil
    }

    private func handleSessionStateChange(
        _ toState: HKWorkoutSessionState,
        sessionID: UUID
    ) {
        guard activeSessionID == sessionID else { return }
        switch toState {
        case .running:
            sessionState = .running
            heartRateSessionStatus = .active
        case .paused:
            sessionState = .paused
        case .ended:
            stopAnchoredHeartRateQuery(in: healthStore)
            finishAndClearStream()
            sessionState = .idle
            if case .unavailable = heartRateSessionStatus {
                // 保留已有明确失败原因供调用方观测
            } else {
                heartRateSessionStatus = .idle
            }
        case .notStarted, .prepared, .stopped:
            break
        @unknown default:
            break
        }
    }

    private func handleSessionFailure(
        _ description: String,
        sessionID: UUID
    ) {
        guard activeSessionID == sessionID else { return }
        lastSessionErrorDescription = description
        heartRateSessionStatus = .unavailable(description)
    }

    /// 当 HealthKit 本身未采集到骑行距离且用户授予了骑行距离写入权限时，用轨迹总距离补齐距离样本。
    private func appendFallbackCyclingDistanceIfNeeded(
        to builder: HKLiveWorkoutBuilder,
        locations: [CLLocation],
        startDate: Date,
        endDate: Date
    ) async {
        guard endDate > startDate,
              locations.count >= 2 else {
            return
        }

        let distanceType = HKQuantityType(.distanceCycling)
        guard currentAuthorizationStatus(for: distanceType) == .sharingAuthorized else {
            return
        }

        let existingMeters = builder
            .statistics(for: distanceType)?
            .sumQuantity()?
            .doubleValue(for: .meter()) ?? 0
        guard existingMeters <= 0 else {
            return
        }

        let routeMeters = WorkoutRouteBatchConverter.totalHorizontalDistance(of: locations)
        guard routeMeters > 0 else {
            return
        }

        let distanceSample = HKQuantitySample(
            type: distanceType,
            quantity: HKQuantity(unit: .meter(), doubleValue: routeMeters),
            start: startDate,
            end: endDate
        )
        try? await builder.addSamples([distanceSample])
    }

    /// 将有效骑行踏频样本分批写入 `HKWorkoutBuilder`；权限未授或写入失败时仅降级记日志，绝不阻塞主锻炼与路线保存。
    private func appendCadenceSamplesIfAuthorized(
        _ samples: [HKQuantitySample],
        to builder: HKWorkoutBuilder
    ) async {
        guard !samples.isEmpty else { return }
        guard currentAuthorizationStatus(for: WorkoutCadenceSampleConverter.cadenceType) == .sharingAuthorized else {
            Self.logger.info("Skipping cyclingCadence write to HealthKit: sharing permission not granted")
            return
        }

        let batches = WorkoutCadenceSampleConverter.chunk(samples)
        for batch in batches {
            do {
                try await builder.addSamples(batch)
            } catch {
                Self.logger.warning("Failed to add cyclingCadence samples to HealthKit workout (degraded non-fatal): \(error.localizedDescription, privacy: .public)")
                return
            }
        }
    }

    /// 使用 `HKWorkoutRouteBuilder` 按批次（默认 500 点/批）插入路线并关联至已保存的 `HKWorkout`。
    private func attachRoute(
        locations: [CLLocation],
        to workout: HKWorkout,
        in store: HKHealthStore
    ) async throws {
        let batches = WorkoutRouteBatchConverter.chunk(
            locations,
            batchSize: routeConfiguration.batchSize
        )
        guard !batches.isEmpty else { return }

        let routeBuilder = HKWorkoutRouteBuilder(healthStore: store, device: nil)
        do {
            _ = try await WorkoutRouteBatchConverter.writeBatches(
                batches,
                insertBatch: { batch in
                    try await routeBuilder.insertRouteData(batch)
                },
                finishRoute: {
                    _ = try await routeBuilder.finishRoute(with: workout, metadata: nil)
                },
                discardRoute: {
                    routeBuilder.discard()
                }
            )
        } catch {
            throw HealthKitWorkoutError.routeSaveFailed(error.localizedDescription)
        }
    }
}

// MARK: - 跨线程安全的 HealthKit 双通道代理桥接器

/// `HKWorkoutSessionDelegate`、`HKLiveWorkoutBuilderDelegate` 与 `HKAnchoredObjectQuery` 均在后台队列触发，
/// 使用显式 `nonisolated` + `Sendable` + `Mutex` 共享双通道去重器，保证 Swift 6.4 严格并发安全与样本严格保序。
private nonisolated final class HealthKitSessionDelegateBridge: NSObject, Sendable, HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    private static let beatsPerMinuteUnit = HKUnit.count().unitDivided(by: .minute())
    private static let heartRateType = HKQuantityType(.heartRate)
    private static let activeEnergyType = HKQuantityType(.activeEnergyBurned)

    private let continuation: AsyncStream<WorkoutMetricsSample>.Continuation
    private let deduplicator: Mutex<HeartRateDualChannelDeduplicator>
    private let onSessionStateChange: @Sendable (HKWorkoutSessionState, HKWorkoutSessionState, Date) -> Void
    private let onSessionFailure: @Sendable (String) -> Void

    init(
        sessionStartDate: Date,
        startToleranceSeconds: TimeInterval = HealthKitWorkoutService.anchoredQueryPreWindowSeconds,
        continuation: AsyncStream<WorkoutMetricsSample>.Continuation,
        onSessionStateChange: @escaping @Sendable (HKWorkoutSessionState, HKWorkoutSessionState, Date) -> Void,
        onSessionFailure: @escaping @Sendable (String) -> Void
    ) {
        self.continuation = continuation
        self.deduplicator = Mutex(
            HeartRateDualChannelDeduplicator(
                sessionStartDate: sessionStartDate,
                startToleranceSeconds: startToleranceSeconds
            )
        )
        self.onSessionStateChange = onSessionStateChange
        self.onSessionFailure = onSessionFailure
        super.init()
    }

    func workoutBuilder(
        _ workoutBuilder: HKLiveWorkoutBuilder,
        didCollectDataOf collectedTypes: Set<HKSampleType>
    ) {
        let fallbackTimestamp = Date()

        var acceptedHeartRate: Int?
        var heartRateSampleDate: Date?

        if collectedTypes.contains(Self.heartRateType),
           let heartRateStats = workoutBuilder.statistics(for: Self.heartRateType),
           let latestQuantity = heartRateStats.mostRecentQuantity() {
            let rawBPM = latestQuantity.doubleValue(for: Self.beatsPerMinuteUnit)
            let intervalEnd = heartRateStats.mostRecentQuantityDateInterval()?.end ?? fallbackTimestamp
            let accepted = deduplicator.withLock { dedup in
                dedup.accept(
                    uuid: nil,
                    bpm: rawBPM,
                    timestamp: intervalEnd,
                    channel: .liveWorkoutBuilder,
                    wasUserEntered: false
                )
            }
            if let accepted {
                acceptedHeartRate = accepted.heartRate
                heartRateSampleDate = accepted.timestamp
            }
        }

        var emittedCalories: Double?
        var activeCaloriesIntervalEnd: Date?
        if collectedTypes.contains(Self.activeEnergyType),
           let energyStats = workoutBuilder.statistics(for: Self.activeEnergyType),
           let sumQuantity = energyStats.sumQuantity() {
            let rawCalories = sumQuantity.doubleValue(for: .kilocalorie())
            if rawCalories.isFinite, rawCalories >= 0 {
                emittedCalories = rawCalories
                activeCaloriesIntervalEnd = energyStats.mostRecentQuantityDateInterval()?.end ?? energyStats.endDate
            }
        }

        guard acceptedHeartRate != nil || emittedCalories != nil else { return }

        let sampleTimestamp = heartRateSampleDate ?? activeCaloriesIntervalEnd ?? fallbackTimestamp
        continuation.yield(
            WorkoutMetricsSample(
                timestamp: sampleTimestamp,
                heartRate: acceptedHeartRate,
                activeCalories: emittedCalories
            )
        )
    }

    /// 处理并行 `HKAnchoredObjectQuery` 推送的心率样本，经共享去重器过滤后直接喂入统一实时流。
    func handleAnchoredHeartRateSamples(_ samples: [HKSample]) {
        let quantitySamples = samples
            .compactMap { $0 as? HKQuantitySample }
            .sorted { $0.endDate < $1.endDate }

        guard !quantitySamples.isEmpty else { return }

        var acceptedSamples: [WorkoutMetricsSample] = []
        acceptedSamples.reserveCapacity(quantitySamples.count)

        deduplicator.withLock { dedup in
            for sample in quantitySamples {
                let wasUserEntered = (sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool) ?? false
                let bpm = sample.quantity.doubleValue(for: Self.beatsPerMinuteUnit)
                if let accepted = dedup.accept(
                    uuid: sample.uuid,
                    bpm: bpm,
                    timestamp: sample.endDate,
                    channel: .anchoredObjectQuery,
                    wasUserEntered: wasUserEntered
                ) {
                    acceptedSamples.append(accepted)
                }
            }
        }

        for sample in acceptedSamples {
            continuation.yield(sample)
        }
    }

    /// 断流唤醒时主动探测一次 `HKLiveWorkoutBuilder` 当前统计缓存。
    func pullLatestHeartRate(from workoutBuilder: HKLiveWorkoutBuilder) {
        guard let heartRateStats = workoutBuilder.statistics(for: Self.heartRateType),
              let latestQuantity = heartRateStats.mostRecentQuantity() else {
            return
        }
        let rawBPM = latestQuantity.doubleValue(for: Self.beatsPerMinuteUnit)
        let intervalEnd = heartRateStats.mostRecentQuantityDateInterval()?.end ?? Date()

        let accepted = deduplicator.withLock { dedup in
            dedup.accept(
                uuid: nil,
                bpm: rawBPM,
                timestamp: intervalEnd,
                channel: .liveWorkoutBuilder,
                wasUserEntered: false
            )
        }
        if let accepted {
            continuation.yield(accepted)
        }
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {
        // 锻炼事件（暂停/恢复等）已通过 shouldCollectWorkoutEvents 自动纳入 builder
    }

    func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState,
        date: Date
    ) {
        onSessionStateChange(toState, fromState, date)
    }

    func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didFailWithError error: any Error
    ) {
        onSessionFailure(error.localizedDescription)
    }
}

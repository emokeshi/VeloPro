//
//  CyclingSessionManager.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import CoreLocation
import Foundation
import Observation
import OSLog
import SwiftData

/// 骑行总控会话错误类型。
nonisolated enum CyclingSessionError: Error, Sendable, Equatable {
    case sessionNotActive
    case saveInProgress
    case locationAuthorizationDenied
    case locationTrackingFailed(String)
}

/// Strava 风格默认中文骑行标题生成器。
nonisolated enum RideTitleGenerator: Sendable {
    static func defaultTitle(
        for date: Date,
        calendar: Calendar = .current
    ) -> String {
        let hour = calendar.component(.hour, from: date)
        switch hour {
        case 5..<9:
            return "清晨骑行"
        case 9..<12:
            return "上午骑行"
        case 12..<14:
            return "午间骑行"
        case 14..<17:
            return "午后骑行"
        case 17..<20:
            return "傍晚骑行"
        default:
            return "夜间骑行"
        }
    }
}

/// 骑行总控状态机与全传感器调度引擎。
/// - 统一调度定位、气压计、HealthKit 心率/能量、语音短指令播报与本地轨迹存储；
/// - 维护 1 秒驱动循环、`elapsedTime` / `movingTime` 双时间轴与 `TrackPoint` 逐秒切片采集；
/// - 刷新 `LiveRideState` 全部实时指标并在结束时保存 `RideRecord` 与本地轨迹文件。
@MainActor
@Observable
final class CyclingSessionManager {
    static let checkpointIntervalSeconds: TimeInterval = 15.0
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "CyclingSession")

    let liveState: LiveRideState

    private(set) var currentSettings: RideSettings = .default
    private(set) var lastErrorMessage: String?
    private(set) var isSaving = false
    private var isStarting = false
    /// 当骑行实测触发自适应心率基线校准更新时回调上层持久化 `RideSettingsStore`。
    var onSettingsCalibrated: ((RideSettings) -> Void)?

    private let locationService: any LocationTrackingServiceProtocol
    private let altimeterService: any AltimeterServiceProtocol
    private let workoutService: any HeartRateWorkoutServiceProtocol
    private let cadenceService: any CadenceSensorServiceProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol
    private let liveActivityService: any RideLiveActivityServiceProtocol
    private let trackStore: any TrackFileStoreProtocol
    private let checkpointStore: any RideCheckpointStoreProtocol
    private let syncService: any RideSyncServiceProtocol
    private let nowProvider: @Sendable () -> Date
    private let tickInterval: Duration
    private let autoStartTickLoop: Bool

    private var locationProcessor = LocationTelemetryProcessor()
    private var peakSpeedTracker = PeakSpeedTracker()
    private var altitudeProcessor = AltitudeGradeProcessor(supportsBarometer: false)
    private var heartRateProcessor = HeartRateMetricsProcessor()
    private var heartRateStallWatchdog = HeartRateStallWatchdog()
    private var cadenceProcessor = CadenceMetricsProcessor()
    private var powerEstimator = PowerCalorieEstimator()
    private var autoPauseController = AutoPauseController()

    private var lastTickDate: Date?
    private var lastCheckpointDate: Date?
    private var checkpointedTrackPointCount: Int = 0
    private var needsCheckpointTrackLogReset: Bool = true
    private var latestAcceptedLocationSample: LocationTelemetrySample?
    private var latestFilteredSpeedForAutoPause: Double = 0
    private var isCadenceMonitoringActive: Bool = false
    private var hasReceivedRawCrankPacket: Bool = false

    private var tickerTask: Task<Void, Never>?
    private var locationTask: Task<Void, Never>?
    private var altimeterTask: Task<Void, Never>?
    private var workoutTask: Task<Void, Never>?
    private var cadenceTask: Task<Void, Never>?
    private var pendingWorkoutEffectTask: Task<Void, Never>?
    private var pendingCadenceEffectTask: Task<Void, Never>?
    private var pendingHeartRateWakeupTask: Task<Void, Never>?
    private var pendingVoiceEffectTask: Task<Void, Never>?
    private var pendingLiveActivityTask: Task<Void, Never>?
    private var pendingCheckpointTask: Task<Void, Never>?
    private var pendingSyncEffectTask: Task<Void, Never>?

    /// 默认构造器：注入真实硬件与持久化服务。
    convenience init() {
        self.init(
            liveState: LiveRideState(),
            locationService: CoreLocationTrackingService(),
            altimeterService: CoreMotionAltimeterService(),
            workoutService: HealthKitWorkoutService.shared,
            voiceService: VoiceCueService(),
            cadenceService: CoreBluetoothCadenceService.shared,
            liveActivityService: RideLiveActivityManager(),
            trackStore: RideTrackFileStore.shared,
            checkpointStore: RideCheckpointStore.shared,
            syncService: RideSyncService.shared
        )
    }

    /// 依赖注入构造器（支持测试替身、可控时钟与是否自动启动定时器）。
    init(
        liveState: LiveRideState? = nil,
        locationService: any LocationTrackingServiceProtocol,
        altimeterService: any AltimeterServiceProtocol,
        workoutService: any HeartRateWorkoutServiceProtocol,
        voiceService: any VoiceAnnouncementServiceProtocol,
        cadenceService: any CadenceSensorServiceProtocol = CoreBluetoothCadenceService.shared,
        liveActivityService: any RideLiveActivityServiceProtocol = RideLiveActivityManager(),
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        checkpointStore: any RideCheckpointStoreProtocol = RideCheckpointStore.shared,
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        tickInterval: Duration = .seconds(1),
        autoStartTickLoop: Bool = true
    ) {
        self.liveState = liveState ?? LiveRideState()
        self.locationService = locationService
        self.altimeterService = altimeterService
        self.workoutService = workoutService
        self.cadenceService = cadenceService
        self.voiceService = voiceService
        self.liveActivityService = liveActivityService
        self.trackStore = trackStore
        self.checkpointStore = checkpointStore
        self.syncService = syncService
        self.nowProvider = nowProvider
        self.tickInterval = tickInterval
        self.autoStartTickLoop = autoStartTickLoop
    }

    // MARK: - 状态控制接口

    /// 开始一次新骑行会话。
    func startRide(settings: RideSettings = .default) async {
        guard !liveState.state.isActiveSession, !isStarting, !isSaving else { return }
        isStarting = true
        defer { isStarting = false }

        lastErrorMessage = nil
        currentSettings = settings
        cancelAllTasks()

        let locationAuthorized = await locationService.requestAuthorization()
        guard locationAuthorized else {
            lastErrorMessage = "未获得定位权限"
            return
        }

        let locationStream: AsyncStream<LocationTelemetrySample>
        do {
            locationStream = try await locationService.startTracking()
        } catch {
            lastErrorMessage = "定位启动失败"
            return
        }

        // 先尝试启动气压计流；若设备无气压计或运动权限被拒则降级为 GPS 海拔滤波模式，防止卡死在 0m
        let altimeterStream: AsyncStream<AltimeterSample>? = if altimeterService.isRelativeAltitudeAvailable {
            try? await altimeterService.startUpdates()
        } else {
            nil
        }

        let startDate = nowProvider()
        resetSessionState(
            settings: settings,
            startDate: startDate,
            supportsBarometer: altimeterStream != nil
        )

        if let altimeterStream {
            startAltimeterTask(altimeterStream)
        }

        // HealthKit 不可用或被拒绝时优雅降级为功率做功千卡，不阻塞骑行，但保留清晰可观测连接态
        liveState.heartRateSessionStatus = .connecting
        _ = try? await workoutService.requestAuthorization()
        do {
            let workoutStream = try await workoutService.startOutdoorCyclingWorkout(startDate: startDate)
            liveState.heartRateSessionStatus = await workoutService.currentHeartRateSessionStatus()
            startWorkoutTask(workoutStream)
        } catch {
            let currentStatus = await workoutService.currentHeartRateSessionStatus()
            if case .unavailable = currentStatus {
                liveState.heartRateSessionStatus = currentStatus
            } else {
                liveState.heartRateSessionStatus = .unavailable(error.localizedDescription)
            }
        }

        startLocationTask(locationStream)
        await startCadenceMonitoringIfPaired(using: settings)
        enqueueVoiceCue(.rideStarted)

        let rideID = liveState.rideID
        let initialActivityState = makeLiveActivityContentState()
        enqueueLiveActivityEffect { [liveActivityService] in
            await liveActivityService.start(
                rideID: rideID,
                startDate: startDate,
                initialState: initialActivityState
            )
        }

        if autoStartTickLoop {
            startTickerTask()
        }
    }

    /// 手动暂停骑行（优先级最高，不会触发自动恢复）。
    func manualPause() {
        guard liveState.state == .riding || liveState.state == .autoPaused else { return }

        let pauseDate = nowProvider()
        liveState.state = .manualPaused
        liveState.currentSpeed = 0
        liveState.currentPower = 0
        liveState.currentGrade = 0
        latestFilteredSpeedForAutoPause = 0

        altitudeProcessor.resetGradeWindow()
        peakSpeedTracker.clearWindow()
        autoPauseController.reset()
        let hrSnapshot = heartRateProcessor.pause(at: pauseDate)
        applyHeartRateSnapshot(hrSnapshot)
        resetCadenceAnchorForPauseOrResume()
        powerEstimator.pause()

        enqueueWorkoutEffect { [workoutService] in
            try? await workoutService.pauseWorkout()
        }
        enqueueVoiceCue(.manualPaused)
        enqueueLiveActivityUpdate(at: pauseDate, force: true)
        enqueueCheckpointSave(at: pauseDate)
    }

    /// 手动恢复骑行。
    func manualResume() {
        guard liveState.state == .manualPaused || liveState.state == .autoPaused else { return }

        let resumeDate = nowProvider()
        liveState.state = .riding
        lastTickDate = resumeDate
        latestAcceptedLocationSample = nil
        latestFilteredSpeedForAutoPause = 0

        // 重锚定定位坐标、滤波器与坡度窗口，避免手动暂停期间位移跳变或大时间间隔污染里程与加速动能脉冲
        locationProcessor.reanchor(at: nil, initialSpeed: 0)
        peakSpeedTracker.clearWindow()
        altitudeProcessor.resetGradeWindow()
        liveState.currentGrade = 0
        autoPauseController.reset()
        let hrSnapshot = heartRateProcessor.resume(at: resumeDate)
        applyHeartRateSnapshot(hrSnapshot)
        resetCadenceAnchorForPauseOrResume()
        powerEstimator.resume()

        enqueueWorkoutEffect { [workoutService] in
            try? await workoutService.resumeWorkout()
        }
        enqueueVoiceCue(.autoResumed)
        enqueueLiveActivityUpdate(at: resumeDate, force: true)
        enqueueCheckpointSave(at: resumeDate)
    }

    /// 结束骑行、持久化本地轨迹切片与 SwiftData `RideRecord`，并保存 HealthKit 体能训练及路线。
    @discardableResult
    func finishRide(
        modelContext: ModelContext,
        customTitle: String? = nil
    ) async throws -> RideRecord {
        guard !isSaving else {
            throw CyclingSessionError.saveInProgress
        }
        guard liveState.state.isActiveSession else {
            throw CyclingSessionError.sessionNotActive
        }

        isSaving = true
        defer { isSaving = false }

        let endDate = nowProvider()
        let startDate = liveState.startDate ?? endDate

        stopStreamAndTickerTasks()
        // 第一时间强制物理断开踏频传感器连接，保障传感器正常进入 10 分钟深度休眠
        await pendingCadenceEffectTask?.value
        pendingCadenceEffectTask = nil
        await stopCadenceMonitoringAndDisconnect()

        await pendingCheckpointTask?.value
        pendingCheckpointTask = nil
        await locationService.stopTracking()
        await altimeterService.stopUpdates()

        // 结算末段未进入整秒心跳的时间差
        if let lastTick = lastTickDate {
            let remainingDt = max(0, endDate.timeIntervalSince(lastTick))
            if remainingDt > 0 {
                advanceTimeAndPower(at: endDate, dt: remainingDt, recordTrackPoint: false)
            }
        }

        await pendingWorkoutEffectTask?.value
        pendingWorkoutEffectTask = nil

        let finalHRSnapshot = heartRateProcessor.finalize(at: endDate)
        applyHeartRateSnapshot(finalHRSnapshot)

        liveState.state = .finished
        liveState.currentSpeed = 0
        liveState.currentPower = 0

        await pendingLiveActivityTask?.value
        pendingLiveActivityTask = nil
        await liveActivityService.end(finalState: makeLiveActivityContentState())

        // 保存前轻量终审：校验轨迹时间戳单调递增、距离一致性与移动均速数学自洽
        let audited = auditBeforeSave(
            trackPoints: liveState.trackPoints,
            totalDistance: liveState.totalDistance,
            movingTime: liveState.movingTime,
            elapsedTime: liveState.elapsedTime
        )
        liveState.trackPoints = audited.trackPoints
        liveState.totalDistance = audited.totalDistance
        liveState.movingTime = audited.movingTime
        liveState.elapsedTime = audited.elapsedTime
        liveState.averageMovingSpeed = audited.averageMovingSpeed

        // 先结束并提交 HealthKit 锻炼（刷出系统缓冲样本），随后在落盘前执行 0 心率终极补捞
        let workoutUUID = try? await workoutService.finishAndSave(
            endDate: endDate,
            trackPoints: audited.trackPoints
        )
        liveState.heartRateSessionStatus = .idle

        var finalTrackPoints = audited.trackPoints
        var resolvedAverageHR = finalHRSnapshot.averageHeartRate
        var resolvedMaxHR: Int? = if let maxHR = finalHRSnapshot.maxHeartRate, let avgHR = resolvedAverageHR {
            max(maxHR, avgHR)
        } else {
            finalHRSnapshot.maxHeartRate ?? resolvedAverageHR
        }
        var resolvedZoneSeconds = HeartRateZoneAnalyzer.resolveZoneSeconds(
            persisted: finalHRSnapshot.rawZoneSeconds,
            trackPoints: finalTrackPoints,
            settings: currentSettings
        )

        // 终极补捞：若实时通道全程录得 0 心率，向 Apple 健康查询 [startDate, endDate] 补全轨迹心率与统计指标再落盘
        if RideHeartRateBackfillProcessor.needsBackfill(
            averageHeartRate: resolvedAverageHR,
            maxHeartRate: resolvedMaxHR,
            trackPoints: finalTrackPoints
        ) {
            let healthKitSamples = await workoutService.fetchHeartRateSamples(
                from: startDate,
                to: endDate
            )
            let backfill = RideHeartRateBackfillProcessor.applyBackfill(
                trackPoints: finalTrackPoints,
                rawSamples: healthKitSamples,
                startDate: startDate,
                endDate: endDate,
                settings: currentSettings
            )
            if backfill.didBackfill {
                finalTrackPoints = backfill.trackPoints
                resolvedAverageHR = backfill.averageHeartRate
                resolvedMaxHR = backfill.maxHeartRate
                resolvedZoneSeconds = backfill.zoneSeconds

                liveState.trackPoints = finalTrackPoints
                liveState.averageHeartRate = resolvedAverageHR
                liveState.maxHeartRate = resolvedMaxHR
                var backfilledZones = HeartRateZone.zeroDistribution
                for zone in HeartRateZone.allCases {
                    backfilledZones[zone] = resolvedZoneSeconds[zone.rawValue] ?? 0
                }
                liveState.heartRateZoneSeconds = backfilledZones
            }
        }

        // 自适应心率基线校准：检查连续 >= 5 秒实测峰值突破与稳态最低活跃心率反证，并自动同步最新阈值
        let calibration = HeartRateBaselineCalibrator.calibrate(
            settings: currentSettings,
            trackPoints: finalTrackPoints
        )
        if calibration.didChange {
            currentSettings = calibration.settings
            onSettingsCalibrated?(calibration.settings)
            if calibration.didChangeHeartRateBounds {
                resolvedZoneSeconds = HeartRateZoneAnalyzer.resolveZoneSeconds(
                    persisted: [:],
                    trackPoints: finalTrackPoints,
                    settings: calibration.settings
                )
            }
        }

        let relativePath = try await trackStore.saveTrackPoints(finalTrackPoints, for: liveState.rideID)

        enqueueVoiceCue(.rideFinished)
        await pendingVoiceEffectTask?.value
        pendingVoiceEffectTask = nil

        let trimmedTitle = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty
            ? RideTitleGenerator.defaultTitle(for: startDate)
            : trimmedTitle

        let rawNormalizedPower: Double? = powerEstimator.hasActivePowerData
            ? (NormalizedPowerCalculator.calculate(from: finalTrackPoints) ?? liveState.averagePower)
            : nil
        let powerInvariants = PeakPowerTracker.enforceInvariants(
            averagePower: powerEstimator.hasActivePowerData ? liveState.averagePower : nil,
            normalizedPower: rawNormalizedPower,
            maxPower: powerEstimator.hasActivePowerData ? liveState.maxPower : nil
        )
        if let finalMaxPower = powerInvariants.maxPower {
            liveState.maxPower = finalMaxPower
        }

        let isTooShortForCloud = RideRecord.shouldExcludeFromCloudSync(
            totalDistance: audited.totalDistance,
            movingTime: audited.movingTime
        )
        let initialSyncStatus: RideSyncStatus = isTooShortForCloud ? .localOnly : .pendingUpload

        let resolvedMaxSpeed = max(liveState.maxSpeed, audited.averageMovingSpeed)
        liveState.maxSpeed = resolvedMaxSpeed

        let finalCadenceSnapshot = cadenceProcessor.snapshot
        let sanitizeCadence: (Int?) -> Int? = { value in
            guard let value, value > 0, Double(value) <= CadenceMetricsProcessor.maxValidRPM else { return nil }
            return value
        }
        let fallbackTrackCadence: (averageCadence: Int?, maxCadence: Int?) =
            (sanitizeCadence(finalCadenceSnapshot.averageCadence) == nil || sanitizeCadence(finalCadenceSnapshot.maxCadence) == nil)
            ? CadenceMetricsProcessor.summarize(trackPoints: finalTrackPoints)
            : (nil, nil)
        let resolvedAvgCadence = sanitizeCadence(finalCadenceSnapshot.averageCadence)
            ?? sanitizeCadence(liveState.averageCadence)
            ?? fallbackTrackCadence.averageCadence
        let rawMaxCadence = sanitizeCadence(finalCadenceSnapshot.maxCadence)
            ?? sanitizeCadence(liveState.maxCadence)
            ?? fallbackTrackCadence.maxCadence
        let resolvedMaxCadence: Int? = if let maxCad = rawMaxCadence,
                                          let avgCad = resolvedAvgCadence {
            max(maxCad, avgCad)
        } else {
            rawMaxCadence ?? resolvedAvgCadence
        }
        liveState.averageCadence = resolvedAvgCadence
        liveState.maxCadence = resolvedMaxCadence

        let record = RideRecord(
            id: liveState.rideID,
            title: resolvedTitle,
            startDate: startDate,
            endDate: endDate,
            totalDistance: audited.totalDistance,
            movingTime: audited.movingTime,
            elapsedTime: audited.elapsedTime,
            totalElevationGain: liveState.totalElevationGain,
            totalElevationLoss: liveState.totalElevationLoss,
            averageMovingSpeed: audited.averageMovingSpeed,
            maxSpeed: resolvedMaxSpeed,
            averageHeartRate: resolvedAverageHR,
            maxHeartRate: resolvedMaxHR,
            averagePower: powerInvariants.averagePower,
            maxPower: powerInvariants.maxPower,
            normalizedPowerWatts: powerInvariants.normalizedPower,
            activeCalories: liveState.activeCalories,
            heartRateZoneSeconds: resolvedZoneSeconds,
            trackFileRelativePath: relativePath,
            trackPointCount: finalTrackPoints.count,
            healthKitWorkoutUUID: workoutUUID,
            syncStatus: initialSyncStatus,
            updatedAt: endDate,
            averageCadence: resolvedAvgCadence,
            maxCadence: resolvedMaxCadence
        )

        modelContext.insert(record)
        try modelContext.save()
        checkpointedTrackPointCount = 0
        needsCheckpointTrackLogReset = true
        try? await checkpointStore.clearCheckpoint()

        let settings = currentSettings
        let shouldSyncProfile = calibration.didChangeHeartRateBounds
        if !isTooShortForCloud, settings.enableAutoSync, settings.hasConfiguredServer {
            let service = syncService
            pendingSyncEffectTask = Task { @MainActor in
                if shouldSyncProfile {
                    _ = await service.syncUserProfile(settings: settings)
                }
                _ = await service.upload(
                    ride: record,
                    trackPoints: finalTrackPoints,
                    settings: settings
                )
            }
        } else if shouldSyncProfile, settings.hasConfiguredServer {
            let service = syncService
            pendingSyncEffectTask = Task { @MainActor in
                _ = await service.syncUserProfile(settings: settings)
            }
        }

        return record
    }

    /// 骑行保存完成后重置界面状态回待命态，准备下一次骑行。
    func resetToIdle() {
        guard !liveState.state.isActiveSession else { return }
        resetAllProcessors(settings: currentSettings)
        liveState.reset()
        lastTickDate = nil
        lastCheckpointDate = nil
        checkpointedTrackPointCount = 0
        needsCheckpointTrackLogReset = true
        latestAcceptedLocationSample = nil
        latestFilteredSpeedForAutoPause = 0
        lastErrorMessage = nil
    }

    /// 清除当前界面错误提示。
    func clearErrorMessage() {
        lastErrorMessage = nil
    }

    /// 将用户在设置页或快捷面板中修改的偏好实时同步到进行中的骑行会话。
    func syncPreferences(_ settings: RideSettings) {
        let previousBoundUUID = currentSettings.pairedCadenceSensor?.peripheralUUID
        currentSettings = settings
        guard liveState.state.isActiveSession else { return }
        autoPauseController.updateSettings(settings)
        powerEstimator.updateSettings(settings)
        heartRateProcessor.updateSettings(settings)

        // 若骑行中途主动解绑踏频传感器，立即释放连接
        if previousBoundUUID != nil, settings.pairedCadenceSensor == nil, isCadenceMonitoringActive {
            cadenceTask?.cancel()
            cadenceTask = nil
            isCadenceMonitoringActive = false
            liveState.cadenceConnectionState = .disconnected
            liveState.currentCadence = nil
            enqueueCadenceEffect { [cadenceService] in
                await cadenceService.setBatteryLevelHandler(nil)
                await cadenceService.disconnect()
            }
        }
    }

    /// 彻底放弃当前骑行并释放所有传感器会话、异步任务与状态，不落盘。
    func discardRide() async {
        let inFlightLiveActivityTask = pendingLiveActivityTask
        pendingLiveActivityTask = nil
        let inFlightCheckpointTask = pendingCheckpointTask
        pendingCheckpointTask = nil

        cancelAllTasks()

        // 第一时间强制物理断开踏频传感器连接，保障传感器正常休眠
        await stopCadenceMonitoringAndDisconnect()

        await inFlightLiveActivityTask?.value
        await inFlightCheckpointTask?.value
        await liveActivityService.end(finalState: nil)

        await locationService.stopTracking()
        await altimeterService.stopUpdates()
        await workoutService.discardWorkout()
        try? await checkpointStore.clearCheckpoint()

        resetAllProcessors(settings: currentSettings)
        liveState.reset()
        lastTickDate = nil
        lastCheckpointDate = nil
        checkpointedTrackPointCount = 0
        needsCheckpointTrackLogReset = true
        latestAcceptedLocationSample = nil
        latestFilteredSpeedForAutoPause = 0
        lastErrorMessage = nil
    }

    // MARK: - 崩溃热恢复与断点持久化

    /// 检查本地是否存在可恢复的未结束骑行断点（有效轨迹点数 > 0 或移动时长 > 5 秒）。
    func checkPendingCheckpoint() async -> RideCheckpoint? {
        guard let checkpoint = try? await checkpointStore.loadCheckpoint() else {
            return nil
        }
        guard checkpoint.isRecoverable else {
            try? await checkpointStore.clearCheckpoint()
            return nil
        }
        return checkpoint
    }

    /// 从断点热恢复全部历史轨迹、时间、距离、爬升与传感器状态并继续骑行。
    func resumeFromCheckpoint(_ checkpoint: RideCheckpoint) async {
        guard !liveState.state.isActiveSession, !isStarting, !isSaving else { return }
        isStarting = true
        defer { isStarting = false }

        lastErrorMessage = nil
        currentSettings = checkpoint.settings
        cancelAllTasks()

        let locationAuthorized = await locationService.requestAuthorization()
        guard locationAuthorized else {
            lastErrorMessage = "未获得定位权限"
            return
        }

        let locationStream: AsyncStream<LocationTelemetrySample>
        do {
            locationStream = try await locationService.startTracking()
        } catch {
            lastErrorMessage = "定位启动失败"
            return
        }

        let altimeterStream: AsyncStream<AltimeterSample>? = if altimeterService.isRelativeAltitudeAvailable {
            try? await altimeterService.startUpdates()
        } else {
            nil
        }

        let resumeNow = nowProvider()

        liveState.reset()
        liveState.rideID = checkpoint.rideID
        liveState.startDate = checkpoint.startDate
        liveState.elapsedTime = max(0, checkpoint.elapsedTime)
        liveState.movingTime = max(0, checkpoint.movingTime)
        liveState.totalDistance = max(0, checkpoint.totalDistance)
        liveState.totalElevationGain = max(0, checkpoint.totalElevationGain)
        liveState.totalElevationLoss = max(0, checkpoint.totalElevationLoss)
        liveState.currentAltitude = checkpoint.currentAltitude
        liveState.maxSpeed = max(0, checkpoint.maxSpeed)
        liveState.averageMovingSpeed = liveState.movingTime > 0
            ? (liveState.totalDistance / liveState.movingTime)
            : 0
        liveState.trackPoints = checkpoint.trackPoints
        liveState.currentSpeed = 0
        liveState.currentPower = 0
        liveState.state = .riding

        locationProcessor.reset()
        peakSpeedTracker.restore(peakSpeed: checkpoint.maxSpeed)
        altitudeProcessor = AltitudeGradeProcessor(
            supportsBarometer: altimeterStream != nil
        )
        altitudeProcessor.restoreFromCheckpoint(
            totalElevationGain: checkpoint.totalElevationGain,
            totalElevationLoss: checkpoint.totalElevationLoss,
            currentAltitude: checkpoint.currentAltitude
        )
        heartRateProcessor.restore(from: checkpoint.heartRateStats, settings: checkpoint.settings)
        applyHeartRateSnapshot(heartRateProcessor.snapshot())
        cadenceProcessor.restore(from: checkpoint.trackPoints)
        applyCadenceSnapshot(cadenceProcessor.snapshot)
        powerEstimator.restore(from: checkpoint.powerStats, settings: checkpoint.settings)
        applyPowerSnapshot(powerEstimator.snapshot())
        autoPauseController = AutoPauseController(settings: checkpoint.settings)

        lastTickDate = resumeNow
        lastCheckpointDate = resumeNow
        checkpointedTrackPointCount = checkpoint.trackPoints.count
        needsCheckpointTrackLogReset = false
        latestAcceptedLocationSample = nil
        latestFilteredSpeedForAutoPause = 0

        if let altimeterStream {
            startAltimeterTask(altimeterStream)
        }

        liveState.heartRateSessionStatus = .connecting
        _ = try? await workoutService.requestAuthorization()
        do {
            let workoutStream = try await workoutService.startOutdoorCyclingWorkout(startDate: resumeNow)
            liveState.heartRateSessionStatus = await workoutService.currentHeartRateSessionStatus()
            startWorkoutTask(workoutStream)
        } catch {
            let currentStatus = await workoutService.currentHeartRateSessionStatus()
            if case .unavailable = currentStatus {
                liveState.heartRateSessionStatus = currentStatus
            } else {
                liveState.heartRateSessionStatus = .unavailable(error.localizedDescription)
            }
        }

        startLocationTask(locationStream)
        await startCadenceMonitoringIfPaired(using: checkpoint.settings)
        enqueueVoiceCue(.autoResumed)

        let rideID = liveState.rideID
        let initialActivityState = makeLiveActivityContentState()
        enqueueLiveActivityEffect { [liveActivityService] in
            await liveActivityService.start(
                rideID: rideID,
                startDate: checkpoint.startDate,
                initialState: initialActivityState
            )
        }
        enqueueCheckpointSave(at: resumeNow)

        if autoStartTickLoop {
            startTickerTask()
        }
    }

    /// 直接将断点中已记录的骑行数据整理保存为正式骑行记录，一米不丢。
    @discardableResult
    func finishFromCheckpoint(
        _ checkpoint: RideCheckpoint,
        modelContext: ModelContext,
        customTitle: String? = nil
    ) async throws -> RideRecord {
        guard !isSaving else {
            throw CyclingSessionError.saveInProgress
        }

        isSaving = true
        defer { isSaving = false }

        // 第一时间强制物理断开可能存在的踏频连接，保障传感器正常休眠
        await stopCadenceMonitoringAndDisconnect()

        let audited = auditBeforeSave(
            trackPoints: checkpoint.trackPoints,
            totalDistance: checkpoint.totalDistance,
            movingTime: checkpoint.movingTime,
            elapsedTime: checkpoint.elapsedTime
        )

        let rawEndDate = audited.trackPoints.last?.timestamp ?? checkpoint.savedAt
        let endDate = max(checkpoint.startDate, rawEndDate)

        // 先清扫可能残留的僵尸 HKWorkoutSession 并在 HealthKit 可用时写入 HKWorkout + 500 点分批路线；
        // HealthKit 写入失败仅降级记日志，绝不阻塞本地轨迹与 SwiftData 持久化。
        var savedHealthKitWorkoutUUID: UUID?
        do {
            savedHealthKitWorkoutUUID = try await workoutService.saveRecoveredWorkout(
                startDate: checkpoint.startDate,
                endDate: endDate,
                totalDistanceMeters: audited.totalDistance,
                activeCaloriesKcal: max(0, checkpoint.powerStats.activeCalories),
                trackPoints: audited.trackPoints
            )
        } catch {
            Self.logger.error("Failed to save recovered checkpoint workout to HealthKit: \(error.localizedDescription, privacy: .public)")
            savedHealthKitWorkoutUUID = nil
        }

        let relativePath = try await trackStore.saveTrackPoints(audited.trackPoints, for: checkpoint.rideID)

        let trimmedTitle = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty
            ? RideTitleGenerator.defaultTitle(for: checkpoint.startDate)
            : trimmedTitle

        let rawCheckpointNP: Double? = checkpoint.powerStats.hasActivePowerData
            ? (NormalizedPowerCalculator.calculate(from: audited.trackPoints) ?? checkpoint.powerStats.averagePower)
            : nil
        let checkpointPower = PeakPowerTracker.enforceInvariants(
            averagePower: checkpoint.powerStats.averagePower,
            normalizedPower: rawCheckpointNP,
            maxPower: checkpoint.powerStats.hasActivePowerData ? checkpoint.powerStats.maxPower : nil
        )
        let checkpointAvgHR = checkpoint.heartRateStats.averageHeartRate
        let checkpointMaxHR: Int? = if let maxHR = checkpoint.heartRateStats.maxHeartRate, let avgHR = checkpointAvgHR {
            max(maxHR, avgHR)
        } else {
            checkpoint.heartRateStats.maxHeartRate ?? checkpointAvgHR
        }

        let isTooShortForCloud = RideRecord.shouldExcludeFromCloudSync(
            totalDistance: audited.totalDistance,
            movingTime: audited.movingTime
        )
        let initialSyncStatus: RideSyncStatus = isTooShortForCloud ? .localOnly : .pendingUpload
        let checkpointCadence = CadenceMetricsProcessor.summarize(trackPoints: audited.trackPoints)

        let record = RideRecord(
            id: checkpoint.rideID,
            title: resolvedTitle,
            startDate: checkpoint.startDate,
            endDate: endDate,
            totalDistance: audited.totalDistance,
            movingTime: audited.movingTime,
            elapsedTime: audited.elapsedTime,
            totalElevationGain: max(0, checkpoint.totalElevationGain),
            totalElevationLoss: max(0, checkpoint.totalElevationLoss),
            averageMovingSpeed: audited.averageMovingSpeed,
            maxSpeed: max(max(0, checkpoint.maxSpeed), audited.averageMovingSpeed),
            averageHeartRate: checkpointAvgHR,
            maxHeartRate: checkpointMaxHR,
            averagePower: checkpointPower.averagePower,
            maxPower: checkpointPower.maxPower,
            normalizedPowerWatts: checkpointPower.normalizedPower,
            activeCalories: max(0, checkpoint.powerStats.activeCalories),
            heartRateZoneSeconds: checkpoint.heartRateStats.zoneSeconds,
            trackFileRelativePath: relativePath,
            trackPointCount: audited.trackPoints.count,
            healthKitWorkoutUUID: savedHealthKitWorkoutUUID,
            syncStatus: initialSyncStatus,
            updatedAt: nowProvider(),
            averageCadence: checkpointCadence.averageCadence,
            maxCadence: checkpointCadence.maxCadence
        )

        modelContext.insert(record)
        try modelContext.save()
        checkpointedTrackPointCount = 0
        needsCheckpointTrackLogReset = true
        try? await checkpointStore.clearCheckpoint()

        let settings = checkpoint.settings
        if !isTooShortForCloud, settings.enableAutoSync, settings.hasConfiguredServer {
            let service = syncService
            pendingSyncEffectTask = Task { @MainActor in
                _ = await service.upload(
                    ride: record,
                    trackPoints: audited.trackPoints,
                    settings: settings
                )
            }
        }

        return record
    }

    /// 主动舍弃未结束的断点文件。
    func discardPendingCheckpoint() async {
        try? await checkpointStore.clearCheckpoint()
    }

    /// 推进一次 1 秒驱动循环（由内部定时器自动触发，亦可由确定性单元测试显式驱动）。
    func stepTick(at tickDate: Date) {
        guard liveState.state.isActiveSession else { return }

        let referenceDate = lastTickDate ?? liveState.startDate ?? tickDate
        let dt = max(0, tickDate.timeIntervalSince(referenceDate))
        lastTickDate = tickDate

        advanceTimeAndPower(at: tickDate, dt: dt, recordTrackPoint: dt > 0)
        enqueueLiveActivityUpdate(at: tickDate, force: false)

        let checkpointReference = lastCheckpointDate ?? liveState.startDate ?? tickDate
        if lastCheckpointDate == nil || tickDate.timeIntervalSince(checkpointReference) >= Self.checkpointIntervalSeconds {
            lastCheckpointDate = tickDate
            enqueueCheckpointSave(at: tickDate)
        }
    }

    /// 等待当前排队中的 HealthKit 控制副作用、踏频副作用、心率唤醒、语音播报、实时活动、断点落盘与后台同步任务完成（便于确定性测试断言）。
    func flushPendingEffects() async {
        await pendingWorkoutEffectTask?.value
        await pendingCadenceEffectTask?.value
        await pendingHeartRateWakeupTask?.value
        await pendingVoiceEffectTask?.value
        await pendingLiveActivityTask?.value
        await pendingCheckpointTask?.value
        await pendingSyncEffectTask?.value
    }

    // MARK: - 传感器流消费

    private func startLocationTask(_ stream: AsyncStream<LocationTelemetrySample>) {
        locationTask = Task { @MainActor [weak self] in
            for await sample in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleLocationSample(sample)
            }
        }
    }

    private func startAltimeterTask(_ stream: AsyncStream<AltimeterSample>) {
        altimeterTask = Task { @MainActor [weak self] in
            for await sample in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleAltimeterSample(sample)
            }
        }
    }

    private func startWorkoutTask(_ stream: AsyncStream<WorkoutMetricsSample>) {
        workoutTask = Task { @MainActor [weak self] in
            for await sample in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleWorkoutSample(sample)
            }
        }
    }

    private func startCadenceMonitoringIfPaired(using settings: RideSettings) async {
        // 防串连与零打扰铁律：未绑定踏频传感器时绝不触碰 CoreBluetooth（零初始化、零扫描、零弹窗）
        guard let boundSensor = settings.pairedCadenceSensor else {
            isCadenceMonitoringActive = false
            hasReceivedRawCrankPacket = false
            return
        }

        isCadenceMonitoringActive = true
        hasReceivedRawCrankPacket = false
        liveState.cadenceBatteryLevel = boundSensor.lastBatteryLevel
        liveState.cadenceConnectionState = .connecting

        await cadenceService.setBatteryLevelHandler { [weak self] level, updatedAt in
            Task { @MainActor [weak self] in
                self?.handleCadenceBatteryUpdate(level: level, updatedAt: updatedAt)
            }
        }

        do {
            let cadenceStream = try await cadenceService.startSessionMonitoring(for: boundSensor)
            startCadenceTask(cadenceStream)
        } catch {
            Self.logger.warning("Failed to start BLE cadence monitoring: \(error.localizedDescription, privacy: .public)")
            liveState.cadenceConnectionState = .disconnected
            isCadenceMonitoringActive = false
            await cadenceService.setBatteryLevelHandler(nil)
        }
    }

    private func startCadenceTask(_ stream: AsyncStream<CadenceTelemetrySample>) {
        cadenceTask?.cancel()
        cadenceTask = Task { @MainActor [weak self] in
            for await sample in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleCadenceSample(sample)
            }
        }
    }

    private func stopCadenceMonitoringAndDisconnect() async {
        cadenceTask?.cancel()
        cadenceTask = nil
        if isCadenceMonitoringActive {
            await cadenceService.setBatteryLevelHandler(nil)
        }
        await cadenceService.disconnect()
        isCadenceMonitoringActive = false
        hasReceivedRawCrankPacket = false
        liveState.cadenceConnectionState = .disconnected
        liveState.currentCadence = nil
    }

    private func resetCadenceAnchorForPauseOrResume() {
        cadenceProcessor.resetAnchorForResumeOrReconnect()
        liveState.currentCadence = nil
        guard isCadenceMonitoringActive else { return }
        enqueueCadenceEffect { [cadenceService] in
            await cadenceService.resetCadenceAnchor()
        }
    }

    private func handleCadenceSample(_ sample: CadenceTelemetrySample) {
        guard liveState.state.isActiveSession else { return }

        liveState.cadenceConnectionState = sample.connectionState
        if let battery = sample.batteryLevel {
            handleCadenceBatteryUpdate(level: battery, updatedAt: sample.timestamp)
        }

        if sample.didReconnect {
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            liveState.currentCadence = nil
        }

        switch sample.connectionState {
        case .wrongModeSpeedOnly, .bluetoothUnavailable, .disconnected, .connecting, .scanning:
            // 任何非在线态均立即重锚并清空瞬时踏频，杜绝断连期间残留旧踏频或误写 0 RPM 污染功率与轨迹
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            liveState.currentCadence = nil
            return
        case .connected:
            break
        }

        guard liveState.state == .riding else { return }

        if let crankMeasurement = sample.crankMeasurement {
            hasReceivedRawCrankPacket = true
            let snapshot = cadenceProcessor.ingest(crankMeasurement, at: sample.timestamp)
            applyCadenceSnapshot(snapshot)
        } else if !hasReceivedRawCrankPacket, let current = sample.currentCadence {
            liveState.currentCadence = current
            if let avg = sample.averageCadence {
                liveState.averageCadence = avg
            }
            if let peak = sample.maxCadence {
                liveState.maxCadence = peak
            }
        }
    }

    private func handleCadenceBatteryUpdate(level: Int, updatedAt: Date) {
        let clamped = min(100, max(0, level))
        liveState.cadenceBatteryLevel = clamped
        guard var sensor = currentSettings.pairedCadenceSensor else { return }
        if sensor.lastBatteryLevel != clamped || sensor.lastBatteryUpdatedAt != updatedAt {
            sensor.lastBatteryLevel = clamped
            sensor.lastBatteryUpdatedAt = updatedAt
            currentSettings.pairedCadenceSensor = sensor
            onSettingsCalibrated?(currentSettings)
        }
    }

    private func startTickerTask() {
        tickerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                do {
                    try await Task.sleep(for: self.tickInterval)
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                self.stepTick(at: self.nowProvider())
            }
        }
    }

    private func handleLocationSample(_ sample: LocationTelemetrySample) {
        guard liveState.state.isActiveSession else { return }
        guard liveState.state != .manualPaused else { return }

        let result = locationProcessor.process(sample, receivedAt: nowProvider())
        guard result.accepted else { return }

        latestAcceptedLocationSample = result.sample
        liveState.gpsHorizontalAccuracy = result.sample.horizontalAccuracy
        latestFilteredSpeedForAutoPause = result.smoothedSpeed

        let effectiveTotalDistance: Double
        if liveState.state == .riding {
            liveState.totalDistance += result.distanceDelta
            effectiveTotalDistance = liveState.totalDistance
            liveState.currentSpeed = result.smoothedSpeed
            if result.isMoving {
                liveState.maxSpeed = peakSpeedTracker.record(
                    speed: result.smoothedSpeed,
                    at: result.sample.timestamp
                )
            }
            if liveState.movingTime > 0 {
                liveState.averageMovingSpeed = liveState.totalDistance / liveState.movingTime
            }
        } else {
            effectiveTotalDistance = liveState.totalDistance
            liveState.currentSpeed = 0
        }

        let altSnapshot = altitudeProcessor.processLocationSample(
            result.sample,
            totalDistance: effectiveTotalDistance,
            smoothedSpeed: result.smoothedSpeed
        )
        applyAltitudeSnapshot(altSnapshot)
    }

    private func handleAltimeterSample(_ sample: AltimeterSample) {
        guard liveState.state == .riding else { return }
        let altSnapshot = altitudeProcessor.processAltimeterSample(sample)
        applyAltitudeSnapshot(altSnapshot)
    }

    private func handleWorkoutSample(_ sample: WorkoutMetricsSample) {
        guard liveState.state.isActiveSession else { return }

        if let bpm = sample.heartRate, bpm > 0 {
            heartRateStallWatchdog.recordHeartRateReceived()
            if liveState.heartRateSessionStatus != .active {
                liveState.heartRateSessionStatus = .active
            }
        }

        let hrSnapshot = heartRateProcessor.process(sample)
        applyHeartRateSnapshot(hrSnapshot)

        if let calories = sample.activeCalories {
            let powerSnapshot = powerEstimator.updateHealthKitCalories(calories)
            liveState.activeCalories = powerSnapshot.activeCalories
        }
    }

    // MARK: - 核心时间轴、自动启停与切片逻辑

    private func advanceTimeAndPower(
        at tickDate: Date,
        dt: TimeInterval,
        recordTrackPoint: Bool
    ) {
        liveState.elapsedTime += dt

        if liveState.state == .riding {
            liveState.movingTime += dt
            liveState.averageMovingSpeed = liveState.movingTime > 0
                ? (liveState.totalDistance / liveState.movingTime)
                : 0
        }

        let hrSnapshot = heartRateProcessor.evaluateStaleness(at: tickDate)
        applyHeartRateSnapshot(hrSnapshot)

        if case .unavailable = liveState.heartRateSessionStatus {
            // 会话不可用（无权限或启动彻底失败），跳过断流自检唤醒
        } else if heartRateStallWatchdog.evaluate(
            rideState: liveState.state,
            dt: dt,
            now: tickDate,
            lastHeartRateTimestamp: hrSnapshot.lastHeartRateTimestamp
        ) {
            enqueueHeartRateWakeup()
        }

        var didAutoResumeThisTick = false
        if liveState.state == .riding || liveState.state == .autoPaused {
            let speedForAutoPause = liveState.state == .riding
                ? liveState.currentSpeed
                : latestFilteredSpeedForAutoPause
            let coordinate = latestAcceptedLocationSample.map(GeoCoordinate.init)

            let transition = autoPauseController.evaluate(
                currentState: liveState.state,
                smoothedSpeed: speedForAutoPause,
                coordinate: coordinate,
                timestamp: tickDate
            )
            switch transition {
            case .autoPause:
                transitionToAutoPaused(at: tickDate)
            case .autoResume:
                didAutoResumeThisTick = true
                transitionFromAutoPausedToRiding(at: tickDate)
            case .none:
                break
            }
        }

        if liveState.state == .riding {
            // 1Hz 踏频滑行超时推进：仅在传感器在线且已收到曲柄包时触发 3 秒归零，同时保护非零均值与峰值
            if isCadenceMonitoringActive
                && liveState.cadenceConnectionState == .connected
                && hasReceivedRawCrankPacket {
                let cadenceSnapshot = cadenceProcessor.tick(at: tickDate)
                applyCadenceSnapshot(cadenceSnapshot)
            }

            // 自动恢复首拍限制时间步，避免暂停期间大时间间隔带入虚假机械功与加速动能脉冲
            let effectivePowerDt = didAutoResumeThisTick ? min(dt, 1.0) : dt
            let activeCadenceForPower: Int? = (isCadenceMonitoringActive && liveState.cadenceConnectionState == .connected)
                ? liveState.currentCadence
                : nil
            let powerSnapshot = powerEstimator.updateRiding(
                speedMetersPerSecond: liveState.currentSpeed,
                gradePercent: liveState.currentGrade,
                altitudeMeters: liveState.currentAltitude,
                cadence: activeCadenceForPower,
                dt: effectivePowerDt
            )
            applyPowerSnapshot(powerSnapshot)

            if recordTrackPoint, let location = latestAcceptedLocationSample {
                let point = TrackPoint(
                    timestamp: tickDate,
                    latitude: location.latitude,
                    longitude: location.longitude,
                    altitude: liveState.currentAltitude,
                    horizontalAccuracy: location.horizontalAccuracy,
                    speed: liveState.currentSpeed,
                    heartRate: liveState.currentHeartRate,
                    estimatedPower: activeCadenceForPower == 0 ? 0 : liveState.currentPower,
                    grade: liveState.currentGrade,
                    distanceFromStart: liveState.totalDistance,
                    cadence: activeCadenceForPower
                )
                liveState.trackPoints.append(point)
            }
        } else {
            liveState.currentPower = 0
        }
    }

    private func transitionToAutoPaused(at date: Date) {
        liveState.state = .autoPaused
        liveState.currentSpeed = 0
        liveState.currentPower = 0
        liveState.currentGrade = 0

        altitudeProcessor.resetGradeWindow()
        peakSpeedTracker.clearWindow()
        let hrSnapshot = heartRateProcessor.pause(at: date)
        applyHeartRateSnapshot(hrSnapshot)
        resetCadenceAnchorForPauseOrResume()
        powerEstimator.pause()

        enqueueWorkoutEffect { [workoutService] in
            try? await workoutService.pauseWorkout()
        }
        enqueueVoiceCue(.autoPaused)
        enqueueLiveActivityUpdate(at: date, force: true)
        enqueueCheckpointSave(at: date)
    }

    private func transitionFromAutoPausedToRiding(at date: Date) {
        liveState.state = .riding
        liveState.currentSpeed = latestFilteredSpeedForAutoPause
        liveState.currentGrade = 0

        // 自动恢复首拍重锚定位置与速度滤波器，彻底隔绝暂停期间的步行位移与历史滤波惯性
        locationProcessor.reanchor(
            at: latestAcceptedLocationSample,
            initialSpeed: latestFilteredSpeedForAutoPause
        )
        altitudeProcessor.resetGradeWindow()
        peakSpeedTracker.clearWindow()
        let hrSnapshot = heartRateProcessor.resume(at: date)
        applyHeartRateSnapshot(hrSnapshot)
        resetCadenceAnchorForPauseOrResume()
        powerEstimator.resume()

        enqueueWorkoutEffect { [workoutService] in
            try? await workoutService.resumeWorkout()
        }
        enqueueVoiceCue(.autoResumed)
        enqueueLiveActivityUpdate(at: date, force: true)
        enqueueCheckpointSave(at: date)
    }

    // MARK: - 状态同步与任务管理

    private func resetSessionState(
        settings: RideSettings,
        startDate: Date,
        supportsBarometer: Bool? = nil
    ) {
        liveState.reset()
        liveState.rideID = UUID()
        liveState.startDate = startDate
        liveState.state = .riding
        lastTickDate = startDate
        lastCheckpointDate = startDate
        checkpointedTrackPointCount = 0
        needsCheckpointTrackLogReset = true
        latestAcceptedLocationSample = nil
        latestFilteredSpeedForAutoPause = 0
        resetAllProcessors(
            settings: settings,
            supportsBarometer: supportsBarometer ?? altimeterService.isRelativeAltitudeAvailable
        )
    }

    private func resetAllProcessors(
        settings: RideSettings,
        supportsBarometer: Bool? = nil
    ) {
        locationProcessor.reset()
        peakSpeedTracker.reset()
        altitudeProcessor = AltitudeGradeProcessor(
            supportsBarometer: supportsBarometer ?? altimeterService.isRelativeAltitudeAvailable
        )
        heartRateProcessor = HeartRateMetricsProcessor(settings: settings)
        heartRateStallWatchdog.reset()
        cadenceProcessor.reset()
        hasReceivedRawCrankPacket = false
        powerEstimator = PowerCalorieEstimator(settings: settings)
        autoPauseController = AutoPauseController(settings: settings)
    }

    private func applyCadenceSnapshot(_ snapshot: CadenceMetricsSnapshot) {
        liveState.currentCadence = snapshot.currentCadence
        liveState.averageCadence = snapshot.averageCadence
        liveState.maxCadence = snapshot.maxCadence
    }

    private func enqueueCadenceEffect(_ operation: @escaping @Sendable () async -> Void) {
        let previous = pendingCadenceEffectTask
        pendingCadenceEffectTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private func applyAltitudeSnapshot(_ snapshot: AltitudeGradeSnapshot) {
        liveState.currentAltitude = snapshot.currentAltitude
        liveState.totalElevationGain = snapshot.totalElevationGain
        liveState.totalElevationLoss = snapshot.totalElevationLoss
        liveState.currentGrade = snapshot.currentGrade
    }

    private func applyHeartRateSnapshot(_ snapshot: HeartRateMetricsSnapshot) {
        liveState.currentHeartRate = snapshot.currentHeartRate
        liveState.averageHeartRate = snapshot.averageHeartRate
        liveState.maxHeartRate = snapshot.maxHeartRate
        liveState.heartRateZoneSeconds = snapshot.zoneSeconds
        liveState.heartRateSignalStatus = snapshot.signalStatus
    }

    private func applyPowerSnapshot(_ snapshot: PowerCalorieSnapshot) {
        liveState.currentPower = snapshot.currentPower
        liveState.averagePower = snapshot.averagePower
        liveState.maxPower = snapshot.maxPower
        liveState.activeCalories = snapshot.activeCalories
    }

    private func enqueueWorkoutEffect(_ operation: @escaping @Sendable () async -> Void) {
        let previous = pendingWorkoutEffectTask
        pendingWorkoutEffectTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private func enqueueHeartRateWakeup() {
        guard pendingHeartRateWakeupTask == nil else { return }
        let service = workoutService
        pendingHeartRateWakeupTask = Task { @MainActor [weak self] in
            defer { self?.pendingHeartRateWakeupTask = nil }
            guard !Task.isCancelled else { return }
            _ = await service.refreshHeartRateCollectionIfStalled()
            guard !Task.isCancelled, let self, self.liveState.state.isActiveSession else { return }
            let updatedStatus = await service.currentHeartRateSessionStatus()
            if updatedStatus != .idle {
                self.liveState.heartRateSessionStatus = updatedStatus
            }
        }
    }

    private func enqueueVoiceCue(_ cue: VoiceCue) {
        let mode = currentSettings.audioCueMode
        let previous = pendingVoiceEffectTask
        pendingVoiceEffectTask = Task { [voiceService] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await voiceService.announce(cue, mode: mode)
        }
    }

    private func enqueueLiveActivityEffect(_ operation: @escaping @Sendable () async -> Void) {
        let previous = pendingLiveActivityTask
        pendingLiveActivityTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private func enqueueLiveActivityUpdate(at timestamp: Date, force: Bool) {
        let contentState = makeLiveActivityContentState()
        enqueueLiveActivityEffect { [liveActivityService] in
            await liveActivityService.update(
                state: contentState,
                timestamp: timestamp,
                force: force
            )
        }
    }

    private func makeLiveActivityContentState() -> RideActivityAttributes.ContentState {
        let status: RideActivityStatus
        switch liveState.state {
        case .autoPaused:
            status = .autoPaused
        case .manualPaused:
            status = .manualPaused
        case .riding, .idle, .finished:
            status = .riding
        }

        let isHeartRateValid = liveState.heartRateSignalStatus == .active && liveState.currentHeartRate != nil
        let validHeartRate = isHeartRateValid ? liveState.currentHeartRate : nil
        let zone = validHeartRate.flatMap { bpm in
            RideActivityHeartRateZone(rawValue: currentSettings.heartRateZone(for: bpm).rawValue)
        }

        return RideActivityAttributes.ContentState(
            currentSpeedKmh: max(0, liveState.currentSpeed * 3.6),
            averageSpeedKmh: max(0, liveState.averageMovingSpeed * 3.6),
            heartRateBpm: validHeartRate,
            isHeartRateValid: isHeartRateValid,
            heartRateZone: zone,
            distanceKm: max(0, liveState.totalDistance / 1000.0),
            movingTimeSeconds: max(0, Int(liveState.movingTime.rounded(.down))),
            estimatedPowerWatts: max(0, Int(liveState.currentPower.rounded())),
            status: status
        )
    }

    private func enqueueCheckpointSave(at timestamp: Date) {
        let totalCount = liveState.trackPoints.count
        let safeStartIndex = min(checkpointedTrackPointCount, totalCount)
        let deltaPoints: [TrackPoint] = safeStartIndex < totalCount
            ? Array(liveState.trackPoints[safeStartIndex..<totalCount])
            : []
        checkpointedTrackPointCount = totalCount
        let shouldResetTrackLog = needsCheckpointTrackLogReset
        needsCheckpointTrackLogReset = false

        let metadata = makeCheckpointMetadata(at: timestamp, trackPointCount: totalCount)
        lastCheckpointDate = timestamp
        let store = checkpointStore
        let previous = pendingCheckpointTask
        pendingCheckpointTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            try? await store.saveCheckpoint(
                metadata: metadata,
                appendingTrackPoints: deltaPoints,
                resetTrackLog: shouldResetTrackLog
            )
        }
    }

    private func makeCheckpointMetadata(
        at timestamp: Date,
        trackPointCount: Int
    ) -> RideCheckpointMetadata {
        RideCheckpointMetadata(
            rideID: liveState.rideID,
            startDate: liveState.startDate ?? timestamp,
            savedAt: timestamp,
            state: liveState.state,
            trackPointCount: trackPointCount,
            movingTime: liveState.movingTime,
            elapsedTime: liveState.elapsedTime,
            totalDistance: liveState.totalDistance,
            totalElevationGain: liveState.totalElevationGain,
            totalElevationLoss: liveState.totalElevationLoss,
            currentAltitude: liveState.currentAltitude,
            maxSpeed: liveState.maxSpeed,
            heartRateStats: heartRateProcessor.exportCheckpointStats(),
            powerStats: powerEstimator.exportCheckpointStats(),
            settings: currentSettings
        )
    }

    private struct SaveAuditResult {
        let trackPoints: [TrackPoint]
        let totalDistance: Double
        let movingTime: TimeInterval
        let elapsedTime: TimeInterval
        let averageMovingSpeed: Double
    }

    /// 保存前轻量终审：
    /// 1. 过滤时间倒退/重复时间戳点，确保轨迹时间戳严格单调递增；
    /// 2. 修正单调累计里程与首尾总距离一致性；
    /// 3. 确保 `elapsedTime >= movingTime >= 0` 与 `averageMovingSpeed == totalDistance / movingTime` 数学自洽。
    private func auditBeforeSave(
        trackPoints: [TrackPoint],
        totalDistance: Double,
        movingTime: TimeInterval,
        elapsedTime: TimeInterval
    ) -> SaveAuditResult {
        var sanitizedPoints: [TrackPoint] = []
        sanitizedPoints.reserveCapacity(trackPoints.count)

        var lastTimestamp: Date?
        var maxPointDistance: Double = 0

        for point in trackPoints {
            guard point.latitude.isFinite, point.longitude.isFinite else { continue }
            if let prevTime = lastTimestamp, point.timestamp <= prevTime {
                continue
            }
            let safePointDistance = point.distanceFromStart.isFinite
                ? max(maxPointDistance, point.distanceFromStart)
                : maxPointDistance
            maxPointDistance = safePointDistance
            lastTimestamp = point.timestamp

            if safePointDistance == point.distanceFromStart {
                sanitizedPoints.append(point)
            } else {
                sanitizedPoints.append(
                    TrackPoint(
                        timestamp: point.timestamp,
                        latitude: point.latitude,
                        longitude: point.longitude,
                        altitude: point.altitude,
                        horizontalAccuracy: point.horizontalAccuracy,
                        speed: point.speed,
                        heartRate: point.heartRate,
                        estimatedPower: point.estimatedPower,
                        grade: point.grade,
                        distanceFromStart: safePointDistance,
                        cadence: point.cadence
                    )
                )
            }
        }

        let safeMovingTime = movingTime.isFinite ? max(0, movingTime) : 0
        let safeElapsedTime = elapsedTime.isFinite ? max(safeMovingTime, elapsedTime) : safeMovingTime
        let rawDistance = totalDistance.isFinite ? max(0, totalDistance) : 0
        let auditedDistance = max(rawDistance, maxPointDistance)
        let auditedAverageSpeed = safeMovingTime > 0 ? (auditedDistance / safeMovingTime) : 0

        return SaveAuditResult(
            trackPoints: sanitizedPoints,
            totalDistance: auditedDistance,
            movingTime: safeMovingTime,
            elapsedTime: safeElapsedTime,
            averageMovingSpeed: auditedAverageSpeed
        )
    }

    private func stopStreamAndTickerTasks() {
        tickerTask?.cancel()
        tickerTask = nil

        locationTask?.cancel()
        locationTask = nil

        altimeterTask?.cancel()
        altimeterTask = nil

        workoutTask?.cancel()
        workoutTask = nil

        cadenceTask?.cancel()
        cadenceTask = nil

        pendingHeartRateWakeupTask?.cancel()
        pendingHeartRateWakeupTask = nil
    }

    private func cancelAllTasks() {
        stopStreamAndTickerTasks()

        pendingWorkoutEffectTask?.cancel()
        pendingWorkoutEffectTask = nil

        pendingCadenceEffectTask?.cancel()
        pendingCadenceEffectTask = nil

        pendingVoiceEffectTask?.cancel()
        pendingVoiceEffectTask = nil

        pendingLiveActivityTask?.cancel()
        pendingLiveActivityTask = nil

        pendingCheckpointTask?.cancel()
        pendingCheckpointTask = nil
    }
}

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
    static let checkpointIntervalSeconds: TimeInterval = 30.0
    /// 超过该时长未收到新有效定位点即判定为 GPS 丢星/长隧道态：衰减瞬时速度与坡度并停止追加入口重复轨迹点。
    static let gpsSignalStalenessThresholdSeconds: TimeInterval = 5.0
    /// Di2 主动按键语音播报防重按抖动节流间隔（秒），保护在途云端 TTS 合成不被误连按取消。
    static let di2AnnouncementThrottleSeconds: TimeInterval = 2.0
    /// 电变开骑低电量提醒阈值（唯一数据源收口至 `BLEDeviceConnectionGuard.BatteryReadPolicy.directPrimary`）。
    static let lowDi2BatteryThresholdPercent: Int = BLEDeviceConnectionGuard.BatteryReadPolicy.directPrimary.lowBatteryWarningThresholdPercent
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "CyclingSession")

    let liveState: LiveRideState

    private(set) var currentSettings: RideSettings = .default
    private var hasSyncedLatestPreferences = false
    private(set) var lastErrorMessage: String?
    private(set) var isSaving = false
    /// 若 `finishRide` 在停止传感器与结算指标后因本地落盘异常失败，标记存在待重试的已结算快照。
    private(set) var hasPendingFinalizedRide = false
    /// 尚未恢复/保存/丢弃的崩溃断点（存在期间阻断 `startRide` 静默覆盖 `ActiveRideCheckpoint.json`）。
    private(set) var pendingUnrecoveredCheckpoint: RideCheckpoint?
    private var isStarting = false
    /// 当前活跃 `HKWorkoutSession` 的起始时刻（正常开骑等于 `startDate`，崩溃热恢复等于 `resumeNow`，用于对齐路线与距离避免翻倍均速）。
    @ObservationIgnored private var currentWorkoutSegmentStartDate: Date?
    /// 单调递增会话世代号（每次 `startRide` / `resumeFromCheckpoint` / `finishRide` / `discardRide` 递增），
    /// 用于在异步启动管线的每个 `await` 后拦截过期启动，彻底杜绝启动重入与跨世代误清理。
    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var activeStartupWaiters: [CheckedContinuation<Void, Never>] = []
    /// 当骑行实测触发自适应心率基线校准更新时回调上层持久化 `RideSettingsStore`。
    var onSettingsCalibrated: ((RideSettings) -> Void)?

    private let locationService: any LocationTrackingServiceProtocol
    private let altimeterService: any AltimeterServiceProtocol
    private let workoutService: any HeartRateWorkoutServiceProtocol
    private let cadenceService: any CadenceSensorServiceProtocol
    private let di2Service: any Di2ControllerServiceProtocol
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
    private var wasGpsSignalStale: Bool = false
    private var isCadenceMonitoringActive: Bool = false
    private var isDi2MonitoringActive: Bool = false
    private var isApplicationInBackground: Bool = false
    private var isBarometerEnabledForSession: Bool = false
    private var isAltimeterPausedForManualPause: Bool = false
    @ObservationIgnored private var altimeterLifecycleGeneration: UInt64 = 0
    private var hasAnnouncedLowDi2BatteryInCurrentRide: Bool = false
    private var lastDi2MetricsAnnouncementDate: Date?
    private var hasReceivedRawCrankPacket: Bool = false
    /// 自动暂停期间专用的踏频唤醒监测器（隔离于整场均值/峰值统计，避免污染非零均踏频）。
    private var autoPauseCadenceMonitor = CadenceMetricsProcessor()
    private var autoPauseDirectCadence: Int?
    private var hasAutoPauseRawCrankPacket: Bool = false
    /// 红灯短停对称语音防抖状态：记录连续 `.autoPaused` 起点及当前暂停段是否已实际播报自动暂停。
    @ObservationIgnored private var autoPauseEpisodeStartDate: Date?
    @ObservationIgnored private var hasAnnouncedAutoPauseForCurrentEpisode: Bool = false
    /// 进入结束结算弹窗时锁存的真实停骑时间戳与耗时快照，防止用户在结算页停留 20–90s 将 `ride.endDate` 推入心率恢复窗口。
    @ObservationIgnored private var pendingFinishSheetStopDate: Date?
    @ObservationIgnored private var pendingFinishSheetElapsedTime: TimeInterval?
    /// `finishRide` 结算但尚未成功落盘的快照缓存，支持落盘异常后幂等重试而绝不报错 `.sessionNotActive`。
    @ObservationIgnored private var pendingFinalizedRide: PendingFinalizedRide?
    /// `finishFromCheckpoint` 结算但尚未成功落盘的快照缓存（含已写入的 `healthKitWorkoutUUID`），防止失败重试向 Apple 健康重复写入多条锻炼。
    @ObservationIgnored private var pendingFinalizedCheckpoint: PendingFinalizedRide?

    private struct PendingFinalizedRide {
        let rideID: UUID
        let startDate: Date
        let endDate: Date
        let trackPoints: [TrackPoint]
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
        let healthKitWorkoutUUID: UUID?
        let averageCadence: Int?
        let maxCadence: Int?
        let isTooShortForCloud: Bool
        let settings: RideSettings
        let shouldSyncProfile: Bool
    }

    private var tickerTask: Task<Void, Never>?
    private var locationTask: Task<Void, Never>?
    private var altimeterTask: Task<Void, Never>?
    private var workoutTask: Task<Void, Never>?
    private var cadenceTask: Task<Void, Never>?
    private var di2Task: Task<Void, Never>?
    private var pendingWorkoutEffectTask: Task<Void, Never>?
    private var pendingLocationEffectTask: Task<Void, Never>?
    private var pendingAltimeterEffectTask: Task<Void, Never>?
    private var pendingCadenceEffectTask: Task<Void, Never>?
    private var pendingDi2EffectTask: Task<Void, Never>?
    private var pendingHeartRateWakeupTask: Task<Void, Never>?
    private var pendingVoiceEffectTask: Task<Void, Never>?
    private enum PendingLiveActivityCommand: Sendable {
        case start(rideID: UUID, startDate: Date, referenceDate: Date, initialState: RideActivityAttributes.ContentState)
        case update(state: RideActivityAttributes.ContentState, timestamp: Date, force: Bool)
    }

    private var liveActivityWorkerTask: Task<Void, Never>?
    private var pendingLiveActivityCommand: PendingLiveActivityCommand?
    private var pendingLiveActivityBackgroundMode: Bool?
    private var lastLiveActivityDispatchedAt: Date?
    private var lastLiveActivityDispatchedStatus: RideActivityStatus?
    private var pendingCheckpointTask: Task<Void, Never>?
    private var pendingSyncEffectTask: Task<Void, Never>?

    /// 默认构造器：注入真实硬件与持久化服务。
    convenience init() {
        self.init(
            liveState: LiveRideState(),
            locationService: CoreLocationTrackingService(),
            altimeterService: CoreMotionAltimeterService(),
            workoutService: HealthKitWorkoutService.shared,
            voiceService: VoiceCueService.shared,
            cadenceService: CoreBluetoothCadenceService.shared,
            di2Service: CoreBluetoothDi2Service.shared,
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
        di2Service: any Di2ControllerServiceProtocol = CoreBluetoothDi2Service.shared,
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
        self.di2Service = di2Service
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
        if pendingUnrecoveredCheckpoint != nil {
            lastErrorMessage = "请先处理未结束的骑行记录"
            return
        }
        isStarting = true
        sessionGeneration &+= 1
        let expectedGeneration = sessionGeneration
        defer { finishStartupLifecycle() }

        lastErrorMessage = nil
        currentSettings = settings
        hasSyncedLatestPreferences = true
        cancelAllTasks()

        guard let (locationStream, altimeterStream) = await startCoreLocationAndAltimeterStreams() else {
            return
        }
        guard sessionGeneration == expectedGeneration else {
            await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
            return
        }

        let startDate = nowProvider()
        currentWorkoutSegmentStartDate = startDate
        isBarometerEnabledForSession = (altimeterStream != nil)
        isAltimeterPausedForManualPause = false
        altimeterLifecycleGeneration &+= 1
        resetSessionState(
            settings: settings,
            startDate: startDate,
            supportsBarometer: altimeterStream != nil
        )

        await startWorkoutAndMonitoringPipeline(
            workoutStartDate: startDate,
            settings: settings,
            locationStream: locationStream,
            altimeterStream: altimeterStream,
            voiceCue: .rideStarted,
            liveActivityStartDate: startDate,
            liveActivityReferenceDate: startDate,
            expectedGeneration: expectedGeneration
        )
    }

    /// 手动暂停骑行（优先级最高，不会触发自动恢复；启动管线未完成前拦截，避免播放「骑行开始」覆盖「已暂停」）。
    func manualPause() {
        guard !isStarting else { return }
        guard liveState.state == .riding || liveState.state == .autoPaused else { return }
        let pauseDate = nowProvider()
        latestFilteredSpeedForAutoPause = 0
        wasGpsSignalStale = false
        autoPauseController.reset()
        resetAutoPauseVoiceDebounce()
        applyPauseTransition(targetState: .manualPaused, voiceCue: .manualPaused, at: pauseDate)
    }

    /// 响应 App 前后台切换：同步动态调整定位精度、Live Activity 后台节流间隔，并在带脏轨迹切入后台时立即刷盘断点。
    func handleApplicationScenePhaseChange(isForeground: Bool) {
        let nextBackground = !isForeground
        let didChange = isApplicationInBackground != nextBackground
        isApplicationInBackground = nextBackground

        enqueueLocationEffect { [locationService] in
            await locationService.setApplicationInForeground(isForeground)
        }

        if didChange {
            pendingLiveActivityBackgroundMode = nextBackground
            startLiveActivityWorkerIfNeeded()
        }

        if nextBackground, liveState.state.isActiveSession {
            let hasDirtyCheckpoint = needsCheckpointTrackLogReset
                || liveState.trackPoints.count > checkpointedTrackPointCount
            if hasDirtyCheckpoint, (!liveState.trackPoints.isEmpty || liveState.movingTime > 0) {
                enqueueCheckpointSave(at: nowProvider())
            }
        }
    }

    /// 打开结束结算弹窗时锁存真实停骑时间戳，并静默将 `.autoPaused` 冻结为 `.manualPaused`，
    /// 既防止弹窗后方定位波动意外触发自动恢复，也避免用户在结算页停留 20–90s 将 `ride.endDate` 推移进训练后心率恢复期。
    func freezeAutoPauseForFinishSheet() {
        guard liveState.state.isActiveSession else { return }
        let stopDate = nowProvider()
        if pendingFinishSheetStopDate == nil {
            if let lastTick = lastTickDate {
                let trailingDt = max(0, stopDate.timeIntervalSince(lastTick))
                if trailingDt > 0 {
                    liveState.elapsedTime += trailingDt
                    if liveState.state == .riding {
                        liveState.movingTime += trailingDt
                        liveState.averageMovingSpeed = liveState.movingTime > 0
                            ? (liveState.totalDistance / liveState.movingTime)
                            : 0
                    }
                }
            }
            lastTickDate = stopDate
            pendingFinishSheetStopDate = stopDate
            pendingFinishSheetElapsedTime = liveState.elapsedTime
        }
        resetAutoPauseVoiceDebounce()

        guard liveState.state == .autoPaused else { return }
        liveState.state = .manualPaused
        liveState.currentSpeed = 0
        liveState.currentPower = 0
        liveState.currentGrade = 0
        latestFilteredSpeedForAutoPause = 0
        wasGpsSignalStale = false
        autoPauseController.reset()
        resetAutoPauseCadenceMonitor()
        enqueueLocationEffect { [locationService] in
            await locationService.setTrackingPaused(true)
        }
        pauseAltimeterForManualPause()
        enqueueLiveActivityUpdate(at: stopDate, force: true)
    }

    /// 用户取消结束结算弹窗准备继续骑行时，清空已锁存的停骑锚点，恢复正常时间轴推进。
    func clearFinishSheetStopAnchor() {
        pendingFinishSheetStopDate = nil
        pendingFinishSheetElapsedTime = nil
    }

    /// 手动恢复骑行。
    func manualResume() {
        guard !isStarting else { return }
        guard liveState.state == .manualPaused || liveState.state == .autoPaused else { return }

        let resumeDate = nowProvider()
        clearFinishSheetStopAnchor()
        resetAutoPauseVoiceDebounce()
        if let lastTick = lastTickDate {
            let pausedElapsedDelta = max(0, resumeDate.timeIntervalSince(lastTick))
            if pausedElapsedDelta > 0 {
                liveState.elapsedTime += pausedElapsedDelta
            }
        }
        liveState.state = .riding
        lastTickDate = resumeDate
        latestAcceptedLocationSample = nil
        latestFilteredSpeedForAutoPause = 0
        wasGpsSignalStale = false
        resetAutoPauseCadenceMonitor()

        // 重锚定定位坐标、滤波器与海拔/坡度锚点，并过滤早于恢复时刻的旧缓存定位，避免手动暂停期间位移跳变或气压漂移污染里程与爬升
        locationProcessor.reanchor(at: nil, initialSpeed: 0, minimumTimestamp: resumeDate)
        peakSpeedTracker.clearWindow()
        altitudeProcessor.resetAnchorForPauseOrResume()
        liveState.currentGrade = 0
        autoPauseController.reset()
        let hrSnapshot = heartRateProcessor.resume(at: resumeDate)
        applyHeartRateSnapshot(hrSnapshot)
        resetCadenceAnchorForPauseOrResume()
        powerEstimator.resume()

        enqueueLocationEffect { [locationService] in
            await locationService.setTrackingPaused(false)
        }
        resumeAltimeterAfterManualPause()
        enqueueWorkoutEffect { [workoutService] in
            try? await workoutService.resumeWorkout()
        }
        enqueueVoiceCue(.autoResumed)
        enqueueLiveActivityUpdate(at: resumeDate, force: true)
        enqueueCheckpointSave(at: resumeDate)
    }

    /// 结束骑行、持久化本地轨迹切片与 SwiftData `RideRecord`，并保存 HealthKit 体能训练及路线。
    /// 若偶发轨迹写盘或 SwiftData 保存失败，保留已结算快照且不置 `.finished`，允许用户点击重试无损落盘。
    @discardableResult
    func finishRide(
        modelContext: ModelContext,
        customTitle: String? = nil
    ) async throws -> RideRecord {
        guard !isSaving else {
            throw CyclingSessionError.saveInProgress
        }
        guard liveState.state.isActiveSession || pendingFinalizedRide != nil else {
            throw CyclingSessionError.sessionNotActive
        }

        isSaving = true
        defer { isSaving = false }

        let finalized: PendingFinalizedRide
        if let existing = pendingFinalizedRide {
            finalized = existing
        } else {
            sessionGeneration &+= 1
            await waitForInFlightStartupIfNeeded()
            finalized = await finalizeActiveSessionForPersistence()
            pendingFinalizedRide = finalized
            hasPendingFinalizedRide = true
        }

        let relativePath = try await trackStore.saveTrackPoints(finalized.trackPoints, for: finalized.rideID)
        let resolvedTitle = Self.resolveRideTitle(customTitle: customTitle, startDate: finalized.startDate)
        let initialSyncStatus: RideSyncStatus = finalized.isTooShortForCloud ? .localOnly : .pendingUpload

        let record = RideRecord(
            id: finalized.rideID,
            title: resolvedTitle,
            startDate: finalized.startDate,
            endDate: finalized.endDate,
            totalDistance: finalized.totalDistance,
            movingTime: finalized.movingTime,
            elapsedTime: finalized.elapsedTime,
            totalElevationGain: finalized.totalElevationGain,
            totalElevationLoss: finalized.totalElevationLoss,
            averageMovingSpeed: finalized.averageMovingSpeed,
            maxSpeed: finalized.maxSpeed,
            averageHeartRate: finalized.averageHeartRate,
            maxHeartRate: finalized.maxHeartRate,
            averagePower: finalized.averagePower,
            maxPower: finalized.maxPower,
            normalizedPowerWatts: finalized.normalizedPowerWatts,
            activeCalories: finalized.activeCalories,
            heartRateZoneSeconds: finalized.heartRateZoneSeconds,
            trackFileRelativePath: relativePath,
            trackPointCount: finalized.trackPoints.count,
            healthKitWorkoutUUID: finalized.healthKitWorkoutUUID,
            syncStatus: initialSyncStatus,
            updatedAt: finalized.endDate,
            averageCadence: finalized.averageCadence,
            maxCadence: finalized.maxCadence
        )

        modelContext.insert(record)
        do {
            try modelContext.save()
        } catch {
            modelContext.delete(record)
            throw error
        }

        // 仅在轨迹文件与 SwiftData 主表双双成功落盘后，才将状态机置为 `.finished` 并清理断点
        pendingFinalizedRide = nil
        hasPendingFinalizedRide = false
        liveState.state = .finished
        checkpointedTrackPointCount = 0
        needsCheckpointTrackLogReset = true
        try? await checkpointStore.clearCheckpoint()

        enqueueVoiceCue(.rideFinished)
        await pendingVoiceEffectTask?.value
        pendingVoiceEffectTask = nil

        schedulePostSaveSyncIfNeeded(
            record: record,
            trackPoints: finalized.trackPoints,
            isTooShortForCloud: finalized.isTooShortForCloud,
            settings: finalized.settings,
            shouldSyncProfile: finalized.shouldSyncProfile
        )

        return record
    }

    private func finalizeActiveSessionForPersistence() async -> PendingFinalizedRide {
        let rawNow = nowProvider()
        let startDate = liveState.startDate ?? rawNow
        let capturedFinishStopDate = pendingFinishSheetStopDate
        let capturedFinishElapsedTime = pendingFinishSheetElapsedTime
        clearFinishSheetStopAnchor()
        resetAutoPauseVoiceDebounce()

        let segmentStartDate = currentWorkoutSegmentStartDate ?? startDate
        var endDate = capturedFinishStopDate ?? rawNow
        if let lastTrackTimestamp = liveState.trackPoints.last?.timestamp {
            endDate = max(endDate, lastTrackTimestamp)
        }
        endDate = max(endDate, max(startDate, segmentStartDate))

        stopStreamAndTickerTasks()
        // 第一时间强制物理断开踏频与 Di2 蓝牙连接，保障传感器与电变正常进入低功耗休眠
        await pendingCadenceEffectTask?.value
        pendingCadenceEffectTask = nil
        await stopCadenceMonitoringAndDisconnect()
        await pendingDi2EffectTask?.value
        pendingDi2EffectTask = nil
        await stopDi2MonitoringAndDisconnect()

        await pendingCheckpointTask?.value
        pendingCheckpointTask = nil
        pendingLocationEffectTask?.cancel()
        pendingLocationEffectTask = nil
        altimeterLifecycleGeneration &+= 1
        pendingAltimeterEffectTask?.cancel()
        pendingAltimeterEffectTask = nil
        isBarometerEnabledForSession = false
        isAltimeterPausedForManualPause = false
        await locationService.setAuthorizationLossHandler(nil)
        await locationService.stopTracking()
        await altimeterService.stopUpdates()

        // 若由结束结算页冻结停骑锚点，保持 `elapsedTime` 与锚定 `endDate` 严格一致，杜绝结算页停留时间污染总耗时；
        // 否则纯计算结算末段未进入整秒心跳的时间与功率，严禁在收尾阶段触发自动暂停/看门狗/语音/灵动岛/断点写盘等副作用。
        if let capturedFinishElapsedTime, capturedFinishStopDate != nil {
            liveState.elapsedTime = max(liveState.movingTime, capturedFinishElapsedTime)
        } else if let lastTick = lastTickDate {
            let remainingDt = max(0, endDate.timeIntervalSince(lastTick))
            if remainingDt > 0 {
                settleTrailingTimeAndPowerForFinalization(at: endDate, dt: remainingDt)
            }
        }

        await pendingWorkoutEffectTask?.value
        pendingWorkoutEffectTask = nil

        let finalHRSnapshot = heartRateProcessor.finalize(at: endDate)
        applyHeartRateSnapshot(finalHRSnapshot)

        liveState.currentSpeed = 0
        liveState.currentPower = 0

        pendingLiveActivityCommand = nil
        lastLiveActivityDispatchedAt = nil
        lastLiveActivityDispatchedStatus = nil
        await liveActivityWorkerTask?.value
        liveActivityWorkerTask = nil
        await liveActivityService.end(finalState: makeLiveActivityContentState(at: endDate))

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

        // 极短误触记录（< 50m && < 15s）直接丢弃 HealthKit 锻炼，绝不向 Apple 健康写入 0 km / 0 kcal 垃圾锻炼
        // 崩溃热恢复续骑场景仅将恢复后时段 `[currentWorkoutSegmentStartDate, endDate]` 的路线与踏频写入当次 HKWorkoutSession，
        // 避免将崩溃前整段里程压缩到恢复后短时长内导致 Apple 健康速度翻倍。
        let healthKitTrackPoints: [TrackPoint] = if segmentStartDate > startDate {
            audited.trackPoints.filter { $0.timestamp >= segmentStartDate }
        } else {
            audited.trackPoints
        }
        let isTinyAccidentalRide = audited.totalDistance < 50.0 && audited.movingTime < 15.0
        let workoutUUID: UUID?
        if isTinyAccidentalRide {
            await workoutService.discardWorkout()
            workoutUUID = nil
        } else {
            // 先结束并提交 HealthKit 锻炼（刷出系统缓冲样本），随后在落盘前执行 0 心率终极补捞
            workoutUUID = try? await workoutService.finishAndSave(
                endDate: endDate,
                trackPoints: healthKitTrackPoints
            )
        }
        currentWorkoutSegmentStartDate = nil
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
        if !isTinyAccidentalRide,
           RideHeartRateBackfillProcessor.needsBackfill(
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
            }
        }

        // 自适应心率基线校准：检查连续 >= 5 秒实测峰值突破与稳态最低活跃心率反证，并自动推进时间戳同步最新阈值
        let calibrationResult = applyBaselineCalibrationIfNeeded(
            baseSettings: currentSettings,
            trackPoints: finalTrackPoints,
            endDate: endDate,
            zoneSeconds: &resolvedZoneSeconds
        )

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
            movingTime: audited.movingTime,
            trackPointCount: finalTrackPoints.count
        )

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

        return PendingFinalizedRide(
            rideID: liveState.rideID,
            startDate: startDate,
            endDate: endDate,
            trackPoints: finalTrackPoints,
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
            healthKitWorkoutUUID: workoutUUID,
            averageCadence: resolvedAvgCadence,
            maxCadence: resolvedMaxCadence,
            isTooShortForCloud: isTooShortForCloud,
            settings: calibrationResult.settings,
            shouldSyncProfile: calibrationResult.didChangeHeartRateBounds
        )
    }

    /// 骑行保存完成后重置界面状态回待命态，准备下一次骑行。
    func resetToIdle() {
        guard !liveState.state.isActiveSession else { return }
        resetToCleanIdleState()
    }

    /// 清除当前界面错误提示。
    func clearErrorMessage() {
        lastErrorMessage = nil
    }

    /// 将用户在设置页或快捷面板中修改的偏好实时同步到进行中的骑行会话。
    func syncPreferences(_ settings: RideSettings) {
        let previousActiveCadenceUUID = currentSettings.activeCadenceSensor?.peripheralUUID
        let previousActiveDi2UUID = currentSettings.activeDi2Device?.peripheralUUID
        currentSettings = settings
        hasSyncedLatestPreferences = true
        guard liveState.state.isActiveSession else { return }
        autoPauseController.updateSettings(settings)
        powerEstimator.updateSettings(settings)
        heartRateProcessor.updateSettings(settings)

        // 若骑行处于自动暂停态且用户主动关闭自动暂停开关，立即平滑恢复至骑行态，绝不永久卡死
        if liveState.state == .autoPaused, !settings.isAutoPauseEnabled {
            let resumeDate = nowProvider()
            let isGpsFresh = latestAcceptedLocationSample.map {
                resumeDate.timeIntervalSince($0.timestamp) <= Self.gpsSignalStalenessThresholdSeconds
            } ?? false
            autoPauseController.reset()
            transitionFromAutoPausedToRiding(at: resumeDate, isGpsFresh: isGpsFresh)
        }

        // 若骑行中途主动解绑或停用踏频传感器，立即释放连接
        if previousActiveCadenceUUID != nil, settings.activeCadenceSensor == nil, isCadenceMonitoringActive {
            cadenceTask?.cancel()
            cadenceTask = nil
            isCadenceMonitoringActive = false
            hasReceivedRawCrankPacket = false
            resetAutoPauseCadenceMonitor()
            liveState.cadenceConnectionState = .disconnected
            liveState.currentCadence = nil
            enqueueCadenceEffect { [cadenceService] in
                await cadenceService.setBatteryLevelHandler(nil)
                await cadenceService.disconnect()
            }
        } else if let targetCadence = settings.activeCadenceSensor,
                  !isCadenceMonitoringActive || previousActiveCadenceUUID != targetCadence.peripheralUUID {
            // 骑行中途重新启用或更换踏频传感器时重连（受 sessionGeneration 与 UUID 围栏保护）
            let expectedGeneration = sessionGeneration
            let targetUUID = targetCadence.peripheralUUID
            cadenceTask?.cancel()
            cadenceTask = nil
            isCadenceMonitoringActive = true
            hasReceivedRawCrankPacket = false
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            resetAutoPauseCadenceMonitor()
            liveState.cadenceBatteryLevel = targetCadence.lastBatteryLevel
            liveState.cadenceConnectionState = .connecting
            liveState.currentCadence = nil
            enqueueCadenceEffect { [weak self] in
                await self?.reconnectCadenceMidRide(
                    sensor: targetCadence,
                    expectedUUID: targetUUID,
                    expectedGeneration: expectedGeneration
                )
            }
        }

        // 若骑行中途主动解绑或停用 Di2 电变，立即释放连接
        if previousActiveDi2UUID != nil, settings.activeDi2Device == nil, isDi2MonitoringActive {
            di2Task?.cancel()
            di2Task = nil
            isDi2MonitoringActive = false
            liveState.di2ConnectionState = .disconnected
            liveState.di2SecondaryBatteryLevels = []
            liveState.currentDi2Gear = nil
            enqueueDi2Effect { [di2Service] in
                await di2Service.setBatteryLevelHandler(nil)
                await di2Service.disconnect()
            }
        } else if let targetDi2 = settings.activeDi2Device,
                  !isDi2MonitoringActive || previousActiveDi2UUID != targetDi2.peripheralUUID {
            // 骑行中途重新启用或更换 Di2 电变时重连（受 sessionGeneration 与 UUID 围栏保护）
            let expectedGeneration = sessionGeneration
            let targetUUID = targetDi2.peripheralUUID
            di2Task?.cancel()
            di2Task = nil
            isDi2MonitoringActive = true
            liveState.di2BatteryLevel = targetDi2.lastBatteryLevel
            liveState.di2SecondaryBatteryLevels = []
            liveState.di2ConnectionState = .connecting
            liveState.currentDi2Gear = nil
            enqueueDi2Effect { [weak self] in
                await self?.reconnectDi2MidRide(
                    device: targetDi2,
                    expectedUUID: targetUUID,
                    expectedGeneration: expectedGeneration
                )
            }
        }
    }

    /// 彻底放弃当前骑行并释放所有传感器会话、异步任务与状态，不落盘。
    func discardRide() async {
        sessionGeneration &+= 1
        await waitForInFlightStartupIfNeeded()

        pendingFinalizedRide = nil
        hasPendingFinalizedRide = false

        pendingLiveActivityCommand = nil
        lastLiveActivityDispatchedAt = nil
        lastLiveActivityDispatchedStatus = nil
        let inFlightLiveActivityTask = liveActivityWorkerTask
        liveActivityWorkerTask = nil
        let inFlightCheckpointTask = pendingCheckpointTask
        pendingCheckpointTask = nil

        cancelAllTasks()

        // 第一时间强制物理断开踏频与 Di2 蓝牙连接，保障传感器正常休眠
        await stopCadenceMonitoringAndDisconnect()
        await stopDi2MonitoringAndDisconnect()

        await inFlightLiveActivityTask?.value
        await inFlightCheckpointTask?.value
        await liveActivityService.end(finalState: nil)

        altimeterLifecycleGeneration &+= 1
        isBarometerEnabledForSession = false
        isAltimeterPausedForManualPause = false
        await locationService.setAuthorizationLossHandler(nil)
        await locationService.stopTracking()
        await altimeterService.stopUpdates()
        await workoutService.discardWorkout()
        pendingUnrecoveredCheckpoint = nil
        pendingFinalizedCheckpoint = nil
        currentWorkoutSegmentStartDate = nil
        try? await checkpointStore.clearCheckpoint()

        resetToCleanIdleState()
    }

    // MARK: - 崩溃热恢复与断点持久化

    /// 冷启动待命态静默清扫可能残留的孤儿灵动岛/锁屏实时活动。
    func cleanupOrphanedLiveActivityIfIdle() async {
        guard !liveState.state.isActiveSession, !isStarting, !isSaving else { return }
        await liveActivityService.end(finalState: nil)
    }

    /// 检查本地是否存在可恢复的未结束骑行断点（有效轨迹点数 > 0 或移动时长 > 5 秒）。
    func checkPendingCheckpoint() async -> RideCheckpoint? {
        guard let checkpoint = try? await checkpointStore.loadCheckpoint() else {
            pendingUnrecoveredCheckpoint = nil
            return nil
        }
        guard checkpoint.isRecoverable else {
            pendingUnrecoveredCheckpoint = nil
            await liveActivityService.end(finalState: nil)
            try? await checkpointStore.clearCheckpoint()
            return nil
        }
        pendingUnrecoveredCheckpoint = checkpoint
        return checkpoint
    }

    /// 从断点热恢复全部历史轨迹、时间、距离、爬升与传感器状态并继续骑行。
    /// - Note: 保留用户当前最新的实时偏好（语音人声、Di2 键位/速度口径/齿比、蓝牙绑定等），
    ///   绝不再用崩溃前旧 `checkpoint.settings` 整包回滚用户崩溃后修改的新设置。
    func resumeFromCheckpoint(
        _ checkpoint: RideCheckpoint,
        latestSettings: RideSettings? = nil
    ) async {
        guard !liveState.state.isActiveSession, !isStarting, !isSaving else { return }
        isStarting = true
        sessionGeneration &+= 1
        let expectedGeneration = sessionGeneration
        defer { finishStartupLifecycle() }

        lastErrorMessage = nil
        let effectiveSettings: RideSettings
        if let latestSettings {
            effectiveSettings = latestSettings
            currentSettings = latestSettings
            hasSyncedLatestPreferences = true
        } else if hasSyncedLatestPreferences {
            effectiveSettings = currentSettings
        } else {
            effectiveSettings = checkpoint.settingsSnapshot.applying(to: currentSettings)
            currentSettings = effectiveSettings
        }
        cancelAllTasks()

        guard let (locationStream, altimeterStream) = await startCoreLocationAndAltimeterStreams() else {
            return
        }
        guard sessionGeneration == expectedGeneration else {
            await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
            return
        }

        let resumeNow = nowProvider()
        currentWorkoutSegmentStartDate = resumeNow
        isBarometerEnabledForSession = (altimeterStream != nil)
        isAltimeterPausedForManualPause = false
        altimeterLifecycleGeneration &+= 1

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
        liveState.currentLiveCoordinate = checkpoint.trackPoints.last.map {
            GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude)
        }
        liveState.currentSpeed = 0
        liveState.currentPower = 0
        liveState.state = .riding

        locationProcessor.reset(minimumTimestamp: resumeNow)
        locationProcessor.restoreBreakoutState(
            hasBrokenOut: checkpoint.totalDistance >= locationProcessor.configuration.launchBreakoutMinDistance,
            minimumTimestamp: resumeNow
        )
        peakSpeedTracker.restore(peakSpeed: checkpoint.maxSpeed)
        altitudeProcessor = AltitudeGradeProcessor(
            supportsBarometer: altimeterStream != nil
        )
        altitudeProcessor.restoreFromCheckpoint(
            totalElevationGain: checkpoint.totalElevationGain,
            totalElevationLoss: checkpoint.totalElevationLoss,
            currentAltitude: checkpoint.currentAltitude
        )
        heartRateProcessor.restore(from: checkpoint.heartRateStats, settings: effectiveSettings)
        applyHeartRateSnapshot(heartRateProcessor.snapshot())
        cadenceProcessor.restore(
            from: checkpoint.cadenceStats,
            fallbackTrackPoints: checkpoint.trackPoints
        )
        applyCadenceSnapshot(cadenceProcessor.snapshot)
        liveState.currentDi2Gear = checkpoint.lastDi2Gear
        powerEstimator.restore(from: checkpoint.powerStats, settings: effectiveSettings)
        applyPowerSnapshot(powerEstimator.snapshot())
        autoPauseController = AutoPauseController(settings: effectiveSettings)

        resetTransientTrackingState(
            tickDate: resumeNow,
            checkpointDate: resumeNow,
            checkpointedCount: checkpoint.trackPoints.count,
            needsTrackLogReset: false
        )

        await startWorkoutAndMonitoringPipeline(
            workoutStartDate: resumeNow,
            settings: effectiveSettings,
            locationStream: locationStream,
            altimeterStream: altimeterStream,
            voiceCue: .autoResumed,
            liveActivityStartDate: checkpoint.startDate,
            liveActivityReferenceDate: resumeNow,
            expectedGeneration: expectedGeneration
        )
        guard sessionGeneration == expectedGeneration, liveState.state.isActiveSession else {
            return
        }
        pendingUnrecoveredCheckpoint = nil
        pendingFinalizedCheckpoint = nil
        enqueueCheckpointSave(at: resumeNow)
    }

    /// 直接将断点中已记录的骑行数据整理保存为正式骑行记录，一米不丢。
    /// 若首次 HealthKit 写入成功后本地落盘异常失败，缓存已结算快照（含 `healthKitWorkoutUUID`），重试时直接复用绝不重复写入多条 `HKWorkout`。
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

        // 第一时间强制物理断开可能存在的踏频与 Di2 连接，并结束可能残留的崩溃前实时活动
        await stopCadenceMonitoringAndDisconnect()
        await stopDi2MonitoringAndDisconnect()
        await liveActivityService.end(finalState: nil)

        let finalized: PendingFinalizedRide
        if let existing = pendingFinalizedCheckpoint, existing.rideID == checkpoint.rideID {
            finalized = existing
        } else {
            let audited = auditBeforeSave(
                trackPoints: checkpoint.trackPoints,
                totalDistance: checkpoint.totalDistance,
                movingTime: checkpoint.movingTime,
                elapsedTime: checkpoint.elapsedTime
            )

            let rawEndDate = audited.trackPoints.last?.timestamp ?? checkpoint.savedAt
            let endDate = max(checkpoint.startDate, rawEndDate)

            // 极短误触记录（< 50m && < 15s）直接丢弃 HealthKit 锻炼，绝不写入垃圾记录；
            // 正常断点恢复则清扫僵尸会话并写入 HKWorkout + 500 点分批路线（失败降级不阻塞本地保存）。
            let isTinyAccidentalRide = audited.totalDistance < 50.0 && audited.movingTime < 15.0
            var savedHealthKitWorkoutUUID: UUID?
            if isTinyAccidentalRide {
                await workoutService.discardWorkout()
                savedHealthKitWorkoutUUID = nil
            } else {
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
            }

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
                movingTime: audited.movingTime,
                trackPointCount: audited.trackPoints.count
            )
            let fallbackTrackCadence = CadenceMetricsProcessor.summarize(trackPoints: audited.trackPoints)
            let checkpointAverageCadence = checkpoint.cadenceStats?.averageCadence ?? fallbackTrackCadence.averageCadence
            let checkpointMaxCadence: Int? = if let maxCad = checkpoint.cadenceStats?.maxCadence ?? fallbackTrackCadence.maxCadence,
                                                let avgCad = checkpointAverageCadence {
                max(maxCad, avgCad)
            } else {
                checkpoint.cadenceStats?.maxCadence ?? fallbackTrackCadence.maxCadence ?? checkpointAverageCadence
            }
            let baseSettingsForCheckpoint = hasSyncedLatestPreferences
                ? currentSettings
                : checkpoint.settingsSnapshot.applying(to: currentSettings)
            var checkpointZoneSeconds = checkpoint.heartRateStats.zoneSeconds
            let checkpointCalibration = applyBaselineCalibrationIfNeeded(
                baseSettings: baseSettingsForCheckpoint,
                trackPoints: audited.trackPoints,
                endDate: endDate,
                zoneSeconds: &checkpointZoneSeconds
            )

            let created = PendingFinalizedRide(
                rideID: checkpoint.rideID,
                startDate: checkpoint.startDate,
                endDate: endDate,
                trackPoints: audited.trackPoints,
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
                heartRateZoneSeconds: checkpointZoneSeconds,
                healthKitWorkoutUUID: savedHealthKitWorkoutUUID,
                averageCadence: checkpointAverageCadence,
                maxCadence: checkpointMaxCadence,
                isTooShortForCloud: isTooShortForCloud,
                settings: checkpointCalibration.settings,
                shouldSyncProfile: checkpointCalibration.didChangeHeartRateBounds
            )
            pendingFinalizedCheckpoint = created
            finalized = created
        }

        let relativePath = try await trackStore.saveTrackPoints(finalized.trackPoints, for: finalized.rideID)
        let resolvedTitle = Self.resolveRideTitle(customTitle: customTitle, startDate: finalized.startDate)
        let initialSyncStatus: RideSyncStatus = finalized.isTooShortForCloud ? .localOnly : .pendingUpload

        let record = RideRecord(
            id: finalized.rideID,
            title: resolvedTitle,
            startDate: finalized.startDate,
            endDate: finalized.endDate,
            totalDistance: finalized.totalDistance,
            movingTime: finalized.movingTime,
            elapsedTime: finalized.elapsedTime,
            totalElevationGain: finalized.totalElevationGain,
            totalElevationLoss: finalized.totalElevationLoss,
            averageMovingSpeed: finalized.averageMovingSpeed,
            maxSpeed: finalized.maxSpeed,
            averageHeartRate: finalized.averageHeartRate,
            maxHeartRate: finalized.maxHeartRate,
            averagePower: finalized.averagePower,
            maxPower: finalized.maxPower,
            normalizedPowerWatts: finalized.normalizedPowerWatts,
            activeCalories: finalized.activeCalories,
            heartRateZoneSeconds: finalized.heartRateZoneSeconds,
            trackFileRelativePath: relativePath,
            trackPointCount: finalized.trackPoints.count,
            healthKitWorkoutUUID: finalized.healthKitWorkoutUUID,
            syncStatus: initialSyncStatus,
            updatedAt: nowProvider(),
            averageCadence: finalized.averageCadence,
            maxCadence: finalized.maxCadence
        )

        modelContext.insert(record)
        do {
            try modelContext.save()
        } catch {
            modelContext.delete(record)
            throw error
        }
        pendingFinalizedCheckpoint = nil
        pendingUnrecoveredCheckpoint = nil
        checkpointedTrackPointCount = 0
        needsCheckpointTrackLogReset = true
        try? await checkpointStore.clearCheckpoint()

        schedulePostSaveSyncIfNeeded(
            record: record,
            trackPoints: finalized.trackPoints,
            isTooShortForCloud: finalized.isTooShortForCloud,
            settings: finalized.settings,
            shouldSyncProfile: finalized.shouldSyncProfile
        )

        return record
    }

    /// 主动舍弃未结束的断点文件，并对称清理残留实时活动与系统侧僵尸 HealthKit 体能会话。
    func discardPendingCheckpoint() async {
        pendingUnrecoveredCheckpoint = nil
        pendingFinalizedCheckpoint = nil
        pendingLiveActivityCommand = nil
        lastLiveActivityDispatchedAt = nil
        lastLiveActivityDispatchedStatus = nil
        let inFlightLiveActivityTask = liveActivityWorkerTask
        liveActivityWorkerTask = nil
        await inFlightLiveActivityTask?.value
        await liveActivityService.end(finalState: nil)
        await workoutService.prewarmAndCleanupOrphanedSessions()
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

    /// 等待当前排队中的 HealthKit 控制副作用、踏频/Di2 副作用、心率唤醒、语音播报、实时活动、断点落盘与后台同步任务完成（便于确定性测试断言）。
    func flushPendingEffects() async {
        await pendingLocationEffectTask?.value
        await pendingAltimeterEffectTask?.value
        await pendingWorkoutEffectTask?.value
        await pendingCadenceEffectTask?.value
        await pendingDi2EffectTask?.value
        await pendingHeartRateWakeupTask?.value
        await pendingVoiceEffectTask?.value
        await liveActivityWorkerTask?.value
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
        // 未绑定或已停用踏频传感器时绝不触碰 CoreBluetooth
        guard let boundSensor = settings.activeCadenceSensor else {
            isCadenceMonitoringActive = false
            hasReceivedRawCrankPacket = false
            liveState.cadenceConnectionState = .disconnected
            liveState.cadenceBatteryLevel = nil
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

    private func reconnectCadenceMidRide(
        sensor: CadenceSensorBinding,
        expectedUUID: String,
        expectedGeneration: UInt64
    ) async {
        guard sessionGeneration == expectedGeneration,
              liveState.state.isActiveSession,
              isCadenceMonitoringActive,
              currentSettings.activeCadenceSensor?.peripheralUUID == expectedUUID else {
            return
        }

        await cadenceService.setBatteryLevelHandler { [weak self] level, updatedAt in
            Task { @MainActor [weak self] in
                self?.handleCadenceBatteryUpdate(level: level, updatedAt: updatedAt)
            }
        }

        do {
            let cadenceStream = try await cadenceService.startSessionMonitoring(for: sensor)
            guard sessionGeneration == expectedGeneration,
                  liveState.state.isActiveSession,
                  isCadenceMonitoringActive,
                  currentSettings.activeCadenceSensor?.peripheralUUID == expectedUUID else {
                await cadenceService.setBatteryLevelHandler(nil)
                await cadenceService.disconnect()
                return
            }
            startCadenceTask(cadenceStream)
        } catch {
            guard sessionGeneration == expectedGeneration,
                  currentSettings.activeCadenceSensor?.peripheralUUID == expectedUUID else {
                return
            }
            Self.logger.warning("Failed to reconnect BLE cadence mid-ride: \(error.localizedDescription, privacy: .public)")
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
            resetAutoPauseCadenceMonitor()
            liveState.currentCadence = nil
        }

        switch sample.connectionState {
        case .wrongModeSpeedOnly, .bluetoothUnavailable, .disconnected, .connecting, .scanning:
            // 任何非在线态均立即重锚并清空瞬时踏频，杜绝断连期间残留旧踏频或误写 0 RPM 污染功率与轨迹
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            resetAutoPauseCadenceMonitor()
            liveState.currentCadence = nil
            return
        case .connected:
            break
        }

        if liveState.state == .autoPaused {
            // 自动暂停期间仅在隔离监测器中捕获踩踏唤醒信号，不污染整场非零均值/峰值统计
            if let crankMeasurement = sample.crankMeasurement {
                hasAutoPauseRawCrankPacket = true
                autoPauseDirectCadence = nil
                _ = autoPauseCadenceMonitor.ingest(crankMeasurement, at: sample.timestamp)
            } else if !hasAutoPauseRawCrankPacket, let current = sample.currentCadence {
                autoPauseDirectCadence = current
            }
            return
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
        guard (0...100).contains(level) else { return }
        if liveState.cadenceBatteryLevel != level {
            liveState.cadenceBatteryLevel = level
        }
        guard var sensor = currentSettings.pairedCadenceSensor else { return }
        guard sensor.lastBatteryLevel != level else { return }
        sensor.lastBatteryLevel = level
        sensor.lastBatteryUpdatedAt = updatedAt
        currentSettings.pairedCadenceSensor = sensor
        onSettingsCalibrated?(currentSettings)
    }

    private func startDi2MonitoringIfPaired(using settings: RideSettings) async {
        // 未绑定或已停用 Di2 设备时绝不触碰 CoreBluetooth
        guard let boundDevice = settings.activeDi2Device else {
            isDi2MonitoringActive = false
            liveState.di2ConnectionState = .disconnected
            liveState.di2BatteryLevel = nil
            liveState.di2SecondaryBatteryLevels = []
            liveState.currentDi2Gear = nil
            return
        }

        isDi2MonitoringActive = true
        liveState.di2BatteryLevel = boundDevice.lastBatteryLevel
        liveState.di2SecondaryBatteryLevels = []
        liveState.di2ConnectionState = .connecting
        liveState.currentDi2Gear = nil

        await di2Service.setBatteryLevelHandler { [weak self] level, updatedAt in
            Task { @MainActor [weak self] in
                self?.handleDi2BatteryUpdate(level: level, updatedAt: updatedAt)
            }
        }

        do {
            let di2Stream = try await di2Service.startSessionMonitoring(for: boundDevice)
            startDi2Task(di2Stream)
        } catch {
            Self.logger.warning("Failed to start BLE Di2 monitoring: \(error.localizedDescription, privacy: .public)")
            liveState.di2ConnectionState = .disconnected
            liveState.currentDi2Gear = nil
            isDi2MonitoringActive = false
            await di2Service.setBatteryLevelHandler(nil)
        }
    }

    private func reconnectDi2MidRide(
        device: Di2DeviceBinding,
        expectedUUID: String,
        expectedGeneration: UInt64
    ) async {
        guard sessionGeneration == expectedGeneration,
              liveState.state.isActiveSession,
              isDi2MonitoringActive,
              currentSettings.activeDi2Device?.peripheralUUID == expectedUUID else {
            return
        }

        await di2Service.setBatteryLevelHandler { [weak self] level, updatedAt in
            Task { @MainActor [weak self] in
                self?.handleDi2BatteryUpdate(level: level, updatedAt: updatedAt)
            }
        }

        do {
            let di2Stream = try await di2Service.startSessionMonitoring(for: device)
            guard sessionGeneration == expectedGeneration,
                  liveState.state.isActiveSession,
                  isDi2MonitoringActive,
                  currentSettings.activeDi2Device?.peripheralUUID == expectedUUID else {
                await di2Service.setBatteryLevelHandler(nil)
                await di2Service.disconnect()
                return
            }
            startDi2Task(di2Stream)
        } catch {
            guard sessionGeneration == expectedGeneration,
                  currentSettings.activeDi2Device?.peripheralUUID == expectedUUID else {
                return
            }
            Self.logger.warning("Failed to reconnect BLE Di2 mid-ride: \(error.localizedDescription, privacy: .public)")
            liveState.di2ConnectionState = .disconnected
            liveState.currentDi2Gear = nil
            isDi2MonitoringActive = false
            await di2Service.setBatteryLevelHandler(nil)
        }
    }

    private func startDi2Task(_ stream: AsyncStream<Di2TelemetrySample>) {
        di2Task?.cancel()
        di2Task = Task { @MainActor [weak self] in
            for await sample in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleDi2Sample(sample)
            }
        }
    }

    private func stopDi2MonitoringAndDisconnect() async {
        di2Task?.cancel()
        di2Task = nil
        if isDi2MonitoringActive {
            await di2Service.setBatteryLevelHandler(nil)
        }
        await di2Service.disconnect()
        isDi2MonitoringActive = false
        liveState.di2ConnectionState = .disconnected
        liveState.di2SecondaryBatteryLevels = []
        liveState.currentDi2Gear = nil
    }

    private func handleDi2Sample(_ sample: Di2TelemetrySample) {
        guard liveState.state.isActiveSession else { return }

        liveState.di2ConnectionState = sample.connectionState
        if sample.connectionState != .connected {
            // 任意非在线态立即清空实时档位，绝不把断连前旧档位错盖在后续轨迹上
            liveState.currentDi2Gear = nil
            liveState.di2SecondaryBatteryLevels = []
        } else {
            if let gear = sample.gearState {
                liveState.currentDi2Gear = gear
            }
            if !sample.secondaryBatteryLevels.isEmpty,
               liveState.di2SecondaryBatteryLevels != sample.secondaryBatteryLevels {
                liveState.di2SecondaryBatteryLevels = sample.secondaryBatteryLevels
            }
        }

        if let battery = sample.batteryLevel {
            handleDi2BatteryUpdate(level: battery, updatedAt: sample.timestamp)
        }

        for event in sample.buttonEvents {
            handleDi2ButtonEvent(event)
        }
    }

    private func handleDi2ButtonEvent(_ event: Di2ButtonEvent) {
        guard liveState.state.isActiveSession else { return }
        let action = currentSettings.di2ActionMap.action(
            for: event.channel,
            pressType: event.pressType
        )
        switch action {
        case .none:
            return
        case .announceRideMetrics:
            if let lastDate = lastDi2MetricsAnnouncementDate {
                let elapsed = event.timestamp.timeIntervalSince(lastDate)
                if elapsed >= 0 && elapsed < Self.di2AnnouncementThrottleSeconds {
                    return
                }
            }
            lastDi2MetricsAnnouncementDate = event.timestamp

            let distanceMeters = liveState.totalDistance
            let averageSpeedKmh = max(0, liveState.averageMovingSpeed * 3.6)
            let currentSpeedKmh = max(0, liveState.currentSpeed * 3.6)
            let speedMode = currentSettings.di2SpeedAnnouncementMode
            let heartRateBpm: Int? = (liveState.heartRateSignalStatus == .active)
                ? liveState.currentHeartRate
                : nil
            let cadenceRpm = liveState.currentCadence

            enqueueLiveMetricsAnnouncement(
                distanceMeters: distanceMeters,
                averageSpeedKmh: averageSpeedKmh,
                currentSpeedKmh: currentSpeedKmh,
                speedMode: speedMode,
                heartRateBpm: heartRateBpm,
                cadenceRpm: cadenceRpm
            )
        }
    }

    private func handleDi2BatteryUpdate(level: Int, updatedAt: Date) {
        guard isDi2MonitoringActive, liveState.state.isActiveSession else { return }
        guard (0...100).contains(level) else { return }
        if liveState.di2BatteryLevel != level {
            liveState.di2BatteryLevel = level
        }

        if var device = currentSettings.pairedDi2Device,
           device.lastBatteryLevel != level {
            device.lastBatteryLevel = level
            device.lastBatteryUpdatedAt = updatedAt
            currentSettings.pairedDi2Device = device
            onSettingsCalibrated?(currentSettings)
        }

        if liveState.state.isActiveSession,
           !hasAnnouncedLowDi2BatteryInCurrentRide,
           level <= Self.lowDi2BatteryThresholdPercent {
            hasAnnouncedLowDi2BatteryInCurrentRide = true
            enqueueLowDi2BatteryAnnouncement(percent: level)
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
        let receivedAt = nowProvider()

        if liveState.state == .manualPaused {
            // 手动暂停期间不推进定位滤波与轨迹记录，仅对满足新鲜度与精度门槛的坐标刷新地图蓝点与相机跟随
            updateLiveMapCoordinateForPausedStateIfEligible(sample, receivedAt: receivedAt)
            return
        }

        let previousAcceptedTimestamp = latestAcceptedLocationSample?.timestamp
        let activeCadenceRPM: Int? = (isCadenceMonitoringActive && liveState.cadenceConnectionState == .connected)
            ? liveState.currentCadence
            : nil
        let result = locationProcessor.process(
            sample,
            receivedAt: receivedAt,
            cadenceRPM: activeCadenceRPM
        )
        guard result.accepted else {
            if liveState.state == .autoPaused {
                updateLiveMapCoordinateForPausedStateIfEligible(sample, receivedAt: receivedAt)
            }
            return
        }

        let gapSincePrevious = previousAcceptedTimestamp.map {
            result.sample.timestamp.timeIntervalSince($0)
        }
        let isTunnelGapRecovery = wasGpsSignalStale
            || (gapSincePrevious.map { $0 > Self.gpsSignalStalenessThresholdSeconds } ?? false)
        wasGpsSignalStale = false

        if isTunnelGapRecovery {
            // 隧道/丢星跨隙恢复首拍：重置 3 秒极速窗、坡度窗与功率加速度惯性，杜绝假极速、假陡坡与虚假动能脉冲
            peakSpeedTracker.clearWindow()
            altitudeProcessor.resetGradeWindow()
            powerEstimator.resume()
        }

        latestAcceptedLocationSample = result.sample
        liveState.gpsHorizontalAccuracy = result.sample.horizontalAccuracy
        liveState.currentLiveCoordinate = GeoCoordinate(result.sample)
        latestFilteredSpeedForAutoPause = result.smoothedSpeed

        if liveState.state == .riding {
            liveState.totalDistance += result.distanceDelta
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
            let altSnapshot = altitudeProcessor.processLocationSample(
                result.sample,
                totalDistance: liveState.totalDistance,
                smoothedSpeed: result.smoothedSpeed
            )
            applyAltitudeSnapshot(altSnapshot)
        } else {
            // 非 .riding（含 .autoPaused）严禁累计海拔爬升/下降或推进坡度窗口
            liveState.currentSpeed = 0
        }
    }

    /// 暂停态（`.manualPaused` / `.autoPaused`）轻量更新地图实时蓝点坐标（不写入轨迹线与里程统计）。
    private func updateLiveMapCoordinateForPausedStateIfEligible(
        _ sample: LocationTelemetrySample,
        receivedAt: Date
    ) {
        guard CoreLocationTrackingService.isValidRawSample(sample),
              ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: sample.horizontalAccuracy) else {
            return
        }
        let age = receivedAt.timeIntervalSince(sample.timestamp)
        guard age >= -locationProcessor.configuration.startupTimestampTolerance,
              age <= locationProcessor.configuration.maxSampleAge else {
            return
        }
        liveState.currentLiveCoordinate = GeoCoordinate(sample)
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

        // 校验 GPS 新鲜度：若距离上次有效定位点已超过 5.0s（长隧道/GPS 丢星），衰减速度与坡度归零并禁止追加入口重复轨迹点
        let gpsAge: TimeInterval? = latestAcceptedLocationSample.map {
            tickDate.timeIntervalSince($0.timestamp)
        }
        let isGpsSignalStale = gpsAge.map { $0 > Self.gpsSignalStalenessThresholdSeconds } ?? false
        if isGpsSignalStale {
            if !wasGpsSignalStale {
                wasGpsSignalStale = true
                peakSpeedTracker.clearWindow()
                altitudeProcessor.resetGradeWindow()
                powerEstimator.pause()
            }
            liveState.currentSpeed = 0
            liveState.currentGrade = 0
            latestFilteredSpeedForAutoPause = 0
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

        // 先推进 1Hz 踏频滑行超时（3 秒归零），确保自动启停判定看到的是最新鲜的踩踏状态
        if isCadenceMonitoringActive && liveState.cadenceConnectionState == .connected {
            if liveState.state == .riding && hasReceivedRawCrankPacket {
                let cadenceSnapshot = cadenceProcessor.tick(at: tickDate)
                applyCadenceSnapshot(cadenceSnapshot)
            } else if liveState.state == .autoPaused && hasAutoPauseRawCrankPacket {
                _ = autoPauseCadenceMonitor.tick(at: tickDate)
            }
        }

        var didAutoResumeThisTick = false
        if liveState.state == .riding || liveState.state == .autoPaused {
            let speedForAutoPause = liveState.state == .riding
                ? liveState.currentSpeed
                : latestFilteredSpeedForAutoPause
            let coordinate = isGpsSignalStale ? nil : latestAcceptedLocationSample.map(GeoCoordinate.init)
            let locationTimestamp = isGpsSignalStale ? nil : latestAcceptedLocationSample?.timestamp
            let cadenceForAutoPause: Int?
            if isCadenceMonitoringActive && liveState.cadenceConnectionState == .connected {
                if liveState.state == .riding {
                    cadenceForAutoPause = liveState.currentCadence
                } else {
                    cadenceForAutoPause = hasAutoPauseRawCrankPacket
                        ? autoPauseCadenceMonitor.currentCadence
                        : autoPauseDirectCadence
                }
            } else {
                cadenceForAutoPause = nil
            }

            let transition = autoPauseController.evaluate(
                currentState: liveState.state,
                smoothedSpeed: speedForAutoPause,
                coordinate: coordinate,
                timestamp: tickDate,
                cadenceRPM: cadenceForAutoPause,
                locationTimestamp: locationTimestamp
            )
            switch transition {
            case .autoPause:
                transitionToAutoPaused(at: tickDate)
            case .autoResume:
                didAutoResumeThisTick = true
                transitionFromAutoPausedToRiding(
                    at: tickDate,
                    isGpsFresh: !isGpsSignalStale
                )
            case .none:
                break
            }

            // 对称红灯短停语音防抖：仅在连续 `.autoPaused` 满 20 秒后播报自动暂停，屏蔽短暂红灯停顿噪音
            if liveState.state == .autoPaused,
               !hasAnnouncedAutoPauseForCurrentEpisode,
               let pausedAt = autoPauseEpisodeStartDate,
               tickDate.timeIntervalSince(pausedAt) >= RideMotionThresholds.autoPauseVoiceCueDelaySeconds {
                hasAnnouncedAutoPauseForCurrentEpisode = true
                enqueueVoiceCue(.autoPaused)
            }
        }

        if liveState.state == .riding {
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

            // 仅在 GPS 新鲜（<= 5.0s）时落盘逐秒轨迹点，彻底杜绝隧道内每秒追加同坐标重复入口点
            if recordTrackPoint, !isGpsSignalStale, let location = latestAcceptedLocationSample {
                let activeGearState: Di2GearState? = (isDi2MonitoringActive && liveState.di2ConnectionState == .connected)
                    ? liveState.currentDi2Gear
                    : nil
                let resolvedGear = activeGearState.flatMap { gear in
                    currentSettings.di2DrivetrainConfig.resolveGear(
                        frontIndex: gear.frontGearIndex,
                        rearIndex: gear.rearGearIndex
                    )
                }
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
                    cadence: activeCadenceForPower,
                    frontGearIndex: activeGearState?.frontGearIndex,
                    rearGearIndex: activeGearState?.rearGearIndex,
                    frontGearTeeth: resolvedGear?.frontTeeth,
                    rearGearTeeth: resolvedGear?.rearTeeth
                )
                liveState.trackPoints.append(point)
            }
        } else {
            liveState.currentPower = 0
        }
    }

    /// 结束收尾阶段的纯时间与功率结算（零自动暂停切换、零看门狗唤醒、零语音播报、零灵动岛更新、零断点落盘）。
    private func settleTrailingTimeAndPowerForFinalization(
        at endDate: Date,
        dt: TimeInterval
    ) {
        guard dt.isFinite, dt > 0 else { return }
        liveState.elapsedTime += dt
        guard liveState.state == .riding else {
            liveState.currentPower = 0
            return
        }

        liveState.movingTime += dt
        liveState.averageMovingSpeed = liveState.movingTime > 0
            ? (liveState.totalDistance / liveState.movingTime)
            : 0

        let gpsAge: TimeInterval? = latestAcceptedLocationSample.map {
            endDate.timeIntervalSince($0.timestamp)
        }
        let isGpsSignalStale = gpsAge.map { $0 > Self.gpsSignalStalenessThresholdSeconds } ?? false
        if isGpsSignalStale {
            liveState.currentSpeed = 0
            liveState.currentGrade = 0
            liveState.currentPower = 0
            return
        }

        let activeCadenceForPower: Int? = (isCadenceMonitoringActive && liveState.cadenceConnectionState == .connected)
            ? liveState.currentCadence
            : nil
        let powerSnapshot = powerEstimator.updateRiding(
            speedMetersPerSecond: liveState.currentSpeed,
            gradePercent: liveState.currentGrade,
            altitudeMeters: liveState.currentAltitude,
            cadence: activeCadenceForPower,
            dt: dt
        )
        applyPowerSnapshot(powerSnapshot)
    }

    private func applyPauseTransition(
        targetState: RideState,
        voiceCue: VoiceCue?,
        at date: Date
    ) {
        liveState.state = targetState
        liveState.currentSpeed = 0
        liveState.currentPower = 0
        liveState.currentGrade = 0

        altitudeProcessor.resetAnchorForPauseOrResume()
        peakSpeedTracker.clearWindow()
        let hrSnapshot = heartRateProcessor.pause(at: date)
        applyHeartRateSnapshot(hrSnapshot)
        resetCadenceAnchorForPauseOrResume()
        resetAutoPauseCadenceMonitor()
        powerEstimator.pause()

        enqueueLocationEffect { [locationService] in
            await locationService.setTrackingPaused(true)
        }
        if targetState == .manualPaused {
            pauseAltimeterForManualPause()
        }
        enqueueWorkoutEffect { [workoutService] in
            try? await workoutService.pauseWorkout()
        }
        if let voiceCue {
            enqueueVoiceCue(voiceCue)
        }
        enqueueLiveActivityUpdate(at: date, force: true)
        enqueueCheckpointSave(at: date)
    }

    private func transitionToAutoPaused(at date: Date) {
        autoPauseEpisodeStartDate = date
        hasAnnouncedAutoPauseForCurrentEpisode = false
        // 红灯短停静默进入自动暂停；仅当持续停顿满 20s 时再由 1Hz 循环补发 `.autoPaused` 语音
        applyPauseTransition(targetState: .autoPaused, voiceCue: nil, at: date)
    }

    private func transitionFromAutoPausedToRiding(
        at date: Date,
        isGpsFresh: Bool = true
    ) {
        let shouldAnnounceResume = hasAnnouncedAutoPauseForCurrentEpisode
        resetAutoPauseVoiceDebounce()
        liveState.state = .riding
        let resumedSpeed = isGpsFresh ? latestFilteredSpeedForAutoPause : 0
        liveState.currentSpeed = resumedSpeed
        liveState.currentGrade = 0

        // 自动恢复首拍重锚定位置与速度滤波器，彻底隔绝暂停期间的步行位移与历史滤波惯性；
        // 若在无 GPS 的隧道内由踏频辅助唤醒，则清空坐标锚点等待出洞重锚。
        locationProcessor.reanchor(
            at: isGpsFresh ? latestAcceptedLocationSample : nil,
            initialSpeed: resumedSpeed
        )
        altitudeProcessor.resetAnchorForPauseOrResume()
        peakSpeedTracker.clearWindow()
        let hrSnapshot = heartRateProcessor.resume(at: date)
        applyHeartRateSnapshot(hrSnapshot)

        // 若由踏频持续踩踏唤醒，将新鲜曲柄锚点无缝移交至主踏频引擎（不引入暂停期统计），避免恢复首拍失明
        if let anchor = autoPauseCadenceMonitor.currentCrankAnchor(),
           let wakeRPM = anchor.currentCadence,
           wakeRPM >= AutoPauseConfiguration.defaultCadenceResumeThresholdRPM {
            cadenceProcessor.seedAnchor(
                revolutions: anchor.revolutions,
                eventTime: anchor.eventTime,
                at: anchor.timestamp,
                currentCadence: wakeRPM
            )
            liveState.currentCadence = wakeRPM
        } else if let directRPM = autoPauseDirectCadence,
                  directRPM >= AutoPauseConfiguration.defaultCadenceResumeThresholdRPM {
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            liveState.currentCadence = directRPM
        } else {
            resetCadenceAnchorForPauseOrResume()
        }
        resetAutoPauseCadenceMonitor()
        powerEstimator.resume()

        enqueueLocationEffect { [locationService] in
            await locationService.setTrackingPaused(false)
        }
        enqueueWorkoutEffect { [workoutService] in
            try? await workoutService.resumeWorkout()
        }
        if shouldAnnounceResume {
            enqueueVoiceCue(.autoResumed)
        }
        enqueueLiveActivityUpdate(at: date, force: true)
        enqueueCheckpointSave(at: date)
    }

    private func resetAutoPauseVoiceDebounce() {
        autoPauseEpisodeStartDate = nil
        hasAnnouncedAutoPauseForCurrentEpisode = false
    }

    private func resetAutoPauseCadenceMonitor() {
        autoPauseCadenceMonitor.reset()
        autoPauseDirectCadence = nil
        hasAutoPauseRawCrankPacket = false
    }

    // MARK: - 生命周期公共骨架与状态复位

    private static func resolveRideTitle(customTitle: String?, startDate: Date) -> String {
        let trimmed = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? RideTitleGenerator.defaultTitle(for: startDate) : trimmed
    }

    private func startCoreLocationAndAltimeterStreams() async -> (
        locationStream: AsyncStream<LocationTelemetrySample>,
        altimeterStream: AsyncStream<AltimeterSample>?
    )? {
        let locationAuthorized = await locationService.requestAuthorization()
        guard locationAuthorized else {
            lastErrorMessage = "未获得定位权限"
            return nil
        }

        let locationStream: AsyncStream<LocationTelemetrySample>
        do {
            await locationService.setAuthorizationLossHandler { [weak self] isLost in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if isLost {
                        self.lastErrorMessage = "未获得定位权限"
                    } else if self.lastErrorMessage == "未获得定位权限" {
                        self.lastErrorMessage = nil
                    }
                }
            }
            locationStream = try await locationService.startTracking()
        } catch {
            await locationService.setAuthorizationLossHandler(nil)
            lastErrorMessage = "定位启动失败"
            return nil
        }

        // 先尝试启动气压计流；若设备无气压计或运动权限被拒则降级为 GPS 海拔滤波模式，防止卡死在 0m
        let altimeterStream: AsyncStream<AltimeterSample>? = if altimeterService.isRelativeAltitudeAvailable {
            try? await altimeterService.startUpdates()
        } else {
            nil
        }
        return (locationStream, altimeterStream)
    }

    private func finishStartupLifecycle() {
        isStarting = false
        let waiters = activeStartupWaiters
        activeStartupWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForInFlightStartupIfNeeded() async {
        guard isStarting else { return }
        await withCheckedContinuation { continuation in
            activeStartupWaiters.append(continuation)
        }
    }

    private func cleanupAbortedStartupStreams(hasAltimeterStream: Bool) async {
        stopStreamAndTickerTasks()
        await locationService.setAuthorizationLossHandler(nil)
        await locationService.stopTracking()
        if hasAltimeterStream {
            await altimeterService.stopUpdates()
        }
    }

    private func startWorkoutAndMonitoringPipeline(
        workoutStartDate: Date,
        settings: RideSettings,
        locationStream: AsyncStream<LocationTelemetrySample>,
        altimeterStream: AsyncStream<AltimeterSample>?,
        voiceCue: VoiceCue,
        liveActivityStartDate: Date,
        liveActivityReferenceDate: Date,
        expectedGeneration: UInt64
    ) async {
        guard sessionGeneration == expectedGeneration else {
            await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
            return
        }

        if let altimeterStream {
            startAltimeterTask(altimeterStream)
        }

        // HealthKit 不可用或被拒绝时优雅降级为功率做功千卡，不阻塞骑行，但保留清晰可观测连接态
        liveState.heartRateSessionStatus = .connecting
        _ = try? await workoutService.requestAuthorization()
        guard sessionGeneration == expectedGeneration else {
            await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
            return
        }

        do {
            let workoutStream = try await workoutService.startOutdoorCyclingWorkout(startDate: workoutStartDate)
            guard sessionGeneration == expectedGeneration else {
                await workoutService.discardWorkout()
                await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
                return
            }
            let currentStatus = await workoutService.currentHeartRateSessionStatus()
            guard sessionGeneration == expectedGeneration else {
                await workoutService.discardWorkout()
                await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
                return
            }
            liveState.heartRateSessionStatus = currentStatus
            startWorkoutTask(workoutStream)
        } catch {
            let currentStatus = await workoutService.currentHeartRateSessionStatus()
            guard sessionGeneration == expectedGeneration else {
                await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
                return
            }
            if case .unavailable = currentStatus {
                liveState.heartRateSessionStatus = currentStatus
            } else {
                liveState.heartRateSessionStatus = .unavailable(error.localizedDescription)
            }
        }

        guard sessionGeneration == expectedGeneration else {
            await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
            return
        }

        startLocationTask(locationStream)
        await startCadenceMonitoringIfPaired(using: settings)
        guard sessionGeneration == expectedGeneration else {
            await stopCadenceMonitoringAndDisconnect()
            await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
            return
        }

        await startDi2MonitoringIfPaired(using: settings)
        guard sessionGeneration == expectedGeneration else {
            await stopDi2MonitoringAndDisconnect()
            await stopCadenceMonitoringAndDisconnect()
            await cleanupAbortedStartupStreams(hasAltimeterStream: altimeterStream != nil)
            return
        }

        enqueueVoiceCue(voiceCue)

        let rideID = liveState.rideID
        let initialActivityState = makeLiveActivityContentState(at: liveActivityReferenceDate)
        enqueueLiveActivityStart(
            rideID: rideID,
            startDate: liveActivityStartDate,
            referenceDate: liveActivityReferenceDate,
            initialState: initialActivityState
        )

        if autoStartTickLoop {
            startTickerTask()
        }
    }

    private func applyBaselineCalibrationIfNeeded(
        baseSettings: RideSettings,
        trackPoints: [TrackPoint],
        endDate: Date,
        zoneSeconds: inout [String: TimeInterval]
    ) -> (settings: RideSettings, didChangeHeartRateBounds: Bool) {
        let calibration = HeartRateBaselineCalibrator.calibrate(
            settings: baseSettings,
            trackPoints: trackPoints
        )
        guard calibration.didChange else {
            return (baseSettings, false)
        }
        var calibratedSettings = calibration.settings
        if calibration.didChangeHeartRateBounds {
            calibratedSettings.profileUpdatedAt = endDate
            zoneSeconds = HeartRateZoneAnalyzer.resolveZoneSeconds(
                persisted: [:],
                trackPoints: trackPoints,
                settings: calibratedSettings
            )
        }
        currentSettings = calibratedSettings
        onSettingsCalibrated?(calibratedSettings)
        return (calibratedSettings, calibration.didChangeHeartRateBounds)
    }

    private func schedulePostSaveSyncIfNeeded(
        record: RideRecord,
        trackPoints: [TrackPoint],
        isTooShortForCloud: Bool,
        settings: RideSettings,
        shouldSyncProfile: Bool
    ) {
        guard settings.hasConfiguredServer else { return }
        let shouldUploadRide = !isTooShortForCloud && settings.enableAutoSync
        guard shouldUploadRide || shouldSyncProfile else { return }
        let service = syncService
        pendingSyncEffectTask = Task { @MainActor in
            if shouldSyncProfile {
                _ = await service.syncUserProfile(settings: settings)
            }
            if shouldUploadRide {
                _ = await service.upload(
                    ride: record,
                    trackPoints: trackPoints,
                    settings: settings
                )
            }
        }
    }

    private func resetTransientTrackingState(
        tickDate: Date?,
        checkpointDate: Date?,
        checkpointedCount: Int,
        needsTrackLogReset: Bool
    ) {
        lastTickDate = tickDate
        lastCheckpointDate = checkpointDate
        checkpointedTrackPointCount = checkpointedCount
        needsCheckpointTrackLogReset = needsTrackLogReset
        latestAcceptedLocationSample = nil
        latestFilteredSpeedForAutoPause = 0
        wasGpsSignalStale = false
        hasAnnouncedLowDi2BatteryInCurrentRide = false
        lastDi2MetricsAnnouncementDate = nil
        pendingFinalizedRide = nil
        hasPendingFinalizedRide = false
        clearFinishSheetStopAnchor()
        resetAutoPauseVoiceDebounce()
        resetAutoPauseCadenceMonitor()
    }

    private func resetToCleanIdleState() {
        resetAllProcessors(settings: currentSettings)
        liveState.reset()
        resetTransientTrackingState(
            tickDate: nil,
            checkpointDate: nil,
            checkpointedCount: 0,
            needsTrackLogReset: true
        )
        lastErrorMessage = nil
    }

    private func resetSessionState(
        settings: RideSettings,
        startDate: Date,
        supportsBarometer: Bool? = nil
    ) {
        liveState.reset()
        liveState.rideID = UUID()
        liveState.startDate = startDate
        liveState.state = .riding
        resetTransientTrackingState(
            tickDate: startDate,
            checkpointDate: startDate,
            checkpointedCount: 0,
            needsTrackLogReset: true
        )
        resetAllProcessors(
            settings: settings,
            supportsBarometer: supportsBarometer ?? altimeterService.isRelativeAltitudeAvailable,
            minimumLocationTimestamp: startDate
        )
    }

    private func resetAllProcessors(
        settings: RideSettings,
        supportsBarometer: Bool? = nil,
        minimumLocationTimestamp: Date? = nil
    ) {
        locationProcessor.reset(minimumTimestamp: minimumLocationTimestamp)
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

    private func enqueueSerialEffect(
        into slot: inout Task<Void, Never>?,
        _ operation: @escaping @Sendable () async -> Void
    ) {
        let previous = slot
        slot = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private func enqueueLocationEffect(_ operation: @escaping @Sendable () async -> Void) {
        enqueueSerialEffect(into: &pendingLocationEffectTask, operation)
    }

    private func enqueueAltimeterEffect(_ operation: @escaping @Sendable () async -> Void) {
        enqueueSerialEffect(into: &pendingAltimeterEffectTask, operation)
    }

    /// 手动暂停期间停止 `CMAltimeter` 相对高度采集以省电；恢复骑行时再按世代围栏重启并平滑重锚。
    private func pauseAltimeterForManualPause() {
        guard isBarometerEnabledForSession, !isAltimeterPausedForManualPause else { return }
        isAltimeterPausedForManualPause = true
        altimeterLifecycleGeneration &+= 1
        altimeterTask?.cancel()
        altimeterTask = nil
        enqueueAltimeterEffect { [altimeterService] in
            await altimeterService.stopUpdates()
        }
    }

    private func resumeAltimeterAfterManualPause() {
        guard isBarometerEnabledForSession, isAltimeterPausedForManualPause else { return }
        isAltimeterPausedForManualPause = false
        altimeterLifecycleGeneration &+= 1
        let expectedSessionGen = sessionGeneration
        let expectedAltGen = altimeterLifecycleGeneration
        let service = altimeterService
        enqueueAltimeterEffect { [weak self] in
            guard let stream = try? await service.startUpdates() else { return }
            let shouldAttach: Bool = await MainActor.run {
                guard let self,
                      self.sessionGeneration == expectedSessionGen,
                      self.altimeterLifecycleGeneration == expectedAltGen,
                      self.liveState.state == .riding,
                      !self.isAltimeterPausedForManualPause else {
                    return false
                }
                self.startAltimeterTask(stream)
                return true
            }
            if !shouldAttach {
                await service.stopUpdates()
            }
        }
    }

    private func enqueueCadenceEffect(_ operation: @escaping @Sendable () async -> Void) {
        enqueueSerialEffect(into: &pendingCadenceEffectTask, operation)
    }

    private func enqueueDi2Effect(_ operation: @escaping @Sendable () async -> Void) {
        enqueueSerialEffect(into: &pendingDi2EffectTask, operation)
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
        liveState.heartRateSignalStatus = snapshot.signalStatus
    }

    private func applyPowerSnapshot(_ snapshot: PowerCalorieSnapshot) {
        liveState.currentPower = snapshot.currentPower
        liveState.averagePower = snapshot.averagePower
        liveState.maxPower = snapshot.maxPower
        liveState.activeCalories = snapshot.activeCalories
    }

    private func enqueueWorkoutEffect(_ operation: @escaping @Sendable () async -> Void) {
        enqueueSerialEffect(into: &pendingWorkoutEffectTask, operation)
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

    private func schedulePreemptiveVoiceEffect(_ operation: @escaping @Sendable () async -> Void) {
        pendingVoiceEffectTask?.cancel()
        pendingVoiceEffectTask = Task {
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private func enqueueVoiceCue(_ cue: VoiceCue) {
        let mode = currentSettings.audioCueMode
        let speakerStyle = currentSettings.voiceCueSpeakerStyle
        let settingsSnapshot = currentSettings
        schedulePreemptiveVoiceEffect { [voiceService] in
            await voiceService.announce(
                cue,
                mode: mode,
                speakerStyle: speakerStyle,
                serverSettings: settingsSnapshot
            )
        }
    }

    private func enqueueLiveMetricsAnnouncement(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        currentSpeedKmh: Double,
        speedMode: Di2SpeedAnnouncementMode,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) {
        let speakerStyle = currentSettings.voiceCueSpeakerStyle
        let settingsSnapshot = currentSettings
        schedulePreemptiveVoiceEffect { [voiceService] in
            await voiceService.announceLiveRideMetrics(
                distanceMeters: distanceMeters,
                averageSpeedKmh: averageSpeedKmh,
                currentSpeedKmh: currentSpeedKmh,
                speedMode: speedMode,
                heartRateBpm: heartRateBpm,
                cadenceRpm: cadenceRpm,
                speakerStyle: speakerStyle,
                serverSettings: settingsSnapshot
            )
        }
    }

    private func enqueueLowDi2BatteryAnnouncement(percent: Int) {
        let speakerStyle = currentSettings.voiceCueSpeakerStyle
        let settingsSnapshot = currentSettings
        schedulePreemptiveVoiceEffect { [voiceService] in
            await voiceService.announceLowDi2Battery(
                percent: percent,
                speakerStyle: speakerStyle,
                serverSettings: settingsSnapshot
            )
        }
    }

    private func enqueueLiveActivityStart(
        rideID: UUID,
        startDate: Date,
        referenceDate: Date,
        initialState: RideActivityAttributes.ContentState
    ) {
        lastLiveActivityDispatchedAt = referenceDate
        lastLiveActivityDispatchedStatus = initialState.status
        pendingLiveActivityBackgroundMode = isApplicationInBackground
        pendingLiveActivityCommand = .start(
            rideID: rideID,
            startDate: startDate,
            referenceDate: referenceDate,
            initialState: initialState
        )
        startLiveActivityWorkerIfNeeded()
    }

    private func enqueueLiveActivityUpdate(at timestamp: Date, force: Bool) {
        let currentStatus = liveActivityStatus(for: liveState.state)
        let isStatusTransition = lastLiveActivityDispatchedStatus != currentStatus
        let effectiveForce = force || isStatusTransition

        // 1Hz 心跳前置节流守卫（前台 6s / 后台锁屏 18s）：状态切换（骑行/手动暂停/自动暂停/恢复）或 force 必须立即穿透零延迟
        let throttleInterval = isApplicationInBackground
            ? RideLiveActivityManager.backgroundThrottleInterval
            : RideLiveActivityManager.defaultThrottleInterval
        if !effectiveForce,
           let lastDispatchedAt = lastLiveActivityDispatchedAt,
           timestamp.timeIntervalSince(lastDispatchedAt) < throttleInterval {
            return
        }

        lastLiveActivityDispatchedAt = timestamp
        lastLiveActivityDispatchedStatus = currentStatus

        let contentState = makeLiveActivityContentState(at: timestamp)
        switch pendingLiveActivityCommand {
        case .start(let rideID, let startDate, _, _):
            // 尚未执行的 start 顺带升级为最新态，避免冗余补发
            pendingLiveActivityCommand = .start(
                rideID: rideID,
                startDate: startDate,
                referenceDate: timestamp,
                initialState: contentState
            )
        case .update(_, _, let previousForce):
            // 单槽覆盖：丢弃旧待发快照，保留 force 标记，绝不形成无限挂起任务链
            pendingLiveActivityCommand = .update(
                state: contentState,
                timestamp: timestamp,
                force: previousForce || effectiveForce
            )
        case .none:
            pendingLiveActivityCommand = .update(
                state: contentState,
                timestamp: timestamp,
                force: effectiveForce
            )
        }
        startLiveActivityWorkerIfNeeded()
    }

    private func startLiveActivityWorkerIfNeeded() {
        guard liveActivityWorkerTask == nil else { return }
        let service = liveActivityService
        liveActivityWorkerTask = Task { @MainActor [weak self] in
            defer { self?.liveActivityWorkerTask = nil }
            while !Task.isCancelled, let self {
                if let bgMode = self.pendingLiveActivityBackgroundMode {
                    self.pendingLiveActivityBackgroundMode = nil
                    await service.setBackgroundMode(bgMode)
                    continue
                }
                guard let command = self.pendingLiveActivityCommand else { break }
                self.pendingLiveActivityCommand = nil
                switch command {
                case .start(let rideID, let startDate, let referenceDate, let initialState):
                    await service.start(
                        rideID: rideID,
                        startDate: startDate,
                        referenceDate: referenceDate,
                        initialState: initialState
                    )
                case .update(let state, let timestamp, let force):
                    await service.update(
                        state: state,
                        timestamp: timestamp,
                        force: force
                    )
                }
            }
        }
    }

    private func liveActivityStatus(for state: RideState) -> RideActivityStatus {
        switch state {
        case .autoPaused:
            return .autoPaused
        case .manualPaused:
            return .manualPaused
        case .riding, .idle, .finished:
            return .riding
        }
    }

    private func makeLiveActivityContentState(at referenceDate: Date? = nil) -> RideActivityAttributes.ContentState {
        let now = referenceDate ?? nowProvider()
        let status = liveActivityStatus(for: liveState.state)

        let isHeartRateValid = liveState.heartRateSignalStatus == .active && liveState.currentHeartRate != nil
        let validHeartRate = isHeartRateValid ? liveState.currentHeartRate : nil
        let zone = validHeartRate.flatMap { bpm in
            RideActivityHeartRateZone(rawValue: currentSettings.heartRateZone(for: bpm).rawValue)
        }
        let timerStartDate: Date? = status.isPaused
            ? nil
            : now.addingTimeInterval(-max(0, liveState.movingTime))

        return RideActivityAttributes.ContentState(
            currentSpeedKmh: max(0, liveState.currentSpeed * 3.6),
            averageSpeedKmh: max(0, liveState.averageMovingSpeed * 3.6),
            heartRateBpm: validHeartRate,
            isHeartRateValid: isHeartRateValid,
            heartRateZone: zone,
            distanceKm: max(0, liveState.totalDistance / 1000.0),
            movingTimeSeconds: max(0, Int(liveState.movingTime.rounded(.down))),
            estimatedPowerWatts: max(0, Int(liveState.currentPower.rounded())),
            status: status,
            movingTimerStartDate: timerStartDate
        )
    }

    private func enqueueCheckpointSave(at timestamp: Date) {
        lastCheckpointDate = timestamp
        let expectedRideID = liveState.rideID
        let store = checkpointStore
        let previous = pendingCheckpointTask
        pendingCheckpointTask = Task { @MainActor [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            guard self.liveState.state.isActiveSession, self.liveState.rideID == expectedRideID else {
                return
            }

            let totalCount = self.liveState.trackPoints.count
            let shouldResetTrackLog = self.needsCheckpointTrackLogReset
            let safeStartIndex = shouldResetTrackLog
                ? 0
                : min(self.checkpointedTrackPointCount, totalCount)
            let deltaPoints: [TrackPoint] = safeStartIndex < totalCount
                ? Array(self.liveState.trackPoints[safeStartIndex..<totalCount])
                : []
            let metadata = self.makeCheckpointMetadata(at: timestamp, trackPointCount: totalCount)

            do {
                try await store.saveCheckpoint(
                    metadata: metadata,
                    appendingTrackPoints: deltaPoints,
                    resetTrackLog: shouldResetTrackLog
                )
                // 仅在 WAL + 元数据双双落盘成功后，才推进已落盘索引与清除重建标志，杜绝写盘失败静默丢点
                guard self.liveState.rideID == expectedRideID else { return }
                self.checkpointedTrackPointCount = totalCount
                self.needsCheckpointTrackLogReset = false
            } catch {
                Self.logger.error("Failed to save ride checkpoint: \(error.localizedDescription, privacy: .public)")
                if self.liveState.rideID == expectedRideID {
                    self.needsCheckpointTrackLogReset = true
                }
            }
        }
    }

    private func makeCheckpointMetadata(
        at timestamp: Date,
        trackPointCount: Int
    ) -> RideCheckpointMetadata {
        let exportedCadenceStats = cadenceProcessor.exportCheckpointStats()
        let persistedCadenceStats: CadenceCheckpointStats? =
            (exportedCadenceStats.activePedalingSeconds > 0 || exportedCadenceStats.maxCadence != nil)
            ? exportedCadenceStats
            : nil
        return RideCheckpointMetadata(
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
            cadenceStats: persistedCadenceStats,
            lastDi2Gear: liveState.currentDi2Gear,
            settingsSnapshot: RideCheckpointSettingsSnapshot(from: currentSettings)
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
                sanitizedPoints.append(point.updating(distanceFromStart: safePointDistance))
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

        di2Task?.cancel()
        di2Task = nil

        pendingHeartRateWakeupTask?.cancel()
        pendingHeartRateWakeupTask = nil
    }

    private func cancelAllTasks() {
        stopStreamAndTickerTasks()

        pendingLocationEffectTask?.cancel()
        pendingLocationEffectTask = nil

        pendingAltimeterEffectTask?.cancel()
        pendingAltimeterEffectTask = nil

        pendingWorkoutEffectTask?.cancel()
        pendingWorkoutEffectTask = nil

        pendingCadenceEffectTask?.cancel()
        pendingCadenceEffectTask = nil

        pendingDi2EffectTask?.cancel()
        pendingDi2EffectTask = nil

        pendingVoiceEffectTask?.cancel()
        pendingVoiceEffectTask = nil

        pendingLiveActivityCommand = nil
        pendingLiveActivityBackgroundMode = nil
        lastLiveActivityDispatchedAt = nil
        lastLiveActivityDispatchedStatus = nil
        liveActivityWorkerTask?.cancel()
        liveActivityWorkerTask = nil

        pendingCheckpointTask?.cancel()
        pendingCheckpointTask = nil
    }
}

//
//  CyclingSessionAndAudioLiveTests.swift
//  VeloProTests
//
//  骑行总控引擎、云端神经网络语音播报、灵动岛实时活动与首次权限配置测试套件：
//  - CyclingSessionManager 全生命周期闭环、自动/手动暂停、防步行漏算、长隧道 180s 丢星衰减、瞬态落盘重试与误触隔离
//  - CosyVoice 本地缓存代际隔离、固定短句预热与 LRU 保护、4.5s 超时降级、抢占取消与 AVAudioSession Ducking
//  - RideLiveActivityManager 渲染字段去重、staleDate、单槽 Coalescing 与会话联动
//  - 首次权限串行协调器与宿主应用 Info.plist 核心能力统一校验
//

import AVFAudio
import CoreLocation
import Foundation
import SwiftData
import Synchronization
import Testing
@testable import VeloPro

private actor MockNeuralTTSClient: NeuralTTSClientProtocol {
    struct RequestRecord: Sendable, Equatable {
        let text: String
        let style: VoiceCueSpeakerStyle
        let timeoutSeconds: TimeInterval
    }

    enum Behavior: Sendable {
        case success(Data)
        case delayAndSuccess(milliseconds: Int, data: Data)
        case failure(NeuralTTSError)
        case perPhrase(@Sendable (String, VoiceCueSpeakerStyle) async throws -> Data)
    }

    private let behavior: Behavior
    private(set) var requests: [RequestRecord] = []

    init(behavior: Behavior) {
        self.behavior = behavior
    }

    func synthesize(text: String, style: VoiceCueSpeakerStyle, settings: RideSettings, timeoutSeconds: TimeInterval) async throws -> Data {
        requests.append(RequestRecord(text: text, style: style, timeoutSeconds: timeoutSeconds))
        switch behavior {
        case .success(let data): return data
        case .delayAndSuccess(let ms, let data):
            try await Task.sleep(for: .milliseconds(ms))
            return data
        case .failure(let error): throw error
        case .perPhrase(let handler): return try await handler(text, style)
        }
    }
}

@MainActor
private final class MockAudioSessionController: AudioSessionControlling {
    var primaryActivationError: (any Error)?
    var fallbackActivationError: (any Error)?
    var busyDeactivationFailuresRemaining = 0
    private(set) var activateCount = 0
    private(set) var fallbackActivateCount = 0
    private(set) var deactivateCount = 0
    private(set) var successfulDeactivateCount = 0

    func activateVoicePromptDucking() throws {
        activateCount += 1
        if let primaryActivationError { throw primaryActivationError }
    }

    func activateVoicePromptFallbackMixing() throws {
        fallbackActivateCount += 1
        if let fallbackActivationError { throw fallbackActivationError }
    }

    func deactivateVoicePromptDuckingThrowing() throws {
        deactivateCount += 1
        if busyDeactivationFailuresRemaining > 0 {
            busyDeactivationFailuresRemaining -= 1
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: AVAudioSession.ErrorCode.isBusy.rawValue
            )
        }
        successfulDeactivateCount += 1
    }
}

private actor MockLiveActivityTransport: RideLiveActivityTransportProtocol {
    nonisolated let areActivitiesEnabled: Bool
    private(set) var requestedAttributes: [RideActivityAttributes] = []
    private(set) var publishedStates: [RideActivityAttributes.ContentState] = []
    private(set) var publishedStaleDates: [Date?] = []
    private(set) var endedIDs: [String] = []
    private(set) var endAllCount = 0
    private var nextID = 1
    private var simulateDismissed = false
    private var updateGate: CheckedContinuation<Void, Never>?
    private var shouldBlockNextUpdate = false
    private var blockedEntered: CheckedContinuation<Void, Never>?

    init(areActivitiesEnabled: Bool = true) {
        self.areActivitiesEnabled = areActivitiesEnabled
    }

    func setSimulateDismissed(_ dismissed: Bool) { simulateDismissed = dismissed }
    func armBlockingNextUpdate() { shouldBlockNextUpdate = true }

    func waitUntilBlockedUpdateEntered() async {
        if updateGate != nil { return }
        await withCheckedContinuation { blockedEntered = $0 }
    }

    func releaseBlockedUpdate() {
        let gate = updateGate
        updateGate = nil
        gate?.resume()
    }

    func requestActivity(attributes: RideActivityAttributes, initialState: RideActivityAttributes.ContentState, staleDate: Date?) async -> String? {
        guard areActivitiesEnabled else { return nil }
        requestedAttributes.append(attributes)
        publishedStates.append(initialState)
        publishedStaleDates.append(staleDate)
        defer { nextID += 1 }
        return "mock-activity-\(nextID)"
    }

    func updateActivity(id: String, state: RideActivityAttributes.ContentState, staleDate: Date?) async -> Bool {
        if shouldBlockNextUpdate {
            shouldBlockNextUpdate = false
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                updateGate = cont
                let entered = blockedEntered
                blockedEntered = nil
                entered?.resume()
            }
        }
        if simulateDismissed { return false }
        publishedStates.append(state)
        publishedStaleDates.append(staleDate)
        return true
    }

    func endActivity(id: String, finalState: RideActivityAttributes.ContentState?) async { endedIDs.append(id) }
    func endAllActivities(finalState: RideActivityAttributes.ContentState?) async { endAllCount += 1 }
}

@Suite("骑行会话总控、神经网络语音播报、灵动岛与权限配置", .serialized)
struct CyclingSessionAndAudioLiveTests {
    private func drainMainActor() async {
        for _ in 0..<8 { await Task.yield() }
    }

    private func makeServerSettings(style: VoiceCueSpeakerStyle = .female) -> RideSettings {
        RideSettings(
            audioCueMode: .voice,
            voiceCueSpeakerStyle: style,
            serverBaseURL: "http://127.0.0.1:8765",
            serverAPIKey: "test-tts-key"
        )
    }

    // MARK: - 1. 骑行总控全生命周期与异常防护

    @Test("总控完整闭环：开始、自动/手动暂停冻结与防步行漏算、大位移恢复与结束落盘")
    @MainActor
    func fullRideLifecyclePauseGuardsAndLargeDisplacementResume() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 10, minute: 0))!
        let clock = MutableTestClock(startDate)

        let location = StubLocationService()
        let altimeter = StubAltimeterService(isRelativeAltitudeAvailable: true)
        let workout = StubWorkoutService()
        let voice = StubVoiceService()
        let trackStore = StubTrackFileStore()

        let settings = RideSettings(
            riderWeightKg: 70, bikeWeightKg: 9, bikeType: .road, maxHeartRate: 200,
            isAutoPauseEnabled: true, autoPauseSpeedThresholdKmh: 3, autoResumeSpeedThresholdKmh: 5,
            autoPauseDelaySeconds: 3, autoResumeDistanceMeters: 8, audioCueMode: .soundEffect, enableAutoSync: false
        )
        let manager = CyclingSessionManager(
            locationService: location, altimeterService: altimeter, workoutService: workout,
            voiceService: voice, trackStore: trackStore, syncService: StubSyncService(),
            nowProvider: { clock.now }, autoStartTickLoop: false
        )

        await manager.startRide(settings: settings)
        await manager.flushPendingEffects()
        let startCues = await voice.recordedCues.map(\.cue)
        #expect(manager.liveState.state == .riding && startCues == [.rideStarted])

        // 1. 骑行 8 秒累计 64m 里程（超过 50m 防误触门槛）、爬升、功率与心率
        await location.emit(TestSupport.makeNorthLocation(at: startDate, northMeters: 0, dopplerSpeed: 8.0))
        await altimeter.emit(AltimeterSample(timestamp: startDate, relativeAltitude: 0, pressureKPa: 101.2))
        await drainMainActor()
        for sec in 1...8 {
            let t = clock.advance(by: 1.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: Double(sec) * 8.0, gpsAltitude: 25 + Double(sec) * 0.5, dopplerSpeed: 8.0))
            await altimeter.emit(AltimeterSample(timestamp: t, relativeAltitude: Double(sec) * 0.5, pressureKPa: 101.2))
            await workout.emit(WorkoutMetricsSample(timestamp: t, heartRate: 150, activeCalories: nil))
            await drainMainActor()
            manager.stepTick(at: t)
        }
        #expect(manager.liveState.movingTime == 8.0 && manager.liveState.totalDistance > 60 && manager.liveState.currentHeartRate == 150)
        let distBeforePause = manager.liveState.totalDistance

        // 2. 刹停触发自动暂停 -> 暂停期间步行 100m 不计入里程 -> 重新加速恢复不产生动能功率尖峰
        for _ in 1...15 {
            let t = clock.advance(by: 1.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: 64.0, gpsAltitude: 29, dopplerSpeed: 0))
            await drainMainActor()
            manager.stepTick(at: t)
            if manager.liveState.state == .autoPaused { break }
        }
        await manager.flushPendingEffects()
        let pauseCount = await workout.pauseCount
        let immediatePauseCue = await voice.recordedCues.last?.cue
        // 红灯短停语音防抖：刚进入 .autoPaused 不立即播报暂停音，保持静默
        #expect(manager.liveState.state == .autoPaused && pauseCount == 1 && immediatePauseCue == .rideStarted)
        let movingWhilePaused = manager.liveState.movingTime
        let calsBeforePause = manager.liveState.activeCalories

        for step in 1...5 {
            let t = clock.advance(by: 24.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: 64 + Double(step) * 20, gpsAltitude: 29, dopplerSpeed: 0.8))
            await drainMainActor()
            manager.stepTick(at: t)
        }
        await manager.flushPendingEffects()
        let longPauseCue = await voice.recordedCues.last?.cue
        #expect(manager.liveState.state == .autoPaused && manager.liveState.movingTime == movingWhilePaused && longPauseCue == .autoPaused)

        var pos = 164.0
        for _ in 1...8 {
            let t = clock.advance(by: 1.0)
            pos += 7.0
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: pos, gpsAltitude: 28, dopplerSpeed: 7.0))
            await drainMainActor()
            manager.stepTick(at: t)
            if manager.liveState.state == .riding { break }
        }
        await manager.flushPendingEffects()
        #expect(manager.liveState.state == .riding && abs(manager.liveState.totalDistance - distBeforePause) < 0.2)
        #expect(manager.liveState.currentPower < 250 && manager.liveState.activeCalories - calsBeforePause < 1.0)

        // 3. 手动暂停大位移 600m 后恢复：首点立即接收且不计瞬移里程
        manager.manualPause()
        await manager.flushPendingEffects()
        #expect(manager.liveState.state == .manualPaused)
        let distAtManual = manager.liveState.totalDistance
        _ = clock.advance(by: 10.0)
        manager.manualResume()
        let resumeT = clock.advance(by: 1.0)
        await location.emit(TestSupport.makeNorthLocation(at: resumeT, northMeters: pos + 600, gpsAltitude: 28, dopplerSpeed: 7.5))
        await drainMainActor()
        manager.stepTick(at: resumeT)
        #expect(manager.liveState.currentSpeed > 6.5 && abs(manager.liveState.totalDistance - distAtManual) < 0.2)

        // 4. 结束保存落盘校验全指标不变量
        let context = try TestSupport.makeInMemoryModelContext()
        let record = try await manager.finishRide(modelContext: context)
        #expect(manager.liveState.state == .finished && record.elapsedTime > record.movingTime)
        let finishCount = await workout.finishCount
        let stopCount = await location.stopCount
        #expect(record.maxSpeed >= record.averageMovingSpeed && finishCount == 1 && stopCount == 1)
        if let avgP = record.averagePower, let np = record.normalizedPowerWatts, let maxP = record.maxPower {
            #expect(avgP <= np + 1e-6 && np <= maxP + 1e-6)
        }
    }

    @Test("长隧道 180 秒丢星衰减、0 心率 15 秒唤醒与结算补捞、起步防虚速、瞬态落盘重试与短误触隔离")
    @MainActor
    func tunnelBlackoutHeartRateBackfillLaunchGuardRetryAndAccidentalIsolation() async throws {
        // 1. 长隧道 180 秒丢星：超过 5s 归零不写重复点，出洞不产生 5400 km/h 异常分段
        let t0 = Date(timeIntervalSince1970: 1_700_200_000)
        let clock = MutableTestClock(t0)
        let location = StubLocationService()
        let altimeter = StubAltimeterService(isRelativeAltitudeAvailable: true)
        let workout = StubWorkoutService()
        await workout.setBackfillHeartRateSamples([
            HeartRateRawSample(uuid: UUID(), timestamp: t0.addingTimeInterval(2), bpm: 142),
            HeartRateRawSample(uuid: UUID(), timestamp: t0.addingTimeInterval(15), bpm: 158),
            HeartRateRawSample(uuid: UUID(), timestamp: t0.addingTimeInterval(200), bpm: 164)
        ])
        let flakyTrack = StubTrackFileStore(failSaveAttempts: 1)
        let manager = CyclingSessionManager(
            locationService: location, altimeterService: altimeter, workoutService: workout,
            voiceService: StubVoiceService(), trackStore: flakyTrack, syncService: StubSyncService(),
            nowProvider: { clock.now }, autoStartTickLoop: false
        )

        var settings = RideSettings.default
        settings.isAutoPauseEnabled = false
        settings.enableAutoSync = false
        await manager.startRide(settings: settings)

        // 起步前拦截早于开骑 2s 缓存旧定位
        await location.emit(TestSupport.makeNorthLocation(at: t0.addingTimeInterval(-2), northMeters: -7, dopplerSpeed: 3.5))
        await drainMainActor()
        #expect(manager.liveState.currentSpeed == 0 && manager.liveState.totalDistance == 0)

        // 洞前 10 秒爬坡（+6% 坡度）
        await location.emit(TestSupport.makeNorthLocation(at: t0, northMeters: 0, gpsAltitude: 20, dopplerSpeed: 8.0))
        await altimeter.emit(AltimeterSample(timestamp: t0, relativeAltitude: 0, pressureKPa: 101.2))
        await drainMainActor()
        for sec in 1...10 {
            let t = clock.advance(by: 1.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: Double(sec) * 8, gpsAltitude: 20 + Double(sec) * 0.48, dopplerSpeed: 8.0))
            await altimeter.emit(AltimeterSample(timestamp: t, relativeAltitude: Double(sec) * 0.48, pressureKPa: 101.2))
            await drainMainActor()
            manager.stepTick(at: t)
        }
        #expect(manager.liveState.currentSpeed > 7.0 && manager.liveState.currentGrade > 3.0)

        // 进入 180s 长隧道丢星：第 6s 归零，第 15s 触发 0 心率唤醒刷新 1 次，期间不写重复入口点
        var calsAtStale = 0.0
        var countAtStale = 0
        for sec in 1...180 {
            let t = clock.advance(by: 1.0)
            manager.stepTick(at: t)
            if sec == 6 {
                #expect(manager.liveState.currentSpeed == 0 && manager.liveState.currentGrade == 0 && manager.liveState.currentPower == 0)
                calsAtStale = manager.liveState.activeCalories
                countAtStale = manager.liveState.trackPoints.count
            }
        }
        await manager.flushPendingEffects()
        #expect(abs(manager.liveState.activeCalories - calsAtStale) < 1e-9 && manager.liveState.trackPoints.count == countAtStale)
        #expect(await workout.refreshCount >= 1)

        // 出洞 30 秒：坡度重锚归零，分段均速正常
        for exitSec in 1...30 {
            let t = clock.advance(by: 1.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: 80 + 1440 + Double(exitSec - 1) * 8, gpsAltitude: 25, dopplerSpeed: 8.0))
            await drainMainActor()
            manager.stepTick(at: t)
            if exitSec == 1 { #expect(manager.liveState.currentGrade == 0 && manager.liveState.maxSpeed < 12.0) }
        }
        let splits = RideSplitCalculator.calculateSplits(from: manager.liveState.trackPoints)
        #expect(!splits.isEmpty && splits.allSatisfy { ($0.averageSpeed * 3.6) >= 20 && ($0.averageSpeed * 3.6) <= 40 })

        // finishRide 瞬态写盘失败可幂等重试且 HealthKit 只 finish 一次并触发 0 心率补捞
        let context = try TestSupport.makeInMemoryModelContext()
        var threwOnce = false
        do { _ = try await manager.finishRide(modelContext: context) } catch { threwOnce = true }
        let firstFinishCount = await workout.finishCount
        #expect(threwOnce && manager.hasPendingFinalizedRide && firstFinishCount == 1)

        let record = try await manager.finishRide(modelContext: context, customTitle: "重试成功")
        let retryFinishCount = await workout.finishCount
        let backfillCount = await workout.fetchBackfillCount
        let trackSaveCalls = await flakyTrack.saveCallCount
        #expect(manager.liveState.state == .finished && retryFinishCount == 1 && backfillCount == 1)
        #expect(record.maxHeartRate == 164 && trackSaveCalls == 2)

        // 2. 误触隔离：极短误触丢弃 HealthKit 锻炼且标 .localOnly 不上传；室内无 GPS 25s 同样标 .localOnly
        #expect(RideRecord.shouldExcludeFromCloudSync(totalDistance: 0, movingTime: 60, trackPointCount: 0))
        #expect(!RideRecord.shouldExcludeFromCloudSync(totalDistance: 120, movingTime: 10, trackPointCount: 10))

        let spySync = StubSyncService()
        let tinyWorkout = StubWorkoutService()
        let tinyClock = MutableTestClock(t0)
        let tinyMgr = CyclingSessionManager(
            locationService: StubLocationService(), altimeterService: StubAltimeterService(),
            workoutService: tinyWorkout, voiceService: StubVoiceService(),
            trackStore: StubTrackFileStore(), syncService: spySync,
            nowProvider: { tinyClock.now }, autoStartTickLoop: false
        )
        await tinyMgr.startRide(settings: RideSettings(serverBaseURL: "http://127.0.0.1:8765", serverAPIKey: "k", enableAutoSync: true))
        for _ in 1...5 { tinyMgr.stepTick(at: tinyClock.advance(by: 1.0)) }
        let tinyRecord = try await tinyMgr.finishRide(modelContext: context)
        await tinyMgr.flushPendingEffects()
        let tinyDiscardCount = await tinyWorkout.discardCount
        #expect(tinyRecord.syncStatus == .localOnly && tinyDiscardCount == 1 && spySync.uploadedRideIDs.isEmpty)
    }

    // MARK: - 2. 云端神经网络语音播报、缓存版本隔离、4.5s 降级与 Ducking 抢占

    @Test("语音模式切换、选声优先级、CosyVoice 缓存命中与预热 LRU 保护、4.5s 超时降级与抢占取消")
    func voiceModesNeuralTTSCachePrewarmTimeoutFallbackAndPreemption() async throws {
        // 1. 声音提示模式默认 .soundEffect、选声优先级 premium > enhanced > default
        #expect(RideSettings.default.audioCueMode == .soundEffect)
        #expect(AudioCueMode.soundEffect.next == .voice && AudioCueMode.voice.next == .off && AudioCueMode.off.next == .soundEffect)
        #expect(SoundEffectCueSpec.spec(for: .autoPaused).systemSoundID != SoundEffectCueSpec.spec(for: .autoResumed).systemSoundID)
        #expect(SoundEffectCueSpec.spec(for: .buttonConfirmation).systemSoundID != SoundEffectCueSpec.spec(for: .autoResumed).systemSoundID)
        #expect(LocalSpeechUtteranceFormatter.format("12.5 公里，均速 28.4，心率 148，Velo Pro") == "12.5公里，均速28.4，心率148，Velo Pro")
        #expect(VoiceCueService.defaultOnlineTimeoutSeconds == 4.5 && VoiceCueService.defaultPrewarmTimeoutSeconds == 6.0)
        #expect(SpeechVoiceSelector.selectBestIdentifier(from: [
            SpeechVoiceCandidate(identifier: "en-p", language: "en-US", qualityRank: 3),
            SpeechVoiceCandidate(identifier: "zh-d", language: "zh-CN", qualityRank: 1),
            SpeechVoiceCandidate(identifier: "zh-e", language: "zh-CN", qualityRank: 2),
            SpeechVoiceCandidate(identifier: "zh-p", language: "zh-CN", qualityRank: 3)
        ]) == "zh-p")

        let tempDir = try TestSupport.makeTempDirectory(prefix: "NeuralTTS")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheStore = VoiceTTSCacheStore(baseDirectoryURL: tempDir, maxDynamicEntriesPerStyle: 3)
        let settings = makeServerSettings(style: .male)

        // 2. 在线合成落盘缓存，二次播报 0 网络请求命中本地 MP3
        let onlineMP3 = Data("ID3-ONLINE-MALE".utf8)
        let onlineClient = MockNeuralTTSClient(behavior: .success(onlineMP3))
        let onlineDriver = await MainActor.run { StubSpeechAudioDriver() }
        let onlineService = VoiceCueService(cacheStore: cacheStore, ttsClient: onlineClient, defaultServerSettings: settings, driverFactory: { onlineDriver })

        await onlineService.announceLiveRideMetrics(distanceMeters: 15_200, averageSpeedKmh: 27.6, heartRateBpm: 148, cadenceRpm: 86, speakerStyle: .male, serverSettings: settings)
        await onlineService.announceLiveRideMetrics(distanceMeters: 15_200, averageSpeedKmh: 27.6, heartRateBpm: 148, cadenceRpm: 86, speakerStyle: .male, serverSettings: settings)
        #expect((await onlineClient.requests).count == 1)
        let onlineSnap = await MainActor.run { (onlineDriver.playedAudioPayloads, onlineDriver.spokenCalls) }
        #expect(onlineSnap.0 == [onlineMP3, onlineMP3] && onlineSnap.1.isEmpty)

        // 3. 超时与 504 降级本地语音，且播放受限时保留有效缓存不浪费在线请求
        let slowClient = MockNeuralTTSClient(behavior: .delayAndSuccess(milliseconds: 500, data: Data("LATE".utf8)))
        let timeoutDriver = await MainActor.run { StubSpeechAudioDriver() }
        let timeoutService = VoiceCueService(cacheStore: cacheStore, ttsClient: slowClient, defaultServerSettings: settings, onlineTimeoutSeconds: 0.08, driverFactory: { timeoutDriver })
        let start = ContinuousClock.now
        await timeoutService.announceLowDi2Battery(percent: 15, speakerStyle: .male, serverSettings: settings)
        #expect(ContinuousClock.now - start < .milliseconds(350))
        #expect(await MainActor.run { timeoutDriver.spokenCalls.count == 1 && timeoutDriver.playedAudioPayloads.isEmpty })

        let pinnedMP3 = Data("ID3-PINNED".utf8)
        try await cacheStore.saveAudio(pinnedMP3, for: VoiceCue.autoPaused.spokenText, style: .female, isPinned: true)
        let unavailDriver = await MainActor.run {
            let d = StubSpeechAudioDriver()
            d.audioPlaybackOutcome = .playbackUnavailable
            return d
        }
        let unavailClient = MockNeuralTTSClient(behavior: .success(Data("UNUSED".utf8)))
        let unavailService = VoiceCueService(cacheStore: cacheStore, ttsClient: unavailClient, defaultServerSettings: makeServerSettings(style: .female), driverFactory: { unavailDriver })
        await unavailService.announce(.autoPaused, mode: .voice, speakerStyle: .female, serverSettings: makeServerSettings(style: .female))
        let unavailReqs = await unavailClient.requests
        let stillHasCached = await cacheStore.hasCachedAudio(for: VoiceCue.autoPaused.spokenText, style: .female)
        #expect(unavailReqs.isEmpty && stillHasCached)
        #expect(await MainActor.run { unavailDriver.spokenCalls.count == 1 })

        // 4. 在途旧请求被新播报安全抢占取消
        let preemptClient = MockNeuralTTSClient(behavior: .perPhrase { text, _ in
            if text == VoiceCue.autoPaused.spokenText {
                try await Task.sleep(for: .milliseconds(300))
                return Data("OLD".utf8)
            }
            return Data("FRESH".utf8)
        })
        let preemptDriver = await MainActor.run { StubSpeechAudioDriver() }
        let preemptCache = VoiceTTSCacheStore(baseDirectoryURL: try TestSupport.makeTempDirectory(prefix: "Preempt"))
        let preemptService = VoiceCueService(cacheStore: preemptCache, ttsClient: preemptClient, defaultServerSettings: settings, onlineTimeoutSeconds: 1.0, driverFactory: { preemptDriver })
        let first = Task { await preemptService.announce(.autoPaused, mode: .voice, speakerStyle: .female, serverSettings: settings) }
        try await Task.sleep(for: .milliseconds(30))
        let second = Task { await preemptService.announce(.autoResumed, mode: .voice, speakerStyle: .female, serverSettings: settings) }
        await first.value; await second.value
        #expect(await MainActor.run { preemptDriver.playedAudioPayloads == [Data("FRESH".utf8)] })

        // 5. 6 条固定短句预热跳过已缓存项，动态 LRU 绝不淘汰固定短句，且坏音频字节绝不写入缓存
        let allFixed = VoiceFixedPhraseCatalog.fixedPhrases(for: .female)
        #expect(allFixed.count == 6)
        #expect(SystemSpeechAudioDriver.isDecodableAudioData(Data("NOT_AN_MP3".utf8)) == false)
        let corruptCache = VoiceTTSCacheStore(baseDirectoryURL: try TestSupport.makeTempDirectory(prefix: "CorruptTTS"))
        let corruptClient = MockNeuralTTSClient(behavior: .success(Data("CORRUPT_HTML_ERROR".utf8)))
        let corruptService = VoiceCueService(cacheStore: corruptCache, ttsClient: corruptClient, defaultServerSettings: makeServerSettings(style: .female))
        await corruptService.announce(.rideStarted, mode: .voice, speakerStyle: .female, serverSettings: makeServerSettings(style: .female))
        #expect(await corruptCache.hasCachedAudio(for: VoiceCue.rideStarted.spokenText, style: .female) == false)

        let prewarmDriver = await MainActor.run { StubSpeechAudioDriver() }
        let prewarmClient = MockNeuralTTSClient(behavior: .perPhrase { text, style in Data("MP3:\(style.rawValue):\(text)".utf8) })
        let prewarmService = VoiceCueService(cacheStore: cacheStore, ttsClient: prewarmClient, defaultServerSettings: makeServerSettings(style: .female), driverFactory: { prewarmDriver })
        await prewarmService.prewarmFixedVoiceCuesIfNeeded(style: .female, serverSettings: makeServerSettings(style: .female))
        let firstPrewarmCount = await prewarmClient.requests.count
        #expect(firstPrewarmCount == allFixed.count - 1) // 1 条 autoPaused 已预写
        await prewarmService.prewarmFixedVoiceCuesIfNeeded(style: .female, serverSettings: makeServerSettings(style: .female))
        #expect((await prewarmClient.requests).count == firstPrewarmCount)

        // 参数化低电提示支持自定义设备标签与百分比
        let customLowBat = RideMetricsSpeechFormatter.lowBatteryText(deviceLabel: "踏频传感器", percent: 15)
        #expect(customLowBat.contains("踏频传感器") && customLowBat.contains("15"))

        for idx in 1...6 {
            try await cacheStore.saveAudio(Data("DYN-\(idx)".utf8), for: "\(idx).0 公里，均速 28.0", style: .female, isPinned: false)
            try await Task.sleep(for: .milliseconds(5))
        }
        for phrase in allFixed {
            #expect(await cacheStore.hasCachedAudio(for: phrase, style: .female))
        }
        let styleDir = try cacheStore.styleDirectoryURL(for: .female)
        let mp3Count = try FileManager.default.contentsOfDirectory(at: styleDir, includingPropertiesForKeys: nil).filter { $0.pathExtension.lowercased() == "mp3" }.count
        #expect(mp3Count == allFixed.count + 3)
    }

    @Test("AVAudioSession Ducking 激活/降级重试与释放守卫，及 CyclingSessionManager 音色风格全链路透传")
    @MainActor
    func audioSessionDuckingFallbackAndSpeakerStyleForwarding() async {
        let controller = MockAudioSessionController()
        let driver = SystemSpeechAudioDriver(audioSessionController: controller)
        #expect(driver.playAudioData(Data("invalid".utf8)) == false && controller.activateCount == 0)

        driver.speak("24.5 公里，均速 28.4", languageCode: "zh-CN", speakerStyle: .male)
        #expect(controller.activateCount == 1)
        driver.stopAll()
        driver.stopAll()
        #expect(controller.deactivateCount == 1)

        // 主 Ducking 报错时自动降级混音激活并在 stopAll 释放
        let fallbackCtrl = MockAudioSessionController()
        fallbackCtrl.primaryActivationError = NSError(domain: NSOSStatusErrorDomain, code: Int(AVAudioSession.ErrorCode.cannotStartPlaying.rawValue))
        let fallbackDriver = SystemSpeechAudioDriver(audioSessionController: fallbackCtrl)
        fallbackDriver.speak("18.6 公里，均速 29.2", languageCode: "zh-CN", speakerStyle: .female)
        #expect(fallbackCtrl.activateCount == 1 && fallbackCtrl.fallbackActivateCount == 1)
        fallbackDriver.stopAll()
        #expect(fallbackCtrl.deactivateCount == 1)

        #expect(SystemAudioSessionController.primaryConfiguration.options.contains([.duckOthers, .mixWithOthers]))

        // CyclingSessionManager 完整透传男声风格至启停、Di2 实时报数与低电提醒
        let voiceStub = StubVoiceService()
        let di2Stub = StubDi2ControllerService()
        let manager = CyclingSessionManager(
            locationService: StubLocationService(), altimeterService: StubAltimeterService(),
            workoutService: StubWorkoutService(), voiceService: voiceStub, di2Service: di2Stub,
            trackStore: StubTrackFileStore(), syncService: StubSyncService(), autoStartTickLoop: false
        )
        var settings = RideSettings.default
        settings.audioCueMode = .voice
        settings.voiceCueSpeakerStyle = .male
        settings.pairedDi2Device = Di2DeviceBinding(peripheralUUID: UUID().uuidString, name: "RDR7150")
        await manager.startRide(settings: settings)
        await manager.flushPendingEffects()
        let now = Date()
        await di2Stub.emitSample(Di2TelemetrySample(timestamp: now, connectionState: .connected, batteryLevel: 50, buttonEvents: [Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: now)]))
        await drainMainActor(); await manager.flushPendingEffects()
        await di2Stub.emitBattery(15, at: now.addingTimeInterval(1))
        await drainMainActor(); await manager.flushPendingEffects()
        manager.manualPause()
        await manager.flushPendingEffects()
        #expect(await voiceStub.recordedCues.contains(.init(cue: .rideStarted, mode: .voice, speakerStyle: .male)))
        #expect(await voiceStub.liveMetricsAnnouncements.map(\.speakerStyle) == [.male])
        #expect(await voiceStub.lowBatteryAnnouncements == [.init(percent: 15, speakerStyle: .male)])
        await manager.discardRide()
    }

    // MARK: - 3. LiveActivity 节流、字段去重与单槽 Coalescing

    @Test("LiveActivity 渲染字段格式化与去重、staleDate 窗口、节流穿透、单槽 Coalescing 与会话联动")
    @MainActor
    func liveActivityDedupeStaleDateCoalescingAndSessionLifecycle() async throws {
        // 1. 仅校验 3 个真正在 Widget 渲染的格式化器及暂停态语义
        let active = RideActivityAttributes.ContentState(averageSpeedKmh: 23.66, distanceKm: 12.456, movingTimeSeconds: 3725, status: .riding)
        #expect(active.formattedAverageSpeed == "23.7" && active.formattedDistance == "12.46" && active.formattedCompactMovingTime == "1:02:05" && !active.status.isPaused)
        let paused = RideActivityAttributes.ContentState(heartRateBpm: 150, isHeartRateValid: false, distanceKm: 12.4, movingTimeSeconds: 10, status: .autoPaused)
        #expect(paused.heartRateBpm == nil && paused.formattedCompactMovingTime == "00:10" && paused.status.isPaused)

        // 2. 系统关闭实时活动优雅降级
        let disabledTransport = MockLiveActivityTransport(areActivitiesEnabled: false)
        let disabledMgr = RideLiveActivityManager(transport: disabledTransport, throttleInterval: 2.0)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        await disabledMgr.start(rideID: UUID(), startDate: t0, initialState: .init(status: .riding))
        #expect(await disabledTransport.requestedAttributes.isEmpty)

        // 3. 渲染字段去重 + staleDate (活跃 120s / 暂停 600s) + 状态切换即时穿透
        let transport = MockLiveActivityTransport(areActivitiesEnabled: true)
        let laMgr = RideLiveActivityManager(transport: transport, throttleInterval: 6.0)
        await laMgr.start(rideID: UUID(), startDate: t0, initialState: .init(averageSpeedKmh: 24.0, distanceKm: 1.00, movingTimeSeconds: 150, status: .riding, movingTimerStartDate: t0.addingTimeInterval(-150)))
        #expect(await transport.publishedStaleDates.last == t0.addingTimeInterval(120))
        // 未渲染字段（瞬时速度/心率/功率）变化 -> 跳过 IPC
        await laMgr.update(state: .init(currentSpeedKmh: 31.2, averageSpeedKmh: 24.0, heartRateBpm: 162, isHeartRateValid: true, distanceKm: 1.00, movingTimeSeconds: 160, estimatedPowerWatts: 260, status: .riding, movingTimerStartDate: t0.addingTimeInterval(-149.6)), timestamp: t0.addingTimeInterval(10), force: false)
        #expect(await transport.publishedStates.count == 1)
        // 可见距离变化 -> 推送并刷新 120s staleDate
        await laMgr.update(state: .init(averageSpeedKmh: 24.0, distanceKm: 1.08, movingTimeSeconds: 162, status: .riding, movingTimerStartDate: t0.addingTimeInterval(-150)), timestamp: t0.addingTimeInterval(12), force: false)
        let states2 = await transport.publishedStates.count
        let stale2 = await transport.publishedStaleDates.last
        #expect(states2 == 2 && stale2 == t0.addingTimeInterval(132))
        // 切入暂停 -> 即时穿透且 staleDate = 600s
        await laMgr.update(state: .init(averageSpeedKmh: 24.0, distanceKm: 1.08, movingTimeSeconds: 162, status: .autoPaused), timestamp: t0.addingTimeInterval(13), force: false)
        let states3 = await transport.publishedStates.count
        let stale3 = await transport.publishedStaleDates.last
        #expect(states3 == 3 && stale3 == t0.addingTimeInterval(613))
        await laMgr.end(finalState: nil)

        // 4. 单槽 Coalescing 防止慢 IPC 堆积，被划掉后停止发送
        let coalTransport = MockLiveActivityTransport(areActivitiesEnabled: true)
        let coalMgr = RideLiveActivityManager(transport: coalTransport, throttleInterval: 1.0)
        await coalMgr.start(rideID: UUID(), startDate: t0, initialState: .init(averageSpeedKmh: 20, distanceKm: 0, status: .riding, movingTimerStartDate: t0))
        await coalTransport.armBlockingNextUpdate()
        let inFlight = Task {
            await coalMgr.update(state: .init(averageSpeedKmh: 21, distanceKm: 0.5, status: .riding, movingTimerStartDate: t0), timestamp: t0.addingTimeInterval(5), force: false)
        }
        await coalTransport.waitUntilBlockedUpdateEntered()
        for step in 1...15 {
            await coalMgr.update(state: .init(averageSpeedKmh: 21 + Double(step) * 0.2, distanceKm: Double(step), status: .riding, movingTimerStartDate: t0), timestamp: t0.addingTimeInterval(Double(5 + step * 2)), force: false)
        }
        await coalTransport.releaseBlockedUpdate()
        await inFlight.value
        let coalStates = await coalTransport.publishedStates
        #expect(coalStates.count == 3 && coalStates.last?.distanceKm == 15.0)

        await coalTransport.setSimulateDismissed(true)
        await coalMgr.update(state: .init(averageSpeedKmh: 26, distanceKm: 16, status: .riding, movingTimerStartDate: t0), timestamp: t0.addingTimeInterval(100), force: true)
        await coalTransport.setSimulateDismissed(false)
        await coalMgr.update(state: .init(averageSpeedKmh: 27, distanceKm: 17, status: .riding, movingTimerStartDate: t0), timestamp: t0.addingTimeInterval(120), force: true)
        #expect(await coalTransport.publishedStates.count == 3)
    }

    @Test("RideLiveActivityManager checkpoint staleDate from referenceDate, <30% TTL renewal, and startup retry stale cleanup guard")
    @MainActor
    func liveActivityCheckpointStaleDateRenewalAndStartupCleanupGuard() async {
        // 1. P2-1: checkpoint start computes staleDate from referenceDate (not historical startDate) and renews below 30% TTL
        let transport = MockLiveActivityTransport()
        let manager = RideLiveActivityManager(transport: transport, throttleInterval: 6.0)
        let historicalStart = Date(timeIntervalSince1970: 1_760_000_000)
        let resumeReference = historicalStart.addingTimeInterval(7200)
        let steadyState = RideActivityAttributes.ContentState(
            averageSpeedKmh: 28.0,
            distanceKm: 25.0,
            status: .riding,
            movingTimerStartDate: resumeReference.addingTimeInterval(-3000)
        )
        await manager.start(
            rideID: UUID(),
            startDate: historicalStart,
            referenceDate: resumeReference,
            initialState: steadyState
        )
        let initialStale = await transport.publishedStaleDates.first ?? nil
        #expect(initialStale == resumeReference.addingTimeInterval(RideLiveActivityManager.activeStaleWindowSeconds))

        // At +30s (remaining TTL = 90s > 36s), visually identical state is deduped
        await manager.update(state: steadyState, timestamp: resumeReference.addingTimeInterval(30), force: false)
        #expect(await transport.publishedStates.count == 1)

        // At +85s (remaining TTL = 35s <= 36s = 30% of 120s), renewal heartbeat bypasses visual dedup
        let renewalTime = resumeReference.addingTimeInterval(85)
        await manager.update(state: steadyState, timestamp: renewalTime, force: false)
        #expect(await transport.publishedStates.count == 2)
        let renewedStale = await transport.publishedStaleDates.last ?? nil
        #expect(renewedStale == renewalTime.addingTimeInterval(RideLiveActivityManager.activeStaleWindowSeconds))

        // 2. P1-6: HealthKitSessionStartupCoordinator skips failure cleanupBeforeAttempt when generation is stale
        let isCurrent = Mutex<Bool>(true)
        let failureCleanupCount = Mutex<Int>(0)
        let outcome: HealthKitSessionStartupCoordinator.Outcome<Int> = await HealthKitSessionStartupCoordinator.startWithRetry(
            retryDelay: .milliseconds(1),
            maxAttempts: 2,
            isStillCurrent: { isCurrent.withLock { $0 } },
            cleanupBeforeAttempt: { _, isFailureCleanup in
                if isFailureCleanup {
                    failureCleanupCount.withLock { $0 += 1 }
                }
            },
            attemptStart: { _ in
                // Session became stale while attemptStart was awaiting
                isCurrent.withLock { $0 = false }
                throw CancellationError()
            }
        )
        #expect(outcome.status == .idle && failureCleanupCount.withLock { $0 } == 0)

        // 3. P2-4: manualResume accumulates paused elapsed time since lastTickDate before updating lastTickDate
        let clock = MutableTestClock(historicalStart)
        let managerSession = CyclingSessionManager(
            locationService: StubLocationService(),
            altimeterService: StubAltimeterService(),
            workoutService: StubWorkoutService(),
            voiceService: StubVoiceService(),
            cadenceService: StubCadenceSensorService(),
            di2Service: StubDi2ControllerService(),
            liveActivityService: StubLiveActivityService(),
            trackStore: StubTrackFileStore(),
            checkpointStore: StubCheckpointStore(),
            syncService: StubSyncService(),
            nowProvider: { clock.now },
            autoStartTickLoop: false
        )
        await managerSession.startRide(settings: .default)
        clock.advance(by: 10)
        managerSession.stepTick(at: clock.now)
        managerSession.manualPause()
        clock.advance(by: 25)
        managerSession.manualResume()
        #expect(managerSession.liveState.elapsedTime == 35.0)
        #expect(managerSession.liveState.movingTime == 10.0)
        await managerSession.discardRide()
    }

    // MARK: - 4. 首次权限串行协调与统一 Info.plist 核心能力校验

    @Test("首次权限协调器按定位、运动、健康严格串行且仅执行一次，宿主 Info.plist 核心权限与后台模式完备")
    @MainActor
    func serialInitialPermissionsAndUnifiedInfoPlistCapabilities() async {
        // 1. 首次权限串行执行且幂等
        let (defaults, suiteName) = TestSupport.makeIsolatedUserDefaults(prefix: "InitPerm")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var order: [String] = []
        var completed = 0
        let coordinator = InitialPermissionCoordinator(
            userDefaults: defaults,
            requestLocationPermission: { order.append("location") },
            requestMotionPermission: { order.append("motion") },
            requestHealthKitPermission: { order.append("healthkit") }
        )
        #expect(await coordinator.runIfNeeded { completed += 1 } == true)
        #expect(order == ["location", "motion", "healthkit"] && completed == 1 && coordinator.hasCompletedFlow)
        #expect(await coordinator.runIfNeeded { completed += 1 } == false && completed == 1)

        // 2. 统一唯一的宿主应用 Info.plist 核心能力校验（替代原先 7 处分散检查）
        let info = Bundle.main.infoDictionary ?? [:]
        for key in [
            "NSLocationWhenInUseUsageDescription",
            "NSLocationAlwaysAndWhenInUseUsageDescription",
            "NSMotionUsageDescription",
            "NSHealthShareUsageDescription",
            "NSHealthUpdateUsageDescription",
            "NSBluetoothAlwaysUsageDescription",
            "NSPhotoLibraryAddUsageDescription"
        ] {
            let value = info[key] as? String
            #expect(value?.isEmpty == false, "Missing Info.plist key: \(key)")
        }
        #expect(info["NSAppleMusicUsageDescription"] == nil)

        let bgModes = info["UIBackgroundModes"] as? [String] ?? []
        #expect(bgModes.contains("location") && bgModes.contains("bluetooth-central") && bgModes.contains("audio"))
        #expect(!bgModes.contains("processing"))

        let ats = info["NSAppTransportSecurity"] as? [String: Any]
        let allowsArbitrary = (ats?["NSAllowsArbitraryLoads"] as? Bool) == true
        let exceptionDomains = ats?["NSExceptionDomains"] as? [String: Any]
        #expect(allowsArbitrary || exceptionDomains?.isEmpty == false)
    }

    @Test("P1-12: 结算页静默冻结 autoPaused 为 manualPaused，且收尾纯结算零自动暂停/零额外语音副作用")
    @MainActor
    func finishSheetFreezeAutoPauseAndPureFinalizationSettlement() async throws {
        let clock = MutableTestClock(Date(timeIntervalSince1970: 1_767_200_000))
        let loc = StubLocationService()
        let voice = StubVoiceService()
        let liveActivity = StubLiveActivityService()
        let mgr = CyclingSessionManager(
            locationService: loc,
            altimeterService: StubAltimeterService(),
            workoutService: StubWorkoutService(),
            voiceService: voice,
            liveActivityService: liveActivity,
            trackStore: StubTrackFileStore(),
            checkpointStore: StubCheckpointStore(),
            syncService: StubSyncService(),
            nowProvider: { clock.now },
            autoStartTickLoop: false
        )
        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.isAutoPauseEnabled = true

        await mgr.startRide(settings: settings)
        // 先推进一段高速移动破冰，再减速静止触发 .autoPaused
        for sec in 1...4 {
            let t = clock.advance(by: 1)
            await loc.emit(TestSupport.makeNorthLocation(at: t, northMeters: Double(sec) * 8.0, dopplerSpeed: 8.0))
            await Task.yield()
            mgr.stepTick(at: t)
        }
        for _ in 1...5 {
            let t = clock.advance(by: 1)
            await loc.emit(TestSupport.makeNorthLocation(at: t, northMeters: 32.0, dopplerSpeed: 0.0))
            await Task.yield()
            mgr.stepTick(at: t)
        }
        #expect(mgr.liveState.state == .autoPaused)
        await mgr.flushPendingEffects()
        let cueCountBeforeFreeze = await voice.recordedCues.count

        // 1. freezeAutoPauseForFinishSheet 静默转为 .manualPaused，不触发语音播报
        mgr.freezeAutoPauseForFinishSheet()
        await mgr.flushPendingEffects()
        #expect(mgr.liveState.state == .manualPaused)
        #expect(await voice.recordedCues.count == cueCountBeforeFreeze)

        // 2. 恢复骑行后推进 10s（超过 3s 自动暂停门槛且速度为 0），直接 finishRide：
        //    收尾纯结算绝不触发 .autoPaused 语音或状态切换，仅在最终落盘后播报 .rideFinished
        mgr.manualResume()
        await mgr.flushPendingEffects()
        let cuesBeforeFinish = await voice.recordedCues.count
        _ = clock.advance(by: 10)
        let ctx = try TestSupport.makeInMemoryModelContext()
        _ = try await mgr.finishRide(modelContext: ctx)
        let cuesAfterFinish = await voice.recordedCues.map(\.cue)
        let trailingCues = Array(cuesAfterFinish.dropFirst(cuesBeforeFinish))
        #expect(trailingCues == [.rideFinished])
    }

    @Test("A6: AVAudioSession 去激活遇 isBusy(560030580) 执行有界退避重试，且新播报到达立即作废旧世代重试")
    @MainActor
    func audioSessionDeactivationIsBusyBackoffAndGenerationGuard() async throws {
        let controller = MockAudioSessionController()
        let driver = SystemSpeechAudioDriver(
            audioSessionController: controller,
            deactivationRetryDelays: [.milliseconds(15), .milliseconds(15), .milliseconds(15)]
        )

        // 1. 前 2 次 isBusy 退避重试，第 3 次成功释放；释放成功前 isAudioSessionActive 必须保持 true
        controller.busyDeactivationFailuresRemaining = 2
        driver.speak("测试播报一", languageCode: "zh-CN")
        #expect(driver.isAudioSessionActive == true)
        driver.stopAll()
        #expect(controller.deactivateCount == 1)
        #expect(controller.successfulDeactivateCount == 0)
        #expect(driver.isAudioSessionActive == true)

        for _ in 0..<40 where driver.isAudioSessionActive {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(driver.isAudioSessionActive == false)
        #expect(controller.deactivateCount == 3)
        #expect(controller.successfulDeactivateCount == 1)

        // 2. 重试休眠期间新播报激活：世代递增立即取消旧重试，绝不误停新播报会话
        controller.busyDeactivationFailuresRemaining = 1
        driver.speak("测试播报二", languageCode: "zh-CN")
        driver.stopAll()
        #expect(driver.isAudioSessionActive == true)
        let deactivatesBeforeNewCue = controller.deactivateCount

        driver.speak("测试播报三", languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(60))
        #expect(driver.isAudioSessionActive == true)
        #expect(controller.deactivateCount == deactivatesBeforeNewCue)
        #expect(controller.successfulDeactivateCount == 1)

        driver.stopAll()
        #expect(driver.isAudioSessionActive == false)
    }

    @Test("B2/B3/B6/B7: 后台 18s 灵动岛节流与状态穿透、30s 断点与退后台脏刷盘、活跃态跳过健康刷新及手动暂停停启气压计平滑重锚")
    @MainActor
    func longRideLiveActivity18sThrottleCheckpoint30sIdleRefreshGateAndAltimeterManualPause() async throws {
        // 1. B2: 后台 18s 节流 + 暂停/恢复状态切换零延迟穿透
        #expect(RideLiveActivityManager.defaultThrottleInterval == 6.0)
        #expect(RideLiveActivityManager.backgroundThrottleInterval == 18.0)

        let t0 = Date(timeIntervalSince1970: 1_768_000_000)
        let laTransport = MockLiveActivityTransport(areActivitiesEnabled: true)
        let laManager = RideLiveActivityManager(transport: laTransport)
        await laManager.setBackgroundMode(true)
        await laManager.start(
            rideID: UUID(),
            startDate: t0,
            initialState: .init(averageSpeedKmh: 25.0, distanceKm: 1.00, movingTimeSeconds: 144, status: .riding, movingTimerStartDate: t0.addingTimeInterval(-144))
        )
        #expect(await laTransport.publishedStates.count == 1)

        // 后台 +6s / +12s / +17s 即使距离可见变化也一律节流跳过
        for offset in [6.0, 12.0, 17.0] {
            await laManager.update(
                state: .init(averageSpeedKmh: 25.0, distanceKm: 1.00 + offset * 0.01, movingTimeSeconds: Int(144 + offset), status: .riding, movingTimerStartDate: t0.addingTimeInterval(-144)),
                timestamp: t0.addingTimeInterval(offset),
                force: false
            )
        }
        #expect(await laTransport.publishedStates.count == 1)

        // 满 +18s 正常放行一次 IPC
        await laManager.update(
            state: .init(averageSpeedKmh: 25.0, distanceKm: 1.25, movingTimeSeconds: 162, status: .riding, movingTimerStartDate: t0.addingTimeInterval(-144)),
            timestamp: t0.addingTimeInterval(18.0),
            force: false
        )
        #expect(await laTransport.publishedStates.count == 2)

        // +20s（距上次仅 2s）进入 .manualPaused 必须立即穿透，+22s 恢复 .riding 同样立即穿透
        await laManager.update(
            state: .init(averageSpeedKmh: 25.0, distanceKm: 1.25, movingTimeSeconds: 162, status: .manualPaused),
            timestamp: t0.addingTimeInterval(20.0),
            force: false
        )
        #expect(await laTransport.publishedStates.count == 3)
        #expect(await laTransport.publishedStates.last?.status == .manualPaused)

        await laManager.update(
            state: .init(averageSpeedKmh: 25.0, distanceKm: 1.25, movingTimeSeconds: 162, status: .riding, movingTimerStartDate: t0.addingTimeInterval(-142)),
            timestamp: t0.addingTimeInterval(22.0),
            force: false
        )
        #expect(await laTransport.publishedStates.count == 4)
        #expect(await laTransport.publishedStates.last?.status == .riding)
        await laManager.end(finalState: nil)

        // 2. B6: 前台空闲刷新门控在骑行活跃态（riding / autoPaused / manualPaused）全部跳过，仅 idle / finished 放行
        #expect(!RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: .riding))
        #expect(!RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: .autoPaused))
        #expect(!RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: .manualPaused))
        #expect(RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: .idle))
        #expect(RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: .finished))

        // 3. B1 + B3 + B7: 30s 断点节流、退后台脏刷盘、定位精度暂停联动，以及手动暂停停/启 CMAltimeter 平滑重锚无虚假爬升
        #expect(CyclingSessionManager.checkpointIntervalSeconds == 30.0)
        let clock = MutableTestClock(t0)
        let location = StubLocationService()
        let altimeter = StubAltimeterService(isRelativeAltitudeAvailable: true)
        let checkpointStore = StubCheckpointStore()
        let manager = CyclingSessionManager(
            locationService: location,
            altimeterService: altimeter,
            workoutService: StubWorkoutService(),
            voiceService: StubVoiceService(),
            liveActivityService: StubLiveActivityService(),
            trackStore: StubTrackFileStore(),
            checkpointStore: checkpointStore,
            syncService: StubSyncService(),
            nowProvider: { clock.now },
            autoStartTickLoop: false
        )

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.isAutoPauseEnabled = false
        await manager.startRide(settings: settings)
        let initialAltStarts = await altimeter.startCount
        let initialAltStops = await altimeter.stopCount
        #expect(initialAltStarts == 1 && initialAltStops == 0)

        // 骑行 20 秒并爬升 15m（< 30s 周期不触发定期断点落盘）
        await location.emit(TestSupport.makeNorthLocation(at: t0, northMeters: 0, gpsAltitude: 100.0, verticalAccuracy: 6.0, dopplerSpeed: 7.0))
        await altimeter.emit(AltimeterSample(timestamp: t0, relativeAltitude: 0.0, pressureKPa: 101.2))
        await drainMainActor()
        for sec in 1...20 {
            let tick = clock.advance(by: 1.0)
            let relAlt = Double(sec) * 0.75
            await location.emit(TestSupport.makeNorthLocation(at: tick, northMeters: Double(sec) * 7.0, gpsAltitude: 100.0 + relAlt, verticalAccuracy: 6.0, dopplerSpeed: 7.0))
            await altimeter.emit(AltimeterSample(timestamp: tick, relativeAltitude: relAlt, pressureKPa: 101.2))
            await drainMainActor()
            manager.stepTick(at: tick)
        }
        await manager.flushPendingEffects()
        #expect(await checkpointStore.saveCallCount == 0)
        #expect(abs(manager.liveState.currentAltitude - 115.0) < 0.2)
        #expect(abs(manager.liveState.totalElevationGain - 15.0) < 0.2)

        // 切入后台（脏轨迹）立即落盘断点并通知定位服务降级精度
        manager.handleApplicationScenePhaseChange(isForeground: false)
        await manager.flushPendingEffects()
        #expect(await checkpointStore.saveCallCount == 1)
        #expect(await location.foregroundTransitions.last == false)

        // 手动暂停停止 CMAltimeter 并通知定位暂停；恢复后重启 CMAltimeter（相对高度从 0 重新归零）平滑衔接无尖峰无虚假爬升
        manager.manualPause()
        await manager.flushPendingEffects()
        #expect(await altimeter.stopCount == 1)
        #expect(await location.pausedTransitions.last == true)

        _ = clock.advance(by: 60.0)
        manager.manualResume()
        await manager.flushPendingEffects()
        #expect(await altimeter.startCount == 2)
        #expect(await location.pausedTransitions.last == false)

        // 模拟真实 iOS 重启 CMAltimeter 后 relativeAltitude 归零重新计起（0.0 -> 0.5 -> 3.0）
        let r1 = clock.advance(by: 1.0)
        await altimeter.emit(AltimeterSample(timestamp: r1, relativeAltitude: 0.0, pressureKPa: 101.0))
        let r2 = clock.advance(by: 1.0)
        await altimeter.emit(AltimeterSample(timestamp: r2, relativeAltitude: 0.5, pressureKPa: 101.0))
        let r3 = clock.advance(by: 1.0)
        await altimeter.emit(AltimeterSample(timestamp: r3, relativeAltitude: 3.0, pressureKPa: 101.0))
        await drainMainActor()

        #expect(abs(manager.liveState.currentAltitude - 118.0) < 0.2)
        #expect(abs(manager.liveState.totalElevationGain - 18.0) < 0.2)

        await manager.discardRide()
    }

    @Test("对称红灯短停语音防抖（<20s 双向静默 / >=20s 对称播报）与结算页停留防 endDate 漂移锚定")
    @MainActor
    func symmetricRedLightVoiceDebounceAndFinishSheetEndDateAnchor() async throws {
        let t0 = Date(timeIntervalSince1970: 1_769_000_000)
        let clock = MutableTestClock(t0)
        let location = StubLocationService()
        let workout = StubWorkoutService()
        let voice = StubVoiceService()
        let manager = CyclingSessionManager(
            locationService: location,
            altimeterService: StubAltimeterService(),
            workoutService: workout,
            voiceService: voice,
            trackStore: StubTrackFileStore(),
            checkpointStore: StubCheckpointStore(),
            syncService: StubSyncService(),
            nowProvider: { clock.now },
            autoStartTickLoop: false
        )

        var settings = RideSettings.default
        settings.enableAutoSync = false
        settings.isAutoPauseEnabled = true
        settings.audioCueMode = .voice

        await manager.startRide(settings: settings)
        await manager.flushPendingEffects()
        #expect(await voice.recordedCues.map(\.cue) == [.rideStarted])

        // 骑行 8 秒破冰并累计 > 60m
        var pos = 0.0
        await location.emit(TestSupport.makeNorthLocation(at: t0, northMeters: 0, dopplerSpeed: 8.0))
        await drainMainActor()
        for _ in 1...8 {
            let t = clock.advance(by: 1.0)
            pos += 8.0
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: pos, dopplerSpeed: 8.0))
            await drainMainActor()
            manager.stepTick(at: t)
        }

        // 1. 短红灯停顿（仅 10s < 20s）：自动暂停与恢复全程零语音打扰
        for _ in 1...6 {
            let t = clock.advance(by: 1.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: pos, dopplerSpeed: 0.0))
            await drainMainActor()
            manager.stepTick(at: t)
            if manager.liveState.state == .autoPaused { break }
        }
        #expect(manager.liveState.state == .autoPaused)
        for _ in 1...8 {
            let t = clock.advance(by: 1.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: pos, dopplerSpeed: 0.0))
            await drainMainActor()
            manager.stepTick(at: t)
        }
        // 在 12s 时加速离开 > 18m 恢复
        for _ in 1...4 {
            let t = clock.advance(by: 1.0)
            pos += 8.0
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: pos, dopplerSpeed: 8.0))
            await drainMainActor()
            manager.stepTick(at: t)
            if manager.liveState.state == .riding { break }
        }
        await manager.flushPendingEffects()
        #expect(manager.liveState.state == .riding)
        #expect(await voice.recordedCues.map(\.cue) == [.rideStarted])

        // 2. 长停顿（>= 20s）：满 20s 播报 .autoPaused，恢复时对称播报 .autoResumed
        for _ in 1...6 {
            let t = clock.advance(by: 1.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: pos, dopplerSpeed: 0.0))
            await drainMainActor()
            manager.stepTick(at: t)
            if manager.liveState.state == .autoPaused { break }
        }
        #expect(manager.liveState.state == .autoPaused)
        for _ in 1...21 {
            let t = clock.advance(by: 1.0)
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: pos, dopplerSpeed: 0.0))
            await drainMainActor()
            manager.stepTick(at: t)
        }
        await manager.flushPendingEffects()
        #expect(await voice.recordedCues.map(\.cue) == [.rideStarted, .autoPaused])

        for _ in 1...4 {
            let t = clock.advance(by: 1.0)
            pos += 8.0
            await location.emit(TestSupport.makeNorthLocation(at: t, northMeters: pos, dopplerSpeed: 8.0))
            await drainMainActor()
            manager.stepTick(at: t)
            if manager.liveState.state == .riding { break }
        }
        await manager.flushPendingEffects()
        #expect(manager.liveState.state == .riding)
        #expect(await voice.recordedCues.map(\.cue) == [.rideStarted, .autoPaused, .autoResumed])

        // 3. 结算页停骑锚点：先验证取消结算页并继续骑行能清空锚点，再验证停留 60s 后保存 endDate 锚定于进入结算页时刻
        manager.manualPause()
        await manager.flushPendingEffects()
        #expect(await voice.recordedCues.last?.cue == .manualPaused)

        manager.freezeAutoPauseForFinishSheet()
        _ = clock.advance(by: 15.0)
        manager.clearFinishSheetStopAnchor()
        manager.manualResume()
        await manager.flushPendingEffects()
        #expect(await voice.recordedCues.last?.cue == .autoResumed)

        let postResumeTick = clock.advance(by: 2.0)
        pos += 16.0
        await location.emit(TestSupport.makeNorthLocation(at: postResumeTick, northMeters: pos, dopplerSpeed: 8.0))
        await drainMainActor()
        manager.stepTick(at: postResumeTick)

        manager.manualPause()
        let trueStopDate = clock.now
        manager.freezeAutoPauseForFinishSheet()

        // 模拟用户在结算页休息/命名停留 60 秒且期间心跳照常运转
        for _ in 1...60 {
            let lingerTick = clock.advance(by: 1.0)
            manager.stepTick(at: lingerTick)
        }
        #expect(clock.now == trueStopDate.addingTimeInterval(60.0))

        let context = try TestSupport.makeInMemoryModelContext()
        let savedRecord = try await manager.finishRide(modelContext: context)
        let exportedHKDate = await workout.finishedEndDates.last

        #expect(savedRecord.endDate == trueStopDate)
        #expect(exportedHKDate == trueStopDate)
        #expect(savedRecord.elapsedTime >= savedRecord.movingTime)
        #expect(abs(savedRecord.elapsedTime - trueStopDate.timeIntervalSince(t0)) < 1e-6)
    }
}

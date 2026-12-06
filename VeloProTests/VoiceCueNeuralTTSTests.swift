//
//  VoiceCueNeuralTTSTests.swift
//  VeloProTests
//

import AVFAudio
import CoreLocation
import Foundation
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

    func synthesize(
        text: String,
        style: VoiceCueSpeakerStyle,
        settings: RideSettings,
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        requests.append(RequestRecord(text: text, style: style, timeoutSeconds: timeoutSeconds))
        switch behavior {
        case .success(let data):
            return data
        case .delayAndSuccess(let milliseconds, let data):
            try await Task.sleep(for: .milliseconds(milliseconds))
            return data
        case .failure(let error):
            throw error
        case .perPhrase(let handler):
            return try await handler(text, style)
        }
    }
}

@MainActor
private final class NeuralRecordingSpeechDriver: SpeechAudioDriverProtocol {
    struct SpokenRecord: Equatable {
        let text: String
        let languageCode: String
        let speakerStyle: VoiceCueSpeakerStyle
    }

    var shouldAcceptAudioPlayback: Bool = true
    var forcedAudioPlaybackOutcome: AudioPlaybackOutcome?
    private(set) var playedEffects: [SoundEffectCueSpec] = []
    private(set) var playedAudioData: [Data] = []
    private(set) var spokenCalls: [SpokenRecord] = []
    private(set) var stopCount: Int = 0

    func playSoundEffect(_ spec: SoundEffectCueSpec) {
        playedEffects.append(spec)
    }

    func playAudioData(_ data: Data) -> Bool {
        playedAudioData.append(data)
        return shouldAcceptAudioPlayback
    }

    func playAudioDataWithOutcome(_ data: Data) -> AudioPlaybackOutcome {
        playedAudioData.append(data)
        if let forcedAudioPlaybackOutcome {
            return forcedAudioPlaybackOutcome
        }
        return shouldAcceptAudioPlayback ? .played : .decodeFailed
    }

    func speak(_ text: String, languageCode: String) {
        spokenCalls.append(SpokenRecord(text: text, languageCode: languageCode, speakerStyle: .female))
    }

    func speak(_ text: String, languageCode: String, speakerStyle: VoiceCueSpeakerStyle) {
        spokenCalls.append(SpokenRecord(text: text, languageCode: languageCode, speakerStyle: speakerStyle))
    }

    func stopAll() {
        stopCount += 1
    }
}

@MainActor
private final class MockAudioSessionController: AudioSessionControlling {
    var primaryActivationError: (any Error)?
    var fallbackActivationError: (any Error)?
    private(set) var activateCount = 0
    private(set) var fallbackActivateCount = 0
    private(set) var deactivateCount = 0

    func activateVoicePromptDucking() throws {
        activateCount += 1
        if let primaryActivationError {
            throw primaryActivationError
        }
    }

    func activateVoicePromptFallbackMixing() throws {
        fallbackActivateCount += 1
        if let fallbackActivationError {
            throw fallbackActivationError
        }
    }

    func deactivateVoicePromptDucking() {
        deactivateCount += 1
    }
}

private nonisolated final class StubTTSUserIdentityStore: RideUserIdentityStoreProtocol, Sendable {
    let userID: String
    var isNewlyProvisionedOnUpgrade: Bool { false }

    init(userID: String = "u_ttsverify01") {
        self.userID = userID
    }

    func currentUserID() -> String { userID }
    @discardableResult func importUserID(_ rawUserID: String) -> Bool { true }
    func markUpgradeMigrationCompleted() {}
}

private actor StyleTrackingVoiceService: VoiceAnnouncementServiceProtocol {
    struct AnnouncedCueRecord: Sendable, Equatable {
        let cue: VoiceCue
        let mode: AudioCueMode
        let speakerStyle: VoiceCueSpeakerStyle
    }

    private(set) var announcedStyles: [AnnouncedCueRecord] = []
    private(set) var liveMetricsStyles: [VoiceCueSpeakerStyle] = []
    private(set) var lowBatteryStyles: [(Int, VoiceCueSpeakerStyle)] = []

    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {}

    func announce(
        _ cue: VoiceCue,
        mode: AudioCueMode,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        announcedStyles.append(AnnouncedCueRecord(cue: cue, mode: mode, speakerStyle: speakerStyle))
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        liveMetricsStyles.append(speakerStyle)
    }

    func announceLowDi2Battery(
        percent: Int,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        lowBatteryStyles.append((percent, speakerStyle))
    }
}

private actor MinimalLocationStub: LocationTrackingServiceProtocol {
    func requestAuthorization() async -> Bool { true }
    func startTracking() async throws -> AsyncStream<LocationTelemetrySample> {
        AsyncStream { _ in }
    }
    func stopTracking() async {}
}

private actor MinimalAltimeterStub: AltimeterServiceProtocol {
    nonisolated var isRelativeAltitudeAvailable: Bool { false }
    func startUpdates() async throws -> AsyncStream<AltimeterSample> {
        AsyncStream { _ in }
    }
    func stopUpdates() async {}
}

private actor MinimalWorkoutStub: HeartRateWorkoutServiceProtocol {
    func requestAuthorization() async throws -> Bool { false }
    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
        AsyncStream { _ in }
    }
    func pauseWorkout() async throws {}
    func resumeWorkout() async throws {}
    func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID? { nil }
    func discardWorkout() async {}
}

private actor MinimalDi2Stub: Di2ControllerServiceProtocol {
    private var continuation: AsyncStream<Di2TelemetrySample>.Continuation?

    func startScanning() async -> AsyncStream<[DiscoveredDi2Device]> {
        AsyncStream { $0.finish() }
    }

    func stopScanning() async {}

    func connect(to device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample> {
        AsyncStream { cont in
            self.continuation = cont
        }
    }

    func startSessionMonitoring(for device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample> {
        AsyncStream { cont in
            self.continuation = cont
        }
    }

    func emit(_ sample: Di2TelemetrySample) {
        continuation?.yield(sample)
    }

    func disconnect() async {
        continuation?.finish()
        continuation = nil
    }

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async {}
    func readBatteryLevel() async -> Int? { nil }
    func currentConnectionState() async -> Di2ConnectionState { .connected }
}

@Suite("云端神经网络语音播报、离线预缓存与极速本地兜底测试")
struct VoiceCueNeuralTTSTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "velopro_tts_tests_\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeServerSettings(style: VoiceCueSpeakerStyle = .female) -> RideSettings {
        RideSettings(
            audioCueMode: .voice,
            voiceCueSpeakerStyle: style,
            serverBaseURL: "http://YOUR_SERVER_IP:8765",
            serverAPIKey: "test-tts-key"
        )
    }

    @Test("RideSettings 旧版 JSON 缺 voiceCueSpeakerStyle 平滑兼容为 .female，且 male 可无损持久化往返")
    func rideSettingsBackwardCompatibleVoiceSpeakerStyleDecoding() throws {
        #expect(RideSettings.default.voiceCueSpeakerStyle == .female)
        #expect(VoiceCueSpeakerStyle.female.displayName == "女声")
        #expect(VoiceCueSpeakerStyle.male.displayName == "男声")
        #expect(VoiceCueSpeakerStyle.female.previewSpokenText == "语音播报已切换为女声")
        #expect(VoiceCueSpeakerStyle.male.previewSpokenText == "语音播报已切换为男声")

        let legacyJSON = """
        {
          "riderWeightKg": 70.0,
          "bikeWeightKg": 8.5,
          "bikeType": "road",
          "audioCueMode": "voice"
        }
        """.data(using: .utf8)!

        let decodedLegacy = try JSONDecoder().decode(RideSettings.self, from: legacyJSON)
        #expect(decodedLegacy.voiceCueSpeakerStyle == .female)
        #expect(decodedLegacy.audioCueMode == .voice)

        let unknownStyleJSON = """
        {
          "voiceCueSpeakerStyle": "future_voice_v9"
        }
        """.data(using: .utf8)!
        let decodedUnknown = try JSONDecoder().decode(RideSettings.self, from: unknownStyleJSON)
        #expect(decodedUnknown.voiceCueSpeakerStyle == .female)

        var maleSettings = RideSettings.default
        maleSettings.voiceCueSpeakerStyle = .male
        let encoded = try JSONEncoder().encode(maleSettings)
        let roundTripped = try JSONDecoder().decode(RideSettings.self, from: encoded)
        #expect(roundTripped.voiceCueSpeakerStyle == .male)
    }

    @Test("本地缓存命中直接走 MP3 播放器，0 网络请求且不触发本地 AVSpeech 兜底")
    func localCacheHitPlaysMP3WithoutNetworkRequest() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheStore = VoiceTTSCacheStore(baseDirectoryURL: tempDir)
        let cachedMP3 = Data("ID3-CACHED-PAUSE-MP3".utf8)
        try await cacheStore.saveAudio(cachedMP3, for: VoiceCue.autoPaused.spokenText, style: .female, isPinned: true)

        let client = MockNeuralTTSClient(behavior: .failure(.httpStatus(500)))
        let driver = await MainActor.run { NeuralRecordingSpeechDriver() }
        let service = VoiceCueService(
            cacheStore: cacheStore,
            ttsClient: client,
            defaultServerSettings: makeServerSettings(style: .female),
            driverFactory: { driver }
        )

        await service.announce(.autoPaused, mode: .voice, speakerStyle: .female, serverSettings: makeServerSettings(style: .female))

        let networkRequests = await client.requests
        let snapshot = await MainActor.run { (driver.playedAudioData, driver.spokenCalls) }
        #expect(networkRequests.isEmpty)
        #expect(snapshot.0 == [cachedMP3])
        #expect(snapshot.1.isEmpty)
    }

    @Test("在线合成成功播放 MP3 并落盘缓存，二次播报直接命中本地缓存不重复发请求")
    func onlineSynthesisCachesMP3AndReusesOnSecondPlay() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheStore = VoiceTTSCacheStore(baseDirectoryURL: tempDir)
        let onlineMP3 = Data("ID3-ONLINE-MALE-METRICS".utf8)
        let client = MockNeuralTTSClient(behavior: .success(onlineMP3))
        let driver = await MainActor.run { NeuralRecordingSpeechDriver() }
        let settings = makeServerSettings(style: .male)
        let service = VoiceCueService(
            cacheStore: cacheStore,
            ttsClient: client,
            defaultServerSettings: settings,
            driverFactory: { driver }
        )

        // 首次播报：未命中本地缓存 -> 在线合成 -> 写入缓存 -> 播放 MP3
        await service.announceLiveRideMetrics(
            distanceMeters: 15_200,
            averageSpeedKmh: 27.6,
            heartRateBpm: 148,
            cadenceRpm: 86,
            speakerStyle: .male,
            serverSettings: settings
        )

        let expectedText = "15.2 公里，均速 27.6，心率 148，踏频 86"
        let hasCached = await cacheStore.hasCachedAudio(for: expectedText, style: .male)
        #expect(hasCached == true)

        // 二次相同文本：直接本地命中，不发第二次网络请求
        await service.announceLiveRideMetrics(
            distanceMeters: 15_200,
            averageSpeedKmh: 27.6,
            heartRateBpm: 148,
            cadenceRpm: 86,
            speakerStyle: .male,
            serverSettings: settings
        )

        let requests = await client.requests
        let snapshot = await MainActor.run { (driver.playedAudioData, driver.spokenCalls) }
        #expect(requests.count == 1)
        #expect(requests[0].text == expectedText)
        #expect(requests[0].style == .male)
        #expect(requests[0].timeoutSeconds == VoiceCueService.defaultOnlineTimeoutSeconds)
        #expect(snapshot.0 == [onlineMP3, onlineMP3])
        #expect(snapshot.1.isEmpty)
    }

    @Test("在线合成超过 4.5s 硬超时或服务端返回 502/504 时无缝回退本地调优语音兜底")
    func onlineTimeoutAndServerFailureFallbackToLocalSpeech() async throws {
        #expect(VoiceCueService.defaultOnlineTimeoutSeconds == 4.5)
        #expect(VoiceCueService.defaultPrewarmTimeoutSeconds == 6.0)

        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheStore = VoiceTTSCacheStore(baseDirectoryURL: tempDir)
        let settings = makeServerSettings(style: .male)

        // 1. 超过硬超时立即回退本地语音（单测将超时缩至 0.08s 验证竞速逻辑无拖延）
        let slowClient = MockNeuralTTSClient(
            behavior: .delayAndSuccess(milliseconds: 500, data: Data("LATE-MP3".utf8))
        )
        let timeoutDriver = await MainActor.run { NeuralRecordingSpeechDriver() }
        let timeoutService = VoiceCueService(
            cacheStore: cacheStore,
            ttsClient: slowClient,
            defaultServerSettings: settings,
            onlineTimeoutSeconds: 0.08,
            driverFactory: { timeoutDriver }
        )

        let start = ContinuousClock.now
        await timeoutService.announceLowDi2Battery(percent: 15, speakerStyle: .male, serverSettings: settings)
        let elapsed = ContinuousClock.now - start

        #expect(elapsed < .milliseconds(350))
        let timeoutSnapshot = await MainActor.run { (timeoutDriver.playedAudioData, timeoutDriver.spokenCalls) }
        #expect(timeoutSnapshot.0.isEmpty)
        #expect(timeoutSnapshot.1 == [
            NeuralRecordingSpeechDriver.SpokenRecord(
                text: RideMetricsSpeechFormatter.lowDi2BatteryText(percent: 15),
                languageCode: "zh-CN",
                speakerStyle: .male
            ),
        ])

        // 2. 服务端 504 错误同样毫秒级无缝回退本地语音
        let failingClient = MockNeuralTTSClient(behavior: .failure(.httpStatus(504)))
        let failDriver = await MainActor.run { NeuralRecordingSpeechDriver() }
        let failService = VoiceCueService(
            cacheStore: cacheStore,
            ttsClient: failingClient,
            defaultServerSettings: settings,
            driverFactory: { failDriver }
        )
        await failService.announce(.autoResumed, mode: .voice, speakerStyle: .female, serverSettings: settings)
        let failSnapshot = await MainActor.run { (failDriver.playedAudioData, failDriver.spokenCalls) }
        #expect(failSnapshot.0.isEmpty)
        #expect(failSnapshot.1 == [
            NeuralRecordingSpeechDriver.SpokenRecord(
                text: "继续骑行",
                languageCode: "zh-CN",
                speakerStyle: .female
            ),
        ])
    }

    @Test("在途旧请求会被新播报安全取消，绝不产生过时播报排队堆叠")
    func newerAnnouncementSupersedesInFlightSynthesisRequest() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheStore = VoiceTTSCacheStore(baseDirectoryURL: tempDir)
        let settings = makeServerSettings(style: .female)
        let firstMP3 = Data("ID3-OLD-STALE".utf8)
        let secondMP3 = Data("ID3-NEW-FRESH".utf8)

        let client = MockNeuralTTSClient(
            behavior: .perPhrase { text, _ in
                if text == "已暂停" {
                    try await Task.sleep(for: .milliseconds(300))
                    return firstMP3
                }
                return secondMP3
            }
        )
        let driver = await MainActor.run { NeuralRecordingSpeechDriver() }
        let service = VoiceCueService(
            cacheStore: cacheStore,
            ttsClient: client,
            defaultServerSettings: settings,
            onlineTimeoutSeconds: 1.0,
            driverFactory: { driver }
        )

        let firstTask = Task {
            await service.announce(.autoPaused, mode: .voice, speakerStyle: .female, serverSettings: settings)
        }
        try await Task.sleep(for: .milliseconds(30))
        let secondTask = Task {
            await service.announce(.autoResumed, mode: .voice, speakerStyle: .female, serverSettings: settings)
        }
        await firstTask.value
        await secondTask.value

        let snapshot = await MainActor.run { (driver.playedAudioData, driver.spokenCalls) }
        #expect(snapshot.0 == [secondMP3])
        #expect(snapshot.1.isEmpty)
    }

    @Test("prewarmFixedVoiceCuesIfNeeded 仅补齐缺失固定短句、跳过已缓存项，且动态 LRU 绝不淘汰固定短句")
    func prewarmOnlyFetchesMissingFixedPhrasesAndPinsAgainstDynamicLRU() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheStore = VoiceTTSCacheStore(baseDirectoryURL: tempDir, maxDynamicEntriesPerStyle: 3)
        let settings = makeServerSettings(style: .female)
        let allFixed = VoiceFixedPhraseCatalog.fixedPhrases(for: .female)
        #expect(allFixed.contains("骑行开始"))
        #expect(allFixed.contains("已暂停"))
        #expect(allFixed.contains("继续骑行"))
        #expect(allFixed.contains("骑行结束"))
        #expect(allFixed.contains(RideMetricsSpeechFormatter.lowDi2BatteryText()))
        #expect(allFixed.contains(RideMetricsSpeechFormatter.lowDi2BatteryText(percent: 18)))
        #expect(!allFixed.contains("已骑行 1 公里"))
        #expect(!allFixed.contains("已骑行 20 公里"))
        #expect(allFixed.count == 6)

        // 预先写入前 2 条固定短句
        let preseeded = Array(allFixed.prefix(2))
        for phrase in preseeded {
            try await cacheStore.saveAudio(Data("PRESEED:\(phrase)".utf8), for: phrase, style: .female, isPinned: true)
        }

        let client = MockNeuralTTSClient(
            behavior: .perPhrase { text, style in
                Data("MP3:\(style.rawValue):\(text)".utf8)
            }
        )
        let service = VoiceCueService(
            cacheStore: cacheStore,
            ttsClient: client,
            defaultServerSettings: settings
        )

        // 首次预热：仅请求缺失的 (total - 2) 条
        await service.prewarmFixedVoiceCuesIfNeeded(style: .female, serverSettings: settings)
        let firstPassRequests = await client.requests
        #expect(firstPassRequests.count == allFixed.count - preseeded.count)
        #expect(firstPassRequests.first?.timeoutSeconds == VoiceCueService.defaultPrewarmTimeoutSeconds)
        for phrase in preseeded {
            #expect(!firstPassRequests.contains(where: { $0.text == phrase }))
        }

        // 二次预热：全部已命中，0 网络请求
        await service.prewarmFixedVoiceCuesIfNeeded(style: .female, serverSettings: settings)
        let secondPassRequests = await client.requests
        #expect(secondPassRequests.count == firstPassRequests.count)

        // 写入 6 条动态实时报数（超过动态上限 3 条），验证仅淘汰旧动态文件，全部固定短句完好无损
        for idx in 1...6 {
            let dynamicText = "\(idx).0 公里，均速 28.0"
            try await cacheStore.saveAudio(Data("DYN-\(idx)".utf8), for: dynamicText, style: .female, isPinned: false)
            try await Task.sleep(for: .milliseconds(5))
        }

        for phrase in allFixed {
            let stillCached = await cacheStore.hasCachedAudio(for: phrase, style: .female)
            #expect(stillCached == true)
        }
        let styleDir = try cacheStore.styleDirectoryURL(for: .female)
        let mp3Files = try FileManager.default.contentsOfDirectory(at: styleDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "mp3" }
        #expect(mp3Files.count == allFixed.count + 3)
    }

    @Test("音频会话 Ducking 压低背景音乐且在播报取消/停止或损坏 MP3 后立即恢复原音量")
    @MainActor
    func audioDriverDucksAndAlwaysRestoresAudioSession() {
        let sessionController = MockAudioSessionController()
        let driver = SystemSpeechAudioDriver(audioSessionController: sessionController)

        // 损坏 MP3 字节直接返回 false，绝不遗留激活态 AudioSession
        let acceptedInvalid = driver.playAudioData(Data("not-a-valid-mp3".utf8))
        #expect(acceptedInvalid == false)
        #expect(sessionController.activateCount == 0)
        #expect(sessionController.deactivateCount == 0)

        // 本地兜底播报激活 Ducking，stopAll 立即释放并通知外部播放器恢复原音量
        driver.speak("24.5 公里，均速 28.4", languageCode: "zh-CN", speakerStyle: .male)
        #expect(sessionController.activateCount == 1)
        driver.stopAll()
        #expect(sessionController.deactivateCount == 1)

        // 重复 stopAll 幂等，不会多调 deactivate
        driver.stopAll()
        #expect(sessionController.deactivateCount == 1)

        // 校验 AVAudioSession 主路径与降级路径均优先锁死 [.duckOthers, .mixWithOthers] 且含安全增益常量
        #expect(SystemAudioSessionController.primaryConfiguration.mode == .voicePrompt)
        #expect(SystemAudioSessionController.primaryConfiguration.options.contains(.duckOthers))
        #expect(SystemAudioSessionController.primaryConfiguration.options.contains(.mixWithOthers))
        #expect(SystemAudioSessionController.fallbackConfigurations.first?.mode == .spokenAudio)
        #expect(SystemAudioSessionController.fallbackConfigurations.first?.options.contains(.duckOthers) == true)
        #expect(SystemAudioSessionController.fallbackConfigurations.first?.options.contains(.mixWithOthers) == true)
        #expect(SystemSpeechAudioDriver.naturalSpeechRate == 0.49)
        #expect(SystemSpeechAudioDriver.mp3BoostGainDecibels >= 6.0)

        // 本地中文数字停顿格式化校验（均速与时速）
        #expect(LocalSpeechUtteranceFormatter.format("24.5 公里，均速 28.4，心率 152，踏频 88") == "24.5公里，均速28.4，心率152，踏频88")
        #expect(LocalSpeechUtteranceFormatter.format("24.5 公里，时速 31.2，心率 152") == "24.5公里，时速31.2，心率152")
    }

    @Test("CyclingSessionManager 将设置的男声/女声风格完整透传至自动启停、Di2 实时报数与低电量提醒")
    @MainActor
    func cyclingSessionManagerForwardsSpeakerStyleAcrossAllVoiceScenarios() async {
        let voiceStub = StyleTrackingVoiceService()
        let di2Stub = MinimalDi2Stub()
        let manager = CyclingSessionManager(
            locationService: MinimalLocationStub(),
            altimeterService: MinimalAltimeterStub(),
            workoutService: MinimalWorkoutStub(),
            voiceService: voiceStub,
            di2Service: di2Stub,
            autoStartTickLoop: false
        )

        var maleSettings = RideSettings.default
        maleSettings.audioCueMode = .voice
        maleSettings.voiceCueSpeakerStyle = .male
        maleSettings.pairedDi2Device = Di2DeviceBinding(peripheralUUID: UUID().uuidString, name: "RDR7150")

        await manager.startRide(settings: maleSettings)
        await manager.flushPendingEffects()
        let now = Date()
        await di2Stub.emit(
            Di2TelemetrySample(
                timestamp: now,
                connectionState: .connected,
                batteryLevel: 15,
                gearState: nil,
                buttonEvents: []
            )
        )
        for _ in 0..<5 {
            await Task.yield()
        }
        await manager.flushPendingEffects()
        await di2Stub.emit(
            Di2TelemetrySample(
                timestamp: now,
                connectionState: .connected,
                batteryLevel: nil,
                gearState: nil,
                buttonEvents: [
                    Di2ButtonEvent(channel: .ch1, pressType: .single, timestamp: now),
                ]
            )
        )
        for _ in 0..<5 {
            await Task.yield()
        }
        await manager.flushPendingEffects()
        manager.manualPause()
        await manager.flushPendingEffects()

        let announced = await voiceStub.announcedStyles
        let liveMetricsStyles = await voiceStub.liveMetricsStyles
        let lowBatteryStyles = await voiceStub.lowBatteryStyles

        #expect(announced.contains(StyleTrackingVoiceService.AnnouncedCueRecord(cue: .rideStarted, mode: .voice, speakerStyle: .male)))
        #expect(announced.contains(StyleTrackingVoiceService.AnnouncedCueRecord(cue: .manualPaused, mode: .voice, speakerStyle: .male)))
        #expect(liveMetricsStyles == [.male])
        #expect(lowBatteryStyles.count == 1)
        #expect(lowBatteryStyles[0].0 == 15)
        #expect(lowBatteryStyles[0].1 == .male)

        await manager.discardRide()
    }

    @Test("Info.plist 声明 audio / location / bluetooth-central 后台模式，保障锁屏语音播报不被系统拦截")
    func infoPlistDeclaresAudioBackgroundModeForLockScreenVoiceCues() {
        let backgroundModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        #expect(backgroundModes.contains("audio"))
        #expect(backgroundModes.contains("location"))
        #expect(backgroundModes.contains("bluetooth-central"))
    }

    @Test("AVAudioSession 首次 Ducking 激活报错（如 561015905）时自动降级重试混音激活，播放结束后仍正常释放")
    @MainActor
    func audioDriverFallsBackWhenPrimaryAudioSessionActivationFails() {
        let sessionController = MockAudioSessionController()
        sessionController.primaryActivationError = NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(AVAudioSession.ErrorCode.cannotStartPlaying.rawValue)
        )
        let driver = SystemSpeechAudioDriver(audioSessionController: sessionController)

        driver.speak("18.6 公里，均速 29.2", languageCode: "zh-CN", speakerStyle: .female)
        #expect(sessionController.activateCount == 1)
        #expect(sessionController.fallbackActivateCount == 1)

        // 降级激活成功后，结束/停止必须释放会话
        driver.stopAll()
        #expect(sessionController.deactivateCount == 1)
    }

    @Test("本地已缓存 MP3 遇临时播放受限时保留有效预缓存文件，并直接切换本地语音兜底不浪费在线请求")
    func playbackUnavailablePreservesCachedMP3AndFallsBackDirectlyToLocalSpeech() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheStore = VoiceTTSCacheStore(baseDirectoryURL: tempDir)
        let cachedMP3 = Data("ID3-VALID-PINNED-PAUSE".utf8)
        try await cacheStore.saveAudio(
            cachedMP3,
            for: VoiceCue.autoPaused.spokenText,
            style: .female,
            isPinned: true
        )

        let client = MockNeuralTTSClient(behavior: .success(Data("UNUSED-ONLINE-MP3".utf8)))
        let driver = await MainActor.run {
            let mock = NeuralRecordingSpeechDriver()
            mock.forcedAudioPlaybackOutcome = .playbackUnavailable
            return mock
        }
        let settings = makeServerSettings(style: .female)
        let service = VoiceCueService(
            cacheStore: cacheStore,
            ttsClient: client,
            defaultServerSettings: settings,
            driverFactory: { driver }
        )

        await service.announce(.autoPaused, mode: .voice, speakerStyle: .female, serverSettings: settings)

        let requests = await client.requests
        let stillCached = await cacheStore.hasCachedAudio(for: VoiceCue.autoPaused.spokenText, style: .female)
        let snapshot = await MainActor.run { (driver.playedAudioData, driver.spokenCalls) }
        #expect(requests.isEmpty)
        #expect(stillCached == true)
        #expect(snapshot.0 == [cachedMP3])
        #expect(snapshot.1 == [
            NeuralRecordingSpeechDriver.SpokenRecord(
                text: VoiceCue.autoPaused.spokenText,
                languageCode: "zh-CN",
                speakerStyle: .female
            ),
        ])
    }
}

//
//  CyclingSessionManagerTests.swift
//  VeloProTests
//
//  Created by Aaron on 11/22/26.
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import VeloPro

// MARK: - 传感器与持久化测试替身（Mocks）

private actor MockLocationService: LocationTrackingServiceProtocol {
    var authorized = true
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var continuation: AsyncStream<LocationTelemetrySample>.Continuation?

    func setAuthorized(_ value: Bool) {
        authorized = value
    }

    func requestAuthorization() async -> Bool {
        authorized
    }

    func startTracking() async throws -> AsyncStream<LocationTelemetrySample> {
        startCount += 1
        let (stream, continuation) = AsyncStream.makeStream(of: LocationTelemetrySample.self)
        self.continuation = continuation
        return stream
    }

    func stopTracking() async {
        stopCount += 1
        continuation?.finish()
        continuation = nil
    }

    func emit(_ sample: LocationTelemetrySample) {
        continuation?.yield(sample)
    }
}

private actor MockAltimeterService: AltimeterServiceProtocol {
    nonisolated let isRelativeAltitudeAvailable: Bool
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var continuation: AsyncStream<AltimeterSample>.Continuation?

    init(isRelativeAltitudeAvailable: Bool = true) {
        self.isRelativeAltitudeAvailable = isRelativeAltitudeAvailable
    }

    func startUpdates() async throws -> AsyncStream<AltimeterSample> {
        startCount += 1
        let (stream, continuation) = AsyncStream.makeStream(of: AltimeterSample.self)
        self.continuation = continuation
        return stream
    }

    func stopUpdates() async {
        stopCount += 1
        continuation?.finish()
        continuation = nil
    }

    func emit(_ sample: AltimeterSample) {
        continuation?.yield(sample)
    }
}

private actor MockWorkoutService: HeartRateWorkoutServiceProtocol {
    private(set) var startCount = 0
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var finishCount = 0
    private(set) var discardCount = 0
    private(set) var refreshCount = 0
    private(set) var fetchBackfillCount = 0
    private(set) var savedRouteLocations: [CLLocation] = []
    var returnedWorkoutUUID: UUID? = UUID()
    var sessionStatus: HeartRateSessionStatus = .active
    var backfillHeartRateSamples: [HeartRateRawSample] = []

    private var continuation: AsyncStream<WorkoutMetricsSample>.Continuation?

    func requestAuthorization() async throws -> Bool {
        true
    }

    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
        startCount += 1
        let (stream, continuation) = AsyncStream.makeStream(of: WorkoutMetricsSample.self)
        self.continuation = continuation
        return stream
    }

    func pauseWorkout() async throws {
        pauseCount += 1
    }

    func resumeWorkout() async throws {
        resumeCount += 1
    }

    func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID? {
        finishCount += 1
        savedRouteLocations = routeLocations
        continuation?.finish()
        continuation = nil
        return returnedWorkoutUUID
    }

    func discardWorkout() async {
        discardCount += 1
        continuation?.finish()
        continuation = nil
    }

    func currentHeartRateSessionStatus() async -> HeartRateSessionStatus {
        sessionStatus
    }

    func refreshHeartRateCollectionIfStalled() async -> Bool {
        refreshCount += 1
        return true
    }

    func fetchHeartRateSamples(from startDate: Date, to endDate: Date) async -> [HeartRateRawSample] {
        fetchBackfillCount += 1
        return backfillHeartRateSamples
    }

    func setBackfillHeartRateSamples(_ samples: [HeartRateRawSample]) {
        backfillHeartRateSamples = samples
    }

    func emit(_ sample: WorkoutMetricsSample) {
        continuation?.yield(sample)
    }
}

private actor MockVoiceService: VoiceAnnouncementServiceProtocol {
    struct RecordedCue: Sendable, Equatable {
        let cue: VoiceCue
        let mode: AudioCueMode
    }

    private(set) var recorded: [RecordedCue] = []

    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {
        recorded.append(RecordedCue(cue: cue, mode: mode))
    }
}

private nonisolated final class StubRideSyncService: RideSyncServiceProtocol, Sendable {
    func checkHealth(settings: RideSettings) async -> RideSyncHealthStatus { .healthy }
    func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt {
        RideSyncReceipt(serverId: payload.id.uuidString, syncedAt: Date())
    }
    @MainActor func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool { true }
    @MainActor func syncAll(modelContext: ModelContext, settings: RideSettings) async throws -> RideSyncSummary {
        RideSyncSummary(uploadedCount: 0, downloadedCount: 0, failedCount: 0)
    }
    @MainActor func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint] { [] }
    func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool { true }
    func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool { true }
}

private actor MockTrackFileStore: TrackFileStoreProtocol {
    private(set) var savedTracks: [UUID: [TrackPoint]] = [:]

    nonisolated func relativePath(for rideID: UUID) -> String {
        "VeloPro/Tracks/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        URL(filePath: "/tmp/\(relativePath)")
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        savedTracks[rideID] = points
        return relativePath(for: rideID)
    }

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] {
        guard let matched = savedTracks.first(where: { self.relativePath(for: $0.key) == relativePath }) else {
            throw TrackStorageError.fileNotFound(relativePath)
        }
        return matched.value
    }

    func deleteTrackFile(relativePath: String) async throws {
        if let matched = savedTracks.first(where: { self.relativePath(for: $0.key) == relativePath }) {
            savedTracks.removeValue(forKey: matched.key)
        }
    }
}

private final class MutableTestClock: @unchecked Sendable {
    var currentDate: Date

    init(_ initialDate: Date) {
        self.currentDate = initialDate
    }

    func advance(by seconds: TimeInterval) -> Date {
        currentDate = currentDate.addingTimeInterval(seconds)
        return currentDate
    }
}

@MainActor
private final class MockSpeechAudioDriver: SpeechAudioDriverProtocol {
    struct SpokenCall: Equatable {
        let text: String
        let languageCode: String
    }

    private(set) var playedEffects: [SoundEffectCueSpec] = []
    private(set) var spokenCalls: [SpokenCall] = []
    private(set) var stopCount = 0

    func playSoundEffect(_ spec: SoundEffectCueSpec) {
        playedEffects.append(spec)
    }

    func speak(_ text: String, languageCode: String) {
        spokenCalls.append(SpokenCall(text: text, languageCode: languageCode))
    }

    func stopAll() {
        stopCount += 1
    }
}

@Suite("骑行总控引擎与语音短指令集成测试")
struct CyclingSessionManagerTests {
    private let baseLatitude = 31.2304
    private let baseLongitude = 121.4737

    private func northLocation(
        at timestamp: Date,
        northMeters: Double,
        gpsAltitude: Double = 25.0,
        dopplerSpeed: Double
    ) -> LocationTelemetrySample {
        let deltaLat = northMeters / 110_874.0
        return LocationTelemetrySample(
            timestamp: timestamp,
            latitude: baseLatitude + deltaLat,
            longitude: baseLongitude,
            gpsAltitude: gpsAltitude,
            horizontalAccuracy: 4.5,
            verticalAccuracy: 5.0,
            dopplerSpeed: dopplerSpeed
        )
    }

    private func makeInMemoryModelContext() throws -> ModelContext {
        let schema = Schema([RideRecord.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return ModelContext(container)
    }

    private func yieldUntilStreamProcessed() async {
        for _ in 0..<5 {
            await Task.yield()
        }
    }

    @Test("声音提示服务支持默认清脆提示音、高品质自然人声选声优先级与关闭模式")
    func voiceCueServiceRespectsModesAndHighQualityVoicePriority() async {
        // 验证全部文案均严格为 2~4 字且不包含营销/AI 套话
        let allCues: [VoiceCue] = [.rideStarted, .autoPaused, .autoResumed, .manualPaused, .rideFinished]
        for cue in allCues {
            #expect((2...4).contains(cue.spokenText.count))
        }
        #expect(VoiceCue.rideStarted.spokenText == "骑行开始")
        #expect(VoiceCue.autoPaused.spokenText == "已暂停")
        #expect(VoiceCue.autoResumed.spokenText == "继续骑行")
        #expect(VoiceCue.rideFinished.spokenText == "骑行结束")

        // 验证默认模式与循环切换顺序：提示音 -> 语音 -> 关闭 -> 提示音
        #expect(RideSettings.default.audioCueMode == .soundEffect)
        #expect(AudioCueMode.soundEffect.next == .voice)
        #expect(AudioCueMode.voice.next == .off)
        #expect(AudioCueMode.off.next == .soundEffect)

        // 验证暂停与恢复提示音使用不同系统音效清晰区分
        let pauseSpec = SoundEffectCueSpec.spec(for: .autoPaused)
        let resumeSpec = SoundEffectCueSpec.spec(for: .autoResumed)
        #expect(pauseSpec.systemSoundID != resumeSpec.systemSoundID)

        // 验证中文语音严格按 .premium -> .enhanced -> .default 优先级选取
        let voicesWithPremium = [
            SpeechVoiceCandidate(identifier: "en-premium", language: "en-US", qualityRank: 3),
            SpeechVoiceCandidate(identifier: "zh-default", language: "zh-CN", qualityRank: 1),
            SpeechVoiceCandidate(identifier: "zh-enhanced", language: "zh-CN", qualityRank: 2),
            SpeechVoiceCandidate(identifier: "zh-premium", language: "zh-CN", qualityRank: 3),
        ]
        #expect(SpeechVoiceSelector.selectBestIdentifier(from: voicesWithPremium) == "zh-premium")

        let voicesWithEnhancedOnly = [
            SpeechVoiceCandidate(identifier: "zh-default", language: "zh-CN", qualityRank: 1),
            SpeechVoiceCandidate(identifier: "zh-enhanced", language: "zh-CN", qualityRank: 2),
        ]
        #expect(SpeechVoiceSelector.selectBestIdentifier(from: voicesWithEnhancedOnly) == "zh-enhanced")

        let driver = await MainActor.run { MockSpeechAudioDriver() }
        let service = VoiceCueService(languageCode: "zh-CN", driverFactory: { driver })

        // 关闭模式：不发声也不播报
        await service.announce(.rideStarted, mode: .off)
        let afterOff = await MainActor.run { (driver.playedEffects, driver.spokenCalls) }
        #expect(afterOff.0.isEmpty)
        #expect(afterOff.1.isEmpty)

        // 默认提示音模式：仅播放系统轻音与触感，不触发机械语音
        await service.announce(.autoPaused, mode: .soundEffect)
        await service.announce(.autoResumed, mode: .soundEffect)
        let afterEffects = await MainActor.run { (driver.playedEffects, driver.spokenCalls) }
        #expect(afterEffects.0 == [pauseSpec, resumeSpec])
        #expect(afterEffects.1.isEmpty)

        // 人声模式：播报 2~4 字短指令
        await service.announce(.rideStarted, mode: .voice)
        await service.announce(.autoPaused, mode: .voice)
        let afterVoice = await MainActor.run { driver.spokenCalls }
        #expect(afterVoice == [
            MockSpeechAudioDriver.SpokenCall(text: "骑行开始", languageCode: "zh-CN"),
            MockSpeechAudioDriver.SpokenCall(text: "已暂停", languageCode: "zh-CN"),
        ])
    }

    @Test("Strava 风格默认中文标题按本地时段生成")
    func generatesStravaStyleChineseRideTitles() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!

        func date(hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: hour, minute: 30))!
        }

        #expect(RideTitleGenerator.defaultTitle(for: date(hour: 6), calendar: calendar) == "清晨骑行")
        #expect(RideTitleGenerator.defaultTitle(for: date(hour: 10), calendar: calendar) == "上午骑行")
        #expect(RideTitleGenerator.defaultTitle(for: date(hour: 15), calendar: calendar) == "午后骑行")
        #expect(RideTitleGenerator.defaultTitle(for: date(hour: 18), calendar: calendar) == "傍晚骑行")
        #expect(RideTitleGenerator.defaultTitle(for: date(hour: 22), calendar: calendar) == "夜间骑行")
    }

    @Test("总控完整闭环：开始 -> 骑行累计 -> 自动暂停冻结移动时间 -> 自动恢复 -> 手动暂停 -> 结束落盘")
    @MainActor
    func executesFullRideLifecycleAndPersistsAccurateRecord() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 10, minute: 0))!
        let clock = MutableTestClock(startDate)

        let locationMock = MockLocationService()
        let altimeterMock = MockAltimeterService(isRelativeAltitudeAvailable: true)
        let workoutMock = MockWorkoutService()
        let voiceMock = MockVoiceService()
        let trackStoreMock = MockTrackFileStore()

        let settings = RideSettings(
            riderWeightKg: 70.0,
            bikeWeightKg: 9.0,
            bikeType: .road,
            maxHeartRate: 200,
            isAutoPauseEnabled: true,
            autoPauseSpeedThresholdKmh: 3.0,
            autoResumeSpeedThresholdKmh: 5.0,
            autoPauseDelaySeconds: 3.0,
            autoResumeDistanceMeters: 8.0,
            audioCueMode: .soundEffect,
            enableAutoSync: false
        )

        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: altimeterMock,
            workoutService: workoutMock,
            voiceService: voiceMock,
            trackStore: trackStoreMock,
            syncService: StubRideSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        // 1. 开始骑行
        await manager.startRide(settings: settings)
        await manager.flushPendingEffects()

        #expect(manager.liveState.state == .riding)
        #expect(manager.liveState.startDate == startDate)
        #expect(await locationMock.startCount == 1)
        #expect(await altimeterMock.startCount == 1)
        #expect(await workoutMock.startCount == 1)
        #expect(await voiceMock.recorded.map(\.cue) == [.rideStarted])

        // 2. 骑行 6 秒：先锚定起点，再以约 8 m/s 沿正北前进，海拔上升 3m，心率 150 bpm (Z3 @ maxHR 200)
        await locationMock.emit(
            northLocation(at: startDate, northMeters: 0.0, gpsAltitude: 25.0, dopplerSpeed: 8.0)
        )
        await altimeterMock.emit(
            AltimeterSample(timestamp: startDate, relativeAltitude: 0.0, pressureKPa: 101.2)
        )
        await yieldUntilStreamProcessed()

        for second in 1...6 {
            let t = clock.advance(by: 1.0)
            let distanceMeters = Double(second) * 8.0
            await locationMock.emit(
                northLocation(at: t, northMeters: distanceMeters, gpsAltitude: 25.0 + Double(second) * 0.5, dopplerSpeed: 8.0)
            )
            await altimeterMock.emit(
                AltimeterSample(timestamp: t, relativeAltitude: Double(second) * 0.5, pressureKPa: 101.2)
            )
            await workoutMock.emit(
                WorkoutMetricsSample(timestamp: t, heartRate: 150, activeCalories: nil)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }

        #expect(manager.liveState.state == .riding)
        #expect(manager.liveState.elapsedTime == 6.0)
        #expect(manager.liveState.movingTime == 6.0)
        #expect(manager.liveState.totalDistance > 45.0 && manager.liveState.totalDistance < 50.0)
        #expect(abs(manager.liveState.averageMovingSpeed - (manager.liveState.totalDistance / 6.0)) < 1e-6)
        #expect(manager.liveState.currentPower > 100.0)
        #expect(manager.liveState.averagePower > 100.0)
        #expect(manager.liveState.maxPower >= manager.liveState.averagePower)
        #expect(manager.liveState.maxPower > 100.0)
        #expect(manager.liveState.currentHeartRate == 150)
        #expect(manager.liveState.heartRateSignalStatus == .active)
        #expect(manager.liveState.totalElevationGain > 0)
        #expect(manager.liveState.activeCalories > 0)
        #expect(manager.liveState.trackPoints.count == 6)

        let distanceBeforePause = manager.liveState.totalDistance

        // 3. 减速停车：连续低速让 EMA 速度低于 0.833 m/s 且保持 3 秒以上 -> 触发自动暂停
        var autoPausedAtSecond: Int?
        for step in 1...15 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: 48.0, gpsAltitude: 28.0, dopplerSpeed: 0.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
            if manager.liveState.state == .autoPaused {
                autoPausedAtSecond = step
                break
            }
        }
        await manager.flushPendingEffects()

        #expect(autoPausedAtSecond != nil)
        #expect(manager.liveState.state == .autoPaused)
        #expect(manager.liveState.currentSpeed == 0)
        #expect(manager.liveState.currentPower == 0)
        #expect(await workoutMock.pauseCount == 1)
        #expect(await voiceMock.recorded.last?.cue == .autoPaused)

        let movingTimeWhilePaused = manager.liveState.movingTime
        let elapsedBeforeAutoPauseWait = manager.liveState.elapsedTime
        let trackCountWhilePaused = manager.liveState.trackPoints.count

        // 4. 自动暂停期间：总时间继续走表，移动时间与轨迹切片完全冻结；
        //    即使原地速度超阈值 3 秒，位移仅 4 米 (< 8m) 也绝不误恢复
        for _ in 1...4 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: 52.0, gpsAltitude: 28.0, dopplerSpeed: 3.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }
        #expect(manager.liveState.state == .autoPaused)
        #expect(manager.liveState.elapsedTime == elapsedBeforeAutoPauseWait + 4.0)
        #expect(manager.liveState.movingTime == movingTimeWhilePaused)
        #expect(manager.liveState.trackPoints.count == trackCountWhilePaused)

        // 5. 离开停车锚点 >= 8 米（向北至 65m）并持续高速 2 秒以上 -> 自动恢复
        var resumed = false
        for step in 1...8 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: 62.0 + Double(step) * 5.0, gpsAltitude: 28.0, dopplerSpeed: 6.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
            if manager.liveState.state == .riding {
                resumed = true
                break
            }
        }
        await manager.flushPendingEffects()

        #expect(resumed)
        #expect(manager.liveState.state == .riding)
        #expect(await workoutMock.resumeCount == 1)
        #expect(await voiceMock.recorded.last?.cue == .autoResumed)
        #expect(manager.liveState.trackPoints.count == trackCountWhilePaused + 1)

        // 6. 继续骑行 3 秒并验证距离与移动时间恢复累计
        for step in 1...3 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: 100.0 + Double(step) * 8.0, gpsAltitude: 28.0, dopplerSpeed: 8.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }
        #expect(manager.liveState.movingTime > movingTimeWhilePaused)
        #expect(manager.liveState.totalDistance > distanceBeforePause)

        // 7. 手动暂停优先级校验：期间移动或高速不会自动恢复，且不计入移动里程
        manager.manualPause()
        await manager.flushPendingEffects()
        #expect(manager.liveState.state == .manualPaused)
        #expect(await workoutMock.pauseCount == 2)
        #expect(await voiceMock.recorded.last?.cue == .manualPaused)

        let distanceAtManualPause = manager.liveState.totalDistance
        let movingTimeAtManualPause = manager.liveState.movingTime
        for step in 1...4 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: 200.0 + Double(step) * 10.0, gpsAltitude: 28.0, dopplerSpeed: 9.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }
        #expect(manager.liveState.state == .manualPaused)
        #expect(manager.liveState.totalDistance == distanceAtManualPause)
        #expect(manager.liveState.movingTime == movingTimeAtManualPause)

        // 手动继续后不计入暂停期间的步行位移
        manager.manualResume()
        await manager.flushPendingEffects()
        #expect(manager.liveState.state == .riding)
        let resumeTick = clock.advance(by: 1.0)
        await locationMock.emit(
            northLocation(at: resumeTick, northMeters: 240.0, gpsAltitude: 28.0, dopplerSpeed: 7.0)
        )
        await yieldUntilStreamProcessed()
        manager.stepTick(at: resumeTick)
        #expect(abs(manager.liveState.totalDistance - distanceAtManualPause) < 1.0)

        // 8. 结束并持久化到 SwiftData 与本地轨迹存储
        let modelContext = try makeInMemoryModelContext()
        let record = try await manager.finishRide(modelContext: modelContext)

        #expect(manager.liveState.state == .finished)
        #expect(record.id == manager.liveState.rideID)
        #expect(record.title == "上午骑行")
        #expect(record.totalDistance == manager.liveState.totalDistance)
        #expect(record.movingTime == manager.liveState.movingTime)
        #expect(record.elapsedTime == manager.liveState.elapsedTime)
        #expect(record.elapsedTime > record.movingTime)
        #expect(abs(record.averageMovingSpeed - (record.totalDistance / record.movingTime)) < 1e-6)
        #expect(record.maxSpeed >= record.averageMovingSpeed)
        if let avgP = record.averagePower, let np = record.normalizedPowerWatts, let maxP = record.maxPower {
            #expect(avgP <= np + 1e-6)
            #expect(np <= maxP + 1e-6)
        }
        if let avgHR = record.averageHeartRate, let maxHR = record.maxHeartRate {
            #expect(avgHR <= maxHR)
        }
        #expect(record.trackPointCount == manager.liveState.trackPoints.count)
        #expect(record.healthKitWorkoutUUID == (await workoutMock.returnedWorkoutUUID))
        #expect(await workoutMock.finishCount == 1)
        #expect(await locationMock.stopCount == 1)
        #expect(await altimeterMock.stopCount == 1)
        #expect(await voiceMock.recorded.last?.cue == .rideFinished)

        let storedPoints = try await trackStoreMock.loadTrackPoints(relativePath: record.trackFileRelativePath)
        #expect(storedPoints.count == record.trackPointCount)

        let fetchedRecords = try modelContext.fetch(FetchDescriptor<RideRecord>())
        #expect(fetchedRecords.count == 1)
        #expect(fetchedRecords.first?.id == record.id)
    }

    @Test("放弃骑行清理全部传感器会话、定时循环与状态，不写入任何数据")
    @MainActor
    func discardRideCleansUpAllSensorsAndTimers() async throws {
        let locationMock = MockLocationService()
        let altimeterMock = MockAltimeterService(isRelativeAltitudeAvailable: false)
        let workoutMock = MockWorkoutService()
        let voiceMock = MockVoiceService()
        let trackStoreMock = MockTrackFileStore()

        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: altimeterMock,
            workoutService: workoutMock,
            voiceService: voiceMock,
            trackStore: trackStoreMock,
            syncService: StubRideSyncService(),
            tickInterval: .milliseconds(20),
            autoStartTickLoop: true
        )

        await manager.startRide(settings: .default)
        for _ in 0..<25 where manager.liveState.elapsedTime <= 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.liveState.state == .riding)
        #expect(manager.liveState.elapsedTime > 0)

        await manager.discardRide()

        #expect(manager.liveState.state == .idle)
        #expect(manager.liveState.elapsedTime == 0)
        #expect(manager.liveState.movingTime == 0)
        #expect(manager.liveState.trackPoints.isEmpty)
        #expect(await locationMock.stopCount == 1)
        #expect(await altimeterMock.stopCount == 1)
        #expect(await workoutMock.discardCount == 1)
        #expect(await trackStoreMock.savedTracks.isEmpty)

        // 确认定时循环已终止，不再推进时间
        try await Task.sleep(for: .milliseconds(60))
        #expect(manager.liveState.elapsedTime == 0)
        #expect(manager.liveState.state == .idle)
    }

    @Test("距离 < 50 米且移动时间 < 15 秒的无效测试记录自动标为 localOnly，不自动上传云端")
    @MainActor
    func shortAccidentalRideIsSavedAsLocalOnlyWithoutAutoUpload() async throws {
        let startDate = Date(timeIntervalSince1970: 1_700_060_000)
        let clock = MutableTestClock(startDate)

        final class CountingSyncService: RideSyncServiceProtocol, @unchecked Sendable {
            private let lock = NSLock()
            private var _uploadCount = 0
            var uploadCount: Int { lock.withLock { _uploadCount } }

            func checkHealth(settings: RideSettings) async -> RideSyncHealthStatus { .healthy }
            func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt {
                RideSyncReceipt(serverId: payload.id.uuidString, syncedAt: Date())
            }
            @MainActor
            func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool {
                lock.withLock { _uploadCount += 1 }
                return true
            }
            @MainActor
            func syncAll(modelContext: ModelContext, settings: RideSettings) async throws -> RideSyncSummary {
                RideSyncSummary(uploadedCount: 0, downloadedCount: 0, failedCount: 0)
            }
            @MainActor
            func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint] { [] }
            func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool { true }
            func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool { true }
        }

        let countingSync = CountingSyncService()
        let locationMock = MockLocationService()
        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: MockAltimeterService(isRelativeAltitudeAvailable: false),
            workoutService: MockWorkoutService(),
            voiceService: MockVoiceService(),
            trackStore: MockTrackFileStore(),
            syncService: countingSync,
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        let settings = RideSettings(
            serverBaseURL: "http://YOUR_SERVER_IP:8765",
            serverAPIKey: "test-key",
            enableAutoSync: true
        )

        await manager.startRide(settings: settings)
        // 模拟室内误触 5 秒、位移 0 米
        for _ in 1...5 {
            let t = clock.advance(by: 1.0)
            manager.stepTick(at: t)
        }

        let schema = Schema([RideRecord.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)

        let record = try await manager.finishRide(modelContext: context, customTitle: "室内误触")
        await manager.flushPendingEffects()

        #expect(record.totalDistance < 50.0)
        #expect(record.movingTime < 15.0)
        #expect(record.syncStatus == .localOnly)
        #expect(countingSync.uploadCount == 0)
    }

    @Test("实时通道全程 0 心率时：骑行满 15 秒自动触发一次静默唤醒刷新，且结算前自动从 Apple 健康补捞轨迹心率与统计指标")
    @MainActor
    func wakesUpStalledHeartRateAndBackfillsFromHealthKitOnFinish() async throws {
        let startDate = Date(timeIntervalSince1970: 1_700_090_000)
        let clock = MutableTestClock(startDate)

        let locationMock = MockLocationService()
        let altimeterMock = MockAltimeterService(isRelativeAltitudeAvailable: false)
        let workoutMock = MockWorkoutService()
        let voiceMock = MockVoiceService()
        let trackStoreMock = MockTrackFileStore()

        // 预设 Apple 健康在骑行时段内实际存有心率样本（模拟实时回调静默但 HealthKit 后台有写入）
        await workoutMock.setBackfillHeartRateSamples([
            HeartRateRawSample(uuid: UUID(), timestamp: startDate.addingTimeInterval(2), bpm: 142),
            HeartRateRawSample(uuid: UUID(), timestamp: startDate.addingTimeInterval(15), bpm: 154),
            HeartRateRawSample(uuid: UUID(), timestamp: startDate.addingTimeInterval(30), bpm: 164),
            HeartRateRawSample(uuid: UUID(), timestamp: startDate.addingTimeInterval(35), bpm: 168),
        ])

        let settings = RideSettings(
            maxHeartRate: 190,
            restingHeartRate: 60,
            isAutoPauseEnabled: false,
            enableAutoSync: false
        )

        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: altimeterMock,
            workoutService: workoutMock,
            voiceService: voiceMock,
            trackStore: trackStoreMock,
            syncService: StubRideSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        await manager.startRide(settings: settings)
        await manager.flushPendingEffects()
        #expect(manager.liveState.heartRateSessionStatus == .active)

        await locationMock.emit(
            northLocation(at: startDate, northMeters: 0.0, gpsAltitude: 20.0, dopplerSpeed: 7.5)
        )
        await yieldUntilStreamProcessed()

        // 前 14 秒不触发，第 15 秒触发恰好 1 次后台静默唤醒刷新，35 秒内冷却保护不重复刷屏
        for second in 1...35 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: Double(second) * 7.5, gpsAltitude: 20.0, dopplerSpeed: 7.5)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
            if second == 14 {
                await manager.flushPendingEffects()
                #expect(await workoutMock.refreshCount == 0)
            } else if second == 15 {
                await manager.flushPendingEffects()
                #expect(await workoutMock.refreshCount == 1)
            }
        }
        await manager.flushPendingEffects()

        #expect(await workoutMock.refreshCount == 1)
        #expect(manager.liveState.currentHeartRate == nil)

        // 结算保存前自动补捞 Apple 健康心率样本并写入轨迹文件与 RideRecord
        let modelContext = try makeInMemoryModelContext()
        let record = try await manager.finishRide(modelContext: modelContext)

        #expect(await workoutMock.fetchBackfillCount == 1)
        #expect(record.averageHeartRate != nil)
        #expect(record.maxHeartRate != nil)
        if let avgHR = record.averageHeartRate, let maxHR = record.maxHeartRate {
            #expect((145...166).contains(avgHR))
            #expect(maxHR >= avgHR)
            #expect(maxHR == 168)
        }
        let zoneTotal = HeartRateZoneAnalyzer.totalDuration(of: record.heartRateZoneSeconds)
        #expect(zoneTotal > 25.0)

        let storedPoints = try await trackStoreMock.loadTrackPoints(relativePath: record.trackFileRelativePath)
        #expect(storedPoints.count == 35)
        #expect(storedPoints.allSatisfy { ($0.heartRate ?? 0) >= 140 })
        #expect(manager.liveState.heartRateSessionStatus == .idle)
    }

    @Test("自动暂停期间长时步行位移与大时间间隔恢复首拍：绝不带入暂停步行里程与虚假加速功率脉冲")
    @MainActor
    func reanchorsAutoPauseResumeWithoutLeakingWalkingDistanceOrKineticPowerSpike() async throws {
        let startDate = Date(timeIntervalSince1970: 1_700_120_000)
        let clock = MutableTestClock(startDate)

        let locationMock = MockLocationService()
        let altimeterMock = MockAltimeterService(isRelativeAltitudeAvailable: false)
        let workoutMock = MockWorkoutService()
        let voiceMock = MockVoiceService()
        let trackStoreMock = MockTrackFileStore()

        let settings = RideSettings(
            riderWeightKg: 70.0,
            bikeWeightKg: 9.0,
            bikeType: .road,
            isAutoPauseEnabled: true,
            autoPauseSpeedThresholdKmh: 3.0,
            autoResumeSpeedThresholdKmh: 5.0,
            autoPauseDelaySeconds: 3.0,
            autoResumeDistanceMeters: 8.0,
            enableAutoSync: false
        )

        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: altimeterMock,
            workoutService: workoutMock,
            voiceService: voiceMock,
            trackStore: trackStoreMock,
            syncService: StubRideSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        await manager.startRide(settings: settings)
        await locationMock.emit(northLocation(at: startDate, northMeters: 0, gpsAltitude: 10.0, dopplerSpeed: 7.0))
        await yieldUntilStreamProcessed()

        // 1. 正常骑行 5 秒，前进 35 米
        for sec in 1...5 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(northLocation(at: t, northMeters: Double(sec) * 7.0, gpsAltitude: 10.0, dopplerSpeed: 7.0))
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }
        let distanceBeforePause = manager.liveState.totalDistance
        #expect(abs(distanceBeforePause - 35.0) < 1.0)

        // 2. 停下触发自动暂停
        for _ in 1...12 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(northLocation(at: t, northMeters: 35.0, gpsAltitude: 10.0, dopplerSpeed: 0.0))
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
            if manager.liveState.state == .autoPaused { break }
        }
        #expect(manager.liveState.state == .autoPaused)
        let caloriesBeforePause = manager.liveState.activeCalories

        // 3. 模拟在自动暂停期间慢速推行/步行 100 米（间隔 2 分钟）
        for step in 1...5 {
            let t = clock.advance(by: 24.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: 35.0 + Double(step) * 20.0, gpsAltitude: 10.0, dopplerSpeed: 0.8)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }
        #expect(manager.liveState.state == .autoPaused)
        #expect(abs(manager.liveState.totalDistance - distanceBeforePause) < 0.1)

        // 4. 上车以 7 m/s 重新骑行触发自动恢复（起点在 135m 处）
        var resumePosition = 135.0
        for _ in 1...6 {
            let t = clock.advance(by: 1.0)
            resumePosition += 7.0
            await locationMock.emit(
                northLocation(at: t, northMeters: resumePosition, gpsAltitude: 10.0, dopplerSpeed: 7.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
            if manager.liveState.state == .riding { break }
        }
        #expect(manager.liveState.state == .riding)
        // 恢复首拍总里程绝不包含暂停期间的 100 米步行位移，且功率无虚假动能尖峰
        #expect(abs(manager.liveState.totalDistance - distanceBeforePause) < 0.1)
        #expect(manager.liveState.currentPower < 250.0)
        #expect(manager.liveState.activeCalories - caloriesBeforePause < 1.0)

        // 5. 恢复后下一秒前进 7 米，只累加这 7 米
        let nextT = clock.advance(by: 1.0)
        resumePosition += 7.0
        await locationMock.emit(
            northLocation(at: nextT, northMeters: resumePosition, gpsAltitude: 10.0, dopplerSpeed: 7.0)
        )
        await yieldUntilStreamProcessed()
        manager.stepTick(at: nextT)
        #expect(abs(manager.liveState.totalDistance - (distanceBeforePause + 7.0)) < 0.5)
    }

    @Test("骑行中暂停并发生超过 500 米位移后恢复：单一权威滤波器立即接收恢复首点且不把瞬移距离计入总里程")
    @MainActor
    func manualPauseResumeAfterLargeDisplacementAcceptsFirstPointWithoutTeleportDistance() async throws {
        let startDate = Date(timeIntervalSince1970: 1_700_130_000)
        let clock = MutableTestClock(startDate)

        let locationMock = MockLocationService()
        let altimeterMock = MockAltimeterService(isRelativeAltitudeAvailable: false)
        let workoutMock = MockWorkoutService()
        let voiceMock = MockVoiceService()
        let trackStoreMock = MockTrackFileStore()

        let settings = RideSettings(
            riderWeightKg: 70.0,
            bikeWeightKg: 9.0,
            bikeType: .road,
            isAutoPauseEnabled: false,
            enableAutoSync: false
        )

        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: altimeterMock,
            workoutService: workoutMock,
            voiceService: voiceMock,
            trackStore: trackStoreMock,
            syncService: StubRideSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        await manager.startRide(settings: settings)
        await locationMock.emit(northLocation(at: startDate, northMeters: 0, gpsAltitude: 12.0, dopplerSpeed: 8.0))
        await yieldUntilStreamProcessed()

        // 1. 正常骑行 5 秒，前进 40 米
        for sec in 1...5 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: Double(sec) * 8.0, gpsAltitude: 12.0, dopplerSpeed: 8.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }
        let distanceBeforePause = manager.liveState.totalDistance
        let trackCountBeforePause = manager.liveState.trackPoints.count
        #expect(abs(distanceBeforePause - 40.0) < 1.0)

        // 2. 手动暂停，期间 10 秒发生 600 米大位移（60 m/s > maxValidSpeed 35 m/s）
        manager.manualPause()
        #expect(manager.liveState.state == .manualPaused)

        let duringPauseT = clock.advance(by: 5.0)
        await locationMock.emit(
            northLocation(at: duringPauseT, northMeters: 340.0, gpsAltitude: 12.0, dopplerSpeed: 10.0)
        )
        await yieldUntilStreamProcessed()
        manager.stepTick(at: duringPauseT)
        #expect(abs(manager.liveState.totalDistance - distanceBeforePause) < 0.01)

        // 3. 恢复骑行：在距暂停点 600 米外（northMeters = 640m）发送恢复后的第一个有效 GPS 点
        _ = clock.advance(by: 5.0)
        manager.manualResume()
        #expect(manager.liveState.state == .riding)

        let firstResumeT = clock.advance(by: 1.0)
        let firstResumeSample = northLocation(at: firstResumeT, northMeters: 640.0, gpsAltitude: 15.0, dopplerSpeed: 7.5)
        await locationMock.emit(firstResumeSample)
        await yieldUntilStreamProcessed()
        manager.stepTick(at: firstResumeT)

        // 恢复首点必须被立即接收（不因 >500m 瞬移被误判丢弃），且绝不将 600m 位移计入总里程
        #expect(manager.liveState.currentSpeed > 6.5)
        #expect(manager.liveState.trackPoints.count == trackCountBeforePause + 1)
        let recordedFirstResumePoint = try #require(manager.liveState.trackPoints.last)
        #expect(abs(recordedFirstResumePoint.latitude - firstResumeSample.latitude) < 1e-6)
        #expect(abs(manager.liveState.totalDistance - distanceBeforePause) < 0.01)

        // 4. 恢复后第二秒前进 7.5 米（640 -> 647.5m）：精准累加 7.5 米
        let secondResumeT = clock.advance(by: 1.0)
        await locationMock.emit(
            northLocation(at: secondResumeT, northMeters: 647.5, gpsAltitude: 15.0, dopplerSpeed: 7.5)
        )
        await yieldUntilStreamProcessed()
        manager.stepTick(at: secondResumeT)
        #expect(abs(manager.liveState.totalDistance - (distanceBeforePause + 7.5)) < 0.5)

        // 5. 同时校验 CoreLocationTrackingService 仅做无状态坐标合法性校验，不做有状态滤波
        #expect(CoreLocationTrackingService.isValidRawSample(firstResumeSample))
        let invalidSample = LocationTelemetrySample(
            timestamp: secondResumeT,
            latitude: .nan,
            longitude: 121.4737,
            gpsAltitude: 10.0,
            horizontalAccuracy: 5.0,
            dopplerSpeed: 5.0
        )
        #expect(!CoreLocationTrackingService.isValidRawSample(invalidSample))
    }

    @Test("长隧道丢星 180 秒：超过 5 秒自动衰减速度/坡度、停止追加重复入口点，出洞后不产生 5400 km/h 或 00:01 异常分段")
    @MainActor
    func longTunnelGpsBlackoutDecaysMetricsAvoidsDuplicateEntryPointsAndProducesValidSplits() async throws {
        let startDate = Date(timeIntervalSince1970: 1_700_200_000)
        let clock = MutableTestClock(startDate)

        let locationMock = MockLocationService()
        let altimeterMock = MockAltimeterService(isRelativeAltitudeAvailable: true)
        let workoutMock = MockWorkoutService()
        let voiceMock = MockVoiceService()
        let trackStoreMock = MockTrackFileStore()

        // 关闭自动暂停，验证纯 GPS 丢星 180 秒期间不会积分虚假爬坡功率/千卡，也不落重复入口点
        let settings = RideSettings(
            riderWeightKg: 70.0,
            bikeWeightKg: 9.0,
            bikeType: .road,
            isAutoPauseEnabled: false,
            enableAutoSync: false
        )

        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: altimeterMock,
            workoutService: workoutMock,
            voiceService: voiceMock,
            trackStore: trackStoreMock,
            syncService: StubRideSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        await manager.startRide(settings: settings)
        await locationMock.emit(northLocation(at: startDate, northMeters: 0, gpsAltitude: 20.0, dopplerSpeed: 8.0))
        await altimeterMock.emit(AltimeterSample(timestamp: startDate, relativeAltitude: 0, pressureKPa: 101.2))
        await yieldUntilStreamProcessed()

        // 1. 洞前爬坡 10 秒：8 m/s 沿正北前进 80m，爬坡约 +6%（0.48 m/s 上升）
        for second in 1...10 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: Double(second) * 8.0, gpsAltitude: 20.0 + Double(second) * 0.48, dopplerSpeed: 8.0)
            )
            await altimeterMock.emit(
                AltimeterSample(timestamp: t, relativeAltitude: Double(second) * 0.48, pressureKPa: 101.2)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }
        #expect(manager.liveState.currentSpeed > 7.0)
        #expect(manager.liveState.currentGrade > 3.0)
        #expect(manager.liveState.currentPower > 200.0)

        // 2. 进入 180 秒长隧道（完全无 GPS 样本）：前 5 秒后应衰减归零且停止追加重复入口点
        var caloriesAfterStaleEntered: Double = 0
        var trackCountAfterStaleEntered: Int = 0
        for tunnelSec in 1...180 {
            let t = clock.advance(by: 1.0)
            manager.stepTick(at: t)
            if tunnelSec == 6 {
                #expect(manager.liveState.currentSpeed == 0)
                #expect(manager.liveState.currentGrade == 0)
                #expect(manager.liveState.currentPower == 0)
                caloriesAfterStaleEntered = manager.liveState.activeCalories
                trackCountAfterStaleEntered = manager.liveState.trackPoints.count
            }
        }

        // 丢星 6s~180s 期间绝不积分虚假爬坡千卡，且绝不追加同坐标入口重复轨迹点
        #expect(abs(manager.liveState.activeCalories - caloriesAfterStaleEntered) < 1e-9)
        #expect(manager.liveState.trackPoints.count == trackCountAfterStaleEntered)
        #expect(manager.liveState.trackPoints.count <= 16)

        // 3. 180 秒后出洞（前方 1440m，8 m/s 匀速继续骑行 30 秒至总距 > 1.7km）
        for exitSec in 1...30 {
            let t = clock.advance(by: 1.0)
            let northDist = 80.0 + 1440.0 + Double(exitSec - 1) * 8.0
            await locationMock.emit(
                northLocation(at: t, northMeters: northDist, gpsAltitude: 25.0, dopplerSpeed: 8.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
            if exitSec == 1 {
                // 出洞首拍坡度重锚归零，且不产生虚假极速或爆表动能功率脉冲
                #expect(manager.liveState.currentGrade == 0)
                #expect(manager.liveState.currentPower < 400.0)
                #expect(manager.liveState.maxSpeed < 12.0)
            }
        }

        let splits = RideSplitCalculator.calculateSplits(from: manager.liveState.trackPoints)
        #expect(!splits.isEmpty)
        for split in splits {
            let speedKmh = split.averageSpeed * 3.6
            #expect(speedKmh >= 20.0 && speedKmh <= 40.0)
            if !split.isPartial {
                #expect(split.duration >= 90.0 && split.duration <= 160.0)
            }
        }
    }

    @Test("finishRide 轨迹写盘瞬态失败时保留已结算状态可幂等重试，不报错 sessionNotActive 且不重复写入 HealthKit")
    @MainActor
    func finishRideRetriesCleanlyAfterTransientTrackStoreFailure() async throws {
        enum SimulatedDiskError: Error { case transientIO }

        actor FlakyTrackStore: TrackFileStoreProtocol {
            var remainingFailures: Int
            private(set) var saveAttempts = 0
            private(set) var savedTracks: [UUID: [TrackPoint]] = [:]

            init(failCount: Int) {
                self.remainingFailures = failCount
            }

            nonisolated func relativePath(for rideID: UUID) -> String {
                "VeloPro/Tracks/\(rideID.uuidString).json"
            }

            nonisolated func resolveFileURL(relativePath: String) throws -> URL {
                URL(filePath: "/tmp/\(relativePath)")
            }

            func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
                saveAttempts += 1
                if remainingFailures > 0 {
                    remainingFailures -= 1
                    throw SimulatedDiskError.transientIO
                }
                savedTracks[rideID] = points
                return relativePath(for: rideID)
            }

            func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] { [] }
            func deleteTrackFile(relativePath: String) async throws {}
        }

        let startDate = Date(timeIntervalSince1970: 1_700_250_000)
        let clock = MutableTestClock(startDate)
        let locationMock = MockLocationService()
        let workoutMock = MockWorkoutService()
        let flakyStore = FlakyTrackStore(failCount: 1)

        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: MockAltimeterService(isRelativeAltitudeAvailable: false),
            workoutService: workoutMock,
            voiceService: MockVoiceService(),
            trackStore: flakyStore,
            syncService: StubRideSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        var settings = RideSettings.default
        settings.enableAutoSync = false
        await manager.startRide(settings: settings)
        await locationMock.emit(northLocation(at: startDate, northMeters: 0, dopplerSpeed: 8.0))
        await yieldUntilStreamProcessed()

        for sec in 1...10 {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(northLocation(at: t, northMeters: Double(sec) * 8.0, dopplerSpeed: 8.0))
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
        }

        let context = try makeInMemoryModelContext()

        // 第一次保存模拟磁盘瞬态故障：必须抛错且不能提前置为 .finished
        var didThrowFirstAttempt = false
        do {
            _ = try await manager.finishRide(modelContext: context, customTitle: "首次保存")
        } catch {
            didThrowFirstAttempt = true
        }
        #expect(didThrowFirstAttempt)
        #expect(manager.liveState.state != .finished)
        #expect(manager.hasPendingFinalizedRide == true)
        #expect(await flakyStore.saveAttempts == 1)
        #expect(await workoutMock.finishCount == 1)

        // 第二次点击“保存活动”重试：成功落盘且绝不报 sessionNotActive，HealthKit 不重复提交
        let record = try await manager.finishRide(modelContext: context, customTitle: "重试成功")
        #expect(record.title == "重试成功")
        #expect(manager.liveState.state == .finished)
        #expect(manager.hasPendingFinalizedRide == false)
        #expect(await flakyStore.saveAttempts == 2)
        #expect(await workoutMock.finishCount == 1)
        #expect((await flakyStore.savedTracks[record.id]?.count ?? 0) == record.trackPointCount)
    }

    @Test("极短误触记录丢弃 HealthKit 垃圾锻炼，且室内无 GPS 误开超 15 秒同样隔离不上传云端")
    @MainActor
    func tinyAndIndoorNoGpsAccidentalRidesDiscardHealthKitAndExcludeCloudSync() async throws {
        // 1. 静态规则校验：室内无 GPS 误开 60 秒（0m, 0 trackPoints）必须排除云端同步
        #expect(RideRecord.shouldExcludeFromCloudSync(totalDistance: 0, movingTime: 60, trackPointCount: 0))
        #expect(RideRecord.shouldExcludeFromCloudSync(totalDistance: 30, movingTime: 120, trackPointCount: 0))
        #expect(!RideRecord.shouldExcludeFromCloudSync(totalDistance: 30, movingTime: 60, trackPointCount: 60))
        #expect(!RideRecord.shouldExcludeFromCloudSync(totalDistance: 120, movingTime: 10, trackPointCount: 10))

        // 2. 极短误触（< 50m && < 15s）：调用 workoutService.discardWorkout()，不向 Apple 健康写垃圾锻炼
        let startDate = Date(timeIntervalSince1970: 1_700_260_000)
        let clock = MutableTestClock(startDate)
        let workoutMock1 = MockWorkoutService()
        let manager1 = CyclingSessionManager(
            locationService: MockLocationService(),
            altimeterService: MockAltimeterService(isRelativeAltitudeAvailable: false),
            workoutService: workoutMock1,
            voiceService: MockVoiceService(),
            trackStore: MockTrackFileStore(),
            syncService: StubRideSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )
        await manager1.startRide(settings: RideSettings(enableAutoSync: false))
        for _ in 1...5 {
            manager1.stepTick(at: clock.advance(by: 1.0))
        }
        let context1 = try makeInMemoryModelContext()
        let tinyRecord = try await manager1.finishRide(modelContext: context1, customTitle: "误触5秒")
        #expect(await workoutMock1.discardCount == 1)
        #expect(await workoutMock1.finishCount == 0)
        #expect(tinyRecord.healthKitWorkoutUUID == nil)
        #expect(tinyRecord.syncStatus == .localOnly)

        // 3. 室内无 GPS 误开 25 秒（0m, 0 trackPoints）：标记 .localOnly 隔离不污染云端
        let clock2 = MutableTestClock(startDate.addingTimeInterval(600))
        let manager2 = CyclingSessionManager(
            locationService: MockLocationService(),
            altimeterService: MockAltimeterService(isRelativeAltitudeAvailable: false),
            workoutService: MockWorkoutService(),
            voiceService: MockVoiceService(),
            trackStore: MockTrackFileStore(),
            syncService: StubRideSyncService(),
            nowProvider: { clock2.currentDate },
            autoStartTickLoop: false
        )
        await manager2.startRide(settings: RideSettings(isAutoPauseEnabled: false, enableAutoSync: false))
        for _ in 1...25 {
            manager2.stepTick(at: clock2.advance(by: 1.0))
        }
        let context2 = try makeInMemoryModelContext()
        let indoorRecord = try await manager2.finishRide(modelContext: context2, customTitle: "室内无GPS")
        #expect(indoorRecord.movingTime >= 25.0)
        #expect(indoorRecord.totalDistance == 0)
        #expect(indoorRecord.trackPointCount == 0)
        #expect(indoorRecord.syncStatus == .localOnly)
    }

    @Test("起步静止防虚速端到端回归：拦截开骑前 2s 缓存旧定位与原地 ±5m 噪声漂移，真实 5 m/s 起步 2~3 秒内流畅破冰且不丢里程")
    @MainActor
    func startRideBlocksStaleCachedGpsAndStationaryDriftThenLaunchesSmoothly() async throws {
        let startDate = Date(timeIntervalSince1970: 1_700_300_000)
        let clock = MutableTestClock(startDate)

        let locationMock = MockLocationService()
        let altimeterMock = MockAltimeterService(isRelativeAltitudeAvailable: false)
        let workoutMock = MockWorkoutService()
        let voiceMock = MockVoiceService()
        let trackStoreMock = MockTrackFileStore()

        // 关闭自动暂停以便完整观测原地静止 5 秒期间的实时速度/里程/极速/功率全链路行为
        let settings = RideSettings(
            riderWeightKg: 70.0,
            bikeWeightKg: 9.0,
            bikeType: .road,
            isAutoPauseEnabled: false,
            enableAutoSync: false
        )

        let manager = CyclingSessionManager(
            locationService: locationMock,
            altimeterService: altimeterMock,
            workoutService: workoutMock,
            voiceService: voiceMock,
            trackStore: trackStoreMock,
            syncService: StubRideSyncService(),
            nowProvider: { clock.currentDate },
            autoStartTickLoop: false
        )

        await manager.startRide(settings: settings)
        await manager.flushPendingEffects()
        #expect(manager.liveState.state == .riding)
        #expect(manager.liveState.currentSpeed == 0)

        // 1. 点开始瞬间收到 rideStartDate - 2s、带 3.5 m/s 推车残余速度的系统缓存旧定位 -> 必须被拦截
        await locationMock.emit(
            northLocation(
                at: startDate.addingTimeInterval(-2.0),
                northMeters: -7.0,
                gpsAltitude: 15.0,
                dopplerSpeed: 3.5
            )
        )
        await yieldUntilStreamProcessed()
        #expect(manager.liveState.currentSpeed == 0)
        #expect(manager.liveState.totalDistance == 0)
        #expect(manager.liveState.maxSpeed == 0)
        #expect(manager.liveState.currentPower == 0)

        // 2. 原地静止：收到首包带 2.2 m/s 噪声多普勒速度，以及随后 5 秒在起点 ±5m 内反复抖动的 GPS 漂移点
        await locationMock.emit(
            northLocation(at: startDate, northMeters: 0.0, gpsAltitude: 15.0, dopplerSpeed: 2.2)
        )
        await yieldUntilStreamProcessed()
        #expect(manager.liveState.currentSpeed == 0)
        #expect(manager.liveState.totalDistance == 0)
        #expect(manager.liveState.maxSpeed == 0)

        let stationaryDrifts: [(Double, Double)] = [
            (3.6, 2.3),
            (-4.2, 2.0),
            (4.8, 1.9),
            (-3.1, 2.5),
            (4.4, 1.7),
        ]
        for (offsetMeters, noisyDoppler) in stationaryDrifts {
            let t = clock.advance(by: 1.0)
            await locationMock.emit(
                northLocation(at: t, northMeters: offsetMeters, gpsAltitude: 15.0, dopplerSpeed: noisyDoppler)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)
            #expect(manager.liveState.currentSpeed == 0)
            #expect(manager.liveState.totalDistance == 0)
            #expect(manager.liveState.maxSpeed == 0)
            #expect(manager.liveState.currentPower == 0)
            #expect(manager.liveState.activeCalories == 0)
        }

        // 3. 骑手真正以 5 m/s (18 km/h) 连续起步骑行 -> 2~3 秒内平滑破冰并准确输出速度与里程
        for launchSec in 1...3 {
            let t = clock.advance(by: 1.0)
            let northMeters = Double(launchSec) * 5.0
            await locationMock.emit(
                northLocation(at: t, northMeters: northMeters, gpsAltitude: 15.0, dopplerSpeed: 5.0)
            )
            await yieldUntilStreamProcessed()
            manager.stepTick(at: t)

            if launchSec == 2 {
                #expect(abs(manager.liveState.currentSpeed - 5.0) < 0.35)
                #expect(abs(manager.liveState.totalDistance - 10.0) < 0.4)
            } else if launchSec == 3 {
                #expect(abs(manager.liveState.currentSpeed - 5.0) < 0.35)
                #expect(abs(manager.liveState.totalDistance - 15.0) < 0.5)
                #expect(manager.liveState.currentPower > 40.0)
            }
        }

        await manager.discardRide()
    }
}

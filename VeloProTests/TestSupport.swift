//
//  TestSupport.swift
//  VeloProTests
//
//  全测试套件共享的并发安全基础设施、环境工厂、标准 Fixture 与服务替身。
//

import CoreLocation
import Foundation
import SwiftData
import Synchronization
@testable import VeloPro

// MARK: - 并发安全可控时钟

nonisolated final class MutableTestClock: Sendable {
    private let current: Mutex<Date>

    init(_ initialDate: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
        self.current = Mutex(initialDate)
    }

    var now: Date {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    func set(_ date: Date) {
        current.withLock { $0 = date }
    }

    @discardableResult
    func advance(by seconds: TimeInterval) -> Date {
        current.withLock { date in
            date = date.addingTimeInterval(seconds)
            return date
        }
    }

    func callAsFunction() -> Date {
        now
    }
}

// MARK: - 并发隔离 MockURLProtocol

nonisolated struct RecordedHTTPRequest: Sendable {
    let request: URLRequest
    let body: Data?
}

nonisolated final class MockHTTPStubStore: Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)

    private struct SessionBucket {
        var handler: Handler
        var requests: [RecordedHTTPRequest] = []
    }

    static let shared = MockHTTPStubStore()
    static let sessionHeaderName = "X-VeloPro-Mock-Session"

    private let buckets = Mutex<[String: SessionBucket]>([:])

    func register(sessionID: String, handler: @escaping Handler) {
        buckets.withLock { state in
            state[sessionID] = SessionBucket(handler: handler, requests: [])
        }
    }

    func updateHandler(sessionID: String, handler: @escaping Handler) {
        buckets.withLock { state in
            if var bucket = state[sessionID] {
                bucket.handler = handler
                state[sessionID] = bucket
            } else {
                state[sessionID] = SessionBucket(handler: handler, requests: [])
            }
        }
    }

    func clearRequests(sessionID: String) {
        buckets.withLock { state in
            state[sessionID]?.requests.removeAll()
        }
    }

    func unregister(sessionID: String) {
        _ = buckets.withLock { state in
            state.removeValue(forKey: sessionID)
        }
    }

    func recordedRequests(sessionID: String) -> [RecordedHTTPRequest] {
        buckets.withLock { state in
            state[sessionID]?.requests ?? []
        }
    }

    func recordAndHandle(_ request: URLRequest, body: Data?) throws -> (HTTPURLResponse, Data) {
        guard let sessionID = request.value(forHTTPHeaderField: Self.sessionHeaderName) else {
            throw URLError(.badServerResponse)
        }
        let handler: Handler? = buckets.withLock { state in
            guard var bucket = state[sessionID] else { return nil }
            bucket.requests.append(RecordedHTTPRequest(request: request, body: body))
            state[sessionID] = bucket
            return bucket.handler
        }
        guard let handler else {
            throw URLError(.badServerResponse)
        }
        return try handler(request, body)
    }
}

nonisolated final class MockHTTPSessionHandle: Sendable {
    let sessionID: String
    let session: URLSession

    init(handler: @escaping MockHTTPStubStore.Handler) {
        let id = UUID().uuidString
        self.sessionID = id
        MockHTTPStubStore.shared.register(sessionID: id, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = [MockHTTPStubStore.sessionHeaderName: id]
        self.session = URLSession(configuration: config)
    }

    func setHandler(_ handler: @escaping MockHTTPStubStore.Handler) {
        MockHTTPStubStore.shared.updateHandler(sessionID: sessionID, handler: handler)
    }

    func recordedRequests() -> [RecordedHTTPRequest] {
        MockHTTPStubStore.shared.recordedRequests(sessionID: sessionID)
    }

    func clearRequests() {
        MockHTTPStubStore.shared.clearRequests(sessionID: sessionID)
    }

    func invalidate() {
        session.invalidateAndCancel()
        MockHTTPStubStore.shared.unregister(sessionID: sessionID)
    }
}

nonisolated final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let bodyData = Self.readBody(from: request)
        do {
            let (response, data) = try MockHTTPStubStore.shared.recordAndHandle(request, body: bodyData)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func makeSession(
        handler: @escaping MockHTTPStubStore.Handler = { _, _ in throw URLError(.badServerResponse) }
    ) -> MockHTTPSessionHandle {
        MockHTTPSessionHandle(handler: handler)
    }

    static func jsonResponse(
        url: URL = URL(string: "http://127.0.0.1:8765/api/test")!,
        statusCode: Int = 200,
        body: Data = Data(),
        headers: [String: String] = [:]
    ) -> (HTTPURLResponse, Data) {
        var merged = headers
        if merged["Content-Type"] == nil {
            merged["Content-Type"] = "application/json"
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: merged
        )!
        return (response, body)
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }
}

// MARK: - 隔离环境与标准 Fixture 工厂

nonisolated enum TestSupport {
    static func makeInMemoryModelContainer() throws -> ModelContainer {
        let schema = Schema([RideRecord.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    @MainActor
    static func makeInMemoryModelContext() throws -> ModelContext {
        let container = try makeInMemoryModelContainer()
        return ModelContext(container)
    }

    static func makeIsolatedUserDefaults(prefix: String = "VeloProTests") -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.aaron.\(prefix).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    static func makeTempDirectory(prefix: String = "VeloProTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeNorthLocation(
        at timestamp: Date,
        northMeters: Double,
        baseLatitude: Double = 31.2304,
        baseLongitude: Double = 121.4737,
        gpsAltitude: Double = 25.0,
        horizontalAccuracy: Double = 5.0,
        verticalAccuracy: Double = 6.0,
        dopplerSpeed: Double = 6.0,
        speedAccuracy: Double = -1
    ) -> LocationTelemetrySample {
        let deltaLat = northMeters / 110_874.0
        return LocationTelemetrySample(
            timestamp: timestamp,
            latitude: baseLatitude + deltaLat,
            longitude: baseLongitude,
            gpsAltitude: gpsAltitude,
            horizontalAccuracy: horizontalAccuracy,
            verticalAccuracy: verticalAccuracy,
            dopplerSpeed: dopplerSpeed,
            speedAccuracy: speedAccuracy
        )
    }

    static func makeTrackPoint(
        timestamp: Date = Date(timeIntervalSince1970: 1_760_000_000),
        latitude: Double = 31.2304,
        longitude: Double = 121.4737,
        altitude: Double = 25.0,
        horizontalAccuracy: Double = 5.0,
        speed: Double = 7.5,
        heartRate: Int? = 148,
        estimatedPower: Double = 185,
        grade: Double = 0,
        distanceFromStart: Double = 0,
        cadence: Int? = nil,
        frontGearIndex: Int? = nil,
        rearGearIndex: Int? = nil,
        frontGearTeeth: Int? = nil,
        rearGearTeeth: Int? = nil
    ) -> TrackPoint {
        TrackPoint(
            timestamp: timestamp,
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            horizontalAccuracy: horizontalAccuracy,
            speed: speed,
            heartRate: heartRate,
            estimatedPower: estimatedPower,
            grade: grade,
            distanceFromStart: distanceFromStart,
            cadence: cadence,
            frontGearIndex: frontGearIndex,
            rearGearIndex: rearGearIndex,
            frontGearTeeth: frontGearTeeth,
            rearGearTeeth: rearGearTeeth
        )
    }

    @MainActor
    static func makeRideRecord(
        id: UUID = UUID(),
        title: String = "测试骑行",
        startDate: Date = Date(timeIntervalSince1970: 1_760_000_000),
        duration: TimeInterval = 1800,
        totalDistance: Double = 12_000,
        movingTime: TimeInterval? = nil,
        totalElevationGain: Double = 80,
        totalElevationLoss: Double = 75,
        averageMovingSpeed: Double = 7.5,
        maxSpeed: Double = 10.8,
        averageHeartRate: Int? = 148,
        maxHeartRate: Int? = 172,
        averagePower: Double? = 185,
        maxPower: Double? = 320,
        normalizedPowerWatts: Double? = 195,
        activeCalories: Double = 420,
        heartRateZoneSeconds: [String: TimeInterval] = ["Z2": 900, "Z3": 700, "Z4": 200],
        trackPointCount: Int = 120,
        syncStatus: RideSyncStatus = .synced,
        serverId: String? = nil,
        updatedAt: Date? = nil,
        syncedAt: Date? = nil,
        locationName: String? = nil,
        averageCadence: Int? = nil,
        maxCadence: Int? = nil,
        healthKitWorkoutUUID: UUID? = nil,
        importAlgorithmVersion: Int? = nil
    ) -> RideRecord {
        let endDate = startDate.addingTimeInterval(duration)
        let effectiveMoving = movingTime ?? duration
        return RideRecord(
            id: id,
            title: title,
            startDate: startDate,
            endDate: endDate,
            totalDistance: totalDistance,
            movingTime: effectiveMoving,
            elapsedTime: duration,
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
            trackFileRelativePath: "VeloPro/Tracks/\(id.uuidString).json",
            trackPointCount: trackPointCount,
            healthKitWorkoutUUID: healthKitWorkoutUUID,
            importAlgorithmVersion: importAlgorithmVersion,
            syncStatus: syncStatus,
            serverId: serverId ?? (syncStatus == .synced ? id.uuidString : nil),
            updatedAt: updatedAt ?? endDate,
            syncedAt: syncedAt ?? (syncStatus == .synced ? endDate : nil),
            locationName: locationName,
            averageCadence: averageCadence,
            maxCadence: maxCadence
        )
    }
}

// MARK: - 通用服务替身

actor StubTrackFileStore: TrackFileStoreProtocol {
    enum StubError: Error {
        case transientSaveFailure
        case loadFailure
    }

    private(set) var savedTracks: [UUID: [TrackPoint]] = [:]
    private(set) var saveCallCount = 0
    private(set) var deletedPaths: [String] = []
    private var remainingSaveFailures: Int
    private let saveDelay: Duration?
    private let loadThrowsOnMissing: Bool

    init(
        saveDelay: Duration? = nil,
        failSaveAttempts: Int = 0,
        loadThrowsOnMissing: Bool = true
    ) {
        self.saveDelay = saveDelay
        self.remainingSaveFailures = failSaveAttempts
        self.loadThrowsOnMissing = loadThrowsOnMissing
    }

    nonisolated func relativePath(for rideID: UUID) -> String {
        "VeloPro/Tracks/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        FileManager.default.temporaryDirectory.appending(path: relativePath)
    }

    func seed(_ points: [TrackPoint], for rideID: UUID) {
        savedTracks[rideID] = points
    }

    func clearAll() {
        savedTracks.removeAll()
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        saveCallCount += 1
        if let saveDelay {
            try await Task.sleep(for: saveDelay)
        }
        if remainingSaveFailures > 0 {
            remainingSaveFailures -= 1
            throw StubError.transientSaveFailure
        }
        savedTracks[rideID] = points
        return relativePath(for: rideID)
    }

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] {
        if let matched = savedTracks.first(where: { self.relativePath(for: $0.key) == relativePath }) {
            return matched.value
        }
        if loadThrowsOnMissing {
            throw TrackStorageError.fileNotFound(relativePath)
        }
        return []
    }

    func deleteTrackFile(relativePath: String) async throws {
        deletedPaths.append(relativePath)
        if let matched = savedTracks.first(where: { self.relativePath(for: $0.key) == relativePath }) {
            savedTracks.removeValue(forKey: matched.key)
        }
    }
}

actor StubLocationService: LocationTrackingServiceProtocol {
    var authorized = true
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var pausedTransitions: [Bool] = []
    private(set) var foregroundTransitions: [Bool] = []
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

    func setTrackingPaused(_ isPaused: Bool) async {
        pausedTransitions.append(isPaused)
    }

    func setApplicationInForeground(_ isForeground: Bool) async {
        foregroundTransitions.append(isForeground)
    }

    func emit(_ sample: LocationTelemetrySample) {
        continuation?.yield(sample)
    }
}

actor StubAltimeterService: AltimeterServiceProtocol {
    nonisolated let isRelativeAltitudeAvailable: Bool
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var continuation: AsyncStream<AltimeterSample>.Continuation?

    init(isRelativeAltitudeAvailable: Bool = false) {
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

actor StubWorkoutService: HeartRateWorkoutServiceProtocol {
    enum StubError: Error {
        case recoveredSaveFailed
    }

    struct RecoveredSaveCall: Sendable {
        let startDate: Date
        let endDate: Date
        let distance: Double
        let calories: Double
        let routeCount: Int
    }

    private(set) var startCount = 0
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var finishCount = 0
    private(set) var discardCount = 0
    private(set) var refreshCount = 0
    private(set) var fetchBackfillCount = 0
    private(set) var savedRouteLocations: [CLLocation] = []
    private(set) var recoveredSaveCalls: [RecoveredSaveCall] = []

    var returnedWorkoutUUID: UUID?
    var sessionStatus: HeartRateSessionStatus = .active
    var backfillHeartRateSamples: [HeartRateRawSample] = []
    var recoveredWorkoutUUID: UUID?
    var shouldFailRecoveredSave: Bool

    private var continuation: AsyncStream<WorkoutMetricsSample>.Continuation?

    init(
        returnedWorkoutUUID: UUID? = UUID(),
        recoveredWorkoutUUID: UUID? = nil,
        shouldFailRecoveredSave: Bool = false
    ) {
        self.returnedWorkoutUUID = returnedWorkoutUUID
        self.recoveredWorkoutUUID = recoveredWorkoutUUID
        self.shouldFailRecoveredSave = shouldFailRecoveredSave
    }

    func requestAuthorization() async throws -> Bool { true }

    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample> {
        startCount += 1
        let (stream, continuation) = AsyncStream.makeStream(of: WorkoutMetricsSample.self)
        self.continuation = continuation
        return stream
    }

    func pauseWorkout() async throws { pauseCount += 1 }
    func resumeWorkout() async throws { resumeCount += 1 }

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

    func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        routeLocations: [CLLocation]
    ) async throws -> UUID? {
        recoveredSaveCalls.append(
            RecoveredSaveCall(
                startDate: startDate,
                endDate: endDate,
                distance: totalDistanceMeters,
                calories: activeCaloriesKcal,
                routeCount: routeLocations.count
            )
        )
        if shouldFailRecoveredSave {
            throw StubError.recoveredSaveFailed
        }
        return recoveredWorkoutUUID
    }

    func emit(_ sample: WorkoutMetricsSample) {
        continuation?.yield(sample)
    }
}

actor StubVoiceService: VoiceAnnouncementServiceProtocol {
    struct RecordedCue: Sendable, Equatable {
        let cue: VoiceCue
        let mode: AudioCueMode
        let speakerStyle: VoiceCueSpeakerStyle?
    }

    struct RecordedLiveMetrics: Sendable, Equatable {
        let distanceMeters: Double
        let averageSpeedKmh: Double
        let currentSpeedKmh: Double?
        let speedMode: Di2SpeedAnnouncementMode?
        let heartRateBpm: Int?
        let cadenceRpm: Int?
        let speakerStyle: VoiceCueSpeakerStyle?
    }

    struct RecordedLowBattery: Sendable, Equatable {
        let percent: Int
        let speakerStyle: VoiceCueSpeakerStyle?
    }

    private(set) var recordedCues: [RecordedCue] = []
    private(set) var liveMetricsAnnouncements: [RecordedLiveMetrics] = []
    private(set) var lowBatteryAnnouncements: [RecordedLowBattery] = []

    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {
        recordedCues.append(RecordedCue(cue: cue, mode: mode, speakerStyle: nil))
    }

    func announce(
        _ cue: VoiceCue,
        mode: AudioCueMode,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        recordedCues.append(RecordedCue(cue: cue, mode: mode, speakerStyle: speakerStyle))
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) async {
        liveMetricsAnnouncements.append(
            RecordedLiveMetrics(
                distanceMeters: distanceMeters,
                averageSpeedKmh: averageSpeedKmh,
                currentSpeedKmh: nil,
                speedMode: nil,
                heartRateBpm: heartRateBpm,
                cadenceRpm: cadenceRpm,
                speakerStyle: nil
            )
        )
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        liveMetricsAnnouncements.append(
            RecordedLiveMetrics(
                distanceMeters: distanceMeters,
                averageSpeedKmh: averageSpeedKmh,
                currentSpeedKmh: nil,
                speedMode: nil,
                heartRateBpm: heartRateBpm,
                cadenceRpm: cadenceRpm,
                speakerStyle: speakerStyle
            )
        )
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        currentSpeedKmh: Double,
        speedMode: Di2SpeedAnnouncementMode,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        liveMetricsAnnouncements.append(
            RecordedLiveMetrics(
                distanceMeters: distanceMeters,
                averageSpeedKmh: averageSpeedKmh,
                currentSpeedKmh: currentSpeedKmh,
                speedMode: speedMode,
                heartRateBpm: heartRateBpm,
                cadenceRpm: cadenceRpm,
                speakerStyle: speakerStyle
            )
        )
    }

    func announceLowDi2Battery(percent: Int) async {
        lowBatteryAnnouncements.append(RecordedLowBattery(percent: percent, speakerStyle: nil))
    }

    func announceLowDi2Battery(
        percent: Int,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        lowBatteryAnnouncements.append(RecordedLowBattery(percent: percent, speakerStyle: speakerStyle))
    }
}

actor StubLiveActivityService: RideLiveActivityServiceProtocol {
    private(set) var startCount = 0
    private(set) var updateStates: [RideActivityAttributes.ContentState] = []
    private(set) var endCount = 0

    func start(rideID: UUID, startDate: Date, initialState: RideActivityAttributes.ContentState) async {
        startCount += 1
    }

    func update(state: RideActivityAttributes.ContentState, timestamp: Date, force: Bool) async {
        updateStates.append(state)
    }

    func end(finalState: RideActivityAttributes.ContentState?) async {
        endCount += 1
    }
}

actor StubCheckpointStore: RideCheckpointStoreProtocol {
    enum StubError: Error {
        case transientWriteFailure
    }

    private var stored: RideCheckpoint?
    private var remainingWriteFailures: Int
    private(set) var saveCallCount = 0
    private(set) var clearCallCount = 0

    init(failWriteAttempts: Int = 0) {
        self.remainingWriteFailures = failWriteAttempts
    }

    func saveCheckpoint(_ checkpoint: RideCheckpoint) async throws {
        saveCallCount += 1
        if remainingWriteFailures > 0 {
            remainingWriteFailures -= 1
            throw StubError.transientWriteFailure
        }
        stored = checkpoint
    }

    func saveCheckpoint(
        metadata: RideCheckpointMetadata,
        appendingTrackPoints newPoints: [TrackPoint],
        resetTrackLog: Bool
    ) async throws {
        saveCallCount += 1
        if remainingWriteFailures > 0 {
            remainingWriteFailures -= 1
            throw StubError.transientWriteFailure
        }
        let mergedPoints: [TrackPoint]
        if resetTrackLog {
            mergedPoints = newPoints
        } else {
            mergedPoints = (stored?.trackPoints ?? []) + newPoints
        }
        stored = RideCheckpoint(metadata: metadata, trackPoints: mergedPoints)
    }

    func loadCheckpoint() async throws -> RideCheckpoint? {
        stored
    }

    func clearCheckpoint() async throws {
        clearCallCount += 1
        stored = nil
    }
}

nonisolated final class StubSyncService: RideSyncServiceProtocol, Sendable {
    private struct State: Sendable {
        var shouldSucceedUpload: Bool
        var uploadedRideIDs: [UUID] = []
        var uploadedTrackPointCounts: [Int] = []
        var syncedProfileSettings: [RideSettings] = []
        var syncAllCallCount = 0
        var fetchTracksCallCount = 0
    }

    private let state: Mutex<State>
    private let onSyncAllHook: (@Sendable () -> Void)?
    private let fetchedTracksProvider: (@Sendable (UUID) async throws -> [TrackPoint])?

    init(
        shouldSucceedUpload: Bool = true,
        onSyncAll: (@Sendable () -> Void)? = nil,
        fetchedTracksProvider: (@Sendable (UUID) async throws -> [TrackPoint])? = nil
    ) {
        self.state = Mutex(State(shouldSucceedUpload: shouldSucceedUpload))
        self.onSyncAllHook = onSyncAll
        self.fetchedTracksProvider = fetchedTracksProvider
    }

    var uploadedRideIDs: [UUID] { state.withLock { $0.uploadedRideIDs } }
    var uploadedTrackPointCounts: [Int] { state.withLock { $0.uploadedTrackPointCounts } }
    var syncedProfileSettings: [RideSettings] { state.withLock { $0.syncedProfileSettings } }
    var syncAllCallCount: Int { state.withLock { $0.syncAllCallCount } }
    var fetchTracksCallCount: Int { state.withLock { $0.fetchTracksCallCount } }

    func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt {
        RideSyncReceipt(serverId: payload.id.uuidString, syncedAt: Date())
    }

    @MainActor
    func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool {
        let shouldSucceed = state.withLock { current -> Bool in
            current.uploadedRideIDs.append(ride.id)
            current.uploadedTrackPointCounts.append(trackPoints.count)
            return current.shouldSucceedUpload
        }
        if shouldSucceed {
            ride.syncStatus = .synced
            ride.serverId = ride.id.uuidString
            ride.syncedAt = Date()
        } else {
            ride.syncStatus = .failed
        }
        return shouldSucceed
    }

    @MainActor
    func syncAll(modelContext: ModelContext, settings: RideSettings) async throws -> RideSyncSummary {
        state.withLock { $0.syncAllCallCount += 1 }
        onSyncAllHook?()
        return RideSyncSummary(uploadedCount: 0, downloadedCount: 0, failedCount: 0)
    }

    @MainActor
    func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint] {
        state.withLock { $0.fetchTracksCallCount += 1 }
        if let fetchedTracksProvider {
            return try await fetchedTracksProvider(ride.id)
        }
        return []
    }

    func fetchTracksIfNeeded(
        rideID: UUID,
        trackRelativePath: String,
        expectedPointCount: Int,
        settings: RideSettings
    ) async throws -> [TrackPoint] {
        state.withLock { $0.fetchTracksCallCount += 1 }
        if let fetchedTracksProvider {
            return try await fetchedTracksProvider(rideID)
        }
        return []
    }

    func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool { true }
    func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool { true }

    func syncUserProfile(settings: RideSettings) async -> Bool {
        state.withLock { $0.syncedProfileSettings.append(settings) }
        return true
    }

    func clearRemoteUserData(settings: RideSettings) async throws {}
}

actor StubCadenceSensorService: CadenceSensorServiceProtocol {
    private(set) var startScanningCount = 0
    private(set) var stopScanningCount = 0
    private(set) var connectCount = 0
    private(set) var startSessionMonitoringCount = 0
    private(set) var disconnectCount = 0
    private(set) var resetAnchorCount = 0
    private(set) var monitoredSensors: [CadenceSensorBinding] = []

    private var connectionState: CadenceSensorConnectionState = .disconnected
    private var telemetryContinuation: AsyncStream<CadenceTelemetrySample>.Continuation?
    private var batteryHandler: (@Sendable (Int, Date) -> Void)?
    private var cachedBattery: Int?

    func startScanning() async -> AsyncStream<[DiscoveredCadenceSensor]> {
        startScanningCount += 1
        return AsyncStream { $0.finish() }
    }

    func stopScanning() async {
        stopScanningCount += 1
    }

    func connect(to sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample> {
        connectCount += 1
        monitoredSensors.append(sensor)
        connectionState = .connected
        let (stream, continuation) = AsyncStream.makeStream(of: CadenceTelemetrySample.self)
        telemetryContinuation = continuation
        return stream
    }

    func startSessionMonitoring(for sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample> {
        startSessionMonitoringCount += 1
        monitoredSensors.append(sensor)
        connectionState = .connected
        let (stream, continuation) = AsyncStream.makeStream(of: CadenceTelemetrySample.self)
        telemetryContinuation = continuation
        return stream
    }

    func disconnect() async {
        disconnectCount += 1
        connectionState = .disconnected
        telemetryContinuation?.finish()
        telemetryContinuation = nil
    }

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async {
        batteryHandler = handler
    }

    func readBatteryLevel() async -> Int? { cachedBattery }
    func currentConnectionState() async -> CadenceSensorConnectionState { connectionState }
    func resetCadenceAnchor() async { resetAnchorCount += 1 }

    func emitSample(_ sample: CadenceTelemetrySample) {
        connectionState = sample.connectionState
        telemetryContinuation?.yield(sample)
    }

    func emitBattery(_ level: Int, at date: Date) {
        cachedBattery = level
        batteryHandler?(level, date)
    }
}

actor StubDi2ControllerService: Di2ControllerServiceProtocol {
    private(set) var startScanningCount = 0
    private(set) var stopScanningCount = 0
    private(set) var connectCount = 0
    private(set) var startSessionMonitoringCount = 0
    private(set) var disconnectCount = 0
    private(set) var monitoredDevices: [Di2DeviceBinding] = []

    private var connectionState: Di2ConnectionState = .disconnected
    private var telemetryContinuation: AsyncStream<Di2TelemetrySample>.Continuation?
    private var batteryHandler: (@Sendable (Int, Date) -> Void)?
    private var cachedBattery: Int?

    func startScanning() async -> AsyncStream<[DiscoveredDi2Device]> {
        startScanningCount += 1
        return AsyncStream { $0.finish() }
    }

    func stopScanning() async {
        stopScanningCount += 1
    }

    func connect(to device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample> {
        connectCount += 1
        monitoredDevices.append(device)
        connectionState = .connected
        let (stream, continuation) = AsyncStream.makeStream(of: Di2TelemetrySample.self)
        telemetryContinuation = continuation
        return stream
    }

    func startSessionMonitoring(for device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample> {
        startSessionMonitoringCount += 1
        monitoredDevices.append(device)
        connectionState = .connected
        let (stream, continuation) = AsyncStream.makeStream(of: Di2TelemetrySample.self)
        telemetryContinuation = continuation
        return stream
    }

    func disconnect() async {
        disconnectCount += 1
        connectionState = .disconnected
        telemetryContinuation?.finish()
        telemetryContinuation = nil
    }

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async {
        batteryHandler = handler
    }

    func readBatteryLevel() async -> Int? { cachedBattery }
    func currentConnectionState() async -> Di2ConnectionState { connectionState }

    func emitSample(_ sample: Di2TelemetrySample) {
        connectionState = sample.connectionState
        telemetryContinuation?.yield(sample)
    }

    func emitBattery(_ level: Int, at date: Date) {
        cachedBattery = level
        batteryHandler?(level, date)
    }
}

nonisolated final class StubUserIdentityStore: RideUserIdentityStoreProtocol, Sendable {
    private struct State: Sendable {
        var userID: String
        var newlyProvisioned: Bool
    }

    private let state: Mutex<State>

    init(userID: String = "u_testuser0001", isNewlyProvisionedOnUpgrade: Bool = false) {
        self.state = Mutex(State(userID: userID, newlyProvisioned: isNewlyProvisionedOnUpgrade))
    }

    var isNewlyProvisionedOnUpgrade: Bool {
        state.withLock { $0.newlyProvisioned }
    }

    func currentUserID() -> String {
        state.withLock { $0.userID }
    }

    @discardableResult
    func importUserID(_ rawUserID: String) -> Bool {
        guard let valid = RideUserIdentityStore.normalizedValidUserID(from: rawUserID) else {
            return false
        }
        state.withLock {
            $0.userID = valid
            $0.newlyProvisioned = false
        }
        return true
    }

    func markUpgradeMigrationCompleted() {
        state.withLock { $0.newlyProvisioned = false }
    }
}

nonisolated final class StubAnalysisService: RideAnalysisServiceProtocol, Sendable {
    private struct State: Sendable {
        var userID: String
        var reports: [UUID: RideAnalysisReport] = [:]
        var deletedRideIDs: [UUID] = []
        var clearedUserIDs: [String] = []
        var cancelledPrefetchCount = 0
    }

    private let state: Mutex<State>

    init(userID: String = "u_testuser0001") {
        self.state = Mutex(State(userID: userID))
    }

    var deletedRideIDs: [UUID] { state.withLock { $0.deletedRideIDs } }
    var clearedUserIDs: [String] { state.withLock { $0.clearedUserIDs } }
    var cancelledPrefetchCount: Int { state.withLock { $0.cancelledPrefetchCount } }

    func currentUserID() -> String { state.withLock { $0.userID } }
    func loadCachedReport(for rideID: UUID) async -> RideAnalysisReport? { state.withLock { $0.reports[rideID] } }
    func deleteCachedReport(for rideID: UUID) async {
        state.withLock {
            $0.reports.removeValue(forKey: rideID)
            $0.deletedRideIDs.append(rideID)
        }
    }
    func clearCachedReports(forUserID userID: String) async {
        state.withLock {
            $0.reports.removeAll()
            $0.clearedUserIDs.append(userID)
        }
    }
    func cleanupLegacyFlatCache() async {}
    func cancelAllPrefetches() { state.withLock { $0.cancelledPrefetchCount += 1 } }

    @MainActor
    func loadCachedReport(
        for ride: RideRecord,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
        gearUsageSummary: RideGearUsageSummary?
    ) async -> RideAnalysisReport? {
        state.withLock { $0.reports[ride.id] }
    }

    @MainActor
    func fetchAnalysis(
        for ride: RideRecord,
        settings: RideSettings,
        forceRefresh: Bool,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
        gearUsageSummary: RideGearUsageSummary?
    ) async throws -> RideAnalysisReport {
        if let report = state.withLock({ $0.reports[ride.id] }) {
            return report
        }
        throw RideAnalysisError.rideNotFound
    }

    @MainActor
    func prefetchRecentReports(for rides: [RideRecord], settings: RideSettings) async {}
}

nonisolated final class StubPostWorkoutHeartRateFetcher: PostWorkoutHeartRateFetching, Sendable {
    private let handler: @Sendable (Date) -> PostWorkoutHeartRateRecovery?

    init(handler: @escaping @Sendable (Date) -> PostWorkoutHeartRateRecovery? = { _ in nil }) {
        self.handler = handler
    }

    func fetchPostWorkoutHeartRateRecovery(endDate: Date) async -> PostWorkoutHeartRateRecovery? {
        handler(endDate)
    }
}

@MainActor
final class StubSpeechAudioDriver: SpeechAudioDriverProtocol {
    struct SpokenCall: Equatable {
        let text: String
        let languageCode: String
        let speakerStyle: VoiceCueSpeakerStyle?
    }

    var audioPlaybackOutcome: AudioPlaybackOutcome = .played
    var onPlayAudioData: ((Data) -> AudioPlaybackOutcome)?
    private(set) var playedEffects: [SoundEffectCueSpec] = []
    private(set) var playedAudioPayloads: [Data] = []
    private(set) var spokenCalls: [SpokenCall] = []
    private(set) var stopCount = 0

    func playSoundEffect(_ spec: SoundEffectCueSpec) {
        playedEffects.append(spec)
    }

    func playAudioData(_ data: Data) -> Bool {
        playAudioDataWithOutcome(data) == .played
    }

    func playAudioDataWithOutcome(_ data: Data) -> AudioPlaybackOutcome {
        playedAudioPayloads.append(data)
        if let onPlayAudioData {
            return onPlayAudioData(data)
        }
        return audioPlaybackOutcome
    }

    func speak(_ text: String, languageCode: String) {
        spokenCalls.append(SpokenCall(text: text, languageCode: languageCode, speakerStyle: nil))
    }

    func speak(_ text: String, languageCode: String, speakerStyle: VoiceCueSpeakerStyle) {
        spokenCalls.append(SpokenCall(text: text, languageCode: languageCode, speakerStyle: speakerStyle))
    }

    func stopAll() {
        stopCount += 1
    }
}

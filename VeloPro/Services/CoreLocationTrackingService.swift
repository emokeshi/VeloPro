//
//  CoreLocationTrackingService.swift
//  VeloPro
//

import CoreLocation
import Foundation

/// 定位服务错误类型。
nonisolated enum LocationTrackingError: Error, Sendable, Equatable {
    case authorizationDenied
    case authorizationRestricted
    case failed(String)
}

/// 前台待命态定位策略与精度阈值（纯值类型，支持确定性单元测试）。
/// - 前台 `.idle` 态使用高响应实时配置（`kCLLocationAccuracyBest` + `kCLDistanceFilterNone` + `.fitness`），
///   绝不启用后台定位、`CLBackgroundActivitySession` 或气压计；
/// - 退后台或离开 `.idle` 时彻底停止定位，保证后台 0 耗电。
nonisolated struct ForegroundStandbyLocationPolicy: Sendable, Equatable {
    /// 首帧零延迟读取系统缓存位置的最大允许时效（5 分钟）。
    static let cachedLocationMaxAge: TimeInterval = 300.0
    /// 待命态“GPS 就绪”水平精度门槛（城市车内/高楼下常见 20~35m）。
    static let gpsReadyAccuracyThreshold: Double = 35.0
    /// 待命态允许地图顺滑居中跟随的水平精度门槛（有效更新且 <= 50m）。
    static let followAccuracyThreshold: Double = 50.0

    let desiredAccuracy: CLLocationAccuracy
    let distanceFilter: CLLocationDistance
    let activityType: CLActivityType
    let pausesLocationUpdatesAutomatically: Bool
    let allowsBackgroundLocationUpdates: Bool
    let showsBackgroundLocationIndicator: Bool

    static let foregroundRealtime = ForegroundStandbyLocationPolicy(
        desiredAccuracy: kCLLocationAccuracyBest,
        distanceFilter: kCLDistanceFilterNone,
        activityType: .fitness,
        pausesLocationUpdatesAutomatically: false,
        allowsBackgroundLocationUpdates: false,
        showsBackgroundLocationIndicator: false
    )

    /// 判定系统缓存位置是否在可直接使用的时间窗内（默认 5 分钟内且水平精度有效）。
    static func isUsableCachedLocation(
        timestamp: Date,
        horizontalAccuracy: Double,
        now: Date = Date(),
        maxAge: TimeInterval = cachedLocationMaxAge
    ) -> Bool {
        guard horizontalAccuracy.isFinite, horizontalAccuracy > 0 else {
            return false
        }
        let age = now.timeIntervalSince(timestamp)
        return age >= -5.0 && age <= maxAge
    }

    /// 判定待命态 GPS 是否已达到“GPS 就绪”门槛（`0 < accuracy <= 35m`）。
    static func isStandbyGpsReady(horizontalAccuracy: Double?) -> Bool {
        guard let accuracy = horizontalAccuracy,
              accuracy.isFinite,
              accuracy > 0 else {
            return false
        }
        return accuracy <= gpsReadyAccuracyThreshold
    }

    /// 判定待命态定位是否允许地图顺滑居中跟随（`0 < accuracy <= 50m`）。
    static func canFollowStandbyLocation(horizontalAccuracy: Double?) -> Bool {
        guard let accuracy = horizontalAccuracy,
              accuracy.isFinite,
              accuracy > 0 else {
            return false
        }
        return accuracy <= followAccuracyThreshold
    }
}

/// 前台待命态实时定位监听器（`@MainActor`）：
/// - 首帧零延迟读取 `CLLocationManager.location` 最近 5 分钟缓存位置；
/// - 前台 `.idle` 时以 `kCLLocationAccuracyBest` + `kCLDistanceFilterNone` 实时推送位置，绝不开启后台会话与气压计；
/// - 退后台或开始骑行时立即调用 `stopUpdatingLocation()` 释放定位硬件。
@MainActor
final class ForegroundStandbyLocationTracker: NSObject, CLLocationManagerDelegate {
    nonisolated struct Snapshot: Sendable {
        let coordinate: CLLocationCoordinate2D
        let horizontalAccuracy: Double
        let timestamp: Date
    }

    private let manager: CLLocationManager
    private let policy: ForegroundStandbyLocationPolicy
    private var isActiveRequested = false
    private(set) var isUpdating = false

    var onLocationUpdate: ((Snapshot) -> Void)?

    init(policy: ForegroundStandbyLocationPolicy = .foregroundRealtime) {
        self.manager = CLLocationManager()
        self.policy = policy
        super.init()
        self.manager.delegate = self
        applyPolicy()
    }

    var isAuthorized: Bool {
        let status = manager.authorizationStatus
        return status == .authorizedWhenInUse || status == .authorizedAlways
    }

    /// 同步读取系统最近缓存的有效位置（已授权且时间戳在 5 分钟内），供地图首帧 0 延迟秒出真实位置。
    func cachedRecentLocation(now: Date = Date()) -> Snapshot? {
        guard isAuthorized, let location = manager.location else {
            return nil
        }
        guard ForegroundStandbyLocationPolicy.isUsableCachedLocation(
            timestamp: location.timestamp,
            horizontalAccuracy: location.horizontalAccuracy,
            now: now
        ) else {
            return nil
        }
        return Snapshot(
            coordinate: location.coordinate,
            horizontalAccuracy: location.horizontalAccuracy,
            timestamp: location.timestamp
        )
    }

    func start() {
        isActiveRequested = true
        guard isAuthorized, !isUpdating else { return }
        applyPolicy()
        manager.startUpdatingLocation()
        isUpdating = true
    }

    func stop() {
        isActiveRequested = false
        guard isUpdating else { return }
        manager.stopUpdatingLocation()
        isUpdating = false
    }

    private func applyPolicy() {
        manager.desiredAccuracy = policy.desiredAccuracy
        manager.distanceFilter = policy.distanceFilter
        manager.activityType = policy.activityType
        manager.pausesLocationUpdatesAutomatically = policy.pausesLocationUpdatesAutomatically
        manager.showsBackgroundLocationIndicator = policy.showsBackgroundLocationIndicator
        if Self.hasLocationBackgroundMode {
            manager.allowsBackgroundLocationUpdates = policy.allowsBackgroundLocationUpdates
        }
    }

    private static var hasLocationBackgroundMode: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("location")
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            self?.handleAuthorizationChange(status)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        guard let latest = locations.last else { return }
        let snapshot = Snapshot(
            coordinate: latest.coordinate,
            horizontalAccuracy: latest.horizontalAccuracy,
            timestamp: latest.timestamp
        )
        Task { @MainActor [weak self] in
            self?.handleLocationUpdate(snapshot)
        }
    }

    private func handleAuthorizationChange(_ status: CLAuthorizationStatus) {
        let authorized = (status == .authorizedWhenInUse || status == .authorizedAlways)
        if authorized, isActiveRequested {
            if let cached = cachedRecentLocation() {
                onLocationUpdate?(cached)
            }
            if !isUpdating {
                applyPolicy()
                manager.startUpdatingLocation()
                isUpdating = true
            }
        } else if !authorized, isUpdating {
            manager.stopUpdatingLocation()
            isUpdating = false
        }
    }

    private func handleLocationUpdate(_ snapshot: Snapshot) {
        guard isActiveRequested,
              snapshot.horizontalAccuracy.isFinite,
              snapshot.horizontalAccuracy > 0 else {
            return
        }
        onLocationUpdate?(snapshot)
    }
}

/// 基于 CoreLocation 与 CLBackgroundActivitySession 的高精度定位追踪服务。
/// 最大化利用 iPhone 北斗 + GPS 多星双频融合定位能力，支持后台与锁屏持续记录。
actor CoreLocationTrackingService: LocationTrackingServiceProtocol {
    private let filterConfiguration: LocationFilterConfiguration
    private var driver: CoreLocationDriver?

    init(filterConfiguration: LocationFilterConfiguration = .default) {
        self.filterConfiguration = filterConfiguration
    }

    func requestAuthorization() async -> Bool {
        let driver = await ensureDriver()
        return await driver.requestAuthorization()
    }

    func startTracking() async throws -> AsyncStream<LocationTelemetrySample> {
        let driver = await ensureDriver()
        return try await driver.startTracking()
    }

    func stopTracking() async {
        guard let driver else { return }
        await driver.stopTracking()
    }

    private func ensureDriver() async -> CoreLocationDriver {
        if let driver {
            return driver
        }
        let created = await MainActor.run {
            CoreLocationDriver(filterConfiguration: filterConfiguration)
        }
        driver = created
        return created
    }
}

/// 主线程隔离的 CLLocationManager 代理驱动，保证 RunLoop 活跃及 Delegate 线程安全。
@MainActor
private final class CoreLocationDriver: NSObject, CLLocationManagerDelegate {
    private let manager: CLLocationManager
    private var filter: LocationTelemetryProcessor
    private var backgroundActivitySession: CLBackgroundActivitySession?

    private var authorizationContinuations: [CheckedContinuation<Bool, Never>] = []
    private var activeStreamContinuation: AsyncStream<LocationTelemetrySample>.Continuation?
    private var activeSessionID: UUID?

    init(filterConfiguration: LocationFilterConfiguration) {
        self.manager = CLLocationManager()
        self.filter = LocationTelemetryProcessor(configuration: filterConfiguration)
        super.init()

        manager.delegate = self
        configureStandbyLowPowerSettings()
    }

    func requestAuthorization() async -> Bool {
        let currentStatus = manager.authorizationStatus
        switch currentStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                authorizationContinuations.append(continuation)
                if authorizationContinuations.count == 1 {
                    manager.requestWhenInUseAuthorization()
                }
            }
        @unknown default:
            return false
        }
    }

    func startTracking() async throws -> AsyncStream<LocationTelemetrySample> {
        var status = manager.authorizationStatus
        if status == .notDetermined {
            let granted = await requestAuthorization()
            if !granted {
                throw LocationTrackingError.authorizationDenied
            }
            status = manager.authorizationStatus
        }

        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            break
        case .restricted:
            throw LocationTrackingError.authorizationRestricted
        case .denied, .notDetermined:
            throw LocationTrackingError.authorizationDenied
        @unknown default:
            throw LocationTrackingError.authorizationDenied
        }

        stopTrackingInternal()
        configureHighPrecisionCyclingSettings()
        filter.reset()

        let sessionID = UUID()
        activeSessionID = sessionID

        let (stream, continuation) = AsyncStream.makeStream(of: LocationTelemetrySample.self)
        activeStreamContinuation = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopTrackingInternal(ifSessionMatches: sessionID)
            }
        }

        backgroundActivitySession = CLBackgroundActivitySession()
        manager.startUpdatingLocation()
        return stream
    }

    func stopTracking() {
        stopTrackingInternal()
    }

    // MARK: - 配置与生命周期

    private func configureStandbyLowPowerSettings() {
        let standby = ForegroundStandbyLocationPolicy.foregroundRealtime
        manager.desiredAccuracy = standby.desiredAccuracy
        manager.activityType = standby.activityType
        manager.distanceFilter = standby.distanceFilter
        manager.pausesLocationUpdatesAutomatically = standby.pausesLocationUpdatesAutomatically
        manager.showsBackgroundLocationIndicator = standby.showsBackgroundLocationIndicator
        if Self.hasLocationBackgroundMode {
            manager.allowsBackgroundLocationUpdates = standby.allowsBackgroundLocationUpdates
        }
    }

    private func configureHighPrecisionCyclingSettings() {
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .fitness
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        if Self.hasLocationBackgroundMode {
            manager.allowsBackgroundLocationUpdates = true
        }
    }

    private static var hasLocationBackgroundMode: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("location")
    }

    private func stopTrackingInternal(ifSessionMatches expectedID: UUID? = nil) {
        if let expectedID, activeSessionID != expectedID {
            return
        }

        manager.stopUpdatingLocation()
        backgroundActivitySession?.invalidate()
        backgroundActivitySession = nil
        configureStandbyLowPowerSettings()
        activeSessionID = nil

        let continuation = activeStreamContinuation
        activeStreamContinuation = nil
        continuation?.finish()
    }

    // MARK: - 代理回调隔离桥接

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            handleAuthorizationChanged(status)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        let receivedAt = Date()
        let rawSamples = locations.map { location in
            LocationTelemetrySample(
                timestamp: location.timestamp,
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                gpsAltitude: location.altitude,
                horizontalAccuracy: location.horizontalAccuracy,
                verticalAccuracy: location.verticalAccuracy,
                dopplerSpeed: location.speed,
                speedAccuracy: location.speedAccuracy
            )
        }

        MainActor.assumeIsolated {
            handleIncomingSamples(rawSamples, receivedAt: receivedAt)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didFailWithError error: any Error
    ) {
        let clErrorCode = (error as? CLError)?.code
        MainActor.assumeIsolated {
            handleLocationError(clErrorCode)
        }
    }

    // MARK: - 主线程事件处理

    private func handleAuthorizationChanged(_ status: CLAuthorizationStatus) {
        guard status != .notDetermined else { return }

        let granted = (status == .authorizedWhenInUse || status == .authorizedAlways)
        let pending = authorizationContinuations
        authorizationContinuations.removeAll()
        for continuation in pending {
            continuation.resume(returning: granted)
        }

        if !granted, activeStreamContinuation != nil {
            stopTrackingInternal()
        }
    }

    private func handleIncomingSamples(
        _ samples: [LocationTelemetrySample],
        receivedAt: Date
    ) {
        guard let continuation = activeStreamContinuation else { return }

        for sample in samples {
            let result = filter.process(sample, receivedAt: receivedAt)
            if result.accepted {
                continuation.yield(result.sample)
            }
        }
    }

    private func handleLocationError(_ errorCode: CLError.Code?) {
        // locationUnknown 为瞬时信号搜索状态，不终止定位流
        if errorCode == .denied {
            stopTrackingInternal()
        }
    }
}

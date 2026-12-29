//
//  CoreLocationTrackingService.swift
//  VeloPro
//

import CoreLocation
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// 定位服务错误类型。
nonisolated enum LocationTrackingError: Error, Sendable, Equatable {
    case authorizationDenied
    case authorizationRestricted
    case failed(String)
}

/// 骑行追踪期动态定位精度模式（纯值类型 SSOT）：
/// - 仅在前台活跃骑行（未暂停）时启用 `kCLLocationAccuracyBestForNavigation`；
/// - 退后台/锁屏或进入任意暂停态（`.manualPaused` / `.autoPaused`）立即降级为 `kCLLocationAccuracyBest`，
///   保留连续后台记录能力（`allowsBackgroundLocationUpdates = true`）同时大幅降低多小时口袋骑行射频与传感器功耗。
nonisolated enum ActiveLocationAccuracyMode: Sendable, Equatable {
    case foregroundActiveRiding
    case backgroundOrPaused

    var desiredAccuracy: CLLocationAccuracy {
        switch self {
        case .foregroundActiveRiding:
            kCLLocationAccuracyBestForNavigation
        case .backgroundOrPaused:
            kCLLocationAccuracyBest
        }
    }

    static func resolve(isForeground: Bool, isPaused: Bool) -> ActiveLocationAccuracyMode {
        (isForeground && !isPaused) ? .foregroundActiveRiding : .backgroundOrPaused
    }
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

/// 前台待命态实时定位监听器（`@MainActor @Observable`）：
/// - 惰性构造底层 `CLLocationManager`，避免 SwiftUI 视图重建时同步新建丢弃硬件定位器；
/// - 首帧零延迟读取 `CLLocationManager.location` 最近 5 分钟缓存位置；
/// - 前台 `.idle` 时以 `kCLLocationAccuracyBest` + `kCLDistanceFilterNone` 实时推送位置，绝不开启后台会话与气压计；
/// - 退后台或开始骑行时立即调用 `stopUpdatingLocation()` 释放定位硬件；
/// - 通过 `@Observable latestSnapshot` 发布位置更新，彻底避免闭包强捕获 `LiveRideMapView` 导致内存泄漏。
@MainActor
@Observable
final class ForegroundStandbyLocationTracker: NSObject, CLLocationManagerDelegate {
    nonisolated struct Snapshot: Sendable, Equatable {
        let coordinate: CLLocationCoordinate2D
        let horizontalAccuracy: Double
        let timestamp: Date

        static func == (lhs: Snapshot, rhs: Snapshot) -> Bool {
            lhs.coordinate.latitude == rhs.coordinate.latitude
                && lhs.coordinate.longitude == rhs.coordinate.longitude
                && lhs.horizontalAccuracy == rhs.horizontalAccuracy
                && lhs.timestamp == rhs.timestamp
        }
    }

    private(set) var latestSnapshot: Snapshot?

    @ObservationIgnored private var managerStorage: CLLocationManager?
    @ObservationIgnored private let policy: ForegroundStandbyLocationPolicy
    @ObservationIgnored private var isActiveRequested = false
    @ObservationIgnored private(set) var isUpdating = false

    /// 诊断与单测用：确认惰性构造在未触发定位访问前不会分配底层 `CLLocationManager`。
    var hasInitializedLocationManager: Bool {
        managerStorage != nil
    }

    init(policy: ForegroundStandbyLocationPolicy = .foregroundRealtime) {
        self.policy = policy
        super.init()
    }

    private func ensureManager() -> CLLocationManager {
        if let managerStorage {
            return managerStorage
        }
        let created = CLLocationManager()
        created.delegate = self
        managerStorage = created
        applyPolicy(to: created)
        return created
    }

    /// 同步读取系统最近缓存的有效位置（已授权且时间戳在 5 分钟内），供地图首帧 0 延迟秒出真实位置。
    func cachedRecentLocation(now: Date = Date()) -> Snapshot? {
        let manager = ensureManager()
        let status = manager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways,
              let location = manager.location else {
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
        let manager = ensureManager()
        let status = manager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways, !isUpdating else { return }
        applyPolicy(to: manager)
        manager.startUpdatingLocation()
        isUpdating = true
    }

    func stop() {
        isActiveRequested = false
        guard isUpdating else { return }
        managerStorage?.stopUpdatingLocation()
        isUpdating = false
    }

    private func applyPolicy(to manager: CLLocationManager) {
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
                latestSnapshot = cached
            }
            if !isUpdating {
                let manager = ensureManager()
                applyPolicy(to: manager)
                manager.startUpdatingLocation()
                isUpdating = true
            }
        } else if !authorized, isUpdating {
            managerStorage?.stopUpdatingLocation()
            isUpdating = false
        }
    }

    private func handleLocationUpdate(_ snapshot: Snapshot) {
        guard isActiveRequested,
              snapshot.horizontalAccuracy.isFinite,
              snapshot.horizontalAccuracy > 0 else {
            return
        }
        latestSnapshot = snapshot
    }
}

/// 基于 CoreLocation 与 CLBackgroundActivitySession 的高精度定位追踪服务。
/// 最大化利用 iPhone 北斗 + GPS 多星双频融合定位能力，支持后台与锁屏持续记录。
/// 仅负责无状态坐标合法性校验与原始 `LocationTelemetrySample` 转换；全部有状态滤波、卡尔曼平滑、
/// 跳点拦截与暂停恢复重锚由 `CyclingSessionManager` 唯一 `LocationTelemetryProcessor` 统一执行。
actor CoreLocationTrackingService: LocationTrackingServiceProtocol {
    private var driver: CoreLocationDriver?
    private var isTrackingPaused = false
    private var isApplicationInForeground: Bool?

    init() {}

    /// 允许 GPS 时间戳与会话启动墙钟之间的极小系统时钟容差（0.5 秒）。
    /// 早于 `sessionStartDate - 0.5s` 的系统缓存旧定位（如点开始前推车残余速度）一律拦截。
    nonisolated static let startupTimestampToleranceSeconds: TimeInterval = 0.5

    /// 无状态原始定位样本基础合法性校验（仅过滤 NaN/无穷大或越界经纬度）。
    nonisolated static func isValidRawSample(_ sample: LocationTelemetrySample) -> Bool {
        sample.latitude.isFinite
            && sample.longitude.isFinite
            && abs(sample.latitude) <= 90.0
            && abs(sample.longitude) <= 180.0
    }

    /// 校验原始定位样本时间戳是否新鲜（不早于会话起始时刻减去极小系统时钟容差）。
    nonisolated static func isFreshForSession(
        _ sample: LocationTelemetrySample,
        sessionStartDate: Date,
        tolerance: TimeInterval = startupTimestampToleranceSeconds
    ) -> Bool {
        sample.timestamp.timeIntervalSince(sessionStartDate) >= -max(0, tolerance)
    }

    func requestAuthorization() async -> Bool {
        let driver = await ensureDriver()
        return await driver.requestAuthorization()
    }

    func startTracking() async throws -> AsyncStream<LocationTelemetrySample> {
        let driver = await ensureDriver()
        isTrackingPaused = false
        await driver.setTrackingPaused(false)
        if let isForeground = isApplicationInForeground {
            await driver.setApplicationInForeground(isForeground)
        }
        return try await driver.startTracking()
    }

    func stopTracking() async {
        isTrackingPaused = false
        guard let driver else { return }
        await driver.stopTracking()
    }

    func setAuthorizationLossHandler(_ handler: (@Sendable (Bool) -> Void)?) async {
        let driver = await ensureDriver()
        await driver.setAuthorizationLossHandler(handler)
    }

    func setTrackingPaused(_ isPaused: Bool) async {
        isTrackingPaused = isPaused
        guard let driver else { return }
        await driver.setTrackingPaused(isPaused)
    }

    func setApplicationInForeground(_ isForeground: Bool) async {
        isApplicationInForeground = isForeground
        guard let driver else { return }
        await driver.setApplicationInForeground(isForeground)
    }

    private func ensureDriver() async -> CoreLocationDriver {
        if let driver {
            return driver
        }
        let initialForeground = isApplicationInForeground
        let initialPaused = isTrackingPaused
        let created = await MainActor.run {
            let instance = CoreLocationDriver(initialIsForeground: initialForeground)
            instance.setTrackingPaused(initialPaused)
            return instance
        }
        driver = created
        return created
    }
}

/// 主线程隔离的 CLLocationManager 代理驱动，保证 RunLoop 活跃及 Delegate 线程安全。
@MainActor
final class CoreLocationDriver: NSObject, CLLocationManagerDelegate {
    private let manager: CLLocationManager
    private var backgroundActivitySession: CLBackgroundActivitySession?

    private var authorizationContinuations: [CheckedContinuation<Bool, Never>] = []
    private var activeStreamContinuation: AsyncStream<LocationTelemetrySample>.Continuation?
    private var activeSessionID: UUID?
    private var trackingStartDate: Date?
    private var isSuspendedByAuthorizationLoss = false
    private var authorizationLossHandler: (@Sendable (Bool) -> Void)?
    private var isTrackingActive = false
    private var isAppInForeground: Bool
    private var isRidePaused = false
    private(set) var accuracyAssignmentCount = 0
    nonisolated(unsafe) private var lifecycleObserverTokens: [any NSObjectProtocol] = []

    var currentDesiredAccuracy: CLLocationAccuracy {
        manager.desiredAccuracy
    }

    var activeAccuracyMode: ActiveLocationAccuracyMode {
        ActiveLocationAccuracyMode.resolve(isForeground: isAppInForeground, isPaused: isRidePaused)
    }

    func setAuthorizationLossHandler(_ handler: (@Sendable (Bool) -> Void)?) {
        authorizationLossHandler = handler
    }

    init(initialIsForeground: Bool? = nil) {
        self.manager = CLLocationManager()
        #if canImport(UIKit)
        self.isAppInForeground = initialIsForeground ?? (UIApplication.shared.applicationState != .background)
        #else
        self.isAppInForeground = initialIsForeground ?? true
        #endif
        super.init()

        manager.delegate = self
        configureStandbyLowPowerSettings()
    }

    deinit {
        for token in lifecycleObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func setTrackingPaused(_ isPaused: Bool) {
        guard isRidePaused != isPaused else { return }
        isRidePaused = isPaused
        applyDynamicTrackingAccuracyIfNeeded()
    }

    func setApplicationInForeground(_ isForeground: Bool) {
        guard isAppInForeground != isForeground else { return }
        isAppInForeground = isForeground
        applyDynamicTrackingAccuracyIfNeeded()
    }

    /// 测试专用：在不触发系统定位权限弹窗的前提下进入/退出动态精度生命周期（完整复用生产精度与观察者逻辑）。
    func beginTrackingAccuracySessionForTesting(isForeground: Bool, isPaused: Bool = false) {
        isAppInForeground = isForeground
        isRidePaused = isPaused
        isTrackingActive = true
        installLifecycleObserversIfNeeded()
        configureHighPrecisionCyclingSettings()
    }

    func endTrackingAccuracySessionForTesting() {
        isTrackingActive = false
        isRidePaused = false
        removeLifecycleObservers()
        configureStandbyLowPowerSettings()
    }

    var activeLifecycleObserverCountForTesting: Int {
        lifecycleObserverTokens.count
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
        isTrackingActive = true
        isRidePaused = false
        installLifecycleObserversIfNeeded()
        configureHighPrecisionCyclingSettings()

        let sessionID = UUID()
        activeSessionID = sessionID
        trackingStartDate = Date()

        let (stream, continuation) = AsyncStream.makeStream(of: LocationTelemetrySample.self)
        activeStreamContinuation = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopTrackingInternal(ifSessionMatches: sessionID)
            }
        }

        backgroundActivitySession = CLBackgroundActivitySession()
        isSuspendedByAuthorizationLoss = false
        authorizationLossHandler?(false)
        manager.startUpdatingLocation()
        return stream
    }

    func stopTracking() {
        stopTrackingInternal()
    }

    // MARK: - 配置与生命周期

    private func configureStandbyLowPowerSettings() {
        let standby = ForegroundStandbyLocationPolicy.foregroundRealtime
        if manager.desiredAccuracy != standby.desiredAccuracy {
            manager.desiredAccuracy = standby.desiredAccuracy
        }
        manager.activityType = standby.activityType
        manager.distanceFilter = standby.distanceFilter
        manager.pausesLocationUpdatesAutomatically = standby.pausesLocationUpdatesAutomatically
        manager.showsBackgroundLocationIndicator = standby.showsBackgroundLocationIndicator
        if Self.hasLocationBackgroundMode {
            manager.allowsBackgroundLocationUpdates = standby.allowsBackgroundLocationUpdates
        }
    }

    private func configureHighPrecisionCyclingSettings() {
        applyDynamicTrackingAccuracyIfNeeded()
        manager.activityType = .fitness
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        if Self.hasLocationBackgroundMode {
            manager.allowsBackgroundLocationUpdates = true
        }
    }

    private func applyDynamicTrackingAccuracyIfNeeded() {
        guard isTrackingActive else { return }
        let targetAccuracy = activeAccuracyMode.desiredAccuracy
        guard manager.desiredAccuracy != targetAccuracy else { return }
        manager.desiredAccuracy = targetAccuracy
        accuracyAssignmentCount += 1
    }

    private func installLifecycleObserversIfNeeded() {
        guard lifecycleObserverTokens.isEmpty else { return }
        #if canImport(UIKit)
        let center = NotificationCenter.default
        let bgToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setApplicationInForeground(false)
            }
        }
        let fgToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setApplicationInForeground(true)
            }
        }
        lifecycleObserverTokens = [bgToken, fgToken]
        #endif
    }

    private func removeLifecycleObservers() {
        guard !lifecycleObserverTokens.isEmpty else { return }
        for token in lifecycleObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        lifecycleObserverTokens.removeAll()
    }

    private static var hasLocationBackgroundMode: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("location")
    }

    private func stopTrackingInternal(ifSessionMatches expectedID: UUID? = nil) {
        if let expectedID, activeSessionID != expectedID {
            return
        }

        isTrackingActive = false
        isRidePaused = false
        removeLifecycleObservers()
        manager.stopUpdatingLocation()
        backgroundActivitySession?.invalidate()
        backgroundActivitySession = nil
        configureStandbyLowPowerSettings()
        activeSessionID = nil
        trackingStartDate = nil
        isSuspendedByAuthorizationLoss = false

        let continuation = activeStreamContinuation
        activeStreamContinuation = nil
        continuation?.finish()
    }

    // MARK: - 代理回调安全异步派发（杜绝非主线程回调触发 MainActor.assumeIsolated 崩溃）

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            self?.handleAuthorizationChanged(status)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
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

        Task { @MainActor [weak self] in
            self?.handleIncomingSamples(rawSamples)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didFailWithError error: any Error
    ) {
        let clErrorCode = (error as? CLError)?.code
        Task { @MainActor [weak self] in
            self?.handleLocationError(clErrorCode)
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

        if activeStreamContinuation != nil {
            if !granted {
                // 骑行途中权限被临时撤销或系统瞬态拒权：保持定位流存活并显式上报状态，待用户恢复权限后自动无感重启采集
                if !isSuspendedByAuthorizationLoss {
                    isSuspendedByAuthorizationLoss = true
                    manager.stopUpdatingLocation()
                    authorizationLossHandler?(true)
                }
            } else if isSuspendedByAuthorizationLoss {
                isSuspendedByAuthorizationLoss = false
                configureHighPrecisionCyclingSettings()
                if backgroundActivitySession == nil {
                    backgroundActivitySession = CLBackgroundActivitySession()
                }
                manager.startUpdatingLocation()
                authorizationLossHandler?(false)
            }
        }
    }

    private func handleIncomingSamples(
        _ samples: [LocationTelemetrySample]
    ) {
        guard let continuation = activeStreamContinuation else { return }

        for sample in samples where CoreLocationTrackingService.isValidRawSample(sample) {
            if let startDate = trackingStartDate,
               !CoreLocationTrackingService.isFreshForSession(sample, sessionStartDate: startDate) {
                continue
            }
            continuation.yield(sample)
        }
    }

    private func handleLocationError(_ errorCode: CLError.Code?) {
        // locationUnknown 为瞬时信号搜索状态；.denied 仅挂起定位更新并保持流存活，避免中途永久杀死定位消费循环
        if errorCode == .denied, activeStreamContinuation != nil {
            if !isSuspendedByAuthorizationLoss {
                isSuspendedByAuthorizationLoss = true
                manager.stopUpdatingLocation()
                authorizationLossHandler?(true)
            }
        }
    }
}

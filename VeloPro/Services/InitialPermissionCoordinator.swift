//
//  InitialPermissionCoordinator.swift
//  VeloPro
//

import CoreLocation
import CoreMotion
import Foundation
import HealthKit
import Observation
import Synchronization
import UIKit

/// 首次启动“零额外界面”串行权限协调器：
/// 按 定位 -> 运动与健身（气压计）-> Apple 健康 的顺序严格串行请求，
/// 避免多个系统弹窗互相覆盖；仅当三步均正常推进后标记完成，不因缺失 entitlement 阻塞启动或永久锁死重试。
@MainActor
@Observable
final class InitialPermissionCoordinator {
    static let shared = InitialPermissionCoordinator()
    static let completedUserDefaultsKey = "hasCompletedInitialPermissionFlow"

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let requestLocationPermission: @MainActor () async -> Void
    @ObservationIgnored private let requestMotionPermission: @MainActor () async -> Void
    @ObservationIgnored private let requestHealthKitPermission: @MainActor () async -> Bool
    @ObservationIgnored private var isRunning = false

    /// 权限串行流程每次结束时递增，供待命定位/地图安全恢复。
    private(set) var flowCompletionToken: Int = 0

    init(
        userDefaults: UserDefaults = .standard,
        requestLocationPermission: (@MainActor () async -> Void)? = nil,
        requestMotionPermission: (@MainActor () async -> Void)? = nil,
        requestHealthKitPermission: (@MainActor () async -> Void)? = nil
    ) {
        self.userDefaults = userDefaults
        self.requestLocationPermission = requestLocationPermission ?? {
            await Self.performLocationAuthorizationRequest()
        }
        self.requestMotionPermission = requestMotionPermission ?? {
            await Self.performMotionAuthorizationRequest()
        }
        if let customHealthKit = requestHealthKitPermission {
            self.requestHealthKitPermission = {
                await customHealthKit()
                return true
            }
        } else {
            self.requestHealthKitPermission = {
                await Self.performHealthKitAuthorizationRequest()
            }
        }
    }

    var hasCompletedFlow: Bool {
        userDefaults.bool(forKey: Self.completedUserDefaultsKey)
    }

    /// 供待命地图判断当前是否应暂缓定位启动，避免与首次串行定位弹窗竞争。
    var shouldDeferStandbyLocation: Bool {
        guard !hasCompletedFlow else { return false }
        return CLLocationManager().authorizationStatus == .notDetermined
    }

    /// 若尚未完成过首次权限流程，则按序串行请求全部权限，完成后按实际完成情况标记状态并执行回调。
    /// - Returns: 本次是否实际执行了首次权限流程（已执行过或正在执行中则返回 `false`）。
    @discardableResult
    func runIfNeeded(onCompleted: (@MainActor () async -> Void)? = nil) async -> Bool {
        guard !hasCompletedFlow, !isRunning else {
            return false
        }

        isRunning = true
        defer {
            isRunning = false
            flowCompletionToken &+= 1
        }

        await requestLocationPermission()
        await requestMotionPermission()
        let healthKitResolved = await requestHealthKitPermission()

        if healthKitResolved {
            userDefaults.set(true, forKey: Self.completedUserDefaultsKey)
        }
        await onCompleted?()
        return true
    }

    // MARK: - 系统权限串行请求实现

    private static func performLocationAuthorizationRequest() async {
        let requester = LocationAuthorizationRequester()
        await requester.requestWhenInUseIfNotDetermined()
    }

    private static func performMotionAuthorizationRequest() async {
        guard CMAltimeter.isRelativeAltitudeAvailable(),
              CMAltimeter.authorizationStatus() == .notDetermined else {
            return
        }

        let altimeter = CMAltimeter()
        let queue = OperationQueue()
        queue.name = "com.aaron.VeloPro.initial-motion-auth"
        queue.maxConcurrentOperationCount = 1

        let resumedState = Mutex(false)
        var activeObserver: NSObjectProtocol?

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finishOnce: @Sendable () -> Void = {
                let shouldResume = resumedState.withLock { alreadyResumed -> Bool in
                    if alreadyResumed { return false }
                    alreadyResumed = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            // 监听系统权限弹窗关闭后应用回到前台，避免 3 秒提前超时抢跑吞掉后续 HealthKit 弹窗
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                if CMAltimeter.authorizationStatus() != .notDetermined {
                    finishOnce()
                }
            }

            altimeter.startRelativeAltitudeUpdates(to: queue) { _, _ in
                if CMAltimeter.authorizationStatus() != .notDetermined {
                    finishOnce()
                }
            }

            // 仅作极端兜底（60 秒），绝不在系统弹窗挂起时提前抢跑
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(60))
                if UIApplication.shared.applicationState == .active
                    || CMAltimeter.authorizationStatus() != .notDetermined {
                    finishOnce()
                }
            }
        }

        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
        altimeter.stopRelativeAltitudeUpdates()
        queue.cancelAllOperations()
    }

    private static func performHealthKitAuthorizationRequest() async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else {
            return true
        }
        // 若前序系统弹窗动画刚结束，等待主窗口回到活跃态后再拉起 HealthKit 授权页
        if UIApplication.shared.applicationState != .active {
            await waitForApplicationActive(maxWaitSeconds: 2.0)
        }
        let outcome = await HealthKitWorkoutService.shared.requestAuthorizationOutcome()
        switch outcome {
        case .authorized, .deniedOrNeedsSettings, .unavailable:
            return true
        case .missingEntitlement, .failed:
            return false
        }
    }

    private static func waitForApplicationActive(maxWaitSeconds: TimeInterval) async {
        guard UIApplication.shared.applicationState != .active else { return }
        let resumedState = Mutex(false)
        var observer: NSObjectProtocol?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finishOnce: @Sendable () -> Void = {
                let shouldResume = resumedState.withLock { alreadyResumed -> Bool in
                    if alreadyResumed { return false }
                    alreadyResumed = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }
            observer = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                finishOnce()
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(maxWaitSeconds))
                finishOnce()
            }
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// 主线程隔离的 `CLLocationManager` 一次性授权等待桥接器。
@MainActor
private final class LocationAuthorizationRequester: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<Void, Never>?

    override init() {
        super.init()
        manager.delegate = self
    }

    func requestWhenInUseIfNotDetermined() async {
        guard manager.authorizationStatus == .notDetermined else {
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            manager.requestWhenInUseAuthorization()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            self?.handleAuthorizationChange(status)
        }
    }

    private func handleAuthorizationChange(_ status: CLAuthorizationStatus) {
        guard status != .notDetermined, let pending = continuation else {
            return
        }
        continuation = nil
        pending.resume()
    }
}

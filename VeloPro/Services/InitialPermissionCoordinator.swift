//
//  InitialPermissionCoordinator.swift
//  VeloPro
//

import CoreLocation
import CoreMotion
import Foundation
import HealthKit
import Synchronization

/// 首次启动“零额外界面”串行权限协调器：
/// 按 定位 -> 运动与健身（气压计）-> Apple 健康 的顺序严格串行请求，
/// 避免多个系统弹窗互相覆盖，仅在首次安装时执行一次。
@MainActor
final class InitialPermissionCoordinator {
    static let shared = InitialPermissionCoordinator()
    static let completedUserDefaultsKey = "hasCompletedInitialPermissionFlow"

    private let userDefaults: UserDefaults
    private let requestLocationPermission: @MainActor () async -> Void
    private let requestMotionPermission: @MainActor () async -> Void
    private let requestHealthKitPermission: @MainActor () async -> Void
    private var isRunning = false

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
        self.requestHealthKitPermission = requestHealthKitPermission ?? {
            await Self.performHealthKitAuthorizationRequest()
        }
    }

    var hasCompletedFlow: Bool {
        userDefaults.bool(forKey: Self.completedUserDefaultsKey)
    }

    /// 若尚未完成过首次权限流程，则按序串行请求全部权限，完成后标记状态并执行回调。
    /// - Returns: 本次是否实际执行了首次权限流程（已执行过或正在执行中则返回 `false`）。
    @discardableResult
    func runIfNeeded(onCompleted: (@MainActor () async -> Void)? = nil) async -> Bool {
        guard !hasCompletedFlow, !isRunning else {
            return false
        }

        isRunning = true
        defer { isRunning = false }

        await requestLocationPermission()
        await requestMotionPermission()
        await requestHealthKitPermission()

        userDefaults.set(true, forKey: Self.completedUserDefaultsKey)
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

            altimeter.startRelativeAltitudeUpdates(to: queue) { _, _ in
                finishOnce()
            }

            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                finishOnce()
            }
        }

        altimeter.stopRelativeAltitudeUpdates()
        queue.cancelAllOperations()
    }

    private static func performHealthKitAuthorizationRequest() async {
        guard HKHealthStore.isHealthDataAvailable() else {
            return
        }
        _ = try? await HealthKitWorkoutService.shared.requestAuthorization()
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

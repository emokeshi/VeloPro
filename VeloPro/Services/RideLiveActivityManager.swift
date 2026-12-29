//
//  RideLiveActivityManager.swift
//  VeloPro
//

import ActivityKit
import Foundation

/// 骑行锁屏实时活动（Live Activity）服务协议边界。
nonisolated protocol RideLiveActivityServiceProtocol: Sendable {
    /// 开始骑行时启动锁屏实时活动（`referenceDate` 为当前真实时刻，避免崩溃热恢复用历史 `startDate` 导致 `staleDate` 立即过期）。
    func start(
        rideID: UUID,
        startDate: Date,
        referenceDate: Date,
        initialState: RideActivityAttributes.ContentState
    ) async

    /// 兼容旧签名的默认入口（以 `startDate` 作为参考时刻）。
    func start(
        rideID: UUID,
        startDate: Date,
        initialState: RideActivityAttributes.ContentState
    ) async

    /// 骑行中推送实时状态更新（前台 6 秒 / 后台 18 秒节流，状态切换即时穿透）。
    func update(
        state: RideActivityAttributes.ContentState,
        timestamp: Date,
        force: Bool
    ) async

    /// 切换前后台节流模式（后台/锁屏放松至 18 秒以降低跨进程 IPC 唤醒，状态切换仍即时穿透）。
    func setBackgroundMode(_ isBackgrounded: Bool) async

    /// 结束或舍弃骑行时立即终止并清除锁屏卡片（`.immediate`）。
    func end(finalState: RideActivityAttributes.ContentState?) async
}

extension RideLiveActivityServiceProtocol {
    func start(
        rideID: UUID,
        startDate: Date,
        referenceDate: Date,
        initialState: RideActivityAttributes.ContentState
    ) async {
        await start(rideID: rideID, startDate: startDate, initialState: initialState)
    }

    func setBackgroundMode(_ isBackgrounded: Bool) async {}
}

/// 底层 ActivityKit 传输抽象（默认使用系统 `Activity<RideActivityAttributes>`，便于单元测试验证节流、staleDate、Coalescing 与清理）。
nonisolated protocol RideLiveActivityTransportProtocol: Sendable {
    var areActivitiesEnabled: Bool { get }
    func requestActivity(
        attributes: RideActivityAttributes,
        initialState: RideActivityAttributes.ContentState,
        staleDate: Date?
    ) async -> String?
    /// 返回 `false` 表示该活动已被用户手动划掉或系统终止，管理器应清空活跃 ID 停止继续发送 IPC。
    func updateActivity(
        id: String,
        state: RideActivityAttributes.ContentState,
        staleDate: Date?
    ) async -> Bool
    func endActivity(
        id: String,
        finalState: RideActivityAttributes.ContentState?
    ) async
    func endAllActivities(
        finalState: RideActivityAttributes.ContentState?
    ) async
}

/// 基于系统 `ActivityKit` 的实时活动传输实现。
nonisolated struct SystemRideLiveActivityTransport: RideLiveActivityTransportProtocol {
    var areActivitiesEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func requestActivity(
        attributes: RideActivityAttributes,
        initialState: RideActivityAttributes.ContentState,
        staleDate: Date?
    ) async -> String? {
        guard areActivitiesEnabled else { return nil }
        let content = ActivityContent(state: initialState, staleDate: staleDate)
        do {
            let activity = try Activity<RideActivityAttributes>.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            return activity.id
        } catch {
            // 设备不支持、系统限制或权限关闭时优雅降级，不阻塞骑行记录
            return nil
        }
    }

    func updateActivity(
        id: String,
        state: RideActivityAttributes.ContentState,
        staleDate: Date?
    ) async -> Bool {
        guard let activity = Activity<RideActivityAttributes>.activities.first(where: { $0.id == id }),
              activity.activityState == .active else {
            return false
        }
        let content = ActivityContent(state: state, staleDate: staleDate)
        await activity.update(content)
        return true
    }

    func endActivity(
        id: String,
        finalState: RideActivityAttributes.ContentState?
    ) async {
        guard let activity = Activity<RideActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        let content = finalState.map { ActivityContent(state: $0, staleDate: nil) }
        await activity.end(content, dismissalPolicy: .immediate)
    }

    func endAllActivities(
        finalState: RideActivityAttributes.ContentState?
    ) async {
        let content = finalState.map { ActivityContent(state: $0, staleDate: nil) }
        for activity in Activity<RideActivityAttributes>.activities {
            await activity.end(content, dismissalPolicy: .immediate)
        }
    }
}

/// 骑行锁屏实时活动生命周期、单槽 Coalescing、渲染字段去重、节流与 `staleDate` 管理器。
actor RideLiveActivityManager: RideLiveActivityServiceProtocol {
    static let defaultThrottleInterval: TimeInterval = 6.0
    static let backgroundThrottleInterval: TimeInterval = 18.0
    static let activeStaleWindowSeconds: TimeInterval = 120.0
    static let pausedStaleWindowSeconds: TimeInterval = 600.0
    /// 距离 `staleDate` 剩余 TTL 低于该比例（30%）时，绕过视觉去重强制发送续期心跳，防止锁屏卡片变暗过期。
    static let staleRenewalRemainingFraction: Double = 0.30

    private struct PendingUpdate {
        var state: RideActivityAttributes.ContentState
        var timestamp: Date
        var force: Bool
    }

    private let transport: any RideLiveActivityTransportProtocol
    private let throttleInterval: TimeInterval
    private let backgroundThrottleInterval: TimeInterval
    private var isBackgrounded: Bool = false

    private var activeActivityID: String?
    private var lastPublishedState: RideActivityAttributes.ContentState?
    private var lastUpdateTimestamp: Date?
    private var lastPublishedStaleDate: Date?
    private var pendingUpdate: PendingUpdate?
    private var isUpdatingTransport: Bool = false
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        transport: any RideLiveActivityTransportProtocol = SystemRideLiveActivityTransport(),
        throttleInterval: TimeInterval = RideLiveActivityManager.defaultThrottleInterval,
        backgroundThrottleInterval: TimeInterval = RideLiveActivityManager.backgroundThrottleInterval
    ) {
        self.transport = transport
        self.throttleInterval = max(0, throttleInterval)
        self.backgroundThrottleInterval = max(self.throttleInterval, backgroundThrottleInterval)
    }

    private var activeThrottleInterval: TimeInterval {
        isBackgrounded ? backgroundThrottleInterval : throttleInterval
    }

    func setBackgroundMode(_ isBackgrounded: Bool) {
        self.isBackgrounded = isBackgrounded
    }

    nonisolated static func staleDate(
        for state: RideActivityAttributes.ContentState,
        at timestamp: Date
    ) -> Date {
        let window = state.status.isPaused ? pausedStaleWindowSeconds : activeStaleWindowSeconds
        return timestamp.addingTimeInterval(window)
    }

    func start(
        rideID: UUID,
        startDate: Date,
        initialState: RideActivityAttributes.ContentState
    ) async {
        await start(
            rideID: rideID,
            startDate: startDate,
            referenceDate: startDate,
            initialState: initialState
        )
    }

    func start(
        rideID: UUID,
        startDate: Date,
        referenceDate: Date,
        initialState: RideActivityAttributes.ContentState
    ) async {
        pendingUpdate = nil
        await waitForInFlightTransportIfNeeded()

        // 先清理任何可能残留的旧卡片，避免锁屏出现重复或僵尸活动
        await transport.endAllActivities(finalState: nil)
        activeActivityID = nil
        lastPublishedState = nil
        lastUpdateTimestamp = nil
        lastPublishedStaleDate = nil

        guard transport.areActivitiesEnabled else { return }

        let attributes = RideActivityAttributes(rideID: rideID, startDate: startDate)
        let effectiveReferenceDate = max(startDate, referenceDate)
        let stale = Self.staleDate(for: initialState, at: effectiveReferenceDate)
        guard let activityID = await transport.requestActivity(
            attributes: attributes,
            initialState: initialState,
            staleDate: stale
        ) else {
            return
        }

        activeActivityID = activityID
        lastPublishedState = initialState
        lastUpdateTimestamp = effectiveReferenceDate
        lastPublishedStaleDate = stale
    }

    func update(
        state: RideActivityAttributes.ContentState,
        timestamp: Date,
        force: Bool
    ) async {
        guard activeActivityID != nil else { return }

        // 单槽 Coalescing：若上一次 activity.update 尚未返回，新状态直接覆盖单槽，绝不堆积挂起任务链
        if isUpdatingTransport {
            let mergedForce = (pendingUpdate?.force ?? false) || force
            pendingUpdate = PendingUpdate(state: state, timestamp: timestamp, force: mergedForce)
            return
        }

        pendingUpdate = PendingUpdate(state: state, timestamp: timestamp, force: force)
        await drainPendingUpdates()
    }

    func end(finalState: RideActivityAttributes.ContentState?) async {
        // 立刻丢弃未发送的排队更新，防止 finishRide/discardRide 被历史更新拖慢
        pendingUpdate = nil
        await waitForInFlightTransportIfNeeded()

        if let activityID = activeActivityID {
            await transport.endActivity(id: activityID, finalState: finalState)
        }
        // 兜底清除所有同类活动，确保绝不留下僵尸卡片
        await transport.endAllActivities(finalState: finalState)

        activeActivityID = nil
        lastPublishedState = nil
        lastUpdateTimestamp = nil
        lastPublishedStaleDate = nil
    }

    private func drainPendingUpdates() async {
        guard !isUpdatingTransport else { return }
        isUpdatingTransport = true
        defer {
            isUpdatingTransport = false
            let waiters = drainWaiters
            drainWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        while let next = pendingUpdate {
            pendingUpdate = nil
            guard let activityID = activeActivityID else { break }

            let statusChanged = lastPublishedState?.status != next.state.status
            let staleWindow = next.state.status.isPaused ? Self.pausedStaleWindowSeconds : Self.activeStaleWindowSeconds
            let needsStaleRenewal: Bool = {
                guard let staleDate = lastPublishedStaleDate else { return false }
                let remaining = staleDate.timeIntervalSince(next.timestamp)
                return remaining <= staleWindow * Self.staleRenewalRemainingFraction
            }()
            let elapsedSinceLastUpdate = lastUpdateTimestamp.map {
                next.timestamp.timeIntervalSince($0)
            } ?? .greatestFiniteMagnitude
            let intervalReached = elapsedSinceLastUpdate >= activeThrottleInterval

            guard next.force || statusChanged || needsStaleRenewal || intervalReached else {
                continue
            }

            if !next.force, !statusChanged, !needsStaleRenewal,
               let lastPublishedState,
               !next.state.hasVisibleChange(comparedTo: lastPublishedState) {
                continue
            }

            let stale = Self.staleDate(for: next.state, at: next.timestamp)
            lastPublishedState = next.state
            lastUpdateTimestamp = next.timestamp
            lastPublishedStaleDate = stale

            let stillActive = await transport.updateActivity(
                id: activityID,
                state: next.state,
                staleDate: stale
            )
            if !stillActive {
                // 活动已被用户手动划掉或系统终止，清空 ID 并停止继续发送 IPC
                activeActivityID = nil
                lastPublishedState = nil
                lastUpdateTimestamp = nil
                lastPublishedStaleDate = nil
                pendingUpdate = nil
                break
            }
        }
    }

    private func waitForInFlightTransportIfNeeded() async {
        guard isUpdatingTransport else { return }
        await withCheckedContinuation { continuation in
            drainWaiters.append(continuation)
        }
    }
}

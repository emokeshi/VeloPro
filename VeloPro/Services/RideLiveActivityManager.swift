//
//  RideLiveActivityManager.swift
//  VeloPro
//

import ActivityKit
import Foundation

/// 骑行锁屏实时活动（Live Activity）服务协议边界。
nonisolated protocol RideLiveActivityServiceProtocol: Sendable {
    /// 开始骑行时启动锁屏实时活动。
    func start(
        rideID: UUID,
        startDate: Date,
        initialState: RideActivityAttributes.ContentState
    ) async

    /// 骑行中推送实时状态更新（受 2 秒节流与状态切换即时穿透控制）。
    func update(
        state: RideActivityAttributes.ContentState,
        timestamp: Date,
        force: Bool
    ) async

    /// 结束或舍弃骑行时立即终止并清除锁屏卡片（`.immediate`）。
    func end(finalState: RideActivityAttributes.ContentState?) async
}

/// 底层 ActivityKit 传输抽象（默认使用系统 `Activity<RideActivityAttributes>`，便于单元测试验证节流与清理）。
nonisolated protocol RideLiveActivityTransportProtocol: Sendable {
    var areActivitiesEnabled: Bool { get }
    func requestActivity(
        attributes: RideActivityAttributes,
        initialState: RideActivityAttributes.ContentState
    ) async -> String?
    func updateActivity(
        id: String,
        state: RideActivityAttributes.ContentState
    ) async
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
        initialState: RideActivityAttributes.ContentState
    ) async -> String? {
        guard areActivitiesEnabled else { return nil }
        let content = ActivityContent(state: initialState, staleDate: nil)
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
        state: RideActivityAttributes.ContentState
    ) async {
        guard let activity = Activity<RideActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        let content = ActivityContent(state: state, staleDate: nil)
        await activity.update(content)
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

/// 骑行锁屏实时活动生命周期与 2 秒节流管理器。
actor RideLiveActivityManager: RideLiveActivityServiceProtocol {
    private let transport: any RideLiveActivityTransportProtocol
    private let throttleInterval: TimeInterval

    private var activeActivityID: String?
    private var lastPublishedState: RideActivityAttributes.ContentState?
    private var lastUpdateTimestamp: Date?

    init(
        transport: any RideLiveActivityTransportProtocol = SystemRideLiveActivityTransport(),
        throttleInterval: TimeInterval = 2.0
    ) {
        self.transport = transport
        self.throttleInterval = max(0, throttleInterval)
    }

    func start(
        rideID: UUID,
        startDate: Date,
        initialState: RideActivityAttributes.ContentState
    ) async {
        // 先清理任何可能残留的旧卡片，避免锁屏出现重复或僵尸活动
        await transport.endAllActivities(finalState: nil)
        activeActivityID = nil
        lastPublishedState = nil
        lastUpdateTimestamp = nil

        guard transport.areActivitiesEnabled else { return }

        let attributes = RideActivityAttributes(rideID: rideID, startDate: startDate)
        guard let activityID = await transport.requestActivity(
            attributes: attributes,
            initialState: initialState
        ) else {
            return
        }

        activeActivityID = activityID
        lastPublishedState = initialState
        lastUpdateTimestamp = startDate
    }

    func update(
        state: RideActivityAttributes.ContentState,
        timestamp: Date,
        force: Bool
    ) async {
        guard let activityID = activeActivityID else { return }

        let statusChanged = lastPublishedState?.status != state.status
        let elapsedSinceLastUpdate = lastUpdateTimestamp.map {
            timestamp.timeIntervalSince($0)
        } ?? .greatestFiniteMagnitude
        let intervalReached = elapsedSinceLastUpdate >= throttleInterval

        guard force || statusChanged || intervalReached else {
            return
        }

        if !force, !statusChanged, lastPublishedState == state {
            return
        }

        lastPublishedState = state
        lastUpdateTimestamp = timestamp
        await transport.updateActivity(id: activityID, state: state)
    }

    func end(finalState: RideActivityAttributes.ContentState?) async {
        if let activityID = activeActivityID {
            await transport.endActivity(id: activityID, finalState: finalState)
        }
        // 兜底清除所有同类活动，确保绝不留下僵尸卡片
        await transport.endAllActivities(finalState: finalState)

        activeActivityID = nil
        lastPublishedState = nil
        lastUpdateTimestamp = nil
    }
}

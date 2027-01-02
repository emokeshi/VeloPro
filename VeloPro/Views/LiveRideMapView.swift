//
//  LiveRideMapView.swift
//  VeloPro
//

import CoreLocation
import Foundation
import MapKit
import Observation
import SwiftUI
import UIKit

#if canImport(MAMapKit)
@preconcurrency import MAMapKit
#endif

/// 轻量指南针朝向监听器（`@MainActor @Observable`）：
/// - 基于 `CLLocationManager.startUpdatingHeading()`，设置 `headingFilter = 2` 度；
/// - 优先使用真北航向（`trueHeading >= 0`），未校准真北时回退磁北航向；
/// - 模拟器或无磁力计设备下 `headingDegrees` 保持 `nil`，不显示朝向扇形；
/// - 提供非 `@Observable` 的直接监听通道（`addHeadingListener`）与 `latestHeadingDegrees` 只读访问，
///   供高德 3D 地图 `Coordinator` 直接驱动 UIKit 雷达图层旋转，彻底绕开 SwiftUI `body` 重建与 `updateUIView` 穿透；
/// - 地图视图消失时调用 `stop()` 主动停止磁力计以省电。
@MainActor
@Observable
final class CompassHeadingTracker: NSObject, CLLocationManagerDelegate {
    private(set) var headingDegrees: Double?

    @ObservationIgnored private var locationManagerStorage: CLLocationManager?
    @ObservationIgnored private var isUpdating = false
    @ObservationIgnored private var latestHeadingStorage: Double?
    @ObservationIgnored private var headingListeners: [UUID: @MainActor (Double?) -> Void] = [:]

    /// 诊断与单测用：确认惰性构造在未调用 `start()` 前不会提前分配 `CLLocationManager`。
    var hasInitializedLocationManager: Bool {
        locationManagerStorage != nil
    }

    /// 非观察型最新航向角读取（不会建立 SwiftUI Observation 依赖）。
    var latestHeadingDegrees: Double? {
        latestHeadingStorage
    }

    override init() {
        super.init()
    }

    private func ensureLocationManager() -> CLLocationManager {
        if let locationManagerStorage {
            return locationManagerStorage
        }
        let manager = CLLocationManager()
        manager.delegate = self
        manager.headingFilter = 2
        locationManagerStorage = manager
        return manager
    }

    @discardableResult
    func addHeadingListener(_ listener: @escaping @MainActor (Double?) -> Void) -> UUID {
        let token = UUID()
        headingListeners[token] = listener
        return token
    }

    func removeHeadingListener(_ token: UUID) {
        headingListeners.removeValue(forKey: token)
    }

    func publishHeading(_ rawHeading: Double?) {
        let normalized: Double? = if let rawHeading, rawHeading.isFinite {
            rawHeading
        } else {
            nil
        }
        latestHeadingStorage = normalized
        if headingDegrees != normalized {
            headingDegrees = normalized
        }
        for listener in headingListeners.values {
            listener(normalized)
        }
    }

    func start() {
        guard !isUpdating else { return }
        guard CLLocationManager.headingAvailable() else {
            publishHeading(nil)
            return
        }
        let locationManager = ensureLocationManager()
        locationManager.headingFilter = 2
        locationManager.startUpdatingHeading()
        if let latest = locationManager.heading, latest.headingAccuracy >= 0 {
            let resolved = latest.trueHeading >= 0 ? latest.trueHeading : latest.magneticHeading
            if resolved.isFinite {
                publishHeading(resolved)
            }
        }
        isUpdating = true
    }

    func stop() {
        guard isUpdating else { return }
        locationManagerStorage?.stopUpdatingHeading()
        isUpdating = false
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let accuracy = newHeading.headingAccuracy
        let trueHeading = newHeading.trueHeading
        let magneticHeading = newHeading.magneticHeading

        guard accuracy >= 0 else { return }
        let resolved = trueHeading >= 0 ? trueHeading : magneticHeading
        guard resolved.isFinite else { return }

        Task { @MainActor [weak self] in
            self?.publishHeading(resolved)
        }
    }

    nonisolated func locationManagerShouldDisplayHeadingCalibration(_ manager: CLLocationManager) -> Bool {
        false
    }

    /// 计算最短角路径的连续旋转角，消除 `359° <-> 0°` 越界时的反转抖动。
    nonisolated static func nextContinuousAngle(
        from previous: Double?,
        target rawTarget: Double
    ) -> Double {
        guard rawTarget.isFinite else {
            return previous ?? 0
        }
        guard let previous, previous.isFinite else {
            let normalized = rawTarget.truncatingRemainder(dividingBy: 360.0)
            return normalized < 0 ? normalized + 360.0 : normalized
        }
        var delta = (rawTarget - previous).truncatingRemainder(dividingBy: 360.0)
        if delta > 180.0 {
            delta -= 360.0
        } else if delta < -180.0 {
            delta += 360.0
        }
        return previous + delta
    }
}

#if !canImport(MAMapKit)
/// 指向正上方（-90°）的雷达朝向扇形几何形状（默认张角 65°，模拟器回退视图专用）。
private nonisolated struct RadarHeadingConeShape: Shape {
    let spreadDegrees: Double

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.5
        let halfSpread = spreadDegrees * 0.5

        var path = Path()
        path.move(to: center)
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-90.0 - halfSpread),
            endAngle: .degrees(-90.0 + halfSpread),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// 地图用户位置标记（模拟器回退视图专用，Apple Maps 经典蓝 + 65° 雷达光束）。
private struct UserLocationRadarMarker: View {
    let relativeHeadingDegrees: Double?

    private static let beamRadius: CGFloat = 46
    private static let beamSpreadDegrees: Double = 65

    var body: some View {
        ZStack {
            if let heading = relativeHeadingDegrees {
                RadarHeadingConeShape(spreadDegrees: Self.beamSpreadDegrees)
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(color: VeloPalette.mapRouteBlue.opacity(0.54), location: 0.0),
                                .init(color: VeloPalette.mapRouteBlue.opacity(0.28), location: 0.48),
                                .init(color: VeloPalette.mapRouteBlue.opacity(0.0), location: 1.0),
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: Self.beamRadius
                        )
                    )
                    .frame(width: Self.beamRadius * 2, height: Self.beamRadius * 2)
                    .rotationEffect(.degrees(heading))
                    .animation(.linear(duration: 0.12), value: heading)
            }

            Circle()
                .fill(Color.white)
                .frame(width: 18, height: 18)
                .shadow(color: Color.black.opacity(0.22), radius: 4, x: 0, y: 1.5)
                .overlay {
                    Circle()
                        .fill(VeloPalette.mapRouteBlue)
                        .frame(width: 12, height: 12)
                }
        }
        .frame(width: Self.beamRadius * 2, height: Self.beamRadius * 2)
        .allowsHitTesting(false)
    }
}

/// 模拟器分支地图相机航向微模型（仅由雷达子视图观测 `cameraHeadingDegrees`，`lastCamera` 非观察存储，避免污染外层 `LiveRideMapView`）。
@MainActor
@Observable
private final class SimulatorMapCameraHeadingModel {
    var cameraHeadingDegrees: Double = 0
    @ObservationIgnored var lastCamera: MapCamera?
}

/// 模拟器分支最小朝向观测子视图：将 10–30Hz 罗盘与相机航向刷新严格收敛在用户蓝点标注叶节点内。
private struct ObservingUserLocationRadarMarker: View {
    let headingTracker: CompassHeadingTracker
    let cameraHeadingModel: SimulatorMapCameraHeadingModel

    @State private var continuousRelativeHeading: Double?

    var body: some View {
        let userHeading = headingTracker.headingDegrees
        let cameraHeading = cameraHeadingModel.cameraHeadingDegrees

        UserLocationRadarMarker(relativeHeadingDegrees: continuousRelativeHeading)
            .onChange(of: userHeading, initial: true) { _, newHeading in
                updateRelativeHeading(userHeading: newHeading, cameraHeading: cameraHeading)
            }
            .onChange(of: cameraHeading) { _, newCameraHeading in
                updateRelativeHeading(userHeading: userHeading, cameraHeading: newCameraHeading)
            }
    }

    private func updateRelativeHeading(userHeading: Double?, cameraHeading: Double) {
        guard let userHeading else {
            continuousRelativeHeading = nil
            return
        }
        let rawRelative = userHeading - cameraHeading
        continuousRelativeHeading = CompassHeadingTracker.nextContinuousAngle(
            from: continuousRelativeHeading,
            target: rawRelative
        )
    }
}
#endif

/// 实时地图增量坐标缓存与局部平滑管道（纯逻辑，支持单元测试）。
/// - 常规增量追加时仅对新增末端点执行中国大陆 `WGS-84 → GCJ-02` 纠偏与局部 3 点平滑；
/// - 长时间锁屏回前台面对海量积压轨迹（如 4 小时 14,400 点）时，先在 WGS-84 源数组上等距抽稀至渲染预算内再执行 `WGS-84 → GCJ-02` 纠偏，
///   严格保留精确起终点且不触碰全精度骑行落盘轨迹，彻底消除解锁主线程卡顿。
nonisolated struct IncrementalDisplayRouteBuffer: Sendable {
    let maxRenderedPoints: Int
    private let coordinateConverter: @Sendable (CLLocationCoordinate2D) -> CLLocationCoordinate2D
    private(set) var processedSourceCount: Int = 0
    private(set) var rawDisplayCoordinates: [CLLocationCoordinate2D] = []
    private(set) var smoothedCoordinates: [CLLocationCoordinate2D] = []
    /// 结构变更代际号（重置或长途抽稀压缩时递增，用于通知地图覆盖层决定增量更新尾段还是重建分片）。
    private(set) var layoutGeneration: UInt64 = 0

    init(
        maxRenderedPoints: Int = 3_000,
        coordinateConverter: @escaping @Sendable (CLLocationCoordinate2D) -> CLLocationCoordinate2D = ChinaCoordinateConverter.wgs84ToGcj02
    ) {
        self.maxRenderedPoints = max(4, maxRenderedPoints)
        self.coordinateConverter = coordinateConverter
    }

    mutating func reset() {
        processedSourceCount = 0
        rawDisplayCoordinates.removeAll(keepingCapacity: false)
        smoothedCoordinates.removeAll(keepingCapacity: false)
        layoutGeneration &+= 1
    }

    /// 增量更新显示坐标序列，返回可直接用于矢量折线的去重平滑坐标数组。
    @discardableResult
    mutating func update(with points: [TrackPoint]) -> [CLLocationCoordinate2D] {
        guard !points.isEmpty else {
            reset()
            return []
        }

        if points.count < processedSourceCount {
            reset()
        }

        if points.count == processedSourceCount {
            return smoothedCoordinates
        }

        let startIndex = processedSourceCount
        let backlogCount = points.count - startIndex
        let targetCount = max(2, (maxRenderedPoints * 2) / 3)

        // 海量积压（例如锁屏 4 小时回前台补齐 14,400 点）先在 WGS-84 源域抽稀再转 GCJ-02，避免对将被丢弃的点做上万次三角运算
        if rawDisplayCoordinates.count + backlogCount > maxRenderedPoints && backlogCount > targetCount {
            rebuildDownsampledFromSource(points, targetCount: targetCount)
            return smoothedCoordinates
        }

        for index in startIndex..<points.count {
            let displayCoord = coordinateConverter(points[index].coordinate)
            appendConvertedCoordinate(displayCoord)
        }
        processedSourceCount = points.count

        if rawDisplayCoordinates.count > maxRenderedPoints {
            compactToBudget()
        }

        return smoothedCoordinates
    }

    private mutating func rebuildDownsampledFromSource(_ points: [TrackPoint], targetCount: Int) {
        let clampedTarget = min(points.count, max(2, targetCount))
        var sampledDisplay: [CLLocationCoordinate2D] = []
        sampledDisplay.reserveCapacity(clampedTarget)

        let lastIndex = points.count - 1
        var lastSelectedSourceIndex = -1
        for i in 0..<clampedTarget {
            let sourceIndex: Int
            if i == 0 {
                sourceIndex = 0
            } else if i == clampedTarget - 1 {
                sourceIndex = lastIndex
            } else {
                let rawIndex = Int((Double(i) * Double(lastIndex) / Double(clampedTarget - 1)).rounded())
                sourceIndex = min(max(rawIndex, 0), lastIndex)
            }
            guard sourceIndex != lastSelectedSourceIndex else { continue }
            lastSelectedSourceIndex = sourceIndex

            let rawCoord = points[sourceIndex].coordinate
            guard rawCoord.latitude.isFinite,
                  rawCoord.longitude.isFinite,
                  abs(rawCoord.latitude) <= 90.0,
                  abs(rawCoord.longitude) <= 180.0 else {
                continue
            }
            let displayCoord = coordinateConverter(rawCoord)
            guard displayCoord.latitude.isFinite,
                  displayCoord.longitude.isFinite,
                  abs(displayCoord.latitude) <= 90.0,
                  abs(displayCoord.longitude) <= 180.0 else {
                continue
            }
            if let last = sampledDisplay.last,
               abs(last.latitude - displayCoord.latitude) < 1e-8,
               abs(last.longitude - displayCoord.longitude) < 1e-8 {
                if sourceIndex == lastIndex {
                    sampledDisplay[sampledDisplay.count - 1] = displayCoord
                }
                continue
            }
            sampledDisplay.append(displayCoord)
        }

        rawDisplayCoordinates = sampledDisplay
        smoothedCoordinates = RouteSmoothing.smooth(sampledDisplay)
        processedSourceCount = points.count
        layoutGeneration &+= 1
    }

    private mutating func appendConvertedCoordinate(_ coord: CLLocationCoordinate2D) {
        guard coord.latitude.isFinite,
              coord.longitude.isFinite,
              abs(coord.latitude) <= 90.0,
              abs(coord.longitude) <= 180.0 else {
            return
        }
        // 写入时直接相邻去重，消除高德地图每秒对全量 3,000 点重复扫描去重
        if let last = rawDisplayCoordinates.last,
           abs(last.latitude - coord.latitude) < 1e-8,
           abs(last.longitude - coord.longitude) < 1e-8 {
            return
        }

        rawDisplayCoordinates.append(coord)
        smoothedCoordinates.append(coord)

        let count = rawDisplayCoordinates.count
        if count >= 3 {
            let midIndex = count - 2
            let prev = rawDisplayCoordinates[midIndex - 1]
            let curr = rawDisplayCoordinates[midIndex]
            let next = rawDisplayCoordinates[midIndex + 1]
            smoothedCoordinates[midIndex] = CLLocationCoordinate2D(
                latitude: prev.latitude * 0.25 + curr.latitude * 0.50 + next.latitude * 0.25,
                longitude: prev.longitude * 0.25 + curr.longitude * 0.50 + next.longitude * 0.25
            )
        }
    }

    private mutating func compactToBudget() {
        let targetCount = max(2, (maxRenderedPoints * 2) / 3)
        guard rawDisplayCoordinates.count > targetCount else { return }

        var compacted: [CLLocationCoordinate2D] = []
        compacted.reserveCapacity(targetCount)

        let lastIndex = rawDisplayCoordinates.count - 1
        for i in 0..<targetCount {
            let sourceIndex = Int((Double(i) * Double(lastIndex) / Double(targetCount - 1)).rounded())
            let clamped = min(max(sourceIndex, 0), lastIndex)
            let candidate = rawDisplayCoordinates[clamped]
            if let last = compacted.last,
               abs(last.latitude - candidate.latitude) < 1e-8,
               abs(last.longitude - candidate.longitude) < 1e-8 {
                continue
            }
            compacted.append(candidate)
        }

        rawDisplayCoordinates = compacted
        smoothedCoordinates = RouteSmoothing.smooth(compacted)
        layoutGeneration &+= 1
    }
}

nonisolated enum MapTrackingMode: Equatable, Sendable {
    case free
    case followLocation
    case followHeading

    var systemImage: String {
        switch self {
        case .free:
            "location"
        case .followLocation:
            "location.fill"
        case .followHeading:
            "location.north.line.fill"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .free:
            "回到当前位置"
        case .followLocation:
            "切换为车头朝上跟随"
        case .followHeading:
            "切换为正北朝上跟随"
        }
    }
}

/// 实时骑行地图相机跟随与用户拖拽判定纯逻辑控制器（支持确定性单元测试）：
/// - 区分程序触发的相机变更（前后台恢复、全屏切回地图、3D 切换、重居中）与用户真正手动拖动地图；
/// - 防止程序相机更新或底层地图回调误把 `.followLocation`/`.followHeading` 切回 `.free`；
/// - 统一使用中国大陆 `WGS-84 → GCJ-02` 纠偏坐标，消除原始 WGS-84 偏移漂移。
nonisolated struct LiveMapCameraController: Sendable, Equatable {
    static let default2DCameraDistance: Double = 1_100
    static let default2DLatitudinalSpanDegrees: CLLocationDegrees = 0.0085
    static let default3DCameraDistance: Double = 900
    static let default3DCameraPitch: Double = 52
    static let realtimeFollowThresholdMeters: Double = 2.0
    /// 用户拖走或缩放地图后自动吸回跟随的唯一权威延迟（秒）。
    static let autoSnapBackDelaySeconds: TimeInterval = 5.0
    /// 模拟器 MapKit 2D 跟随态允许保留用户缩放视野的相机距离范围（米，与高德 `12.0...18.5` 视野对齐）。
    static let followDistanceRange: ClosedRange<Double> = 150...8_000

    let programmaticSuppressionDuration: TimeInterval
    private(set) var programmaticUpdateDeadline: Date?
    private(set) var isUserDragging: Bool = false

    init(programmaticSuppressionDuration: TimeInterval = 0.75) {
        self.programmaticSuppressionDuration = max(0.1, programmaticSuppressionDuration)
    }

    static func defaultCameraDistance(is3DEnabled: Bool) -> Double {
        is3DEnabled ? default3DCameraDistance : default2DCameraDistance
    }

    static func defaultCameraPitch(is3DEnabled: Bool) -> Double {
        is3DEnabled ? default3DCameraPitch : 0
    }

    static func resolvedFollowDistance(
        existingDistance: Double?,
        is3DEnabled: Bool,
        useDefaultZoom: Bool
    ) -> Double {
        let fallback = defaultCameraDistance(is3DEnabled: is3DEnabled)
        guard !useDefaultZoom,
              let existingDistance,
              existingDistance.isFinite,
              followDistanceRange.contains(existingDistance) else {
            return fallback
        }
        return is3DEnabled ? min(existingDistance, default3DCameraDistance) : existingDistance
    }

    /// 计算两个航向角之间的最短绝对夹角（`0° ~ 180°`）。
    static func headingDeltaDegrees(from lhs: Double, to rhs: Double) -> Double {
        guard lhs.isFinite, rhs.isFinite else { return 0 }
        var delta = (rhs - lhs).truncatingRemainder(dividingBy: 360.0)
        if delta > 180.0 {
            delta -= 360.0
        } else if delta < -180.0 {
            delta += 360.0
        }
        return abs(delta)
    }

    mutating func beginProgrammaticUpdate(at now: Date) {
        isUserDragging = false
        programmaticUpdateDeadline = now.addingTimeInterval(programmaticSuppressionDuration)
    }

    mutating func userDragBegan() {
        isUserDragging = true
        programmaticUpdateDeadline = nil
    }

    mutating func userDragEnded() {
        isUserDragging = false
    }

    func shouldTransitionToFree(
        currentMode: MapTrackingMode,
        cameraFollowsUser: Bool,
        positionedByUser: Bool = true,
        at now: Date
    ) -> Bool {
        guard currentMode != .free, !cameraFollowsUser else {
            return false
        }
        if isUserDragging {
            return true
        }
        guard positionedByUser else {
            return false
        }
        if let deadline = programmaticUpdateDeadline, now < deadline {
            return false
        }
        return true
    }

    /// 将原始 WGS-84 定位坐标转换为与高德中国底图一致的 GCJ-02 显示坐标。
    static func displayCoordinate(fromWgs84 coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        ChinaCoordinateConverter.wgs84ToGcj02(coordinate)
    }

    /// 判定处于跟随模式时当前相机中心是否已明显偏离用户真实位置，需要主动强制归中。
    static func shouldForceSnapRecenter(
        trackingMode: MapTrackingMode,
        cameraCenter: CLLocationCoordinate2D?,
        targetDisplayCoordinate: CLLocationCoordinate2D?,
        driftThresholdMeters: Double = 120.0
    ) -> Bool {
        guard trackingMode != .free,
              let target = targetDisplayCoordinate,
              target.latitude.isFinite,
              target.longitude.isFinite else {
            return false
        }
        guard let cameraCenter,
              cameraCenter.latitude.isFinite,
              cameraCenter.longitude.isFinite else {
            return true
        }
        let cameraLoc = CLLocation(latitude: cameraCenter.latitude, longitude: cameraCenter.longitude)
        let targetLoc = CLLocation(latitude: target.latitude, longitude: target.longitude)
        return cameraLoc.distance(from: targetLoc) >= max(0.5, driftThresholdMeters)
    }
}

/// 地图拖动/缩放后 5 秒自动吸回纯逻辑状态机（高德与 MapKit 双轨共享，支持确定性单元测试）：
/// - 用户开始拖动或双指缩放时立即切入临时浏览态（`.free`），记录此前跟随模式并取消既有定时；
/// - 连续多次拖动或并发拖动+缩放期间持续重置计时，仅在最后一次手势结束满 `delaySeconds` 后触发吸回；
/// - 点击定位按钮、从全屏码表切回或锁屏回前台时立即取消滞留定时并恢复跟随，永不锁死在永久自由浏览。
nonisolated struct LiveMapAutoSnapBackStateMachine: Sendable, Equatable {
    struct Schedule: Sendable, Equatable {
        let generation: UInt64
        let delaySeconds: TimeInterval
    }

    let delaySeconds: TimeInterval
    private(set) var activeGestureCount: Int = 0
    private(set) var resumeTargetMode: MapTrackingMode?
    private(set) var timerGeneration: UInt64 = 0
    private(set) var scheduledDeadline: Date?

    init(delaySeconds: TimeInterval = LiveMapCameraController.autoSnapBackDelaySeconds) {
        self.delaySeconds = max(0.1, delaySeconds)
    }

    var isInteracting: Bool {
        activeGestureCount > 0
    }

    var hasPendingSnapBack: Bool {
        scheduledDeadline != nil && resumeTargetMode != nil
    }

    mutating func userInteractionBegan(currentMode: MapTrackingMode) -> MapTrackingMode {
        activeGestureCount += 1
        scheduledDeadline = nil
        timerGeneration &+= 1
        if currentMode != .free {
            resumeTargetMode = currentMode
        } else if resumeTargetMode == nil {
            resumeTargetMode = .followLocation
        }
        return .free
    }

    mutating func userInteractionEnded(
        currentMode: MapTrackingMode,
        at now: Date
    ) -> Schedule? {
        activeGestureCount = max(0, activeGestureCount - 1)
        guard activeGestureCount == 0,
              currentMode == .free,
              resumeTargetMode != nil else {
            return nil
        }
        timerGeneration &+= 1
        scheduledDeadline = now.addingTimeInterval(delaySeconds)
        return Schedule(generation: timerGeneration, delaySeconds: delaySeconds)
    }

    /// 离散手势回调入口（如模拟器 MapKit 双指缩放仅触发 `onChange(of: cameraPosition)` 时）。
    mutating func userDiscreteInteraction(
        currentMode: MapTrackingMode,
        at now: Date
    ) -> (nextMode: MapTrackingMode, schedule: Schedule?) {
        if currentMode != .free {
            resumeTargetMode = currentMode
        } else if resumeTargetMode == nil {
            resumeTargetMode = .followLocation
        }
        scheduledDeadline = nil
        timerGeneration &+= 1
        guard activeGestureCount == 0 else {
            return (.free, nil)
        }
        scheduledDeadline = now.addingTimeInterval(delaySeconds)
        return (.free, Schedule(generation: timerGeneration, delaySeconds: delaySeconds))
    }

    mutating func fireTimer(
        generation: UInt64,
        currentMode: MapTrackingMode
    ) -> MapTrackingMode? {
        guard generation == timerGeneration,
              activeGestureCount == 0,
              currentMode == .free,
              scheduledDeadline != nil,
              let target = resumeTargetMode else {
            return nil
        }
        scheduledDeadline = nil
        resumeTargetMode = nil
        return target
    }

    /// 右下角定位按钮点击：临时浏览态立即吸回跟随；已在跟随态时在正北居中与车头朝上之间平滑切换，绝不锁死在 `.free`。
    mutating func handleLocationButtonTap(
        currentMode: MapTrackingMode
    ) -> (nextMode: MapTrackingMode, forceDefaultZoom: Bool) {
        activeGestureCount = 0
        scheduledDeadline = nil
        timerGeneration &+= 1

        switch currentMode {
        case .free:
            let target = resumeTargetMode ?? .followLocation
            resumeTargetMode = nil
            return (target, false)
        case .followLocation:
            resumeTargetMode = nil
            return (.followHeading, false)
        case .followHeading:
            resumeTargetMode = nil
            return (.followLocation, false)
        }
    }

    /// 全屏码表切回或锁屏/退后台返回前台：取消滞留定时并自动恢复跟随。
    mutating func handleVisibilityOrForegroundResume(
        currentMode: MapTrackingMode
    ) -> MapTrackingMode {
        activeGestureCount = 0
        scheduledDeadline = nil
        timerGeneration &+= 1

        if currentMode == .free {
            let target = resumeTargetMode ?? .followLocation
            resumeTargetMode = nil
            return target
        }
        resumeTargetMode = nil
        return currentMode
    }

    /// 屏幕锁定时排空被打断的在途手势计数；若仍停留在临时 `.free` 且存在待恢复目标，立即启动 5s 自动吸回。
    mutating func drainInterruptedGestures(
        currentMode: MapTrackingMode,
        at now: Date
    ) -> Schedule? {
        guard activeGestureCount > 0 else { return nil }
        activeGestureCount = 0
        guard currentMode == .free, resumeTargetMode != nil else {
            return nil
        }
        timerGeneration &+= 1
        scheduledDeadline = now.addingTimeInterval(delaySeconds)
        return Schedule(generation: timerGeneration, delaySeconds: delaySeconds)
    }

    /// 进入隐藏态或退后台时取消在途定时与残余手势计数，保留待恢复目标模式。
    mutating func cancelPendingTimer() {
        activeGestureCount = 0
        scheduledDeadline = nil
        timerGeneration &+= 1
    }
}

/// 主骑行地图相机指令（用于 SwiftUI 与高德原生 `MAMapView` 之间精准同步一次性归中/3D/复位动作）。
private struct LiveMapCameraCommand: Equatable {
    enum Kind: Equatable {
        case recenter(animated: Bool, forceDefaultZoom: Bool)
        case toggle3D(enabled: Bool)
    }

    let id: Int
    let kind: Kind
}

#if canImport(MAMapKit)
/// 高德原生 3D 矢量引擎实时骑行地图封装（Swift 6.4 严格并发安全）：
/// - 日夜自适应皮肤（浅色 `standard` / 深色 `standardNight` / 卫星 `satellite`）；
/// - 3D 俯仰角（50° + 立体楼块）与街道级近景缩放（~16.2）；
/// - 基于 `screenAnchor` 的精准偏移归中，使蓝点与雷达扇形光束稳落于顶部渐隐与底部悬浮面板正中央；
/// - 增量就地更新 Apple Maps 经典蓝轨迹折线与柔和描边，杜绝长途骑行闪烁与掉帧。
private struct AmapLiveRideMapRepresentable: UIViewRepresentable {
    let routeCoordinates: [CLLocationCoordinate2D]
    let routeVersion: Int
    let routeLayoutGeneration: UInt64
    let userDisplayCoordinate: CLLocationCoordinate2D?
    let headingTracker: CompassHeadingTracker
    let colorScheme: ColorScheme
    let isSatelliteEnabled: Bool
    let is3DEnabled: Bool
    let trackingMode: MapTrackingMode
    let allowsContinuousFollow: Bool
    let isScreenLocked: Bool
    let isRenderingPaused: Bool
    let viewportHeight: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat
    let cameraCommand: LiveMapCameraCommand?
    let onUserInteractionBegan: () -> Void
    let onUserInteractionEnded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onUserInteractionBegan: onUserInteractionBegan,
            onUserInteractionEnded: onUserInteractionEnded
        )
    }

    func makeUIView(context: Context) -> MAMapView {
        let mapView = AmapMapStyleHelper.makeConfiguredMapView(interactive: !isScreenLocked)
        mapView.delegate = context.coordinator
        context.coordinator.mapView = mapView
        context.coordinator.trackingMode = trackingMode
        context.coordinator.is3DEnabled = is3DEnabled
        context.coordinator.isScreenLocked = isScreenLocked
        context.coordinator.latestUserDisplayCoordinate = userDisplayCoordinate
        context.coordinator.attachHeadingTracker(headingTracker)

        let initialHeading = headingTracker.latestHeadingDegrees

        AmapMapStyleHelper.applyAppearance(
            to: mapView,
            colorScheme: colorScheme,
            isSatelliteEnabled: isSatelliteEnabled,
            is3DEnabled: is3DEnabled
        )
        context.coordinator.updateScreenAnchor(
            on: mapView,
            viewportHeight: viewportHeight,
            topInset: topInset,
            bottomInset: bottomInset
        )
        context.coordinator.updateLogoPosition(on: mapView, bottomInset: bottomInset)

        if let coord = userDisplayCoordinate {
            context.coordinator.syncUserAnnotation(
                on: mapView,
                coordinate: coord,
                headingDegrees: initialHeading,
                animated: false
            )
            let zoom = AmapMapConfiguration.resolvedFollowZoomLevel(
                existingZoomLevel: nil,
                is3DEnabled: is3DEnabled,
                useDefaultZoom: true
            )
            let pitch: CGFloat = is3DEnabled ? AmapMapConfiguration.defaultLive3DCameraDegree : 0
            let anchor = mapView.screenAnchor
            let status = MAMapStatus(
                center: coord,
                zoomLevel: zoom,
                rotationDegree: 0,
                cameraDegree: pitch,
                screenAnchor: anchor
            )
            if let status {
                mapView.setMapStatus(status, animated: false)
                context.coordinator.hasPerformedInitialCenter = true
            }
        }

        context.coordinator.syncRouteOverlay(
            on: mapView,
            coordinates: routeCoordinates,
            version: routeVersion,
            layoutGeneration: routeLayoutGeneration,
            colorScheme: colorScheme,
            isSatelliteEnabled: isSatelliteEnabled
        )
        context.coordinator.attachLifecycleMapView(mapView)
        context.coordinator.setExternalRenderingPaused(isRenderingPaused)
        return mapView
    }

    func updateUIView(_ mapView: MAMapView, context: Context) {
        context.coordinator.setExternalRenderingPaused(isRenderingPaused)
        // 退后台/锁屏或切至全屏码表隐藏期间彻底暂停高德 GPU 绘制与折线/相机刷新，回可见态时一次性补齐
        guard !isRenderingPaused else {
            context.coordinator.resetInteractionState()
            return
        }

        let coordinator = context.coordinator
        coordinator.onUserInteractionBegan = onUserInteractionBegan
        coordinator.onUserInteractionEnded = onUserInteractionEnded
        coordinator.trackingMode = trackingMode
        coordinator.is3DEnabled = is3DEnabled
        coordinator.isScreenLocked = isScreenLocked
        coordinator.latestUserDisplayCoordinate = userDisplayCoordinate
        coordinator.attachHeadingTracker(headingTracker)

        let currentHeading = headingTracker.latestHeadingDegrees
        coordinator.latestHeadingDegrees = currentHeading

        AmapMapStyleHelper.applyAppearance(
            to: mapView,
            colorScheme: colorScheme,
            isSatelliteEnabled: isSatelliteEnabled,
            is3DEnabled: is3DEnabled
        )

        let interactive = !isScreenLocked
        if mapView.isScrollEnabled != interactive {
            mapView.isScrollEnabled = interactive
            mapView.isZoomEnabled = interactive
            mapView.isRotateEnabled = interactive
            mapView.isRotateCameraEnabled = interactive
            if !interactive {
                coordinator.resetInteractionState()
            }
        }

        coordinator.updateScreenAnchor(
            on: mapView,
            viewportHeight: viewportHeight,
            topInset: topInset,
            bottomInset: bottomInset
        )
        coordinator.updateLogoPosition(on: mapView, bottomInset: bottomInset)

        coordinator.syncRouteOverlay(
            on: mapView,
            coordinates: routeCoordinates,
            version: routeVersion,
            layoutGeneration: routeLayoutGeneration,
            colorScheme: colorScheme,
            isSatelliteEnabled: isSatelliteEnabled
        )

        if let coord = userDisplayCoordinate {
            coordinator.syncUserAnnotation(
                on: mapView,
                coordinate: coord,
                headingDegrees: currentHeading,
                animated: true
            )
        }

        // 处理一次性显式相机指令（用户点击按钮、前后台切换、3D 切换、首次就绪等）
        if let command = cameraCommand, command.id != coordinator.lastHandledCommandID {
            coordinator.lastHandledCommandID = command.id
            coordinator.executeCommand(
                command,
                on: mapView,
                userCoordinate: userDisplayCoordinate,
                userHeadingDegrees: currentHeading,
                is3DEnabled: is3DEnabled,
                trackingMode: trackingMode
            )
            return
        }

        // 持续实时跟随（位置变动或车头朝向转动）
        guard trackingMode != .free,
              allowsContinuousFollow,
              !coordinator.isUserInteracting,
              let targetCoord = userDisplayCoordinate else {
            return
        }

        if !coordinator.hasPerformedInitialCenter {
            coordinator.applyFollowCamera(
                on: mapView,
                coordinate: targetCoord,
                userHeadingDegrees: currentHeading,
                is3DEnabled: is3DEnabled,
                trackingMode: trackingMode,
                animated: false,
                forceDefaultZoom: true
            )
            return
        }

        let needsMove = LiveMapCameraController.shouldForceSnapRecenter(
            trackingMode: trackingMode,
            cameraCenter: mapView.centerCoordinate,
            targetDisplayCoordinate: targetCoord,
            driftThresholdMeters: LiveMapCameraController.realtimeFollowThresholdMeters
        )

        let needsHeadingRotate: Bool
        if trackingMode == .followHeading, let heading = currentHeading {
            let currentRot = Double(mapView.rotationDegree)
            needsHeadingRotate = LiveMapCameraController.headingDeltaDegrees(
                from: currentRot,
                to: Double(AmapMapConfiguration.normalizedRotationDegree(heading))
            ) >= 3.0
        } else {
            needsHeadingRotate = false
        }

        if needsMove || needsHeadingRotate {
            coordinator.applyFollowCamera(
                on: mapView,
                coordinate: targetCoord,
                userHeadingDegrees: currentHeading,
                is3DEnabled: is3DEnabled,
                trackingMode: trackingMode,
                animated: true,
                forceDefaultZoom: false
            )
        }
    }

    static func dismantleUIView(_ uiView: MAMapView, coordinator: Coordinator) {
        coordinator.detachLifecycleMapView()
        coordinator.detachHeadingTracker()
        coordinator.mapView = nil
        coordinator.userAnnotationView = nil
        coordinator.userAnnotation = nil
        coordinator.clearRouteOverlays(on: uiView)
        AmapMapStyleHelper.teardown(mapView: uiView)
    }

    @MainActor
    final class Coordinator: VeloAmapBaseCoordinator {
        private static let frozenChunkSegmentSize = 240

        weak var mapView: MAMapView?
        var onUserInteractionBegan: () -> Void
        var onUserInteractionEnded: () -> Void
        var trackingMode: MapTrackingMode = .followLocation
        var is3DEnabled: Bool = false
        var latestUserDisplayCoordinate: CLLocationCoordinate2D?
        var latestHeadingDegrees: Double?
        var isScreenLocked: Bool = false
        private var activeMoveGesture: Bool = false
        private var activeZoomGesture: Bool = false
        var isUserInteracting: Bool {
            activeMoveGesture || activeZoomGesture
        }
        var hasPerformedInitialCenter: Bool = false
        var lastHandledCommandID: Int = -1

        var userAnnotation: VeloAmapPointAnnotation?
        weak var userAnnotationView: VeloUserRadarAnnotationView?
        private var frozenCasingPolylines: [VeloStyledPolyline] = []
        private var frozenRoutePolylines: [VeloStyledPolyline] = []
        private var activeTailCasingPolyline: VeloStyledPolyline?
        private var activeTailPolyline: VeloStyledPolyline?
        private var frozenPointStartIndex: Int = 0
        private var lastRenderedRouteVersion: Int = -1
        private var lastRenderedLayoutGeneration: UInt64 = .max
        private var lastRenderedAppearanceKey: Int = -1
        private var lastAppliedAnchorY: CGFloat = 0.5
        private weak var headingTracker: CompassHeadingTracker?
        private var headingListenerToken: UUID?

        init(
            onUserInteractionBegan: @escaping () -> Void,
            onUserInteractionEnded: @escaping () -> Void
        ) {
            self.onUserInteractionBegan = onUserInteractionBegan
            self.onUserInteractionEnded = onUserInteractionEnded
            super.init()
        }

        func resetInteractionState() {
            activeMoveGesture = false
            activeZoomGesture = false
        }

        func attachHeadingTracker(_ tracker: CompassHeadingTracker) {
            if headingTracker === tracker, headingListenerToken != nil {
                return
            }
            detachHeadingTracker()
            headingTracker = tracker
            latestHeadingDegrees = tracker.latestHeadingDegrees
            headingListenerToken = tracker.addHeadingListener { [weak self] newHeading in
                self?.handleHeadingUpdate(newHeading)
            }
        }

        func detachHeadingTracker() {
            if let token = headingListenerToken {
                headingTracker?.removeHeadingListener(token)
            }
            headingListenerToken = nil
            headingTracker = nil
        }

        private func handleHeadingUpdate(_ newHeading: Double?) {
            latestHeadingDegrees = newHeading
            guard let mapView else { return }

            // 10–30Hz 罗盘旋转直接作用在 UIKit 雷达标注视图上，零 SwiftUI body / updateUIView 重建
            updateRadarHeading(on: mapView, userHeadingDegrees: newHeading, animated: true)

            guard trackingMode == .followHeading,
                  !isUserInteracting,
                  hasPerformedInitialCenter,
                  let targetCoord = latestUserDisplayCoordinate,
                  let heading = newHeading else {
                return
            }

            let currentRot = Double(mapView.rotationDegree)
            if LiveMapCameraController.headingDeltaDegrees(
                from: currentRot,
                to: Double(AmapMapConfiguration.normalizedRotationDegree(heading))
            ) >= 3.0 {
                applyFollowCamera(
                    on: mapView,
                    coordinate: targetCoord,
                    userHeadingDegrees: heading,
                    is3DEnabled: is3DEnabled,
                    trackingMode: trackingMode,
                    animated: true,
                    forceDefaultZoom: false
                )
            }
        }

        func updateScreenAnchor(
            on mapView: MAMapView,
            viewportHeight: CGFloat,
            topInset: CGFloat,
            bottomInset: CGFloat
        ) {
            let effectiveHeight = viewportHeight > 120 ? viewportHeight : mapView.bounds.height
            guard effectiveHeight > 120 else { return }
            let targetY = AmapMapConfiguration.screenAnchorY(
                viewportHeight: effectiveHeight,
                topInset: topInset,
                bottomInset: bottomInset
            )
            if abs(targetY - lastAppliedAnchorY) > 0.005 {
                lastAppliedAnchorY = targetY
                mapView.screenAnchor = CGPoint(x: 0.5, y: targetY)
            }
        }

        func updateLogoPosition(on mapView: MAMapView, bottomInset: CGFloat) {
            let bounds = mapView.bounds
            let logoSize = mapView.logoSize
            guard bounds.width > 120, bounds.height > 200, logoSize.width > 0, logoSize.height > 0 else {
                return
            }
            let targetX = max(logoSize.width * 0.5 + 14, 24)
            let safeMaxY = bounds.height - logoSize.height * 0.5 - 8
            let preferredY = bounds.height - max(0, bottomInset) - logoSize.height * 0.5 - 12
            let targetY = min(max(preferredY, 100), safeMaxY)
            let desired = CGPoint(x: targetX, y: targetY)
            if abs(mapView.logoCenter.x - desired.x) > 1.0 || abs(mapView.logoCenter.y - desired.y) > 1.0 {
                mapView.logoCenter = desired
            }
        }

        func syncUserAnnotation(
            on mapView: MAMapView,
            coordinate: CLLocationCoordinate2D,
            headingDegrees: Double?,
            animated: Bool
        ) {
            guard coordinate.latitude.isFinite, coordinate.longitude.isFinite else { return }
            AmapMapStyleHelper.upsertPointAnnotation(
                &userAnnotation,
                kind: .userRadar,
                coordinate: coordinate,
                on: mapView
            )
            updateRadarHeading(on: mapView, userHeadingDegrees: headingDegrees, animated: animated)
        }

        func updateRadarHeading(
            on mapView: MAMapView,
            userHeadingDegrees: Double?,
            animated: Bool
        ) {
            guard let radarView = userAnnotationView else { return }
            guard let heading = userHeadingDegrees, heading.isFinite else {
                radarView.updateHeading(relativeDegrees: nil, animated: false)
                return
            }
            let relative = heading - Double(mapView.rotationDegree)
            radarView.updateHeading(relativeDegrees: relative, animated: animated)
        }

        func clearRouteOverlays(on mapView: MAMapView) {
            if !frozenCasingPolylines.isEmpty {
                mapView.removeOverlays(frozenCasingPolylines)
                frozenCasingPolylines.removeAll(keepingCapacity: false)
            }
            if !frozenRoutePolylines.isEmpty {
                mapView.removeOverlays(frozenRoutePolylines)
                frozenRoutePolylines.removeAll(keepingCapacity: false)
            }
            AmapMapStyleHelper.removeOverlay(&activeTailCasingPolyline, on: mapView)
            AmapMapStyleHelper.removeOverlay(&activeTailPolyline, on: mapView)
            frozenPointStartIndex = 0
        }

        func syncRouteOverlay(
            on mapView: MAMapView,
            coordinates: [CLLocationCoordinate2D],
            version: Int,
            layoutGeneration: UInt64,
            colorScheme: ColorScheme,
            isSatelliteEnabled: Bool
        ) {
            let appearanceKey = (colorScheme == .dark ? 1 : 0) | (isSatelliteEnabled ? 2 : 0)
            guard version != lastRenderedRouteVersion
                || layoutGeneration != lastRenderedLayoutGeneration
                || appearanceKey != lastRenderedAppearanceKey else {
                return
            }
            let needsFullRebuild = layoutGeneration != lastRenderedLayoutGeneration
                || appearanceKey != lastRenderedAppearanceKey
                || coordinates.count < frozenPointStartIndex + 2
            lastRenderedRouteVersion = version
            lastRenderedLayoutGeneration = layoutGeneration
            lastRenderedAppearanceKey = appearanceKey

            guard coordinates.count >= 2 else {
                clearRouteOverlays(on: mapView)
                return
            }

            if needsFullRebuild {
                clearRouteOverlays(on: mapView)
            }

            let routeColor = VeloAmapMarkerImages.mapRouteBlueUIColor(for: colorScheme)
            let casingColor = VeloAmapMarkerImages.mapRouteCasingUIColor(
                for: colorScheme,
                isSatellite: isSatelliteEnabled
            )

            // 历史轨迹按 240 点一片静态冻结（相邻片重叠 1 个衔接点，且避开最后一个尚待平滑的末端点），
            // 每 1 秒仅向 GPU 重传尾部活跃小折线，彻底告别长途 3,000 点全量重传。
            let immutableUpperBound = coordinates.count - 1
            while immutableUpperBound - frozenPointStartIndex >= Self.frozenChunkSegmentSize + 1 {
                let chunkEnd = frozenPointStartIndex + Self.frozenChunkSegmentSize
                let chunkCoords = Array(coordinates[frozenPointStartIndex...chunkEnd])
                if let frozen = VeloStyledPolyline.make(
                    coordinates: chunkCoords,
                    strokeColor: routeColor,
                    lineWidth: 4.0
                ) {
                    // 冻结分片始终插入在活跃尾部折线之下，对应白描边统一插在最底层蓝线之下，
                    // 确保重叠折返路段上活跃蓝线绝不被冻结白描边遮挡。
                    if let activeTail = activeTailPolyline {
                        mapView.insert(frozen, below: activeTail)
                    } else {
                        mapView.add(frozen, level: .aboveLabels)
                    }
                    frozenRoutePolylines.append(frozen)
                    let casingSibling: any MAOverlay = frozenRoutePolylines.first ?? frozen
                    if let frozenCasing = VeloStyledPolyline.make(
                        coordinates: chunkCoords,
                        strokeColor: casingColor,
                        lineWidth: 6.2
                    ) {
                        frozenCasingPolylines.append(frozenCasing)
                        mapView.insert(frozenCasing, below: casingSibling)
                    }
                }
                frozenPointStartIndex = chunkEnd
            }

            let tailCoords = coordinates[frozenPointStartIndex..<coordinates.count]
            AmapMapStyleHelper.upsertStyledPolyline(
                &activeTailPolyline,
                coordinates: tailCoords,
                strokeColor: routeColor,
                lineWidth: 4.0,
                on: mapView
            )
            let casingSibling: (any MAOverlay)? = frozenRoutePolylines.first ?? activeTailPolyline
            AmapMapStyleHelper.upsertStyledPolyline(
                &activeTailCasingPolyline,
                coordinates: tailCoords,
                strokeColor: casingColor,
                lineWidth: 6.2,
                insertBelow: casingSibling,
                on: mapView
            )
        }

        func executeCommand(
            _ command: LiveMapCameraCommand,
            on mapView: MAMapView,
            userCoordinate: CLLocationCoordinate2D?,
            userHeadingDegrees: Double?,
            is3DEnabled: Bool,
            trackingMode: MapTrackingMode
        ) {
            switch command.kind {
            case let .recenter(animated, forceDefaultZoom):
                guard let coord = userCoordinate else { return }
                applyFollowCamera(
                    on: mapView,
                    coordinate: coord,
                    userHeadingDegrees: userHeadingDegrees,
                    is3DEnabled: is3DEnabled,
                    trackingMode: trackingMode,
                    animated: animated,
                    forceDefaultZoom: forceDefaultZoom
                )

            case let .toggle3D(enabled):
                if trackingMode != .free, let coord = userCoordinate {
                    applyFollowCamera(
                        on: mapView,
                        coordinate: coord,
                        userHeadingDegrees: userHeadingDegrees,
                        is3DEnabled: enabled,
                        trackingMode: trackingMode,
                        animated: true,
                        forceDefaultZoom: true
                    )
                } else {
                    let targetZoom: CGFloat = enabled
                        ? max(mapView.zoomLevel, AmapMapConfiguration.defaultLive3DZoomLevel)
                        : mapView.zoomLevel
                    let targetPitch: CGFloat = enabled ? AmapMapConfiguration.defaultLive3DCameraDegree : 0
                    let targetRotation: CGFloat = enabled ? mapView.rotationDegree : 0
                    if let status = MAMapStatus(
                        center: mapView.centerCoordinate,
                        zoomLevel: targetZoom,
                        rotationDegree: targetRotation,
                        cameraDegree: targetPitch,
                        screenAnchor: mapView.screenAnchor
                    ) {
                        mapView.setMapStatus(status, animated: true, duration: 0.32)
                    }
                }
            }
        }

        func applyFollowCamera(
            on mapView: MAMapView,
            coordinate: CLLocationCoordinate2D,
            userHeadingDegrees: Double?,
            is3DEnabled: Bool,
            trackingMode: MapTrackingMode,
            animated: Bool,
            forceDefaultZoom: Bool
        ) {
            hasPerformedInitialCenter = true

            let targetZoom = AmapMapConfiguration.resolvedFollowZoomLevel(
                existingZoomLevel: mapView.zoomLevel,
                is3DEnabled: is3DEnabled,
                useDefaultZoom: forceDefaultZoom
            )
            let targetPitch: CGFloat = is3DEnabled ? AmapMapConfiguration.defaultLive3DCameraDegree : 0
            let targetRotation: CGFloat
            if trackingMode == .followHeading, let heading = userHeadingDegrees {
                targetRotation = AmapMapConfiguration.normalizedRotationDegree(heading)
            } else {
                targetRotation = 0
            }

            if let status = MAMapStatus(
                center: coordinate,
                zoomLevel: targetZoom,
                rotationDegree: targetRotation,
                cameraDegree: targetPitch,
                screenAnchor: mapView.screenAnchor
            ) {
                mapView.setMapStatus(status, animated: animated, duration: animated ? 0.30 : 0.0)
            }
        }

        // MARK: - MAMapViewDelegate（严格并发隔离）

        override func badgeAnnotationView(on mapView: MAMapView, for annotation: VeloAmapPointAnnotation) -> MAAnnotationView? {
            if annotation.kind == .userRadar {
                let reuseID = VeloAmapAnnotationKind.userRadar.rawValue
                let radarView: VeloUserRadarAnnotationView
                if let dequeued = mapView.dequeueReusableAnnotationView(withIdentifier: reuseID) as? VeloUserRadarAnnotationView {
                    radarView = dequeued
                    radarView.annotation = annotation
                } else {
                    radarView = VeloUserRadarAnnotationView(annotation: annotation, reuseIdentifier: reuseID)
                }
                userAnnotationView = radarView
                updateRadarHeading(
                    on: mapView,
                    userHeadingDegrees: latestHeadingDegrees,
                    animated: false
                )
                return radarView
            }
            return super.badgeAnnotationView(on: mapView, for: annotation)
        }

        nonisolated func mapViewRegionChanged(_ mapView: MAMapView!) {
            guard let mapView else { return }
            MainActor.assumeIsolated {
                self.updateRadarHeading(
                    on: mapView,
                    userHeadingDegrees: self.latestHeadingDegrees,
                    animated: false
                )
            }
        }

        nonisolated func mapView(_ mapView: MAMapView!, mapWillMoveByUser wasUserAction: Bool) {
            guard wasUserAction else { return }
            MainActor.assumeIsolated {
                guard !self.isScreenLocked else { return }
                if !self.activeMoveGesture {
                    self.activeMoveGesture = true
                    self.trackingMode = .free
                    self.onUserInteractionBegan()
                }
            }
        }

        nonisolated func mapView(_ mapView: MAMapView!, mapDidMoveByUser wasUserAction: Bool) {
            MainActor.assumeIsolated {
                let wasActive = self.activeMoveGesture
                self.activeMoveGesture = false
                if wasActive {
                    // 锁屏恰好在手势途中开启时仍必须收尾，避免 activeGestureCount 永久泄漏在 .free
                    self.onUserInteractionEnded()
                    return
                }
                guard wasUserAction, !self.isScreenLocked else { return }
                self.trackingMode = .free
                self.onUserInteractionBegan()
                self.onUserInteractionEnded()
            }
        }

        nonisolated func mapView(_ mapView: MAMapView!, mapWillZoomByUser wasUserAction: Bool) {
            guard wasUserAction else { return }
            MainActor.assumeIsolated {
                guard !self.isScreenLocked else { return }
                if !self.activeZoomGesture {
                    self.activeZoomGesture = true
                    self.trackingMode = .free
                    self.onUserInteractionBegan()
                }
            }
        }

        nonisolated func mapView(_ mapView: MAMapView!, mapDidZoomByUser wasUserAction: Bool) {
            MainActor.assumeIsolated {
                let wasActive = self.activeZoomGesture
                self.activeZoomGesture = false
                if wasActive {
                    self.onUserInteractionEnded()
                    return
                }
                guard wasUserAction, !self.isScreenLocked else { return }
                self.trackingMode = .free
                self.onUserInteractionBegan()
                self.onUserInteractionEnded()
            }
        }
    }
}
#endif

/// 默认态：全屏地图优先视图。
/// - 真机采用高德官方 3D 矢量引擎（日夜自适应 `standard` / `standardNight` / 卫星 `satellite`，支持 3D 俯仰与楼块）；
/// - 实时绘制 Apple Maps 经典蓝（`mapRouteBlue`）已骑轨迹与柔和描边，搭配当前位置蓝点雷达朝向扇形光束；
/// - 地图顶部叠加极轻柔防撞车渐隐遮罩，右侧边缘竖排 3 枚原生通透玻璃圆形按钮（标准/卫星图层、`3D`、定位三态）。
struct LiveRideMapView: View {
    let liveState: LiveRideState
    let headingTracker: CompassHeadingTracker
    let standbyTracker: ForegroundStandbyLocationTracker
    @Binding var isSatelliteEnabled: Bool
    @Binding var is3DEnabled: Bool
    @Binding var trackingMode: MapTrackingMode
    let isScreenLocked: Bool
    let isVisible: Bool
    let bottomInset: CGFloat
    let windServerSettings: RideSettings?
    let onLockScreen: () -> Void
    let onLockedTap: () -> Void
    let onOpenSettings: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    @State private var standbyHorizontalAccuracy: Double?
    @State private var standbyWgs84Coordinate: CLLocationCoordinate2D?
    @State private var standbyDisplayCoordinate: CLLocationCoordinate2D?
    @State private var standbyWind: StandbyWindSnapshot?
    @State private var windFetchTask: Task<Void, Never>?
    @State private var hasCenteredInitially: Bool
    @State private var routeBuffer = IncrementalDisplayRouteBuffer()
    @State private var routeRenderVersion: Int = 0
    @State private var cameraCommand: LiveMapCameraCommand?
    @State private var nextCommandID: Int = 1
    @State private var snapBackStateMachine = LiveMapAutoSnapBackStateMachine()
    @State private var snapBackTask: Task<Void, Never>?

    #if !canImport(MAMapKit)
    @State private var cameraPosition: MapCameraPosition
    @State private var cameraController: LiveMapCameraController
    @State private var cameraHeadingModel = SimulatorMapCameraHeadingModel()
    @State private var headingListenerToken: UUID?
    @State private var isSimulatorDragging: Bool = false
    #endif

    init(
        liveState: LiveRideState,
        headingTracker: CompassHeadingTracker,
        standbyTracker: ForegroundStandbyLocationTracker,
        isSatelliteEnabled: Binding<Bool> = .constant(false),
        is3DEnabled: Binding<Bool> = .constant(false),
        trackingMode: Binding<MapTrackingMode> = .constant(.followLocation),
        isScreenLocked: Bool = false,
        isVisible: Bool = true,
        bottomInset: CGFloat = 0,
        windServerSettings: RideSettings? = nil,
        onLockScreen: @escaping () -> Void = {},
        onLockedTap: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.liveState = liveState
        self.headingTracker = headingTracker
        self.standbyTracker = standbyTracker
        self._isSatelliteEnabled = isSatelliteEnabled
        self._is3DEnabled = is3DEnabled
        self._trackingMode = trackingMode
        self.isScreenLocked = isScreenLocked
        self.isVisible = isVisible
        self.bottomInset = bottomInset
        self.windServerSettings = windServerSettings
        self.onLockScreen = onLockScreen
        self.onLockedTap = onLockedTap
        self.onOpenSettings = onOpenSettings

        let shouldDeferStandby = InitialPermissionCoordinator.shared.shouldDeferStandbyLocation
        let cachedSnapshot = standbyTracker.latestSnapshot
            ?? (shouldDeferStandby ? nil : standbyTracker.cachedRecentLocation())
        let cachedDisplayCoord = cachedSnapshot.map {
            LiveMapCameraController.displayCoordinate(fromWgs84: $0.coordinate)
        }
        let initialDisplayCoord: CLLocationCoordinate2D? =
            if liveState.state.isActiveSession, let liveCoord = liveState.currentLiveCoordinate {
                LiveMapCameraController.displayCoordinate(
                    fromWgs84: CLLocationCoordinate2D(latitude: liveCoord.latitude, longitude: liveCoord.longitude)
                )
            } else if let lastPoint = liveState.trackPoints.last {
                LiveMapCameraController.displayCoordinate(fromWgs84: lastPoint.coordinate)
            } else {
                cachedDisplayCoord
            }

        self._standbyWgs84Coordinate = State(initialValue: cachedSnapshot?.coordinate)
        self._standbyDisplayCoordinate = State(initialValue: cachedDisplayCoord)
        self._standbyHorizontalAccuracy = State(initialValue: cachedSnapshot?.horizontalAccuracy)
        self._hasCenteredInitially = State(initialValue: initialDisplayCoord != nil && trackingMode.wrappedValue != .free)

        #if !canImport(MAMapKit)
        var initialController = LiveMapCameraController()
        let initialCameraPosition: MapCameraPosition
        if let displayCoord = initialDisplayCoord, trackingMode.wrappedValue != .free {
            let initial3D = is3DEnabled.wrappedValue
            let initialCamera = MapCamera(
                centerCoordinate: displayCoord,
                distance: LiveMapCameraController.defaultCameraDistance(is3DEnabled: initial3D),
                heading: 0,
                pitch: LiveMapCameraController.defaultCameraPitch(is3DEnabled: initial3D)
            )
            initialCameraPosition = .camera(initialCamera)
            initialController.beginProgrammaticUpdate(at: Date())
        } else {
            initialCameraPosition = .userLocation(
                followsHeading: trackingMode.wrappedValue == .followHeading,
                fallback: .automatic
            )
        }
        self._cameraPosition = State(initialValue: initialCameraPosition)
        self._cameraController = State(initialValue: initialController)
        #endif
    }

    private var routeCoordinates: [CLLocationCoordinate2D] {
        routeBuffer.smoothedCoordinates
    }

    /// 当前最新已知的用户真实位置（已统一经 WGS-84 → GCJ-02 纠偏，与轨迹折线和高德底图完全对齐）。
    /// 骑行活跃期（含自动/手动暂停）优先取 `liveState.currentLiveCoordinate`，避免暂停期间推车/走动时蓝点冻住。
    private var latestDisplayCoordinate: CLLocationCoordinate2D? {
        if liveState.state.isActiveSession, let liveCoord = liveState.currentLiveCoordinate {
            return LiveMapCameraController.displayCoordinate(
                fromWgs84: CLLocationCoordinate2D(latitude: liveCoord.latitude, longitude: liveCoord.longitude)
            )
        }
        if let lastPoint = liveState.trackPoints.last {
            return LiveMapCameraController.displayCoordinate(fromWgs84: lastPoint.coordinate)
        }
        return standbyDisplayCoordinate
    }

    /// 高德持续跟随精度门控：骑行活跃期由定位引擎与暂停精度门槛保证；待命态严格受 `<= 50m` 门槛约束。
    private var allowsContinuousFollow: Bool {
        if liveState.state.isActiveSession {
            return true
        }
        return ForegroundStandbyLocationPolicy.canFollowStandbyLocation(
            horizontalAccuracy: standbyHorizontalAccuracy
        )
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            mapEngineLayer

            // 顶部状态栏防撞车极轻柔渐隐遮罩（约 64pt，不拦截交互）
            MapTopStatusBarScrim()

            // 顶部极简浮层（左侧收敛 1Hz gpsHorizontalAccuracy 观测；待命态右上角展示极简风向风速胶囊）
            TopLeftLiveMapOverlayView(
                liveState: liveState,
                standbyHorizontalAccuracy: standbyHorizontalAccuracy,
                standbyWind: standbyWind,
                isScreenLocked: isScreenLocked,
                onLockScreen: onLockScreen,
                onLockedTap: onLockedTap,
                onOpenSettings: onOpenSettings
            )

            // 右侧边缘竖排 3 枚精致圆形按钮（标准/卫星图层、3D、定位三态），悬浮于底部面板上方并防止小屏顶进状态栏
            GeometryReader { proxy in
                let controlsHeight: CGFloat = 152 // 3 × 44 + 2 × 10
                let maxBottomPadding = max(16, proxy.size.height - controlsHeight - 12)
                let clampedBottomPadding = min(max(0, bottomInset) + 16, maxBottomPadding)

                VStack {
                    Spacer(minLength: 0)

                    HStack {
                        Spacer(minLength: 0)

                        floatingMapControls
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, clampedBottomPadding)
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottomTrailing)
            }
        }
        .onChange(of: isScreenLocked) { _, locked in
            guard locked else { return }
            #if !canImport(MAMapKit)
            isSimulatorDragging = false
            cameraController.userDragEnded()
            #endif
            if let schedule = snapBackStateMachine.drainInterruptedGestures(
                currentMode: trackingMode,
                at: Date()
            ) {
                scheduleSnapBack(schedule)
            }
        }
        .onAppear {
            #if !canImport(MAMapKit)
            installSimulatorHeadingListenerIfNeeded()
            #endif
            if scenePhase == .active, isVisible {
                if !InitialPermissionCoordinator.shared.shouldDeferStandbyLocation {
                    headingTracker.start()
                }
                if routeBuffer.processedSourceCount != liveState.trackPoints.count {
                    routeBuffer.update(with: liveState.trackPoints)
                    routeRenderVersion &+= 1
                }
            }
            syncStandbyLocationTracking()
            if isVisible, trackingMode != .free {
                recenterToCurrentLocation(animated: false, forceDefaultZoom: !hasCenteredInitially)
            }
        }
        .onChange(of: InitialPermissionCoordinator.shared.flowCompletionToken) { _, _ in
            guard scenePhase == .active, isVisible else { return }
            if !InitialPermissionCoordinator.shared.shouldDeferStandbyLocation {
                headingTracker.start()
            }
            syncStandbyLocationTracking()
        }
        .onDisappear {
            #if !canImport(MAMapKit)
            removeSimulatorHeadingListener()
            isSimulatorDragging = false
            #endif
            cancelSnapBackTask()
            cancelStandbyWindFetch()
            snapBackStateMachine.cancelPendingTimer()
            headingTracker.stop()
            standbyTracker.stop()
        }
        .onChange(of: isVisible) { _, visible in
            if visible {
                guard scenePhase == .active else { return }
                if !InitialPermissionCoordinator.shared.shouldDeferStandbyLocation {
                    headingTracker.start()
                }
                syncStandbyLocationTracking()
                if routeBuffer.processedSourceCount != liveState.trackPoints.count {
                    routeBuffer.update(with: liveState.trackPoints)
                    routeRenderVersion &+= 1
                }
                restoreFollowOnResume()
            } else {
                // 全屏码表覆盖隐藏地图期间暂停罗盘与前台待命定位，同步冻结高德 GPU 渲染并取消滞留吸回定时
                cancelSnapBackTask()
                cancelStandbyWindFetch()
                snapBackStateMachine.cancelPendingTimer()
                #if !canImport(MAMapKit)
                isSimulatorDragging = false
                #endif
                headingTracker.stop()
                standbyTracker.stop()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                guard isVisible else { return }
                if !InitialPermissionCoordinator.shared.shouldDeferStandbyLocation {
                    headingTracker.start()
                }
                syncStandbyLocationTracking()
                // 从锁屏或后台回到前台时一次性补齐后台累计轨迹并触发单次 GPU 折线刷新
                if routeBuffer.processedSourceCount != liveState.trackPoints.count {
                    routeBuffer.update(with: liveState.trackPoints)
                    routeRenderVersion &+= 1
                }
                restoreFollowOnResume()
            } else {
                // 退后台或非活跃时立即停止指南针与前台待命定位，取消滞留定时，保证后台 0 耗电
                cancelSnapBackTask()
                cancelStandbyWindFetch()
                snapBackStateMachine.cancelPendingTimer()
                #if !canImport(MAMapKit)
                isSimulatorDragging = false
                #endif
                headingTracker.stop()
                standbyTracker.stop()
            }
        }
        .onChange(of: standbyTracker.latestSnapshot) { _, newSnapshot in
            guard let newSnapshot else { return }
            handleStandbyLocationSnapshot(newSnapshot)
        }
        .onChange(of: liveState.state) { _, _ in
            syncStandbyLocationTracking()
        }
        .onChange(of: liveState.state.isActiveSession) { _, isActive in
            if isActive {
                cancelStandbyWindFetch()
            } else {
                refreshStandbyWindIfEligible()
            }
            if isActive, isVisible, trackingMode != .free {
                recenterToCurrentLocation(animated: true, forceDefaultZoom: false)
            }
        }
        .onChange(of: liveState.trackPoints.count, initial: true) { _, _ in
            // 后台/锁屏或全屏码表隐藏态彻底跳过增量轨迹平滑与 GPU 折线版本号递增
            guard scenePhase == .active, isVisible else {
                return
            }
            routeBuffer.update(with: liveState.trackPoints)
            routeRenderVersion &+= 1
            guard trackingMode != .free, let targetCoord = latestDisplayCoordinate else {
                return
            }
            if !hasCenteredInitially {
                recenterToCurrentLocation(animated: true, forceDefaultZoom: true)
                return
            }
            #if !canImport(MAMapKit)
            if LiveMapCameraController.shouldForceSnapRecenter(
                trackingMode: trackingMode,
                cameraCenter: cameraHeadingModel.lastCamera?.centerCoordinate,
                targetDisplayCoordinate: targetCoord,
                driftThresholdMeters: LiveMapCameraController.realtimeFollowThresholdMeters
            ) {
                recenterToCurrentLocation(animated: true, forceDefaultZoom: false)
            }
            #else
            _ = targetCoord
            #endif
        }
        .onChange(of: liveState.currentLiveCoordinate) { _, newCoord in
            guard scenePhase == .active,
                  isVisible,
                  liveState.state.isActiveSession,
                  newCoord != nil,
                  trackingMode != .free,
                  let targetCoord = latestDisplayCoordinate else {
                return
            }
            if !hasCenteredInitially {
                recenterToCurrentLocation(animated: true, forceDefaultZoom: true)
                return
            }
            #if !canImport(MAMapKit)
            if LiveMapCameraController.shouldForceSnapRecenter(
                trackingMode: trackingMode,
                cameraCenter: cameraHeadingModel.lastCamera?.centerCoordinate,
                targetDisplayCoordinate: targetCoord,
                driftThresholdMeters: LiveMapCameraController.realtimeFollowThresholdMeters
            ) {
                recenterToCurrentLocation(animated: true, forceDefaultZoom: false)
            }
            #else
            _ = targetCoord
            #endif
        }
    }

    // MARK: - 地图引擎层（真机高德 3D 矢量引擎 / 模拟器 MapKit 回退）

    @ViewBuilder
    private var mapEngineLayer: some View {
        #if canImport(MAMapKit)
        GeometryReader { proxy in
            let totalViewportHeight = proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
            let effectiveTopInset = max(64, proxy.safeAreaInsets.top + 16)
            let effectiveBottomInset = max(0, bottomInset) + proxy.safeAreaInsets.bottom

            AmapLiveRideMapRepresentable(
                routeCoordinates: routeCoordinates,
                routeVersion: routeRenderVersion,
                routeLayoutGeneration: routeBuffer.layoutGeneration,
                userDisplayCoordinate: latestDisplayCoordinate,
                headingTracker: headingTracker,
                colorScheme: colorScheme,
                isSatelliteEnabled: isSatelliteEnabled,
                is3DEnabled: is3DEnabled,
                trackingMode: trackingMode,
                allowsContinuousFollow: allowsContinuousFollow,
                isScreenLocked: isScreenLocked,
                isRenderingPaused: scenePhase != .active || !isVisible,
                viewportHeight: totalViewportHeight,
                topInset: effectiveTopInset,
                bottomInset: effectiveBottomInset,
                cameraCommand: cameraCommand,
                onUserInteractionBegan: {
                    handleUserInteractionBegan()
                },
                onUserInteractionEnded: {
                    handleUserInteractionEnded()
                }
            )
            .ignoresSafeArea()
        }
        .allowsHitTesting(!isScreenLocked)
        #else
        simulatorFallbackMapLayer
        #endif
    }

    #if !canImport(MAMapKit)
    private var fallbackCameraPosition: MapCameraPosition {
        guard let displayCoordinate = latestDisplayCoordinate else {
            return .automatic
        }
        if is3DEnabled {
            return .camera(
                MapCamera(
                    centerCoordinate: displayCoordinate,
                    distance: LiveMapCameraController.default3DCameraDistance,
                    heading: trackingMode == .followHeading ? (headingTracker.latestHeadingDegrees ?? 0) : 0,
                    pitch: LiveMapCameraController.default3DCameraPitch
                )
            )
        }
        return .region(
            MKCoordinateRegion(
                center: displayCoordinate,
                span: MKCoordinateSpan(
                    latitudeDelta: LiveMapCameraController.default2DLatitudinalSpanDegrees,
                    longitudeDelta: LiveMapCameraController.default2DLatitudinalSpanDegrees
                )
            )
        )
    }

    private var currentMapStyle: MapStyle {
        VeloSimulatorMapStyleHelper.mapStyle(
            isSatelliteEnabled: isSatelliteEnabled,
            is3DEnabled: is3DEnabled
        )
    }

    private var simulatorFallbackMapLayer: some View {
        Map(position: $cameraPosition) {
            UserAnnotation {
                ObservingUserLocationRadarMarker(
                    headingTracker: headingTracker,
                    cameraHeadingModel: cameraHeadingModel
                )
            }

            if routeCoordinates.count >= 2 {
                let casingColor: Color = (colorScheme == .dark || isSatelliteEnabled)
                    ? Color(white: 0.05).opacity(0.62)
                    : Color.white.opacity(0.84)
                MapPolyline(coordinates: routeCoordinates)
                    .stroke(
                        casingColor,
                        style: StrokeStyle(lineWidth: 6.2, lineCap: .round, lineJoin: .round)
                    )
                MapPolyline(coordinates: routeCoordinates)
                    .stroke(
                        VeloPalette.mapRouteBlue,
                        style: StrokeStyle(lineWidth: 4.0, lineCap: .round, lineJoin: .round)
                    )
            }
        }
        .mapStyle(currentMapStyle)
        .mapControlVisibility(.hidden)
        .safeAreaPadding(.bottom, max(0, bottomInset))
        .simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .onChanged { _ in
                    guard !isScreenLocked else { return }
                    if !isSimulatorDragging {
                        isSimulatorDragging = true
                        cameraController.userDragBegan()
                        handleUserInteractionBegan()
                    }
                }
                .onEnded { _ in
                    cameraController.userDragEnded()
                    if isSimulatorDragging {
                        isSimulatorDragging = false
                        handleUserInteractionEnded()
                    }
                }
        )
        .onMapCameraChange(frequency: .continuous) { context in
            cameraHeadingModel.lastCamera = context.camera
            cameraHeadingModel.cameraHeadingDegrees = context.camera.heading
        }
        .onChange(of: cameraPosition) { _, newPosition in
            let followsUser = newPosition.followsUserLocation || newPosition.followsUserHeading
            if cameraController.shouldTransitionToFree(
                currentMode: trackingMode,
                cameraFollowsUser: followsUser,
                positionedByUser: newPosition.positionedByUser,
                at: Date()
            ) {
                handleUserDiscreteInteraction()
            } else if trackingMode == .free,
                      newPosition.positionedByUser,
                      !isSimulatorDragging,
                      snapBackStateMachine.hasPendingSnapBack {
                handleUserDiscreteInteraction()
            }
        }
        .allowsHitTesting(!isScreenLocked)
    }

    private func installSimulatorHeadingListenerIfNeeded() {
        guard headingListenerToken == nil else { return }
        headingListenerToken = headingTracker.addHeadingListener { newHeading in
            guard scenePhase == .active,
                  trackingMode == .followHeading,
                  !cameraController.isUserDragging,
                  let newHeading,
                  latestDisplayCoordinate != nil else {
                return
            }
            let currentHeading = cameraHeadingModel.lastCamera?.heading ?? 0
            if LiveMapCameraController.headingDeltaDegrees(from: currentHeading, to: newHeading) >= 3.0 {
                recenterToCurrentLocation(animated: true, forceDefaultZoom: false)
            }
        }
    }

    private func removeSimulatorHeadingListener() {
        if let token = headingListenerToken {
            headingTracker.removeHeadingListener(token)
            headingListenerToken = nil
        }
    }
    #endif

    // MARK: - 右侧圆形悬浮控制按钮（标准/卫星图层切换、3D、定位三态）

    private var floatingMapControls: some View {
        VStack(spacing: 10) {
            floatingCircularMapButton(
                accessibilityLabel: isSatelliteEnabled ? "切换标准地图" : "切换卫星地图",
                action: toggleSatelliteMode
            ) {
                Image(systemName: "square.2.layers.3d")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isSatelliteEnabled ? VeloPalette.mapRouteBlue : VeloPalette.primaryText)
            }

            floatingCircularMapButton(
                accessibilityLabel: is3DEnabled ? "关闭 3D 视角" : "开启 3D 立体视角",
                action: toggle3DMode
            ) {
                Text("3D")
                    .font(.system(size: 14, weight: .semibold, design: .default))
                    .foregroundStyle(is3DEnabled ? VeloPalette.mapRouteBlue : VeloPalette.primaryText)
            }

            floatingCircularMapButton(
                accessibilityLabel: trackingMode.accessibilityLabel,
                action: cycleTrackingMode
            ) {
                Image(systemName: trackingMode.systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(trackingMode == .free ? VeloPalette.primaryText : VeloPalette.mapRouteBlue)
            }
        }
    }

    private func floatingCircularMapButton<LabelContent: View>(
        accessibilityLabel: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> LabelContent
    ) -> some View {
        Button {
            guard !isScreenLocked else { return }
            action()
        } label: {
            label()
                .veloFloatingGlassCircle(diameter: 44)
        }
        .buttonStyle(.veloTactilePress)
        .disabled(isScreenLocked)
        .opacity(isScreenLocked ? 0.55 : 1.0)
        .accessibilityLabel(accessibilityLabel)
    }

    // MARK: - 地图相机指令与待命 GPS 监控

    private func issueCameraCommand(_ kind: LiveMapCameraCommand.Kind) {
        let id = nextCommandID
        nextCommandID &+= 1
        cameraCommand = LiveMapCameraCommand(id: id, kind: kind)
    }

    private func recenterToCurrentLocation(animated: Bool, forceDefaultZoom: Bool) {
        guard trackingMode != .free else { return }
        if latestDisplayCoordinate != nil {
            hasCenteredInitially = true
        }

        #if canImport(MAMapKit)
        issueCameraCommand(.recenter(animated: animated, forceDefaultZoom: forceDefaultZoom))
        #else
        let followsHeading = (trackingMode == .followHeading)
        cameraController.beginProgrammaticUpdate(at: Date())

        let applyCameraUpdate: (MapCameraPosition) -> Void = { position in
            if animated {
                withAnimation(.easeOut(duration: 0.35)) {
                    cameraPosition = position
                }
            } else {
                cameraPosition = position
            }
        }

        if let displayCoord = latestDisplayCoordinate {
            let lastCamera = cameraHeadingModel.lastCamera
            let targetDistance = LiveMapCameraController.resolvedFollowDistance(
                existingDistance: lastCamera?.distance,
                is3DEnabled: is3DEnabled,
                useDefaultZoom: forceDefaultZoom
            )
            let targetHeading = followsHeading ? (headingTracker.latestHeadingDegrees ?? lastCamera?.heading ?? 0) : 0
            let targetPitch = LiveMapCameraController.defaultCameraPitch(is3DEnabled: is3DEnabled)
            let snappedCamera = MapCamera(
                centerCoordinate: displayCoord,
                distance: targetDistance,
                heading: targetHeading,
                pitch: targetPitch
            )
            applyCameraUpdate(.camera(snappedCamera))
        } else {
            applyCameraUpdate(
                .userLocation(
                    followsHeading: followsHeading,
                    fallback: fallbackCameraPosition
                )
            )
        }
        #endif
    }

    private func toggleSatelliteMode() {
        HapticFeedback.light()
        withAnimation(.easeInOut(duration: 0.2)) {
            isSatelliteEnabled.toggle()
        }
    }

    private func toggle3DMode() {
        HapticFeedback.light()
        is3DEnabled.toggle()

        #if canImport(MAMapKit)
        issueCameraCommand(.toggle3D(enabled: is3DEnabled))
        #else
        if trackingMode == .free, let camera = cameraHeadingModel.lastCamera {
            cameraController.beginProgrammaticUpdate(at: Date())
            withAnimation(.easeInOut(duration: 0.3)) {
                let updatedCamera = MapCamera(
                    centerCoordinate: camera.centerCoordinate,
                    distance: is3DEnabled
                        ? min(camera.distance, LiveMapCameraController.default3DCameraDistance)
                        : max(camera.distance, LiveMapCameraController.default2DCameraDistance),
                    heading: is3DEnabled ? camera.heading : 0,
                    pitch: LiveMapCameraController.defaultCameraPitch(is3DEnabled: is3DEnabled)
                )
                cameraPosition = .camera(updatedCamera)
            }
        } else if trackingMode != .free {
            recenterToCurrentLocation(animated: true, forceDefaultZoom: true)
        }
        #endif
    }

    private func cycleTrackingMode() {
        HapticFeedback.light()
        cancelSnapBackTask()
        let outcome = snapBackStateMachine.handleLocationButtonTap(currentMode: trackingMode)
        trackingMode = outcome.nextMode
        recenterToCurrentLocation(animated: true, forceDefaultZoom: outcome.forceDefaultZoom)
    }

    // MARK: - 手势打断与 5 秒自动吸回调度

    private func handleUserInteractionBegan() {
        cancelSnapBackTask()
        trackingMode = snapBackStateMachine.userInteractionBegan(currentMode: trackingMode)
    }

    private func handleUserInteractionEnded() {
        guard let schedule = snapBackStateMachine.userInteractionEnded(
            currentMode: trackingMode,
            at: Date()
        ) else {
            return
        }
        scheduleSnapBack(schedule)
    }

    private func handleUserDiscreteInteraction() {
        cancelSnapBackTask()
        let outcome = snapBackStateMachine.userDiscreteInteraction(
            currentMode: trackingMode,
            at: Date()
        )
        trackingMode = outcome.nextMode
        if let schedule = outcome.schedule {
            scheduleSnapBack(schedule)
        }
    }

    private func scheduleSnapBack(_ schedule: LiveMapAutoSnapBackStateMachine.Schedule) {
        cancelSnapBackTask()
        snapBackTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(schedule.delaySeconds))
            } catch {
                return
            }
            guard !Task.isCancelled, scenePhase == .active, isVisible else {
                return
            }
            guard let targetMode = snapBackStateMachine.fireTimer(
                generation: schedule.generation,
                currentMode: trackingMode
            ) else {
                return
            }
            trackingMode = targetMode
            recenterToCurrentLocation(animated: true, forceDefaultZoom: false)
        }
    }

    private func cancelSnapBackTask() {
        snapBackTask?.cancel()
        snapBackTask = nil
    }

    private func restoreFollowOnResume() {
        cancelSnapBackTask()
        let resumedMode = snapBackStateMachine.handleVisibilityOrForegroundResume(currentMode: trackingMode)
        if trackingMode != resumedMode {
            trackingMode = resumedMode
        }
        if trackingMode != .free {
            recenterToCurrentLocation(animated: false, forceDefaultZoom: !hasCenteredInitially)
        }
    }

    private func syncStandbyLocationTracking() {
        let shouldTrackStandby = scenePhase == .active
            && isVisible
            && liveState.state == .idle
            && !InitialPermissionCoordinator.shared.shouldDeferStandbyLocation
        if shouldTrackStandby {
            if standbyDisplayCoordinate == nil,
               let cached = standbyTracker.latestSnapshot ?? standbyTracker.cachedRecentLocation() {
                handleStandbyLocationSnapshot(cached, isInitialCache: true)
            }
            standbyTracker.start()
            refreshStandbyWindIfEligible()
        } else {
            standbyTracker.stop()
            cancelStandbyWindFetch()
            if liveState.state != .idle {
                standbyHorizontalAccuracy = nil
            }
        }
    }

    private func cancelStandbyWindFetch() {
        windFetchTask?.cancel()
        windFetchTask = nil
    }

    private func refreshStandbyWindIfEligible() {
        guard scenePhase == .active,
              isVisible,
              !liveState.state.isActiveSession,
              let coord = standbyWgs84Coordinate,
              CLLocationCoordinate2DIsValid(coord),
              let settings = windServerSettings,
              settings.hasConfiguredServer,
              let baseURL = settings.resolvedServerBaseURL else {
            return
        }
        let apiKey = settings.serverAPIKey
        let lat = coord.latitude
        let lon = coord.longitude

        windFetchTask?.cancel()
        windFetchTask = Task {
            let result = await StandbyWindService.shared.fetchWindIfNeeded(
                wgs84Latitude: lat,
                wgs84Longitude: lon,
                baseURL: baseURL,
                apiKey: apiKey
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !liveState.state.isActiveSession, isVisible else { return }
                if let result {
                    standbyWind = result
                }
            }
        }
    }

    private func handleStandbyLocationSnapshot(
        _ snapshot: ForegroundStandbyLocationTracker.Snapshot,
        isInitialCache: Bool = false
    ) {
        guard liveState.state == .idle else { return }

        standbyHorizontalAccuracy = snapshot.horizontalAccuracy
        standbyWgs84Coordinate = snapshot.coordinate
        let displayCoord = LiveMapCameraController.displayCoordinate(fromWgs84: snapshot.coordinate)
        standbyDisplayCoordinate = displayCoord
        refreshStandbyWindIfEligible()

        guard scenePhase == .active, trackingMode != .free else { return }
        guard isInitialCache || ForegroundStandbyLocationPolicy.canFollowStandbyLocation(
            horizontalAccuracy: snapshot.horizontalAccuracy
        ) else {
            return
        }

        if !hasCenteredInitially {
            recenterToCurrentLocation(animated: false, forceDefaultZoom: true)
        } else {
            #if !canImport(MAMapKit)
            if LiveMapCameraController.shouldForceSnapRecenter(
                trackingMode: trackingMode,
                cameraCenter: cameraHeadingModel.lastCamera?.centerCoordinate,
                targetDisplayCoordinate: displayCoord,
                driftThresholdMeters: LiveMapCameraController.realtimeFollowThresholdMeters
            ) {
                recenterToCurrentLocation(animated: true, forceDefaultZoom: false)
            }
            #endif
        }
    }
}

/// 顶部极简浮层子视图：骑行活跃态完全不读取 `liveState.gpsHorizontalAccuracy`，待命态右侧仅在有效风况时静默展示风向胶囊。
private struct TopLeftLiveMapOverlayView: View {
    let liveState: LiveRideState
    let standbyHorizontalAccuracy: Double?
    let standbyWind: StandbyWindSnapshot?
    let isScreenLocked: Bool
    let onLockScreen: () -> Void
    let onLockedTap: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack {
            HStack(spacing: 6) {
                if liveState.state.isActiveSession {
                    topLeftLockButton
                    if !isScreenLocked {
                        topLeftSettingsButton
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                    Spacer()
                } else {
                    StandbyGpsCapsuleView(
                        liveState: liveState,
                        standbyHorizontalAccuracy: standbyHorizontalAccuracy
                    )
                    Spacer(minLength: 8)
                    if let standbyWind {
                        StandbyWindCapsuleView(wind: standbyWind)
                            .transition(.opacity)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isScreenLocked)
            .animation(.easeInOut(duration: 0.22), value: standbyWind)
            .padding(.horizontal, 14)
            .padding(.top, 6)

            Spacer()
        }
    }

    private var topLeftSettingsButton: some View {
        Button {
            HapticFeedback.light()
            onOpenSettings()
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(VeloPalette.primaryText)
                .veloFloatingGlassCircle(diameter: 40)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress)
        .accessibilityLabel("打开设置")
    }

    private var topLeftLockButton: some View {
        Button {
            if isScreenLocked {
                onLockedTap()
            } else {
                onLockScreen()
            }
        } label: {
            Image(systemName: isScreenLocked ? "lock.fill" : "lock.open")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isScreenLocked ? VeloPalette.statusAmber : VeloPalette.primaryText)
                .veloFloatingGlassCircle(diameter: 40)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress)
        .accessibilityLabel(isScreenLocked ? "屏幕已锁定，长按底部解锁" : "锁定防误触")
    }
}

/// 待命态 GPS 定位胶囊叶视图：仅在非骑行态挂载，待命精度已就绪时短路跳过 `liveState.gpsHorizontalAccuracy` 观测。
private struct StandbyGpsCapsuleView: View {
    let liveState: LiveRideState
    let standbyHorizontalAccuracy: Double?

    private var isGpsReady: Bool {
        if ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: standbyHorizontalAccuracy) {
            return true
        }
        return ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: liveState.gpsHorizontalAccuracy)
    }

    var body: some View {
        Group {
            if !isGpsReady {
                HStack(spacing: 6) {
                    Circle()
                        .fill(VeloPalette.statusAmber)
                        .frame(width: 6, height: 6)

                    Text("定位中")
                        .font(.system(size: 12, weight: .semibold, design: .default))
                        .foregroundStyle(VeloPalette.primaryText)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .veloFloatingGlassCapsule()
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: isGpsReady)
    }
}

/// 待命态极简实时风向风速胶囊：仅在待命态且风况有效时挂载，骑行中或离线完全隐藏。
private struct StandbyWindCapsuleView: View {
    let wind: StandbyWindSnapshot

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.up")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(VeloPalette.athleticBlue)
                .rotationEffect(.degrees(wind.arrowRotationDegrees))

            Text(wind.compactPillText)
                .font(.system(size: 12, weight: .semibold, design: .default).monospacedDigit())
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .veloFloatingGlassCapsule()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("当前风况 \(wind.compactPillText)")
    }
}

#Preview {
    let state = LiveRideState()
    state.state = .riding
    state.currentSpeed = 28.6 / 3.6
    state.movingTime = 1842
    state.totalDistance = 14_250
    state.currentHeartRate = 152
    state.heartRateSignalStatus = .active
    state.currentPower = 198
    state.totalElevationGain = 245

    return LiveRideMapView(
        liveState: state,
        headingTracker: CompassHeadingTracker(),
        standbyTracker: ForegroundStandbyLocationTracker(),
        is3DEnabled: .constant(false),
        isScreenLocked: false,
        bottomInset: 260
    )
}

//
//  RideDetailView.swift
//  VeloPro
//
//  Strava 1:1 骑行详情页（全出血交互地图 + 三段式可拖拽白色 Sheet + 四大独立实心面积图 + 极简通栏分段表）：
//  - 全出血 GPU 矢量轨迹地图直通状态栏，配悬浮圆形 `<` / `⋯` / 图层 / `3D` / `▶` 动态回放按钮
//  - 确定性三段式 Sheet 手势状态机（收起态 105pt / 默认半开态 44%:56% / 全屏展开态顶栏导航）：
//    - 任何时刻点击 `<` / `v` 强制取消未完成拖拽、归零临时偏移、收起键盘，杜绝半截悬空卡死
//    - 展开态顶部整条导航栏随时可下拉收起；内容区滚回顶部（offsetY <= 1）继续下拉无缝接力收起，不抢断纵向滚动与图表横滑
//    - 逐帧拖拽状态严格隔离在轻量 `RideDetailSheetStage` 中，拖拽每帧地图（80 段 `MapPolyline`）与 4 张 `Swift Charts` 0 重绘
//

import CoreLocation
import Foundation
import Observation
import SwiftData
import SwiftUI
import UIKit

/// 骑行详情页三段式可拖拽 Sheet 档位。
nonisolated enum RideDetailSheetDetent: Int, CaseIterable, Equatable, Sendable {
    /// 档位 1：收起态（底部仅露约 105pt 显示时间地点与标题，上方约 85% 全屏沉浸浏览地图）。
    case collapsed = 0
    /// 档位 2：默认半开态（上方约 44% 地图，下方约 56% 极简白色详情摘要）。
    case medium = 1
    /// 档位 3：全屏展开态（顶满屏幕并出现通栏导航，内部无阻滞纵向滚动全部图表与分段）。
    case expanded = 2
}

/// 三段式 Sheet 几何定位与速度惯性吸附纯逻辑（`nonisolated Sendable`，支持单元测试）。
nonisolated enum RideDetailSheetLayout: Sendable {
    static let collapsedContentHeight: CGFloat = 105.0
    static let mediumMapRatio: CGFloat = 0.44
    static let rubberBandFactor: CGFloat = 0.22

    /// 计算指定档位对应的 Sheet 顶部 Y 坐标（相对物理屏幕顶部）。
    static func topY(
        for detent: RideDetailSheetDetent,
        totalHeight: CGFloat,
        safeBottom: CGFloat
    ) -> CGFloat {
        let safeHeight = max(totalHeight, 480.0)
        let mediumY = safeHeight * mediumMapRatio
        let collapsedY = max(mediumY + 120.0, safeHeight - (collapsedContentHeight + max(0, safeBottom)))

        switch detent {
        case .expanded:
            return 0.0
        case .medium:
            return mediumY
        case .collapsed:
            return collapsedY
        }
    }

    /// 计算叠加拖拽偏移量并施加越界阻尼后的有效 Sheet 顶部 Y 坐标。
    static func effectiveY(
        for detent: RideDetailSheetDetent,
        dragTranslation: CGFloat,
        totalHeight: CGFloat,
        safeBottom: CGFloat
    ) -> CGFloat {
        let expandedY = topY(for: .expanded, totalHeight: totalHeight, safeBottom: safeBottom)
        let collapsedY = topY(for: .collapsed, totalHeight: totalHeight, safeBottom: safeBottom)
        let baseY = topY(for: detent, totalHeight: totalHeight, safeBottom: safeBottom)
        let rawY = baseY + dragTranslation

        if rawY < expandedY {
            return expandedY + (rawY - expandedY) * rubberBandFactor
        }
        if rawY > collapsedY {
            return collapsedY + (rawY - collapsedY) * rubberBandFactor
        }
        return rawY
    }

    /// 结合拖拽位移与系统速度预测位移，计算松手后应吸附的目标档位。
    static func targetDetent(
        from currentDetent: RideDetailSheetDetent,
        translationY: CGFloat,
        predictedEndTranslationY: CGFloat,
        totalHeight: CGFloat,
        safeBottom: CGFloat
    ) -> RideDetailSheetDetent {
        if abs(translationY) < 8.0 && abs(predictedEndTranslationY) < 36.0 {
            return currentDetent
        }

        let baseY = topY(for: currentDetent, totalHeight: totalHeight, safeBottom: safeBottom)
        let expandedY = topY(for: .expanded, totalHeight: totalHeight, safeBottom: safeBottom)
        let mediumY = topY(for: .medium, totalHeight: totalHeight, safeBottom: safeBottom)
        let collapsedY = topY(for: .collapsed, totalHeight: totalHeight, safeBottom: safeBottom)

        // 融合实际落点与速度惯性落点，兼顾轻推切档与快速甩动跨档
        let projectedY = baseY + predictedEndTranslationY * 0.65 + translationY * 0.35

        let candidates: [(RideDetailSheetDetent, CGFloat)] = [
            (.expanded, expandedY),
            (.medium, mediumY),
            (.collapsed, collapsedY),
        ]

        let closest = candidates.min { lhs, rhs in
            abs(lhs.1 - projectedY) < abs(rhs.1 - projectedY)
        }?.0 ?? currentDetent

        return closest
    }
}

/// Sheet 拖拽手势来源（顶部导航/拖拽区 vs 内容滚动区，严格互斥避免双写竞争）。
nonisolated enum RideDetailSheetDragSource: Equatable, Sendable {
    case header
    case body
}

/// 拖拽方向锁定状态（用于保护 `NavigationStack` 左侧边缘返回与图表水平拖动）。
nonisolated enum RideDetailSheetAxisLock: Equatable, Sendable {
    case undecided
    case vertical
    case rejected
}

/// 一次档位提交或强制复位后的副作用指令。
nonisolated struct RideDetailSheetCommitOutcome: Equatable, Sendable {
    let previousDetent: RideDetailSheetDetent
    let detent: RideDetailSheetDetent
    let didChangeDetent: Bool
    let didCancelActiveDrag: Bool
    let shouldRefitCamera: Bool
    let shouldStopPlayback: Bool
    let shouldResetScrollToTop: Bool
    let shouldDismissKeyboard: Bool
}

/// 骑行详情页三段式 Sheet 纯逻辑交互状态机（`nonisolated Sendable`，防卡死不变量可完整单测）：
/// - 任何时刻未在拖拽时，`dragTranslation == 0` 且 `isScrollPullHandoffActive == false`；
/// - 点击 `<` / `v` 时立即归零偏移、抑制仍在进行的旧触摸直到抬手，绝不卡在半截错位状态；
/// - 展开态顶部整条头部随时可拉，内容区仅在 `scrollOffsetY <= 1` 且向下垂直拖拽时无缝接力拉下。
nonisolated struct RideDetailSheetStateMachine: Equatable, Sendable {
    static let scrollTopTolerance: CGFloat = 1.0
    static let leftEdgeBackGuardWidth: CGFloat = 24.0
    static let axisDecisionDistance: CGFloat = 6.0

    private(set) var detent: RideDetailSheetDetent
    private(set) var dragTranslation: CGFloat = 0
    private(set) var isDragging: Bool = false
    private(set) var isScrollPullHandoffActive: Bool = false
    private(set) var activeSource: RideDetailSheetDragSource?
    private(set) var axisLock: RideDetailSheetAxisLock = .undecided
    private(set) var handoffOriginTranslationY: CGFloat?
    private(set) var didObserveScrolledDownInGesture: Bool = false
    private(set) var isCurrentGestureSuppressed: Bool = false

    init(initialDetent: RideDetailSheetDetent = .medium) {
        self.detent = initialDetent
    }

    /// 防卡死核心不变量：非活跃拖拽态下严禁残留任何临时偏移或滚动接管标志。
    var hasZeroResidualOffset: Bool {
        !isDragging && dragTranslation == 0 && !isScrollPullHandoffActive
    }

    /// 计算当前 Sheet 顶部有效 Y 坐标。
    func effectiveSheetY(totalHeight: CGFloat, safeBottom: CGFloat) -> CGFloat {
        RideDetailSheetLayout.effectiveY(
            for: detent,
            dragTranslation: dragTranslation,
            totalHeight: totalHeight,
            safeBottom: safeBottom
        )
    }

    /// 处理拖拽手势变化事件；当本帧首次进入活跃拖拽态时返回 `true`（通知视图收起键盘）。
    @discardableResult
    mutating func dragChanged(
        source: RideDetailSheetDragSource,
        startLocationX: CGFloat,
        translationX: CGFloat,
        translationY: CGFloat,
        scrollOffsetY: CGFloat,
        isChartScrubbing: Bool
    ) -> Bool {
        guard !isCurrentGestureSuppressed else { return false }

        if let currentOwner = activeSource, currentOwner != source {
            return false
        }

        if source == .body && isChartScrubbing && !isDragging {
            activeSource = source
            axisLock = .rejected
            return false
        }

        if activeSource == nil {
            activeSource = source
            axisLock = .undecided
            handoffOriginTranslationY = nil
            didObserveScrolledDownInGesture = (
                source == .body
                    && detent == .expanded
                    && scrollOffsetY > Self.scrollTopTolerance
            )
        }

        if axisLock == .rejected {
            return false
        }

        if axisLock == .undecided {
            let absX = abs(translationX)
            let absY = abs(translationY)
            if max(absX, absY) < Self.axisDecisionDistance {
                return false
            }

            // 保护 NavigationStack 左边缘侧滑返回
            if startLocationX <= Self.leftEdgeBackGuardWidth
                && translationX > 0
                && absX >= absY * 0.75 {
                axisLock = .rejected
                return false
            }

            // 保护图表水平拖动与横向手势：非明显纵向位移立即拒收
            let horizontalRejectRatio: CGFloat = source == .body ? 0.85 : 1.0
            if absX >= absY * horizontalRejectRatio {
                axisLock = .rejected
                return false
            }

            axisLock = .vertical
        }

        switch source {
        case .header:
            let didJustStart = !isDragging
            isDragging = true
            dragTranslation = translationY
            return didJustStart

        case .body:
            if detent != .expanded {
                let didJustStart = !isDragging
                isDragging = true
                dragTranslation = translationY
                return didJustStart
            }

            // 展开态内容区：已接力则持续跟随手指；否则仅在滚回顶部且向下拉时接力
            if isScrollPullHandoffActive {
                let origin = handoffOriginTranslationY ?? 0
                dragTranslation = translationY - origin
                return false
            }

            if scrollOffsetY > Self.scrollTopTolerance {
                didObserveScrolledDownInGesture = true
                dragTranslation = 0
                isDragging = false
                return false
            }

            if translationY > 0 {
                isScrollPullHandoffActive = true
                isDragging = true
                let origin: CGFloat = didObserveScrolledDownInGesture ? translationY : 0
                handoffOriginTranslationY = origin
                dragTranslation = max(0, translationY - origin)
                return true
            }

            // 在顶部向上推以向下浏览正文：不抢断 ScrollView
            return false
        }
    }

    /// 处理拖拽正常松手，按速度惯性吸附至目标档位并彻底清零临时状态。
    mutating func dragEnded(
        source: RideDetailSheetDragSource,
        translationY: CGFloat,
        predictedEndTranslationY: CGFloat,
        totalHeight: CGFloat,
        safeBottom: CGFloat
    ) -> RideDetailSheetCommitOutcome? {
        if isCurrentGestureSuppressed {
            if activeSource == nil || activeSource == source {
                resetTransientState(keepSuppressed: false)
            }
            return nil
        }

        if let currentOwner = activeSource, currentOwner != source {
            return nil
        }

        guard isDragging else {
            resetTransientState(keepSuppressed: false)
            return nil
        }

        let origin = handoffOriginTranslationY ?? 0
        let effectiveTranslationY = translationY - origin
        let effectivePredictedY = predictedEndTranslationY - origin

        let previous = detent
        let next = RideDetailSheetLayout.targetDetent(
            from: previous,
            translationY: effectiveTranslationY,
            predictedEndTranslationY: effectivePredictedY,
            totalHeight: totalHeight,
            safeBottom: safeBottom
        )

        detent = next
        resetTransientState(keepSuppressed: false)

        let didChange = next != previous
        return RideDetailSheetCommitOutcome(
            previousDetent: previous,
            detent: next,
            didChangeDetent: didChange,
            didCancelActiveDrag: false,
            shouldRefitCamera: didChange && next != .expanded,
            shouldStopPlayback: next == .expanded,
            shouldResetScrollToTop: previous == .expanded && next != .expanded,
            shouldDismissKeyboard: false
        )
    }

    /// 处理系统外部中断（如 `NavigationStack` 侧滑返回、弹窗打断或 `@GestureState` 复位），防止半途偏移残留。
    mutating func cancelGestureExternally(source: RideDetailSheetDragSource) -> RideDetailSheetCommitOutcome? {
        if let currentOwner = activeSource, currentOwner != source {
            return nil
        }

        let hadDirtyOffset = isDragging || dragTranslation != 0 || isScrollPullHandoffActive
        resetTransientState(keepSuppressed: false)

        guard hadDirtyOffset else { return nil }
        return RideDetailSheetCommitOutcome(
            previousDetent: detent,
            detent: detent,
            didChangeDetent: false,
            didCancelActiveDrag: true,
            shouldRefitCamera: false,
            shouldStopPlayback: false,
            shouldResetScrollToTop: false,
            shouldDismissKeyboard: false
        )
    }

    /// 点击展开态左上角 `v` 收起按钮：立即强制取消半途拖拽、归零偏移、收起键盘并切至半开态。
    mutating func tapCollapseButton(isGestureCurrentlyAlive: Bool = false) -> RideDetailSheetCommitOutcome {
        let previous = detent
        let hadActiveDrag = isDragging || dragTranslation != 0 || isScrollPullHandoffActive || activeSource != nil
        detent = .medium
        resetTransientState(keepSuppressed: isGestureCurrentlyAlive)

        return RideDetailSheetCommitOutcome(
            previousDetent: previous,
            detent: .medium,
            didChangeDetent: previous != .medium,
            didCancelActiveDrag: hadActiveDrag,
            shouldRefitCamera: true,
            shouldStopPlayback: false,
            shouldResetScrollToTop: previous == .expanded,
            shouldDismissKeyboard: true
        )
    }

    /// 点击左上角 `<` 返回按钮：立即强制取消半途拖拽、归零偏移、停止回放并收起键盘。
    mutating func tapBackButton(isGestureCurrentlyAlive: Bool = false) -> RideDetailSheetCommitOutcome {
        let previous = detent
        let hadActiveDrag = isDragging || dragTranslation != 0 || isScrollPullHandoffActive || activeSource != nil
        resetTransientState(keepSuppressed: isGestureCurrentlyAlive)

        return RideDetailSheetCommitOutcome(
            previousDetent: previous,
            detent: previous,
            didChangeDetent: false,
            didCancelActiveDrag: hadActiveDrag,
            shouldRefitCamera: false,
            shouldStopPlayback: true,
            shouldResetScrollToTop: false,
            shouldDismissKeyboard: true
        )
    }

    /// 点击收起态顶部拖拽条：归零偏移并平滑展开至半开态。
    mutating func tapCollapsedHeader(isGestureCurrentlyAlive: Bool = false) -> RideDetailSheetCommitOutcome? {
        guard detent == .collapsed else { return nil }
        let hadActiveDrag = isDragging || dragTranslation != 0 || isScrollPullHandoffActive || activeSource != nil
        detent = .medium
        resetTransientState(keepSuppressed: isGestureCurrentlyAlive)

        return RideDetailSheetCommitOutcome(
            previousDetent: .collapsed,
            detent: .medium,
            didChangeDetent: true,
            didCancelActiveDrag: hadActiveDrag,
            shouldRefitCamera: true,
            shouldStopPlayback: false,
            shouldResetScrollToTop: false,
            shouldDismissKeyboard: true
        )
    }

    private mutating func resetTransientState(keepSuppressed: Bool) {
        dragTranslation = 0
        isDragging = false
        isScrollPullHandoffActive = false
        activeSource = nil
        axisLock = .undecided
        handoffOriginTranslationY = nil
        didObserveScrolledDownInGesture = false
        isCurrentGestureSuppressed = keepSuppressed
    }
}

/// 图表游标联动轻量状态对象（仅地图游标订阅，图表拖动时不触发外层详情页与其他 3 张图表重绘）。
@MainActor
@Observable
private final class RideDetailScrubState {
    var selectedPoint: TrackPoint?

    var isScrubbing: Bool {
        selectedPoint != nil
    }
}

/// 标题编辑防拖拽误触纯逻辑守卫（`nonisolated Sendable`，支持单元测试）：
/// 拖拽活跃期及松手后短冷却窗口内（250ms）拒绝响应标题编辑按钮的残余抬手点击。
nonisolated struct RideDetailTitleEditGuard: Equatable, Sendable {
    static let postDragCooldownSeconds: TimeInterval = 0.25

    private(set) var isSheetDragging: Bool = false
    private(set) var lastDragEndedAt: Date?

    mutating func dragBegan() {
        isSheetDragging = true
    }

    mutating func dragEnded(at now: Date = Date()) {
        isSheetDragging = false
        lastDragEndedAt = now
    }

    func canBeginTitleEdit(at now: Date = Date()) -> Bool {
        guard !isSheetDragging else { return false }
        if let lastDragEndedAt, now.timeIntervalSince(lastDragEndedAt) < Self.postDragCooldownSeconds {
            return false
        }
        return true
    }
}

/// 非观察型交互守卫盒：供 120Hz 抽屉手势写入拖拽起止时间戳，零 SwiftUI 视图刷新开销。
@MainActor
private final class RideDetailInteractionGuardBox {
    private var titleEditGuard = RideDetailTitleEditGuard()

    func markDragBegan() {
        titleEditGuard.dragBegan()
    }

    func markDragEnded(at now: Date = Date()) {
        titleEditGuard.dragEnded(at: now)
    }

    func canBeginTitleEdit(at now: Date = Date()) -> Bool {
        titleEditGuard.canBeginTitleEdit(at: now)
    }
}

/// 非观察型 `ScrollView` 实时偏移盒：供 `onScrollGeometryChange` 120Hz 写入，零 SwiftUI 视图刷新开销。
@MainActor
private final class RideDetailScrollMetricsBox {
    var contentOffsetY: CGFloat = 0
}

// MARK: - 骑行详情页主协调视图（仅持有数据与已落定档位，完全不订阅逐帧拖拽偏移）

struct RideDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore

    let ride: RideRecord
    let trackStore: any TrackFileStoreProtocol
    let gpxExporter: any GPXExportServiceProtocol
    let syncService: any RideSyncServiceProtocol
    let locationResolver: any RideLocationResolving
    let analysisService: any RideAnalysisServiceProtocol
    let postWorkoutHeartRateFetcher: any PostWorkoutHeartRateFetching

    @State private var analytics: RideAnalyticsSnapshot = .empty
    @State private var analyticsVersion = 0
    @State private var resolvedHeartRateZoneSeconds: [String: TimeInterval]
    @State private var resolvedDisplayMetrics: RideDisplayMetrics
    @State private var resolvedGearUsageSummary: RideGearUsageSummary?
    @State private var hasHeartRateData = false
    @State private var isLoadingTrack = true
    @State private var trackLoadFailed = false
    @State private var postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    @State private var hasResolvedPostWorkoutRecovery = false
    @State private var scrubState = RideDetailScrubState()

    // 地图与回放控制状态（60Hz 回放状态隔离在独立的 RideRoutePlaybackModel 中，RideDetailView.body 绝不观测其逐帧属性）
    @State private var selectedColorMode: RouteColorMode = .speed
    @State private var isSatelliteEnabled = false
    @State private var is3DEnabled = false
    @State private var playbackModel = RideRoutePlaybackModel()
    @State private var cameraFitTrigger = 0

    // 仅记录已落定的 Sheet 档位（拖拽期间绝不改动，确保地图层 0 重绘）
    @State private var committedSheetDetent: RideDetailSheetDetent = .medium
    @State private var safeInsets = EdgeInsets()
    @State private var titleEditResetTrigger = 0
    @State private var interactionGuard = RideDetailInteractionGuardBox()

    // GPX 导出、海报工坊与裁剪弹窗
    @State private var isExportingGPX = false
    @State private var exportedShareItem: ExportedGPXShareItem?
    @State private var pendingCleanupGPXFileURL: URL?
    @State private var exportErrorMessage: String?
    @State private var isPresentingCropSheet = false
    @State private var isPresentingPosterStudio = false

    init(
        ride: RideRecord,
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        gpxExporter: any GPXExportServiceProtocol = GPXExporter(),
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        locationResolver: any RideLocationResolving = RideLocationResolver.shared,
        analysisService: any RideAnalysisServiceProtocol = RideAnalysisService.shared,
        postWorkoutHeartRateFetcher: any PostWorkoutHeartRateFetching = HealthKitWorkoutService.shared
    ) {
        self.ride = ride
        self.trackStore = trackStore
        self.gpxExporter = gpxExporter
        self.syncService = syncService
        self.locationResolver = locationResolver
        self.analysisService = analysisService
        self.postWorkoutHeartRateFetcher = postWorkoutHeartRateFetcher
        _resolvedHeartRateZoneSeconds = State(
            initialValue: HeartRateZoneCodec.normalize(ride.heartRateZoneSeconds)
        )
        _resolvedDisplayMetrics = State(
            initialValue: RideAnalyticsSnapshot.empty.resolvedDisplayMetrics(
                persistedAverageSpeed: ride.averageMovingSpeed,
                persistedMaxSpeed: ride.maxSpeed,
                persistedAverageHeartRate: ride.averageHeartRate,
                persistedMaxHeartRate: ride.maxHeartRate,
                persistedAveragePower: ride.averagePower,
                persistedNormalizedPower: ride.normalizedPowerWatts,
                persistedMaxPower: ride.maxPower,
                persistedAverageCadence: ride.averageCadence,
                persistedMaxCadence: ride.maxCadence
            )
        )
    }

    private var shouldShowRideAnalysisSection: Bool {
        guard ride.syncStatus != .localOnly else { return false }
        return !RideRecord.shouldExcludeFromCloudSync(
            totalDistance: ride.totalDistance,
            movingTime: ride.movingTime,
            trackPointCount: ride.trackPointCount
        )
    }

    private var effectiveColorMode: RouteColorMode {
        if selectedColorMode == .heartRate && !hasHeartRateData {
            return .speed
        }
        return selectedColorMode
    }

    var body: some View {
        Color.clear
            .onGeometryChange(for: EdgeInsets.self) { proxy in
                proxy.safeAreaInsets
            } action: { newInsets in
                guard safeInsets != newInsets else { return }
                let hadSafeTop = safeInsets.top > 0
                safeInsets = newInsets
                if !hadSafeTop && newInsets.top > 0 && !analytics.trackPoints.isEmpty {
                    cameraFitTrigger += 1
                }
            }
            .overlay {
                GeometryReader { screenProxy in
                    let totalWidth = screenProxy.size.width
                    let totalHeight = screenProxy.size.height
                    let safeTop = max(safeInsets.top, 0)
                    let safeBottom = max(safeInsets.bottom, 0)
                    let cameraBottomDetent: RideDetailSheetDetent = committedSheetDetent == .collapsed
                        ? .collapsed
                        : .medium
                    let cameraBottomInset = totalHeight - RideDetailSheetLayout.topY(
                        for: cameraBottomDetent,
                        totalHeight: totalHeight,
                        safeBottom: safeBottom
                    ) + 18.0
                    let cameraTopInset = safeTop + 62.0

                    ZStack(alignment: .top) {
                        // 1. 全出血交互地图层（完全隔离于 Sheet 逐帧拖拽，拖拽每帧 0 重绘）
                        RideDetailMapLayer(
                            trackPoints: analytics.trackPoints,
                            analyticsVersion: analyticsVersion,
                            maxHeartRate: settingsStore.settings.maxHeartRate,
                            restingHeartRate: settingsStore.settings.restingHeartRate,
                            colorMode: effectiveColorMode,
                            isSatelliteEnabled: isSatelliteEnabled,
                            is3DEnabled: is3DEnabled,
                            scrubState: scrubState,
                            isLoading: isLoadingTrack,
                            viewportSize: CGSize(width: totalWidth, height: totalHeight),
                            visibleTopInset: cameraTopInset,
                            visibleBottomInset: cameraBottomInset,
                            refitTrigger: cameraFitTrigger,
                            playbackModel: playbackModel
                        )
                        .frame(width: totalWidth, height: totalHeight)

                        // 2. 独立三段式拖拽舞台（仅此层订阅 120Hz 拖拽像素偏移；内容子视图以值透传 0 重绘）
                        RideDetailSheetStage(
                            totalWidth: totalWidth,
                            totalHeight: totalHeight,
                            safeTop: safeTop,
                            safeBottom: safeBottom,
                            cameraTopInset: cameraTopInset,
                            isLoadingTrack: isLoadingTrack,
                            trackLoadFailed: trackLoadFailed,
                            hasTrackPoints: !analytics.trackPoints.isEmpty,
                            canPlayRoute: !isLoadingTrack && analytics.trackPoints.count >= 2,
                            isSatelliteEnabled: $isSatelliteEnabled,
                            is3DEnabled: $is3DEnabled,
                            playbackModel: playbackModel,
                            scrubState: scrubState,
                            interactionGuard: interactionGuard,
                            isExportingGPX: isExportingGPX,
                            canCropRoute: !isLoadingTrack && analytics.trackPoints.count >= 4,
                            canExportGPX: !isLoadingTrack && !analytics.trackPoints.isEmpty,
                            hasHeartRateData: hasHeartRateData,
                            effectiveColorMode: effectiveColorMode,
                            onSelectColorMode: { mode in
                                selectedColorMode = mode
                            },
                            onRequestCrop: {
                                isPresentingCropSheet = true
                            },
                            onRequestSharePoster: {
                                playbackModel.stop()
                                isPresentingPosterStudio = true
                            },
                            onRequestExportGPX: {
                                Task {
                                    await exportGPX()
                                }
                            },
                            onRetryTrackLoad: {
                                Task {
                                    await loadTrackAnalytics()
                                    await resolveLocationNameIfNeeded()
                                }
                            },
                            onDismissRequested: {
                                playbackModel.stop()
                                dismiss()
                            },
                            onCancelTitleEdit: {
                                titleEditResetTrigger += 1
                            },
                            onDetentCommitted: { outcome in
                                committedSheetDetent = outcome.detent
                                if outcome.shouldStopPlayback {
                                    playbackModel.stop()
                                }
                                if outcome.shouldRefitCamera {
                                    cameraFitTrigger += 1
                                }
                            },
                            sheetContent: RideDetailSheetContentView(
                                ride: ride,
                                analytics: analytics,
                                analyticsVersion: analyticsVersion,
                                displayMetrics: resolvedDisplayMetrics,
                                gearUsageSummary: resolvedGearUsageSummary,
                                heartRateZoneSeconds: resolvedHeartRateZoneSeconds,
                                settings: settingsStore.settings,
                                postWorkoutRecovery: postWorkoutRecovery,
                                hasResolvedPostWorkoutRecovery: hasResolvedPostWorkoutRecovery,
                                shouldShowRideAnalysisSection: shouldShowRideAnalysisSection,
                                isLoadingTrack: isLoadingTrack,
                                totalWidth: totalWidth,
                                safeBottom: safeBottom,
                                syncService: syncService,
                                analysisService: analysisService,
                                titleEditResetTrigger: titleEditResetTrigger,
                                interactionGuard: interactionGuard,
                                onRefreshPostWorkoutRecovery: {
                                    await refreshPostWorkoutHeartRateRecoveryIfMissing()
                                },
                                onSelectPoint: { point in
                                    scrubState.selectedPoint = point
                                }
                            )
                        )
                    }
                    .frame(width: totalWidth, height: totalHeight, alignment: .top)
                }
                .ignoresSafeArea()
            }
            .toolbarVisibility(.hidden, for: .tabBar)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $isPresentingCropSheet) {
                RideCropView(
                    ride: ride,
                    trackPoints: analytics.trackPoints,
                    trackStore: trackStore,
                    syncService: syncService
                ) {
                    Task {
                        await loadTrackAnalytics()
                        await resolveLocationNameIfNeeded()
                    }
                }
            }
            .fullScreenCover(isPresented: $isPresentingPosterStudio) {
                RideShareStudioView(
                    ride: ride,
                    trackPoints: analytics.trackPoints,
                    trackStore: trackStore,
                    syncService: syncService
                )
            }
            .sheet(item: $exportedShareItem, onDismiss: {
                if let urlToClean = pendingCleanupGPXFileURL {
                    pendingCleanupGPXFileURL = nil
                    GPXExporter.cleanupTemporaryExportedFile(at: urlToClean)
                }
            }) { item in
                GPXActivityShareSheet(fileURL: item.url)
            }
            .alert(
                "导出 GPX",
                isPresented: Binding(
                    get: { exportErrorMessage != nil },
                    set: { isPresented in
                        if !isPresented {
                            exportErrorMessage = nil
                        }
                    }
                )
            ) {
                Button("确定", role: .cancel) {
                    exportErrorMessage = nil
                }
            } message: {
                Text(exportErrorMessage ?? "")
            }
            .task(id: ride.id) {
                async let recoveryTask: Void = loadPostWorkoutHeartRateRecovery()
                await loadTrackAnalytics()
                await resolveLocationNameIfNeeded()
                await recoveryTask
            }
            .onChange(of: settingsStore.settings) { _, newSettings in
                Task {
                    await recomputeHeartRateZones(settings: newSettings)
                }
            }
    }

    // MARK: - 异步轨迹分析、心率区间预计算与逆地理编码回写

    private func loadTrackAnalytics() async {
        isLoadingTrack = true
        trackLoadFailed = false
        scrubState.selectedPoint = nil
        playbackModel.stop()

        let relativePath = ride.trackFileRelativePath
        let canonicalPath = trackStore.relativePath(for: ride.id)
        let expectedTrackCount = ride.trackPointCount
        let store = trackStore
        let settings = settingsStore.settings
        let persistedZoneSeconds = ride.heartRateZoneSeconds
        let persistedAverageSpeed = ride.averageMovingSpeed
        let persistedMaxSpeed = ride.maxSpeed
        let persistedAverageHeartRate = ride.averageHeartRate
        let persistedMaxHeartRate = ride.maxHeartRate
        let persistedAveragePower = ride.averagePower
        let persistedNormalizedPower = ride.normalizedPowerWatts
        let persistedMaxPower = ride.maxPower
        let persistedAverageCadence = ride.averageCadence
        let persistedMaxCadence = ride.maxCadence

        var loadedPoints = await Task.detached(priority: .userInitiated) { () -> [TrackPoint]? in
            if !relativePath.isEmpty,
               let points = try? await store.loadTrackPoints(relativePath: relativePath),
               (!points.isEmpty || expectedTrackCount == 0) {
                return points
            }
            if canonicalPath != relativePath,
               let points = try? await store.loadTrackPoints(relativePath: canonicalPath),
               (!points.isEmpty || expectedTrackCount == 0) {
                return points
            }
            return nil
        }.value

        let needsRemoteFetch = loadedPoints == nil || (loadedPoints?.isEmpty == true && expectedTrackCount > 0)
        if needsRemoteFetch, settings.hasConfiguredServer {
            do {
                loadedPoints = try await syncService.fetchTracksIfNeeded(
                    for: ride,
                    settings: settings
                )
            } catch {
                guard !Task.isCancelled else { return }
                trackLoadFailed = true
            }
        }

        guard !Task.isCancelled else { return }

        let pointsToAnalyze = loadedPoints ?? []
        let computed = await Task.detached(priority: .userInitiated) {
            let snapshot = RideAnalyticsSnapshot.build(from: pointsToAnalyze)
            let zones = HeartRateZoneAnalyzer.resolveZoneSeconds(
                persisted: persistedZoneSeconds,
                trackPoints: snapshot.trackPoints,
                settings: settings
            )
            let metrics = snapshot.resolvedDisplayMetrics(
                persistedAverageSpeed: persistedAverageSpeed,
                persistedMaxSpeed: persistedMaxSpeed,
                persistedAverageHeartRate: persistedAverageHeartRate,
                persistedMaxHeartRate: persistedMaxHeartRate,
                persistedAveragePower: persistedAveragePower,
                persistedNormalizedPower: persistedNormalizedPower,
                persistedMaxPower: persistedMaxPower,
                persistedAverageCadence: persistedAverageCadence,
                persistedMaxCadence: persistedMaxCadence
            )
            let hasHR = RouteColorizer.hasHeartRateData(in: snapshot.trackPoints)
            let gearSummary = RideGearAnalyticsProcessor.analyze(
                trackPoints: snapshot.trackPoints,
                fallbackDrivetrain: settings.di2DrivetrainConfig
            )
            return (snapshot, zones, metrics, hasHR, gearSummary)
        }.value

        guard !Task.isCancelled else { return }
        analytics = computed.0
        resolvedHeartRateZoneSeconds = computed.1
        resolvedDisplayMetrics = computed.2
        hasHeartRateData = computed.3
        resolvedGearUsageSummary = computed.4
        analyticsVersion += 1
        isLoadingTrack = false
    }

    private func recomputeHeartRateZones(settings: RideSettings) async {
        let persisted = ride.heartRateZoneSeconds
        let points = analytics.trackPoints
        let updated = await Task.detached(priority: .userInitiated) {
            let zones = HeartRateZoneAnalyzer.resolveZoneSeconds(
                persisted: persisted,
                trackPoints: points,
                settings: settings
            )
            let gearSummary = RideGearAnalyticsProcessor.analyze(
                trackPoints: points,
                fallbackDrivetrain: settings.di2DrivetrainConfig
            )
            return (zones, gearSummary)
        }.value
        guard !Task.isCancelled else { return }
        resolvedHeartRateZoneSeconds = updated.0
        resolvedGearUsageSummary = updated.1
    }

    /// 异步读取骑行结束后 0~3 分钟的 HealthKit 心率恢复数据（无数据或未授权时静默为 `nil`）。
    private func loadPostWorkoutHeartRateRecovery() async {
        hasResolvedPostWorkoutRecovery = false
        postWorkoutRecovery = nil

        let fetched = await postWorkoutHeartRateFetcher.fetchPostWorkoutHeartRateRecovery(
            endDate: ride.endDate
        )
        guard !Task.isCancelled else { return }
        postWorkoutRecovery = fetched
        hasResolvedPostWorkoutRecovery = true
    }

    /// 供骑行分析“重试”或手动刷新在 `postWorkoutRecovery == nil` 时重新查询一次 HealthKit 训练后恢复心率。
    private func refreshPostWorkoutHeartRateRecoveryIfMissing() async -> PostWorkoutHeartRateRecovery? {
        if let existing = postWorkoutRecovery {
            return existing
        }
        let fetched = await postWorkoutHeartRateFetcher.fetchPostWorkoutHeartRateRecovery(
            endDate: ride.endDate
        )
        guard !Task.isCancelled else { return nil }
        if let fetched {
            postWorkoutRecovery = fetched
        }
        hasResolvedPostWorkoutRecovery = true
        return fetched ?? postWorkoutRecovery
    }

    /// 当 `ride.locationName` 尚未缓存时，按骑行起点原始 WGS-84 坐标异步后台逆地理编码并静默回写保存。
    private func resolveLocationNameIfNeeded() async {
        let existing = ride.locationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard existing.isEmpty else { return }
        guard let origin = analytics.trackPoints.first else { return }

        let resolved = await locationResolver.resolveLocationName(
            latitude: origin.latitude,
            longitude: origin.longitude
        )
        guard !Task.isCancelled,
              let resolved = resolved?.trimmingCharacters(in: .whitespacesAndNewlines),
              !resolved.isEmpty else {
            return
        }

        _ = await RideLocationPersistenceCoordinator.persistAndSyncLocationName(
            resolved,
            for: ride,
            modelContext: modelContext,
            settings: settingsStore.settings,
            syncService: syncService
        )
    }

    private func exportGPX() async {
        guard !isExportingGPX else { return }
        guard !analytics.trackPoints.isEmpty else {
            exportErrorMessage = "暂无有效轨迹，无法导出。"
            return
        }

        isExportingGPX = true
        defer { isExportingGPX = false }

        let payload = ride.makeUploadPayload(trackPoints: analytics.trackPoints)
        let exporter = gpxExporter

        do {
            let fileURL = try await Task.detached(priority: .userInitiated) {
                try await exporter.exportGPXFile(for: payload)
            }.value
            guard !Task.isCancelled else {
                GPXExporter.cleanupTemporaryExportedFile(at: fileURL)
                return
            }
            pendingCleanupGPXFileURL = fileURL
            exportedShareItem = ExportedGPXShareItem(url: fileURL)
        } catch {
            guard !Task.isCancelled else { return }
            exportErrorMessage = "导出失败，请重试。"
        }
    }
}

// MARK: - 独立地图隔离层（不订阅任何 Sheet 拖拽状态，仅响应轨迹加载、档位落定与图表游标）

private struct RideDetailMapLayer: View {
    let trackPoints: [TrackPoint]
    let analyticsVersion: Int
    let maxHeartRate: Int
    let restingHeartRate: Int
    let colorMode: RouteColorMode
    let isSatelliteEnabled: Bool
    let is3DEnabled: Bool
    let scrubState: RideDetailScrubState
    let isLoading: Bool
    let viewportSize: CGSize
    let visibleTopInset: CGFloat
    let visibleBottomInset: CGFloat
    let refitTrigger: Int
    let playbackModel: RideRoutePlaybackModel

    var body: some View {
        RideRouteMapView(
            trackPoints: trackPoints,
            analyticsVersion: analyticsVersion,
            maxHeartRate: maxHeartRate,
            restingHeartRate: restingHeartRate,
            colorMode: colorMode,
            isSatelliteEnabled: isSatelliteEnabled,
            is3DEnabled: is3DEnabled,
            selectedPoint: scrubState.selectedPoint,
            isLoading: isLoading,
            viewportSize: viewportSize,
            visibleTopInset: visibleTopInset,
            visibleBottomInset: visibleBottomInset,
            refitTrigger: refitTrigger,
            playbackModel: playbackModel
        )
    }
}

// MARK: - 独立三段式拖拽舞台（仅此层响应 120Hz 拖拽像素位移，内容与地图 0 重绘）

private enum RideDetailSheetStageMetrics {
    static let scrollTopAnchorID = "rideDetailScrollTopAnchor"
    static let collapsedHeaderHeight: CGFloat = 24.0
    static let sheetSpringAnimation: Animation = .spring(response: 0.36, dampingFraction: 0.86)
}

private struct RideDetailSheetStage<SheetContent: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    let totalWidth: CGFloat
    let totalHeight: CGFloat
    let safeTop: CGFloat
    let safeBottom: CGFloat
    let cameraTopInset: CGFloat
    let isLoadingTrack: Bool
    let trackLoadFailed: Bool
    let hasTrackPoints: Bool
    let canPlayRoute: Bool

    @Binding var isSatelliteEnabled: Bool
    @Binding var is3DEnabled: Bool
    let playbackModel: RideRoutePlaybackModel
    let scrubState: RideDetailScrubState
    let interactionGuard: RideDetailInteractionGuardBox

    let isExportingGPX: Bool
    let canCropRoute: Bool
    let canExportGPX: Bool
    let hasHeartRateData: Bool
    let effectiveColorMode: RouteColorMode

    let onSelectColorMode: @MainActor (RouteColorMode) -> Void
    let onRequestCrop: @MainActor () -> Void
    let onRequestSharePoster: @MainActor () -> Void
    let onRequestExportGPX: @MainActor () -> Void
    let onRetryTrackLoad: @MainActor () -> Void
    let onDismissRequested: @MainActor () -> Void
    let onCancelTitleEdit: @MainActor () -> Void
    let onDetentCommitted: @MainActor (RideDetailSheetCommitOutcome) -> Void
    let sheetContent: SheetContent

    @State private var sheetMachine = RideDetailSheetStateMachine(initialDetent: .medium)
    @State private var scrollMetrics = RideDetailScrollMetricsBox()
    @State private var scrollToTopToken = 0

    // @GestureState 在手势被系统取消、侧滑返回或按钮打断时必然自动归位 false，彻底杜绝残留偏移
    @GestureState private var isHeaderDragAlive = false
    @GestureState private var isBodyDragAlive = false

    private var isAnyDragGestureAlive: Bool {
        isHeaderDragAlive || isBodyDragAlive
    }

    var body: some View {
        let mediumY = RideDetailSheetLayout.topY(
            for: .medium,
            totalHeight: totalHeight,
            safeBottom: safeBottom
        )
        let effectiveSheetY = sheetMachine.effectiveSheetY(
            totalHeight: totalHeight,
            safeBottom: safeBottom
        )

        // 0.0（半开/收起态） -> 1.0（全屏展开态）
        let expandProgress = min(max(1.0 - (effectiveSheetY / max(1.0, mediumY)), 0.0), 1.0)
        let mapChromeOpacity = max(0.0, 1.0 - expandProgress * 1.85)
        let expandedNavOpacity = max(0.0, (expandProgress - 0.55) / 0.45)

        let expandedHeaderHeight = safeTop + 52.5
        let currentHeaderHeight = RideDetailSheetStageMetrics.collapsedHeaderHeight
            + (expandedHeaderHeight - RideDetailSheetStageMetrics.collapsedHeaderHeight) * expandProgress
        // ScrollView 视口高度恒定为展开态可视高度，拖拽每帧仅通过 offset 平移，零布局重算
        let scrollViewportHeight = max(200.0, totalHeight - expandedHeaderHeight)
        let cornerRadius = 24.0 * (1.0 - expandProgress)
        let sheetShape = UnevenRoundedRectangle(
            topLeadingRadius: cornerRadius,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: cornerRadius,
            style: .continuous
        )

        ZStack(alignment: .top) {
            // 云端轨迹加载失败重试浮层（居中于可见地图带）
            if trackLoadFailed && !isLoadingTrack && !hasTrackPoints {
                trackLoadFailedOverlay
                    .position(
                        x: totalWidth * 0.5,
                        y: (cameraTopInset + max(cameraTopInset + 80.0, effectiveSheetY)) * 0.5
                    )
                    .opacity(mapChromeOpacity)
                    .allowsHitTesting(mapChromeOpacity > 0.15)
            }

            // 地图悬浮圆形控制按钮层（< / 回放浮条 / ⋯ / 图层 / 3D / ▶）
            mapFloatingControlsOverlay(
                effectiveSheetY: effectiveSheetY,
                chromeOpacity: mapChromeOpacity
            )

            // 三段式可拖拽 Sheet：Header 与 ScrollView 为非重叠兄弟层，严格隔离手势与布局
            ZStack(alignment: .top) {
                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical, showsIndicators: sheetMachine.detent == .expanded) {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.clear
                                .frame(height: 0)
                                .id(RideDetailSheetStageMetrics.scrollTopAnchorID)

                            sheetContent
                        }
                    }
                    .onScrollGeometryChange(for: CGFloat.self) { geo in
                        geo.contentOffset.y + geo.contentInsets.top
                    } action: { _, newOffset in
                        scrollMetrics.contentOffsetY = newOffset
                    }
                    .scrollDisabled(
                        sheetMachine.detent != .expanded
                            || sheetMachine.isScrollPullHandoffActive
                    )
                    .onChange(of: scrollToTopToken) { _, _ in
                        scrollMetrics.contentOffsetY = 0
                        scrollProxy.scrollTo(RideDetailSheetStageMetrics.scrollTopAnchorID, anchor: .top)
                    }
                }
                .clipped()
                .frame(width: totalWidth, height: scrollViewportHeight, alignment: .top)
                .offset(y: currentHeaderHeight)
                .simultaneousGesture(makeSheetDragGesture(source: .body))

                sheetHeaderBar(
                    currentHeaderHeight: currentHeaderHeight,
                    expandProgress: expandProgress,
                    expandedNavOpacity: expandedNavOpacity
                )
                .simultaneousGesture(makeSheetDragGesture(source: .header))
            }
            .frame(width: totalWidth, height: totalHeight, alignment: .top)
            .background {
                sheetShape
                    .fill(VeloPalette.detailCanvas)
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.09),
                        radius: 14,
                        x: 0,
                        y: -4
                    )
            }
            .clipShape(sheetShape)
            .offset(y: effectiveSheetY)
        }
        .frame(width: totalWidth, height: totalHeight, alignment: .top)
        .onChange(of: isHeaderDragAlive) { _, alive in
            if !alive {
                handleExternalGestureCancellation(source: .header)
            }
        }
        .onChange(of: isBodyDragAlive) { _, alive in
            if !alive {
                handleExternalGestureCancellation(source: .body)
            }
        }
    }

    // MARK: - 顶部拖拽条与展开态通栏导航（整个头部随时可直接下拉收起）

    private func sheetHeaderBar(
        currentHeaderHeight: CGFloat,
        expandProgress: CGFloat,
        expandedNavOpacity: Double
    ) -> some View {
        ZStack(alignment: .bottom) {
            // 半开/收起态：顶部居中 36×4pt 浅灰拖拽横条
            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.secondary.opacity(0.34))
                    .frame(width: 36, height: 4)
                    .padding(.top, 10)
                    .padding(.bottom, 10)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .opacity(max(0.0, 1.0 - expandedNavOpacity * 1.4))
            .allowsHitTesting(sheetMachine.detent == .collapsed && expandedNavOpacity <= 0.15)
            .onTapGesture {
                handleCollapsedHeaderTap()
            }

            // 全屏展开态：干净通栏导航（左圆 v 收起按钮 / 居中“骑行” / 右圆 ⋯ 菜单）
            if expandProgress > 0.35 {
                expandedNavigationHeader
                    .opacity(expandedNavOpacity)
                    .allowsHitTesting(expandedNavOpacity > 0.15)
            }
        }
        .frame(width: totalWidth, height: currentHeaderHeight, alignment: .bottom)
        .background(VeloPalette.detailCanvas)
        .contentShape(Rectangle())
    }

    private var expandedNavigationHeader: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("骑行")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)

                HStack(alignment: .center) {
                    Button {
                        handleCollapseButtonTap()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(VeloPalette.detailCardBackground)
                                .frame(width: 38, height: 38)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                                .offset(y: 0.5)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起详情面板")

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        sharePosterButton(diameter: 38, useFloatingChrome: false)
                        moreMenuButton(diameter: 38, useFloatingChrome: false)
                    }
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            .padding(.top, safeTop)

            HairlineDivider(axis: .horizontal)
                .opacity(0.45)
        }
        .background(VeloPalette.detailCanvas)
    }

    // MARK: - 地图悬浮圆形控制按钮层

    private func mapFloatingControlsOverlay(
        effectiveSheetY: CGFloat,
        chromeOpacity: Double
    ) -> some View {
        let topBarY = safeTop + 8.0
        let buttonDiameter: CGFloat = 42.0
        let playDiameter: CGFloat = 46.0
        let rightStackBottomY = topBarY + buttonDiameter + 12.0 + buttonDiameter + 10.0 + buttonDiameter
        let rawPlayTopY = effectiveSheetY - 16.0 - playDiameter
        let playTopY = max(rightStackBottomY + 12.0, rawPlayTopY)
        let playOpacity = rawPlayTopY < rightStackBottomY ? 0.0 : chromeOpacity

        return ZStack(alignment: .topLeading) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    handleBackButtonTap()
                } label: {
                    floatingCircleSurface(diameter: buttonDiameter) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)
                            .offset(x: -1)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")

                Spacer(minLength: 4)

                RideDetailPlaybackTelemetryPillView(
                    playbackModel: playbackModel,
                    surfaceFill: floatingSurfaceFill,
                    surfaceStroke: floatingSurfaceStroke,
                    shadowColor: floatingShadowColor
                )

                Spacer(minLength: 4)

                HStack(spacing: 8) {
                    sharePosterButton(diameter: buttonDiameter, useFloatingChrome: true)
                    moreMenuButton(diameter: buttonDiameter, useFloatingChrome: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, topBarY)
            .opacity(chromeOpacity)

            VStack(spacing: 10) {
                Button {
                    HapticFeedback.light()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isSatelliteEnabled.toggle()
                    }
                } label: {
                    floatingCircleSurface(
                        diameter: buttonDiameter,
                        isHighlighted: isSatelliteEnabled
                    ) {
                        Image(systemName: "square.2.layers.3d")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isSatelliteEnabled ? VeloPalette.cyclingOrange : Color.primary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSatelliteEnabled ? "切换为标准地图" : "切换为卫星混合图")

                Button {
                    HapticFeedback.light()
                    is3DEnabled.toggle()
                } label: {
                    floatingCircleSurface(
                        diameter: buttonDiameter,
                        isHighlighted: is3DEnabled
                    ) {
                        Text("3D")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(is3DEnabled ? VeloPalette.cyclingOrange : Color.primary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(is3DEnabled ? "关闭 3D 视角" : "开启 3D 俯仰视角")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, 16)
            .padding(.top, topBarY + buttonDiameter + 12.0)
            .opacity(chromeOpacity)

            RideDetailPlaybackToggleButtonView(
                playbackModel: playbackModel,
                canPlayRoute: canPlayRoute,
                diameter: playDiameter,
                surfaceFill: floatingSurfaceFill,
                surfaceStroke: floatingSurfaceStroke,
                shadowColor: floatingShadowColor
            )
            .opacity(canPlayRoute ? playOpacity : playOpacity * 0.45)
            .position(
                x: totalWidth - 16.0 - playDiameter * 0.5,
                y: playTopY + playDiameter * 0.5
            )
        }
        .allowsHitTesting(chromeOpacity > 0.15)
    }

    private func floatingCircleSurface<Content: View>(
        diameter: CGFloat,
        isHighlighted: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack {
            Circle()
                .fill(floatingSurfaceFill)
                .frame(width: diameter, height: diameter)
                .overlay(
                    Circle()
                        .strokeBorder(
                            isHighlighted ? VeloPalette.cyclingOrange.opacity(0.65) : floatingSurfaceStroke,
                            lineWidth: isHighlighted ? 1.25 : 0.5
                        )
                )
                .shadow(color: floatingShadowColor, radius: 8, x: 0, y: 2)

            content()
        }
    }

    private var floatingSurfaceFill: Color {
        colorScheme == .dark
            ? Color(red: 28.0 / 255.0, green: 28.0 / 255.0, blue: 30.0 / 255.0).opacity(0.92)
            : Color.white.opacity(0.94)
    }

    private var floatingSurfaceStroke: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.06)
    }

    private var floatingShadowColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.45)
            : Color.black.opacity(0.12)
    }

    private func sharePosterButton(diameter: CGFloat, useFloatingChrome: Bool) -> some View {
        Button {
            HapticFeedback.light()
            dismissKeyboardAndTitleEdit()
            onRequestSharePoster()
        } label: {
            if useFloatingChrome {
                floatingCircleSurface(diameter: diameter) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .offset(y: -1)
                }
            } else {
                ZStack {
                    Circle()
                        .fill(VeloPalette.detailCardBackground)
                        .frame(width: diameter, height: diameter)
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .offset(y: -1)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("分享海报")
    }

    private func moreMenuButton(diameter: CGFloat, useFloatingChrome: Bool) -> some View {
        Group {
            if isExportingGPX {
                Group {
                    if useFloatingChrome {
                        floatingCircleSurface(diameter: diameter) {
                            ProgressView()
                                .controlSize(.small)
                        }
                    } else {
                        ZStack {
                            Circle()
                                .fill(VeloPalette.detailCardBackground)
                                .frame(width: diameter, height: diameter)
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
            } else {
                Menu {
                    Button {
                        dismissKeyboardAndTitleEdit()
                        onRequestSharePoster()
                    } label: {
                        Label("分享海报", systemImage: "photo.on.rectangle.angled")
                    }

                    Button {
                        onRequestExportGPX()
                    } label: {
                        Label("导出 GPX 轨迹", systemImage: "square.and.arrow.up")
                    }
                    .disabled(!canExportGPX)

                    Button {
                        onRequestCrop()
                    } label: {
                        Label("裁剪路线", systemImage: "scissors")
                    }
                    .disabled(!canCropRoute)

                    Divider()

                    Section("轨迹着色") {
                        ForEach(RouteColorMode.allCases) { mode in
                            let isDisabled = (mode == .heartRate && !hasHeartRateData)
                            Button {
                                guard !isDisabled else { return }
                                HapticFeedback.light()
                                onSelectColorMode(mode)
                            } label: {
                                if effectiveColorMode == mode && !isDisabled {
                                    Label(mode.displayName, systemImage: "checkmark")
                                } else {
                                    Text(mode == .heartRate && !hasHeartRateData ? "\(mode.displayName) · 无心率" : mode.displayName)
                                }
                            }
                            .disabled(isDisabled)
                        }
                    }
                } label: {
                    if useFloatingChrome {
                        floatingCircleSurface(diameter: diameter) {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                    } else {
                        ZStack {
                            Circle()
                                .fill(VeloPalette.detailCardBackground)
                                .frame(width: diameter, height: diameter)
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                }
                .accessibilityLabel("更多操作")
            }
        }
    }

    private var trackLoadFailedOverlay: some View {
        VStack(spacing: 10) {
            Image(systemName: "icloud.slash")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.secondary)

            Text("轨迹加载失败")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            Button("重试") {
                onRetryTrackLoad()
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(VeloPalette.cyclingOrange)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(VeloPalette.cyclingOrange.opacity(0.12), in: Capsule())
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .background(floatingSurfaceFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: floatingShadowColor, radius: 10, x: 0, y: 3)
    }

    // MARK: - 拖拽手势与防卡死交互动作

    private func makeSheetDragGesture(source: RideDetailSheetDragSource) -> some Gesture {
        let aliveBinding = source == .header ? $isHeaderDragAlive : $isBodyDragAlive

        return DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating(aliveBinding) { _, state, _ in
                state = true
            }
            .onChanged { value in
                let didBeginDragging = sheetMachine.dragChanged(
                    source: source,
                    startLocationX: value.startLocation.x,
                    translationX: value.translation.width,
                    translationY: value.translation.height,
                    scrollOffsetY: scrollMetrics.contentOffsetY,
                    isChartScrubbing: scrubState.isScrubbing
                )
                if didBeginDragging {
                    interactionGuard.markDragBegan()
                    dismissKeyboardAndTitleEdit()
                }
            }
            .onEnded { value in
                let wasDragging = sheetMachine.isDragging
                var nextMachine = sheetMachine
                guard let outcome = nextMachine.dragEnded(
                    source: source,
                    translationY: value.translation.height,
                    predictedEndTranslationY: value.predictedEndTranslation.height,
                    totalHeight: totalHeight,
                    safeBottom: safeBottom
                ) else {
                    if wasDragging {
                        interactionGuard.markDragEnded()
                    }
                    sheetMachine = nextMachine
                    return
                }

                interactionGuard.markDragEnded()
                if outcome.didChangeDetent {
                    HapticFeedback.light()
                }
                withAnimation(RideDetailSheetStageMetrics.sheetSpringAnimation) {
                    sheetMachine = nextMachine
                }
                applyCommitSideEffects(outcome)
            }
    }

    private func handleExternalGestureCancellation(source: RideDetailSheetDragSource) {
        let wasDragging = sheetMachine.isDragging
        var nextMachine = sheetMachine
        guard let outcome = nextMachine.cancelGestureExternally(source: source) else {
            if wasDragging {
                interactionGuard.markDragEnded()
            }
            if nextMachine != sheetMachine {
                sheetMachine = nextMachine
            }
            return
        }
        interactionGuard.markDragEnded()
        withAnimation(RideDetailSheetStageMetrics.sheetSpringAnimation) {
            sheetMachine = nextMachine
        }
        applyCommitSideEffects(outcome)
    }

    private func handleCollapseButtonTap() {
        HapticFeedback.light()
        dismissKeyboardAndTitleEdit()
        var nextMachine = sheetMachine
        let outcome = nextMachine.tapCollapseButton(isGestureCurrentlyAlive: isAnyDragGestureAlive)
        withAnimation(RideDetailSheetStageMetrics.sheetSpringAnimation) {
            sheetMachine = nextMachine
        }
        applyCommitSideEffects(outcome)
    }

    private func handleBackButtonTap() {
        HapticFeedback.light()
        dismissKeyboardAndTitleEdit()
        var nextMachine = sheetMachine
        let outcome = nextMachine.tapBackButton(isGestureCurrentlyAlive: isAnyDragGestureAlive)
        sheetMachine = nextMachine
        applyCommitSideEffects(outcome)
        onDismissRequested()
    }

    private func handleCollapsedHeaderTap() {
        var nextMachine = sheetMachine
        guard let outcome = nextMachine.tapCollapsedHeader(isGestureCurrentlyAlive: isAnyDragGestureAlive) else {
            return
        }
        HapticFeedback.light()
        dismissKeyboardAndTitleEdit()
        withAnimation(RideDetailSheetStageMetrics.sheetSpringAnimation) {
            sheetMachine = nextMachine
        }
        applyCommitSideEffects(outcome)
    }

    private func applyCommitSideEffects(_ outcome: RideDetailSheetCommitOutcome) {
        if outcome.shouldResetScrollToTop {
            scrollToTopToken += 1
        }
        if outcome.didChangeDetent || outcome.shouldRefitCamera || outcome.shouldStopPlayback {
            onDetentCommitted(outcome)
        }
    }

    private func dismissKeyboardAndTitleEdit() {
        onCancelTitleEdit()
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}

// MARK: - 独立 60Hz 路线回放悬浮子视图（彻底隔离外层 RideDetailView 与 RideDetailSheetStage）

/// 顶部回放悬浮读数 HUD：唯一观测 `playbackModel.metrics`（60Hz）的最小文本胶囊。
private struct RideDetailPlaybackTelemetryPillView: View {
    let playbackModel: RideRoutePlaybackModel
    let surfaceFill: Color
    let surfaceStroke: Color
    let shadowColor: Color

    var body: some View {
        if playbackModel.isPlaying, let metrics = playbackModel.metrics {
            HStack(spacing: 8) {
                Circle()
                    .fill(VeloPalette.cyclingOrange)
                    .frame(width: 7, height: 7)

                Text("\(RideMetricsFormatter.distanceKm(metrics.distanceMeters)) km")
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)

                Text("·")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)

                Text("\(RideMetricsFormatter.speedKmh(metrics.speedMps)) km/h")
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(surfaceFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(surfaceStroke, lineWidth: 0.5)
            )
            .shadow(color: shadowColor, radius: 8, x: 0, y: 2)
            .allowsHitTesting(false)
            .transition(.opacity.combined(with: .scale(scale: 0.94)))
        }
    }
}

/// 右下角回放播放/暂停圆形按钮：仅观测低频 `playbackModel.isPlaying`。
private struct RideDetailPlaybackToggleButtonView: View {
    let playbackModel: RideRoutePlaybackModel
    let canPlayRoute: Bool
    let diameter: CGFloat
    let surfaceFill: Color
    let surfaceStroke: Color
    let shadowColor: Color

    var body: some View {
        let isPlaying = playbackModel.isPlaying

        Button {
            guard canPlayRoute else { return }
            HapticFeedback.light()
            withAnimation(.easeInOut(duration: 0.18)) {
                playbackModel.toggle()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(surfaceFill)
                    .frame(width: diameter, height: diameter)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isPlaying ? VeloPalette.cyclingOrange.opacity(0.65) : surfaceStroke,
                                lineWidth: isPlaying ? 1.25 : 0.5
                            )
                    )
                    .shadow(color: shadowColor, radius: 8, x: 0, y: 2)

                if isPlaying {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(VeloPalette.cyclingOrange)
                } else {
                    Image(systemName: "play")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.primary)
                        .offset(x: 1.5)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!canPlayRoute)
        .accessibilityLabel(isPlaying ? "停止路线回放" : "播放路线动态回放")
    }
}

// MARK: - 独立 Sheet 滚动内容层（完全不感知拖拽像素偏移，拖拽每帧 4 张 Swift Charts 0 重绘）

private struct RideDetailSheetContentView: View {
    let ride: RideRecord
    let analytics: RideAnalyticsSnapshot
    let analyticsVersion: Int
    let displayMetrics: RideDisplayMetrics
    let gearUsageSummary: RideGearUsageSummary?
    let heartRateZoneSeconds: [String: TimeInterval]
    let settings: RideSettings
    let postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    let hasResolvedPostWorkoutRecovery: Bool
    let shouldShowRideAnalysisSection: Bool
    let isLoadingTrack: Bool
    let totalWidth: CGFloat
    let safeBottom: CGFloat
    let syncService: any RideSyncServiceProtocol
    let analysisService: any RideAnalysisServiceProtocol
    let titleEditResetTrigger: Int
    let interactionGuard: RideDetailInteractionGuardBox
    let onRefreshPostWorkoutRecovery: @MainActor () async -> PostWorkoutHeartRateRecovery?
    let onSelectPoint: @MainActor (TrackPoint?) -> Void

    private var metaLineText: String {
        let dateTime = RideMetricsFormatter.detailDateTime(ride.startDate)
        if let location = RideMetricsFormatter.cleanedLocationName(ride.locationName) {
            return "\(dateTime) · \(location)"
        }
        return dateTime
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            editorialSummarySection
                .padding(.top, 12)

            if shouldShowRideAnalysisSection {
                RideAIReportSectionView(
                    ride: ride,
                    analysisService: analysisService,
                    postWorkoutRecovery: postWorkoutRecovery,
                    hasResolvedPostWorkoutRecovery: hasResolvedPostWorkoutRecovery,
                    gearUsageSummary: gearUsageSummary,
                    onRefreshPostWorkoutRecovery: onRefreshPostWorkoutRecovery
                )
            }

            RideSplitsView(
                splits: analytics.splits,
                isLoading: isLoadingTrack
            )

            if let gearUsageSummary {
                RideGearUsageCardView(summary: gearUsageSummary)
            }

            RideAnalysisChartView(
                ride: ride,
                analytics: analytics,
                analyticsVersion: analyticsVersion,
                precomputedDisplayMetrics: displayMetrics,
                heartRateZoneSeconds: heartRateZoneSeconds,
                settings: settings,
                postWorkoutRecovery: postWorkoutRecovery,
                isLoading: isLoadingTrack,
                onSelectPoint: onSelectPoint
            )
        }
        .padding(.horizontal, 16)
        .frame(width: totalWidth, alignment: .leading)
        .padding(.bottom, safeBottom + 40)
    }

    private var editorialSummarySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(metaLineText)
                .font(.system(size: 13, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)

            RideDetailTitleRowView(
                ride: ride,
                syncService: syncService,
                resetTrigger: titleEditResetTrigger,
                interactionGuard: interactionGuard
            )
            .padding(.horizontal, 4)
            .padding(.top, 10)

            RideDetailCard(innerPadding: 18) {
                coreMetricsGrid
            }
            .padding(.top, 18)
        }
    }

    private var coreMetricsGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 16, alignment: .center),
            GridItem(.flexible(), spacing: 16, alignment: .center),
        ]

        let validPowerWatts: String? = {
            guard let power = displayMetrics.averagePower, power.isFinite, power > 0 else { return nil }
            return RideMetricsFormatter.powerWatts(power)
        }()

        return LazyVGrid(columns: columns, alignment: .center, spacing: 24) {
            centeredCoreMetricCell(label: "距离") {
                VeloMetricValueText(
                    value: RideMetricsFormatter.distanceKm(ride.totalDistance),
                    unit: "km",
                    valueFontSize: 24
                )
            }

            centeredCoreMetricCell(label: "爬升海拔") {
                VeloMetricValueText(
                    value: RideMetricsFormatter.elevationMeters(ride.totalElevationGain),
                    unit: "m",
                    valueFontSize: 24
                )
            }

            centeredCoreMetricCell(label: "移动时间") {
                VeloMetricValueText(
                    segments: RideMetricsFormatter.stravaFeedDurationSegments(ride.movingTime),
                    valueFontSize: 24
                )
            }

            centeredCoreMetricCell(label: "平均功率") {
                if let validPowerWatts {
                    VeloMetricValueText(
                        value: validPowerWatts,
                        unit: "W",
                        valueFontSize: 24
                    )
                } else {
                    VeloMetricValueText(
                        value: "--",
                        valueFontSize: 24,
                        valueColor: VeloPalette.secondaryText.opacity(0.55)
                    )
                }
            }

            centeredCoreMetricCell(label: "平均速度") {
                VeloMetricValueText(
                    value: RideMetricsFormatter.speedKmh(ride.averageMovingSpeed),
                    unit: "km/h",
                    valueFontSize: 24
                )
            }

            centeredCoreMetricCell(label: "卡路里") {
                VeloMetricValueText(
                    value: RideMetricsFormatter.calories(ride.activeCalories),
                    unit: "千卡",
                    valueFontSize: 24
                )
            }

            if displayMetrics.averageCadence != nil
                || displayMetrics.maxCadence != nil
                || analytics.hasCadenceData {
                centeredCoreMetricCell(label: "平均踏频") {
                    if let avgCadence = displayMetrics.averageCadence {
                        VeloMetricValueText(
                            value: "\(avgCadence)",
                            unit: "RPM",
                            valueFontSize: 24
                        )
                    } else {
                        VeloMetricValueText(
                            value: "--",
                            valueFontSize: 24,
                            valueColor: VeloPalette.secondaryText.opacity(0.55)
                        )
                    }
                }

                centeredCoreMetricCell(label: "峰值踏频") {
                    if let maxCadence = displayMetrics.maxCadence {
                        VeloMetricValueText(
                            value: "\(maxCadence)",
                            unit: "RPM",
                            valueFontSize: 24
                        )
                    } else {
                        VeloMetricValueText(
                            value: "--",
                            valueFontSize: 24,
                            valueColor: VeloPalette.secondaryText.opacity(0.55)
                        )
                    }
                }
            }
        }
    }

    private func centeredCoreMetricCell<ValueContent: View>(
        label: String,
        @ViewBuilder value: () -> ValueContent
    ) -> some View {
        VStack(spacing: 5) {
            Text(label)
                .font(.system(size: 12, weight: .regular))
                .tracking(0.6)
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)

            value()
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

// MARK: - 独立内联标题编辑组件（键盘输入不触发地图与图表重绘）

private struct RideDetailTitleRowView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore

    let ride: RideRecord
    let syncService: any RideSyncServiceProtocol
    let resetTrigger: Int
    let interactionGuard: RideDetailInteractionGuardBox

    @State private var isEditingTitle = false
    @State private var draftTitle = ""
    @FocusState private var isTitleFieldFocused: Bool

    var body: some View {
        Group {
            if isEditingTitle {
                HStack(spacing: 10) {
                    TextField("骑行标题", text: $draftTitle)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isTitleFieldFocused)
                        .submitLabel(.done)
                        .onSubmit {
                            commitTitleEdit()
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 42)
                        .background(VeloPalette.detailCardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(VeloPalette.cyclingOrange, lineWidth: 1)
                        )

                    Button("完成") {
                        commitTitleEdit()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(VeloPalette.cyclingOrange)
                    .buttonStyle(.plain)

                    Button("取消") {
                        cancelTitleEdit()
                    }
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .buttonStyle(.plain)
                }
            } else {
                // 标题正文纯展示不绑点击，避免抽屉高频上下拖拽误触；右侧保留克制独立的单色编辑图标按钮
                HStack(alignment: .center, spacing: 8) {
                    Text(ride.title)
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        guard interactionGuard.canBeginTitleEdit() else { return }
                        HapticFeedback.light()
                        beginTitleEdit()
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText.opacity(0.72))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("编辑活动名称")
                }
            }
        }
        .onChange(of: resetTrigger) { _, _ in
            if isEditingTitle || isTitleFieldFocused {
                cancelTitleEdit()
            }
        }
    }

    private func beginTitleEdit() {
        draftTitle = ride.title
        isEditingTitle = true
        isTitleFieldFocused = true
    }

    private func cancelTitleEdit() {
        isTitleFieldFocused = false
        isEditingTitle = false
    }

    private func commitTitleEdit() {
        let trimmed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != ride.title {
            let previousUpdatedAt = ride.updatedAt
            let updateDate = Date()
            let shouldSyncRemotely = ride.syncStatus != .localOnly
                && !RideRecord.shouldExcludeFromCloudSync(
                    totalDistance: ride.totalDistance,
                    movingTime: ride.movingTime,
                    trackPointCount: ride.trackPointCount
                )
            ride.title = trimmed
            ride.updatedAt = updateDate
            if ride.syncStatus == .synced && shouldSyncRemotely {
                ride.syncStatus = .pendingUpload
            }
            try? modelContext.save()

            let settings = settingsStore.settings
            let rideID = ride.id
            let service = syncService
            Task { @MainActor in
                await RideRouteSnapshotStore.shared.rebindSnapshotsUpdatedAt(
                    for: rideID,
                    from: previousUpdatedAt,
                    to: updateDate
                )
                await RideAnalysisService.shared.rebindCachedReportUpdatedAt(for: rideID, to: updateDate)
                guard shouldSyncRemotely, settings.hasConfiguredServer else { return }
                let synced = await service.updateRemoteTitle(
                    rideID: rideID,
                    title: trimmed,
                    updatedAt: updateDate,
                    settings: settings
                )
                if synced,
                   !ride.isDeleted,
                   ride.modelContext != nil,
                   ride.updatedAt == updateDate {
                    ride.syncStatus = .synced
                    ride.syncedAt = Date()
                    try? modelContext.save()
                }
            }
        }
        isTitleFieldFocused = false
        isEditingTitle = false
    }
}

private struct ExportedGPXShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct GPXActivityShareSheet: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 低调的单行云端同步状态标记（供历史列表等页面复用）。
struct RideSyncStatusLabel: View {
    let status: RideSyncStatus

    private var iconName: String {
        switch status {
        case .localOnly: "internaldrive"
        case .pendingUpload: "icloud.and.arrow.up"
        case .synced: "checkmark.icloud"
        case .failed: "exclamationmark.icloud"
        }
    }

    private var tintColor: Color {
        switch status {
        case .localOnly, .pendingUpload:
            .secondary
        case .synced:
            VeloPalette.statusGreen
        case .failed:
            VeloPalette.statusAmber
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: .medium))
            Text(status.displayName)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(tintColor)
    }
}

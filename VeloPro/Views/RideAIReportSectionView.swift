//
//  RideAIReportSectionView.swift
//  VeloPro
//
//  v4 运动仪器简报风格“骑行分析”卡片（骨架加载态、3 列速览、对比微条、结构化洞察与行动建议）。
//

import Foundation
import Observation
import SwiftUI

/// 骑行分析远端加载模式（区分为空首载骨架与已有内容顶栏刷新）。
nonisolated enum RideAIReportLoadMode: Equatable, Sendable {
    case initial
    case refreshing
}

/// 骑行分析卡片唯一真实展示阶段（严格隔离“等待前置上下文”与“远端请求在途”，杜绝无在途任务时的假加载态）。
nonisolated enum RideAIReportDisplayPhase: Equatable, Sendable {
    case content(RideAnalysisReport)
    case waitingForContext
    case loadingInitial
    case failed(String)
    case idleNeedsRetry
}

/// 骑行分析加载状态机（`@MainActor @Observable`）：
/// - 使用代际令牌 `activeLoadToken` 统一收口 `.task(id:)` 自动加载与手动刷新/重试；
/// - 未完成 HealthKit 恢复心率查询时绝不写入 `activeLoadToken`，消除 `false -> true` 重入死锁；
/// - 发生 `.task(id:)` 重入或手动刷新接管时直接分配新令牌，旧任务 `defer`/取消绝不覆写或清空新任务状态。
@MainActor
@Observable
final class RideAIReportLoadController {
    private(set) var report: RideAnalysisReport?
    private(set) var activeLoadToken: UUID?
    private(set) var activeLoadMode: RideAIReportLoadMode?
    private(set) var errorMessage: String?
    private(set) var refreshFailedMessage: String?

    @ObservationIgnored private var activeLoadForceRefresh = false
    @ObservationIgnored private var activeLoadRideID: UUID?
    @ObservationIgnored private var manualLoadTask: Task<Void, Never>?

    init(initialReport: RideAnalysisReport? = nil) {
        self.report = initialReport
    }

    var isLoadingInitial: Bool {
        activeLoadToken != nil && activeLoadMode == .initial
    }

    var isRefreshing: Bool {
        activeLoadToken != nil && activeLoadMode == .refreshing
    }

    func displayPhase(hasResolvedPostWorkoutRecovery: Bool) -> RideAIReportDisplayPhase {
        if let report {
            return .content(report)
        }
        if isLoadingInitial {
            return .loadingInitial
        }
        if let errorMessage {
            return .failed(errorMessage)
        }
        if !hasResolvedPostWorkoutRecovery {
            return .waitingForContext
        }
        return .idleNeedsRetry
    }

    func cancelManualLoad() {
        manualLoadTask?.cancel()
        manualLoadTask = nil
    }

    func triggerManualLoad(
        ride: RideRecord,
        settings: RideSettings,
        analysisService: any RideAnalysisServiceProtocol,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
        hasResolvedPostWorkoutRecovery: Bool,
        gearUsageSummary: RideGearUsageSummary?,
        forceRefresh: Bool,
        shouldRefreshRecoveryIfNil: Bool,
        onRefreshPostWorkoutRecovery: (@MainActor () async -> PostWorkoutHeartRateRecovery?)? = nil
    ) {
        manualLoadTask?.cancel()
        manualLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.load(
                ride: ride,
                settings: settings,
                analysisService: analysisService,
                postWorkoutRecovery: postWorkoutRecovery,
                hasResolvedPostWorkoutRecovery: hasResolvedPostWorkoutRecovery,
                gearUsageSummary: gearUsageSummary,
                forceRefresh: forceRefresh,
                shouldRefreshRecoveryIfNil: shouldRefreshRecoveryIfNil,
                isManualTrigger: true,
                onRefreshPostWorkoutRecovery: onRefreshPostWorkoutRecovery
            )
        }
    }

    func load(
        ride: RideRecord,
        settings: RideSettings,
        analysisService: any RideAnalysisServiceProtocol,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
        hasResolvedPostWorkoutRecovery: Bool,
        gearUsageSummary: RideGearUsageSummary?,
        forceRefresh: Bool,
        shouldRefreshRecoveryIfNil: Bool = false,
        isManualTrigger: Bool = false,
        onRefreshPostWorkoutRecovery: (@MainActor () async -> PostWorkoutHeartRateRecovery?)? = nil
    ) async {
        let activeUserID = analysisService.currentUserID()
        let preservedForceRefresh = !isManualTrigger
            && activeLoadToken != nil
            && activeLoadForceRefresh
            && activeLoadRideID == ride.id
        let effectiveForceRefresh = forceRefresh || preservedForceRefresh

        if !isManualTrigger {
            cancelManualLoad()
        }

        if !effectiveForceRefresh && !shouldRefreshRecoveryIfNil {
            let initialFingerprint = RideAnalysisContextFingerprint(
                settings: settings,
                postWorkoutRecovery: postWorkoutRecovery,
                averageCadence: ride.averageCadence,
                maxCadence: ride.maxCadence,
                gearSummary: gearUsageSummary
            )
            // 1. 若当前内存展示报告已匹配用户、骑行 ID、v4 版本、更新时间与完整上下文指纹，直接保留避免闪烁
            if let current = report,
               current.rideID == ride.id,
               current.isValidCache(
                   forUserID: activeUserID,
                   rideUpdatedAt: ride.updatedAt,
                   expectedContextFingerprint: initialFingerprint
               ) {
                clearActiveLoadState()
                errorMessage = nil
                refreshFailedMessage = nil
                return
            }

            // 2. 通过后台 actor 异步水合当前用户本地 v4 缓存（零主线程磁盘 I/O）
            let cached = await analysisService.loadCachedReport(
                for: ride,
                settings: settings,
                postWorkoutRecovery: postWorkoutRecovery,
                gearUsageSummary: gearUsageSummary
            )
            guard !Task.isCancelled else { return }

            if let cached {
                clearActiveLoadState()
                report = cached
                errorMessage = nil
                refreshFailedMessage = nil
                return
            }

            // 3. 若路线裁剪、切换骑行或切换同步 ID，清理旧展示状态；若仅恢复心率就绪或心率基线变更，保留旧内容平滑静默刷新
            if let current = report,
               current.rideID != ride.id || !current.isValidCache(forUserID: activeUserID, rideUpdatedAt: ride.updatedAt) {
                report = nil
            }

            // 4. 尚未完成 HealthKit 训练后心率恢复查询时返回等待前置上下文就绪：
            //    绝不写入 activeLoadToken，确保 hasResolvedPostWorkoutRecovery 变为 true 时必定进入远端拉取。
            if !hasResolvedPostWorkoutRecovery {
                clearActiveLoadState()
                errorMessage = nil
                refreshFailedMessage = nil
                return
            }
        }

        // 5. 分配新一代请求令牌：无阻塞接管（supersede）旧在途任务，旧任务取消/收尾绝不污染新任务状态
        let token = UUID()
        let mode: RideAIReportLoadMode = (effectiveForceRefresh || report != nil) ? .refreshing : .initial
        activeLoadToken = token
        activeLoadMode = mode
        activeLoadForceRefresh = effectiveForceRefresh
        activeLoadRideID = ride.id
        if mode == .refreshing {
            refreshFailedMessage = nil
        } else {
            errorMessage = nil
            refreshFailedMessage = nil
        }

        defer {
            if activeLoadToken == token {
                clearActiveLoadState()
            }
        }

        // 6. 手动刷新或失败重试时，若当前恢复心率为 nil，先补查一次 HealthKit 恢复心率再发起请求
        var effectiveRecovery = postWorkoutRecovery
        if shouldRefreshRecoveryIfNil, effectiveRecovery == nil, let onRefreshPostWorkoutRecovery {
            if let refreshed = await onRefreshPostWorkoutRecovery() {
                effectiveRecovery = refreshed
            }
            guard !Task.isCancelled, activeLoadToken == token else { return }
        }

        do {
            let fetched = try await analysisService.fetchAnalysis(
                for: ride,
                settings: settings,
                forceRefresh: effectiveForceRefresh,
                postWorkoutRecovery: effectiveRecovery,
                gearUsageSummary: gearUsageSummary
            )
            guard !Task.isCancelled, activeLoadToken == token else { return }
            report = fetched
            errorMessage = nil
            refreshFailedMessage = nil
        } catch is CancellationError {
            return
        } catch let analysisError as RideAnalysisError {
            guard !Task.isCancelled, activeLoadToken == token else { return }
            if report != nil {
                refreshFailedMessage = analysisError.userFacingMessage
            } else {
                errorMessage = analysisError.userFacingMessage
            }
        } catch {
            guard !Task.isCancelled, activeLoadToken == token else { return }
            if report != nil {
                refreshFailedMessage = "刷新失败"
            } else {
                errorMessage = "暂无分析，请重试"
            }
        }
    }

    private func clearActiveLoadState() {
        activeLoadToken = nil
        activeLoadMode = nil
        activeLoadForceRefresh = false
        activeLoadRideID = nil
    }
}

struct RideAIReportSectionView: View {
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let ride: RideRecord
    let analysisService: any RideAnalysisServiceProtocol
    let postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    let hasResolvedPostWorkoutRecovery: Bool
    let gearUsageSummary: RideGearUsageSummary?
    let onRefreshPostWorkoutRecovery: (@MainActor () async -> PostWorkoutHeartRateRecovery?)?

    @State private var loadController: RideAIReportLoadController
    @State private var isExpanded = false
    @State private var hasAppearedVisuals = false
    @State private var hasExpandedVisuals = false
    @State private var isSkeletonPulsing = false

    @MainActor
    init(
        ride: RideRecord,
        analysisService: any RideAnalysisServiceProtocol = RideAnalysisService.shared,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil,
        hasResolvedPostWorkoutRecovery: Bool = true,
        gearUsageSummary: RideGearUsageSummary? = nil,
        onRefreshPostWorkoutRecovery: (@MainActor () async -> PostWorkoutHeartRateRecovery?)? = nil
    ) {
        self.ride = ride
        self.analysisService = analysisService
        self.postWorkoutRecovery = postWorkoutRecovery
        self.hasResolvedPostWorkoutRecovery = hasResolvedPostWorkoutRecovery
        self.gearUsageSummary = gearUsageSummary
        self.onRefreshPostWorkoutRecovery = onRefreshPostWorkoutRecovery
        let initialCached = analysisService.memoryCachedReportIfAvailable(for: ride)
        _loadController = State(initialValue: RideAIReportLoadController(initialReport: initialCached))
    }

    private var currentContextFingerprint: RideAnalysisContextFingerprint {
        RideAnalysisContextFingerprint(
            settings: settingsStore.settings,
            postWorkoutRecovery: postWorkoutRecovery,
            averageCadence: ride.averageCadence,
            maxCadence: ride.maxCadence,
            gearSummary: gearUsageSummary
        )
    }

    private var taskReloadKey: String {
        "\(analysisService.currentUserID())|\(ride.id.uuidString)|\(RideAnalysisReport.canonicalSecondStamp(ride.updatedAt))|\(hasResolvedPostWorkoutRecovery)|\(currentContextFingerprint.rawValue)"
    }

    var body: some View {
        let displayPhase = loadController.displayPhase(
            hasResolvedPostWorkoutRecovery: hasResolvedPostWorkoutRecovery
        )

        VStack(alignment: .leading, spacing: 10) {
            headerRow

            RideDetailCard {
                switch displayPhase {
                case .content(let report):
                    reportContent(report)
                        .transition(.opacity)
                case .waitingForContext, .loadingInitial:
                    loadingPlaceholderContent
                        .transition(.opacity)
                case .failed(let message):
                    inlineErrorRow(message: message)
                        .transition(.opacity)
                case .idleNeedsRetry:
                    inlineErrorRow(message: "暂无分析，请重试")
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: displayPhase)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: taskReloadKey) {
            await loadController.load(
                ride: ride,
                settings: settingsStore.settings,
                analysisService: analysisService,
                postWorkoutRecovery: postWorkoutRecovery,
                hasResolvedPostWorkoutRecovery: hasResolvedPostWorkoutRecovery,
                gearUsageSummary: gearUsageSummary,
                forceRefresh: false,
                shouldRefreshRecoveryIfNil: false,
                isManualTrigger: false,
                onRefreshPostWorkoutRecovery: onRefreshPostWorkoutRecovery
            )
        }
        .onDisappear {
            loadController.cancelManualLoad()
        }
    }

    // MARK: - 卡片外顶行：20pt Bold“骑行分析” + 右侧单色刷新按钮

    private var headerRow: some View {
        RideDetailSectionHeader("骑行分析") {
            Spacer(minLength: 8)

            if loadController.isRefreshing {
                ProgressView()
                    .controlSize(.mini)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("正在刷新骑行分析")
            } else if loadController.report != nil {
                Button {
                    HapticFeedback.light()
                    loadController.triggerManualLoad(
                        ride: ride,
                        settings: settingsStore.settings,
                        analysisService: analysisService,
                        postWorkoutRecovery: postWorkoutRecovery,
                        hasResolvedPostWorkoutRecovery: hasResolvedPostWorkoutRecovery,
                        gearUsageSummary: gearUsageSummary,
                        forceRefresh: true,
                        shouldRefreshRecoveryIfNil: true,
                        onRefreshPostWorkoutRecovery: onRefreshPostWorkoutRecovery
                    )
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(loadController.isLoadingInitial)
                .accessibilityLabel("重新生成骑行分析")
            }
        }
    }

    // MARK: - 语义色调映射（静默画布 × 鲜活运动语义色）

    private func toneColor(_ tone: RideAnalysisTone, neutralFallback: Color = VeloPalette.secondaryText) -> Color {
        switch tone {
        case .orange:
            return VeloPalette.intensityTempo
        case .green:
            return VeloPalette.athleticGreen
        case .blue:
            return VeloPalette.athleticBlue
        case .red:
            return VeloPalette.semanticHeartRate
        case .neutral:
            return neutralFallback
        }
    }

    private func toneTextColor(_ tone: RideAnalysisTone, neutralFallback: Color = VeloPalette.secondaryText) -> Color {
        switch tone {
        case .orange:
            return VeloPalette.amberText
        case .green:
            return VeloPalette.athleticGreen
        case .blue:
            return VeloPalette.athleticBlue
        case .red:
            return VeloPalette.semanticHeartRate
        case .neutral:
            return neutralFallback
        }
    }

    // MARK: - 第 2 层：默认展示态（定调顶行 + 3 列无框速览 + 精炼总评 + 核心微可视化）

    private func reportContent(_ report: RideAnalysisReport) -> some View {
        let headline = normalizedHeadline(from: report.tag)
        let weatherLine = report.weatherWindDisplayLine
        let quickStats = Array(report.visual.quickStats.prefix(3))
        let hasExpandableContent = hasExpandableDetails(report)

        return VStack(alignment: .leading, spacing: 0) {
            // 1. 顶行定调：6pt 语义状态圆点 + 17pt Bold 短标题
            if !headline.isEmpty {
                HStack(alignment: .center, spacing: 8) {
                    Circle()
                        .fill(toneColor(report.tagTone))
                        .frame(width: 6, height: 6)

                    Text(headline)
                        .font(VeloTypography.sectionTitle(size: 17))
                        .foregroundStyle(VeloPalette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, weatherLine != nil ? 6 : (quickStats.isEmpty ? 10 : 12))
            }

            // 1b. 可选天气/风况单行事实元信息（无底框、无 Emoji，缺失时完全隐藏）
            if let weatherLine {
                HStack(alignment: .center, spacing: 5) {
                    Image(systemName: "wind")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text(weatherLine)
                        .font(VeloTypography.caption(size: 12.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.bottom, quickStats.isEmpty ? 10 : 12)
                .accessibilityElement(children: .combine)
            }

            // 2. 3 列无框等宽速览条（0.5pt 竖线分隔）
            if !quickStats.isEmpty {
                quickStatsStrip(quickStats)
                    .padding(.bottom, 12)
            }

            // 3. 核心总评（2 句精炼干货，15pt Regular 级联）
            Text(report.summary)
                .font(VeloTypography.body(size: 15, weight: .regular))
                .foregroundStyle(VeloPalette.primaryText.opacity(0.88))
                .lineSpacing(5.5)
                .fixedSize(horizontal: false, vertical: true)

            // 4. 核心数据微可视化锚点（默认可见，入场一次性弹簧滑出）
            if !report.visual.baselineDeltas.isEmpty {
                baselineDeltasSection(report.visual.baselineDeltas)
                    .padding(.top, 14)
            }

            if let breakdown = report.visual.intensityBreakdown, breakdown.total > 0 {
                intensityBreakdownSection(breakdown)
                    .padding(.top, 14)
            }

            if let refreshFailedMessage = loadController.refreshFailedMessage {
                HStack(spacing: 10) {
                    Text(refreshFailedMessage)
                        .font(VeloTypography.caption(size: 12, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Button("重试") {
                        HapticFeedback.light()
                        loadController.triggerManualLoad(
                            ride: ride,
                            settings: settingsStore.settings,
                            analysisService: analysisService,
                            postWorkoutRecovery: postWorkoutRecovery,
                            hasResolvedPostWorkoutRecovery: hasResolvedPostWorkoutRecovery,
                            gearUsageSummary: gearUsageSummary,
                            forceRefresh: true,
                            shouldRefreshRecoveryIfNil: true,
                            onRefreshPostWorkoutRecovery: onRefreshPostWorkoutRecovery
                        )
                    }
                    .font(VeloTypography.caption(size: 12, weight: .semibold))
                    .foregroundStyle(VeloPalette.primaryText)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                }
                .padding(.top, 10)
            }

            // 5. 第 3 层：流畅展开态（补充对比微图 + 3 条结构化干货洞察 + 行动处方）
            if hasExpandableContent {
                if isExpanded {
                    expandedDeepAnalysisSection(report)
                        .padding(.top, 14)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .move(edge: .top))
                        )
                }

                HairlineDivider(axis: .horizontal)
                    .opacity(0.45)
                    .padding(.top, isExpanded ? 4 : 14)

                Button {
                    HapticFeedback.light()
                    let nextExpanded = !isExpanded
                    if reduceMotion {
                        isExpanded = nextExpanded
                        hasExpandedVisuals = nextExpanded
                    } else {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                            isExpanded = nextExpanded
                        }
                        if nextExpanded {
                            hasExpandedVisuals = false
                            withAnimation(.spring(response: 0.56, dampingFraction: 0.84).delay(0.05)) {
                                hasExpandedVisuals = true
                            }
                        } else {
                            hasExpandedVisuals = false
                        }
                    }
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        Text(isExpanded ? "收起" : "展开详情")
                            .font(VeloTypography.body(size: 14, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)

                        Spacer(minLength: 8)

                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .onAppear {
            triggerDefaultVisualEntrance()
        }
        .onChange(of: report.generatedAt) { _, _ in
            triggerDefaultVisualEntrance(resetFirst: true)
        }
    }

    private func triggerDefaultVisualEntrance(resetFirst: Bool = false) {
        if reduceMotion {
            hasAppearedVisuals = true
            return
        }
        if resetFirst {
            hasAppearedVisuals = false
        }
        guard !hasAppearedVisuals else { return }
        withAnimation(.spring(response: 0.62, dampingFraction: 0.84)) {
            hasAppearedVisuals = true
        }
    }

    private func hasExpandableDetails(_ report: RideAnalysisReport) -> Bool {
        !report.insights.isEmpty
            || !report.highlights.isEmpty
            || !report.advice.isEmpty
            || report.nextRideTarget != nil
            || report.visual.paceComparison != nil
            || report.visual.cadenceVisual != nil
    }

    // MARK: - 3 列无框等宽速览条

    private func quickStatsStrip(_ stats: [RideAnalysisQuickStat]) -> some View {
        HStack(alignment: .center, spacing: 0) {
            ForEach(Array(stats.enumerated()), id: \.element.id) { index, stat in
                if index > 0 {
                    HairlineDivider(axis: .vertical)
                        .frame(height: 28)
                        .opacity(0.7)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(stat.label)
                        .font(VeloTypography.caption(size: 11.5, weight: .regular))
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)

                    Text(stat.value)
                        .font(VeloTypography.custom(size: 15.5, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .contentTransition(.numericText())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, index == 0 ? 0 : 12)
                .padding(.trailing, index == stats.count - 1 ? 0 : 8)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - 默认微可视化 A：较近 30 天双向零轴对比微条

    private func baselineDeltaColor(
        for delta: RideAnalysisBaselineDelta,
        direction: RideAnalysisDeltaDirection
    ) -> Color {
        if delta.tone != .neutral {
            return toneColor(delta.tone)
        }
        switch direction {
        case .positive:
            return VeloPalette.athleticGreen
        case .negative:
            return VeloPalette.athleticBlue.opacity(0.82)
        case .neutral:
            return VeloPalette.secondaryText
        }
    }

    private func baselineDeltaTextColor(
        for delta: RideAnalysisBaselineDelta,
        direction: RideAnalysisDeltaDirection
    ) -> Color {
        if delta.tone != .neutral {
            return toneTextColor(delta.tone)
        }
        switch direction {
        case .positive:
            return VeloPalette.athleticGreen
        case .negative:
            return VeloPalette.athleticBlue
        case .neutral:
            return VeloPalette.secondaryText
        }
    }

    private func baselineDeltasSection(_ deltas: [RideAnalysisBaselineDelta]) -> some View {
        let scaleReference = RideAnalysisVisualGeometry.baselineScaleReference(for: deltas)
        let progress: CGFloat = hasAppearedVisuals ? 1.0 : 0.0

        return VStack(alignment: .leading, spacing: 8) {
            Text("较近 30 天")
                .font(VeloTypography.metricLabel(size: 12, weight: .medium))
                .foregroundStyle(VeloPalette.secondaryText)

            VStack(alignment: .leading, spacing: 7) {
                ForEach(deltas) { delta in
                    let direction = RideAnalysisVisualGeometry.resolvedBaselineDirection(for: delta)
                    let fraction = RideAnalysisVisualGeometry.baselineDeltaFillFraction(
                        deltaPct: delta.deltaPct,
                        scaleReferencePct: scaleReference
                    )
                    let accentColor = baselineDeltaColor(for: delta, direction: direction)
                    let textAccentColor = baselineDeltaTextColor(for: delta, direction: direction)

                    HStack(alignment: .center, spacing: 10) {
                        Text(delta.label)
                            .font(VeloTypography.metricLabel(size: 13, weight: .regular))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                            .frame(width: 34, alignment: .leading)

                        GeometryReader { proxy in
                            let totalWidth = max(1, proxy.size.width)
                            let halfWidth = totalWidth * 0.5
                            let fillWidth = halfWidth * CGFloat(fraction) * progress

                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(VeloPalette.secondarySurface.opacity(0.75))
                                    .frame(height: 5)

                                switch direction {
                                case .positive:
                                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                        .fill(accentColor)
                                        .frame(width: max(0, fillWidth), height: 5)
                                        .offset(x: halfWidth)
                                case .negative:
                                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                        .fill(accentColor)
                                        .frame(width: max(0, fillWidth), height: 5)
                                        .offset(x: halfWidth - fillWidth)
                                case .neutral:
                                    Circle()
                                        .fill(accentColor)
                                        .frame(width: 5, height: 5)
                                        .offset(x: halfWidth - 2.5)
                                }

                                Rectangle()
                                    .fill(VeloPalette.hairline)
                                    .frame(width: 1, height: 11)
                                    .offset(x: halfWidth - 0.5)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        }
                        .frame(height: 14)

                        Text(delta.valueText)
                            .font(VeloTypography.custom(size: 13, weight: .medium))
                            .foregroundStyle(textAccentColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .contentTransition(.numericText())
                            .frame(width: 78, alignment: .trailing)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    // MARK: - 默认微可视化 B：强度分布圆角无缝 4 段细条（7pt）

    private struct IntensitySegmentDescriptor: Identifiable {
        let id: String
        let title: String
        let percent: Int
        let minutes: Double?
        let fraction: Double
        let color: Color
    }

    private func intensityBreakdownSection(_ breakdown: RideAnalysisIntensityBreakdown) -> some View {
        let fracs = RideAnalysisVisualGeometry.intensitySegmentFractions(for: breakdown)
        let segments: [IntensitySegmentDescriptor] = [
            IntensitySegmentDescriptor(
                id: "recovery",
                title: "恢复",
                percent: breakdown.recovery,
                minutes: breakdown.recoveryMinutes,
                fraction: fracs.recovery,
                color: VeloPalette.intensityRecovery
            ),
            IntensitySegmentDescriptor(
                id: "aerobic",
                title: "有氧",
                percent: breakdown.aerobic,
                minutes: breakdown.aerobicMinutes,
                fraction: fracs.aerobic,
                color: VeloPalette.intensityAerobic
            ),
            IntensitySegmentDescriptor(
                id: "tempo",
                title: "节奏",
                percent: breakdown.tempo,
                minutes: breakdown.tempoMinutes,
                fraction: fracs.tempo,
                color: VeloPalette.intensityTempo
            ),
            IntensitySegmentDescriptor(
                id: "anaerobic",
                title: "无氧",
                percent: breakdown.anaerobic,
                minutes: breakdown.anaerobicMinutes,
                fraction: fracs.anaerobic,
                color: VeloPalette.intensityAnaerobic
            ),
        ].filter { $0.percent > 0 }

        let progress: CGFloat = hasAppearedVisuals ? 1.0 : 0.0
        let gridColumns = Array(repeating: GridItem(.flexible(minimum: 90), spacing: 10, alignment: .leading), count: 2)

        return VStack(alignment: .leading, spacing: 8) {
            Text("强度分布")
                .font(VeloTypography.metricLabel(size: 12, weight: .medium))
                .foregroundStyle(VeloPalette.secondaryText)

            GeometryReader { proxy in
                let totalWidth = max(1, proxy.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(VeloPalette.secondarySurface.opacity(0.75))
                        .frame(height: 7)

                    HStack(spacing: 0) {
                        ForEach(segments) { seg in
                            Rectangle()
                                .fill(seg.color)
                                .frame(width: totalWidth * CGFloat(seg.fraction) * progress, height: 7)
                        }
                    }
                    .clipShape(Capsule())
                }
            }
            .frame(height: 7)

            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 5) {
                ForEach(segments) { seg in
                    HStack(alignment: .center, spacing: 5) {
                        Circle()
                            .fill(seg.color)
                            .frame(width: 6, height: 6)

                        if let minText = RideAnalysisVisualGeometry.formattedMinutesLabel(seg.minutes) {
                            Text("\(seg.title) \(seg.percent)% · \(minText)")
                                .font(VeloTypography.caption(size: 12, weight: .regular))
                                .foregroundStyle(VeloPalette.secondaryText)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        } else {
                            Text("\(seg.title) \(seg.percent)%")
                                .font(VeloTypography.caption(size: 12, weight: .regular))
                                .foregroundStyle(VeloPalette.secondaryText)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 第 3 层：展开深度分析（补充微图 + 3 条结构化洞察 + 行动处方）

    private func expandedDeepAnalysisSection(_ report: RideAnalysisReport) -> some View {
        let expandProgress: CGFloat = hasExpandedVisuals ? 1.0 : 0.0

        return VStack(alignment: .leading, spacing: 0) {
            // 1. 补充微图 A：前后半程双行横向对比进度条
            if let pace = report.visual.paceComparison,
               pace.firstHalfKmh > 0 || pace.secondHalfKmh > 0 {
                HairlineDivider(axis: .horizontal)
                    .opacity(0.35)

                paceComparisonSection(pace, progress: expandProgress)
                    .padding(.vertical, 15)
            }

            // 2. 补充微图 B：踏频效率 3 段圆角细条
            if let cadence = report.visual.cadenceVisual,
               cadence.avgRpm != nil || RideAnalysisVisualGeometry.cadenceZoneFractions(for: cadence) != nil {
                HairlineDivider(axis: .horizontal)
                    .opacity(0.35)

                cadenceVisualSection(cadence, progress: expandProgress)
                    .padding(.vertical, 15)
            }

            // 3. 3 条结构化干货洞察（缺省平滑降级为 parsedHighlights）
            if !report.insights.isEmpty {
                ForEach(report.insights) { insight in
                    HairlineDivider(axis: .horizontal)
                        .opacity(0.35)

                    structuredInsightRow(insight)
                        .padding(.vertical, 15)
                }
            } else {
                ForEach(report.parsedHighlights) { item in
                    HairlineDivider(axis: .horizontal)
                        .opacity(0.35)

                    VStack(alignment: .leading, spacing: 6) {
                        if let subtitle = item.title {
                            Text(subtitle)
                                .font(VeloTypography.metricLabel(size: 12.5, weight: .semibold))
                                .foregroundStyle(VeloPalette.secondaryText)
                        }

                        Text(item.body)
                            .font(VeloTypography.body(size: 14, weight: .regular))
                            .foregroundStyle(VeloPalette.primaryText.opacity(0.78))
                            .lineSpacing(5.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 15)
                }
            }

            // 4. 行动处方（柔和通透淡苹果蓝无边框提示区 + 胶囊标题，彻底告别 Markdown 竖线）
            if report.nextRideTarget != nil || !report.advice.isEmpty {
                HairlineDivider(axis: .horizontal)
                    .opacity(0.35)

                actionPrescriptionSection(
                    nextTarget: report.nextRideTarget,
                    advice: report.advice
                )
                .padding(.top, 14)
                .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 补充微图 A：前后半程速度与心率对比双条

    private func paceComparisonSection(
        _ pace: RideAnalysisPaceComparison,
        progress: CGFloat
    ) -> some View {
        let fractions = RideAnalysisVisualGeometry.paceComparisonBarFractions(
            firstHalfKmh: pace.firstHalfKmh,
            secondHalfKmh: pace.secondHalfKmh
        )
        let secondIsFaster = pace.secondHalfKmh >= pace.firstHalfKmh
        let firstValueText = formattedHalfMetric(speedKmh: pace.firstHalfKmh, hrBpm: pace.firstHalfHrBpm)
        let secondValueText = formattedHalfMetric(speedKmh: pace.secondHalfKmh, hrBpm: pace.secondHalfHrBpm)
        let hasHr = pace.firstHalfHrBpm != nil || pace.secondHalfHrBpm != nil

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("前后半程")
                    .font(VeloTypography.metricLabel(size: 12, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)

                Spacer(minLength: 8)

                if !pace.label.isEmpty {
                    Text(pace.label)
                        .font(VeloTypography.metricLabel(size: 12, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                paceHalfRow(
                    title: "前半程",
                    fraction: fractions.first * Double(progress),
                    barColor: VeloPalette.athleticBlue.opacity(0.45),
                    valueText: firstValueText,
                    valueWidth: hasHr ? 132 : 72
                )

                paceHalfRow(
                    title: "后半程",
                    fraction: fractions.second * Double(progress),
                    barColor: secondIsFaster ? VeloPalette.athleticGreen : VeloPalette.athleticBlue,
                    valueText: secondValueText,
                    valueWidth: hasHr ? 132 : 72
                )
            }
        }
    }

    private func paceHalfRow(
        title: String,
        fraction: Double,
        barColor: Color,
        valueText: String,
        valueWidth: CGFloat
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(title)
                .font(VeloTypography.metricLabel(size: 12.5, weight: .regular))
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)
                .frame(width: 42, alignment: .leading)

            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(VeloPalette.secondarySurface)
                        .frame(height: 6)

                    Capsule()
                        .fill(barColor)
                        .frame(width: max(0, width * CGFloat(fraction)), height: 6)
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(height: 14)

            Text(valueText)
                .font(VeloTypography.custom(size: 12.5, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.84)
                .frame(width: valueWidth, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func formattedHalfMetric(speedKmh: Double, hrBpm: Double?) -> String {
        let speedStr = String(format: "%.1f km/h", max(0, speedKmh.isFinite ? speedKmh : 0))
        if let hrBpm, hrBpm.isFinite, hrBpm > 0 {
            return "\(speedStr) · \(Int(hrBpm.rounded())) bpm"
        }
        return speedStr
    }

    // MARK: - 补充微图 B：踏频效率 3 段圆角细条

    private func cadenceVisualSection(
        _ cadence: RideAnalysisCadenceVisual,
        progress: CGFloat
    ) -> some View {
        let zones = RideAnalysisVisualGeometry.cadenceZoneFractions(for: cadence)
        let summaryParts: [String] = {
            var parts: [String] = []
            if let avg = cadence.avgRpm, avg > 0 {
                parts.append("均 \(avg) RPM")
            }
            if let coast = cadence.coastingPct, coast.isFinite, coast >= 0 {
                parts.append("滑行 \(Int(coast.rounded()))%")
            }
            return parts
        }()

        let lowColor = VeloPalette.cadenceLowMist
        let efficientColor = VeloPalette.cadenceEfficientTeal
        let highColor = VeloPalette.cadenceHighBlue

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("踏频效率")
                    .font(VeloTypography.metricLabel(size: 12, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)

                Spacer(minLength: 8)

                if !summaryParts.isEmpty {
                    Text(summaryParts.joined(separator: " · "))
                        .font(VeloTypography.metricLabel(size: 12, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)
                }
            }

            if let zones {
                GeometryReader { proxy in
                    let totalWidth = max(1, proxy.size.width)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(VeloPalette.secondarySurface)
                            .frame(height: 7)

                        HStack(spacing: 0) {
                            if zones.lowHeavy > 0 {
                                Rectangle()
                                    .fill(lowColor)
                                    .frame(width: totalWidth * CGFloat(zones.lowHeavy) * progress, height: 7)
                            }
                            if zones.efficient > 0 {
                                Rectangle()
                                    .fill(efficientColor)
                                    .frame(width: totalWidth * CGFloat(zones.efficient) * progress, height: 7)
                            }
                            if zones.high > 0 {
                                Rectangle()
                                    .fill(highColor)
                                    .frame(width: totalWidth * CGFloat(zones.high) * progress, height: 7)
                            }
                        }
                        .clipShape(Capsule())
                    }
                }
                .frame(height: 7)

                HStack(alignment: .center, spacing: 14) {
                    cadenceLegendItem(
                        color: lowColor,
                        label: "<70",
                        percent: Int((zones.lowHeavy * 100.0).rounded())
                    )
                    cadenceLegendItem(
                        color: efficientColor,
                        label: "70–95",
                        percent: Int((zones.efficient * 100.0).rounded())
                    )
                    cadenceLegendItem(
                        color: highColor,
                        label: ">95 RPM",
                        percent: Int((zones.high * 100.0).rounded())
                    )
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func cadenceLegendItem(color: Color, label: String, percent: Int) -> some View {
        HStack(alignment: .center, spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)

            Text("\(label) \(percent)%")
                .font(VeloTypography.caption(size: 11.5, weight: .regular))
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
    }

    // MARK: - 结构化单条干货洞察（左结论 + 右大数字 + 下方解读，拉松行距与灰墨对比）

    private func structuredInsightRow(_ insight: RideAnalysisInsight) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    if !insight.category.isEmpty {
                        Text(insight.category)
                            .font(VeloTypography.caption(size: 11.5, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                    }

                    Text(insight.headline)
                        .font(VeloTypography.body(size: 15, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(insight.metric)
                        .font(VeloTypography.sectionTitle(size: 17))
                        .foregroundStyle(toneTextColor(insight.tone, neutralFallback: VeloPalette.primaryText))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)

                    if !insight.metricLabel.isEmpty {
                        Text(insight.metricLabel)
                            .font(VeloTypography.caption(size: 11, weight: .regular))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                    }
                }
                .layoutPriority(1)
            }

            if !insight.detail.isEmpty {
                Text(insight.detail)
                    .font(VeloTypography.body(size: 14, weight: .regular))
                    .foregroundStyle(VeloPalette.primaryText.opacity(0.76))
                    .lineSpacing(5.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - 行动建议（柔和淡苹果蓝微底无边框提示区 + 胶囊标题，无 Markdown 竖线）

    private func actionPrescriptionSection(
        nextTarget: RideAnalysisNextRideTarget?,
        advice: String
    ) -> some View {
        let badgeTitle = (nextTarget?.title.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "下次骑行目标"
        let hasTarget = !(nextTarget?.target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let washOpacity = colorScheme == .dark ? 0.14 : 0.065
        let badgeOpacity = colorScheme == .dark ? 0.24 : 0.12

        return VStack(alignment: .leading, spacing: 8) {
            Text(badgeTitle)
                .font(VeloTypography.caption(size: 11.5, weight: .semibold))
                .foregroundStyle(VeloPalette.athleticBlue)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(VeloPalette.athleticBlue.opacity(badgeOpacity), in: Capsule())

            if let nextTarget, hasTarget {
                Text(nextTarget.target)
                    .font(VeloTypography.body(size: 15, weight: .semibold))
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !advice.isEmpty {
                Text(advice)
                    .font(VeloTypography.body(size: 14, weight: .regular))
                    .foregroundStyle(VeloPalette.primaryText.opacity(0.78))
                    .lineSpacing(5.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(VeloPalette.athleticBlue.opacity(washOpacity))
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - 标题清洗

    private func normalizedHeadline(from rawTag: String) -> String {
        let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let separators = CharacterSet(charactersIn: "、，,/|；;")
        let firstClause = trimmed
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? trimmed
        return firstClause
    }

    // MARK: - 第 1 层：丝滑加载态（呼吸微光骨架，遵循 accessibilityReduceMotion）

    private var loadingPlaceholderContent: some View {
        let pulseOpacity: Double = reduceMotion ? 0.78 : (isSkeletonPulsing ? 0.45 : 0.95)

        return VStack(alignment: .leading, spacing: 0) {
            // 标题骨架
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(VeloPalette.secondarySurface)
                    .frame(width: 6, height: 6)

                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(VeloPalette.secondarySurface)
                    .frame(width: 116, height: 17)
            }
            .opacity(pulseOpacity)

            // 3 列无框速览骨架
            HStack(alignment: .center, spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    if index > 0 {
                        HairlineDivider(axis: .vertical)
                            .frame(height: 26)
                            .opacity(0.55)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(VeloPalette.secondarySurface)
                            .frame(width: 36, height: 9)

                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(VeloPalette.secondarySurface)
                            .frame(width: 58, height: 14)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, index == 0 ? 0 : 12)
                }
            }
            .padding(.top, 14)
            .opacity(pulseOpacity)

            // 正文行骨架
            VStack(alignment: .leading, spacing: 8) {
                placeholderLine(widthFactor: 0.96)
                placeholderLine(widthFactor: 0.88)
                placeholderLine(widthFactor: 0.62)
            }
            .padding(.top, 14)
            .opacity(pulseOpacity)

            // 细进度条占位
            Capsule()
                .fill(VeloPalette.secondarySurface)
                .frame(height: 7)
                .padding(.top, 14)
                .opacity(pulseOpacity)

            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.mini)

                Text("分析生成中")
                    .font(VeloTypography.caption(size: 12, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 12)
        }
        .onAppear {
            guard !reduceMotion else {
                isSkeletonPulsing = false
                return
            }
            withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: true)) {
                isSkeletonPulsing = true
            }
        }
        .onDisappear {
            isSkeletonPulsing = false
        }
    }

    private func placeholderLine(widthFactor: CGFloat) -> some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(VeloPalette.secondarySurface)
                .frame(width: max(48, proxy.size.width * widthFactor), height: 11)
        }
        .frame(height: 11)
    }

    private func inlineErrorRow(message: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(message)
                .font(VeloTypography.body(size: 14, weight: .regular))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Spacer(minLength: 8)

            Button("重试") {
                HapticFeedback.light()
                loadController.triggerManualLoad(
                    ride: ride,
                    settings: settingsStore.settings,
                    analysisService: analysisService,
                    postWorkoutRecovery: postWorkoutRecovery,
                    hasResolvedPostWorkoutRecovery: hasResolvedPostWorkoutRecovery,
                    gearUsageSummary: gearUsageSummary,
                    forceRefresh: false,
                    shouldRefreshRecoveryIfNil: true,
                    onRefreshPostWorkoutRecovery: onRefreshPostWorkoutRecovery
                )
            }
            .font(VeloTypography.body(size: 14, weight: .semibold))
            .foregroundStyle(VeloPalette.primaryText)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
        }
    }
}

//
//  RideAIReportSectionView.swift
//  VeloPro
//
//  极简苹果编辑简报风格“骑行分析”卡片：
//  - 卡片外复用 RideDetailSectionHeader（左对齐 20pt Bold“骑行分析” + 右侧极低调单色刷新按钮）
//  - 纯单层 RideDetailCard（黑/灰单色高阶排版，零彩虹三栏、零机器词汇、零彩线进度条）
//  - 顶部一行克制利落的 16pt Semibold 短标题 + 右侧可选极淡灰字精简对比副标签 + 15pt 通透自然总评
//  - 底部极简“展开详细分析 / 收起”与 0.5pt 水平细线分隔的 3 条洞察与建议
//

import Foundation
import SwiftUI

struct RideAIReportSectionView: View {
    @Environment(RideSettingsStore.self) private var settingsStore

    let ride: RideRecord
    let analysisService: any RideAnalysisServiceProtocol
    let postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    let hasResolvedPostWorkoutRecovery: Bool
    let onRefreshPostWorkoutRecovery: (@MainActor () async -> PostWorkoutHeartRateRecovery?)?

    @State private var report: RideAnalysisReport?
    @State private var isLoadingInitial = false
    @State private var isRefreshing = false
    @State private var isExpanded = false
    @State private var errorMessage: String?
    @State private var refreshFailedMessage: String?

    @MainActor
    init(
        ride: RideRecord,
        analysisService: any RideAnalysisServiceProtocol = RideAnalysisService.shared,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil,
        hasResolvedPostWorkoutRecovery: Bool = true,
        onRefreshPostWorkoutRecovery: (@MainActor () async -> PostWorkoutHeartRateRecovery?)? = nil
    ) {
        self.ride = ride
        self.analysisService = analysisService
        self.postWorkoutRecovery = postWorkoutRecovery
        self.hasResolvedPostWorkoutRecovery = hasResolvedPostWorkoutRecovery
        self.onRefreshPostWorkoutRecovery = onRefreshPostWorkoutRecovery
        let initialCached = analysisService.memoryCachedReportIfAvailable(for: ride)
        _report = State(initialValue: initialCached)
    }

    private var currentContextFingerprint: RideAnalysisContextFingerprint {
        RideAnalysisContextFingerprint(
            settings: settingsStore.settings,
            postWorkoutRecovery: postWorkoutRecovery
        )
    }

    private var taskReloadKey: String {
        "\(analysisService.currentUserID())|\(ride.id.uuidString)|\(RideAnalysisReport.canonicalSecondStamp(ride.updatedAt))|\(hasResolvedPostWorkoutRecovery)|\(currentContextFingerprint.rawValue)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            RideDetailCard {
                if let report {
                    reportContent(report)
                        .transition(.opacity)
                } else if isLoadingInitial {
                    loadingPlaceholderContent
                        .transition(.opacity)
                } else if let errorMessage {
                    inlineErrorRow(message: errorMessage)
                        .transition(.opacity)
                } else {
                    loadingPlaceholderContent
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: taskReloadKey) {
            await loadReport(forceRefresh: false)
        }
    }

    // MARK: - 卡片外顶行：20pt Bold“骑行分析” + 右侧极低调单色刷新按钮

    private var headerRow: some View {
        RideDetailSectionHeader("骑行分析") {
            Spacer(minLength: 8)

            if isRefreshing {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 28, height: 28)
                    .accessibilityLabel("正在刷新骑行分析")
            } else if report != nil {
                Button {
                    HapticFeedback.light()
                    Task {
                        await loadReport(forceRefresh: true, shouldRefreshRecoveryIfNil: true)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isLoadingInitial)
                .accessibilityLabel("重新生成骑行分析")
            }
        }
    }

    // MARK: - 极简苹果编辑简报卡片正文

    private func reportContent(_ report: RideAnalysisReport) -> some View {
        let headline = normalizedHeadline(from: report.tag)
        let comparisonCaption = subtleComparisonCaption(from: report)

        return VStack(alignment: .leading, spacing: 0) {
            // 1. 顶部克制利落的纯主色短标题 + 右侧可选极淡灰字对比副标签
            if !headline.isEmpty || comparisonCaption != nil {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if !headline.isEmpty {
                        Text(headline)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                    }

                    Spacer(minLength: 8)

                    if let comparisonCaption {
                        Text(comparisonCaption)
                            .font(.system(size: 12, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.bottom, 10)
            }

            // 2. 15pt 舒适行距通透总评
            Text(report.summary)
                .font(.system(size: 15, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineSpacing(5.5)
                .fixedSize(horizontal: false, vertical: true)

            if let refreshFailedMessage {
                HStack(spacing: 10) {
                    Text(refreshFailedMessage)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Button("重试") {
                        HapticFeedback.light()
                        Task {
                            await loadReport(forceRefresh: true, shouldRefreshRecoveryIfNil: true)
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .buttonStyle(.plain)
                }
                .padding(.top, 10)
            }

            // 3. 极简展开/收起区（0.5pt 细线 + 黑/灰单色高阶排版）
            if !report.highlights.isEmpty || !report.advice.isEmpty {
                if isExpanded {
                    expandedDetailsList(report)
                        .padding(.top, 14)
                        .transition(.opacity)
                }

                HairlineDivider(axis: .horizontal)
                    .opacity(0.32)
                    .padding(.top, isExpanded ? 0 : 14)

                Button {
                    HapticFeedback.light()
                    withAnimation(.easeInOut(duration: 0.22)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        Text(isExpanded ? "收起" : "展开详细分析")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 标题与副标签提炼（兼容旧缓存，杜绝截断与多余标点）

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

    private func subtleComparisonCaption(from report: RideAnalysisReport) -> String? {
        guard let stat = report.visual.quickStats.first(where: { item in
            let label = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return label.contains("对比") || label.contains("30天") || label.contains("基准")
        }) else {
            return nil
        }

        let trimmed = stat.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "--" else { return nil }

        let ignoredTokens = ["首条", "首次", "暂无", "无基线", "无对比", "停顿占比"]
        if ignoredTokens.contains(where: { trimmed.contains($0) }) {
            return nil
        }

        for prefix in ["距离 ", "里程 "] where trimmed.hasPrefix(prefix) {
            let delta = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !delta.isEmpty {
                return "较近30天 \(delta)"
            }
        }

        return "较近30天 \(trimmed)"
    }

    // MARK: - 展开态：干净的 0.5pt 水平细线黑/灰单色列表

    private func expandedDetailsList(_ report: RideAnalysisReport) -> some View {
        let items = report.parsedHighlights

        return VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                HairlineDivider(axis: .horizontal)
                    .opacity(0.32)

                VStack(alignment: .leading, spacing: 4) {
                    if let subtitle = item.title {
                        Text(subtitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }

                    Text(item.body)
                        .font(.system(size: 14, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineSpacing(4.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 12)
            }

            if !report.advice.isEmpty {
                HairlineDivider(axis: .horizontal)
                    .opacity(0.32)

                VStack(alignment: .leading, spacing: 4) {
                    Text("建议")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Text(report.advice)
                        .font(.system(size: 14, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineSpacing(4.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 未命中缓存时的极简简报骨架与低调失败重试

    private var loadingPlaceholderContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(VeloPalette.detailInnerSurface)
                    .frame(width: 104, height: 16)

                Spacer(minLength: 8)

                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(VeloPalette.detailInnerSurface)
                    .frame(width: 72, height: 11)
            }

            VStack(alignment: .leading, spacing: 8) {
                placeholderLine(widthFactor: 0.96)
                placeholderLine(widthFactor: 0.86)
                placeholderLine(widthFactor: 0.64)
            }
            .padding(.top, 14)

            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.mini)

                Text("正在生成骑行分析")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 12)
        }
    }

    private func placeholderLine(widthFactor: CGFloat) -> some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(VeloPalette.detailInnerSurface)
                .frame(width: max(48, proxy.size.width * widthFactor), height: 11)
        }
        .frame(height: 11)
    }

    private func inlineErrorRow(message: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(message)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Spacer(minLength: 8)

            Button("重试") {
                HapticFeedback.light()
                Task {
                    await loadReport(forceRefresh: false, shouldRefreshRecoveryIfNil: true)
                }
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .buttonStyle(.plain)
        }
    }

    // MARK: - 双端缓存加载逻辑（v2 自动平滑刷新为 v3，支持透传训练后心率恢复）

    private func loadReport(
        forceRefresh: Bool,
        shouldRefreshRecoveryIfNil: Bool = false
    ) async {
        let settings = settingsStore.settings
        let activeUserID = analysisService.currentUserID()
        let showAsRefresh: Bool

        if forceRefresh {
            guard !isRefreshing else { return }
            showAsRefresh = true
            isRefreshing = true
            refreshFailedMessage = nil
        } else {
            if !shouldRefreshRecoveryIfNil {
                let initialFingerprint = RideAnalysisContextFingerprint(
                    settings: settings,
                    postWorkoutRecovery: postWorkoutRecovery
                )
                // 若当前已有匹配用户、v3 版本、更新时间与生理上下文指纹的报告在内存中，直接保留避免任何闪烁
                if let current = report,
                   current.isValidCache(
                       forUserID: activeUserID,
                       rideUpdatedAt: ride.updatedAt,
                       expectedContextFingerprint: initialFingerprint
                   ) {
                    return
                }
                // 通过后台 actor 异步水合当前用户本地 v3 缓存（零主线程磁盘 I/O）
                if let cached = await analysisService.loadCachedReport(
                    for: ride,
                    settings: settings,
                    postWorkoutRecovery: postWorkoutRecovery
                ) {
                    guard !Task.isCancelled else { return }
                    report = cached
                    errorMessage = nil
                    refreshFailedMessage = nil
                    isLoadingInitial = false
                    return
                }
                // 若路线裁剪或切换了同步 ID，清理旧展示状态进入占位态；若仅恢复心率就绪或心率基线变更，平滑静默刷新
                if let current = report,
                   !current.isValidCache(forUserID: activeUserID, rideUpdatedAt: ride.updatedAt) {
                    report = nil
                }
                // 尚未完成 HealthKit 训练后心率恢复查询时，稍候一次再发远端请求以确保恢复数据随首帧透传
                if !hasResolvedPostWorkoutRecovery {
                    if report == nil {
                        isLoadingInitial = true
                    }
                    errorMessage = nil
                    refreshFailedMessage = nil
                    return
                }
            }
            if report != nil {
                guard !isRefreshing else { return }
                showAsRefresh = true
                isRefreshing = true
            } else {
                showAsRefresh = false
                isLoadingInitial = true
            }
            errorMessage = nil
            refreshFailedMessage = nil
        }

        defer {
            if showAsRefresh {
                isRefreshing = false
            } else {
                isLoadingInitial = false
            }
        }

        // 手动刷新或失败重试时，若当前恢复心率为 nil，先补查一次 HealthKit 恢复心率再发起请求
        var effectiveRecovery = postWorkoutRecovery
        if shouldRefreshRecoveryIfNil, effectiveRecovery == nil, let onRefreshPostWorkoutRecovery {
            if let refreshed = await onRefreshPostWorkoutRecovery() {
                effectiveRecovery = refreshed
            }
            guard !Task.isCancelled else { return }
        }

        do {
            let fetched = try await analysisService.fetchAnalysis(
                for: ride,
                settings: settings,
                forceRefresh: forceRefresh,
                postWorkoutRecovery: effectiveRecovery
            )
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                report = fetched
                errorMessage = nil
                refreshFailedMessage = nil
            }
        } catch is CancellationError {
            return
        } catch let analysisError as RideAnalysisError {
            guard !Task.isCancelled else { return }
            if report != nil {
                refreshFailedMessage = "\(analysisError.userFacingMessage)，已保留上次分析"
            } else {
                errorMessage = analysisError.userFacingMessage
            }
        } catch {
            guard !Task.isCancelled else { return }
            if report != nil {
                refreshFailedMessage = "刷新失败，已保留上次分析"
            } else {
                errorMessage = "暂无法获取骑行分析，请稍后重试"
            }
        }
    }
}

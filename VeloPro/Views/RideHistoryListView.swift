//
//  RideHistoryListView.swift
//  VeloPro
//
//  “活动”Tab Apple 原生冷灰白 / 纯正 OLED 黑列表动态流：
//  - 顶部《近 14 天骑行节奏微条》卡片（左侧近 14 天标准等宽主里程与全量累计，右侧 14 根纯黑白高反差节奏微条）
//  - 原生画布 `#F2F2F7` / `#000000` 承托 16pt 圆角 `#FFFFFF` / `#1C1C1E` 内容卡片
//  - 已同步状态完全留白，仅在待同步或同步失败时于标题右侧显示极低调状态小点；支持下拉双向同步与左滑联动删除
//

import Foundation
import SwiftData
import SwiftUI

/// 历史列表周期汇总维度（本周自周一起算 / 本月 / 今年）。
nonisolated enum RideHistoryPeriod: String, CaseIterable, Identifiable, Sendable {
    case week
    case month
    case year

    var id: String { rawValue }

    var title: String {
        switch self {
        case .week: "本周"
        case .month: "本月"
        case .year: "今年"
        }
    }
}

/// 供周期汇总纯逻辑计算器使用的轻量骑行样本（与持久化层解耦，便于单元测试）。
nonisolated struct RideHistoryPeriodSample: Equatable, Sendable {
    let startDate: Date
    let distanceMeters: Double
    let elevationGainMeters: Double

    init(
        startDate: Date,
        distanceMeters: Double,
        elevationGainMeters: Double
    ) {
        self.startDate = startDate
        self.distanceMeters = distanceMeters
        self.elevationGainMeters = elevationGainMeters
    }
}

/// 历史活动周期统计结果（次数 / 总里程 / 总爬升）。
nonisolated struct RideHistoryPeriodSummary: Equatable, Sendable {
    let period: RideHistoryPeriod
    let rideCount: Int
    let totalDistanceMeters: Double
    let totalElevationGainMeters: Double

    var totalDistanceKm: Double {
        totalDistanceMeters / 1000.0
    }

    static func dateInterval(
        for period: RideHistoryPeriod,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> DateInterval {
        switch period {
        case .week:
            let todayStart = calendar.startOfDay(for: referenceDate)
            // Gregorian weekday: Sunday = 1, Monday = 2, ..., Saturday = 7 -> Monday offset = (weekday + 5) % 7
            let weekday = calendar.component(.weekday, from: todayStart)
            let daysSinceMonday = (weekday + 5) % 7
            let weekStart = calendar.date(byAdding: .day, value: -daysSinceMonday, to: todayStart) ?? todayStart
            let weekEnd = calendar.date(byAdding: .day, value: 7, to: weekStart) ?? weekStart
            return DateInterval(start: weekStart, end: weekEnd)

        case .month:
            let comps = calendar.dateComponents([.year, .month], from: referenceDate)
            let monthStart = calendar.date(from: comps) ?? calendar.startOfDay(for: referenceDate)
            let monthEnd = calendar.date(byAdding: .month, value: 1, to: monthStart) ?? monthStart
            return DateInterval(start: monthStart, end: monthEnd)

        case .year:
            let comps = calendar.dateComponents([.year], from: referenceDate)
            let yearStart = calendar.date(from: comps) ?? calendar.startOfDay(for: referenceDate)
            let yearEnd = calendar.date(byAdding: .year, value: 1, to: yearStart) ?? yearStart
            return DateInterval(start: yearStart, end: yearEnd)
        }
    }

    static func calculate(
        samples: [RideHistoryPeriodSample],
        period: RideHistoryPeriod,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> RideHistoryPeriodSummary {
        let interval = dateInterval(for: period, referenceDate: referenceDate, calendar: calendar)
        var count = 0
        var totalDistance = 0.0
        var totalElevation = 0.0

        for sample in samples {
            guard sample.startDate >= interval.start && sample.startDate < interval.end else {
                continue
            }
            count += 1
            if sample.distanceMeters.isFinite, sample.distanceMeters > 0 {
                totalDistance += sample.distanceMeters
            }
            if sample.elevationGainMeters.isFinite, sample.elevationGainMeters > 0 {
                totalElevation += sample.elevationGainMeters
            }
        }

        return RideHistoryPeriodSummary(
            period: period,
            rideCount: count,
            totalDistanceMeters: totalDistance,
            totalElevationGainMeters: totalElevation
        )
    }

    @MainActor
    static func calculate(
        rides: [RideRecord],
        period: RideHistoryPeriod,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> RideHistoryPeriodSummary {
        let samples = rides.map { ride in
            RideHistoryPeriodSample(
                startDate: ride.startDate,
                distanceMeters: ride.totalDistance,
                elevationGainMeters: ride.totalElevationGain
            )
        }
        return calculate(
            samples: samples,
            period: period,
            referenceDate: referenceDate,
            calendar: calendar
        )
    }
}

/// 历史活动原生搜索纯逻辑匹配器（支持标题、地名与多格式月份模式，精准防 `"2月"` 误匹配 `"12月"`）。
nonisolated enum RideHistorySearchFilter: Sendable {
    static func matches(
        query: String,
        title: String,
        locationName: String?,
        startDate: Date,
        calendar: Calendar = .current
    ) -> Bool {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return true }

        let cleanedLocation = RideMetricsFormatter.cleanedLocationName(locationName)
        let comps = calendar.dateComponents([.year, .month], from: startDate)
        let year = comps.year ?? 2026
        let month = comps.month ?? 1
        let paddedMonth = String(format: "%02d", month)

        let exactDateTokens: Set<String> = [
            "\(year)-\(paddedMonth)",
            "\(year)-\(month)",
            "\(year)/\(paddedMonth)",
            "\(year)/\(month)",
            "\(year)年\(month)月",
            "\(year)年\(paddedMonth)月",
            "\(month)月",
            "\(paddedMonth)月",
            "\(year)年",
            "\(year)",
        ]
        let yearMonthPrefixes = [
            "\(year)-\(paddedMonth)",
            "\(year)-\(month)",
            "\(year)/\(paddedMonth)",
            "\(year)/\(month)",
            "\(year)年\(month)月",
            "\(year)年\(paddedMonth)月",
        ]

        for token in tokens {
            if title.localizedCaseInsensitiveContains(token) {
                continue
            }
            if let locationName, locationName.localizedCaseInsensitiveContains(token) {
                continue
            }
            if let cleanedLocation, cleanedLocation.localizedCaseInsensitiveContains(token) {
                continue
            }
            let normalizedToken = token.lowercased()
            if exactDateTokens.contains(normalizedToken) {
                continue
            }
            let isPartialYearMonth = normalizedToken.count >= 5
                && normalizedToken.prefix(4).allSatisfy(\.isNumber)
                && (normalizedToken.contains("-") || normalizedToken.contains("/") || normalizedToken.contains("年"))
            if isPartialYearMonth && yearMonthPrefixes.contains(where: { $0.hasPrefix(normalizedToken) }) {
                continue
            }
            return false
        }
        return true
    }
}

private struct RideMonthSection: Identifiable {
    let id: String
    let title: String
    let totalDistanceMeters: Double
    let rides: [RideRecord]
}

private struct RideFeedFingerprintItem: Equatable {
    let id: UUID
    let startTimestamp: TimeInterval
    let totalDistance: Double
    let totalElevationGain: Double
}

private struct HistoryPosterSheetItem: Identifiable {
    let id = UUID()
    let ride: RideRecord
}

private struct HistoryCropSheetItem: Identifiable {
    let id = UUID()
    let ride: RideRecord
    let trackPoints: [TrackPoint]
}

private struct HistoryExportedGPXShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// 活动页派生数据记忆化缓存（非 `@Observable`，避免滚动、导航推入或状态切换时反复重算节奏条、周期汇总与月度分组）。
@MainActor
private final class RideHistoryDerivedCache {
    private var lastFingerprint: [RideFeedFingerprintItem] = []
    private var lastDayStart: Date?
    private var cachedRhythmSummary: RideRhythmSummary?
    private var cachedPeriodSummaries: [RideHistoryPeriod: RideHistoryPeriodSummary] = [:]
    private var cachedMonthSections: [RideMonthSection] = []

    /// 非观察型已解析/无效坐标集合，避免每行 `.task` 插入时触发整页 `List` 重绘；离线或失败仅记短冷却，允许回网后重试。
    var attemptedLocationRideIDs: Set<UUID> = []
    var inFlightLocationRideIDs: Set<UUID> = []
    var locationRetryCooldownUntil: [UUID: Date] = [:]

    func derivedData(
        for rides: [RideRecord]
    ) -> (
        rhythmSummary: RideRhythmSummary,
        periodSummaries: [RideHistoryPeriod: RideHistoryPeriodSummary],
        monthSections: [RideMonthSection]
    ) {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        var fingerprint: [RideFeedFingerprintItem] = []
        fingerprint.reserveCapacity(rides.count)
        for ride in rides {
            fingerprint.append(
                RideFeedFingerprintItem(
                    id: ride.id,
                    startTimestamp: ride.startDate.timeIntervalSinceReferenceDate,
                    totalDistance: ride.totalDistance,
                    totalElevationGain: ride.totalElevationGain
                )
            )
        }

        if let cachedRhythmSummary,
           lastDayStart == todayStart,
           lastFingerprint == fingerprint {
            return (cachedRhythmSummary, cachedPeriodSummaries, cachedMonthSections)
        }

        let summary = RideRhythmCalculator.summarize(
            rides: rides,
            referenceDate: todayStart,
            calendar: calendar
        )
        let samples = rides.map { ride in
            RideHistoryPeriodSample(
                startDate: ride.startDate,
                distanceMeters: ride.totalDistance,
                elevationGainMeters: ride.totalElevationGain
            )
        }
        var periodSummaries: [RideHistoryPeriod: RideHistoryPeriodSummary] = [:]
        for period in RideHistoryPeriod.allCases {
            periodSummaries[period] = RideHistoryPeriodSummary.calculate(
                samples: samples,
                period: period,
                referenceDate: todayStart,
                calendar: calendar
            )
        }
        let sections = Self.buildMonthSections(for: rides, calendar: calendar)

        lastFingerprint = fingerprint
        lastDayStart = todayStart
        cachedRhythmSummary = summary
        cachedPeriodSummaries = periodSummaries
        cachedMonthSections = sections
        return (summary, periodSummaries, sections)
    }

    static func buildMonthSections(
        for rides: [RideRecord],
        calendar: Calendar = .current
    ) -> [RideMonthSection] {
        var order: [String] = []
        var grouped: [String: (title: String, distance: Double, rides: [RideRecord])] = [:]

        for ride in rides {
            let comps = calendar.dateComponents([.year, .month], from: ride.startDate)
            let year = comps.year ?? 2026
            let month = comps.month ?? 1
            let key = String(format: "%04d-%02d", year, month)

            if var entry = grouped[key] {
                entry.distance += max(0, ride.totalDistance)
                entry.rides.append(ride)
                grouped[key] = entry
            } else {
                order.append(key)
                grouped[key] = (
                    title: "\(year)年\(month)月",
                    distance: max(0, ride.totalDistance),
                    rides: [ride]
                )
            }
        }

        return order.compactMap { key in
            guard let entry = grouped[key] else { return nil }
            return RideMonthSection(
                id: key,
                title: entry.title,
                totalDistanceMeters: entry.distance,
                rides: entry.rides
            )
        }
    }
}

/// 骑行活动统一删除协调器（列表左滑删除与详情页菜单删除共用唯一数据源，防孤儿轨迹/缓存与墓碑遗漏）。
@MainActor
enum RideDeletionCoordinator {
    static func deleteRide(
        _ ride: RideRecord,
        modelContext: ModelContext,
        settings: RideSettings,
        trackStore: any TrackFileStoreProtocol,
        syncService: any RideSyncServiceProtocol,
        analysisService: any RideAnalysisServiceProtocol,
        tombstoneStore: RideSyncTombstoneStore = .shared,
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared
    ) {
        let rideID = ride.id
        let relativePath = ride.trackFileRelativePath
        let healthKitWorkoutUUID = ride.healthKitWorkoutUUID
        let shouldDeleteRemotely = ride.syncStatus != .localOnly
        let pinnedUserID = identityStore.currentUserID()

        // 立即取消该骑行可能在途的云端轨迹下载任务，避免删除后后台下载完成反向回写孤儿轨迹文件
        syncService.cancelInFlightTrackFetch(for: rideID)

        if let healthKitWorkoutUUID {
            tombstoneStore.addIgnoredHealthKitWorkoutUUID(healthKitWorkoutUUID, userID: pinnedUserID)
        }
        if shouldDeleteRemotely, settings.hasConfiguredServer {
            tombstoneStore.addPendingDeleteRideID(rideID, userID: pinnedUserID)
        }

        modelContext.delete(ride)
        try? modelContext.save()

        let mutationTask = Task<Void, Never> {
            // 先取消并排空同一 rideID 在途上传，杜绝并发 POST 在 DELETE 之后落盘复活已删记录
            await syncService.cancelAndWaitInFlightUpload(for: rideID)

            try? await trackStore.deleteTrackFile(relativePath: relativePath)
            await RideRouteSnapshotStore.shared.removeSnapshots(for: rideID)
            await analysisService.deleteCachedReport(for: rideID)

            if shouldDeleteRemotely, settings.hasConfiguredServer {
                let deleted = await syncService.deleteRemoteRide(
                    rideID: rideID,
                    settings: settings,
                    userID: pinnedUserID
                )
                if deleted {
                    tombstoneStore.removePendingDeleteRideID(rideID, userID: pinnedUserID)
                }
            }

            if let healthKitWorkoutUUID, settings.hasConfiguredServer {
                _ = await syncService.reportIgnoredHealthKitWorkoutUUID(
                    healthKitWorkoutUUID,
                    settings: settings,
                    userID: pinnedUserID
                )
            }
        }
        syncService.registerBackgroundMutationTask(mutationTask)
    }
}

struct RideHistoryListView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore
    @Query(sort: \RideRecord.startDate, order: .reverse) private var rides: [RideRecord]

    @Binding var navigationPath: [UUID]
    let onGoToRide: @MainActor () -> Void
    let trackStore: any TrackFileStoreProtocol
    let gpxExporter: any GPXExportServiceProtocol
    let syncService: any RideSyncServiceProtocol
    let locationResolver: any RideLocationResolving
    let analysisService: any RideAnalysisServiceProtocol

    @State private var syncBannerMessage: String?
    @State private var selectedPeriod: RideHistoryPeriod = .week
    @State private var searchText = ""
    @State private var isSettingsSheetPresented = false
    @State private var pendingDeleteRide: RideRecord?
    @State private var posterSheetItem: HistoryPosterSheetItem?
    @State private var cropSheetItem: HistoryCropSheetItem?
    @State private var exportedGPXItem: HistoryExportedGPXShareItem?
    @State private var pendingCleanupGPXFileURL: URL?
    @State private var isRunningContextTrackAction = false
    @State private var contextActionErrorMessage: String?
    @State private var derivedCache = RideHistoryDerivedCache()
    @State private var snapshotRetryToken = 0

    init(
        navigationPath: Binding<[UUID]> = .constant([]),
        onGoToRide: @escaping @MainActor () -> Void = {},
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        gpxExporter: any GPXExportServiceProtocol = GPXExporter(),
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        locationResolver: any RideLocationResolving = RideLocationResolver.shared,
        analysisService: any RideAnalysisServiceProtocol = RideAnalysisService.shared
    ) {
        self._navigationPath = navigationPath
        self.onGoToRide = onGoToRide
        self.trackStore = trackStore
        self.gpxExporter = gpxExporter
        self.syncService = syncService
        self.locationResolver = locationResolver
        self.analysisService = analysisService
    }

    private var prefetchTriggerKey: String {
        let topKeys = rides.lazy
            .filter { ride in
                ride.syncStatus == .synced && !RideRecord.shouldExcludeFromCloudSync(
                    totalDistance: ride.totalDistance,
                    movingTime: ride.movingTime,
                    trackPointCount: ride.trackPointCount
                )
            }
            .prefix(RideAnalysisService.maxPrefetchCount)
            .map { "\($0.id.uuidString):\(Int($0.updatedAt.timeIntervalSince1970))" }
            .joined(separator: ",")
        return "\(analysisService.currentUserID())|\(settingsStore.settings.hasConfiguredServer)|\(settingsStore.settings.maxHeartRate)|\(settingsStore.settings.restingHeartRate)|\(settingsStore.settings.bikeType.rawValue)|\(topKeys)"
    }

    var body: some View {
        Group {
            if rides.isEmpty {
                emptyStateScrollableView
            } else {
                rideFeedList
            }
        }
        .background(VeloPalette.canvasBackground)
        .navigationTitle("活动")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isSettingsSheetPresented = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(VeloPalette.primaryText)
                }
                .tint(VeloPalette.primaryText)
                .accessibilityLabel("打开设置")
            }
        }
        .navigationDestination(for: UUID.self) { rideID in
            if let ride = rides.first(where: { $0.id == rideID }) {
                RideDetailView(
                    ride: ride,
                    trackStore: trackStore,
                    syncService: syncService,
                    locationResolver: locationResolver,
                    analysisService: analysisService
                )
            }
        }
        .sheet(isPresented: $isSettingsSheetPresented) {
            SettingsView(syncService: syncService)
                .presentationBackground(VeloPalette.canvasBackground)
        }
        .fullScreenCover(item: $posterSheetItem) { item in
            RideShareStudioView(
                ride: item.ride,
                fallbackDrivetrain: settingsStore.settings.di2DrivetrainConfig,
                trackStore: trackStore,
                syncService: syncService
            )
        }
        .sheet(item: $cropSheetItem) { item in
            RideCropView(
                ride: item.ride,
                trackPoints: item.trackPoints,
                trackStore: trackStore,
                syncService: syncService
            ) {
                snapshotRetryToken += 1
            }
        }
        .sheet(item: $exportedGPXItem, onDismiss: {
            if let urlToClean = pendingCleanupGPXFileURL {
                pendingCleanupGPXFileURL = nil
                GPXExporter.cleanupTemporaryExportedFile(at: urlToClean)
            }
        }) { item in
            ActivityShareSheet(fileURL: item.url)
        }
        .alert(
            "操作提示",
            isPresented: Binding(
                get: { contextActionErrorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        contextActionErrorMessage = nil
                    }
                }
            )
        ) {
            Button("确定", role: .cancel) {
                contextActionErrorMessage = nil
            }
        } message: {
            Text(contextActionErrorMessage ?? "")
        }
        .confirmationDialog(
            "删除活动？",
            isPresented: Binding(
                get: { pendingDeleteRide != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingDeleteRide = nil
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteRide
        ) { ride in
            Button("删除活动", role: .destructive) {
                pendingDeleteRide = nil
                deleteRide(ride)
            }
            Button("取消", role: .cancel) {
                pendingDeleteRide = nil
            }
        } message: { _ in
            Text(
                settingsStore.settings.hasConfiguredServer
                    ? "将从本地与云端删除该条骑行记录，无法恢复。"
                    : "将删除该条本地骑行记录，无法恢复。"
            )
        }
        .onChange(of: rides.map(\.id)) { _, currentIDs in
            guard !navigationPath.isEmpty else { return }
            let existingIDSet = Set(currentIDs)
            var remapped: [UUID] = []
            remapped.reserveCapacity(navigationPath.count)
            for id in navigationPath {
                if existingIDSet.contains(id) {
                    remapped.append(id)
                } else if let canonical = syncService.canonicalRideIDRedirect(for: id),
                          existingIDSet.contains(canonical) {
                    if !remapped.contains(canonical) {
                        remapped.append(canonical)
                    }
                }
            }
            if remapped != navigationPath {
                navigationPath = remapped
            }
        }
        .onChange(of: navigationPath.isEmpty) { wasEmpty, isEmpty in
            if !wasEmpty && isEmpty {
                snapshotRetryToken += 1
            }
        }
        .task(id: prefetchTriggerKey) {
            let recentRides = Array(rides.prefix(12))
            let settings = settingsStore.settings
            let service = analysisService
            await Task(priority: .utility) { @MainActor in
                await service.prefetchRecentReports(for: recentRides, settings: settings)
            }.value
        }
    }

    // MARK: - 原生系统画布卡片动态流（统一 20pt 外边距基准线）

    private var rideFeedList: some View {
        let derived = derivedCache.derivedData(for: rides)
        let summary = derived.rhythmSummary
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !trimmedQuery.isEmpty
        let activePeriodSummary = derived.periodSummaries[selectedPeriod]
            ?? RideHistoryPeriodSummary(
                period: selectedPeriod,
                rideCount: 0,
                totalDistanceMeters: 0,
                totalElevationGainMeters: 0
            )
        let sections: [RideMonthSection]
        if isSearching {
            let calendar = Calendar.current
            let matched = rides.filter { ride in
                RideHistorySearchFilter.matches(
                    query: trimmedQuery,
                    title: ride.title,
                    locationName: ride.locationName,
                    startDate: ride.startDate,
                    calendar: calendar
                )
            }
            sections = RideHistoryDerivedCache.buildMonthSections(for: matched, calendar: calendar)
        } else {
            sections = derived.monthSections
        }

        return List {
            if let syncBannerMessage {
                syncStatusBanner(message: syncBannerMessage)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(VeloPalette.canvasBackground)
                    .listRowSeparator(.hidden)
            }

            if !isSearching {
                RideHistoryPeriodSummaryHeader(
                    selectedPeriod: $selectedPeriod,
                    summary: activePeriodSummary
                )
                .padding(.horizontal, 20)
                .padding(.top, 6)
                .padding(.bottom, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowInsets(EdgeInsets())
                .listRowBackground(VeloPalette.canvasBackground)
                .listRowSeparator(.hidden)

                RideRhythmHeaderCard(summary: summary)
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(VeloPalette.canvasBackground)
                    .listRowSeparator(.hidden)
            }

            if isSearching && sections.isEmpty {
                ContentUnavailableView.search(text: trimmedQuery)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(VeloPalette.canvasBackground)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(Array(sections.enumerated()), id: \.element.id) { sectionIndex, section in
                    monthSectionHeader(section)
                        .padding(.horizontal, 20)
                        .padding(.top, sectionIndex == 0 ? 12 : 20)
                        .padding(.bottom, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(VeloPalette.canvasBackground)
                        .listRowSeparator(.hidden)

                    ForEach(Array(section.rides.enumerated()), id: \.element.id) { rideIndex, ride in
                        let isLastInSection = rideIndex == section.rides.count - 1
                        let isLastOverall = sectionIndex == sections.count - 1 && isLastInSection

                        Button {
                            guard navigationPath.isEmpty else { return }
                            navigationPath.append(ride.id)
                        } label: {
                            rideFeedCard(ride)
                                .padding(.horizontal, 20)
                                .padding(.top, 7)
                                .padding(.bottom, isLastOverall ? 22 : 7)
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(VeloPalette.canvasBackground)
                        .listRowSeparator(.hidden)
                        .task(id: ride.id) {
                            await resolveLocationIfNeeded(for: ride)
                        }
                        .contextMenu {
                            rideRowContextMenu(for: ride)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                HapticFeedback.light()
                                pendingDeleteRide = ride
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(VeloPalette.canvasBackground)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "搜索路线、地点或月份"
        )
        .refreshable {
            await performPullToRefreshSync()
        }
    }

    @ViewBuilder
    private func rideRowContextMenu(for ride: RideRecord) -> some View {
        Button {
            HapticFeedback.light()
            posterSheetItem = HistoryPosterSheetItem(ride: ride)
        } label: {
            Label("生成海报", systemImage: "photo")
        }

        if ride.trackPointCount >= 4 {
            Button {
                HapticFeedback.light()
                Task {
                    await openCropSheet(for: ride)
                }
            } label: {
                Label("裁剪轨迹", systemImage: "scissors")
            }
            .disabled(isRunningContextTrackAction)
        }

        Button {
            HapticFeedback.light()
            Task {
                await exportGPX(for: ride)
            }
        } label: {
            Label("导出 GPX", systemImage: "square.and.arrow.up")
        }
        .disabled(isRunningContextTrackAction)

        Divider()

        Button(role: .destructive) {
            HapticFeedback.light()
            pendingDeleteRide = ride
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    // MARK: - 月度分组眉标

    private func monthSectionHeader(_ section: RideMonthSection) -> some View {
        let distanceText = RideMetricsFormatter.summaryDistanceKm(section.totalDistanceMeters)

        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(section.title)
                .font(VeloTypography.sectionTitle(size: 17))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)

            Spacer(minLength: 8)

            Text("\(distanceText) km · \(section.rides.count) 次")
                .font(VeloTypography.caption(size: 12.5, weight: .regular))
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)
        }
    }

    // MARK: - 单条活动 16pt 圆角原生卡片

    private func rideFeedCard(_ ride: RideRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // 标题行：19pt Semibold 主标题 + 右侧仅待同步/失败时极低调状态小点
            HStack(alignment: .center, spacing: 8) {
                Text(ride.title)
                    .font(VeloTypography.sectionTitle(size: 19))
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineSpacing(2)
                    .lineLimit(2)

                Spacer(minLength: 8)

                subtleSyncIndicator(for: ride.syncStatus)
            }

            // 副标题行：13pt 次级灰精简日期时间、地名与显著爬升（>= 30 m）
            Text(metaLineText(for: ride))
                .font(VeloTypography.metricLabel(size: 13, weight: .regular))
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.top, 6)

            // 核心数据三列等宽均分（距离 ｜ 平均速度 ｜ 移动时间）
            feedMetricsRow(for: ride)
                .padding(.top, 16)

            // 卡片内齐平圆角路线缩略图（无有效轨迹时自动不占位，缺失本地轨迹时受控并发自动云端补拉，随 updatedAt 自动刷新）
            if ride.trackPointCount >= 2 {
                RideMiniRoutePreview(
                    rideID: ride.id,
                    updatedAt: ride.updatedAt,
                    trackRelativePath: ride.trackFileRelativePath,
                    trackPointCount: ride.trackPointCount,
                    trackStore: trackStore,
                    syncStatus: ride.syncStatus,
                    syncService: syncService,
                    settings: settingsStore.settings,
                    retryToken: snapshotRetryToken,
                    horizontalPadding: 0,
                    cornerRadius: 12,
                    height: 184
                )
                .padding(.top, 16)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .veloCardChrome(cornerRadius: 16)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func metaLineText(for ride: RideRecord) -> String {
        let components = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: ride.startDate)
        let month = components.month ?? 1
        let day = components.day ?? 1
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        var parts = [String(format: "%d月%d日 %02d:%02d", month, day, hour, minute)]

        if let location = RideMetricsFormatter.cleanedLocationName(ride.locationName) {
            parts.append(location)
        }

        if ride.totalElevationGain.isFinite, ride.totalElevationGain >= 30.0 {
            parts.append("爬升 \(RideMetricsFormatter.elevationMeters(ride.totalElevationGain)) m")
        }

        return parts.joined(separator: " · ")
    }

    private func feedMetricsRow(for ride: RideRecord) -> some View {
        HStack(alignment: .top, spacing: 14) {
            feedMetricColumn(label: "距离") {
                VeloMetricValueText(
                    value: RideMetricsFormatter.distanceKm(ride.totalDistance),
                    unit: "km",
                    valueFontSize: 20,
                    unitFontSize: 13,
                    unitColor: VeloPalette.secondaryText,
                    unitSpacing: 1.5
                )
            }

            feedMetricColumn(label: "平均速度") {
                VeloMetricValueText(
                    value: RideMetricsFormatter.speedKmh(ride.averageMovingSpeed),
                    unit: "km/h",
                    valueFontSize: 20,
                    unitFontSize: 13,
                    unitColor: VeloPalette.secondaryText,
                    unitSpacing: 1.5
                )
            }

            feedMetricColumn(label: "移动时间") {
                VeloMetricValueText(
                    segments: RideMetricsFormatter.stravaFeedDurationSegments(ride.movingTime),
                    valueFontSize: 20,
                    unitFontSize: 13,
                    unitColor: VeloPalette.secondaryText,
                    unitSpacing: 1.5,
                    segmentSpacing: 3.5
                )
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func feedMetricColumn<ValueContent: View>(
        label: String,
        @ViewBuilder value: () -> ValueContent
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(VeloTypography.metricLabel(size: 12.5, weight: .regular))
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)

            value()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 已同步与本地状态完全留白，仅在待同步或同步失败时于标题右侧显示极低调状态小点。
    @ViewBuilder
    private func subtleSyncIndicator(for status: RideSyncStatus) -> some View {
        switch status {
        case .pendingUpload:
            Circle()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 6, height: 6)
                .accessibilityLabel(status.displayName)
        case .failed:
            Circle()
                .fill(VeloPalette.statusAmber)
                .frame(width: 6, height: 6)
                .accessibilityLabel(status.displayName)
        case .synced, .localOnly:
            EmptyView()
        }
    }

    // MARK: - 极简空状态

    private var emptyStateScrollableView: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    if let syncBannerMessage {
                        syncStatusBanner(message: syncBannerMessage)
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                    }

                    Spacer(minLength: 0)

                    Image(systemName: "bicycle")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(VeloPalette.secondaryText)

                    Text("暂无骑行活动")
                        .font(VeloTypography.sectionTitle(size: 17))
                        .foregroundStyle(VeloPalette.primaryText)

                    Text("完成首次骑行，或下拉导入 Apple 健康记录")
                        .font(VeloTypography.body(size: 14, weight: .regular))
                        .foregroundStyle(VeloPalette.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)

                    Button {
                        HapticFeedback.light()
                        onGoToRide()
                    } label: {
                        Text("去骑行")
                            .font(VeloTypography.body(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 24)
                            .frame(height: 40)
                            .background(VeloPalette.athleticBlue, in: Capsule())
                    }
                    .buttonStyle(.veloTactilePress)
                    .padding(.top, 6)

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: proxy.size.height)
            }
            .background(VeloPalette.canvasBackground)
            .refreshable {
                await performPullToRefreshSync()
            }
        }
    }

    private func syncStatusBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.icloud")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeloPalette.statusAmber)

            Text(message)
                .font(VeloTypography.caption(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer()

            Button("关闭") {
                syncBannerMessage = nil
            }
            .font(VeloTypography.caption(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(VeloPalette.secondarySurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 可见活动静默逆地理编码与持久化回写

    private func resolveLocationIfNeeded(for ride: RideRecord) async {
        let existing = ride.locationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard existing.isEmpty else { return }
        guard ride.trackPointCount > 0 else { return }

        let rideID = ride.id
        let now = Date()
        guard !derivedCache.attemptedLocationRideIDs.contains(rideID),
              !derivedCache.inFlightLocationRideIDs.contains(rideID),
              (derivedCache.locationRetryCooldownUntil[rideID] ?? .distantPast) <= now else {
            return
        }

        // 快速滑动列表时让出 180ms 窗口，滚出屏幕的单元格自动取消，避免同步触发大轨迹 JSON 解码峰值
        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled else { return }
        guard !derivedCache.attemptedLocationRideIDs.contains(rideID),
              !derivedCache.inFlightLocationRideIDs.contains(rideID),
              (derivedCache.locationRetryCooldownUntil[rideID] ?? .distantPast) <= Date() else {
            return
        }
        derivedCache.inFlightLocationRideIDs.insert(rideID)
        defer { derivedCache.inFlightLocationRideIDs.remove(rideID) }

        let relativePath = ride.trackFileRelativePath
        let store = trackStore
        let origin = await Task.detached(priority: .background) { () -> (Double, Double)? in
            guard let points = try? await store.loadTrackPoints(relativePath: relativePath),
                  let first = points.first else {
                return nil
            }
            return (first.latitude, first.longitude)
        }.value

        guard !Task.isCancelled else { return }
        guard let (lat, lon) = origin else {
            derivedCache.locationRetryCooldownUntil[rideID] = Date().addingTimeInterval(30)
            return
        }
        guard RideLocationResolver.isValidCoordinate(latitude: lat, longitude: lon) else {
            derivedCache.attemptedLocationRideIDs.insert(rideID)
            return
        }

        let resolved = await locationResolver.resolveLocationName(
            latitude: lat,
            longitude: lon
        )
        guard !Task.isCancelled else { return }
        guard let cleaned = resolved?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleaned.isEmpty else {
            // 离线或逆地理编码临时失败时仅设 30s 短冷却，回网或刷新后自动重试
            derivedCache.locationRetryCooldownUntil[rideID] = Date().addingTimeInterval(30)
            return
        }

        derivedCache.attemptedLocationRideIDs.insert(rideID)
        derivedCache.locationRetryCooldownUntil.removeValue(forKey: rideID)

        _ = await RideLocationPersistenceCoordinator.persistAndSyncLocationName(
            cleaned,
            for: ride,
            modelContext: modelContext,
            settings: settingsStore.settings,
            syncService: syncService
        )
    }

    // MARK: - 下拉双向同步与联动删除

    private func performPullToRefreshSync() async {
        derivedCache.locationRetryCooldownUntil.removeAll()
        let initialSettings = settingsStore.settings

        guard initialSettings.hasConfiguredServer else {
            syncBannerMessage = nil
            _ = await HealthKitRideImportService.shared.importNewRidesIfAuthorized(
                modelContext: modelContext,
                settings: initialSettings,
                ignoreCooldown: true,
                triggerBackgroundSync: false,
                onSettingsCalibrated: { updated in
                    settingsStore.settings = updated
                }
            )
            return
        }

        // 云端优先：先拉取云端最新记录、用户档案与删除/忽略墓碑，再执行 Apple 健康导入，
        // 避免云端已删或已编辑记录在下拉刷新瞬间被本地 HealthKit 抢跑重建。
        syncBannerMessage = nil
        do {
            let summary = try await syncService.syncAll(
                modelContext: modelContext,
                settings: initialSettings,
                forceFullSync: false,
                onRemoteProfileMerged: { merged in
                    settingsStore.applySynchronizedProfile(merged)
                }
            )
            if summary.failedCount > 0 {
                syncBannerMessage = "部分活动同步失败"
            }

            let postSyncSettings = settingsStore.settings
            _ = await HealthKitRideImportService.shared.importNewRidesIfAuthorized(
                modelContext: modelContext,
                settings: postSyncSettings,
                ignoreCooldown: true,
                triggerBackgroundSync: true,
                onSettingsCalibrated: { updated in
                    settingsStore.settings = updated
                }
            )

            snapshotRetryToken += 1
            let recentRides = Array(rides.prefix(12))
            let service = analysisService
            let finalSettings = settingsStore.settings
            Task(priority: .utility) { @MainActor in
                await service.prefetchRecentReports(for: recentRides, settings: finalSettings)
            }
        } catch RideSyncError.unauthorized {
            syncBannerMessage = "同步失败：服务认证失败"
        } catch {
            syncBannerMessage = Self.isOfflineNetworkError(error)
                ? "网络未连接"
                : "同步失败，请稍后重试"
        }
    }

    private static func isOfflineNetworkError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return true
            default:
                return false
            }
        }
        if case let RideSyncError.networkError(description) = error {
            let lower = description.lowercased()
            if lower.contains("offline")
                || lower.contains("not connected to the internet")
                || lower.contains("network connection was lost")
                || lower.contains("data is not allowed")
                || description.contains("似乎已断开与互联网的连接")
                || description.contains("网络连接已中断")
                || description.contains("尚未接入互联网") {
                return true
            }
        }
        return false
    }

    // MARK: - 列表行长按菜单安全异步轨迹加载 / 裁剪 / GPX 导出

    private func loadTrackPointsForContextAction(for ride: RideRecord) async -> [TrackPoint] {
        let relativePath = ride.trackFileRelativePath
        let canonicalPath = trackStore.relativePath(for: ride.id)
        let expectedCount = ride.trackPointCount
        let store = trackStore
        let settings = settingsStore.settings

        let localPoints = await Task.detached(priority: .userInitiated) { () -> [TrackPoint]? in
            if !relativePath.isEmpty,
               let points = try? await store.loadTrackPoints(relativePath: relativePath),
               (!points.isEmpty || expectedCount == 0) {
                return points
            }
            if canonicalPath != relativePath,
               let points = try? await store.loadTrackPoints(relativePath: canonicalPath),
               (!points.isEmpty || expectedCount == 0) {
                return points
            }
            return nil
        }.value

        if let localPoints, !localPoints.isEmpty {
            return localPoints
        }
        if settings.hasConfiguredServer,
           let remotePoints = try? await syncService.fetchTracksIfNeeded(for: ride, settings: settings) {
            return remotePoints
        }
        return localPoints ?? []
    }

    private func openCropSheet(for ride: RideRecord) async {
        guard !isRunningContextTrackAction else { return }
        isRunningContextTrackAction = true
        defer { isRunningContextTrackAction = false }

        let points = await loadTrackPointsForContextAction(for: ride)
        guard !Task.isCancelled else { return }
        guard points.count >= 4 else {
            contextActionErrorMessage = "暂无可裁剪的有效轨迹。"
            return
        }
        cropSheetItem = HistoryCropSheetItem(ride: ride, trackPoints: points)
    }

    private func exportGPX(for ride: RideRecord) async {
        guard !isRunningContextTrackAction else { return }
        isRunningContextTrackAction = true
        defer { isRunningContextTrackAction = false }

        let points = await loadTrackPointsForContextAction(for: ride)
        guard !Task.isCancelled else { return }
        guard !points.isEmpty else {
            contextActionErrorMessage = "暂无有效轨迹，无法导出。"
            return
        }

        let payload = ride.makeUploadPayload(trackPoints: points)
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
            exportedGPXItem = HistoryExportedGPXShareItem(url: fileURL)
        } catch {
            guard !Task.isCancelled else { return }
            contextActionErrorMessage = "导出失败，请重试。"
        }
    }

    private func deleteRide(_ ride: RideRecord) {
        let rideID = ride.id
        navigationPath.removeAll { $0 == rideID }
        RideDeletionCoordinator.deleteRide(
            ride,
            modelContext: modelContext,
            settings: settingsStore.settings,
            trackStore: trackStore,
            syncService: syncService,
            analysisService: analysisService
        )
    }
}

// MARK: - 紧凑周期汇总头栏（本周 / 本月 / 今年）

private struct RideHistoryPeriodSummaryHeader: View {
    @Binding var selectedPeriod: RideHistoryPeriod
    let summary: RideHistoryPeriodSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("统计周期", selection: $selectedPeriod) {
                ForEach(RideHistoryPeriod.allCases) { period in
                    Text(period.title).tag(period)
                }
            }
            .pickerStyle(.segmented)

            HStack(alignment: .top, spacing: 12) {
                summaryColumn(label: "次数") {
                    VeloMetricValueText(
                        value: "\(summary.rideCount)",
                        unit: "次",
                        valueFontSize: 22,
                        unitFontSize: 13,
                        unitColor: VeloPalette.secondaryText,
                        unitSpacing: 2
                    )
                }

                summaryColumn(label: "里程") {
                    VeloMetricValueText(
                        value: RideMetricsFormatter.summaryDistanceKm(summary.totalDistanceMeters),
                        unit: "km",
                        valueFontSize: 22,
                        unitFontSize: 13,
                        unitColor: VeloPalette.secondaryText,
                        unitSpacing: 2
                    )
                }

                summaryColumn(label: "爬升") {
                    VeloMetricValueText(
                        value: RideMetricsFormatter.elevationMeters(summary.totalElevationGainMeters),
                        unit: "m",
                        valueFontSize: 22,
                        unitFontSize: 13,
                        unitColor: VeloPalette.secondaryText,
                        unitSpacing: 2
                    )
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .veloCardChrome(cornerRadius: 16)
    }

    private func summaryColumn<ValueContent: View>(
        label: String,
        @ViewBuilder value: () -> ValueContent
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(VeloTypography.metricLabel(size: 12.5, weight: .regular))
                .foregroundStyle(VeloPalette.secondaryText)
                .lineLimit(1)

            value()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 《近 14 天骑行节奏微条》封面主角卡片

/// 置于“活动”页最顶部的静默画布 × 鲜活运动绿节奏卡片：
/// - 左侧展示近 14 天标准等宽主里程与全部历史累计摘要；
/// - 右侧按自然日从 13 天前排到今天渲染 14 根鲜活运动绿渐变圆角微条（今日柱满饱和运动绿高亮，无骑行日为 4pt 淡灰圆点）。
struct RideRhythmHeaderCard: View {
    let summary: RideRhythmSummary

    private let barWidth: CGFloat = 5.0
    private let barSpacing: CGFloat = 4.5
    private let minBarHeight: CGFloat = 12.0
    private let maxBarHeight: CGFloat = 44.0

    private var recentDistanceText: String {
        RideMetricsFormatter.summaryDistanceKm(summary.recent14DayDistanceMeters)
    }

    private var allTimeCaption: String {
        let allTimeText = RideMetricsFormatter.summaryDistanceKm(summary.allTimeDistanceMeters)
        return "\(summary.allTimeRideCount) 次骑行 · 累计 \(allTimeText) km"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 14) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("近 14 天")
                        .font(VeloTypography.metricLabel(size: 12.5, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)
                        .lineLimit(1)

                    VeloMetricValueText(
                        value: recentDistanceText,
                        unit: "km",
                        valueFontSize: 32,
                        valueWeight: .semibold,
                        unitFontSize: 13.5,
                        unitWeight: .medium,
                        valueColor: VeloPalette.primaryText,
                        unitColor: VeloPalette.secondaryText,
                        unitSpacing: 3.5
                    )
                    .padding(.top, 5)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(alignment: .bottom, spacing: barSpacing) {
                    ForEach(summary.days) { bucket in
                        rhythmColumn(for: bucket)
                    }
                }
                .frame(height: maxBarHeight, alignment: .bottom)
                .fixedSize(horizontal: true, vertical: false)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(allTimeCaption)
                    .font(VeloTypography.metricLabel(size: 12.5, weight: .regular))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)

                Spacer(minLength: 8)

                Text("今")
                    .font(VeloTypography.caption(size: 10.5, weight: summary.hasRideToday ? .semibold : .medium))
                    .foregroundStyle(
                        summary.hasRideToday
                            ? VeloPalette.athleticGreen
                            : VeloPalette.secondaryText
                    )
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 17)
        .frame(minHeight: 102)
        .frame(maxWidth: .infinity, alignment: .leading)
        .veloCardChrome(cornerRadius: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("近 14 天累计骑行 \(recentDistanceText) 公里，活跃 \(summary.recent14DayActiveDays) 天；全部 \(allTimeCaption)")
    }

    @ViewBuilder
    private func rhythmColumn(for bucket: RideRhythmDayBucket) -> some View {
        ZStack(alignment: .bottom) {
            if bucket.hasActivity {
                let topAlpha: Double = bucket.isTodayHighlighted
                    ? 1.0
                    : (0.44 + 0.28 * min(1.0, max(0.0, bucket.normalizedHeightRatio)))
                let bottomAlpha: Double = bucket.isTodayHighlighted
                    ? 0.78
                    : (topAlpha * 0.58)

                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                VeloPalette.athleticGreen.opacity(topAlpha),
                                VeloPalette.athleticGreen.opacity(bottomAlpha),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(
                        width: barWidth,
                        height: bucket.barHeight(
                            minHeight: minBarHeight,
                            maxHeight: maxBarHeight
                        )
                    )
            } else {
                Circle()
                    .fill(VeloPalette.rhythmInactiveDot)
                    .frame(width: 4, height: 4)
            }
        }
        .frame(width: barWidth, height: maxBarHeight, alignment: .bottom)
    }
}

#Preview {
    NavigationStack {
        RideHistoryListView()
    }
    .environment(CyclingSessionManager())
    .environment(RideSettingsStore())
    .modelContainer(for: RideRecord.self, inMemory: true)
}

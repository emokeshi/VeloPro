//
//  MainTabView.swift
//  VeloPro
//

import SwiftData
import SwiftUI

/// 应用主导航 Tab 枚举（极简双 Tab：骑行 / 活动）。
enum AppTab: Hashable {
    case ride
    case activities
}

/// 启动与回前台云端恢复/离线重传协调器（抽离纯协调逻辑便于单元测试覆盖）。
@MainActor
enum RideStartupSyncCoordinator {
    static let foregroundAutoRetryCooldownSeconds: TimeInterval = 30.0

    /// 判定回到前台时是否允许执行空闲态后台同步与 Apple 健康身体档案/锻炼导入刷新；
    /// 骑行活跃期（`.riding` / `.autoPaused` / `.manualPaused`）一律跳过，避免 4 小时锁屏解锁瞬间主线程与健康库抖动。
    static func shouldRunForegroundIdleRefresh(for rideState: RideState) -> Bool {
        !rideState.isActiveSession
    }

    /// 校验本地 SwiftData 骑行库是否为空（用于识别重装/换机空库首启场景）。
    static func isLocalRideStoreEmpty(modelContext: ModelContext) -> Bool {
        let count = (try? modelContext.fetchCount(FetchDescriptor<RideRecord>())) ?? 0
        return count == 0
    }

    /// 检查本地是否存在待同步至云端的工作（待上传/失败记录、离线待删队列、离线新增健康忽略墓碑或待同步档案）。
    static func hasPendingCloudWork(
        modelContext: ModelContext,
        settings: RideSettings,
        syncService: any RideSyncServiceProtocol,
        tombstoneStore: RideSyncTombstoneStore
    ) -> Bool {
        guard settings.hasConfiguredServer else { return false }
        if !tombstoneStore.pendingDeleteRideIDs.isEmpty {
            return true
        }
        if !tombstoneStore.pendingIgnoredHealthKitWorkoutUUIDs.isEmpty {
            return true
        }
        if syncService.needsUserProfileSync(settings: settings) {
            return true
        }
        let pendingRaw = RideSyncStatus.pendingUpload.rawValue
        let failedRaw = RideSyncStatus.failed.rawValue
        let descriptor = FetchDescriptor<RideRecord>(
            predicate: #Predicate<RideRecord> { record in
                (record.syncStatusRaw == pendingRaw || record.syncStatusRaw == failedRaw)
                    && (record.totalDistance >= 50.0 || (record.movingTime >= 15.0 && record.trackPointCount > 0))
            }
        )
        return ((try? modelContext.fetchCount(descriptor)) ?? 0) > 0
    }

    /// 重装/空库首启顺序护栏：若已配置服务器且本地 SwiftData 为空，必须先成功完成一次云端全量拉取
    /// （恢复历史骑行、用户档案与 `ignored_healthkit_uuids` 墓碑）后才允许触发 HealthKit 静默导入；
    /// 若离线或拉取失败，跳过本次自动健康导入，防止空库抢跑覆盖云端编辑/删除墓碑。
    @discardableResult
    static func runStartupCloudRestoreThenHealthKitImport(
        modelContext: ModelContext,
        settings: RideSettings,
        syncService: any RideSyncServiceProtocol,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)? = nil,
        importHealthKit: @MainActor () async -> Void
    ) async -> Bool {
        if settings.hasConfiguredServer, isLocalRideStoreEmpty(modelContext: modelContext) {
            do {
                _ = try await syncService.syncAll(
                    modelContext: modelContext,
                    settings: settings,
                    forceFullSync: true,
                    onRemoteProfileMerged: onRemoteProfileMerged
                )
            } catch {
                return false
            }
            await importHealthKit()
            return true
        }
        await importHealthKit()
        return false
    }

    /// 启动/回前台离线自动重传：带冷却防抖，当存在待上传记录、待删墓碑、待推健康忽略名单或待同步档案时静默触发 `syncAll`。
    /// - Returns: 若本次触发了重传，返回本次触发时间戳供调用方更新冷却游标；否则返回 `nil`。
    @discardableResult
    static func triggerPendingAutoRetrySyncIfNeeded(
        modelContext: ModelContext,
        settings: RideSettings,
        isIdle: Bool,
        lastAttemptDate: Date?,
        now: Date = Date(),
        cooldownSeconds: TimeInterval = foregroundAutoRetryCooldownSeconds,
        syncService: any RideSyncServiceProtocol,
        tombstoneStore: RideSyncTombstoneStore,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)? = nil,
        onMarkAttempted: (@MainActor (Date) -> Void)? = nil
    ) async -> Date? {
        guard isIdle, settings.hasConfiguredServer, settings.enableAutoSync else {
            return nil
        }
        if let lastAttempt = lastAttemptDate,
           now.timeIntervalSince(lastAttempt) < cooldownSeconds {
            return nil
        }
        guard hasPendingCloudWork(
            modelContext: modelContext,
            settings: settings,
            syncService: syncService,
            tombstoneStore: tombstoneStore
        ) else {
            return nil
        }
        onMarkAttempted?(now)
        _ = try? await syncService.syncAll(
            modelContext: modelContext,
            settings: settings,
            forceFullSync: false,
            onRemoteProfileMerged: onRemoteProfileMerged
        )
        return now
    }
}

/// 应用主导航容器：底部 2 个极简原生 Tab（默认直接进入地图准备开骑），骑行进行中自动隐藏底栏。
struct MainTabView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(CyclingSessionManager.self) private var sessionManager
    @Environment(RideSettingsStore.self) private var settingsStore

    private let syncService: any RideSyncServiceProtocol
    private let tombstoneStore: RideSyncTombstoneStore

    @State private var selectedTab: AppTab = .ride
    @State private var activityNavigationPath: [UUID] = []
    @State private var pendingCheckpoint: RideCheckpoint?
    @State private var isRecoveryAlertPresented = false
    @State private var isDiscardCheckpointConfirmPresented = false
    @State private var isResolvingCheckpoint = false
    @State private var checkpointSaveErrorMessage: String?
    @State private var sceneActiveImportTask: Task<Void, Never>?
    @State private var lastAutoRetrySyncDate: Date?
    @State private var lastBodyProfileRefreshDate: Date?
    @State private var lastProfileReconcileDate: Date?

    init(
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        tombstoneStore: RideSyncTombstoneStore = .shared
    ) {
        self.syncService = syncService
        self.tombstoneStore = tombstoneStore
    }

    private var isRiding: Bool {
        sessionManager.liveState.state != .idle
    }

    private var shouldHideActivitiesTabBar: Bool {
        isRiding || !activityNavigationPath.isEmpty
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("骑行", systemImage: "bicycle", value: AppTab.ride) {
                RideScreenView(
                    pendingCheckpoint: pendingCheckpoint,
                    onTapRecoveryBanner: {
                        if pendingCheckpoint != nil {
                            isRecoveryAlertPresented = true
                        }
                    },
                    onRideSaved: { rideID in
                        selectedTab = .activities
                        activityNavigationPath = [rideID]
                    }
                )
                .toolbarVisibility(isRiding ? .hidden : .automatic, for: .tabBar)
            }

            Tab("活动", systemImage: "map", value: AppTab.activities) {
                NavigationStack(path: $activityNavigationPath) {
                    RideHistoryListView(
                        navigationPath: $activityNavigationPath,
                        onGoToRide: {
                            selectedTab = .ride
                        }
                    )
                    .toolbarVisibility(shouldHideActivitiesTabBar ? .hidden : .automatic, for: .tabBar)
                }
            }
        }
        .tint(VeloPalette.athleticBlue)
        .onChange(of: sessionManager.liveState.state) { _, newState in
            if newState != .idle, selectedTab != .ride {
                selectedTab = .ride
            }
        }
        .task(priority: .utility) {
            // 让出首帧地图渲染与待命定位时间片，避免冷启动主线程卡顿
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }

            await checkPendingCheckpointIfNeeded()
            let didRunInitialFlow = await InitialPermissionCoordinator.shared.runIfNeeded {
                await runStartupCloudRestoreProfileAndHealthKitFlow(ignoreBodyProfileCooldown: true)
            }
            if !didRunInitialFlow {
                await runStartupCloudRestoreProfileAndHealthKitFlow(ignoreBodyProfileCooldown: false)
            }
            guard !Task.isCancelled else { return }
            _ = await settingsStore.runHistoricalHeartRateCalibrationIfNeeded(modelContext: modelContext)
            guard !Task.isCancelled else { return }
            let didRunRetrySync = await triggerPendingAutoRetrySyncIfNeeded()
            if !didRunRetrySync {
                await reconcileUserProfileIfNeeded(ignoreCooldown: false)
            }
            guard !Task.isCancelled else { return }
            await VoiceTTSCacheStore.shared.cleanupLegacyNamespacesIfNeeded()
            let latestSettings = settingsStore.settings
            if latestSettings.hasConfiguredServer {
                await VoiceCueService.shared.prewarmFixedVoiceCuesIfNeeded(
                    style: latestSettings.voiceCueSpeakerStyle,
                    serverSettings: latestSettings
                )
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                sceneActiveImportTask?.cancel()
                sceneActiveImportTask = nil
                sessionManager.handleApplicationScenePhaseChange(isForeground: false)
                return
            }
            guard newPhase == .active else { return }
            sessionManager.handleApplicationScenePhaseChange(isForeground: true)
            sceneActiveImportTask?.cancel()
            guard RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: sessionManager.liveState.state) else {
                sceneActiveImportTask = nil
                return
            }
            sceneActiveImportTask = Task(priority: .utility) {
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled,
                      RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: sessionManager.liveState.state) else {
                    return
                }
                let didRunRetrySync = await triggerPendingAutoRetrySyncIfNeeded()
                if !didRunRetrySync {
                    await reconcileUserProfileIfNeeded(ignoreCooldown: false)
                }
                guard !Task.isCancelled,
                      RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: sessionManager.liveState.state) else {
                    return
                }
                await refreshBodyProfile(ignoreCooldown: false)
                guard !Task.isCancelled,
                      RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: sessionManager.liveState.state) else {
                    return
                }
                await triggerSilentHealthKitImport()
                guard !Task.isCancelled,
                      RideStartupSyncCoordinator.shouldRunForegroundIdleRefresh(for: sessionManager.liveState.state) else {
                    return
                }
                let latestSettings = settingsStore.settings
                if !isRiding, latestSettings.hasConfiguredServer {
                    await VoiceCueService.shared.prewarmFixedVoiceCuesIfNeeded(
                        style: latestSettings.voiceCueSpeakerStyle,
                        serverSettings: latestSettings
                    )
                }
            }
        }
        .alert(
            "发现未结束的骑行",
            isPresented: $isRecoveryAlertPresented,
            presenting: pendingCheckpoint
        ) { checkpoint in
            Button("继续骑行") {
                guard !isResolvingCheckpoint, !sessionManager.isSaving else { return }
                selectedTab = .ride
                isResolvingCheckpoint = true
                let latestSettings = settingsStore.settings
                Task { @MainActor in
                    defer { isResolvingCheckpoint = false }
                    await sessionManager.resumeFromCheckpoint(
                        checkpoint,
                        latestSettings: latestSettings
                    )
                    if sessionManager.liveState.state.isActiveSession {
                        pendingCheckpoint = nil
                    }
                }
            }
            .disabled(isResolvingCheckpoint || sessionManager.isSaving)

            Button("直接保存") {
                guard !isResolvingCheckpoint, !sessionManager.isSaving else { return }
                isResolvingCheckpoint = true
                Task { @MainActor in
                    defer { isResolvingCheckpoint = false }
                    do {
                        let savedRide = try await sessionManager.finishFromCheckpoint(
                            checkpoint,
                            modelContext: modelContext
                        )
                        pendingCheckpoint = nil
                        selectedTab = .activities
                        activityNavigationPath = [savedRide.id]
                    } catch {
                        checkpointSaveErrorMessage = "本地保存未完成，未结束骑行已保留，请重试。"
                    }
                }
            }
            .disabled(isResolvingCheckpoint || sessionManager.isSaving)

            Button("丢弃", role: .destructive) {
                isDiscardCheckpointConfirmPresented = true
            }
            .disabled(isResolvingCheckpoint || sessionManager.isSaving)
        } message: { checkpoint in
            Text("\(RideMetricsFormatter.distanceKm(checkpoint.totalDistance)) km · \(RideMetricsFormatter.duration(checkpoint.movingTime))")
        }
        .confirmationDialog(
            "丢弃未结束的骑行？",
            isPresented: $isDiscardCheckpointConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("丢弃", role: .destructive) {
                pendingCheckpoint = nil
                Task { @MainActor in
                    await sessionManager.discardPendingCheckpoint()
                }
            }
            Button("取消", role: .cancel) {
                if pendingCheckpoint != nil {
                    isRecoveryAlertPresented = true
                }
            }
        } message: {
            Text("丢弃后将清除未保存的骑行。")
        }
        .alert(
            "保存失败",
            isPresented: Binding(
                get: { checkpointSaveErrorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        checkpointSaveErrorMessage = nil
                    }
                }
            )
        ) {
            Button("重试保存") {
                checkpointSaveErrorMessage = nil
                if pendingCheckpoint != nil {
                    isRecoveryAlertPresented = true
                }
            }
            Button("稍后处理", role: .cancel) {
                checkpointSaveErrorMessage = nil
            }
        } message: {
            Text(checkpointSaveErrorMessage ?? "本地保存未完成，请重试。")
        }
    }

    private func checkPendingCheckpointIfNeeded() async {
        guard sessionManager.liveState.state == .idle,
              pendingCheckpoint == nil else {
            return
        }
        if let checkpoint = await sessionManager.checkPendingCheckpoint() {
            pendingCheckpoint = checkpoint
            isRecoveryAlertPresented = true
        }
    }

    private func refreshBodyProfile(ignoreCooldown: Bool = false) async {
        let now = Date()
        if !ignoreCooldown,
           let lastRefresh = lastBodyProfileRefreshDate,
           now.timeIntervalSince(lastRefresh) < 60.0 {
            return
        }
        lastBodyProfileRefreshDate = now
        let profile = await HealthKitWorkoutService.shared.fetchBodyProfile()
        _ = settingsStore.applyHealthKitBodyProfile(profile)
    }

    private func reconcileUserProfileIfNeeded(ignoreCooldown: Bool = false) async {
        guard !isRiding, settingsStore.settings.hasConfiguredServer else { return }
        let now = Date()
        if !ignoreCooldown,
           let lastReconcile = lastProfileReconcileDate,
           now.timeIntervalSince(lastReconcile) < 60.0 {
            return
        }
        lastProfileReconcileDate = now
        _ = await syncService.reconcileUserProfile(
            settings: settingsStore.settings,
            onRemoteProfileMerged: { merged in
                settingsStore.applySynchronizedProfile(merged)
            }
        )
    }

    /// 冷启动顺序护栏：必须先完成云端档案双向拉取/空库全量恢复，再读取 Apple 健康身体档案与静默导入，
    /// 彻底杜绝重装或新机首次启动时 Apple 健康写入 `profileUpdatedAt = Date()` 抢跑覆盖云端真实档案。
    private func runStartupCloudRestoreProfileAndHealthKitFlow(ignoreBodyProfileCooldown: Bool) async {
        let willRunCloudRestore = settingsStore.settings.hasConfiguredServer
            && RideStartupSyncCoordinator.isLocalRideStoreEmpty(modelContext: modelContext)
        let didRunInitialCloudRestore = await RideStartupSyncCoordinator.runStartupCloudRestoreThenHealthKitImport(
            modelContext: modelContext,
            settings: settingsStore.settings,
            syncService: syncService,
            onRemoteProfileMerged: { merged in
                settingsStore.applySynchronizedProfile(merged)
            }
        ) {
            if !willRunCloudRestore {
                await reconcileUserProfileIfNeeded(ignoreCooldown: true)
            }
            await refreshBodyProfile(ignoreCooldown: ignoreBodyProfileCooldown)
            await triggerSilentHealthKitImport()
        }
        if didRunInitialCloudRestore {
            lastProfileReconcileDate = Date()
        }
    }

    @discardableResult
    private func triggerPendingAutoRetrySyncIfNeeded() async -> Bool {
        let attemptedAt = await RideStartupSyncCoordinator.triggerPendingAutoRetrySyncIfNeeded(
            modelContext: modelContext,
            settings: settingsStore.settings,
            isIdle: !isRiding,
            lastAttemptDate: lastAutoRetrySyncDate,
            syncService: syncService,
            tombstoneStore: tombstoneStore,
            onRemoteProfileMerged: { merged in
                settingsStore.applySynchronizedProfile(merged)
            },
            onMarkAttempted: { timestamp in
                lastAutoRetrySyncDate = timestamp
            }
        )
        if let attemptedAt {
            lastAutoRetrySyncDate = attemptedAt
            lastProfileReconcileDate = attemptedAt
            return true
        }
        return false
    }

    private func triggerSilentHealthKitImport() async {
        _ = await HealthKitRideImportService.shared.importNewRidesIfAuthorized(
            modelContext: modelContext,
            settings: settingsStore.settings,
            ignoreCooldown: false,
            triggerBackgroundSync: true,
            onSettingsCalibrated: { updated in
                settingsStore.settings = updated
            }
        )
    }
}

#Preview {
    MainTabView()
        .environment(CyclingSessionManager())
        .environment(RideSettingsStore())
        .modelContainer(for: RideRecord.self, inMemory: true)
}

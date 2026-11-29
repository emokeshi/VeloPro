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

/// 应用主导航容器：底部 2 个极简原生 Tab（默认直接进入地图准备开骑），骑行进行中自动隐藏底栏。
struct MainTabView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(CyclingSessionManager.self) private var sessionManager
    @Environment(RideSettingsStore.self) private var settingsStore

    @State private var selectedTab: AppTab = .ride
    @State private var activityNavigationPath: [UUID] = []
    @State private var pendingCheckpoint: RideCheckpoint?
    @State private var isRecoveryAlertPresented = false
    @State private var isDiscardCheckpointConfirmPresented = false
    @State private var isResolvingCheckpoint = false
    @State private var sceneActiveImportTask: Task<Void, Never>?

    private var isRiding: Bool {
        sessionManager.liveState.state != .idle
    }

    private var shouldHideActivitiesTabBar: Bool {
        isRiding || !activityNavigationPath.isEmpty
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("骑行", systemImage: "bicycle", value: AppTab.ride) {
                NavigationStack {
                    RideScreenView()
                        .toolbarVisibility(.hidden, for: .navigationBar)
                        .toolbarVisibility(isRiding ? .hidden : .visible, for: .tabBar)
                }
                .toolbarVisibility(isRiding ? .hidden : .visible, for: .tabBar)
            }

            Tab("活动", systemImage: "map", value: AppTab.activities) {
                NavigationStack(path: $activityNavigationPath) {
                    RideHistoryListView(navigationPath: $activityNavigationPath)
                        .toolbarVisibility(shouldHideActivitiesTabBar ? .hidden : .visible, for: .tabBar)
                }
                .toolbarVisibility(shouldHideActivitiesTabBar ? .hidden : .visible, for: .tabBar)
            }
        }
        .tint(VeloPalette.cyclingOrange)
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
                await refreshBodyProfile()
                await triggerSilentHealthKitImport()
            }
            if !didRunInitialFlow {
                await triggerSilentHealthKitImport()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            sceneActiveImportTask?.cancel()
            sceneActiveImportTask = Task(priority: .utility) {
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                await triggerSilentHealthKitImport()
            }
        }
        .alert(
            "发现未结束的骑行",
            isPresented: $isRecoveryAlertPresented,
            presenting: pendingCheckpoint
        ) { checkpoint in
            Button("继续骑行") {
                selectedTab = .ride
                pendingCheckpoint = nil
                Task { @MainActor in
                    await sessionManager.resumeFromCheckpoint(checkpoint)
                }
            }
            .disabled(isResolvingCheckpoint || sessionManager.isSaving)

            Button("直接保存") {
                guard !isResolvingCheckpoint, !sessionManager.isSaving else { return }
                isResolvingCheckpoint = true
                Task { @MainActor in
                    defer { isResolvingCheckpoint = false }
                    if (try? await sessionManager.finishFromCheckpoint(
                        checkpoint,
                        modelContext: modelContext
                    )) != nil {
                        pendingCheckpoint = nil
                        selectedTab = .activities
                    }
                }
            }
            .disabled(isResolvingCheckpoint || sessionManager.isSaving)

            Button("舍弃", role: .destructive) {
                isDiscardCheckpointConfirmPresented = true
            }
            .disabled(isResolvingCheckpoint || sessionManager.isSaving)
        } message: { checkpoint in
            Text("\(RideMetricsFormatter.distanceKm(checkpoint.totalDistance)) km · \(RideMetricsFormatter.duration(checkpoint.movingTime))")
        }
        .confirmationDialog(
            "舍弃未结束的骑行？",
            isPresented: $isDiscardCheckpointConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("舍弃", role: .destructive) {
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
            Text("舍弃后本地断点与未保存轨迹将被永久清除。")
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

    private func refreshBodyProfile() async {
        let profile = await HealthKitWorkoutService.shared.fetchBodyProfile()
        settingsStore.applyHealthKitBodyProfile(profile)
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

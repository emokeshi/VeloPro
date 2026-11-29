//
//  VeloProApp.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import SwiftData
import SwiftUI

@main
struct VeloProApp: App {
    @State private var sessionManager = CyclingSessionManager()
    @State private var settingsStore = RideSettingsStore()

    init() {
        // 必须在任何 MAMapView 创建之前完成高德隐私合规声明与 API Key 初始化
        AmapMapInitializer.initializeIfNeeded()
    }

    private let sharedModelContainer: ModelContainer = {
        let schema = Schema(versionedSchema: VeloProSchemaV2.self)
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)

        do {
            return try ModelContainer(
                for: schema,
                migrationPlan: VeloProMigrationPlan.self,
                configurations: [modelConfiguration]
            )
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(sessionManager)
                .environment(settingsStore)
                .task(priority: .utility) {
                    sessionManager.onSettingsCalibrated = { updated in
                        settingsStore.settings = updated
                    }
                    // 启动静默预热：提前异步清理系统侧遗留僵尸体能会话，避免卡在点击“开始”那一秒
                    await HealthKitWorkoutService.shared.prewarmAndCleanupOrphanedSessions()
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled else { return }
                    let profile = await HealthKitWorkoutService.shared.fetchBodyProfile()
                    settingsStore.applyHealthKitBodyProfile(profile)
                }
        }
        .modelContainer(sharedModelContainer)
    }
}

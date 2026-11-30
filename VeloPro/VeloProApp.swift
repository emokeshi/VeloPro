//
//  VeloProApp.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import Foundation
import OSLog
import SwiftData
import SwiftUI

/// SwiftData 持久化容器恢复结果（便于启动告警诊断与单元测试）。
nonisolated struct VeloProModelContainerOutcome {
    let container: ModelContainer
    let didRecoverFromCorruption: Bool
    let isInMemoryFallback: Bool
    let quarantinedDirectoryURL: URL?
    let recoveryErrorDescription: String?
}

/// SwiftData 容器安全构造器：
/// 1. 正常打开持久化库并执行 `VeloProMigrationPlan`（V1 -> V2 无损轻量迁移）；
/// 2. 若持久化库受损或迁移异常，先将原库及 `-wal`/`-shm` 伴生文件完整移入诊断隔离目录，再重建全新持久化库并记录告警标志；
/// 3. 仅在极端连全新持久化库都无法创建时降级内存容器，彻底杜绝启动 `fatalError` 死循环。
nonisolated enum VeloProModelContainerFactory {
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "ModelContainer")
    static let recoveryTimestampDefaultsKey = "com.aaron.VeloPro.lastStoreRecoveryTimestamp"
    static let recoveryReasonDefaultsKey = "com.aaron.VeloPro.lastStoreRecoveryReason"

    static func makeContainer(
        storeURL: URL? = nil,
        quarantineBaseDirectory: URL? = nil,
        recordDiagnostics: Bool = true
    ) -> VeloProModelContainerOutcome {
        let schema = Schema(versionedSchema: VeloProSchemaV2.self)
        let persistentConfiguration: ModelConfiguration
        if let storeURL {
            persistentConfiguration = ModelConfiguration(schema: schema, url: storeURL)
        } else {
            persistentConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        }

        // 1. 优先常规打开持久化容器
        do {
            let container = try ModelContainer(
                for: schema,
                migrationPlan: VeloProMigrationPlan.self,
                configurations: [persistentConfiguration]
            )
            return VeloProModelContainerOutcome(
                container: container,
                didRecoverFromCorruption: false,
                isInMemoryFallback: false,
                quarantinedDirectoryURL: nil,
                recoveryErrorDescription: nil
            )
        } catch let primaryError {
            logger.error("Primary persistent ModelContainer open failed: \(primaryError.localizedDescription, privacy: .public)")

            // 2. 隔离备份受损数据库（含 -wal / -shm）后重建全新持久化容器
            let targetStoreURL = persistentConfiguration.url
            let quarantinedDir = quarantineCorruptedStoreFiles(
                at: targetStoreURL,
                quarantineBaseDirectory: quarantineBaseDirectory
            )
            if recordDiagnostics {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: recoveryTimestampDefaultsKey)
                UserDefaults.standard.set(primaryError.localizedDescription, forKey: recoveryReasonDefaultsKey)
            }

            do {
                let rebuiltContainer = try ModelContainer(
                    for: schema,
                    migrationPlan: VeloProMigrationPlan.self,
                    configurations: [persistentConfiguration]
                )
                logger.warning("Rebuilt fresh persistent ModelContainer after quarantining corrupted store.")
                return VeloProModelContainerOutcome(
                    container: rebuiltContainer,
                    didRecoverFromCorruption: true,
                    isInMemoryFallback: false,
                    quarantinedDirectoryURL: quarantinedDir,
                    recoveryErrorDescription: primaryError.localizedDescription
                )
            } catch let rebuildError {
                logger.fault("Persistent ModelContainer rebuild also failed, falling back to in-memory store: \(rebuildError.localizedDescription, privacy: .public)")
                if recordDiagnostics {
                    UserDefaults.standard.set(
                        "\(primaryError.localizedDescription) | rebuild: \(rebuildError.localizedDescription)",
                        forKey: recoveryReasonDefaultsKey
                    )
                }

                // 3. 极端兜底：降级内存容器保证 App 可启动，绝不进入 fatalError 闪退死循环
                let inMemoryConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
                let fallbackContainer: ModelContainer
                do {
                    fallbackContainer = try ModelContainer(for: schema, configurations: [inMemoryConfig])
                } catch {
                    fallbackContainer = try! ModelContainer(
                        for: RideRecord.self,
                        configurations: ModelConfiguration(isStoredInMemoryOnly: true)
                    )
                }
                return VeloProModelContainerOutcome(
                    container: fallbackContainer,
                    didRecoverFromCorruption: true,
                    isInMemoryFallback: true,
                    quarantinedDirectoryURL: quarantinedDir,
                    recoveryErrorDescription: rebuildError.localizedDescription
                )
            }
        }
    }

    @discardableResult
    static func quarantineCorruptedStoreFiles(
        at storeURL: URL,
        quarantineBaseDirectory: URL? = nil
    ) -> URL? {
        let fileManager = FileManager.default
        let baseDir = quarantineBaseDirectory
            ?? storeURL.deletingLastPathComponent().appending(path: "CorruptedStores", directoryHint: .isDirectory)
        let timestampTag = "store_\(Int64(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(8))"
        let destinationDir = baseDir.appending(path: timestampTag, directoryHint: .isDirectory)

        let basePath = storeURL.path(percentEncoded: false)
        let companionURLs: [URL] = [
            storeURL,
            URL(fileURLWithPath: basePath + "-wal"),
            URL(fileURLWithPath: basePath + "-shm"),
        ]
        let existingURLs = companionURLs.filter { fileManager.fileExists(atPath: $0.path(percentEncoded: false)) }
        guard !existingURLs.isEmpty else {
            return nil
        }

        do {
            try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        } catch {
            logger.error("Failed to create quarantine directory: \(error.localizedDescription, privacy: .public)")
        }

        var movedAny = false
        for sourceURL in existingURLs {
            let destURL = destinationDir.appending(path: sourceURL.lastPathComponent, directoryHint: .notDirectory)
            do {
                try fileManager.moveItem(at: sourceURL, to: destURL)
                movedAny = true
            } catch {
                logger.error("Failed to move corrupted store file \(sourceURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                try? fileManager.removeItem(at: sourceURL)
            }
        }
        return movedAny ? destinationDir : nil
    }
}

@main
struct VeloProApp: App {
    @State private var sessionManager = CyclingSessionManager()
    @State private var settingsStore = RideSettingsStore()

    init() {
        // 必须在任何 MAMapView 创建之前完成高德隐私合规声明与 API Key 初始化
        AmapMapInitializer.initializeIfNeeded()
    }

    private let sharedModelContainer: ModelContainer = {
        VeloProModelContainerFactory.makeContainer().container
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

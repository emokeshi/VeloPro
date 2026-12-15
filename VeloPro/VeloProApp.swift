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

    /// 判断容器打开错误是否属于瞬时环境故障（磁盘已满 `ENOSPC` / 数据保护锁屏不可读 / 权限或并发锁），
    /// 此类故障严禁隔离或移走生产数据库，应原样保留磁盘文件并降级内存模式同时提示用户。
    static func isTransientStoreAccessError(_ error: Error) -> Bool {
        var queue: [NSError] = [error as NSError]
        var visited = Set<ObjectIdentifier>()
        var sawTransientIndicator = false

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let identifier = ObjectIdentifier(current)
            guard visited.insert(identifier).inserted else { continue }

            let domain = current.domain
            let code = current.code

            // 1. 明确数据库损坏或 Schema 不兼容信号：必须走隔离重建流程
            if domain == "NSSQLiteErrorDomain" && (code == 11 || code == 26) {
                return false
            }
            if domain == NSCocoaErrorDomain && [134100, 134110, 134130, 134140, 134170, 134190].contains(code) {
                return false
            }

            // 2. 明确瞬时环境故障：磁盘空间不足、文件权限/数据保护锁、SQLite 忙/只读/满盘
            if domain == NSPOSIXErrorDomain && [1, 13, 28, 30, 122].contains(code) {
                sawTransientIndicator = true
            } else if domain == NSCocoaErrorDomain && [255, 257, 513, 640, 642, 134092].contains(code) {
                sawTransientIndicator = true
            } else if domain == "NSSQLiteErrorDomain" && [3, 5, 6, 8, 13, 23].contains(code) {
                sawTransientIndicator = true
            }

            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let detailed = current.userInfo["NSDetailedErrors"] as? [NSError] {
                queue.append(contentsOf: detailed)
            }
            if let multiple = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: multiple)
            }
        }

        if sawTransientIndicator {
            return true
        }

        let lowerDescription = error.localizedDescription.lowercased()
        if lowerDescription.contains("no space left")
            || lowerDescription.contains("enospc")
            || lowerDescription.contains("disk full")
            || lowerDescription.contains("operation not permitted")
            || lowerDescription.contains("file is encrypted") {
            return true
        }
        return false
    }

    private static func makeInMemoryFallbackContainer(schema: Schema) -> ModelContainer {
        let inMemoryConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        do {
            return try ModelContainer(for: schema, configurations: [inMemoryConfig])
        } catch {
            return try! ModelContainer(
                for: RideRecord.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
        }
    }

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

            // 1.5 瞬时环境故障（磁盘已满 / 锁屏数据保护 / 权限只读）绝不移走或清空生产库，直接原样保留磁盘文件并降级内存容器
            if isTransientStoreAccessError(primaryError) {
                logger.warning("Transient store access error detected; preserving on-disk store and falling back to in-memory mode.")
                if recordDiagnostics {
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: recoveryTimestampDefaultsKey)
                    UserDefaults.standard.set("transient: \(primaryError.localizedDescription)", forKey: recoveryReasonDefaultsKey)
                }
                return VeloProModelContainerOutcome(
                    container: makeInMemoryFallbackContainer(schema: schema),
                    didRecoverFromCorruption: false,
                    isInMemoryFallback: true,
                    quarantinedDirectoryURL: nil,
                    recoveryErrorDescription: primaryError.localizedDescription
                )
            }

            // 2. 仅针对真实 SQLite 损坏或 Schema 不兼容：隔离备份受损数据库（含 -wal / -shm）后重建全新持久化容器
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
                return VeloProModelContainerOutcome(
                    container: makeInMemoryFallbackContainer(schema: schema),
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

    private let modelContainerOutcome: VeloProModelContainerOutcome = {
        VeloProModelContainerFactory.makeContainer()
    }()

    var body: some Scene {
        WindowGroup {
            ContentView(isInMemoryFallback: modelContainerOutcome.isInMemoryFallback)
                .environment(sessionManager)
                .environment(settingsStore)
                .task(priority: .utility) {
                    sessionManager.onSettingsCalibrated = { updated in
                        settingsStore.settings = updated
                    }
                    // 启动静默预热：提前异步清理系统侧遗留僵尸体能会话，避免卡在点击“开始”那一秒
                    // 身体档案刷新统一由 MainTabView 冷启动/回前台带冷却节流单点调度，避免冷启动重复拉取
                    await HealthKitWorkoutService.shared.prewarmAndCleanupOrphanedSessions()
                }
        }
        .modelContainer(modelContainerOutcome.container)
    }
}

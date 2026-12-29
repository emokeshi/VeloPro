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

    /// 明确瞬时环境/I/O 错误判定（磁盘满、权限/数据保护锁、SQLite IOERR/CANTOPEN/NOMEM/BUSY/LOCKED/READONLY/FULL 等）。
    private static func hasExplicitTransientIndicator(_ error: Error) -> Bool {
        var queue: [NSError] = [error as NSError]
        var visited = Set<ObjectIdentifier>()

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let identifier = ObjectIdentifier(current)
            guard visited.insert(identifier).inserted else { continue }

            let domain = current.domain
            let code = current.code

            if domain == NSPOSIXErrorDomain && [1, 13, 28, 30, 122].contains(code) {
                return true
            }
            if domain == NSCocoaErrorDomain && [255, 257, 513, 640, 642, 134092].contains(code) {
                return true
            }
            // SQLITE_PERM(3), BUSY(5), LOCKED(6), NOMEM(7), READONLY(8), IOERR(10), FULL(13), CANTOPEN(14), AUTH(23)
            if domain == "NSSQLiteErrorDomain" && [3, 5, 6, 7, 8, 10, 13, 14, 23].contains(code) {
                return true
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

        let lowerDescription = error.localizedDescription.lowercased()
        return lowerDescription.contains("no space left")
            || lowerDescription.contains("enospc")
            || lowerDescription.contains("disk full")
            || lowerDescription.contains("operation not permitted")
            || lowerDescription.contains("file is encrypted")
    }

    /// 严格正向白名单：仅在明确命中的 SQLite 损坏码或不可恢复 Schema 不兼容码时才允许执行破坏性隔离重建；
    /// 未知错误、瞬时 I/O 错误（`SQLITE_IOERR=10`/`CANTOPEN=14`/`NOMEM=7`）及裸 `SwiftDataError.loadIssueModelContainer` 一律默认返回 `false`。
    static func isExplicitCorruptionOrSchemaError(_ error: Error) -> Bool {
        if hasExplicitTransientIndicator(error) {
            return false
        }

        var queue: [NSError] = [error as NSError]
        var visited = Set<ObjectIdentifier>()

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let identifier = ObjectIdentifier(current)
            guard visited.insert(identifier).inserted else { continue }

            let domain = current.domain
            let code = current.code

            // SQLITE_CORRUPT(11), SQLITE_NOTADB(26)
            if domain == "NSSQLiteErrorDomain" && (code == 11 || code == 26) {
                return true
            }
            // NSFileReadCorruptFileError(259), NSPersistentStoreIncompatibleSchemaError(134020),
            // NSPersistentStoreIncompatibleVersionHashError(134100), NSMigration* errors
            if domain == NSCocoaErrorDomain && [259, 134020, 134100, 134110, 134130, 134140, 134170, 134190].contains(code) {
                return true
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

        let lowerDescription = error.localizedDescription.lowercased()
        if lowerDescription.contains("database disk image is malformed")
            || lowerDescription.contains("file is not a database") {
            return true
        }
        return false
    }

    /// 判断容器打开错误是否应按瞬时/未知故障保守处理（原样保留磁盘文件并降级内存模式，严禁隔离或删除生产数据库）。
    static func isTransientStoreAccessError(_ error: Error) -> Bool {
        !isExplicitCorruptionOrSchemaError(error)
    }

    /// 当 SwiftData 吞掉底层 SQLite 错误码仅抛出裸 `SwiftDataError.loadIssueModelContainer` 时，
    /// 通过只读校验磁盘主库文件前 16 字节 SQLite 魔数确认是否为已证实的非 SQLite 损坏文件。
    /// 若文件不存在、不可读（如锁屏数据保护）或魔数完整，一律返回 `false` 保护原库。
    private static func hasVerifiedCorruptSQLiteHeader(at storeURL: URL) -> Bool {
        let path = storeURL.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path),
              let handle = try? FileHandle(forReadingFrom: storeURL) else {
            return false
        }
        defer { try? handle.close() }
        guard let headerData = try? handle.read(upToCount: 16),
              !headerData.isEmpty else {
            return false
        }
        let expectedMagic = Data("SQLite format 3\0".utf8)
        return headerData != expectedMagic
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

            // 1.5 默认保守策略：仅在明确命中损坏/Schema 不兼容错误码（或非瞬时故障且主库魔数已证实损坏）时才允许隔离；
            // 未知故障与所有瞬时 I/O 故障（IOERR/CANTOPEN/NOMEM/ENOSPC/锁屏）一律原样保留磁盘文件并降级内存容器。
            let targetStoreURL = persistentConfiguration.url
            let shouldQuarantine = isExplicitCorruptionOrSchemaError(primaryError)
                || (!hasExplicitTransientIndicator(primaryError) && hasVerifiedCorruptSQLiteHeader(at: targetStoreURL))
            if !shouldQuarantine {
                logger.warning("Non-corruption or transient store access error detected; preserving on-disk store and falling back to in-memory mode.")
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

            // 2. 仅针对已证实的 SQLite 损坏或 Schema 不兼容：隔离备份受损数据库（含 -wal / -shm）后重建全新持久化容器
            let quarantinedDir = quarantineCorruptedStoreFiles(
                at: targetStoreURL,
                quarantineBaseDirectory: quarantineBaseDirectory
            )
            if recordDiagnostics {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: recoveryTimestampDefaultsKey)
                UserDefaults.standard.set(primaryError.localizedDescription, forKey: recoveryReasonDefaultsKey)
            }

            // 严格以主库文件是否仍留在原位为准：若主库未成功移出，绝不强行覆写重建，安全降级内存容器
            if FileManager.default.fileExists(atPath: targetStoreURL.path(percentEncoded: false)) {
                logger.fault("Failed to quarantine corrupted store cleanly; preserving remaining files and falling back to in-memory store.")
                return VeloProModelContainerOutcome(
                    container: makeInMemoryFallbackContainer(schema: schema),
                    didRecoverFromCorruption: false,
                    isInMemoryFallback: true,
                    quarantinedDirectoryURL: quarantinedDir,
                    recoveryErrorDescription: primaryError.localizedDescription
                )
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
        let primaryExists = fileManager.fileExists(atPath: basePath)
        let sidecarURLs: [URL] = [
            URL(fileURLWithPath: basePath + "-wal"),
            URL(fileURLWithPath: basePath + "-shm"),
        ].filter { fileManager.fileExists(atPath: $0.path(percentEncoded: false)) }
        guard primaryExists || !sidecarURLs.isEmpty else {
            return nil
        }

        do {
            try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        } catch {
            logger.error("Failed to create quarantine directory: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        var movedAny = false
        if primaryExists {
            let primaryDestURL = destinationDir.appending(path: storeURL.lastPathComponent, directoryHint: .notDirectory)
            do {
                try fileManager.moveItem(at: storeURL, to: primaryDestURL)
                movedAny = true
            } catch {
                logger.error("Failed to move primary corrupted store file \(storeURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                try? fileManager.removeItem(at: destinationDir)
                return nil
            }
        }

        for sidecarURL in sidecarURLs {
            let destURL = destinationDir.appending(path: sidecarURL.lastPathComponent, directoryHint: .notDirectory)
            do {
                try fileManager.moveItem(at: sidecarURL, to: destURL)
                movedAny = true
            } catch {
                logger.error("Failed to move corrupted store sidecar \(sidecarURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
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
            ContentView(
                isInMemoryFallback: modelContainerOutcome.isInMemoryFallback,
                didRecoverFromCorruption: modelContainerOutcome.didRecoverFromCorruption
            )
                .environment(sessionManager)
                .environment(settingsStore)
                .task(priority: .utility) {
                    sessionManager.onSettingsCalibrated = { updated in
                        settingsStore.settings = updated
                    }
                    // 冷启动待命态静默清扫可能残留的孤儿实时活动与系统侧僵尸体能会话
                    await sessionManager.cleanupOrphanedLiveActivityIfIdle()
                    await HealthKitWorkoutService.shared.prewarmAndCleanupOrphanedSessions()
                }
        }
        .modelContainer(modelContainerOutcome.container)
    }
}

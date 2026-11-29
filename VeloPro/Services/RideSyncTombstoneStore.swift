//
//  RideSyncTombstoneStore.swift
//  VeloPro
//
//  云端同步墓碑与离线待删队列持久化管理器：
//  - `ignoredHealthKitWorkoutUUIDs`: 已删除的 Apple 健康体能训练 UUID 忽略名单，防止删后自动导入复活
//  - `pendingDeleteRideIDs`: 离线或远端删除失败的骑行 ID 队列，联网同步时优先执行远端删除，防止记录回弹
//

import Foundation
import Synchronization

nonisolated final class RideSyncTombstoneStore: Sendable {
    static let shared = RideSyncTombstoneStore()

    private enum StorageKey {
        static let ignoredHealthKitUUIDs = "VeloPro.RideSync.IgnoredHealthKitWorkoutUUIDs"
        static let pendingDeleteRideIDs = "VeloPro.RideSync.PendingDeleteRideIDs"
    }

    private struct State: Sendable {
        var ignoredHealthKitUUIDs: Set<String>
        var pendingDeleteRideIDs: Set<UUID>
    }

    private let state: Mutex<State>
    private nonisolated(unsafe) let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults

        let rawIgnored = userDefaults.stringArray(forKey: StorageKey.ignoredHealthKitUUIDs) ?? []
        let normalizedIgnored = Set(
            rawIgnored.compactMap { Self.normalizeUUIDString($0) }
        )

        let rawPending = userDefaults.stringArray(forKey: StorageKey.pendingDeleteRideIDs) ?? []
        let parsedPending = Set(
            rawPending.compactMap { UUID(uuidString: $0) }
        )

        self.state = Mutex(
            State(
                ignoredHealthKitUUIDs: normalizedIgnored,
                pendingDeleteRideIDs: parsedPending
            )
        )
    }

    // MARK: - Apple 健康忽略名单（防僵尸复活）

    var ignoredHealthKitWorkoutUUIDs: Set<String> {
        state.withLock { $0.ignoredHealthKitUUIDs }
    }

    func isHealthKitWorkoutIgnored(_ uuid: UUID) -> Bool {
        let normalized = uuid.uuidString.uppercased()
        return state.withLock { $0.ignoredHealthKitUUIDs.contains(normalized) }
    }

    func addIgnoredHealthKitWorkoutUUID(_ uuid: UUID) {
        addIgnoredHealthKitWorkoutUUID(uuid.uuidString)
    }

    func addIgnoredHealthKitWorkoutUUID(_ uuidString: String) {
        guard let normalized = Self.normalizeUUIDString(uuidString) else { return }
        state.withLock { current in
            guard current.ignoredHealthKitUUIDs.insert(normalized).inserted else { return }
            persistIgnoredUUIDsLocked(current.ignoredHealthKitUUIDs)
        }
    }

    func mergeIgnoredHealthKitWorkoutUUIDs<S: Sequence>(_ uuidStrings: S) where S.Element == String {
        let normalized = uuidStrings.compactMap { Self.normalizeUUIDString($0) }
        guard !normalized.isEmpty else { return }
        state.withLock { current in
            var changed = false
            for item in normalized {
                if current.ignoredHealthKitUUIDs.insert(item).inserted {
                    changed = true
                }
            }
            if changed {
                persistIgnoredUUIDsLocked(current.ignoredHealthKitUUIDs)
            }
        }
    }

    func clearIgnoredHealthKitWorkoutUUIDs() {
        state.withLock { current in
            guard !current.ignoredHealthKitUUIDs.isEmpty else { return }
            current.ignoredHealthKitUUIDs.removeAll()
            persistIgnoredUUIDsLocked(current.ignoredHealthKitUUIDs)
        }
    }

    // MARK: - 离线待删队列（防云端回弹）

    var pendingDeleteRideIDs: Set<UUID> {
        state.withLock { $0.pendingDeleteRideIDs }
    }

    func addPendingDeleteRideID(_ rideID: UUID) {
        state.withLock { current in
            guard current.pendingDeleteRideIDs.insert(rideID).inserted else { return }
            persistPendingDeleteIDsLocked(current.pendingDeleteRideIDs)
        }
    }

    func removePendingDeleteRideID(_ rideID: UUID) {
        state.withLock { current in
            guard current.pendingDeleteRideIDs.remove(rideID) != nil else { return }
            persistPendingDeleteIDsLocked(current.pendingDeleteRideIDs)
        }
    }

    func clearPendingDeleteRideIDs() {
        state.withLock { current in
            guard !current.pendingDeleteRideIDs.isEmpty else { return }
            current.pendingDeleteRideIDs.removeAll()
            persistPendingDeleteIDsLocked(current.pendingDeleteRideIDs)
        }
    }

    // MARK: - 私有辅助

    private static func normalizeUUIDString(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = UUID(uuidString: trimmed) else { return nil }
        return parsed.uuidString.uppercased()
    }

    private func persistIgnoredUUIDsLocked(_ uuids: Set<String>) {
        userDefaults.set(uuids.sorted(), forKey: StorageKey.ignoredHealthKitUUIDs)
    }

    private func persistPendingDeleteIDsLocked(_ ids: Set<UUID>) {
        let raw = ids.map { $0.uuidString.uppercased() }.sorted()
        userDefaults.set(raw, forKey: StorageKey.pendingDeleteRideIDs)
    }
}

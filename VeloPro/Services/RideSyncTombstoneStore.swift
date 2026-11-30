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
        static let legacyIgnoredHealthKitUUIDs = "VeloPro.RideSync.IgnoredHealthKitWorkoutUUIDs"
        static let legacyPendingDeleteRideIDs = "VeloPro.RideSync.PendingDeleteRideIDs"
        static let legacyMigratedFlag = "VeloPro.RideSync.LegacyTombstoneMigrated"

        static func ignoredHealthKitUUIDs(for userID: String) -> String {
            "VeloPro.RideSync.IgnoredHealthKitWorkoutUUIDs.\(userID)"
        }

        static func pendingIgnoredHealthKitUUIDs(for userID: String) -> String {
            "VeloPro.RideSync.PendingIgnoredHealthKitWorkoutUUIDs.\(userID)"
        }

        static func pendingDeleteRideIDs(for userID: String) -> String {
            "VeloPro.RideSync.PendingDeleteRideIDs.\(userID)"
        }
    }

    private struct UserTombstoneState: Sendable {
        var ignoredHealthKitUUIDs: Set<String>
        var pendingIgnoredHealthKitUUIDs: Set<String>
        var pendingDeleteRideIDs: Set<UUID>
    }

    private let state: Mutex<[String: UserTombstoneState]>
    private let identityStore: any RideUserIdentityStoreProtocol
    private nonisolated(unsafe) let userDefaults: UserDefaults

    init(
        userDefaults: UserDefaults = .standard,
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared
    ) {
        self.userDefaults = userDefaults
        self.identityStore = identityStore
        self.state = Mutex([:])
    }

    private func activeUserID() -> String {
        let raw = identityStore.currentUserID().trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "default" : raw
    }

    private func loadUserStateLocked(
        for userID: String,
        cache: inout [String: UserTombstoneState]
    ) -> UserTombstoneState {
        if let cached = cache[userID] {
            return cached
        }

        let ignoredKey = StorageKey.ignoredHealthKitUUIDs(for: userID)
        let pendingIgnoredKey = StorageKey.pendingIgnoredHealthKitUUIDs(for: userID)
        let pendingDeleteKey = StorageKey.pendingDeleteRideIDs(for: userID)

        let hasNamespacedIgnored = userDefaults.object(forKey: ignoredKey) != nil
        let hasNamespacedPendingDelete = userDefaults.object(forKey: pendingDeleteKey) != nil

        // 首次读取向后兼容：将旧版全局墓碑一次性平滑迁移到当前账号命名空间并清理旧全局键，
        // 避免切换账号后被旧账号墓碑串库污染。
        if !hasNamespacedIgnored && !hasNamespacedPendingDelete && !userDefaults.bool(forKey: StorageKey.legacyMigratedFlag) {
            let legacyIgnoredRaw = userDefaults.stringArray(forKey: StorageKey.legacyIgnoredHealthKitUUIDs)
            let legacyPendingRaw = userDefaults.stringArray(forKey: StorageKey.legacyPendingDeleteRideIDs)

            if let legacyIgnoredRaw, !legacyIgnoredRaw.isEmpty {
                let normalized = Set(legacyIgnoredRaw.compactMap { Self.normalizeUUIDString($0) })
                userDefaults.set(normalized.sorted(), forKey: ignoredKey)
            }
            if let legacyPendingRaw, !legacyPendingRaw.isEmpty {
                let parsed = Set(legacyPendingRaw.compactMap { UUID(uuidString: $0) })
                userDefaults.set(parsed.map { $0.uuidString.uppercased() }.sorted(), forKey: pendingDeleteKey)
            }

            userDefaults.removeObject(forKey: StorageKey.legacyIgnoredHealthKitUUIDs)
            userDefaults.removeObject(forKey: StorageKey.legacyPendingDeleteRideIDs)
            userDefaults.set(true, forKey: StorageKey.legacyMigratedFlag)
        }

        let rawIgnored = userDefaults.stringArray(forKey: ignoredKey) ?? []
        let normalizedIgnored = Set(rawIgnored.compactMap { Self.normalizeUUIDString($0) })

        let rawPendingIgnored = userDefaults.stringArray(forKey: pendingIgnoredKey) ?? []
        let normalizedPendingIgnored = Set(rawPendingIgnored.compactMap { Self.normalizeUUIDString($0) })
            .intersection(normalizedIgnored)

        let rawPending = userDefaults.stringArray(forKey: pendingDeleteKey) ?? []
        let parsedPending = Set(rawPending.compactMap { UUID(uuidString: $0) })

        let loaded = UserTombstoneState(
            ignoredHealthKitUUIDs: normalizedIgnored,
            pendingIgnoredHealthKitUUIDs: normalizedPendingIgnored,
            pendingDeleteRideIDs: parsedPending
        )
        cache[userID] = loaded
        return loaded
    }

    // MARK: - Apple 健康忽略名单（按 X-User-Id 严格隔离，防僵尸复活）

    var ignoredHealthKitWorkoutUUIDs: Set<String> {
        let userID = activeUserID()
        return state.withLock { cache in
            loadUserStateLocked(for: userID, cache: &cache).ignoredHealthKitUUIDs
        }
    }

    var pendingIgnoredHealthKitWorkoutUUIDs: Set<String> {
        let userID = activeUserID()
        return state.withLock { cache in
            loadUserStateLocked(for: userID, cache: &cache).pendingIgnoredHealthKitUUIDs
        }
    }

    func isHealthKitWorkoutIgnored(_ uuid: UUID) -> Bool {
        let normalized = uuid.uuidString.uppercased()
        let userID = activeUserID()
        return state.withLock { cache in
            loadUserStateLocked(for: userID, cache: &cache).ignoredHealthKitUUIDs.contains(normalized)
        }
    }

    func addIgnoredHealthKitWorkoutUUID(_ uuid: UUID) {
        addIgnoredHealthKitWorkoutUUID(uuid.uuidString)
    }

    func addIgnoredHealthKitWorkoutUUID(_ uuidString: String) {
        guard let normalized = Self.normalizeUUIDString(uuidString) else { return }
        let userID = activeUserID()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            let insertedIgnored = current.ignoredHealthKitUUIDs.insert(normalized).inserted
            let insertedPending = current.pendingIgnoredHealthKitUUIDs.insert(normalized).inserted
            guard insertedIgnored || insertedPending else { return }
            cache[userID] = current
            if insertedIgnored {
                persistIgnoredUUIDsLocked(current.ignoredHealthKitUUIDs, for: userID)
            }
            if insertedPending {
                persistPendingIgnoredUUIDsLocked(current.pendingIgnoredHealthKitUUIDs, for: userID)
            }
        }
    }

    func markIgnoredHealthKitWorkoutUUIDsSynced<S: Sequence>(_ uuidStrings: S) where S.Element == String {
        let normalized = Set(uuidStrings.compactMap { Self.normalizeUUIDString($0) })
        guard !normalized.isEmpty else { return }
        let userID = activeUserID()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            let beforeCount = current.pendingIgnoredHealthKitUUIDs.count
            current.pendingIgnoredHealthKitUUIDs.subtract(normalized)
            guard current.pendingIgnoredHealthKitUUIDs.count != beforeCount else { return }
            cache[userID] = current
            persistPendingIgnoredUUIDsLocked(current.pendingIgnoredHealthKitUUIDs, for: userID)
        }
    }

    func mergeIgnoredHealthKitWorkoutUUIDs<S: Sequence>(_ uuidStrings: S) where S.Element == String {
        let normalized = uuidStrings.compactMap { Self.normalizeUUIDString($0) }
        guard !normalized.isEmpty else { return }
        let userID = activeUserID()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            var changedIgnored = false
            var changedPending = false
            for item in normalized {
                if current.ignoredHealthKitUUIDs.insert(item).inserted {
                    changedIgnored = true
                }
                if current.pendingIgnoredHealthKitUUIDs.remove(item) != nil {
                    changedPending = true
                }
            }
            if changedIgnored || changedPending {
                cache[userID] = current
            }
            if changedIgnored {
                persistIgnoredUUIDsLocked(current.ignoredHealthKitUUIDs, for: userID)
            }
            if changedPending {
                persistPendingIgnoredUUIDsLocked(current.pendingIgnoredHealthKitUUIDs, for: userID)
            }
        }
    }

    func clearIgnoredHealthKitWorkoutUUIDs() {
        let userID = activeUserID()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            guard !current.ignoredHealthKitUUIDs.isEmpty || !current.pendingIgnoredHealthKitUUIDs.isEmpty else { return }
            current.ignoredHealthKitUUIDs.removeAll()
            current.pendingIgnoredHealthKitUUIDs.removeAll()
            cache[userID] = current
            persistIgnoredUUIDsLocked(current.ignoredHealthKitUUIDs, for: userID)
            persistPendingIgnoredUUIDsLocked(current.pendingIgnoredHealthKitUUIDs, for: userID)
        }
    }

    // MARK: - 离线待删队列（按 X-User-Id 严格隔离，防云端回弹）

    var pendingDeleteRideIDs: Set<UUID> {
        let userID = activeUserID()
        return state.withLock { cache in
            loadUserStateLocked(for: userID, cache: &cache).pendingDeleteRideIDs
        }
    }

    func addPendingDeleteRideID(_ rideID: UUID) {
        let userID = activeUserID()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            guard current.pendingDeleteRideIDs.insert(rideID).inserted else { return }
            cache[userID] = current
            persistPendingDeleteIDsLocked(current.pendingDeleteRideIDs, for: userID)
        }
    }

    func removePendingDeleteRideID(_ rideID: UUID) {
        let userID = activeUserID()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            guard current.pendingDeleteRideIDs.remove(rideID) != nil else { return }
            cache[userID] = current
            persistPendingDeleteIDsLocked(current.pendingDeleteRideIDs, for: userID)
        }
    }

    func clearPendingDeleteRideIDs() {
        let userID = activeUserID()
        state.withLock { cache in
            var current = loadUserStateLocked(for: userID, cache: &cache)
            guard !current.pendingDeleteRideIDs.isEmpty else { return }
            current.pendingDeleteRideIDs.removeAll()
            cache[userID] = current
            persistPendingDeleteIDsLocked(current.pendingDeleteRideIDs, for: userID)
        }
    }

    // MARK: - 私有辅助

    private static func normalizeUUIDString(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = UUID(uuidString: trimmed) else { return nil }
        return parsed.uuidString.uppercased()
    }

    private func persistIgnoredUUIDsLocked(_ uuids: Set<String>, for userID: String) {
        userDefaults.set(uuids.sorted(), forKey: StorageKey.ignoredHealthKitUUIDs(for: userID))
    }

    private func persistPendingIgnoredUUIDsLocked(_ uuids: Set<String>, for userID: String) {
        userDefaults.set(uuids.sorted(), forKey: StorageKey.pendingIgnoredHealthKitUUIDs(for: userID))
    }

    private func persistPendingDeleteIDsLocked(_ ids: Set<UUID>, for userID: String) {
        let raw = ids.map { $0.uuidString.uppercased() }.sorted()
        userDefaults.set(raw, forKey: StorageKey.pendingDeleteRideIDs(for: userID))
    }
}

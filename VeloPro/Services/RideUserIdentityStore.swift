//
//  RideUserIdentityStore.swift
//  VeloPro
//
//  零感知云端同步身份码管理器：
//  - 首次使用时自动生成 `u_` + 12 位小写字母数字随机 ID，写入 iOS Keychain（卸载重装不丢失）
//  - 当测试环境或沙盒 Keychain 不可用时，安全降级至 UserDefaults 与内存兜底
//  - 支持协议注入与手动导入（`^u_[a-z0-9]{8,24}$`）以便换机找回旧库与单元测试隔离
//

import Foundation
import Security
import Synchronization

/// 同步用户身份码存储协议（便于单元测试注入隔离实现）。
nonisolated protocol RideUserIdentityStoreProtocol: Sendable {
    /// 获取当前同步用户 ID；若尚未创建则自动生成并持久化。
    func currentUserID() -> String

    /// 校验并导入外部同步用户 ID（格式需满足 `^u_[a-z0-9]{8,24}$`）。
    @discardableResult
    func importUserID(_ rawUserID: String) -> Bool

    /// 标识当前身份码是否是在升级版首次启动时新生成的（用于将本地旧 `.synced` 记录平滑迁移为 `.pendingUpload`）。
    var isNewlyProvisionedOnUpgrade: Bool { get }

    /// 标记老用户首次建 ID 后的本地记录迁移已完成。
    func markUpgradeMigrationCompleted()
}

/// 底层 Keychain 键值存储抽象（便于单元测试模拟 Keychain 可用或不可用场景）。
nonisolated protocol RideUserIdentityKeychainBackend: Sendable {
    func readString(service: String, account: String) -> Result<String?, Error>
    func writeString(_ value: String, service: String, account: String) -> Result<Void, Error>
}

nonisolated enum RideUserIdentityKeychainError: Error, Sendable {
    case osStatus(OSStatus)
    case encodingFailed
}

/// 基于 iOS Security 框架的默认 Keychain 实现。
nonisolated struct SystemRideUserIdentityKeychainBackend: RideUserIdentityKeychainBackend, Sendable {
    init() {}

    func readString(service: String, account: String) -> Result<String?, Error> {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .success(nil)
        }
        guard status == errSecSuccess else {
            return .failure(RideUserIdentityKeychainError.osStatus(status))
        }
        guard let data = result as? Data,
              let string = String(data: data, encoding: .utf8) else {
            return .success(nil)
        }
        return .success(string)
    }

    func writeString(_ value: String, service: String, account: String) -> Result<Void, Error> {
        guard let data = value.data(using: .utf8) else {
            return .failure(RideUserIdentityKeychainError.encodingFailed)
        }

        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]

        let attributesToUpdate: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return .success(())
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return .success(())
            }
            return .failure(RideUserIdentityKeychainError.osStatus(addStatus))
        }

        return .failure(RideUserIdentityKeychainError.osStatus(updateStatus))
    }
}

/// 并发安全的云端同步用户身份码存储。
nonisolated final class RideUserIdentityStore: RideUserIdentityStoreProtocol, Sendable {
    static let shared = RideUserIdentityStore()

    static let defaultKeychainService = "com.aaron.VeloPro.syncIdentity"
    static let defaultKeychainAccount = "syncUserID"
    private static let alphabet: [Character] = Array("abcdefghijklmnopqrstuvwxyz0123456789")
    private static let generatedSuffixLength = 12

    private enum FallbackKey {
        static let userID = "VeloPro.RideSync.FallbackUserID"
        static let pendingUpgradeMigration = "VeloPro.RideSync.PendingUpgradeMigration"
    }

    private struct State: Sendable {
        var cachedUserID: String?
        var isNewlyProvisionedOnUpgrade: Bool
    }

    private let keychainBackend: any RideUserIdentityKeychainBackend
    private let keychainService: String
    private let keychainAccount: String
    private nonisolated(unsafe) let userDefaults: UserDefaults
    private let state: Mutex<State>

    init(
        keychainBackend: any RideUserIdentityKeychainBackend = SystemRideUserIdentityKeychainBackend(),
        keychainService: String = RideUserIdentityStore.defaultKeychainService,
        keychainAccount: String = RideUserIdentityStore.defaultKeychainAccount,
        userDefaults: UserDefaults = .standard
    ) {
        self.keychainBackend = keychainBackend
        self.keychainService = keychainService
        self.keychainAccount = keychainAccount
        self.userDefaults = userDefaults

        let pendingMigration = userDefaults.bool(forKey: FallbackKey.pendingUpgradeMigration)
        self.state = Mutex(
            State(
                cachedUserID: nil,
                isNewlyProvisionedOnUpgrade: pendingMigration
            )
        )
    }

    // MARK: - 格式校验与生成

    /// 严格校验身份码格式：`^u_[a-z0-9]{8,24}$`（自动去除首尾空白）。
    static func isValidUserID(_ rawValue: String) -> Bool {
        normalizedValidUserID(from: rawValue) != nil
    }

    static func normalizedValidUserID(from rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("u_") else { return nil }
        let suffix = trimmed.dropFirst(2)
        guard (8...24).contains(suffix.count) else { return nil }
        for scalar in suffix.unicodeScalars {
            let isLowerAlpha = (0x61...0x7A).contains(scalar.value)
            let isDigit = (0x30...0x39).contains(scalar.value)
            guard isLowerAlpha || isDigit else { return nil }
        }
        return trimmed
    }

    static func generateRandomUserID() -> String {
        var bytes = [UInt8](repeating: 0, count: generatedSuffixLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: UInt8.min...UInt8.max)
            }
        }
        let suffix = String(bytes.map { byte in
            alphabet[Int(byte) % alphabet.count]
        })
        return "u_\(suffix)"
    }

    // MARK: - RideUserIdentityStoreProtocol

    var isNewlyProvisionedOnUpgrade: Bool {
        state.withLock { $0.isNewlyProvisionedOnUpgrade }
    }

    func currentUserID() -> String {
        state.withLock { current in
            if let cached = current.cachedUserID {
                return cached
            }

            // 1. 优先读取 Keychain
            if case .success(let stored) = keychainBackend.readString(
                service: keychainService,
                account: keychainAccount
            ), let stored, let valid = Self.normalizedValidUserID(from: stored) {
                current.cachedUserID = valid
                userDefaults.set(valid, forKey: FallbackKey.userID)
                return valid
            }

            // 2. 兜底读取 UserDefaults（用于测试环境或 Keychain 暂不可用时）
            if let fallback = userDefaults.string(forKey: FallbackKey.userID),
               let valid = Self.normalizedValidUserID(from: fallback) {
                current.cachedUserID = valid
                _ = keychainBackend.writeString(
                    valid,
                    service: keychainService,
                    account: keychainAccount
                )
                return valid
            }

            // 3. 首次使用：自动生成并持久化，同时标记需要执行升级迁移检查
            let generated = Self.generateRandomUserID()
            current.cachedUserID = generated
            current.isNewlyProvisionedOnUpgrade = true
            userDefaults.set(generated, forKey: FallbackKey.userID)
            userDefaults.set(true, forKey: FallbackKey.pendingUpgradeMigration)
            _ = keychainBackend.writeString(
                generated,
                service: keychainService,
                account: keychainAccount
            )
            return generated
        }
    }

    @discardableResult
    func importUserID(_ rawUserID: String) -> Bool {
        guard let valid = Self.normalizedValidUserID(from: rawUserID) else {
            return false
        }
        state.withLock { current in
            current.cachedUserID = valid
            current.isNewlyProvisionedOnUpgrade = false
            userDefaults.set(valid, forKey: FallbackKey.userID)
            userDefaults.set(false, forKey: FallbackKey.pendingUpgradeMigration)
            _ = keychainBackend.writeString(
                valid,
                service: keychainService,
                account: keychainAccount
            )
        }
        return true
    }

    func markUpgradeMigrationCompleted() {
        state.withLock { current in
            current.isNewlyProvisionedOnUpgrade = false
            userDefaults.set(false, forKey: FallbackKey.pendingUpgradeMigration)
        }
    }
}

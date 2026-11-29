//
//  RideUserIdentityStoreTests.swift
//  VeloProTests
//
//  测试 Keychain 零感知同步身份码生成、持久化、容错降级与格式校验。
//

import Foundation
import Synchronization
import Testing
@testable import VeloPro

private nonisolated final class InMemoryKeychainBackend: RideUserIdentityKeychainBackend, Sendable {
    private let storage = Mutex<[String: String]>([:])
    private let shouldFail: Bool

    init(initialValue: String? = nil, service: String = RideUserIdentityStore.defaultKeychainService, account: String = RideUserIdentityStore.defaultKeychainAccount, shouldFail: Bool = false) {
        self.shouldFail = shouldFail
        if let initialValue {
            storage.withLock { $0["\(service)::\(account)"] = initialValue }
        }
    }

    func readString(service: String, account: String) -> Result<String?, Error> {
        if shouldFail {
            return .failure(RideUserIdentityKeychainError.osStatus(-34018))
        }
        return .success(storage.withLock { $0["\(service)::\(account)"] })
    }

    func writeString(_ value: String, service: String, account: String) -> Result<Void, Error> {
        if shouldFail {
            return .failure(RideUserIdentityKeychainError.osStatus(-34018))
        }
        storage.withLock { $0["\(service)::\(account)"] = value }
        return .success(())
    }
}

@Suite("同步身份码存储测试")
struct RideUserIdentityStoreTests {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.aaron.VeloProTests.identity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("严格校验同步身份码格式 ^u_[a-z0-9]{8,24}$")
    func validatesUserIDFormat() {
        #expect(RideUserIdentityStore.isValidUserID("u_a8f3k9m2x4p1"))
        #expect(RideUserIdentityStore.isValidUserID("  u_12345678  "))
        #expect(RideUserIdentityStore.isValidUserID("u_0123456789abcdef01234567"))

        // 非法格式：缺前缀、长度越界、大写字母、非法符号、路径穿越
        #expect(!RideUserIdentityStore.isValidUserID(""))
        #expect(!RideUserIdentityStore.isValidUserID("a8f3k9m2x4p1"))
        #expect(!RideUserIdentityStore.isValidUserID("u_1234567"))
        #expect(!RideUserIdentityStore.isValidUserID("u_0123456789abcdef012345678"))
        #expect(!RideUserIdentityStore.isValidUserID("u_A8f3k9m2x4p1"))
        #expect(!RideUserIdentityStore.isValidUserID("u_a8f3-9m2x4p1"))
        #expect(!RideUserIdentityStore.isValidUserID("../u_a8f3k9m2x4p1"))
        #expect(!RideUserIdentityStore.isValidUserID("u_../etc/passwd"))
    }

    @Test("首次使用自动生成 12 位随机合法 ID 并稳定持久化至 Keychain")
    func generatesAndPersistsStableUserIDInKeychain() {
        let keychain = InMemoryKeychainBackend()
        let defaults = makeIsolatedDefaults()
        let store = RideUserIdentityStore(keychainBackend: keychain, userDefaults: defaults)

        #expect(store.isNewlyProvisionedOnUpgrade == false)

        let firstID = store.currentUserID()
        #expect(firstID.hasPrefix("u_"))
        #expect(firstID.count == 14) // "u_" + 12 chars
        #expect(RideUserIdentityStore.isValidUserID(firstID))
        #expect(store.isNewlyProvisionedOnUpgrade == true)

        // 重复读取保持完全稳定
        let secondID = store.currentUserID()
        #expect(secondID == firstID)

        // 模拟卸载重装（新 UserDefaults，仅保留 Keychain）：复用原 ID 且不再标记为首次建 ID
        store.markUpgradeMigrationCompleted()
        let freshDefaultsAfterReinstall = makeIsolatedDefaults()
        let reinstalledStore = RideUserIdentityStore(
            keychainBackend: keychain,
            userDefaults: freshDefaultsAfterReinstall
        )
        #expect(reinstalledStore.currentUserID() == firstID)
        #expect(reinstalledStore.isNewlyProvisionedOnUpgrade == false)
    }

    @Test("Keychain 不可用时安全降级至 UserDefaults 与内存兜底")
    func fallsBackToUserDefaultsWhenKeychainUnavailable() {
        let failingKeychain = InMemoryKeychainBackend(shouldFail: true)
        let defaults = makeIsolatedDefaults()

        let store1 = RideUserIdentityStore(keychainBackend: failingKeychain, userDefaults: defaults)
        let generatedID = store1.currentUserID()
        #expect(RideUserIdentityStore.isValidUserID(generatedID))

        let store2 = RideUserIdentityStore(keychainBackend: failingKeychain, userDefaults: defaults)
        #expect(store2.currentUserID() == generatedID)
    }

    @Test("合法 importUserID 可切换旧库并清除升级迁移标记，非法输入被拒绝")
    func importsValidUserIDAndRejectsInvalidOnes() {
        let keychain = InMemoryKeychainBackend()
        let defaults = makeIsolatedDefaults()
        let store = RideUserIdentityStore(keychainBackend: keychain, userDefaults: defaults)

        let originalID = store.currentUserID()
        #expect(store.isNewlyProvisionedOnUpgrade == true)

        #expect(store.importUserID("INVALID_ID") == false)
        #expect(store.currentUserID() == originalID)
        #expect(store.isNewlyProvisionedOnUpgrade == true)

        let imported = "u_legacy987654"
        #expect(store.importUserID("  \(imported) \n") == true)
        #expect(store.currentUserID() == imported)
        #expect(store.isNewlyProvisionedOnUpgrade == false)

        // 验证已同步写入 Keychain
        let reloaded = RideUserIdentityStore(keychainBackend: keychain, userDefaults: makeIsolatedDefaults())
        #expect(reloaded.currentUserID() == imported)
    }
}

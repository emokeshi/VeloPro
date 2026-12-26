//
//  VeloServiceSupport.swift
//  VeloPro
//
//  服务层公共基础设施单数据源（SSOT）：
//  - `VeloAppSupportDirectory`：统一解析 `Application Support` 根目录与子目录；
//  - `VeloAuthenticatedRequestBuilder`：统一构造携带 `X-API-Key` 与 `X-User-Id` 的后端 HTTP 请求；
//  - `MutexLRUCache`：线程安全的通用 `Mutex` 内存 LRU 缓存（供活动缩略图与海报快照共用）。
//

import Foundation
import Synchronization

/// 统一 `Application Support` 目录解析器（消除同步、分析、语音、断点与轨迹存储 5 处重复目录解析）。
nonisolated enum VeloAppSupportDirectory: Sendable {
    static func resolve(override baseDirectoryURL: URL? = nil) throws -> URL {
        if let customBase = baseDirectoryURL {
            return customBase
        }
        if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            return appSupport
        }
        throw TrackStorageError.applicationSupportUnavailable
    }
}

/// 统一后端鉴权 HTTP 请求构造器（同步、AI 分析与云端神经网络 TTS 共用）。
nonisolated enum VeloAuthenticatedRequestBuilder: Sendable {
    static func makeRequest(
        baseURL: URL,
        path: String,
        method: String,
        queryItems: [URLQueryItem] = [],
        apiKey: String,
        userID: String,
        timeoutInterval: TimeInterval,
        accept: String = "application/json",
        contentType: String? = "application/json",
        body: Data? = nil
    ) -> URLRequest {
        var targetURL = path.isEmpty ? baseURL : baseURL.appending(path: path)
        if !queryItems.isEmpty,
           var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) {
            components.queryItems = queryItems
            if let composed = components.url {
                targetURL = composed
            }
        }
        var request = URLRequest(url: targetURL)
        request.httpMethod = method
        request.timeoutInterval = max(0.2, timeoutInterval)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(
            apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            forHTTPHeaderField: "X-API-Key"
        )
        request.setValue(userID, forHTTPHeaderField: "X-User-Id")
        if let body {
            if let contentType {
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            request.httpBody = body
        }
        return request
    }
}

/// 线程安全的通用 `Mutex` 保护内存 LRU 缓存（支持按需刷新活跃序与系统内存告警同步清空）。
nonisolated final class MutexLRUCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct State {
        var entries: [Key: Value] = [:]
        var accessOrder: [Key] = []
    }

    let maxEntries: Int
    private let storage = Mutex<State>(State())

    init(maxEntries: Int) {
        self.maxEntries = max(1, maxEntries)
    }

    var count: Int {
        storage.withLock { $0.entries.count }
    }

    func value(forKey key: Key, touchOnHit: Bool = false) -> Value? {
        storage.withLock { state in
            guard let value = state.entries[key] else { return nil }
            if touchOnHit {
                state.accessOrder.removeAll { $0 == key }
                state.accessOrder.append(key)
            }
            return value
        }
    }

    func touch(_ key: Key) {
        storage.withLock { state in
            guard state.entries[key] != nil else { return }
            state.accessOrder.removeAll { $0 == key }
            state.accessOrder.append(key)
        }
    }

    func insert(_ value: Value, forKey key: Key) {
        storage.withLock { state in
            state.entries[key] = value
            state.accessOrder.removeAll { $0 == key }
            state.accessOrder.append(key)
            while state.accessOrder.count > maxEntries {
                let evicted = state.accessOrder.removeFirst()
                state.entries[evicted] = nil
            }
        }
    }

    func removeEntries(matching predicate: (Key) -> Bool) {
        storage.withLock { state in
            let matchingKeys = state.entries.keys.filter(predicate)
            for key in matchingKeys {
                state.entries[key] = nil
            }
            state.accessOrder.removeAll(where: predicate)
        }
    }

    func rekeyEntries(_ transform: (Key) -> Key?) {
        storage.withLock { state in
            var updatedEntries: [Key: Value] = [:]
            updatedEntries.reserveCapacity(state.entries.count)
            var updatedOrder: [Key] = []
            updatedOrder.reserveCapacity(state.accessOrder.count)

            for key in state.accessOrder {
                guard let value = state.entries[key] else { continue }
                let targetKey = transform(key) ?? key
                updatedEntries[targetKey] = value
                updatedOrder.removeAll { $0 == targetKey }
                updatedOrder.append(targetKey)
            }
            state.entries = updatedEntries
            state.accessOrder = updatedOrder
        }
    }

    func removeAll() {
        storage.withLock { state in
            state.entries.removeAll(keepingCapacity: false)
            state.accessOrder.removeAll(keepingCapacity: false)
        }
    }
}

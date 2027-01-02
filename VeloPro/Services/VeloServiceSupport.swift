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

// MARK: - 待命态实时风况轻量化代理服务（零配置、零 Schema、失败静默）

/// 后端 `/api/weather/wind` 返回的实时风况快照（WGS-84 坐标查询）。
nonisolated struct StandbyWindSnapshot: Codable, Sendable, Equatable {
    let windSpeedKmh: Double
    let windDirectionFromDeg: Double
    let cardinalZh: String
    let temperatureC: Double?
    let fetchedAt: String

    private enum CodingKeys: String, CodingKey {
        case windSpeedKmh = "wind_speed_kmh"
        case windDirectionFromDeg = "wind_direction_from_deg"
        case cardinalZh = "cardinal_zh"
        case temperatureC = "temperature_c"
        case fetchedAt = "fetched_at"
    }

    /// 箭头指向风吹去的真实方向（北朝上地图坐标系下 `Image(systemName: "arrow.up")` 顺时针旋转角）。
    var arrowRotationDegrees: Double {
        StandbyWindPolicy.blowingTowardDegrees(fromMeteorologicalDegrees: windDirectionFromDeg)
    }

    /// 胶囊单行紧凑文案（如 `14 km/h · 东北风`）。
    var compactPillText: String {
        StandbyWindPolicy.compactPillText(speedKmh: windSpeedKmh, cardinalZh: cardinalZh)
    }
}

/// 待命风况箭头旋转几何、冷却节流与位移重拉策略（纯函数，无副作用）。
nonisolated enum StandbyWindPolicy: Sendable {
    static let cooldownSeconds: TimeInterval = 15 * 60
    static let relocateThresholdMeters: Double = 3_000
    static let requestTimeoutSeconds: TimeInterval = 3.5

    /// 将气象学“来向角”（风从哪个方位吹来，0°=北风向南吹）转换为北朝上地图的“去向角”（顺时针 `[0, 360)`）。
    static func blowingTowardDegrees(fromMeteorologicalDegrees fromDeg: Double) -> Double {
        guard fromDeg.isFinite else { return 0 }
        let shifted = (fromDeg + 180.0).truncatingRemainder(dividingBy: 360.0)
        let normalized = shifted < 0 ? shifted + 360.0 : shifted
        return abs(normalized - 360.0) < 1e-9 ? 0 : normalized
    }

    static func compactPillText(speedKmh: Double, cardinalZh: String) -> String {
        let safeSpeed = (speedKmh.isFinite && speedKmh >= 0) ? Int(speedKmh.rounded()) : 0
        let trimmedCardinal = cardinalZh.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedCardinal.isEmpty {
            return "\(safeSpeed) km/h"
        }
        return "\(safeSpeed) km/h · \(trimmedCardinal)"
    }

    static func haversineMeters(
        lat1: Double,
        lon1: Double,
        lat2: Double,
        lon2: Double
    ) -> Double {
        let radius = 6_371_000.0
        let phi1 = lat1 * .pi / 180.0
        let phi2 = lat2 * .pi / 180.0
        let dPhi = (lat2 - lat1) * .pi / 180.0
        let dLambda = (lon2 - lon1) * .pi / 180.0
        let sinHalfPhi = sin(dPhi * 0.5)
        let sinHalfLambda = sin(dLambda * 0.5)
        let a = sinHalfPhi * sinHalfPhi + cos(phi1) * cos(phi2) * sinHalfLambda * sinHalfLambda
        let clampedA = min(1.0, max(0.0, a))
        return 2.0 * radius * atan2(sqrt(clampedA), sqrt(max(0.0, 1.0 - clampedA)))
    }

    static func shouldRefresh(
        lastFetchedAt: Date?,
        lastCoordinate: (latitude: Double, longitude: Double)?,
        currentCoordinate: (latitude: Double, longitude: Double),
        now: Date
    ) -> Bool {
        guard let lastFetchedAt, let lastCoordinate else { return true }
        if now.timeIntervalSince(lastFetchedAt) >= cooldownSeconds {
            return true
        }
        let movedMeters = haversineMeters(
            lat1: lastCoordinate.latitude,
            lon1: lastCoordinate.longitude,
            lat2: currentCoordinate.latitude,
            lon2: currentCoordinate.longitude
        )
        return movedMeters > relocateThresholdMeters
    }
}

/// 轻量化待命态风况拉取服务：内存 15 分钟冷却 / >3km 位移重拉，失败静默且绝不写入负缓存。
nonisolated final class StandbyWindService: Sendable {
    static let shared = StandbyWindService()

    private struct CacheState: Sendable {
        var snapshot: StandbyWindSnapshot?
        var fetchedAt: Date?
        var latitude: Double?
        var longitude: Double?
        var serverKey: String?
    }

    private let session: URLSession
    private let identityStore: any RideUserIdentityStoreProtocol
    private let nowProvider: @Sendable () -> Date
    private let cache = Mutex<CacheState>(CacheState())

    static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = StandbyWindPolicy.requestTimeoutSeconds
        configuration.timeoutIntervalForResource = StandbyWindPolicy.requestTimeoutSeconds + 1.0
        return URLSession(configuration: configuration)
    }

    init(
        session: URLSession = StandbyWindService.makeDefaultSession(),
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.session = session
        self.identityStore = identityStore
        self.nowProvider = nowProvider
    }

    func fetchWindIfNeeded(
        wgs84Latitude: Double,
        wgs84Longitude: Double,
        baseURL: URL,
        apiKey: String
    ) async -> StandbyWindSnapshot? {
        guard wgs84Latitude.isFinite,
              wgs84Longitude.isFinite,
              abs(wgs84Latitude) <= 90.0,
              abs(wgs84Longitude) <= 180.0 else {
            return nil
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return nil }

        let now = nowProvider()
        let serverTag = "\(baseURL.absoluteString)|\(trimmedKey.count)"
        let cachedHit: StandbyWindSnapshot? = cache.withLock { state in
            guard state.serverKey == serverTag,
                  let snap = state.snapshot,
                  let lastAt = state.fetchedAt,
                  let lastLat = state.latitude,
                  let lastLon = state.longitude else {
                return nil
            }
            let needsRefresh = StandbyWindPolicy.shouldRefresh(
                lastFetchedAt: lastAt,
                lastCoordinate: (lastLat, lastLon),
                currentCoordinate: (wgs84Latitude, wgs84Longitude),
                now: now
            )
            return needsRefresh ? nil : snap
        }
        if let cachedHit {
            return cachedHit
        }

        let queryItems = [
            URLQueryItem(
                name: "lat",
                value: String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), wgs84Latitude)
            ),
            URLQueryItem(
                name: "lon",
                value: String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), wgs84Longitude)
            ),
        ]
        let request = VeloAuthenticatedRequestBuilder.makeRequest(
            baseURL: baseURL,
            path: "api/weather/wind",
            method: "GET",
            queryItems: queryItems,
            apiKey: trimmedKey,
            userID: identityStore.currentUserID(),
            timeoutInterval: StandbyWindPolicy.requestTimeoutSeconds
        )

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled,
                  let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(StandbyWindSnapshot.self, from: data)
            guard decoded.windSpeedKmh.isFinite,
                  decoded.windSpeedKmh >= 0,
                  decoded.windDirectionFromDeg.isFinite else {
                return nil
            }
            cache.withLock { state in
                state.snapshot = decoded
                state.fetchedAt = nowProvider()
                state.latitude = wgs84Latitude
                state.longitude = wgs84Longitude
                state.serverKey = serverTag
            }
            return decoded
        } catch {
            return nil
        }
    }
}

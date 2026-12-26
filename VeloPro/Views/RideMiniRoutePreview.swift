//
//  RideMiniRoutePreview.swift
//  VeloPro
//
//  活动动态流对齐圆角路线快照：
//  - 后台基于 MKMapSnapshotter 渲染清透默认标准底图（零 POI / 零路况 / 零建筑遮挡），并使用 CoreGraphics 复用 `RouteColorizer` 速度色阶绘制丝滑彩色轨迹（3.0pt）与精致起终点标
//  - 内置内存 + 磁盘二级缓存（Caches/VeloPro/Snapshots/<id>_u<ts>_w<W>x<H>_crisp_v10.png），保障列表 120Hz 丝滑滑动
//  - 无有效轨迹点时自动隐藏预览区，不占位、不闪白
//

import CoreGraphics
import CoreLocation
import Foundation
import MapKit
import SwiftUI
import Synchronization
import UIKit

/// 包装 `MKMapSnapshotter` 以支持 Swift 6.4 严格并发下的跨任务取消（Apple 文档明确允许跨线程调用 `cancel()`）。
nonisolated final class SendableMapSnapshotterBox: @unchecked Sendable {
    let snapshotter: MKMapSnapshotter

    init(options: MKMapSnapshotter.Options) {
        self.snapshotter = MKMapSnapshotter(options: options)
    }

    func start() async throws -> MKMapSnapshotter.Snapshot {
        try await snapshotter.start()
    }

    func cancel() {
        snapshotter.cancel()
    }
}

/// 自动反注册 `NotificationCenter` 观察者的线程安全令牌（Swift 6.4 严格并发安全）。
nonisolated final class SnapshotNotificationObserverToken: @unchecked Sendable {
    private let center: NotificationCenter
    private nonisolated(unsafe) let token: any NSObjectProtocol

    init(center: NotificationCenter, token: any NSObjectProtocol) {
        self.center = center
        self.token = token
    }

    deinit {
        center.removeObserver(token)
    }
}

/// 支持协作式取消的有界并发门控（限制同时触发的云端补轨与 `MKMapSnapshotter` 数量，避免 XPC 节流或内存峰值）。
private actor AsyncConcurrencyGate {
    private let maxConcurrent: Int
    private var runningCount: Int = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func acquire() async -> Bool {
        if Task.isCancelled {
            return false
        }
        if runningCount < maxConcurrent {
            runningCount += 1
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if runningCount < maxConcurrent {
                    runningCount += 1
                    continuation.resume(returning: true)
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let removed = waiters.remove(at: index)
        removed.continuation.resume(returning: false)
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        runningCount = max(0, runningCount - 1)
    }
}

/// 轨迹快照内存与磁盘缓存管理器（Swift 6 严格并发安全）。
/// - 监听 `UIApplication.didReceiveMemoryWarningNotification`，收到内存警告时立即清空内存位图 LRU 缓存，
///   同时完整保留 `crisp_v10` 磁盘缓存，防止长途骑行或浏览历史列表时被系统因内存峰值杀后台。
/// - 内置云端补轨与 `MKMapSnapshotter` 双有界并发门控、按等待者计数的取消清理与瞬时失败重试，杜绝列表缩略图永久灰屏。
actor RideRouteSnapshotStore {
    typealias RouteSnapshotRenderer = @Sendable (ColoredRouteGradient, CGSize, CGFloat, Bool) async -> UIImage?

    static let shared = RideRouteSnapshotStore()
    nonisolated static let diskCacheVersionTag = "crisp_v10"
    nonisolated static let defaultSnapshotSize = CGSize(width: 320, height: 184)

    private struct InFlightEntry {
        let token: UUID
        let task: Task<UIImage?, Never>
        var waiters: Int
    }

    private let memoryCache: MutexLRUCache<String, UIImage>
    private let snapshotsDirectoryOverride: URL?
    private let memoryWarningObserver: SnapshotNotificationObserverToken
    private let trackFetchGate: AsyncConcurrencyGate
    private let snapshotRenderGate: AsyncConcurrencyGate
    private let routeRenderer: RouteSnapshotRenderer
    private var inFlightTasks: [String: InFlightEntry] = [:]
    private var diskIndexByRideID: [UUID: Set<String>]?
    private var storeGeneration: UInt64 = 0
    private var rideInvalidationGenerations: [UUID: UInt64] = [:]

    init(
        notificationCenter: NotificationCenter = .default,
        snapshotsDirectory: URL? = nil,
        maxMemoryEntries: Int = 18,
        maxConcurrentTrackFetches: Int = 2,
        maxConcurrentSnapshotRenders: Int = 2,
        routeRenderer: @escaping RouteSnapshotRenderer = RideRouteSnapshotStore.renderColoredRouteSnapshot
    ) {
        let cache = MutexLRUCache<String, UIImage>(maxEntries: maxMemoryEntries)
        self.memoryCache = cache
        self.snapshotsDirectoryOverride = snapshotsDirectory
        self.trackFetchGate = AsyncConcurrencyGate(maxConcurrent: maxConcurrentTrackFetches)
        self.snapshotRenderGate = AsyncConcurrencyGate(maxConcurrent: maxConcurrentSnapshotRenders)
        self.routeRenderer = routeRenderer

        let observerToken = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak cache] _ in
            cache?.removeAll()
        }
        self.memoryWarningObserver = SnapshotNotificationObserverToken(
            center: notificationCenter,
            token: observerToken
        )

        if snapshotsDirectory == nil {
            let directoryURL = Self.snapshotsDirectoryURL()
            Task.detached(priority: .utility) {
                Self.cleanupLegacyVersionSnapshots(in: directoryURL)
            }
        }
    }

    private nonisolated var effectiveSnapshotsDirectoryURL: URL? {
        snapshotsDirectoryOverride ?? Self.snapshotsDirectoryURL()
    }

    /// 缓存目录：`Caches/VeloPro/Snapshots`。
    nonisolated static func snapshotsDirectoryURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appending(path: "VeloPro/Snapshots", directoryHint: .isDirectory)
    }

    /// 将 `updatedAt` 量化为整秒时间戳，确保裁剪路线或重算指标后快照缓存自动失效并重建。
    nonisolated static func versionTimestamp(for updatedAt: Date) -> Int64 {
        let seconds = updatedAt.timeIntervalSince1970
        guard seconds.isFinite else { return 0 }
        return Int64(floor(seconds))
    }

    /// 将列表卡片宽度量化为 16pt 桶（240...440pt）× 实际卡片高度（120...320pt），
    /// 确保 375–440pt iPhone 渲染 1:1 Retina 路线缩略图，消除水平裁切并控制缓存键基数。
    nonisolated static func quantizedSnapshotSize(
        containerWidth: CGFloat,
        height: CGFloat
    ) -> CGSize {
        let resolvedWidth: CGFloat
        if containerWidth.isFinite, containerWidth > 10 {
            let clamped = min(max(containerWidth, 240), 440)
            resolvedWidth = (clamped / 16.0).rounded() * 16.0
        } else {
            resolvedWidth = defaultSnapshotSize.width
        }
        let resolvedHeight: CGFloat
        if height.isFinite, height > 10 {
            resolvedHeight = min(max(height.rounded(), 120), 320)
        } else {
            resolvedHeight = defaultSnapshotSize.height
        }
        return CGSize(width: resolvedWidth, height: resolvedHeight)
    }

    nonisolated static func sizeToken(for size: CGSize) -> String {
        let quantized = quantizedSnapshotSize(containerWidth: size.width, height: size.height)
        return "w\(Int(quantized.width))x\(Int(quantized.height))"
    }

    /// 生成指定活动、版本时间戳、尺寸桶与外观模式对应的磁盘快照文件名。
    nonisolated static func cacheFilename(
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        size: CGSize = defaultSnapshotSize
    ) -> String {
        let stamp = versionTimestamp(for: updatedAt)
        let bucket = sizeToken(for: size)
        if isDarkMode {
            return "\(rideID.uuidString)_u\(stamp)_\(bucket)_\(diskCacheVersionTag)_dark.png"
        }
        return "\(rideID.uuidString)_u\(stamp)_\(bucket)_\(diskCacheVersionTag).png"
    }

    /// 清理快照目录中所有旧版本（如 `crisp_v9` 及更早代际）磁盘残留文件，仅保留当前 `crisp_v10` 快照。
    nonisolated static func cleanupLegacyVersionSnapshots(in directoryURL: URL? = snapshotsDirectoryURL()) {
        guard let directoryURL else { return }
        let fileManager = FileManager.default
        guard let items = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let currentMarker = "_\(diskCacheVersionTag)"
        for itemURL in items {
            let name = itemURL.lastPathComponent
            guard name.hasSuffix(".png"), !name.contains(currentMarker) else { continue }
            try? fileManager.removeItem(at: itemURL)
        }
    }

    nonisolated static func cacheFileURL(
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        size: CGSize = defaultSnapshotSize,
        in directoryURL: URL? = snapshotsDirectoryURL()
    ) -> URL? {
        directoryURL?.appending(
            path: cacheFilename(for: rideID, updatedAt: updatedAt, isDarkMode: isDarkMode, size: size),
            directoryHint: .notDirectory
        )
    }

    nonisolated static func cacheKey(
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        size: CGSize = defaultSnapshotSize
    ) -> String {
        let stamp = versionTimestamp(for: updatedAt)
        let bucket = sizeToken(for: size)
        return "\(rideID.uuidString)_u\(stamp)_\(bucket)_\(isDarkMode ? "dark" : "light")"
    }

    /// 清理磁盘上同一 `rideID` 的旧时间戳与历史版本快照文件，仅保留当前有效时间戳的浅色/深色文件。
    nonisolated static func cleanupStaleDiskSnapshots(
        for rideID: UUID,
        keepingFilenames: Set<String>,
        in directoryURL: URL? = snapshotsDirectoryURL()
    ) {
        guard let directoryURL else { return }
        let fileManager = FileManager.default
        guard let items = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let ridePrefix = "\(rideID.uuidString)_"
        for itemURL in items {
            let name = itemURL.lastPathComponent
            guard name.hasPrefix(ridePrefix), name.hasSuffix(".png") else { continue }
            guard !keepingFilenames.contains(name) else { continue }
            try? fileManager.removeItem(at: itemURL)
        }
    }

    /// 供列表复用单元格在首帧 0 延迟同步命中内存缓存（零磁盘 I/O、零 Actor 切换、零闪烁）。
    nonisolated func cachedSnapshotIfAvailable(
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        size: CGSize = defaultSnapshotSize
    ) -> UIImage? {
        let key = Self.cacheKey(for: rideID, updatedAt: updatedAt, isDarkMode: isDarkMode, size: size)
        return memoryCache.value(forKey: key)
    }

    /// 当前内存位图缓存条目数（便于监控与单元测试验证）。
    nonisolated var memoryCacheCount: Int {
        memoryCache.count
    }

    /// 直接写入内存位图缓存（供内部与单元测试验证 LRU / 内存告警淘汰行为）。
    nonisolated func storeInMemoryCache(
        _ image: UIImage,
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        size: CGSize = defaultSnapshotSize
    ) {
        let key = Self.cacheKey(for: rideID, updatedAt: updatedAt, isDarkMode: isDarkMode, size: size)
        memoryCache.insert(image, forKey: key)
    }

    private func isRenderStillValid(
        rideID: UUID,
        expectedStoreGeneration: UInt64,
        expectedRideGeneration: UInt64
    ) -> Bool {
        storeGeneration == expectedStoreGeneration
            && (rideInvalidationGenerations[rideID] ?? 0) == expectedRideGeneration
    }

    /// 优先从内存/磁盘读取快照；若本地轨迹缺失且提供 `remoteTrackFetcher`，以受控并发自动向云端补拉并落盘后再渲染。
    /// 任何取消或瞬时渲染失败均绝不写入负缓存，确保再次滑回或刷新后可立即恢复。
    func snapshot(
        for rideID: UUID,
        updatedAt: Date,
        trackRelativePath: String,
        trackStore: any TrackFileStoreProtocol,
        size: CGSize,
        scale: CGFloat,
        isDarkMode: Bool,
        remoteTrackFetcher: (@Sendable () async -> [TrackPoint]?)? = nil
    ) async -> UIImage? {
        let quantizedSize = Self.quantizedSnapshotSize(containerWidth: size.width, height: size.height)
        let key = Self.cacheKey(for: rideID, updatedAt: updatedAt, isDarkMode: isDarkMode, size: quantizedSize)

        if let cached = memoryCache.value(forKey: key, touchOnHit: true) {
            return cached
        }

        let requestStoreGeneration = storeGeneration
        let requestRideGeneration = rideInvalidationGenerations[rideID] ?? 0

        let token: UUID
        let task: Task<UIImage?, Never>
        if var existing = inFlightTasks[key] {
            existing.waiters += 1
            inFlightTasks[key] = existing
            token = existing.token
            task = existing.task
        } else {
            let createdToken = UUID()
            let directoryURL = effectiveSnapshotsDirectoryURL
            let fetchGate = trackFetchGate
            let renderGate = snapshotRenderGate
            let renderer = routeRenderer

            let createdTask = Task.detached(priority: .userInitiated) { [weak self] () -> (UIImage, String?)? in
                guard !Task.isCancelled else { return nil }

                // 1. 尝试读取当前时间戳与尺寸桶磁盘缓存并在后台完成 PNG 位图预解压，杜绝主线程提交卡顿
                if let diskImage = Self.loadFromDisk(
                    rideID: rideID,
                    updatedAt: updatedAt,
                    isDarkMode: isDarkMode,
                    size: quantizedSize,
                    scale: scale,
                    in: directoryURL
                ) {
                    guard !Task.isCancelled else { return nil }
                    return (diskImage.preparingForDisplay() ?? diskImage, nil)
                }

                // 2. 读取本地轨迹切片（兼容旧路径与规范路径），缺失时按需以受控并发向云端补拉
                var points: [TrackPoint]?
                if !trackRelativePath.isEmpty,
                   let loaded = try? await trackStore.loadTrackPoints(relativePath: trackRelativePath),
                   loaded.count >= 2 {
                    points = loaded
                }
                if points == nil {
                    let canonicalPath = trackStore.relativePath(for: rideID)
                    if canonicalPath != trackRelativePath,
                       let loaded = try? await trackStore.loadTrackPoints(relativePath: canonicalPath),
                       loaded.count >= 2 {
                        points = loaded
                    }
                }
                if points == nil, let remoteTrackFetcher {
                    guard !Task.isCancelled else { return nil }
                    let acquiredFetch = await fetchGate.acquire()
                    guard acquiredFetch else { return nil }
                    let fetched = await remoteTrackFetcher()
                    await fetchGate.release()
                    if let fetched, fetched.count >= 2 {
                        points = fetched
                    }
                }

                guard !Task.isCancelled, let validPoints = points, validPoints.count >= 2 else {
                    return nil
                }

                let gradient = RouteColorizer.buildGradient(
                    from: validPoints,
                    mode: .speed,
                    maxRoutePoints: 420
                )
                guard !Task.isCancelled, gradient.samples.count >= 2 else {
                    return nil
                }

                // 3. 受控并发后台渲染底图并绘制白描边彩色渐变轨迹，避免并发冲击 MKMapSnapshotter
                let acquiredRender = await renderGate.acquire()
                guard acquiredRender else { return nil }
                let rendered = await renderer(gradient, quantizedSize, scale, isDarkMode)
                await renderGate.release()

                guard !Task.isCancelled, let rendered else {
                    return nil
                }

                // 写盘前再次核验取消态与快照存储世代，杜绝切号/删除记录后的延迟写盘复活
                guard let store = self else { return nil }
                let stillValidBeforeDiskWrite = await store.isRenderStillValid(
                    rideID: rideID,
                    expectedStoreGeneration: requestStoreGeneration,
                    expectedRideGeneration: requestRideGeneration
                )
                guard stillValidBeforeDiskWrite, !Task.isCancelled else {
                    return nil
                }

                let savedFilename = Self.saveToDisk(
                    rendered,
                    rideID: rideID,
                    updatedAt: updatedAt,
                    isDarkMode: isDarkMode,
                    size: quantizedSize,
                    in: directoryURL
                )
                return (rendered.preparingForDisplay() ?? rendered, savedFilename)
            }

            let wrappedTask = Task<UIImage?, Never> { [weak self] in
                let outcome = await withTaskCancellationHandler {
                    await createdTask.value
                } onCancel: {
                    createdTask.cancel()
                }
                guard !Task.isCancelled, let (image, savedFilename) = outcome else {
                    return nil
                }
                if let self {
                    let stillValid = await self.isRenderStillValid(
                        rideID: rideID,
                        expectedStoreGeneration: requestStoreGeneration,
                        expectedRideGeneration: requestRideGeneration
                    )
                    guard stillValid, !Task.isCancelled else {
                        if let savedFilename, let directoryURL = self.effectiveSnapshotsDirectoryURL {
                            try? FileManager.default.removeItem(
                                at: directoryURL.appending(path: savedFilename, directoryHint: .notDirectory)
                            )
                        }
                        return nil
                    }
                    if let savedFilename {
                        await self.recordAndPruneDiskSnapshot(
                            for: rideID,
                            updatedAt: updatedAt,
                            writtenFilename: savedFilename
                        )
                    }
                }
                return image
            }

            inFlightTasks[key] = InFlightEntry(token: createdToken, task: wrappedTask, waiters: 1)
            token = createdToken
            task = wrappedTask
        }

        let releasedFlag = Mutex<Bool>(false)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            let shouldRelease = releasedFlag.withLock { released in
                if released { return false }
                released = true
                return true
            }
            if shouldRelease {
                Task {
                    await self.finishWaiter(forKey: key, token: token, cancelled: true)
                }
            }
        }

        let shouldRelease = releasedFlag.withLock { released in
            if released { return false }
            released = true
            return true
        }
        if shouldRelease {
            finishWaiter(forKey: key, token: token, cancelled: Task.isCancelled)
        }

        if let result,
           !Task.isCancelled,
           isRenderStillValid(
               rideID: rideID,
               expectedStoreGeneration: requestStoreGeneration,
               expectedRideGeneration: requestRideGeneration
           ) {
            let activePrefix = "\(rideID.uuidString)_u\(Self.versionTimestamp(for: updatedAt))_"
            evictStaleMemoryEntries(for: rideID, keepingPrefix: activePrefix)
            memoryCache.insert(result, forKey: key)
        }
        return result
    }

    private func finishWaiter(forKey key: String, token: UUID, cancelled: Bool) {
        guard var entry = inFlightTasks[key], entry.token == token else {
            return
        }
        entry.waiters = max(0, entry.waiters - 1)
        if entry.waiters == 0 {
            inFlightTasks.removeValue(forKey: key)
            if cancelled {
                entry.task.cancel()
            }
        } else {
            inFlightTasks[key] = entry
        }
    }

    /// 当仅发生标题/地名或非几何指标更新（轨迹未变）导致 `updatedAt` 递增时，原地重绑已有内存与磁盘快照缓存（覆盖全部尺寸桶与外观），避免无谓重绘与灰屏闪烁。
    func rebindSnapshotsUpdatedAt(
        for rideID: UUID,
        from previousUpdatedAt: Date,
        to updatedAt: Date
    ) {
        let oldStamp = Self.versionTimestamp(for: previousUpdatedAt)
        let newStamp = Self.versionTimestamp(for: updatedAt)
        guard oldStamp != newStamp else { return }

        let oldPrefix = "\(rideID.uuidString)_u\(oldStamp)_"
        let newPrefix = "\(rideID.uuidString)_u\(newStamp)_"

        memoryCache.rekeyEntries { key in
            guard key.hasPrefix(oldPrefix) else { return nil }
            return newPrefix + key.dropFirst(oldPrefix.count)
        }

        guard let directoryURL = effectiveSnapshotsDirectoryURL else { return }
        let fileManager = FileManager.default
        let candidateNames: [String]
        if let indexed = diskIndexByRideID?[rideID] {
            candidateNames = Array(indexed)
        } else if let items = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            candidateNames = items.map(\.lastPathComponent)
        } else {
            return
        }

        for name in candidateNames where name.hasPrefix(oldPrefix) && name.hasSuffix(".png") {
            let newName = newPrefix + name.dropFirst(oldPrefix.count)
            let oldURL = directoryURL.appending(path: name, directoryHint: .notDirectory)
            let newURL = directoryURL.appending(path: newName, directoryHint: .notDirectory)
            guard fileManager.fileExists(atPath: oldURL.path(percentEncoded: false)),
                  !fileManager.fileExists(atPath: newURL.path(percentEncoded: false)) else {
                continue
            }
            if (try? fileManager.moveItem(at: oldURL, to: newURL)) != nil,
               diskIndexByRideID != nil {
                var names = diskIndexByRideID?[rideID] ?? []
                names.remove(name)
                names.insert(newName)
                diskIndexByRideID?[rideID] = names
            }
        }
    }

    /// 删除指定骑行活动的全部内存与磁盘快照缓存（覆盖任意历史时间戳与旧版本命名）。
    func removeSnapshots(for rideID: UUID) {
        rideInvalidationGenerations[rideID, default: 0] &+= 1
        let ridePrefix = "\(rideID.uuidString)_"

        let matchingTaskKeys = inFlightTasks.keys.filter { $0.hasPrefix(ridePrefix) }
        for taskKey in matchingTaskKeys {
            inFlightTasks[taskKey]?.task.cancel()
            inFlightTasks[taskKey] = nil
        }

        memoryCache.removeEntries { $0.hasPrefix(ridePrefix) }

        if let indexed = diskIndexByRideID?[rideID], let directoryURL = effectiveSnapshotsDirectoryURL {
            for name in indexed {
                try? FileManager.default.removeItem(
                    at: directoryURL.appending(path: name, directoryHint: .notDirectory)
                )
            }
            diskIndexByRideID?.removeValue(forKey: rideID)
        } else {
            Self.cleanupStaleDiskSnapshots(
                for: rideID,
                keepingFilenames: [],
                in: effectiveSnapshotsDirectoryURL
            )
            diskIndexByRideID?.removeValue(forKey: rideID)
        }
    }

    /// 彻底清空全部在途渲染任务、内存位图缓存与磁盘快照目录（用于账号切换彻底隔离）。
    func clearAllSnapshots() {
        storeGeneration &+= 1
        rideInvalidationGenerations.removeAll()
        let allEntries = Array(inFlightTasks.values)
        inFlightTasks.removeAll()
        for entry in allEntries {
            entry.task.cancel()
        }
        memoryCache.removeAll()
        diskIndexByRideID = nil
        if let directoryURL = effectiveSnapshotsDirectoryURL,
           FileManager.default.fileExists(atPath: directoryURL.path(percentEncoded: false)) {
            try? FileManager.default.removeItem(at: directoryURL)
        }
    }

    /// 懒建立目录文件名索引，按需 O(1) 清除同一 `rideID` 的旧时间戳残留文件，消除每次写盘全目录扫描的 O(K²) 开销。
    private func recordAndPruneDiskSnapshot(
        for rideID: UUID,
        updatedAt: Date,
        writtenFilename: String
    ) {
        guard let directoryURL = effectiveSnapshotsDirectoryURL else { return }
        if diskIndexByRideID == nil {
            var index: [UUID: Set<String>] = [:]
            let currentMarker = "_\(Self.diskCacheVersionTag)"
            let fileManager = FileManager.default
            if let items = try? fileManager.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for itemURL in items {
                    let name = itemURL.lastPathComponent
                    guard name.hasSuffix(".png") else { continue }
                    if !name.contains(currentMarker) {
                        try? fileManager.removeItem(at: itemURL)
                        continue
                    }
                    guard let underscore = name.firstIndex(of: "_"),
                          let parsedID = UUID(uuidString: String(name[..<underscore])) else {
                        continue
                    }
                    index[parsedID, default: []].insert(name)
                }
            }
            diskIndexByRideID = index
        }

        let currentStampPrefix = "\(rideID.uuidString)_u\(Self.versionTimestamp(for: updatedAt))_"
        let currentVersionMarker = "_\(Self.diskCacheVersionTag)"
        var names = diskIndexByRideID?[rideID] ?? []
        names.insert(writtenFilename)
        let staleNames = names.filter { name in
            !(name.hasPrefix(currentStampPrefix) && name.contains(currentVersionMarker))
        }
        if !staleNames.isEmpty {
            let fileManager = FileManager.default
            for staleName in staleNames {
                try? fileManager.removeItem(
                    at: directoryURL.appending(path: staleName, directoryHint: .notDirectory)
                )
            }
            names.subtract(staleNames)
        }
        diskIndexByRideID?[rideID] = names
    }

    // MARK: - 内存 LRU 维护

    private func evictStaleMemoryEntries(for rideID: UUID, keepingPrefix: String) {
        let ridePrefix = "\(rideID.uuidString)_"
        memoryCache.removeEntries { $0.hasPrefix(ridePrefix) && !$0.hasPrefix(keepingPrefix) }
    }

    // MARK: - 磁盘读写与离屏渲染（全部 nonisolated，避免阻塞主线程与跨 Actor 传递非 Sendable 对象）

    private nonisolated static func loadFromDisk(
        rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        size: CGSize,
        scale: CGFloat,
        in directoryURL: URL?
    ) -> UIImage? {
        guard let fileURL = cacheFileURL(
            for: rideID,
            updatedAt: updatedAt,
            isDarkMode: isDarkMode,
            size: size,
            in: directoryURL
        ),
              let data = try? Data(contentsOf: fileURL),
              let image = UIImage(data: data, scale: max(1.0, scale)) else {
            return nil
        }
        return image
    }

    @discardableResult
    private nonisolated static func saveToDisk(
        _ image: UIImage,
        rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        size: CGSize,
        in directoryURL: URL?
    ) -> String? {
        guard let directoryURL,
              let fileURL = cacheFileURL(
                  for: rideID,
                  updatedAt: updatedAt,
                  isDarkMode: isDarkMode,
                  size: size,
                  in: directoryURL
              ),
              let pngData = image.pngData() else {
            return nil
        }
        try? FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try? pngData.write(to: fileURL, options: [.atomic])
        return fileURL.lastPathComponent
    }

    private nonisolated static func fittedRegion(for displayCoordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion? {
        // 四周保留约 16% 舒展留白（1 / (1 - 2 * 0.16) ≈ 1.47），让路线更饱满醒目且不贴边
        CoordinateRegionFitter.fittedRegion(
            for: displayCoordinates,
            spanMultiplier: 1.47,
            minSpanDegrees: 0.0038
        )
    }

    private nonisolated static func renderColoredRouteSnapshot(
        gradient: ColoredRouteGradient,
        size: CGSize,
        scale: CGFloat,
        isDarkMode: Bool
    ) async -> UIImage? {
        guard size.width > 10, size.height > 10, !gradient.samples.isEmpty else {
            return nil
        }
        let displayCoords = gradient.samples.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) }
        guard let region = fittedRegion(for: displayCoords) else {
            return nil
        }

        let traits = await MainActor.run {
            UITraitCollection { mutableTraits in
                mutableTraits.userInterfaceStyle = isDarkMode ? .dark : .light
                mutableTraits.displayScale = max(1.0, scale)
            }
        }

        let options = MKMapSnapshotter.Options()
        options.region = region
        options.size = size
        options.traitCollection = traits
        options.showsBuildings = false
        let mapConfig = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
        mapConfig.pointOfInterestFilter = .excludingAll
        mapConfig.showsTraffic = false
        options.preferredConfiguration = mapConfig

        var resolvedMapSnapshot: MKMapSnapshotter.Snapshot?
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            let snapshotterBox = SendableMapSnapshotterBox(options: options)
            if let mapSnapshot = try? await withTaskCancellationHandler(
                operation: {
                    try await snapshotterBox.start()
                },
                onCancel: {
                    snapshotterBox.cancel()
                }
            ) {
                resolvedMapSnapshot = mapSnapshot
                break
            }
            if Task.isCancelled {
                return nil
            }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        guard !Task.isCancelled, let mapSnapshot = resolvedMapSnapshot else {
            return nil
        }

        let smoothedCoords = RouteSmoothing.smooth(displayCoords)
        let projectedPoints: [CGPoint] = smoothedCoords.map { coord in
            mapSnapshot.point(for: coord)
        }

        return drawRouteOverlay(
            baseImage: mapSnapshot.image,
            projectedPoints: projectedPoints,
            samples: gradient.samples,
            effectiveMode: gradient.effectiveMode,
            size: size,
            scale: max(1.0, scale),
            isDarkMode: isDarkMode
        )
    }

    private nonisolated static func drawRouteOverlay(
        baseImage: UIImage,
        projectedPoints: [CGPoint],
        samples: [ColoredRouteSample],
        effectiveMode: RouteColorMode,
        size: CGSize,
        scale: CGFloat,
        isDarkMode: Bool
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cg = context.cgContext
            baseImage.draw(in: CGRect(origin: .zero, size: size))

            guard projectedPoints.count >= 2, projectedPoints.count == samples.count else {
                return
            }

            // 第一遍：绘制柔和半透明细描边底座（浅色白透 0.84 / 深色暗透 0.62）
            let casingStroke = VeloRouteBadgeRenderer.routeCasingUIColor(isDarkMode: isDarkMode)
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(4.4)
            cg.setStrokeColor(casingStroke.cgColor)
            cg.beginPath()
            cg.move(to: projectedPoints[0])
            for index in 1..<projectedPoints.count {
                cg.addLine(to: projectedPoints[index])
            }
            cg.strokePath()
            cg.restoreGState()

            // 第二遍：默认绘制纯净 Apple Maps 经典蓝主线（3.0pt），若启用色阶模式则绘制平滑渐变细线
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(3.0)

            if effectiveMode == .classicOrange {
                let blueStroke = VeloRouteBadgeRenderer.routeBlueUIColor(isDarkMode: isDarkMode)
                cg.setStrokeColor(blueStroke.cgColor)
                cg.beginPath()
                cg.move(to: projectedPoints[0])
                for index in 1..<projectedPoints.count {
                    cg.addLine(to: projectedPoints[index])
                }
                cg.strokePath()
            } else {
                for index in 1..<projectedPoints.count {
                    let p0 = projectedPoints[index - 1]
                    let p1 = projectedPoints[index]
                    let segColor = RouteRGBA.interpolate(
                        from: samples[index - 1].color,
                        to: samples[index].color,
                        t: 0.5
                    )
                    cg.setStrokeColor(segColor.uiColor.cgColor)
                    cg.beginPath()
                    cg.move(to: p0)
                    cg.addLine(to: p1)
                    cg.strokePath()
                }
            }
            cg.restoreGState()

            // 第三遍：绘制干净克制的原生绿起点小圆点与迷你黑白格终点小圆标
            if let startPoint = projectedPoints.first {
                VeloRouteBadgeRenderer.drawDot(
                    in: cg,
                    center: startPoint,
                    outerRadius: 5.0,
                    innerRadius: 3.5,
                    innerColor: VeloRouteBadgeRenderer.startGreenUIColor,
                    shadow: (blur: 2.0, offsetY: 1.0, alpha: 0.22)
                )
            }
            if let endPoint = projectedPoints.last {
                VeloRouteBadgeRenderer.drawCheckeredFinishBadge(
                    in: cg,
                    center: endPoint,
                    outerRadius: 6.0,
                    innerRadius: 4.6,
                    shadowBlur: 2.2,
                    shadowOffsetY: 1.0,
                    shadowAlpha: 0.24,
                    strokeAlpha: 0.22
                )
            }
        }
    }
}

/// 活动动态流专用圆角路线地图组件（高度 196pt，默认圆角 14pt，支持由卡片容器接管外边距，按 `updatedAt` 自动失效刷新）。
struct RideMiniRoutePreview: View {
    let rideID: UUID
    let updatedAt: Date
    let trackRelativePath: String
    let trackPointCount: Int
    let trackStore: any TrackFileStoreProtocol
    var syncStatus: RideSyncStatus = .localOnly
    var syncService: (any RideSyncServiceProtocol)? = nil
    var settings: RideSettings? = nil
    var retryToken: Int = 0
    var horizontalPadding: CGFloat = 20
    var cornerRadius: CGFloat = 14
    var height: CGFloat = 196

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    @MainActor private static var lastMeasuredCardWidth: CGFloat = 0

    @State private var measuredWidth: CGFloat = RideMiniRoutePreview.lastMeasuredCardWidth
    @State private var snapshotImage: UIImage?
    @State private var loadedSnapshotKey: String?
    @State private var loadState: LoadState = .idle
    @State private var localRetryCount: Int = 0

    private enum LoadState {
        case idle
        case loaded
        case unavailable
    }

    private var updatedAtStamp: Int64 {
        RideRouteSnapshotStore.versionTimestamp(for: updatedAt)
    }

    private var targetSnapshotSize: CGSize {
        RideRouteSnapshotStore.quantizedSnapshotSize(containerWidth: measuredWidth, height: height)
    }

    private var canFetchRemotely: Bool {
        syncStatus != .localOnly && syncService != nil && (settings?.hasConfiguredServer ?? false)
    }

    private var taskKey: String {
        let sizeToken = measuredWidth > 10 ? RideRouteSnapshotStore.sizeToken(for: targetSnapshotSize) : "unmeasured"
        return "\(rideID.uuidString)-\(updatedAtStamp)-\(trackPointCount)-\(sizeToken)-\(colorScheme == .dark ? "dark" : "light")-\(canFetchRemotely ? "c" : "l")-\(localRetryCount)"
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
    }

    var body: some View {
        if trackPointCount >= 2 {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let isDark = colorScheme == .dark
            let currentKey = taskKey
            let currentSize = targetSnapshotSize
            let memoryCached: UIImage? = measuredWidth > 10
                ? RideRouteSnapshotStore.shared.cachedSnapshotIfAvailable(
                    for: rideID,
                    updatedAt: updatedAt,
                    isDarkMode: isDark,
                    size: currentSize
                )
                : nil
            let resolvedImage: UIImage? = if loadedSnapshotKey == currentKey, let snapshotImage {
                snapshotImage
            } else {
                memoryCached
            }

            ZStack {
                VeloPalette.secondarySurface
                    .overlay {
                        if resolvedImage == nil {
                            Image(systemName: "map")
                                .font(.system(size: 20, weight: .light))
                                .foregroundStyle(.quaternary)
                        }
                    }

                if let resolvedImage {
                    Image(uiImage: resolvedImage)
                        .resizable()
                        .scaledToFill()
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                guard newWidth.isFinite, newWidth > 10 else { return }
                let prevBucket = measuredWidth > 10
                    ? RideRouteSnapshotStore.sizeToken(for: CGSize(width: measuredWidth, height: height))
                    : ""
                let nextBucket = RideRouteSnapshotStore.sizeToken(for: CGSize(width: newWidth, height: height))
                Self.lastMeasuredCardWidth = newWidth
                if prevBucket != nextBucket {
                    measuredWidth = newWidth
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(borderColor, lineWidth: 0.5)
            }
            .contentShape(shape)
            .padding(.horizontal, horizontalPadding)
            .onAppear {
                if resolvedImage == nil, loadState == .unavailable {
                    loadState = .idle
                    localRetryCount += 1
                }
            }
            .onChange(of: retryToken) { _, _ in
                if loadState == .unavailable {
                    loadState = .idle
                    localRetryCount += 1
                }
            }
            .task(id: currentKey) {
                await loadSnapshot(expectedKey: currentKey)
            }
        }
    }

    private func loadSnapshot(expectedKey: String) async {
        guard trackPointCount >= 2 else {
            snapshotImage = nil
            loadedSnapshotKey = nil
            loadState = .unavailable
            return
        }
        guard measuredWidth > 10 else { return }

        let isDark = colorScheme == .dark
        let targetSize = targetSnapshotSize
        if let memoryCached = RideRouteSnapshotStore.shared.cachedSnapshotIfAvailable(
            for: rideID,
            updatedAt: updatedAt,
            isDarkMode: isDark,
            size: targetSize
        ) {
            if snapshotImage !== memoryCached || loadedSnapshotKey != expectedKey {
                snapshotImage = memoryCached
                loadedSnapshotKey = expectedKey
            }
            loadState = .loaded
            return
        }

        let scale = max(1.0, displayScale)
        let remoteFetcher: (@Sendable () async -> [TrackPoint]?)? = {
            guard syncStatus != .localOnly,
                  let service = syncService,
                  let activeSettings = settings,
                  activeSettings.hasConfiguredServer else {
                return nil
            }
            let targetRideID = rideID
            let targetPath = trackRelativePath
            let targetCount = trackPointCount
            return {
                try? await service.fetchTracksIfNeeded(
                    rideID: targetRideID,
                    trackRelativePath: targetPath,
                    expectedPointCount: targetCount,
                    settings: activeSettings
                )
            }
        }()

        let image = await RideRouteSnapshotStore.shared.snapshot(
            for: rideID,
            updatedAt: updatedAt,
            trackRelativePath: trackRelativePath,
            trackStore: trackStore,
            size: targetSize,
            scale: scale,
            isDarkMode: isDark,
            remoteTrackFetcher: remoteFetcher
        )

        guard !Task.isCancelled, taskKey == expectedKey else { return }

        if let image {
            withAnimation(.easeOut(duration: 0.18)) {
                snapshotImage = image
                loadedSnapshotKey = expectedKey
            }
            loadState = .loaded
        } else {
            snapshotImage = nil
            loadedSnapshotKey = nil
            loadState = .unavailable
        }
    }
}

//
//  RideMiniRoutePreview.swift
//  VeloPro
//
//  活动动态流 20pt 对齐圆角路线快照：
//  - 后台基于 MKMapSnapshotter 渲染清透默认标准底图（零 POI / 零路况 / 零建筑遮挡），并使用 CoreGraphics 逐段绘制丝滑细线（3.0pt）彩色渐变轨迹与精致起终点标
//  - 内置内存 + 磁盘二级缓存（Caches/VeloPro/Snapshots/<id>_crisp_v7.png），保障列表 120Hz 丝滑滑动
//  - 无有效轨迹点时自动隐藏预览区，不占位、不闪白
//

import CoreGraphics
import CoreLocation
import Foundation
import MapKit
import SwiftUI
import Synchronization
import UIKit

/// 自动反注册 `NotificationCenter` 观察者的线程安全令牌（Swift 6.4 严格并发安全）。
private nonisolated final class SnapshotNotificationObserverToken: @unchecked Sendable {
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

/// 内存位图 LRU 缓存容器：以单把 `Mutex` 原子维护 `images` 与 `accessOrder`，
/// 确保系统发出内存告警时可在任意线程同步立即清空所有预解压 3× 位图且零竞态。
private nonisolated final class SnapshotMemoryCache: Sendable {
    private struct State {
        var images: [String: UIImage] = [:]
        var accessOrder: [String] = []
    }

    let maxEntries: Int
    private let storage = Mutex<State>(State())

    init(maxEntries: Int) {
        self.maxEntries = max(1, maxEntries)
    }

    var count: Int {
        storage.withLock { $0.images.count }
    }

    func image(forKey key: String) -> UIImage? {
        storage.withLock { $0.images[key] }
    }

    func touch(_ key: String) {
        storage.withLock { state in
            guard state.images[key] != nil else { return }
            state.accessOrder.removeAll { $0 == key }
            state.accessOrder.append(key)
        }
    }

    func insert(_ image: UIImage, forKey key: String) {
        storage.withLock { state in
            state.images[key] = image
            state.accessOrder.removeAll { $0 == key }
            state.accessOrder.append(key)
            while state.accessOrder.count > maxEntries {
                let evicted = state.accessOrder.removeFirst()
                state.images[evicted] = nil
            }
        }
    }

    func removeEntries(matching predicate: (String) -> Bool) {
        storage.withLock { state in
            let matchingKeys = state.images.keys.filter(predicate)
            for key in matchingKeys {
                state.images[key] = nil
            }
            state.accessOrder.removeAll(where: predicate)
        }
    }

    func removeAll() {
        storage.withLock { state in
            state.images.removeAll(keepingCapacity: false)
            state.accessOrder.removeAll(keepingCapacity: false)
        }
    }
}

/// 轨迹彩色快照内存与磁盘缓存管理器（Swift 6 严格并发安全）。
/// - 监听 `UIApplication.didReceiveMemoryWarningNotification`，收到内存警告时立即清空内存位图 LRU 缓存，
///   同时完整保留 `crisp_v7` 磁盘缓存，防止长途骑行或浏览历史列表时被系统因内存峰值杀后台。
actor RideRouteSnapshotStore {
    static let shared = RideRouteSnapshotStore()

    private let memoryCache: SnapshotMemoryCache
    private let snapshotsDirectoryOverride: URL?
    private let memoryWarningObserver: SnapshotNotificationObserverToken
    private var inFlightTasks: [String: Task<UIImage?, Never>] = [:]

    init(
        notificationCenter: NotificationCenter = .default,
        snapshotsDirectory: URL? = nil,
        maxMemoryEntries: Int = 48
    ) {
        let cache = SnapshotMemoryCache(maxEntries: maxMemoryEntries)
        self.memoryCache = cache
        self.snapshotsDirectoryOverride = snapshotsDirectory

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

    /// 生成指定活动、版本时间戳与外观模式对应的磁盘快照文件名。
    nonisolated static func cacheFilename(
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool
    ) -> String {
        let stamp = versionTimestamp(for: updatedAt)
        if isDarkMode {
            return "\(rideID.uuidString)_u\(stamp)_crisp_v7_dark.png"
        }
        return "\(rideID.uuidString)_u\(stamp)_crisp_v7.png"
    }

    nonisolated static func cacheFileURL(
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        in directoryURL: URL? = snapshotsDirectoryURL()
    ) -> URL? {
        directoryURL?.appending(
            path: cacheFilename(for: rideID, updatedAt: updatedAt, isDarkMode: isDarkMode),
            directoryHint: .notDirectory
        )
    }

    nonisolated static func cacheKey(
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool
    ) -> String {
        let stamp = versionTimestamp(for: updatedAt)
        return "\(rideID.uuidString)_u\(stamp)_\(isDarkMode ? "dark" : "light")"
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
        isDarkMode: Bool
    ) -> UIImage? {
        let key = Self.cacheKey(for: rideID, updatedAt: updatedAt, isDarkMode: isDarkMode)
        return memoryCache.image(forKey: key)
    }

    /// 当前内存位图缓存条目数（便于监控与单元测试验证）。
    nonisolated var memoryCacheCount: Int {
        memoryCache.count
    }

    /// 清空内存中的位图 LRU 缓存，同时保留 `crisp_v7` 磁盘缓存以便后续滚动无感恢复。
    nonisolated func purgeMemoryCache() {
        memoryCache.removeAll()
    }

    /// 直接写入内存位图缓存（供内部与单元测试验证 LRU / 内存告警淘汰行为）。
    nonisolated func storeInMemoryCache(
        _ image: UIImage,
        for rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool
    ) {
        let key = Self.cacheKey(for: rideID, updatedAt: updatedAt, isDarkMode: isDarkMode)
        memoryCache.insert(image, forKey: key)
    }

    /// 优先从内存/磁盘读取快照；未命中时在后台并发渲染并预先完成离屏位图解压，写入缓存并清理同活动旧时间戳文件。
    func snapshot(
        for rideID: UUID,
        updatedAt: Date,
        trackRelativePath: String,
        trackStore: any TrackFileStoreProtocol,
        size: CGSize,
        scale: CGFloat,
        isDarkMode: Bool
    ) async -> UIImage? {
        let key = Self.cacheKey(for: rideID, updatedAt: updatedAt, isDarkMode: isDarkMode)

        if let cached = memoryCache.image(forKey: key) {
            memoryCache.touch(key)
            return cached
        }

        if let existingTask = inFlightTasks[key] {
            return await existingTask.value
        }

        let directoryURL = effectiveSnapshotsDirectoryURL
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            // 1. 尝试读取当前时间戳磁盘缓存并在后台完成 PNG 位图预解压，杜绝主线程提交卡顿
            if let diskImage = Self.loadFromDisk(
                rideID: rideID,
                updatedAt: updatedAt,
                isDarkMode: isDarkMode,
                scale: scale,
                in: directoryURL
            ) {
                return diskImage.preparingForDisplay() ?? diskImage
            }

            // 2. 读取本地轨迹切片
            guard let points = try? await trackStore.loadTrackPoints(relativePath: trackRelativePath) else {
                return nil
            }
            guard !Task.isCancelled else { return nil }
            let gradient = RouteColorizer.buildGradient(
                from: points,
                mode: .speed,
                maxRoutePoints: 420
            )
            guard gradient.samples.count >= 2 else {
                return nil
            }

            // 3. 后台生成底图并绘制白描边彩色渐变轨迹
            guard let rendered = await Self.renderColoredRouteSnapshot(
                gradient: gradient,
                size: size,
                scale: scale,
                isDarkMode: isDarkMode
            ) else {
                return nil
            }

            Self.saveToDisk(
                rendered,
                rideID: rideID,
                updatedAt: updatedAt,
                isDarkMode: isDarkMode,
                in: directoryURL
            )
            return rendered.preparingForDisplay() ?? rendered
        }

        inFlightTasks[key] = task
        let result = await task.value
        inFlightTasks[key] = nil

        if let result {
            let activePrefix = "\(rideID.uuidString)_u\(Self.versionTimestamp(for: updatedAt))_"
            evictStaleMemoryEntries(for: rideID, keepingPrefix: activePrefix)
            memoryCache.insert(result, forKey: key)
        }
        return result
    }

    /// 删除指定骑行活动的全部内存与磁盘快照缓存（覆盖任意历史时间戳与旧版本命名）。
    func removeSnapshots(for rideID: UUID) {
        let ridePrefix = "\(rideID.uuidString)_"

        let matchingTaskKeys = inFlightTasks.keys.filter { $0.hasPrefix(ridePrefix) }
        for taskKey in matchingTaskKeys {
            inFlightTasks[taskKey]?.cancel()
            inFlightTasks[taskKey] = nil
        }

        memoryCache.removeEntries { $0.hasPrefix(ridePrefix) }

        Self.cleanupStaleDiskSnapshots(
            for: rideID,
            keepingFilenames: [],
            in: effectiveSnapshotsDirectoryURL
        )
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
        scale: CGFloat,
        in directoryURL: URL?
    ) -> UIImage? {
        guard let fileURL = cacheFileURL(
            for: rideID,
            updatedAt: updatedAt,
            isDarkMode: isDarkMode,
            in: directoryURL
        ),
              let data = try? Data(contentsOf: fileURL),
              let image = UIImage(data: data, scale: max(1.0, scale)) else {
            return nil
        }
        return image
    }

    private nonisolated static func saveToDisk(
        _ image: UIImage,
        rideID: UUID,
        updatedAt: Date,
        isDarkMode: Bool,
        in directoryURL: URL?
    ) {
        guard let directoryURL,
              let fileURL = cacheFileURL(
                  for: rideID,
                  updatedAt: updatedAt,
                  isDarkMode: isDarkMode,
                  in: directoryURL
              ),
              let pngData = image.pngData() else {
            return
        }
        try? FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try? pngData.write(to: fileURL, options: [.atomic])

        let keepNames: Set<String> = [
            cacheFilename(for: rideID, updatedAt: updatedAt, isDarkMode: false),
            cacheFilename(for: rideID, updatedAt: updatedAt, isDarkMode: true),
        ]
        cleanupStaleDiskSnapshots(
            for: rideID,
            keepingFilenames: keepNames,
            in: directoryURL
        )
    }

    private nonisolated static func fittedRegion(for samples: [ColoredRouteSample]) -> MKCoordinateRegion? {
        var minLat = Double.infinity
        var maxLat = -Double.infinity
        var minLon = Double.infinity
        var maxLon = -Double.infinity

        for sample in samples {
            let display = ChinaCoordinateConverter.wgs84ToGcj02(
                latitude: sample.latitude,
                longitude: sample.longitude
            )
            if display.latitude.isFinite, display.longitude.isFinite {
                minLat = min(minLat, display.latitude)
                maxLat = max(maxLat, display.latitude)
                minLon = min(minLon, display.longitude)
                maxLon = max(maxLon, display.longitude)
            }
        }

        guard minLat.isFinite, maxLat.isFinite, minLon.isFinite, maxLon.isFinite else {
            return nil
        }

        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) * 0.5,
            longitude: (minLon + maxLon) * 0.5
        )
        // 四周保留约 16% 舒展留白（1 / (1 - 2 * 0.16) ≈ 1.47），让路线更饱满醒目且不贴边
        let spanMultiplier = 1.47
        let latDelta = max((maxLat - minLat) * spanMultiplier, 0.0038)
        let lonDelta = max((maxLon - minLon) * spanMultiplier, 0.0038)
        return MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
        )
    }

    private nonisolated static func renderColoredRouteSnapshot(
        gradient: ColoredRouteGradient,
        size: CGSize,
        scale: CGFloat,
        isDarkMode: Bool
    ) async -> UIImage? {
        guard let region = fittedRegion(for: gradient.samples),
              size.width > 10,
              size.height > 10 else {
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

        let snapshotter = MKMapSnapshotter(options: options)
        guard let mapSnapshot = try? await snapshotter.start() else {
            return nil
        }
        guard !Task.isCancelled else { return nil }

        let displayCoords = gradient.samples.map { ChinaCoordinateConverter.wgs84ToGcj02($0.coordinate) }
        let smoothedCoords = RouteSmoothing.smooth(displayCoords)
        let projectedPoints: [CGPoint] = smoothedCoords.map { coord in
            mapSnapshot.point(for: coord)
        }

        return drawRouteOverlay(
            baseImage: mapSnapshot.image,
            projectedPoints: projectedPoints,
            samples: gradient.samples,
            size: size,
            scale: max(1.0, scale),
            isDarkMode: isDarkMode
        )
    }

    private nonisolated static func drawRouteOverlay(
        baseImage: UIImage,
        projectedPoints: [CGPoint],
        samples: [ColoredRouteSample],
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

            // 第一遍：绘制柔和半透明细描边底座（浅色 0.72，深色 0.48）
            let casingStroke = isDarkMode
                ? UIColor(white: 0.10, alpha: 0.48)
                : UIColor.white.withAlphaComponent(0.72)
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(4.2)
            cg.setStrokeColor(casingStroke.cgColor)
            cg.beginPath()
            cg.move(to: projectedPoints[0])
            for index in 1..<projectedPoints.count {
                cg.addLine(to: projectedPoints[index])
            }
            cg.strokePath()
            cg.restoreGState()

            // 第二遍：逐段绘制速度彩色渐变丝滑细线（3.0pt）
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(3.0)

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
            cg.restoreGState()

            // 第三遍：绘制 3.5pt 鲜绿起点小圆点与迷你黑白格终点小圆标
            if let startPoint = projectedPoints.first {
                drawStartDot(in: cg, center: startPoint)
            }
            if let endPoint = projectedPoints.last {
                drawFinishBadge(in: cg, center: endPoint)
            }
        }
    }

    private nonisolated static func drawStartDot(
        in cg: CGContext,
        center: CGPoint
    ) {
        let outerRadius: CGFloat = 5.0
        let innerRadius: CGFloat = 3.5

        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 2.0,
            color: UIColor.black.withAlphaComponent(0.22).cgColor
        )
        cg.setFillColor(UIColor.white.cgColor)
        cg.fillEllipse(
            in: CGRect(
                x: center.x - outerRadius,
                y: center.y - outerRadius,
                width: outerRadius * 2,
                height: outerRadius * 2
            )
        )
        cg.restoreGState()

        cg.setFillColor(UIColor(red: 0.16, green: 0.74, blue: 0.30, alpha: 1.0).cgColor)
        cg.fillEllipse(
            in: CGRect(
                x: center.x - innerRadius,
                y: center.y - innerRadius,
                width: innerRadius * 2,
                height: innerRadius * 2
            )
        )
    }

    private nonisolated static func drawFinishBadge(
        in cg: CGContext,
        center: CGPoint
    ) {
        let outerRadius: CGFloat = 6.0
        let innerRadius: CGFloat = 4.6

        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 2.2,
            color: UIColor.black.withAlphaComponent(0.24).cgColor
        )
        cg.setFillColor(UIColor.white.cgColor)
        cg.fillEllipse(
            in: CGRect(
                x: center.x - outerRadius,
                y: center.y - outerRadius,
                width: outerRadius * 2,
                height: outerRadius * 2
            )
        )
        cg.restoreGState()

        let innerRect = CGRect(
            x: center.x - innerRadius,
            y: center.y - innerRadius,
            width: innerRadius * 2,
            height: innerRadius * 2
        )

        cg.saveGState()
        cg.addEllipse(in: innerRect)
        cg.clip()

        let grid = 4
        let cellSize = innerRect.width / CGFloat(grid)
        let darkCellColor = UIColor(white: 0.08, alpha: 1.0).cgColor
        let lightCellColor = UIColor.white.cgColor

        for row in 0..<grid {
            for col in 0..<grid {
                let isDark = (row + col).isMultiple(of: 2)
                cg.setFillColor(isDark ? darkCellColor : lightCellColor)
                let cellRect = CGRect(
                    x: innerRect.minX + CGFloat(col) * cellSize,
                    y: innerRect.minY + CGFloat(row) * cellSize,
                    width: cellSize,
                    height: cellSize
                )
                cg.fill(cellRect)
            }
        }
        cg.restoreGState()

        cg.saveGState()
        cg.setStrokeColor(UIColor.black.withAlphaComponent(0.22).cgColor)
        cg.setLineWidth(0.5)
        cg.strokeEllipse(in: innerRect.insetBy(dx: 0.25, dy: 0.25))
        cg.restoreGState()
    }
}

/// 活动动态流专用圆角路线地图组件（高度 196pt，默认圆角 14pt，支持由卡片容器接管外边距，按 `updatedAt` 自动失效刷新）。
struct RideMiniRoutePreview: View {
    let rideID: UUID
    let updatedAt: Date
    let trackRelativePath: String
    let trackPointCount: Int
    let trackStore: any TrackFileStoreProtocol
    var horizontalPadding: CGFloat = 20
    var cornerRadius: CGFloat = 14
    var height: CGFloat = 196

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    @State private var snapshotImage: UIImage?
    @State private var loadedSnapshotKey: String?
    @State private var loadState: LoadState = .idle

    private enum LoadState {
        case idle
        case loaded
        case unavailable
    }

    private var updatedAtStamp: Int64 {
        RideRouteSnapshotStore.versionTimestamp(for: updatedAt)
    }

    private var taskKey: String {
        "\(rideID.uuidString)-\(updatedAtStamp)-\(trackPointCount)-\(colorScheme == .dark ? "dark" : "light")"
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
    }

    var body: some View {
        if trackPointCount >= 2 {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let isDark = colorScheme == .dark
            let currentKey = taskKey
            let memoryCached = RideRouteSnapshotStore.shared.cachedSnapshotIfAvailable(
                for: rideID,
                updatedAt: updatedAt,
                isDarkMode: isDark
            )
            let resolvedImage: UIImage? = if loadedSnapshotKey == currentKey, let snapshotImage {
                snapshotImage
            } else {
                memoryCached
            }

            ZStack {
                VeloPalette.surface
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
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(borderColor, lineWidth: 0.5)
            }
            .contentShape(shape)
            .padding(.horizontal, horizontalPadding)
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

        let isDark = colorScheme == .dark
        if let memoryCached = RideRouteSnapshotStore.shared.cachedSnapshotIfAvailable(
            for: rideID,
            updatedAt: updatedAt,
            isDarkMode: isDark
        ) {
            if snapshotImage !== memoryCached || loadedSnapshotKey != expectedKey {
                snapshotImage = memoryCached
                loadedSnapshotKey = expectedKey
            }
            loadState = .loaded
            return
        }

        let scale = max(1.0, displayScale)
        let targetSize = CGSize(width: 360, height: 196)

        let image = await RideRouteSnapshotStore.shared.snapshot(
            for: rideID,
            updatedAt: updatedAt,
            trackRelativePath: trackRelativePath,
            trackStore: trackStore,
            size: targetSize,
            scale: scale,
            isDarkMode: isDark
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

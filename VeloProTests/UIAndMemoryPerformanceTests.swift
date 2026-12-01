//
//  UIAndMemoryPerformanceTests.swift
//  VeloProTests
//
//  覆盖 VeloPro P1 高频 UI 重绘、高德渲染与内存/电源边界治理单元测试：
//  1. CompassHeadingTracker 非观测监听通道与 Observation 隔离
//  2. RideRoutePlaybackModel 60Hz 状态隔离、坐标直通回调与启停边界
//  3. RideFinishRoutePreviewBuilder 预计算抽稀、GCJ-02 纠偏与区域拟合
//  4. RideIdleTimerPolicy / RideState.shouldDisableIdleTimer 屏幕常亮生命周期边界
//  5. RideRouteSnapshotStore 监听内存警告清空内存位图 LRU 并完整保留 crisp_v7 磁盘恢复能力
//

import CoreLocation
import Foundation
import MapKit
import Observation
import Synchronization
import Testing
import UIKit
@testable import VeloPro

private actor FailingTrackFileStoreStub: TrackFileStoreProtocol {
    enum StubError: Error {
        case shouldNotReloadTrack
    }

    nonisolated func relativePath(for rideID: UUID) -> String {
        "Tracks/\(rideID.uuidString).json"
    }

    nonisolated func resolveFileURL(relativePath: String) throws -> URL {
        throw StubError.shouldNotReloadTrack
    }

    func saveTrackPoints(_ points: [TrackPoint], for rideID: UUID) async throws -> String {
        throw StubError.shouldNotReloadTrack
    }

    func loadTrackPoints(relativePath: String) async throws -> [TrackPoint] {
        throw StubError.shouldNotReloadTrack
    }

    func deleteTrackFile(relativePath: String) async throws {}
}

@Suite("P1 高频 UI 重绘、回放隔离、屏幕常亮与快照内存告警")
struct UIAndMemoryPerformanceTests {

    @Test("RideIdleTimerPolicy 仅在活跃骑行会话态常亮，.idle 与 .finished 严格关闭常亮")
    func idleTimerPolicyAllowsActiveSessionsOnly() {
        #expect(RideState.idle.shouldDisableIdleTimer == false)
        #expect(RideState.finished.shouldDisableIdleTimer == false)
        #expect(RideState.riding.shouldDisableIdleTimer == true)
        #expect(RideState.autoPaused.shouldDisableIdleTimer == true)
        #expect(RideState.manualPaused.shouldDisableIdleTimer == true)

        #expect(RideIdleTimerPolicy.shouldDisableIdleTimer(for: .idle) == false)
        #expect(RideIdleTimerPolicy.shouldDisableIdleTimer(for: .finished) == false)
        #expect(RideIdleTimerPolicy.shouldDisableIdleTimer(for: .riding) == true)
        #expect(RideIdleTimerPolicy.shouldDisableIdleTimer(for: .autoPaused) == true)
        #expect(RideIdleTimerPolicy.shouldDisableIdleTimer(for: .manualPaused) == true)

        #expect(RideIdleTimerPolicy.shouldResetIdleTimerOnDisappear(for: .idle) == true)
        #expect(RideIdleTimerPolicy.shouldResetIdleTimerOnDisappear(for: .finished) == true)
        #expect(RideIdleTimerPolicy.shouldResetIdleTimerOnDisappear(for: .riding) == false)
        #expect(RideIdleTimerPolicy.shouldResetIdleTimerOnDisappear(for: .autoPaused) == false)
        #expect(RideIdleTimerPolicy.shouldResetIdleTimerOnDisappear(for: .manualPaused) == false)
    }

    @Test("CompassHeadingTracker 非观察监听通道直接推送航向且 latestHeadingDegrees 不触发 Observation 追踪")
    @MainActor
    func compassHeadingTrackerNonObservableListenerChannel() {
        let tracker = CompassHeadingTracker()
        var receivedHeadings: [Double?] = []

        let token = tracker.addHeadingListener { heading in
            receivedHeadings.append(heading)
        }

        // 读取 latestHeadingDegrees 不应注册 Observation 变化回调（保障高德真机分支零 body 重建）
        let didTriggerNonObservedTracking = Mutex<Bool>(false)
        withObservationTracking {
            _ = tracker.latestHeadingDegrees
        } onChange: {
            didTriggerNonObservedTracking.withLock { $0 = true }
        }

        tracker.publishHeading(128.5)
        #expect(tracker.latestHeadingDegrees == 128.5)
        #expect(receivedHeadings.count == 1)
        #expect(receivedHeadings.last == 128.5)
        #expect(didTriggerNonObservedTracking.withLock { $0 } == false)

        // 非法浮点值应安全归一化为 nil
        tracker.publishHeading(.nan)
        #expect(tracker.latestHeadingDegrees == nil)
        #expect(receivedHeadings.count == 2)
        #expect(receivedHeadings[1] == nil)

        // 卸载监听后不再接收更新
        tracker.removeHeadingListener(token)
        tracker.publishHeading(240.0)
        #expect(tracker.latestHeadingDegrees == 240.0)
        #expect(receivedHeadings.count == 2)
    }

    @Test("RideRoutePlaybackModel 隔离 60Hz 指标更新、直通坐标回调并安全启停")
    @MainActor
    func routePlaybackModelIsolates60HzUpdatesAndCleansUpOnStop() {
        let model = RideRoutePlaybackModel()
        var listenerCoords: [CLLocationCoordinate2D?] = []
        let token = model.addCoordinateListener { coord in
            listenerCoords.append(coord)
        }

        let firstCoord = CLLocationCoordinate2D(latitude: 31.5400, longitude: 120.2650)
        let firstMetrics = RoutePlaybackMetrics(distanceMeters: 1_250, speedMps: 8.5, progress: 0.25)

        // 未播放状态下 updateFrame 不应污染状态
        model.updateFrame(coordinate: firstCoord, metrics: firstMetrics)
        #expect(model.isPlaying == false)
        #expect(model.metrics == nil)
        #expect(model.coordinate == nil)
        #expect(listenerCoords.isEmpty)

        // 开启回放后：仅观测 isPlaying 的视图不应被 60Hz updateFrame 打扰
        model.start()
        #expect(model.isPlaying == true)

        let isPlayingInvalidated = Mutex<Bool>(false)
        let metricsInvalidated = Mutex<Bool>(false)
        withObservationTracking {
            _ = model.isPlaying
            _ = model.latestCoordinate
        } onChange: {
            isPlayingInvalidated.withLock { $0 = true }
        }
        withObservationTracking {
            _ = model.metrics
        } onChange: {
            metricsInvalidated.withLock { $0 = true }
        }

        model.updateFrame(coordinate: firstCoord, metrics: firstMetrics)
        #expect(isPlayingInvalidated.withLock { $0 } == false)
        #expect(metricsInvalidated.withLock { $0 } == true)
        #expect(model.metrics == firstMetrics)
        #expect(model.latestCoordinate?.latitude == firstCoord.latitude)
        #expect(listenerCoords.count == 1)
        #expect(listenerCoords.last??.longitude == firstCoord.longitude)

        // 停止回放：清空状态并通知监听器 nil
        model.stop()
        #expect(model.isPlaying == false)
        #expect(model.metrics == nil)
        #expect(model.coordinate == nil)
        #expect(model.latestCoordinate == nil)
        #expect(listenerCoords.count == 2)
        #expect(listenerCoords[1] == nil)

        // 移除监听器后不再收到回调
        model.removeCoordinateListener(token)
        model.toggle()
        #expect(model.isPlaying == true)
        model.updateFrame(coordinate: firstCoord, metrics: firstMetrics)
        #expect(listenerCoords.count == 2)
        model.stop()
        #expect(model.isPlaying == false)
    }

    @Test("RideFinishRoutePreviewBuilder 预计算抽稀上限、保留终点与 GCJ-02 纠偏并正确拟合区域")
    func finishRoutePreviewBuilderDownsamplesAndFitsRegion() {
        #expect(RideFinishRoutePreviewBuilder.buildDisplayCoordinates(from: []).isEmpty)
        #expect(RideFinishRoutePreviewBuilder.fittedRegion(for: []) == nil)

        let startDate = Date(timeIntervalSince1970: 1_764_300_000)
        let points: [TrackPoint] = (0..<5_000).map { index in
            let progress = Double(index) / 4_999.0
            return TrackPoint(
                timestamp: startDate.addingTimeInterval(Double(index)),
                latitude: 31.5400 + progress * 0.05,
                longitude: 120.2650 + progress * 0.06,
                altitude: 15,
                horizontalAccuracy: 5,
                speed: 8.0,
                distanceFromStart: Double(index) * 8.0
            )
        }

        let displayCoords = RideFinishRoutePreviewBuilder.buildDisplayCoordinates(
            from: points,
            maxRenderedPoints: 2_000
        )

        #expect(displayCoords.count >= 1_500)
        #expect(displayCoords.count <= 2_505)

        // 验证首尾端点为中国大陆 WGS-84 → GCJ-02 纠偏后的坐标
        let expectedStart = ChinaCoordinateConverter.wgs84ToGcj02(points[0].coordinate)
        let expectedEnd = ChinaCoordinateConverter.wgs84ToGcj02(points[points.count - 1].coordinate)
        #expect(abs((displayCoords.first?.latitude ?? 0) - expectedStart.latitude) < 1e-6)
        #expect(abs((displayCoords.first?.longitude ?? 0) - expectedStart.longitude) < 1e-6)
        #expect(abs((displayCoords.last?.latitude ?? 0) - expectedEnd.latitude) < 1e-6)
        #expect(abs((displayCoords.last?.longitude ?? 0) - expectedEnd.longitude) < 1e-6)

        let region = RideFinishRoutePreviewBuilder.fittedRegion(for: displayCoords)
        #expect(region != nil)
        if let region {
            #expect(region.span.latitudeDelta >= 0.004)
            #expect(region.span.longitudeDelta >= 0.004)
        }
    }

    @Test("RideRouteSnapshotStore 收到系统内存警告立即清空内存位图 LRU，同时完整保留 crisp_v7 磁盘缓存以便恢复")
    func snapshotStorePurgesMemoryOnWarningWhilePreservingDiskCache() async throws {
        let notificationCenter = NotificationCenter()
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProSnapshotMemoryWarning-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RideRouteSnapshotStore(
            notificationCenter: notificationCenter,
            snapshotsDirectory: tempDir,
            maxMemoryEntries: 3
        )

        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_764_300_500)
        let testImage = Self.makeTinyTestImage()

        // 1. 写入真实 crisp_v7 磁盘快照文件，同时注入内存缓存
        let diskURL = try #require(
            RideRouteSnapshotStore.cacheFileURL(
                for: rideID,
                updatedAt: updatedAt,
                isDarkMode: false,
                in: tempDir
            )
        )
        let pngData = try #require(testImage.pngData())
        try pngData.write(to: diskURL, options: [.atomic])

        store.storeInMemoryCache(testImage, for: rideID, updatedAt: updatedAt, isDarkMode: false)
        #expect(store.memoryCacheCount == 1)
        #expect(store.cachedSnapshotIfAvailable(for: rideID, updatedAt: updatedAt, isDarkMode: false) != nil)

        // 2. 派发系统内存警告通知：内存缓存必须同步立即清空，但磁盘 crisp_v7 文件必须完好留存
        notificationCenter.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(store.memoryCacheCount == 0)
        #expect(store.cachedSnapshotIfAvailable(for: rideID, updatedAt: updatedAt, isDarkMode: false) == nil)
        #expect(FileManager.default.fileExists(atPath: diskURL.path) == true)

        // 3. 再次请求快照：即使轨迹文件存储抛错，也应直接命中磁盘缓存无感恢复并回填内存
        let recovered = await store.snapshot(
            for: rideID,
            updatedAt: updatedAt,
            trackRelativePath: "unused.json",
            trackStore: FailingTrackFileStoreStub(),
            size: CGSize(width: 360, height: 196),
            scale: 2.0,
            isDarkMode: false
        )
        #expect(recovered != nil)
        #expect(store.memoryCacheCount == 1)
        #expect(store.cachedSnapshotIfAvailable(for: rideID, updatedAt: updatedAt, isDarkMode: false) != nil)
    }

    @Test("RideRouteSnapshotStore 内存缓存严格遵守 LRU 容量上限")
    func snapshotStoreEnforcesMemoryLRUCount() {
        let notificationCenter = NotificationCenter()
        let store = RideRouteSnapshotStore(
            notificationCenter: notificationCenter,
            snapshotsDirectory: nil,
            maxMemoryEntries: 2
        )

        let now = Date(timeIntervalSince1970: 1_764_300_800)
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let img = Self.makeTinyTestImage()

        store.storeInMemoryCache(img, for: id1, updatedAt: now, isDarkMode: false)
        store.storeInMemoryCache(img, for: id2, updatedAt: now, isDarkMode: false)
        #expect(store.memoryCacheCount == 2)

        store.storeInMemoryCache(img, for: id3, updatedAt: now, isDarkMode: false)
        #expect(store.memoryCacheCount == 2)
        #expect(store.cachedSnapshotIfAvailable(for: id1, updatedAt: now, isDarkMode: false) == nil)
        #expect(store.cachedSnapshotIfAvailable(for: id2, updatedAt: now, isDarkMode: false) != nil)
        #expect(store.cachedSnapshotIfAvailable(for: id3, updatedAt: now, isDarkMode: false) != nil)
    }

    @Test("待命定位与指南针追踪器惰性初始化底层 CLLocationManager 且无强引用环可安全释放")
    @MainActor
    func standbyAndCompassTrackersInitializeLazilyAndDeallocateCleanly() {
        weak var weakStandby: ForegroundStandbyLocationTracker?
        weak var weakCompass: CompassHeadingTracker?

        do {
            let standby = ForegroundStandbyLocationTracker()
            let compass = CompassHeadingTracker()
            weakStandby = standby
            weakCompass = compass

            // 仅构造实例时不提前分配 CLLocationManager，杜绝父视图重绘同步新建丢弃定位器
            #expect(standby.hasInitializedLocationManager == false)
            #expect(compass.hasInitializedLocationManager == false)

            standby.stop()
            compass.stop()
        }

        #expect(weakStandby == nil)
        #expect(weakCompass == nil)
    }

    @Test("RideRouteMapGeometry.clampedEdgePadding 严格将水平与垂直内边距之和夹逼在视口 75% 以内，杜绝小尺寸过渡帧负可视高度")
    func routeMapEdgePaddingClampsWithinSeventyFivePercentOfBounds() {
        // 1. 极小过渡帧（40x40），传入大底部 Sheet 遮挡（420pt）
        let tinyPadding = RideRouteMapGeometry.clampedEdgePadding(
            for: CGSize(width: 40, height: 40),
            topInset: 96,
            bottomInset: 420
        )
        #expect(tinyPadding.top + tinyPadding.bottom <= 40.0 * 0.75 + 1e-6)
        #expect(tinyPadding.left + tinyPadding.right <= 40.0 * 0.75 + 1e-6)
        #expect(tinyPadding.top >= 0 && tinyPadding.bottom >= 0)
        #expect(tinyPadding.left >= 0 && tinyPadding.right >= 0)

        // 2. 常规竖屏（390x844），顶部 90pt + 底部三段 Sheet 520pt：总垂直内边距不超 75%
        let normalPadding = RideRouteMapGeometry.clampedEdgePadding(
            for: CGSize(width: 390, height: 844),
            topInset: 90,
            bottomInset: 520
        )
        #expect(normalPadding.top + normalPadding.bottom <= 844.0 * 0.75 + 1e-6)
        #expect(normalPadding.left + normalPadding.right <= 390.0 * 0.75 + 1e-6)
        #expect(normalPadding.bottom > normalPadding.top)
    }

    @Test("RideRouteSnapshotStore 本地轨迹缺失时自动触发云端补拉并渲染缓存，消除缩略图永久灰屏")
    func snapshotStoreBackfillsMissingLocalTrackRemotelyAndCachesResult() async throws {
        let notificationCenter = NotificationCenter()
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProSnapshotBackfill-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let renderCalls = Mutex<Int>(0)
        let store = RideRouteSnapshotStore(
            notificationCenter: notificationCenter,
            snapshotsDirectory: tempDir,
            maxMemoryEntries: 8,
            routeRenderer: { _, _, _, _ in
                renderCalls.withLock { $0 += 1 }
                return Self.makeTinyTestImage()
            }
        )

        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_764_500_000)
        let remoteFetchCalls = Mutex<Int>(0)
        let samplePoints = [
            TrackPoint(timestamp: updatedAt, latitude: 31.5400, longitude: 120.2650, altitude: 12, horizontalAccuracy: 5, speed: 7.0, distanceFromStart: 0),
            TrackPoint(timestamp: updatedAt.addingTimeInterval(5), latitude: 31.5415, longitude: 120.2670, altitude: 13, horizontalAccuracy: 5, speed: 8.0, distanceFromStart: 250),
        ]

        // 本地 FailingTrackFileStoreStub 模拟重装/同步后本地轨缺失：必须通过 remoteTrackFetcher 补拉并渲染成功
        let image = await store.snapshot(
            for: rideID,
            updatedAt: updatedAt,
            trackRelativePath: "VeloPro/Tracks/\(rideID.uuidString).json",
            trackStore: FailingTrackFileStoreStub(),
            size: CGSize(width: 360, height: 196),
            scale: 2.0,
            isDarkMode: false,
            remoteTrackFetcher: {
                remoteFetchCalls.withLock { $0 += 1 }
                return samplePoints
            }
        )

        #expect(image != nil)
        #expect(remoteFetchCalls.withLock { $0 } == 1)
        #expect(renderCalls.withLock { $0 } == 1)
        #expect(store.cachedSnapshotIfAvailable(for: rideID, updatedAt: updatedAt, isDarkMode: false) != nil)

        // 纯元数据 updatedAt 递增重绑后，内存与磁盘快照直接无损延续
        let renamedAt = updatedAt.addingTimeInterval(60)
        await store.rebindSnapshotsUpdatedAt(for: rideID, from: updatedAt, to: renamedAt)
        #expect(store.cachedSnapshotIfAvailable(for: rideID, updatedAt: renamedAt, isDarkMode: false) != nil)
        let renamedDiskURL = try #require(
            RideRouteSnapshotStore.cacheFileURL(for: rideID, updatedAt: renamedAt, isDarkMode: false, in: tempDir)
        )
        #expect(FileManager.default.fileExists(atPath: renamedDiskURL.path(percentEncoded: false)) == true)
    }

    @Test("RideRouteSnapshotStore 渲染瞬时失败或滚动取消绝不写负缓存，再次滑回立即正常恢复")
    func snapshotStoreDoesNotNegativeCacheTransientFailureOrCancellation() async throws {
        let notificationCenter = NotificationCenter()
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProSnapshotRetry-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let attemptCounter = Mutex<Int>(0)
        let store = RideRouteSnapshotStore(
            notificationCenter: notificationCenter,
            snapshotsDirectory: tempDir,
            maxMemoryEntries: 8,
            routeRenderer: { _, _, _, _ in
                let attempt = attemptCounter.withLock { count -> Int in
                    count += 1
                    return count
                }
                // 首次模拟网络波动失败返回 nil，第二次恢复正常
                return attempt == 1 ? nil : Self.makeTinyTestImage()
            }
        )

        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_764_510_000)
        let samplePoints = [
            TrackPoint(timestamp: updatedAt, latitude: 31.5400, longitude: 120.2650, altitude: 12, horizontalAccuracy: 5, speed: 7.0, distanceFromStart: 0),
            TrackPoint(timestamp: updatedAt.addingTimeInterval(5), latitude: 31.5415, longitude: 120.2670, altitude: 13, horizontalAccuracy: 5, speed: 8.0, distanceFromStart: 250),
        ]

        let firstTry = await store.snapshot(
            for: rideID,
            updatedAt: updatedAt,
            trackRelativePath: "missing.json",
            trackStore: FailingTrackFileStoreStub(),
            size: CGSize(width: 360, height: 196),
            scale: 2.0,
            isDarkMode: false,
            remoteTrackFetcher: { samplePoints }
        )
        #expect(firstTry == nil)
        #expect(store.cachedSnapshotIfAvailable(for: rideID, updatedAt: updatedAt, isDarkMode: false) == nil)

        let secondTry = await store.snapshot(
            for: rideID,
            updatedAt: updatedAt,
            trackRelativePath: "missing.json",
            trackStore: FailingTrackFileStoreStub(),
            size: CGSize(width: 360, height: 196),
            scale: 2.0,
            isDarkMode: false,
            remoteTrackFetcher: { samplePoints }
        )
        #expect(secondTry != nil)
        #expect(attemptCounter.withLock { $0 } == 2)
        #expect(store.cachedSnapshotIfAvailable(for: rideID, updatedAt: updatedAt, isDarkMode: false) != nil)
    }

    private static func makeTinyTestImage() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format)
        return renderer.image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }
}

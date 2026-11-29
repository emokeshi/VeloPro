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

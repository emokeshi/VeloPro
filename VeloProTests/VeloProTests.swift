//
//  VeloProTests.swift
//  VeloProTests
//

import CoreLocation
import CoreMotion
import Foundation
import Testing
@testable import VeloPro

@Suite("定位与气压计服务契约及权限配置")
struct VeloProServiceContractTests {

    @Test("宿主应用 Info.plist 已正确配置定位、后台定位与运动传感权限文案")
    func verifiesPrivacyUsageDescriptionsAndBackgroundModes() {
        let info = Bundle.main.infoDictionary ?? [:]

        let whenInUse = info["NSLocationWhenInUseUsageDescription"] as? String
        let always = info["NSLocationAlwaysAndWhenInUseUsageDescription"] as? String
        let motion = info["NSMotionUsageDescription"] as? String
        let backgroundModes = info["UIBackgroundModes"] as? [String] ?? []

        #expect(whenInUse?.isEmpty == false)
        #expect(always?.isEmpty == false)
        #expect(motion?.isEmpty == false)
        #expect(backgroundModes.contains("location"))
    }

    @Test("气压计服务不可用或权限拒绝时返回明确错误")
    func altimeterServiceHandlesUnavailableAndDeniedStates() async {
        let unavailableService = CoreMotionAltimeterService(
            availabilityCheck: { false },
            authorizationStatusCheck: { .authorized }
        )
        #expect(!unavailableService.isRelativeAltitudeAvailable)

        await #expect(throws: AltimeterServiceError.unavailable) {
            _ = try await unavailableService.startUpdates()
        }

        let deniedService = CoreMotionAltimeterService(
            availabilityCheck: { true },
            authorizationStatusCheck: { .denied }
        )
        #expect(deniedService.isRelativeAltitudeAvailable)

        await #expect(throws: AltimeterServiceError.authorizationDenied) {
            _ = try await deniedService.startUpdates()
        }
    }

    @Test("定位与气压计服务实现遵循协议并可跨并发域安全实例化与停止")
    func servicesConformToSendableProtocolsAndStopCleanly() async {
        let locationService: any LocationTrackingServiceProtocol = CoreLocationTrackingService()
        let altimeterService: any AltimeterServiceProtocol = CoreMotionAltimeterService()

        await locationService.stopTracking()
        await altimeterService.stopUpdates()

        // 验证 Simulator 上默认不可用状态反馈准确且不会崩溃
        _ = altimeterService.isRelativeAltitudeAvailable
    }

    @Test("LiveMapCameraController 区分程序归中与用户手动拖动，且统一采用 GCJ-02 纠偏坐标")
    func mapCameraControllerPreservesFollowModeDuringProgrammaticUpdates() {
        var controller = LiveMapCameraController(programmaticSuppressionDuration: 0.75)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. 程序触发归中（如切回前台/从全屏码表返回/3D切换）后，抑制窗口内不误判为自由浏览
        controller.beginProgrammaticUpdate(at: t0)
        #expect(!controller.shouldTransitionToFree(
            currentMode: .followLocation,
            cameraFollowsUser: false,
            at: t0.addingTimeInterval(0.3)
        ))
        #expect(!controller.shouldTransitionToFree(
            currentMode: .followHeading,
            cameraFollowsUser: false,
            at: t0.addingTimeInterval(0.74)
        ))

        // 2. 超过程序抑制窗口后，若 MapKit 相机脱离跟随态则切换为自由浏览
        #expect(controller.shouldTransitionToFree(
            currentMode: .followLocation,
            cameraFollowsUser: false,
            at: t0.addingTimeInterval(0.8)
        ))

        // 3. 用户手指主动拖拽立即解除抑制并切入自由浏览
        controller.beginProgrammaticUpdate(at: t0.addingTimeInterval(2.0))
        controller.userDragBegan()
        #expect(controller.shouldTransitionToFree(
            currentMode: .followLocation,
            cameraFollowsUser: false,
            at: t0.addingTimeInterval(2.05)
        ))
        controller.userDragEnded()

        // 4. 漂移归中判定：自由浏览态绝不强行抢回视角，跟随态偏离 >= 120m 触发自动归中
        let wgs84 = CLLocationCoordinate2D(latitude: 31.558215, longitude: 120.280514)
        let gcj02 = LiveMapCameraController.displayCoordinate(fromWgs84: wgs84)
        #expect(abs(gcj02.latitude - wgs84.latitude) > 1e-4 || abs(gcj02.longitude - wgs84.longitude) > 1e-4)

        let driftedCenter = CLLocationCoordinate2D(latitude: gcj02.latitude + 0.005, longitude: gcj02.longitude)
        #expect(LiveMapCameraController.shouldForceSnapRecenter(
            trackingMode: .followLocation,
            cameraCenter: driftedCenter,
            targetDisplayCoordinate: gcj02
        ))
        #expect(!LiveMapCameraController.shouldForceSnapRecenter(
            trackingMode: .free,
            cameraCenter: driftedCenter,
            targetDisplayCoordinate: gcj02
        ))
        #expect(!LiveMapCameraController.shouldForceSnapRecenter(
            trackingMode: .followLocation,
            cameraCenter: gcj02,
            targetDisplayCoordinate: gcj02
        ))

        // 5. Strava 街道级默认缩放与航向差值判定（2D 1100m / 0.0085°，3D 900m / 52°）
        #expect(LiveMapCameraController.defaultCameraDistance(is3DEnabled: false) == 1_100)
        #expect(LiveMapCameraController.defaultCameraDistance(is3DEnabled: true) == 900)
        #expect(LiveMapCameraController.defaultCameraPitch(is3DEnabled: false) == 0)
        #expect(LiveMapCameraController.defaultCameraPitch(is3DEnabled: true) == 52)
        #expect(LiveMapCameraController.default2DLatitudinalSpanDegrees == 0.0085)
        #expect(LiveMapCameraController.resolvedFollowDistance(existingDistance: 3_200, is3DEnabled: false, useDefaultZoom: false) == 1_100)
        #expect(LiveMapCameraController.resolvedFollowDistance(existingDistance: 720, is3DEnabled: false, useDefaultZoom: true) == 1_100)
        #expect(LiveMapCameraController.resolvedFollowDistance(existingDistance: 720, is3DEnabled: false, useDefaultZoom: false) == 720)
        #expect(abs(LiveMapCameraController.headingDeltaDegrees(from: 358, to: 2) - 4.0) < 1e-6)
    }

    @Test("待命态前台实时定位配置、缓存时效与放宽后的 GPS 就绪/跟随精度阈值正确")
    func standbyLocationPolicyCoversRealtimeConfigCacheAndThresholds() {
        let policy = ForegroundStandbyLocationPolicy.foregroundRealtime
        #expect(policy.desiredAccuracy == kCLLocationAccuracyBest)
        #expect(policy.distanceFilter == kCLDistanceFilterNone)
        #expect(policy.activityType == .fitness)
        #expect(!policy.pausesLocationUpdatesAutomatically)
        #expect(!policy.allowsBackgroundLocationUpdates)
        #expect(!policy.showsBackgroundLocationIndicator)

        // 首帧系统缓存位置时效（5 分钟内且精度 > 0 有效）
        let now = Date(timeIntervalSince1970: 1_700_000_600)
        #expect(ForegroundStandbyLocationPolicy.isUsableCachedLocation(
            timestamp: now.addingTimeInterval(-120),
            horizontalAccuracy: 25.0,
            now: now
        ))
        #expect(ForegroundStandbyLocationPolicy.isUsableCachedLocation(
            timestamp: now.addingTimeInterval(-300),
            horizontalAccuracy: 35.0,
            now: now
        ))
        #expect(!ForegroundStandbyLocationPolicy.isUsableCachedLocation(
            timestamp: now.addingTimeInterval(-301),
            horizontalAccuracy: 10.0,
            now: now
        ))
        #expect(!ForegroundStandbyLocationPolicy.isUsableCachedLocation(
            timestamp: now.addingTimeInterval(-5),
            horizontalAccuracy: -1.0,
            now: now
        ))

        // 待命态 GPS 就绪门槛：(0, 35m]
        #expect(!ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: nil))
        #expect(!ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: 0.0))
        #expect(!ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: -5.0))
        #expect(ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: 12.0))
        #expect(ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: 25.0))
        #expect(ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: 35.0))
        #expect(!ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: 35.1))
        #expect(!ForegroundStandbyLocationPolicy.isStandbyGpsReady(horizontalAccuracy: 50.0))

        // 待命态地图顺滑居中跟随门槛：(0, 50m]
        #expect(!ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: nil))
        #expect(!ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: 0.0))
        #expect(ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: 25.0))
        #expect(ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: 35.0))
        #expect(ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: 50.0))
        #expect(!ForegroundStandbyLocationPolicy.canFollowStandbyLocation(horizontalAccuracy: 50.1))
    }

    @Test("高速移动（40~60 km/h）时程序相机跟随不会被误判为用户拖动而退回自由态")
    func highSpeedProgrammaticFollowDoesNotDropToFreeMode() {
        var controller = LiveMapCameraController(programmaticSuppressionDuration: 0.75)
        let t0 = Date(timeIntervalSince1970: 1_700_001_000)

        // 模拟乘车 54 km/h（约 15 m/s）连续 1Hz 程序相机归中，即使回调发生在抑制窗口外，只要 positionedByUser == false 绝不退回 .free
        controller.beginProgrammaticUpdate(at: t0)
        for step in 1...10 {
            let tick = t0.addingTimeInterval(Double(step))
            #expect(!controller.shouldTransitionToFree(
                currentMode: .followLocation,
                cameraFollowsUser: false,
                positionedByUser: false,
                at: tick
            ))
            #expect(!controller.shouldTransitionToFree(
                currentMode: .followHeading,
                cameraFollowsUser: false,
                positionedByUser: false,
                at: tick
            ))
        }

        // 高速移动每帧 15m 位移应触发实时跟随归中（阈值 2m）
        let startCoord = CLLocationCoordinate2D(latitude: 31.558215, longitude: 120.280514)
        let moved15mCoord = CLLocationCoordinate2D(latitude: 31.558350, longitude: 120.280514)
        #expect(LiveMapCameraController.shouldForceSnapRecenter(
            trackingMode: .followLocation,
            cameraCenter: startCoord,
            targetDisplayCoordinate: moved15mCoord,
            driftThresholdMeters: LiveMapCameraController.realtimeFollowThresholdMeters
        ))

        // 只有用户真正手动交互（positionedByUser == true 且超出抑制窗口，或主动拖拽）才切入 .free
        #expect(controller.shouldTransitionToFree(
            currentMode: .followLocation,
            cameraFollowsUser: false,
            positionedByUser: true,
            at: t0.addingTimeInterval(1.0)
        ))
    }

    @Test("RideSpeedDisplayMode 默认显示移动平均速度，轻点可切换为实时速度")
    func speedDisplayModeDefaultsToAverageAndTogglesToCurrent() {
        var mode = RideSpeedDisplayMode.defaultMode
        #expect(mode == .average)
        #expect(mode.label == "平均速度 (公里/小时)")

        // 停下休息时 currentSpeed == 0，默认仍展示非零移动均速
        let avgDisplay = mode.resolvedSpeedMetersPerSecond(
            averageMovingSpeed: 18.5 / 3.6,
            currentSpeed: 0.0
        )
        #expect(abs(avgDisplay * 3.6 - 18.5) < 1e-6)

        // 轻点切换为实时速度
        mode.toggle()
        #expect(mode == .current)
        #expect(mode.label == "实时速度 (公里/小时)")
        let currentDisplay = mode.resolvedSpeedMetersPerSecond(
            averageMovingSpeed: 18.5 / 3.6,
            currentSpeed: 26.2 / 3.6
        )
        #expect(abs(currentDisplay * 3.6 - 26.2) < 1e-6)

        // 再次轻点切回平均速度
        mode.toggle()
        #expect(mode == .average)
    }

    @Test("ChartScrubCalloutLayout 在图表最左端与最右端智能钳位气泡中心，绝不裁切")
    func chartScrubCalloutClampsWithinContainerEdges() {
        let containerWidth: CGFloat = 320
        let calloutWidth: CGFloat = 140
        let inset: CGFloat = 2

        // 最左端（0.0 km）：锚点在 x = 24，半宽 70 -> 必须向右钳位到 72
        let leftCenter = ChartScrubCalloutLayout.clampedCenterX(
            anchorX: 24,
            calloutWidth: calloutWidth,
            containerWidth: containerWidth,
            edgeInset: inset
        )
        #expect(abs(leftCenter - 72) < 1e-6)

        // 最右端（终点）：锚点在 x = 318，半宽 70 -> 必须向左钳位到 248
        let rightCenter = ChartScrubCalloutLayout.clampedCenterX(
            anchorX: 318,
            calloutWidth: calloutWidth,
            containerWidth: containerWidth,
            edgeInset: inset
        )
        #expect(abs(rightCenter - 248) < 1e-6)

        // 中间区域：保持原始锚点不动
        let middleCenter = ChartScrubCalloutLayout.clampedCenterX(
            anchorX: 165,
            calloutWidth: calloutWidth,
            containerWidth: containerWidth,
            edgeInset: inset
        )
        #expect(abs(middleCenter - 165) < 1e-6)

        // 极窄容器：气泡宽于可用宽度时居中
        let narrowCenter = ChartScrubCalloutLayout.clampedCenterX(
            anchorX: 10,
            calloutWidth: 200,
            containerWidth: 160,
            edgeInset: 4
        )
        #expect(abs(narrowCenter - 80) < 1e-6)
    }

    @Test("RideRouteSnapshotStore 按 updatedAt 整秒时间戳生成缓存键并自动清理同 rideID 旧磁盘快照")
    func routeSnapshotStoreKeysByUpdatedAtAndCleansStaleDiskFiles() throws {
        let rideID = UUID()
        let otherRideID = UUID()
        let oldDate = Date(timeIntervalSince1970: 1_764_300_000.2)
        let newDate = Date(timeIntervalSince1970: 1_764_300_125.9)

        let oldLightName = RideRouteSnapshotStore.cacheFilename(for: rideID, updatedAt: oldDate, isDarkMode: false)
        let newLightName = RideRouteSnapshotStore.cacheFilename(for: rideID, updatedAt: newDate, isDarkMode: false)
        let newDarkName = RideRouteSnapshotStore.cacheFilename(for: rideID, updatedAt: newDate, isDarkMode: true)
        let otherLightName = RideRouteSnapshotStore.cacheFilename(for: otherRideID, updatedAt: oldDate, isDarkMode: false)
        let legacyName = "\(rideID.uuidString)_crisp_v7.png"

        #expect(oldLightName != newLightName)
        #expect(RideRouteSnapshotStore.cacheKey(for: rideID, updatedAt: oldDate, isDarkMode: false)
            != RideRouteSnapshotStore.cacheKey(for: rideID, updatedAt: newDate, isDarkMode: false))
        #expect(RideRouteSnapshotStore.versionTimestamp(for: newDate) == 1_764_300_125)

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProSnapshotTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let allFiles = [oldLightName, newLightName, newDarkName, otherLightName, legacyName]
        for filename in allFiles {
            try Data([0x89, 0x50]).write(to: tempDir.appending(path: filename))
        }

        RideRouteSnapshotStore.cleanupStaleDiskSnapshots(
            for: rideID,
            keepingFilenames: [newLightName, newDarkName],
            in: tempDir
        )

        let remaining = Set(
            try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        )
        #expect(!remaining.contains(oldLightName))
        #expect(!remaining.contains(legacyName))
        #expect(remaining.contains(newLightName))
        #expect(remaining.contains(newDarkName))
        #expect(remaining.contains(otherLightName))
    }
}

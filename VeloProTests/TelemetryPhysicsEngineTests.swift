//
//  TelemetryPhysicsEngineTests.swift
//  VeloProTests
//
//  核心遥测与物理引擎测试套件：
//  - 定位过滤、1D 卡尔曼速度、起步破冰、红灯归零、3 秒峰值极速与重锚定
//  - 气压计校准、1.8m 滞回爬升、30m 滑动坡度、暂停重置与海拔去毛刺
//  - 自动启停滞回防抖、停车锚点位移守卫与踏频辅助唤醒
//  - Martin (1998) 物理功率模型、Coggan 30s NP、3s 峰值功率与 0 RPM 滑行门控
//

import CoreLocation
import CoreMotion
import Foundation
import Testing
@testable import VeloPro

@Suite("遥测滤波与物理功率引擎")
struct TelemetryPhysicsEngineTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let baseLatitude = 31.2304
    private let baseLongitude = 121.4737

    private func makeNorthSample(
        offsetSeconds: TimeInterval,
        northMeters: Double,
        horizontalAccuracy: Double = 5.0,
        verticalAccuracy: Double = 6.0,
        gpsAltitude: Double = 20.0,
        dopplerSpeed: Double = 5.0,
        speedAccuracy: Double = -1
    ) -> LocationTelemetrySample {
        TestSupport.makeNorthLocation(
            at: baseDate.addingTimeInterval(offsetSeconds),
            northMeters: northMeters,
            baseLatitude: baseLatitude,
            baseLongitude: baseLongitude,
            gpsAltitude: gpsAltitude,
            horizontalAccuracy: horizontalAccuracy,
            verticalAccuracy: verticalAccuracy,
            dopplerSpeed: dopplerSpeed,
            speedAccuracy: speedAccuracy
        )
    }

    private func makeAltimeter(
        offsetSeconds: TimeInterval,
        relativeAltitude: Double,
        pressureKPa: Double = 101.3
    ) -> AltimeterSample {
        AltimeterSample(
            timestamp: baseDate.addingTimeInterval(offsetSeconds),
            relativeAltitude: relativeAltitude,
            pressureKPa: pressureKPa
        )
    }

    private func coord(northMeters: Double) -> GeoCoordinate {
        GeoCoordinate(latitude: baseLatitude + northMeters / 110_874.0, longitude: baseLongitude)
    }

    // MARK: - 定位滤波、卡尔曼速度、起步破冰与红灯归零

    @Test("定位前置过滤拦截过期点、低水平精度点与非单调时间戳")
    func rejectsStalePoorAccuracyAndNonMonotonicLocations() {
        var processor = LocationTelemetryProcessor()

        let fresh = makeNorthSample(offsetSeconds: 0, northMeters: 0)
        #expect(processor.process(fresh, receivedAt: fresh.timestamp.addingTimeInterval(1.5)).accepted)

        let stale = makeNorthSample(offsetSeconds: 1, northMeters: 5)
        let staleResult = processor.process(stale, receivedAt: stale.timestamp.addingTimeInterval(5.5))
        #expect(!staleResult.accepted && staleResult.rejectionReason == .staleTimestamp)

        let negAcc = processor.process(makeNorthSample(offsetSeconds: 2, northMeters: 5, horizontalAccuracy: -1))
        #expect(!negAcc.accepted && negAcc.rejectionReason == .poorHorizontalAccuracy)

        let poorAcc = processor.process(makeNorthSample(offsetSeconds: 3, northMeters: 10, horizontalAccuracy: 20.1))
        #expect(!poorAcc.accepted && poorAcc.rejectionReason == .poorHorizontalAccuracy)
        #expect(processor.process(makeNorthSample(offsetSeconds: 4, northMeters: 10, horizontalAccuracy: 20.0)).accepted)

        let dup = processor.process(makeNorthSample(offsetSeconds: 4, northMeters: 18))
        #expect(!dup.accepted && dup.rejectionReason == .nonMonotonicTimestamp)
        let outOfOrder = processor.process(makeNorthSample(offsetSeconds: 3, northMeters: 18))
        #expect(!outOfOrder.accepted && outOfOrder.rejectionReason == .nonMonotonicTimestamp)
    }

    @Test("过滤超速与坐标跳变漂移点并支持连续自洽新位置重锚定且不计瞬移里程")
    func filtersSpeedSpikeDriftAndRecoversFromPermanentRelocation() {
        var processor = LocationTelemetryProcessor()
        let p0 = makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 8.0)
        let p1 = makeNorthSample(offsetSeconds: 1, northMeters: 8, dopplerSpeed: 8.0)
        let p2 = makeNorthSample(offsetSeconds: 2, northMeters: 16, dopplerSpeed: 8.0)
        #expect(processor.process(p0).accepted)
        #expect(processor.process(p1).accepted)
        #expect(processor.process(p2).accepted)
        let distanceBeforeDrift = processor.totalDistance

        // 超速多普勒、瞬移漂移与位置/多普勒矛盾点均被拦截
        for bad in [
            makeNorthSample(offsetSeconds: 3, northMeters: 24, dopplerSpeed: 38.0),
            makeNorthSample(offsetSeconds: 3, northMeters: 76, dopplerSpeed: 8.0),
            makeNorthSample(offsetSeconds: 3, northMeters: 44, dopplerSpeed: 4.0)
        ] {
            let res = processor.process(bad)
            #expect(!res.accepted && res.rejectionReason == .speedJumpExceeded)
            #expect(processor.totalDistance == distanceBeforeDrift)
        }

        let p4 = makeNorthSample(offsetSeconds: 4, northMeters: 32, dopplerSpeed: 8.0)
        let p4Res = processor.process(p4)
        #expect(p4Res.accepted)
        #expect(abs(p4Res.totalDistance - LocationTelemetryProcessor.horizontalDistance(from: p0, to: p4)) < 0.5)

        // 出隧道 500m 外连续 3 个自洽点触发重锚定且不计瞬移里程
        var tunnelProc = LocationTelemetryProcessor()
        #expect(tunnelProc.process(makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 5.0)).accepted)
        let r1 = makeNorthSample(offsetSeconds: 1, northMeters: 500, dopplerSpeed: 6.0)
        let r2 = makeNorthSample(offsetSeconds: 2, northMeters: 506, dopplerSpeed: 6.0)
        let r3 = makeNorthSample(offsetSeconds: 3, northMeters: 512, dopplerSpeed: 6.0)
        let r4 = makeNorthSample(offsetSeconds: 4, northMeters: 518, dopplerSpeed: 6.0)
        #expect(!tunnelProc.process(r1).accepted)
        #expect(!tunnelProc.process(r2).accepted)
        let res3 = tunnelProc.process(r3)
        #expect(res3.accepted && res3.totalDistance == 0)
        let res4 = tunnelProc.process(r4)
        #expect(res4.accepted)
        #expect(abs(res4.totalDistance - LocationTelemetryProcessor.horizontalDistance(from: r3, to: r4)) < 0.2)

        // 纯 Swift WGS-84 Vincenty 大地线测距与 CoreLocation CLLocation.distance 毫米~厘米级等价校验
        let geoPairs: [(Double, Double, Double, Double)] = [
            (31.2304, 121.4737, 31.2304, 121.4737),       // 同点 0 m
            (31.2304, 121.4737, 31.2305, 121.4738),       // ~14 m 短步距
            (31.2304, 121.4737, 31.2400, 121.4850),       // ~1.5 km 中距
            (31.5400, 120.2650, 31.9900, 120.7850),       // ~70 km 长距
            (-0.0500, 179.9500, 0.0500, -179.9500),       // 跨赤道与 180° 经线
        ]
        for (lat1, lon1, lat2, lon2) in geoPairs {
            let pureDist = LocationTelemetryProcessor.horizontalDistanceMeters(
                fromLatitude: lat1,
                longitude: lon1,
                toLatitude: lat2,
                longitude: lon2
            )
            let clDist = CLLocation(latitude: lat1, longitude: lon1)
                .distance(from: CLLocation(latitude: lat2, longitude: lon2))
            let tolerance = max(0.01, clDist * 0.0001)
            #expect(abs(pureDist - clDist) < tolerance)
        }
    }

    @Test("自适应 1D 卡尔曼滤波与多普勒兜底平滑加减速，并由 3 秒峰值追踪器屏蔽单秒尖峰")
    func kalmanSmoothingDerivedSpeedFallbackAndSustainedPeakSpeed() {
        var processor = LocationTelemetryProcessor()
        processor.restoreBreakoutState(hasBrokenOut: true)
        #expect(processor.process(makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 0)).smoothedSpeed == 0)

        var speeds: [Double] = []
        for sec in 1...8 {
            let res = processor.process(makeNorthSample(offsetSeconds: Double(sec), northMeters: Double(sec) * 10.0, dopplerSpeed: 10.0))
            #expect(res.accepted)
            speeds.append(res.smoothedSpeed)
        }
        #expect(speeds[0] > 2.5 && speeds[0] < 4.5)
        #expect(speeds[0] < speeds[1] && speeds[1] < speeds[2])
        #expect(speeds[7] > 9.0 && speeds[7] <= 10.0)

        var stoppedSpeed = speeds[7]
        for sec in 9...25 {
            stoppedSpeed = processor.process(makeNorthSample(offsetSeconds: Double(sec), northMeters: 80.0, dopplerSpeed: 0.0)).smoothedSpeed
        }
        #expect(stoppedSpeed == 0)

        // dopplerSpeed < 0 时使用位移差分推导速度
        var fallback = LocationTelemetryProcessor()
        fallback.restoreBreakoutState(hasBrokenOut: true)
        #expect(fallback.process(makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: -1)).accepted)
        let r1 = fallback.process(makeNorthSample(offsetSeconds: 1, northMeters: 6, dopplerSpeed: -1))
        let r2 = fallback.process(makeNorthSample(offsetSeconds: 2, northMeters: 12, dopplerSpeed: -1))
        #expect(r1.smoothedSpeed > 1.5 && r1.smoothedSpeed < 3.0 && r2.smoothedSpeed > r1.smoothedSpeed)

        // 自适应卡尔曼：高精度快速响应急刹，低精度强力抑抖
        var highAcc = AdaptiveSpeedKalmanFilter()
        highAcc.reset(initialSpeed: 10.0)
        #expect(highAcc.update(measurement: 2.0, speedAccuracy: 0.2, dt: 1.0) < 2.5)
        var lowAcc = AdaptiveSpeedKalmanFilter()
        lowAcc.reset(initialSpeed: 10.0)
        #expect(lowAcc.update(measurement: 18.0, speedAccuracy: 4.0, dt: 1.0) < 12.0)

        // 3 秒持续峰值极速：屏蔽单秒 22 m/s 尖峰，捕获 4 秒 16 m/s 冲刺
        var tracker = PeakSpeedTracker(windowDuration: 3.0)
        #expect(tracker.record(speed: 8.0, at: baseDate.addingTimeInterval(0)) == 0)
        #expect(tracker.record(speed: 8.0, at: baseDate.addingTimeInterval(1)) == 0)
        #expect(tracker.record(speed: 8.0, at: baseDate.addingTimeInterval(2)) == 8.0)
        #expect(tracker.record(speed: 22.0, at: baseDate.addingTimeInterval(3)) < 12.0)
        for sec in 10...13 {
            tracker.record(speed: 16.0, at: baseDate.addingTimeInterval(Double(sec)))
        }
        #expect(abs(tracker.peakSpeed - 16.0) < 1e-6)
    }

    @Test("起步防虚速拦截系统缓存旧定位与原地 ±5m 抖动，真实起步 2~3 秒破冰并支持踏频加速破冰与红灯死区归零")
    func launchBreakoutStationaryLockCadenceAssistAndRedLightFreeze() {
        var processor = LocationTelemetryProcessor()
        processor.reset(minimumTimestamp: baseDate)

        // 1. 拦截早于开骑时刻的系统缓存旧定位
        let staleCached = makeNorthSample(offsetSeconds: -2.0, northMeters: 0, dopplerSpeed: 3.5)
        #expect(!CoreLocationTrackingService.isFreshForSession(staleCached, sessionStartDate: baseDate))
        let staleRes = processor.process(staleCached, receivedAt: baseDate)
        #expect(!staleRes.accepted && staleRes.rejectionReason == .staleTimestamp && processor.startAnchorSample == nil)
        #expect(CoreLocationTrackingService.isFreshForSession(makeNorthSample(offsetSeconds: -0.3, northMeters: 0, dopplerSpeed: 2.2), sessionStartDate: baseDate))
        #expect(!CoreLocationTrackingService.isFreshForSession(makeNorthSample(offsetSeconds: -1.0, northMeters: 0, dopplerSpeed: 2.2), sessionStartDate: baseDate))

        // 2. 首包带 2.2 m/s 噪声与后续原地 ±5m 抖动（含单点 8.5m 漂移回弹）全程锁定速度/里程/极速为 0
        let first = makeNorthSample(offsetSeconds: 0, northMeters: 0, horizontalAccuracy: 6.5, dopplerSpeed: 2.2)
        let firstRes = processor.process(first, receivedAt: baseDate)
        #expect(firstRes.accepted && firstRes.smoothedSpeed == 0 && firstRes.totalDistance == 0 && !processor.hasBrokenOutFromStart)

        let drifts: [(TimeInterval, Double, Double)] = [
            (1, 3.8, 2.4), (2, -4.6, 2.1), (3, 4.9, 1.8), (4, -3.5, 2.8),
            (5, 4.7, 1.6), (6, 8.5, 2.5), (7, 2.0, 1.9)
        ]
        for (sec, meters, doppler) in drifts {
            let res = processor.process(
                makeNorthSample(offsetSeconds: sec, northMeters: meters, horizontalAccuracy: 7.0, dopplerSpeed: doppler),
                receivedAt: baseDate.addingTimeInterval(sec)
            )
            #expect(res.accepted && res.smoothedSpeed == 0 && res.totalDistance == 0 && !res.isMoving && processor.maxSpeed == 0)
        }

        // 3. 真实 5 m/s 起步 2 秒流畅破冰并无损补齐起步 10m 里程
        var launchProc = LocationTelemetryProcessor()
        launchProc.reset(minimumTimestamp: baseDate)
        #expect(launchProc.process(makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 5.0), receivedAt: baseDate).smoothedSpeed == 0)
        #expect(!launchProc.hasBrokenOutFromStart)
        _ = launchProc.process(makeNorthSample(offsetSeconds: 1, northMeters: 5.0, dopplerSpeed: 5.0), receivedAt: baseDate.addingTimeInterval(1))
        #expect(!launchProc.hasBrokenOutFromStart)
        let r2 = launchProc.process(makeNorthSample(offsetSeconds: 2, northMeters: 10.0, dopplerSpeed: 5.0), receivedAt: baseDate.addingTimeInterval(2))
        #expect(r2.accepted && launchProc.hasBrokenOutFromStart && r2.isMoving)
        #expect(abs(r2.smoothedSpeed - 5.0) < 0.3 && abs(r2.totalDistance - 10.0) < 0.3)

        // 4. 红灯停稳（< 0.5 m/s）冻结里程累加并干净归零，屏蔽低速漂移与单拍低精度噪声
        let distanceBeforeStop = launchProc.totalDistance
        var finalStopSpeed = r2.smoothedSpeed
        for sec in 3...11 {
            let stopRes = launchProc.process(
                makeNorthSample(offsetSeconds: Double(sec), northMeters: 10.0 + Double(sec - 2) * 0.4, dopplerSpeed: sec % 2 == 0 ? 0.3 : 0.0),
                receivedAt: baseDate.addingTimeInterval(Double(sec))
            )
            finalStopSpeed = stopRes.smoothedSpeed
            if !stopRes.isMoving && stopRes.smoothedSpeed < launchProc.configuration.stationarySpeedThreshold {
                #expect(stopRes.smoothedSpeed == 0)
            }
        }
        #expect(finalStopSpeed == 0)
        let noisyBlip = makeNorthSample(offsetSeconds: 12, northMeters: 18.0, horizontalAccuracy: 6.0, dopplerSpeed: 0.6, speedAccuracy: 4.0)
        let blipRes = launchProc.process(noisyBlip, receivedAt: baseDate.addingTimeInterval(12))
        #expect(blipRes.accepted && !blipRes.isMoving && blipRes.smoothedSpeed == 0 && blipRes.distanceDelta == 0)
        #expect(blipRes.totalDistance <= distanceBeforeStop + 1.0)

        // 5. 踏频加速破冰：原地空转不破冰，>= 25 RPM + 5.5m 位移立即破冰
        var cadenceProc = LocationTelemetryProcessor()
        cadenceProc.reset(minimumTimestamp: baseDate)
        _ = cadenceProc.process(makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 1.5), cadenceRPM: 75)
        let idleSpin = cadenceProc.process(makeNorthSample(offsetSeconds: 1, northMeters: 1.5, dopplerSpeed: 1.5), cadenceRPM: 75)
        #expect(!cadenceProc.hasBrokenOutFromStart && idleSpin.smoothedSpeed == 0)
        let pedalLaunch = cadenceProc.process(makeNorthSample(offsetSeconds: 2, northMeters: 5.5, dopplerSpeed: 4.0), cadenceRPM: 78)
        #expect(cadenceProc.hasBrokenOutFromStart && pedalLaunch.isMoving && pedalLaunch.smoothedSpeed >= 3.5)
        #expect(abs(pedalLaunch.totalDistance - 5.5) < 0.3)
    }

    @Test("暂停恢复 reanchor 保留既有里程且屏蔽暂停期步行位移，CoreLocationDriver 后台回调安全派发 MainActor")
    @MainActor
    func reanchorOnPauseResumeAndOffMainThreadCoreLocationDriver() async {
        var processor = LocationTelemetryProcessor()
        for sec in 0...4 {
            _ = processor.process(makeNorthSample(offsetSeconds: Double(sec), northMeters: Double(sec) * 7.0, dopplerSpeed: 7.0))
        }
        let distanceBeforePause = processor.totalDistance
        let peakBeforePause = processor.maxSpeed
        #expect(distanceBeforePause > 26.0 && peakBeforePause > 6.5)

        processor.reanchor(at: makeNorthSample(offsetSeconds: 180, northMeters: 108.0, dopplerSpeed: 6.0), initialSpeed: 6.0)
        #expect(processor.totalDistance == distanceBeforePause && processor.maxSpeed == peakBeforePause)

        let afterResume = processor.process(makeNorthSample(offsetSeconds: 181, northMeters: 114.0, dopplerSpeed: 6.0))
        #expect(afterResume.accepted && abs(afterResume.distanceDelta - 6.0) < 0.3)
        #expect(abs(afterResume.totalDistance - (distanceBeforePause + 6.0)) < 0.3)

        let distanceBeforeManual = processor.totalDistance
        processor.reanchor(at: nil, initialSpeed: 0)
        let manualFirst = processor.process(makeNorthSample(offsetSeconds: 400, northMeters: 420.0, dopplerSpeed: 5.0))
        #expect(manualFirst.accepted && manualFirst.distanceDelta == 0 && manualFirst.totalDistance == distanceBeforeManual)

        // CoreLocationDriver 后台线程回调安全异步派发至 MainActor
        let driver = CoreLocationDriver()
        let dummyManager = CLLocationManager()
        let sampleLocation = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: baseLatitude, longitude: baseLongitude),
            altitude: 15.0,
            horizontalAccuracy: 5.0,
            verticalAccuracy: 6.0,
            course: 0,
            speed: 7.5,
            timestamp: Date()
        )
        await Task.detached(priority: .userInitiated) {
            driver.locationManagerDidChangeAuthorization(dummyManager)
            driver.locationManager(dummyManager, didUpdateLocations: [sampleLocation])
            driver.locationManager(dummyManager, didFailWithError: CLError(.locationUnknown))
        }.value
        await Task.yield()
        driver.stopTracking()
        #expect(CoreLocationTrackingService.isValidRawSample(
            LocationTelemetrySample(
                timestamp: sampleLocation.timestamp,
                latitude: sampleLocation.coordinate.latitude,
                longitude: sampleLocation.coordinate.longitude,
                gpsAltitude: sampleLocation.altitude,
                horizontalAccuracy: sampleLocation.horizontalAccuracy,
                verticalAccuracy: sampleLocation.verticalAccuracy,
                dopplerSpeed: sampleLocation.speed
            )
        ))
    }

    @Test("B1: CoreLocation 动态精度在前台骑行与后台/暂停间无损切换、幂等防重复赋值且退追踪对称清理观察者")
    @MainActor
    func dynamicCoreLocationAccuracyTransitionsIdempotencyAndObserverCleanup() {
        #expect(ActiveLocationAccuracyMode.resolve(isForeground: true, isPaused: false).desiredAccuracy == kCLLocationAccuracyBestForNavigation)
        #expect(ActiveLocationAccuracyMode.resolve(isForeground: false, isPaused: false).desiredAccuracy == kCLLocationAccuracyBest)
        #expect(ActiveLocationAccuracyMode.resolve(isForeground: true, isPaused: true).desiredAccuracy == kCLLocationAccuracyBest)
        #expect(ActiveLocationAccuracyMode.resolve(isForeground: false, isPaused: true).desiredAccuracy == kCLLocationAccuracyBest)

        let driver = CoreLocationDriver(initialIsForeground: true)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBest)
        #expect(driver.activeLifecycleObserverCountForTesting == 0)

        // 1. 进入前台活跃骑行 -> 升至 BestForNavigation 并挂载前后台观察者
        driver.beginTrackingAccuracySessionForTesting(isForeground: true, isPaused: false)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBestForNavigation)
        #expect(driver.activeLifecycleObserverCountForTesting == 2)
        let countAfterStart = driver.accuracyAssignmentCount

        // 幂等校验：重复切前台不产生多余 desiredAccuracy 赋值
        driver.setApplicationInForeground(true)
        #expect(driver.accuracyAssignmentCount == countAfterStart)

        // 2. 锁屏/退后台 -> 降级 kCLLocationAccuracyBest，重复通知幂等
        driver.setApplicationInForeground(false)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBest)
        let countAfterBg = driver.accuracyAssignmentCount
        #expect(countAfterBg == countAfterStart + 1)
        driver.setApplicationInForeground(false)
        #expect(driver.accuracyAssignmentCount == countAfterBg)

        // 3. 后台期间暂停再恢复仍保持 Best，回前台后才恢复 BestForNavigation
        driver.setTrackingPaused(true)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBest)
        #expect(driver.accuracyAssignmentCount == countAfterBg)
        driver.setTrackingPaused(false)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBest)
        driver.setApplicationInForeground(true)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBestForNavigation)

        // 4. 前台暂停 -> 降级 Best；恢复 -> 升回 BestForNavigation
        driver.setTrackingPaused(true)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBest)
        driver.setTrackingPaused(false)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBestForNavigation)

        // 5. 停止追踪对称移除观察者并回到待命精度
        driver.endTrackingAccuracySessionForTesting()
        #expect(driver.activeLifecycleObserverCountForTesting == 0)
        #expect(driver.currentDesiredAccuracy == kCLLocationAccuracyBest)
    }

    // MARK: - 气压计、1.8m 滞回爬升与 30m 滑动坡度

    @Test("气压计首次高置信度 GPS 校准、乱序到达、长途防漂移与无气压计降级滤波")
    func barometerCalibrationDriftCorrectionAndGPSFallback() async {
        // 1. 仅首个高置信度 GPS 锁存基准，且支持气压先到 GPS 后到
        var processor = AltitudeGradeProcessor(supportsBarometer: true)
        processor.processLocationSample(makeNorthSample(offsetSeconds: 0, northMeters: 0, verticalAccuracy: -1, gpsAltitude: 200), totalDistance: 0)
        processor.processLocationSample(makeNorthSample(offsetSeconds: 1, northMeters: 5, verticalAccuracy: 16, gpsAltitude: 180), totalDistance: 5)
        #expect(!processor.hasCalibratedBaseAltitude)

        processor.processLocationSample(makeNorthSample(offsetSeconds: 2, northMeters: 10, verticalAccuracy: 12, gpsAltitude: 52.5), totalDistance: 10)
        #expect(processor.hasCalibratedBaseAltitude && processor.calibratedBaseAltitude == 52.5)
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 3, relativeAltitude: 0.0))
        processor.processLocationSample(makeNorthSample(offsetSeconds: 4, northMeters: 20, verticalAccuracy: 4, gpsAltitude: 99.0), totalDistance: 20)
        processor.processAltimeterSample(makeAltimeter(offsetSeconds: 5, relativeAltitude: 4.5))
        #expect(processor.calibratedBaseAltitude == 52.5 && abs(processor.currentAltitude - 57.0) < 1e-6)

        var baroFirst = AltitudeGradeProcessor(supportsBarometer: true)
        baroFirst.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0.0))
        baroFirst.processAltimeterSample(makeAltimeter(offsetSeconds: 1, relativeAltitude: 2.5))
        baroFirst.processLocationSample(makeNorthSample(offsetSeconds: 2, northMeters: 20, verticalAccuracy: 8, gpsAltitude: 102.5), totalDistance: 20)
        baroFirst.processAltimeterSample(makeAltimeter(offsetSeconds: 3, relativeAltitude: 6.0))
        #expect(abs(baroFirst.currentAltitude - 106.0) < 1e-6 && abs(baroFirst.totalElevationGain - 6.0) < 1e-6)

        // 2. 长途慢速互补防漂移，绝不引入虚假爬升与坡度
        var driftProc = AltitudeGradeProcessor(supportsBarometer: true)
        driftProc.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0.0))
        driftProc.processLocationSample(makeNorthSample(offsetSeconds: 0, northMeters: 0, verticalAccuracy: 6, gpsAltitude: 100.0, dopplerSpeed: 8.0), totalDistance: 0, smoothedSpeed: 8.0)
        for sec in 1...120 {
            driftProc.processAltimeterSample(makeAltimeter(offsetSeconds: Double(sec), relativeAltitude: 0.0))
            driftProc.processLocationSample(makeNorthSample(offsetSeconds: Double(sec), northMeters: Double(sec) * 8.0, verticalAccuracy: 5, gpsAltitude: 115.0, dopplerSpeed: 8.0), totalDistance: Double(sec) * 8.0, smoothedSpeed: 8.0)
        }
        #expect((driftProc.calibratedBaseAltitude ?? 0) > 110.0 && driftProc.totalElevationGain == 0 && driftProc.currentGrade == 0)

        // 3. 无气压计优雅降级 GPS 滤波
        var gpsOnly = AltitudeGradeProcessor(supportsBarometer: false)
        gpsOnly.processLocationSample(makeNorthSample(offsetSeconds: 0, northMeters: 0, verticalAccuracy: -1, gpsAltitude: 999), totalDistance: 0)
        #expect(gpsOnly.currentAltitude == 0)
        var filtered: [Double] = []
        for (idx, alt) in [50.0, 56.0, 48.0, 52.0, 50.0].enumerated() {
            filtered.append(gpsOnly.processLocationSample(makeNorthSample(offsetSeconds: Double(idx + 1), northMeters: Double(idx) * 5.0, verticalAccuracy: 10, gpsAltitude: alt), totalDistance: Double(idx) * 5.0).currentAltitude)
        }
        #expect(filtered[1] > 50.0 && filtered[1] < 53.0)

        // 4. CoreMotionAltimeterService 不可用与权限拒绝返回明确错误
        let unavailable = CoreMotionAltimeterService(availabilityCheck: { false }, authorizationStatusCheck: { .authorized })
        #expect(!unavailable.isRelativeAltitudeAvailable)
        await #expect(throws: AltimeterServiceError.unavailable) { _ = try await unavailable.startUpdates() }

        let denied = CoreMotionAltimeterService(availabilityCheck: { true }, authorizationStatusCheck: { .denied })
        await #expect(throws: AltimeterServiceError.authorizationDenied) { _ = try await denied.startUpdates() }
    }

    @Test("1.8m 抗风噪滞回爬升、30m 滑动窗口坡度、暂停重置与单点极端海拔毛刺过滤")
    func hysteresisClimbSlidingWindowGradePauseResetAndDespike() {
        // 1. 1.8m 滞回抗风噪
        var hyst = AltitudeGradeProcessor(supportsBarometer: true, configuration: AltitudeGradeConfiguration(elevationHysteresisMeters: 1.8))
        hyst.processLocationSample(makeNorthSample(offsetSeconds: 0, northMeters: 0, verticalAccuracy: 5, gpsAltitude: 10.0), totalDistance: 0)
        for (idx, rel) in [0.0, 1.2, -0.9, 1.5, -1.4, 0.8, -0.7, 1.4, 0.0].enumerated() {
            hyst.processAltimeterSample(makeAltimeter(offsetSeconds: Double(idx), relativeAltitude: rel))
        }
        #expect(hyst.totalElevationGain == 0 && hyst.totalElevationLoss == 0)
        for (idx, rel) in [1.0, 2.5, 1.8, 4.0, 3.0, 6.5, 5.4, 8.2, 7.3, 10.0].enumerated() {
            hyst.processAltimeterSample(makeAltimeter(offsetSeconds: Double(20 + idx), relativeAltitude: rel))
        }
        #expect(abs(hyst.totalElevationGain - 10.0) < 1e-6 && hyst.totalElevationLoss == 0)
        for (idx, rel) in [9.2, 8.0, 6.8, 5.0, 6.2, 5.0].enumerated() {
            hyst.processAltimeterSample(makeAltimeter(offsetSeconds: Double(40 + idx), relativeAltitude: rel))
        }
        #expect(abs(hyst.totalElevationGain - 10.0) < 1e-6 && abs(hyst.totalElevationLoss - 5.0) < 1e-6)

        // 2. 30m 滑动坡度、低速/短距归零与 ±30% 限幅
        var gradeProc = AltitudeGradeProcessor(supportsBarometer: true)
        let profile: [(Double, Double)] = [(0, 0), (5, 0), (10, 0), (15, 0), (20, 0), (25, 0.5), (30, 1.0), (35, 1.5), (40, 2.0), (45, 2.5), (50, 3.0)]
        var gradeAt35 = 0.0
        var gradeAt50 = 0.0
        for (idx, point) in profile.enumerated() {
            gradeProc.processAltimeterSample(makeAltimeter(offsetSeconds: Double(idx), relativeAltitude: point.1))
            let snap = gradeProc.processLocationSample(makeNorthSample(offsetSeconds: Double(idx), northMeters: point.0, verticalAccuracy: 5, gpsAltitude: 100 + point.1), totalDistance: point.0, smoothedSpeed: 5.0)
            if point.0 == 35 { gradeAt35 = snap.currentGrade }
            if point.0 == 50 { gradeAt50 = snap.currentGrade }
        }
        #expect(abs(gradeAt35 - 5.0) < 0.05 && abs(gradeAt50 - 10.0) < 0.05)
        let lowSpeed = gradeProc.processLocationSample(makeNorthSample(offsetSeconds: 12, northMeters: 52, verticalAccuracy: 5, gpsAltitude: 103.5, dopplerSpeed: 0.5), totalDistance: 52, smoothedSpeed: 0.5)
        #expect(lowSpeed.currentGrade == 0)

        var steepUp = AltitudeGradeProcessor(supportsBarometer: true)
        steepUp.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0))
        steepUp.processLocationSample(makeNorthSample(offsetSeconds: 0, northMeters: 0, verticalAccuracy: 5, gpsAltitude: 100), totalDistance: 0, smoothedSpeed: 4.0)
        steepUp.processAltimeterSample(makeAltimeter(offsetSeconds: 6, relativeAltitude: 13.5))
        #expect(steepUp.processLocationSample(makeNorthSample(offsetSeconds: 6, northMeters: 30, verticalAccuracy: 5, gpsAltitude: 113.5), totalDistance: 30, smoothedSpeed: 4.0).currentGrade == 30.0)

        // 3. 暂停恢复 resetGradeWindow 绝不产生虚假陡坡毛刺
        var pauseGrade = AltitudeGradeProcessor(supportsBarometer: true)
        pauseGrade.processLocationSample(makeNorthSample(offsetSeconds: 0, northMeters: 0, verticalAccuracy: 8, gpsAltitude: 6.4, dopplerSpeed: 4.0), totalDistance: 0, smoothedSpeed: 4.0)
        pauseGrade.processAltimeterSample(makeAltimeter(offsetSeconds: 5, relativeAltitude: -2.0))
        let afterFirst = pauseGrade.processLocationSample(makeNorthSample(offsetSeconds: 5, northMeters: 24, verticalAccuracy: 8, gpsAltitude: 4.6, dopplerSpeed: 4.0), totalDistance: 24, smoothedSpeed: 4.0)
        #expect(afterFirst.currentGrade == 0)
        pauseGrade.resetGradeWindow()
        pauseGrade.processAltimeterSample(makeAltimeter(offsetSeconds: 165, relativeAltitude: -1.0))
        #expect(pauseGrade.processLocationSample(makeNorthSample(offsetSeconds: 165, northMeters: 64, verticalAccuracy: 8, gpsAltitude: 5.6, dopplerSpeed: 3.5), totalDistance: 64, smoothedSpeed: 3.5).currentGrade == 0)

        // 4. 单点极端海拔毛刺过滤（离线 + 实时气压 + 实时 GPS）同时保留真实山顶
        let rawAlts = [15.0, 15.2, 80.0, 15.5, 16.0, -30.0, 16.5, 22.0, 26.0, 22.0, 18.0]
        let cleaned = AltitudeGradeProcessor.despikeAltitudes(
            rawAlts,
            distances: rawAlts.indices.map { Double($0) * 35.0 },
            timestamps: rawAlts.indices.map { baseDate.addingTimeInterval(Double($0 * 5)) }
        )
        #expect(cleaned[2] < 18.0 && cleaned[5] > 14.0 && cleaned[5] < 18.0 && abs(cleaned[8] - 26.0) < 1e-6)

        var baroGlitch = AltitudeGradeProcessor(supportsBarometer: true)
        baroGlitch.processLocationSample(makeNorthSample(offsetSeconds: 0, northMeters: 0, verticalAccuracy: 5, gpsAltitude: 20), totalDistance: 0)
        baroGlitch.processAltimeterSample(makeAltimeter(offsetSeconds: 0, relativeAltitude: 0))
        baroGlitch.processAltimeterSample(makeAltimeter(offsetSeconds: 1, relativeAltitude: 0.2))
        let afterBaroGlitch = baroGlitch.processAltimeterSample(makeAltimeter(offsetSeconds: 2, relativeAltitude: 42.0))
        #expect(afterBaroGlitch.currentAltitude < 22.0 && afterBaroGlitch.totalElevationGain == 0)
    }

    // MARK: - 自动启停滞回与踏频唤醒

    @Test("自动启停 3 秒防抖、停车锚点 8m 恢复守卫、手动暂停最高优先级与关闭开关")
    func autoPauseHysteresisAnchorGuardAndManualPriority() {
        let settings = RideSettings(
            autoPauseSpeedThresholdKmh: 3.0,
            autoResumeSpeedThresholdKmh: 5.0,
            autoPauseDelaySeconds: 3.0,
            autoResumeDistanceMeters: 8.0
        )
        var controller = AutoPauseController(settings: settings)
        let stopPoint = coord(northMeters: 100)

        // 短暂减速 < 3s 不触发且提速后计时清零
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.5, coordinate: stopPoint, timestamp: baseDate.addingTimeInterval(1)) == .none)
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.4, coordinate: stopPoint, timestamp: baseDate.addingTimeInterval(2)) == .none)
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 2.0, coordinate: stopPoint, timestamp: baseDate.addingTimeInterval(3)) == .none)
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.3, coordinate: stopPoint, timestamp: baseDate.addingTimeInterval(4)) == .none)

        // 持续低速满 3 秒触发自动暂停并记录锚点
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.4, coordinate: stopPoint, timestamp: baseDate.addingTimeInterval(5)) == .none)
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.2, coordinate: stopPoint, timestamp: baseDate.addingTimeInterval(6)) == .none)
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.2, coordinate: stopPoint, timestamp: baseDate.addingTimeInterval(7)) == .autoPause(anchor: stopPoint))

        // 原地超速但位移 < 8m 不误恢复
        let driftPoint = coord(northMeters: 105)
        for sec in 8...11 {
            #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.5, coordinate: driftPoint, timestamp: baseDate.addingTimeInterval(Double(sec))) == .none)
        }

        // 滞回区间重置计时后，离开锚点 >= 8m 且连续 2 秒超过恢复阈值 -> 自动恢复
        let farPoint = coord(northMeters: 110)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 1.0, coordinate: farPoint, timestamp: baseDate.addingTimeInterval(12)) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.0, coordinate: farPoint, timestamp: baseDate.addingTimeInterval(13)) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.0, coordinate: farPoint, timestamp: baseDate.addingTimeInterval(14)) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.2, coordinate: farPoint, timestamp: baseDate.addingTimeInterval(15)) == .autoResume)
        #expect(controller.pauseAnchor == nil)

        // 手动暂停优先级最高 & 关闭自动暂停开关始终返回 .none
        for sec in 0...6 {
            #expect(controller.evaluate(currentState: .manualPaused, smoothedSpeed: 8.0, coordinate: coord(northMeters: Double(sec * 10)), timestamp: baseDate.addingTimeInterval(Double(sec))) == .none)
        }
        var disabled = AutoPauseController(settings: RideSettings(isAutoPauseEnabled: false))
        for sec in 0...6 {
            #expect(disabled.evaluate(currentState: .riding, smoothedSpeed: 0.0, coordinate: stopPoint, timestamp: baseDate.addingTimeInterval(Double(sec))) == .none)
        }
    }

    @Test("踏频辅助自动启停：隧道丢星持续踩踏不被误锁，2 秒有效踩踏唤醒 autoPaused 且不越权唤醒 manualPaused")
    func cadenceAssistsTunnelKeepAliveAndAutoResumeWithoutOverridingManualPause() {
        var controller = AutoPauseController(settings: .default)

        for sec in 0...6 {
            #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(Double(sec)), cadenceRPM: 85) == .none)
        }

        var paused = false
        for sec in 7...11 {
            if case .autoPause = controller.evaluate(currentState: .riding, smoothedSpeed: 0.0, coordinate: coord(northMeters: 100), timestamp: baseDate.addingTimeInterval(Double(sec)), cadenceRPM: 0) {
                paused = true
                break
            }
        }
        #expect(paused)

        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(12), cadenceRPM: 20) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(13), cadenceRPM: 78) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(14), cadenceRPM: 82) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(15), cadenceRPM: 84) == .autoResume)

        for sec in 16...22 {
            #expect(controller.evaluate(currentState: .manualPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(Double(sec)), cadenceRPM: 90) == .none)
        }
    }

    // MARK: - Martin (1998) 物理功率、Coggan NP 与 0 RPM 滑行门控

    @Test("Martin 1998 物理功率方程覆盖平路、爬坡、下坡钳零、高海拔/逆风、加速动能与四类车型功耗递增")
    func martin1998PhysicsModelAndBikeTypeHierarchy() {
        let roadConfig = PowerCalorieConfiguration(settings: RideSettings(riderWeightKg: 70, bikeWeightKg: 9, bikeType: .road))
        let flatPower = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 10.0, gradePercent: 0, altitudeMeters: 0, configuration: roadConfig)
        let expectedFlat = (0.0060 * 79.0 * 9.80665 * 10.0 + 0.5 * 1.225 * 0.42 * 1000.0) / 0.95
        #expect(abs(flatPower - expectedFlat) < 0.01)

        // 8% 爬坡显著高于平路，-10% 下坡严格钳零
        let climbConfig = PowerCalorieConfiguration(settings: RideSettings(riderWeightKg: 68, bikeWeightKg: 8, bikeType: .road))
        let flatAt5 = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 5.0, gradePercent: 0, altitudeMeters: 100, configuration: climbConfig)
        let climbAt5 = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 5.0, gradePercent: 8.0, altitudeMeters: 100, configuration: climbConfig)
        #expect(climbAt5 > flatAt5 * 4.0)
        #expect(PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 10.0, gradePercent: -10.0, altitudeMeters: 500, configuration: roadConfig) == 0)

        // 高海拔降风阻、逆风增功耗、加速动能项增功与急刹钳零
        let highAltPower = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 10.0, gradePercent: 0, altitudeMeters: 3000, configuration: roadConfig)
        let headwindPower = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 10.0, gradePercent: 0, altitudeMeters: 0, configuration: roadConfig, headwindMetersPerSecond: 3.0)
        let accelPower = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 10.0, gradePercent: 0, altitudeMeters: 0, configuration: roadConfig, accelerationMetersPerSecondSquared: 1.5)
        let brakePower = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 10.0, gradePercent: 0, altitudeMeters: 0, configuration: roadConfig, accelerationMetersPerSecondSquared: -3.0)
        #expect(highAltPower < flatPower && headwindPower > flatPower)
        #expect(accelPower > flatPower + 1200.0 && brakePower == 0)

        // 日常路况 Strava 基准对照与四类车型严格递增
        let stravaFlat = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 21.7 / 3.6, gradePercent: 0, altitudeMeters: 10, configuration: roadConfig)
        #expect(stravaFlat > 85.0 && stravaFlat < 95.0)
        let cruise = 25.0 / 3.6
        let byBike = [BikeType.road, .gravel, .commuter, .mountain].map {
            PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: cruise, gradePercent: 0, altitudeMeters: 0, configuration: PowerCalorieConfiguration(settings: RideSettings(bikeType: $0)))
        }
        #expect(byBike[0] < byBike[1] && byBike[1] < byBike[2] && byBike[2] < byBike[3])
    }

    @Test("功率平滑、防红灯稀释、起步/暂停防脉冲、HealthKit 千卡单调融合、Coggan NP 与 3 秒峰值不变量")
    func powerSmoothingCalorieFusionCogganNPAndPeakInvariants() throws {
        // 1. 3s EMA 平滑 + 机械功千卡 + HealthKit 优先与断流单调不倒退
        var estimator = PowerCalorieEstimator(settings: .default)
        for _ in 0..<10 {
            _ = estimator.updateRiding(speedMetersPerSecond: 9.0, gradePercent: 0, altitudeMeters: 0, dt: 1.0)
        }
        #expect(abs(estimator.activeCalories - estimator.averagePower * 10.0 / 1000.0) < 1e-6)
        #expect(estimator.updateHealthKitCalories(12.5).isUsingHealthKitCalories)
        #expect(estimator.updateHealthKitCalories(10.0).activeCalories == 12.5)
        var prevKcal = estimator.activeCalories
        for _ in 0..<20 {
            let snap = estimator.updateRiding(speedMetersPerSecond: 9.0, gradePercent: 0, altitudeMeters: 0, dt: 1.0)
            #expect(snap.activeCalories >= prevKcal)
            prevKcal = snap.activeCalories
        }
        #expect(!estimator.isUsingHealthKitCalories && estimator.activeCalories > 12.5)

        // 2. 红灯静止不稀释平均功率，真实下坡 0W 滑行计入均值
        var redLightEst = PowerCalorieEstimator(settings: .default)
        for _ in 0..<10 {
            _ = redLightEst.updateRiding(speedMetersPerSecond: 6.0, gradePercent: 0, altitudeMeters: 0, dt: 1.0)
        }
        let steadyAvg = redLightEst.averagePower
        for step in 0..<10 {
            let snap = redLightEst.updateRiding(speedMetersPerSecond: step % 2 == 0 ? 0.0 : 0.2, gradePercent: 0, altitudeMeters: 0, dt: 1.0)
            #expect(snap.currentPower == 0 && snap.rawPower == 0)
        }
        #expect(abs(redLightEst.averagePower - steadyAvg) < 1e-6)
        for _ in 0..<10 {
            _ = redLightEst.updateRiding(speedMetersPerSecond: 8.0, gradePercent: -8.0, altitudeMeters: 0, dt: 1.0)
        }
        #expect(redLightEst.averagePower < steadyAvg * 0.65)

        // 3. 红灯起步 GPS 速度追赶限幅与暂停/大间隔重置加速度惯性
        var startEst = PowerCalorieEstimator(settings: .default)
        let startOutputs = [0.0, 1.46, 3.92, 5.29, 4.96, 4.88, 4.86, 4.86, 4.86].map {
            startEst.updateRiding(speedMetersPerSecond: $0, gradePercent: 0, altitudeMeters: 2, dt: 1.0).currentPower
        }
        #expect((startOutputs.max() ?? 0) < 260.0 && (startOutputs.last ?? 999) < 110.0)

        let config = PowerCalorieConfiguration(settings: RideSettings(riderWeightKg: 70, bikeWeightKg: 9, bikeType: .road))
        let expectedAt8 = PowerCalorieEstimator.instantaneousPower(speedMetersPerSecond: 8.0, gradePercent: 0, altitudeMeters: 10, configuration: config)
        var gapEst = PowerCalorieEstimator(configuration: config)
        _ = gapEst.updateRiding(speedMetersPerSecond: 1.0, gradePercent: 0, altitudeMeters: 10, dt: 1.0)
        let afterGap = gapEst.updateRiding(speedMetersPerSecond: 8.0, gradePercent: 0, altitudeMeters: 10, dt: 30.0)
        #expect(abs(afterGap.rawPower - expectedAt8) < 0.05)

        // 4. Coggan NP 与 3 秒峰值中值去毛刺 + 数学不变量
        #expect(abs((NormalizedPowerCalculator.calculate(from: Array(repeating: 200.0, count: 60)) ?? 0) - 200.0) < 1e-6)
        let intervalSamples = Array(repeating: 100.0, count: 30) + Array(repeating: 300.0, count: 30) + Array(repeating: 100.0, count: 30) + Array(repeating: 300.0, count: 30)
        #expect((NormalizedPowerCalculator.calculate(from: intervalSamples) ?? 0) > 215.0)
        #expect(abs((NormalizedPowerCalculator.calculate(from: Array(repeating: 150.0, count: 10) + Array(repeating: 250.0, count: 10)) ?? 0) - 200.0) < 1e-6)

        var powers = Array(repeating: 180.0, count: 40)
        powers[10] = 600.0
        for idx in 25...28 { powers[idx] = 320.0 }
        let times = powers.indices.map { baseDate.addingTimeInterval(Double($0)) }
        let despiked = PeakPowerTracker.despikePowerSeries(powers, timestamps: times)
        #expect(despiked[10] == 180.0 && despiked[25] == 320.0)
        #expect(abs(PeakPowerTracker.computeSustainedPeak(powers: despiked, timestamps: times) - 320.0) < 1e-6)

        let clamped = PeakPowerTracker.enforceInvariants(averagePower: 185, normalizedPower: 240, maxPower: 210)
        #expect(clamped.averagePower == 185 && clamped.normalizedPower == 210 && clamped.maxPower == 210)
    }

    @Test("高速滑行下 cadence == nil 保持 Martin 物理功率，cadence == 0 严格门控功率与兜底千卡且全场景保持 avg <= NP <= max")
    func cadenceZeroPowerGatingAndExtremeCoastingInvariants() throws {
        let config = PowerCalorieConfiguration(settings: RideSettings(riderWeightKg: 70, bikeWeightKg: 9, bikeType: .road))

        // 1. cadence == nil 正常物理积分
        var nilEst = PowerCalorieEstimator(configuration: config)
        for _ in 0..<15 {
            _ = nilEst.updateRiding(speedMetersPerSecond: 10.0, gradePercent: 0, altitudeMeters: 10, cadence: nil, dt: 1.0)
        }
        #expect(nilEst.snapshot().currentPower > 200.0 && nilEst.snapshot().activeCalories > 3.0)

        // 2. 全程 cadence == 0 高速滑行严格归零
        var zeroEst = PowerCalorieEstimator(configuration: config)
        for _ in 0..<15 {
            let snap = zeroEst.updateRiding(speedMetersPerSecond: 10.0, gradePercent: 0, altitudeMeters: 10, cadence: 0, dt: 1.0)
            #expect(snap.rawPower == 0 && snap.currentPower == 0 && snap.activeCalories == 0)
        }

        // 3. 踩踏切入 0 RPM 滑行 & 极端 2s 踩踏 + 58s 滑行仍严格满足 avg <= NP <= max
        var mixedEst = PowerCalorieEstimator(configuration: config)
        var trackPoints: [TrackPoint] = []
        for sec in 0..<60 {
            let cadence = sec < 2 ? 90 : 0
            let snap = mixedEst.updateRiding(speedMetersPerSecond: 10.0, gradePercent: 0, altitudeMeters: 10, cadence: cadence, dt: 1.0)
            trackPoints.append(TestSupport.makeTrackPoint(
                timestamp: baseDate.addingTimeInterval(Double(sec)),
                speed: 10.0,
                heartRate: nil,
                estimatedPower: cadence == 0 ? 0 : snap.currentPower,
                distanceFromStart: Double(sec) * 10.0,
                cadence: cadence
            ))
        }
        let finalSnap = mixedEst.snapshot()
        let rawNP = try #require(NormalizedPowerCalculator.calculate(from: trackPoints))
        let enforced = PeakPowerTracker.enforceInvariants(averagePower: finalSnap.averagePower, normalizedPower: rawNP, maxPower: finalSnap.maxPower)
        let avgP = try #require(enforced.averagePower)
        let np = try #require(enforced.normalizedPower)
        let maxP = try #require(enforced.maxPower)
        #expect(avgP > 0 && avgP <= np + 1e-6 && np <= maxP + 1e-6)
    }

    @Test("旧版 UserDefaults 物理参数平滑迁移至 v2 校准值并保留用户自定义值")
    @MainActor
    func migratesLegacyPhysicsParametersWhilePreservingCustomValues() throws {
        for bikeType in BikeType.allCases {
            let legacyJSON = """
            {"riderWeightKg":74.0,"bikeWeightKg":9.0,"bikeType":"\(bikeType.rawValue)","rollingResistanceCoefficient":\(bikeType.legacyDefaultRollingResistance),"dragAreaCdA":\(bikeType.legacyDefaultDragArea)}
            """.data(using: .utf8)!
            let decoded = try JSONDecoder().decode(RideSettings.self, from: legacyJSON)
            #expect(abs(decoded.rollingResistanceCoefficient - bikeType.defaultRollingResistance) < 1e-6)
            #expect(abs(decoded.dragAreaCdA - bikeType.defaultDragArea) < 1e-6)
            #expect(decoded.physicsCalibrationVersion == RideSettings.currentPhysicsCalibrationVersion)
        }

        let customJSON = #"{"bikeType":"road","rollingResistanceCoefficient":0.0052,"dragAreaCdA":0.29}"#.data(using: .utf8)!
        let decodedCustom = try JSONDecoder().decode(RideSettings.self, from: customJSON)
        #expect(abs(decodedCustom.rollingResistanceCoefficient - 0.0052) < 1e-6 && abs(decodedCustom.dragAreaCdA - 0.29) < 1e-6)

        let (defaults, suiteName) = TestSupport.makeIsolatedUserDefaults(prefix: "PhysicsMigration")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(#"{"riderWeightKg":78.0,"bikeWeightKg":9.0,"bikeType":"road","rollingResistanceCoefficient":0.004,"dragAreaCdA":0.32}"#.data(using: .utf8)!, forKey: RideSettings.userDefaultsKey)
        let store = RideSettingsStore(userDefaults: defaults)
        #expect(abs(store.settings.rollingResistanceCoefficient - BikeType.road.defaultRollingResistance) < 1e-6)
        #expect(abs(store.settings.dragAreaCdA - BikeType.road.defaultDragArea) < 1e-6)
    }

    @Test("双端 SSOT 生理与遥测数值边界全链路统一对齐")
    func dualEndPhysiologyBoundsSSOTAlignment() {
        // 1. 权威常量契约与后端 server/main.py 100% 对齐
        #expect(PhysiologyBounds.validHeartRateSampleRange == 30...240)
        #expect(PhysiologyBounds.validMaxHeartRateRange == 100...230)
        #expect(PhysiologyBounds.validRestingHeartRateRange == 38...85)
        #expect(PhysiologyBounds.defaultRestingHeartRate == 60)
        #expect(PhysiologyBounds.fallbackRestingHeartRate == 65)
        #expect(PhysiologyBounds.minHeartRateReserveSpread == 15)
        #expect(PhysiologyBounds.maxValidSpeedMetersPerSecond == 35.0)
        #expect(RideMotionThresholds.offlineMovingSpeedMetersPerSecond == 0.7)
        #expect(PhysiologyBounds.maxValidPowerWatts == 2000.0)
        #expect(PhysiologyBounds.maxValidCadenceRPM == 220)

        // 2. 心率采样边界 30...240 在实时统计与恢复心率引擎一致生效（拦截 29 与 241，接受 30 与 240）
        var hrProc = HeartRateMetricsProcessor(settings: .default)
        #expect(hrProc.process(heartRate: 29, at: baseDate).signalStatus == .noSignal)
        #expect(hrProc.process(heartRate: 241, at: baseDate.addingTimeInterval(1)).signalStatus == .noSignal)
        #expect(hrProc.process(heartRate: 30, at: baseDate.addingTimeInterval(2)).currentHeartRate == 30)
        #expect(hrProc.process(heartRate: 240, at: baseDate.addingTimeInterval(3)).signalStatus == .active)

        let recovery = PostWorkoutHeartRateRecovery.build(
            endDate: baseDate,
            rawSamples: [
                (baseDate.addingTimeInterval(2), 29.0),
                (baseDate.addingTimeInterval(5), 140.0),
                (baseDate.addingTimeInterval(60), 115.0),
                (baseDate.addingTimeInterval(90), 241.0),
            ]
        )
        #expect(recovery?.samples.map(\.bpm) == [140, 115])

        // 3. 15 bpm 最小储备间距在 canonicalHeartRateBounds 与 RideUserProfileMerger 中一致生效
        let canonical = PhysiologyBounds.canonicalHeartRateBounds(maxHeartRate: 100, restingHeartRate: 85)
        #expect(canonical.maxHeartRate == 100 && canonical.restingHeartRate == 85)
        let tooTight = PhysiologyBounds.canonicalHeartRateBounds(maxHeartRate: 105, restingHeartRate: 95)
        #expect(tooTight.maxHeartRate == 105 && tooTight.restingHeartRate == 65)
        let merged = RideUserProfileMerger.applyRemoteProfile(
            RemoteUserProfile(maxHr: 100, restHr: 86),
            to: RideSettings(maxHeartRate: 190, restingHeartRate: 60)
        )
        #expect(merged.settings.maxHeartRate == 100 && merged.settings.restingHeartRate == 60)

        // 4. 速度与功率上限（35.0 m/s / 2000 W）贯穿滤波、峰值功率与离线修复判定
        #expect(LocationFilterConfiguration.default.maxValidSpeed == PhysiologyBounds.maxValidSpeedMetersPerSecond)
        #expect(PeakPowerTracker.maxReasonablePowerWatts == PhysiologyBounds.maxValidPowerWatts)
        #expect(HeartRateBaselineCalibrator.activeMovingSpeedThresholdMetersPerSecond == RideMotionThresholds.offlineMovingSpeedMetersPerSecond)
        #expect(HealthKitRideImportService.needsRepair(totalDistance: 5000, averageMovingSpeed: 8.0, maxSpeed: 35.1, importAlgorithmVersion: HealthKitImportAlgorithm.currentVersion, trackPoints: nil))
        #expect(!HealthKitRideImportService.needsRepair(totalDistance: 5000, averageMovingSpeed: 8.0, maxSpeed: 35.0, importAlgorithmVersion: HealthKitImportAlgorithm.currentVersion, trackPoints: nil))
    }

    @Test("PowerCalorieEstimator crash recovery healthKitCaloriesBaseOffset accumulates post-crash HealthKit calories")
    func powerCalorieCrashRecoveryHealthKitBaseOffset() {
        var preCrash = PowerCalorieEstimator(settings: .default)
        _ = preCrash.updateRiding(speedMetersPerSecond: 8.5, gradePercent: 0, altitudeMeters: 10, dt: 10)
        _ = preCrash.updateHealthKitCalories(320.0)
        #expect(preCrash.activeCalories == 320.0)

        let checkpointStats = preCrash.exportCheckpointStats()
        var recovered = PowerCalorieEstimator(settings: .default)
        recovered.restore(from: checkpointStats, settings: .default)
        #expect(recovered.activeCalories == 320.0)
        #expect(recovered.healthKitCaloriesBaseOffset == 320.0)

        // New post-crash HKLiveWorkoutBuilder starts reporting from 0 kcal (15, then 42)
        let afterFirstPostCrashHK = recovered.updateHealthKitCalories(15.0)
        #expect(afterFirstPostCrashHK.activeCalories == 335.0)
        #expect(afterFirstPostCrashHK.healthKitCalories == 335.0)

        let afterSecondPostCrashHK = recovered.updateHealthKitCalories(42.0)
        #expect(afterSecondPostCrashHK.activeCalories == 362.0)
    }

    @Test("P1-8, P1-10, P1-11 & P2-1: 离线功率剔暂停保留隧道、1.5s/1.6s峰值零死区、断点临时海拔基准与暂停重锚")
    func offlinePowerPauseFilterPeakDeadZoneAndAltitudeAnchorSafety() {
        // 1. P1-8: OfflinePowerMetricsCalculator 剔除 35s 静止暂停（stepDist/dt < 0.7 m/s），保留 20s 隧道骑行（>= 0.7 m/s）
        let t0 = baseDate
        let ptsWithPauseAndTunnel: [TrackPoint] = [
            TestSupport.makeTrackPoint(timestamp: t0, speed: 8.0, estimatedPower: 200, distanceFromStart: 0),
            TestSupport.makeTrackPoint(timestamp: t0.addingTimeInterval(10), speed: 8.0, estimatedPower: 200, distanceFromStart: 80),
            // 35s 停顿（移动 0m -> 必须剔除）
            TestSupport.makeTrackPoint(timestamp: t0.addingTimeInterval(45), speed: 8.0, estimatedPower: 200, distanceFromStart: 80),
            // 20s 隧道连续骑行（移动 160m -> 8 m/s >= 0.7 -> 必须保留）
            TestSupport.makeTrackPoint(timestamp: t0.addingTimeInterval(65), speed: 8.0, estimatedPower: 200, distanceFromStart: 240),
        ]
        let powers = ptsWithPauseAndTunnel.map(\.estimatedPower)
        let work = OfflinePowerMetricsCalculator.mechanicalWork(from: ptsWithPauseAndTunnel, powers: powers)
        #expect(abs(work.activeDuration - 30.0) < 1e-6)
        #expect(abs(work.joules - 6000.0) < 1e-3)
        let summary = OfflinePowerMetricsCalculator.summarize(points: ptsWithPauseAndTunnel)
        #expect(abs(summary.activeDuration - 30.0) < 1e-6)
        #expect(abs((summary.averagePower ?? 0) - 200.0) < 1e-3)

        // 2. P1-10: SustainedWindowPeakTracker 在 1.6s 与 1.5s 采样间隔下零死区正常更新，且 computeSustainedPeak 覆盖 dt == 1.5s
        var tracker16 = SustainedWindowPeakTracker(windowDuration: 3.0)
        for step in 0..<5 {
            _ = tracker16.record(value: 12.0, at: Double(step) * 1.6)
        }
        #expect(abs(tracker16.peakValue - 12.0) < 1e-6)

        var tracker15 = SustainedWindowPeakTracker(windowDuration: 3.0, overwriteSameTimestamp: true, inclusiveUpperExpiration: true)
        for step in 0..<5 {
            _ = tracker15.record(value: 250.0, at: Double(step) * 1.5)
        }
        #expect(abs(tracker15.peakValue - 250.0) < 1e-6)

        let times15 = (0..<6).map { t0.addingTimeInterval(Double($0) * 1.5) }
        let vals15 = [150.0, 150.0, 300.0, 300.0, 300.0, 150.0]
        let sustained15 = PeakPowerTracker.computeSustainedPeak(powers: vals15, timestamps: times15)
        #expect(abs(sustained15 - 300.0) < 1e-3)

        // 3. P1-11 & P2-1: 断点恢复临时海拔基准防归零，暂停/恢复重锚隔离气压漂移爬升
        var alt = AltitudeGradeProcessor(supportsBarometer: true)
        alt.restoreFromCheckpoint(totalElevationGain: 120, totalElevationLoss: 40, currentAltitude: 240)
        let firstBaro = alt.processAltimeterSample(AltimeterSample(timestamp: t0, relativeAltitude: 10.0, pressureKPa: 100))
        #expect(abs(firstBaro.currentAltitude - 240.0) < 1e-6)
        let climbBaro = alt.processAltimeterSample(AltimeterSample(timestamp: t0.addingTimeInterval(5), relativeAltitude: 12.5, pressureKPa: 100))
        #expect(abs(climbBaro.currentAltitude - 242.5) < 1e-6)
        #expect(abs(climbBaro.totalElevationGain - 122.5) < 1e-6)

        // 暂停期间气压相对高度漂移 +6m -> 恢复重锚后不得计入虚假爬升且当前海拔保持 242.5m
        alt.resetAnchorForPauseOrResume()
        let postPause = alt.processAltimeterSample(AltimeterSample(timestamp: t0.addingTimeInterval(600), relativeAltitude: 18.5, pressureKPa: 100))
        #expect(abs(postPause.currentAltitude - 242.5) < 1e-6)
        #expect(abs(postPause.totalElevationGain - 122.5) < 1e-6)
    }

    @Test("商用级自动启停滞回：防步行误启动、3s 快速暂停、陡坡 >=25 RPM 防误停、1.5s 踏频快唤醒与 0 RPM 推车护栏")
    func commercialAutoPauseAntiWalkSlowClimbCadenceFastResumeAndMigration() throws {
        // 1. 默认商业阈值与历史 UserDefaults 无感迁移校验
        #expect(RideMotionThresholds.autoPauseSpeedThresholdKmh == 3.2)
        #expect(RideMotionThresholds.autoPauseZeroCadenceSpeedThresholdKmh == 3.5)
        #expect(RideMotionThresholds.autoResumeSpeedThresholdKmh == 7.8)
        #expect(RideMotionThresholds.autoResumeDistanceMeters == 18.0)
        #expect(RideMotionThresholds.autoResumeZeroCadenceSpeedThresholdKmh == 9.5)
        #expect(RideMotionThresholds.autoResumeZeroCadenceDistanceMeters == 20.0)
        #expect(PhysiologyBounds.activePedalingCadenceThresholdRPM == 25)
        #expect(RideMotionThresholds.autoResumeCadenceDelaySeconds == 1.5)
        #expect(RideMotionThresholds.autoPauseVoiceCueDelaySeconds == 20.0)

        let legacySettingsData = Data(#"{"autoPauseSpeedThresholdKmh":3.0,"autoResumeSpeedThresholdKmh":5.0,"autoPauseDelaySeconds":3.0,"autoResumeDistanceMeters":12.0}"#.utf8)
        let migrated = try JSONDecoder().decode(RideSettings.self, from: legacySettingsData)
        #expect(migrated.autoPauseSpeedThresholdKmh == 3.2)
        #expect(migrated.autoResumeSpeedThresholdKmh == 7.8)
        #expect(migrated.autoResumeDistanceMeters == 18.0)

        // 2. 低于 3.2 km/h (0.85 m/s ≈ 3.06 km/h) 在 3.0s 内快速暂停
        var gpsController = AutoPauseController(settings: .default)
        let stopAnchor = coord(northMeters: 200)
        #expect(gpsController.evaluate(currentState: .riding, smoothedSpeed: 0.85, coordinate: stopAnchor, timestamp: baseDate.addingTimeInterval(0)) == .none)
        #expect(gpsController.evaluate(currentState: .riding, smoothedSpeed: 0.85, coordinate: stopAnchor, timestamp: baseDate.addingTimeInterval(2)) == .none)
        #expect(gpsController.evaluate(currentState: .riding, smoothedSpeed: 0.85, coordinate: stopAnchor, timestamp: baseDate.addingTimeInterval(3)) == .autoPause(anchor: stopAnchor))

        // 3. 下车步行 5.0 km/h (1.39 m/s) 即使走 30m 绝不误恢复；仅漂移 15m 即使超速也不误恢复；单点重复定位时间戳不误恢复
        let walkSpeed = 5.0 / 3.6
        for sec in 4...12 {
            let walkPos = coord(northMeters: 200 + Double(sec) * 3.0)
            #expect(gpsController.evaluate(currentState: .autoPaused, smoothedSpeed: walkSpeed, coordinate: walkPos, timestamp: baseDate.addingTimeInterval(Double(sec))) == .none)
        }
        for sec in 13...16 {
            let nearPos = coord(northMeters: 215)
            #expect(gpsController.evaluate(currentState: .autoPaused, smoothedSpeed: 8.5 / 3.6, coordinate: nearPos, timestamp: baseDate.addingTimeInterval(Double(sec))) == .none)
        }
        let staleFixTime = baseDate.addingTimeInterval(17)
        let farPos = coord(northMeters: 220)
        for sec in 17...20 {
            #expect(gpsController.evaluate(currentState: .autoPaused, smoothedSpeed: 8.2 / 3.6, coordinate: farPos, timestamp: baseDate.addingTimeInterval(Double(sec)), locationTimestamp: staleFixTime) == .none)
        }

        // 4. 连续 >= 2 个独立有效定位、持续 >= 2s、速度 >= 7.8 km/h 且位移 >= 18m -> 自动恢复
        #expect(gpsController.evaluate(currentState: .autoPaused, smoothedSpeed: 7.9 / 3.6, coordinate: farPos, timestamp: baseDate.addingTimeInterval(21), locationTimestamp: baseDate.addingTimeInterval(21)) == .none)
        #expect(gpsController.evaluate(currentState: .autoPaused, smoothedSpeed: 8.0 / 3.6, coordinate: coord(northMeters: 224), timestamp: baseDate.addingTimeInterval(23), locationTimestamp: baseDate.addingTimeInterval(23)) == .autoResume)

        // 5. 陡坡慢爬（2.0 km/h）只要踏频 >= 25 RPM 绝不误暂停；停脚 0 RPM 且 < 3.5 km/h (3.4 km/h) 在 3s 内快停
        var cadController = AutoPauseController(settings: .default)
        for sec in 0...6 {
            #expect(cadController.evaluate(currentState: .riding, smoothedSpeed: 2.0 / 3.6, coordinate: stopAnchor, timestamp: baseDate.addingTimeInterval(Double(sec)), cadenceRPM: 25) == .none)
        }
        #expect(cadController.evaluate(currentState: .riding, smoothedSpeed: 3.4 / 3.6, coordinate: stopAnchor, timestamp: baseDate.addingTimeInterval(7), cadenceRPM: 0) == .none)
        #expect(cadController.evaluate(currentState: .riding, smoothedSpeed: 3.4 / 3.6, coordinate: stopAnchor, timestamp: baseDate.addingTimeInterval(10), cadenceRPM: 0) == .autoPause(anchor: stopAnchor))

        // 6. 0 RPM 推车护栏：8.5 km/h + 19m 拦截；下坡滑行 >= 9.5 km/h + >= 20m 放行
        for sec in 11...14 {
            #expect(cadController.evaluate(currentState: .autoPaused, smoothedSpeed: 8.5 / 3.6, coordinate: coord(northMeters: 219), timestamp: baseDate.addingTimeInterval(Double(sec)), cadenceRPM: 0) == .none)
        }
        #expect(cadController.evaluate(currentState: .autoPaused, smoothedSpeed: 9.6 / 3.6, coordinate: coord(northMeters: 221), timestamp: baseDate.addingTimeInterval(15), cadenceRPM: 0) == .none)
        #expect(cadController.evaluate(currentState: .autoPaused, smoothedSpeed: 9.6 / 3.6, coordinate: coord(northMeters: 224), timestamp: baseDate.addingTimeInterval(17), cadenceRPM: 0) == .autoResume)

        // 7. BLE 踏频快速唤醒：单次误碰曲柄被拒，持续 >= 25 RPM 满 1.5s 立即唤醒（无 GPS 也可唤醒）
        #expect(cadController.evaluate(currentState: .riding, smoothedSpeed: 0.0, coordinate: stopAnchor, timestamp: baseDate.addingTimeInterval(20), cadenceRPM: 0) == .none)
        #expect(cadController.evaluate(currentState: .riding, smoothedSpeed: 0.0, coordinate: stopAnchor, timestamp: baseDate.addingTimeInterval(23), cadenceRPM: 0) == .autoPause(anchor: stopAnchor))
        // 单次误碰曲柄（35 RPM 后回到 0 RPM）不唤醒
        #expect(cadController.evaluate(currentState: .autoPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(24), cadenceRPM: 35) == .none)
        #expect(cadController.evaluate(currentState: .autoPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(25), cadenceRPM: 0) == .none)
        // 持续 >= 25 RPM 满 1.5s 立即唤醒
        #expect(cadController.evaluate(currentState: .autoPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(26.0), cadenceRPM: 25) == .none)
        #expect(cadController.evaluate(currentState: .autoPaused, smoothedSpeed: 0.0, coordinate: nil, timestamp: baseDate.addingTimeInterval(27.5), cadenceRPM: 28) == .autoResume)
    }
}

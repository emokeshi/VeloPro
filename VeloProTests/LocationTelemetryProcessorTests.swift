//
//  LocationTelemetryProcessorTests.swift
//  VeloProTests
//

import CoreLocation
import Foundation
import Testing
@testable import VeloPro

@Suite("定位过滤、速度平滑与有效里程")
struct LocationTelemetryProcessorTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let baseLatitude = 31.2304
    private let baseLongitude = 121.4737

    /// 沿正北方向构造偏移指定米数的定位遥测样本。
    private func makeNorthSample(
        offsetSeconds: TimeInterval,
        northMeters: Double,
        horizontalAccuracy: Double = 5.0,
        verticalAccuracy: Double = 6.0,
        gpsAltitude: Double = 20.0,
        dopplerSpeed: Double = 5.0
    ) -> LocationTelemetrySample {
        // 纬度 1 度约 110,874 米（上海纬度附近）
        let deltaLat = northMeters / 110_874.0
        return LocationTelemetrySample(
            timestamp: baseDate.addingTimeInterval(offsetSeconds),
            latitude: baseLatitude + deltaLat,
            longitude: baseLongitude,
            gpsAltitude: gpsAltitude,
            horizontalAccuracy: horizontalAccuracy,
            verticalAccuracy: verticalAccuracy,
            dopplerSpeed: dopplerSpeed
        )
    }

    @Test("丢弃超过 5 秒的过期定位点")
    func rejectsStaleLocations() {
        var processor = LocationTelemetryProcessor()
        let freshSample = makeNorthSample(offsetSeconds: 0, northMeters: 0)
        let receivedAt = freshSample.timestamp.addingTimeInterval(1.5)
        let freshResult = processor.process(freshSample, receivedAt: receivedAt)
        #expect(freshResult.accepted)

        let staleSample = makeNorthSample(offsetSeconds: 1, northMeters: 5)
        let staleReceivedAt = staleSample.timestamp.addingTimeInterval(5.5)
        let staleResult = processor.process(staleSample, receivedAt: staleReceivedAt)
        #expect(!staleResult.accepted)
        #expect(staleResult.rejectionReason == .staleTimestamp)
        #expect(staleResult.totalDistance == 0)
    }

    @Test("丢弃负精度或水平精度超过 20 米的低精度点")
    func rejectsLowAccuracyLocations() {
        var processor = LocationTelemetryProcessor()

        let negativeAccuracy = makeNorthSample(
            offsetSeconds: 0,
            northMeters: 0,
            horizontalAccuracy: -1
        )
        let resNeg = processor.process(negativeAccuracy)
        #expect(!resNeg.accepted)
        #expect(resNeg.rejectionReason == .poorHorizontalAccuracy)

        let poorAccuracy = makeNorthSample(
            offsetSeconds: 1,
            northMeters: 10,
            horizontalAccuracy: 20.1
        )
        let resPoor = processor.process(poorAccuracy)
        #expect(!resPoor.accepted)
        #expect(resPoor.rejectionReason == .poorHorizontalAccuracy)

        let boundaryGood = makeNorthSample(
            offsetSeconds: 2,
            northMeters: 10,
            horizontalAccuracy: 20.0
        )
        let resGood = processor.process(boundaryGood)
        #expect(resGood.accepted)
    }

    @Test("丢弃时间戳非单调递增的定位点")
    func rejectsNonMonotonicTimestamps() {
        var processor = LocationTelemetryProcessor()
        let first = makeNorthSample(offsetSeconds: 10, northMeters: 0)
        #expect(processor.process(first).accepted)

        let duplicateTimestamp = makeNorthSample(offsetSeconds: 10, northMeters: 8)
        let dupResult = processor.process(duplicateTimestamp)
        #expect(!dupResult.accepted)
        #expect(dupResult.rejectionReason == .nonMonotonicTimestamp)

        let outOfOrder = makeNorthSample(offsetSeconds: 9, northMeters: 8)
        let oldResult = processor.process(outOfOrder)
        #expect(!oldResult.accepted)
        #expect(oldResult.rejectionReason == .nonMonotonicTimestamp)
    }

    @Test("过滤超速与坐标跳变漂移点并保持正常轨迹连续")
    func filtersSpeedSpikeAndDriftTeleport() {
        var processor = LocationTelemetryProcessor()

        let p0 = makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 8.0)
        let p1 = makeNorthSample(offsetSeconds: 1, northMeters: 8, dopplerSpeed: 8.0)
        let p2 = makeNorthSample(offsetSeconds: 2, northMeters: 16, dopplerSpeed: 8.0)
        #expect(processor.process(p0).accepted)
        #expect(processor.process(p1).accepted)
        #expect(processor.process(p2).accepted)

        let distanceBeforeDrift = processor.totalDistance

        // 硬件多普勒超速点 (> 35 m/s)
        let overspeedDoppler = makeNorthSample(
            offsetSeconds: 3,
            northMeters: 24,
            dopplerSpeed: 38.0
        )
        let overspeedRes = processor.process(overspeedDoppler)
        #expect(!overspeedRes.accepted)
        #expect(overspeedRes.rejectionReason == .speedJumpExceeded)
        #expect(processor.totalDistance == distanceBeforeDrift)

        // 位置瞬移 60 米的漂移点 (derivedSpeed = 60 m/s > 35 m/s)
        let teleportPoint = makeNorthSample(
            offsetSeconds: 3,
            northMeters: 76,
            dopplerSpeed: 8.0
        )
        let teleportRes = processor.process(teleportPoint)
        #expect(!teleportRes.accepted)
        #expect(teleportRes.rejectionReason == .speedJumpExceeded)
        #expect(processor.totalDistance == distanceBeforeDrift)

        // 位置与多普勒矛盾的异常飙升点 (doppler=4 m/s 但 1s 跳变 28 m)
        let mismatchDrift = makeNorthSample(
            offsetSeconds: 3,
            northMeters: 44,
            dopplerSpeed: 4.0
        )
        let mismatchRes = processor.process(mismatchDrift)
        #expect(!mismatchRes.accepted)
        #expect(mismatchRes.rejectionReason == .speedJumpExceeded)

        // 下一秒恢复正常轨迹（t=4, northMeters=32, 相对 p2 经过 2s 移动 16m = 8 m/s）
        let p4 = makeNorthSample(offsetSeconds: 4, northMeters: 32, dopplerSpeed: 8.0)
        let p4Res = processor.process(p4)
        #expect(p4Res.accepted)
        let expectedTotal = LocationTelemetryProcessor.horizontalDistance(from: p0, to: p4)
        #expect(abs(p4Res.totalDistance - expectedTotal) < 0.5)
    }

    @Test("连续多个自洽新位置点可触发重锚定且不计入瞬移里程")
    func recoversFromPermanentRelocationWithoutAddingTeleportDistance() {
        var processor = LocationTelemetryProcessor()
        let p0 = makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 5.0)
        #expect(processor.process(p0).accepted)

        // 假设出隧道后在 500 米外连续出现 3 个自洽轨迹点
        let r1 = makeNorthSample(offsetSeconds: 1, northMeters: 500, dopplerSpeed: 6.0)
        let r2 = makeNorthSample(offsetSeconds: 2, northMeters: 506, dopplerSpeed: 6.0)
        let r3 = makeNorthSample(offsetSeconds: 3, northMeters: 512, dopplerSpeed: 6.0)
        let r4 = makeNorthSample(offsetSeconds: 4, northMeters: 518, dopplerSpeed: 6.0)

        #expect(!processor.process(r1).accepted)
        #expect(!processor.process(r2).accepted)
        let res3 = processor.process(r3)
        #expect(res3.accepted)
        #expect(res3.totalDistance == 0)

        let res4 = processor.process(r4)
        #expect(res4.accepted)
        let expectedSegment = LocationTelemetryProcessor.horizontalDistance(from: r3, to: r4)
        #expect(abs(res4.totalDistance - expectedSegment) < 0.2)
    }

    @Test("EMA 速度平滑响应加减速并在多普勒无效时使用位移推导兜底")
    func smoothsSpeedAndFallsBackToDerivedSpeed() {
        var processor = LocationTelemetryProcessor()
        // 模拟已完成起步破冰（如红灯停稳后再加速），单独校验卡尔曼加减速平滑响应曲线
        processor.restoreBreakoutState(hasBrokenOut: true)
        let start = makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 0.0)
        #expect(processor.process(start).smoothedSpeed == 0)

        // 加速到 10 m/s
        var speeds: [Double] = []
        for sec in 1...8 {
            let sample = makeNorthSample(
                offsetSeconds: Double(sec),
                northMeters: Double(sec) * 10.0,
                dopplerSpeed: 10.0
            )
            let result = processor.process(sample)
            #expect(result.accepted)
            speeds.append(result.smoothedSpeed)
        }

        // 应当单调递增平滑逼近 10 m/s
        #expect(speeds[0] > 2.5 && speeds[0] < 4.5)
        #expect(speeds[0] < speeds[1] && speeds[1] < speeds[2])
        #expect(speeds[7] > 9.0 && speeds[7] <= 10.0)

        // 停下后速度迅速收敛归零
        var stoppedSpeed = speeds[7]
        for sec in 9...25 {
            let sample = makeNorthSample(
                offsetSeconds: Double(sec),
                northMeters: 80.0,
                dopplerSpeed: 0.0
            )
            stoppedSpeed = processor.process(sample).smoothedSpeed
        }
        #expect(stoppedSpeed == 0)

        // 测试 dopplerSpeed < 0 时使用坐标差分推导速度
        var fallbackProcessor = LocationTelemetryProcessor()
        fallbackProcessor.restoreBreakoutState(hasBrokenOut: true)
        let f0 = makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: -1)
        let f1 = makeNorthSample(offsetSeconds: 1, northMeters: 6, dopplerSpeed: -1)
        let f2 = makeNorthSample(offsetSeconds: 2, northMeters: 12, dopplerSpeed: -1)
        #expect(fallbackProcessor.process(f0).accepted)
        let r1 = fallbackProcessor.process(f1)
        let r2 = fallbackProcessor.process(f2)
        #expect(r1.smoothedSpeed > 1.5 && r1.smoothedSpeed < 3.0)
        #expect(r2.smoothedSpeed > r1.smoothedSpeed)
    }

    @Test("静止状态 GPS 微抖不计入累计里程，正常骑行精确累加距离")
    func suppressesStationaryJitterAndAccumulatesValidDistance() {
        var processor = LocationTelemetryProcessor()
        let jitterOffsets = [0.0, 1.5, -1.2, 2.0, -1.8, 0.9, -0.5, 1.7, -1.4, 0.2]

        for (index, jitter) in jitterOffsets.enumerated() {
            let sample = makeNorthSample(
                offsetSeconds: Double(index),
                northMeters: jitter,
                horizontalAccuracy: 8.0,
                dopplerSpeed: 0.0
            )
            let result = processor.process(sample)
            #expect(result.accepted)
            #expect(!result.isMoving)
            #expect(result.totalDistance == 0)
        }

        // 开始以 6 m/s 骑行 5 秒（第 1 拍 6m 尚在破冰确认门限 8m 内，第 2 拍 12m 流畅破冰并无损补齐起步里程）
        var lastSample: LocationTelemetrySample?
        for step in 1...5 {
            let sample = makeNorthSample(
                offsetSeconds: Double(10 + step),
                northMeters: Double(step) * 6.0,
                horizontalAccuracy: 5.0,
                dopplerSpeed: 6.0
            )
            let result = processor.process(sample)
            #expect(result.accepted)
            if step == 1 {
                #expect(!result.isMoving)
                #expect(result.smoothedSpeed == 0)
                #expect(result.totalDistance == 0)
            } else {
                #expect(result.isMoving)
                #expect(result.smoothedSpeed > 5.0)
            }
            lastSample = sample
        }

        let origin = makeNorthSample(offsetSeconds: 0, northMeters: 0, dopplerSpeed: 0)
        let expected = LocationTelemetryProcessor.horizontalDistance(from: origin, to: lastSample!)
        #expect(abs(processor.totalDistance - expected) < 0.5)
    }

    @Test("1D 自适应卡尔曼滤波：高速度精度快速响应急刹与起步，低速度精度强力抑抖")
    func adaptiveKalmanFilterRespondsFastAtHighAccuracyAndDampsLowAccuracy() {
        var highAccuracyFilter = AdaptiveSpeedKalmanFilter()
        highAccuracyFilter.reset(initialSpeed: 10.0)
        // speedAccuracy = 0.2 m/s（高精度）：急刹至 2.0 m/s 应快速跟进
        let brakedSpeed = highAccuracyFilter.update(measurement: 2.0, speedAccuracy: 0.2, dt: 1.0)
        #expect(brakedSpeed < 2.5)

        var lowAccuracyFilter = AdaptiveSpeedKalmanFilter()
        lowAccuracyFilter.reset(initialSpeed: 10.0)
        // speedAccuracy = 4.0 m/s（低精度）：单点速度毛刺 18.0 m/s 应被大幅抑制
        let dampedSpeed = lowAccuracyFilter.update(measurement: 18.0, speedAccuracy: 4.0, dt: 1.0)
        #expect(dampedSpeed < 12.0)
    }

    @Test("3 秒持续峰值极速：屏蔽单秒 GPS 跳变尖峰，准确捕获 3 秒持续冲刺均值")
    func peakSpeedTrackerIgnoresSingleSecondSpikeAndCapturesSustainedPeak() {
        var tracker = PeakSpeedTracker(windowDuration: 3.0)

        // 匀速 8 m/s 巡航 3 秒后，t=3 出现单秒 22 m/s 尖峰，随即恢复 8 m/s
        #expect(tracker.record(speed: 8.0, at: baseDate.addingTimeInterval(0)) == 0)
        #expect(tracker.record(speed: 8.0, at: baseDate.addingTimeInterval(1)) == 0)
        #expect(tracker.record(speed: 8.0, at: baseDate.addingTimeInterval(2)) == 8.0)
        let afterSpike = tracker.record(speed: 22.0, at: baseDate.addingTimeInterval(3))
        // 3 秒窗口 [0, 3] 均值为 (8+8+8+22)/4 = 11.5 m/s，远低于虚假尖峰 22.0 m/s
        #expect(afterSpike < 12.0)

        // 随后 t=10~13 连续 4 秒维持 16.0 m/s 冲刺
        for sec in 10...13 {
            tracker.record(speed: 16.0, at: baseDate.addingTimeInterval(Double(sec)))
        }
        #expect(abs(tracker.peakSpeed - 16.0) < 1e-6)
    }

    @Test("等红灯停稳期（瞬时或平滑速度 < 0.5 m/s）冻结里程累加，屏蔽 GPS 缓慢漂移偷加幽灵里程")
    func freezesDistanceWhenInstantaneousOrSmoothedSpeedBelowHalfMeterPerSecond() {
        var processor = LocationTelemetryProcessor()
        #expect(processor.configuration.stationarySpeedThreshold == 0.5)

        // 1. 先正常骑行 3 秒（8 m/s）累计 ~24 米
        for sec in 0...3 {
            let res = processor.process(
                makeNorthSample(offsetSeconds: Double(sec), northMeters: Double(sec) * 8.0, dopplerSpeed: 8.0)
            )
            #expect(res.accepted)
        }
        let distanceBeforeStop = processor.totalDistance
        #expect(distanceBeforeStop > 22.0)

        // 2. 刹停等红灯：瞬时速度降至 0.2~0.4 m/s (< 0.5 m/s)，即使 GPS 缓慢漂移超过 8 米，也绝不偷加幽灵里程
        for step in 1...6 {
            let driftedSample = makeNorthSample(
                offsetSeconds: Double(3 + step),
                northMeters: 24.0 + Double(step) * 1.6,
                horizontalAccuracy: 5.0,
                dopplerSpeed: step % 2 == 0 ? 0.35 : 0.15
            )
            let res = processor.process(driftedSample)
            #expect(res.accepted)
            #expect(!res.isMoving)
            #expect(res.distanceDelta == 0)
            #expect(res.totalDistance == distanceBeforeStop)
        }

        // 3. 静止状态下 1 秒后出现单拍低精度微噪（dopplerSpeed = 0.6 m/s 但 speedAccuracy = 4.0 -> 平滑速度仍 < 0.5 m/s），继续冻结里程
        let noisyBlip = LocationTelemetrySample(
            timestamp: baseDate.addingTimeInterval(10),
            latitude: baseLatitude + (35.0 / 110_874.0),
            longitude: baseLongitude,
            gpsAltitude: 20.0,
            horizontalAccuracy: 6.0,
            verticalAccuracy: 6.0,
            dopplerSpeed: 0.6,
            speedAccuracy: 4.0
        )
        let blipRes = processor.process(noisyBlip)
        #expect(blipRes.accepted)
        #expect(blipRes.smoothedSpeed < 0.5)
        #expect(blipRes.distanceDelta == 0)
        #expect(blipRes.totalDistance == distanceBeforeStop)
    }

    @Test("暂停恢复 reanchor 重锚定位置与滤波状态：保留既有里程且绝不把暂停期步行位移计入骑行里程")
    func reanchorsPositionAndKalmanStateOnPauseResumeWithoutLeakingWalkingDistance() {
        var processor = LocationTelemetryProcessor()

        for sec in 0...4 {
            _ = processor.process(
                makeNorthSample(offsetSeconds: Double(sec), northMeters: Double(sec) * 7.0, dopplerSpeed: 7.0)
            )
        }
        let distanceBeforePause = processor.totalDistance
        let peakBeforePause = processor.maxSpeed
        #expect(distanceBeforePause > 26.0)
        #expect(peakBeforePause > 6.5)

        // 模拟自动暂停期间步行 80 米，并在 northMeters = 108m 处重新上车加速至 6 m/s 触发重锚定
        let resumeAnchor = makeNorthSample(offsetSeconds: 180, northMeters: 108.0, dopplerSpeed: 6.0)
        processor.reanchor(at: resumeAnchor, initialSpeed: 6.0)
        #expect(processor.totalDistance == distanceBeforePause)
        #expect(processor.maxSpeed == peakBeforePause)

        // 恢复后下一秒前进 6 米（108 -> 114m）：仅计入 6 米，绝不把暂停期间的 80 米步行位移算进骑行总里程
        let nextSample = makeNorthSample(offsetSeconds: 181, northMeters: 114.0, dopplerSpeed: 6.0)
        let afterResume = processor.process(nextSample)
        #expect(afterResume.accepted)
        #expect(abs(afterResume.distanceDelta - 6.0) < 0.3)
        #expect(abs(afterResume.totalDistance - (distanceBeforePause + 6.0)) < 0.3)

        // 模拟手动暂停后恢复（reanchor(at: nil, initialSpeed: 0)）：远端 300 米处首拍仅作新锚点，distanceDelta == 0
        let distanceBeforeManualPause = processor.totalDistance
        processor.reanchor(at: nil, initialSpeed: 0)
        let firstAfterManual = makeNorthSample(offsetSeconds: 400, northMeters: 420.0, dopplerSpeed: 5.0)
        let manualFirstRes = processor.process(firstAfterManual)
        #expect(manualFirstRes.accepted)
        #expect(manualFirstRes.distanceDelta == 0)
        #expect(manualFirstRes.totalDistance == distanceBeforeManualPause)
    }

    @Test("CoreLocationDriver 代理回调从后台线程触发时安全异步派发至 MainActor，杜绝 assumeIsolated 崩溃")
    @MainActor
    func coreLocationDriverHandlesOffMainThreadDelegateCallbacksSafely() async {
        let driver = CoreLocationDriver()
        let dummyManager = CLLocationManager()
        let sampleLocation = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 31.2304, longitude: 121.4737),
            altitude: 15.0,
            horizontalAccuracy: 5.0,
            verticalAccuracy: 6.0,
            course: 0,
            speed: 7.5,
            timestamp: Date()
        )

        // 从非主线程并发触发三个 CLLocationManagerDelegate 回调，验证绝不发生 MainActor.assumeIsolated trap
        await Task.detached(priority: .userInitiated) {
            driver.locationManagerDidChangeAuthorization(dummyManager)
            driver.locationManager(dummyManager, didUpdateLocations: [sampleLocation])
            driver.locationManager(dummyManager, didFailWithError: CLError(.locationUnknown))
        }.value

        // 让出主线程执行异步派发的处理闭包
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

    @Test("拦截早于开骑时刻的系统缓存旧定位，且首包带噪声多普勒仅建锚点速度严格归零")
    func rejectsCachedLocationBeforeSessionStartAndLocksInitialSampleToZero() {
        let rideStartDate = baseDate
        var processor = LocationTelemetryProcessor()
        processor.reset(minimumTimestamp: rideStartDate)

        // 1. 收到早于开骑时刻 2 秒、携带 3.5 m/s 推车残余速度的系统缓存旧定位 -> 必须被直接拦截
        let staleCached = makeNorthSample(
            offsetSeconds: -2.0,
            northMeters: 0.0,
            horizontalAccuracy: 5.0,
            dopplerSpeed: 3.5
        )
        #expect(!CoreLocationTrackingService.isFreshForSession(staleCached, sessionStartDate: rideStartDate))
        let staleResult = processor.process(staleCached, receivedAt: rideStartDate)
        #expect(!staleResult.accepted)
        #expect(staleResult.rejectionReason == .staleTimestamp)
        #expect(staleResult.smoothedSpeed == 0)
        #expect(staleResult.totalDistance == 0)
        #expect(processor.startAnchorSample == nil)
        #expect(processor.lastAcceptedSample == nil)

        // 2. 允许极小系统时钟容差（-0.3s）并拦截超过容差（-1.0s）的旧点
        let withinTolerance = makeNorthSample(offsetSeconds: -0.3, northMeters: 0.0, dopplerSpeed: 2.2)
        let outsideTolerance = makeNorthSample(offsetSeconds: -1.0, northMeters: 0.0, dopplerSpeed: 2.2)
        #expect(CoreLocationTrackingService.isFreshForSession(withinTolerance, sessionStartDate: rideStartDate))
        #expect(!CoreLocationTrackingService.isFreshForSession(outsideTolerance, sessionStartDate: rideStartDate))

        // 3. 首个合法新定位携带 2.2 m/s 噪声多普勒 -> 仅建立空间起点锚点，速度/距离/极速严格为 0
        let firstFresh = makeNorthSample(
            offsetSeconds: 0.0,
            northMeters: 0.0,
            horizontalAccuracy: 6.0,
            dopplerSpeed: 2.2
        )
        let firstResult = processor.process(firstFresh, receivedAt: rideStartDate)
        #expect(firstResult.accepted)
        #expect(firstResult.smoothedSpeed == 0)
        #expect(firstResult.distanceDelta == 0)
        #expect(firstResult.totalDistance == 0)
        #expect(!firstResult.isMoving)
        #expect(!processor.hasBrokenOutFromStart)
        #expect(processor.startAnchorSample == firstFresh)
        #expect(processor.maxSpeed == 0)
    }

    @Test("原地静止首包带 2.2 m/s 噪点且随后 5 秒在起点 ±5m 反复抖动：速度、里程、极速全程锁定为 0")
    func locksSpeedDistanceAndPeakAtZeroDuringStationaryLaunchDrift() {
        var processor = LocationTelemetryProcessor()
        processor.reset(minimumTimestamp: baseDate)

        let first = makeNorthSample(
            offsetSeconds: 0.0,
            northMeters: 0.0,
            horizontalAccuracy: 6.5,
            dopplerSpeed: 2.2
        )
        let firstRes = processor.process(first, receivedAt: baseDate)
        #expect(firstRes.accepted)
        #expect(firstRes.smoothedSpeed == 0)
        #expect(firstRes.totalDistance == 0)
        #expect(processor.maxSpeed == 0)

        // 随后 5 秒在起点 ±5m 内反复抖动且伴随 1.6~2.8 m/s 噪声多普勒速度，并夹杂一次单点 8.5m 漂移后回弹
        let driftSequence: [(TimeInterval, Double, Double)] = [
            (1.0, 3.8, 2.4),
            (2.0, -4.6, 2.1),
            (3.0, 4.9, 1.8),
            (4.0, -3.5, 2.8),
            (5.0, 4.7, 1.6),
            (6.0, 8.5, 2.5), // 单点飘出 8.5m，缺少连续自洽确认，不得误破冰
            (7.0, 2.0, 1.9), // 立刻弹回起点附近
        ]
        for (sec, meters, noisyDoppler) in driftSequence {
            let sample = makeNorthSample(
                offsetSeconds: sec,
                northMeters: meters,
                horizontalAccuracy: 7.0,
                dopplerSpeed: noisyDoppler
            )
            let res = processor.process(sample, receivedAt: baseDate.addingTimeInterval(sec))
            #expect(res.accepted)
            #expect(res.smoothedSpeed == 0)
            #expect(res.distanceDelta == 0)
            #expect(res.totalDistance == 0)
            #expect(!res.isMoving)
            #expect(!processor.hasBrokenOutFromStart)
            #expect(processor.maxSpeed == 0)
        }
    }

    @Test("真实起步以 5 m/s 连续骑行 2~3 秒内流畅破冰不丢里程，支持踏频加速破冰与红灯静止死区干净归零")
    func breaksOutQuicklyOnRealLaunchSupportsCadenceAssistAndSnapsStationaryDeadzoneToZero() {
        // 1. 常规 GPS 真实 5 m/s (18 km/h) 起步：2 秒内破冰并无损补齐起步 10m 里程
        var processor = LocationTelemetryProcessor()
        processor.reset(minimumTimestamp: baseDate)

        let p0 = makeNorthSample(offsetSeconds: 0, northMeters: 0, horizontalAccuracy: 5.0, dopplerSpeed: 5.0)
        let r0 = processor.process(p0, receivedAt: baseDate)
        #expect(r0.smoothedSpeed == 0)
        #expect(r0.totalDistance == 0)

        let p1 = makeNorthSample(offsetSeconds: 1, northMeters: 5.0, horizontalAccuracy: 5.0, dopplerSpeed: 5.0)
        let r1 = processor.process(p1, receivedAt: baseDate.addingTimeInterval(1))
        #expect(r1.smoothedSpeed == 0)
        #expect(!processor.hasBrokenOutFromStart)

        let p2 = makeNorthSample(offsetSeconds: 2, northMeters: 10.0, horizontalAccuracy: 5.0, dopplerSpeed: 5.0)
        let r2 = processor.process(p2, receivedAt: baseDate.addingTimeInterval(2))
        #expect(r2.accepted)
        #expect(processor.hasBrokenOutFromStart)
        #expect(r2.isMoving)
        #expect(abs(r2.smoothedSpeed - 5.0) < 0.3)
        #expect(abs(r2.totalDistance - 10.0) < 0.3)

        let p3 = makeNorthSample(offsetSeconds: 3, northMeters: 15.0, horizontalAccuracy: 5.0, dopplerSpeed: 5.0)
        let r3 = processor.process(p3, receivedAt: baseDate.addingTimeInterval(3))
        #expect(r3.isMoving)
        #expect(abs(r3.smoothedSpeed - 5.0) < 0.3)
        #expect(abs(r3.totalDistance - 15.0) < 0.4)

        // 2. 常规骑行停在红灯：速度衰减进入 < 0.5 m/s 静止死区后必须干净归零为 0.0，且单拍低精度噪声不引起 0.8~1.4 km/h 抖动
        var finalStopSpeed = r3.smoothedSpeed
        for sec in 4...12 {
            let stopSample = makeNorthSample(
                offsetSeconds: Double(sec),
                northMeters: 15.0,
                horizontalAccuracy: 5.0,
                dopplerSpeed: 0.0
            )
            let stopRes = processor.process(stopSample, receivedAt: baseDate.addingTimeInterval(Double(sec)))
            finalStopSpeed = stopRes.smoothedSpeed
            if !stopRes.isMoving && stopRes.smoothedSpeed < processor.configuration.stationarySpeedThreshold {
                #expect(stopRes.smoothedSpeed == 0)
            }
        }
        #expect(finalStopSpeed == 0)

        let redLightNoise = LocationTelemetrySample(
            timestamp: baseDate.addingTimeInterval(13),
            latitude: baseLatitude + (15.5 / 110_874.0),
            longitude: baseLongitude,
            gpsAltitude: 20.0,
            horizontalAccuracy: 6.0,
            verticalAccuracy: 6.0,
            dopplerSpeed: 0.6,
            speedAccuracy: 4.0
        )
        let noiseRes = processor.process(redLightNoise, receivedAt: baseDate.addingTimeInterval(13))
        #expect(noiseRes.accepted)
        #expect(!noiseRes.isMoving)
        #expect(noiseRes.smoothedSpeed == 0)
        #expect(noiseRes.distanceDelta == 0)

        // 3. 踏频传感器加速破冰：原地空转（位移 1.5m < 4m）不破冰；踩踏 >= 25 RPM 叠加 5m 合理位移立即破冰
        var cadenceProcessor = LocationTelemetryProcessor()
        cadenceProcessor.reset(minimumTimestamp: baseDate)
        _ = cadenceProcessor.process(
            makeNorthSample(offsetSeconds: 0, northMeters: 0, horizontalAccuracy: 5.0, dopplerSpeed: 1.5),
            cadenceRPM: 75
        )
        let idleSpin = cadenceProcessor.process(
            makeNorthSample(offsetSeconds: 1, northMeters: 1.5, horizontalAccuracy: 5.0, dopplerSpeed: 1.5),
            cadenceRPM: 75
        )
        #expect(!cadenceProcessor.hasBrokenOutFromStart)
        #expect(idleSpin.smoothedSpeed == 0)

        let pedalLaunch = cadenceProcessor.process(
            makeNorthSample(offsetSeconds: 2, northMeters: 5.5, horizontalAccuracy: 5.0, dopplerSpeed: 4.0),
            cadenceRPM: 78
        )
        #expect(cadenceProcessor.hasBrokenOutFromStart)
        #expect(pedalLaunch.isMoving)
        #expect(pedalLaunch.smoothedSpeed >= 3.5)
        #expect(abs(pedalLaunch.totalDistance - 5.5) < 0.3)
    }
}

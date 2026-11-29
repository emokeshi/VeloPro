//
//  AutoPauseControllerTests.swift
//  VeloProTests
//
//  Created by Aaron on 11/22/26.
//

import Foundation
import Testing
@testable import VeloPro

@Suite("自动启停滞回防抖与锚点位移控制")
struct AutoPauseControllerTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let baseLatitude = 31.2304
    private let baseLongitude = 121.4737

    private func coord(northMeters: Double) -> GeoCoordinate {
        let deltaLat = northMeters / 110_874.0
        return GeoCoordinate(latitude: baseLatitude + deltaLat, longitude: baseLongitude)
    }

    private func date(at seconds: TimeInterval) -> Date {
        baseDate.addingTimeInterval(seconds)
    }

    @Test("短暂减速低于 3 秒不触发自动暂停，恢复提速后计时清零")
    func ignoresBriefSlowdownShorterThanThreeSeconds() {
        var controller = AutoPauseController(settings: .default)

        // t=0: 正常骑行 (6.0 m/s)
        #expect(
            controller.evaluate(
                currentState: .riding,
                smoothedSpeed: 6.0,
                coordinate: coord(northMeters: 0),
                timestamp: date(at: 0)
            ) == .none
        )

        // t=1, t=2: 连续低于暂停阈值 (3.0 km/h ≈ 0.833 m/s)，但仅持续 1 秒 (< 3s)
        #expect(
            controller.evaluate(
                currentState: .riding,
                smoothedSpeed: 0.5,
                coordinate: coord(northMeters: 1),
                timestamp: date(at: 1)
            ) == .none
        )
        #expect(
            controller.evaluate(
                currentState: .riding,
                smoothedSpeed: 0.4,
                coordinate: coord(northMeters: 1.4),
                timestamp: date(at: 2)
            ) == .none
        )

        // t=3: 重新提速 >= 阈值，防抖计时应被清零
        #expect(
            controller.evaluate(
                currentState: .riding,
                smoothedSpeed: 2.0,
                coordinate: coord(northMeters: 3.4),
                timestamp: date(at: 3)
            ) == .none
        )

        // t=4, t=5: 再次减速 1 秒 (< 3s)，不能与之前累计相加触发暂停
        #expect(
            controller.evaluate(
                currentState: .riding,
                smoothedSpeed: 0.3,
                coordinate: coord(northMeters: 3.6),
                timestamp: date(at: 4)
            ) == .none
        )
        #expect(
            controller.evaluate(
                currentState: .riding,
                smoothedSpeed: 0.3,
                coordinate: coord(northMeters: 3.8),
                timestamp: date(at: 5)
            ) == .none
        )
    }

    @Test("持续低速满 3 秒触发自动暂停并记录停车锚点；原地超速但位移 < 8m 不误恢复，离开锚点达标后恢复")
    func requiresSustainedLowSpeedToPauseAndDistancePlusSpeedToResume() {
        let settings = RideSettings(
            autoPauseSpeedThresholdKmh: 3.0,
            autoResumeSpeedThresholdKmh: 5.0,
            autoPauseDelaySeconds: 3.0,
            autoResumeDistanceMeters: 8.0
        )
        var controller = AutoPauseController(settings: settings)
        let stopPoint = coord(northMeters: 100)

        // t=1s 开始低于阈值 0.833 m/s，持续至 t=4s (满 3 秒)
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.5, coordinate: stopPoint, timestamp: date(at: 1)) == .none)
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.4, coordinate: stopPoint, timestamp: date(at: 2)) == .none)
        #expect(controller.evaluate(currentState: .riding, smoothedSpeed: 0.2, coordinate: stopPoint, timestamp: date(at: 3)) == .none)

        let pauseTransition = controller.evaluate(
            currentState: .riding,
            smoothedSpeed: 0.2,
            coordinate: stopPoint,
            timestamp: date(at: 4)
        )
        #expect(pauseTransition == .autoPause(anchor: stopPoint))
        #expect(controller.pauseAnchor == stopPoint)

        // 原地 GPS 速度漂移达 2.5 m/s (9 km/h) 且持续超过 2 秒，但距离锚点仅 5 米 (< 8 米)：禁止恢复
        let driftPoint = coord(northMeters: 105)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.5, coordinate: driftPoint, timestamp: date(at: 5)) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.5, coordinate: driftPoint, timestamp: date(at: 6)) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.5, coordinate: driftPoint, timestamp: date(at: 7)) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.5, coordinate: driftPoint, timestamp: date(at: 8)) == .none)

        // t=9s 处于滞回区间 (1.0 m/s = 3.6 km/h，高于暂停阈值但低于恢复阈值 5 km/h)，重置恢复计时
        let farPoint = coord(northMeters: 110) // 距锚点 10m >= 8m
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 1.0, coordinate: farPoint, timestamp: date(at: 9)) == .none)

        // t=10s 速度达到恢复阈值 (2.0 m/s = 7.2 km/h)，开始 2 秒防抖
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.0, coordinate: farPoint, timestamp: date(at: 10)) == .none)
        #expect(controller.evaluate(currentState: .autoPaused, smoothedSpeed: 2.0, coordinate: farPoint, timestamp: date(at: 11)) == .none)

        // t=12s 满足“连续 2 秒高于恢复阈值”且“离开锚点 >= 8 米”，触发自动恢复
        let resumeTransition = controller.evaluate(
            currentState: .autoPaused,
            smoothedSpeed: 2.2,
            coordinate: farPoint,
            timestamp: date(at: 12)
        )
        #expect(resumeTransition == .autoResume)
        #expect(controller.pauseAnchor == nil)
    }

    @Test("手动暂停优先级最高，高速度与远位移绝不触发自动恢复")
    func neverAutoResumesFromManualPause() {
        var controller = AutoPauseController(settings: .default)

        for second in 0...10 {
            let transition = controller.evaluate(
                currentState: .manualPaused,
                smoothedSpeed: 8.0,
                coordinate: coord(northMeters: Double(second * 10)),
                timestamp: date(at: TimeInterval(second))
            )
            #expect(transition == .none)
        }
    }

    @Test("关闭自动启停开关时始终返回 none")
    func doesNothingWhenAutoPauseDisabled() {
        let settings = RideSettings(isAutoPauseEnabled: false)
        var controller = AutoPauseController(settings: settings)

        for second in 0...6 {
            let transition = controller.evaluate(
                currentState: .riding,
                smoothedSpeed: 0.0,
                coordinate: coord(northMeters: 0),
                timestamp: date(at: TimeInterval(second))
            )
            #expect(transition == .none)
        }
    }
}

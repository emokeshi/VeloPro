//
//  RouteSmoothingTests.swift
//  VeloProTests
//
//  验证轨迹显示层轻度平滑纯逻辑算法：
//  - 严格保留起终点坐标
//  - 消除折线生硬锯齿拐角
//  - 点数小于 3 时安全原样返回
//

import CoreLocation
import Foundation
import Testing
@testable import VeloPro

@Suite("轨迹显示层轻度平滑算法")
struct RouteSmoothingTests {
    @Test("点数少于 3 时原样返回不崩溃")
    func handlesSmallPointCounts() {
        let empty: [CLLocationCoordinate2D] = []
        #expect(RouteSmoothing.smooth(empty).isEmpty)

        let single = [CLLocationCoordinate2D(latitude: 31.0, longitude: 121.0)]
        let smoothedSingle = RouteSmoothing.smooth(single)
        #expect(smoothedSingle.count == 1)
        #expect(smoothedSingle[0].latitude == 31.0)
        #expect(smoothedSingle[0].longitude == 121.0)

        let pair = [
            CLLocationCoordinate2D(latitude: 31.0, longitude: 121.0),
            CLLocationCoordinate2D(latitude: 31.1, longitude: 121.1),
        ]
        let smoothedPair = RouteSmoothing.smooth(pair)
        #expect(smoothedPair.count == 2)
        #expect(smoothedPair[0].latitude == 31.0)
        #expect(smoothedPair[1].latitude == 31.1)
    }

    @Test("严格保留起终点坐标且平滑拐角中间点")
    func strictlyPreservesEndpointsAndSmoothsCorners() {
        let coords = [
            CLLocationCoordinate2D(latitude: 0.0, longitude: 0.0),
            CLLocationCoordinate2D(latitude: 0.0, longitude: 2.0),
            CLLocationCoordinate2D(latitude: 2.0, longitude: 2.0),
        ]

        let smoothed = RouteSmoothing.smooth(coords)
        #expect(smoothed.count == 3)

        // 起点与终点严格保留
        #expect(smoothed.first?.latitude == 0.0)
        #expect(smoothed.first?.longitude == 0.0)
        #expect(smoothed.last?.latitude == 2.0)
        #expect(smoothed.last?.longitude == 2.0)

        // 中间直角拐角被切角平滑：prev=0.0, curr=0.0, next=2.0 -> lat: 0.25*0 + 0.5*0 + 0.25*2 = 0.5
        // prev=0.0, curr=2.0, next=2.0 -> lon: 0.25*0 + 0.5*2 + 0.25*2 = 1.5
        #expect(smoothed[1].latitude == 0.5)
        #expect(smoothed[1].longitude == 1.5)
    }
}

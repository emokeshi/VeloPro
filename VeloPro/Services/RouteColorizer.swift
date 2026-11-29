//
//  RouteColorizer.swift
//  VeloPro
//
//  苹果原生风格轨迹彩色渐变着色引擎（纯逻辑，支持并发安全与单元测试）：
//  - 支持速度着色（5%~95% 分位数鲁棒归一化）与心率着色（基于 maxHeartRate 与 Z1~Z5 区间平滑过渡）
//  - 低速/低心率清浅明亮 -> 中速/节奏饱满鲜明 -> 高速/极限深邃浓郁（相对亮度严格单调递减）
//  - 无心率数据时自动优雅回退为速度着色
//

import CoreLocation
import Foundation
import SwiftUI
import UIKit

/// 轨迹着色模式。
nonisolated enum RouteColorMode: String, CaseIterable, Identifiable, Sendable, Hashable {
    /// 速度色阶（默认）。
    case speed
    /// 心率色阶（基于最大心率与 Z1~Z5 区间）。
    case heartRate
    /// 经典单色骑行橙（Strava 风格）。
    case classicOrange

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .speed: "速度色阶"
        case .heartRate: "心率色阶"
        case .classicOrange: "经典骑行橙"
        }
    }

    var legendLowLabel: String {
        switch self {
        case .speed: "慢"
        case .heartRate: "低"
        case .classicOrange: ""
        }
    }

    var legendHighLabel: String {
        switch self {
        case .speed: "快"
        case .heartRate: "高"
        case .classicOrange: ""
        }
    }
}

/// 平台无关的 RGBA 颜色值（Sendable，便于纯逻辑计算与单元测试验证亮度单调性）。
nonisolated struct RouteRGBA: Sendable, Equatable, Hashable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0.0), 1.0)
        self.green = min(max(green, 0.0), 1.0)
        self.blue = min(max(blue, 0.0), 1.0)
        self.alpha = min(max(alpha, 0.0), 1.0)
    }

    /// ITU-R BT.709 相对亮度近似值（值越小视觉越深邃浓郁）。
    var relativeLuminance: Double {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    var swiftUIColor: Color {
        Color(red: red, green: green, blue: blue, opacity: alpha)
    }

    static func interpolate(from lhs: RouteRGBA, to rhs: RouteRGBA, t: Double) -> RouteRGBA {
        let clamped = min(max(t.isFinite ? t : 0.0, 0.0), 1.0)
        return RouteRGBA(
            red: lhs.red + (rhs.red - lhs.red) * clamped,
            green: lhs.green + (rhs.green - lhs.green) * clamped,
            blue: lhs.blue + (rhs.blue - lhs.blue) * clamped,
            alpha: lhs.alpha + (rhs.alpha - lhs.alpha) * clamped
        )
    }
}

/// `MKGradientPolylineRenderer` 与图例条直接使用的位置色标。
nonisolated struct RouteGradientStop: Sendable, Equatable {
    /// 沿轨迹几何弧长的归一化位置（`0.0 ... 1.0`）。
    let location: Double
    let color: RouteRGBA
}

/// 供原生 GPU 矢量 `MapPolyline` 连续分色渲染使用的重叠微段（相邻微段共享 1 个衔接点）。
nonisolated struct RouteColorSegment: Identifiable, Sendable {
    let id: Int
    let coordinates: [CLLocationCoordinate2D]
    let color: RouteRGBA
}

/// 带有归一化强度与目标颜色的采样轨迹点。
nonisolated struct ColoredRouteSample: Sendable, Equatable {
    let latitude: Double
    let longitude: Double
    /// 沿轨迹几何弧长的归一化位置（`0.0 ... 1.0`）。
    let location: Double
    /// 归一化强度（`0.0` 最低， `1.0` 最高）。
    let normalizedIntensity: Double
    let color: RouteRGBA

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// 轨迹彩色渐变计算结果快照。
nonisolated struct ColoredRouteGradient: Sendable, Equatable {
    let requestedMode: RouteColorMode
    let effectiveMode: RouteColorMode
    let hasHeartRateData: Bool
    let samples: [ColoredRouteSample]
    let gradientStops: [RouteGradientStop]

    static func empty(requestedMode: RouteColorMode = .speed) -> ColoredRouteGradient {
        ColoredRouteGradient(
            requestedMode: requestedMode,
            effectiveMode: .speed,
            hasHeartRateData: false,
            samples: [],
            gradientStops: []
        )
    }
}

/// 纯逻辑轨迹着色与平滑色阶引擎。
nonisolated enum RouteColorizer: Sendable {
    /// 速度色阶：清浅蓝绿 -> 明黄琥珀 -> 活力骑行橙 -> 炽烈鲜红 -> 深邃炽红。
    /// 相对亮度严格单调递减（0.755 -> 0.741 -> 0.534 -> 0.318 -> 0.163），速度越快颜色越深越醒目。
    private static let speedPalette: [(location: Double, color: RouteRGBA)] = [
        (0.00, RouteRGBA(red: 0.36, green: 0.88, blue: 0.68)),
        (0.28, RouteRGBA(red: 0.95, green: 0.74, blue: 0.14)),
        (0.55, RouteRGBA(red: 0.98, green: 0.45, blue: 0.06)),
        (0.80, RouteRGBA(red: 0.88, green: 0.17, blue: 0.13)),
        (1.00, RouteRGBA(red: 0.60, green: 0.04, blue: 0.10)),
    ]

    /// 心率色阶：Z1 清浅蓝 -> Z2 明快绿 -> Z3 节奏橙 -> Z4 阈值鲜红 -> Z5 极限深红。
    /// 相对亮度严格单调递减（0.701 -> 0.653 -> 0.553 -> 0.320 -> 0.161）。
    private static let heartRatePalette: [(location: Double, color: RouteRGBA)] = [
        (0.00, RouteRGBA(red: 0.42, green: 0.76, blue: 0.95)),
        (0.30, RouteRGBA(red: 0.30, green: 0.78, blue: 0.44)),
        (0.55, RouteRGBA(red: 0.96, green: 0.48, blue: 0.08)),
        (0.80, RouteRGBA(red: 0.88, green: 0.17, blue: 0.16)),
        (1.00, RouteRGBA(red: 0.58, green: 0.04, blue: 0.12)),
    ]

    /// 速度分位区间最小有效跨度（m/s），避免几乎匀速巡航时因微弱 GPS 速度抖动导致全色域跳变。
    private static let minimumSpeedNormalizationSpan: Double = 2.0
    /// 最低有效骑行速度阈值（m/s），全 0 或极低速静止轨迹归入低速清浅色，绝不涂成高速红。
    private static let minimumMeaningfulCyclingSpeed: Double = 1.5

    /// 判断轨迹点序列是否包含有效心率数据。
    static func hasHeartRateData(in points: [TrackPoint]) -> Bool {
        points.contains { point in
            guard let hr = point.heartRate else { return false }
            return hr > 0
        }
    }

    /// 计算升序数组在分位点 `p`（`0.0...1.0`）处的线性插值分位数。
    static func quantile(of sortedValues: [Double], p: Double) -> Double {
        guard !sortedValues.isEmpty else { return 0.0 }
        let clampedP = min(max(p.isFinite ? p : 0.0, 0.0), 1.0)
        if sortedValues.count == 1 {
            return sortedValues[0]
        }
        let position = clampedP * Double(sortedValues.count - 1)
        let lowerIndex = Int(floor(position))
        let upperIndex = min(sortedValues.count - 1, Int(ceil(position)))
        if lowerIndex == upperIndex {
            return sortedValues[lowerIndex]
        }
        let weight = position - Double(lowerIndex)
        return sortedValues[lowerIndex] + (sortedValues[upperIndex] - sortedValues[lowerIndex]) * weight
    }

    /// 使用 5%~95% 分位数对单次骑行速度序列执行鲁棒归一化（结果域 `0.0...1.0`）。
    static func normalizeSpeeds(_ speeds: [Double]) -> [Double] {
        guard !speeds.isEmpty else { return [] }

        let validSpeeds = speeds
            .filter { $0.isFinite && $0 >= 0 }
            .sorted()

        guard !validSpeeds.isEmpty else {
            return Array(repeating: 0.1, count: speeds.count)
        }

        let p05 = quantile(of: validSpeeds, p: 0.05)
        let p95 = quantile(of: validSpeeds, p: 0.95)
        let span = p95 - p05

        if p95 < minimumMeaningfulCyclingSpeed {
            return Array(repeating: 0.1, count: speeds.count)
        }

        if span < 1e-6 {
            return Array(repeating: 0.5, count: speeds.count)
        }

        if span < minimumSpeedNormalizationSpan {
            let mid = (p05 + p95) * 0.5
            let low = mid - minimumSpeedNormalizationSpan * 0.5
            return speeds.map { raw in
                let safe = raw.isFinite ? max(0, raw) : mid
                return min(max((safe - low) / minimumSpeedNormalizationSpan, 0.0), 1.0)
            }
        }

        return speeds.map { raw in
            let safe = raw.isFinite ? max(0, raw) : p05
            return min(max((safe - p05) / span, 0.0), 1.0)
        }
    }

    /// 基于 Karvonen 储备心率法（HRR）与 Z1~Z5 区间将心率值平滑归一化至 `0.0...1.0`。
    /// - 映射锚点：50% HRR -> 0.0（Z1 低强度），65% HRR -> 0.30（Z2），75% HRR -> 0.55（Z3），85% HRR -> 0.80（Z4），95%+ HRR -> 1.0（Z5 极限）。
    static func normalizeHeartRate(
        _ heartRate: Double,
        maxHeartRate: Int,
        restingHeartRate: Int = RideSettings.default.restingHeartRate
    ) -> Double {
        let safeMaxHR = max(100, maxHeartRate)
        let safeRestHR = min(max(30, restingHeartRate), safeMaxHR - 1)
        let hrr = Double(max(1, safeMaxHR - safeRestHR))
        let safeHR = heartRate.isFinite ? max(0, heartRate) : 0
        let ratio = (safeHR - Double(safeRestHR)) / hrr

        let anchors: [(ratio: Double, normalized: Double)] = [
            (0.50, 0.00),
            (0.65, 0.30),
            (0.75, 0.55),
            (0.85, 0.80),
            (0.95, 1.00),
        ]

        if ratio <= anchors[0].ratio {
            return 0.0
        }
        if ratio >= anchors[anchors.count - 1].ratio {
            return 1.0
        }

        for index in 1..<anchors.count {
            let prev = anchors[index - 1]
            let next = anchors[index]
            if ratio <= next.ratio {
                let localT = (ratio - prev.ratio) / max(1e-6, next.ratio - prev.ratio)
                return prev.normalized + (next.normalized - prev.normalized) * localT
            }
        }
        return 1.0
    }

    /// 经典单色骑行橙（`#FC4C02`）。
    static let classicOrangeRGBA = RouteRGBA(red: 252.0 / 255.0, green: 76.0 / 255.0, blue: 2.0 / 255.0)

    /// 将归一化强度 `t`（`0.0...1.0`）平滑映射为对应着色模式的 RGBA 颜色。
    static func color(forNormalized t: Double, mode: RouteColorMode) -> RouteRGBA {
        if mode == .classicOrange {
            return classicOrangeRGBA
        }
        let clamped = min(max(t.isFinite ? t : 0.0, 0.0), 1.0)
        let palette = mode == .speed ? speedPalette : heartRatePalette

        if clamped <= palette[0].location {
            return palette[0].color
        }
        if clamped >= palette[palette.count - 1].location {
            return palette[palette.count - 1].color
        }

        for index in 1..<palette.count {
            let prev = palette[index - 1]
            let next = palette[index]
            if clamped <= next.location {
                let segmentSpan = max(1e-6, next.location - prev.location)
                let localT = (clamped - prev.location) / segmentSpan
                return RouteRGBA.interpolate(from: prev.color, to: next.color, t: localT)
            }
        }
        return palette[palette.count - 1].color
    }

    /// 返回图例渐变条使用的有序色标数组。
    static func legendColors(for mode: RouteColorMode) -> [RouteRGBA] {
        switch mode {
        case .speed:
            return speedPalette.map(\.color)
        case .heartRate:
            return heartRatePalette.map(\.color)
        case .classicOrange:
            return [classicOrangeRGBA, classicOrangeRGBA]
        }
    }

    /// 为轨迹点序列构建完整的彩色渐变采样与 `MKGradientPolylineRenderer` 色标集合。
    static func buildGradient(
        from points: [TrackPoint],
        mode: RouteColorMode = .speed,
        maxHeartRate: Int = RideSettings.default.maxHeartRate,
        restingHeartRate: Int = RideSettings.default.restingHeartRate,
        maxRoutePoints: Int = 1_200,
        maxStops: Int = 180
    ) -> ColoredRouteGradient {
        let validPoints = points.filter { $0.latitude.isFinite && $0.longitude.isFinite }
        guard !validPoints.isEmpty else {
            return .empty(requestedMode: mode)
        }

        let hrAvailable = hasHeartRateData(in: validPoints)
        let effectiveMode: RouteColorMode = switch mode {
        case .speed:
            .speed
        case .heartRate:
            hrAvailable ? .heartRate : .speed
        case .classicOrange:
            .classicOrange
        }

        // 均匀抽稀过长轨迹以维持地图与快照渲染 120Hz 流畅，严格保留首尾点
        let sampledPoints = downsamplePoints(validPoints, maxPoints: max(2, maxRoutePoints))
        let arcLocations = computeArcLengthLocations(for: sampledPoints)

        let rawNormalized: [Double]
        switch effectiveMode {
        case .speed:
            rawNormalized = normalizeSpeeds(sampledPoints.map(\.speed))
        case .heartRate:
            let interpolatedHR = fillMissingHeartRates(in: sampledPoints)
            rawNormalized = interpolatedHR.map {
                normalizeHeartRate($0, maxHeartRate: maxHeartRate, restingHeartRate: restingHeartRate)
            }
        case .classicOrange:
            rawNormalized = Array(repeating: 0.5, count: sampledPoints.count)
        }

        let smoothed = smoothNormalizedValues(rawNormalized)

        var samples: [ColoredRouteSample] = []
        samples.reserveCapacity(sampledPoints.count)
        for index in sampledPoints.indices {
            let point = sampledPoints[index]
            let intensity = smoothed[index]
            let rgba = color(forNormalized: intensity, mode: effectiveMode)
            samples.append(
                ColoredRouteSample(
                    latitude: point.latitude,
                    longitude: point.longitude,
                    location: arcLocations[index],
                    normalizedIntensity: intensity,
                    color: rgba
                )
            )
        }

        let stops = buildGradientStops(from: samples, maxStops: max(2, maxStops))

        return ColoredRouteGradient(
            requestedMode: mode,
            effectiveMode: effectiveMode,
            hasHeartRateData: hrAvailable,
            samples: samples,
            gradientStops: stops
        )
    }

    /// 将完整平滑坐标序列切分为约 60~100 段首尾重叠 1 点的连续矢量微段，供 SwiftUI `MapPolyline` GPU 实时矢量渲染。
    static func buildColorSegments(
        from gradient: ColoredRouteGradient,
        coordinates: [CLLocationCoordinate2D],
        targetSegmentCount: Int = 80
    ) -> [RouteColorSegment] {
        let count = min(gradient.samples.count, coordinates.count)
        guard count >= 2 else { return [] }

        let maxSegments = count - 1
        let clampedTarget = min(max(targetSegmentCount, 1), 100)
        let segmentCount = min(maxSegments, clampedTarget)

        var segments: [RouteColorSegment] = []
        segments.reserveCapacity(segmentCount)

        for segmentIndex in 0..<segmentCount {
            let startIdx = (segmentIndex * maxSegments) / segmentCount
            let endIdx = ((segmentIndex + 1) * maxSegments) / segmentCount
            guard endIdx > startIdx else { continue }

            let sliceCoords = Array(coordinates[startIdx...endIdx])
            var intensitySum = 0.0
            for idx in startIdx...endIdx {
                intensitySum += gradient.samples[idx].normalizedIntensity
            }
            let avgIntensity = intensitySum / Double(endIdx - startIdx + 1)
            let segmentColor = color(forNormalized: avgIntensity, mode: gradient.effectiveMode)

            segments.append(
                RouteColorSegment(
                    id: segmentIndex,
                    coordinates: sliceCoords,
                    color: segmentColor
                )
            )
        }

        return segments
    }

    // MARK: - 内部纯逻辑辅助方法

    private static func downsamplePoints(_ points: [TrackPoint], maxPoints: Int) -> [TrackPoint] {
        guard points.count > maxPoints, maxPoints >= 2 else {
            return points
        }
        var result: [TrackPoint] = []
        result.reserveCapacity(maxPoints)
        let lastIndex = points.count - 1
        for i in 0..<maxPoints {
            let sourceIndex = Int((Double(i) * Double(lastIndex) / Double(maxPoints - 1)).rounded())
            let clampedIndex = min(max(sourceIndex, 0), lastIndex)
            result.append(points[clampedIndex])
        }
        return result
    }

    /// 按相邻两点球面几何距离计算每个点在折线上的归一化弧长位置（`0.0 ... 1.0`），与 `MKGradientPolylineRenderer` 对齐。
    private static func computeArcLengthLocations(for points: [TrackPoint]) -> [Double] {
        guard points.count > 1 else {
            return points.isEmpty ? [] : [0.0]
        }

        var cumulative: [Double] = [0.0]
        cumulative.reserveCapacity(points.count)
        var totalDistance: Double = 0.0

        for index in 1..<points.count {
            let prev = points[index - 1]
            let curr = points[index]
            let segment = approximateDistanceMeters(
                lat1: prev.latitude,
                lon1: prev.longitude,
                lat2: curr.latitude,
                lon2: curr.longitude
            )
            totalDistance += max(0.0, segment)
            cumulative.append(totalDistance)
        }

        if totalDistance <= 1e-6 {
            let denom = Double(points.count - 1)
            return points.indices.map { Double($0) / denom }
        }

        return cumulative.map { min(max($0 / totalDistance, 0.0), 1.0) }
    }

    /// 轻量 Haversine 球面距离（米），纯数学计算无 CoreLocation 对象分配开销。
    private static func approximateDistanceMeters(
        lat1: Double,
        lon1: Double,
        lat2: Double,
        lon2: Double
    ) -> Double {
        let earthRadius = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let rLat1 = lat1 * .pi / 180.0
        let rLat2 = lat2 * .pi / 180.0

        let sinLat = sin(dLat * 0.5)
        let sinLon = sin(dLon * 0.5)
        let a = sinLat * sinLat + cos(rLat1) * cos(rLat2) * sinLon * sinLon
        let c = 2.0 * atan2(sqrt(min(1.0, max(0.0, a))), sqrt(max(0.0, 1.0 - a)))
        return earthRadius * c
    }

    /// 对零星缺失的心率点做线性前后插值，避免轨迹中途出现视觉断层。
    private static func fillMissingHeartRates(in points: [TrackPoint]) -> [Double] {
        var validIndices: [Int] = []
        validIndices.reserveCapacity(points.count)
        for (idx, point) in points.enumerated() {
            if let hr = point.heartRate, hr > 0 {
                validIndices.append(idx)
            }
        }
        guard !validIndices.isEmpty else {
            return Array(repeating: 0.0, count: points.count)
        }

        var filled = Array(repeating: 0.0, count: points.count)
        var cursor = 0

        for idx in points.indices {
            if let hr = points[idx].heartRate, hr > 0 {
                filled[idx] = Double(hr)
                while cursor + 1 < validIndices.count && validIndices[cursor + 1] <= idx {
                    cursor += 1
                }
                continue
            }

            let firstValid = validIndices[0]
            let lastValid = validIndices[validIndices.count - 1]

            if idx <= firstValid {
                filled[idx] = Double(points[firstValid].heartRate ?? 0)
            } else if idx >= lastValid {
                filled[idx] = Double(points[lastValid].heartRate ?? 0)
            } else {
                while cursor + 1 < validIndices.count && validIndices[cursor + 1] < idx {
                    cursor += 1
                }
                let leftIdx = validIndices[cursor]
                let rightIdx = validIndices[min(cursor + 1, validIndices.count - 1)]
                let leftHR = Double(points[leftIdx].heartRate ?? 0)
                let rightHR = Double(points[rightIdx].heartRate ?? 0)
                let span = Double(max(1, rightIdx - leftIdx))
                let fraction = Double(idx - leftIdx) / span
                filled[idx] = leftHR + (rightHR - leftHR) * fraction
            }
        }

        return filled
    }

    /// 轻度三角核平滑（`[0.2, 0.6, 0.2]`），消除单秒微弱毛刺同时严格保留单调趋势与端点强度。
    private static func smoothNormalizedValues(_ values: [Double]) -> [Double] {
        guard values.count >= 3 else { return values }
        var result = values
        for index in 1..<(values.count - 1) {
            let smoothed = values[index - 1] * 0.2 + values[index] * 0.6 + values[index + 1] * 0.2
            result[index] = min(max(smoothed, 0.0), 1.0)
        }
        return result
    }

    /// 将彩色采样压缩为严格单调递增（`0.0 ... 1.0`）的渐变色标数组，供 `MKGradientPolylineRenderer` 使用。
    private static func buildGradientStops(
        from samples: [ColoredRouteSample],
        maxStops: Int
    ) -> [RouteGradientStop] {
        guard !samples.isEmpty else { return [] }
        if samples.count == 1 {
            return [RouteGradientStop(location: 0.0, color: samples[0].color)]
        }

        let targetCount = min(samples.count, max(2, maxStops))
        let lastIndex = samples.count - 1
        var rawStops: [RouteGradientStop] = []
        rawStops.reserveCapacity(targetCount)

        for i in 0..<targetCount {
            let idx: Int
            if i == 0 {
                idx = 0
            } else if i == targetCount - 1 {
                idx = lastIndex
            } else {
                idx = Int((Double(i) * Double(lastIndex) / Double(targetCount - 1)).rounded())
            }
            let sample = samples[min(max(idx, 0), lastIndex)]
            let loc: Double = if i == 0 {
                0.0
            } else if i == targetCount - 1 {
                1.0
            } else {
                sample.location
            }
            rawStops.append(RouteGradientStop(location: loc, color: sample.color))
        }

        // 去重并确保 location 严格递增，防止 MKGradientPolylineRenderer 因重复位置丢弃渐变
        var strictStops: [RouteGradientStop] = []
        strictStops.reserveCapacity(rawStops.count)
        let epsilon = 1e-5

        for stop in rawStops {
            if let last = strictStops.last {
                if stop.location <= last.location + epsilon {
                    if stop.location >= 1.0 - epsilon {
                        // 用终点色覆盖最后一个接近 1.0 的点，保证末尾必为 1.0
                        if strictStops.count >= 2 {
                            strictStops[strictStops.count - 1] = RouteGradientStop(location: 1.0, color: stop.color)
                        }
                    }
                    continue
                }
            }
            strictStops.append(stop)
        }

        if strictStops.count == 1 {
            strictStops.append(RouteGradientStop(location: 1.0, color: samples[lastIndex].color))
        } else if let last = strictStops.last, last.location < 1.0 {
            strictStops[strictStops.count - 1] = RouteGradientStop(location: 1.0, color: last.color)
        }

        return strictStops
    }
}

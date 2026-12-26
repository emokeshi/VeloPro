//
//  RideAnalyticsProcessor.swift
//  VeloPro
//
//  纯逻辑骑行数据分析引擎：
//  - ChartDownsampler：保留首尾与局部极值的 Min-Max 分桶降采样器
//  - ChartElevationScale：海拔剖面与主指标曲线双层归一化映射器
//  - RideSplitCalculator：基于累计距离的每公里分段统计器（支持末段非整公里与边界线性插值）
//  - HeartRateZoneAnalyzer：Z1~Z5 心率区间时长与占比归一化计算器
//

import CoreLocation
import Foundation

// MARK: - 分析图表指标枚举

/// 骑行详情页独立实心面积图与分析图表支持的指标类型。
nonisolated enum RideChartMetric: String, CaseIterable, Identifiable, Sendable, Hashable {
    case speed
    case heartRate
    case power
    case cadence
    case altitude

    var id: String { rawValue }

    var title: String {
        switch self {
        case .speed: "速度"
        case .heartRate: "心率"
        case .power: "功率"
        case .cadence: "踏频"
        case .altitude: "海拔"
        }
    }

    var unit: String {
        switch self {
        case .speed: "km/h"
        case .heartRate: "bpm"
        case .power: "W"
        case .cadence: "RPM"
        case .altitude: "m"
        }
    }

    /// 从轨迹点提取当前指标的展示数值（单位与 `unit` 一致）。
    func value(from point: TrackPoint) -> Double? {
        switch self {
        case .speed:
            let kmh = point.speed * 3.6
            return kmh.isFinite ? max(0, kmh) : 0
        case .heartRate:
            return point.heartRate.map(Double.init)
        case .power:
            if point.cadence == 0 {
                return 0
            }
            return point.estimatedPower.isFinite ? max(0, point.estimatedPower) : 0
        case .cadence:
            guard let rpm = point.cadence,
                  rpm >= 0,
                  Double(rpm) <= CadenceMetricsProcessor.maxValidRPM else {
                return nil
            }
            return Double(rpm)
        case .altitude:
            return point.altitude.isFinite ? point.altitude : nil
        }
    }
}

// MARK: - Min-Max 局部极值降采样器

/// 面向 Swift Charts 120Hz 交互滑动的高性能轨迹降采样器。
/// 将数万级原始轨迹点压缩至约 240~300 点，严格保留首尾点、单调顺序以及各分桶内的局部极大/极小值。
nonisolated enum ChartDownsampler: Sendable {
    static let defaultMaxPoints: Int = 260

    /// 按自定义指标提取器对轨迹点进行 Min-Max 分桶降采样。
    /// - Parameters:
    ///   - points: 原始轨迹切片数组。
    ///   - maxPoints: 目标最大输出点数（默认 260）。
    ///   - value: 局部极值判定指标提取器；若某分桶内全部返回 `nil`，回退至海拔极值以保持海拔剖面连续。
    /// - Returns: 点数不超过 `maxPoints` 且保留首尾与局部极值的有序子集。
    static func downsample(
        _ points: [TrackPoint],
        maxPoints: Int = defaultMaxPoints,
        value: (TrackPoint) -> Double? = { $0.speed }
    ) -> [TrackPoint] {
        guard !points.isEmpty, maxPoints > 0 else {
            return []
        }
        if maxPoints == 1 {
            return [points[0]]
        }
        if points.count <= maxPoints {
            return points
        }

        let lastIndex = points.count - 1
        let interiorBudget = maxPoints - 2
        if interiorBudget <= 0 {
            return [points[0], points[lastIndex]]
        }

        if interiorBudget == 1 {
            return [points[0], points[points.count / 2], points[lastIndex]]
        }

        let interiorCount = points.count - 2
        let bucketCount = max(1, interiorBudget / 2)

        var result: [TrackPoint] = []
        result.reserveCapacity(maxPoints)
        result.append(points[0])

        for bucket in 0..<bucketCount {
            let start = 1 + (bucket * interiorCount) / bucketCount
            let end = min(lastIndex, 1 + ((bucket + 1) * interiorCount) / bucketCount)
            guard start < end else { continue }

            var minIndex: Int?
            var maxIndex: Int?
            var minVal = Double.infinity
            var maxVal = -Double.infinity

            for idx in start..<end {
                if let candidate = value(points[idx]), candidate.isFinite {
                    if candidate < minVal {
                        minVal = candidate
                        minIndex = idx
                    }
                    if candidate > maxVal {
                        maxVal = candidate
                        maxIndex = idx
                    }
                }
            }

            // 当该分桶内主指标全缺失（例如心率断流）时，回退至海拔局部极值以维持背景剖面形状
            if minIndex == nil || maxIndex == nil {
                var altMinIdx = start
                var altMaxIdx = start
                var altMin = points[start].altitude
                var altMax = points[start].altitude
                for idx in (start + 1)..<end {
                    let alt = points[idx].altitude
                    if alt.isFinite {
                        if alt < altMin {
                            altMin = alt
                            altMinIdx = idx
                        }
                        if alt > altMax {
                            altMax = alt
                            altMaxIdx = idx
                        }
                    }
                }
                minIndex = altMinIdx
                maxIndex = altMaxIdx
            }

            if let lo = minIndex, let hi = maxIndex {
                if lo == hi {
                    result.append(points[lo])
                } else if lo < hi {
                    result.append(points[lo])
                    result.append(points[hi])
                } else {
                    result.append(points[hi])
                    result.append(points[lo])
                }
            }
        }

        result.append(points[lastIndex])
        return result
    }

    /// 按图表指标枚举执行降采样。
    static func downsample(
        _ points: [TrackPoint],
        metric: RideChartMetric,
        maxPoints: Int = defaultMaxPoints
    ) -> [TrackPoint] {
        downsample(points, maxPoints: maxPoints) { metric.value(from: $0) }
    }

    /// 按累计距离（km）查找最邻近的轨迹点，用于图表手势滑动与地图游标实时联动。
    static func nearestPoint(
        in points: [TrackPoint],
        toDistanceKm targetKm: Double
    ) -> TrackPoint? {
        guard !points.isEmpty else { return nil }
        guard targetKm.isFinite else { return points.first }
        if points.count == 1 { return points[0] }

        let targetMeters = max(0, targetKm * 1000.0)
        if targetMeters <= points[0].distanceFromStart {
            return points[0]
        }
        if targetMeters >= points[points.count - 1].distanceFromStart {
            return points[points.count - 1]
        }

        // 二分查找首个 distanceFromStart >= targetMeters 的位置
        var low = 0
        var high = points.count - 1
        while low < high {
            let mid = low + (high - low) / 2
            if points[mid].distanceFromStart < targetMeters {
                low = mid + 1
            } else {
                high = mid
            }
        }

        let upper = points[low]
        guard low > 0 else { return upper }
        let lower = points[low - 1]

        let diffLower = abs(targetMeters - lower.distanceFromStart)
        let diffUpper = abs(upper.distanceFromStart - targetMeters)
        return diffLower <= diffUpper ? lower : upper
    }
}

// MARK: - 海拔剖面双轴归一化映射

/// 将底层海拔剖面平滑映射至主曲线 Y 轴坐标空间，确保背景地形山影清晰且不遮挡主曲线。
nonisolated struct ChartElevationScale: Sendable, Equatable {
    let metricDomain: ClosedRange<Double>
    let altitudeRange: ClosedRange<Double>
    let elevationBandRatio: Double

    /// 当前轨迹点海拔极差是否 >= 1 m（决定是否绘制背景海拔山影）。
    var hasMeaningfulElevation: Bool {
        let span = altitudeRange.upperBound - altitudeRange.lowerBound
        return span.isFinite && span >= 1.0
    }

    init(
        points: [TrackPoint],
        metric: RideChartMetric,
        elevationBandRatio: Double = 0.52
    ) {
        self.elevationBandRatio = min(max(elevationBandRatio, 0.2), 0.95)

        let altitudes = points.map(\.altitude).filter(\.isFinite)
        if let minAlt = altitudes.min(), let maxAlt = altitudes.max() {
            self.altitudeRange = minAlt...maxAlt
        } else {
            self.altitudeRange = 0...100
        }

        let metricValues = points.compactMap { metric.value(from: $0) }.filter(\.isFinite)
        self.metricDomain = Self.computeMetricDomain(values: metricValues, metric: metric)
    }

    /// 将真实海拔（m）映射至主曲线 Y 轴坐标空间，用于底层灰阶 `AreaMark` 渲染。
    func mappedAltitude(_ altitude: Double) -> Double {
        let safeAlt = altitude.isFinite ? altitude : altitudeRange.lowerBound
        let domainSpan = max(1e-6, metricDomain.upperBound - metricDomain.lowerBound)
        let altSpan = altitudeRange.upperBound - altitudeRange.lowerBound

        guard altSpan > 0.5 else {
            return metricDomain.lowerBound + domainSpan * 0.16
        }

        let normalized = min(max((safeAlt - altitudeRange.lowerBound) / altSpan, 0), 1)
        let baselineRatio = 0.08
        let usableRatio = max(0.1, elevationBandRatio - baselineRatio)
        return metricDomain.lowerBound + domainSpan * (baselineRatio + normalized * usableRatio)
    }

    private static func computeMetricDomain(
        values: [Double],
        metric: RideChartMetric
    ) -> ClosedRange<Double> {
        guard let minVal = values.min(),
              let maxVal = values.max(),
              minVal.isFinite,
              maxVal.isFinite else {
            switch metric {
            case .speed: return 0...40
            case .heartRate: return 60...190
            case .power: return 0...300
            case .cadence: return 0...120
            case .altitude: return 0...20
            }
        }

        let span = max(0, maxVal - minVal)

        switch metric {
        case .speed:
            let lower: Double = minVal >= 0 ? 0.0 : (minVal - 2.0).rounded(.down)
            let upperPad = max(span * 0.25, 6.0)
            let upper = max(maxVal + 2.0, max(lower + 10.0, (maxVal + upperPad).rounded(.up)))
            return lower...upper

        case .power:
            let lower: Double = minVal >= 0 ? 0.0 : (minVal - 20.0).rounded(.down)
            let upperPad = max(span * 0.20, 30.0)
            let upper = max(maxVal + 20.0, max(lower + 50.0, (maxVal + upperPad).rounded(.up)))
            return lower...upper

        case .cadence:
            let lower: Double = minVal >= 0 ? 0.0 : (minVal - 10.0).rounded(.down)
            let upperPad = max(span * 0.20, 15.0)
            let upper = max(maxVal + 10.0, max(lower + 40.0, (maxVal + upperPad).rounded(.up)))
            return lower...upper

        case .heartRate:
            let lowerPad = max(span * 0.14, 10.0)
            let upperPad = max(span * 0.16, 12.0)
            let rawLower = max(0.0, (minVal - lowerPad).rounded(.down))
            let lower = minVal > 0 ? min(minVal - 1.0, rawLower) : rawLower
            let upper = max(maxVal + 8.0, max(lower + 20.0, (maxVal + upperPad).rounded(.up)))
            return lower...upper

        case .altitude:
            let lowerPad = max(span * 0.10, 1.0)
            let upperPad = span < 30.0 ? max(span * 0.45, 10.0) : max(span * 0.28, 12.0)
            let lower = min(minVal - 0.5, (minVal - lowerPad).rounded(.down))
            let upper = max(maxVal + 2.5, (maxVal + upperPad).rounded(.up))
            return lower...upper
        }
    }
}

// MARK: - 坐标轴刻度计算（纯逻辑）

/// 生成干净均匀的 X 轴距离刻度与 Y 轴数值刻度，确保底角单位标签不与刻度重叠。
nonisolated enum ChartAxisTicks: Sendable {
    /// 计算 X 轴公里刻度步长与内部标注刻度（不含 `0.0 km` 以避让左下角单位标签）。
    static func distanceTicks(maxDistanceKm: Double) -> (step: Double, labeledTicks: [Double]) {
        guard maxDistanceKm.isFinite, maxDistanceKm > 0.05 else {
            return (0.1, [])
        }

        let targetCount = 4.0
        let rawStep = maxDistanceKm / targetCount
        let step = niceStep(for: rawStep)

        var ticks: [Double] = []
        var seenLabels: Set<String> = []
        let rightMargin = maxDistanceKm * 0.92
        var current = step
        while current < rightMargin {
            let rounded = (current * 1000.0).rounded() / 1000.0
            let formatted = formatDistanceTick(rounded, step: step)
            if seenLabels.insert(formatted).inserted {
                ticks.append(rounded)
            }
            current += step
            if ticks.count >= 8 { break }
        }
        return (step, ticks)
    }

    /// 格式化 X 轴公里标签（例如 `0.05 km`、`0.5 km`、`5 km`）。
    static func formatDistanceTick(_ km: Double, step: Double) -> String {
        if step < 0.1 {
            return String(format: "%.2f km", km)
        }
        if step < 1.0 {
            return String(format: "%.1f km", km)
        }
        return "\(Int(km.rounded())) km"
    }

    /// 计算严格位于 `domain` 内部的 Y 轴可读数值刻度（避让底角单位标签与顶边线）。
    static func yAxisTicks(
        domain: ClosedRange<Double>,
        desiredCount: Int = 4
    ) -> [Double] {
        let span = domain.upperBound - domain.lowerBound
        guard span.isFinite, span > 1e-6 else { return [] }

        let targetCount = max(2, desiredCount)
        let step = niceStep(for: span / Double(targetCount))

        let minBound = domain.lowerBound + span * 0.08
        let maxBound = domain.upperBound - span * 0.04

        let firstMultiple = ceil(minBound / step) * step
        var ticks: [Double] = []
        var current = firstMultiple
        while current <= maxBound + 1e-9 {
            let rounded = (current * 1000.0).rounded() / 1000.0
            if rounded >= minBound - 1e-9 && rounded <= maxBound + 1e-9 {
                ticks.append(rounded)
            }
            current += step
            if ticks.count >= 10 { break }
        }
        return ticks
    }

    private static func niceStep(for rawStep: Double) -> Double {
        guard rawStep.isFinite, rawStep > 0 else { return 1.0 }
        let exponent = floor(log10(rawStep))
        let magnitude = pow(10.0, exponent)
        let fraction = rawStep / magnitude

        let niceFraction: Double
        if fraction <= 1.5 {
            niceFraction = 1.0
        } else if fraction <= 3.0 {
            niceFraction = 2.0
        } else if fraction <= 7.0 {
            niceFraction = 5.0
        } else {
            niceFraction = 10.0
        }
        return niceFraction * magnitude
    }
}

// MARK: - 每公里分段计算器

/// 单段公里拆分统计结果。
nonisolated struct RideSplit: Identifiable, Equatable, Sendable {
    /// 分段序号（从 1 开始）。
    let index: Int
    /// 本段实际覆盖水平距离（米；整公里为 1000，末段余量可小于 1000）。
    let distanceMeters: Double
    /// 本段耗时（秒）。
    let duration: TimeInterval
    /// 本段平均速度（m/s）。
    let averageSpeed: Double
    /// 本段平均心率（bpm，无心率数据时为 nil）。
    let averageHeartRate: Int?
    /// 本段平均估算功率（W，无有效数据时为 nil）。
    let averagePower: Double?
    /// 本段净海拔变化（米，终点海拔 - 起点海拔）。
    let elevationDelta: Double
    /// 是否为末段不足标准分段长度的余量段。
    let isPartial: Bool

    var id: Int { index }
}

/// 每公里分段纯逻辑计算器。
/// 通过边界线性插值精确切分 `1.0 km`（或自定义间距）与末段余量段，并剔除 `dt > 10s` 暂停间隙与 `< 0.7 m/s` 红灯静止时长，
/// 使分段移动耗时、分段均速与整体移动均速严格自洽，同时保持总距离与净爬升守恒。
nonisolated enum RideSplitCalculator: Sendable {
    static let defaultSplitDistanceMeters: Double = 1_000.0
    /// 相邻采样点间隔超过 10 秒视为暂停/停顿间隙（统一源自 `RideMotionThresholds.offlinePauseGapSeconds`）。
    static let pauseGapThresholdSeconds: TimeInterval = RideMotionThresholds.offlinePauseGapSeconds
    /// 区间速度低于 0.7 m/s（约 2.5 km/h）判定为红灯/停车静止段，不计入分段移动时长与均速分母（统一源自 `RideMotionThresholds.offlineMovingSpeedMetersPerSecond`）。
    static let movingSpeedThresholdMetersPerSecond: Double = RideMotionThresholds.offlineMovingSpeedMetersPerSecond
    private static let distanceEpsilon: Double = 1e-3

    static func calculateSplits(
        from points: [TrackPoint],
        splitDistanceMeters: Double = defaultSplitDistanceMeters
    ) -> [RideSplit] {
        guard points.count >= 2, splitDistanceMeters > distanceEpsilon else {
            return []
        }

        // 零排序 O(N) 判定中位采样步长是否超过 pauseGapThresholdSeconds（数学上与 sorted[count/2] > threshold 严格等价）：
        // 常规连续记录（中位步长 <= 10s）严格剔除 dt > 10s 的暂停断档；
        // 极度抽稀的稀疏轨迹（中位步长 > 10s）仅按速度阈值剔除红灯/停车静止段。
        var positiveCount = 0
        var aboveThresholdCount = 0
        for idx in 1..<points.count {
            let dt = points[idx].timestamp.timeIntervalSince(points[idx - 1].timestamp)
            if dt.isFinite && dt > 0 {
                positiveCount += 1
                if dt > pauseGapThresholdSeconds {
                    aboveThresholdCount += 1
                }
            }
        }
        let isSparseMedian = positiveCount > 0 && aboveThresholdCount >= (positiveCount - positiveCount / 2)
        let effectiveGapThreshold: TimeInterval = isSparseMedian ? .infinity : pauseGapThresholdSeconds

        let baseDistance = points[0].distanceFromStart
        var splits: [RideSplit] = []

        var splitIndex = 1
        var nextBoundary = splitDistanceMeters
        var accumulatedMovingDistance: Double = 0

        // 当前分段累计器
        var splitStartAltitude = points[0].altitude
        var splitEndAltitude = points[0].altitude
        var splitDistance: Double = 0
        var splitDuration: TimeInterval = 0

        var hrWeightedSum: Double = 0
        var hrDuration: TimeInterval = 0
        var hrFallbackSum: Double = 0
        var hrFallbackCount: Int = 0

        var powerWeightedSum: Double = 0
        var powerDuration: TimeInterval = 0
        var powerFallbackSum: Double = 0
        var powerFallbackCount: Int = 0

        var speedFallbackSum: Double = 0
        var speedFallbackCount: Int = 0

        func accumulateInterval(
            distance: Double,
            dt: TimeInterval,
            startAlt: Double,
            endAlt: Double,
            startSpeed: Double,
            endSpeed: Double,
            startHR: Double?,
            endHR: Double?,
            startPower: Double,
            endPower: Double
        ) {
            if splitDistance <= distanceEpsilon && splitDuration <= 0 {
                splitStartAltitude = startAlt
            }
            splitEndAltitude = endAlt
            splitDistance += max(0, distance)

            let safeDt = max(0, dt)
            guard safeDt > 0 else { return }
            splitDuration += safeDt

            let avgSpeed = max(0, (startSpeed + endSpeed) * 0.5)
            if avgSpeed.isFinite {
                speedFallbackSum += avgSpeed
                speedFallbackCount += 1
            }

            let avgPower = max(0, (startPower + endPower) * 0.5)
            if avgPower.isFinite {
                powerWeightedSum += avgPower * safeDt
                powerDuration += safeDt
                powerFallbackSum += avgPower
                powerFallbackCount += 1
            }

            let intervalHR: Double?
            switch (startHR, endHR) {
            case let (a?, b?):
                intervalHR = (a + b) * 0.5
            case let (a?, nil):
                intervalHR = a
            case let (nil, b?):
                intervalHR = b
            case (nil, nil):
                intervalHR = nil
            }

            if let hr = intervalHR, PhysiologyBounds.isValidHeartRateSample(hr) {
                hrWeightedSum += hr * safeDt
                hrDuration += safeDt
                hrFallbackSum += hr
                hrFallbackCount += 1
            }
        }

        func flushSplit(isPartial: Bool) {
            guard splitDistance > distanceEpsilon else { return }

            let avgSpeed: Double
            if splitDuration > 0 {
                avgSpeed = splitDistance / splitDuration
            } else if speedFallbackCount > 0 {
                avgSpeed = speedFallbackSum / Double(speedFallbackCount)
            } else {
                avgSpeed = 0
            }

            let avgHR: Int?
            if hrDuration > 0 {
                avgHR = Int((hrWeightedSum / hrDuration).rounded())
            } else if hrFallbackCount > 0 {
                avgHR = Int((hrFallbackSum / Double(hrFallbackCount)).rounded())
            } else {
                avgHR = nil
            }

            let avgPower: Double?
            if powerDuration > 0 {
                avgPower = powerWeightedSum / powerDuration
            } else if powerFallbackCount > 0 {
                avgPower = powerFallbackSum / Double(powerFallbackCount)
            } else {
                avgPower = nil
            }

            let elevationDelta = splitEndAltitude - splitStartAltitude

            splits.append(
                RideSplit(
                    index: splitIndex,
                    distanceMeters: splitDistance,
                    duration: splitDuration,
                    averageSpeed: avgSpeed,
                    averageHeartRate: avgHR,
                    averagePower: avgPower,
                    elevationDelta: elevationDelta,
                    isPartial: isPartial
                )
            )

            splitIndex += 1
            nextBoundary = Double(splitIndex) * splitDistanceMeters

            splitStartAltitude = splitEndAltitude
            splitDistance = 0
            splitDuration = 0
            hrWeightedSum = 0
            hrDuration = 0
            hrFallbackSum = 0
            hrFallbackCount = 0
            powerWeightedSum = 0
            powerDuration = 0
            powerFallbackSum = 0
            powerFallbackCount = 0
            speedFallbackSum = 0
            speedFallbackCount = 0
        }

        for i in 1..<points.count {
            let p0 = points[i - 1]
            let p1 = points[i]

            let rawStartDist = max(0, p0.distanceFromStart - baseDistance)
            let rawEndDist = max(rawStartDist, p1.distanceFromStart - baseDistance)
            let rawDt = max(0, p1.timestamp.timeIntervalSince(p0.timestamp))

            var curAlt = p0.altitude
            let endAlt = p1.altitude

            var curSpeed = PhysiologyBounds.isValidSpeedMetersPerSecond(p0.speed) ? p0.speed : 0
            let endSpeed = PhysiologyBounds.isValidSpeedMetersPerSecond(p1.speed) ? p1.speed : 0

            var curHR = p0.heartRate.map(Double.init)
            let endHR = p1.heartRate.map(Double.init)

            var curPower = p0.cadence == 0 ? 0 : (p0.estimatedPower.isFinite ? max(0, p0.estimatedPower) : 0)
            let endPower = p1.cadence == 0 ? 0 : (p1.estimatedPower.isFinite ? max(0, p1.estimatedPower) : 0)

            let segDist = rawEndDist - rawStartDist
            guard segDist > distanceEpsilon, rawDt > 0 else {
                continue
            }

            let distanceSpeed = segDist / rawDt
            let maxPlausibleSpeed = LocationFilterConfiguration.default.maxValidSpeed
            // 与 RideCropProcessor.movingSegmentDuration 对齐离线移动口径：
            // 1. 常规连续段（dt <= effectiveGapThreshold）：distanceSpeed >= 0.7 || max(curSpeed, endSpeed) >= 0.7，且推导速度在物理上限内；
            // 2. 长隧道丢星跨隙恢复（dt > effectiveGapThreshold 且实际推进 >= 50m 且 distanceSpeed >= 0.7 m/s）；
            // 距离与时长严格原子同入同出，绝不出现 distance > 0 而 dt == 0 导致的极速虚高。
            let isContinuousMovingInterval = rawDt <= effectiveGapThreshold
                && distanceSpeed.isFinite
                && distanceSpeed <= maxPlausibleSpeed
                && (distanceSpeed >= movingSpeedThresholdMetersPerSecond
                    || max(curSpeed, endSpeed) >= movingSpeedThresholdMetersPerSecond)
            let isTunnelRecoveryMovingInterval = rawDt > effectiveGapThreshold
                && segDist >= 50.0
                && distanceSpeed.isFinite
                && distanceSpeed >= movingSpeedThresholdMetersPerSecond
                && distanceSpeed <= maxPlausibleSpeed

            guard isContinuousMovingInterval || isTunnelRecoveryMovingInterval else {
                continue
            }

            var curDist = accumulatedMovingDistance
            let targetDist = accumulatedMovingDistance + segDist
            accumulatedMovingDistance = targetDist
            var remainingDt: TimeInterval = rawDt

            while targetDist + distanceEpsilon >= nextBoundary {
                let remainingDist = targetDist - curDist
                let neededDist = max(0, nextBoundary - curDist)
                let fraction = remainingDist > distanceEpsilon
                    ? min(1.0, neededDist / remainingDist)
                    : 1.0

                let subDt = remainingDt * fraction
                let midAlt = curAlt + (endAlt - curAlt) * fraction
                let midSpeed = curSpeed + (endSpeed - curSpeed) * fraction
                let midPower = curPower + (endPower - curPower) * fraction
                let midHR: Double? = switch (curHR, endHR) {
                case let (a?, b?): a + (b - a) * fraction
                case let (a?, nil): a
                case let (nil, b?): b
                case (nil, nil): nil
                }

                accumulateInterval(
                    distance: neededDist,
                    dt: subDt,
                    startAlt: curAlt,
                    endAlt: midAlt,
                    startSpeed: curSpeed,
                    endSpeed: midSpeed,
                    startHR: curHR,
                    endHR: midHR,
                    startPower: curPower,
                    endPower: midPower
                )

                flushSplit(isPartial: false)

                curDist = Double(splitIndex - 1) * splitDistanceMeters
                remainingDt = max(0, remainingDt - subDt)
                curAlt = midAlt
                curSpeed = midSpeed
                curHR = midHR
                curPower = midPower

                if targetDist - curDist <= distanceEpsilon {
                    break
                }
            }

            let tailDist = targetDist - curDist
            if tailDist > distanceEpsilon {
                accumulateInterval(
                    distance: tailDist,
                    dt: remainingDt,
                    startAlt: curAlt,
                    endAlt: endAlt,
                    startSpeed: curSpeed,
                    endSpeed: endSpeed,
                    startHR: curHR,
                    endHR: endHR,
                    startPower: curPower,
                    endPower: endPower
                )
            }
        }

        if splitDistance > distanceEpsilon {
            let isPartial = splitDistance < splitDistanceMeters - distanceEpsilon
            flushSplit(isPartial: isPartial)
        }

        return splits
    }
}

// MARK: - 心率区间分布计算器

/// Z1~Z5 心率区间展示条目。
nonisolated struct HeartRateZoneEntry: Identifiable, Equatable, Sendable {
    let zone: HeartRateZone
    let duration: TimeInterval
    /// 占全部有效心率区间的百分比（`0...100`）。
    let percentage: Double

    var id: HeartRateZone { zone }
}

/// 将 `RideRecord.heartRateZoneSeconds` 转换为有序的 Z1~Z5 区间分布数据。
nonisolated enum HeartRateZoneAnalyzer: Sendable {
    static func totalDuration(of rawZoneSeconds: [String: TimeInterval]) -> TimeInterval {
        let normalized = HeartRateZoneCodec.normalize(rawZoneSeconds)
        return HeartRateZone.allCases.reduce(0.0) { partial, zone in
            let value = normalized[zone.rawValue] ?? 0
            return partial + (value.isFinite ? max(0, value) : 0)
        }
    }

    static func buildEntries(
        from rawZoneSeconds: [String: TimeInterval]
    ) -> [HeartRateZoneEntry] {
        let normalized = HeartRateZoneCodec.normalize(rawZoneSeconds)
        let clamped: [(HeartRateZone, TimeInterval)] = HeartRateZone.allCases.map { zone in
            let raw = normalized[zone.rawValue] ?? 0
            let safe = raw.isFinite ? max(0, raw) : 0
            return (zone, safe)
        }

        let totalDuration = clamped.reduce(0.0) { $0 + $1.1 }

        return clamped.map { zone, duration in
            let percentage = totalDuration > 0 ? (duration / totalDuration) * 100.0 : 0.0
            return HeartRateZoneEntry(
                zone: zone,
                duration: duration,
                percentage: percentage
            )
        }
    }

    /// 判断两个轨迹点之间的心率跨度是否属于停顿/暂停断档（与后端 `_is_hr_pause_span` 100% 对齐）：
    /// - 超过 45 秒心率断流上限，或存在 `dt > 10s` 且推导速度 `< 0.7 m/s` 的暂停间隙（含中间隐含步长）；
    /// - 或两端瞬时速度与平均位移速度均 `< 0.7 m/s` 的原地静止停顿。
    static func isHeartRatePauseSpan(
        in orderedPoints: [TrackPoint],
        from prevIndex: Int,
        to currIndex: Int,
        dt: TimeInterval
    ) -> Bool {
        guard orderedPoints.indices.contains(prevIndex),
              orderedPoints.indices.contains(currIndex),
              currIndex > prevIndex else {
            return true
        }
        let maxHRGap = PhysiologyBounds.offlineHeartRateSignalTimeoutSeconds
        let prevPt = orderedPoints[prevIndex]
        let currPt = orderedPoints[currIndex]

        if OfflinePowerMetricsCalculator.isOfflinePauseGap(
            from: prevPt,
            to: currPt,
            dt: dt,
            maxGapSeconds: maxHRGap
        ) {
            return true
        }

        // 检查稀疏心率采样之间是否存在被跨越的暂停间隙
        for k in (prevIndex + 1)...currIndex {
            let stepDt = orderedPoints[k].timestamp.timeIntervalSince(orderedPoints[k - 1].timestamp)
            if OfflinePowerMetricsCalculator.isOfflinePauseGap(
                from: orderedPoints[k - 1],
                to: orderedPoints[k],
                dt: stepDt,
                maxGapSeconds: maxHRGap
            ) {
                return true
            }
        }

        // 剔除原地静止停顿（两端速度与平均位移速度均低于离线移动门槛 0.7 m/s）
        let prevSpeed = prevPt.speed.isFinite ? max(0, prevPt.speed) : 0
        let currSpeed = currPt.speed.isFinite ? max(0, currPt.speed) : 0
        let movingThreshold = RideMotionThresholds.offlineMovingSpeedMetersPerSecond
        if prevSpeed < movingThreshold && currSpeed < movingThreshold {
            let stepDistance: Double
            if prevPt.distanceFromStart.isFinite,
               currPt.distanceFromStart.isFinite,
               (currPt.distanceFromStart > prevPt.distanceFromStart || (prevPt.distanceFromStart > 0 && currPt.distanceFromStart >= prevPt.distanceFromStart)) {
                stepDistance = max(0, currPt.distanceFromStart - prevPt.distanceFromStart)
            } else {
                stepDistance = max(
                    0,
                    LocationTelemetryProcessor.horizontalDistanceMeters(
                        fromLatitude: prevPt.latitude,
                        longitude: prevPt.longitude,
                        toLatitude: currPt.latitude,
                        longitude: currPt.longitude
                    )
                )
            }
            let segSpeed = dt > 0 ? (stepDistance / dt) : 0
            if !segSpeed.isFinite || segSpeed < movingThreshold {
                return true
            }
        }
        return false
    }

    /// 离线心率均/峰/Z1~Z5 分段重算单数据源（供 `HeartRateZoneAnalyzer` 与 `RideCropProcessor` 共用）：
    /// 严格按 45s 封顶、去孤立光学毛刺并分段剔除暂停/静止间隙，与 Batch 1 服务端重算口径完全一致。
    static func computeSegmentedOfflineMetrics(
        from trackPoints: [TrackPoint],
        endDate: Date? = nil,
        settings: RideSettings
    ) -> (
        averageHeartRate: Int?,
        maxHeartRate: Int?,
        zoneSeconds: [String: TimeInterval],
        effectiveDuration: TimeInterval
    ) {
        guard !trackPoints.isEmpty else {
            return (nil, nil, HeartRateZone.zeroRawDistribution, 0)
        }

        let orderedPoints: [TrackPoint] = {
            guard trackPoints.count >= 2 else { return trackPoints }
            for idx in 1..<trackPoints.count where trackPoints[idx].timestamp < trackPoints[idx - 1].timestamp {
                return trackPoints.sorted { $0.timestamp < $1.timestamp }
            }
            return trackPoints
        }()

        var hrPointIndices: [Int] = []
        var rawHRSamples: [(timestamp: Date, bpm: Double)] = []
        hrPointIndices.reserveCapacity(orderedPoints.count)
        rawHRSamples.reserveCapacity(orderedPoints.count)

        for idx in orderedPoints.indices {
            if let hr = orderedPoints[idx].heartRate, PhysiologyBounds.isValidHeartRateSample(hr) {
                hrPointIndices.append(idx)
                rawHRSamples.append((orderedPoints[idx].timestamp, Double(hr)))
            }
        }

        guard !rawHRSamples.isEmpty else {
            return (nil, nil, HeartRateZone.zeroRawDistribution, 0)
        }

        let despiked = HeartRateMetricsProcessor.despikeSamples(rawHRSamples)
        let hrCap = PhysiologyBounds.offlineHeartRateSignalTimeoutSeconds
        var processor = HeartRateMetricsProcessor(
            settings: settings,
            signalTimeoutSeconds: hrCap,
            maxAccumulationIntervalSeconds: hrCap
        )

        for i in despiked.indices {
            if i > 0 {
                let prevPointIdx = hrPointIndices[i - 1]
                let currPointIdx = hrPointIndices[i]
                let dt = despiked[i].timestamp.timeIntervalSince(despiked[i - 1].timestamp)
                if isHeartRatePauseSpan(
                    in: orderedPoints,
                    from: prevPointIdx,
                    to: currPointIdx,
                    dt: dt
                ) {
                    processor.pause(at: despiked[i - 1].timestamp)
                    processor.resume(at: despiked[i].timestamp)
                }
            }
            processor.process(heartRate: Int(despiked[i].bpm.rounded()), at: despiked[i].timestamp)
        }

        let lastHRPointIdx = hrPointIndices[hrPointIndices.count - 1]
        let lastHRTime = despiked[despiked.count - 1].timestamp
        let resolvedEndDate: Date
        if let endDate, endDate > lastHRTime {
            let tailDt = endDate.timeIntervalSince(lastHRTime)
            if lastHRPointIdx < orderedPoints.count - 1 {
                let isTailPause = isHeartRatePauseSpan(
                    in: orderedPoints,
                    from: lastHRPointIdx,
                    to: orderedPoints.count - 1,
                    dt: orderedPoints[orderedPoints.count - 1].timestamp.timeIntervalSince(lastHRTime)
                )
                resolvedEndDate = (isTailPause || tailDt > hrCap) ? lastHRTime : endDate
            } else {
                resolvedEndDate = tailDt <= RideMotionThresholds.offlinePauseGapSeconds ? endDate : lastHRTime
            }
        } else {
            resolvedEndDate = lastHRTime
        }

        let snapshot = processor.finalize(at: resolvedEndDate)
        return (
            snapshot.averageHeartRate,
            snapshot.maxHeartRate,
            snapshot.rawZoneSeconds,
            snapshot.effectiveDuration
        )
    }

    /// 当持久化 `heartRateZoneSeconds` 为空时，基于去毛刺且剔除暂停/静止间隙后的轨迹点心率与当前 `RideSettings`（Tanaka + Karvonen HRR）现场重算 Z1~Z5 区间。
    static func calculateZoneSeconds(
        from trackPoints: [TrackPoint],
        settings: RideSettings
    ) -> [String: TimeInterval] {
        let computed = computeSegmentedOfflineMetrics(
            from: trackPoints,
            endDate: trackPoints.map(\.timestamp).max(),
            settings: settings
        )
        if computed.effectiveDuration > 0 {
            return computed.zoneSeconds
        }

        // 极端兜底：仅有一个孤立心率点或全部位于停顿段（dt == 0）
        let rawHRPoints = trackPoints
            .compactMap { point -> (timestamp: Date, bpm: Double)? in
                guard let hr = point.heartRate, PhysiologyBounds.isValidHeartRateSample(hr) else { return nil }
                return (point.timestamp, Double(hr))
            }
            .sorted { $0.timestamp < $1.timestamp }
        guard !rawHRPoints.isEmpty else {
            return HeartRateZone.zeroRawDistribution
        }
        let despikedHRPoints = HeartRateMetricsProcessor.despikeSamples(rawHRPoints)
        var fallback = HeartRateZone.zeroRawDistribution
        for item in despikedHRPoints {
            let zone = settings.heartRateZone(for: Int(item.bpm.rounded()))
            fallback[zone.rawValue, default: 0] += 1.0
        }
        return fallback
    }

    /// 统一按当前 `RideSettings` 与 SSOT 心率边界计算 Z1~Z5 分布：
    /// - 只要轨迹包含有效心率样本（`30...240 bpm`），直接基于当前 `settings` 实时计算，彻底移除历史症状补丁；
    /// - 仅当轨迹缺失有效心率样本（如无轨迹摘要记录）时回退使用规范化的持久化区间分布。
    static func resolveZoneSeconds(
        persisted: [String: TimeInterval],
        trackPoints: [TrackPoint],
        settings: RideSettings
    ) -> [String: TimeInterval] {
        let hasTrackHeartRate = trackPoints.contains { point in
            guard let hr = point.heartRate else { return false }
            return PhysiologyBounds.isValidHeartRateSample(hr)
        }
        if hasTrackHeartRate {
            return calculateZoneSeconds(from: trackPoints, settings: settings)
        }
        let normalizedPersisted = HeartRateZoneCodec.normalize(persisted)
        if totalDuration(of: normalizedPersisted) > 0 {
            return normalizedPersisted
        }
        return HeartRateZone.zeroRawDistribution
    }
}

// MARK: - 速度 / 功率 / 海拔图表序列清洗与平滑构建器

/// 面向距离横轴（`distanceFromStart`）的展示层图表序列清洗与平滑器：
/// - 剔除红灯/自动暂停边界在相同距离处堆积的 0 km/h 垂刺与重复 X 坐标点，消除 `.monotone` 样条折返与纵向断崖；
/// - 对速度与功率采用 3 点中值去毛刺 + 距离等宽分桶均值降采样 + 1 轮轻度 3 点平滑（`0.25 / 0.50 / 0.25`），
///   避免 Min-Max 降采样把 1 Hz GPS 微抖放大成锯齿鲨鱼牙，还原 Strava 级真实顺滑曲线；
/// - 严格保持原始 `trackPoints` 与汇总指标不变，仅作用于图表展示层。
nonisolated enum RideChartSeriesBuilder: Sendable {
    static let defaultSpeedPowerBins: Int = 200
    private static let duplicateDistanceEpsilonMeters: Double = 0.5
    private static let pauseGapSeconds: TimeInterval = RideMotionThresholds.offlinePauseGapSeconds
    private static let stationarySpeedThresholdMps: Double = RideMotionThresholds.offlineMovingSpeedMetersPerSecond

    private static func effectivePower(for point: TrackPoint) -> Double {
        OfflinePowerMetricsCalculator.effectivePower(for: point)
    }

    /// 按指标类型构建严格单调 X 轴、无重复距离粘连、滤除单点假毛刺且忠实保留真实持续峰值的图表轨迹序列。
    static func prepareSeries(
        from sanitizedPoints: [TrackPoint],
        metric: RideChartMetric,
        maxPoints: Int = ChartDownsampler.defaultMaxPoints
    ) -> [TrackPoint] {
        guard sanitizedPoints.count >= 2 else { return sanitizedPoints }

        switch metric {
        case .speed:
            return buildSmoothDistanceBinnedSeries(
                from: sanitizedPoints,
                metric: .speed,
                targetBins: min(maxPoints, defaultSpeedPowerBins)
            )
        case .power:
            return buildSmoothDistanceBinnedSeries(
                from: sanitizedPoints,
                metric: .power,
                targetBins: min(maxPoints, defaultSpeedPowerBins)
            )
        case .cadence:
            return buildSmoothCadenceSeries(
                from: sanitizedPoints,
                targetBins: min(maxPoints, defaultSpeedPowerBins)
            )
        case .heartRate:
            let despiked = despikeHeartRatePoints(sanitizedPoints)
            return prepareHeartRateSeries(fromDespiked: despiked, maxPoints: maxPoints)
        case .altitude:
            let despiked = despikeAltitudePoints(sanitizedPoints)
            let downsampled = ChartDownsampler.downsample(despiked, metric: .altitude, maxPoints: maxPoints)
            return collapseDuplicateDistances(
                downsampled,
                preferMovingSpeed: false,
                preserveAltitudeExtrema: true
            )
        }
    }

    /// 供 `RideAnalyticsSnapshot.build` 复用已清洗共享序列构建速度/功率曲线（避免重复剔除尾点、合并重复距离及去毛刺）。
    static func prepareMovingSeries(
        fromDeduped deduped: [TrackPoint],
        metric: RideChartMetric,
        precomputedDespikedValues: [Double]? = nil,
        maxPoints: Int = ChartDownsampler.defaultMaxPoints
    ) -> [TrackPoint] {
        guard deduped.count >= 3 else { return deduped }
        let targetBins = min(maxPoints, defaultSpeedPowerBins)

        let despiked = applyDespike(
            to: deduped,
            metric: metric,
            precomputedDespikedValues: precomputedDespikedValues
        )
        let sustained = applyThreeSecondSustainedWindow(to: despiked, metric: metric)

        let startDist = sustained[0].distanceFromStart
        let endDist = sustained[sustained.count - 1].distanceFromStart
        let totalSpan = endDist - startDist

        let binned: [TrackPoint]
        if totalSpan > 10.0 && sustained.count > targetBins {
            binned = downsampleByDistanceBins(
                sustained,
                metric: metric,
                startDistance: startDist,
                endDistance: endDist,
                binCount: max(20, targetBins)
            )
        } else {
            binned = sustained
        }

        return applyThreePointSmoothing(to: binned, metric: metric)
    }

    /// 供 `RideAnalyticsSnapshot.build` 复用已去毛刺心率轨迹构建寻点/兼容轨迹序列（不修改原始 `TrackPoint` 持久化数据）。
    static func prepareHeartRateSeries(
        fromDespiked despiked: [TrackPoint],
        maxPoints: Int = ChartDownsampler.defaultMaxPoints
    ) -> [TrackPoint] {
        guard despiked.count >= 2 else { return despiked }
        let deStaircased = HeartRateChartSmoother.deStaircase(despiked)
        let downsampled = ChartDownsampler.downsample(deStaircased, metric: .heartRate, maxPoints: maxPoints)
        return collapseDuplicateDistances(downsampled, preferMovingSpeed: false)
    }

    /// 供 `RideAnalyticsSnapshot.build` 构建端到端 `Double` 精度心率显示曲线（去阶梯 → 距离分桶均值保峰 → 轻度二项平滑），
    /// 彻底消除 `Int` 量化导致的水平阶梯，同时严格保留暂停断档边界与真实峰值。
    static func prepareHeartRateDisplaySeries(
        fromDespiked despiked: [TrackPoint],
        targetBins: Int = HeartRateChartSmoother.defaultDisplayBins
    ) -> [HeartRateDisplaySample] {
        HeartRateChartSmoother.buildDisplaySeries(
            from: despiked,
            targetBins: targetBins
        )
    }

    /// 对轨迹点中的光学心率孤立单点跳变执行与统计层同源的清洗，返回清洗后的轨迹点副本。
    static func despikeHeartRatePoints(_ points: [TrackPoint]) -> [TrackPoint] {
        let validIndices = points.indices.filter {
            guard let hr = points[$0].heartRate else { return false }
            return PhysiologyBounds.isValidHeartRateSample(hr)
        }
        guard validIndices.count >= 3 else { return points }

        let validSamples: [(timestamp: Date, bpm: Double)] = validIndices.map { idx in
            (timestamp: points[idx].timestamp, bpm: Double(points[idx].heartRate ?? 0))
        }
        let cleanedSamples = HeartRateMetricsProcessor.despikeSamples(validSamples)

        var result = points
        for (pos, originalIdx) in validIndices.enumerated() {
            let cleanedHR = Int(cleanedSamples[pos].bpm.rounded())
            if cleanedHR != result[originalIdx].heartRate {
                result[originalIdx] = result[originalIdx].updating(heartRate: cleanedHR)
            }
        }
        return result
    }

    /// 对轨迹点中的孤立单点海拔毛刺执行与统计层同源的清洗，返回清洗后的轨迹点副本。
    static func despikeAltitudePoints(_ points: [TrackPoint]) -> [TrackPoint] {
        guard points.count >= 3 else { return points }
        let cleanedAlts = AltitudeGradeProcessor.despikeAltitudes(
            points.map(\.altitude),
            distances: points.map(\.distanceFromStart),
            timestamps: points.map(\.timestamp)
        )
        var result = points
        for idx in points.indices where abs(cleanedAlts[idx] - points[idx].altitude) > 1e-6 {
            result[idx] = points[idx].updating(altitude: cleanedAlts[idx])
        }
        return result
    }

    /// 合并距离几乎相同（`< 0.5 m`）的停顿粘连点，确保 X 轴距离严格递增。
    static func collapseDuplicateDistances(
        _ points: [TrackPoint],
        preferMovingSpeed: Bool,
        preserveAltitudeExtrema: Bool = false
    ) -> [TrackPoint] {
        guard points.count >= 2 else { return points }

        let globalMinAlt = preserveAltitudeExtrema ? points.map(\.altitude).filter(\.isFinite).min() : nil
        let globalMaxAlt = preserveAltitudeExtrema ? points.map(\.altitude).filter(\.isFinite).max() : nil

        var collapsed: [TrackPoint] = []
        collapsed.reserveCapacity(points.count)

        var idx = 0
        while idx < points.count {
            let groupStart = idx
            let anchorDistance = points[idx].distanceFromStart
            var groupEnd = idx
            while groupEnd + 1 < points.count,
                  (points[groupEnd + 1].distanceFromStart - anchorDistance) < duplicateDistanceEpsilonMeters {
                groupEnd += 1
            }

            if groupStart == groupEnd {
                collapsed.append(points[groupStart])
            } else {
                let slice = points[groupStart...groupEnd]
                let representative = mergeCluster(
                    slice,
                    preferMovingSpeed: preferMovingSpeed,
                    globalMinAltitude: globalMinAlt,
                    globalMaxAltitude: globalMaxAlt
                )
                collapsed.append(representative)
            }
            idx = groupEnd + 1
        }

        // 若整段里程几乎为 0 被折叠成单点，保留首尾确保图表具备合法起终点
        if collapsed.count == 1, let first = points.first, let last = points.last {
            return [first, last]
        }
        return collapsed
    }

    /// 剔除嵌入在连续骑行路段中的孤立停车/自动暂停前尾点（防止距离横轴速度图出现纵向 0 km/h 针刺）。
    static func stripEmbeddedStationaryTails(_ points: [TrackPoint]) -> [TrackPoint] {
        guard points.count >= 3 else { return points }

        let hasActiveMotion = points.contains { $0.speed >= 1.5 }
        guard hasActiveMotion else { return points }

        var result: [TrackPoint] = []
        result.reserveCapacity(points.count)

        for idx in points.indices {
            let pt = points[idx]
            if idx == 0 || idx == points.count - 1 {
                result.append(pt)
                continue
            }

            let prev = points[idx - 1]
            let next = points[idx + 1]
            let isNearZeroSpeed = pt.speed < stationarySpeedThresholdMps
            let dtToNext = next.timestamp.timeIntervalSince(pt.timestamp)
            let dtFromPrev = pt.timestamp.timeIntervalSince(prev.timestamp)
            let isPauseBoundary = dtToNext > pauseGapSeconds || dtFromPrev > pauseGapSeconds
            let isStuckInPlace = (pt.distanceFromStart - prev.distanceFromStart) < duplicateDistanceEpsilonMeters
                || (next.distanceFromStart - pt.distanceFromStart) < duplicateDistanceEpsilonMeters
            let neighborsMoving = prev.speed >= 1.0 || next.speed >= 1.0

            if isNearZeroSpeed && (isPauseBoundary || isStuckInPlace) && neighborsMoving {
                continue
            }
            result.append(pt)
        }

        return result.count >= 2 ? result : points
    }

    private static func buildSmoothDistanceBinnedSeries(
        from sanitizedPoints: [TrackPoint],
        metric: RideChartMetric,
        targetBins: Int
    ) -> [TrackPoint] {
        let cleaned = stripEmbeddedStationaryTails(sanitizedPoints)
        let deduped = collapseDuplicateDistances(cleaned, preferMovingSpeed: true)
        guard deduped.count >= 3 else { return deduped }

        // 1. 与统计层同源的抗毛刺清洗（3 点中值 + 首尾孤立极端跳变保护），先彻底滤除单点假毛刺
        let despiked = applyDespike(to: deduped, metric: metric)

        // 2. 计算逐点 3 秒持续窗口均值：既彻底抹除 1 Hz 微抖，又严格与 3 秒持续峰值口径对齐
        let sustained = applyThreeSecondSustainedWindow(to: despiked, metric: metric)

        // 3. 距离等宽分桶降采样（保峰混合策略）：巡航段取分桶均值保持顺滑，真实冲刺/爬坡波峰与全局峰值分桶保留持续峰值，绝不把真实 3 秒峰值过度抹扁
        let startDist = sustained[0].distanceFromStart
        let endDist = sustained[sustained.count - 1].distanceFromStart
        let totalSpan = endDist - startDist

        let binned: [TrackPoint]
        if totalSpan > 10.0 && sustained.count > targetBins {
            binned = downsampleByDistanceBins(
                sustained,
                metric: metric,
                startDistance: startDist,
                endDistance: endDist,
                binCount: max(20, targetBins)
            )
        } else {
            binned = sustained
        }

        // 4. 轻度 3 点加权平滑（0.25 / 0.50 / 0.25），但保护全局与显著局部波峰不被二次削平
        return applyThreePointSmoothing(to: binned, metric: metric)
    }

    private static func mergeCluster(
        _ slice: ArraySlice<TrackPoint>,
        preferMovingSpeed: Bool,
        globalMinAltitude: Double? = nil,
        globalMaxAltitude: Double? = nil
    ) -> TrackPoint {
        let base = slice.last!
        let movingPoints = slice.filter { $0.speed >= stationarySpeedThresholdMps }
        let speedSource = (preferMovingSpeed && !movingPoints.isEmpty) ? movingPoints : Array(slice)
        let avgSpeed = speedSource.reduce(0.0) { $0 + max(0, $1.speed) } / Double(speedSource.count)
        let avgPower = speedSource.reduce(0.0) { $0 + effectivePower(for: $1) } / Double(speedSource.count)

        let resolvedAltitude: Double
        if let globalMax = globalMaxAltitude,
           slice.contains(where: { abs($0.altitude - globalMax) <= 1e-6 }) {
            resolvedAltitude = globalMax
        } else if let globalMin = globalMinAltitude,
                  slice.contains(where: { abs($0.altitude - globalMin) <= 1e-6 }) {
            resolvedAltitude = globalMin
        } else {
            resolvedAltitude = slice.reduce(0.0) { $0 + $1.altitude } / Double(slice.count)
        }

        let avgGrade = slice.reduce(0.0) { $0 + $1.grade } / Double(slice.count)

        let validHRs = slice.compactMap(\.heartRate).filter { PhysiologyBounds.isValidHeartRateSample($0) }
        let avgHR: Int? = validHRs.isEmpty
            ? base.heartRate.flatMap { PhysiologyBounds.isValidHeartRateSample($0) ? $0 : nil }
            : Int((Double(validHRs.reduce(0, +)) / Double(validHRs.count)).rounded())

        let validCadences = slice.compactMap(\.cadence).filter { $0 >= 0 && Double($0) <= CadenceMetricsProcessor.maxValidRPM }
        let avgCadence: Int?
        if validCadences.isEmpty {
            avgCadence = base.cadence
        } else {
            let positiveCadences = validCadences.filter { $0 > 0 }
            let cadenceSource = positiveCadences.isEmpty ? validCadences : positiveCadences
            avgCadence = Int((Double(cadenceSource.reduce(0, +)) / Double(cadenceSource.count)).rounded())
        }

        let gearSource = slice.last(where: { $0.rearGearIndex != nil || $0.rearGearTeeth != nil }) ?? base

        return base.updating(
            altitude: resolvedAltitude,
            speed: avgSpeed,
            heartRate: avgHR,
            estimatedPower: avgPower,
            grade: avgGrade,
            cadence: avgCadence,
            frontGearIndex: gearSource.frontGearIndex,
            rearGearIndex: gearSource.rearGearIndex,
            frontGearTeeth: gearSource.frontGearTeeth,
            rearGearTeeth: gearSource.rearGearTeeth
        )
    }

    private static func applyDespike(
        to points: [TrackPoint],
        metric: RideChartMetric,
        precomputedDespikedValues: [Double]? = nil
    ) -> [TrackPoint] {
        guard points.count >= 3 else { return points }
        let despikedSpeeds: [Double]?
        let despikedPowers: [Double]?
        if let precomputedDespikedValues, precomputedDespikedValues.count == points.count {
            despikedSpeeds = metric == .speed ? precomputedDespikedValues : nil
            despikedPowers = metric == .power ? precomputedDespikedValues : nil
        } else {
            let timestamps = points.map(\.timestamp)
            despikedSpeeds = metric == .speed
                ? PeakSpeedTracker.despikeSpeedSeries(
                    points.map(\.speed),
                    timestamps: timestamps,
                    gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds
                )
                : nil
            despikedPowers = {
                guard metric == .power else { return nil }
                let gated = points.map(effectivePower(for:))
                var despiked = PeakPowerTracker.despikePowerSeries(
                    gated,
                    timestamps: timestamps,
                    gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds
                )
                for idx in points.indices where points[idx].cadence == 0 {
                    despiked[idx] = 0
                }
                return despiked
            }()
        }

        var result = points
        for idx in points.indices {
            let old = points[idx]
            let newSpeed = despikedSpeeds?[idx] ?? old.speed
            let newPower = despikedPowers?[idx] ?? old.estimatedPower
            if abs(newSpeed - old.speed) > 1e-6 || abs(newPower - old.estimatedPower) > 1e-6 {
                result[idx] = old.updating(
                    speed: newSpeed,
                    estimatedPower: newPower
                )
            }
        }
        return result
    }

    /// 计算与 3 秒持续峰值同源的逐点 3 秒滑动窗口均值（不跨越 >15s 暂停断档；稀疏采样 dt >= 3s 时保持原清洗值）。
    private static func applyThreeSecondSustainedWindow(
        to points: [TrackPoint],
        metric: RideChartMetric
    ) -> [TrackPoint] {
        guard points.count >= 3, metric == .speed || metric == .power else { return points }
        let windowSeconds: TimeInterval = 3.0
        let maxGap: TimeInterval = PhysiologyBounds.offlineSeriesDespikeGapSeconds

        var result = points
        var windowStart = 0

        for idx in points.indices {
            if idx > 0 {
                let stepDt = points[idx].timestamp.timeIntervalSince(points[idx - 1].timestamp)
                if !stepDt.isFinite || stepDt < 0 || stepDt > maxGap {
                    windowStart = idx
                }
            }

            let currTime = points[idx].timestamp
            while windowStart < idx,
                  currTime.timeIntervalSince(points[windowStart].timestamp) >= windowSeconds - 1e-9 {
                windowStart += 1
            }

            let windowCount = idx - windowStart + 1
            guard windowCount >= 2 else { continue }

            let old = points[idx]
            if metric == .power && old.cadence == 0 {
                if old.estimatedPower != 0 {
                    result[idx] = old.updating(estimatedPower: 0)
                }
                continue
            }

            var sum = 0.0
            for j in windowStart...idx {
                sum += (metric == .speed) ? max(0, points[j].speed) : effectivePower(for: points[j])
            }
            let avg = sum / Double(windowCount)
            result[idx] = old.updating(
                speed: metric == .speed ? avg : old.speed,
                estimatedPower: metric == .power ? avg : old.estimatedPower
            )
        }
        return result
    }

    private static func downsampleByDistanceBins(
        _ points: [TrackPoint],
        metric: RideChartMetric,
        startDistance: Double,
        endDistance: Double,
        binCount: Int
    ) -> [TrackPoint] {
        let span = max(1e-3, endDistance - startDistance)
        let interiorBins = max(2, binCount - 2)
        let binWidth = span / Double(interiorBins)
        let isCadence = (metric == .cadence)

        let globalPeakValue: Double = points.reduce(0.0) { partial, pt in
            let v: Double
            switch metric {
            case .speed:
                v = max(0, pt.speed)
            case .power:
                v = effectivePower(for: pt)
            case .cadence:
                if let rpm = pt.cadence, rpm > 0, Double(rpm) <= CadenceMetricsProcessor.maxValidRPM {
                    v = Double(rpm)
                } else {
                    v = 0
                }
            default:
                v = 0
            }
            return max(partial, v)
        }
        let peakProminenceAbsThreshold: Double = switch metric {
        case .power: 25.0
        case .cadence: 8.0
        default: 1.0
        }

        var output: [TrackPoint] = []
        output.reserveCapacity(binCount)
        output.append(points[0])

        var cursor = 1
        let lastIndex = points.count - 1

        for bin in 0..<interiorBins {
            let binEnd = startDistance + Double(bin + 1) * binWidth
            var sumDist = 0.0
            var sumSpeed = 0.0
            var sumPower = 0.0
            var sumAlt = 0.0
            var sumGrade = 0.0
            var sumHR = 0.0
            var hrCount = 0
            var sumCadence = 0.0
            var cadenceCount = 0
            var count = 0
            var peakIndexInBin = cursor
            var peakValInBin = -Double.infinity

            let binStartCursor = cursor
            while cursor < lastIndex && points[cursor].distanceFromStart <= binEnd {
                let pt = points[cursor]
                let ptPower = effectivePower(for: pt)
                sumDist += pt.distanceFromStart
                sumSpeed += max(0, pt.speed)
                sumPower += ptPower
                sumAlt += pt.altitude
                sumGrade += pt.grade
                if let hr = pt.heartRate, PhysiologyBounds.isValidHeartRateSample(hr) {
                    sumHR += Double(hr)
                    hrCount += 1
                }
                if isCadence {
                    if let rpm = pt.cadence, PhysiologyBounds.isValidCadenceRPM(rpm, allowZero: true) {
                        let rpmDouble = Double(rpm)
                        sumCadence += rpmDouble
                        cadenceCount += 1
                        if rpmDouble > peakValInBin {
                            peakValInBin = rpmDouble
                            peakIndexInBin = cursor
                        }
                    }
                } else {
                    let metricVal = (metric == .speed) ? max(0, pt.speed) : ptPower
                    if metricVal > peakValInBin {
                        peakValInBin = metricVal
                        peakIndexInBin = cursor
                    }
                }
                count += 1
                cursor += 1
            }

            guard count > 0 else { continue }
            let meanSpeed = sumSpeed / Double(count)
            let meanPower = sumPower / Double(count)

            let usePeak: Bool
            let resolvedCadence: Int?
            if isCadence {
                let meanCadence: Double? = cadenceCount > 0 ? (sumCadence / Double(cadenceCount)) : nil
                let containsGlobalPeak = globalPeakValue > 0 && peakValInBin >= globalPeakValue
                let hasProminentPeak: Bool = if let mean = meanCadence, mean > 0 {
                    peakValInBin > mean * 1.15 && (peakValInBin - mean) >= peakProminenceAbsThreshold
                } else {
                    false
                }
                usePeak = cadenceCount > 0 && (containsGlobalPeak || hasProminentPeak)
                if usePeak {
                    resolvedCadence = Int(peakValInBin.rounded())
                } else if let mean = meanCadence {
                    resolvedCadence = Int(mean.rounded())
                } else {
                    resolvedCadence = nil
                }
            } else {
                let meanMetric = (metric == .speed) ? meanSpeed : meanPower
                let containsGlobalPeak = globalPeakValue > 0 && peakValInBin >= globalPeakValue - 1e-4
                let hasProminentPeak = peakValInBin > meanMetric * 1.15 && (peakValInBin - meanMetric) > peakProminenceAbsThreshold
                usePeak = containsGlobalPeak || hasProminentPeak
                resolvedCadence = nil
            }

            let anchor = usePeak ? points[peakIndexInBin] : points[binStartCursor + count / 2]
            let targetDist = usePeak ? anchor.distanceFromStart : (sumDist / Double(count))

            // 确保与前一点的距离严格递增
            let prevDist = output.last?.distanceFromStart ?? startDistance
            let safeDist = max(targetDist, prevDist + 1e-3)
            if safeDist >= endDistance - 1e-3 {
                continue
            }

            let resolvedSpeed = (metric == .speed && usePeak) ? max(0, anchor.speed) : meanSpeed
            let resolvedPower: Double = if isCadence {
                meanPower
            } else if metric == .power && usePeak {
                effectivePower(for: anchor)
            } else {
                anchor.cadence == 0 ? 0 : meanPower
            }
            let resolvedHR: Int? = hrCount > 0 ? Int((sumHR / Double(hrCount)).rounded()) : anchor.heartRate

            output.append(
                anchor.updating(
                    altitude: sumAlt / Double(count),
                    speed: resolvedSpeed,
                    heartRate: resolvedHR,
                    estimatedPower: resolvedPower,
                    grade: sumGrade / Double(count),
                    distanceFromStart: safeDist,
                    cadence: isCadence ? resolvedCadence : anchor.cadence
                )
            )
        }

        if let last = points.last {
            if let prev = output.last, last.distanceFromStart > prev.distanceFromStart + 1e-4 {
                output.append(last)
            } else if output.count == 1 {
                output.append(last)
            }
        }
        return output
    }

    private static func applyThreePointSmoothing(
        to points: [TrackPoint],
        metric: RideChartMetric
    ) -> [TrackPoint] {
        guard points.count >= 3 else { return points }

        let isCadence = (metric == .cadence)
        let maxBridgeGapSeconds = PhysiologyBounds.offlineSeriesDespikeGapSeconds
        let globalPeak: Double = points.reduce(0.0) { partial, pt in
            let v: Double
            switch metric {
            case .speed:
                v = pt.speed.isFinite ? pt.speed : 0
            case .power:
                v = effectivePower(for: pt)
            case .cadence:
                if let rpm = pt.cadence, rpm > 0, Double(rpm) <= CadenceMetricsProcessor.maxValidRPM {
                    v = Double(rpm)
                } else {
                    v = 0
                }
            default:
                v = 0
            }
            return max(partial, v)
        }

        var result = points
        for idx in 1..<(points.count - 1) {
            let prev = points[idx - 1]
            let curr = points[idx]
            let next = points[idx + 1]

            if metric == .power && curr.cadence == 0 {
                continue
            }

            let prevVal: Double
            let currVal: Double
            let nextVal: Double
            if isCadence {
                guard let prevCad = prev.cadence, prevCad >= 0,
                      let currCad = curr.cadence, currCad > 0,
                      let nextCad = next.cadence, nextCad >= 0 else {
                    continue
                }
                let leftDt = curr.timestamp.timeIntervalSince(prev.timestamp)
                let rightDt = next.timestamp.timeIntervalSince(curr.timestamp)
                guard leftDt.isFinite, leftDt >= 0, leftDt <= maxBridgeGapSeconds,
                      rightDt.isFinite, rightDt >= 0, rightDt <= maxBridgeGapSeconds else {
                    continue
                }
                prevVal = Double(prevCad)
                currVal = Double(currCad)
                nextVal = Double(nextCad)
            } else {
                currVal = (metric == .speed) ? curr.speed : effectivePower(for: curr)
                prevVal = (metric == .speed) ? prev.speed : effectivePower(for: prev)
                nextVal = (metric == .speed) ? next.speed : effectivePower(for: next)
            }

            // 保护全局持续峰值与显著局部波峰不被 3 点平滑二次削平，确保图表视觉最高点与下方统计数字口径一致
            let isGlobalPeak = globalPeak > 0 && currVal >= globalPeak - 1e-4
            let isProminentLocalPeak = currVal >= prevVal && currVal >= nextVal
                && currVal > max(prevVal, nextVal) * 1.08
            if isGlobalPeak || isProminentLocalPeak {
                continue
            }

            let smoothedVal = max(0, prevVal * 0.25 + currVal * 0.50 + nextVal * 0.25)
            switch metric {
            case .speed:
                result[idx] = curr.updating(speed: smoothedVal, estimatedPower: effectivePower(for: curr))
            case .power:
                result[idx] = curr.updating(estimatedPower: smoothedVal)
            case .cadence:
                let smoothedRPM = Int(smoothedVal.rounded())
                if smoothedRPM != curr.cadence {
                    result[idx] = curr.updating(cadence: max(0, smoothedRPM))
                }
            default:
                break
            }
        }
        return result
    }

    // MARK: - 踏频曲线序列降采样与轻度平滑（复用统一分箱与 3 点平滑底座）

    private static func buildSmoothCadenceSeries(
        from sanitizedPoints: [TrackPoint],
        targetBins: Int
    ) -> [TrackPoint] {
        let hasValidCadence = sanitizedPoints.contains { point in
            guard let rpm = point.cadence else { return false }
            return rpm > 0 && Double(rpm) <= CadenceMetricsProcessor.maxValidRPM
        }
        guard hasValidCadence else { return [] }

        let deduped = collapseDuplicateDistances(sanitizedPoints, preferMovingSpeed: false)
        guard deduped.count >= 2 else { return deduped }

        let startDist = deduped[0].distanceFromStart
        let endDist = deduped[deduped.count - 1].distanceFromStart
        let totalSpan = endDist - startDist

        let binned: [TrackPoint]
        if deduped.count > targetBins {
            if totalSpan > 10.0 {
                binned = downsampleByDistanceBins(
                    deduped,
                    metric: .cadence,
                    startDistance: startDist,
                    endDistance: endDist,
                    binCount: max(20, targetBins)
                )
            } else {
                binned = ChartDownsampler.downsample(deduped, metric: .cadence, maxPoints: targetBins)
            }
        } else {
            binned = deduped
        }

        return applyThreePointSmoothing(to: binned, metric: .cadence)
    }
}

// MARK: - 心率图表序列去阶梯与端到端 Double 平滑器

/// 心率面积图专用 `Double` 精度显示样本（绝不回写或修改原始 `TrackPoint.heartRate: Int?`）。
nonisolated struct HeartRateDisplaySample: Sendable, Equatable {
    let timestamp: Date
    let distanceMeters: Double
    let bpm: Double
    let segmentID: Int
}

/// 仅用于心率面积图渲染的显示层端到端 `Double` 精度去阶梯、距离分桶均值与轻度二项平滑器
/// （绝不修改原始 `trackPoints` 及权威 `robustMaxHeartRate` / `averageHeartRate` / `heartRateZoneSeconds`）。
nonisolated enum HeartRateChartSmoother: Sendable {
    static let defaultMaxBridgeGapSeconds: TimeInterval = 360.0
    static let defaultPauseSegmentGapSeconds: TimeInterval = PhysiologyBounds.offlineHeartRateSignalTimeoutSeconds
    static let defaultDisplayBins: Int = 130
    static let defaultSpatialBlackoutMinMeters: Double = 1_000.0
    static let defaultSpatialBlackoutFraction: Double = 0.08
    private static let duplicateDistanceEpsilonMeters: Double = 0.5

    /// 端到端 `Double` 精度心率显示曲线构建管道：
    /// 1. 过滤有效去毛刺心率样本（跳过 `nil`/无效值），仅在 `> 45s` 时间暂停处阻止去阶梯跨暂停造假斜坡，
    ///    所有去阶梯结果保持在单一连续距离有序数组中（绝不因红灯暂停或瞬时 `nil` 丢点把距离轴图表切碎）；
    /// 2. 仅当出现真实大跨度空间断流（`> max(1.0 km, totalDistanceKm * 0.08)` 且中间零心率样本）时切分视觉分段；
    /// 3. 合并同段内重复距离点（`< 0.5 m`，彻底消除红灯同坐标垂直断崖），按全段距离统一等宽分桶求 `Double` 均值并精确保留全局峰值桶；
    /// 4. 执行 1 轮轻度 `Double` 精度 3 点二项平滑（`[0.25, 0.50, 0.25]`），严格保护段首尾与全局峰值，零整数取整回弹。
    static func buildDisplaySeries(
        from despikedPoints: [TrackPoint],
        targetBins: Int = defaultDisplayBins,
        maxSegmentGapSeconds: TimeInterval = defaultPauseSegmentGapSeconds,
        smoothingPasses: Int = 1
    ) -> [HeartRateDisplaySample] {
        let continuous = deStaircaseContinuous(
            despikedPoints,
            maxSegmentGapSeconds: maxSegmentGapSeconds
        )
        guard !continuous.isEmpty else { return [] }
        guard continuous.count >= 2 else { return continuous }

        let globalPeak = continuous.reduce(-Double.infinity) { max($0, $1.bpm) }
        let deduped = collapseDuplicateDistancesContinuous(continuous, globalPeak: globalPeak)
        guard deduped.count >= 2 else { return deduped }

        let binned = downsampleByDistanceBinsContinuous(
            deduped,
            targetBins: max(20, targetBins),
            globalPeak: globalPeak
        )
        return smoothThreePointContinuous(
            binned,
            passes: max(0, smoothingPasses),
            preserveGlobalPeak: true
        )
    }

    /// 兼容入口：对 `[TrackPoint]` 执行与显示层同源的去阶梯插值（供旧调用方与单测验证峰值锚点保持）。
    static func deStaircase(
        _ points: [TrackPoint],
        maxBridgeGapSeconds: TimeInterval = defaultMaxBridgeGapSeconds
    ) -> [TrackPoint] {
        guard points.count >= 2 else { return points }

        let interpolated = deStaircaseIndexedValues(
            points,
            maxSegmentGapSeconds: maxBridgeGapSeconds
        )
        var result = points
        for (idx, bpm) in interpolated {
            let roundedHR = Int(bpm.rounded())
            if roundedHR != result[idx].heartRate {
                result[idx] = result[idx].updating(heartRate: roundedHR)
            }
        }
        return result
    }

    private struct ConstantRun {
        let start: Int
        let end: Int
        let heartRate: Int
        var length: Int { end - start + 1 }
    }

    private struct ValidHeartRatePoint {
        let originalIndex: Int
        let timestamp: Date
        let distanceMeters: Double
        let heartRate: Int
    }

    /// 返回已完成 `Double` 精度去阶梯插值的连续距离有序显示样本数组：
    /// - 跳过 `nil`/无效心率点，不在 `> maxSegmentGapSeconds`（默认 45s）暂停处跨时间线性桥接；
    /// - 视觉 `segmentID` 仅在真实大跨度空间断流（`> max(1.0 km, totalDistance * 0.08)`）时递增，常规城市红灯暂停与短丢点保持单段连续。
    static func deStaircaseContinuous(
        _ points: [TrackPoint],
        maxSegmentGapSeconds: TimeInterval = defaultPauseSegmentGapSeconds
    ) -> [HeartRateDisplaySample] {
        guard !points.isEmpty else { return [] }

        var valid: [ValidHeartRatePoint] = []
        valid.reserveCapacity(points.count)
        for (idx, pt) in points.enumerated() {
            guard let hr = pt.heartRate,
                  PhysiologyBounds.isValidHeartRateSample(hr) else {
                continue
            }
            let dist = pt.distanceFromStart.isFinite ? max(0, pt.distanceFromStart) : 0
            valid.append(
                ValidHeartRatePoint(
                    originalIndex: idx,
                    timestamp: pt.timestamp,
                    distanceMeters: dist,
                    heartRate: hr
                )
            )
        }
        guard !valid.isEmpty else { return [] }

        let totalDistanceMeters = max(0, (valid.last?.distanceMeters ?? 0) - (valid.first?.distanceMeters ?? 0))
        let spatialBlackoutThreshold = max(
            defaultSpatialBlackoutMinMeters,
            totalDistanceMeters * defaultSpatialBlackoutFraction
        )
        let enableSpatialSplit = totalDistanceMeters > spatialBlackoutThreshold

        var deStaircasedBpm = [Double](repeating: 0, count: valid.count)
        var chunkStart = 0
        while chunkStart < valid.count {
            var chunkEnd = chunkStart
            while chunkEnd + 1 < valid.count {
                let curr = valid[chunkEnd]
                let next = valid[chunkEnd + 1]
                let dt = next.timestamp.timeIntervalSince(curr.timestamp)
                let distGap = next.distanceMeters - curr.distanceMeters
                if !dt.isFinite || dt < 0 || dt > maxSegmentGapSeconds {
                    break
                }
                if enableSpatialSplit && distGap > spatialBlackoutThreshold {
                    break
                }
                chunkEnd += 1
            }

            let chunkValues = interpolatePlateauChunk(
                source: valid,
                range: chunkStart...chunkEnd
            )
            for (offset, idx) in (chunkStart...chunkEnd).enumerated() {
                deStaircasedBpm[idx] = chunkValues[offset]
            }
            chunkStart = chunkEnd + 1
        }

        var samples: [HeartRateDisplaySample] = []
        samples.reserveCapacity(valid.count)
        var spatialSegmentID = 0
        for idx in valid.indices {
            if idx > 0 && enableSpatialSplit {
                let distGap = valid[idx].distanceMeters - valid[idx - 1].distanceMeters
                if distGap > spatialBlackoutThreshold {
                    spatialSegmentID += 1
                }
            }
            let v = valid[idx]
            samples.append(
                HeartRateDisplaySample(
                    timestamp: v.timestamp,
                    distanceMeters: v.distanceMeters,
                    bpm: deStaircasedBpm[idx],
                    segmentID: spatialSegmentID
                )
            )
        }
        return samples
    }

    private static func deStaircaseIndexedValues(
        _ points: [TrackPoint],
        maxSegmentGapSeconds: TimeInterval
    ) -> [(index: Int, bpm: Double)] {
        var valid: [ValidHeartRatePoint] = []
        valid.reserveCapacity(points.count)
        for (idx, pt) in points.enumerated() {
            guard let hr = pt.heartRate,
                  PhysiologyBounds.isValidHeartRateSample(hr) else {
                continue
            }
            let dist = pt.distanceFromStart.isFinite ? max(0, pt.distanceFromStart) : 0
            valid.append(
                ValidHeartRatePoint(
                    originalIndex: idx,
                    timestamp: pt.timestamp,
                    distanceMeters: dist,
                    heartRate: hr
                )
            )
        }
        guard !valid.isEmpty else { return [] }

        var output: [(index: Int, bpm: Double)] = []
        output.reserveCapacity(valid.count)
        var chunkStart = 0
        while chunkStart < valid.count {
            var chunkEnd = chunkStart
            while chunkEnd + 1 < valid.count {
                let dt = valid[chunkEnd + 1].timestamp.timeIntervalSince(valid[chunkEnd].timestamp)
                if !dt.isFinite || dt < 0 || dt > maxSegmentGapSeconds {
                    break
                }
                chunkEnd += 1
            }
            let chunkValues = interpolatePlateauChunk(source: valid, range: chunkStart...chunkEnd)
            for (offset, idx) in (chunkStart...chunkEnd).enumerated() {
                output.append((valid[idx].originalIndex, chunkValues[offset]))
            }
            chunkStart = chunkEnd + 1
        }
        return output
    }

    /// 对单个时间连续有效心率块执行 `Double` 精度去阶梯线性插值（移除 `>= 2 bpm` 跳变门限，消除 `±1 bpm` 渐进平台与多 bpm 持值阶梯）。
    private static func interpolatePlateauChunk(
        source: [ValidHeartRatePoint],
        range: ClosedRange<Int>
    ) -> [Double] {
        let count = range.upperBound - range.lowerBound + 1
        if count <= 1 {
            return [Double(source[range.lowerBound].heartRate)]
        }

        var runs: [ConstantRun] = []
        var runStart = range.lowerBound
        var runHR = source[runStart].heartRate

        for idx in (range.lowerBound + 1)...range.upperBound {
            let hr = source[idx].heartRate
            if hr != runHR {
                runs.append(ConstantRun(start: runStart, end: idx - 1, heartRate: runHR))
                runStart = idx
                runHR = hr
            }
        }
        runs.append(ConstantRun(start: runStart, end: range.upperBound, heartRate: runHR))

        // 仅当存在至少 2 个不同平台且包含连续 >= 2 点的等值平台时执行去阶梯插值
        guard runs.count >= 2, runs.contains(where: { $0.length >= 2 }) else {
            return range.map { Double(source[$0].heartRate) }
        }

        // 为每个平台取时间锚点：首段取起点、末段取终点；
        // 中间局部峰值平台直接吸附到平台内的真实采样时间戳，确保精确峰值永不被插值削平。
        var anchors: [(timestamp: Date, bpm: Double)] = []
        anchors.reserveCapacity(runs.count)
        for (idx, run) in runs.enumerated() {
            let anchorDate: Date
            if idx == 0 {
                anchorDate = source[run.start].timestamp
            } else if idx == runs.count - 1 {
                anchorDate = source[run.end].timestamp
            } else {
                let isInteriorPeakRun = run.heartRate > runs[idx - 1].heartRate
                    && run.heartRate > runs[idx + 1].heartRate
                if isInteriorPeakRun {
                    let snappedIndex = run.start + (run.length / 2)
                    anchorDate = source[snappedIndex].timestamp
                } else {
                    let startT = source[run.start].timestamp.timeIntervalSince1970
                    let endT = source[run.end].timestamp.timeIntervalSince1970
                    anchorDate = Date(timeIntervalSince1970: (startT + endT) * 0.5)
                }
            }
            anchors.append((timestamp: anchorDate, bpm: Double(run.heartRate)))
        }

        var values: [Double] = []
        values.reserveCapacity(count)
        var cursor = 0
        for idx in range {
            let t = source[idx].timestamp
            while cursor + 1 < anchors.count && anchors[cursor + 1].timestamp <= t {
                cursor += 1
            }

            let interpolatedBpm: Double
            if t <= anchors[0].timestamp {
                interpolatedBpm = anchors[0].bpm
            } else if cursor + 1 >= anchors.count {
                interpolatedBpm = anchors[anchors.count - 1].bpm
            } else {
                let left = anchors[cursor]
                let right = anchors[cursor + 1]
                let gap = right.timestamp.timeIntervalSince(left.timestamp)
                if gap > 1e-6 {
                    let fraction = min(1.0, max(0.0, t.timeIntervalSince(left.timestamp) / gap))
                    interpolatedBpm = left.bpm + (right.bpm - left.bpm) * fraction
                } else {
                    interpolatedBpm = (left.bpm + right.bpm) * 0.5
                }
            }
            values.append(interpolatedBpm)
        }
        return values
    }

    private static func collapseDuplicateDistancesContinuous(
        _ samples: [HeartRateDisplaySample],
        globalPeak: Double
    ) -> [HeartRateDisplaySample] {
        guard samples.count >= 2 else { return samples }

        var collapsed: [HeartRateDisplaySample] = []
        collapsed.reserveCapacity(samples.count)

        var idx = 0
        while idx < samples.count {
            let groupStart = idx
            let anchorDist = samples[idx].distanceMeters
            let segID = samples[idx].segmentID
            var groupEnd = idx
            while groupEnd + 1 < samples.count,
                  samples[groupEnd + 1].segmentID == segID,
                  (samples[groupEnd + 1].distanceMeters - anchorDist) < duplicateDistanceEpsilonMeters {
                groupEnd += 1
            }

            if groupStart == groupEnd {
                collapsed.append(samples[groupStart])
            } else {
                var sumBpm = 0.0
                var peakIdx: Int?
                for j in groupStart...groupEnd {
                    sumBpm += samples[j].bpm
                    if samples[j].bpm >= globalPeak - 1e-6 {
                        peakIdx = j
                    }
                }
                if let peakIdx {
                    collapsed.append(samples[peakIdx])
                } else {
                    let count = Double(groupEnd - groupStart + 1)
                    let mid = samples[groupStart + (groupEnd - groupStart) / 2]
                    collapsed.append(
                        HeartRateDisplaySample(
                            timestamp: mid.timestamp,
                            distanceMeters: anchorDist,
                            bpm: sumBpm / count,
                            segmentID: segID
                        )
                    )
                }
            }
            idx = groupEnd + 1
        }

        if collapsed.count == 1, let first = samples.first, let last = samples.last {
            return [first, last]
        }
        return collapsed
    }

    /// 按连续段分配距离等宽分桶并求 `Double` 均值，严格保留全局峰值桶精确值且不跨越暂停断档。
    private static func downsampleByDistanceBinsContinuous(
        _ samples: [HeartRateDisplaySample],
        targetBins: Int,
        globalPeak: Double
    ) -> [HeartRateDisplaySample] {
        guard samples.count > targetBins, samples.count >= 3 else { return samples }

        // 按 segmentID 切分连续段，按各段点数比例分配目标桶数
        var segments: [Range<Int>] = []
        var start = 0
        while start < samples.count {
            let segID = samples[start].segmentID
            var end = start + 1
            while end < samples.count && samples[end].segmentID == segID {
                end += 1
            }
            segments.append(start..<end)
            start = end
        }

        let totalPoints = samples.count
        var output: [HeartRateDisplaySample] = []
        output.reserveCapacity(targetBins + segments.count * 2)

        for segRange in segments {
            let segCount = segRange.count
            let segBudget = max(4, Int((Double(targetBins) * Double(segCount) / Double(totalPoints)).rounded()))
            if segCount <= segBudget || segCount < 3 {
                output.append(contentsOf: samples[segRange])
                continue
            }

            let first = samples[segRange.lowerBound]
            let last = samples[segRange.upperBound - 1]
            let startDist = first.distanceMeters
            let endDist = last.distanceMeters
            let span = endDist - startDist
            let interiorBins = max(2, segBudget - 2)

            output.append(first)
            let lastIdx = segRange.upperBound - 1

            if span > 10.0 {
                let binWidth = span / Double(interiorBins)
                var cursor = segRange.lowerBound + 1

                for bin in 0..<interiorBins {
                    let binEnd = startDist + Double(bin + 1) * binWidth
                    var sumDist = 0.0
                    var sumBpm = 0.0
                    var sumTime = 0.0
                    var count = 0
                    var peakIdx = cursor
                    var peakVal = -Double.infinity

                    while cursor < lastIdx && samples[cursor].distanceMeters <= binEnd {
                        let s = samples[cursor]
                        sumDist += s.distanceMeters
                        sumBpm += s.bpm
                        sumTime += s.timestamp.timeIntervalSince1970
                        if s.bpm > peakVal {
                            peakVal = s.bpm
                            peakIdx = cursor
                        }
                        count += 1
                        cursor += 1
                    }

                    guard count > 0 else { continue }
                    let usePeak = peakVal >= globalPeak - 1e-6
                    let targetDist = usePeak ? samples[peakIdx].distanceMeters : (sumDist / Double(count))
                    let prevDist = output.last?.distanceMeters ?? startDist
                    let safeDist = max(targetDist, prevDist + 0.02)
                    if safeDist >= endDist - 0.02 { continue }

                    let resolvedBpm = usePeak ? samples[peakIdx].bpm : (sumBpm / Double(count))
                    let resolvedTime = usePeak
                        ? samples[peakIdx].timestamp
                        : Date(timeIntervalSince1970: sumTime / Double(count))
                    output.append(
                        HeartRateDisplaySample(
                            timestamp: resolvedTime,
                            distanceMeters: safeDist,
                            bpm: resolvedBpm,
                            segmentID: first.segmentID
                        )
                    )
                }
            } else {
                // 室内/原地骑行兜底：按等点数分桶均值（保留全局峰值）
                let interiorCount = segCount - 2
                for bin in 0..<interiorBins {
                    let lo = segRange.lowerBound + 1 + (bin * interiorCount) / interiorBins
                    let hi = min(lastIdx, segRange.lowerBound + 1 + ((bin + 1) * interiorCount) / interiorBins)
                    guard lo < hi else { continue }
                    var sumDist = 0.0
                    var sumBpm = 0.0
                    var sumTime = 0.0
                    var peakIdx = lo
                    var peakVal = -Double.infinity
                    for idx in lo..<hi {
                        let s = samples[idx]
                        sumDist += s.distanceMeters
                        sumBpm += s.bpm
                        sumTime += s.timestamp.timeIntervalSince1970
                        if s.bpm > peakVal {
                            peakVal = s.bpm
                            peakIdx = idx
                        }
                    }
                    let cnt = Double(hi - lo)
                    let usePeak = peakVal >= globalPeak - 1e-6
                    output.append(
                        HeartRateDisplaySample(
                            timestamp: usePeak ? samples[peakIdx].timestamp : Date(timeIntervalSince1970: sumTime / cnt),
                            distanceMeters: usePeak ? samples[peakIdx].distanceMeters : (sumDist / cnt),
                            bpm: usePeak ? samples[peakIdx].bpm : (sumBpm / cnt),
                            segmentID: first.segmentID
                        )
                    )
                }
            }

            if let prev = output.last, last.distanceMeters > prev.distanceMeters + 1e-4 || last.segmentID != prev.segmentID {
                output.append(last)
            }
        }

        return output
    }

    /// `Double` 精度 3 点二项平滑（`[0.25, 0.50, 0.25]`），严格保护段边界、大跨度空间断档与全局峰值，不做整数取整。
    static func smoothThreePointContinuous(
        _ samples: [HeartRateDisplaySample],
        passes: Int = 1,
        preserveGlobalPeak: Bool = true
    ) -> [HeartRateDisplaySample] {
        guard samples.count >= 3, passes > 0 else { return samples }

        let globalPeak: Double? = preserveGlobalPeak
            ? samples.reduce(-Double.infinity) { max($0, $1.bpm) }
            : nil

        var current = samples
        for _ in 0..<passes {
            var next = current
            for idx in 1..<(current.count - 1) {
                let prev = current[idx - 1]
                let curr = current[idx]
                let after = current[idx + 1]

                guard prev.segmentID == curr.segmentID, after.segmentID == curr.segmentID else {
                    continue
                }
                if let globalPeak, abs(curr.bpm - globalPeak) < 1e-6 {
                    continue
                }

                let smoothed = prev.bpm * 0.25 + curr.bpm * 0.50 + after.bpm * 0.25
                next[idx] = HeartRateDisplaySample(
                    timestamp: curr.timestamp,
                    distanceMeters: curr.distanceMeters,
                    bpm: smoothed,
                    segmentID: curr.segmentID
                )
            }
            current = next
        }
        return current
    }
}

// MARK: - 详情页图表与汇总同源展示指标

/// 详情页指标卡片（心率 / 速度 / 功率 / 踏频 / 海拔）与渲染图表严格自洽的最终展示指标。
/// 若历史老记录持久化的极值字段存在旧算法单点毛刺污染，自动平滑采用与清洗后轨迹/图表一致的稳健极值，彻底消除图文打架。
nonisolated struct RideDisplayMetrics: Sendable, Equatable {
    let averageMovingSpeed: Double
    let maxSpeed: Double
    let averageHeartRate: Int?
    let maxHeartRate: Int?
    let averagePower: Double?
    let normalizedPower: Double?
    let maxPower: Double?
    let minAltitude: Double?
    let maxAltitude: Double?
    let averageCadence: Int?
    let maxCadence: Int?
}

// MARK: - 预计算实心面积图模型（随快照在后台线程一次性构建，彻底脱离 @MainActor init 热路径）

nonisolated struct PreparedMetricSample: Sendable {
    let offset: Int
    let distanceKm: Double
    let value: Double
    let segmentID: Int

    init(offset: Int, distanceKm: Double, value: Double, segmentID: Int = 0) {
        self.offset = offset
        self.distanceKm = distanceKm
        self.value = value
        self.segmentID = segmentID
    }
}

nonisolated struct PreparedElevationSample: Sendable {
    let offset: Int
    let distanceKm: Double
    let mappedAlt: Double
}

nonisolated struct PreparedSolidAreaChartModel: Sendable {
    let maxDistanceKm: Double
    let domain: ClosedRange<Double>
    let hasMeaningfulElevation: Bool
    let xTickStep: Double
    let allXTicks: [Double]
    let allYTicks: [Double]
    let validMetricSeries: [PreparedMetricSample]
    let elevationSilhouetteSeries: [PreparedElevationSample]
    let scrubSourcePoints: [TrackPoint]

    static func empty(for metric: RideChartMetric) -> PreparedSolidAreaChartModel {
        build(
            metric: metric,
            chartPoints: [],
            fullTrackPoints: [],
            showElevationSilhouette: false
        )
    }

    static func build(
        metric: RideChartMetric,
        chartPoints: [TrackPoint],
        fullTrackPoints: [TrackPoint],
        showElevationSilhouette: Bool,
        heartRateDisplaySeries: [HeartRateDisplaySample]? = nil
    ) -> PreparedSolidAreaChartModel {
        let chartMaxMeters = chartPoints.reduce(0.0) { partial, point in
            let d = point.distanceFromStart.isFinite ? max(0, point.distanceFromStart) : 0
            return max(partial, d)
        }
        let hrMaxMeters = (heartRateDisplaySeries ?? []).reduce(0.0) { partial, sample in
            let d = sample.distanceMeters.isFinite ? max(0, sample.distanceMeters) : 0
            return max(partial, d)
        }
        let maxKm = max(0.01, max(chartMaxMeters, hrMaxMeters) / 1000.0)

        let scale = ChartElevationScale(
            points: chartPoints,
            metric: metric,
            elevationBandRatio: 0.94
        )
        let domain = scale.metricDomain
        let xTickInfo = ChartAxisTicks.distanceTicks(maxDistanceKm: maxKm)
        let allXTicks = [0.0] + xTickInfo.labeledTicks + [maxKm]
        let interiorYTicks = ChartAxisTicks.yAxisTicks(
            domain: domain,
            desiredCount: metric == .altitude ? 5 : 4
        )
        let allYTicks = [domain.lowerBound] + interiorYTicks + [domain.upperBound]

        let validMetricSeries: [PreparedMetricSample]
        if metric == .heartRate, let heartRateDisplaySeries, !heartRateDisplaySeries.isEmpty {
            validMetricSeries = buildStrictMonotonicHeartRateSeries(
                samples: heartRateDisplaySeries,
                domain: domain
            )
        } else {
            validMetricSeries = buildStrictMonotonicMetricSeries(
                points: chartPoints,
                metric: metric,
                domain: domain
            )
        }
        let elevationSilhouetteSeries = (showElevationSilhouette && scale.hasMeaningfulElevation)
            ? buildStrictMonotonicElevationSeries(points: chartPoints, scale: scale, domain: domain)
            : []

        let base = chartPoints.count >= 2 ? chartPoints : (fullTrackPoints.isEmpty ? chartPoints : fullTrackPoints)
        let scrubSourcePoints: [TrackPoint]
        if metric == .heartRate {
            let validHR = base.filter { point in
                guard let hr = point.heartRate else { return false }
                return PhysiologyBounds.isValidHeartRateSample(hr)
            }
            scrubSourcePoints = validHR.isEmpty ? base : validHR
        } else if metric == .cadence {
            let validCadence = base.filter { $0.cadence != nil }
            scrubSourcePoints = validCadence.isEmpty ? base : validCadence
        } else {
            scrubSourcePoints = base
        }

        return PreparedSolidAreaChartModel(
            maxDistanceKm: maxKm,
            domain: domain,
            hasMeaningfulElevation: scale.hasMeaningfulElevation,
            xTickStep: xTickInfo.step,
            allXTicks: allXTicks,
            allYTicks: allYTicks,
            validMetricSeries: validMetricSeries,
            elevationSilhouetteSeries: elevationSilhouetteSeries,
            scrubSourcePoints: scrubSourcePoints
        )
    }

    /// 按距离在已平滑曲线序列上做线性插值，供搓擦指示圆点精准贴合渲染曲线（O(log N) 二分查找）。
    func interpolatedValue(atDistanceKm targetKm: Double) -> Double? {
        guard !validMetricSeries.isEmpty, targetKm.isFinite else { return nil }
        if validMetricSeries.count == 1 { return validMetricSeries[0].value }
        if targetKm <= validMetricSeries[0].distanceKm { return validMetricSeries[0].value }
        if targetKm >= validMetricSeries[validMetricSeries.count - 1].distanceKm {
            return validMetricSeries[validMetricSeries.count - 1].value
        }

        var low = 0
        var high = validMetricSeries.count - 1
        while low < high {
            let mid = low + (high - low) / 2
            if validMetricSeries[mid].distanceKm < targetKm {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let upper = validMetricSeries[low]
        guard low > 0 else { return upper.value }
        let lower = validMetricSeries[low - 1]
        let span = upper.distanceKm - lower.distanceKm
        guard span > 1e-9 else { return upper.value }
        let fraction = min(1.0, max(0.0, (targetKm - lower.distanceKm) / span))
        return lower.value + (upper.value - lower.value) * fraction
    }

    private static func buildStrictMonotonicHeartRateSeries(
        samples: [HeartRateDisplaySample],
        domain: ClosedRange<Double>
    ) -> [PreparedMetricSample] {
        var result: [PreparedMetricSample] = []
        result.reserveCapacity(samples.count)
        for (index, sample) in samples.enumerated() {
            guard sample.bpm.isFinite else { continue }
            let distanceKm = sample.distanceMeters.isFinite ? max(0, sample.distanceMeters / 1000.0) : 0
            let clampedValue = min(max(sample.bpm, domain.lowerBound), domain.upperBound)
            if let last = result.last,
               last.segmentID == sample.segmentID,
               distanceKm <= last.distanceKm + 1e-5 {
                result[result.count - 1] = PreparedMetricSample(
                    offset: last.offset,
                    distanceKm: last.distanceKm,
                    value: max(last.value, clampedValue),
                    segmentID: last.segmentID
                )
            } else {
                result.append(
                    PreparedMetricSample(
                        offset: index,
                        distanceKm: distanceKm,
                        value: clampedValue,
                        segmentID: sample.segmentID
                    )
                )
            }
        }
        return result
    }

    private static func buildStrictMonotonicMetricSeries(
        points: [TrackPoint],
        metric: RideChartMetric,
        domain: ClosedRange<Double>
    ) -> [PreparedMetricSample] {
        var result: [PreparedMetricSample] = []
        result.reserveCapacity(points.count)
        for (index, point) in points.enumerated() {
            guard let rawValue = metric.value(from: point), rawValue.isFinite else {
                continue
            }
            let distanceKm = point.distanceFromStart.isFinite ? max(0, point.distanceFromStart / 1000.0) : 0
            let clampedValue = min(max(rawValue, domain.lowerBound), domain.upperBound)
            if let last = result.last, distanceKm <= last.distanceKm + 1e-5 {
                result[result.count - 1] = PreparedMetricSample(
                    offset: last.offset,
                    distanceKm: last.distanceKm,
                    value: (last.value + clampedValue) * 0.5
                )
            } else {
                result.append(
                    PreparedMetricSample(
                        offset: index,
                        distanceKm: distanceKm,
                        value: clampedValue
                    )
                )
            }
        }
        return result
    }

    private static func buildStrictMonotonicElevationSeries(
        points: [TrackPoint],
        scale: ChartElevationScale,
        domain: ClosedRange<Double>
    ) -> [PreparedElevationSample] {
        var result: [PreparedElevationSample] = []
        result.reserveCapacity(points.count)
        for (index, point) in points.enumerated() {
            let distanceKm = point.distanceFromStart.isFinite ? max(0, point.distanceFromStart / 1000.0) : 0
            let mappedAlt = min(max(scale.mappedAltitude(point.altitude), domain.lowerBound), domain.upperBound)
            if let last = result.last, distanceKm <= last.distanceKm + 1e-5 {
                result[result.count - 1] = PreparedElevationSample(
                    offset: last.offset,
                    distanceKm: last.distanceKm,
                    mappedAlt: (last.mappedAlt + mappedAlt) * 0.5
                )
            } else {
                result.append(
                    PreparedElevationSample(
                        offset: index,
                        distanceKm: distanceKm,
                        mappedAlt: mappedAlt
                    )
                )
            }
        }
        return result
    }
}

// MARK: - 详情页预计算数据包

/// 在后台线程一次性完成降采样、预计算图表模型、去毛刺稳健极值统计与每公里分段计算的不可变快照。
nonisolated struct RideAnalyticsSnapshot: Sendable {
    let trackPoints: [TrackPoint]
    let downsampledSeries: [RideChartMetric: [TrackPoint]]
    let preparedCharts: [RideChartMetric: PreparedSolidAreaChartModel]
    let splits: [RideSplit]
    /// 轨迹是否包含有效心率样本（构建时预存，杜绝 SwiftUI `body` 每次刷新全量扫轨迹）。
    let hasHeartRateData: Bool
    /// 轨迹是否包含有效功率样本（构建时预存，严格遵循 `cadence == 0 -> 0 W` 门控）。
    let hasPowerData: Bool
    /// 清洗后轨迹有效海拔最小值（米，与海拔面积图完全同源）；无有效海拔点时为 `nil`。
    let minAltitude: Double?
    /// 清洗后轨迹有效海拔最大值（米，与海拔面积图完全同源）；无有效海拔点时为 `nil`。
    let maxAltitude: Double?
    /// 清洗后轨迹 3 秒持续峰值极速（m/s）。
    let sustainedMaxSpeed: Double?
    /// 清洗后轨迹 3 秒持续峰值功率（W）。
    let sustainedMaxPower: Double?
    /// 清洗后轨迹稳健平均功率（W）。
    let robustAveragePower: Double?
    /// 清洗后轨迹稳健标准化功率（W）。
    let robustNormalizedPower: Double?
    /// 清洗后轨迹稳健平均心率（bpm）。
    let robustAverageHeartRate: Int?
    /// 清洗后轨迹稳健最大心率（bpm，与心率面积图顶点完全同源）。
    let robustMaxHeartRate: Int?
    /// 清洗后轨迹专业非零平均踏频（RPM，排除 0 RPM 滑行段）；无有效踏频点时为 `nil`。
    let robustAverageCadence: Int?
    /// 清洗后轨迹有效峰值踏频（RPM，过滤 > 220 RPM 异常值）；无有效踏频点时为 `nil`。
    let robustMaxCadence: Int?

    static let empty = RideAnalyticsSnapshot(
        trackPoints: [],
        downsampledSeries: [:],
        preparedCharts: [:],
        splits: [],
        hasHeartRateData: false,
        hasPowerData: false,
        minAltitude: nil,
        maxAltitude: nil,
        sustainedMaxSpeed: nil,
        sustainedMaxPower: nil,
        robustAveragePower: nil,
        robustNormalizedPower: nil,
        robustAverageHeartRate: nil,
        robustMaxHeartRate: nil,
        robustAverageCadence: nil,
        robustMaxCadence: nil
    )

    /// 海拔极差（最高海拔 - 最低海拔，米）。
    var altitudeSpan: Double? {
        guard let minAltitude, let maxAltitude else { return nil }
        return max(0, maxAltitude - minAltitude)
    }

    /// 轨迹是否包含有效海拔点。
    var hasValidAltitude: Bool {
        minAltitude != nil && maxAltitude != nil
    }

    /// 海拔极差是否 >= 1 m（决定是否在心率/速度/功率/踏频图背后渲染浅灰海拔山影轮廓）。
    var hasMeaningfulElevation: Bool {
        guard let span = altitudeSpan else { return false }
        return span.isFinite && span >= 1.0
    }

    /// 轨迹是否包含有效踏频样本（存在非零有效踩踏点）。
    var hasCadenceData: Bool {
        robustAverageCadence != nil || robustMaxCadence != nil
    }

    /// 从清洗后轨迹点计算的平均心率（bpm）。
    var averageHeartRate: Int? {
        robustAverageHeartRate
    }

    /// 从清洗后轨迹点计算的最大心率（bpm）。
    var maxHeartRate: Int? {
        robustMaxHeartRate
    }

    /// 从清洗后轨迹点计算的平均功率（W）。
    var averagePower: Double? {
        robustAveragePower
    }

    /// 从清洗后轨迹点计算的 3 秒持续最大功率（W）。
    var maxPower: Double? {
        sustainedMaxPower
    }

    /// 从清洗后轨迹点计算的专业非零平均踏频（RPM）。
    var averageCadence: Int? {
        robustAverageCadence
    }

    /// 从清洗后轨迹点计算的有效峰值踏频（RPM）。
    var maxCadence: Int? {
        robustMaxCadence
    }

    /// 可选平滑降采样后的踏频曲线序列；无有效踏频数据时返回 `nil`。
    var cadenceSeries: [TrackPoint]? {
        let points = chartPoints(for: .cadence)
        return points.isEmpty ? nil : points
    }

    /// 速度图表渲染序列的视觉峰值（m/s）。
    var chartPeakSpeed: Double? {
        let values = chartPoints(for: .speed).map(\.speed).filter { $0.isFinite && $0 >= 0 }
        return values.max()
    }

    /// 功率图表渲染序列的视觉峰值（W）。
    var chartPeakPower: Double? {
        let values = chartPoints(for: .power).compactMap { point -> Double? in
            guard point.cadence != 0, point.estimatedPower.isFinite, point.estimatedPower > 0 else { return nil }
            return point.estimatedPower
        }
        return values.max()
    }

    /// 心率图表渲染序列的视觉峰值（bpm）。
    var chartPeakHeartRate: Int? {
        chartPoints(for: .heartRate).compactMap(\.heartRate).filter { PhysiologyBounds.isValidHeartRateSample($0) }.max()
    }

    /// 踏频图表渲染序列的视觉峰值（RPM）。
    var chartPeakCadence: Int? {
        chartPoints(for: .cadence).compactMap(\.cadence).filter { PhysiologyBounds.isValidCadenceRPM($0, allowZero: false) }.max()
    }

    /// 按 SSOT 物理边界与轨迹清洗同源结果汇总展示指标：
    /// - 存在有效轨迹清洗序列时，直接采用去毛刺后的同源统计峰值，彻底移除 12% / 6 bpm / 15 W 展示层容差补丁；
    /// - 无轨迹记录时优雅回退至经 `PhysiologyBounds` 清洗后的持久化摘要值；
    /// - 严格满足全部数学不变量：`avgSpeed <= maxSpeed`、`avgPower <= NP <= maxPower`、`avgHR <= maxHR`、`minAltitude <= maxAltitude`、`avgCadence <= maxCadence`。
    func resolvedDisplayMetrics(
        persistedAverageSpeed: Double,
        persistedMaxSpeed: Double,
        persistedAverageHeartRate: Int?,
        persistedMaxHeartRate: Int?,
        persistedAveragePower: Double?,
        persistedNormalizedPower: Double?,
        persistedMaxPower: Double?,
        persistedAverageCadence: Int? = nil,
        persistedMaxCadence: Int? = nil
    ) -> RideDisplayMetrics {
        let safeAvgSpeed = PhysiologyBounds.isValidSpeedMetersPerSecond(persistedAverageSpeed)
            ? persistedAverageSpeed
            : 0
        let safePersistedMaxSpeed = PhysiologyBounds.isValidSpeedMetersPerSecond(persistedMaxSpeed)
            ? persistedMaxSpeed
            : 0

        // 1. 速度：有轨迹时直接采用清洗后 3 秒持续峰值 / 曲线峰值，无轨迹时回退持久化极速
        let resolvedMaxSpeed: Double
        if let trackPeakSpeed = [sustainedMaxSpeed, chartPeakSpeed].compactMap({ $0 }).max(),
           trackPeakSpeed > 0 {
            resolvedMaxSpeed = min(
                PhysiologyBounds.maxValidSpeedMetersPerSecond,
                max(trackPeakSpeed, safeAvgSpeed)
            )
        } else {
            resolvedMaxSpeed = max(safePersistedMaxSpeed, safeAvgSpeed)
        }

        // 2. 心率：统一采用 `PhysiologyBounds.isValidHeartRateSample`，有轨迹时与去毛刺曲线峰值同源
        let validPersistedAvgHR = persistedAverageHeartRate.flatMap {
            PhysiologyBounds.isValidHeartRateSample($0) ? $0 : nil
        }
        let validPersistedMaxHR = persistedMaxHeartRate.flatMap {
            PhysiologyBounds.isValidHeartRateSample($0) ? $0 : nil
        }
        let resolvedAverageHeartRate: Int?
        let resolvedMaxHeartRate: Int?
        if hasHeartRateData, let trackPeakHR = robustMaxHeartRate ?? chartPeakHeartRate {
            let candidateAvg = validPersistedAvgHR ?? robustAverageHeartRate
            if let avg = candidateAvg, avg > trackPeakHR {
                let fallbackAvg = min(robustAverageHeartRate ?? trackPeakHR, trackPeakHR)
                resolvedAverageHeartRate = fallbackAvg
                resolvedMaxHeartRate = max(trackPeakHR, fallbackAvg)
            } else {
                resolvedAverageHeartRate = candidateAvg
                resolvedMaxHeartRate = trackPeakHR
            }
        } else {
            resolvedAverageHeartRate = validPersistedAvgHR ?? robustAverageHeartRate
            let rawMax = validPersistedMaxHR ?? robustMaxHeartRate
            if let avg = resolvedAverageHeartRate, let peak = rawMax {
                resolvedMaxHeartRate = max(peak, avg)
            } else {
                resolvedMaxHeartRate = rawMax ?? resolvedAverageHeartRate
            }
        }

        // 3. 功率：有轨迹时直接采用去毛刺 3 秒持续峰值与同源不变量，无轨迹时回退持久化功率
        let validPersistedAvgPower = persistedAveragePower.flatMap {
            (PhysiologyBounds.isValidPowerWatts($0) && $0 > 0) ? $0 : nil
        }
        let validPersistedMaxPower = persistedMaxPower.flatMap {
            (PhysiologyBounds.isValidPowerWatts($0) && $0 > 0) ? $0 : nil
        }
        let validPersistedNP = persistedNormalizedPower.flatMap {
            (PhysiologyBounds.isValidPowerWatts($0) && $0 > 0) ? $0 : nil
        }

        let resolvedAvgPower: Double?
        let resolvedNP: Double?
        let resolvedMaxPower: Double?
        if hasPowerData,
           let trackPeakPower = [sustainedMaxPower, chartPeakPower].compactMap({ $0 }).max(),
           trackPeakPower > 0 {
            let chosenMax = min(PhysiologyBounds.maxValidPowerWatts, trackPeakPower)
            let chosenAvg: Double?
            if let pAvg = validPersistedAvgPower, pAvg <= chosenMax {
                chosenAvg = pAvg
            } else {
                chosenAvg = robustAveragePower ?? validPersistedAvgPower
            }
            let chosenNP: Double?
            if let pNP = validPersistedNP,
               pNP <= chosenMax,
               (chosenAvg == nil || pNP >= (chosenAvg ?? 0)) {
                chosenNP = pNP
            } else {
                chosenNP = robustNormalizedPower ?? validPersistedNP
            }

            let enforced = PeakPowerTracker.enforceInvariants(
                averagePower: chosenAvg,
                normalizedPower: chosenNP,
                maxPower: chosenMax
            )
            resolvedAvgPower = enforced.averagePower
            resolvedNP = enforced.normalizedPower
            resolvedMaxPower = enforced.maxPower
        } else {
            let enforced = PeakPowerTracker.enforceInvariants(
                averagePower: validPersistedAvgPower,
                normalizedPower: validPersistedNP,
                maxPower: validPersistedMaxPower
            )
            resolvedAvgPower = enforced.averagePower
            resolvedNP = enforced.normalizedPower
            resolvedMaxPower = enforced.maxPower
        }

        // 4. 海拔：直接采用去毛刺后的同源极值（严格保证 minAltitude <= maxAltitude）
        let safeMinAlt: Double?
        let safeMaxAlt: Double?
        if let lo = minAltitude, let hi = maxAltitude {
            safeMinAlt = min(lo, hi)
            safeMaxAlt = max(lo, hi)
        } else {
            safeMinAlt = minAltitude
            safeMaxAlt = maxAltitude
        }

        // 5. 踏频：保留专业非零均踏频与有效峰值（过滤 <= 0 或 > 220 RPM，并严格保证 avgCadence <= maxCadence）
        let validPersistedAvgCadence = persistedAverageCadence.flatMap {
            PhysiologyBounds.isValidCadenceRPM($0, allowZero: false) ? $0 : nil
        }
        let validPersistedMaxCadence = persistedMaxCadence.flatMap {
            PhysiologyBounds.isValidCadenceRPM($0, allowZero: false) ? $0 : nil
        }

        let resolvedAverageCadence = validPersistedAvgCadence ?? robustAverageCadence
        let rawMaxCadence = validPersistedMaxCadence ?? robustMaxCadence ?? chartPeakCadence
        let resolvedMaxCadence: Int?
        if let avg = resolvedAverageCadence, let peak = rawMaxCadence {
            resolvedMaxCadence = max(peak, avg)
        } else {
            resolvedMaxCadence = rawMaxCadence ?? resolvedAverageCadence
        }

        return RideDisplayMetrics(
            averageMovingSpeed: safeAvgSpeed,
            maxSpeed: resolvedMaxSpeed,
            averageHeartRate: resolvedAverageHeartRate,
            maxHeartRate: resolvedMaxHeartRate,
            averagePower: resolvedAvgPower,
            normalizedPower: resolvedNP,
            maxPower: resolvedMaxPower,
            minAltitude: safeMinAlt,
            maxAltitude: safeMaxAlt,
            averageCadence: resolvedAverageCadence,
            maxCadence: resolvedMaxCadence
        )
    }

    static func build(from trackPoints: [TrackPoint]) -> RideAnalyticsSnapshot {
        let hasRawValidAltitude = trackPoints.contains { point in
            point.latitude.isFinite
                && point.longitude.isFinite
                && abs(point.latitude) <= 90.0
                && abs(point.longitude) <= 180.0
                && point.altitude.isFinite
        }

        let sanitizedPoints = sanitizeTrackPoints(trackPoints)
        guard !sanitizedPoints.isEmpty else { return .empty }

        // 1. 单次扫描抽取时间戳、速度/功率原始数组及心率/功率存在性标志（避免重复遍历与去毛刺）
        let pointCount = sanitizedPoints.count
        var timestamps: [Date] = []
        var rawSpeeds: [Double] = []
        var gatedRawPowers: [Double] = []
        timestamps.reserveCapacity(pointCount)
        rawSpeeds.reserveCapacity(pointCount)
        gatedRawPowers.reserveCapacity(pointCount)

        var hasHeartRateData = false
        var hasPowerData = false

        for point in sanitizedPoints {
            timestamps.append(point.timestamp)
            rawSpeeds.append((point.speed.isFinite && point.speed >= 0) ? point.speed : 0.0)
            let p: Double = if point.cadence == 0 {
                0.0
            } else {
                (point.estimatedPower.isFinite && point.estimatedPower > 0) ? point.estimatedPower : 0.0
            }
            gatedRawPowers.append(p)
            if p > 0 {
                hasPowerData = true
            }
            if !hasHeartRateData,
               let hr = point.heartRate,
               PhysiologyBounds.isValidHeartRateSample(hr) {
                hasHeartRateData = true
            }
        }

        // 2. 速度与功率一次性去毛刺（复用于 3 秒持续峰值、均功/NP 与图表序列）
        let despikedSpeeds = PeakSpeedTracker.despikeSpeedSeries(
            rawSpeeds,
            timestamps: timestamps,
            gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds
        )
        let sustainedSpeedVal = PeakSpeedTracker.computeSustainedPeak(
            speeds: despikedSpeeds,
            timestamps: timestamps,
            gapThresholdSeconds: PhysiologyBounds.offlineSeriesDespikeGapSeconds
        )
        let sustainedMaxSpeed: Double? = sustainedSpeedVal > 0 ? sustainedSpeedVal : nil

        let powerSummary = OfflinePowerMetricsCalculator.summarize(
            points: sanitizedPoints,
            timestamps: timestamps,
            precomputedGatedRawPowers: gatedRawPowers,
            fallbackAverageUsesPositiveOnly: true
        )
        let despikedPowers = powerSummary.despikedPowers
        let robustAveragePower = powerSummary.averagePower
        let robustNormalizedPower = powerSummary.normalizedPowerWatts
        let sustainedMaxPower = powerSummary.maxPower

        // 3. 心率一次性去毛刺（同时服务均值/峰值统计与心率面积图）
        let despikedHRPoints = hasHeartRateData
            ? RideChartSeriesBuilder.despikeHeartRatePoints(sanitizedPoints)
            : []
        let validHRValues = despikedHRPoints.compactMap { point -> Int? in
            guard let hr = point.heartRate, PhysiologyBounds.isValidHeartRateSample(hr) else { return nil }
            return hr
        }
        let robustAverageHeartRate: Int?
        let robustMaxHeartRate: Int?
        if !validHRValues.isEmpty {
            let avg = Int((Double(validHRValues.reduce(0, +)) / Double(validHRValues.count)).rounded())
            let peak = validHRValues.max() ?? avg
            robustAverageHeartRate = avg
            robustMaxHeartRate = max(peak, avg)
        } else {
            robustAverageHeartRate = nil
            robustMaxHeartRate = nil
        }

        // 4. 图表序列构建：速度与功率共享去尾点/去重距离结果，无冗余去毛刺与死 `.grade` 计算
        let movingCleaned = RideChartSeriesBuilder.stripEmbeddedStationaryTails(sanitizedPoints)
        let movingDeduped = RideChartSeriesBuilder.collapseDuplicateDistances(movingCleaned, preferMovingSpeed: true)
        let canReuseFullDespiked = movingDeduped.count == sanitizedPoints.count

        var series: [RideChartMetric: [TrackPoint]] = [:]
        series[.speed] = RideChartSeriesBuilder.prepareMovingSeries(
            fromDeduped: movingDeduped,
            metric: .speed,
            precomputedDespikedValues: canReuseFullDespiked ? despikedSpeeds : nil
        )
        series[.power] = hasPowerData
            ? RideChartSeriesBuilder.prepareMovingSeries(
                fromDeduped: movingDeduped,
                metric: .power,
                precomputedDespikedValues: canReuseFullDespiked ? despikedPowers : nil
            )
            : []
        series[.heartRate] = hasHeartRateData
            ? RideChartSeriesBuilder.prepareHeartRateSeries(fromDespiked: despikedHRPoints)
            : []
        series[.cadence] = RideChartSeriesBuilder.prepareSeries(from: sanitizedPoints, metric: .cadence)
        series[.altitude] = RideChartSeriesBuilder.prepareSeries(from: sanitizedPoints, metric: .altitude)

        let splits = RideSplitCalculator.calculateSplits(from: sanitizedPoints)

        // 海拔极值：与海拔面积图使用完全同源的去毛刺海拔序列
        let minAltitude: Double?
        let maxAltitude: Double?
        if hasRawValidAltitude {
            let chartAlts = (series[.altitude] ?? []).map(\.altitude).filter(\.isFinite)
            if !chartAlts.isEmpty {
                minAltitude = chartAlts.min()
                maxAltitude = chartAlts.max()
            } else {
                let despikedAlts = AltitudeGradeProcessor.despikeAltitudes(
                    sanitizedPoints.map(\.altitude),
                    distances: sanitizedPoints.map(\.distanceFromStart),
                    timestamps: timestamps
                ).filter(\.isFinite)
                minAltitude = despikedAlts.min()
                maxAltitude = despikedAlts.max()
            }
        } else {
            minAltitude = nil
            maxAltitude = nil
        }

        // 踏频：沿用与实时引擎和裁剪完全同源的非零踩踏时间加权均值与有效峰值
        let cadenceSummary = CadenceMetricsProcessor.summarize(trackPoints: sanitizedPoints)

        // 5. 在后台线程同步预计算全部活跃指标的实心面积图模型，消除主线程首帧与拖拽重建卡顿
        let hasMeaningfulElevation: Bool = if let minAltitude, let maxAltitude {
            (maxAltitude - minAltitude).isFinite && (maxAltitude - minAltitude) >= 1.0
        } else {
            false
        }
        var preparedCharts: [RideChartMetric: PreparedSolidAreaChartModel] = [:]
        let speedChartPoints = series[.speed] ?? []
        if speedChartPoints.count >= 2 {
            preparedCharts[.speed] = PreparedSolidAreaChartModel.build(
                metric: .speed,
                chartPoints: speedChartPoints,
                fullTrackPoints: sanitizedPoints,
                showElevationSilhouette: hasMeaningfulElevation
            )
        }
        if hasHeartRateData {
            let heartRateDisplaySeries = RideChartSeriesBuilder.prepareHeartRateDisplaySeries(
                fromDespiked: despikedHRPoints
            )
            preparedCharts[.heartRate] = PreparedSolidAreaChartModel.build(
                metric: .heartRate,
                chartPoints: series[.heartRate] ?? [],
                fullTrackPoints: sanitizedPoints,
                showElevationSilhouette: hasMeaningfulElevation,
                heartRateDisplaySeries: heartRateDisplaySeries
            )
        }
        let powerChartPoints = series[.power] ?? []
        if hasPowerData && powerChartPoints.count >= 2 {
            preparedCharts[.power] = PreparedSolidAreaChartModel.build(
                metric: .power,
                chartPoints: powerChartPoints,
                fullTrackPoints: sanitizedPoints,
                showElevationSilhouette: hasMeaningfulElevation
            )
        }
        let cadenceChartPoints = series[.cadence] ?? []
        if (cadenceSummary.averageCadence != nil || cadenceSummary.maxCadence != nil) && cadenceChartPoints.count >= 2 {
            preparedCharts[.cadence] = PreparedSolidAreaChartModel.build(
                metric: .cadence,
                chartPoints: cadenceChartPoints,
                fullTrackPoints: sanitizedPoints,
                showElevationSilhouette: hasMeaningfulElevation
            )
        }
        let altitudeChartPoints = series[.altitude] ?? []
        if minAltitude != nil && maxAltitude != nil && altitudeChartPoints.count >= 2 {
            preparedCharts[.altitude] = PreparedSolidAreaChartModel.build(
                metric: .altitude,
                chartPoints: altitudeChartPoints,
                fullTrackPoints: sanitizedPoints,
                showElevationSilhouette: false
            )
        }

        return RideAnalyticsSnapshot(
            trackPoints: sanitizedPoints,
            downsampledSeries: series,
            preparedCharts: preparedCharts,
            splits: splits,
            hasHeartRateData: hasHeartRateData,
            hasPowerData: hasPowerData,
            minAltitude: minAltitude,
            maxAltitude: maxAltitude,
            sustainedMaxSpeed: sustainedMaxSpeed,
            sustainedMaxPower: sustainedMaxPower,
            robustAveragePower: robustAveragePower,
            robustNormalizedPower: robustNormalizedPower,
            robustAverageHeartRate: robustAverageHeartRate,
            robustMaxHeartRate: robustMaxHeartRate,
            robustAverageCadence: cadenceSummary.averageCadence,
            robustMaxCadence: cadenceSummary.maxCadence
        )
    }

    /// 清洗非有限值并在 `distanceFromStart` 异常（全 0 / 非单调）或速度全 0 时按坐标差分兜底重建。
    static func sanitizeTrackPoints(_ rawPoints: [TrackPoint]) -> [TrackPoint] {
        guard !rawPoints.isEmpty else { return [] }

        var cleaned: [TrackPoint] = []
        cleaned.reserveCapacity(rawPoints.count)

        var lastValidAltitude = rawPoints.first(where: { $0.altitude.isFinite })?.altitude ?? 0.0
        var hasInvalidDistance = false

        for point in rawPoints {
            guard point.latitude.isFinite,
                  point.longitude.isFinite,
                  abs(point.latitude) <= 90.0,
                  abs(point.longitude) <= 180.0 else {
                continue
            }

            let safeAltitude: Double
            if point.altitude.isFinite {
                safeAltitude = point.altitude
                lastValidAltitude = point.altitude
            } else {
                safeAltitude = lastValidAltitude
            }

            let safeAccuracy = (point.horizontalAccuracy.isFinite && point.horizontalAccuracy >= 0)
                ? point.horizontalAccuracy
                : 10.0
            let safeCadence: Int?
            if let rpm = point.cadence, rpm >= 0, Double(rpm) <= CadenceMetricsProcessor.maxValidRPM {
                safeCadence = rpm
            } else {
                safeCadence = nil
            }
            let safeSpeed = (point.speed.isFinite && point.speed >= 0) ? point.speed : 0.0
            let safePower: Double
            if safeCadence == 0 {
                safePower = 0.0
            } else {
                safePower = (point.estimatedPower.isFinite && point.estimatedPower >= 0) ? point.estimatedPower : 0.0
            }
            let safeGrade = point.grade.isFinite ? point.grade : 0.0
            let safeDistance: Double
            if point.distanceFromStart.isFinite && point.distanceFromStart >= 0 {
                safeDistance = point.distanceFromStart
            } else {
                safeDistance = 0.0
                hasInvalidDistance = true
            }

            if safeAltitude == point.altitude
                && safeAccuracy == point.horizontalAccuracy
                && safeSpeed == point.speed
                && safePower == point.estimatedPower
                && safeGrade == point.grade
                && safeDistance == point.distanceFromStart
                && safeCadence == point.cadence {
                cleaned.append(point)
            } else {
                cleaned.append(
                    point.updating(
                        altitude: safeAltitude,
                        horizontalAccuracy: safeAccuracy,
                        speed: safeSpeed,
                        estimatedPower: safePower,
                        grade: safeGrade,
                        distanceFromStart: safeDistance,
                        cadence: safeCadence
                    )
                )
            }
        }

        guard !cleaned.isEmpty else { return [] }

        // 先做零分配 `distanceFromStart` 单调性与跨度快检；通过即彻底跳过数万个 `CLLocation` 分配与测地线测距
        if cleaned.count >= 2 {
            var isNonMonotonic = false
            for idx in 1..<cleaned.count {
                if cleaned[idx].distanceFromStart + 1e-3 < cleaned[idx - 1].distanceFromStart {
                    isNonMonotonic = true
                    break
                }
            }
            let recordedSpan = cleaned[cleaned.count - 1].distanceFromStart - cleaned[0].distanceFromStart

            if hasInvalidDistance || isNonMonotonic || recordedSpan <= 1.0 {
                var coordCumulativeDistances = [Double](repeating: 0, count: cleaned.count)
                var totalCoordDistance = 0.0
                var prevLocation = CLLocation(latitude: cleaned[0].latitude, longitude: cleaned[0].longitude)

                for idx in 1..<cleaned.count {
                    let currLocation = CLLocation(latitude: cleaned[idx].latitude, longitude: cleaned[idx].longitude)
                    let delta = prevLocation.distance(from: currLocation)
                    if delta.isFinite && delta > 0 {
                        totalCoordDistance += delta
                    }
                    coordCumulativeDistances[idx] = totalCoordDistance
                    prevLocation = currLocation
                }

                let isCollapsed = recordedSpan <= 1.0 && totalCoordDistance > 10.0
                if hasInvalidDistance || isNonMonotonic || isCollapsed {
                    for idx in cleaned.indices {
                        cleaned[idx] = cleaned[idx].updating(distanceFromStart: coordCumulativeDistances[idx])
                    }
                }
            }

            // 若轨迹有明显位移但所有点速度 <= 0.05 m/s，现场按相邻距离/时间差分补算展示速度
            let finalSpan = cleaned[cleaned.count - 1].distanceFromStart - cleaned[0].distanceFromStart
            if finalSpan > 10.0 && cleaned.allSatisfy({ $0.speed <= 0.05 }) {
                var derivedSpeeds = [Double](repeating: 0, count: cleaned.count)
                for idx in 1..<cleaned.count {
                    let dt = cleaned[idx].timestamp.timeIntervalSince(cleaned[idx - 1].timestamp)
                    let ds = max(0, cleaned[idx].distanceFromStart - cleaned[idx - 1].distanceFromStart)
                    if dt > 0 {
                        let rawSpeed = ds / dt
                        derivedSpeeds[idx] = rawSpeed.isFinite
                            ? min(PhysiologyBounds.maxValidSpeedMetersPerSecond, max(0, rawSpeed))
                            : 0
                    }
                }
                if derivedSpeeds[0] <= 0.05 && derivedSpeeds[1] > 0.05 {
                    derivedSpeeds[0] = derivedSpeeds[1]
                }
                for idx in cleaned.indices {
                    cleaned[idx] = cleaned[idx].updating(speed: derivedSpeeds[idx])
                }
            }
        }

        return cleaned
    }

    func chartPoints(for metric: RideChartMetric) -> [TrackPoint] {
        downsampledSeries[metric] ?? []
    }

    func preparedChart(for metric: RideChartMetric) -> PreparedSolidAreaChartModel? {
        preparedCharts[metric]
    }
}

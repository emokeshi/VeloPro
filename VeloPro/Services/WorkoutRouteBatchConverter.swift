//
//  WorkoutRouteBatchConverter.swift
//  VeloPro
//

import CoreLocation
import Foundation

/// 锻炼路线转换与分批写入配置参数。
nonisolated struct WorkoutRouteBatchConfiguration: Sendable, Equatable {
    /// 单次提交给 `HKWorkoutRouteBuilder.insertRouteData` 的最大轨迹点数（默认 500 点）。
    var batchSize: Int
    /// 允许写入 Apple 健康路线的最大水平精度半径（米，过滤负值或极端漂移点）。
    var maxHorizontalAccuracy: Double
    /// `TrackPoint` 转换至 `CLLocation` 时为有效融合海拔赋予的垂直精度参考值（米）。
    var defaultVerticalAccuracy: Double

    static let `default` = WorkoutRouteBatchConfiguration()

    init(
        batchSize: Int = 500,
        maxHorizontalAccuracy: Double = 50.0,
        defaultVerticalAccuracy: Double = 10.0
    ) {
        self.batchSize = max(1, batchSize)
        self.maxHorizontalAccuracy = max(1.0, maxHorizontalAccuracy)
        self.defaultVerticalAccuracy = max(1.0, defaultVerticalAccuracy)
    }
}

/// 负责将骑行轨迹点 `[TrackPoint]` 或 `[CLLocation]` 过滤、按时间排序、去重并切分为适合
/// `HKWorkoutRouteBuilder` 分批写入的路线批次。
nonisolated enum WorkoutRouteBatchConverter: Sendable {

    /// 将单个有效 `TrackPoint` 转换为 `CLLocation`；若坐标或水平精度无效则返回 `nil`。
    static func makeLocation(
        from point: TrackPoint,
        configuration: WorkoutRouteBatchConfiguration = .default
    ) -> CLLocation? {
        guard isValidCoordinate(latitude: point.latitude, longitude: point.longitude),
              isValidHorizontalAccuracy(point.horizontalAccuracy, configuration: configuration) else {
            return nil
        }

        let coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
        let hasValidAltitude = point.altitude.isFinite
        let altitude = hasValidAltitude ? point.altitude : 0
        let verticalAccuracy = hasValidAltitude ? configuration.defaultVerticalAccuracy : -1
        let speed = (point.speed.isFinite && point.speed >= 0) ? point.speed : -1

        return CLLocation(
            coordinate: coordinate,
            altitude: altitude,
            horizontalAccuracy: point.horizontalAccuracy,
            verticalAccuracy: verticalAccuracy,
            course: -1,
            speed: speed,
            timestamp: point.timestamp
        )
    }

    /// 过滤无效轨迹点、转换为 `CLLocation` 并按时间戳升序排列（相同时间戳保留最新/精度更优项）。
    static func makeLocations(
        from trackPoints: [TrackPoint],
        configuration: WorkoutRouteBatchConfiguration = .default,
        validDateInterval: DateInterval? = nil
    ) -> [CLLocation] {
        let converted = trackPoints.compactMap { point -> CLLocation? in
            if let validDateInterval, !validDateInterval.contains(point.timestamp) {
                return nil
            }
            return makeLocation(from: point, configuration: configuration)
        }
        return sortAndDeduplicate(converted)
    }

    /// 过滤已有的 `[CLLocation]` 数组中的无效坐标/低精度点，并按时间戳升序排列去重。
    static func sanitizeLocations(
        _ locations: [CLLocation],
        configuration: WorkoutRouteBatchConfiguration = .default,
        validDateInterval: DateInterval? = nil
    ) -> [CLLocation] {
        let filtered = locations.filter { location in
            if let validDateInterval, !validDateInterval.contains(location.timestamp) {
                return false
            }
            return isValidCoordinate(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude
            ) && isValidHorizontalAccuracy(
                location.horizontalAccuracy,
                configuration: configuration
            )
        }
        return sortAndDeduplicate(filtered)
    }

    /// 将有效 `CLLocation` 数组按固定批次大小切分（默认每批 500 个点）。
    static func chunk(
        _ locations: [CLLocation],
        batchSize: Int = WorkoutRouteBatchConfiguration.default.batchSize
    ) -> [[CLLocation]] {
        guard !locations.isEmpty else { return [] }
        let safeBatchSize = max(1, batchSize)

        var batches: [[CLLocation]] = []
        batches.reserveCapacity((locations.count + safeBatchSize - 1) / safeBatchSize)

        var startIndex = locations.startIndex
        while startIndex < locations.endIndex {
            let endIndex = locations.index(
                startIndex,
                offsetBy: safeBatchSize,
                limitedBy: locations.endIndex
            ) ?? locations.endIndex
            batches.append(Array(locations[startIndex..<endIndex]))
            startIndex = endIndex
        }

        return batches
    }

    /// 一步完成 `[TrackPoint]` 过滤、转换、排序去重与分批切分。
    static func makeLocationBatches(
        from trackPoints: [TrackPoint],
        configuration: WorkoutRouteBatchConfiguration = .default,
        validDateInterval: DateInterval? = nil
    ) -> [[CLLocation]] {
        let locations = makeLocations(
            from: trackPoints,
            configuration: configuration,
            validDateInterval: validDateInterval
        )
        return chunk(locations, batchSize: configuration.batchSize)
    }

    /// 计算按时间排序后的路线总水平距离（米）。
    static func totalHorizontalDistance(of locations: [CLLocation]) -> Double {
        guard locations.count >= 2 else { return 0 }
        var total: Double = 0
        for index in 1..<locations.count {
            let delta = locations[index - 1].distance(from: locations[index])
            if delta.isFinite && delta > 0 {
                total += delta
            }
        }
        return total
    }

    /// 按顺序将所有路线批次写入路线构建器；任意一步失败时自动调用 `discardRoute()` 清理未完成路线。
    /// - Returns: 若至少写入一个有效批次并完成路线绑定则返回 `true`；若批次为空则返回 `false`。
    @discardableResult
    static func writeBatches(
        _ batches: [[CLLocation]],
        insertBatch: @Sendable ([CLLocation]) async throws -> Void,
        finishRoute: @Sendable () async throws -> Void,
        discardRoute: @Sendable () async -> Void
    ) async throws -> Bool {
        let nonEmptyBatches = batches.filter { !$0.isEmpty }
        guard !nonEmptyBatches.isEmpty else {
            return false
        }

        do {
            for batch in nonEmptyBatches {
                try await insertBatch(batch)
            }
            try await finishRoute()
            return true
        } catch {
            await discardRoute()
            throw error
        }
    }

    // MARK: - 内部校验与排序去重

    private static func isValidCoordinate(latitude: Double, longitude: Double) -> Bool {
        guard latitude.isFinite,
              longitude.isFinite,
              abs(latitude) <= 90.0,
              abs(longitude) <= 180.0 else {
            return false
        }
        return CLLocationCoordinate2DIsValid(
            CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        )
    }

    private static func isValidHorizontalAccuracy(
        _ accuracy: Double,
        configuration: WorkoutRouteBatchConfiguration
    ) -> Bool {
        accuracy.isFinite
            && accuracy >= 0
            && accuracy <= configuration.maxHorizontalAccuracy
    }

    private static func sortAndDeduplicate(_ locations: [CLLocation]) -> [CLLocation] {
        guard locations.count > 1 else { return locations }
        let sorted = locations.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.horizontalAccuracy < rhs.horizontalAccuracy
        }

        var deduplicated: [CLLocation] = []
        deduplicated.reserveCapacity(sorted.count)

        for location in sorted {
            if let last = deduplicated.last, last.timestamp == location.timestamp {
                // 相同时间戳仅保留水平精度更优的定位点
                if location.horizontalAccuracy < last.horizontalAccuracy {
                    deduplicated[deduplicated.count - 1] = location
                }
            } else {
                deduplicated.append(location)
            }
        }

        return deduplicated
    }
}

//
//  HealthKitRideImportTests.swift
//  VeloProTests
//
//  覆盖 Apple 健康外部骑行无感导入核心逻辑：
//  1. 外部 GPS 轨迹过滤排序、速度补算、坡度/爬升、±10 秒心率对齐、估算功率与 Z1~Z5 区间转换
//  2. 无 GPS 路线（如室内骑行）兜底汇总转换
//  3. 三重防重过滤器（本应用来源 / UUID / 起止时间与里程近似去重）
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import VeloPro

@Suite("Apple 健康外部骑行导入转换与三重防重")
struct HealthKitRideImportTests {
    private var shanghaiCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private func makeMorningStartDate() -> Date {
        shanghaiCalendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 9, minute: 30, second: 0))!
    }

    // MARK: - 1. 外部 GPS + 心率 + 坡度/爬升 + 功率/Z1~Z5 转换

    @Test("外部 GPS 轨迹与心率样本完整转换为标准骑行记录与逐点切片")
    @MainActor
    func convertsExternalGPSWorkoutWithHeartRatePowerAndGrade() {
        let startDate = makeMorningStartDate()
        let workoutUUID = UUID()

        // 构造约 600 米爬坡路线：每 5 秒约 40 米（8 m/s），海拔每点上升 1.5 米（约 3.75% 坡度）
        // 故意打乱顺序并混入非法坐标与低精度点，验证过滤与排序
        var rawLocations: [CLLocation] = []
        let baseLat = 31.2304
        let baseLon = 121.4737
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        for step in 0..<15 {
            let t = startDate.addingTimeInterval(Double(step * 5))
            let distanceMeters = Double(step) * 40.0
            let lon = baseLon + distanceMeters / metersPerDegreeLon
            let altitude = 20.0 + Double(step) * 1.5
            // 前半段使用硬件速度，后半段故意传 -1 验证差分补算
            let speed: Double = step < 8 ? 8.0 : -1.0

            rawLocations.append(
                CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                    altitude: altitude,
                    horizontalAccuracy: 5.0,
                    verticalAccuracy: 6.0,
                    course: 90,
                    speed: speed,
                    timestamp: t
                )
            )
        }

        // 打乱顺序并插入非法点
        var shuffledLocations = Array(rawLocations.reversed())
        shuffledLocations.append(
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 120.0, longitude: 121.47),
                altitude: 10,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                course: 0,
                speed: 5,
                timestamp: startDate.addingTimeInterval(12)
            )
        )
        shuffledLocations.append(
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: baseLon),
                altitude: 10,
                horizontalAccuracy: -1,
                verticalAccuracy: 5,
                course: 0,
                speed: 5,
                timestamp: startDate.addingTimeInterval(13)
            )
        )

        let endDate = startDate.addingTimeInterval(70)

        // 心率样本：覆盖前半段（Karvonen HRR Z2: 144 bpm, Z4: 170 bpm），后半段故意留空超过 10 秒以验证 ±10s 匹配窗口
        let heartRateSamples: [(Date, Double)] = [
            (startDate.addingTimeInterval(0), 144.0),
            (startDate.addingTimeInterval(10), 144.0),
            (startDate.addingTimeInterval(20), 170.0),
            (startDate.addingTimeInterval(30), 170.0),
        ]

        var settings = RideSettings.default
        settings.maxHeartRate = 190
        settings.riderWeightKg = 70.0
        settings.bikeWeightKg = 9.0

        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: workoutUUID,
            sourceBundleIdentifier: "com.apple.Fitness",
            startDate: startDate,
            endDate: endDate,
            duration: 70,
            totalDistanceMeters: 560,
            activeCaloriesKcal: 42.5
        )

        let (record, trackPoints) = HealthKitWorkoutImportConverter.convertToRecord(
            snapshot: snapshot,
            locations: shuffledLocations,
            heartRateSamples: heartRateSamples,
            trackFileRelativePath: "VeloPro/Tracks/\(workoutUUID.uuidString).json",
            settings: settings
        )

        // 验证过滤排序与基础统计
        #expect(trackPoints.count == 15)
        #expect(trackPoints.first?.timestamp == startDate)
        #expect(trackPoints.last?.timestamp == endDate)
        #expect(record.healthKitWorkoutUUID == workoutUUID)
        #expect(record.syncStatus == .pendingUpload)
        #expect(record.trackPointCount == 15)
        #expect(record.totalDistance > 540 && record.totalDistance < 580)
        #expect(record.movingTime == 70)
        #expect(record.averageMovingSpeed > 7.5 && record.averageMovingSpeed < 8.5)

        // 验证标题使用自然中文时段标题
        #expect(record.title == RideTitleGenerator.defaultTitle(for: startDate))

        // 验证速度补算（后半段 speed == -1 的点也恢复了 ~8 m/s）
        #expect(trackPoints[10].speed > 7.0 && trackPoints[10].speed < 9.0)

        // 验证坡度与累计爬升
        #expect(record.totalElevationGain > 15.0)
        #expect(trackPoints.last?.grade ?? 0 > 2.0)

        // 验证 ±10s 心率对齐：t=0s 匹配 144，t=25s 匹配 170，t=65s 超过 ±10s 应为 nil
        #expect(trackPoints[0].heartRate == 144)
        #expect(trackPoints[5].heartRate == 170)
        #expect(trackPoints[13].heartRate == nil)

        // 验证加权心率、最大心率与 Z1~Z5 分布
        #expect(record.averageHeartRate != nil)
        #expect(record.maxHeartRate == 170)
        #expect((record.heartRateZoneSeconds["Z2"] ?? 0) > 0)
        #expect((record.heartRateZoneSeconds["Z4"] ?? 0) > 0)

        // 验证估算功率、标准化功率与优先保留 HealthKit 活跃千卡
        #expect((record.averagePower ?? 0) > 100)
        #expect((record.maxPower ?? 0) >= (record.averagePower ?? 0))
        #expect((record.normalizedPowerWatts ?? 0) > 100)
        #expect(trackPoints[5].estimatedPower > 100)
        #expect(record.activeCalories == 42.5)
    }

    @Test("HealthKit 缺失活跃千卡时回退使用物理功率机械功估算千卡")
    func fallsBackToPowerEstimatedCaloriesWhenHKCaloriesMissing() {
        let startDate = makeMorningStartDate()
        let baseLat = 31.2304
        let baseLon = 121.4737
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        let locations = (0..<20).map { step in
            let t = startDate.addingTimeInterval(Double(step * 5))
            let lon = baseLon + (Double(step) * 45.0) / metersPerDegreeLon
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                altitude: 10.0,
                horizontalAccuracy: 5.0,
                verticalAccuracy: 5.0,
                course: 90,
                speed: 9.0,
                timestamp: t
            )
        }

        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.apple.Fitness",
            startDate: startDate,
            endDate: startDate.addingTimeInterval(95),
            duration: 95,
            totalDistanceMeters: 855,
            activeCaloriesKcal: nil
        )

        let payload = HealthKitWorkoutImportConverter.convert(
            snapshot: snapshot,
            locations: locations,
            heartRateSamples: []
        )

        #expect(payload.activeCalories > 0)
        #expect((payload.averagePower ?? 0) > 100)
    }

    // MARK: - 2. 无 GPS 路线兜底

    @Test("无 GPS 路线（如室内骑行）仍可安全导入汇总记录与心率分布，轨迹为空")
    @MainActor
    func convertsWorkoutWithoutRouteLocationsGracefully() {
        let startDate = makeMorningStartDate()
        let endDate = startDate.addingTimeInterval(1800)
        let workoutUUID = UUID()

        let hrSamples: [(Date, Double)] = [
            (startDate.addingTimeInterval(0), 152),
            (startDate.addingTimeInterval(10), 155),
            (startDate.addingTimeInterval(20), 158),
        ]

        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: workoutUUID,
            sourceBundleIdentifier: "com.apple.Fitness",
            startDate: startDate,
            endDate: endDate,
            duration: 1800,
            totalDistanceMeters: 15_000,
            activeCaloriesKcal: 360
        )

        let (record, trackPoints) = HealthKitWorkoutImportConverter.convertToRecord(
            snapshot: snapshot,
            locations: [],
            heartRateSamples: hrSamples,
            trackFileRelativePath: "VeloPro/Tracks/\(workoutUUID.uuidString).json"
        )

        #expect(trackPoints.isEmpty)
        #expect(record.trackPointCount == 0)
        #expect(record.totalDistance == 15_000)
        #expect(record.movingTime == 1800)
        #expect(record.elapsedTime == 1800)
        #expect(record.totalElevationGain == 0)
        #expect(record.averagePower == nil)
        #expect(record.maxPower == nil)
        #expect(record.activeCalories == 360)
        #expect(record.averageHeartRate != nil)
        #expect(record.maxHeartRate == 158)
        #expect((record.heartRateZoneSeconds["Z3"] ?? 0) > 0)
    }

    // MARK: - 3. 三重防重过滤器

    @Test("三重防重过滤器准确拦截本应用来源、同 UUID 与起止时间/里程近似记录")
    func deduplicatesByBundleIDWorkoutUUIDAndTimeDistanceSimilarity() {
        let appBundleID = "com.aaron.VeloPro"
        let baseDate = makeMorningStartDate()
        let existingUUID = UUID()

        let existingRides = [
            ExistingRideFingerprint(
                healthKitWorkoutUUID: existingUUID,
                startDate: baseDate,
                totalDistanceMeters: 20_000
            ),
            // 模拟从腾讯云恢复的旧记录（healthKitWorkoutUUID 为 nil）
            ExistingRideFingerprint(
                healthKitWorkoutUUID: nil,
                startDate: baseDate.addingTimeInterval(3600),
                totalDistanceMeters: 10_000
            ),
        ]

        // ① 本应用写入的记录必须跳过
        #expect(
            HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: UUID(),
                sourceBundleIdentifier: appBundleID,
                startDate: baseDate.addingTimeInterval(7200),
                totalDistanceMeters: 5_000,
                appBundleIdentifier: appBundleID,
                existingRides: existingRides
            ) == true
        )

        // ② 已存在相同 healthKitWorkoutUUID 的记录必须跳过
        #expect(
            HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: existingUUID,
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: baseDate.addingTimeInterval(9999),
                totalDistanceMeters: 99_999,
                appBundleIdentifier: appBundleID,
                existingRides: existingRides
            ) == true
        )

        // ③ startDate 相差 <= 30s 且里程在合理误差内（如云端恢复记录）必须跳过
        #expect(
            HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: UUID(),
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: baseDate.addingTimeInterval(3600 + 20),
                totalDistanceMeters: 10_180,
                appBundleIdentifier: appBundleID,
                existingRides: existingRides
            ) == true
        )

        // 边界放行：startDate 相差 > 30s（即使里程接近）不应跳过
        #expect(
            HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: UUID(),
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: baseDate.addingTimeInterval(3600 + 45),
                totalDistanceMeters: 10_000,
                appBundleIdentifier: appBundleID,
                existingRides: existingRides
            ) == false
        )

        // 边界放行：startDate 相差 <= 30s 但里程差异巨大不应跳过
        #expect(
            HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: UUID(),
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: baseDate.addingTimeInterval(3600 + 10),
                totalDistanceMeters: 2_000,
                appBundleIdentifier: appBundleID,
                existingRides: existingRides
            ) == false
        )
    }

    // MARK: - 4. 真机脏数据回归：speed 全 0.0 + verticalAccuracy == 25.0 + ±15s 心率对齐 + 自动修复判定

    @Test("模拟 HKWorkoutRoute 全部点 speed==0.0 且 verticalAccuracy==25.0 仍可算出真实速度、海拔爬升、功率与每公里均速")
    func recoversRealSpeedAltitudePowerAndSplitsFromZeroSpeedDirtyRoute() {
        let startDate = makeMorningStartDate()
        let baseLat = 31.2304
        let baseLon = 121.4737
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 构造 1.2 公里爬坡路线：每 5 秒前进 40 米（8.0 m/s = 28.8 km/h），每步海拔上升 0.8 米，
        // 所有点故意设置 location.speed = 0.0 且 verticalAccuracy = 25.0
        let totalSteps = 31
        let locations: [CLLocation] = (0..<totalSteps).map { step in
            let t = startDate.addingTimeInterval(Double(step * 5))
            let lon = baseLon + (Double(step) * 40.0) / metersPerDegreeLon
            let altitude = 35.0 + Double(step) * 0.8
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                altitude: altitude,
                horizontalAccuracy: 6.0,
                verticalAccuracy: 25.0,
                course: 90,
                speed: 0.0,
                timestamp: t
            )
        }

        let endDate = startDate.addingTimeInterval(Double((totalSteps - 1) * 5))
        // 心率样本距离部分轨迹点 12 秒，验证 ±15 秒对齐窗口
        let hrSamples: [(Date, Double)] = [
            (startDate.addingTimeInterval(12), 148.0),
            (startDate.addingTimeInterval(72), 156.0),
            (startDate.addingTimeInterval(132), 160.0),
        ]

        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.apple.Fitness",
            startDate: startDate,
            endDate: endDate,
            duration: Double((totalSteps - 1) * 5),
            totalDistanceMeters: 1_200,
            activeCaloriesKcal: nil
        )

        let payload = HealthKitWorkoutImportConverter.convert(
            snapshot: snapshot,
            locations: locations,
            heartRateSamples: hrSamples
        )

        // 真实速度恢复（不应全 0）
        #expect(payload.averageMovingSpeed > 7.0 && payload.averageMovingSpeed < 9.0)
        #expect(payload.maxSpeed > 7.0 && payload.maxSpeed < 9.5)
        #expect(payload.trackPoints.allSatisfy { $0.speed > 5.0 })

        // 海拔与爬升恢复（不应为 0~0m）
        let minAlt = payload.trackPoints.map(\.altitude).min() ?? 0
        let maxAlt = payload.trackPoints.map(\.altitude).max() ?? 0
        #expect(minAlt > 30.0)
        #expect(maxAlt > minAlt + 10.0)
        #expect(payload.totalElevationGain > 10.0)

        // 功率与千卡恢复（不应为 0）
        #expect((payload.averagePower ?? 0) > 100.0)
        #expect((payload.maxPower ?? 0) >= (payload.averagePower ?? 0))
        #expect(payload.activeCalories > 0)

        // ±15s 心率对齐（t=0s 匹配 t=12s 的 148 bpm）
        #expect(payload.trackPoints[0].heartRate == 148)

        // 每公里分段均速正常（第一公里均速应在 25~32 km/h 之间）
        let splits = RideAnalyticsSnapshot.build(from: payload.trackPoints).splits
        #expect(!splits.isEmpty)
        let firstSplitKmh = splits[0].averageSpeed * 3.6
        #expect(firstSplitKmh > 25.0 && firstSplitKmh < 32.0)

        // 验证异常旧记录自动修复判定
        let zeroSpeedPoints = payload.trackPoints.map {
            TrackPoint(
                timestamp: $0.timestamp,
                latitude: $0.latitude,
                longitude: $0.longitude,
                altitude: 0,
                horizontalAccuracy: 5,
                speed: 0,
                heartRate: nil,
                estimatedPower: 0,
                grade: 0,
                distanceFromStart: $0.distanceFromStart
            )
        }
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: 1_200,
                averageMovingSpeed: 0.0,
                maxSpeed: 0.0,
                trackPoints: zeroSpeedPoints
            ) == true
        )
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: payload.totalDistance,
                averageMovingSpeed: payload.averageMovingSpeed,
                maxSpeed: payload.maxSpeed,
                trackPoints: payload.trackPoints
            ) == false
        )
    }

    // MARK: - 5. 墓碑防复活与清空墓碑后重新导入

    @Test("删除健康记录写入墓碑后阻止再次导入；清空墓碑后可正常重新导入")
    func tombstonePreventsResurrectionUntilClearedForReimport() {
        let suiteName = "VeloProTests.Tombstone.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let tombstoneStore = RideSyncTombstoneStore(userDefaults: isolatedDefaults)
        let deletedWorkoutUUID = UUID()
        let startDate = makeMorningStartDate()

        // 删除前尚未在忽略名单中，允许导入
        #expect(
            HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: deletedWorkoutUUID,
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: startDate,
                totalDistanceMeters: 12_000,
                appBundleIdentifier: "com.velopro.app",
                existingRides: [],
                ignoredWorkoutUUIDs: tombstoneStore.ignoredHealthKitWorkoutUUIDs
            ) == false
        )

        // 删除该健康记录后写入墓碑
        tombstoneStore.addIgnoredHealthKitWorkoutUUID(deletedWorkoutUUID)
        #expect(tombstoneStore.isHealthKitWorkoutIgnored(deletedWorkoutUUID) == true)

        // 即使本地列表已无该记录，再次扫描时遇到墓碑中的 UUID 必须直接跳过（防僵尸复活）
        #expect(
            HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: deletedWorkoutUUID,
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: startDate,
                totalDistanceMeters: 12_000,
                appBundleIdentifier: "com.velopro.app",
                existingRides: [],
                ignoredWorkoutUUIDs: tombstoneStore.ignoredHealthKitWorkoutUUIDs
            ) == true
        )

        // 执行“重新导入健康记录”清空墓碑后，可正常重新导入
        tombstoneStore.clearIgnoredHealthKitWorkoutUUIDs()
        #expect(tombstoneStore.ignoredHealthKitWorkoutUUIDs.isEmpty)
        #expect(
            HealthKitImportDeduplicator.shouldSkipImport(
                workoutUUID: deletedWorkoutUUID,
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: startDate,
                totalDistanceMeters: 12_000,
                appBundleIdentifier: "com.velopro.app",
                existingRides: [],
                ignoredWorkoutUUIDs: tombstoneStore.ignoredHealthKitWorkoutUUIDs
            ) == false
        )
    }

    // MARK: - 6. 回归测试：密集重复时间戳（dt=0.01s）与压扁时间戳防 126.0 km/h / 8741 W 爆表

    @Test("密集时间戳（dt = 0.01s）与孤立 GPS 毛刺不会算出 126.0 km/h 或 8741 W")
    func denseSubHalfSecondTimestampsAndSpikesDoNotProduce126KmhOr8741W() {
        let startDate = makeMorningStartDate()
        let baseLat = 31.2304
        let baseLon = 121.4737
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 构造正常 5 秒间隔骑行点（约 7.5 m/s = 27 km/h），并在中间插入 dt = 0.01s 的密集簇点（每个相距 10m，speed = -1）
        // 以及一个孤立的 GPS 跃迁毛刺点
        var locations: [CLLocation] = []
        var currentMeters: Double = 0

        for step in 0..<24 {
            let t = startDate.addingTimeInterval(Double(step * 5))
            if step == 10 {
                // 注入 5 个 dt = 0.01s、每次位移 10m 的密集点（旧算法会算出 10/0.01 = 1000 m/s -> 钳位 35.0 m/s = 126 km/h）
                for burst in 0..<5 {
                    currentMeters += 10.0
                    let lon = baseLon + currentMeters / metersPerDegreeLon
                    locations.append(
                        CLLocation(
                            coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                            altitude: 25.0,
                            horizontalAccuracy: 5.0,
                            verticalAccuracy: 5.0,
                            course: 90,
                            speed: -1.0,
                            timestamp: t.addingTimeInterval(Double(burst) * 0.01)
                        )
                    )
                }
            } else {
                // step 16 模拟 1 次瞬间 200m 跃迁毛刺（40 m/s > 25 m/s）
                let stepDist = (step == 16) ? 200.0 : 37.5
                if step > 0 {
                    currentMeters += stepDist
                }
                let lon = baseLon + currentMeters / metersPerDegreeLon
                locations.append(
                    CLLocation(
                        coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                        altitude: 25.0,
                        horizontalAccuracy: 5.0,
                        verticalAccuracy: 5.0,
                        course: 90,
                        speed: -1.0,
                        timestamp: t
                    )
                )
            }
        }

        let endDate = startDate.addingTimeInterval(23 * 5)
        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.external.cycling",
            startDate: startDate,
            endDate: endDate,
            duration: 115,
            totalDistanceMeters: 860,
            activeCaloriesKcal: nil
        )

        let payload = HealthKitWorkoutImportConverter.convert(
            snapshot: snapshot,
            locations: locations,
            heartRateSamples: []
        )

        #expect(payload.trackPoints.count >= 20)
        #expect(payload.averageMovingSpeed * 3.6 > 15.0 && payload.averageMovingSpeed * 3.6 < 45.0)
        #expect(payload.maxSpeed * 3.6 < 60.0)
        #expect((payload.averagePower ?? 0) > 40.0 && (payload.averagePower ?? 0) < 600.0)
        #expect((payload.maxPower ?? 0) <= 1500.0)
        #expect(payload.trackPoints.allSatisfy { ($0.speed * 3.6) < 90.0 && $0.estimatedPower <= 1500.0 })
    }

    @Test("压扁时间戳的外部 HKWorkoutRoute 自动按累计距离重映射，算出真实速度、功率、心率与分段")
    func squashedRouteTimestampsRemapToWorkoutDurationWithRealisticMetrics() {
        let startDate = makeMorningStartDate()
        let duration: TimeInterval = 1_200 // 20 分钟
        let endDate = startDate.addingTimeInterval(duration)
        let baseLat = 31.2304
        let baseLon = 121.4737
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 外部 App 将 8 km 骑行（160 个点）的时间戳全部压扁到最后 1.6 秒内（dt = 0.01s）
        var cumulativeMeters: Double = 0
        let totalPoints = 160
        let locations: [CLLocation] = (0..<totalPoints).map { idx in
            if idx > 0 {
                // 构造真实变速变化：前半段较慢、后半段较快
                let stepMeters = idx < 80 ? 40.0 : 60.0
                cumulativeMeters += stepMeters
            }
            let lon = baseLon + cumulativeMeters / metersPerDegreeLon
            let altitude = 15.0 + Double(idx) * 0.5
            let squashedTimestamp = startDate.addingTimeInterval(Double(idx) * 0.01)
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                altitude: altitude,
                horizontalAccuracy: 5.0,
                verticalAccuracy: 8.0,
                course: 90,
                speed: -1.0,
                timestamp: squashedTimestamp
            )
        }

        // 心率分布在整个 20 分钟训练区间内
        let heartRateSamples: [(Date, Double)] = stride(from: 0.0, through: duration, by: 20.0).map { offset in
            (startDate.addingTimeInterval(offset), 142.0 + (offset / duration) * 24.0)
        }

        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.external.squashed",
            startDate: startDate,
            endDate: endDate,
            duration: duration,
            totalDistanceMeters: cumulativeMeters,
            activeCaloriesKcal: 260
        )

        let payload = HealthKitWorkoutImportConverter.convert(
            snapshot: snapshot,
            locations: locations,
            heartRateSamples: heartRateSamples
        )

        // 时间戳成功恢复跨度
        let remappedSpan = (payload.trackPoints.last?.timestamp.timeIntervalSince(payload.trackPoints.first?.timestamp ?? startDate)) ?? 0
        #expect(remappedSpan >= 1_100.0)

        // 均速与极速回归合理骑行区间（约 23~25 km/h），绝无 126.0 km/h
        #expect(payload.averageMovingSpeed * 3.6 > 18.0 && payload.averageMovingSpeed * 3.6 < 32.0)
        #expect(payload.maxSpeed * 3.6 > 20.0 && payload.maxSpeed * 3.6 < 50.0)

        // 估算功率合理，绝无 8741 W
        #expect((payload.averagePower ?? 0) > 50.0 && (payload.averagePower ?? 0) < 500.0)
        #expect((payload.maxPower ?? 0) <= 1500.0)

        // 海拔爬升与心率对齐均正常生效
        #expect(payload.totalElevationGain > 40.0)
        #expect(payload.trackPoints.contains { $0.heartRate != nil })
        #expect((payload.heartRateZoneSeconds.values.reduce(0, +)) > 600.0)

        // 每公里分段均速正常，绝非 126.0 km/h
        let splits = RideSplitCalculator.calculateSplits(from: payload.trackPoints)
        #expect(splits.count >= 7)
        #expect(splits.allSatisfy { ($0.averageSpeed * 3.6) > 15.0 && ($0.averageSpeed * 3.6) < 40.0 })
    }

    @Test("needsRepair 准确识别 126.0 km/h 与 8741 W 爆表损坏记录并放行正常记录")
    func needsRepairDetectsBlownUpSpeedAndPowerRecords() {
        let startDate = makeMorningStartDate()
        let normalPoints = [
            TrackPoint(
                timestamp: startDate,
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 20,
                horizontalAccuracy: 5,
                speed: 7.5,
                heartRate: 145,
                estimatedPower: 185,
                grade: 0,
                distanceFromStart: 0
            ),
            TrackPoint(
                timestamp: startDate.addingTimeInterval(10),
                latitude: 31.2305,
                longitude: 121.4745,
                altitude: 21,
                horizontalAccuracy: 5,
                speed: 8.0,
                heartRate: 148,
                estimatedPower: 205,
                grade: 0.5,
                distanceFromStart: 78
            ),
        ]

        // 1. 正常记录不修复
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: 8_000,
                averageMovingSpeed: 7.5,
                maxSpeed: 11.2,
                averagePower: 195,
                trackPoints: normalPoints
            ) == false
        )

        // 2. avgSpeedKmh > 60 或 maxSpeedKmh >= 120 需修复
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: 8_000,
                averageMovingSpeed: 35.0,
                maxSpeed: 35.0,
                averagePower: 8741,
                trackPoints: nil
            ) == true
        )
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: 8_000,
                averageMovingSpeed: 7.0,
                maxSpeed: 35.0,
                averagePower: 220,
                trackPoints: normalPoints
            ) == true
        )

        // 3. averagePower > 1200 W 需修复
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: 8_000,
                averageMovingSpeed: 7.0,
                maxSpeed: 11.0,
                averagePower: 8741,
                trackPoints: normalPoints
            ) == true
        )

        // 4. 轨迹点内部包含 126 km/h 或 8741 W 需修复
        let blownUpPoints = [
            TrackPoint(
                timestamp: startDate,
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 20,
                horizontalAccuracy: 5,
                speed: 35.0,
                heartRate: 145,
                estimatedPower: 8741,
                grade: 0,
                distanceFromStart: 0
            ),
        ]
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: 8_000,
                averageMovingSpeed: 7.0,
                maxSpeed: 11.0,
                averagePower: 200,
                trackPoints: blownUpPoints
            ) == true
        )
    }

    // MARK: - 7. 回归测试：严格区分总耗时与移动时间（剔除红灯静止与 >10s 停顿段）

    @Test("全程 44 分钟含 15 分钟静止与停顿段时，严格剔除停顿重算移动时间与均速，且 needsRepair 识别旧版异常记录")
    func excludesStationaryAndPauseGapsFromMovingTimeAndDetectsLegacyElapsedTimeBug() {
        let startDate = makeMorningStartDate()
        let baseLat = 31.5200
        let baseLon = 120.2600
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 构造全程 44 分钟（2640 秒）骑行，约 9.16 km：
        // - 第 1 段骑行：15 分钟（900 秒），每 5 秒前进 26.32 m（≈ 5.264 m/s ≈ 19.0 km/h）
        // - 红灯/停车静止段：10 分钟（600 秒），每 5 秒记录静止点（位移 0 m，速度 0 m/s）
        // - 暂停间隙段：5 分钟（300 秒）无轨迹点（相邻点间隔 dt = 305 s > 10 s）
        // - 第 2 段骑行：14 分钟（840 秒），每 5 秒前进 26.32 m（≈ 5.264 m/s ≈ 19.0 km/h）
        // 合计：总耗时 44 分钟（2640 秒），有效移动时间 ≈ 29 分钟（1740 秒），总里程 ≈ 9.16 km，移动均速 ≈ 19.0 km/h
        let stepSeconds: TimeInterval = 5.0
        let movingSpeedMps: Double = 9_160.0 / 1_740.0 // ~5.2644 m/s (18.95 km/h)
        let stepDistanceMeters = movingSpeedMps * stepSeconds

        var locations: [CLLocation] = []
        var elapsedOffset: TimeInterval = 0
        var cumulativeMeters: Double = 0

        func appendPoint(at offset: TimeInterval, meters: Double, speed: Double) {
            let lon = baseLon + meters / metersPerDegreeLon
            locations.append(
                CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                    altitude: 12.0,
                    horizontalAccuracy: 5.0,
                    verticalAccuracy: 6.0,
                    course: 90,
                    speed: speed,
                    timestamp: startDate.addingTimeInterval(offset)
                )
            )
        }

        // 起点
        appendPoint(at: 0, meters: 0, speed: movingSpeedMps)

        // 第 1 段骑行：15 分钟（180 步 × 5s = 900s）
        for _ in 0..<180 {
            elapsedOffset += stepSeconds
            cumulativeMeters += stepDistanceMeters
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, speed: movingSpeedMps)
        }

        // 红灯/停车静止段：10 分钟（120 步 × 5s = 600s，原地静止 speed = 0）
        for _ in 0..<120 {
            elapsedOffset += stepSeconds
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, speed: 0.0)
        }

        // 暂停间隙段：5 分钟（300s 空白停顿，dt = 300s > 10s）
        elapsedOffset += 300.0
        appendPoint(at: elapsedOffset, meters: cumulativeMeters, speed: movingSpeedMps)

        // 第 2 段骑行：14 分钟（168 步 × 5s = 840s）
        for _ in 0..<168 {
            elapsedOffset += stepSeconds
            cumulativeMeters += stepDistanceMeters
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, speed: movingSpeedMps)
        }

        let totalElapsed: TimeInterval = 44 * 60 // 2640s
        #expect(abs(elapsedOffset - totalElapsed) < 1.0)

        let endDate = startDate.addingTimeInterval(totalElapsed)
        // 模拟外部 App（如 Apple 健康同步记录）将全程 44 分钟直接写入 workout.duration
        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.strava.stravaride",
            startDate: startDate,
            endDate: endDate,
            duration: totalElapsed,
            totalDistanceMeters: cumulativeMeters,
            activeCaloriesKcal: 260
        )

        let payload = HealthKitWorkoutImportConverter.convert(
            snapshot: snapshot,
            locations: locations,
            heartRateSamples: []
        )

        // 1. elapsedTime 保持 44 分钟，movingTime 严格剔除 15 分钟静止与停顿 ≈ 29 分钟
        #expect(abs(payload.elapsedTime - 2_640.0) < 5.0)
        #expect(abs(payload.movingTime - 1_740.0) <= 15.0)
        #expect(payload.movingTime > 0 && payload.movingTime <= payload.elapsedTime)

        // 2. averageMovingSpeed 严格基于移动时间计算（≈ 19.0 km/h，绝非被总耗时拉低后的 12.5 km/h）
        let expectedAvgSpeed = payload.totalDistance / payload.movingTime
        #expect(abs(payload.averageMovingSpeed - expectedAvgSpeed) < 0.01)
        let avgKmh = payload.averageMovingSpeed * 3.6
        #expect(avgKmh > 18.0 && avgKmh < 20.0)

        // 3. 验证 needsRepair 能准确识别旧版把全程 44 分钟当移动时间的记录
        let legacyWrongAvgSpeed = payload.totalDistance / payload.elapsedTime
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: payload.totalDistance,
                averageMovingSpeed: legacyWrongAvgSpeed,
                maxSpeed: payload.maxSpeed,
                averagePower: payload.averagePower,
                movingTime: payload.elapsedTime,
                elapsedTime: payload.elapsedTime,
                trackPoints: payload.trackPoints
            ) == true
        )

        // 4. 修复后的记录（movingTime ≈ 29 分钟 vs elapsedTime = 44 分钟）不再重复触发修复
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: payload.totalDistance,
                averageMovingSpeed: payload.averageMovingSpeed,
                maxSpeed: payload.maxSpeed,
                averagePower: payload.averagePower,
                movingTime: payload.movingTime,
                elapsedTime: payload.elapsedTime,
                trackPoints: payload.trackPoints
            ) == false
        )
    }

    // MARK: - 8. 真机事故精准回归：9.14 km / 44 分钟含 15 分钟停顿、15~36 km/h 变速与完整心率/功率/修复校验

    @Test("9.14 km / 44 分钟含 15 分钟停顿的变速骑行不被削平在 12.3 km/h，极速、均速、功率、心率区间与 needsRepair 全面自洽")
    @MainActor
    func realDeviceIncident914Km44MinRideDoesNotClipAt123KmhAndMaintainsAllInvariants() {
        let startDate = makeMorningStartDate()
        let baseLat = 31.5200
        let baseLon = 120.2600
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)
        let stepSeconds: TimeInterval = 5.0

        var locations: [CLLocation] = []
        var elapsedOffset: TimeInterval = 0
        var cumulativeMeters: Double = 0
        var currentAltitude: Double = 15.0

        func appendPoint(at offset: TimeInterval, meters: Double, altitude: Double, speed: Double) {
            let lon = baseLon + meters / metersPerDegreeLon
            locations.append(
                CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                    altitude: altitude,
                    horizontalAccuracy: 5.0,
                    verticalAccuracy: 6.0,
                    course: 90,
                    speed: speed,
                    timestamp: startDate.addingTimeInterval(offset)
                )
            )
        }

        // 起点
        let climbSpeedMps = 15.5 / 3.6 // 4.306 m/s
        appendPoint(at: 0, meters: 0, altitude: currentAltitude, speed: climbSpeedMps)

        // 第 1 段：10 分钟缓坡爬坡（15.5 km/h，约 +1.5% 坡度，里程 ≈ 2583 m）
        for _ in 0..<120 {
            elapsedOffset += stepSeconds
            let stepDist = climbSpeedMps * stepSeconds
            cumulativeMeters += stepDist
            currentAltitude += stepDist * 0.015
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, altitude: currentAltitude, speed: climbSpeedMps)
        }

        // 第 2 段：11.5 分钟平路巡航（20.2 km/h，里程 ≈ 3872 m）
        let cruiseSpeedMps = 20.2 / 3.6 // 5.611 m/s
        for _ in 0..<138 {
            elapsedOffset += stepSeconds
            let stepDist = cruiseSpeedMps * stepSeconds
            cumulativeMeters += stepDist
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, altitude: currentAltitude, speed: cruiseSpeedMps)
        }

        // 停顿段 A：10 分钟红灯/路边静止（600s，原地 speed = 0）
        for _ in 0..<120 {
            elapsedOffset += stepSeconds
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, altitude: currentAltitude, speed: 0.0)
        }

        // 停顿段 B：5 分钟休息暂停间隙（300s 无轨迹点，dt > 10s）
        elapsedOffset += 300.0
        let pushSpeedMps = 20.0 / 3.6 // 5.556 m/s
        appendPoint(at: elapsedOffset, meters: cumulativeMeters, altitude: currentAltitude, speed: pushSpeedMps)

        // 第 3 段：5.5 分钟平路推进（20.0 km/h，里程 ≈ 1833 m）
        for _ in 0..<66 {
            elapsedOffset += stepSeconds
            let stepDist = pushSpeedMps * stepSeconds
            cumulativeMeters += stepDist
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, altitude: currentAltitude, speed: pushSpeedMps)
        }

        // 第 4 段：1.5 分钟持续冲刺（35.5 km/h，里程 ≈ 887.5 m）
        let sprintSpeedMps = 35.5 / 3.6 // 9.861 m/s
        for _ in 0..<18 {
            elapsedOffset += stepSeconds
            let stepDist = sprintSpeedMps * stepSeconds
            cumulativeMeters += stepDist
            // 故意让冲刺段硬件 speed = -1.0，验证差分计算也不会被全程总均速 12.3 km/h 削顶
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, altitude: currentAltitude, speed: -1.0)
        }

        // 第 5 段：0.5 分钟收尾放松（16.0 km/h，里程 ≈ 133 m）
        let cooldownSpeedMps = 16.0 / 3.6
        for _ in 0..<6 {
            elapsedOffset += stepSeconds
            let stepDist = cooldownSpeedMps * stepSeconds
            cumulativeMeters += stepDist
            appendPoint(at: elapsedOffset, meters: cumulativeMeters, altitude: currentAltitude, speed: cooldownSpeedMps)
        }

        // 合计：总耗时 44 分钟（2640s），移动时间 29 分钟（1740s），停顿 15 分钟（900s），总里程 ≈ 9.31 km
        // 含停顿的全程总均速 ≈ 12.7 km/h（与真机 12.3 km/h 同量级）
        let totalElapsed: TimeInterval = 44 * 60
        #expect(abs(elapsedOffset - totalElapsed) < 1.0)
        let endDate = startDate.addingTimeInterval(totalElapsed)

        // 构造覆盖全程 44 分钟的心率样本（每 30 秒采样）：
        // - 爬坡 Z2 (145 bpm)
        // - 巡航 Z3 (158 bpm)
        // - 停顿休息 Z1 (98 bpm，不应混入移动心率区间)
        // - 推进 Z3 (160 bpm)
        // - 冲刺 Z4 (176 bpm)
        // - 放松 Z1 (130 bpm)
        var hrSamples: [(Date, Double)] = []
        for offset in stride(from: 0.0, through: totalElapsed, by: 30.0) {
            let bpm: Double
            if offset < 600 {
                bpm = 145.0
            } else if offset < 1_290 {
                bpm = 158.0
            } else if offset < 2_190 {
                bpm = 98.0
            } else if offset < 2_520 {
                bpm = 160.0
            } else if offset < 2_610 {
                bpm = 176.0
            } else {
                bpm = 130.0
            }
            hrSamples.append((startDate.addingTimeInterval(offset), bpm))
        }

        var settings = RideSettings.default
        settings.maxHeartRate = 190
        settings.restingHeartRate = 60

        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.apple.Fitness",
            startDate: startDate,
            endDate: endDate,
            duration: totalElapsed,
            totalDistanceMeters: cumulativeMeters,
            activeCaloriesKcal: 265
        )

        let (record, trackPoints) = HealthKitWorkoutImportConverter.convertToRecord(
            snapshot: snapshot,
            locations: locations,
            heartRateSamples: hrSamples,
            trackFileRelativePath: "VeloPro/Tracks/\(snapshot.workoutUUID.uuidString).json",
            settings: settings
        )

        // 1. 速度曲线绝不被削平在 12.3 km/h，最高速度真实反映 ~35 km/h 且严格 >= averageMovingSpeed
        let maxSpeedKmh = record.maxSpeed * 3.6
        let avgSpeedKmh = record.averageMovingSpeed * 3.6
        let maxCurveSpeedKmh = (trackPoints.map(\.speed).max() ?? 0) * 3.6
        #expect(maxCurveSpeedKmh > 33.0 && maxCurveSpeedKmh < 38.0)
        #expect(maxSpeedKmh > 33.0 && maxSpeedKmh < 38.0)
        #expect(record.maxSpeed >= record.averageMovingSpeed)
        #expect(maxSpeedKmh > avgSpeedKmh + 10.0)

        // 2. 移动时间 ≈ 29 分钟（1740s），移动均速 ≈ 19~21 km/h，全程耗时保持 44 分钟
        #expect(abs(record.elapsedTime - 2_640.0) < 5.0)
        #expect(abs(record.movingTime - 1_740.0) <= 15.0)
        #expect(avgSpeedKmh >= 18.8 && avgSpeedKmh <= 21.5)
        let expectedAvgSpeed = record.totalDistance / record.movingTime
        #expect(abs(record.averageMovingSpeed - expectedAvgSpeed) < 0.01)

        // 3. 估算平均功率与标准化功率落在真实物理区间（> 60 W 且 < 500 W），不因速度被削而坍缩
        #expect((record.averagePower ?? 0) > 60.0 && (record.averagePower ?? 0) < 500.0)
        #expect((record.normalizedPowerWatts ?? 0) > 60.0 && (record.normalizedPowerWatts ?? 0) < 500.0)
        #expect((record.maxPower ?? 0) >= (record.averagePower ?? 0))

        // 4. 心率样本完整归入 Z1~Z5 区间且有效总时长与移动时长一致（≈ 29 分钟），均值/峰值自洽
        let totalHRZoneDuration = HeartRateZoneAnalyzer.totalDuration(of: record.heartRateZoneSeconds)
        #expect(abs(totalHRZoneDuration - record.movingTime) <= 30.0)
        #expect((record.heartRateZoneSeconds["Z2"] ?? 0) > 400.0)
        #expect((record.heartRateZoneSeconds["Z3"] ?? 0) > 800.0)
        #expect((record.heartRateZoneSeconds["Z4"] ?? 0) > 60.0)
        #expect(record.maxHeartRate == 176)
        #expect((record.averageHeartRate ?? 0) >= 145 && (record.averageHeartRate ?? 0) <= 165)

        // 5. 新转换记录打标最新算法版本号（v2），不再重复触发修复
        #expect(record.importAlgorithmVersion == HealthKitImportAlgorithm.currentVersion)
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: record.totalDistance,
                averageMovingSpeed: record.averageMovingSpeed,
                maxSpeed: record.maxSpeed,
                averagePower: record.averagePower,
                movingTime: record.movingTime,
                elapsedTime: record.elapsedTime,
                importAlgorithmVersion: record.importAlgorithmVersion,
                trackPoints: trackPoints
            ) == false
        )

        // 6. needsRepair 必须精准识别真机故障特征：
        // (a) averageMovingSpeed (25.9 km/h) > maxSpeed (12.3 km/h)
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: 9_140,
                averageMovingSpeed: 25.9 / 3.6,
                maxSpeed: 12.3 / 3.6,
                averagePower: 45,
                movingTime: 21 * 60 + 10,
                elapsedTime: 44 * 60 + 44,
                importAlgorithmVersion: HealthKitImportAlgorithm.currentVersion,
                trackPoints: trackPoints
            ) == true
        )

        // (b) 旧算法版本号（nil 或 1）即使数值表面正常也必须触发全量洗白
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: record.totalDistance,
                averageMovingSpeed: record.averageMovingSpeed,
                maxSpeed: record.maxSpeed,
                averagePower: record.averagePower,
                movingTime: record.movingTime,
                elapsedTime: record.elapsedTime,
                importAlgorithmVersion: nil,
                trackPoints: trackPoints
            ) == true
        )
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: record.totalDistance,
                averageMovingSpeed: record.averageMovingSpeed,
                maxSpeed: record.maxSpeed,
                averagePower: record.averagePower,
                movingTime: record.movingTime,
                elapsedTime: record.elapsedTime,
                importAlgorithmVersion: 1,
                trackPoints: trackPoints
            ) == true
        )

        // (c) 速度曲线被全程总均速（12.3 km/h）平顶削波
        let clippedSpeedMps = 12.3 / 3.6
        let clippedPoints: [TrackPoint] = (0..<60).map { idx in
            let s = idx % 3 == 0 ? (clippedSpeedMps * 0.5) : clippedSpeedMps
            return TrackPoint(
                timestamp: startDate.addingTimeInterval(Double(idx * 5)),
                latitude: baseLat,
                longitude: baseLon + Double(idx) * 0.0002,
                altitude: 15,
                horizontalAccuracy: 5,
                speed: s,
                heartRate: 140,
                estimatedPower: 40,
                grade: 0,
                distanceFromStart: Double(idx) * 150.0
            )
        }
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: 9_140,
                averageMovingSpeed: 12.3 / 3.6,
                maxSpeed: 12.3 / 3.6,
                averagePower: 40,
                movingTime: 2_684,
                elapsedTime: 2_684,
                importAlgorithmVersion: HealthKitImportAlgorithm.currentVersion,
                trackPoints: clippedPoints
            ) == true
        )
    }

    @Test("真实 GPS 时间戳跨度小于总耗时一半（如停顿过半）时绝不误判为压扁时间戳，且压扁时间戳重映射保留变速波峰")
    func respectsRealPartialSpanTimestampsAndPreservesSpeedVariationWhenTrulySquashed() {
        let startDate = makeMorningStartDate()
        let baseLat = 31.5200
        let baseLon = 120.2600
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 场景 A：总耗时 44:44（2684s），但 GPS 轨迹有效跨度为 21 分钟（1260s < 2684 * 0.5），
        // 时间戳完全真实（每 5 秒 1 点），前半段 22 km/h、后半段 32 km/h。
        // 旧版代码会误判 isSquashed == true 并按距离重映射，把所有速度压平在 12.3 km/h！
        var realPartialLocations: [CLLocation] = []
        var cumMeters: Double = 0
        for step in 0...252 {
            let t = startDate.addingTimeInterval(Double(step * 5))
            let segSpeedMps = step < 126 ? (22.0 / 3.6) : (32.0 / 3.6)
            if step > 0 {
                cumMeters += segSpeedMps * 5.0
            }
            let lon = baseLon + cumMeters / metersPerDegreeLon
            realPartialLocations.append(
                CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                    altitude: 20,
                    horizontalAccuracy: 5,
                    verticalAccuracy: 5,
                    course: 90,
                    speed: -1.0,
                    timestamp: t
                )
            )
        }

        let partialSnapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.external.watch",
            startDate: startDate,
            endDate: startDate.addingTimeInterval(2_684),
            duration: 2_684,
            totalDistanceMeters: cumMeters,
            activeCaloriesKcal: 260
        )

        let partialPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: partialSnapshot,
            locations: realPartialLocations,
            heartRateSamples: []
        )

        #expect(abs(partialPayload.movingTime - 1_260.0) <= 15.0)
        #expect(partialPayload.averageMovingSpeed * 3.6 > 25.0 && partialPayload.averageMovingSpeed * 3.6 < 29.0)
        #expect(partialPayload.maxSpeed * 3.6 > 30.0 && partialPayload.maxSpeed * 3.6 < 35.0)
        #expect(partialPayload.maxSpeed >= partialPayload.averageMovingSpeed)

        // 场景 B：稀疏后台心率（每 4 分钟 = 240s 采样 1 次），绝不被 120 秒阈值截断为 02:00 / 04:00
        let sparseHR: [(Date, Double)] = [
            (startDate.addingTimeInterval(0), 130.0),    // Z1
            (startDate.addingTimeInterval(240), 146.0),  // Z2
            (startDate.addingTimeInterval(480), 160.0),  // Z3
            (startDate.addingTimeInterval(720), 162.0),  // Z3
            (startDate.addingTimeInterval(960), 148.0),  // Z2
            (startDate.addingTimeInterval(1_200), 134.0), // Z1
        ]

        let sparseHRPayload = HealthKitWorkoutImportConverter.convert(
            snapshot: partialSnapshot,
            locations: realPartialLocations,
            heartRateSamples: sparseHR
        )
        let sparseTotalZone = HeartRateZoneAnalyzer.totalDuration(of: sparseHRPayload.heartRateZoneSeconds)
        #expect(abs(sparseTotalZone - sparseHRPayload.movingTime) <= 30.0)
        #expect((sparseHRPayload.heartRateZoneSeconds["Z2"] ?? 0) > 200.0)
        #expect((sparseHRPayload.heartRateZoneSeconds["Z3"] ?? 0) > 350.0)
    }

    @Test("外部导入稀疏心率样本按时间戳线性插值，彻底消除正方形阶梯平铺与直角跳变")
    func heartRateSamplesLinearlyInterpolateBetweenObservationsWithoutStaircaseJumps() {
        let startDate = makeMorningStartDate()
        let baseLat = 31.2304
        let baseLon = 121.4737
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 每 5 秒 1 个轨迹点，持续 120 秒（共 25 个点）
        let locations: [CLLocation] = (0...24).map { step in
            let t = startDate.addingTimeInterval(Double(step * 5))
            let lon = baseLon + (Double(step) * 35.0) / metersPerDegreeLon
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                altitude: 15.0,
                horizontalAccuracy: 5.0,
                verticalAccuracy: 5.0,
                course: 90,
                speed: 7.0,
                timestamp: t
            )
        }

        // 仅提供 3 个相距 60 秒的稀疏心率样本：t=0s (120 bpm) -> t=60s (180 bpm) -> t=120s (150 bpm)
        let hrSamples: [(Date, Double)] = [
            (startDate.addingTimeInterval(0), 120.0),
            (startDate.addingTimeInterval(60), 180.0),
            (startDate.addingTimeInterval(120), 150.0),
        ]

        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.apple.Fitness",
            startDate: startDate,
            endDate: startDate.addingTimeInterval(120),
            duration: 120,
            totalDistanceMeters: 840,
            activeCaloriesKcal: 60
        )

        let payload = HealthKitWorkoutImportConverter.convert(
            snapshot: snapshot,
            locations: locations,
            heartRateSamples: hrSamples
        )

        let hrs = payload.trackPoints.compactMap(\.heartRate)
        #expect(hrs.count == 25)

        // 验证精确端点与线性插值中点（t=0s: 120, t=15s: 135, t=30s: 150, t=45s: 165, t=60s: 180, t=90s: 165, t=120s: 150）
        #expect(hrs[0] == 120)
        #expect(hrs[3] == 135)
        #expect(hrs[6] == 150)
        #expect(hrs[9] == 165)
        #expect(hrs[12] == 180)
        #expect(hrs[18] == 165)
        #expect(hrs[24] == 150)

        // 验证前半段单调递增、后半段单调递减，且相邻点最大跳变不超过 5 bpm（旧版最近邻会在 t=30->35s 垂直跳变 60 bpm）
        for i in 1...12 {
            #expect(hrs[i] > hrs[i - 1])
            #expect((hrs[i] - hrs[i - 1]) <= 6)
        }
        for i in 13...24 {
            #expect(hrs[i] < hrs[i - 1])
            #expect((hrs[i - 1] - hrs[i]) <= 4)
        }
    }

    @Test("v3 导入全指标抗毛刺：稀疏轨迹过滤单点速度/心率/海拔/功率毛刺，且 needsRepair 准确识别 importAlgorithmVersion < 3")
    func importV3FiltersSpikesAcrossAllMetricsAndNeedsRepairFlagsVersionsBelowThree() throws {
        let startDate = makeMorningStartDate()
        let baseLat = 31.2304
        let baseLon = 121.4737
        let metersPerDegreeLon = 111_320.0 * cos(baseLat * .pi / 180.0)

        // 构造 30 个每 5 秒采样的平路点（巡航 6.0 m/s = 21.6 km/h，海拔 20m）
        // 在 idx=10 注入单点 GPS 海拔 +65m 毛刺（20 -> 85 -> 20），在 idx=18 注入单点多普勒速度 22 m/s 尖峰
        var locations: [CLLocation] = []
        for step in 0..<30 {
            let t = startDate.addingTimeInterval(Double(step * 5))
            let meters = Double(step) * 30.0
            let lon = baseLon + meters / metersPerDegreeLon
            let altitude = (step == 10) ? 85.0 : 20.0
            let speed = (step == 18) ? 22.0 : 6.0
            locations.append(
                CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: baseLat, longitude: lon),
                    altitude: altitude,
                    horizontalAccuracy: 5.0,
                    verticalAccuracy: 8.0,
                    course: 90,
                    speed: speed,
                    timestamp: t
                )
            )
        }

        // 心率每 5 秒 130 bpm，在 t=60s 注入孤立 195 bpm 光学毛刺
        let hrSamples: [(Date, Double)] = (0..<30).map { step in
            let bpm = (step == 12) ? 195.0 : 130.0
            return (startDate.addingTimeInterval(Double(step * 5)), bpm)
        }

        let snapshot = HealthKitExternalWorkoutSnapshot(
            workoutUUID: UUID(),
            sourceBundleIdentifier: "com.apple.Fitness",
            startDate: startDate,
            endDate: startDate.addingTimeInterval(29 * 5),
            duration: 29 * 5,
            totalDistanceMeters: 29 * 30.0,
            activeCaloriesKcal: nil
        )

        let payload = HealthKitWorkoutImportConverter.convert(
            snapshot: snapshot,
            locations: locations,
            heartRateSamples: hrSamples,
            settings: RideSettings(maxHeartRate: 190, restingHeartRate: 60)
        )

        // 1. 版本号已递增至 3
        #expect(HealthKitImportAlgorithm.currentVersion == 3)

        // 2. 速度：单点 22 m/s 被中值过滤，严格满足 averageMovingSpeed <= maxSpeed
        #expect(payload.maxSpeed < 8.0)
        #expect(payload.averageMovingSpeed <= payload.maxSpeed + 1e-6)

        // 3. 功率：不因海拔/速度毛刺产生 500W+ 假峰值，且严格满足 avg <= NP <= maxPower
        let avgP = try #require(payload.averagePower)
        let np = try #require(payload.normalizedPowerWatts)
        let maxP = try #require(payload.maxPower)
        #expect(maxP < 250.0)
        #expect(avgP <= np + 1e-6)
        #expect(np <= maxP + 1e-6)

        // 4. 心率：孤立 195 bpm 毛刺被彻底清除，曲线、峰值、均值与 Z1~Z5 自洽
        #expect(payload.maxHeartRate == 130)
        #expect(payload.averageHeartRate == 130)
        #expect((payload.heartRateZoneSeconds["Z5"] ?? 0) == 0)
        #expect(payload.trackPoints.compactMap(\.heartRate).allSatisfy { $0 <= 135 })

        // 5. 海拔：单点 85m 毛刺被预清洗，不产生虚假爬升与 85m 最高海拔
        #expect(payload.totalElevationGain < 2.0)
        #expect((payload.trackPoints.map(\.altitude).max() ?? 999) < 25.0)

        // 6. needsRepair 准确识别 importAlgorithmVersion < 3（含 nil / 1 / 2）与数学不变量违背
        for oldVersion: Int? in [nil, 1, 2] {
            #expect(
                HealthKitRideImportService.needsRepair(
                    totalDistance: payload.totalDistance,
                    averageMovingSpeed: payload.averageMovingSpeed,
                    maxSpeed: payload.maxSpeed,
                    averagePower: payload.averagePower,
                    maxPower: payload.maxPower,
                    normalizedPowerWatts: payload.normalizedPowerWatts,
                    averageHeartRate: payload.averageHeartRate,
                    maxHeartRate: payload.maxHeartRate,
                    movingTime: payload.movingTime,
                    elapsedTime: payload.elapsedTime,
                    importAlgorithmVersion: oldVersion,
                    trackPoints: payload.trackPoints
                ) == true
            )
        }

        // v3 健康记录放行，不重复修复
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: payload.totalDistance,
                averageMovingSpeed: payload.averageMovingSpeed,
                maxSpeed: payload.maxSpeed,
                averagePower: payload.averagePower,
                maxPower: payload.maxPower,
                normalizedPowerWatts: payload.normalizedPowerWatts,
                averageHeartRate: payload.averageHeartRate,
                maxHeartRate: payload.maxHeartRate,
                movingTime: payload.movingTime,
                elapsedTime: payload.elapsedTime,
                importAlgorithmVersion: 3,
                trackPoints: payload.trackPoints
            ) == false
        )

        // 功率/心率不变量违背（如 NP > maxPower 或 avgHR > maxHR）即使版本号为 3 也触发修复
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: payload.totalDistance,
                averageMovingSpeed: payload.averageMovingSpeed,
                maxSpeed: payload.maxSpeed,
                averagePower: 180.0,
                maxPower: 150.0,
                normalizedPowerWatts: 190.0,
                importAlgorithmVersion: 3,
                trackPoints: payload.trackPoints
            ) == true
        )
        #expect(
            HealthKitRideImportService.needsRepair(
                totalDistance: payload.totalDistance,
                averageMovingSpeed: payload.averageMovingSpeed,
                maxSpeed: payload.maxSpeed,
                averagePower: payload.averagePower,
                maxPower: payload.maxPower,
                normalizedPowerWatts: payload.normalizedPowerWatts,
                averageHeartRate: 155,
                maxHeartRate: 140,
                importAlgorithmVersion: 3,
                trackPoints: payload.trackPoints
            ) == true
        )
    }

    @Test("HealthKitRideImportService 解除 100 条硬上限与写权限拦截，并保持 60 秒冷却与墓碑保护")
    @MainActor
    func importServiceRemoves100CapAndWriteGateWhilePreservingCooldownAndTombstones() async throws {
        #expect(HealthKitRideImportService.defaultWorkoutFetchLimit == nil)

        let schema = Schema([RideRecord.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProHKImportCap-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.aaron.VeloPro.hkImportCapTest.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tombstoneStore = RideSyncTombstoneStore(userDefaults: defaults)
        let trackStore = RideTrackFileStore(baseDirectoryURL: tempDir)

        // 构造 125 条外部骑行记录（突破原 100 条硬上限），其中 2 条标记为墓碑删除
        let baseDate = makeMorningStartDate()
        var bundles: [HealthKitExternalWorkoutBundle] = []
        var tombstonedUUIDs: [UUID] = []
        for idx in 0..<125 {
            let wid = UUID()
            if idx == 5 || idx == 110 {
                tombstonedUUIDs.append(wid)
                tombstoneStore.addIgnoredHealthKitWorkoutUUID(wid)
            }
            let start = baseDate.addingTimeInterval(Double(-idx * 7200))
            let end = start.addingTimeInterval(1800)
            let snapshot = HealthKitExternalWorkoutSnapshot(
                workoutUUID: wid,
                sourceBundleIdentifier: "com.apple.Fitness",
                startDate: start,
                endDate: end,
                duration: 1800,
                totalDistanceMeters: 12_000,
                activeCaloriesKcal: 260
            )
            bundles.append(
                HealthKitExternalWorkoutBundle(
                    snapshot: snapshot,
                    loadLocations: { [] },
                    loadHeartRateSamples: { [] }
                )
            )
        }

        let currentNow = Date(timeIntervalSince1970: 1_795_900_000)
        let immutableBundles = bundles
        let service = HealthKitRideImportService(
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            cooldownInterval: 60.0,
            nowProvider: { currentNow },
            healthDataAvailabilityCheck: { true },
            workoutFetcher: { immutableBundles }
        )

        var settings = RideSettings.default
        settings.enableAutoSync = false

        // 1. 不依赖写权限 sharingAuthorized 即可执行导入，且 125 - 2(墓碑) = 123 条全部落库（突破 100 条上限）
        let importedCount = await service.importNewRidesIfAuthorized(
            modelContext: context,
            settings: settings,
            ignoreCooldown: false,
            triggerBackgroundSync: false
        )
        #expect(importedCount == 123)

        let stored = try context.fetch(FetchDescriptor<RideRecord>())
        #expect(stored.count == 123)
        for tomb in tombstonedUUIDs {
            #expect(!stored.contains { $0.healthKitWorkoutUUID == tomb })
        }

        // 2. 60 秒冷却期内二次调用直接短路返回 0
        let withinCooldown = await service.importNewRidesIfAuthorized(
            modelContext: context,
            settings: settings,
            ignoreCooldown: false,
            triggerBackgroundSync: false
        )
        #expect(withinCooldown == 0)

        // 3. 空结果（模拟未授权读取时 HealthKit 静默返回空集）优雅返回 0 不报错
        let emptyService = HealthKitRideImportService(
            trackStore: trackStore,
            tombstoneStore: tombstoneStore,
            cooldownInterval: 0.0,
            nowProvider: { currentNow },
            healthDataAvailabilityCheck: { true },
            workoutFetcher: { [] }
        )
        let emptyCount = await emptyService.importNewRidesIfAuthorized(
            modelContext: context,
            settings: settings,
            ignoreCooldown: true,
            triggerBackgroundSync: false
        )
        #expect(emptyCount == 0)
    }
}

//
//  PowerCalorieEstimatorTests.swift
//  VeloProTests
//
//  Created by Aaron on 11/22/26.
//

import Foundation
import Testing
@testable import VeloPro

@Suite("物理功率模型与双算法千卡融合")
struct PowerCalorieEstimatorTests {

    @Test("平路稳态功率计算符合滚阻与风阻物理公式")
    func computesFlatRoadSteadyPower() {
        let settings = RideSettings(
            riderWeightKg: 70.0,
            bikeWeightKg: 9.0,
            bikeType: .road
        )
        let config = PowerCalorieConfiguration(settings: settings)
        let speed = 10.0 // m/s (36 km/h)
        let altitude = 0.0
        let gradePercent = 0.0

        let power = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: speed,
            gradePercent: gradePercent,
            altitudeMeters: altitude,
            configuration: config
        )

        // P_r = 0.0060 * 79 * 9.80665 * 10 = 46.483521 W
        // P_a = 0.5 * 1.225 * 0.42 * 10^3 = 257.25 W
        // P_total = (46.483521 + 257.25) / 0.95 = 319.719496 W
        let expectedRolling = 0.0060 * 79.0 * 9.80665 * 10.0
        let expectedAero = 0.5 * 1.225 * 0.42 * 1000.0
        let expected = (expectedRolling + expectedAero) / 0.95

        #expect(abs(power - expected) < 0.01)
    }

    @Test("爬坡场景显著增加重力爬升功率")
    func computesUphillClimbingPower() {
        let settings = RideSettings(
            riderWeightKg: 68.0,
            bikeWeightKg: 8.0,
            bikeType: .road
        )
        let config = PowerCalorieConfiguration(settings: settings)
        let speed = 5.0 // 18 km/h
        let gradePercent = 8.0 // 8% 坡度

        let flatPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: speed,
            gradePercent: 0.0,
            altitudeMeters: 100.0,
            configuration: config
        )
        let climbPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: speed,
            gradePercent: gradePercent,
            altitudeMeters: 100.0,
            configuration: config
        )

        let theta = atan(0.08)
        let expectedGravity = 76.0 * 9.80665 * speed * sin(theta)
        let expectedRolling = 0.0060 * 76.0 * 9.80665 * speed * cos(theta)
        let rho = 1.225 * exp(-100.0 / 8500.0)
        let expectedAero = 0.5 * rho * 0.42 * pow(speed, 3)
        let expected = (expectedGravity + expectedRolling + expectedAero) / 0.95

        #expect(climbPower > flatPower * 4.0)
        #expect(abs(climbPower - expected) < 0.01)
    }

    @Test("下坡滑行或负功输出严格钳位为 0 W")
    func clampsDownhillCoastingPowerToZero() {
        let settings = RideSettings(riderWeightKg: 70.0, bikeWeightKg: 9.0, bikeType: .road)
        let config = PowerCalorieConfiguration(settings: settings)

        // -10% 陡下坡 @ 10 m/s，重力辅助远超阻力
        let rawDownhillPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 10.0,
            gradePercent: -10.0,
            altitudeMeters: 500.0,
            configuration: config
        )
        #expect(rawDownhillPower == 0)

        var estimator = PowerCalorieEstimator(configuration: config)
        let snapshot = estimator.updateRiding(
            speedMetersPerSecond: 10.0,
            gradePercent: -10.0,
            altitudeMeters: 500.0,
            dt: 1.0
        )
        #expect(snapshot.rawPower == 0)
        #expect(snapshot.currentPower == 0)
        #expect(snapshot.powerEstimatedCalories == 0)
    }

    @Test("高海拔空气密度按指数衰减降低气动阻力，逆风参数增加功率")
    func attenuatesAirDensityAtAltitudeAndSupportsHeadwind() {
        let config = PowerCalorieConfiguration(settings: .default)

        let seaLevelRho = PowerCalorieEstimator.airDensity(atAltitudeMeters: 0)
        let highAltitudeRho = PowerCalorieEstimator.airDensity(atAltitudeMeters: 3000)
        #expect(abs(seaLevelRho - 1.225) < 1e-6)
        #expect(abs(highAltitudeRho - 1.225 * exp(-3000.0 / 8500.0)) < 1e-6)
        #expect(highAltitudeRho < seaLevelRho * 0.75)

        let seaLevelPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 10.0,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: config
        )
        let highAltitudePower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 10.0,
            gradePercent: 0.0,
            altitudeMeters: 3000.0,
            configuration: config
        )
        #expect(highAltitudePower < seaLevelPower)

        let headwindPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 10.0,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: config,
            headwindMetersPerSecond: 3.0
        )
        #expect(headwindPower > seaLevelPower)
    }

    @Test("3 秒 EMA 平滑抑制单秒功率毛刺剧烈跳动")
    func smoothsSuddenPowerSpikesWithEMA() {
        var estimator = PowerCalorieEstimator(settings: .default)

        let steady = estimator.updateRiding(
            speedMetersPerSecond: 8.0,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            dt: 1.0
        )
        let baselinePower = steady.currentPower
        #expect(baselinePower > 100)

        // 突发上坡脉冲 1 秒
        let spike = estimator.updateRiding(
            speedMetersPerSecond: 12.0,
            gradePercent: 10.0,
            altitudeMeters: 0.0,
            dt: 1.0
        )
        #expect(spike.rawPower > baselinePower * 4.0)
        #expect(spike.currentPower > baselinePower)
        #expect(spike.currentPower < spike.rawPower)

        let expectedAlpha = 1.0 - exp(-1.0 / 3.0)
        let expectedSmoothed = baselinePower + expectedAlpha * (spike.rawPower - baselinePower)
        #expect(abs(spike.currentPower - expectedSmoothed) < 0.01)
    }

    @Test("无 HealthKit 时按机械功积分千卡；接入 HealthKit 优先采用且断流回退不倒退")
    func fusesPowerAndHealthKitCaloriesMonotonically() {
        var estimator = PowerCalorieEstimator(settings: .default)

        // 1. 前 10 秒无 HealthKit，使用功率做功积分 (Delta kcal = P * dt / 1000)
        for _ in 0..<10 {
            estimator.updateRiding(
                speedMetersPerSecond: 9.0,
                gradePercent: 0.0,
                altitudeMeters: 0.0,
                dt: 1.0
            )
        }
        let expectedPowerKcal = estimator.averagePower * 10.0 / 1000.0
        #expect(abs(estimator.powerEstimatedCalories - expectedPowerKcal) < 1e-6)
        #expect(abs(estimator.activeCalories - expectedPowerKcal) < 1e-6)
        #expect(!estimator.isUsingHealthKitCalories)

        // 2. HealthKit 上报更高的有效活跃千卡 (12.5 kcal)，优先采用 HealthKit 值
        let afterHKHigh = estimator.updateHealthKitCalories(12.5)
        #expect(afterHKHigh.isUsingHealthKitCalories)
        #expect(afterHKHigh.activeCalories == 12.5)

        // 3. 若 HealthKit 随后上报一个异常偏小的旧值 (10.0) 或 0 / nil，热量绝对不倒退
        let afterHKLower = estimator.updateHealthKitCalories(10.0)
        #expect(afterHKLower.activeCalories == 12.5)
        let afterHKNil = estimator.updateHealthKitCalories(nil)
        #expect(afterHKNil.activeCalories == 12.5)

        // 4. HealthKit 停止更新超过 15 秒后，无缝切回在 12.5 基础上继续叠加功率做功增量
        var previousCalories = estimator.activeCalories
        for _ in 0..<20 {
            let snap = estimator.updateRiding(
                speedMetersPerSecond: 9.0,
                gradePercent: 0.0,
                altitudeMeters: 0.0,
                dt: 1.0
            )
            #expect(snap.activeCalories >= previousCalories)
            previousCalories = snap.activeCalories
        }
        #expect(!estimator.isUsingHealthKitCalories)
        #expect(estimator.activeCalories > 12.5)
    }

    @Test("Martin 1998 加速动能项：加速时功率显著高于稳态，急减速时总功率安全钳位非负")
    func appliesMartin1998KineticAccelerationAndClampsDeceleration() {
        let config = PowerCalorieConfiguration(settings: .default)
        let steadyPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 10.0,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: config,
            accelerationMetersPerSecondSquared: 0.0
        )
        let acceleratingPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 10.0,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: config,
            accelerationMetersPerSecondSquared: 1.5
        )
        // P_kin = (79 + 0.15) * 1.5 * 10 / 0.975 ≈ 1217.69 W
        #expect(acceleratingPower > steadyPower + 1200.0)

        let hardBrakingPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 10.0,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: config,
            accelerationMetersPerSecondSquared: -3.0
        )
        #expect(hardBrakingPower == 0)

        var estimator = PowerCalorieEstimator(configuration: config)
        let s1 = estimator.updateRiding(speedMetersPerSecond: 6.0, gradePercent: 0.0, altitudeMeters: 0.0, dt: 1.0)
        let s2 = estimator.updateRiding(speedMetersPerSecond: 9.0, gradePercent: 0.0, altitudeMeters: 0.0, dt: 1.0)
        let steadyAt9 = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 9.0,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: config
        )
        #expect(s1.rawPower > 0)
        #expect(s2.rawPower > steadyAt9)
    }

    @Test("Coggan 标准化功率 NP：恒定功率时 NP == Avg，间歇波动时 NP > Avg，不足 30 秒回退 Avg")
    func calculatesCogganNormalizedPowerAccurately() {
        // 1. 恒定 200 W 持续 60 秒 -> NP 严格等于 Avg = 200 W
        let steadySamples = Array(repeating: 200.0, count: 60)
        let steadyNP = NormalizedPowerCalculator.calculate(from: steadySamples)
        #expect(steadyNP != nil)
        #expect(abs((steadyNP ?? 0) - 200.0) < 1e-6)

        // 2. 间歇冲刺（30 秒 100 W + 30 秒 300 W 交替 120 秒，均值 200 W）-> NP 严格高于 Avg
        var intervalSamples: [Double] = []
        for _ in 0..<2 {
            intervalSamples.append(contentsOf: Array(repeating: 100.0, count: 30))
            intervalSamples.append(contentsOf: Array(repeating: 300.0, count: 30))
        }
        let intervalAvg = intervalSamples.reduce(0, +) / Double(intervalSamples.count)
        let intervalNP = NormalizedPowerCalculator.calculate(from: intervalSamples)
        #expect(intervalNP != nil)
        #expect((intervalNP ?? 0) > intervalAvg + 15.0)

        // 3. 有效样本不足 30 秒时回退为算术平均功率
        let shortSamples = Array(repeating: 150.0, count: 10) + Array(repeating: 250.0, count: 10)
        let shortNP = NormalizedPowerCalculator.calculate(from: shortSamples)
        #expect(shortNP != nil)
        #expect(abs((shortNP ?? 0) - 200.0) < 1e-6)
    }

    @Test("真机 1 Hz 红灯起步 GPS 速度追赶被稳健限幅，不产生 300W+ 虚假尖峰及平路尾拖")
    func dampsStandingStartGpsCatchUpPowerSpike() {
        var estimator = PowerCalorieEstimator(settings: .default)

        // 复现真机 idx=1490..1496 速度序列（平路从静止起步后巡航 4.88 m/s ≈ 17.6 km/h）
        let speeds = [0.0, 1.46, 3.92, 5.29, 4.96, 4.88, 4.86, 4.86, 4.86]
        var outputs: [Double] = []
        for speed in speeds {
            let snap = estimator.updateRiding(
                speedMetersPerSecond: speed,
                gradePercent: 0.0,
                altitudeMeters: 2.0,
                dt: 1.0
            )
            outputs.append(snap.currentPower)
        }

        // 起步加速峰值应远低于旧版 301.5 W 的失真尖峰
        let peak = outputs.max() ?? 0
        #expect(peak < 260.0)
        // 恢复平路 4.86 m/s（17.5 km/h）巡航后应平滑收敛回真实路况平路功率区间（~50-110W，而非旧版 206.7W 尾拖）
        #expect((outputs.last ?? 999) < 110.0)

        for _ in 0..<5 {
            estimator.updateRiding(
                speedMetersPerSecond: 4.86,
                gradePercent: 0.0,
                altitudeMeters: 2.0,
                dt: 1.0
            )
        }
        #expect(estimator.currentPower > 48.0 && estimator.currentPower < 70.0)
    }

    @Test("真实日常路况功率区间对齐 Strava 基准，且四类车型功耗呈严格物理递增")
    func matchesRealWorldRoadPowerBenchmarksAndBikeTypeHierarchy() {
        let roadConfig = PowerCalorieConfiguration(settings: RideSettings(riderWeightKg: 70.0, bikeWeightKg: 9.0, bikeType: .road))

        // Strava 基准对照：21.7 km/h（6.028 m/s）平路及微起伏（+5m / 2.66km）应贴近 96 W 区间
        let stravaSpeed = 21.7 / 3.6
        let flatAt217 = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: stravaSpeed,
            gradePercent: 0.0,
            altitudeMeters: 10.0,
            configuration: roadConfig
        )
        let mildClimbAt217 = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: stravaSpeed,
            gradePercent: (5.0 / 2660.0) * 100.0,
            altitudeMeters: 10.0,
            configuration: roadConfig
        )
        #expect(flatAt217 > 85.0 && flatAt217 < 95.0)
        #expect(mildClimbAt217 > 93.0 && mildClimbAt217 < 103.0)

        // 16.6 km/h 城市休闲巡航与 30 km/h 公路巡航均处于真实功率区间
        let flatAt166 = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 16.6 / 3.6,
            gradePercent: 0.0,
            altitudeMeters: 10.0,
            configuration: roadConfig
        )
        let flatAt30 = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 30.0 / 3.6,
            gradePercent: 0.0,
            altitudeMeters: 10.0,
            configuration: roadConfig
        )
        #expect(flatAt166 > 45.0 && flatAt166 < 58.0)
        #expect(flatAt30 > 185.0 && flatAt30 < 215.0)

        // 四类车型在相同 25 km/h 平路速度下满足：公路车 < 砾石车 < 通勤车 < 山地车
        let cruiseSpeed = 25.0 / 3.6
        let roadPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: cruiseSpeed,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: PowerCalorieConfiguration(settings: RideSettings(bikeType: .road))
        )
        let gravelPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: cruiseSpeed,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: PowerCalorieConfiguration(settings: RideSettings(bikeType: .gravel))
        )
        let commuterPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: cruiseSpeed,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: PowerCalorieConfiguration(settings: RideSettings(bikeType: .commuter))
        )
        let mountainPower = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: cruiseSpeed,
            gradePercent: 0.0,
            altitudeMeters: 0.0,
            configuration: PowerCalorieConfiguration(settings: RideSettings(bikeType: .mountain))
        )
        #expect(roadPower < gravelPower)
        #expect(gravelPower < commuterPower)
        #expect(commuterPower < mountainPower)
    }

    @Test("红灯静止防抖段不稀释平均功率，真实移动下坡滑行仍按 0 W 计入均值")
    func excludesStationaryRedLightFromAveragePowerWhileKeepingCoastingZeros() {
        var estimator = PowerCalorieEstimator(settings: .default)

        // 1. 稳定骑行 10 秒（6.0 m/s ≈ 21.6 km/h）
        for _ in 0..<10 {
            estimator.updateRiding(
                speedMetersPerSecond: 6.0,
                gradePercent: 0.0,
                altitudeMeters: 0.0,
                dt: 1.0
            )
        }
        let steadyAvgPower = estimator.averagePower
        let steadyDuration = estimator.activePowerDuration
        #expect(steadyAvgPower > 80.0)
        #expect(abs(steadyDuration - 10.0) < 1e-6)

        // 2. 红灯停车静止等待 10 秒（0.0~0.2 m/s < 0.5 m/s）：瞬时功率清零，但不摊薄平均功率分母
        for step in 0..<10 {
            let snap = estimator.updateRiding(
                speedMetersPerSecond: step % 2 == 0 ? 0.0 : 0.2,
                gradePercent: 0.0,
                altitudeMeters: 0.0,
                dt: 1.0
            )
            #expect(snap.currentPower == 0)
            #expect(snap.rawPower == 0)
        }
        #expect(abs(estimator.activePowerDuration - steadyDuration) < 1e-6)
        #expect(abs(estimator.averagePower - steadyAvgPower) < 1e-6)

        // 3. 真实移动下坡滑行 10 秒（8.0 m/s, -8% 坡度）：合法 0 W 滑行会计入移动功率分母并拉低均功
        for _ in 0..<10 {
            let snap = estimator.updateRiding(
                speedMetersPerSecond: 8.0,
                gradePercent: -8.0,
                altitudeMeters: 0.0,
                dt: 1.0
            )
            #expect(snap.rawPower == 0)
        }
        #expect(abs(estimator.activePowerDuration - 20.0) < 1e-6)
        #expect(estimator.averagePower < steadyAvgPower * 0.65)
    }

    @Test("旧版 UserDefaults 默认 Crr/CdA 平滑迁移至校准新值，同时保留用户自定义值")
    @MainActor
    func migratesLegacyDefaultPhysicsParametersWhilePreservingCustomValues() throws {
        // 1. 全四类车型旧版默认缓存均自动平滑迁移至 v2 真实路况默认值
        for bikeType in BikeType.allCases {
            let legacyJSON = """
            {
                "riderWeightKg": 74.0,
                "bikeWeightKg": 9.0,
                "bikeType": "\(bikeType.rawValue)",
                "rollingResistanceCoefficient": \(bikeType.legacyDefaultRollingResistance),
                "dragAreaCdA": \(bikeType.legacyDefaultDragArea)
            }
            """.data(using: .utf8)!

            let decoded = try JSONDecoder().decode(RideSettings.self, from: legacyJSON)
            #expect(decoded.bikeType == bikeType)
            #expect(decoded.riderWeightKg == 74.0)
            #expect(abs(decoded.rollingResistanceCoefficient - bikeType.defaultRollingResistance) < 1e-6)
            #expect(abs(decoded.dragAreaCdA - bikeType.defaultDragArea) < 1e-6)
            #expect(decoded.physicsCalibrationVersion == RideSettings.currentPhysicsCalibrationVersion)
        }

        // 2. 旧版缓存中用户手动定制的非默认值（如 TT 设定 0.0052 / 0.29）应被原样保留
        let legacyCustomJSON = """
        {
            "bikeType": "road",
            "rollingResistanceCoefficient": 0.0052,
            "dragAreaCdA": 0.29
        }
        """.data(using: .utf8)!
        let decodedCustom = try JSONDecoder().decode(RideSettings.self, from: legacyCustomJSON)
        #expect(abs(decodedCustom.rollingResistanceCoefficient - 0.0052) < 1e-6)
        #expect(abs(decodedCustom.dragAreaCdA - 0.29) < 1e-6)

        // 3. 已升级至 v2 后若显式指定 0.0040 / 0.32，不得再次被覆盖
        let explicitV2JSON = """
        {
            "bikeType": "road",
            "rollingResistanceCoefficient": 0.0040,
            "dragAreaCdA": 0.32,
            "physicsCalibrationVersion": 2
        }
        """.data(using: .utf8)!
        let decodedExplicitV2 = try JSONDecoder().decode(RideSettings.self, from: explicitV2JSON)
        #expect(abs(decodedExplicitV2.rollingResistanceCoefficient - 0.0040) < 1e-6)
        #expect(abs(decodedExplicitV2.dragAreaCdA - 0.32) < 1e-6)

        // 4. RideSettingsStore 从旧版 UserDefaults 加载后立即将迁移后的 v2 参数回写持久化
        let suiteName = "com.aaron.VeloPro.tests.physicsMigration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let oldRoadJSON = """
        {
            "riderWeightKg": 78.0,
            "bikeWeightKg": 9.0,
            "bikeType": "road",
            "rollingResistanceCoefficient": 0.004,
            "dragAreaCdA": 0.32
        }
        """.data(using: .utf8)!
        defaults.set(oldRoadJSON, forKey: RideSettings.userDefaultsKey)

        let store = RideSettingsStore(userDefaults: defaults)
        #expect(abs(store.settings.rollingResistanceCoefficient - BikeType.road.defaultRollingResistance) < 1e-6)
        #expect(abs(store.settings.dragAreaCdA - BikeType.road.defaultDragArea) < 1e-6)

        let persistedData = try #require(defaults.data(forKey: RideSettings.userDefaultsKey))
        let persistedJSON = try #require(try JSONSerialization.jsonObject(with: persistedData) as? [String: Any])
        #expect((persistedJSON["physicsCalibrationVersion"] as? Int) == RideSettings.currentPhysicsCalibrationVersion)
        #expect(abs(((persistedJSON["rollingResistanceCoefficient"] as? Double) ?? 0) - BikeType.road.defaultRollingResistance) < 1e-6)
        #expect(abs(((persistedJSON["dragAreaCdA"] as? Double) ?? 0) - BikeType.road.defaultDragArea) < 1e-6)
    }

    @Test("PeakPowerTracker 3 秒持续峰值与 3 点中值彻底滤除单点 600 W 毛刺，并严格满足 avgPower <= NP <= maxPower")
    func peakPowerTrackerAndMedianFilterEliminate600WSpikeAndEnforceInvariants() {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        // 1. 1 Hz 序列：稳态 180 W 中混入单点 600 W 假毛刺，随后持续 4 秒 320 W 真实冲刺
        var powers: [Double] = Array(repeating: 180.0, count: 40)
        powers[10] = 600.0
        for idx in 25...28 {
            powers[idx] = 320.0
        }
        let timestamps = powers.indices.map { baseDate.addingTimeInterval(Double($0)) }

        // 3 点中值彻底移除单点 600 W，同时 100% 保留 4 秒 320 W 真实冲刺
        let despiked = PeakPowerTracker.despikePowerSeries(powers, timestamps: timestamps)
        #expect(despiked[10] == 180.0)
        #expect(despiked[25] == 320.0 && despiked[28] == 320.0)

        let sustainedPeak = PeakPowerTracker.computeSustainedPeak(powers: despiked, timestamps: timestamps)
        #expect(abs(sustainedPeak - 320.0) < 1e-6)

        // 即使直接喂给 PeakPowerTracker 未中值化的单点 600 W，3 秒均值窗口也能将其压低至远低于 600 W
        var rawTracker = PeakPowerTracker(windowDuration: 3.0)
        for sec in 0..<6 {
            let p = (sec == 3) ? 600.0 : 180.0
            rawTracker.record(power: p, at: Double(sec))
        }
        #expect(rawTracker.peakPower < 330.0)

        // 2. 稀疏 5 秒轨迹单点 600 W 毛刺滤除与数学不变量检验
        let sparsePowers = [150.0, 160.0, 170.0, 600.0, 165.0, 155.0, 160.0]
        let sparseTimes = sparsePowers.indices.map { baseDate.addingTimeInterval(Double($0 * 5)) }
        let sparseDespiked = PeakPowerTracker.despikePowerSeries(sparsePowers, timestamps: sparseTimes)
        #expect(sparseDespiked[3] == 170.0)
        let sparsePeak = PeakPowerTracker.computeSustainedPeak(powers: sparseDespiked, timestamps: sparseTimes)
        #expect(sparsePeak <= 170.0)

        let avg = sparseDespiked.reduce(0, +) / Double(sparseDespiked.count)
        let rawNP = NormalizedPowerCalculator.calculate(from: sparseDespiked) ?? avg
        let enforced = PeakPowerTracker.enforceInvariants(
            averagePower: avg,
            normalizedPower: rawNP,
            maxPower: sparsePeak
        )
        #expect((enforced.averagePower ?? 0) <= (enforced.normalizedPower ?? 0) + 1e-6)
        #expect((enforced.normalizedPower ?? 0) <= (enforced.maxPower ?? 0) + 1e-6)

        // 3. 强制不变量在极端输入（NP > maxPower 或 avg > NP）下仍保持严格有序
        let clamped = PeakPowerTracker.enforceInvariants(
            averagePower: 185.0,
            normalizedPower: 240.0,
            maxPower: 210.0
        )
        #expect(clamped.averagePower == 185.0)
        #expect(clamped.normalizedPower == 210.0)
        #expect(clamped.maxPower == 210.0)

        // 4. 实时 PowerCalorieEstimator 单秒极端尖峰（rawPower = 1500 W）不锁定 maxPower，3 秒持续峰值显著低于单秒峰值且 >= averagePower
        var estimator = PowerCalorieEstimator(settings: .default)
        var peakSingleSampleCurrentPower: Double = 0
        for sec in 0..<10 {
            let speed = (sec == 5) ? 12.0 : 6.0
            let grade = (sec == 5) ? 10.0 : 0.0
            let snap = estimator.updateRiding(speedMetersPerSecond: speed, gradePercent: grade, altitudeMeters: 10.0, dt: 1.0)
            peakSingleSampleCurrentPower = max(peakSingleSampleCurrentPower, snap.currentPower)
        }
        #expect(estimator.maxPower >= estimator.averagePower)
        #expect(estimator.maxPower < peakSingleSampleCurrentPower - 50.0)
        #expect(estimator.maxPower < 420.0)
    }

    @Test("长暂停或大时间间隔恢复首拍重置加速度惯性，不产生虚假加速动能功率脉冲")
    func suppressesKineticAccelerationSpikeAfterPauseOrLargeGap() {
        let settings = RideSettings(riderWeightKg: 70.0, bikeWeightKg: 9.0, bikeType: .road)
        let config = PowerCalorieConfiguration(settings: settings)
        let expectedSteadyAt8 = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 8.0,
            gradePercent: 0.0,
            altitudeMeters: 10.0,
            configuration: config
        )

        // 1. 显式 pause -> resume 后从 8 m/s 恢复首拍：无加速度动能脉冲
        var pausedEstimator = PowerCalorieEstimator(configuration: config)
        _ = pausedEstimator.updateRiding(speedMetersPerSecond: 1.0, gradePercent: 0.0, altitudeMeters: 10.0, dt: 1.0)
        _ = pausedEstimator.pause()
        _ = pausedEstimator.resume()
        let afterResume = pausedEstimator.updateRiding(
            speedMetersPerSecond: 8.0,
            gradePercent: 0.0,
            altitudeMeters: 10.0,
            dt: 1.0
        )
        #expect(abs(afterResume.rawPower - expectedSteadyAt8) < 0.05)

        // 2. 大时间间隔（dt = 30s > 10s）后从低速跃升至 8 m/s：自动重置加速度历史，无虚假动能脉冲
        var gapEstimator = PowerCalorieEstimator(configuration: config)
        _ = gapEstimator.updateRiding(speedMetersPerSecond: 1.0, gradePercent: 0.0, altitudeMeters: 10.0, dt: 1.0)
        let afterGap = gapEstimator.updateRiding(
            speedMetersPerSecond: 8.0,
            gradePercent: 0.0,
            altitudeMeters: 10.0,
            dt: 30.0
        )
        #expect(abs(afterGap.rawPower - expectedSteadyAt8) < 0.05)
    }

    @Test("高速滑行下 cadence == nil 维持 Martin 物理功率，cadence == 0 机械功率精准归零且兜底千卡不增长")
    func cadenceZeroGatesPowerAndFallbackCaloriesWhileNilPreservesMartinModel() throws {
        let settings = RideSettings(riderWeightKg: 70.0, bikeWeightKg: 9.0, bikeType: .road)
        let config = PowerCalorieConfiguration(settings: settings)
        let expectedAt10 = PowerCalorieEstimator.instantaneousPower(
            speedMetersPerSecond: 10.0,
            gradePercent: 0.0,
            altitudeMeters: 10.0,
            configuration: config
        )
        #expect(expectedAt10 > 200.0)

        // 1. cadence == nil（无踏频器）：100% 保持 Martin (1998) 物理功率估算与千卡积分
        var nilCadenceEstimator = PowerCalorieEstimator(configuration: config)
        var nilSamples: [Double] = []
        for _ in 0..<15 {
            let snap = nilCadenceEstimator.updateRiding(
                speedMetersPerSecond: 10.0,
                gradePercent: 0.0,
                altitudeMeters: 10.0,
                cadence: nil,
                dt: 1.0
            )
            nilSamples.append(snap.currentPower)
        }
        let nilFinal = nilCadenceEstimator.snapshot()
        let nilNP = try #require(NormalizedPowerCalculator.calculate(from: nilSamples))
        let nilEnforced = PeakPowerTracker.enforceInvariants(
            averagePower: nilFinal.averagePower,
            normalizedPower: nilNP,
            maxPower: nilFinal.maxPower
        )
        #expect(abs(nilFinal.rawPower - expectedAt10) < 0.05)
        #expect(abs(nilFinal.currentPower - expectedAt10) < 0.5)
        #expect(nilFinal.powerEstimatedCalories > 3.0)
        #expect(nilFinal.activeCalories == nilFinal.powerEstimatedCalories)
        #expect((nilEnforced.averagePower ?? -1) <= (nilEnforced.normalizedPower ?? -1) + 1e-6)
        #expect((nilEnforced.normalizedPower ?? -1) <= (nilEnforced.maxPower ?? -1) + 1e-6)

        // 2. 全程 cadence == 0（踏频器在线且确认停脚滑行）：10 m/s 高速下功率与兜底千卡严格为 0
        var zeroCadenceEstimator = PowerCalorieEstimator(configuration: config)
        var zeroSamples: [Double] = []
        for _ in 0..<15 {
            let snap = zeroCadenceEstimator.updateRiding(
                speedMetersPerSecond: 10.0,
                gradePercent: 0.0,
                altitudeMeters: 10.0,
                cadence: 0,
                dt: 1.0
            )
            #expect(snap.rawPower == 0)
            #expect(snap.currentPower == 0)
            #expect(snap.powerEstimatedCalories == 0)
            #expect(snap.activeCalories == 0)
            zeroSamples.append(snap.currentPower)
        }
        let zeroFinal = zeroCadenceEstimator.snapshot()
        let zeroNP = try #require(NormalizedPowerCalculator.calculate(from: zeroSamples))
        let zeroEnforced = PeakPowerTracker.enforceInvariants(
            averagePower: zeroFinal.averagePower,
            normalizedPower: zeroNP,
            maxPower: zeroFinal.maxPower
        )
        #expect(zeroFinal.averagePower == 0)
        #expect(zeroFinal.maxPower == 0)
        #expect(zeroNP == 0)
        #expect((zeroEnforced.averagePower ?? -1) <= (zeroEnforced.normalizedPower ?? -1) + 1e-6)
        #expect((zeroEnforced.normalizedPower ?? -1) <= (zeroEnforced.maxPower ?? -1) + 1e-6)

        // 3. 踩踏后切入 0 RPM 高速滑行：原始功率归零、3s EMA 自然衰减至 0、兜底千卡不增长、峰值不被拉高且满足 avg <= NP <= max
        var mixedEstimator = PowerCalorieEstimator(configuration: config)
        var mixedTrackPoints: [TrackPoint] = []
        let baseDate = Date(timeIntervalSince1970: 1_761_200_000)

        for sec in 0..<15 {
            let snap = mixedEstimator.updateRiding(
                speedMetersPerSecond: 10.0,
                gradePercent: 0.0,
                altitudeMeters: 10.0,
                cadence: 88,
                dt: 1.0
            )
            mixedTrackPoints.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.23 + Double(sec) * 0.0001,
                    longitude: 121.47,
                    altitude: 10.0,
                    horizontalAccuracy: 4.0,
                    speed: 10.0,
                    estimatedPower: snap.currentPower,
                    distanceFromStart: Double(sec) * 10.0,
                    cadence: 88
                )
            )
        }
        let beforeCoast = mixedEstimator.snapshot()
        #expect(beforeCoast.currentPower > 200.0)
        #expect(beforeCoast.activeCalories > 0)

        var previousSmoothedPower = beforeCoast.currentPower
        for sec in 15..<35 {
            let snap = mixedEstimator.updateRiding(
                speedMetersPerSecond: 10.0,
                gradePercent: 0.0,
                altitudeMeters: 10.0,
                cadence: 0,
                dt: 1.0
            )
            #expect(snap.rawPower == 0)
            #expect(snap.currentPower <= previousSmoothedPower + 1e-9)
            #expect(snap.powerEstimatedCalories == beforeCoast.powerEstimatedCalories)
            #expect(snap.activeCalories == beforeCoast.activeCalories)
            #expect(snap.maxPower == beforeCoast.maxPower)
            previousSmoothedPower = snap.currentPower

            mixedTrackPoints.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.23 + Double(sec) * 0.0001,
                    longitude: 121.47,
                    altitude: 10.0,
                    horizontalAccuracy: 4.0,
                    speed: 10.0,
                    estimatedPower: snap.currentPower,
                    distanceFromStart: Double(sec) * 10.0,
                    cadence: 0
                )
            )
        }

        let afterCoast = mixedEstimator.snapshot()
        #expect(afterCoast.currentPower < 1.0)
        #expect(afterCoast.averagePower < beforeCoast.averagePower)
        let mixedNP = try #require(NormalizedPowerCalculator.calculate(from: mixedTrackPoints))
        let mixedEnforced = PeakPowerTracker.enforceInvariants(
            averagePower: afterCoast.averagePower,
            normalizedPower: mixedNP,
            maxPower: afterCoast.maxPower
        )
        let enforcedAvg = try #require(mixedEnforced.averagePower)
        let enforcedNP = try #require(mixedEnforced.normalizedPower)
        let enforcedMax = try #require(mixedEnforced.maxPower)
        #expect(enforcedAvg <= enforcedNP + 1e-6)
        #expect(enforcedNP <= enforcedMax + 1e-6)
    }

    @Test("极端场景（整场 60 秒中仅 2 秒踩踏、其余 58 秒全 0 RPM 滑行）仍严格满足 avgPower <= normalizedPower <= maxPower")
    func extremeMostlyCoastingStillMaintainsPowerInvariants() throws {
        let config = PowerCalorieConfiguration(
            totalMassKg: 78.0,
            rollingResistanceCoefficient: 0.006,
            dragAreaCdA: 0.42
        )
        var estimator = PowerCalorieEstimator(configuration: config)
        var trackPoints: [TrackPoint] = []
        let baseDate = Date(timeIntervalSince1970: 1_761_300_000)

        for sec in 0..<60 {
            let cadence = sec < 2 ? 90 : 0
            let snap = estimator.updateRiding(
                speedMetersPerSecond: 10.0,
                gradePercent: 0.0,
                altitudeMeters: 10.0,
                cadence: cadence,
                dt: 1.0
            )
            trackPoints.append(
                TrackPoint(
                    timestamp: baseDate.addingTimeInterval(Double(sec)),
                    latitude: 31.23 + Double(sec) * 0.0001,
                    longitude: 121.47,
                    altitude: 10.0,
                    horizontalAccuracy: 4.0,
                    speed: 10.0,
                    estimatedPower: cadence == 0 ? 0 : snap.currentPower,
                    distanceFromStart: Double(sec) * 10.0,
                    cadence: cadence
                )
            )
        }

        let finalSnap = estimator.snapshot()
        let rawNP = try #require(NormalizedPowerCalculator.calculate(from: trackPoints))
        let enforced = PeakPowerTracker.enforceInvariants(
            averagePower: finalSnap.averagePower,
            normalizedPower: rawNP,
            maxPower: finalSnap.maxPower
        )

        let avgP = try #require(enforced.averagePower)
        let np = try #require(enforced.normalizedPower)
        let maxP = try #require(enforced.maxPower)
        #expect(avgP > 0)
        #expect(avgP <= np + 1e-6)
        #expect(np <= maxP + 1e-6)
    }
}

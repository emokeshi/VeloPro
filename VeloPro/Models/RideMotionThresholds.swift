//
//  RideMotionThresholds.swift
//  VeloPro
//
//  全项目统一的运动/静止判定阈值中心（显式 `nonisolated Sendable`）：
//  严格区分两类物理语境，杜绝跨模块各自硬编码导致分段、裁剪、导入与实时状态口径漂移：
//  1. 实时防漂移与自动暂停滞回（Live）：用于实时里程冻结、功率防稀释与红灯自动启停滞回；
//  2. 离线移动时间与停顿判定（Offline）：用于每公里分段、路线裁剪重算、HealthKit 外部导入与异常修复诊断。
//

import Foundation

/// 跨模块统一的骑行静止/移动与暂停间隙判定阈值配置。
nonisolated enum RideMotionThresholds: Sendable {
    // MARK: - 1. 实时防漂移 / 功率防稀释 / 自动暂停滞回（Live）

    /// 实时防漂移静止速度门槛（0.5 m/s ≈ 1.8 km/h）：
    /// - `LocationTelemetryProcessor` 低于此阈值时冻结实时里程累加，屏蔽等红灯期间 GPS 漂移偷加幽灵里程；
    /// - `PowerCalorieEstimator` 低于此阈值时处于红灯停车防抖期，不计入实时平均功率分母。
    static let liveStationarySpeedMetersPerSecond: Double = 0.5

    /// 实时静止态平滑速度归零截断阈值（0.5 m/s ≈ 1.8 km/h）：
    /// 与 `liveStationarySpeedMetersPerSecond` 对齐，判定静止冻结后 UI 显示速度干净归零为 `0.0`，杜绝 `0.8–1.4 km/h` 拖尾抖动。
    static let liveStationaryZeroSnapMetersPerSecond: Double = 0.5

    // MARK: - 1B. 自动启停非对称施密特滞回与短停语音防抖（Auto-Pause）

    /// 自动暂停默认速度阈值（3.2 km/h ≈ 0.889 m/s），缩短红灯刹停确认滞后且不误停慢速爬坡。
    static let autoPauseSpeedThresholdKmh: Double = 3.2
    /// 已连接踏频传感器且上报 `0 RPM`（停脚滑行/刹停）时的加速自动暂停速度阈值（3.5 km/h ≈ 0.972 m/s）。
    static let autoPauseZeroCadenceSpeedThresholdKmh: Double = 3.5
    /// 自动暂停连续低速防抖确认时长（3.0 秒）。
    static let autoPauseDelaySeconds: TimeInterval = 3.0

    /// 纯 GPS 自动恢复默认速度阈值（7.8 km/h ≈ 2.167 m/s，显著高于 4.0–5.5 km/h 步行速度，彻底杜绝下车走路误启动）。
    static let autoResumeSpeedThresholdKmh: Double = 7.8
    /// 纯 GPS 自动恢复离开停车锚点的最小净位移（18.0 米，过滤室内/咖啡馆 GPS 漂移与小范围步行折返）。
    static let autoResumeDistanceMeters: Double = 18.0
    /// 已连接踏频传感器且持续上报 `0 RPM`（推车步行 / 零踩踏下坡滑行）时的严格 GPS 自动恢复速度阈值（9.5 km/h ≈ 2.639 m/s）。
    static let autoResumeZeroCadenceSpeedThresholdKmh: Double = 9.5
    /// 已连接踏频传感器且持续上报 `0 RPM` 时的严格离开停车锚点净位移（20.0 米）。
    static let autoResumeZeroCadenceDistanceMeters: Double = 20.0
    /// GPS 自动恢复所需的连续达标时长（2.0 秒）。
    static let autoResumeDelaySeconds: TimeInterval = 2.0
    /// GPS 自动恢复所需的连续有效达标定位点数（至少 2 个独立有效定位点，屏蔽单点跳变）。
    static let autoResumeConfirmationCount: Int = 2

    /// BLE 踏频辅助快速唤醒所需的连续有效踩踏确认时长（1.5 秒，过滤单次无意碰曲柄）。
    static let autoResumeCadenceDelaySeconds: TimeInterval = 1.5
    /// BLE 踏频辅助快速唤醒所需的连续有效踩踏采样数（至少 2 次）。
    static let autoResumeCadenceConfirmationCount: Int = 2

    /// 红灯短停语音防抖延迟（20.0 秒）：持续 `.autoPaused` 满 20 秒才播报自动暂停；恢复播报仅在暂停已播报时对称触发。
    static let autoPauseVoiceCueDelaySeconds: TimeInterval = 20.0

    /// 旧版自动启停内置默认元组（用于无感迁移历史 `UserDefaults` 配置，绝不覆盖显式自定义值）。
    static let legacyAutoPauseSpeedThresholdKmh: Double = 3.0
    static let legacyAutoResumeSpeedThresholdKmh: Double = 5.0
    static let legacyAutoResumeDistanceMeters: Double = 12.0

    // MARK: - 2. 离线移动时间与停顿判定（Offline / Post-processing）

    /// 离线移动速度门槛（0.7 m/s ≈ 2.5 km/h）：
    /// 统一用于每公里分段（`RideSplitCalculator`）、路线裁剪重算（`RideCropProcessor` / `RideCropView`）、
    /// Apple 健康外部导入（`HealthKitWorkoutImportConverter`）与导入异常自检（`HealthKitRideImportService`）。
    /// 高于实时 0.5 m/s 门槛以在离线后处理中干净剔除红灯起步推车与低速滑停段。
    static let offlineMovingSpeedMetersPerSecond: Double = 0.7

    /// 离线相邻轨迹点暂停/停顿间隙阈值（10.0 秒）：
    /// 常规连续轨迹相邻采样间隔超过此值即视为暂停断档，不计入离线移动时长与连续平滑。
    static let offlinePauseGapSeconds: TimeInterval = 10.0

    /// 离线单步有效位移下限（0.2 米），用于裁剪重算时过滤原地重复点微抖。
    static let offlineMinimumMovementDistanceMeters: Double = 0.2
}

/// 双端（iOS 与 FastAPI 后端）100% 对齐的生理、速度、功率与断档间隙唯一数值边界中心（SSOT）。
/// 严禁在业务模块各自散落硬编码心率区间、速度上限、功率上限或断档阈值。
nonisolated enum PhysiologyBounds: Sendable {
    // MARK: - 身体与车辆物理边界

    /// 骑行者有效体重闭区间（`30.0...200.0 kg`）。
    static let validRiderWeightKgRange: ClosedRange<Double> = 30.0...200.0
    /// 整车有效重量闭区间（`3.0...50.0 kg`）。
    static let validBikeWeightKgRange: ClosedRange<Double> = 3.0...50.0

    // MARK: - 心率采样与基线护栏

    /// 有效心率采样闭区间（`30...240 bpm`），双端统一替代散落的 `25...250` / `40...215`。
    static let validHeartRateSampleRange: ClosedRange<Int> = 30...240
    static let validHeartRateSampleDoubleRange: ClosedRange<Double> = 30.0...240.0

    /// 骑行活跃态最低合理心率门槛（`40 bpm`，用于稳态最低活跃心率反证静息心率上限）。
    static let minValidActiveHeartRate: Int = 40

    /// 最大心率允许设置区间（`100...230 bpm`）。
    static let validMaxHeartRateRange: ClosedRange<Int> = 100...230
    static let defaultMaxHeartRate: Int = 190

    /// 静息心率生理护栏区间（`38...85 bpm`），默认 `60 bpm`，越界统一回退 `65 bpm`。
    static let validRestingHeartRateRange: ClosedRange<Int> = 38...85
    static let defaultRestingHeartRate: Int = 60
    static let fallbackRestingHeartRate: Int = 65

    /// 最小心率储备间距（`maxHeartRate - restingHeartRate >= 15 bpm`）。
    static let minHeartRateReserveSpread: Int = 15

    /// Karvonen 储备心率法（HRR）Z2~Z5 起始百分比（60% / 70% / 80% / 90%），双端与地图色阶唯一基准。
    static let karvonenZoneHRRFractions: (z2: Double, z3: Double, z4: Double, z5: Double) = (
        z2: 0.60,
        z3: 0.70,
        z4: 0.80,
        z5: 0.90
    )

    /// Apple 健康官方 1 分钟恢复心率回落有效范围（非负 `0...180 bpm`）。
    static let validRecoveryDropRange: ClosedRange<Int> = 0...180

    /// 有符号 1 分钟恢复心率变化有效范围（`-180...180 bpm`，诚实容纳停骑后心率反升的负值并对齐后端 AI 指纹）。
    static let validSignedRecoveryDropRange: ClosedRange<Int> = -180...180

    // MARK: - 速度、功率与踏频物理边界

    /// 有效骑行速度物理上限（`35.0 m/s = 126.0 km/h`）。
    static let maxValidSpeedMetersPerSecond: Double = 35.0

    /// 合法机械/估算功率上限（`2000.0 W`）。
    static let maxValidPowerWatts: Double = 2000.0

    /// 合法踏频上限（`220 RPM`，允许 `0` 表示滑行）。
    static let maxValidCadenceRPM: Int = 220

    /// 有效踩踏启动/恢复及陡坡防误停门槛（`25 RPM`，统一用于起步破冰加速、慢速陡坡防误停与踏频快速唤醒）。
    static let activePedalingCadenceThresholdRPM: Int = 25

    // MARK: - 明确命名的断档间隙常量

    /// 心率实时断流判定超时（`15.0 秒`）。
    static let liveHeartRateSignalTimeoutSeconds: TimeInterval = 15.0
    /// 离线心率分析/补捞/裁剪断流判定超时（`45.0 秒`）。
    static let offlineHeartRateSignalTimeoutSeconds: TimeInterval = 45.0
    /// 离线心率区间累计最大连续跨度（`120.0 秒`）。
    static let offlineHeartRateMaxAccumulationGapSeconds: TimeInterval = 120.0
    /// 离线速度/功率去毛刺与 3 秒持续峰值断档间隙（`15.0 秒`）。
    static let offlineSeriesDespikeGapSeconds: TimeInterval = 15.0
    /// 离线机械功与功率积分最大断档间隙（`60.0 秒`）。
    static let offlinePowerIntegrationMaxGapSeconds: TimeInterval = 60.0
    /// 外部稀疏心率导入最大桥接插值跨度（`360.0 秒`）。
    static let importedHeartRateMaxBridgeGapSeconds: TimeInterval = 360.0
    /// 离线心率基线校准相邻样本最大连续跨度（`45.0 秒`）。
    static let baselineCalibrationMaxGapSeconds: TimeInterval = 45.0
    /// HealthKit 心率补捞查询与匹配边界宽容窗口（`±30.0 秒`）。
    static let healthKitHeartRateBackfillEdgePaddingSeconds: TimeInterval = 30.0

    // MARK: - 双端同口径校验与夹逼辅助

    static func isValidHeartRateSample(_ bpm: Int) -> Bool {
        validHeartRateSampleRange.contains(bpm)
    }

    static func isValidHeartRateSample(_ bpm: Double) -> Bool {
        bpm.isFinite && validHeartRateSampleDoubleRange.contains(bpm)
    }

    static func isValidCadenceRPM(_ rpm: Int, allowZero: Bool = false) -> Bool {
        allowZero ? (0...maxValidCadenceRPM).contains(rpm) : (1...maxValidCadenceRPM).contains(rpm)
    }

    static func isValidSpeedMetersPerSecond(_ speed: Double) -> Bool {
        speed.isFinite && speed >= 0 && speed <= maxValidSpeedMetersPerSecond
    }

    static func isValidPowerWatts(_ watts: Double) -> Bool {
        watts.isFinite && watts >= 0 && watts <= maxValidPowerWatts
    }

    /// 清洗静息心率：落入 `38...85 bpm` 原样保留，越界统一回退 `65 bpm`。
    static func sanitizeRestingHeartRate(_ rawRestingHeartRate: Int) -> Int {
        validRestingHeartRateRange.contains(rawRestingHeartRate)
            ? rawRestingHeartRate
            : fallbackRestingHeartRate
    }

    /// 双端同口径的最大/静息心率合法化（保证 `max ∈ 100...230`、`rest ∈ 38...85` 且 `max - rest >= 15`）。
    static func canonicalHeartRateBounds(
        maxHeartRate rawMax: Int,
        restingHeartRate rawRest: Int
    ) -> (maxHeartRate: Int, restingHeartRate: Int) {
        let cleanMax = validMaxHeartRateRange.contains(rawMax) ? rawMax : defaultMaxHeartRate
        var cleanRest = sanitizeRestingHeartRate(rawRest)
        if cleanRest > cleanMax - minHeartRateReserveSpread {
            cleanRest = max(
                validRestingHeartRateRange.lowerBound,
                min(fallbackRestingHeartRate, cleanMax - minHeartRateReserveSpread)
            )
        }
        return (cleanMax, cleanRest)
    }
}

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

    /// 自动暂停默认触发速度（3.0 km/h ≈ 0.833 m/s），与恢复速度构成滞回防抖区间。
    static let defaultAutoPauseSpeedKmh: Double = 3.0

    /// 自动恢复默认触发速度（5.0 km/h ≈ 1.389 m/s），高于暂停阈值避免低速抖动频繁切换。
    static let defaultAutoResumeSpeedKmh: Double = 5.0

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

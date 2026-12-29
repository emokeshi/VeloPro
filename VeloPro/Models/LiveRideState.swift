//
//  LiveRideState.swift
//  VeloPro
//

import CoreLocation
import Foundation
import Observation
import SwiftData

/// 实时骑行状态机枚举。
nonisolated enum RideState: String, Codable, Sendable, Equatable {
    case idle
    case riding
    case autoPaused
    case manualPaused
    case finished

    var displayName: String {
        switch self {
        case .idle: "待命"
        case .riding: "骑行中"
        case .autoPaused: "自动暂停"
        case .manualPaused: "已暂停"
        case .finished: "已结束"
        }
    }

    /// 是否处于进行中的骑行会话（含自动/手动暂停）。
    var isActiveSession: Bool {
        switch self {
        case .riding, .autoPaused, .manualPaused:
            true
        case .idle, .finished:
            false
        }
    }

    /// 是否应禁用系统自动息屏（仅活跃骑行会话态常亮，待命与结束结算态均恢复自动息屏）。
    var shouldDisableIdleTimer: Bool {
        isActiveSession
    }
}

/// 骑行主界面屏幕常亮生命周期判定纯逻辑（便于单元测试覆盖）。
nonisolated enum RideIdleTimerPolicy: Sendable {
    /// 根据当前骑行状态判定是否应保持屏幕常亮。
    static func shouldDisableIdleTimer(for state: RideState) -> Bool {
        state.shouldDisableIdleTimer
    }

    /// 视图消失时是否应明确恢复自动息屏（仅非活跃态恢复，避免骑行中切换 Tab 被意外息屏）。
    static func shouldResetIdleTimerOnDisappear(for state: RideState) -> Bool {
        !state.shouldDisableIdleTimer
    }
}

/// 实时码表界面可观察状态模型（主线程隔离）。
@Observable
final class LiveRideState {
    var state: RideState = .idle
    var rideID: UUID = UUID()
    var startDate: Date?
    var elapsedTime: TimeInterval = 0
    var movingTime: TimeInterval = 0
    var totalDistance: Double = 0

    var currentSpeed: Double = 0
    var averageMovingSpeed: Double = 0
    var maxSpeed: Double = 0

    var currentAltitude: Double = 0
    var totalElevationGain: Double = 0
    var totalElevationLoss: Double = 0
    var currentGrade: Double = 0

    var currentHeartRate: Int?
    var averageHeartRate: Int?
    var maxHeartRate: Int?
    var heartRateSignalStatus: HeartRateSignalStatus = .noSignal
    var heartRateSessionStatus: HeartRateSessionStatus = .idle

    var currentPower: Double = 0
    var averagePower: Double = 0
    var maxPower: Double = 0

    var currentCadence: Int?
    var averageCadence: Int?
    var maxCadence: Int?
    var cadenceConnectionState: CadenceSensorConnectionState = .disconnected
    var cadenceBatteryLevel: Int?

    var di2ConnectionState: Di2ConnectionState = .disconnected
    var di2BatteryLevel: Int?
    var di2SecondaryBatteryLevels: [Int] = []
    var currentDi2Gear: Di2GearState?

    var activeCalories: Double = 0
    var gpsHorizontalAccuracy: Double?
    /// 骑行活跃期（含自动暂停 / 手动暂停）仅用于地图蓝点与相机跟随的最新实时 WGS-84 坐标，不写入停顿轨迹线。
    var currentLiveCoordinate: GeoCoordinate?
    var trackPoints: [TrackPoint] = []

    /// 重置为初始待命状态，准备下一次骑行。
    func reset() {
        state = .idle
        rideID = UUID()
        startDate = nil
        elapsedTime = 0
        movingTime = 0
        totalDistance = 0
        currentSpeed = 0
        averageMovingSpeed = 0
        maxSpeed = 0
        currentAltitude = 0
        totalElevationGain = 0
        totalElevationLoss = 0
        currentGrade = 0
        currentHeartRate = nil
        averageHeartRate = nil
        maxHeartRate = nil
        heartRateSignalStatus = .noSignal
        heartRateSessionStatus = .idle
        currentPower = 0
        averagePower = 0
        maxPower = 0
        currentCadence = nil
        averageCadence = nil
        maxCadence = nil
        cadenceConnectionState = .disconnected
        cadenceBatteryLevel = nil
        di2ConnectionState = .disconnected
        di2BatteryLevel = nil
        di2SecondaryBatteryLevels = []
        currentDi2Gear = nil
        activeCalories = 0
        gpsHorizontalAccuracy = nil
        currentLiveCoordinate = nil
        trackPoints = []
    }
}

// MARK: - 云端同步传输对象（DTO）

/// 用于未来异步上传至个人服务器的完整骑行载荷，以 `id` 作为幂等键。
nonisolated struct RideUploadPayload: Codable, Sendable, Equatable {
    let id: UUID
    let title: String
    let startDate: Date
    let endDate: Date
    let totalDistance: Double
    let movingTime: TimeInterval
    let elapsedTime: TimeInterval
    let totalElevationGain: Double
    let totalElevationLoss: Double
    let averageMovingSpeed: Double
    let maxSpeed: Double
    let averageHeartRate: Int?
    let maxHeartRate: Int?
    let averagePower: Double?
    let maxPower: Double?
    let normalizedPowerWatts: Double?
    let activeCalories: Double
    let heartRateZoneSeconds: [String: TimeInterval]
    let healthKitWorkoutUUID: UUID?
    let updatedAt: Date
    let trackPoints: [TrackPoint]
    let locationName: String?
    let averageCadence: Int?
    let maxCadence: Int?
    let importAlgorithmVersion: Int?

    init(
        id: UUID,
        title: String,
        startDate: Date,
        endDate: Date,
        totalDistance: Double,
        movingTime: TimeInterval,
        elapsedTime: TimeInterval,
        totalElevationGain: Double,
        totalElevationLoss: Double,
        averageMovingSpeed: Double,
        maxSpeed: Double,
        averageHeartRate: Int?,
        maxHeartRate: Int?,
        averagePower: Double?,
        maxPower: Double?,
        normalizedPowerWatts: Double? = nil,
        activeCalories: Double,
        heartRateZoneSeconds: [String: TimeInterval],
        healthKitWorkoutUUID: UUID? = nil,
        updatedAt: Date,
        trackPoints: [TrackPoint],
        locationName: String? = nil,
        averageCadence: Int? = nil,
        maxCadence: Int? = nil,
        importAlgorithmVersion: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.totalDistance = totalDistance
        self.movingTime = movingTime
        self.elapsedTime = elapsedTime
        self.totalElevationGain = totalElevationGain
        self.totalElevationLoss = totalElevationLoss
        self.averageMovingSpeed = averageMovingSpeed
        self.maxSpeed = maxSpeed
        self.averageHeartRate = averageHeartRate
        self.maxHeartRate = maxHeartRate
        self.averagePower = averagePower
        self.maxPower = maxPower
        self.normalizedPowerWatts = normalizedPowerWatts
        self.activeCalories = activeCalories
        self.heartRateZoneSeconds = HeartRateZoneCodec.normalize(heartRateZoneSeconds)
        self.healthKitWorkoutUUID = healthKitWorkoutUUID
        self.updatedAt = updatedAt
        self.trackPoints = trackPoints
        self.locationName = locationName
        self.averageCadence = averageCadence
        self.maxCadence = maxCadence
        self.importAlgorithmVersion = importAlgorithmVersion
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, startDate, endDate
        case totalDistance, movingTime, elapsedTime
        case totalElevationGain, totalElevationLoss
        case averageMovingSpeed, maxSpeed
        case averageHeartRate, maxHeartRate
        case averagePower, maxPower, normalizedPowerWatts
        case activeCalories, heartRateZoneSeconds
        case healthKitWorkoutUUID, updatedAt, trackPoints, locationName
        case averageCadence, maxCadence, importAlgorithmVersion
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        startDate = try container.decode(Date.self, forKey: .startDate)
        endDate = try container.decode(Date.self, forKey: .endDate)
        totalDistance = try container.decode(Double.self, forKey: .totalDistance)
        movingTime = try container.decode(TimeInterval.self, forKey: .movingTime)
        elapsedTime = try container.decode(TimeInterval.self, forKey: .elapsedTime)
        totalElevationGain = try container.decode(Double.self, forKey: .totalElevationGain)
        totalElevationLoss = try container.decodeIfPresent(Double.self, forKey: .totalElevationLoss) ?? 0
        averageMovingSpeed = try container.decode(Double.self, forKey: .averageMovingSpeed)
        maxSpeed = try container.decode(Double.self, forKey: .maxSpeed)
        averageHeartRate = try container.decodeIfPresent(Int.self, forKey: .averageHeartRate)
        maxHeartRate = try container.decodeIfPresent(Int.self, forKey: .maxHeartRate)
        averagePower = try container.decodeIfPresent(Double.self, forKey: .averagePower)
        maxPower = try container.decodeIfPresent(Double.self, forKey: .maxPower)
        normalizedPowerWatts = try container.decodeIfPresent(Double.self, forKey: .normalizedPowerWatts)
        activeCalories = try container.decodeIfPresent(Double.self, forKey: .activeCalories) ?? 0
        heartRateZoneSeconds = HeartRateZoneCodec.decode(from: container, forKey: .heartRateZoneSeconds)
        healthKitWorkoutUUID = try container.decodeIfPresent(UUID.self, forKey: .healthKitWorkoutUUID)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        trackPoints = try container.decodeIfPresent([TrackPoint].self, forKey: .trackPoints) ?? []
        locationName = try container.decodeIfPresent(String.self, forKey: .locationName)
        averageCadence = try container.decodeIfPresent(Int.self, forKey: .averageCadence)
        maxCadence = try container.decodeIfPresent(Int.self, forKey: .maxCadence)
        importAlgorithmVersion = try container.decodeIfPresent(Int.self, forKey: .importAlgorithmVersion)
    }
}

// MARK: - 传感器与业务服务协议边界

/// 定位引擎采集的单点遥测样本。
nonisolated struct LocationTelemetrySample: Sendable, Equatable {
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let gpsAltitude: Double
    let horizontalAccuracy: Double
    let verticalAccuracy: Double
    let dopplerSpeed: Double
    let speedAccuracy: Double

    init(
        timestamp: Date,
        latitude: Double,
        longitude: Double,
        gpsAltitude: Double,
        horizontalAccuracy: Double,
        verticalAccuracy: Double = -1,
        dopplerSpeed: Double,
        speedAccuracy: Double = -1
    ) {
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.gpsAltitude = gpsAltitude
        self.horizontalAccuracy = horizontalAccuracy
        self.verticalAccuracy = verticalAccuracy
        self.dopplerSpeed = dopplerSpeed
        self.speedAccuracy = speedAccuracy
    }
}

/// 气压高度计采集的相对高度样本。
nonisolated struct AltimeterSample: Sendable, Equatable {
    let timestamp: Date
    let relativeAltitude: Double
    let pressureKPa: Double
}

/// HealthKit 心率体能会话可观测状态（避免底层会话启动失败或中断被静默吞掉）。
nonisolated enum HeartRateSessionStatus: Sendable, Equatable {
    case idle
    case connecting
    case active
    case unavailable(String)
}

/// HealthKit 原始心率采样点（携带 UUID 与时间戳，供双通道去重与结算前终极补捞使用）。
nonisolated struct HeartRateRawSample: Sendable, Equatable {
    let uuid: UUID
    let timestamp: Date
    let bpm: Double
    let sourceBundleIdentifier: String?

    init(
        uuid: UUID = UUID(),
        timestamp: Date,
        bpm: Double,
        sourceBundleIdentifier: String? = nil
    ) {
        self.uuid = uuid
        self.timestamp = timestamp
        self.bpm = bpm
        self.sourceBundleIdentifier = sourceBundleIdentifier
    }
}

/// HealthKit 室外骑行会话采集的心率与活跃能量样本。
nonisolated struct WorkoutMetricsSample: Sendable, Equatable {
    let timestamp: Date
    let heartRate: Int?
    let activeCalories: Double?
}

/// 统一外接 BLE 传感器底层连接态（收敛踏频与电变至唯一状态枚举）。
nonisolated enum ExternalSensorConnectionState: String, Codable, Sendable, Equatable {
    case disconnected
    case scanning
    case connecting
    case connected
    case wrongModeSpeedOnly
    case bluetoothUnavailable
}

/// 标准 BLE CSC 踏频传感器连接与工作模式状态。
nonisolated enum CadenceSensorConnectionState: String, Codable, Sendable, Equatable {
    case disconnected
    case scanning
    case connecting
    case connected
    case wrongModeSpeedOnly
    case bluetoothUnavailable

    var displayName: String {
        switch self {
        case .disconnected: "未连接"
        case .scanning: "搜索中"
        case .connecting: "连接中"
        case .connected: "已连接"
        case .wrongModeSpeedOnly: "模式不符"
        case .bluetoothUnavailable: "蓝牙关闭"
        }
    }

    var unifiedState: ExternalSensorConnectionState {
        switch self {
        case .disconnected: .disconnected
        case .scanning: .scanning
        case .connecting: .connecting
        case .connected: .connected
        case .wrongModeSpeedOnly: .wrongModeSpeedOnly
        case .bluetoothUnavailable: .bluetoothUnavailable
        }
    }
}

/// BLE 扫描发现的候选 CSC 踏频传感器。
nonisolated struct DiscoveredCadenceSensor: Codable, Sendable, Equatable, Identifiable {
    let peripheralUUID: String
    let name: String
    let rssi: Int

    var id: String { peripheralUUID }

    init(peripheralUUID: String, name: String, rssi: Int) {
        self.peripheralUUID = peripheralUUID
        self.name = name
        self.rssi = rssi
    }
}

/// 踏频传感器实时遥测样本（涵盖当前/均值/峰值踏频、原始曲柄读数、连接态与电量）。
nonisolated struct CadenceTelemetrySample: Sendable, Equatable {
    let timestamp: Date
    let currentCadence: Int?
    let averageCadence: Int?
    let maxCadence: Int?
    let connectionState: CadenceSensorConnectionState
    let batteryLevel: Int?
    /// 原始 0x2A5B 曲柄读数（供 `CyclingSessionManager` 内置 `CadenceMetricsProcessor` 统一驱动滑行归零与统计）。
    let crankMeasurement: BLECSCCrankMeasurement?
    /// 标识蓝牙是否刚经历断线重连（通知上层安全重锚，规避 64 秒回绕假飙升）。
    let didReconnect: Bool
    /// 标识已完成目标 GATT 服务/特征握手校验（用于配对前防误绑验证）。
    let isProtocolVerified: Bool

    init(
        timestamp: Date,
        currentCadence: Int? = nil,
        averageCadence: Int? = nil,
        maxCadence: Int? = nil,
        connectionState: CadenceSensorConnectionState = .connected,
        batteryLevel: Int? = nil,
        crankMeasurement: BLECSCCrankMeasurement? = nil,
        didReconnect: Bool = false,
        isProtocolVerified: Bool = false
    ) {
        self.timestamp = timestamp
        self.currentCadence = currentCadence
        self.averageCadence = averageCadence
        self.maxCadence = maxCadence
        self.connectionState = connectionState
        self.batteryLevel = batteryLevel
        self.crankMeasurement = crankMeasurement
        self.didReconnect = didReconnect
        self.isProtocolVerified = isProtocolVerified
    }
}

/// 标准 BLE CSC（0x1816）踏频传感器服务协议（供第 5B 步 CoreBluetooth 实现与单测替身遵循）。
nonisolated protocol CadenceSensorServiceProtocol: Sendable {
    /// 开始扫描附近广播 CSC 服务的外设，持续输出候选设备列表流。
    func startScanning() async -> AsyncStream<[DiscoveredCadenceSensor]>
    /// 停止蓝牙扫描。
    func stopScanning() async
    /// 首次配对或主动连接指定已绑定踏频传感器，建立实时踏频遥测流。
    func connect(to sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample>
    /// 使用显式会话令牌发起设置页验证连接，便于离页或取消时精准断开自身而不误杀骑行会话或新扫描。
    func connect(
        to sensor: CadenceSensorBinding,
        sessionToken: UUID
    ) async throws -> AsyncStream<CadenceTelemetrySample>
    /// 骑行开始时按已保存外设 UUID 静默回连并按需启动踏频遥测流。
    func startSessionMonitoring(for sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample>
    /// 骑行结束或主动解绑时强制物理断开 BLE 连接，避免后台待机耗电。
    func disconnect() async
    /// 仅断开匹配指定令牌的设置页验证会话（若当前已切入 `.rideSession` 或新扫描则完全静默不干扰）。
    func disconnectSettingsVerification(sessionToken: UUID?) async
    /// 注册电量更新回调（从 Battery Service 0x180F / 0x2A19 读取 0–100 电量时触发）。
    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async
    /// 主动读取一次当前已连接传感器的标准电池电量（未连接或不支持时返回 nil）。
    func readBatteryLevel() async -> Int?
    /// 查询当前踏频传感器连接状态。
    func currentConnectionState() async -> CadenceSensorConnectionState
    /// 暂停恢复或断线重连后通知踏频引擎安全重置曲柄时间锚点（保留整场非零均值与峰值）。
    func resetCadenceAnchor() async
}

nonisolated extension CadenceSensorServiceProtocol {
    func connect(
        to sensor: CadenceSensorBinding,
        sessionToken: UUID
    ) async throws -> AsyncStream<CadenceTelemetrySample> {
        try await connect(to: sensor)
    }

    func disconnectSettingsVerification(sessionToken: UUID?) async {
        await disconnect()
    }
}

/// Shimano Di2 电子变速连接状态。
nonisolated enum Di2ConnectionState: String, Codable, Sendable, Equatable {
    case disconnected
    case scanning
    case connecting
    case connected
    case bluetoothUnavailable

    var displayName: String {
        switch self {
        case .disconnected: "未连接"
        case .scanning: "搜索中"
        case .connecting: "连接中"
        case .connected: "已连接"
        case .bluetoothUnavailable: "蓝牙关闭"
        }
    }

    var unifiedState: ExternalSensorConnectionState {
        switch self {
        case .disconnected: .disconnected
        case .scanning: .scanning
        case .connecting: .connecting
        case .connected: .connected
        case .bluetoothUnavailable: .bluetoothUnavailable
        }
    }
}

/// BLE 扫描发现的候选 Shimano Di2 设备。
nonisolated struct DiscoveredDi2Device: Codable, Sendable, Equatable, Identifiable {
    let peripheralUUID: String
    let name: String
    let rssi: Int

    var id: String { peripheralUUID }

    init(peripheralUUID: String, name: String, rssi: Int) {
        self.peripheralUUID = peripheralUUID
        self.name = name
        self.rssi = rssi
    }
}

/// Shimano Di2 D-FLY 按键事件（解析自 `0x2AC2` 特征）。
nonisolated struct Di2ButtonEvent: Sendable, Equatable, Identifiable {
    let id: UUID
    let channel: Di2Channel
    let pressType: Di2PressType
    let timestamp: Date

    init(
        id: UUID = UUID(),
        channel: Di2Channel,
        pressType: Di2PressType,
        timestamp: Date
    ) {
        self.id = id
        self.channel = channel
        self.pressType = pressType
        self.timestamp = timestamp
    }
}

/// Shimano Di2 实时档位状态（解析自 `0x2AC1` 特征）。
nonisolated struct Di2GearState: Codable, Equatable, Sendable {
    /// 前拨当前档位索引（单盘无前拨时为 nil，双盘为 1 = 小盘 / 2 = 大盘）。
    let frontGearIndex: Int?
    /// 后拨当前档位索引（1 = 最轻/最大飞轮，maxRearGears = 最重/最小飞轮 11T）。
    let rearGearIndex: Int
    /// 后飞轮总档位数（例如 12 速为 12）。
    let maxRearGears: Int

    init(
        frontGearIndex: Int? = nil,
        rearGearIndex: Int,
        maxRearGears: Int
    ) {
        self.frontGearIndex = frontGearIndex
        self.rearGearIndex = rearGearIndex
        self.maxRearGears = maxRearGears
    }
}

/// Shimano Di2 实时遥测样本（连接态、主/次级电量、实时档位与 D-FLY 按键事件）。
nonisolated struct Di2TelemetrySample: Sendable, Equatable {
    let timestamp: Date
    let connectionState: Di2ConnectionState
    let batteryLevel: Int?
    /// 次级电池（例如无线手变 CR1632 纽扣电池）电量列表，保留全部发现的次级 `0x180F` 服务读数。
    let secondaryBatteryLevels: [Int]
    let gearState: Di2GearState?
    let buttonEvents: [Di2ButtonEvent]
    let didReconnect: Bool
    /// 标识已完成 Shimano 0x18EF（0x2AC1/0x2AC2）GATT 特征握手校验（用于配对前防误绑验证）。
    let isProtocolVerified: Bool

    init(
        timestamp: Date,
        connectionState: Di2ConnectionState = .connected,
        batteryLevel: Int? = nil,
        secondaryBatteryLevels: [Int] = [],
        gearState: Di2GearState? = nil,
        buttonEvents: [Di2ButtonEvent] = [],
        didReconnect: Bool = false,
        isProtocolVerified: Bool = false
    ) {
        self.timestamp = timestamp
        self.connectionState = connectionState
        self.batteryLevel = batteryLevel
        self.secondaryBatteryLevels = secondaryBatteryLevels
        self.gearState = gearState
        self.buttonEvents = buttonEvents
        self.didReconnect = didReconnect
        self.isProtocolVerified = isProtocolVerified
    }
}

/// Shimano Di2 原生 BLE 控制器服务协议（支持骑行会话无感定向连接、电量读取与设置页连接验证）。
nonisolated protocol Di2ControllerServiceProtocol: Sendable {
    func startScanning() async -> AsyncStream<[DiscoveredDi2Device]>
    func stopScanning() async
    func connect(to device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample>
    func connect(
        to device: Di2DeviceBinding,
        sessionToken: UUID
    ) async throws -> AsyncStream<Di2TelemetrySample>
    func startSessionMonitoring(for device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample>
    func disconnect() async
    func disconnectSettingsVerification(sessionToken: UUID?) async
    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async
    func readBatteryLevel() async -> Int?
    func currentSecondaryBatteryLevels() async -> [Int]
    func currentConnectionState() async -> Di2ConnectionState
}

nonisolated extension Di2ControllerServiceProtocol {
    func connect(
        to device: Di2DeviceBinding,
        sessionToken: UUID
    ) async throws -> AsyncStream<Di2TelemetrySample> {
        try await connect(to: device)
    }

    func disconnectSettingsVerification(sessionToken: UUID?) async {
        await disconnect()
    }

    func currentSecondaryBatteryLevels() async -> [Int] {
        []
    }
}

/// 高精度定位服务协议（CoreLocation GPS + 北斗多星双频融合）。
nonisolated protocol LocationTrackingServiceProtocol: Sendable {
    func requestAuthorization() async -> Bool
    func startTracking() async throws -> AsyncStream<LocationTelemetrySample>
    func stopTracking() async
    func setAuthorizationLossHandler(_ handler: (@Sendable (Bool) -> Void)?) async
    func setTrackingPaused(_ isPaused: Bool) async
    func setApplicationInForeground(_ isForeground: Bool) async
}

nonisolated extension LocationTrackingServiceProtocol {
    func setAuthorizationLossHandler(_ handler: (@Sendable (Bool) -> Void)?) async {}
    func setTrackingPaused(_ isPaused: Bool) async {}
    func setApplicationInForeground(_ isForeground: Bool) async {}
}

/// 气压计相对海拔服务协议（CMAltimeter）。
nonisolated protocol AltimeterServiceProtocol: Sendable {
    var isRelativeAltitudeAvailable: Bool { get }
    func startUpdates() async throws -> AsyncStream<AltimeterSample>
    func stopUpdates() async
}

/// HealthKit 室外骑行体能会话与心率/路线服务协议。
nonisolated protocol HeartRateWorkoutServiceProtocol: Sendable {
    func requestAuthorization() async throws -> Bool
    func startOutdoorCyclingWorkout(startDate: Date) async throws -> AsyncStream<WorkoutMetricsSample>
    func pauseWorkout() async throws
    func resumeWorkout() async throws
    func finishWorkout(endDate: Date, routeLocations: [CLLocation]) async throws -> UUID?
    func finishAndSave(endDate: Date, trackPoints: [TrackPoint]) async throws -> UUID?
    func discardWorkout() async

    /// 查询当前心率体能会话连接状态（默认返回 `.idle`，保持现有测试替身向后兼容）。
    func currentHeartRateSessionStatus() async -> HeartRateSessionStatus

    /// 骑行中长时未收到心率信号时，尝试轻量刷新唤醒数据源与实时心率查询一次。
    func refreshHeartRateCollectionIfStalled() async -> Bool

    /// 查询指定时段内已写入 Apple 健康的心率样本（用于结算前 0 心率终极补捞）。
    func fetchHeartRateSamples(from startDate: Date, to endDate: Date) async -> [HeartRateRawSample]

    /// 清理可能残留的僵尸体能会话，并将断点恢复直存的骑行写入 Apple 健康（`HKWorkout` + 500 点分批 `HKWorkoutRoute`）。
    func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        routeLocations: [CLLocation]
    ) async throws -> UUID?

    /// 清理可能残留的僵尸体能会话，并将断点恢复直存的骑行（含路线与有效踏频样本）写入 Apple 健康。
    func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        trackPoints: [TrackPoint]
    ) async throws -> UUID?

    /// 静默预热并异步清理系统侧遗留僵尸 `HKWorkoutSession`。
    func prewarmAndCleanupOrphanedSessions() async
}

nonisolated extension HeartRateWorkoutServiceProtocol {
    func currentHeartRateSessionStatus() async -> HeartRateSessionStatus {
        .idle
    }

    func refreshHeartRateCollectionIfStalled() async -> Bool {
        false
    }

    func fetchHeartRateSamples(from startDate: Date, to endDate: Date) async -> [HeartRateRawSample] {
        []
    }

    func saveRecoveredWorkout(
        startDate: Date,
        endDate: Date,
        totalDistanceMeters: Double,
        activeCaloriesKcal: Double,
        routeLocations: [CLLocation]
    ) async throws -> UUID? {
        nil
    }

    func prewarmAndCleanupOrphanedSessions() async {}
}

/// 声音提示短指令（严格限制 2~4 字工具型提示）。
nonisolated enum VoiceCue: Sendable, Equatable {
    case rideStarted
    case autoPaused
    case autoResumed
    case manualPaused
    case rideFinished
    /// 外接按键测试/轻触确认反馈提示音（不纳入骑行语音播报预缓存）。
    case buttonConfirmation

    var spokenText: String {
        switch self {
        case .rideStarted: "骑行开始"
        case .autoPaused, .manualPaused: "已暂停"
        case .autoResumed: "继续骑行"
        case .rideFinished: "骑行结束"
        case .buttonConfirmation: "已确认"
        }
    }
}

/// 声音提示服务协议（支持提示音、云端神经网络人声与本地兜底，以及 Di2 主动触发的实时数据播报与低电量提醒）。
nonisolated protocol VoiceAnnouncementServiceProtocol: Sendable {
    func announce(_ cue: VoiceCue, mode: AudioCueMode) async
    func announce(
        _ cue: VoiceCue,
        mode: AudioCueMode,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async
    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) async
    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async
    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        currentSpeedKmh: Double,
        speedMode: Di2SpeedAnnouncementMode,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async
    func announceLowDi2Battery(percent: Int) async
    func announceLowDi2Battery(
        percent: Int,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async
    func previewSpeakerStyle(
        _ speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async
    func prewarmFixedVoiceCuesIfNeeded(
        style: VoiceCueSpeakerStyle,
        serverSettings: RideSettings
    ) async
}

nonisolated extension VoiceAnnouncementServiceProtocol {
    func announce(
        _ cue: VoiceCue,
        mode: AudioCueMode,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        await announce(cue, mode: mode)
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) async {}

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        await announceLiveRideMetrics(
            distanceMeters: distanceMeters,
            averageSpeedKmh: averageSpeedKmh,
            heartRateBpm: heartRateBpm,
            cadenceRpm: cadenceRpm
        )
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        currentSpeedKmh: Double,
        speedMode: Di2SpeedAnnouncementMode,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        let selectedSpeedKmh = speedMode == .currentSpeed ? currentSpeedKmh : averageSpeedKmh
        await announceLiveRideMetrics(
            distanceMeters: distanceMeters,
            averageSpeedKmh: selectedSpeedKmh,
            heartRateBpm: heartRateBpm,
            cadenceRpm: cadenceRpm,
            speakerStyle: speakerStyle,
            serverSettings: serverSettings
        )
    }

    func announceLowDi2Battery(percent: Int) async {}

    func announceLowDi2Battery(
        percent: Int,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        await announceLowDi2Battery(percent: percent)
    }

    func previewSpeakerStyle(
        _ speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {}

    func prewarmFixedVoiceCuesIfNeeded(
        style: VoiceCueSpeakerStyle,
        serverSettings: RideSettings
    ) async {}
}

/// 标准 GPX 1.1 文件导出服务协议。
nonisolated protocol GPXExportServiceProtocol: Sendable {
    func generateGPXData(title: String, startDate: Date, trackPoints: [TrackPoint]) throws -> Data
    func exportGPXFile(for payload: RideUploadPayload) async throws -> URL
}

/// 个人服务器同步成功回执。
nonisolated struct RideSyncReceipt: Codable, Sendable, Equatable {
    let serverId: String
    let syncedAt: Date
}

/// 云端同步错误类型。
nonisolated enum RideSyncError: Error, Sendable, Equatable {
    case invalidServerURL
    case unauthorized
    case httpError(statusCode: Int)
    case invalidResponse
    case networkError(String)
}

/// 双向同步汇总结果。
nonisolated struct RideSyncSummary: Sendable, Equatable {
    let uploadedCount: Int
    let downloadedCount: Int
    let failedCount: Int
}

/// 服务端返回的骑行汇总记录（不含轨迹切片）。
nonisolated struct RemoteRideSummary: Codable, Sendable, Equatable {
    let id: UUID
    let serverId: String
    let title: String
    let startDate: Date
    let endDate: Date
    let totalDistance: Double
    let movingTime: TimeInterval
    let elapsedTime: TimeInterval
    let totalElevationGain: Double
    let totalElevationLoss: Double
    let averageMovingSpeed: Double
    let maxSpeed: Double
    let averageHeartRate: Int?
    let maxHeartRate: Int?
    let averagePower: Double?
    let maxPower: Double?
    let normalizedPowerWatts: Double?
    let activeCalories: Double
    let heartRateZoneSeconds: [String: TimeInterval]
    let trackPointCount: Int
    let healthKitWorkoutUUID: UUID?
    let updatedAt: Date
    let syncedAt: Date
    let serverCursor: Date?
    let locationName: String?
    let averageCadence: Int?
    let maxCadence: Int?
    let importAlgorithmVersion: Int?

    init(
        id: UUID,
        serverId: String,
        title: String,
        startDate: Date,
        endDate: Date,
        totalDistance: Double,
        movingTime: TimeInterval,
        elapsedTime: TimeInterval,
        totalElevationGain: Double,
        totalElevationLoss: Double,
        averageMovingSpeed: Double,
        maxSpeed: Double,
        averageHeartRate: Int?,
        maxHeartRate: Int?,
        averagePower: Double?,
        maxPower: Double?,
        normalizedPowerWatts: Double? = nil,
        activeCalories: Double,
        heartRateZoneSeconds: [String: TimeInterval],
        trackPointCount: Int,
        healthKitWorkoutUUID: UUID? = nil,
        updatedAt: Date,
        syncedAt: Date,
        serverCursor: Date? = nil,
        locationName: String? = nil,
        averageCadence: Int? = nil,
        maxCadence: Int? = nil,
        importAlgorithmVersion: Int? = nil
    ) {
        self.id = id
        self.serverId = serverId
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.totalDistance = totalDistance
        self.movingTime = movingTime
        self.elapsedTime = elapsedTime
        self.totalElevationGain = totalElevationGain
        self.totalElevationLoss = totalElevationLoss
        self.averageMovingSpeed = averageMovingSpeed
        self.maxSpeed = maxSpeed
        self.averageHeartRate = averageHeartRate
        self.maxHeartRate = maxHeartRate
        self.averagePower = averagePower
        self.maxPower = maxPower
        self.normalizedPowerWatts = normalizedPowerWatts
        self.activeCalories = activeCalories
        self.heartRateZoneSeconds = HeartRateZoneCodec.normalize(heartRateZoneSeconds)
        self.trackPointCount = trackPointCount
        self.healthKitWorkoutUUID = healthKitWorkoutUUID
        self.updatedAt = updatedAt
        self.syncedAt = syncedAt
        self.serverCursor = serverCursor
        self.locationName = locationName
        self.averageCadence = averageCadence
        self.maxCadence = maxCadence
        self.importAlgorithmVersion = importAlgorithmVersion
    }

    private enum CodingKeys: String, CodingKey {
        case id, serverId, title, startDate, endDate
        case totalDistance, movingTime, elapsedTime
        case totalElevationGain, totalElevationLoss
        case averageMovingSpeed, maxSpeed
        case averageHeartRate, maxHeartRate
        case averagePower, maxPower, normalizedPowerWatts
        case activeCalories, heartRateZoneSeconds
        case trackPointCount, healthKitWorkoutUUID, updatedAt, syncedAt, serverCursor, locationName
        case averageCadence, maxCadence, importAlgorithmVersion
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        serverId = try container.decode(String.self, forKey: .serverId)
        title = try container.decode(String.self, forKey: .title)
        startDate = try container.decode(Date.self, forKey: .startDate)
        endDate = try container.decode(Date.self, forKey: .endDate)
        totalDistance = try container.decode(Double.self, forKey: .totalDistance)
        movingTime = try container.decode(TimeInterval.self, forKey: .movingTime)
        elapsedTime = try container.decode(TimeInterval.self, forKey: .elapsedTime)
        totalElevationGain = try container.decode(Double.self, forKey: .totalElevationGain)
        totalElevationLoss = try container.decodeIfPresent(Double.self, forKey: .totalElevationLoss) ?? 0
        averageMovingSpeed = try container.decode(Double.self, forKey: .averageMovingSpeed)
        maxSpeed = try container.decode(Double.self, forKey: .maxSpeed)
        averageHeartRate = try container.decodeIfPresent(Int.self, forKey: .averageHeartRate)
        maxHeartRate = try container.decodeIfPresent(Int.self, forKey: .maxHeartRate)
        averagePower = try container.decodeIfPresent(Double.self, forKey: .averagePower)
        maxPower = try container.decodeIfPresent(Double.self, forKey: .maxPower)
        normalizedPowerWatts = try container.decodeIfPresent(Double.self, forKey: .normalizedPowerWatts)
        activeCalories = try container.decodeIfPresent(Double.self, forKey: .activeCalories) ?? 0
        heartRateZoneSeconds = HeartRateZoneCodec.decode(from: container, forKey: .heartRateZoneSeconds)
        trackPointCount = try container.decodeIfPresent(Int.self, forKey: .trackPointCount) ?? 0
        healthKitWorkoutUUID = try container.decodeIfPresent(UUID.self, forKey: .healthKitWorkoutUUID)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        syncedAt = try container.decode(Date.self, forKey: .syncedAt)
        serverCursor = try container.decodeIfPresent(Date.self, forKey: .serverCursor)
        locationName = try container.decodeIfPresent(String.self, forKey: .locationName)
        averageCadence = try container.decodeIfPresent(Int.self, forKey: .averageCadence)
        maxCadence = try container.decodeIfPresent(Int.self, forKey: .maxCadence)
        importAlgorithmVersion = try container.decodeIfPresent(Int.self, forKey: .importAlgorithmVersion)
    }
}

/// 远端用户档案拉取结果：严格区分「已找到」「明确缺失（404）」与「瞬时网络/5xx/超时故障」，
/// 防止网络抖动被误判为空远端从而反向覆盖云端真实档案。
nonisolated enum RemoteUserProfileFetchResult: Sendable, Equatable {
    case found(RemoteUserProfile)
    case notFound
    case transientFailure
}

/// 服务端返回的用户生理、车辆与外设状态摘要档案快照（用于双向同步合并与切换账号恢复）。
nonisolated struct RemoteUserProfile: Codable, Sendable, Equatable {
    let maxHr: Int?
    let restHr: Int?
    let maxHrLocked: Bool?
    let restHrLocked: Bool?
    let bikeType: String?
    let riderWeightKg: Double?
    let bikeWeightKg: Double?
    let cadenceSensorName: String?
    let cadenceSensorBattery: Int?
    let cadenceSensorBatteryUpdatedAt: Date?
    let di2DeviceName: String?
    let di2Battery: Int?
    let di2BatteryUpdatedAt: Date?
    let di2Drivetrain: Di2DrivetrainConfig?
    let hasCustomHr: Bool?
    let updatedAt: Date?

    init(
        maxHr: Int? = nil,
        restHr: Int? = nil,
        maxHrLocked: Bool? = nil,
        restHrLocked: Bool? = nil,
        bikeType: String? = nil,
        riderWeightKg: Double? = nil,
        bikeWeightKg: Double? = nil,
        cadenceSensorName: String? = nil,
        cadenceSensorBattery: Int? = nil,
        cadenceSensorBatteryUpdatedAt: Date? = nil,
        di2DeviceName: String? = nil,
        di2Battery: Int? = nil,
        di2BatteryUpdatedAt: Date? = nil,
        di2Drivetrain: Di2DrivetrainConfig? = nil,
        hasCustomHr: Bool? = nil,
        updatedAt: Date? = nil
    ) {
        self.maxHr = maxHr
        self.restHr = restHr
        self.maxHrLocked = maxHrLocked
        self.restHrLocked = restHrLocked
        self.bikeType = bikeType
        self.riderWeightKg = riderWeightKg
        self.bikeWeightKg = bikeWeightKg
        self.cadenceSensorName = cadenceSensorName
        self.cadenceSensorBattery = cadenceSensorBattery
        self.cadenceSensorBatteryUpdatedAt = cadenceSensorBatteryUpdatedAt
        self.di2DeviceName = di2DeviceName
        self.di2Battery = di2Battery
        self.di2BatteryUpdatedAt = di2BatteryUpdatedAt
        self.di2Drivetrain = di2Drivetrain
        self.hasCustomHr = hasCustomHr
        self.updatedAt = updatedAt
    }

    /// 远端是否实际存在已持久化过的档案数据（区别于空表默认值）。
    var hasPersistedRemoteProfile: Bool {
        updatedAt != nil
            || hasCustomHr == true
            || bikeType != nil
            || riderWeightKg != nil
            || bikeWeightKg != nil
            || maxHrLocked == true
            || restHrLocked == true
            || di2Drivetrain != nil
    }

    /// 远端是否缺少核心车辆或体重字段（旧版服务端/旧用户首推补齐用）。
    var isMissingCoreVehicleOrWeightFields: Bool {
        bikeType == nil || riderWeightKg == nil || bikeWeightKg == nil || updatedAt == nil
    }
}

/// 离线优先个人服务器云端同步服务协议。
nonisolated protocol RideSyncServiceProtocol: Sendable {
    func uploadRide(_ payload: RideUploadPayload, settings: RideSettings) async throws -> RideSyncReceipt

    @MainActor
    func upload(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> Bool

    /// 上传单条骑行并返回服务端确认的权威记录 UUID（若触发 HealthKit 去重重定向则返回重定向后的 canonical UUID；失败返回 `nil`）。
    @MainActor
    func uploadReturningCanonicalID(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> UUID?

    @MainActor
    func syncAll(modelContext: ModelContext, settings: RideSettings) async throws -> RideSyncSummary

    @MainActor
    func syncAll(
        modelContext: ModelContext,
        settings: RideSettings,
        forceFullSync: Bool
    ) async throws -> RideSyncSummary

    @MainActor
    func syncAll(
        modelContext: ModelContext,
        settings: RideSettings,
        forceFullSync: Bool,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)?
    ) async throws -> RideSyncSummary

    @MainActor
    func fetchTracksIfNeeded(for ride: RideRecord, settings: RideSettings) async throws -> [TrackPoint]

    func fetchTracksIfNeeded(
        rideID: UUID,
        trackRelativePath: String,
        expectedPointCount: Int,
        settings: RideSettings
    ) async throws -> [TrackPoint]

    func updateRemoteTitle(rideID: UUID, title: String, updatedAt: Date, settings: RideSettings) async -> Bool
    func updateRemoteLocationName(
        rideID: UUID,
        locationName: String,
        updatedAt: Date,
        settings: RideSettings
    ) async -> Bool
    func deleteRemoteRide(rideID: UUID, settings: RideSettings) async -> Bool
    func deleteRemoteRide(rideID: UUID, settings: RideSettings, userID: String) async -> Bool
    func syncUserProfile(settings: RideSettings) async -> Bool
    func fetchUserProfile(settings: RideSettings) async -> RemoteUserProfile?
    func fetchUserProfileResult(settings: RideSettings) async -> RemoteUserProfileFetchResult
    @MainActor
    func reconcileUserProfile(
        settings: RideSettings,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)?
    ) async -> RideSettings
    func needsUserProfileSync(settings: RideSettings) -> Bool
    func reportIgnoredHealthKitWorkoutUUID(_ workoutUUID: UUID, settings: RideSettings) async -> Bool
    func reportIgnoredHealthKitWorkoutUUID(_ workoutUUID: UUID, settings: RideSettings, userID: String) async -> Bool
    func clearRemoteIgnoredHealthKitWorkoutUUIDs(settings: RideSettings) async -> Bool
    func clearRemoteUserData(settings: RideSettings) async throws
    @MainActor
    func clearRemoteUserData(
        modelContext: ModelContext,
        settings: RideSettings,
        resetLocalSyncStatus: Bool
    ) async throws
    func clearIncrementalSyncCursor()
    func cancelInFlightTrackFetch(for rideID: UUID)
    func cancelAllInFlightTrackFetches()
    func cancelAndWaitInFlightUpload(for rideID: UUID) async
    func registerBackgroundMutationTask(_ task: Task<Void, Never>)
    func cancelAndDrainActiveSync() async
    func canonicalRideIDRedirect(for rideID: UUID) -> UUID?
}

extension RideSyncServiceProtocol {
    @MainActor
    func uploadReturningCanonicalID(ride: RideRecord, trackPoints: [TrackPoint], settings: RideSettings) async -> UUID? {
        let ok = await upload(ride: ride, trackPoints: trackPoints, settings: settings)
        return ok ? ride.id : nil
    }

    nonisolated func deleteRemoteRide(rideID: UUID, settings: RideSettings, userID: String) async -> Bool {
        await deleteRemoteRide(rideID: rideID, settings: settings)
    }

    nonisolated func reportIgnoredHealthKitWorkoutUUID(
        _ workoutUUID: UUID,
        settings: RideSettings,
        userID: String
    ) async -> Bool {
        await reportIgnoredHealthKitWorkoutUUID(workoutUUID, settings: settings)
    }

    nonisolated func cancelAndWaitInFlightUpload(for rideID: UUID) async {}
    nonisolated func registerBackgroundMutationTask(_ task: Task<Void, Never>) {}
    nonisolated func canonicalRideIDRedirect(for rideID: UUID) -> UUID? { nil }
    @MainActor
    func syncAll(
        modelContext: ModelContext,
        settings: RideSettings,
        forceFullSync: Bool
    ) async throws -> RideSyncSummary {
        try await syncAll(modelContext: modelContext, settings: settings)
    }

    @MainActor
    func syncAll(
        modelContext: ModelContext,
        settings: RideSettings,
        forceFullSync: Bool,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)?
    ) async throws -> RideSyncSummary {
        try await syncAll(modelContext: modelContext, settings: settings, forceFullSync: forceFullSync)
    }

    nonisolated func updateRemoteLocationName(
        rideID: UUID,
        locationName: String,
        updatedAt: Date,
        settings: RideSettings
    ) async -> Bool {
        true
    }

    nonisolated func fetchTracksIfNeeded(
        rideID: UUID,
        trackRelativePath: String,
        expectedPointCount: Int,
        settings: RideSettings
    ) async throws -> [TrackPoint] {
        []
    }

    nonisolated func syncUserProfile(settings: RideSettings) async -> Bool {
        true
    }

    nonisolated func fetchUserProfile(settings: RideSettings) async -> RemoteUserProfile? {
        nil
    }

    nonisolated func fetchUserProfileResult(settings: RideSettings) async -> RemoteUserProfileFetchResult {
        if let profile = await fetchUserProfile(settings: settings) {
            return .found(profile)
        }
        return .notFound
    }

    @MainActor
    func reconcileUserProfile(
        settings: RideSettings,
        onRemoteProfileMerged: (@MainActor (RideSettings) -> Void)?
    ) async -> RideSettings {
        settings
    }

    nonisolated func needsUserProfileSync(settings: RideSettings) -> Bool {
        false
    }

    nonisolated func reportIgnoredHealthKitWorkoutUUID(_ workoutUUID: UUID, settings: RideSettings) async -> Bool {
        true
    }

    nonisolated func clearRemoteIgnoredHealthKitWorkoutUUIDs(settings: RideSettings) async -> Bool {
        true
    }

    nonisolated func clearRemoteUserData(settings: RideSettings) async throws {}

    @MainActor
    func clearRemoteUserData(
        modelContext: ModelContext,
        settings: RideSettings,
        resetLocalSyncStatus: Bool = true
    ) async throws {
        try await clearRemoteUserData(settings: settings)
    }

    nonisolated func clearIncrementalSyncCursor() {}
    nonisolated func cancelInFlightTrackFetch(for rideID: UUID) {}
    nonisolated func cancelAllInFlightTrackFetches() {}
    nonisolated func cancelAndDrainActiveSync() async {}
}

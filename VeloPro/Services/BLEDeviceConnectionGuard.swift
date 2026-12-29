//
//  BLEDeviceConnectionGuard.swift
//  VeloPro
//
//  CoreBluetooth 共享连接守卫与扫描去重排序工具（踏频 CSC 与 Shimano Di2 共用唯一数据源）：
//  - 严格外设事件校验（`shouldHandlePeripheralEvent`）与防串连 UUID 过滤（`matchesTargetPeripheral`）；
//  - 扫描候选设备 RSSI 规范化、去重更新与信号降序稳定排序（`upsertDiscovered` / `sortDiscovered`）；
//  - 指数退避重连延迟计算（`1s -> 2s -> 5s`）、设置页验证作用域令牌守卫、退后台策略与 `CBManagerState` 切换指令；
//  - Bluetooth SIG 标准电量特征 `0x2A19` 字节解析（`0...100`）。
//

@preconcurrency import CoreBluetooth
import Foundation

/// 可纳入共享 BLE 扫描列表去重与 RSSI 排序的候选设备协议。
nonisolated protocol BLEDiscoveredDeviceRepresentable: Sendable {
    var peripheralUUID: String { get }
    var name: String { get }
    var rssi: Int { get }
}

extension DiscoveredCadenceSensor: BLEDiscoveredDeviceRepresentable {}
extension DiscoveredDi2Device: BLEDiscoveredDeviceRepresentable {}

/// 踏频与 Di2 共用的 CoreBluetooth 连接守卫、指数退避与扫描排序纯逻辑。
nonisolated enum BLEDeviceConnectionGuard: Sendable {
    /// CoreBluetooth 表示 RSSI 不可读的哨兵值（+127）。
    static let unavailableRSSISentinel: Int = 127
    /// 不可读 RSSI 排序时降级使用的保守信号值。
    static let fallbackSortRSSI: Int = -127
    /// 连续连接失败的高频指数退避阶梯（秒）：1s -> 2s -> 5s。
    static let reconnectBackoffScheduleSeconds: [TimeInterval] = [1.0, 2.0, 5.0]
    /// 骑行态高频重连（<= 5s）最大连续尝试次数；超过后自动降频，避免未携带外设长途骑行每 5 秒唤醒射频耗电。
    static let highFrequencyReconnectAttemptCap: Int = 6
    /// 一级低频探测间隔（秒，失败第 7~12 次）。
    static let lowFrequencyReconnectIntervalSeconds: TimeInterval = 30.0
    /// 二级长周期探测阈值与间隔（秒，失败 13 次及以上）。
    static let extendedLowFrequencyAttemptThreshold: Int = 12
    static let extendedLowFrequencyReconnectIntervalSeconds: TimeInterval = 60.0
    /// 扫描配对弹窗自动停止扫描超时时长（秒），防止持续空扫耗电并确保「重新扫描」可点击。
    static let userScanTimeoutSeconds: TimeInterval = 15.0
    /// 策略 3 定向回连扫描单次激活窗口时长（秒），避免未携带传感器时 100% 持续空扫耗电。
    static let strategy3ReconnectScanActiveSeconds: TimeInterval = 10.0
    /// 策略 3 定向回连扫描两次激活窗口之间的休眠静默时长（秒）。
    static let strategy3ReconnectScanSleepSeconds: TimeInterval = 45.0
    /// 详情页首次验证连接等待硬件唤醒超时时长（秒）。
    static let verificationWakeupTimeoutSeconds: TimeInterval = 8.0
    /// 扫描选中候选设备后协议握手验证超时时长（秒）。
    static let pairingHandshakeTimeoutSeconds: TimeInterval = 10.0

    /// 策略 3 开放回连扫描占空比状态机（纯值类型，支持确定性单元测试）：
    /// 扫描 `activeScanSeconds`（默认 10s）后停扫休眠 `sleepSeconds`（默认 45s），循环探测直至建连或显式停止。
    struct Strategy3ReconnectScanDutyCycle: Sendable, Equatable {
        enum Phase: Sendable, Equatable {
            case idle
            case scanning(generation: UInt64)
            case sleeping(generation: UInt64)
        }

        enum TransitionAction: Sendable, Equatable {
            case none
            case startScan(generation: UInt64, activeDuration: TimeInterval)
            case stopScanAndSleep(generation: UInt64, sleepDuration: TimeInterval)
            case stopAll
        }

        let activeScanSeconds: TimeInterval
        let sleepSeconds: TimeInterval
        private(set) var phase: Phase = .idle
        private(set) var generation: UInt64 = 0

        var isActivelyScanning: Bool {
            if case .scanning = phase {
                return true
            }
            return false
        }

        var isEnabled: Bool {
            phase != .idle
        }

        init(
            activeScanSeconds: TimeInterval = BLEDeviceConnectionGuard.strategy3ReconnectScanActiveSeconds,
            sleepSeconds: TimeInterval = BLEDeviceConnectionGuard.strategy3ReconnectScanSleepSeconds
        ) {
            self.activeScanSeconds = max(0.05, activeScanSeconds)
            self.sleepSeconds = max(0.05, sleepSeconds)
        }

        mutating func begin() -> TransitionAction {
            generation &+= 1
            phase = .scanning(generation: generation)
            return .startScan(generation: generation, activeDuration: activeScanSeconds)
        }

        mutating func handleActiveWindowExpired(generation expectedGeneration: UInt64) -> TransitionAction {
            guard case .scanning(let currentGen) = phase, currentGen == expectedGeneration else {
                return .none
            }
            phase = .sleeping(generation: currentGen)
            return .stopScanAndSleep(generation: currentGen, sleepDuration: sleepSeconds)
        }

        mutating func handleSleepWindowExpired(generation expectedGeneration: UInt64) -> TransitionAction {
            guard case .sleeping(let currentGen) = phase, currentGen == expectedGeneration else {
                return .none
            }
            phase = .scanning(generation: currentGen)
            return .startScan(generation: currentGen, activeDuration: activeScanSeconds)
        }

        mutating func stop() -> TransitionAction {
            guard phase != .idle else {
                return .none
            }
            generation &+= 1
            phase = .idle
            return .stopAll
        }
    }

    /// 外设读电、低电告警与平滑/落盘冷却策略配置表（唯一数据源，区分 CR2032 纽扣电池与主锂电池）。
    struct BatteryReadPolicy: Sendable, Equatable {
        /// 建连后延后首次主动读取时长（秒），避开 GATT 握手与 Bonding 射频峰值压降。
        let initialReadDelaySeconds: TimeInterval
        /// 主动读电等待超时上限（秒）。
        let readTimeoutSeconds: TimeInterval
        /// 同值电量重复持久化落盘的最小冷却时长（秒）。
        let persistenceCooldownSeconds: TimeInterval
        /// 电量滑动中位数窗口大小（1 表示直读不平滑）。
        let smoothingWindowSize: Int
        /// 换新电池快速放行跃升阈值（仅滑动平滑策略生效）。
        let replacementJumpThreshold: Int
        /// 换新电池快速放行最低电量门槛（%）。
        let replacementMinimumLevel: Int
        /// 低电量红字/提醒阈值（%）。
        let lowBatteryWarningThresholdPercent: Int

        /// 踏频传感器 CR2032 纽扣电池策略：延后避峰 + 5 点滑动中位数平滑抗低温电压抖动。
        static let coinCellSmoothed = BatteryReadPolicy(
            initialReadDelaySeconds: 1.8,
            readTimeoutSeconds: 2.0,
            persistenceCooldownSeconds: 60.0,
            smoothingWindowSize: 5,
            replacementJumpThreshold: 20,
            replacementMinimumLevel: 70,
            lowBatteryWarningThresholdPercent: 15
        )

        /// Di2 电变主锂电池直读策略：延后避峰 + 无平滑实时直读。
        static let directPrimary = BatteryReadPolicy(
            initialReadDelaySeconds: 1.8,
            readTimeoutSeconds: 2.0,
            persistenceCooldownSeconds: 60.0,
            smoothingWindowSize: 1,
            replacementJumpThreshold: 20,
            replacementMinimumLevel: 70,
            lowBatteryWarningThresholdPercent: 20
        )
    }

    /// 连接作用域分类（区分设置页验证会话与活跃骑行会话，防止跨作用域误断连）。
    enum SessionScope: Sendable, Equatable {
        case none
        case settingsVerification(token: UUID)
        case rideSession(token: UUID)
    }

    /// 蓝牙核心状态变更对应的通用纯逻辑处置指令。
    struct CentralStateAction<State: Sendable & Equatable>: Sendable, Equatable {
        let nextConnectionState: State?
        let shouldEmitTelemetry: Bool
        let shouldFinishUserScan: Bool
        let shouldCancelPendingReconnect: Bool
    }

    /// App 退至后台时的纯逻辑处置指令：
    /// - 活跃骑行会话（`.rideSession`）严格保持连接与后台自动重连不受影响；
    /// - 非骑行态（`.settingsVerification` / `.none`）无条件物理断连、停扫并归零连接意图。
    struct BackgroundTransitionAction: Sendable, Equatable {
        let shouldDisconnectNonRidingSession: Bool
        let shouldStopUserScan: Bool
    }

    // MARK: - 扫描过滤、去重与 RSSI 排序

    /// 严格校验发现的外设 UUID 是否与当前绑定目标一致（防串连核心守卫）。
    static func matchesTargetPeripheral(discoveredUUID: UUID, boundUUID: UUID) -> Bool {
        discoveredUUID == boundUUID
    }

    /// 规范化外设 RSSI（过滤 +127 哨兵值）。
    static func normalizedRSSI(_ rawRSSI: Int) -> Int {
        rawRSSI == unavailableRSSISentinel ? fallbackSortRSSI : rawRSSI
    }

    /// 解析新扫描帧的有效 RSSI：若当前帧为 +127 不可读哨兵且字典中已有旧有效读数，则沿用旧值避免信号条跳变。
    static func resolvedDiscoveredRSSI(rawRSSI: Int, existingRSSI: Int?) -> Int {
        if rawRSSI == unavailableRSSISentinel, let existingRSSI {
            return existingRSSI
        }
        return normalizedRSSI(rawRSSI)
    }

    /// 按信号强度由近到远（RSSI 降序）稳定排序候选 BLE 外设；自动按 `peripheralUUID` 去重（保留信号更强的条目）。
    static func sortDiscovered<Device: BLEDiscoveredDeviceRepresentable>(_ devices: [Device]) -> [Device] {
        var dedupedByUUID: [String: Device] = [:]
        dedupedByUUID.reserveCapacity(devices.count)
        for device in devices {
            if let existing = dedupedByUUID[device.peripheralUUID] {
                if normalizedRSSI(device.rssi) >= normalizedRSSI(existing.rssi) {
                    dedupedByUUID[device.peripheralUUID] = device
                }
            } else {
                dedupedByUUID[device.peripheralUUID] = device
            }
        }
        return dedupedByUUID.values.sorted { lhs, rhs in
            let leftSignal = normalizedRSSI(lhs.rssi)
            let rightSignal = normalizedRSSI(rhs.rssi)
            if leftSignal != rightSignal {
                return leftSignal > rightSignal
            }
            if lhs.name != rhs.name {
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return lhs.peripheralUUID < rhs.peripheralUUID
        }
    }

    /// 将新发现的外设更新至去重字典并返回按 RSSI 降序排列的稳定列表。
    static func upsertAndSortDiscovered<Device: BLEDiscoveredDeviceRepresentable>(
        _ device: Device,
        in storage: inout [String: Device]
    ) -> [Device] {
        storage[device.peripheralUUID] = device
        return sortDiscovered(Array(storage.values))
    }

    /// 严格按 Bluetooth SIG Battery Level（0x2A19）规范解析首个无符号字节（0...100，过滤 > 100 保留/异常值）。
    static func parseBatteryLevel(_ data: Data) -> Int? {
        guard let rawByte = data.first, rawByte <= 100 else { return nil }
        return Int(rawByte)
    }

    /// 按 Bluetooth SIG CSC Feature（0x2A5C）规范解析 16-bit 能力位图（bit 0 = 速度/轮速，bit 1 = 踏频/曲柄）。
    static func parseCSCFeature(_ data: Data) -> (wheelSupported: Bool, crankSupported: Bool)? {
        guard data.count >= 2 else { return nil }
        let b0 = data[data.startIndex]
        let b1 = data[data.index(after: data.startIndex)]
        let flags = UInt16(b0) | (UInt16(b1) << 8)
        return (
            wheelSupported: (flags & 0x0001) != 0,
            crankSupported: (flags & 0x0002) != 0
        )
    }

    /// 提取外设短识别码（UUID 末 4 位大写十六进制字符），用于扫描弹窗与详情页防重名辨识。
    static func shortIdentifier(for peripheralUUID: String) -> String {
        let cleaned = peripheralUUID
            .replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard !cleaned.isEmpty else { return "----" }
        return String(cleaned.suffix(4))
    }

    // MARK: - 连接事件、作用域与退避守卫

    /// 严格校验 `didDisconnectPeripheral` / `didFailToConnect` / `CBPeripheralDelegate` 回调是否属于当前活跃外设，
    /// 绝不让已切换掉的旧外设延迟回调误杀新连接。
    static func shouldHandlePeripheralEvent(
        peripheralUUID: UUID,
        activePeripheralUUID: UUID?
    ) -> Bool {
        guard let activePeripheralUUID else { return false }
        return peripheralUUID == activePeripheralUUID
    }

    /// 判断设置页清理/任务取消是否应当断开当前连接：
    /// 仅当当前处于 `.settingsVerification` 且令牌匹配（或未指定令牌）时允许断开；
    /// 若已切入 `.rideSession` 或 `.none`（例如已开始骑行或已切换扫描），绝不误杀。
    static func shouldDisconnectSettingsVerification(
        activeScope: SessionScope,
        requestedToken: UUID?
    ) -> Bool {
        guard case .settingsVerification(let activeToken) = activeScope else {
            return false
        }
        if let requestedToken {
            return activeToken == requestedToken
        }
        return true
    }

    /// 计算 `didFailToConnect` 连续失败第 `failureCount` 次后的重连退避时长（秒）：
    /// - 1~2 次：`1s -> 2s`
    /// - 3~6 次：`5s`
    /// - 7~12 次：降频至 `30s` 低频探测
    /// - 13 次及以上：降频至 `60s` 长周期低频探测，防止未携带传感器长途骑行高频唤醒射频耗电。
    static func reconnectBackoffDelay(forFailureCount failureCount: Int) -> TimeInterval {
        guard failureCount > 0 else { return reconnectBackoffScheduleSeconds[0] }
        if failureCount > extendedLowFrequencyAttemptThreshold {
            return extendedLowFrequencyReconnectIntervalSeconds
        }
        if failureCount > highFrequencyReconnectAttemptCap {
            return lowFrequencyReconnectIntervalSeconds
        }
        let index = min(failureCount - 1, reconnectBackoffScheduleSeconds.count - 1)
        return reconnectBackoffScheduleSeconds[index]
    }

    /// 解析 App 进入后台时的 BLE 生命周期处置策略。
    static func actionForDidEnterBackground(
        activeScope: SessionScope,
        isUserScanning: Bool
    ) -> BackgroundTransitionAction {
        switch activeScope {
        case .rideSession:
            return BackgroundTransitionAction(
                shouldDisconnectNonRidingSession: false,
                shouldStopUserScan: isUserScanning
            )
        case .settingsVerification, .none:
            return BackgroundTransitionAction(
                shouldDisconnectNonRidingSession: true,
                shouldStopUserScan: isUserScanning
            )
        }
    }

    /// 解析 `CBManagerState` 切换时应广播的遥测状态、是否立刻终止扫描流及是否取消待重连任务。
    static func actionForCentralState<State: Sendable & Equatable>(
        _ state: CBManagerState,
        hasTargetConnection: Bool,
        isUserScanning: Bool,
        unavailableState: State,
        connectingState: State
    ) -> CentralStateAction<State> {
        switch state {
        case .poweredOff, .unauthorized, .unsupported:
            return CentralStateAction(
                nextConnectionState: unavailableState,
                shouldEmitTelemetry: hasTargetConnection,
                shouldFinishUserScan: isUserScanning,
                shouldCancelPendingReconnect: true
            )
        case .resetting:
            // 系统蓝牙服务重置瞬间必须立即向骑行态广播 `.connecting`，防止误判连接仍在线
            return CentralStateAction(
                nextConnectionState: hasTargetConnection ? connectingState : nil,
                shouldEmitTelemetry: hasTargetConnection,
                shouldFinishUserScan: false,
                shouldCancelPendingReconnect: true
            )
        case .poweredOn, .unknown:
            return CentralStateAction(
                nextConnectionState: nil,
                shouldEmitTelemetry: false,
                shouldFinishUserScan: false,
                shouldCancelPendingReconnect: false
            )
        @unknown default:
            return CentralStateAction(
                nextConnectionState: nil,
                shouldEmitTelemetry: false,
                shouldFinishUserScan: false,
                shouldCancelPendingReconnect: false
            )
        }
    }
}

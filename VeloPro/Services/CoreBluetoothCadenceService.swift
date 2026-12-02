//
//  CoreBluetoothCadenceService.swift
//  VeloPro
//
//  标准 Bluetooth SIG Cycling Speed and Cadence (0x1816 / 0x2A5B) 与 Battery Service (0x180F / 0x2A19) 原生硬件服务：
//  - 惰性初始化 CBCentralManager：未绑定且未主动扫描时绝不初始化、不弹窗、不扫描、不连接；
//  - 防串连铁律：骑行态严格按唯一 boundUUID 定向连接与过滤，丢弃周边所有其他踏频器广播；
//  - 休眠保护铁律：骑行结束、放弃或离开设置页（非骑行中）立即 stopScan + cancelPeripheralConnection 彻底物理断连；
//  - 严格并发安全：所有 CoreBluetooth 状态与回调完全封闭在专用串行 DispatchQueue，零 MainActor.assumeIsolated。
//

@preconcurrency import CoreBluetooth
import Foundation
import OSLog
#if canImport(UIKit)
import UIKit
#endif

/// BLE 踏频传感器连接错误类型。
nonisolated enum CadenceSensorError: Error, Sendable, Equatable {
    case invalidPeripheralUUID
    case bluetoothUnavailable
}

/// BLE 踏频扫描排序、防串连 UUID 过滤与标准电量字节解析纯逻辑（便于确定性单元测试）。
nonisolated enum CadenceDiscoveryFilter: Sendable {
    /// CoreBluetooth 表示 RSSI 不可读的哨兵值（+127）。
    static let unavailableRSSISentinel: Int = 127
    /// 不可读 RSSI 排序时降级使用的保守信号值。
    static let fallbackSortRSSI: Int = -127

    /// 严格校验发现的外设 UUID 是否与当前绑定目标一致（防串连核心守卫）。
    static func matchesTargetPeripheral(discoveredUUID: UUID, boundUUID: UUID) -> Bool {
        discoveredUUID == boundUUID
    }

    /// 规范化外设 RSSI（过滤 +127 哨兵值）。
    static func normalizedRSSI(_ rawRSSI: Int) -> Int {
        rawRSSI == unavailableRSSISentinel ? fallbackSortRSSI : rawRSSI
    }

    /// 按信号强度由近到远（RSSI 降序）稳定排序候选踏频传感器。
    static func sortDiscoveredSensors(_ sensors: [DiscoveredCadenceSensor]) -> [DiscoveredCadenceSensor] {
        sensors.sorted { lhs, rhs in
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

    /// 严格按 Bluetooth SIG Battery Level（0x2A19）规范解析首个无符号字节（0...100，过滤 > 100 保留/异常值）。
    static func parseBatteryLevel(_ data: Data) -> Int? {
        guard let rawByte = data.first, rawByte <= 100 else { return nil }
        return Int(rawByte)
    }
}

/// 抗 CR2032 纽扣电池瞬时电压抖动与射频负载回弹的纯逻辑电量平滑器。
/// - 过滤越界异常值（`< 0` 或 `> 100`）；
/// - 换新电池即时放行（相比上次稳定值跃升 `>= +20%` 且新读数 `>= 70%` 时立即重置滑动窗并采信）；
/// - 常规波动采用最近 5 次有效读数的滑动中位数平滑，并限制同值高频 Notify 反复落盘 `UserDefaults`。
nonisolated struct CadenceBatteryLevelSmoother: Sendable {
    struct UpdateResult: Sendable, Equatable {
        let smoothedLevel: Int
        let didChangeDisplayLevel: Bool
        let shouldPersist: Bool
        let didDetectBatteryReplacement: Bool
    }

    let windowSize: Int
    let replacementJumpThreshold: Int
    let replacementMinimumLevel: Int
    let persistenceCooldownSeconds: TimeInterval

    private(set) var window: [Int] = []
    private(set) var stableLevel: Int?
    private(set) var lastPersistedLevel: Int?
    private(set) var lastPersistedAt: Date?

    init(
        windowSize: Int = 5,
        replacementJumpThreshold: Int = 20,
        replacementMinimumLevel: Int = 70,
        persistenceCooldownSeconds: TimeInterval = 60,
        initialStableLevel: Int? = nil
    ) {
        self.windowSize = max(1, windowSize)
        self.replacementJumpThreshold = max(1, replacementJumpThreshold)
        self.replacementMinimumLevel = min(100, max(0, replacementMinimumLevel))
        self.persistenceCooldownSeconds = max(0, persistenceCooldownSeconds)
        if let initialStableLevel, (0...100).contains(initialStableLevel) {
            self.window = [initialStableLevel]
            self.stableLevel = initialStableLevel
            self.lastPersistedLevel = initialStableLevel
        }
    }

    mutating func reset(initialStableLevel: Int? = nil) {
        window.removeAll(keepingCapacity: true)
        if let initialStableLevel, (0...100).contains(initialStableLevel) {
            window = [initialStableLevel]
            stableLevel = initialStableLevel
            lastPersistedLevel = initialStableLevel
        } else {
            stableLevel = nil
            lastPersistedLevel = nil
        }
        lastPersistedAt = nil
    }

    mutating func ingest(_ rawLevel: Int, at timestamp: Date = Date()) -> UpdateResult? {
        guard (0...100).contains(rawLevel) else { return nil }

        // 1. 换新电池快速放行：相比上次稳定值大幅跃升且达到满电区间，立刻重置窗口并采信
        if let previous = stableLevel,
           rawLevel - previous >= replacementJumpThreshold,
           rawLevel >= replacementMinimumLevel {
            window = [rawLevel]
            stableLevel = rawLevel
            lastPersistedLevel = rawLevel
            lastPersistedAt = timestamp
            return UpdateResult(
                smoothedLevel: rawLevel,
                didChangeDisplayLevel: rawLevel != previous,
                shouldPersist: true,
                didDetectBatteryReplacement: true
            )
        }

        // 2. 常规滑窗中位数平滑（抑制 CR2032 低温/射频瞬时拉低与回弹）
        window.append(rawLevel)
        if window.count > windowSize {
            window.removeFirst(window.count - windowSize)
        }

        let sorted = window.sorted()
        let count = sorted.count
        let median: Int
        if count % 2 == 1 {
            median = sorted[count / 2]
        } else {
            median = Int((Double(sorted[count / 2 - 1] + sorted[count / 2]) / 2.0).rounded())
        }

        let previous = stableLevel
        stableLevel = median
        let didChangeDisplay = previous != median

        let shouldPersist: Bool
        if lastPersistedLevel != median {
            shouldPersist = true
        } else if let lastAt = lastPersistedAt {
            shouldPersist = timestamp.timeIntervalSince(lastAt) >= persistenceCooldownSeconds
        } else {
            shouldPersist = true
        }

        if shouldPersist {
            lastPersistedLevel = median
            lastPersistedAt = timestamp
        }

        return UpdateResult(
            smoothedLevel: median,
            didChangeDisplayLevel: didChangeDisplay,
            shouldPersist: shouldPersist,
            didDetectBatteryReplacement: false
        )
    }
}

/// BLE 踏频连接重连指数退避与状态竞态守卫纯逻辑（供 `CoreBluetoothCadenceDriver` 与单元测试共用）。
nonisolated enum CadenceBLEConnectionGuard: Sendable {
    /// 连续连接失败的指数退避阶梯（秒）：1s -> 2s -> 5s。
    static let reconnectBackoffScheduleSeconds: [TimeInterval] = [1.0, 2.0, 5.0]

    /// 连接作用域分类（区分设置页验证会话与活跃骑行会话，防止跨作用域误断连）。
    enum SessionScope: Sendable, Equatable {
        case none
        case settingsVerification(token: UUID)
        case rideSession(token: UUID)
    }

    /// 蓝牙核心状态变更对应的纯逻辑处置指令。
    struct CentralStateAction: Sendable, Equatable {
        let nextConnectionState: CadenceSensorConnectionState?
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

    /// 解析非骑行态发生 `didFailToConnect` / `didDisconnectPeripheral` 后的作用域收敛结果：
    /// 非 `.rideSession` 一律收敛回 `.none`，防止后续 `.poweredOn` 触发幽灵重连。
    static func scopeAfterNonRideTerminalEvent(activeScope: SessionScope) -> SessionScope {
        switch activeScope {
        case .rideSession:
            return activeScope
        case .settingsVerification, .none:
            return .none
        }
    }

    /// 严格校验 `didDisconnectPeripheral` / `didFailToConnect` 回调是否属于当前活跃外设，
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

    /// 计算 `didFailToConnect` 连续失败第 `failureCount` 次后的重连退避时长（秒）：`1s -> 2s -> 5s`。
    static func reconnectBackoffDelay(forFailureCount failureCount: Int) -> TimeInterval {
        guard failureCount > 0 else { return reconnectBackoffScheduleSeconds[0] }
        let index = min(failureCount - 1, reconnectBackoffScheduleSeconds.count - 1)
        return reconnectBackoffScheduleSeconds[index]
    }

    /// 解析 `CBManagerState` 切换时应广播的遥测状态、是否立刻终止扫描流及是否取消待重连任务。
    static func actionForCentralState(
        _ state: CBManagerState,
        hasTargetConnection: Bool,
        isUserScanning: Bool
    ) -> CentralStateAction {
        switch state {
        case .poweredOff, .unauthorized, .unsupported:
            return CentralStateAction(
                nextConnectionState: .bluetoothUnavailable,
                shouldEmitTelemetry: hasTargetConnection,
                shouldFinishUserScan: isUserScanning,
                shouldCancelPendingReconnect: true
            )
        case .resetting:
            // 系统蓝牙服务重置瞬间必须立即向骑行态广播 `.connecting`，防止 3 秒后被误判为 0 RPM 滑行门控功率
            return CentralStateAction(
                nextConnectionState: hasTargetConnection ? .connecting : nil,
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

/// 原生 CoreBluetooth 标准 BLE CSC 踏频与电量服务（单实例惰性驱动）。
actor CoreBluetoothCadenceService: CadenceSensorServiceProtocol {
    static let shared = CoreBluetoothCadenceService()

    private var driver: CoreBluetoothCadenceDriver?
    private var batteryLevelHandler: (@Sendable (Int, Date) -> Void)?

    init() {}

    /// 诊断与测试用：验证未绑定且未扫描时从未初始化 `CBCentralManager`。
    var hasInitializedCentralManager: Bool {
        driver != nil
    }

    func startScanning() async -> AsyncStream<[DiscoveredCadenceSensor]> {
        let driver = ensureDriver()
        return driver.startScanning()
    }

    func stopScanning() async {
        guard let driver else { return }
        driver.stopScanning()
    }

    func connect(to sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample> {
        try await connect(to: sensor, sessionToken: UUID())
    }

    func connect(
        to sensor: CadenceSensorBinding,
        sessionToken: UUID
    ) async throws -> AsyncStream<CadenceTelemetrySample> {
        guard let targetUUID = UUID(uuidString: sensor.peripheralUUID) else {
            throw CadenceSensorError.invalidPeripheralUUID
        }
        let driver = ensureDriver()
        return driver.startConnection(
            targetUUID: targetUUID,
            binding: sensor,
            isRideSession: false,
            sessionToken: sessionToken
        )
    }

    func startSessionMonitoring(for sensor: CadenceSensorBinding) async throws -> AsyncStream<CadenceTelemetrySample> {
        guard let targetUUID = UUID(uuidString: sensor.peripheralUUID) else {
            throw CadenceSensorError.invalidPeripheralUUID
        }
        let driver = ensureDriver()
        return driver.startConnection(
            targetUUID: targetUUID,
            binding: sensor,
            isRideSession: true,
            sessionToken: UUID()
        )
    }

    func disconnect() async {
        guard let driver else { return }
        await driver.disconnect()
    }

    func disconnectSettingsVerification(sessionToken: UUID?) async {
        guard let driver else { return }
        await driver.disconnectSettingsVerification(matching: sessionToken)
    }

    /// App 退至后台时的驱动层纵深兜底入口（可供系统通知与单元测试直接触发）：
    /// 未初始化 `CBCentralManager` 时保持零触碰；非骑行态强制停扫断连并归零连接意图，骑行态完全不受影响。
    func handleApplicationDidEnterBackground() async {
        guard let driver else { return }
        await driver.handleApplicationDidEnterBackgroundAndWait()
    }

    /// 诊断与单元测试用：查询当前驱动层连接作用域。
    var activeSessionScopeForTesting: CadenceBLEConnectionGuard.SessionScope {
        get async {
            guard let driver else { return .none }
            return await driver.activeSessionScope()
        }
    }

    /// 诊断与单元测试用：验证非骑行态连接失败/断连事件后 `connectionMode` 立即归零，杜绝后续 `.poweredOn` 幽灵回连。
    func simulateNonRideTerminalDisconnectForTesting() async {
        guard let driver else { return }
        await driver.simulateNonRideTerminalDisconnectForTesting()
    }

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async {
        batteryLevelHandler = handler
        driver?.setBatteryLevelHandler(handler)
    }

    func readBatteryLevel() async -> Int? {
        guard let driver else { return nil }
        return await driver.readBatteryLevel()
    }

    func currentConnectionState() async -> CadenceSensorConnectionState {
        guard let driver else { return .disconnected }
        return await driver.currentConnectionState()
    }

    func resetCadenceAnchor() async {
        guard let driver else { return }
        driver.resetCadenceAnchor()
    }

    private func ensureDriver() -> CoreBluetoothCadenceDriver {
        if let driver {
            return driver
        }
        let created = CoreBluetoothCadenceDriver(batteryLevelHandler: batteryLevelHandler)
        driver = created
        return created
    }
}

// MARK: - 串行队列封闭的 CoreBluetooth 驱动实现

private nonisolated final class CoreBluetoothCadenceDriver: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "BLECadence")

    /// Bluetooth SIG Cycling Speed and Cadence Service (0x1816).
    private static let cscServiceUUID = CBUUID(string: "1816")
    /// Bluetooth SIG CSC Measurement Characteristic (0x2A5B).
    private static let cscMeasurementCharacteristicUUID = CBUUID(string: "2A5B")
    /// Bluetooth SIG Battery Service (0x180F).
    private static let batteryServiceUUID = CBUUID(string: "180F")
    /// Bluetooth SIG Battery Level Characteristic (0x2A19).
    private static let batteryLevelCharacteristicUUID = CBUUID(string: "2A19")
    /// 建连并发现电量特征后延后首次主动读取时长（秒），避开 GATT 握手与服务发现射频峰值电流导致的纽扣电池瞬时极化压降。
    private static let initialBatteryReadDelaySeconds: TimeInterval = 1.8

    private enum ConnectionMode {
        case none
        case settingsVerification(targetUUID: UUID, binding: CadenceSensorBinding, sessionToken: UUID)
        case rideSession(targetUUID: UUID, binding: CadenceSensorBinding, sessionToken: UUID)

        var targetUUID: UUID? {
            switch self {
            case .none:
                nil
            case .settingsVerification(let uuid, _, _), .rideSession(let uuid, _, _):
                uuid
            }
        }

        var isRideSession: Bool {
            if case .rideSession = self {
                return true
            }
            return false
        }

        var sessionScope: CadenceBLEConnectionGuard.SessionScope {
            switch self {
            case .none:
                .none
            case .settingsVerification(_, _, let token):
                .settingsVerification(token: token)
            case .rideSession(_, _, let token):
                .rideSession(token: token)
            }
        }
    }

    private let bleQueue = DispatchQueue(label: "com.aaron.VeloPro.ble.cadence", qos: .userInitiated)
    private var centralManager: CBCentralManager!

    private var connectionMode: ConnectionMode = .none
    private var connectionState: CadenceSensorConnectionState = .disconnected
    private var isUserScanning = false
    private var isTargetReconnectScanning = false
    private var hasConnectedOnceInCurrentSession = false
    private var consecutiveConnectFailureCount = 0
    private var pendingReconnectWorkItem: DispatchWorkItem?
    private var pendingBatteryReadWorkItem: DispatchWorkItem?
    private var backgroundObserver: (any NSObjectProtocol)?

    private var activePeripheral: CBPeripheral?
    private var cscMeasurementCharacteristic: CBCharacteristic?
    private var batteryLevelCharacteristic: CBCharacteristic?
    private var latestBatteryLevel: Int?
    private var batterySmoother = CadenceBatteryLevelSmoother()

    private var cadenceProcessor = CadenceMetricsProcessor()
    private var discoveredSensors: [String: DiscoveredCadenceSensor] = [:]

    private var scanStreamToken: UUID?
    private var scanContinuation: AsyncStream<[DiscoveredCadenceSensor]>.Continuation?

    private var telemetryStreamToken: UUID?
    private var telemetryContinuation: AsyncStream<CadenceTelemetrySample>.Continuation?

    private var batteryLevelHandler: (@Sendable (Int, Date) -> Void)?
    private var pendingBatteryReadWaiters: [(id: UUID, continuation: CheckedContinuation<Int?, Never>)] = []

    init(batteryLevelHandler: (@Sendable (Int, Date) -> Void)?) {
        self.batteryLevelHandler = batteryLevelHandler
        super.init()
        bleQueue.sync {
            self.centralManager = CBCentralManager(
                delegate: self,
                queue: self.bleQueue,
                options: [CBCentralManagerOptionShowPowerAlertKey: false]
            )
        }
        #if canImport(UIKit)
        self.backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleApplicationDidEnterBackground()
        }
        #endif
    }

    deinit {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        pendingReconnectWorkItem?.cancel()
        pendingBatteryReadWorkItem?.cancel()
    }

    // MARK: - 公开线程安全入口（全部转发至 bleQueue）

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) {
        bleQueue.async {
            self.batteryLevelHandler = handler
        }
    }

    func startScanning() -> AsyncStream<[DiscoveredCadenceSensor]> {
        let token = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: [DiscoveredCadenceSensor].self)
        continuation.onTermination = { [weak self] _ in
            guard let driver = self else { return }
            driver.bleQueue.async {
                guard driver.scanStreamToken == token else { return }
                driver.stopUserScanLocked()
            }
        }

        bleQueue.async {
            // 非骑行会话下切入主动扫描时，先清理残留的设置页定向验证连接意图与外设，防止旧绑定设备在扫描期间偷偷连上
            if !self.connectionMode.isRideSession {
                self.cancelPendingReconnectWorkItemLocked()
                self.cancelPendingBatteryReadWorkItemLocked()
                self.connectionMode = .none
                self.isTargetReconnectScanning = false
                self.hasConnectedOnceInCurrentSession = false
                self.consecutiveConnectFailureCount = 0
                if let existing = self.activePeripheral {
                    self.cancelPeripheralConnectionLocked(existing)
                }
                self.cadenceProcessor.reset()
                self.telemetryStreamToken = nil
                self.telemetryContinuation?.finish()
                self.telemetryContinuation = nil
            }

            self.scanContinuation?.finish()
            self.discoveredSensors.removeAll()

            switch self.centralManager.state {
            case .poweredOn:
                self.scanStreamToken = token
                self.scanContinuation = continuation
                self.isUserScanning = true
                self.beginCentralScanLocked(allowDuplicates: true)
                if self.activePeripheral?.state != .connected && self.activePeripheral?.state != .connecting {
                    self.connectionState = .scanning
                }
                continuation.yield([])
            case .poweredOff, .unauthorized, .unsupported:
                // 蓝牙关闭或未授权时立刻结束扫描流并标记不可用，杜绝未绑定界面无限转圈
                self.isUserScanning = false
                self.scanStreamToken = nil
                self.scanContinuation = nil
                self.connectionState = .bluetoothUnavailable
                continuation.finish()
            case .unknown, .resetting:
                self.scanStreamToken = token
                self.scanContinuation = continuation
                self.isUserScanning = true
                if self.activePeripheral?.state != .connected && self.activePeripheral?.state != .connecting {
                    self.connectionState = .scanning
                }
                continuation.yield([])
            @unknown default:
                self.isUserScanning = false
                self.scanStreamToken = nil
                self.scanContinuation = nil
                continuation.finish()
            }
        }

        return stream
    }

    func stopScanning() {
        bleQueue.async {
            self.stopUserScanLocked()
        }
    }

    func startConnection(
        targetUUID: UUID,
        binding: CadenceSensorBinding,
        isRideSession: Bool,
        sessionToken: UUID
    ) -> AsyncStream<CadenceTelemetrySample> {
        let token = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: CadenceTelemetrySample.self)
        continuation.onTermination = { [weak self] _ in
            guard let driver = self else { return }
            driver.bleQueue.async {
                guard driver.telemetryStreamToken == token else { return }
                driver.telemetryContinuation = nil
                driver.telemetryStreamToken = nil
            }
        }

        bleQueue.async {
            self.cancelPendingReconnectWorkItemLocked()
            self.cancelPendingBatteryReadWorkItemLocked()
            self.consecutiveConnectFailureCount = 0
            self.telemetryContinuation?.finish()
            self.telemetryStreamToken = token
            self.telemetryContinuation = continuation

            // 切入定向连接时停止用户扫描，避免广播干扰与额外功耗
            if self.isUserScanning {
                self.stopUserScanLocked()
            }
            self.isTargetReconnectScanning = false

            // 若已有其他外设连接，或同目标外设正卡在 pending connecting，先取消以便发起干净的新连接
            if let existing = self.activePeripheral,
               existing.identifier != targetUUID || existing.state == .connecting {
                self.cancelPeripheralConnectionLocked(existing)
            }

            self.connectionMode = isRideSession
                ? .rideSession(targetUUID: targetUUID, binding: binding, sessionToken: sessionToken)
                : .settingsVerification(targetUUID: targetUUID, binding: binding, sessionToken: sessionToken)
            self.hasConnectedOnceInCurrentSession = false
            self.cadenceProcessor.reset()
            self.latestBatteryLevel = nil
            self.batterySmoother.reset(initialStableLevel: binding.lastBatteryLevel)

            self.handlePendingConnectionForCurrentCentralStateLocked()
        }

        return stream
    }

    func disconnect() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                self.performFullPhysicalDisconnectLocked()
                continuation.resume()
            }
        }
    }

    func disconnectSettingsVerification(matching requestedToken: UUID?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                self.performSettingsVerificationDisconnectLocked(matching: requestedToken)
                continuation.resume()
            }
        }
    }

    func handleApplicationDidEnterBackground() {
        bleQueue.async {
            self.handleApplicationDidEnterBackgroundLocked()
        }
    }

    func handleApplicationDidEnterBackgroundAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                self.handleApplicationDidEnterBackgroundLocked()
                continuation.resume()
            }
        }
    }

    func activeSessionScope() async -> CadenceBLEConnectionGuard.SessionScope {
        await withCheckedContinuation { (continuation: CheckedContinuation<CadenceBLEConnectionGuard.SessionScope, Never>) in
            bleQueue.async {
                continuation.resume(returning: self.connectionMode.sessionScope)
            }
        }
    }

    func simulateNonRideTerminalDisconnectForTesting() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                self.clearNonRideSessionAfterTerminalEventLocked()
                continuation.resume()
            }
        }
    }

    func readBatteryLevel() async -> Int? {
        let waiterID = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
            bleQueue.async {
                guard let peripheral = self.activePeripheral,
                      peripheral.state == .connected else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let batteryChar = self.batteryLevelCharacteristic else {
                    continuation.resume(returning: self.latestBatteryLevel)
                    return
                }

                self.pendingBatteryReadWaiters.append((id: waiterID, continuation: continuation))
                peripheral.readValue(for: batteryChar)

                // 超时保护：2 秒内未返回则回退至最近缓存电量，绝不永久挂起调用方
                self.bleQueue.asyncAfter(deadline: .now() + .seconds(2)) { [weak driver = self] in
                    guard let driver else { return }
                    if let idx = driver.pendingBatteryReadWaiters.firstIndex(where: { $0.id == waiterID }) {
                        let waiter = driver.pendingBatteryReadWaiters.remove(at: idx)
                        waiter.continuation.resume(returning: driver.latestBatteryLevel)
                    }
                }
            }
        }
    }

    func currentConnectionState() async -> CadenceSensorConnectionState {
        await withCheckedContinuation { (continuation: CheckedContinuation<CadenceSensorConnectionState, Never>) in
            bleQueue.async {
                continuation.resume(returning: self.connectionState)
            }
        }
    }

    func resetCadenceAnchor() {
        bleQueue.async {
            self.cadenceProcessor.resetAnchorForResumeOrReconnect()
        }
    }

    // MARK: - 内部状态机（全部仅在 bleQueue 上调用）

    private func handlePendingConnectionForCurrentCentralStateLocked() {
        guard let targetUUID = connectionMode.targetUUID else { return }

        switch centralManager.state {
        case .poweredOn:
            initiateTargetedConnectionLocked(to: targetUUID)
        case .poweredOff, .unauthorized, .unsupported:
            connectionState = .bluetoothUnavailable
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .bluetoothUnavailable,
                batteryLevel: nil
            )
        case .unknown, .resetting:
            connectionState = .connecting
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .connecting,
                batteryLevel: nil
            )
        @unknown default:
            break
        }
    }

    private func initiateTargetedConnectionLocked(to targetUUID: UUID) {
        guard centralManager.state == .poweredOn else { return }

        // 若已经连接至同一个目标外设，直接复用并重锚、确保踏频订阅有效且强制重读电量
        if let existing = activePeripheral,
           existing.identifier == targetUUID,
           existing.state == .connected {
            connectionState = .connected
            hasConnectedOnceInCurrentSession = true
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .connected,
                batteryLevel: nil
            )
            if let cscChar = cscMeasurementCharacteristic, !cscChar.isNotifying {
                existing.setNotifyValue(true, for: cscChar)
            }
            if let batteryChar = batteryLevelCharacteristic {
                scheduleDeferredBatteryReadLocked(for: existing, characteristic: batteryChar)
            } else {
                existing.discoverServices([Self.cscServiceUUID, Self.batteryServiceUUID])
            }
            return
        }

        connectionState = .connecting
        emitTelemetryLocked(
            timestamp: Date(),
            currentCadence: nil,
            connectionState: .connecting,
            batteryLevel: nil
        )

        // 策略 1：优先使用系统缓存精确 UUID 定向检索，零盲扫、支持锁屏后台唤醒即连
        let knownPeripherals = centralManager.retrievePeripherals(withIdentifiers: [targetUUID])
        if let matched = knownPeripherals.first(where: {
            CadenceDiscoveryFilter.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        }) {
            connectMatchedPeripheralLocked(matched)
            return
        }

        // 策略 2：检查系统级已连接 CSC 外设列表，严格校验唯一 UUID
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: [Self.cscServiceUUID])
        if let matched = systemConnected.first(where: {
            CadenceDiscoveryFilter.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        }) {
            connectMatchedPeripheralLocked(matched)
            return
        }

        // 策略 3：设备尚未被系统缓存时，定向扫描 0x1816，并在 didDiscover 严格丢弃一切非 boundUUID 广播
        isTargetReconnectScanning = true
        beginCentralScanLocked(allowDuplicates: false)
    }

    private func connectMatchedPeripheralLocked(_ peripheral: CBPeripheral) {
        guard let targetUUID = connectionMode.targetUUID,
              CadenceDiscoveryFilter.matchesTargetPeripheral(
                  discoveredUUID: peripheral.identifier,
                  boundUUID: targetUUID
              ) else {
            return
        }

        isTargetReconnectScanning = false
        if !isUserScanning, centralManager.state == .poweredOn {
            centralManager.stopScan()
        }

        activePeripheral = peripheral
        peripheral.delegate = self

        if peripheral.state == .connected {
            handleConnectedPeripheralLocked(peripheral)
        } else if peripheral.state != .connecting {
            centralManager.connect(peripheral, options: nil)
        }
    }

    private func handleConnectedPeripheralLocked(_ peripheral: CBPeripheral) {
        guard let targetUUID = connectionMode.targetUUID,
              CadenceDiscoveryFilter.matchesTargetPeripheral(
                  discoveredUUID: peripheral.identifier,
                  boundUUID: targetUUID
              ) else {
            // 二次防串连保险：任何非目标外设连上立刻物理断开
            cancelPeripheralConnectionLocked(peripheral)
            return
        }

        let isReconnect = hasConnectedOnceInCurrentSession
        hasConnectedOnceInCurrentSession = true
        consecutiveConnectFailureCount = 0
        cancelPendingReconnectWorkItemLocked()
        cancelPendingBatteryReadWorkItemLocked()
        connectionState = .connected
        cadenceProcessor.resetAnchorForResumeOrReconnect()

        emitTelemetryLocked(
            timestamp: Date(),
            currentCadence: nil,
            connectionState: .connected,
            batteryLevel: nil,
            didReconnect: isReconnect
        )

        peripheral.discoverServices([Self.cscServiceUUID, Self.batteryServiceUUID])
    }

    private func beginCentralScanLocked(allowDuplicates: Bool) {
        guard centralManager.state == .poweredOn else { return }
        centralManager.scanForPeripherals(
            withServices: [Self.cscServiceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
        )
    }

    private func stopUserScanLocked() {
        isUserScanning = false
        discoveredSensors.removeAll()
        scanStreamToken = nil
        scanContinuation?.finish()
        scanContinuation = nil

        if !isTargetReconnectScanning, centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
        if connectionState == .scanning {
            connectionState = .disconnected
        }
    }

    private func cancelPeripheralConnectionLocked(_ peripheral: CBPeripheral) {
        cancelPendingBatteryReadWorkItemLocked()
        if peripheral.state == .connected {
            if let cscChar = cscMeasurementCharacteristic, cscChar.isNotifying {
                peripheral.setNotifyValue(false, for: cscChar)
            }
            if let batteryChar = batteryLevelCharacteristic, batteryChar.isNotifying {
                peripheral.setNotifyValue(false, for: batteryChar)
            }
        }
        peripheral.delegate = nil
        if centralManager.state == .poweredOn || centralManager.state == .resetting {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
            cscMeasurementCharacteristic = nil
            batteryLevelCharacteristic = nil
        }
    }

    private func cancelPendingReconnectWorkItemLocked() {
        pendingReconnectWorkItem?.cancel()
        pendingReconnectWorkItem = nil
    }

    private func cancelPendingBatteryReadWorkItemLocked() {
        pendingBatteryReadWorkItem?.cancel()
        pendingBatteryReadWorkItem = nil
    }

    private func scheduleDeferredBatteryReadLocked(
        for peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        delaySeconds: TimeInterval = CoreBluetoothCadenceDriver.initialBatteryReadDelaySeconds
    ) {
        cancelPendingBatteryReadWorkItemLocked()
        let expectedScope = connectionMode.sessionScope
        let peripheralUUID = peripheral.identifier
        let characteristicUUID = characteristic.uuid
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingBatteryReadWorkItem = nil
            guard self.connectionMode.sessionScope == expectedScope,
                  self.centralManager.state == .poweredOn,
                  let active = self.activePeripheral,
                  active.identifier == peripheralUUID,
                  active.state == .connected,
                  let batteryChar = self.batteryLevelCharacteristic,
                  batteryChar.uuid == characteristicUUID else {
                return
            }
            active.readValue(for: batteryChar)
        }
        pendingBatteryReadWorkItem = workItem
        bleQueue.asyncAfter(deadline: .now() + delaySeconds, execute: workItem)
    }

    private func handleApplicationDidEnterBackgroundLocked() {
        let action = CadenceBLEConnectionGuard.actionForDidEnterBackground(
            activeScope: connectionMode.sessionScope,
            isUserScanning: isUserScanning
        )
        if action.shouldDisconnectNonRidingSession {
            performFullPhysicalDisconnectLocked()
            batteryLevelHandler = nil
        } else if action.shouldStopUserScan {
            stopUserScanLocked()
        }
    }

    private func clearNonRideSessionAfterTerminalEventLocked() {
        guard !connectionMode.isRideSession else { return }
        cancelPendingReconnectWorkItemLocked()
        cancelPendingBatteryReadWorkItemLocked()
        connectionMode = .none
        isTargetReconnectScanning = false
        hasConnectedOnceInCurrentSession = false
        consecutiveConnectFailureCount = 0
        activePeripheral = nil
        cscMeasurementCharacteristic = nil
        batteryLevelCharacteristic = nil
        flushBatteryReadWaitersLocked(with: nil)
        connectionState = .disconnected
        emitTelemetryLocked(
            timestamp: Date(),
            currentCadence: nil,
            connectionState: .disconnected,
            batteryLevel: nil
        )
    }

    private func performSettingsVerificationDisconnectLocked(matching requestedToken: UUID?) {
        // 严格作用域与令牌守卫：绝不误杀活跃 .rideSession、其他验证会话或新发起的扫描
        guard CadenceBLEConnectionGuard.shouldDisconnectSettingsVerification(
            activeScope: connectionMode.sessionScope,
            requestedToken: requestedToken
        ) else {
            return
        }

        cancelPendingReconnectWorkItemLocked()
        cancelPendingBatteryReadWorkItemLocked()
        connectionMode = .none
        isTargetReconnectScanning = false
        hasConnectedOnceInCurrentSession = false
        consecutiveConnectFailureCount = 0
        batteryLevelHandler = nil

        if !isUserScanning, centralManager.state == .poweredOn {
            centralManager.stopScan()
        }

        if let peripheral = activePeripheral {
            cancelPeripheralConnectionLocked(peripheral)
        }

        cscMeasurementCharacteristic = nil
        batteryLevelCharacteristic = nil
        latestBatteryLevel = nil
        batterySmoother.reset()
        cadenceProcessor.reset()
        connectionState = isUserScanning ? .scanning : .disconnected

        flushBatteryReadWaitersLocked(with: nil)

        telemetryStreamToken = nil
        telemetryContinuation?.finish()
        telemetryContinuation = nil
    }

    private func performFullPhysicalDisconnectLocked() {
        // 先清空重连意图，再停扫与物理断连，杜绝 didDisconnect 触发二次重连
        cancelPendingReconnectWorkItemLocked()
        cancelPendingBatteryReadWorkItemLocked()
        connectionMode = .none
        isTargetReconnectScanning = false
        isUserScanning = false
        hasConnectedOnceInCurrentSession = false
        consecutiveConnectFailureCount = 0
        discoveredSensors.removeAll()

        if centralManager.state == .poweredOn {
            centralManager.stopScan()
        }

        if let peripheral = activePeripheral {
            cancelPeripheralConnectionLocked(peripheral)
        }

        cscMeasurementCharacteristic = nil
        batteryLevelCharacteristic = nil
        latestBatteryLevel = nil
        batterySmoother.reset()
        cadenceProcessor.reset()
        connectionState = .disconnected

        flushBatteryReadWaitersLocked(with: nil)

        scanStreamToken = nil
        scanContinuation?.finish()
        scanContinuation = nil

        telemetryStreamToken = nil
        telemetryContinuation?.finish()
        telemetryContinuation = nil
    }

    private func flushBatteryReadWaitersLocked(with level: Int?) {
        guard !pendingBatteryReadWaiters.isEmpty else { return }
        let waiters = pendingBatteryReadWaiters
        pendingBatteryReadWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: level)
        }
    }

    private func emitTelemetryLocked(
        timestamp: Date,
        currentCadence: Int?,
        connectionState: CadenceSensorConnectionState,
        batteryLevel: Int?,
        crankMeasurement: BLECSCCrankMeasurement? = nil,
        didReconnect: Bool = false
    ) {
        let sample = CadenceTelemetrySample(
            timestamp: timestamp,
            currentCadence: currentCadence,
            averageCadence: cadenceProcessor.averageCadence,
            maxCadence: cadenceProcessor.maxCadence,
            connectionState: connectionState,
            batteryLevel: batteryLevel,
            crankMeasurement: crankMeasurement,
            didReconnect: didReconnect
        )
        telemetryContinuation?.yield(sample)
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if isUserScanning {
                beginCentralScanLocked(allowDuplicates: true)
                if connectionMode.targetUUID == nil {
                    connectionState = .scanning
                }
            }
            if let targetUUID = connectionMode.targetUUID {
                initiateTargetedConnectionLocked(to: targetUUID)
            }
        case .poweredOff, .unauthorized, .unsupported:
            let action = CadenceBLEConnectionGuard.actionForCentralState(
                central.state,
                hasTargetConnection: connectionMode.targetUUID != nil,
                isUserScanning: isUserScanning
            )
            if action.shouldCancelPendingReconnect {
                cancelPendingReconnectWorkItemLocked()
            }
            cancelPendingBatteryReadWorkItemLocked()
            consecutiveConnectFailureCount = 0
            isTargetReconnectScanning = false
            activePeripheral?.delegate = nil
            activePeripheral = nil
            cscMeasurementCharacteristic = nil
            batteryLevelCharacteristic = nil
            flushBatteryReadWaitersLocked(with: nil)
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            if action.shouldFinishUserScan {
                isUserScanning = false
                discoveredSensors.removeAll()
                scanStreamToken = nil
                scanContinuation?.finish()
                scanContinuation = nil
            }
            if let nextState = action.nextConnectionState {
                connectionState = nextState
            }
            if action.shouldEmitTelemetry {
                emitTelemetryLocked(
                    timestamp: Date(),
                    currentCadence: nil,
                    connectionState: .bluetoothUnavailable,
                    batteryLevel: nil
                )
            }
        case .resetting:
            let action = CadenceBLEConnectionGuard.actionForCentralState(
                .resetting,
                hasTargetConnection: connectionMode.targetUUID != nil,
                isUserScanning: isUserScanning
            )
            if action.shouldCancelPendingReconnect {
                cancelPendingReconnectWorkItemLocked()
            }
            cancelPendingBatteryReadWorkItemLocked()
            consecutiveConnectFailureCount = 0
            isTargetReconnectScanning = false
            activePeripheral?.delegate = nil
            activePeripheral = nil
            cscMeasurementCharacteristic = nil
            batteryLevelCharacteristic = nil
            flushBatteryReadWaitersLocked(with: nil)
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            if let nextState = action.nextConnectionState {
                connectionState = nextState
            }
            if action.shouldEmitTelemetry {
                emitTelemetryLocked(
                    timestamp: Date(),
                    currentCadence: nil,
                    connectionState: .connecting,
                    batteryLevel: nil
                )
            }
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let uuidString = peripheral.identifier.uuidString

        // 1. 设置页主动扫描：仅收集并按信号强度排序，绝不自动绑定或自动连接
        if isUserScanning {
            let advertisedName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let peripheralName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName: String
            if let peripheralName, !peripheralName.isEmpty {
                resolvedName = peripheralName
            } else if let advertisedName, !advertisedName.isEmpty {
                resolvedName = advertisedName
            } else {
                resolvedName = "踏频传感器 (\(uuidString.prefix(4)))"
            }

            let rawRSSI = RSSI.intValue
            let resolvedRSSI: Int
            if rawRSSI == CadenceDiscoveryFilter.unavailableRSSISentinel,
               let existing = discoveredSensors[uuidString] {
                resolvedRSSI = existing.rssi
            } else {
                resolvedRSSI = CadenceDiscoveryFilter.normalizedRSSI(rawRSSI)
            }

            discoveredSensors[uuidString] = DiscoveredCadenceSensor(
                peripheralUUID: uuidString,
                name: resolvedName,
                rssi: resolvedRSSI
            )
            let sorted = CadenceDiscoveryFilter.sortDiscoveredSensors(Array(discoveredSensors.values))
            scanContinuation?.yield(sorted)
        }

        // 2. 骑行/验证定向扫描：严格校验 peripheral.identifier == boundUUID，其他任何踏频器广播一律丢弃
        if isTargetReconnectScanning, let targetUUID = connectionMode.targetUUID {
            guard CadenceDiscoveryFilter.matchesTargetPeripheral(
                discoveredUUID: peripheral.identifier,
                boundUUID: targetUUID
            ) else {
                return
            }
            connectMatchedPeripheralLocked(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        handleConnectedPeripheralLocked(peripheral)
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: (any Error)?
    ) {
        Self.logger.warning("BLE cadence peripheral failed to connect: \(error?.localizedDescription ?? "unknown", privacy: .public)")
        guard CadenceBLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard let targetUUID = connectionMode.targetUUID,
              CadenceDiscoveryFilter.matchesTargetPeripheral(
                  discoveredUUID: peripheral.identifier,
                  boundUUID: targetUUID
              ) else {
            return
        }

        if connectionMode.isRideSession, central.state == .poweredOn {
            consecutiveConnectFailureCount += 1
            let backoffSeconds = CadenceBLEConnectionGuard.reconnectBackoffDelay(
                forFailureCount: consecutiveConnectFailureCount
            )
            connectionState = .connecting
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .connecting,
                batteryLevel: nil
            )

            // 指数退避重连（1s -> 2s -> 5s），杜绝射频异常时紧循环重连耗电
            cancelPendingReconnectWorkItemLocked()
            cancelPendingBatteryReadWorkItemLocked()
            let expectedScope = connectionMode.sessionScope
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingReconnectWorkItem = nil
                guard self.connectionMode.sessionScope == expectedScope,
                      self.connectionMode.targetUUID == targetUUID,
                      self.centralManager.state == .poweredOn,
                      self.activePeripheral?.identifier == peripheral.identifier else {
                    return
                }
                self.centralManager.connect(peripheral, options: nil)
            }
            pendingReconnectWorkItem = workItem
            bleQueue.asyncAfter(deadline: .now() + backoffSeconds, execute: workItem)
        } else {
            clearNonRideSessionAfterTerminalEventLocked()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: (any Error)?
    ) {
        // 严格校验断连外设是否为当前活跃外设，绝不让已切换掉的旧外设回调误杀新连接
        guard CadenceBLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }

        cancelPendingBatteryReadWorkItemLocked()
        cscMeasurementCharacteristic = nil
        batteryLevelCharacteristic = nil
        flushBatteryReadWaitersLocked(with: nil)

        // 仅活跃骑行会话内发生意外断连时，针对唯一 boundUUID 自动重连并重锚；
        // 骑行已结束、放弃或设置页验证会话断连后绝不滞留后台重连，保障传感器正常休眠。
        if case .rideSession(let targetUUID, _, _) = connectionMode,
           CadenceDiscoveryFilter.matchesTargetPeripheral(
               discoveredUUID: peripheral.identifier,
               boundUUID: targetUUID
           ) {
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            cancelPendingReconnectWorkItemLocked()
            if central.state == .poweredOn {
                connectionState = .connecting
                emitTelemetryLocked(
                    timestamp: Date(),
                    currentCadence: nil,
                    connectionState: .connecting,
                    batteryLevel: nil
                )
                central.connect(peripheral, options: nil)
            } else {
                connectionState = .bluetoothUnavailable
                emitTelemetryLocked(
                    timestamp: Date(),
                    currentCadence: nil,
                    connectionState: .bluetoothUnavailable,
                    batteryLevel: nil
                )
            }
        } else {
            clearNonRideSessionAfterTerminalEventLocked()
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard CadenceBLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard error == nil, let services = peripheral.services else { return }
        for service in services {
            if service.uuid == Self.cscServiceUUID {
                peripheral.discoverCharacteristics([Self.cscMeasurementCharacteristicUUID], for: service)
            } else if service.uuid == Self.batteryServiceUUID {
                peripheral.discoverCharacteristics([Self.batteryLevelCharacteristicUUID], for: service)
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
        guard CadenceBLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard error == nil, let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            if service.uuid == Self.cscServiceUUID,
               characteristic.uuid == Self.cscMeasurementCharacteristicUUID {
                cscMeasurementCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            } else if service.uuid == Self.batteryServiceUUID,
                      characteristic.uuid == Self.batteryLevelCharacteristicUUID {
                batteryLevelCharacteristic = characteristic
                // 若传感器支持 Notify 先开启电量通知；首次主动读取延迟 1.8s 避开 GATT 握手与服务发现的射频峰值压降
                if characteristic.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
                if characteristic.properties.contains(.read) {
                    scheduleDeferredBatteryReadLocked(for: peripheral, characteristic: characteristic)
                }
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard CadenceBLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        let now = Date()

        if characteristic.uuid == Self.cscMeasurementCharacteristicUUID {
            switch BLECSCCadenceParser.parse(data) {
            case .crank(let measurement):
                if connectionState != .connected {
                    connectionState = .connected
                }
                let snapshot = cadenceProcessor.ingest(measurement, at: now)
                emitTelemetryLocked(
                    timestamp: now,
                    currentCadence: snapshot.currentCadence,
                    connectionState: .connected,
                    batteryLevel: nil,
                    crankMeasurement: measurement
                )
            case .speedModeOnly:
                connectionState = .wrongModeSpeedOnly
                emitTelemetryLocked(
                    timestamp: now,
                    currentCadence: nil,
                    connectionState: .wrongModeSpeedOnly,
                    batteryLevel: nil
                )
            case .malformed:
                break
            }
        } else if characteristic.uuid == Self.batteryLevelCharacteristicUUID {
            guard let rawLevel = CadenceDiscoveryFilter.parseBatteryLevel(data),
                  let smoothed = batterySmoother.ingest(rawLevel, at: now) else { return }
            latestBatteryLevel = smoothed.smoothedLevel
            flushBatteryReadWaitersLocked(with: smoothed.smoothedLevel)
            if smoothed.didChangeDisplayLevel || smoothed.shouldPersist {
                batteryLevelHandler?(smoothed.smoothedLevel, now)
                emitTelemetryLocked(
                    timestamp: now,
                    currentCadence: cadenceProcessor.currentCadence,
                    connectionState: connectionState,
                    batteryLevel: smoothed.smoothedLevel
                )
            }
        }
    }
}

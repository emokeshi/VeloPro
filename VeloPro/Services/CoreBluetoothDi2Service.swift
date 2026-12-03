//
//  CoreBluetoothDi2Service.swift
//  VeloPro
//
//  Shimano 105 Di2（RD-R7150 / ST-R7170）原生 CoreBluetooth 硬件服务：
//  - 严格惰性初始化 CBCentralManager：未绑定且未手动扫描时绝不实例化、不弹窗、不扫描；
//  - 防串连铁律：骑行与定向验证严格按唯一 boundUUID 双重过滤（扫描与建连均校验 UUID）；
//  - 双层退后台防漏电：监听 UIApplication.didEnterBackgroundNotification，非 .rideSession 态退后台
//    无条件停扫、取消全部延迟/重连任务、物理断开外设并清零 connectionMode；.rideSession 保持活跃保活
//    与指数退避重连（1s -> 2s -> 5s），重连时自动重置 ShimanoDi2ButtonParser 基线；
//  - 极致省电与实车探测分离：骑行态（.rideSession）严格只发现并订阅 0x2AC1 档位状态与 0x2AC2 按键
//    （绝不订阅 0x2AC0/0x2AC3/0x2AC4），0x2A19 电量仅在建连 1.8s 后单次避峰读取（零定时轮询）；
//    仅在设置页手动开启「报文采集」验证模式时，才额外发现并订阅/只读 0x18EF 下其他特征并输出原始 Hex 报文。
//

@preconcurrency import CoreBluetooth
import Foundation
import OSLog
#if canImport(UIKit)
import UIKit
#endif

/// Shimano Di2 BLE 服务错误类型。
nonisolated enum Di2ControllerError: Error, Sendable, Equatable {
    case invalidPeripheralUUID
    case bluetoothUnavailable
}

/// Di2 扫描排序、防串连 UUID 过滤与电量字节解析纯逻辑。
nonisolated enum Di2DiscoveryFilter: Sendable {
    static let unavailableRSSISentinel: Int = 127
    static let fallbackSortRSSI: Int = -127

    static func matchesTargetPeripheral(discoveredUUID: UUID, boundUUID: UUID) -> Bool {
        discoveredUUID == boundUUID
    }

    static func normalizedRSSI(_ rawRSSI: Int) -> Int {
        rawRSSI == unavailableRSSISentinel ? fallbackSortRSSI : rawRSSI
    }

    static func sortDiscoveredDevices(_ devices: [DiscoveredDi2Device]) -> [DiscoveredDi2Device] {
        devices.sorted { lhs, rhs in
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

    static func parseBatteryLevel(_ data: Data) -> Int? {
        guard let rawByte = data.first, rawByte <= 100 else { return nil }
        return Int(rawByte)
    }
}

/// Shimano Di2 BLE 连接退避、后台生命周期与状态竞态守卫纯逻辑（供驱动层与单元测试共用）。
nonisolated enum Di2BLEConnectionGuard: Sendable {
    /// 连续连接失败的指数退避阶梯（秒）：1s -> 2s -> 5s。
    static let reconnectBackoffScheduleSeconds: [TimeInterval] = [1.0, 2.0, 5.0]

    enum SessionScope: Sendable, Equatable {
        case none
        case settingsVerification(token: UUID)
        case rideSession(token: UUID)
    }

    struct CentralStateAction: Sendable, Equatable {
        let nextConnectionState: Di2ConnectionState?
        let shouldEmitTelemetry: Bool
        let shouldFinishUserScan: Bool
        let shouldCancelPendingReconnect: Bool
    }

    struct BackgroundTransitionAction: Sendable, Equatable {
        let shouldDisconnectNonRidingSession: Bool
        let shouldStopUserScan: Bool
    }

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

    static func scopeAfterNonRideTerminalEvent(activeScope: SessionScope) -> SessionScope {
        switch activeScope {
        case .rideSession:
            return activeScope
        case .settingsVerification, .none:
            return .none
        }
    }

    static func shouldHandlePeripheralEvent(
        peripheralUUID: UUID,
        activePeripheralUUID: UUID?
    ) -> Bool {
        guard let activePeripheralUUID else { return false }
        return peripheralUUID == activePeripheralUUID
    }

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

    static func reconnectBackoffDelay(forFailureCount failureCount: Int) -> TimeInterval {
        guard failureCount > 0 else { return reconnectBackoffScheduleSeconds[0] }
        let index = min(failureCount - 1, reconnectBackoffScheduleSeconds.count - 1)
        return reconnectBackoffScheduleSeconds[index]
    }

    /// 骑行态严格限定只发现与订阅 `0x2AC1` 档位状态与 `0x2AC2` D-FLY 按键（绝不触碰 `0x2AC0`/`0x2AC3`/`0x2AC4`）；
    /// 非骑行设置页验证态返回 `nil` 以支持按需展开「换挡报文采集」只读特征清单。
    static func targetShimanoCharacteristicUUIDs(isRideSession: Bool) -> [String]? {
        guard isRideSession else { return nil }
        return [
            ShimanoDi2UUIDs.gearStateCharacteristic,
            ShimanoDi2UUIDs.dFlyButtonCharacteristic,
        ]
    }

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

/// 原生 CoreBluetooth Shimano Di2 控制器与电量服务（单实例惰性驱动）。
actor CoreBluetoothDi2Service: Di2ControllerServiceProtocol {
    static let shared = CoreBluetoothDi2Service()

    private var driver: CoreBluetoothDi2Driver?
    private var batteryLevelHandler: (@Sendable (Int, Date) -> Void)?

    init() {}

    /// 诊断与单测用：验证未绑定且未手动扫描前从未实例化 `CBCentralManager`。
    var hasInitializedCentralManager: Bool {
        driver != nil
    }

    func startScanning() async -> AsyncStream<[DiscoveredDi2Device]> {
        let driver = ensureDriver()
        return driver.startScanning()
    }

    func stopScanning() async {
        guard let driver else { return }
        driver.stopScanning()
    }

    func connect(to device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample> {
        try await connect(to: device, sessionToken: UUID())
    }

    func connect(
        to device: Di2DeviceBinding,
        sessionToken: UUID
    ) async throws -> AsyncStream<Di2TelemetrySample> {
        guard let targetUUID = UUID(uuidString: device.peripheralUUID) else {
            throw Di2ControllerError.invalidPeripheralUUID
        }
        let driver = ensureDriver()
        return driver.startConnection(
            targetUUID: targetUUID,
            binding: device,
            isRideSession: false,
            sessionToken: sessionToken
        )
    }

    func startSessionMonitoring(for device: Di2DeviceBinding) async throws -> AsyncStream<Di2TelemetrySample> {
        guard let targetUUID = UUID(uuidString: device.peripheralUUID) else {
            throw Di2ControllerError.invalidPeripheralUUID
        }
        let driver = ensureDriver()
        return driver.startConnection(
            targetUUID: targetUUID,
            binding: device,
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

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) async {
        batteryLevelHandler = handler
        driver?.setBatteryLevelHandler(handler)
    }

    func readBatteryLevel() async -> Int? {
        guard let driver else { return nil }
        return await driver.readBatteryLevel()
    }

    func currentConnectionState() async -> Di2ConnectionState {
        guard let driver else { return .disconnected }
        return await driver.currentConnectionState()
    }

    func setRawTelemetryProbeEnabled(_ enabled: Bool) async {
        guard let driver else { return }
        await driver.setRawTelemetryProbeEnabled(enabled)
    }

    /// App 退至后台时的驱动层纵深兜底入口（供系统通知与单元测试直接验证）。
    func handleApplicationDidEnterBackground() async {
        guard let driver else { return }
        await driver.handleApplicationDidEnterBackgroundAndWait()
    }

    /// 诊断与单元测试用：查询当前驱动层连接作用域。
    var activeSessionScopeForTesting: Di2BLEConnectionGuard.SessionScope {
        get async {
            guard let driver else { return .none }
            return await driver.activeSessionScope()
        }
    }

    /// 诊断与单元测试用：模拟非骑行态连接失败或外设自休眠断开后清零 `connectionMode`。
    func simulateNonRideTerminalDisconnectForTesting() async {
        guard let driver else { return }
        await driver.simulateNonRideTerminalDisconnectForTesting()
    }

    /// 诊断与单元测试用：模拟 `0x2AC1` 5Hz 原始档位通知，直接走驱动层 `bleQueue` 变化去重管道。
    func simulateGearNotificationForTesting(_ data: Data, at timestamp: Date = Date()) async {
        guard let driver else { return }
        await driver.simulateGearNotificationForTesting(data, at: timestamp)
    }

    private func ensureDriver() -> CoreBluetoothDi2Driver {
        if let driver {
            return driver
        }
        let created = CoreBluetoothDi2Driver(batteryLevelHandler: batteryLevelHandler)
        driver = created
        return created
    }
}

// MARK: - 串行队列封闭的 CoreBluetooth Di2 驱动实现

private nonisolated final class CoreBluetoothDi2Driver: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "BLEDi2")

    private static let shimanoServiceUUID = CBUUID(string: ShimanoDi2UUIDs.shimanoService)
    private static let gearStateCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.gearStateCharacteristic)
    private static let buttonCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.dFlyButtonCharacteristic)
    private static let batteryServiceUUID = CBUUID(string: ShimanoDi2UUIDs.batteryService)
    private static let batteryLevelCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.batteryLevelCharacteristic)
    /// 延后首次主动读电量时长（秒），避开 GATT 握手与 Bonding 射频峰值压降。
    private static let initialBatteryReadDelaySeconds: TimeInterval = 1.8

    private enum ConnectionMode {
        case none
        case settingsVerification(targetUUID: UUID, binding: Di2DeviceBinding, sessionToken: UUID)
        case rideSession(targetUUID: UUID, binding: Di2DeviceBinding, sessionToken: UUID)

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

        var sessionScope: Di2BLEConnectionGuard.SessionScope {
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

    private let bleQueue = DispatchQueue(label: "com.aaron.VeloPro.ble.di2", qos: .userInitiated)
    private var centralManager: CBCentralManager!

    private var connectionMode: ConnectionMode = .none
    private var connectionState: Di2ConnectionState = .disconnected
    private var isUserScanning = false
    private var isTargetReconnectScanning = false
    private var isRawTelemetryProbeEnabled = false
    private var hasConnectedOnceInCurrentSession = false
    private var consecutiveConnectFailureCount = 0
    private var pendingReconnectWorkItem: DispatchWorkItem?
    private var pendingBatteryReadWorkItem: DispatchWorkItem?
    private var backgroundObserver: (any NSObjectProtocol)?

    private var activePeripheral: CBPeripheral?
    private var gearStateCharacteristic: CBCharacteristic?
    private var buttonCharacteristic: CBCharacteristic?
    private var batteryLevelCharacteristic: CBCharacteristic?
    private var shimanoCharacteristics: [CBCharacteristic] = []
    private var subscribedProbeCharacteristics: [CBCharacteristic] = []

    private var latestBatteryLevel: Int?
    private var batterySmoother = CadenceBatteryLevelSmoother()
    private var buttonParser = ShimanoDi2ButtonParser()
    private var gearDeduplicator = ShimanoDi2GearDeduplicator()
    private var discoveredDevices: [String: DiscoveredDi2Device] = [:]

    private var scanStreamToken: UUID?
    private var scanContinuation: AsyncStream<[DiscoveredDi2Device]>.Continuation?

    private var telemetryStreamToken: UUID?
    private var telemetryContinuation: AsyncStream<Di2TelemetrySample>.Continuation?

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

    func startScanning() -> AsyncStream<[DiscoveredDi2Device]> {
        let token = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: [DiscoveredDi2Device].self)
        continuation.onTermination = { [weak self] _ in
            guard let driver = self else { return }
            driver.bleQueue.async {
                guard driver.scanStreamToken == token else { return }
                driver.stopUserScanLocked()
            }
        }

        bleQueue.async {
            if !self.connectionMode.isRideSession {
                self.cancelPendingReconnectWorkItemLocked()
                self.cancelPendingBatteryReadWorkItemLocked()
                self.connectionMode = .none
                self.isTargetReconnectScanning = false
                self.isRawTelemetryProbeEnabled = false
                self.hasConnectedOnceInCurrentSession = false
                self.consecutiveConnectFailureCount = 0
                if let existing = self.activePeripheral {
                    self.cancelPeripheralConnectionLocked(existing)
                }
                self.buttonParser.resetBaseline()
                self.gearDeduplicator.reset()
                self.telemetryStreamToken = nil
                self.telemetryContinuation?.finish()
                self.telemetryContinuation = nil
            }

            self.scanContinuation?.finish()
            self.discoveredDevices.removeAll()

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
        binding: Di2DeviceBinding,
        isRideSession: Bool,
        sessionToken: UUID
    ) -> AsyncStream<Di2TelemetrySample> {
        let token = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Di2TelemetrySample.self)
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

            if self.isUserScanning {
                self.stopUserScanLocked()
            }
            self.isTargetReconnectScanning = false

            // 骑行模式强制关闭额外特征探测，保持极致省电
            if isRideSession {
                self.disableRawTelemetryProbeLocked()
            }

            if let existing = self.activePeripheral,
               existing.identifier != targetUUID || existing.state == .connecting {
                self.cancelPeripheralConnectionLocked(existing)
            }

            self.connectionMode = isRideSession
                ? .rideSession(targetUUID: targetUUID, binding: binding, sessionToken: sessionToken)
                : .settingsVerification(targetUUID: targetUUID, binding: binding, sessionToken: sessionToken)
            self.hasConnectedOnceInCurrentSession = false
            self.buttonParser.resetBaseline()
            self.gearDeduplicator.reset()
            self.latestBatteryLevel = nil
            self.batterySmoother.reset(initialStableLevel: binding.lastBatteryLevel)

            self.handlePendingConnectionForCurrentCentralStateLocked()
        }

        return stream
    }

    func setRawTelemetryProbeEnabled(_ enabled: Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                // 骑行进行中绝不允许开启额外特征订阅，防止增加电量消耗
                if self.connectionMode.isRideSession {
                    self.disableRawTelemetryProbeLocked()
                    continuation.resume()
                    return
                }
                if enabled {
                    self.isRawTelemetryProbeEnabled = true
                    self.activateRawTelemetryProbeIfConnectedLocked()
                } else {
                    self.disableRawTelemetryProbeLocked()
                }
                continuation.resume()
            }
        }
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

    func activeSessionScope() async -> Di2BLEConnectionGuard.SessionScope {
        await withCheckedContinuation { (continuation: CheckedContinuation<Di2BLEConnectionGuard.SessionScope, Never>) in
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

    func simulateGearNotificationForTesting(_ data: Data, at timestamp: Date) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                self.ingestGearNotificationLocked(
                    data: data,
                    serviceUUID: Self.shimanoServiceUUID.uuidString,
                    characteristicUUID: Self.gearStateCharacteristicUUID.uuidString,
                    at: timestamp
                )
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

    func currentConnectionState() async -> Di2ConnectionState {
        await withCheckedContinuation { (continuation: CheckedContinuation<Di2ConnectionState, Never>) in
            bleQueue.async {
                continuation.resume(returning: self.connectionState)
            }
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
                connectionState: .bluetoothUnavailable
            )
        case .unknown, .resetting:
            connectionState = .connecting
            emitTelemetryLocked(
                timestamp: Date(),
                connectionState: .connecting
            )
        @unknown default:
            break
        }
    }

    private func initiateTargetedConnectionLocked(to targetUUID: UUID) {
        guard centralManager.state == .poweredOn else { return }

        if let existing = activePeripheral,
           existing.identifier == targetUUID,
           existing.state == .connected {
            connectionState = .connected
            hasConnectedOnceInCurrentSession = true
            buttonParser.resetBaseline()
            gearDeduplicator.reset()
            emitTelemetryLocked(
                timestamp: Date(),
                connectionState: .connected,
                discoveredCharacteristics: currentDiscoveredCharacteristicMetadataLocked()
            )
            if let gearChar = gearStateCharacteristic, !gearChar.isNotifying {
                existing.setNotifyValue(true, for: gearChar)
            }
            if let buttonChar = buttonCharacteristic, !buttonChar.isNotifying {
                existing.setNotifyValue(true, for: buttonChar)
            }
            if isRawTelemetryProbeEnabled && !connectionMode.isRideSession {
                activateRawTelemetryProbeIfConnectedLocked()
            }
            if let batteryChar = batteryLevelCharacteristic {
                scheduleDeferredBatteryReadLocked(for: existing, characteristic: batteryChar)
            } else {
                existing.discoverServices([Self.shimanoServiceUUID, Self.batteryServiceUUID])
            }
            return
        }

        connectionState = .connecting
        emitTelemetryLocked(
            timestamp: Date(),
            connectionState: .connecting
        )

        // 策略 1：优先精确 UUID 系统缓存检索（零盲扫、支持锁屏后台快速重连）
        let knownPeripherals = centralManager.retrievePeripherals(withIdentifiers: [targetUUID])
        if let matched = knownPeripherals.first(where: {
            Di2DiscoveryFilter.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        }) {
            connectMatchedPeripheralLocked(matched)
            return
        }

        // 策略 2：检查系统级已连接 Shimano Di2 外设列表，严格校验唯一 UUID
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: [Self.shimanoServiceUUID])
        if let matched = systemConnected.first(where: {
            Di2DiscoveryFilter.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        }) {
            connectMatchedPeripheralLocked(matched)
            return
        }

        // 策略 3：定向扫描 Shimano Service，并在 didDiscover 严格过滤唯一 boundUUID
        isTargetReconnectScanning = true
        beginCentralScanLocked(allowDuplicates: false)
    }

    private func connectMatchedPeripheralLocked(_ peripheral: CBPeripheral) {
        guard let targetUUID = connectionMode.targetUUID,
              Di2DiscoveryFilter.matchesTargetPeripheral(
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
              Di2DiscoveryFilter.matchesTargetPeripheral(
                  discoveredUUID: peripheral.identifier,
                  boundUUID: targetUUID
              ) else {
            cancelPeripheralConnectionLocked(peripheral)
            return
        }

        let isReconnect = hasConnectedOnceInCurrentSession
        hasConnectedOnceInCurrentSession = true
        consecutiveConnectFailureCount = 0
        cancelPendingReconnectWorkItemLocked()
        cancelPendingBatteryReadWorkItemLocked()
        connectionState = .connected
        buttonParser.resetBaseline()
        gearDeduplicator.reset()

        emitTelemetryLocked(
            timestamp: Date(),
            connectionState: .connected,
            didReconnect: isReconnect
        )

        // 仅发现 Shimano 0x18EF 与标准电池 0x180F，避免多余 GATT 服务发现报文
        peripheral.discoverServices([Self.shimanoServiceUUID, Self.batteryServiceUUID])
    }

    private func beginCentralScanLocked(allowDuplicates: Bool) {
        guard centralManager.state == .poweredOn else { return }
        centralManager.scanForPeripherals(
            withServices: [Self.shimanoServiceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
        )
    }

    private func stopUserScanLocked() {
        isUserScanning = false
        discoveredDevices.removeAll()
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

    private func activateRawTelemetryProbeIfConnectedLocked() {
        guard isRawTelemetryProbeEnabled,
              !connectionMode.isRideSession,
              let peripheral = activePeripheral,
              peripheral.state == .connected else {
            return
        }

        if !shimanoCharacteristics.isEmpty {
            subscribeAndReadProbeCharacteristicsLocked(on: peripheral)
            emitTelemetryLocked(
                timestamp: Date(),
                connectionState: connectionState,
                discoveredCharacteristics: currentDiscoveredCharacteristicMetadataLocked()
            )
        } else {
            peripheral.discoverServices([Self.shimanoServiceUUID, Self.batteryServiceUUID])
        }
    }

    private func subscribeAndReadProbeCharacteristicsLocked(on peripheral: CBPeripheral) {
        guard isRawTelemetryProbeEnabled, !connectionMode.isRideSession else { return }
        for characteristic in shimanoCharacteristics {
            guard characteristic.uuid != Self.buttonCharacteristicUUID,
                  characteristic.uuid != Self.gearStateCharacteristicUUID else {
                continue
            }
            if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                if !characteristic.isNotifying {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
                if !subscribedProbeCharacteristics.contains(where: { $0.uuid == characteristic.uuid }) {
                    subscribedProbeCharacteristics.append(characteristic)
                }
            }
            if characteristic.properties.contains(.read) {
                peripheral.readValue(for: characteristic)
            }
        }
    }

    private func disableRawTelemetryProbeLocked() {
        isRawTelemetryProbeEnabled = false
        if let peripheral = activePeripheral, peripheral.state == .connected {
            for characteristic in subscribedProbeCharacteristics where characteristic.isNotifying {
                peripheral.setNotifyValue(false, for: characteristic)
            }
        }
        subscribedProbeCharacteristics.removeAll()
    }

    private func currentDiscoveredCharacteristicMetadataLocked() -> [Di2DiscoveredCharacteristic]? {
        guard !shimanoCharacteristics.isEmpty else { return nil }
        return shimanoCharacteristics
            .map { characteristic in
                Di2DiscoveredCharacteristic(
                    serviceUUID: characteristic.service?.uuid.uuidString ?? Self.shimanoServiceUUID.uuidString,
                    characteristicUUID: characteristic.uuid.uuidString,
                    propertiesDescription: Self.describeProperties(characteristic.properties)
                )
            }
            .sorted { $0.characteristicUUID < $1.characteristicUUID }
    }

    private static func describeProperties(_ properties: CBCharacteristicProperties) -> String {
        var labels: [String] = []
        if properties.contains(.read) { labels.append("Read") }
        if properties.contains(.notify) { labels.append("Notify") }
        if properties.contains(.indicate) { labels.append("Indicate") }
        if properties.contains(.write) { labels.append("Write") }
        if properties.contains(.writeWithoutResponse) { labels.append("WriteNR") }
        return labels.isEmpty ? "None" : labels.joined(separator: " / ")
    }

    private func cancelPeripheralConnectionLocked(_ peripheral: CBPeripheral) {
        cancelPendingBatteryReadWorkItemLocked()
        if peripheral.state == .connected {
            if let gearChar = gearStateCharacteristic, gearChar.isNotifying {
                peripheral.setNotifyValue(false, for: gearChar)
            }
            if let buttonChar = buttonCharacteristic, buttonChar.isNotifying {
                peripheral.setNotifyValue(false, for: buttonChar)
            }
            if let batteryChar = batteryLevelCharacteristic, batteryChar.isNotifying {
                peripheral.setNotifyValue(false, for: batteryChar)
            }
            for probeChar in subscribedProbeCharacteristics where probeChar.isNotifying {
                peripheral.setNotifyValue(false, for: probeChar)
            }
        }
        peripheral.delegate = nil
        if centralManager.state == .poweredOn || centralManager.state == .resetting {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
            gearStateCharacteristic = nil
            buttonCharacteristic = nil
            batteryLevelCharacteristic = nil
            shimanoCharacteristics.removeAll()
            subscribedProbeCharacteristics.removeAll()
        }
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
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
        delaySeconds: TimeInterval = CoreBluetoothDi2Driver.initialBatteryReadDelaySeconds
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
        let action = Di2BLEConnectionGuard.actionForDidEnterBackground(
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
        isRawTelemetryProbeEnabled = false
        hasConnectedOnceInCurrentSession = false
        consecutiveConnectFailureCount = 0
        activePeripheral = nil
        gearStateCharacteristic = nil
        buttonCharacteristic = nil
        batteryLevelCharacteristic = nil
        shimanoCharacteristics.removeAll()
        subscribedProbeCharacteristics.removeAll()
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
        flushBatteryReadWaitersLocked(with: nil)
        connectionState = .disconnected
        emitTelemetryLocked(
            timestamp: Date(),
            connectionState: .disconnected
        )
    }

    private func performSettingsVerificationDisconnectLocked(matching requestedToken: UUID?) {
        guard Di2BLEConnectionGuard.shouldDisconnectSettingsVerification(
            activeScope: connectionMode.sessionScope,
            requestedToken: requestedToken
        ) else {
            return
        }

        cancelPendingReconnectWorkItemLocked()
        cancelPendingBatteryReadWorkItemLocked()
        disableRawTelemetryProbeLocked()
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

        gearStateCharacteristic = nil
        buttonCharacteristic = nil
        batteryLevelCharacteristic = nil
        shimanoCharacteristics.removeAll()
        subscribedProbeCharacteristics.removeAll()
        latestBatteryLevel = nil
        batterySmoother.reset()
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
        connectionState = isUserScanning ? .scanning : .disconnected

        flushBatteryReadWaitersLocked(with: nil)

        telemetryStreamToken = nil
        telemetryContinuation?.finish()
        telemetryContinuation = nil
    }

    private func performFullPhysicalDisconnectLocked() {
        cancelPendingReconnectWorkItemLocked()
        cancelPendingBatteryReadWorkItemLocked()
        disableRawTelemetryProbeLocked()
        connectionMode = .none
        isTargetReconnectScanning = false
        isUserScanning = false
        hasConnectedOnceInCurrentSession = false
        consecutiveConnectFailureCount = 0
        discoveredDevices.removeAll()

        if centralManager.state == .poweredOn {
            centralManager.stopScan()
        }

        if let peripheral = activePeripheral {
            cancelPeripheralConnectionLocked(peripheral)
        }

        gearStateCharacteristic = nil
        buttonCharacteristic = nil
        batteryLevelCharacteristic = nil
        shimanoCharacteristics.removeAll()
        subscribedProbeCharacteristics.removeAll()
        latestBatteryLevel = nil
        batterySmoother.reset()
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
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
        connectionState: Di2ConnectionState,
        batteryLevel: Int? = nil,
        gearState: Di2GearState? = nil,
        buttonEvents: [Di2ButtonEvent] = [],
        rawFrames: [Di2RawFrame] = [],
        discoveredCharacteristics: [Di2DiscoveredCharacteristic]? = nil,
        didReconnect: Bool = false
    ) {
        let sample = Di2TelemetrySample(
            timestamp: timestamp,
            connectionState: connectionState,
            batteryLevel: batteryLevel,
            gearState: gearState,
            buttonEvents: buttonEvents,
            rawFrames: rawFrames,
            discoveredCharacteristics: discoveredCharacteristics,
            didReconnect: didReconnect
        )
        telemetryContinuation?.yield(sample)
    }

    private func ingestGearNotificationLocked(
        data: Data,
        serviceUUID: String,
        characteristicUUID: String,
        at now: Date
    ) {
        if connectionState != .connected {
            connectionState = .connected
        }
        let changedGear = gearDeduplicator.ingest(data)
        var rawFrames: [Di2RawFrame] = []
        if isRawTelemetryProbeEnabled && !connectionMode.isRideSession {
            rawFrames.append(
                Di2RawFrame(
                    serviceUUID: serviceUUID,
                    characteristicUUID: characteristicUUID,
                    hexString: ShimanoDi2HexFormatter.format(data),
                    timestamp: now
                )
            )
        }
        if changedGear != nil || !rawFrames.isEmpty {
            emitTelemetryLocked(
                timestamp: now,
                connectionState: .connected,
                gearState: changedGear,
                rawFrames: rawFrames
            )
        }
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
            let action = Di2BLEConnectionGuard.actionForCentralState(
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
            gearStateCharacteristic = nil
            buttonCharacteristic = nil
            batteryLevelCharacteristic = nil
            shimanoCharacteristics.removeAll()
            subscribedProbeCharacteristics.removeAll()
            buttonParser.resetBaseline()
            gearDeduplicator.reset()
            flushBatteryReadWaitersLocked(with: nil)
            if action.shouldFinishUserScan {
                isUserScanning = false
                discoveredDevices.removeAll()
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
                    connectionState: .bluetoothUnavailable
                )
            }
        case .resetting:
            let action = Di2BLEConnectionGuard.actionForCentralState(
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
            gearStateCharacteristic = nil
            buttonCharacteristic = nil
            batteryLevelCharacteristic = nil
            shimanoCharacteristics.removeAll()
            subscribedProbeCharacteristics.removeAll()
            buttonParser.resetBaseline()
            gearDeduplicator.reset()
            flushBatteryReadWaitersLocked(with: nil)
            if let nextState = action.nextConnectionState {
                connectionState = nextState
            }
            if action.shouldEmitTelemetry {
                emitTelemetryLocked(
                    timestamp: Date(),
                    connectionState: .connecting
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

        // 1. 设置页主动扫描：按 RSSI 降序输出，绝不自动绑定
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
                resolvedName = "Shimano Di2 (\(uuidString.prefix(4)))"
            }

            let rawRSSI = RSSI.intValue
            let resolvedRSSI: Int
            if rawRSSI == Di2DiscoveryFilter.unavailableRSSISentinel,
               let existing = discoveredDevices[uuidString] {
                resolvedRSSI = existing.rssi
            } else {
                resolvedRSSI = Di2DiscoveryFilter.normalizedRSSI(rawRSSI)
            }

            discoveredDevices[uuidString] = DiscoveredDi2Device(
                peripheralUUID: uuidString,
                name: resolvedName,
                rssi: resolvedRSSI
            )
            let sorted = Di2DiscoveryFilter.sortDiscoveredDevices(Array(discoveredDevices.values))
            scanContinuation?.yield(sorted)
        }

        // 2. 骑行/验证定向扫描：严格校验唯一 boundUUID
        if isTargetReconnectScanning, let targetUUID = connectionMode.targetUUID {
            guard Di2DiscoveryFilter.matchesTargetPeripheral(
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
        Self.logger.warning("BLE Di2 peripheral failed to connect: \(error?.localizedDescription ?? "unknown", privacy: .public)")
        guard Di2BLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard let targetUUID = connectionMode.targetUUID,
              Di2DiscoveryFilter.matchesTargetPeripheral(
                  discoveredUUID: peripheral.identifier,
                  boundUUID: targetUUID
              ) else {
            return
        }

        if connectionMode.isRideSession, central.state == .poweredOn {
            consecutiveConnectFailureCount += 1
            let backoffSeconds = Di2BLEConnectionGuard.reconnectBackoffDelay(
                forFailureCount: consecutiveConnectFailureCount
            )
            connectionState = .connecting
            emitTelemetryLocked(
                timestamp: Date(),
                connectionState: .connecting
            )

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
        guard Di2BLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }

        cancelPendingBatteryReadWorkItemLocked()
        gearStateCharacteristic = nil
        buttonCharacteristic = nil
        batteryLevelCharacteristic = nil
        shimanoCharacteristics.removeAll()
        subscribedProbeCharacteristics.removeAll()
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
        flushBatteryReadWaitersLocked(with: nil)

        if case .rideSession(let targetUUID, _, _) = connectionMode,
           Di2DiscoveryFilter.matchesTargetPeripheral(
               discoveredUUID: peripheral.identifier,
               boundUUID: targetUUID
           ) {
            cancelPendingReconnectWorkItemLocked()
            if central.state == .poweredOn {
                connectionState = .connecting
                emitTelemetryLocked(
                    timestamp: Date(),
                    connectionState: .connecting
                )
                central.connect(peripheral, options: nil)
            } else {
                connectionState = .bluetoothUnavailable
                emitTelemetryLocked(
                    timestamp: Date(),
                    connectionState: .bluetoothUnavailable
                )
            }
        } else {
            clearNonRideSessionAfterTerminalEventLocked()
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard Di2BLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard error == nil, let services = peripheral.services else { return }

        // 优先处理 Shimano 0x18EF，其次标准电池服务 0x180F
        let prioritizedServices = services.sorted { lhs, rhs in
            Self.serviceDiscoveryPriority(lhs.uuid) < Self.serviceDiscoveryPriority(rhs.uuid)
        }
        for service in prioritizedServices {
            if service.uuid == Self.shimanoServiceUUID {
                let targetCBUUIDs = Di2BLEConnectionGuard
                    .targetShimanoCharacteristicUUIDs(isRideSession: connectionMode.isRideSession)?
                    .map { CBUUID(string: $0) }
                peripheral.discoverCharacteristics(targetCBUUIDs, for: service)
            } else if service.uuid == Self.batteryServiceUUID {
                peripheral.discoverCharacteristics([Self.batteryLevelCharacteristicUUID], for: service)
            }
        }
    }

    private static func serviceDiscoveryPriority(_ uuid: CBUUID) -> Int {
        if uuid == shimanoServiceUUID { return 0 }
        if uuid == batteryServiceUUID { return 1 }
        return 2
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
        guard Di2BLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard error == nil, let characteristics = service.characteristics else { return }

        if service.uuid == Self.shimanoServiceUUID {
            shimanoCharacteristics = characteristics
            for characteristic in characteristics {
                if characteristic.uuid == Self.buttonCharacteristicUUID {
                    buttonCharacteristic = characteristic
                    if !characteristic.isNotifying {
                        peripheral.setNotifyValue(true, for: characteristic)
                    }
                } else if characteristic.uuid == Self.gearStateCharacteristicUUID {
                    gearStateCharacteristic = characteristic
                    if !characteristic.isNotifying {
                        peripheral.setNotifyValue(true, for: characteristic)
                    }
                }
            }
            if isRawTelemetryProbeEnabled && !connectionMode.isRideSession {
                subscribeAndReadProbeCharacteristicsLocked(on: peripheral)
            }
            emitTelemetryLocked(
                timestamp: Date(),
                connectionState: connectionState,
                discoveredCharacteristics: currentDiscoveredCharacteristicMetadataLocked()
            )
        } else if service.uuid == Self.batteryServiceUUID {
            for characteristic in characteristics where characteristic.uuid == Self.batteryLevelCharacteristicUUID {
                batteryLevelCharacteristic = characteristic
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
        guard Di2BLEConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        let now = Date()

        if characteristic.uuid == Self.buttonCharacteristicUUID {
            if connectionState != .connected {
                connectionState = .connected
            }
            let events = buttonParser.parse(data, at: now)
            var rawFrames: [Di2RawFrame] = []
            if isRawTelemetryProbeEnabled && !connectionMode.isRideSession {
                rawFrames.append(
                    Di2RawFrame(
                        serviceUUID: characteristic.service?.uuid.uuidString ?? Self.shimanoServiceUUID.uuidString,
                        characteristicUUID: characteristic.uuid.uuidString,
                        hexString: ShimanoDi2HexFormatter.format(data),
                        timestamp: now
                    )
                )
            }
            if !events.isEmpty || !rawFrames.isEmpty {
                emitTelemetryLocked(
                    timestamp: now,
                    connectionState: .connected,
                    buttonEvents: events,
                    rawFrames: rawFrames
                )
            }
        } else if characteristic.uuid == Self.gearStateCharacteristicUUID {
            ingestGearNotificationLocked(
                data: data,
                serviceUUID: characteristic.service?.uuid.uuidString ?? Self.shimanoServiceUUID.uuidString,
                characteristicUUID: characteristic.uuid.uuidString,
                at: now
            )
        } else if characteristic.uuid == Self.batteryLevelCharacteristicUUID {
            guard let rawLevel = Di2DiscoveryFilter.parseBatteryLevel(data),
                  let smoothed = batterySmoother.ingest(rawLevel, at: now) else { return }
            latestBatteryLevel = smoothed.smoothedLevel
            flushBatteryReadWaitersLocked(with: smoothed.smoothedLevel)
            if smoothed.didChangeDisplayLevel || smoothed.shouldPersist {
                batteryLevelHandler?(smoothed.smoothedLevel, now)
                emitTelemetryLocked(
                    timestamp: now,
                    connectionState: connectionState,
                    batteryLevel: smoothed.smoothedLevel
                )
            }
        } else if isRawTelemetryProbeEnabled && !connectionMode.isRideSession {
            let frame = Di2RawFrame(
                serviceUUID: characteristic.service?.uuid.uuidString ?? Self.shimanoServiceUUID.uuidString,
                characteristicUUID: characteristic.uuid.uuidString,
                hexString: ShimanoDi2HexFormatter.format(data),
                timestamp: now
            )
            emitTelemetryLocked(
                timestamp: now,
                connectionState: connectionState,
                rawFrames: [frame]
            )
        }
    }
}

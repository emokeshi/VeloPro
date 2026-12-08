//
//  CoreBluetoothDi2Service.swift
//  VeloPro
//
//  Shimano 105 Di2（RD-R7150 / ST-R7170）CoreBluetooth 服务：
//  - 惰性初始化 CBCentralManager，骑行与定向验证按 boundUUID 过滤；
//  - 非 .rideSession 态退后台立即停扫、取消任务、断开外设并清零 connectionMode；
//  - .rideSession 保持保活与指数退避重连（1s -> 2s -> 5s），重连时重置按键解析基线；
//  - 仅订阅 0x2AC1 实时档位与 0x2AC2 按键特征，0x2A19 主电池在建连 1.8s 后单次避峰直读。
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

    /// 读取当前已发现的所有次级 `0x180F` 电池服务（如无线手变）的最新电量列表（%）。
    func currentSecondaryBatteryLevels() async -> [Int] {
        guard let driver else { return [] }
        return await driver.currentSecondaryBatteryLevels()
    }

    func currentConnectionState() async -> Di2ConnectionState {
        guard let driver else { return .disconnected }
        return await driver.currentConnectionState()
    }

    /// App 退至后台时的驱动层纵深兜底入口（供系统通知与单元测试直接验证）。
    func handleApplicationDidEnterBackground() async {
        guard let driver else { return }
        await driver.handleApplicationDidEnterBackgroundAndWait()
    }

    /// 诊断与单元测试用：查询当前驱动层连接作用域。
    var activeSessionScopeForTesting: BLEDeviceConnectionGuard.SessionScope {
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

    /// 诊断与单元测试用：模拟 `0x2A19` 主电池原始报文，验证直读更新无平滑卡滞。
    func simulateBatteryValueForTesting(_ data: Data, at timestamp: Date = Date()) async {
        guard let driver else { return }
        await driver.simulateBatteryValueForTesting(data, at: timestamp)
    }

    /// 诊断与单元测试用：模拟次级 `0x180F` 手柄电池报文，验证主/次级电池分离保留不覆盖主电池。
    func simulateSecondaryBatteryValueForTesting(_ data: Data, serviceIndex: Int = 1, at timestamp: Date = Date()) async {
        guard let driver else { return }
        await driver.simulateSecondaryBatteryValueForTesting(data, serviceIndex: serviceIndex, at: timestamp)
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
    private static let targetScanServiceCBUUIDs: [CBUUID] = ShimanoDi2UUIDs.targetScanServiceUUIDs.map {
        CBUUID(string: $0)
    }
    private static let gearStateCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.gearStateCharacteristic)
    private static let buttonCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.dFlyButtonCharacteristic)
    private static let batteryServiceUUID = CBUUID(string: ShimanoDi2UUIDs.batteryService)
    private static let batteryLevelCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.batteryLevelCharacteristic)
    /// Di2 电池读取策略（统一收口至 BLEDeviceConnectionGuard.BatteryReadPolicy）。
    private static let batteryReadPolicy = BLEDeviceConnectionGuard.BatteryReadPolicy.directPrimary
    /// `0x2AC2` / `0x2AC1` 订阅若因重连或设置页首次 Bonding 瞬时加密未完成报错，最多自动重试次数与间隔。
    private static let maxNotifyRetryCount: Int = 3
    private static let notifyRetryDelaySeconds: TimeInterval = 0.8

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

        var sessionScope: BLEDeviceConnectionGuard.SessionScope {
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
    private var hasConnectedOnceInCurrentSession = false
    private var consecutiveConnectFailureCount = 0
    private var pendingReconnectWorkItem: DispatchWorkItem?
    private var pendingBatteryReadWorkItem: DispatchWorkItem?
    private var pendingNotifyRetryWorkItems: [CBUUID: DispatchWorkItem] = [:]
    private var notifyRetryCounts: [CBUUID: Int] = [:]
    private var backgroundObserver: (any NSObjectProtocol)?

    private var activePeripheral: CBPeripheral?
    private var gearStateCharacteristic: CBCharacteristic?
    private var buttonCharacteristic: CBCharacteristic?
    private var primaryBatteryService: CBService?
    private var batteryLevelCharacteristic: CBCharacteristic?
    private var secondaryBatteryServices: [CBService] = []
    private var secondaryBatteryCharacteristics: [ObjectIdentifier: CBCharacteristic] = [:]
    private var secondaryBatteryLevelsByKey: [String: Int] = [:]
    private var pendingSecondaryBatteryReadWorkItems: [ObjectIdentifier: DispatchWorkItem] = [:]

    private var latestBatteryLevel: Int?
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
        for workItem in pendingNotifyRetryWorkItems.values {
            workItem.cancel()
        }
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
            self.cancelPendingNotifyRetriesLocked()
            self.consecutiveConnectFailureCount = 0
            self.telemetryContinuation?.finish()
            self.telemetryStreamToken = token
            self.telemetryContinuation = continuation

            if self.isUserScanning {
                self.stopUserScanLocked()
            }
            self.isTargetReconnectScanning = false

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

    func activeSessionScope() async -> BLEDeviceConnectionGuard.SessionScope {
        await withCheckedContinuation { (continuation: CheckedContinuation<BLEDeviceConnectionGuard.SessionScope, Never>) in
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
                    at: timestamp
                )
                continuation.resume()
            }
        }
    }

    func simulateBatteryValueForTesting(_ data: Data, at timestamp: Date) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                self.ingestBatteryValueLocked(
                    data: data,
                    at: timestamp
                )
                continuation.resume()
            }
        }
    }

    func simulateSecondaryBatteryValueForTesting(_ data: Data, serviceIndex: Int, at timestamp: Date) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                self.ingestSecondaryBatteryValueLocked(
                    serviceKey: "secondary-\(max(1, serviceIndex))",
                    data: data,
                    at: timestamp
                )
                continuation.resume()
            }
        }
    }

    func currentSecondaryBatteryLevels() async -> [Int] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[Int], Never>) in
            bleQueue.async {
                continuation.resume(returning: self.sortedSecondaryBatteryLevelsLocked())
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

                self.bleQueue.asyncAfter(deadline: .now() + Self.batteryReadPolicy.readTimeoutSeconds) { [weak driver = self] in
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
                connectionState: .connected
            )
            if let gearChar = gearStateCharacteristic, !gearChar.isNotifying {
                existing.setNotifyValue(true, for: gearChar)
            }
            if let buttonChar = buttonCharacteristic, !buttonChar.isNotifying {
                existing.setNotifyValue(true, for: buttonChar)
            }
            if gearStateCharacteristic == nil || buttonCharacteristic == nil || batteryLevelCharacteristic == nil {
                existing.discoverServices([Self.shimanoServiceUUID, Self.batteryServiceUUID])
            }
            if let batteryChar = batteryLevelCharacteristic {
                scheduleDeferredBatteryReadLocked(for: existing, characteristic: batteryChar)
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
            BLEDeviceConnectionGuard.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        }) {
            connectMatchedPeripheralLocked(matched)
            return
        }

        // 策略 2：检查系统级已连接 Shimano Di2 外设列表，严格校验唯一 UUID
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: Self.targetScanServiceCBUUIDs)
        if let matched = systemConnected.first(where: {
            BLEDeviceConnectionGuard.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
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
              BLEDeviceConnectionGuard.matchesTargetPeripheral(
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
              BLEDeviceConnectionGuard.matchesTargetPeripheral(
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
        primaryBatteryService = nil
        batteryLevelCharacteristic = nil
        secondaryBatteryServices.removeAll()
        secondaryBatteryCharacteristics.removeAll()
        secondaryBatteryLevelsByKey.removeAll()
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
            withServices: Self.targetScanServiceCBUUIDs,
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

    private func cancelPeripheralConnectionLocked(_ peripheral: CBPeripheral) {
        cancelPendingBatteryReadWorkItemLocked()
        cancelPendingNotifyRetriesLocked()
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
            for secChar in secondaryBatteryCharacteristics.values where secChar.isNotifying {
                peripheral.setNotifyValue(false, for: secChar)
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
            primaryBatteryService = nil
            batteryLevelCharacteristic = nil
            secondaryBatteryServices.removeAll()
            secondaryBatteryCharacteristics.removeAll()
            secondaryBatteryLevelsByKey.removeAll()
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
        for workItem in pendingSecondaryBatteryReadWorkItems.values {
            workItem.cancel()
        }
        pendingSecondaryBatteryReadWorkItems.removeAll()
    }

    private func cancelPendingNotifyRetriesLocked() {
        for workItem in pendingNotifyRetryWorkItems.values {
            workItem.cancel()
        }
        pendingNotifyRetryWorkItems.removeAll()
        notifyRetryCounts.removeAll()
    }

    private func scheduleDeferredBatteryReadLocked(
        for peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        delaySeconds: TimeInterval = CoreBluetoothDi2Driver.batteryReadPolicy.initialReadDelaySeconds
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

    private func scheduleDeferredSecondaryBatteryReadLocked(
        for peripheral: CBPeripheral,
        service: CBService,
        characteristic: CBCharacteristic,
        delaySeconds: TimeInterval = CoreBluetoothDi2Driver.batteryReadPolicy.initialReadDelaySeconds
    ) {
        let serviceID = ObjectIdentifier(service)
        pendingSecondaryBatteryReadWorkItems[serviceID]?.cancel()
        let expectedScope = connectionMode.sessionScope
        let peripheralUUID = peripheral.identifier
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSecondaryBatteryReadWorkItems.removeValue(forKey: serviceID)
            guard self.connectionMode.sessionScope == expectedScope,
                  self.centralManager.state == .poweredOn,
                  let active = self.activePeripheral,
                  active.identifier == peripheralUUID,
                  active.state == .connected,
                  let targetChar = self.secondaryBatteryCharacteristics[serviceID] else {
                return
            }
            active.readValue(for: targetChar)
        }
        pendingSecondaryBatteryReadWorkItems[serviceID] = workItem
        bleQueue.asyncAfter(deadline: .now() + delaySeconds, execute: workItem)
    }

    private func handleApplicationDidEnterBackgroundLocked() {
        let action = BLEDeviceConnectionGuard.actionForDidEnterBackground(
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
        cancelPendingNotifyRetriesLocked()
        connectionMode = .none
        isTargetReconnectScanning = false
        hasConnectedOnceInCurrentSession = false
        consecutiveConnectFailureCount = 0
        activePeripheral = nil
        gearStateCharacteristic = nil
        buttonCharacteristic = nil
        primaryBatteryService = nil
        batteryLevelCharacteristic = nil
        secondaryBatteryServices.removeAll()
        secondaryBatteryCharacteristics.removeAll()
        secondaryBatteryLevelsByKey.removeAll()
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
        guard BLEDeviceConnectionGuard.shouldDisconnectSettingsVerification(
            activeScope: connectionMode.sessionScope,
            requestedToken: requestedToken
        ) else {
            return
        }

        cancelPendingReconnectWorkItemLocked()
        cancelPendingBatteryReadWorkItemLocked()
        cancelPendingNotifyRetriesLocked()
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
        primaryBatteryService = nil
        batteryLevelCharacteristic = nil
        secondaryBatteryServices.removeAll()
        secondaryBatteryCharacteristics.removeAll()
        secondaryBatteryLevelsByKey.removeAll()
        latestBatteryLevel = nil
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
        cancelPendingNotifyRetriesLocked()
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
        primaryBatteryService = nil
        batteryLevelCharacteristic = nil
        secondaryBatteryServices.removeAll()
        secondaryBatteryCharacteristics.removeAll()
        secondaryBatteryLevelsByKey.removeAll()
        latestBatteryLevel = nil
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

    private func sortedSecondaryBatteryLevelsLocked() -> [Int] {
        secondaryBatteryLevelsByKey
            .sorted { $0.key < $1.key }
            .map(\.value)
    }

    private func emitTelemetryLocked(
        timestamp: Date,
        connectionState: Di2ConnectionState,
        batteryLevel: Int? = nil,
        gearState: Di2GearState? = nil,
        buttonEvents: [Di2ButtonEvent] = [],
        didReconnect: Bool = false
    ) {
        let sample = Di2TelemetrySample(
            timestamp: timestamp,
            connectionState: connectionState,
            batteryLevel: batteryLevel,
            secondaryBatteryLevels: sortedSecondaryBatteryLevelsLocked(),
            gearState: gearState,
            buttonEvents: buttonEvents,
            didReconnect: didReconnect
        )
        telemetryContinuation?.yield(sample)
    }

    private func ingestGearNotificationLocked(
        data: Data,
        at now: Date
    ) {
        if connectionState != .connected {
            connectionState = .connected
        }
        guard let changedGear = gearDeduplicator.ingest(data) else {
            return
        }
        emitTelemetryLocked(
            timestamp: now,
            connectionState: .connected,
            gearState: changedGear
        )
    }

    private func ingestBatteryValueLocked(
        data: Data,
        at now: Date
    ) {
        guard let rawLevel = BLEDeviceConnectionGuard.parseBatteryLevel(data) else { return }
        latestBatteryLevel = rawLevel
        flushBatteryReadWaitersLocked(with: rawLevel)
        batteryLevelHandler?(rawLevel, now)
        emitTelemetryLocked(
            timestamp: now,
            connectionState: connectionState,
            batteryLevel: rawLevel
        )
    }

    private func ingestSecondaryBatteryValueLocked(
        serviceKey: String,
        data: Data,
        at now: Date
    ) {
        guard let rawLevel = BLEDeviceConnectionGuard.parseBatteryLevel(data) else { return }
        secondaryBatteryLevelsByKey[serviceKey] = rawLevel
        emitTelemetryLocked(
            timestamp: now,
            connectionState: connectionState,
            batteryLevel: nil
        )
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
            let action = BLEDeviceConnectionGuard.actionForCentralState(
                central.state,
                hasTargetConnection: connectionMode.targetUUID != nil,
                isUserScanning: isUserScanning,
                unavailableState: Di2ConnectionState.bluetoothUnavailable,
                connectingState: Di2ConnectionState.connecting
            )
            if action.shouldCancelPendingReconnect {
                cancelPendingReconnectWorkItemLocked()
            }
            cancelPendingBatteryReadWorkItemLocked()
            cancelPendingNotifyRetriesLocked()
            consecutiveConnectFailureCount = 0
            isTargetReconnectScanning = false
            activePeripheral?.delegate = nil
            activePeripheral = nil
            gearStateCharacteristic = nil
            buttonCharacteristic = nil
            primaryBatteryService = nil
            batteryLevelCharacteristic = nil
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
            let action = BLEDeviceConnectionGuard.actionForCentralState(
                .resetting,
                hasTargetConnection: connectionMode.targetUUID != nil,
                isUserScanning: isUserScanning,
                unavailableState: Di2ConnectionState.bluetoothUnavailable,
                connectingState: Di2ConnectionState.connecting
            )
            if action.shouldCancelPendingReconnect {
                cancelPendingReconnectWorkItemLocked()
            }
            cancelPendingBatteryReadWorkItemLocked()
            cancelPendingNotifyRetriesLocked()
            consecutiveConnectFailureCount = 0
            isTargetReconnectScanning = false
            activePeripheral?.delegate = nil
            activePeripheral = nil
            gearStateCharacteristic = nil
            buttonCharacteristic = nil
            primaryBatteryService = nil
            batteryLevelCharacteristic = nil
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

            let resolvedRSSI = BLEDeviceConnectionGuard.resolvedDiscoveredRSSI(
                rawRSSI: RSSI.intValue,
                existingRSSI: discoveredDevices[uuidString]?.rssi
            )

            let sorted = BLEDeviceConnectionGuard.upsertAndSortDiscovered(
                DiscoveredDi2Device(
                    peripheralUUID: uuidString,
                    name: resolvedName,
                    rssi: resolvedRSSI
                ),
                in: &discoveredDevices
            )
            scanContinuation?.yield(sorted)
        }

        // 2. 骑行/验证定向扫描：严格校验唯一 boundUUID
        if isTargetReconnectScanning, let targetUUID = connectionMode.targetUUID {
            guard BLEDeviceConnectionGuard.matchesTargetPeripheral(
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
        guard BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard let targetUUID = connectionMode.targetUUID,
              BLEDeviceConnectionGuard.matchesTargetPeripheral(
                  discoveredUUID: peripheral.identifier,
                  boundUUID: targetUUID
              ) else {
            return
        }

        if connectionMode.isRideSession, central.state == .poweredOn {
            consecutiveConnectFailureCount += 1
            let backoffSeconds = BLEDeviceConnectionGuard.reconnectBackoffDelay(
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
        guard BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }

        cancelPendingBatteryReadWorkItemLocked()
        cancelPendingNotifyRetriesLocked()
        gearStateCharacteristic = nil
        buttonCharacteristic = nil
        primaryBatteryService = nil
        batteryLevelCharacteristic = nil
        secondaryBatteryServices.removeAll()
        secondaryBatteryCharacteristics.removeAll()
        secondaryBatteryLevelsByKey.removeAll()
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
        flushBatteryReadWaitersLocked(with: nil)

        if case .rideSession(let targetUUID, _, _) = connectionMode,
           BLEDeviceConnectionGuard.matchesTargetPeripheral(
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
        guard BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard error == nil, let services = peripheral.services else { return }

        // 优先处理 Shimano 0x18EF，其次保留全部发现的标准电池服务 0x180F（区分主电池与次级手变电池列表）
        let prioritizedServices = services.sorted { lhs, rhs in
            Self.serviceDiscoveryPriority(lhs.uuid) < Self.serviceDiscoveryPriority(rhs.uuid)
        }
        let batteryServices = prioritizedServices.filter { $0.uuid == Self.batteryServiceUUID }
        let selectedPrimaryBatteryService = batteryServices.first(where: { $0.isPrimary }) ?? batteryServices.first
        primaryBatteryService = selectedPrimaryBatteryService
        secondaryBatteryServices = batteryServices.filter { service in
            guard let selectedPrimaryBatteryService else { return false }
            return service !== selectedPrimaryBatteryService
        }

        for service in prioritizedServices {
            if service.uuid == Self.shimanoServiceUUID {
                let targetCBUUIDs = ShimanoDi2UUIDs.targetShimanoCharacteristicUUIDs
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
        guard BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        guard error == nil, let characteristics = service.characteristics else { return }

        if service.uuid == Self.shimanoServiceUUID {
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
        } else if service.uuid == Self.batteryServiceUUID {
            let isPrimaryService = primaryBatteryService == nil || service === primaryBatteryService
            for characteristic in characteristics where characteristic.uuid == Self.batteryLevelCharacteristicUUID {
                if isPrimaryService {
                    batteryLevelCharacteristic = characteristic
                    if characteristic.properties.contains(.notify) {
                        peripheral.setNotifyValue(true, for: characteristic)
                    }
                    if characteristic.properties.contains(.read) {
                        scheduleDeferredBatteryReadLocked(for: peripheral, characteristic: characteristic)
                    }
                } else {
                    let serviceID = ObjectIdentifier(service)
                    secondaryBatteryCharacteristics[serviceID] = characteristic
                    if characteristic.properties.contains(.notify) {
                        peripheral.setNotifyValue(true, for: characteristic)
                    }
                    if characteristic.properties.contains(.read) {
                        scheduleDeferredSecondaryBatteryReadLocked(
                            for: peripheral,
                            service: service,
                            characteristic: characteristic
                        )
                    }
                }
                break
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        let charUUID = characteristic.uuid
        guard charUUID == Self.buttonCharacteristicUUID || charUUID == Self.gearStateCharacteristicUUID else {
            return
        }

        if let error {
            Self.logger.warning("BLE Di2 failed to subscribe characteristic \(charUUID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            guard connectionMode.targetUUID != nil,
                  centralManager.state == .poweredOn,
                  peripheral.state == .connected,
                  !characteristic.isNotifying else {
                return
            }
            let currentRetries = notifyRetryCounts[charUUID] ?? 0
            guard currentRetries < Self.maxNotifyRetryCount else { return }
            notifyRetryCounts[charUUID] = currentRetries + 1
            pendingNotifyRetryWorkItems[charUUID]?.cancel()

            let expectedScope = connectionMode.sessionScope
            let peripheralUUID = peripheral.identifier
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingNotifyRetryWorkItems.removeValue(forKey: charUUID)
                guard self.connectionMode.sessionScope == expectedScope,
                      self.centralManager.state == .poweredOn,
                      let active = self.activePeripheral,
                      active.identifier == peripheralUUID,
                      active.state == .connected else {
                    return
                }
                let targetChar: CBCharacteristic? = (charUUID == Self.buttonCharacteristicUUID)
                    ? self.buttonCharacteristic
                    : self.gearStateCharacteristic
                if let targetChar, !targetChar.isNotifying {
                    active.setNotifyValue(true, for: targetChar)
                }
            }
            pendingNotifyRetryWorkItems[charUUID] = workItem
            bleQueue.asyncAfter(deadline: .now() + Self.notifyRetryDelaySeconds, execute: workItem)
            return
        }

        notifyRetryCounts.removeValue(forKey: charUUID)
        pendingNotifyRetryWorkItems[charUUID]?.cancel()
        pendingNotifyRetryWorkItems.removeValue(forKey: charUUID)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(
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
            if !events.isEmpty {
                emitTelemetryLocked(
                    timestamp: now,
                    connectionState: .connected,
                    buttonEvents: events
                )
            }
        } else if characteristic.uuid == Self.gearStateCharacteristicUUID {
            ingestGearNotificationLocked(data: data, at: now)
        } else if characteristic.uuid == Self.batteryLevelCharacteristicUUID {
            let isPrimaryChar: Bool
            if let boundBatteryChar = batteryLevelCharacteristic {
                isPrimaryChar = (boundBatteryChar === characteristic)
            } else if let primaryBatteryService, let charService = characteristic.service {
                isPrimaryChar = (charService === primaryBatteryService)
            } else {
                isPrimaryChar = true
            }

            if isPrimaryChar {
                ingestBatteryValueLocked(data: data, at: now)
            } else if let charService = characteristic.service {
                let secIdx = (secondaryBatteryServices.firstIndex(where: { $0 === charService }) ?? 0) + 1
                ingestSecondaryBatteryValueLocked(
                    serviceKey: "secondary-\(secIdx)",
                    data: data,
                    at: now
                )
            }
        }
    }
}

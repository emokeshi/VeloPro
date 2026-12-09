//
//  CoreBluetoothDi2Service.swift
//  VeloPro
//
//  Shimano 105 Di2（RD-R7150 / ST-R7170）CoreBluetooth 服务：
//  - 底层扫描、15 秒自动停扫、定向回连、退避降频与退后台强制断连全部复用共享 `BLECentralPeripheralCoordinator`；
//  - 本文件仅聚焦 Shimano 0x18EF（0x2AC1 5Hz 档位去重 / 0x2AC2 D-FLY 按键 + Bonding 重试）与多 0x180F 主/次级电池直读。
//

@preconcurrency import CoreBluetooth
import Foundation
import OSLog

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
        await startScanning(timeoutSeconds: BLEDeviceConnectionGuard.userScanTimeoutSeconds)
    }

    func startScanning(timeoutSeconds: TimeInterval) async -> AsyncStream<[DiscoveredDi2Device]> {
        let driver = ensureDriver()
        return driver.startScanning(timeoutSeconds: timeoutSeconds)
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

// MARK: - 复用共享 BLECentralPeripheralCoordinator 的 Di2 协议层驱动

private nonisolated final class CoreBluetoothDi2Driver: BLEPeripheralProfileHandler, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "BLEDi2")

    private static let shimanoServiceUUID = CBUUID(string: ShimanoDi2UUIDs.shimanoService)
    private static let gearStateCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.gearStateCharacteristic)
    private static let buttonCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.dFlyButtonCharacteristic)
    private static let batteryServiceUUID = CBUUID(string: ShimanoDi2UUIDs.batteryService)
    private static let batteryLevelCharacteristicUUID = CBUUID(string: ShimanoDi2UUIDs.batteryLevelCharacteristic)
    private static let batteryReadPolicy = BLEDeviceConnectionGuard.BatteryReadPolicy.directPrimary
    private static let maxNotifyRetryCount: Int = 3
    private static let notifyRetryDelaySeconds: TimeInterval = 0.8

    let logCategory = "BLEDi2"
    let queueLabel = "com.aaron.VeloPro.ble.di2"
    let scanServiceCBUUIDs: [CBUUID] = ShimanoDi2UUIDs.targetScanServiceUUIDs.map { CBUUID(string: $0) }
    let discoverServiceCBUUIDs: [CBUUID] = [
        CoreBluetoothDi2Driver.shimanoServiceUUID,
        CoreBluetoothDi2Driver.batteryServiceUUID,
    ]
    let fallbackDeviceNamePrefix = "Shimano Di2"

    private var coordinator: BLECentralPeripheralCoordinator!
    private var domainConnectionState: Di2ConnectionState = .disconnected
    private var isProtocolVerified = false

    private var gearStateCharacteristic: CBCharacteristic?
    private var buttonCharacteristic: CBCharacteristic?
    private var primaryBatteryService: CBService?
    private var batteryLevelCharacteristic: CBCharacteristic?
    private var secondaryBatteryServices: [CBService] = []
    private var secondaryBatteryCharacteristics: [ObjectIdentifier: CBCharacteristic] = [:]
    private var secondaryBatteryLevelsByKey: [String: Int] = [:]

    private var pendingBatteryReadWorkItem: DispatchWorkItem?
    private var pendingSecondaryBatteryReadWorkItems: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var pendingNotifyRetryWorkItems: [CBUUID: DispatchWorkItem] = [:]
    private var notifyRetryCounts: [CBUUID: Int] = [:]

    private var latestBatteryLevel: Int?
    private var buttonParser = ShimanoDi2ButtonParser()
    private var gearDeduplicator = ShimanoDi2GearDeduplicator()

    private var telemetryStreamToken: UUID?
    private var telemetryContinuation: AsyncStream<Di2TelemetrySample>.Continuation?
    private var batteryLevelHandler: (@Sendable (Int, Date) -> Void)?
    private var pendingBatteryReadWaiters: [(id: UUID, continuation: CheckedContinuation<Int?, Never>)] = []

    init(batteryLevelHandler: (@Sendable (Int, Date) -> Void)?) {
        self.batteryLevelHandler = batteryLevelHandler
        self.coordinator = BLECentralPeripheralCoordinator(handler: self)
    }

    deinit {
        pendingBatteryReadWorkItem?.cancel()
        for workItem in pendingSecondaryBatteryReadWorkItems.values {
            workItem.cancel()
        }
        for workItem in pendingNotifyRetryWorkItems.values {
            workItem.cancel()
        }
    }

    // MARK: - 公开线程安全入口

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) {
        coordinator.performOnQueue {
            self.batteryLevelHandler = handler
        }
    }

    func startScanning(timeoutSeconds: TimeInterval) -> AsyncStream<[DiscoveredDi2Device]> {
        let rawStream = coordinator.startScanning(timeoutSeconds: timeoutSeconds)
        return AsyncStream { continuation in
            let task = Task {
                for await peripherals in rawStream {
                    continuation.yield(
                        peripherals.map {
                            DiscoveredDi2Device(
                                peripheralUUID: $0.peripheralUUID,
                                name: $0.name,
                                rssi: $0.rssi
                            )
                        }
                    )
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func stopScanning() {
        coordinator.stopScanning()
    }

    func startConnection(
        targetUUID: UUID,
        binding: Di2DeviceBinding,
        isRideSession: Bool,
        sessionToken: UUID
    ) -> AsyncStream<Di2TelemetrySample> {
        let streamToken = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Di2TelemetrySample.self)
        continuation.onTermination = { [weak self] _ in
            guard let driver = self else { return }
            driver.coordinator.performOnQueue {
                guard driver.telemetryStreamToken == streamToken else { return }
                driver.telemetryContinuation = nil
                driver.telemetryStreamToken = nil
            }
        }

        coordinator.startConnection(
            targetUUID: targetUUID,
            isRideSession: isRideSession,
            sessionToken: sessionToken
        ) { [weak self] in
            guard let self else { return }
            self.telemetryContinuation?.finish()
            self.telemetryStreamToken = streamToken
            self.telemetryContinuation = continuation
            self.buttonParser.resetBaseline()
            self.gearDeduplicator.reset()
            self.latestBatteryLevel = nil
            self.isProtocolVerified = false
        }

        return stream
    }

    func disconnect() async {
        await coordinator.disconnect()
    }

    func disconnectSettingsVerification(matching requestedToken: UUID?) async {
        await coordinator.disconnectSettingsVerification(matching: requestedToken)
    }

    func handleApplicationDidEnterBackgroundAndWait() async {
        await coordinator.handleApplicationDidEnterBackgroundAndWait()
    }

    func activeSessionScope() async -> BLEDeviceConnectionGuard.SessionScope {
        await coordinator.activeSessionScope()
    }

    func simulateNonRideTerminalDisconnectForTesting() async {
        await coordinator.simulateNonRideTerminalDisconnectForTesting()
    }

    func simulateGearNotificationForTesting(_ data: Data, at timestamp: Date) async {
        await coordinator.performOnQueueAndWait {
            self.ingestGearNotificationLocked(data: data, at: timestamp)
        }
    }

    func simulateBatteryValueForTesting(_ data: Data, at timestamp: Date) async {
        await coordinator.performOnQueueAndWait {
            self.ingestBatteryValueLocked(data: data, at: timestamp)
        }
    }

    func simulateSecondaryBatteryValueForTesting(_ data: Data, serviceIndex: Int, at timestamp: Date) async {
        await coordinator.performOnQueueAndWait {
            self.ingestSecondaryBatteryValueLocked(
                serviceKey: "secondary-\(max(1, serviceIndex))",
                data: data,
                at: timestamp
            )
        }
    }

    func currentSecondaryBatteryLevels() async -> [Int] {
        await coordinator.performOnQueueAndWait {
            self.sortedSecondaryBatteryLevelsLocked()
        }
    }

    func readBatteryLevel() async -> Int? {
        let waiterID = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
            coordinator.performOnQueue {
                guard let peripheral = self.coordinator.activePeripheral,
                      peripheral.state == .connected else {
                    continuation.resume(returning: nil)
                    return
                }
                // 同时触发全部次级手变电池刷新读取
                for secChar in self.secondaryBatteryCharacteristics.values where secChar.properties.contains(.read) {
                    peripheral.readValue(for: secChar)
                }
                guard let batteryChar = self.batteryLevelCharacteristic else {
                    continuation.resume(returning: self.latestBatteryLevel)
                    return
                }

                self.pendingBatteryReadWaiters.append((id: waiterID, continuation: continuation))
                peripheral.readValue(for: batteryChar)

                self.coordinator.bleQueue.asyncAfter(deadline: .now() + Self.batteryReadPolicy.readTimeoutSeconds) { [weak driver = self] in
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
        await coordinator.performOnQueueAndWait {
            Self.mapState(self.coordinator.connectionState)
        }
    }

    // MARK: - BLEPeripheralProfileHandler

    func coordinatorDidPrepareNewConnection(_ coordinator: BLECentralPeripheralCoordinator, isRideSession: Bool) {
        cancelPendingBatteryReadWorkItemLocked()
        cancelPendingNotifyRetriesLocked()
    }

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, didReuseConnectedPeripheral peripheral: CBPeripheral) {
        domainConnectionState = .connected
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
        emitTelemetryLocked(
            timestamp: Date(),
            connectionState: .connected,
            isProtocolVerified: isProtocolVerified
        )
        if let gearChar = gearStateCharacteristic, !gearChar.isNotifying {
            peripheral.setNotifyValue(true, for: gearChar)
        }
        if let buttonChar = buttonCharacteristic, !buttonChar.isNotifying {
            peripheral.setNotifyValue(true, for: buttonChar)
        }
        if gearStateCharacteristic == nil || buttonCharacteristic == nil || batteryLevelCharacteristic == nil {
            peripheral.discoverServices(discoverServiceCBUUIDs)
        }
        if let batteryChar = batteryLevelCharacteristic {
            scheduleDeferredBatteryReadLocked(for: peripheral, characteristic: batteryChar)
        }
        for (serviceID, secChar) in secondaryBatteryCharacteristics {
            if let secService = secondaryBatteryServices.first(where: { ObjectIdentifier($0) == serviceID }),
               secChar.properties.contains(.read) {
                scheduleDeferredSecondaryBatteryReadLocked(
                    for: peripheral,
                    service: secService,
                    characteristic: secChar
                )
            }
        }
    }

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, didConnectPeripheral peripheral: CBPeripheral, isReconnect: Bool) {
        cancelPendingBatteryReadWorkItemLocked()
        cancelPendingNotifyRetriesLocked()
        clearCharacteristicHandlesLocked()
        isProtocolVerified = false
        domainConnectionState = .connected
        buttonParser.resetBaseline()
        gearDeduplicator.reset()

        emitTelemetryLocked(
            timestamp: Date(),
            connectionState: .connected,
            didReconnect: isReconnect,
            isProtocolVerified: false
        )
    }

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, willCancelConnectionFor peripheral: CBPeripheral) {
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
        clearCharacteristicHandlesLocked()
        isProtocolVerified = false
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
    }

    func coordinator(
        _ coordinator: BLECentralPeripheralCoordinator,
        didUpdateConnectionState state: BLECentralConnectionState,
        isReconnect: Bool
    ) {
        let mapped = Self.mapState(state)
        domainConnectionState = mapped
        if mapped != .connected {
            isProtocolVerified = false
        }
        emitTelemetryLocked(
            timestamp: Date(),
            connectionState: mapped,
            didReconnect: isReconnect,
            isProtocolVerified: isProtocolVerified
        )
    }

    func coordinatorDidResetPeripheralState(
        _ coordinator: BLECentralPeripheralCoordinator,
        finishTelemetryStream: Bool,
        clearBatteryHandler: Bool,
        emitDisconnectedTelemetry: Bool
    ) {
        cancelPendingBatteryReadWorkItemLocked()
        cancelPendingNotifyRetriesLocked()
        clearCharacteristicHandlesLocked()
        isProtocolVerified = false
        buttonParser.resetBaseline()
        gearDeduplicator.reset()
        flushBatteryReadWaitersLocked(with: nil)

        if finishTelemetryStream {
            latestBatteryLevel = nil
            domainConnectionState = Self.mapState(coordinator.connectionState)
            telemetryStreamToken = nil
            telemetryContinuation?.finish()
            telemetryContinuation = nil
        } else {
            domainConnectionState = Self.mapState(coordinator.connectionState)
        }

        if clearBatteryHandler {
            batteryLevelHandler = nil
        }

        if emitDisconnectedTelemetry {
            domainConnectionState = .disconnected
            emitTelemetryLocked(
                timestamp: Date(),
                connectionState: .disconnected
            )
        }
    }

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard error == nil, let services = peripheral.services else { return }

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
                let targetCBUUIDs = ShimanoDi2UUIDs.targetShimanoCharacteristicUUIDs.map { CBUUID(string: $0) }
                peripheral.discoverCharacteristics(targetCBUUIDs, for: service)
            } else if service.uuid == Self.batteryServiceUUID {
                peripheral.discoverCharacteristics([Self.batteryLevelCharacteristicUUID], for: service)
            }
        }
    }

    func coordinator(
        _ coordinator: BLECentralPeripheralCoordinator,
        peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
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

    func coordinator(
        _ coordinator: BLECentralPeripheralCoordinator,
        peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        let charUUID = characteristic.uuid
        guard charUUID == Self.buttonCharacteristicUUID || charUUID == Self.gearStateCharacteristicUUID else {
            return
        }

        if let error {
            Self.logger.warning("BLE Di2 failed to subscribe characteristic \(charUUID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            guard coordinator.currentTargetUUIDLocked != nil,
                  coordinator.isCentralPoweredOnLocked,
                  peripheral.state == .connected,
                  !characteristic.isNotifying else {
                return
            }
            let currentRetries = notifyRetryCounts[charUUID] ?? 0
            guard currentRetries < Self.maxNotifyRetryCount else { return }
            notifyRetryCounts[charUUID] = currentRetries + 1
            pendingNotifyRetryWorkItems[charUUID]?.cancel()

            let expectedScope = coordinator.currentSessionScopeLocked
            let peripheralUUID = peripheral.identifier
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingNotifyRetryWorkItems.removeValue(forKey: charUUID)
                guard self.coordinator.currentSessionScopeLocked == expectedScope,
                      self.coordinator.isCentralPoweredOnLocked,
                      let active = self.coordinator.activePeripheral,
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
            coordinator.bleQueue.asyncAfter(deadline: .now() + Self.notifyRetryDelaySeconds, execute: workItem)
            return
        }

        notifyRetryCounts.removeValue(forKey: charUUID)
        pendingNotifyRetryWorkItems[charUUID]?.cancel()
        pendingNotifyRetryWorkItems.removeValue(forKey: charUUID)

        if characteristic.isNotifying && !isProtocolVerified {
            isProtocolVerified = true
            domainConnectionState = .connected
            emitTelemetryLocked(
                timestamp: Date(),
                connectionState: .connected,
                isProtocolVerified: true
            )
        }
    }

    func coordinator(
        _ coordinator: BLECentralPeripheralCoordinator,
        peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        let now = Date()

        if characteristic.uuid == Self.buttonCharacteristicUUID {
            coordinator.markConnectedLocked()
            domainConnectionState = .connected
            isProtocolVerified = true
            let events = buttonParser.parse(data, at: now)
            if !events.isEmpty {
                emitTelemetryLocked(
                    timestamp: now,
                    connectionState: .connected,
                    buttonEvents: events,
                    isProtocolVerified: true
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

    // MARK: - 内部辅助与报文收口

    private static func mapState(_ state: BLECentralConnectionState) -> Di2ConnectionState {
        switch state {
        case .disconnected: .disconnected
        case .scanning: .scanning
        case .connecting: .connecting
        case .connected: .connected
        case .bluetoothUnavailable: .bluetoothUnavailable
        }
    }

    private static func serviceDiscoveryPriority(_ uuid: CBUUID) -> Int {
        if uuid == shimanoServiceUUID { return 0 }
        if uuid == batteryServiceUUID { return 1 }
        return 2
    }

    private func clearCharacteristicHandlesLocked() {
        gearStateCharacteristic = nil
        buttonCharacteristic = nil
        primaryBatteryService = nil
        batteryLevelCharacteristic = nil
        secondaryBatteryServices.removeAll()
        secondaryBatteryCharacteristics.removeAll()
        secondaryBatteryLevelsByKey.removeAll()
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
        pendingBatteryReadWorkItem?.cancel()
        let expectedScope = coordinator.currentSessionScopeLocked
        let peripheralUUID = peripheral.identifier
        let characteristicUUID = characteristic.uuid
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingBatteryReadWorkItem = nil
            guard self.coordinator.currentSessionScopeLocked == expectedScope,
                  self.coordinator.isCentralPoweredOnLocked,
                  let active = self.coordinator.activePeripheral,
                  active.identifier == peripheralUUID,
                  active.state == .connected,
                  let batteryChar = self.batteryLevelCharacteristic,
                  batteryChar.uuid == characteristicUUID else {
                return
            }
            active.readValue(for: batteryChar)
        }
        pendingBatteryReadWorkItem = workItem
        coordinator.bleQueue.asyncAfter(deadline: .now() + delaySeconds, execute: workItem)
    }

    private func scheduleDeferredSecondaryBatteryReadLocked(
        for peripheral: CBPeripheral,
        service: CBService,
        characteristic: CBCharacteristic,
        delaySeconds: TimeInterval = CoreBluetoothDi2Driver.batteryReadPolicy.initialReadDelaySeconds
    ) {
        let serviceID = ObjectIdentifier(service)
        pendingSecondaryBatteryReadWorkItems[serviceID]?.cancel()
        let expectedScope = coordinator.currentSessionScopeLocked
        let peripheralUUID = peripheral.identifier
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSecondaryBatteryReadWorkItems.removeValue(forKey: serviceID)
            guard self.coordinator.currentSessionScopeLocked == expectedScope,
                  self.coordinator.isCentralPoweredOnLocked,
                  let active = self.coordinator.activePeripheral,
                  active.identifier == peripheralUUID,
                  active.state == .connected,
                  let targetChar = self.secondaryBatteryCharacteristics[serviceID] else {
                return
            }
            active.readValue(for: targetChar)
        }
        pendingSecondaryBatteryReadWorkItems[serviceID] = workItem
        coordinator.bleQueue.asyncAfter(deadline: .now() + delaySeconds, execute: workItem)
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
        didReconnect: Bool = false,
        isProtocolVerified: Bool = false
    ) {
        let sample = Di2TelemetrySample(
            timestamp: timestamp,
            connectionState: connectionState,
            batteryLevel: batteryLevel,
            secondaryBatteryLevels: sortedSecondaryBatteryLevelsLocked(),
            gearState: gearState,
            buttonEvents: buttonEvents,
            didReconnect: didReconnect,
            isProtocolVerified: isProtocolVerified
        )
        telemetryContinuation?.yield(sample)
    }

    private func ingestGearNotificationLocked(data: Data, at now: Date) {
        coordinator.markConnectedLocked()
        domainConnectionState = .connected
        isProtocolVerified = true
        guard let changedGear = gearDeduplicator.ingest(data) else {
            return
        }
        emitTelemetryLocked(
            timestamp: now,
            connectionState: .connected,
            gearState: changedGear,
            isProtocolVerified: true
        )
    }

    private func ingestBatteryValueLocked(data: Data, at now: Date) {
        guard let rawLevel = BLEDeviceConnectionGuard.parseBatteryLevel(data) else { return }
        latestBatteryLevel = rawLevel
        flushBatteryReadWaitersLocked(with: rawLevel)
        batteryLevelHandler?(rawLevel, now)
        emitTelemetryLocked(
            timestamp: now,
            connectionState: domainConnectionState,
            batteryLevel: rawLevel,
            isProtocolVerified: isProtocolVerified
        )
    }

    private func ingestSecondaryBatteryValueLocked(serviceKey: String, data: Data, at now: Date) {
        guard let rawLevel = BLEDeviceConnectionGuard.parseBatteryLevel(data) else { return }
        secondaryBatteryLevelsByKey[serviceKey] = rawLevel
        emitTelemetryLocked(
            timestamp: now,
            connectionState: domainConnectionState,
            batteryLevel: nil,
            isProtocolVerified: isProtocolVerified
        )
    }
}

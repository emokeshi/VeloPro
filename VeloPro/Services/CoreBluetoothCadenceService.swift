//
//  CoreBluetoothCadenceService.swift
//  VeloPro
//
//  标准 Bluetooth SIG Cycling Speed and Cadence (0x1816 / 0x2A5B / 0x2A5C) 与 Battery Service (0x180F / 0x2A19) 服务：
//  - 底层扫描、15 秒自动停扫、定向回连、退避降频与退后台强制断连全部复用共享 `BLECentralPeripheralCoordinator`；
//  - 本文件仅聚焦 CSC 曲柄踏频解析、速度模式防呆校验（0x2A5C + 0x2A5B）与 CR2032 平滑电量策略。
//

@preconcurrency import CoreBluetooth
import Foundation

/// BLE 踏频传感器连接错误类型。
nonisolated enum CadenceSensorError: Error, Sendable, Equatable {
    case invalidPeripheralUUID
    case bluetoothUnavailable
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
        windowSize: Int = BLEDeviceConnectionGuard.BatteryReadPolicy.coinCellSmoothed.smoothingWindowSize,
        replacementJumpThreshold: Int = BLEDeviceConnectionGuard.BatteryReadPolicy.coinCellSmoothed.replacementJumpThreshold,
        replacementMinimumLevel: Int = BLEDeviceConnectionGuard.BatteryReadPolicy.coinCellSmoothed.replacementMinimumLevel,
        persistenceCooldownSeconds: TimeInterval = BLEDeviceConnectionGuard.BatteryReadPolicy.coinCellSmoothed.persistenceCooldownSeconds,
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
        await startScanning(timeoutSeconds: BLEDeviceConnectionGuard.userScanTimeoutSeconds)
    }

    func startScanning(timeoutSeconds: TimeInterval) async -> AsyncStream<[DiscoveredCadenceSensor]> {
        let driver = ensureDriver()
        return driver.startScanning(timeoutSeconds: timeoutSeconds)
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
    var activeSessionScopeForTesting: BLEDeviceConnectionGuard.SessionScope {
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

// MARK: - 复用共享 BLECentralPeripheralCoordinator 的 CSC 协议层驱动

private nonisolated final class CoreBluetoothCadenceDriver: BLEPeripheralProfileHandler, @unchecked Sendable {
    private static let cscServiceUUID = CBUUID(string: "1816")
    private static let cscMeasurementCharacteristicUUID = CBUUID(string: "2A5B")
    private static let cscFeatureCharacteristicUUID = CBUUID(string: "2A5C")
    private static let batteryServiceUUID = CBUUID(string: "180F")
    private static let batteryLevelCharacteristicUUID = CBUUID(string: "2A19")
    private static let batteryReadPolicy = BLEDeviceConnectionGuard.BatteryReadPolicy.coinCellSmoothed

    let logCategory = "BLECadence"
    let queueLabel = "com.aaron.VeloPro.ble.cadence"
    let scanServiceCBUUIDs: [CBUUID] = [CoreBluetoothCadenceDriver.cscServiceUUID]
    let discoverServiceCBUUIDs: [CBUUID] = [
        CoreBluetoothCadenceDriver.cscServiceUUID,
        CoreBluetoothCadenceDriver.batteryServiceUUID,
    ]
    let fallbackDeviceNamePrefix = "踏频传感器"

    private var coordinator: BLECentralPeripheralCoordinator!
    private var domainConnectionState: CadenceSensorConnectionState = .disconnected
    private var isProtocolVerified = false

    private var cscMeasurementCharacteristic: CBCharacteristic?
    private var cscFeatureCharacteristic: CBCharacteristic?
    private var batteryLevelCharacteristic: CBCharacteristic?
    private var pendingBatteryReadWorkItem: DispatchWorkItem?
    private var latestBatteryLevel: Int?
    private var batterySmoother = CadenceBatteryLevelSmoother()
    private var cadenceProcessor = CadenceMetricsProcessor()

    private var telemetryStreamToken: UUID?
    private var telemetryContinuation: AsyncStream<CadenceTelemetrySample>.Continuation?
    private var batteryLevelHandler: (@Sendable (Int, Date) -> Void)?
    private var pendingBatteryReadWaiters: [(id: UUID, continuation: CheckedContinuation<Int?, Never>)] = []

    init(batteryLevelHandler: (@Sendable (Int, Date) -> Void)?) {
        self.batteryLevelHandler = batteryLevelHandler
        self.coordinator = BLECentralPeripheralCoordinator(handler: self)
    }

    deinit {
        pendingBatteryReadWorkItem?.cancel()
    }

    // MARK: - 公开线程安全入口

    func setBatteryLevelHandler(_ handler: (@Sendable (Int, Date) -> Void)?) {
        coordinator.performOnQueue {
            self.batteryLevelHandler = handler
        }
    }

    func startScanning(timeoutSeconds: TimeInterval) -> AsyncStream<[DiscoveredCadenceSensor]> {
        let rawStream = coordinator.startScanning(timeoutSeconds: timeoutSeconds)
        return AsyncStream { continuation in
            let task = Task {
                for await peripherals in rawStream {
                    continuation.yield(
                        peripherals.map {
                            DiscoveredCadenceSensor(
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
        binding: CadenceSensorBinding,
        isRideSession: Bool,
        sessionToken: UUID
    ) -> AsyncStream<CadenceTelemetrySample> {
        let streamToken = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: CadenceTelemetrySample.self)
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
            self.latestBatteryLevel = nil
            self.batterySmoother.reset(initialStableLevel: binding.lastBatteryLevel)
            self.cadenceProcessor.reset()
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

    func readBatteryLevel() async -> Int? {
        let waiterID = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
            coordinator.performOnQueue {
                guard let peripheral = self.coordinator.activePeripheral,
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

    func currentConnectionState() async -> CadenceSensorConnectionState {
        await coordinator.performOnQueueAndWait {
            if self.domainConnectionState == .wrongModeSpeedOnly {
                return .wrongModeSpeedOnly
            }
            return Self.mapState(self.coordinator.connectionState)
        }
    }

    func resetCadenceAnchor() {
        coordinator.performOnQueue {
            self.cadenceProcessor.resetAnchorForResumeOrReconnect()
        }
    }

    // MARK: - BLEPeripheralProfileHandler（均在 coordinator.bleQueue 上回调）

    func coordinatorDidPrepareNewConnection(_ coordinator: BLECentralPeripheralCoordinator, isRideSession: Bool) {
        cancelPendingBatteryReadWorkItemLocked()
    }

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, didReuseConnectedPeripheral peripheral: CBPeripheral) {
        domainConnectionState = .connected
        cadenceProcessor.resetAnchorForResumeOrReconnect()
        emitTelemetryLocked(
            timestamp: Date(),
            currentCadence: nil,
            connectionState: .connected,
            batteryLevel: nil,
            isProtocolVerified: isProtocolVerified
        )
        if let cscChar = cscMeasurementCharacteristic, !cscChar.isNotifying {
            peripheral.setNotifyValue(true, for: cscChar)
        }
        if let batteryChar = batteryLevelCharacteristic {
            scheduleDeferredBatteryReadLocked(for: peripheral, characteristic: batteryChar)
        } else {
            peripheral.discoverServices(discoverServiceCBUUIDs)
        }
    }

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, didConnectPeripheral peripheral: CBPeripheral, isReconnect: Bool) {
        cancelPendingBatteryReadWorkItemLocked()
        isProtocolVerified = false
        domainConnectionState = .connected
        cadenceProcessor.resetAnchorForResumeOrReconnect()
        emitTelemetryLocked(
            timestamp: Date(),
            currentCadence: nil,
            connectionState: .connected,
            batteryLevel: nil,
            didReconnect: isReconnect,
            isProtocolVerified: false
        )
    }

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, willCancelConnectionFor peripheral: CBPeripheral) {
        cancelPendingBatteryReadWorkItemLocked()
        if peripheral.state == .connected {
            if let cscChar = cscMeasurementCharacteristic, cscChar.isNotifying {
                peripheral.setNotifyValue(false, for: cscChar)
            }
            if let batteryChar = batteryLevelCharacteristic, batteryChar.isNotifying {
                peripheral.setNotifyValue(false, for: batteryChar)
            }
        }
        cscMeasurementCharacteristic = nil
        cscFeatureCharacteristic = nil
        batteryLevelCharacteristic = nil
        isProtocolVerified = false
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
            currentCadence: nil,
            connectionState: mapped,
            batteryLevel: nil,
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
        cscMeasurementCharacteristic = nil
        cscFeatureCharacteristic = nil
        batteryLevelCharacteristic = nil
        isProtocolVerified = false
        flushBatteryReadWaitersLocked(with: nil)

        if finishTelemetryStream {
            latestBatteryLevel = nil
            batterySmoother.reset()
            cadenceProcessor.reset()
            domainConnectionState = Self.mapState(coordinator.connectionState)
            telemetryStreamToken = nil
            telemetryContinuation?.finish()
            telemetryContinuation = nil
        } else {
            cadenceProcessor.resetAnchorForResumeOrReconnect()
            domainConnectionState = Self.mapState(coordinator.connectionState)
        }

        if clearBatteryHandler {
            batteryLevelHandler = nil
        }

        if emitDisconnectedTelemetry {
            domainConnectionState = .disconnected
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .disconnected,
                batteryLevel: nil
            )
        }
    }

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services {
            if service.uuid == Self.cscServiceUUID {
                peripheral.discoverCharacteristics(
                    [Self.cscMeasurementCharacteristicUUID, Self.cscFeatureCharacteristicUUID],
                    for: service
                )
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
        for characteristic in characteristics {
            if service.uuid == Self.cscServiceUUID {
                if characteristic.uuid == Self.cscMeasurementCharacteristicUUID {
                    cscMeasurementCharacteristic = characteristic
                    peripheral.setNotifyValue(true, for: characteristic)
                } else if characteristic.uuid == Self.cscFeatureCharacteristicUUID {
                    cscFeatureCharacteristic = characteristic
                    if characteristic.properties.contains(.read) {
                        peripheral.readValue(for: characteristic)
                    }
                }
            } else if service.uuid == Self.batteryServiceUUID,
                      characteristic.uuid == Self.batteryLevelCharacteristicUUID {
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

    func coordinator(
        _ coordinator: BLECentralPeripheralCoordinator,
        peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard error == nil,
              characteristic.uuid == Self.cscMeasurementCharacteristicUUID,
              characteristic.isNotifying else {
            return
        }
        // 若外设未暴露 0x2A5C 能力特征，在成功订阅 0x2A5B 后放行协议验证（后续若收到纯速度包仍会立刻切为 .wrongModeSpeedOnly）
        if cscFeatureCharacteristic == nil && domainConnectionState != .wrongModeSpeedOnly {
            isProtocolVerified = true
            domainConnectionState = .connected
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: cadenceProcessor.currentCadence,
                connectionState: .connected,
                batteryLevel: nil,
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

        if characteristic.uuid == Self.cscFeatureCharacteristicUUID {
            guard let feature = BLEDeviceConnectionGuard.parseCSCFeature(data) else { return }
            if feature.wheelSupported && !feature.crankSupported {
                isProtocolVerified = false
                domainConnectionState = .wrongModeSpeedOnly
                emitTelemetryLocked(
                    timestamp: now,
                    currentCadence: nil,
                    connectionState: .wrongModeSpeedOnly,
                    batteryLevel: nil,
                    isProtocolVerified: false
                )
            } else if feature.crankSupported {
                isProtocolVerified = true
                domainConnectionState = .connected
                emitTelemetryLocked(
                    timestamp: now,
                    currentCadence: cadenceProcessor.currentCadence,
                    connectionState: .connected,
                    batteryLevel: nil,
                    isProtocolVerified: true
                )
            }
        } else if characteristic.uuid == Self.cscMeasurementCharacteristicUUID {
            switch BLECSCCadenceParser.parse(data) {
            case .crank(let measurement):
                coordinator.markConnectedLocked()
                domainConnectionState = .connected
                isProtocolVerified = true
                let snapshot = cadenceProcessor.ingest(measurement, at: now)
                emitTelemetryLocked(
                    timestamp: now,
                    currentCadence: snapshot.currentCadence,
                    connectionState: .connected,
                    batteryLevel: nil,
                    crankMeasurement: measurement,
                    isProtocolVerified: true
                )
            case .speedModeOnly:
                isProtocolVerified = false
                domainConnectionState = .wrongModeSpeedOnly
                emitTelemetryLocked(
                    timestamp: now,
                    currentCadence: nil,
                    connectionState: .wrongModeSpeedOnly,
                    batteryLevel: nil,
                    isProtocolVerified: false
                )
            case .malformed:
                break
            }
        } else if characteristic.uuid == Self.batteryLevelCharacteristicUUID {
            guard let rawLevel = BLEDeviceConnectionGuard.parseBatteryLevel(data),
                  let smoothed = batterySmoother.ingest(rawLevel, at: now) else { return }
            latestBatteryLevel = smoothed.smoothedLevel
            flushBatteryReadWaitersLocked(with: smoothed.smoothedLevel)
            if smoothed.didChangeDisplayLevel || smoothed.shouldPersist {
                batteryLevelHandler?(smoothed.smoothedLevel, now)
                emitTelemetryLocked(
                    timestamp: now,
                    currentCadence: cadenceProcessor.currentCadence,
                    connectionState: domainConnectionState,
                    batteryLevel: smoothed.smoothedLevel,
                    isProtocolVerified: isProtocolVerified
                )
            }
        }
    }

    // MARK: - 内部辅助

    private static func mapState(_ state: BLECentralConnectionState) -> CadenceSensorConnectionState {
        switch state {
        case .disconnected: .disconnected
        case .scanning: .scanning
        case .connecting: .connecting
        case .connected: .connected
        case .bluetoothUnavailable: .bluetoothUnavailable
        }
    }

    private func cancelPendingBatteryReadWorkItemLocked() {
        pendingBatteryReadWorkItem?.cancel()
        pendingBatteryReadWorkItem = nil
    }

    private func scheduleDeferredBatteryReadLocked(
        for peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        delaySeconds: TimeInterval = CoreBluetoothCadenceDriver.batteryReadPolicy.initialReadDelaySeconds
    ) {
        cancelPendingBatteryReadWorkItemLocked()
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
        didReconnect: Bool = false,
        isProtocolVerified: Bool = false
    ) {
        let sample = CadenceTelemetrySample(
            timestamp: timestamp,
            currentCadence: currentCadence,
            averageCadence: cadenceProcessor.averageCadence,
            maxCadence: cadenceProcessor.maxCadence,
            connectionState: connectionState,
            batteryLevel: batteryLevel,
            crankMeasurement: crankMeasurement,
            didReconnect: didReconnect,
            isProtocolVerified: isProtocolVerified
        )
        telemetryContinuation?.yield(sample)
    }
}

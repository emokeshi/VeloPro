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

    /// 解析 Bluetooth SIG Battery Level（0x2A19）单字节标准电量（0–100）。
    static func parseBatteryLevel(_ data: Data) -> Int? {
        guard let rawByte = data.first else { return nil }
        return min(100, max(0, Int(rawByte)))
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
        guard let targetUUID = UUID(uuidString: sensor.peripheralUUID) else {
            throw CadenceSensorError.invalidPeripheralUUID
        }
        let driver = ensureDriver()
        return driver.startConnection(
            targetUUID: targetUUID,
            binding: sensor,
            isRideSession: false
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
            isRideSession: true
        )
    }

    func disconnect() async {
        guard let driver else { return }
        await driver.disconnect()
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

    private enum ConnectionMode {
        case none
        case settingsVerification(targetUUID: UUID, binding: CadenceSensorBinding)
        case rideSession(targetUUID: UUID, binding: CadenceSensorBinding)

        var targetUUID: UUID? {
            switch self {
            case .none:
                nil
            case .settingsVerification(let uuid, _), .rideSession(let uuid, _):
                uuid
            }
        }

        var isRideSession: Bool {
            if case .rideSession = self {
                return true
            }
            return false
        }
    }

    private let bleQueue = DispatchQueue(label: "com.aaron.VeloPro.ble.cadence", qos: .userInitiated)
    private var centralManager: CBCentralManager!

    private var connectionMode: ConnectionMode = .none
    private var connectionState: CadenceSensorConnectionState = .disconnected
    private var isUserScanning = false
    private var isTargetReconnectScanning = false
    private var hasConnectedOnceInCurrentSession = false

    private var activePeripheral: CBPeripheral?
    private var cscMeasurementCharacteristic: CBCharacteristic?
    private var batteryLevelCharacteristic: CBCharacteristic?
    private var latestBatteryLevel: Int?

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
                self.connectionMode = .none
                self.isTargetReconnectScanning = false
                self.hasConnectedOnceInCurrentSession = false
                if let existing = self.activePeripheral {
                    self.cancelPeripheralConnectionLocked(existing)
                }
                self.cadenceProcessor.reset()
                self.telemetryStreamToken = nil
                self.telemetryContinuation?.finish()
                self.telemetryContinuation = nil
            }

            self.scanContinuation?.finish()
            self.scanStreamToken = token
            self.scanContinuation = continuation
            self.discoveredSensors.removeAll()
            self.isUserScanning = true

            switch self.centralManager.state {
            case .poweredOn:
                self.beginCentralScanLocked(allowDuplicates: true)
                if self.activePeripheral?.state != .connected && self.activePeripheral?.state != .connecting {
                    self.connectionState = .scanning
                }
            case .poweredOff, .unauthorized, .unsupported:
                self.connectionState = .bluetoothUnavailable
            case .unknown, .resetting:
                if self.activePeripheral?.state != .connected && self.activePeripheral?.state != .connecting {
                    self.connectionState = .scanning
                }
            @unknown default:
                break
            }

            continuation.yield([])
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
        isRideSession: Bool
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
                ? .rideSession(targetUUID: targetUUID, binding: binding)
                : .settingsVerification(targetUUID: targetUUID, binding: binding)
            self.hasConnectedOnceInCurrentSession = false
            self.cadenceProcessor.reset()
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
                existing.readValue(for: batteryChar)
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

    private func performFullPhysicalDisconnectLocked() {
        // 先清空重连意图，再停扫与物理断连，杜绝 didDisconnect 触发二次重连
        connectionMode = .none
        isTargetReconnectScanning = false
        isUserScanning = false
        hasConnectedOnceInCurrentSession = false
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
            isTargetReconnectScanning = false
            activePeripheral?.delegate = nil
            activePeripheral = nil
            cscMeasurementCharacteristic = nil
            batteryLevelCharacteristic = nil
            flushBatteryReadWaitersLocked(with: nil)
            connectionState = .bluetoothUnavailable
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .bluetoothUnavailable,
                batteryLevel: nil
            )
        case .resetting:
            isTargetReconnectScanning = false
            activePeripheral?.delegate = nil
            activePeripheral = nil
            cscMeasurementCharacteristic = nil
            batteryLevelCharacteristic = nil
            flushBatteryReadWaitersLocked(with: nil)
            if connectionMode.targetUUID != nil {
                connectionState = .connecting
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
        guard let targetUUID = connectionMode.targetUUID,
              CadenceDiscoveryFilter.matchesTargetPeripheral(
                  discoveredUUID: peripheral.identifier,
                  boundUUID: targetUUID
              ) else {
            return
        }

        if connectionMode.isRideSession, central.state == .poweredOn {
            connectionState = .connecting
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .connecting,
                batteryLevel: nil
            )
            central.connect(peripheral, options: nil)
        } else {
            connectionState = .disconnected
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .disconnected,
                batteryLevel: nil
            )
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: (any Error)?
    ) {
        cscMeasurementCharacteristic = nil
        batteryLevelCharacteristic = nil
        flushBatteryReadWaitersLocked(with: nil)

        // 仅活跃骑行会话内发生意外断连时，针对唯一 boundUUID 自动重连并重锚；
        // 骑行已结束、放弃或设置页验证会话断连后绝不滞留后台重连，保障传感器正常休眠。
        if case .rideSession(let targetUUID, _) = connectionMode,
           CadenceDiscoveryFilter.matchesTargetPeripheral(
               discoveredUUID: peripheral.identifier,
               boundUUID: targetUUID
           ) {
            cadenceProcessor.resetAnchorForResumeOrReconnect()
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
            activePeripheral = nil
            connectionState = .disconnected
            emitTelemetryLocked(
                timestamp: Date(),
                currentCadence: nil,
                connectionState: .disconnected,
                batteryLevel: nil
            )
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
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
        guard error == nil, let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            if characteristic.uuid == Self.cscMeasurementCharacteristicUUID {
                cscMeasurementCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            } else if characteristic.uuid == Self.batteryLevelCharacteristicUUID {
                batteryLevelCharacteristic = characteristic
                // 连上即读 0–100 准确电量；若传感器支持 Notify 则同步开启实时电量通知
                peripheral.readValue(for: characteristic)
                if characteristic.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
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
            guard let level = CadenceDiscoveryFilter.parseBatteryLevel(data) else { return }
            latestBatteryLevel = level
            flushBatteryReadWaitersLocked(with: level)
            batteryLevelHandler?(level, now)
            emitTelemetryLocked(
                timestamp: now,
                currentCadence: cadenceProcessor.currentCadence,
                connectionState: connectionState,
                batteryLevel: level
            )
        }
    }
}

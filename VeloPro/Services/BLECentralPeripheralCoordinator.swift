//
//  BLECentralPeripheralCoordinator.swift
//  VeloPro
//
//  CoreBluetooth 共享底层连接协调器（踏频 CSC 与 Shimano Di2 共用唯一传输层）：
//  - 统一托管专用串行 bleQueue、CBCentralManager 与退后台零耗电强制断连；
//  - 统一实现扫描流、RSSI 去重排序与 15 秒自动停止扫描超时（杜绝持续空扫与死按钮）；
//  - 统一实现 3 级定向回连（系统缓存 UUID -> 已连接外设 -> 定向过滤扫描）与长周期降频指数退避；
//  - 统一守护 SessionScope（.rideSession / .settingsVerification / .none）与防串连事件过滤。
//

@preconcurrency import CoreBluetooth
import Foundation
import OSLog
#if canImport(UIKit)
import UIKit
#endif

/// 共享底层扫描发现的通用 BLE 外设条目。
nonisolated struct BLEDiscoveredPeripheral: BLEDiscoveredDeviceRepresentable, Sendable, Equatable {
    let peripheralUUID: String
    let name: String
    let rssi: Int
}

/// 共享底层连接状态（由各传感器协议层映射至领域连接枚举）。
nonisolated enum BLECentralConnectionState: Sendable, Equatable {
    case disconnected
    case scanning
    case connecting
    case connected
    case bluetoothUnavailable
}

/// 各传感器协议处理器（运行在协调器独占串行 `bleQueue` 上，无需重复管理 `CBCentralManager`）。
nonisolated protocol BLEPeripheralProfileHandler: AnyObject {
    var logCategory: String { get }
    var queueLabel: String { get }
    var scanServiceCBUUIDs: [CBUUID] { get }
    var discoverServiceCBUUIDs: [CBUUID] { get }
    var fallbackDeviceNamePrefix: String { get }

    /// 每次发起新连接前通知协议层重置内部解析器、特征句柄与电量缓存。
    func coordinatorDidPrepareNewConnection(_ coordinator: BLECentralPeripheralCoordinator, isRideSession: Bool)
    /// 复用已连接同目标外设时通知协议层刷新订阅与读电。
    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, didReuseConnectedPeripheral peripheral: CBPeripheral)
    /// 外设刚完成链路层连接时通知协议层重置基线并准备 GATT 发现。
    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, didConnectPeripheral peripheral: CBPeripheral, isReconnect: Bool)
    /// 主动取消连接前通知协议层关闭特征 Notify 并取消在途重试/读电任务。
    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, willCancelConnectionFor peripheral: CBPeripheral)
    /// 连接态切换通知（用于发射领域遥测样本）。
    func coordinator(
        _ coordinator: BLECentralPeripheralCoordinator,
        didUpdateConnectionState state: BLECentralConnectionState,
        isReconnect: Bool
    )
    /// 清理协议层特征句柄与在途定时任务；必要时关闭遥测流或清空电池回调。
    func coordinatorDidResetPeripheralState(
        _ coordinator: BLECentralPeripheralCoordinator,
        finishTelemetryStream: Bool,
        clearBatteryHandler: Bool,
        emitDisconnectedTelemetry: Bool
    )

    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, peripheral: CBPeripheral, didDiscoverServices error: (any Error)?)
    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?)
    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?)
    func coordinator(_ coordinator: BLECentralPeripheralCoordinator, peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?)
}

/// CoreBluetooth 共享传输与会话生命周期协调器（单实例对应一个外设协议处理器）。
nonisolated final class BLECentralPeripheralCoordinator: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    private enum ConnectionMode {
        case none
        case settingsVerification(targetUUID: UUID, sessionToken: UUID)
        case rideSession(targetUUID: UUID, sessionToken: UUID)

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

        var sessionScope: BLEDeviceConnectionGuard.SessionScope {
            switch self {
            case .none:
                .none
            case .settingsVerification(_, let token):
                .settingsVerification(token: token)
            case .rideSession(_, let token):
                .rideSession(token: token)
            }
        }
    }

    let bleQueue: DispatchQueue
    private let logger: Logger
    private weak var handler: (any BLEPeripheralProfileHandler)?
    private var centralManager: CBCentralManager!

    private var connectionMode: ConnectionMode = .none
    private(set) var connectionState: BLECentralConnectionState = .disconnected
    private var isUserScanning = false
    private var strategy3DutyCycle = BLEDeviceConnectionGuard.Strategy3ReconnectScanDutyCycle()
    private var hasConnectedOnceInCurrentSession = false
    private var consecutiveConnectFailureCount = 0

    private var isTargetReconnectScanning: Bool {
        strategy3DutyCycle.isActivelyScanning
    }

    private static let scanBroadcastThrottleIntervalSeconds: TimeInterval = 0.35

    private var pendingReconnectWorkItem: DispatchWorkItem?
    private var pendingStrategy3ScanWindowWorkItem: DispatchWorkItem?
    private var pendingStrategy3SleepWorkItem: DispatchWorkItem?
    private var pendingScanTimeoutWorkItem: DispatchWorkItem?
    private var pendingScanBroadcastWorkItem: DispatchWorkItem?
    private var lastScanBroadcastUptimeSeconds: TimeInterval?
    private var backgroundObserver: (any NSObjectProtocol)?

    private(set) var activePeripheral: CBPeripheral?
    private var discoveredDevices: [String: BLEDiscoveredPeripheral] = [:]
    private var scanStreamToken: UUID?
    private var scanContinuation: AsyncStream<[BLEDiscoveredPeripheral]>.Continuation?

    init(handler: any BLEPeripheralProfileHandler) {
        self.handler = handler
        self.bleQueue = DispatchQueue(label: handler.queueLabel, qos: .userInitiated)
        self.logger = Logger(subsystem: "com.aaron.VeloPro", category: handler.logCategory)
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
        pendingStrategy3ScanWindowWorkItem?.cancel()
        pendingStrategy3SleepWorkItem?.cancel()
        pendingScanTimeoutWorkItem?.cancel()
        pendingScanBroadcastWorkItem?.cancel()
    }

    // MARK: - 供协议处理器在 bleQueue 上读取的状态与队列调度接口

    var currentSessionScopeLocked: BLEDeviceConnectionGuard.SessionScope {
        connectionMode.sessionScope
    }

    var currentTargetUUIDLocked: UUID? {
        connectionMode.targetUUID
    }

    var isCentralPoweredOnLocked: Bool {
        centralManager.state == .poweredOn
    }

    func markConnectedLocked() {
        if connectionState != .connected {
            connectionState = .connected
        }
    }

    func performOnQueue(_ work: @escaping @Sendable () -> Void) {
        bleQueue.async(execute: work)
    }

    func performOnQueueAndWait<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            bleQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    // MARK: - 公开线程安全会话与扫描控制

    func startScanning(
        timeoutSeconds: TimeInterval = BLEDeviceConnectionGuard.userScanTimeoutSeconds
    ) -> AsyncStream<[BLEDiscoveredPeripheral]> {
        let token = UUID()
        let effectiveTimeout = max(0.05, timeoutSeconds)
        let (stream, continuation) = AsyncStream.makeStream(of: [BLEDiscoveredPeripheral].self)
        continuation.onTermination = { [weak self] _ in
            guard let coordinator = self else { return }
            coordinator.bleQueue.async {
                guard coordinator.scanStreamToken == token else { return }
                coordinator.stopUserScanLocked()
            }
        }

        bleQueue.async {
            // 非骑行会话下切入主动扫描时，先清理残留的设置页定向验证连接意图与外设，防旧绑定设备偷偷回连
            if !self.connectionMode.isRideSession {
                self.cancelPendingReconnectWorkItemLocked()
                self.cancelStrategy3DutyCycleLocked()
                self.connectionMode = .none
                self.hasConnectedOnceInCurrentSession = false
                self.consecutiveConnectFailureCount = 0
                if let existing = self.activePeripheral {
                    self.cancelPeripheralConnectionLocked(existing)
                }
                self.handler?.coordinatorDidResetPeripheralState(
                    self,
                    finishTelemetryStream: true,
                    clearBatteryHandler: false,
                    emitDisconnectedTelemetry: false
                )
            }

            self.cancelPendingScanTimeoutWorkItemLocked()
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
                self.scheduleScanTimeoutLocked(for: token, timeoutSeconds: effectiveTimeout)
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
                self.scheduleScanTimeoutLocked(for: token, timeoutSeconds: effectiveTimeout)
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

    /// 通用领域扫描流适配器：将底层 `BLEDiscoveredPeripheral` 列表自动映射为外设领域类型并绑定生命周期取消。
    func startMappedScanning<Device: Sendable>(
        timeoutSeconds: TimeInterval,
        transform: @escaping @Sendable (BLEDiscoveredPeripheral) -> Device
    ) -> AsyncStream<[Device]> {
        let rawStream = startScanning(timeoutSeconds: timeoutSeconds)
        return AsyncStream { continuation in
            let task = Task {
                for await peripherals in rawStream {
                    continuation.yield(peripherals.map(transform))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func stopScanning() {
        bleQueue.async {
            self.stopUserScanLocked()
        }
    }

    func startConnection(
        targetUUID: UUID,
        isRideSession: Bool,
        sessionToken: UUID,
        prepareHandlerOnQueue: @escaping @Sendable () -> Void
    ) {
        bleQueue.async {
            self.cancelPendingReconnectWorkItemLocked()
            self.cancelStrategy3DutyCycleLocked()
            self.consecutiveConnectFailureCount = 0

            if self.isUserScanning {
                self.stopUserScanLocked()
            }

            if let existing = self.activePeripheral,
               existing.identifier != targetUUID || existing.state == .connecting {
                self.cancelPeripheralConnectionLocked(existing)
            }

            self.connectionMode = isRideSession
                ? .rideSession(targetUUID: targetUUID, sessionToken: sessionToken)
                : .settingsVerification(targetUUID: targetUUID, sessionToken: sessionToken)
            self.hasConnectedOnceInCurrentSession = false

            prepareHandlerOnQueue()
            self.handler?.coordinatorDidPrepareNewConnection(self, isRideSession: isRideSession)
            self.handlePendingConnectionForCurrentCentralStateLocked()
        }
    }

    func disconnect() async {
        await performOnQueueAndWait {
            self.performFullPhysicalDisconnectLocked()
        }
    }

    func disconnectSettingsVerification(matching requestedToken: UUID?) async {
        await performOnQueueAndWait {
            self.performSettingsVerificationDisconnectLocked(matching: requestedToken)
        }
    }

    func handleApplicationDidEnterBackground() {
        bleQueue.async {
            self.handleApplicationDidEnterBackgroundLocked()
        }
    }

    func handleApplicationDidEnterBackgroundAndWait() async {
        await performOnQueueAndWait {
            self.handleApplicationDidEnterBackgroundLocked()
        }
    }

    func activeSessionScope() async -> BLEDeviceConnectionGuard.SessionScope {
        await performOnQueueAndWait {
            self.connectionMode.sessionScope
        }
    }

    func simulateNonRideTerminalDisconnectForTesting() async {
        await performOnQueueAndWait {
            self.clearNonRideSessionAfterTerminalEventLocked()
        }
    }

    func currentConnectionState() async -> BLECentralConnectionState {
        await performOnQueueAndWait {
            self.connectionState
        }
    }

    // MARK: - 内部状态机（严格仅在 bleQueue 上调用）

    private func handlePendingConnectionForCurrentCentralStateLocked() {
        guard let targetUUID = connectionMode.targetUUID else { return }

        switch centralManager.state {
        case .poweredOn:
            initiateTargetedConnectionLocked(to: targetUUID)
        case .poweredOff, .unauthorized, .unsupported:
            connectionState = .bluetoothUnavailable
            handler?.coordinator(self, didUpdateConnectionState: .bluetoothUnavailable, isReconnect: false)
        case .unknown, .resetting:
            connectionState = .connecting
            handler?.coordinator(self, didUpdateConnectionState: .connecting, isReconnect: false)
        @unknown default:
            break
        }
    }

    private func initiateTargetedConnectionLocked(to targetUUID: UUID) {
        guard centralManager.state == .poweredOn, let handler else { return }

        if let existing = activePeripheral,
           existing.identifier == targetUUID,
           existing.state == .connected {
            connectionState = .connected
            hasConnectedOnceInCurrentSession = true
            handler.coordinator(self, didReuseConnectedPeripheral: existing)
            return
        }

        connectionState = .connecting
        handler.coordinator(self, didUpdateConnectionState: .connecting, isReconnect: false)

        // 策略 1：优先使用系统缓存精确 UUID 定向检索，零盲扫、支持锁屏后台快速重连
        let knownPeripherals = centralManager.retrievePeripherals(withIdentifiers: [targetUUID])
        if let matched = knownPeripherals.first(where: {
            BLEDeviceConnectionGuard.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        }) {
            connectMatchedPeripheralLocked(matched)
            return
        }

        // 策略 2：检查系统级已连接目标服务外设列表，严格校验唯一 UUID
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: handler.scanServiceCBUUIDs)
        if let matched = systemConnected.first(where: {
            BLEDeviceConnectionGuard.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        }) {
            connectMatchedPeripheralLocked(matched)
            return
        }

        // 策略 3：定向扫描目标服务（10s 活跃 / 45s 休眠占空比循环），并在 didDiscover 中严格丢弃非 boundUUID 广播
        beginStrategy3ReconnectDutyCycleLocked()
    }

    private func connectMatchedPeripheralLocked(_ peripheral: CBPeripheral) {
        guard let targetUUID = connectionMode.targetUUID,
              BLEDeviceConnectionGuard.matchesTargetPeripheral(
                  discoveredUUID: peripheral.identifier,
                  boundUUID: targetUUID
              ) else {
            return
        }

        cancelStrategy3DutyCycleLocked()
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
        cancelStrategy3DutyCycleLocked()
        connectionState = .connected

        handler?.coordinator(self, didConnectPeripheral: peripheral, isReconnect: isReconnect)
        if let services = handler?.discoverServiceCBUUIDs {
            peripheral.discoverServices(services)
        }
    }

    private func beginCentralScanLocked(allowDuplicates: Bool) {
        guard centralManager.state == .poweredOn, let handler else { return }
        centralManager.scanForPeripherals(
            withServices: handler.scanServiceCBUUIDs,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
        )
    }

    private func beginStrategy3ReconnectDutyCycleLocked() {
        cancelStrategy3DutyCycleLocked()
        guard centralManager.state == .poweredOn,
              connectionMode.targetUUID != nil else {
            return
        }
        let action = strategy3DutyCycle.begin()
        applyStrategy3DutyCycleActionLocked(action)
    }

    private func applyStrategy3DutyCycleActionLocked(
        _ action: BLEDeviceConnectionGuard.Strategy3ReconnectScanDutyCycle.TransitionAction
    ) {
        switch action {
        case .none:
            return
        case .stopAll:
            cancelStrategy3DutyCycleTimersLocked()
            if !isUserScanning, centralManager.state == .poweredOn {
                centralManager.stopScan()
            }
        case .startScan(let generation, let activeDuration):
            cancelStrategy3DutyCycleTimersLocked()
            guard centralManager.state == .poweredOn,
                  connectionMode.targetUUID != nil,
                  activePeripheral == nil else {
                cancelStrategy3DutyCycleLocked()
                return
            }
            beginCentralScanLocked(allowDuplicates: false)
            let expectedScope = connectionMode.sessionScope
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingStrategy3ScanWindowWorkItem = nil
                guard self.connectionMode.sessionScope == expectedScope,
                      self.activePeripheral == nil,
                      self.centralManager.state == .poweredOn else {
                    self.cancelStrategy3DutyCycleLocked()
                    return
                }
                let nextAction = self.strategy3DutyCycle.handleActiveWindowExpired(generation: generation)
                self.applyStrategy3DutyCycleActionLocked(nextAction)
            }
            pendingStrategy3ScanWindowWorkItem = workItem
            bleQueue.asyncAfter(deadline: .now() + activeDuration, execute: workItem)
        case .stopScanAndSleep(let generation, let sleepDuration):
            cancelStrategy3DutyCycleTimersLocked()
            if !isUserScanning, centralManager.state == .poweredOn {
                centralManager.stopScan()
            }
            let expectedScope = connectionMode.sessionScope
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingStrategy3SleepWorkItem = nil
                guard self.connectionMode.sessionScope == expectedScope,
                      let targetUUID = self.connectionMode.targetUUID,
                      self.activePeripheral == nil,
                      self.centralManager.state == .poweredOn else {
                    self.cancelStrategy3DutyCycleLocked()
                    return
                }
                // 休眠醒来先尝试零盲扫的策略 1/2 直连，若传感器已在系统缓存或已连列表中则立即直连
                if let matched = self.retrieveDirectMatchedPeripheralLocked(for: targetUUID) {
                    self.connectMatchedPeripheralLocked(matched)
                    return
                }
                let nextAction = self.strategy3DutyCycle.handleSleepWindowExpired(generation: generation)
                self.applyStrategy3DutyCycleActionLocked(nextAction)
            }
            pendingStrategy3SleepWorkItem = workItem
            bleQueue.asyncAfter(deadline: .now() + sleepDuration, execute: workItem)
        }
    }

    private func retrieveDirectMatchedPeripheralLocked(for targetUUID: UUID) -> CBPeripheral? {
        guard let handler else { return nil }
        let knownPeripherals = centralManager.retrievePeripherals(withIdentifiers: [targetUUID])
        if let matched = knownPeripherals.first(where: {
            BLEDeviceConnectionGuard.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        }) {
            return matched
        }
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: handler.scanServiceCBUUIDs)
        return systemConnected.first(where: {
            BLEDeviceConnectionGuard.matchesTargetPeripheral(discoveredUUID: $0.identifier, boundUUID: targetUUID)
        })
    }

    private func cancelStrategy3DutyCycleTimersLocked() {
        pendingStrategy3ScanWindowWorkItem?.cancel()
        pendingStrategy3ScanWindowWorkItem = nil
        pendingStrategy3SleepWorkItem?.cancel()
        pendingStrategy3SleepWorkItem = nil
    }

    private func cancelStrategy3DutyCycleLocked(stopCentralScanIfIdle: Bool = false) {
        cancelStrategy3DutyCycleTimersLocked()
        let hadCycle = strategy3DutyCycle.stop() != .none
        if stopCentralScanIfIdle, hadCycle, !isUserScanning, centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
    }

    private func scheduleScanTimeoutLocked(for token: UUID, timeoutSeconds: TimeInterval) {
        cancelPendingScanTimeoutWorkItemLocked()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingScanTimeoutWorkItem = nil
            guard self.scanStreamToken == token, self.isUserScanning else { return }
            self.stopUserScanLocked()
        }
        pendingScanTimeoutWorkItem = workItem
        bleQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: workItem)
    }

    private func cancelPendingScanTimeoutWorkItemLocked() {
        pendingScanTimeoutWorkItem?.cancel()
        pendingScanTimeoutWorkItem = nil
    }

    private func cancelPendingScanBroadcastWorkItemLocked() {
        pendingScanBroadcastWorkItem?.cancel()
        pendingScanBroadcastWorkItem = nil
    }

    private func emitDiscoveredDevicesLocked(forceImmediate: Bool) {
        guard isUserScanning, let continuation = scanContinuation else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let elapsed = lastScanBroadcastUptimeSeconds.map { nowUptime - $0 } ?? .infinity
        if forceImmediate || elapsed >= Self.scanBroadcastThrottleIntervalSeconds {
            cancelPendingScanBroadcastWorkItemLocked()
            lastScanBroadcastUptimeSeconds = nowUptime
            continuation.yield(BLEDeviceConnectionGuard.sortDiscovered(Array(discoveredDevices.values)))
            return
        }

        guard pendingScanBroadcastWorkItem == nil else { return }
        let delay = max(0.05, Self.scanBroadcastThrottleIntervalSeconds - elapsed)
        let expectedToken = scanStreamToken
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingScanBroadcastWorkItem = nil
            guard self.isUserScanning,
                  self.scanStreamToken == expectedToken,
                  let activeContinuation = self.scanContinuation else {
                return
            }
            self.lastScanBroadcastUptimeSeconds = ProcessInfo.processInfo.systemUptime
            activeContinuation.yield(BLEDeviceConnectionGuard.sortDiscovered(Array(self.discoveredDevices.values)))
        }
        pendingScanBroadcastWorkItem = workItem
        bleQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func stopUserScanLocked() {
        cancelPendingScanTimeoutWorkItemLocked()
        cancelPendingScanBroadcastWorkItemLocked()
        lastScanBroadcastUptimeSeconds = nil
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
        handler?.coordinator(self, willCancelConnectionFor: peripheral)
        peripheral.delegate = nil
        if centralManager.state == .poweredOn || centralManager.state == .resetting {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
    }

    private func cancelPendingReconnectWorkItemLocked() {
        pendingReconnectWorkItem?.cancel()
        pendingReconnectWorkItem = nil
    }

    private func handleApplicationDidEnterBackgroundLocked() {
        let action = BLEDeviceConnectionGuard.actionForDidEnterBackground(
            activeScope: connectionMode.sessionScope,
            isUserScanning: isUserScanning
        )
        if action.shouldDisconnectNonRidingSession {
            performFullPhysicalDisconnectLocked(clearBatteryHandler: true)
        } else if action.shouldStopUserScan {
            stopUserScanLocked()
        }
    }

    private func clearNonRideSessionAfterTerminalEventLocked() {
        guard !connectionMode.isRideSession else { return }
        cancelPendingReconnectWorkItemLocked()
        cancelStrategy3DutyCycleLocked(stopCentralScanIfIdle: true)
        connectionMode = .none
        hasConnectedOnceInCurrentSession = false
        consecutiveConnectFailureCount = 0
        activePeripheral = nil
        connectionState = .disconnected
        handler?.coordinatorDidResetPeripheralState(
            self,
            finishTelemetryStream: false,
            clearBatteryHandler: false,
            emitDisconnectedTelemetry: true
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
        cancelStrategy3DutyCycleLocked()
        connectionMode = .none
        hasConnectedOnceInCurrentSession = false
        consecutiveConnectFailureCount = 0

        if !isUserScanning, centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
        if let peripheral = activePeripheral {
            cancelPeripheralConnectionLocked(peripheral)
        }

        connectionState = isUserScanning ? .scanning : .disconnected
        handler?.coordinatorDidResetPeripheralState(
            self,
            finishTelemetryStream: true,
            clearBatteryHandler: true,
            emitDisconnectedTelemetry: false
        )
    }

    private func performFullPhysicalDisconnectLocked(clearBatteryHandler: Bool = false) {
        cancelPendingReconnectWorkItemLocked()
        cancelStrategy3DutyCycleLocked()
        cancelPendingScanTimeoutWorkItemLocked()
        connectionMode = .none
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

        connectionState = .disconnected
        scanStreamToken = nil
        scanContinuation?.finish()
        scanContinuation = nil

        handler?.coordinatorDidResetPeripheralState(
            self,
            finishTelemetryStream: true,
            clearBatteryHandler: clearBatteryHandler,
            emitDisconnectedTelemetry: false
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
                unavailableState: BLECentralConnectionState.bluetoothUnavailable,
                connectingState: BLECentralConnectionState.connecting
            )
            if action.shouldCancelPendingReconnect {
                cancelPendingReconnectWorkItemLocked()
            }
            cancelStrategy3DutyCycleLocked()
            consecutiveConnectFailureCount = 0
            activePeripheral?.delegate = nil
            activePeripheral = nil
            handler?.coordinatorDidResetPeripheralState(
                self,
                finishTelemetryStream: false,
                clearBatteryHandler: false,
                emitDisconnectedTelemetry: false
            )
            if action.shouldFinishUserScan {
                cancelPendingScanTimeoutWorkItemLocked()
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
                handler?.coordinator(self, didUpdateConnectionState: .bluetoothUnavailable, isReconnect: false)
            }
        case .resetting:
            let action = BLEDeviceConnectionGuard.actionForCentralState(
                .resetting,
                hasTargetConnection: connectionMode.targetUUID != nil,
                isUserScanning: isUserScanning,
                unavailableState: BLECentralConnectionState.bluetoothUnavailable,
                connectingState: BLECentralConnectionState.connecting
            )
            if action.shouldCancelPendingReconnect {
                cancelPendingReconnectWorkItemLocked()
            }
            cancelStrategy3DutyCycleLocked()
            consecutiveConnectFailureCount = 0
            activePeripheral?.delegate = nil
            activePeripheral = nil
            handler?.coordinatorDidResetPeripheralState(
                self,
                finishTelemetryStream: false,
                clearBatteryHandler: false,
                emitDisconnectedTelemetry: false
            )
            if let nextState = action.nextConnectionState {
                connectionState = nextState
            }
            if action.shouldEmitTelemetry {
                handler?.coordinator(self, didUpdateConnectionState: .connecting, isReconnect: false)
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

        if isUserScanning {
            let advertisedName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let peripheralName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackPrefix = handler?.fallbackDeviceNamePrefix ?? "BLE 设备"
            let resolvedName: String
            if let peripheralName, !peripheralName.isEmpty {
                resolvedName = peripheralName
            } else if let advertisedName, !advertisedName.isEmpty {
                resolvedName = advertisedName
            } else {
                resolvedName = "\(fallbackPrefix) (\(BLEDeviceConnectionGuard.shortIdentifier(for: uuidString)))"
            }

            let resolvedRSSI = BLEDeviceConnectionGuard.resolvedDiscoveredRSSI(
                rawRSSI: RSSI.intValue,
                existingRSSI: discoveredDevices[uuidString]?.rssi
            )

            let isNewPeripheral = discoveredDevices[uuidString] == nil
            discoveredDevices[uuidString] = BLEDiscoveredPeripheral(
                peripheralUUID: uuidString,
                name: resolvedName,
                rssi: resolvedRSSI
            )
            emitDiscoveredDevicesLocked(forceImmediate: isNewPeripheral)
        }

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
        logger.warning("BLE peripheral failed to connect: \(error?.localizedDescription ?? "unknown", privacy: .public)")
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
            handler?.coordinator(self, didUpdateConnectionState: .connecting, isReconnect: false)

            cancelPendingReconnectWorkItemLocked()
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

        handler?.coordinatorDidResetPeripheralState(
            self,
            finishTelemetryStream: false,
            clearBatteryHandler: false,
            emitDisconnectedTelemetry: false
        )

        if case .rideSession(let targetUUID, _) = connectionMode,
           BLEDeviceConnectionGuard.matchesTargetPeripheral(
               discoveredUUID: peripheral.identifier,
               boundUUID: targetUUID
           ) {
            cancelPendingReconnectWorkItemLocked()
            if central.state == .poweredOn {
                connectionState = .connecting
                handler?.coordinator(self, didUpdateConnectionState: .connecting, isReconnect: false)
                central.connect(peripheral, options: nil)
            } else {
                connectionState = .bluetoothUnavailable
                handler?.coordinator(self, didUpdateConnectionState: .bluetoothUnavailable, isReconnect: false)
            }
        } else {
            clearNonRideSessionAfterTerminalEventLocked()
        }
    }

    // MARK: - CBPeripheralDelegate（严格过滤活跃外设后委托给协议层）

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard BLEDeviceConnectionGuard.shouldHandlePeripheralEvent(
            peripheralUUID: peripheral.identifier,
            activePeripheralUUID: activePeripheral?.identifier
        ) else {
            return
        }
        handler?.coordinator(self, peripheral: peripheral, didDiscoverServices: error)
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
        handler?.coordinator(self, peripheral: peripheral, didDiscoverCharacteristicsFor: service, error: error)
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
        handler?.coordinator(self, peripheral: peripheral, didUpdateNotificationStateFor: characteristic, error: error)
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
        handler?.coordinator(self, peripheral: peripheral, didUpdateValueFor: characteristic, error: error)
    }
}

/// 供 `CoreBluetoothCadenceDriver` 与 `CoreBluetoothDi2Driver` 共享的 `bleQueue` 串行遥测流槽位。
/// 所有 `Locked` 方法必须在关联 `BLECentralPeripheralCoordinator.bleQueue` 内调用。
nonisolated final class BLEQueuedTelemetryChannel<Sample: Sendable>: @unchecked Sendable {
    private var streamToken: UUID?
    private var continuation: AsyncStream<Sample>.Continuation?

    func makeStreamAndConnect(
        using coordinator: BLECentralPeripheralCoordinator,
        targetUUID: UUID,
        isRideSession: Bool,
        sessionToken: UUID,
        prepareOnQueue: @escaping @Sendable () -> Void
    ) -> AsyncStream<Sample> {
        let token = UUID()
        let (stream, cont) = AsyncStream.makeStream(of: Sample.self)
        cont.onTermination = { [weak self, weak coordinator] _ in
            guard let channel = self, let coordinator else { return }
            coordinator.performOnQueue {
                guard channel.streamToken == token else { return }
                channel.continuation = nil
                channel.streamToken = nil
            }
        }

        coordinator.startConnection(
            targetUUID: targetUUID,
            isRideSession: isRideSession,
            sessionToken: sessionToken
        ) { [weak self] in
            guard let self else { return }
            self.continuation?.finish()
            self.streamToken = token
            self.continuation = cont
            prepareOnQueue()
        }
        return stream
    }

    func yieldLocked(_ sample: Sample) {
        continuation?.yield(sample)
    }

    func finishLocked() {
        streamToken = nil
        continuation?.finish()
        continuation = nil
    }
}

/// 供 `CoreBluetoothCadenceDriver` 与 `CoreBluetoothDi2Driver` 共享的 BLE 电量延后避峰读取与超时等待代理。
/// 所有 `Locked` 方法必须在关联 `BLECentralPeripheralCoordinator.bleQueue` 内调用。
nonisolated final class BLEBatteryReadBroker: @unchecked Sendable {
    private var pendingDeferredReadWorkItem: DispatchWorkItem?
    private var pendingReadWaiters: [(id: UUID, continuation: CheckedContinuation<Int?, Never>)] = []

    deinit {
        pendingDeferredReadWorkItem?.cancel()
    }

    func cancelDeferredReadLocked() {
        pendingDeferredReadWorkItem?.cancel()
        pendingDeferredReadWorkItem = nil
    }

    func scheduleDeferredReadLocked(
        using coordinator: BLECentralPeripheralCoordinator,
        peripheral: CBPeripheral,
        characteristicUUID: CBUUID,
        delaySeconds: TimeInterval,
        currentCharacteristic: @escaping @Sendable () -> CBCharacteristic?
    ) {
        cancelDeferredReadLocked()
        let expectedScope = coordinator.currentSessionScopeLocked
        let peripheralUUID = peripheral.identifier
        let workItem = DispatchWorkItem { [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            self.pendingDeferredReadWorkItem = nil
            guard coordinator.currentSessionScopeLocked == expectedScope,
                  coordinator.isCentralPoweredOnLocked,
                  let active = coordinator.activePeripheral,
                  active.identifier == peripheralUUID,
                  active.state == .connected,
                  let batteryChar = currentCharacteristic(),
                  batteryChar.uuid == characteristicUUID else {
                return
            }
            active.readValue(for: batteryChar)
        }
        pendingDeferredReadWorkItem = workItem
        coordinator.bleQueue.asyncAfter(deadline: .now() + delaySeconds, execute: workItem)
    }

    func readBatteryLevel(
        using coordinator: BLECentralPeripheralCoordinator,
        timeoutSeconds: TimeInterval,
        currentCharacteristic: @escaping @Sendable () -> CBCharacteristic?,
        fallbackLevel: @escaping @Sendable () -> Int?,
        beforePrimaryRead: (@Sendable (CBPeripheral) -> Void)? = nil
    ) async -> Int? {
        let waiterID = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
            coordinator.performOnQueue { [weak self] in
                guard let self,
                      let peripheral = coordinator.activePeripheral,
                      peripheral.state == .connected else {
                    continuation.resume(returning: nil)
                    return
                }
                beforePrimaryRead?(peripheral)
                guard let batteryChar = currentCharacteristic() else {
                    continuation.resume(returning: fallbackLevel())
                    return
                }

                self.pendingReadWaiters.append((id: waiterID, continuation: continuation))
                peripheral.readValue(for: batteryChar)

                coordinator.bleQueue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak broker = self] in
                    guard let broker else { return }
                    if let idx = broker.pendingReadWaiters.firstIndex(where: { $0.id == waiterID }) {
                        let waiter = broker.pendingReadWaiters.remove(at: idx)
                        waiter.continuation.resume(returning: fallbackLevel())
                    }
                }
            }
        }
    }

    func flushWaitersLocked(with level: Int?) {
        guard !pendingReadWaiters.isEmpty else { return }
        let waiters = pendingReadWaiters
        pendingReadWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: level)
        }
    }
}

//
//  CadenceMetricsProcessor.swift
//  VeloPro
//

import Foundation

/// 经解析验证的标准 BLE CSC（0x2A5B）曲柄原始读数。
nonisolated struct BLECSCCrankMeasurement: Sendable, Equatable {
    /// 累计曲柄转数（16-bit 无符号整型，满 65535 自动回绕至 0）。
    let cumulativeCrankRevolutions: UInt16
    /// 最近一次曲柄事件时间戳（16-bit 无符号整型，单位 1/1024 秒，周期 64 秒回绕）。
    let lastCrankEventTime: UInt16
}

/// Bluetooth SIG Cycling Speed and Cadence Measurement（0x2A5B）解析结果。
nonisolated enum BLECSCParseResult: Sendable, Equatable {
    /// 成功解析曲柄踏频数据（兼容仅踏频包与轮速+踏频混合包）。
    case crank(BLECSCCrankMeasurement)
    /// 传感器当前仅广播轮速数据（无曲柄位），供上层提示用户切换至踏频模式。
    case speedModeOnly
    /// 报文为空、标志位无效或字节长度不足，安全丢弃不越界。
    case malformed
}

/// Bluetooth SIG CSC Measurement（UUID 0x2A5B）二进制报文解析器。
nonisolated enum BLECSCCadenceParser: Sendable {
    /// Byte 0 Bit 0：Wheel Revolution Data Present。
    static let wheelRevolutionDataPresentMask: UInt8 = 0x01
    /// Byte 0 Bit 1：Crank Revolution Data Present。
    static let crankRevolutionDataPresentMask: UInt8 = 0x02

    /// 按 Bluetooth SIG 0x2A5B 小端序规范解析原始特征值数据（`withUnsafeBytes` 零拷贝）。
    static func parse(_ data: Data) -> BLECSCParseResult {
        guard !data.isEmpty else { return .malformed }
        return data.withUnsafeBytes { rawBuffer -> BLECSCParseResult in
            let count = rawBuffer.count
            guard count >= 1 else { return .malformed }

            let flags = rawBuffer[0]
            let hasWheelData = (flags & wheelRevolutionDataPresentMask) != 0
            let hasCrankData = (flags & crankRevolutionDataPresentMask) != 0

            if !hasCrankData {
                if hasWheelData {
                    // 标准纯速度报文至少包含 1 字节 Flags + 4 字节轮转数 + 2 字节轮事件时间（共 7 字节）。
                    return count >= 7 ? .speedModeOnly : .malformed
                }
                return .malformed
            }

            // 若同时携带轮速数据，需先跳过 6 字节（UInt32 累计轮转数 + UInt16 轮事件时间）。
            let crankOffset = hasWheelData ? 7 : 1
            guard count >= crankOffset + 4 else { return .malformed }

            let cumulativeCrankRevolutions = UInt16(rawBuffer[crankOffset])
                | (UInt16(rawBuffer[crankOffset + 1]) << 8)
            let lastCrankEventTime = UInt16(rawBuffer[crankOffset + 2])
                | (UInt16(rawBuffer[crankOffset + 3]) << 8)

            return .crank(
                BLECSCCrankMeasurement(
                    cumulativeCrankRevolutions: cumulativeCrankRevolutions,
                    lastCrankEventTime: lastCrankEventTime
                )
            )
        }
    }
}

/// 踏频引擎实时输出快照。
nonisolated struct CadenceMetricsSnapshot: Sendable, Equatable {
    /// 当前瞬时踏频（RPM；首包锚定前或重锚待读时为 nil，停脚滑行超时后归零为 0）。
    let currentCadence: Int?
    /// 专业非零踩踏时间加权平均踏频（RPM；排除 0 RPM 滑行段，无有效样本时为 nil）。
    let averageCadence: Int?
    /// 过滤异常毛刺后的整场有效峰值踏频（RPM；无有效样本时为 nil）。
    let maxCadence: Int?
}

/// 断点持久化的踏频累计统计快照（用于崩溃热恢复精确还原非零时间加权均值与峰值踏频）。
nonisolated struct CadenceCheckpointStats: Codable, Sendable, Equatable {
    let weightedCadenceSum: Double
    let activePedalingSeconds: TimeInterval
    let maxCadence: Int?

    static let empty = CadenceCheckpointStats(
        weightedCadenceSum: 0,
        activePedalingSeconds: 0,
        maxCadence: nil
    )

    var averageCadence: Int? {
        guard activePedalingSeconds > 0, weightedCadenceSum.isFinite else { return nil }
        let avg = weightedCadenceSum / activePedalingSeconds
        guard avg.isFinite, avg > 0 else { return nil }
        return Int(avg.rounded())
    }
}

/// 标准 BLE CSC 踏频状态机与专业运动科学统计引擎（纯值类型、严格并发安全）。
nonisolated struct CadenceMetricsProcessor: Sendable {
    /// Bluetooth SIG CSC 事件时间分辨率：1/1024 秒。
    static let timeTicksPerSecond: Double = 1024.0
    /// 人类生理踏频过滤上限（高于 220 RPM 判定为传感器毛刺并丢弃）。
    static let maxValidRPM: Double = Double(PhysiologyBounds.maxValidCadenceRPM)
    /// 停脚滑行自动归零超时阈值（秒）。
    static let coastingZeroTimeoutSeconds: TimeInterval = 3.0
    /// 避免 16-bit 64 秒事件时间窗在长时间静音后发生回绕误判的安全墙钟间隔上限（秒）。
    static let maxSafeEventGapSeconds: TimeInterval = 60.0

    private var lastCrankRevolutions: UInt16?
    private var lastCrankEventTime: UInt16?
    private var lastCrankIncrementTimestamp: Date?
    private var needsReanchorAfterCoast: Bool = false

    private(set) var currentCadence: Int?
    private var weightedCadenceSum: Double = 0
    private var activePedalingSeconds: TimeInterval = 0
    private(set) var maxCadence: Int?

    init() {}

    /// 专业非零踩踏时间加权平均踏频（RPM）。
    var averageCadence: Int? {
        guard activePedalingSeconds > 0 else { return nil }
        let average = weightedCadenceSum / activePedalingSeconds
        guard average.isFinite, average > 0 else { return nil }
        return Int(average.rounded())
    }

    /// 当前踏频统计快照。
    var snapshot: CadenceMetricsSnapshot {
        CadenceMetricsSnapshot(
            currentCadence: currentCadence,
            averageCadence: averageCadence,
            maxCadence: maxCadence
        )
    }

    /// 解析原始 0x2A5B BLE 报文并馈入状态机。
    @discardableResult
    mutating func ingest(
        rawData: Data,
        at timestamp: Date
    ) -> (parseResult: BLECSCParseResult, snapshot: CadenceMetricsSnapshot) {
        let parseResult = BLECSCCadenceParser.parse(rawData)
        switch parseResult {
        case .crank(let measurement):
            return (parseResult, ingest(measurement, at: timestamp))
        case .speedModeOnly, .malformed:
            return (parseResult, tick(at: timestamp))
        }
    }

    /// 馈入一条已解析的曲柄原始读数，返回最新踏频快照。
    @discardableResult
    mutating func ingest(
        _ measurement: BLECSCCrankMeasurement,
        at timestamp: Date
    ) -> CadenceMetricsSnapshot {
        guard let previousRevs = lastCrankRevolutions,
              let previousTime = lastCrankEventTime else {
            // 首包（或暂停/重连重锚后首包）：仅建立基准锚点，不输出异常跳变 RPM。
            anchor(to: measurement, at: timestamp)
            return snapshot
        }

        let deltaRevs = measurement.cumulativeCrankRevolutions &- previousRevs
        let deltaTimeTicks = measurement.lastCrankEventTime &- previousTime

        // 无新增曲柄转数：保持原曲柄事件锚点不变并检查是否达到 3 秒滑行归零阈值。
        if deltaRevs == 0 {
            applyCoastingTimeoutIfNeeded(at: timestamp)
            return snapshot
        }

        // 若此前已因滑行超时归零，或墙钟间隔已接近 64 秒 16-bit 回绕窗，则先安全重锚，避免滑行死区稀释均踏频或算出假飙升。
        let wallClockGap = lastCrankIncrementTimestamp.map { timestamp.timeIntervalSince($0) } ?? 0
        if needsReanchorAfterCoast || wallClockGap >= Self.maxSafeEventGapSeconds {
            anchor(to: measurement, at: timestamp)
            return snapshot
        }

        // 无效零时间差毛刺：推进计数锚点防止污染下一包，但拒绝本次读数。
        guard deltaTimeTicks > 0 else {
            lastCrankRevolutions = measurement.cumulativeCrankRevolutions
            lastCrankEventTime = measurement.lastCrankEventTime
            applyCoastingTimeoutIfNeeded(at: timestamp)
            return snapshot
        }

        let deltaSeconds = Double(deltaTimeTicks) / Self.timeTicksPerSecond
        let rawRPM = (Double(deltaRevs) / deltaSeconds) * 60.0

        // 非生理异常毛刺过滤（> 220 RPM）：推进计数锚点隔离磁铁抖动，不污染瞬时、均值与峰值。
        guard rawRPM.isFinite, rawRPM > 0, rawRPM <= Self.maxValidRPM else {
            lastCrankRevolutions = measurement.cumulativeCrankRevolutions
            lastCrankEventTime = measurement.lastCrankEventTime
            applyCoastingTimeoutIfNeeded(at: timestamp)
            return snapshot
        }

        // 若未调用 tick() 且单圈间隔本身已超过 3 秒滑行超时，视为从滑行恢复的首个曲柄事件，安全重锚不拉低均踏频。
        let secondsPerRevolution = deltaSeconds / Double(deltaRevs)
        if secondsPerRevolution > Self.coastingZeroTimeoutSeconds {
            anchor(to: measurement, at: timestamp)
            currentCadence = 0
            return snapshot
        }

        let roundedRPM = Int(rawRPM.rounded())
        anchor(to: measurement, at: timestamp)

        guard roundedRPM > 0 else {
            currentCadence = 0
            return snapshot
        }

        currentCadence = roundedRPM
        weightedCadenceSum += rawRPM * deltaSeconds
        activePedalingSeconds += deltaSeconds
        if let existingMax = maxCadence {
            maxCadence = max(existingMax, roundedRPM)
        } else {
            maxCadence = roundedRPM
        }

        return snapshot
    }

    /// 按墙钟时间推进超时判定（用于传感器静止断包时 3 秒自动归零，绝不卡死在最后踩踏读数）。
    @discardableResult
    mutating func tick(at timestamp: Date) -> CadenceMetricsSnapshot {
        applyCoastingTimeoutIfNeeded(at: timestamp)
        return snapshot
    }

    /// 暂停恢复或蓝牙断线重连后安全清除上一包 16-bit 曲柄/时间锚点（规避超过 64 秒回绕假飙升），
    /// 同时完整保留整场骑行的非零踩踏加权均值与峰值统计。
    mutating func resetAnchorForResumeOrReconnect() {
        lastCrankRevolutions = nil
        lastCrankEventTime = nil
        lastCrankIncrementTimestamp = nil
        needsReanchorAfterCoast = false
        currentCadence = nil
    }

    /// 导出当前最新有效曲柄事件锚点（用于 `.autoPaused` 踏频辅助唤醒回 `.riding` 时无缝交接锚点而不引入暂停期统计）。
    func currentCrankAnchor() -> (revolutions: UInt16, eventTime: UInt16, timestamp: Date, currentCadence: Int?)? {
        guard let revs = lastCrankRevolutions,
              let time = lastCrankEventTime,
              let ts = lastCrankIncrementTimestamp else {
            return nil
        }
        return (revs, time, ts, currentCadence)
    }

    /// 仅接管新鲜曲柄锚点与瞬时读数（不修改历史加权均值与峰值统计）。
    mutating func seedAnchor(
        revolutions: UInt16,
        eventTime: UInt16,
        at timestamp: Date,
        currentCadence: Int?
    ) {
        lastCrankRevolutions = revolutions
        lastCrankEventTime = eventTime
        lastCrankIncrementTimestamp = timestamp
        needsReanchorAfterCoast = false
        self.currentCadence = currentCadence
    }

    /// 彻底重置全部状态（开始全新骑行时调用）。
    mutating func reset() {
        resetAnchorForResumeOrReconnect()
        weightedCadenceSum = 0
        activePedalingSeconds = 0
        maxCadence = nil
    }

    /// 导出当前非零踩踏累计统计快照供断点持久化。
    func exportCheckpointStats() -> CadenceCheckpointStats {
        CadenceCheckpointStats(
            weightedCadenceSum: weightedCadenceSum,
            activePedalingSeconds: activePedalingSeconds,
            maxCadence: maxCadence
        )
    }

    /// 从断点累计统计（优先）或轨迹点兜底恢复历史非零踩踏时间加权统计与峰值踏频（锚点置空以安全衔接后续曲柄包）。
    mutating func restore(from stats: CadenceCheckpointStats?, fallbackTrackPoints: [TrackPoint]) {
        if let stats, stats.activePedalingSeconds > 0 || stats.maxCadence != nil {
            reset()
            weightedCadenceSum = stats.weightedCadenceSum.isFinite ? max(0, stats.weightedCadenceSum) : 0
            activePedalingSeconds = stats.activePedalingSeconds.isFinite ? max(0, stats.activePedalingSeconds) : 0
            if let restoredMax = stats.maxCadence,
               restoredMax > 0,
               Double(restoredMax) <= Self.maxValidRPM {
                maxCadence = restoredMax
            } else {
                maxCadence = nil
            }
            return
        }
        restore(from: fallbackTrackPoints)
    }

    /// 从断点恢复的轨迹点重算并恢复历史非零踩踏时间加权统计与峰值踏频（锚点置空以安全衔接后续曲柄包）。
    mutating func restore(from trackPoints: [TrackPoint]) {
        reset()
        let stats = Self.accumulateTrackPointStats(trackPoints)
        weightedCadenceSum = stats.weightedSum
        activePedalingSeconds = stats.activeSeconds
        maxCadence = stats.maxCadence
    }

    /// 从轨迹切片中重算专业非零均踏频（排除 0 RPM 滑行段）与峰值踏频（过滤 > 220 RPM 异常值）。
    static func summarize(trackPoints: [TrackPoint]) -> (averageCadence: Int?, maxCadence: Int?) {
        let stats = accumulateTrackPointStats(trackPoints)
        let avg: Int? = if stats.activeSeconds > 0 {
            Int((stats.weightedSum / stats.activeSeconds).rounded())
        } else {
            nil
        }
        return (averageCadence: avg, maxCadence: stats.maxCadence)
    }

    private static func accumulateTrackPointStats(
        _ trackPoints: [TrackPoint]
    ) -> (weightedSum: Double, activeSeconds: TimeInterval, maxCadence: Int?) {
        var weightedSum: Double = 0
        var activeSeconds: TimeInterval = 0
        var maxRPM: Int?
        var previousTimestamp: Date?

        for point in trackPoints {
            let dt: TimeInterval
            if let prev = previousTimestamp {
                let rawDelta = point.timestamp.timeIntervalSince(prev)
                dt = (rawDelta > 0 && rawDelta <= 5.0) ? rawDelta : 1.0
            } else {
                dt = 1.0
            }
            previousTimestamp = point.timestamp

            guard let rpm = point.cadence,
                  rpm > 0,
                  Double(rpm) <= Self.maxValidRPM else {
                continue
            }

            weightedSum += Double(rpm) * dt
            activeSeconds += dt
            if let existing = maxRPM {
                maxRPM = max(existing, rpm)
            } else {
                maxRPM = rpm
            }
        }

        return (weightedSum, activeSeconds, maxRPM)
    }

    // MARK: - Private Helpers

    private mutating func anchor(to measurement: BLECSCCrankMeasurement, at timestamp: Date) {
        lastCrankRevolutions = measurement.cumulativeCrankRevolutions
        lastCrankEventTime = measurement.lastCrankEventTime
        lastCrankIncrementTimestamp = timestamp
        needsReanchorAfterCoast = false
    }

    private mutating func applyCoastingTimeoutIfNeeded(at timestamp: Date) {
        guard let lastIncrement = lastCrankIncrementTimestamp else { return }
        if timestamp.timeIntervalSince(lastIncrement) >= Self.coastingZeroTimeoutSeconds {
            currentCadence = 0
            needsReanchorAfterCoast = true
        }
    }
}

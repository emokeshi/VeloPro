//
//  ShimanoDi2Parser.swift
//  VeloPro
//
//  Shimano Di2 D-FLY BLE（Service 000018EF-... / Characteristic 00002AC2-...）按键报文解析与十六进制格式化工具：
//  - 纯值类型、零 CoreBluetooth 依赖、全链路 nonisolated Sendable，便于确定性单元测试；
//  - 首包仅建立各通道基线绝不误触发；后续逐通道比对变化，同时兼容「归零再触发」与「低 4 位递增连按」；
//  - 严格忽略未映射（0xF0）与释放态（0x00）以及不足 3 字节的异常短包。
//

import Foundation

/// Shimano Di2 BLE GATT 标准 UUID 常量表。
nonisolated enum ShimanoDi2UUIDs: Sendable {
    /// Shimano Di2 主服务 UUID（128-bit 自定义基址 0x18EF）。
    static let shimanoService = "000018EF-5348-494D-414E-4F5F424C4500"
    /// Shimano Di2 实时档位状态特征 UUID（Notify，约 5Hz 心跳，0x2AC1）。
    static let gearStateCharacteristic = "00002AC1-5348-494D-414E-4F5F424C4500"
    /// Shimano Di2 D-FLY 按键事件特征 UUID（Indicate，0x2AC2）。
    static let dFlyButtonCharacteristic = "00002AC2-5348-494D-414E-4F5F424C4500"
    /// Bluetooth SIG 标准电池服务 UUID（0x180F）。
    static let batteryService = "180F"
    /// Bluetooth SIG 标准电池电量特征 UUID（0x2A19）。
    static let batteryLevelCharacteristic = "2A19"

    /// 提取便于人类阅读的短特征标识（例如 `00002AC2-5348-...` -> `0x2AC2`）。
    static func shortLabel(for uuidString: String) -> String {
        let upper = uuidString.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upper.count == 4 {
            return "0x\(upper)"
        }
        if upper.hasPrefix("0000"), upper.count >= 8 {
            let start = upper.index(upper.startIndex, offsetBy: 4)
            let end = upper.index(upper.startIndex, offsetBy: 8)
            return "0x\(upper[start..<end])"
        }
        return upper
    }
}

/// Di2 原始字节流格式化工具（用于实车换挡特征报文采集）。
nonisolated enum ShimanoDi2HexFormatter: Sendable {
    static func format(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        return data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

/// Shimano Di2 `0x2AC2` D-FLY 按键报文有状态解析器。
///
/// 标准 5 字节载荷布局：`[counter, ch1, ch2, ch3, ch4]`（安全兼容 `>= 3` 字节，短包返回空数组）。
/// 每通道字节高 4 位 `(byte & 0xF0)` 含义：
/// - `0x00`：释放态（仅更新基线，不触发事件）
/// - `0xF0`：未映射通道（忽略）
/// - `0x10`：单击（`.single`）
/// - `0x20`：长按（`.long`）
/// - `0x40`：双击（`.double`）
nonisolated struct ShimanoDi2ButtonParser: Sendable {
    private static let channelOrder: [Di2Channel] = [.ch1, .ch2, .ch3, .ch4]

    private var hasEstablishedBaseline = false
    private var lastChannelBytes: [Di2Channel: UInt8] = [:]

    init() {}

    /// 断连或重连时调用，清空已建立的通道基线，防止重连首包误触发历史按键。
    mutating func resetBaseline() {
        hasEstablishedBaseline = false
        lastChannelBytes.removeAll(keepingCapacity: true)
    }

    /// 解析一帧 `0x2AC2` 报文并返回本次新触发的按键事件列表。
    mutating func parse(_ data: Data, at timestamp: Date = Date()) -> [Di2ButtonEvent] {
        // 至少包含 [counter, ch1, ch2] 共 3 字节；异常短包直接忽略且不破坏已有基线
        guard data.count >= 3 else { return [] }

        let bytes = Array(data)
        let availableChannelCount = min(Self.channelOrder.count, bytes.count - 1)

        // 首包仅建立通道基线，绝不触发按键事件
        if !hasEstablishedBaseline {
            for index in 0..<availableChannelCount {
                let channel = Self.channelOrder[index]
                lastChannelBytes[channel] = bytes[index + 1]
            }
            hasEstablishedBaseline = true
            return []
        }

        var events: [Di2ButtonEvent] = []
        for index in 0..<availableChannelCount {
            let channel = Self.channelOrder[index]
            let currentByte = bytes[index + 1]

            guard let previousByte = lastChannelBytes[channel] else {
                // 若此前仅收到短于 5 字节的包，新出现的通道首帧仅建基线
                lastChannelBytes[channel] = currentByte
                continue
            }

            guard currentByte != previousByte else { continue }
            lastChannelBytes[channel] = currentByte

            if let pressType = Self.decodePressType(from: currentByte) {
                events.append(
                    Di2ButtonEvent(
                        channel: channel,
                        pressType: pressType,
                        timestamp: timestamp
                    )
                )
            }
        }

        return events
    }

    private static func decodePressType(from channelByte: UInt8) -> Di2PressType? {
        switch channelByte & 0xF0 {
        case 0x10:
            return .single
        case 0x20:
            return .long
        case 0x40:
            return .double
        case 0x00, 0xF0:
            return nil
        default:
            return nil
        }
    }
}

/// Shimano Di2 `0x2AC1` 实时档位状态无状态解码器（基于实车 RD-R7150 17 字节载荷锁死协议）：
/// - `data.count >= 7`；
/// - `byte[3]`：前拨当前档位索引（`0xFF` 或 `0x00` 表示单盘无前拨 `nil`，`1...3` 表示有效前盘索引）；
/// - `byte[5]`：后拨当前档位索引（`1` = 最轻/最大飞轮，`maxRearGears` = 最重/最小飞轮 `11T`）；
/// - `byte[6]`：最大后飞轮档位数（要求在 `8...13`，且 `1 <= rearRaw <= rearMax`）。
nonisolated enum ShimanoDi2GearParser: Sendable {
    static let validMaxRearGearRange: ClosedRange<Int> = 8...13
    static let validFrontGearRange: ClosedRange<Int> = 1...3

    static func parse(data: Data) -> Di2GearState? {
        guard data.count >= 7 else { return nil }
        let bytes = Array(data)

        let rearRaw = Int(bytes[5])
        let rearMax = Int(bytes[6])
        guard validMaxRearGearRange.contains(rearMax),
              rearRaw >= 1,
              rearRaw <= rearMax else {
            return nil
        }

        let frontRaw = bytes[3]
        let frontGearIndex: Int?
        if frontRaw == 0xFF || frontRaw == 0x00 {
            frontGearIndex = nil
        } else if validFrontGearRange.contains(Int(frontRaw)) {
            frontGearIndex = Int(frontRaw)
        } else {
            return nil
        }

        return Di2GearState(
            frontGearIndex: frontGearIndex,
            rearGearIndex: rearRaw,
            maxRearGears: rearMax
        )
    }
}

/// `0x2AC1` 5Hz 心跳底层变化去重器（运行在 `bleQueue`）：
/// 仅在建连首次读到有效档位或档位真实发生变化时放行，99% 重复心跳直接在驱动层丢弃防耗电防重绘。
nonisolated struct ShimanoDi2GearDeduplicator: Sendable {
    private(set) var lastEmittedGearState: Di2GearState?

    init() {}

    mutating func reset() {
        lastEmittedGearState = nil
    }

    /// 解析一帧 `0x2AC1` 原始载荷；仅当解析有效且与上次已发档位不同才返回新状态。
    mutating func ingest(_ data: Data) -> Di2GearState? {
        guard let parsed = ShimanoDi2GearParser.parse(data: data) else {
            return nil
        }
        guard parsed != lastEmittedGearState else {
            return nil
        }
        lastEmittedGearState = parsed
        return parsed
    }
}

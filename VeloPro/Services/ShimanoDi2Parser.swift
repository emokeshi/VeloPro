//
//  ShimanoDi2Parser.swift
//  VeloPro
//
//  Shimano Di2 BLE（Service 000018EF-... / 0x2AC1 档位状态 / 0x2AC2 D-FLY 按键）报文解析工具：
//  - 纯值类型、零 CoreBluetooth 依赖、全链路 nonisolated Sendable，便于确定性单元测试；
//  - 兼容 2 字节（[counter, ch1] 含实车紧缩帧如 15 03 -> 16 03 -> 17 03）与 3–5 字节报文；
//  - 空闲态（0x00）与未映射（0xF0）静默建基线，首包若已是真实按压第 1 下立刻触发绝不吞键，同时对同态重复帧去重。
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

    /// 后台蓝牙扫描与系统已连接检索必须显式传入非空 Shimano 主服务 UUID（iOS 后台蓝牙禁止传 `nil`）。
    static let targetScanServiceUUIDs: [String] = [
        shimanoService,
    ]

    /// 严格限定仅发现与订阅 `0x2AC1` 实时档位与 `0x2AC2` D-FLY 按键（骑行态与设置页验证态均不触碰 `0x2AC0`/`0x2AC3`/`0x2AC4`）。
    static let targetShimanoCharacteristicUUIDs: [String] = [
        gearStateCharacteristic,
        dFlyButtonCharacteristic,
    ]
}

/// Shimano Di2 `0x2AC2` D-FLY 按键报文有状态解析器。
///
/// 载荷布局兼容：
/// - 2 字节格式：`[counter, ch1]`（支持高 4 位标准按键码 `0x10`/`0x20`/`0x40`，以及经实车核验的紧缩按键载荷白名单 `0x03` 如 `15 03 -> 16 03 -> 17 03`）；
/// - 3–5 字节格式：`[counter, ch1, ch2, ...]`；不足 2 字节的异常短包与未核验的未知 2 字节心跳/状态帧安全忽略。
/// 每通道字节高 4 位 `(byte & 0xF0)` 含义：
/// - `0x00`：释放态（仅更新基线，不触发事件）
/// - `0xF0`：未映射通道（忽略）
/// - `0x10`：单击（`.single`）
/// - `0x20`：长按（`.long`）
/// - `0x40`：双击（`.double`）
/// 首包为空闲（`0x00`）或未映射（`0xF0`）时静默建基线；首包若已是真实按压指令，第 1 下立即触发绝不吞键，同时对后续同态重复帧去重。
nonisolated struct ShimanoDi2ButtonParser: Sendable {
    private static let channelOrder: [Di2Channel] = [.ch1, .ch2, .ch3, .ch4]
    /// 经实车核验的 2 字节紧缩按键载荷白名单（例如 ST-R7170 左键 `15 03 -> 16 03 -> 17 03`）。
    /// 未知的 2 字节固件状态/心跳载荷绝不盲目视为按键，避免误播报。
    static let verifiedCompactTwoByteButtonPayloads: Set<UInt8> = [0x03]
    /// 2 字节紧缩按键帧允许的单调步进上限（兼容快速连按或偶发丢帧与 8-bit 计数器回绕）。
    private static let maxCompactCounterForwardStep: UInt8 = 16

    private var lastChannelBytes: [Di2Channel: UInt8] = [:]
    private var lastCompactTwoByteFrame: (counter: UInt8, payload: UInt8)?

    init() {}

    /// 断连或重连时调用，清空已建立的通道基线，确保重连后按下的第 1 下可立即触发。
    mutating func resetBaseline() {
        lastChannelBytes.removeAll(keepingCapacity: true)
        lastCompactTwoByteFrame = nil
    }

    /// 解析一帧 `0x2AC2` 报文并返回本次新触发的按键事件列表（`withUnsafeBytes` 零拷贝）。
    mutating func parse(_ data: Data, at timestamp: Date = Date()) -> [Di2ButtonEvent] {
        // 至少包含 [counter, ch1] 共 2 字节；0/1 字节异常短包直接忽略且不破坏已有基线
        guard data.count >= 2 else { return [] }

        return data.withUnsafeBytes { rawBuffer -> [Di2ButtonEvent] in
            let count = rawBuffer.count
            guard count >= 2 else { return [] }

            // 2 字节格式：[counter, ch1]
            if count == 2 {
                let counter = rawBuffer[0]
                let ch1Byte = rawBuffer[1]

                // 标准高 4 位按键码（0x10 单击 / 0x20 长按 / 0x40 双击）
                if let pressType = Self.decodePressType(from: ch1Byte) {
                    lastCompactTwoByteFrame = nil
                    guard lastChannelBytes[.ch1] != ch1Byte else { return [] }
                    lastChannelBytes[.ch1] = ch1Byte
                    return [
                        Di2ButtonEvent(
                            channel: .ch1,
                            pressType: pressType,
                            timestamp: timestamp
                        )
                    ]
                }

                // 空闲态（0x00）或未映射（0xF0...0xFF）：静默建立/刷新基线，不触发事件
                if ch1Byte == 0x00 || (ch1Byte & 0xF0) == 0xF0 {
                    lastCompactTwoByteFrame = nil
                    lastChannelBytes[.ch1] = ch1Byte
                    return []
                }

                // 仅对已核实的 2 字节紧缩按键载荷（如 `0x03`）执行计数器步进与去重判定；
                // 其余未知 2 字节心跳/状态帧一律安全忽略，杜绝通配兜底误触发。
                guard Self.verifiedCompactTwoByteButtonPayloads.contains(ch1Byte) else {
                    return []
                }
                if let previous = lastCompactTwoByteFrame, previous.payload == ch1Byte {
                    let forwardDelta = counter &- previous.counter
                    if forwardDelta == 0 {
                        return []
                    }
                    if forwardDelta > Self.maxCompactCounterForwardStep {
                        // 计数器失步跳跃超过步进上限：静默重锚新基线（本帧不误触发按键），确保下一拍立即恢复正常响应而非锁死 240 拍
                        lastCompactTwoByteFrame = (counter, ch1Byte)
                        lastChannelBytes[.ch1] = ch1Byte
                        return []
                    }
                }
                lastCompactTwoByteFrame = (counter, ch1Byte)
                lastChannelBytes[.ch1] = ch1Byte
                return [
                    Di2ButtonEvent(
                        channel: .ch1,
                        pressType: .single,
                        timestamp: timestamp
                    )
                ]
            }

            // 3–5 字节标准格式：[counter, ch1, ch2, ...]
            lastCompactTwoByteFrame = nil
            let availableChannelCount = min(Self.channelOrder.count, count - 1)

            var events: [Di2ButtonEvent] = []
            for index in 0..<availableChannelCount {
                let channel = Self.channelOrder[index]
                let currentByte = rawBuffer[index + 1]

                if let previousByte = lastChannelBytes[channel], currentByte == previousByte {
                    continue
                }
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
        return data.withUnsafeBytes { rawBuffer -> Di2GearState? in
            guard rawBuffer.count >= 7 else { return nil }

            let rearRaw = Int(rawBuffer[5])
            let rearMax = Int(rawBuffer[6])
            guard validMaxRearGearRange.contains(rearMax),
                  rearRaw >= 1,
                  rearRaw <= rearMax else {
                return nil
            }

            let frontRaw = rawBuffer[3]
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

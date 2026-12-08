//
//  RideSettings.swift
//  VeloPro
//

import Foundation

/// 内置云端同步服务配置（开箱即用，前端零手动输入）。
nonisolated enum BuiltInServerConfig: Sendable {
    static let baseURL = "http://YOUR_SERVER_IP:8765"
    static let apiKey = "YOUR_SYNC_API_KEY"
    static let defaultEnableAutoSync = true
}

/// 骑行声音提示模式。
nonisolated enum AudioCueMode: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 默认：清脆克制的 iOS 系统短提示音 + 轻触感反馈（不打断背景音乐）。
    case soundEffect
    /// 中文自然人声短指令播报（优先云端神经网络人声，不可用时回退本地系统人声）。
    case voice
    /// 关闭声音提示。
    case off

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .soundEffect: "提示音"
        case .voice: "语音"
        case .off: "关闭"
        }
    }

    var isEnabled: Bool {
        self != .off
    }

    /// 单击循环切换顺序：提示音 -> 语音 -> 关闭 -> 提示音。
    var next: AudioCueMode {
        switch self {
        case .soundEffect: .voice
        case .voice: .off
        case .off: .soundEffect
        }
    }
}

/// 语音播报人声风格（云端 CosyVoice 真人神经网络人声映射：女声 / 男声）。
nonisolated enum VoiceCueSpeakerStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case female
    case male

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .female: "女声"
        case .male: "男声"
        }
    }

    /// 切换人声时的简短试听播报文本。
    var previewSpokenText: String {
        switch self {
        case .female: "语音播报已切换为女声"
        case .male: "语音播报已切换为男声"
        }
    }
}

/// 车辆类型预设，后台自动匹配对应滚阻系数与风阻面积。
nonisolated enum BikeType: String, Codable, CaseIterable, Sendable, Identifiable {
    case road
    case gravel
    case mountain
    case commuter

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .road: "公路车"
        case .gravel: "砾石车"
        case .mountain: "山地车"
        case .commuter: "通勤车"
        }
    }

    /// 默认滚动阻力系数 Crr（无量纲，按真实户外柏油/混合路况与日常轮胎校准）。
    var defaultRollingResistance: Double {
        switch self {
        case .road: 0.0060
        case .gravel: 0.0085
        case .mountain: 0.0125
        case .commuter: 0.0090
        }
    }

    /// 默认有效风阻面积 CdA（平方米，按真实户外上把位/常规坐姿与日常骑行着装校准）。
    var defaultDragArea: Double {
        switch self {
        case .road: 0.42
        case .gravel: 0.46
        case .mountain: 0.56
        case .commuter: 0.52
        }
    }

    /// v1 旧版偏竞赛风洞默认滚阻系数（仅用于旧版 UserDefaults 平滑迁移识别）。
    var legacyDefaultRollingResistance: Double {
        switch self {
        case .road: 0.0040
        case .gravel: 0.0065
        case .mountain: 0.0100
        case .commuter: 0.0075
        }
    }

    /// v1 旧版偏竞赛风洞默认风阻面积（仅用于旧版 UserDefaults 平滑迁移识别）。
    var legacyDefaultDragArea: Double {
        switch self {
        case .road: 0.32
        case .gravel: 0.36
        case .mountain: 0.45
        case .commuter: 0.42
        }
    }

    /// 判断解码得到的 `(Crr, CdA)` 是否属于 v1 旧版预设默认值。
    func matchesLegacyDefaults(rollingResistance: Double, dragArea: Double) -> Bool {
        abs(rollingResistance - legacyDefaultRollingResistance) < 1e-5
            && abs(dragArea - legacyDefaultDragArea) < 1e-4
    }
}

/// 心率训练区间（基于 Karvonen 储备心率法划分）。
nonisolated enum HeartRateZone: String, Codable, CaseIterable, Sendable, Identifiable {
    case z1 = "Z1"
    case z2 = "Z2"
    case z3 = "Z3"
    case z4 = "Z4"
    case z5 = "Z5"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .z1: "Z1 恢复"
        case .z2: "Z2 耐力"
        case .z3: "Z3 节奏"
        case .z4: "Z4 阈值"
        case .z5: "Z5 最大摄氧"
        }
    }

    /// 苹果健身风格简洁区间标题（`区间 1`~`区间 5`）。
    var appleFitnessTitle: String {
        switch self {
        case .z1: "区间 1"
        case .z2: "区间 2"
        case .z3: "区间 3"
        case .z4: "区间 4"
        case .z5: "区间 5"
        }
    }

    /// 基于给定 `RideSettings`（Karvonen 储备心率法）实时格式化精确心率范围文案，
    /// 如 `<146 次/分`、`146–157 次/分`、`158–169 次/分`、`170–182 次/分`、`183+ 次/分`。
    func bpmRangeText(for settings: RideSettings) -> String {
        let bounds = settings.heartRateZoneBoundaries()
        switch self {
        case .z1:
            return "<\(max(1, bounds.z2Lower)) 次/分"
        case .z2:
            return "\(bounds.z2Lower)–\(max(bounds.z2Lower, bounds.z3Lower - 1)) 次/分"
        case .z3:
            return "\(bounds.z3Lower)–\(max(bounds.z3Lower, bounds.z4Lower - 1)) 次/分"
        case .z4:
            return "\(bounds.z4Lower)–\(max(bounds.z4Lower, bounds.z5Lower - 1)) 次/分"
        case .z5:
            return "\(bounds.z5Lower)+ 次/分"
        }
    }

    static var zeroDistribution: [HeartRateZone: TimeInterval] {
        Dictionary(uniqueKeysWithValues: allCases.map { ($0, 0) })
    }

    static var zeroRawDistribution: [String: TimeInterval] {
        Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, 0) })
    }
}

/// 兼容多格式的心率区间分布编解码与键名规范化器。
/// 同时兼容 `"Z1"..."Z5"`、`"z1"..."z5"`、`"1"..."5"`、整型键字典以及 Swift `[Int: Double]` 交替数组。
nonisolated enum HeartRateZoneCodec: Sendable {
    static func parseZone(_ rawKey: String) -> HeartRateZone? {
        let normalized = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let direct = HeartRateZone(rawValue: normalized) {
            return direct
        }
        switch normalized {
        case "1": return .z1
        case "2": return .z2
        case "3": return .z3
        case "4": return .z4
        case "5": return .z5
        default: return nil
        }
    }

    static func parseZone(_ intKey: Int) -> HeartRateZone? {
        switch intKey {
        case 1: return .z1
        case 2: return .z2
        case 3: return .z3
        case 4: return .z4
        case 5: return .z5
        default: return nil
        }
    }

    /// 将字符串键字典规范化为标准 `"Z1"..."Z5"` 分布。
    static func normalize(_ raw: [String: TimeInterval]) -> [String: TimeInterval] {
        var result = HeartRateZone.zeroRawDistribution
        for (key, value) in raw {
            guard let zone = parseZone(key), value.isFinite else { continue }
            result[zone.rawValue, default: 0] += max(0, value)
        }
        return result
    }

    /// 将整型键字典规范化为标准 `"Z1"..."Z5"` 分布。
    static func normalize(_ raw: [Int: TimeInterval]) -> [String: TimeInterval] {
        var result = HeartRateZone.zeroRawDistribution
        for (key, value) in raw {
            guard let zone = parseZone(key), value.isFinite else { continue }
            result[zone.rawValue, default: 0] += max(0, value)
        }
        return result
    }

    /// 从任意兼容 JSON 结构解码心率区间耗时字典。
    static func decode<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> [String: TimeInterval] {
        guard container.contains(key) else {
            return HeartRateZone.zeroRawDistribution
        }
        if (try? container.decodeNil(forKey: key)) == true {
            return HeartRateZone.zeroRawDistribution
        }
        if let stringDict = try? container.decode([String: TimeInterval].self, forKey: key) {
            return normalize(stringDict)
        }
        if let intDict = try? container.decode([Int: TimeInterval].self, forKey: key) {
            return normalize(intDict)
        }
        if let wrapper = try? container.decode(HeartRateZoneArrayOrDictWrapper.self, forKey: key) {
            return wrapper.normalized
        }
        return HeartRateZone.zeroRawDistribution
    }
}

private nonisolated struct HeartRateZoneArrayOrDictWrapper: Decodable {
    let normalized: [String: TimeInterval]

    init(from decoder: any Decoder) throws {
        if var unkeyed = try? decoder.unkeyedContainer() {
            var result = HeartRateZone.zeroRawDistribution
            while !unkeyed.isAtEnd {
                let parsedZone: HeartRateZone?
                if let intKey = try? unkeyed.decode(Int.self) {
                    parsedZone = HeartRateZoneCodec.parseZone(intKey)
                } else if let strKey = try? unkeyed.decode(String.self) {
                    parsedZone = HeartRateZoneCodec.parseZone(strKey)
                } else {
                    break
                }
                guard !unkeyed.isAtEnd else { break }
                let value = (try? unkeyed.decode(TimeInterval.self)) ?? 0
                if let zone = parsedZone, value.isFinite {
                    result[zone.rawValue, default: 0] += max(0, value)
                }
            }
            self.normalized = result
            return
        }
        self.normalized = HeartRateZone.zeroRawDistribution
    }
}

/// 已绑定的标准 BLE CSC 踏频传感器持久化信息（用于 CoreBluetooth 静默回连与电量缓存）。
nonisolated struct CadenceSensorBinding: Codable, Sendable, Equatable {
    /// CoreBluetooth 外设标识符（`CBPeripheral.identifier.uuidString`）。
    var peripheralUUID: String
    /// 传感器广播名称（如 `XOSS ARENA C5368`）。
    var name: String
    /// 最近一次读取的标准电池电量百分比（0–100）。
    var lastBatteryLevel: Int?
    /// 最近一次电池电量读取时间。
    var lastBatteryUpdatedAt: Date?

    init(
        peripheralUUID: String,
        name: String,
        lastBatteryLevel: Int? = nil,
        lastBatteryUpdatedAt: Date? = nil
    ) {
        self.peripheralUUID = peripheralUUID
        self.name = name
        self.lastBatteryLevel = lastBatteryLevel.map { min(100, max(0, $0)) }
        self.lastBatteryUpdatedAt = lastBatteryUpdatedAt
    }
}

/// Shimano Di2 D-FLY 按键通道（左握把常用通道 1 与通道 2）。
nonisolated enum Di2Channel: Int, Codable, CaseIterable, Identifiable, Sendable {
    case ch1 = 1
    case ch2 = 2
    case ch3 = 3
    case ch4 = 4

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .ch1: "通道 1"
        case .ch2: "通道 2"
        case .ch3: "通道 3"
        case .ch4: "通道 4"
        }
    }

    var leftHoodTitle: String {
        switch self {
        case .ch1: "左键上"
        case .ch2: "左键下"
        case .ch3: "通道 3"
        case .ch4: "通道 4"
        }
    }
}

/// Shimano Di2 D-FLY 按键触发手势类型。
nonisolated enum Di2PressType: String, Codable, CaseIterable, Identifiable, Sendable {
    case single
    case double
    case long

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .single: "单击"
        case .double: "双击"
        case .long: "长按"
        }
    }
}

/// Shimano Di2 D-FLY 按键映射动作（仅保留无操作与实时数据语音播报）。
nonisolated enum Di2Action: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case announceRideMetrics

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: "无"
        case .announceRideMetrics: "实时播报"
        }
    }
}

/// Di2 按键实时播报速度指标模式（平均速度 / 当前时速）。
nonisolated enum Di2SpeedAnnouncementMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case averageSpeed
    case currentSpeed

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .averageSpeed: "平均速度"
        case .currentSpeed: "当前时速"
        }
    }
}

/// 左握把 D-FLY 6 槽位（通道 1/2 × 单击/双击/长按）动作映射表。
/// 默认仅将通道 1 单击设为「播报实时数据」，其余 5 槽位均为「无操作」以杜绝误触。
nonisolated struct Di2ButtonActionMap: Codable, Equatable, Sendable {
    var ch1Single: Di2Action
    var ch1Double: Di2Action
    var ch1Long: Di2Action
    var ch2Single: Di2Action
    var ch2Double: Di2Action
    var ch2Long: Di2Action

    static let `default` = Di2ButtonActionMap()

    init(
        ch1Single: Di2Action = .announceRideMetrics,
        ch1Double: Di2Action = .none,
        ch1Long: Di2Action = .none,
        ch2Single: Di2Action = .none,
        ch2Double: Di2Action = .none,
        ch2Long: Di2Action = .none
    ) {
        self.ch1Single = ch1Single
        self.ch1Double = ch1Double
        self.ch1Long = ch1Long
        self.ch2Single = ch2Single
        self.ch2Double = ch2Double
        self.ch2Long = ch2Long
    }

    private enum CodingKeys: String, CodingKey {
        case ch1Single
        case ch1Double
        case ch1Long
        case ch2Single
        case ch2Double
        case ch2Long
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Di2ButtonActionMap.default
        self.ch1Single = (try? container.decodeIfPresent(Di2Action.self, forKey: .ch1Single)) ?? defaults.ch1Single
        self.ch1Double = (try? container.decodeIfPresent(Di2Action.self, forKey: .ch1Double)) ?? defaults.ch1Double
        self.ch1Long = (try? container.decodeIfPresent(Di2Action.self, forKey: .ch1Long)) ?? defaults.ch1Long
        self.ch2Single = (try? container.decodeIfPresent(Di2Action.self, forKey: .ch2Single)) ?? defaults.ch2Single
        self.ch2Double = (try? container.decodeIfPresent(Di2Action.self, forKey: .ch2Double)) ?? defaults.ch2Double
        self.ch2Long = (try? container.decodeIfPresent(Di2Action.self, forKey: .ch2Long)) ?? defaults.ch2Long
    }

    func action(for channel: Di2Channel, pressType: Di2PressType) -> Di2Action {
        switch (channel, pressType) {
        case (.ch1, .single): ch1Single
        case (.ch1, .double): ch1Double
        case (.ch1, .long): ch1Long
        case (.ch2, .single): ch2Single
        case (.ch2, .double): ch2Double
        case (.ch2, .long): ch2Long
        case (.ch3, _), (.ch4, _): .none
        }
    }

    mutating func setAction(_ action: Di2Action, for channel: Di2Channel, pressType: Di2PressType) {
        switch (channel, pressType) {
        case (.ch1, .single): ch1Single = action
        case (.ch1, .double): ch1Double = action
        case (.ch1, .long): ch1Long = action
        case (.ch2, .single): ch2Single = action
        case (.ch2, .double): ch2Double = action
        case (.ch2, .long): ch2Long = action
        case (.ch3, _), (.ch4, _): break
        }
    }
}

/// 已绑定的 Shimano Di2 电子变速设备持久化信息（用于骑行定向静默回连与电量缓存）。
nonisolated struct Di2DeviceBinding: Codable, Equatable, Sendable {
    var peripheralUUID: String
    var name: String
    var lastBatteryLevel: Int?
    var lastBatteryUpdatedAt: Date?

    init(
        peripheralUUID: String,
        name: String,
        lastBatteryLevel: Int? = nil,
        lastBatteryUpdatedAt: Date? = nil
    ) {
        self.peripheralUUID = peripheralUUID
        self.name = name
        self.lastBatteryLevel = lastBatteryLevel.map { min(100, max(0, $0)) }
        self.lastBatteryUpdatedAt = lastBatteryUpdatedAt
    }
}

/// Shimano Di2 / 通用电子变速牙盘规格配置（支持单盘 1x `24...62T` 与双盘 2x `20...65T`）。
nonisolated enum Di2ChainringConfig: Codable, Equatable, Sendable {
    case single1x(teeth: Int)
    case double2x(smallTeeth: Int, largeTeeth: Int)

    static let single1xTeethRange: ClosedRange<Int> = 24...62
    static let double2xTeethRange: ClosedRange<Int> = 20...65
    static let default1x: Di2ChainringConfig = .single1x(teeth: 52)
    static let default2x: Di2ChainringConfig = .double2x(smallTeeth: 36, largeTeeth: 52)

    struct Double2xPreset: Equatable, Sendable, Identifiable {
        let smallTeeth: Int
        let largeTeeth: Int

        var id: String { "\(largeTeeth)-\(smallTeeth)" }
        var displayLabel: String { "\(largeTeeth)-\(smallTeeth)T" }
        var config: Di2ChainringConfig { .double2x(smallTeeth: smallTeeth, largeTeeth: largeTeeth) }
    }

    static let double2xPresets: [Double2xPreset] = [
        Double2xPreset(smallTeeth: 34, largeTeeth: 50),
        Double2xPreset(smallTeeth: 36, largeTeeth: 52),
        Double2xPreset(smallTeeth: 40, largeTeeth: 54),
    ]

    var isSingle1x: Bool {
        if case .single1x = self { return true }
        return false
    }

    var displayLabel: String {
        switch self {
        case .single1x(let teeth):
            return "\(Self.clampedSingleTeeth(teeth))T"
        case .double2x(let smallTeeth, let largeTeeth):
            let clamped = Self.clampedDoubleTeeth(small: smallTeeth, large: largeTeeth)
            return "\(clamped.large)-\(clamped.small)T"
        }
    }

    /// 将硬件上报的前拨档位索引解析为精确前盘齿数。
    /// - 单盘模式（硬件无前拨 `frontIndex == nil`）：返回单盘配置齿数；若出现多盘前拨索引则返回 `nil`；
    /// - 双盘模式：`1` = 小盘、`2` = 大盘；缺失前拨索引 `nil` 或其他越界索引严格返回 `nil`，绝不硬猜大盘。
    func frontTeeth(for frontIndex: Int?) -> Int? {
        switch self {
        case .single1x(let teeth):
            guard frontIndex == nil else { return nil }
            return Self.clampedSingleTeeth(teeth)
        case .double2x(let smallTeeth, let largeTeeth):
            let clamped = Self.clampedDoubleTeeth(small: smallTeeth, large: largeTeeth)
            switch frontIndex {
            case 1:
                return clamped.small
            case 2:
                return clamped.large
            default:
                return nil
            }
        }
    }

    static func clampedSingleTeeth(_ raw: Int) -> Int {
        min(single1xTeethRange.upperBound, max(single1xTeethRange.lowerBound, raw))
    }

    static func clampedDoubleTeeth(small rawSmall: Int, large rawLarge: Int) -> (small: Int, large: Int) {
        let clampedA = min(double2xTeethRange.upperBound, max(double2xTeethRange.lowerBound, rawSmall))
        let clampedB = min(double2xTeethRange.upperBound, max(double2xTeethRange.lowerBound, rawLarge))
        let small = min(clampedA, clampedB)
        let large = max(clampedA, clampedB)
        return (small: small, large: max(small, large))
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case teeth
        case smallTeeth
        case largeTeeth
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = (try? container.decodeIfPresent(String.self, forKey: .kind)) ?? "single1x"
        switch kind {
        case "double2x":
            let small = (try? container.decodeIfPresent(Int.self, forKey: .smallTeeth)) ?? 36
            let large = (try? container.decodeIfPresent(Int.self, forKey: .largeTeeth)) ?? 52
            let clamped = Self.clampedDoubleTeeth(small: small, large: large)
            self = .double2x(smallTeeth: clamped.small, largeTeeth: clamped.large)
        default:
            let teeth = (try? container.decodeIfPresent(Int.self, forKey: .teeth)) ?? 52
            self = .single1x(teeth: Self.clampedSingleTeeth(teeth))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .single1x(let teeth):
            try container.encode("single1x", forKey: .kind)
            try container.encode(Self.clampedSingleTeeth(teeth), forKey: .teeth)
        case .double2x(let smallTeeth, let largeTeeth):
            let clamped = Self.clampedDoubleTeeth(small: smallTeeth, large: largeTeeth)
            try container.encode("double2x", forKey: .kind)
            try container.encode(clamped.small, forKey: .smallTeeth)
            try container.encode(clamped.large, forKey: .largeTeeth)
        }
    }
}

/// Shimano 12 速公路飞轮原厂精确齿数表（严格按 `index 1 = 最轻最大飞` -> `index 12 = 最重 11T` 顺序定义）。
nonisolated enum Di2CassettePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case shimano12s11to34
    case shimano12s11to30
    case shimano12s11to36

    var id: String { rawValue }

    /// 12 速飞轮齿数数组（下标 `0` 对应 1 档最轻最大飞，下标 `11` 对应 12 档最重 11T）。
    var cogTeeth: [Int] {
        switch self {
        case .shimano12s11to34:
            return [34, 30, 27, 24, 21, 19, 17, 15, 14, 13, 12, 11]
        case .shimano12s11to30:
            return [30, 27, 24, 21, 19, 17, 16, 15, 14, 13, 12, 11]
        case .shimano12s11to36:
            return [36, 32, 28, 24, 21, 19, 17, 15, 14, 13, 12, 11]
        }
    }

    var displayLabel: String {
        switch self {
        case .shimano12s11to34: "11-34T"
        case .shimano12s11to30: "11-30T"
        case .shimano12s11to36: "11-36T"
        }
    }

    /// 根据后拨档位索引（`1...12`）查表获取对应飞轮齿数。
    func teeth(forRearIndex rearIndex: Int) -> Int? {
        guard rearIndex >= 1, rearIndex <= cogTeeth.count else { return nil }
        return cogTeeth[rearIndex - 1]
    }
}

/// 解析后的单次 Di2 齿比快照（前盘齿数 × 后飞轮齿数 + 齿比）。
nonisolated struct Di2ResolvedGear: Equatable, Sendable {
    let frontIndex: Int?
    let rearIndex: Int
    let frontTeeth: Int
    let rearTeeth: Int

    var ratio: Double {
        guard rearTeeth > 0 else { return 0 }
        return Double(frontTeeth) / Double(rearTeeth)
    }

    var combinationText: String {
        "\(frontTeeth)×\(rearTeeth)T"
    }
}

/// Shimano Di2 / 通用传动齿比配置（牙盘规格 + Shimano 12 速预设或通用 8~13 速自定义飞轮齿数组）。
nonisolated struct Di2DrivetrainConfig: Codable, Equatable, Sendable {
    static let validCassetteSpeedCountRange: ClosedRange<Int> = 8...13
    static let validCassetteCogTeethRange: ClosedRange<Int> = 9...60

    var chainring: Di2ChainringConfig
    var cassettePreset: Di2CassettePreset
    /// 可选自定义飞轮齿数组（支持 8~13 速，严格按 1 档最轻大飞 -> 末档最重小飞单调递减，如 `[42, 36, ..., 11]`）。
    /// 为 `nil` 时沿用 `cassettePreset.cogTeeth`，与既有 12 速预设协议 100% 兼容。
    var customCassetteCogs: [Int]?

    static let default1x52 = Di2DrivetrainConfig(
        chainring: .single1x(teeth: 52),
        cassettePreset: .shimano12s11to34
    )

    init(
        chainring: Di2ChainringConfig = .single1x(teeth: 52),
        cassettePreset: Di2CassettePreset = .shimano12s11to34,
        customCassetteCogs: [Int]? = nil
    ) {
        self.chainring = chainring
        self.cassettePreset = cassettePreset
        self.customCassetteCogs = Self.sanitizeCustomCassetteCogs(customCassetteCogs)
    }

    /// 校验并规范化自定义飞轮齿数组（长度 8~13 速，齿数 9~60T，严格单调递减，支持自动降序归一化）。
    static func sanitizeCustomCassetteCogs(_ raw: [Int]?) -> [Int]? {
        guard let raw, validCassetteSpeedCountRange.contains(raw.count) else {
            return nil
        }
        guard raw.allSatisfy({ validCassetteCogTeethRange.contains($0) }) else {
            return nil
        }
        let uniqueSortedDesc = Array(Set(raw)).sorted(by: >)
        guard uniqueSortedDesc.count == raw.count else {
            return nil
        }
        return uniqueSortedDesc
    }

    private enum CodingKeys: String, CodingKey {
        case chainring
        case cassettePreset
        case customCassetteCogs
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.chainring = (try? container.decodeIfPresent(Di2ChainringConfig.self, forKey: .chainring))
            ?? Self.default1x52.chainring
        self.cassettePreset = (try? container.decodeIfPresent(Di2CassettePreset.self, forKey: .cassettePreset))
            ?? Self.default1x52.cassettePreset
        let rawCustom = try? container.decodeIfPresent([Int].self, forKey: .customCassetteCogs)
        self.customCassetteCogs = Self.sanitizeCustomCassetteCogs(rawCustom)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(chainring, forKey: .chainring)
        try container.encode(cassettePreset, forKey: .cassettePreset)
        if let sanitizedCustom = Self.sanitizeCustomCassetteCogs(customCassetteCogs) {
            try container.encode(sanitizedCustom, forKey: .customCassetteCogs)
        }
    }

    /// 生效飞轮齿数表（优先自定义 8~13 速数组，未配置时采用预设 12 速齿数表）。
    var effectiveCassetteCogs: [Int] {
        Self.sanitizeCustomCassetteCogs(customCassetteCogs) ?? cassettePreset.cogTeeth
    }

    var rearSpeedCount: Int {
        effectiveCassetteCogs.count
    }

    var cassetteDisplayLabel: String {
        if let custom = Self.sanitizeCustomCassetteCogs(customCassetteCogs),
           let largest = custom.first,
           let smallest = custom.last {
            return "\(smallest)-\(largest)T(\(custom.count)速)"
        }
        return cassettePreset.displayLabel
    }

    var specSummaryLabel: String {
        "\(chainring.displayLabel) · \(cassetteDisplayLabel)"
    }

    /// 稳定指纹摘要（供云端档案签名与 AI 上下文指纹双端对齐）。
    var fingerprintToken: String {
        let chainringToken: String = switch chainring {
        case .single1x(let teeth):
            "1x\(Di2ChainringConfig.clampedSingleTeeth(teeth))"
        case .double2x(let small, let large):
            {
                let clamped = Di2ChainringConfig.clampedDoubleTeeth(small: small, large: large)
                return "2x\(clamped.small)-\(clamped.large)"
            }()
        }
        let cogsToken = effectiveCassetteCogs.map(String.init).joined(separator: ",")
        return "\(chainringToken)@\(cogsToken)"
    }

    /// 按后拨档位索引（`1...rearSpeedCount`）查表获取对应飞轮齿数。
    func rearTeeth(forRearIndex rearIndex: Int) -> Int? {
        let cogs = effectiveCassetteCogs
        guard rearIndex >= 1, rearIndex <= cogs.count else { return nil }
        return cogs[rearIndex - 1]
    }

    /// 结合当前传动配置，将硬件上报的前后档位索引换算为精确前后齿数与齿比。
    func resolveGear(frontIndex: Int?, rearIndex: Int) -> Di2ResolvedGear? {
        guard let rearTeeth = rearTeeth(forRearIndex: rearIndex), rearTeeth > 0 else {
            return nil
        }
        guard let frontTeeth = chainring.frontTeeth(for: frontIndex), frontTeeth > 0 else {
            return nil
        }
        return Di2ResolvedGear(
            frontIndex: frontIndex,
            rearIndex: rearIndex,
            frontTeeth: frontTeeth,
            rearTeeth: rearTeeth
        )
    }
}

/// 用户骑行物理参数、心率阈值、自动启停、声音提示与云端同步配置。
nonisolated struct RideSettings: Codable, Sendable, Equatable {
    /// 骑行者体重（kg，未授权或未填写健康数据时默认 70.0 kg）。
    var riderWeightKg: Double
    /// 用户是否手动微调过体重（为 false 时允许 Apple 健康自动更新）。
    var hasCustomRiderWeight: Bool
    /// 整车重量（kg）。
    var bikeWeightKg: Double
    /// 车型预设。
    var bikeType: BikeType
    /// 滚动阻力系数 Crr（随车型自动匹配）。
    var rollingResistanceCoefficient: Double
    /// 有效风阻面积 CdA（m²，随车型自动匹配）。
    var dragAreaCdA: Double
    /// 最大心率（bpm，自动根据 Apple 健康出生日期按 Tanaka 公式 `208 - 0.7 * 年龄` 推算，默认 190 bpm；骑行实测连续 5 秒突破时自动上调）。
    var maxHeartRate: Int
    /// 静息心率（bpm，自动从 Apple 健康读取最近样本并受骑行稳态最低心率交叉校验，无数据时静默回退 60 bpm）。
    var restingHeartRate: Int
    /// 骑行移动中观测到的真实稳态最低有效心率（连续 >= 5 秒，落入 `PhysiologyBounds.validHeartRateSampleRange`），用于反证校验静息心率上限。
    var observedLowestActiveHeartRate: Int?
    /// 骑行中观测到的真实稳态峰值心率（连续 >= 5 秒，上限 `PhysiologyBounds.validMaxHeartRateRange.upperBound`），避免 Tanaka 公式将实测高最大心率回调。
    var observedPeakHeartRate: Int?
    /// 用户是否手动锁定最大心率（为 false 时允许实测突破与健康档案自动更新）。
    var isMaxHeartRateLockedManually: Bool
    /// 用户是否手动锁定静息心率（为 false 时允许健康档案与交叉校验自动更新）。
    var isRestingHeartRateLockedManually: Bool
    /// 是否开启骑行屏幕锁定防误触。
    var isScreenLockEnabled: Bool
    /// 是否启用自动启停。
    var isAutoPauseEnabled: Bool
    /// 触发自动暂停的速度阈值（km/h）。
    var autoPauseSpeedThresholdKmh: Double
    /// 触发自动恢复的速度阈值（km/h，与暂停阈值构成滞回区间）。
    var autoResumeSpeedThresholdKmh: Double
    /// 低于暂停阈值后的持续防抖时间（秒）。
    var autoPauseDelaySeconds: TimeInterval
    /// 自动恢复需离开停车锚点的最小距离（米）。
    var autoResumeDistanceMeters: Double
    /// 声音提示模式（默认清脆提示音）。
    var audioCueMode: AudioCueMode
    /// 语音播报人声风格（默认女声；旧版设置 JSON 缺键时平滑回退 `.female`）。
    var voiceCueSpeakerStyle: VoiceCueSpeakerStyle
    /// 云端同步服务器基础地址（默认内置）。
    var serverBaseURL: String
    /// 云端同步访问密钥（对应请求头 `X-API-Key`，默认内置）。
    var serverAPIKey: String
    /// 骑行结束后是否自动同步至云端（默认开启）。
    var enableAutoSync: Bool
    /// 骑行物理参数默认校准版本（v2 启用真实路况 Crr/CdA 校准并自动迁移 v1 旧默认值）。
    var physicsCalibrationVersion: Int
    /// 已绑定的 BLE 踏频传感器配置（未绑定或旧版设置 JSON 缺省时为 nil）。
    var pairedCadenceSensor: CadenceSensorBinding?
    /// 已绑定的 Shimano Di2 电子变速设备配置（未绑定或旧版设置 JSON 缺省时为 nil）。
    var pairedDi2Device: Di2DeviceBinding?
    /// Shimano Di2 左握把 D-FLY 按键动作映射表（旧版设置 JSON 缺省时自动回退默认预设）。
    var di2ActionMap: Di2ButtonActionMap
    /// Shimano Di2 按键播报速度口径（默认平均速度；旧版设置 JSON 缺省时自动回退 `.averageSpeed`）。
    var di2SpeedAnnouncementMode: Di2SpeedAnnouncementMode
    /// Shimano Di2 传动齿比配置（默认单盘 52T + 11-34T 12 速飞轮，旧版设置 JSON 缺省时自动回退默认）。
    var di2DrivetrainConfig: Di2DrivetrainConfig
    /// 本地用户档案（车种/体重/车重/心率基线/锁定态/踏频设备摘要）最后一次变更的 UTC 时间戳（双向同步冲突裁决依据）。
    var profileUpdatedAt: Date?
    /// 是否已完成过基于本地历史有效骑行的首次自适应心率回溯校准。
    var hasCompletedHistoricalHeartRateCalibration: Bool

    static let userDefaultsKey = "com.aaron.VeloPro.rideSettings"
    static let currentPhysicsCalibrationVersion: Int = 2
    static let `default` = RideSettings()

    init(
        riderWeightKg: Double = 70.0,
        hasCustomRiderWeight: Bool = false,
        bikeWeightKg: Double = 9.0,
        bikeType: BikeType = .road,
        rollingResistanceCoefficient: Double? = nil,
        dragAreaCdA: Double? = nil,
        maxHeartRate: Int = PhysiologyBounds.defaultMaxHeartRate,
        restingHeartRate: Int = PhysiologyBounds.defaultRestingHeartRate,
        observedLowestActiveHeartRate: Int? = nil,
        observedPeakHeartRate: Int? = nil,
        isMaxHeartRateLockedManually: Bool = false,
        isRestingHeartRateLockedManually: Bool = false,
        isScreenLockEnabled: Bool = false,
        isAutoPauseEnabled: Bool = true,
        autoPauseSpeedThresholdKmh: Double = 3.0,
        autoResumeSpeedThresholdKmh: Double = 5.0,
        autoPauseDelaySeconds: TimeInterval = 3.0,
        autoResumeDistanceMeters: Double = 12.0,
        audioCueMode: AudioCueMode = .soundEffect,
        voiceCueSpeakerStyle: VoiceCueSpeakerStyle = .female,
        serverBaseURL: String = BuiltInServerConfig.baseURL,
        serverAPIKey: String = BuiltInServerConfig.apiKey,
        enableAutoSync: Bool = BuiltInServerConfig.defaultEnableAutoSync,
        physicsCalibrationVersion: Int = RideSettings.currentPhysicsCalibrationVersion,
        pairedCadenceSensor: CadenceSensorBinding? = nil,
        pairedDi2Device: Di2DeviceBinding? = nil,
        di2ActionMap: Di2ButtonActionMap = .default,
        di2SpeedAnnouncementMode: Di2SpeedAnnouncementMode = .averageSpeed,
        di2DrivetrainConfig: Di2DrivetrainConfig = .default1x52,
        profileUpdatedAt: Date? = nil,
        hasCompletedHistoricalHeartRateCalibration: Bool = false
    ) {
        self.riderWeightKg = riderWeightKg
        self.hasCustomRiderWeight = hasCustomRiderWeight
        self.bikeWeightKg = bikeWeightKg
        self.bikeType = bikeType
        self.rollingResistanceCoefficient = rollingResistanceCoefficient ?? bikeType.defaultRollingResistance
        self.dragAreaCdA = dragAreaCdA ?? bikeType.defaultDragArea
        self.maxHeartRate = maxHeartRate
        self.restingHeartRate = restingHeartRate
        self.observedLowestActiveHeartRate = observedLowestActiveHeartRate
        self.observedPeakHeartRate = observedPeakHeartRate
        self.isMaxHeartRateLockedManually = isMaxHeartRateLockedManually
        self.isRestingHeartRateLockedManually = isRestingHeartRateLockedManually
        self.isScreenLockEnabled = isScreenLockEnabled
        self.isAutoPauseEnabled = isAutoPauseEnabled
        self.autoPauseSpeedThresholdKmh = autoPauseSpeedThresholdKmh
        self.autoResumeSpeedThresholdKmh = autoResumeSpeedThresholdKmh
        self.autoPauseDelaySeconds = autoPauseDelaySeconds
        self.autoResumeDistanceMeters = autoResumeDistanceMeters
        self.audioCueMode = audioCueMode
        self.voiceCueSpeakerStyle = voiceCueSpeakerStyle
        self.serverBaseURL = serverBaseURL
        self.serverAPIKey = serverAPIKey
        self.enableAutoSync = enableAutoSync
        self.physicsCalibrationVersion = physicsCalibrationVersion
        self.pairedCadenceSensor = pairedCadenceSensor
        self.pairedDi2Device = pairedDi2Device
        self.di2ActionMap = di2ActionMap
        self.di2SpeedAnnouncementMode = di2SpeedAnnouncementMode
        self.di2DrivetrainConfig = di2DrivetrainConfig
        self.profileUpdatedAt = profileUpdatedAt
        self.hasCompletedHistoricalHeartRateCalibration = hasCompletedHistoricalHeartRateCalibration
    }

    private enum CodingKeys: String, CodingKey {
        case riderWeightKg
        case hasCustomRiderWeight
        case bikeWeightKg
        case bikeType
        case rollingResistanceCoefficient
        case dragAreaCdA
        case maxHeartRate
        case restingHeartRate
        case observedLowestActiveHeartRate
        case observedPeakHeartRate
        case isMaxHeartRateLockedManually
        case isRestingHeartRateLockedManually
        case isScreenLockEnabled
        case isAutoPauseEnabled
        case autoPauseSpeedThresholdKmh
        case autoResumeSpeedThresholdKmh
        case autoPauseDelaySeconds
        case autoResumeDistanceMeters
        case audioCueMode
        case voiceCueSpeakerStyle
        case isVoiceAnnouncementEnabled // 仅用于向后兼容旧版 UserDefaults 解码
        case serverBaseURL
        case serverAPIKey
        case enableAutoSync
        case physicsCalibrationVersion
        case pairedCadenceSensor
        case pairedDi2Device
        case di2ActionMap
        case di2SpeedAnnouncementMode
        case di2DrivetrainConfig
        case profileUpdatedAt
        case hasCompletedHistoricalHeartRateCalibration
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RideSettings.default
        let decodedBikeType = try container.decodeIfPresent(BikeType.self, forKey: .bikeType) ?? defaults.bikeType
        let decodedCalibrationVersion = try container.decodeIfPresent(Int.self, forKey: .physicsCalibrationVersion) ?? 1

        self.riderWeightKg = try container.decodeIfPresent(Double.self, forKey: .riderWeightKg) ?? defaults.riderWeightKg
        self.hasCustomRiderWeight = try container.decodeIfPresent(Bool.self, forKey: .hasCustomRiderWeight) ?? defaults.hasCustomRiderWeight
        self.bikeWeightKg = try container.decodeIfPresent(Double.self, forKey: .bikeWeightKg) ?? defaults.bikeWeightKg
        self.bikeType = decodedBikeType

        let decodedRollingResistance = try container.decodeIfPresent(Double.self, forKey: .rollingResistanceCoefficient)
        let decodedDragArea = try container.decodeIfPresent(Double.self, forKey: .dragAreaCdA)
        let shouldMigrateLegacyPhysicsDefaults: Bool
        if decodedCalibrationVersion < Self.currentPhysicsCalibrationVersion {
            if let decodedRollingResistance, let decodedDragArea {
                shouldMigrateLegacyPhysicsDefaults = decodedBikeType.matchesLegacyDefaults(
                    rollingResistance: decodedRollingResistance,
                    dragArea: decodedDragArea
                )
            } else {
                shouldMigrateLegacyPhysicsDefaults = true
            }
        } else {
            shouldMigrateLegacyPhysicsDefaults = false
        }

        if shouldMigrateLegacyPhysicsDefaults {
            self.rollingResistanceCoefficient = decodedBikeType.defaultRollingResistance
            self.dragAreaCdA = decodedBikeType.defaultDragArea
        } else {
            self.rollingResistanceCoefficient = decodedRollingResistance ?? decodedBikeType.defaultRollingResistance
            self.dragAreaCdA = decodedDragArea ?? decodedBikeType.defaultDragArea
        }
        self.physicsCalibrationVersion = max(decodedCalibrationVersion, Self.currentPhysicsCalibrationVersion)
        self.maxHeartRate = try container.decodeIfPresent(Int.self, forKey: .maxHeartRate) ?? defaults.maxHeartRate
        let decodedObservedLowestActiveHR = try container.decodeIfPresent(Int.self, forKey: .observedLowestActiveHeartRate)
        let decodedObservedPeakHR = try container.decodeIfPresent(Int.self, forKey: .observedPeakHeartRate)
        let decodedIsMaxLocked = try container.decodeIfPresent(Bool.self, forKey: .isMaxHeartRateLockedManually) ?? false
        let decodedIsRestLocked = try container.decodeIfPresent(Bool.self, forKey: .isRestingHeartRateLockedManually) ?? false
        self.observedLowestActiveHeartRate = decodedObservedLowestActiveHR
        self.observedPeakHeartRate = decodedObservedPeakHR
        self.isMaxHeartRateLockedManually = decodedIsMaxLocked
        self.isRestingHeartRateLockedManually = decodedIsRestLocked

        let rawRestingHR = try container.decodeIfPresent(Int.self, forKey: .restingHeartRate) ?? defaults.restingHeartRate
        // 解码迁移护栏：旧缓存若被白天异常读数污染（越出 `PhysiologyBounds.validRestingHeartRateRange`），自动无感清洗回安全基线
        let sanitizedRestingHR = PhysiologyBounds.sanitizeRestingHeartRate(rawRestingHR)
        if !decodedIsRestLocked, let lowestActive = decodedObservedLowestActiveHR {
            let ceiling = HeartRateBaselineCalibrator.restingHeartRateCeiling(
                observedLowestActiveHeartRate: lowestActive
            )
            self.restingHeartRate = min(sanitizedRestingHR, ceiling)
        } else {
            self.restingHeartRate = sanitizedRestingHR
        }
        self.isScreenLockEnabled = try container.decodeIfPresent(Bool.self, forKey: .isScreenLockEnabled) ?? defaults.isScreenLockEnabled
        self.isAutoPauseEnabled = try container.decodeIfPresent(Bool.self, forKey: .isAutoPauseEnabled) ?? defaults.isAutoPauseEnabled
        self.autoPauseSpeedThresholdKmh = try container.decodeIfPresent(Double.self, forKey: .autoPauseSpeedThresholdKmh)
            ?? defaults.autoPauseSpeedThresholdKmh
        self.autoResumeSpeedThresholdKmh = try container.decodeIfPresent(Double.self, forKey: .autoResumeSpeedThresholdKmh)
            ?? defaults.autoResumeSpeedThresholdKmh
        self.autoPauseDelaySeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .autoPauseDelaySeconds)
            ?? defaults.autoPauseDelaySeconds
        self.autoResumeDistanceMeters = try container.decodeIfPresent(Double.self, forKey: .autoResumeDistanceMeters)
            ?? defaults.autoResumeDistanceMeters

        if let decodedMode = try container.decodeIfPresent(AudioCueMode.self, forKey: .audioCueMode) {
            self.audioCueMode = decodedMode
        } else if let legacyVoiceEnabled = try container.decodeIfPresent(Bool.self, forKey: .isVoiceAnnouncementEnabled) {
            self.audioCueMode = legacyVoiceEnabled ? .soundEffect : .off
        } else {
            self.audioCueMode = defaults.audioCueMode
        }
        self.voiceCueSpeakerStyle = (try? container.decodeIfPresent(
            VoiceCueSpeakerStyle.self,
            forKey: .voiceCueSpeakerStyle
        )) ?? defaults.voiceCueSpeakerStyle

        let decodedURL = try container.decodeIfPresent(String.self, forKey: .serverBaseURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedKey = try container.decodeIfPresent(String.self, forKey: .serverAPIKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hadLegacyEmptyServer = (decodedURL ?? "").isEmpty && (decodedKey ?? "").isEmpty

        if let decodedURL, !decodedURL.isEmpty {
            self.serverBaseURL = decodedURL
        } else {
            self.serverBaseURL = BuiltInServerConfig.baseURL
        }

        if let decodedKey, !decodedKey.isEmpty {
            self.serverAPIKey = decodedKey
        } else {
            self.serverAPIKey = BuiltInServerConfig.apiKey
        }

        if let decodedAutoSync = try container.decodeIfPresent(Bool.self, forKey: .enableAutoSync) {
            self.enableAutoSync = hadLegacyEmptyServer ? BuiltInServerConfig.defaultEnableAutoSync : decodedAutoSync
        } else {
            self.enableAutoSync = defaults.enableAutoSync
        }

        self.pairedCadenceSensor = try container.decodeIfPresent(
            CadenceSensorBinding.self,
            forKey: .pairedCadenceSensor
        )
        self.pairedDi2Device = try container.decodeIfPresent(
            Di2DeviceBinding.self,
            forKey: .pairedDi2Device
        )
        self.di2ActionMap = try container.decodeIfPresent(
            Di2ButtonActionMap.self,
            forKey: .di2ActionMap
        ) ?? defaults.di2ActionMap
        self.di2SpeedAnnouncementMode = (try? container.decodeIfPresent(
            Di2SpeedAnnouncementMode.self,
            forKey: .di2SpeedAnnouncementMode
        )) ?? defaults.di2SpeedAnnouncementMode
        self.di2DrivetrainConfig = try container.decodeIfPresent(
            Di2DrivetrainConfig.self,
            forKey: .di2DrivetrainConfig
        ) ?? defaults.di2DrivetrainConfig
        self.profileUpdatedAt = try container.decodeIfPresent(
            Date.self,
            forKey: .profileUpdatedAt
        )
        self.hasCompletedHistoricalHeartRateCalibration = try container.decodeIfPresent(
            Bool.self,
            forKey: .hasCompletedHistoricalHeartRateCalibration
        ) ?? false
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(riderWeightKg, forKey: .riderWeightKg)
        try container.encode(hasCustomRiderWeight, forKey: .hasCustomRiderWeight)
        try container.encode(bikeWeightKg, forKey: .bikeWeightKg)
        try container.encode(bikeType, forKey: .bikeType)
        try container.encode(rollingResistanceCoefficient, forKey: .rollingResistanceCoefficient)
        try container.encode(dragAreaCdA, forKey: .dragAreaCdA)
        try container.encode(maxHeartRate, forKey: .maxHeartRate)
        try container.encode(restingHeartRate, forKey: .restingHeartRate)
        try container.encodeIfPresent(observedLowestActiveHeartRate, forKey: .observedLowestActiveHeartRate)
        try container.encodeIfPresent(observedPeakHeartRate, forKey: .observedPeakHeartRate)
        try container.encode(isMaxHeartRateLockedManually, forKey: .isMaxHeartRateLockedManually)
        try container.encode(isRestingHeartRateLockedManually, forKey: .isRestingHeartRateLockedManually)
        try container.encode(isScreenLockEnabled, forKey: .isScreenLockEnabled)
        try container.encode(isAutoPauseEnabled, forKey: .isAutoPauseEnabled)
        try container.encode(autoPauseSpeedThresholdKmh, forKey: .autoPauseSpeedThresholdKmh)
        try container.encode(autoResumeSpeedThresholdKmh, forKey: .autoResumeSpeedThresholdKmh)
        try container.encode(autoPauseDelaySeconds, forKey: .autoPauseDelaySeconds)
        try container.encode(autoResumeDistanceMeters, forKey: .autoResumeDistanceMeters)
        try container.encode(audioCueMode, forKey: .audioCueMode)
        try container.encode(voiceCueSpeakerStyle, forKey: .voiceCueSpeakerStyle)
        try container.encode(serverBaseURL, forKey: .serverBaseURL)
        try container.encode(serverAPIKey, forKey: .serverAPIKey)
        try container.encode(enableAutoSync, forKey: .enableAutoSync)
        try container.encode(physicsCalibrationVersion, forKey: .physicsCalibrationVersion)
        try container.encodeIfPresent(pairedCadenceSensor, forKey: .pairedCadenceSensor)
        try container.encodeIfPresent(pairedDi2Device, forKey: .pairedDi2Device)
        try container.encode(di2ActionMap, forKey: .di2ActionMap)
        try container.encode(di2SpeedAnnouncementMode, forKey: .di2SpeedAnnouncementMode)
        try container.encode(di2DrivetrainConfig, forKey: .di2DrivetrainConfig)
        try container.encodeIfPresent(profileUpdatedAt, forKey: .profileUpdatedAt)
        try container.encode(
            hasCompletedHistoricalHeartRateCalibration,
            forKey: .hasCompletedHistoricalHeartRateCalibration
        )
    }

    /// 声音提示统一状态文案（语音模式下展示人声，如 `语音 · 女声` / `语音 · 男声`，供设置页与快捷面板共用）。
    var audioCueStatusText: String {
        if audioCueMode == .voice {
            return "语音 · \(voiceCueSpeakerStyle.displayName)"
        }
        return audioCueMode.displayName
    }

    /// 切换云端同步账号时，系统性将全部用户专属档案字段复位至初始默认值（保留本机设备绑定与交互偏好），
    /// 作为唯一重置数据源防止旧账号档案字段残留串库。
    mutating func resetUserProfileForAccountSwitch() {
        let defaults = RideSettings.default
        riderWeightKg = defaults.riderWeightKg
        hasCustomRiderWeight = defaults.hasCustomRiderWeight
        bikeWeightKg = defaults.bikeWeightKg
        bikeType = defaults.bikeType
        rollingResistanceCoefficient = defaults.rollingResistanceCoefficient
        dragAreaCdA = defaults.dragAreaCdA
        maxHeartRate = defaults.maxHeartRate
        restingHeartRate = defaults.restingHeartRate
        observedLowestActiveHeartRate = nil
        observedPeakHeartRate = nil
        isMaxHeartRateLockedManually = false
        isRestingHeartRateLockedManually = false
        di2DrivetrainConfig = defaults.di2DrivetrainConfig
        profileUpdatedAt = nil
        hasCompletedHistoricalHeartRateCalibration = false
    }

    /// 比较双端需要云同步的 `UserProfile` 核心字段是否一致（用于自动推进 `profileUpdatedAt` 与防抖上云）。
    /// - Note: 外设只读遥测字段（踏频/电变名称、电量与电量更新时间）不参与档案变更裁决，
    ///   绝不允许瞬态电池采样推进 `profileUpdatedAt` 反向覆写云端档案。
    func hasSameSyncedProfile(as other: RideSettings) -> Bool {
        bikeType == other.bikeType
            && abs(riderWeightKg - other.riderWeightKg) < 0.05
            && abs(bikeWeightKg - other.bikeWeightKg) < 0.05
            && maxHeartRate == other.maxHeartRate
            && restingHeartRate == other.restingHeartRate
            && isMaxHeartRateLockedManually == other.isMaxHeartRateLockedManually
            && isRestingHeartRateLockedManually == other.isRestingHeartRateLockedManually
            && di2DrivetrainConfig == other.di2DrivetrainConfig
    }

    /// 是否已配置有效的云端同步服务器地址。
    var hasConfiguredServer: Bool {
        resolvedServerBaseURL != nil
    }

    /// 规范化解析后的云端同步服务器基础 URL。
    var resolvedServerBaseURL: URL? {
        let trimmed = serverBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard var components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        if components.path == "/" {
            components.path = ""
        } else if components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        return components.url
    }

    /// 人车总质量（kg）。
    var totalMassKg: Double {
        max(1.0, riderWeightKg + bikeWeightKg)
    }

    /// 自动暂停速度阈值（m/s）。
    var autoPauseSpeedMetersPerSecond: Double {
        max(0, autoPauseSpeedThresholdKmh / 3.6)
    }

    /// 自动恢复速度阈值（m/s）。
    var autoResumeSpeedMetersPerSecond: Double {
        max(autoPauseSpeedMetersPerSecond, autoResumeSpeedThresholdKmh / 3.6)
    }

    /// 切换车型时后台静默匹配对应滚阻与风阻参数。
    mutating func applyBikeTypeDefaults(_ type: BikeType) {
        bikeType = type
        rollingResistanceCoefficient = type.defaultRollingResistance
        dragAreaCdA = type.defaultDragArea
    }

    /// 计算基于 Karvonen 储备心率法（60%/70%/80%/90% HRR）的 Z2~Z5 起始整点心率边界（bpm）。
    func heartRateZoneBoundaries() -> (z2Lower: Int, z3Lower: Int, z4Lower: Int, z5Lower: Int) {
        let canonical = PhysiologyBounds.canonicalHeartRateBounds(
            maxHeartRate: maxHeartRate,
            restingHeartRate: restingHeartRate
        )
        let hrr = Double(max(1, canonical.maxHeartRate - canonical.restingHeartRate))
        let rest = Double(canonical.restingHeartRate)
        let fractions = PhysiologyBounds.karvonenZoneHRRFractions

        let z2Lower = Int((rest + fractions.z2 * hrr).rounded())
        let z3Lower = max(z2Lower + 1, Int((rest + fractions.z3 * hrr).rounded()))
        let z4Lower = max(z3Lower + 1, Int((rest + fractions.z4 * hrr).rounded()))
        let z5Lower = max(z4Lower + 1, Int((rest + fractions.z5 * hrr).rounded()))
        return (z2Lower, z3Lower, z4Lower, z5Lower)
    }

    /// 根据当前最大心率与静息心率，直接基于 `heartRateZoneBoundaries()` 整点边界（SSOT）归类所属区间，
    /// 彻底消除界面边界展示与算法浮点截断分裂。
    func heartRateZone(for heartRate: Int) -> HeartRateZone {
        let bounds = heartRateZoneBoundaries()
        switch heartRate {
        case ..<bounds.z2Lower:
            return .z1
        case bounds.z2Lower..<bounds.z3Lower:
            return .z2
        case bounds.z3Lower..<bounds.z4Lower:
            return .z3
        case bounds.z4Lower..<bounds.z5Lower:
            return .z4
        default:
            return .z5
        }
    }
}

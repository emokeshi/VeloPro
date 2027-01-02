//
//  RideAnalysisReport.swift
//  VeloPro
//
//  单次骑行分析报告 v5 数据模型（含多用户归属校验、结构化洞察、下次骑行目标、确定性微可视化载荷与纯几何比例计算）。
//

import Foundation

/// 语义色调（用于顶部定调状态点、结构化洞察指标与趋势微条）。
nonisolated enum RideAnalysisTone: String, Codable, Sendable, Equatable, Hashable {
    case blue
    case green
    case orange
    case red
    case neutral

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self = RideAnalysisTone(rawValue: raw) ?? .neutral
    }
}

/// 近 30 天对比变化方向（正向 / 负向 / 持平）。
nonisolated enum RideAnalysisDeltaDirection: String, Codable, Sendable, Equatable, Hashable {
    case positive
    case negative
    case neutral

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self = RideAnalysisDeltaDirection(rawValue: raw) ?? .neutral
    }
}

/// 确定性有氧/无氧 4 档强度占比（总和为 100 的整数百分比）及可选精确分钟数。
nonisolated struct RideAnalysisIntensityBreakdown: Codable, Sendable, Equatable, Hashable {
    let recovery: Int
    let aerobic: Int
    let tempo: Int
    let anaerobic: Int
    let recoveryMinutes: Double?
    let aerobicMinutes: Double?
    let tempoMinutes: Double?
    let anaerobicMinutes: Double?

    private enum CodingKeys: String, CodingKey {
        case recovery
        case aerobic
        case tempo
        case anaerobic
        case recoveryMinutes = "recovery_minutes"
        case aerobicMinutes = "aerobic_minutes"
        case tempoMinutes = "tempo_minutes"
        case anaerobicMinutes = "anaerobic_minutes"
    }

    init(
        recovery: Int,
        aerobic: Int,
        tempo: Int,
        anaerobic: Int,
        recoveryMinutes: Double? = nil,
        aerobicMinutes: Double? = nil,
        tempoMinutes: Double? = nil,
        anaerobicMinutes: Double? = nil
    ) {
        self.recovery = recovery
        self.aerobic = aerobic
        self.tempo = tempo
        self.anaerobic = anaerobic
        self.recoveryMinutes = recoveryMinutes
        self.aerobicMinutes = aerobicMinutes
        self.tempoMinutes = tempoMinutes
        self.anaerobicMinutes = anaerobicMinutes
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.recovery = try container.decodeIfPresent(Int.self, forKey: .recovery) ?? 0
        self.aerobic = try container.decodeIfPresent(Int.self, forKey: .aerobic) ?? 0
        self.tempo = try container.decodeIfPresent(Int.self, forKey: .tempo) ?? 0
        self.anaerobic = try container.decodeIfPresent(Int.self, forKey: .anaerobic) ?? 0
        self.recoveryMinutes = try container.decodeIfPresent(Double.self, forKey: .recoveryMinutes)
        self.aerobicMinutes = try container.decodeIfPresent(Double.self, forKey: .aerobicMinutes)
        self.tempoMinutes = try container.decodeIfPresent(Double.self, forKey: .tempoMinutes)
        self.anaerobicMinutes = try container.decodeIfPresent(Double.self, forKey: .anaerobicMinutes)
    }

    var total: Int {
        max(0, recovery) + max(0, aerobic) + max(0, tempo) + max(0, anaerobic)
    }
}

/// 前后半程配速与可选心率对比数据。
nonisolated struct RideAnalysisPaceComparison: Codable, Sendable, Equatable, Hashable {
    let firstHalfKmh: Double
    let secondHalfKmh: Double
    let label: String
    let firstHalfHrBpm: Double?
    let secondHalfHrBpm: Double?
    let speedDiffPct: Double?

    private enum CodingKeys: String, CodingKey {
        case firstHalfKmh = "first_half_kmh"
        case secondHalfKmh = "second_half_kmh"
        case label
        case firstHalfHrBpm = "first_half_hr_bpm"
        case secondHalfHrBpm = "second_half_hr_bpm"
        case speedDiffPct = "speed_diff_pct"
    }

    init(
        firstHalfKmh: Double,
        secondHalfKmh: Double,
        label: String,
        firstHalfHrBpm: Double? = nil,
        secondHalfHrBpm: Double? = nil,
        speedDiffPct: Double? = nil
    ) {
        self.firstHalfKmh = firstHalfKmh
        self.secondHalfKmh = secondHalfKmh
        self.label = label
        self.firstHalfHrBpm = firstHalfHrBpm
        self.secondHalfHrBpm = secondHalfHrBpm
        self.speedDiffPct = speedDiffPct
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.firstHalfKmh = try container.decode(Double.self, forKey: .firstHalfKmh)
        self.secondHalfKmh = try container.decode(Double.self, forKey: .secondHalfKmh)
        self.label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
        self.firstHalfHrBpm = try container.decodeIfPresent(Double.self, forKey: .firstHalfHrBpm)
        self.secondHalfHrBpm = try container.decodeIfPresent(Double.self, forKey: .secondHalfHrBpm)
        self.speedDiffPct = try container.decodeIfPresent(Double.self, forKey: .speedDiffPct)
    }
}

/// 快读趋势速览项（最多 3 项：负荷 / 较30天或节奏 / 均踏频或功重比）。
nonisolated struct RideAnalysisQuickStat: Codable, Sendable, Equatable, Hashable, Identifiable {
    let label: String
    let value: String
    let tone: RideAnalysisTone

    var id: String {
        "\(label):\(value)"
    }

    init(label: String, value: String, tone: RideAnalysisTone) {
        self.label = label
        self.value = value
        self.tone = tone
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
        self.value = try container.decodeIfPresent(String.self, forKey: .value) ?? "--"
        self.tone = try container.decodeIfPresent(RideAnalysisTone.self, forKey: .tone) ?? .neutral
    }
}

/// 较近 30 天个人基线双向零轴对比条目。
nonisolated struct RideAnalysisBaselineDelta: Codable, Sendable, Equatable, Hashable, Identifiable {
    let label: String
    let valueText: String
    let deltaPct: Double
    let direction: RideAnalysisDeltaDirection
    let tone: RideAnalysisTone

    var id: String {
        "\(label):\(valueText)"
    }

    private enum CodingKeys: String, CodingKey {
        case label
        case valueText = "value_text"
        case deltaPct = "delta_pct"
        case direction
        case tone
    }

    init(
        label: String,
        valueText: String,
        deltaPct: Double,
        direction: RideAnalysisDeltaDirection,
        tone: RideAnalysisTone
    ) {
        self.label = label
        self.valueText = valueText
        self.deltaPct = deltaPct
        self.direction = direction
        self.tone = tone
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
        self.valueText = try container.decodeIfPresent(String.self, forKey: .valueText) ?? "--"
        self.deltaPct = try container.decodeIfPresent(Double.self, forKey: .deltaPct) ?? 0
        self.direction = try container.decodeIfPresent(RideAnalysisDeltaDirection.self, forKey: .direction) ?? .neutral
        self.tone = try container.decodeIfPresent(RideAnalysisTone.self, forKey: .tone) ?? .neutral
    }
}

/// 踏频三档效率与滑行占比微可视化数据（仅采集到踏频时返回）。
nonisolated struct RideAnalysisCadenceVisual: Codable, Sendable, Equatable, Hashable {
    let avgRpm: Int?
    let maxRpm: Int?
    let coastingPct: Double?
    let lowHeavyPct: Double?
    let efficientPct: Double?
    let highPct: Double?

    private enum CodingKeys: String, CodingKey {
        case avgRpm = "avg_rpm"
        case maxRpm = "max_rpm"
        case coastingPct = "coasting_pct"
        case lowHeavyPct = "low_heavy_pct"
        case efficientPct = "efficient_pct"
        case highPct = "high_pct"
    }

    init(
        avgRpm: Int? = nil,
        maxRpm: Int? = nil,
        coastingPct: Double? = nil,
        lowHeavyPct: Double? = nil,
        efficientPct: Double? = nil,
        highPct: Double? = nil
    ) {
        self.avgRpm = avgRpm
        self.maxRpm = maxRpm
        self.coastingPct = coastingPct
        self.lowHeavyPct = lowHeavyPct
        self.efficientPct = efficientPct
        self.highPct = highPct
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.avgRpm = try container.decodeIfPresent(Int.self, forKey: .avgRpm)
        self.maxRpm = try container.decodeIfPresent(Int.self, forKey: .maxRpm)
        self.coastingPct = try container.decodeIfPresent(Double.self, forKey: .coastingPct)
        self.lowHeavyPct = try container.decodeIfPresent(Double.self, forKey: .lowHeavyPct)
        self.efficientPct = try container.decodeIfPresent(Double.self, forKey: .efficientPct)
        self.highPct = try container.decodeIfPresent(Double.self, forKey: .highPct)
    }
}

/// v4 单条结构化深度洞察（含维度分类、结论标题、核心指标大数字与干货解读）。
nonisolated struct RideAnalysisInsight: Codable, Sendable, Equatable, Hashable, Identifiable {
    let category: String
    let headline: String
    let metric: String
    let metricLabel: String
    let detail: String
    let tone: RideAnalysisTone

    var id: String {
        "\(category)|\(headline)|\(metric)"
    }

    private enum CodingKeys: String, CodingKey {
        case category
        case headline
        case metric
        case metricLabel
        case detail
        case tone
    }

    init(
        category: String,
        headline: String,
        metric: String,
        metricLabel: String,
        detail: String,
        tone: RideAnalysisTone = .neutral
    ) {
        self.category = category
        self.headline = headline
        self.metric = metric
        self.metricLabel = metricLabel
        self.detail = detail
        self.tone = tone
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.category = try container.decodeIfPresent(String.self, forKey: .category) ?? ""
        self.headline = try container.decodeIfPresent(String.self, forKey: .headline) ?? ""
        self.metric = try container.decodeIfPresent(String.self, forKey: .metric) ?? "--"
        self.metricLabel = try container.decodeIfPresent(String.self, forKey: .metricLabel) ?? ""
        self.detail = try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
        self.tone = try container.decodeIfPresent(RideAnalysisTone.self, forKey: .tone) ?? .neutral
    }
}

/// v4 下次骑行量化行动目标。
nonisolated struct RideAnalysisNextRideTarget: Codable, Sendable, Equatable, Hashable {
    let title: String
    let target: String
    let tone: RideAnalysisTone

    private enum CodingKeys: String, CodingKey {
        case title
        case target
        case tone
    }

    init(
        title: String,
        target: String,
        tone: RideAnalysisTone = .orange
    ) {
        self.title = title
        self.target = target
        self.tone = tone
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawTitle = try container.decodeIfPresent(String.self, forKey: .title)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = rawTitle.isEmpty ? "下次骑行目标" : rawTitle
        self.target = try container.decodeIfPresent(String.self, forKey: .target) ?? ""
        self.tone = try container.decodeIfPresent(RideAnalysisTone.self, forKey: .tone) ?? .orange
    }
}

/// 后端可选下发的单次骑行天气/风况精简事实摘要（向后兼容 v5，旧缓存缺省解码为 nil）。
nonisolated struct RideAnalysisWeatherWind: Codable, Sendable, Equatable, Hashable {
    let displayLine: String?
    let isCalm: Bool
    let windSpeedKmh: Double?
    let cardinalZh: String?
    let temperatureC: Double?

    private enum CodingKeys: String, CodingKey {
        case displayLine = "display_line"
        case isCalm = "is_calm"
        case windSpeedKmh = "wind_speed_kmh"
        case cardinalZh = "cardinal_zh"
        case temperatureC = "temperature_c"
    }

    init(
        displayLine: String? = nil,
        isCalm: Bool = false,
        windSpeedKmh: Double? = nil,
        cardinalZh: String? = nil,
        temperatureC: Double? = nil
    ) {
        let trimmed = displayLine?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayLine = (trimmed?.isEmpty == false) ? trimmed : nil
        self.isCalm = isCalm
        self.windSpeedKmh = windSpeedKmh
        self.cardinalZh = cardinalZh
        self.temperatureC = temperatureC
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawLine = try container.decodeIfPresent(String.self, forKey: .displayLine)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayLine = (rawLine?.isEmpty == false) ? rawLine : nil
        self.isCalm = try container.decodeIfPresent(Bool.self, forKey: .isCalm) ?? false
        self.windSpeedKmh = try container.decodeIfPresent(Double.self, forKey: .windSpeedKmh)
        self.cardinalZh = try container.decodeIfPresent(String.self, forKey: .cardinalZh)
        self.temperatureC = try container.decodeIfPresent(Double.self, forKey: .temperatureC)
    }
}

/// 后端确定性计算返回的微可视化绘图载荷。
nonisolated struct RideAnalysisVisual: Codable, Sendable, Equatable {
    let intensityBreakdown: RideAnalysisIntensityBreakdown?
    let paceComparison: RideAnalysisPaceComparison?
    let quickStats: [RideAnalysisQuickStat]
    let baselineDeltas: [RideAnalysisBaselineDelta]
    let cadenceVisual: RideAnalysisCadenceVisual?
    let weatherWind: RideAnalysisWeatherWind?

    private enum CodingKeys: String, CodingKey {
        case intensityBreakdown = "intensity_breakdown"
        case paceComparison = "pace_comparison"
        case quickStats = "quick_stats"
        case baselineDeltas = "baseline_deltas"
        case cadenceVisual = "cadence_visual"
        case weatherWind = "weather_wind"
    }

    init(
        intensityBreakdown: RideAnalysisIntensityBreakdown? = nil,
        paceComparison: RideAnalysisPaceComparison? = nil,
        quickStats: [RideAnalysisQuickStat] = [],
        baselineDeltas: [RideAnalysisBaselineDelta] = [],
        cadenceVisual: RideAnalysisCadenceVisual? = nil,
        weatherWind: RideAnalysisWeatherWind? = nil
    ) {
        self.intensityBreakdown = intensityBreakdown
        self.paceComparison = paceComparison
        self.quickStats = quickStats
        self.baselineDeltas = baselineDeltas
        self.cadenceVisual = cadenceVisual
        self.weatherWind = weatherWind
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.intensityBreakdown = try container.decodeIfPresent(RideAnalysisIntensityBreakdown.self, forKey: .intensityBreakdown)
        self.paceComparison = try container.decodeIfPresent(RideAnalysisPaceComparison.self, forKey: .paceComparison)
        self.quickStats = try container.decodeIfPresent([RideAnalysisQuickStat].self, forKey: .quickStats) ?? []
        self.baselineDeltas = try container.decodeIfPresent([RideAnalysisBaselineDelta].self, forKey: .baselineDeltas) ?? []
        self.cadenceVisual = try container.decodeIfPresent(RideAnalysisCadenceVisual.self, forKey: .cadenceVisual)
        self.weatherWind = try container.decodeIfPresent(RideAnalysisWeatherWind.self, forKey: .weatherWind)
    }
}

/// AI 报告微可视化纯几何比例计算助手（无 UI 依赖，供视图与单测共享）。
nonisolated enum RideAnalysisVisualGeometry: Sendable {
    /// 计算一组 30 天基线对比条的统一归一化量程（最小 25%，避免微小波动撑满半轴）。
    static func baselineScaleReference(for deltas: [RideAnalysisBaselineDelta]) -> Double {
        let maxAbs = deltas
            .map { $0.deltaPct.isFinite ? abs($0.deltaPct) : 0.0 }
            .max() ?? 0.0
        return max(25.0, maxAbs)
    }

    /// 计算单条双向零轴微条在半轴上的填充比例（`0.0...1.0`）。
    static func baselineDeltaFillFraction(
        deltaPct: Double,
        scaleReferencePct: Double = 35.0
    ) -> Double {
        guard deltaPct.isFinite, scaleReferencePct.isFinite, scaleReferencePct > 0 else {
            return 0.0
        }
        let magnitude = abs(deltaPct)
        if magnitude < 0.05 {
            return 0.0
        }
        let normalized = magnitude / scaleReferencePct
        return min(1.0, max(0.08, normalized))
    }

    /// 归一化单条基线对比的展示方向（若服务端已标定正负向则沿用，否则按百分比符号兜底）。
    static func resolvedBaselineDirection(for delta: RideAnalysisBaselineDelta) -> RideAnalysisDeltaDirection {
        if delta.direction != .neutral {
            return delta.direction
        }
        guard delta.deltaPct.isFinite else { return .neutral }
        if delta.deltaPct > 0.05 { return .positive }
        if delta.deltaPct < -0.05 { return .negative }
        return .neutral
    }

    /// 计算强度 4 段微条的归一化宽度比例（总和为 1.0；全 0 时返回全 0）。
    static func intensitySegmentFractions(
        for breakdown: RideAnalysisIntensityBreakdown
    ) -> (recovery: Double, aerobic: Double, tempo: Double, anaerobic: Double) {
        let r = Double(max(0, breakdown.recovery))
        let a = Double(max(0, breakdown.aerobic))
        let t = Double(max(0, breakdown.tempo))
        let an = Double(max(0, breakdown.anaerobic))
        let sum = r + a + t + an
        guard sum > 0 else {
            return (0, 0, 0, 0)
        }
        return (r / sum, a / sum, t / sum, an / sum)
    }

    /// 计算前后半程速度双行对比条的相对宽度比例（较高者为 1.0，较低者保底 0.18 防止过窄不可见）。
    static func paceComparisonBarFractions(
        firstHalfKmh: Double,
        secondHalfKmh: Double
    ) -> (first: Double, second: Double) {
        let v1 = (firstHalfKmh.isFinite && firstHalfKmh > 0) ? firstHalfKmh : 0.0
        let v2 = (secondHalfKmh.isFinite && secondHalfKmh > 0) ? secondHalfKmh : 0.0
        let peak = max(v1, v2)
        guard peak > 0 else {
            return (0, 0)
        }
        let f1 = v1 > 0 ? min(1.0, max(0.18, v1 / peak)) : 0.0
        let f2 = v2 > 0 ? min(1.0, max(0.18, v2 / peak)) : 0.0
        return (f1, f2)
    }

    /// 计算踏频三档区间（`<70` / `70–95` / `>95 RPM`）的归一化比例；无有效分布返回 `nil`。
    static func cadenceZoneFractions(
        for cadence: RideAnalysisCadenceVisual
    ) -> (lowHeavy: Double, efficient: Double, high: Double)? {
        let low = (cadence.lowHeavyPct?.isFinite == true) ? max(0.0, cadence.lowHeavyPct ?? 0.0) : 0.0
        let eff = (cadence.efficientPct?.isFinite == true) ? max(0.0, cadence.efficientPct ?? 0.0) : 0.0
        let high = (cadence.highPct?.isFinite == true) ? max(0.0, cadence.highPct ?? 0.0) : 0.0
        let sum = low + eff + high
        guard sum > 0 else { return nil }
        return (low / sum, eff / sum, high / sum)
    }

    /// 紧凑格式化强度分钟数（如 `28分` / `<1分`）。
    static func formattedMinutesLabel(_ minutes: Double?) -> String? {
        guard let minutes, minutes.isFinite, minutes > 0 else { return nil }
        if minutes < 1.0 {
            return "<1分"
        }
        return "\(Int(minutes.rounded()))分"
    }
}

/// 单条带可选小标题的骑行分析洞察项（如 `配速与路况：...`）。
nonisolated struct RideAnalysisHighlightItem: Identifiable, Sendable, Equatable, Hashable {
    let index: Int
    let title: String?
    let body: String

    var id: Int { index }

    static func parse(_ raw: String, index: Int) -> RideAnalysisHighlightItem {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let chineseColon = trimmed.range(of: "：")
        let asciiColon = trimmed.range(of: ":")
        let firstSeparator: Range<String.Index>?
        switch (chineseColon, asciiColon) {
        case let (a?, b?):
            firstSeparator = a.lowerBound <= b.lowerBound ? a : b
        case let (a?, nil):
            firstSeparator = a
        case let (nil, b?):
            firstSeparator = b
        case (nil, nil):
            firstSeparator = nil
        }

        if let separatorRange = firstSeparator {
            let prefix = String(trimmed[..<separatorRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = String(trimmed[separatorRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty, prefix.count <= 10, !suffix.isEmpty {
                return RideAnalysisHighlightItem(index: index, title: prefix, body: suffix)
            }
        }
        return RideAnalysisHighlightItem(index: index, title: nil, body: trimmed)
    }
}

/// 骑行分析生理与器材上下文指纹（双端完全对齐：覆盖最大/静息心率、恢复心率、车型、体重/车重、有效传动齿比、踏频与电变档位统计）。
/// - 保持 `schemaVersion == 4` 协议兼容；
/// - 修改最大/静息心率、车型、人车重量或传动齿比配置时自动精准触发缓存失效与刷新；
/// - 当后台预热或离线读取未携带恢复心率或尚未解码档位时，绝不将已含更完整上下文的报告降级覆写。
nonisolated struct RideAnalysisContextFingerprint: Sendable, Equatable, Hashable {
    let maxHeartRate: Int
    let restingHeartRate: Int
    let recoveryToken: String
    let bikeType: BikeType
    let riderWeightKg: Double?
    let bikeWeightKg: Double?
    let drivetrainToken: String?
    let cadenceToken: String
    let gearToken: String

    var hasRecovery: Bool {
        recoveryToken != "none"
    }

    var hasCadence: Bool {
        cadenceToken != "none"
    }

    var hasGear: Bool {
        gearToken != "none"
    }

    var rawValue: String {
        var parts = [
            "mhr=\(maxHeartRate)",
            "rhr=\(restingHeartRate)",
            "rec=\(recoveryToken)",
            "bike=\(bikeType.rawValue)",
        ]
        if let riderWeightKg {
            parts.append(String(format: "rw=%.1f", locale: Locale(identifier: "en_US_POSIX"), riderWeightKg))
        }
        if let bikeWeightKg {
            parts.append(String(format: "bw=%.1f", locale: Locale(identifier: "en_US_POSIX"), bikeWeightKg))
        }
        if let drivetrainToken, !drivetrainToken.isEmpty {
            parts.append("dt=\(drivetrainToken)")
        }
        if hasCadence {
            parts.append("cad=\(cadenceToken)")
        }
        if hasGear {
            parts.append("gear=\(gearToken)")
        }
        return parts.joined(separator: "|")
    }

    static let defaultMaxHeartRate: Int = PhysiologyBounds.defaultMaxHeartRate
    static let defaultRestingHeartRate: Int = PhysiologyBounds.defaultRestingHeartRate
    static let fallbackRestingHeartRate: Int = PhysiologyBounds.fallbackRestingHeartRate
    static let validMaxHeartRateRange: ClosedRange<Int> = PhysiologyBounds.validMaxHeartRateRange
    static let validRestingHeartRateRange: ClosedRange<Int> = PhysiologyBounds.validRestingHeartRateRange
    static let validRecoveryDropRange: ClosedRange<Int> = PhysiologyBounds.validSignedRecoveryDropRange
    static let validRecoveryHeartRateRange: ClosedRange<Int> = PhysiologyBounds.validHeartRateSampleRange
    static let validCadenceRange: ClosedRange<Int> = 1...PhysiologyBounds.maxValidCadenceRPM

    static func canonicalWeight(_ raw: Double?, in range: ClosedRange<Double>) -> Double? {
        guard let raw, raw.isFinite, range.contains(raw) else { return nil }
        return (raw * 10.0).rounded() / 10.0
    }

    static func canonicalCadenceToken(
        averageCadence: Int?,
        maxCadence: Int?
    ) -> String {
        let cleanAvg = averageCadence.flatMap { validCadenceRange.contains($0) ? $0 : nil }
        var cleanMax = maxCadence.flatMap { validCadenceRange.contains($0) ? $0 : nil }
        if let avg = cleanAvg, let peak = cleanMax {
            cleanMax = max(peak, avg)
        }
        guard cleanAvg != nil || cleanMax != nil else {
            return "none"
        }
        let avgPart = cleanAvg.map(String.init) ?? "na"
        let maxPart = cleanMax.map(String.init) ?? "na"
        return "a\(avgPart)-m\(maxPart)"
    }

    /// 构建与后端 `_build_analysis_context_fingerprint` 完全对齐的轻量电变档位令牌（无档位返回 `"none"`）。
    static func canonicalGearToken(
        totalShifts: Int?,
        mostUsedFrontTeeth: Int?,
        mostUsedRearTeeth: Int?
    ) -> String {
        guard let shifts = totalShifts, shifts >= 0,
              let frontTeeth = mostUsedFrontTeeth, frontTeeth > 0,
              let rearTeeth = mostUsedRearTeeth, rearTeeth > 0 else {
            return "none"
        }
        return "s\(shifts)-g\(frontTeeth)x\(rearTeeth)"
    }

    static func canonicalGearToken(from gearSummary: RideGearUsageSummary?) -> String {
        guard let gearSummary else { return "none" }
        return canonicalGearToken(
            totalShifts: gearSummary.totalShifts,
            mostUsedFrontTeeth: gearSummary.mostUsedCog.frontTeeth,
            mostUsedRearTeeth: gearSummary.mostUsedCog.rearTeeth
        )
    }

    /// 与后端 `_sanitize_profile_inputs` 完全一致的心率生理夹逼口径，避免极端手动心率造成双端指纹失配。
    static func canonicalHeartRateBounds(
        maxHeartRate rawMax: Int,
        restingHeartRate rawRest: Int
    ) -> (maxHeartRate: Int, restingHeartRate: Int) {
        PhysiologyBounds.canonicalHeartRateBounds(
            maxHeartRate: rawMax,
            restingHeartRate: rawRest
        )
    }

    /// 与后端 `_sanitize_post_workout_recovery` 完全一致的恢复心率有效值裁剪口径（仅放行满足展示有效性的真实恢复快照）。
    static func canonicalRecoveryValues(
        from recovery: PostWorkoutHeartRateRecovery?
    ) -> (drop1m: Int?, startHR: Int?, endHR: Int?)? {
        guard let recovery, recovery.isDisplayValid else { return nil }
        let cleanDrop = recovery.oneMinuteDropBpm.flatMap { validRecoveryDropRange.contains($0) ? $0 : nil }
        let cleanStart = validRecoveryHeartRateRange.contains(recovery.startHeartRate) ? recovery.startHeartRate : nil
        let cleanEnd = validRecoveryHeartRateRange.contains(recovery.endHeartRate) ? recovery.endHeartRate : nil
        if cleanDrop == nil && cleanStart == nil && cleanEnd == nil {
            return nil
        }
        return (cleanDrop, cleanStart, cleanEnd)
    }

    init(
        maxHeartRate: Int,
        restingHeartRate: Int,
        recoveryToken: String = "none",
        bikeType: BikeType = .road,
        riderWeightKg: Double? = nil,
        bikeWeightKg: Double? = nil,
        drivetrainToken: String? = nil,
        cadenceToken: String = "none",
        gearToken: String = "none"
    ) {
        let bounds = Self.canonicalHeartRateBounds(
            maxHeartRate: maxHeartRate,
            restingHeartRate: restingHeartRate
        )
        self.maxHeartRate = bounds.maxHeartRate
        self.restingHeartRate = bounds.restingHeartRate
        self.recoveryToken = recoveryToken.isEmpty ? "none" : recoveryToken
        self.bikeType = bikeType
        self.riderWeightKg = Self.canonicalWeight(riderWeightKg, in: PhysiologyBounds.validRiderWeightKgRange)
        self.bikeWeightKg = Self.canonicalWeight(bikeWeightKg, in: PhysiologyBounds.validBikeWeightKgRange)
        let trimmedDT = drivetrainToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.drivetrainToken = (trimmedDT?.isEmpty == false) ? trimmedDT : nil
        self.cadenceToken = cadenceToken.isEmpty ? "none" : cadenceToken
        self.gearToken = gearToken.isEmpty ? "none" : gearToken
    }

    init(
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil,
        averageCadence: Int? = nil,
        maxCadence: Int? = nil,
        gearSummary: RideGearUsageSummary? = nil
    ) {
        let token: String
        if let clean = Self.canonicalRecoveryValues(from: postWorkoutRecovery) {
            let dropPart = clean.drop1m.map(String.init) ?? "na"
            let startPart = clean.startHR.map(String.init) ?? "na"
            let endPart = clean.endHR.map(String.init) ?? "na"
            token = "d\(dropPart)-s\(startPart)-e\(endPart)"
        } else {
            token = "none"
        }
        let cadToken = Self.canonicalCadenceToken(
            averageCadence: averageCadence,
            maxCadence: maxCadence
        )
        let resolvedGearToken = Self.canonicalGearToken(from: gearSummary)
        self.init(
            maxHeartRate: settings.maxHeartRate,
            restingHeartRate: settings.restingHeartRate,
            recoveryToken: token,
            bikeType: settings.bikeType,
            riderWeightKg: settings.riderWeightKg,
            bikeWeightKg: settings.bikeWeightKg,
            drivetrainToken: settings.di2DrivetrainConfig.fingerprintToken,
            cadenceToken: cadToken,
            gearToken: resolvedGearToken
        )
    }

    init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var parsedMaxHR: Int?
        var parsedRestHR: Int?
        var parsedRec: String?
        var parsedBike: BikeType = .road
        var parsedRiderWeight: Double?
        var parsedBikeWeight: Double?
        var parsedDrivetrain: String?
        var parsedCad: String?
        var parsedGear: String?
        for segment in trimmed.split(separator: "|") {
            let parts = segment.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            let value = String(parts[1])
            switch key {
            case "mhr":
                parsedMaxHR = Int(value)
            case "rhr":
                parsedRestHR = Int(value)
            case "rec":
                parsedRec = value
            case "bike":
                guard let decodedBike = BikeType(rawValue: value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                    return nil
                }
                parsedBike = decodedBike
            case "rw":
                parsedRiderWeight = Double(value)
            case "bw":
                parsedBikeWeight = Double(value)
            case "dt":
                parsedDrivetrain = value
            case "cad":
                parsedCad = value
            case "gear":
                parsedGear = value
            default:
                continue
            }
        }
        guard let maxHR = parsedMaxHR,
              let restHR = parsedRestHR,
              let rec = parsedRec,
              !rec.isEmpty else {
            return nil
        }
        self.init(
            maxHeartRate: maxHR,
            restingHeartRate: restHR,
            recoveryToken: rec,
            bikeType: parsedBike,
            riderWeightKg: parsedRiderWeight,
            bikeWeightKg: parsedBikeWeight,
            drivetrainToken: parsedDrivetrain,
            cadenceToken: parsedCad ?? "none",
            gearToken: parsedGear ?? "none"
        )
    }

    /// 判断已缓存报告的生理、车型、重量、传动、踏频与电变档位上下文指纹是否满足当前请求的上下文要求。
    static func matches(
        cachedFingerprint: String?,
        expected: RideAnalysisContextFingerprint
    ) -> Bool {
        let trimmed = cachedFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            // 向下兼容未记录指纹的旧缓存：仅当请求均为默认公路车且未带恢复心率/踏频/档位/重量/传动变更时允许命中
            return !expected.hasRecovery
                && !expected.hasCadence
                && !expected.hasGear
                && expected.bikeType == .road
                && expected.riderWeightKg == nil
                && expected.bikeWeightKg == nil
                && expected.drivetrainToken == nil
        }
        guard let cached = RideAnalysisContextFingerprint(rawValue: trimmed) else {
            return false
        }
        guard cached.maxHeartRate == expected.maxHeartRate,
              cached.restingHeartRate == expected.restingHeartRate,
              cached.bikeType == expected.bikeType,
              cached.cadenceToken == expected.cadenceToken else {
            return false
        }
        if let expRW = expected.riderWeightKg, cached.riderWeightKg != expRW {
            return false
        }
        if let expBW = expected.bikeWeightKg, cached.bikeWeightKg != expBW {
            return false
        }
        if let expDT = expected.drivetrainToken, cached.drivetrainToken != expDT {
            return false
        }
        if expected.hasRecovery, cached.recoveryToken != expected.recoveryToken {
            return false
        }
        if expected.hasGear, cached.gearToken != expected.gearToken {
            return false
        }
        // 请求未附带恢复心率或尚未解码档位（如后台预热或首帧离线读取）时，兼容已含更完整上下文的报告，防止降级覆盖
        return true
    }
}

/// 后端生成的单次骑行分析报告 v5（用于网络解码与按用户分目录的本地 JSON 永久缓存）。
nonisolated struct RideAnalysisReport: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 5

    let rideID: UUID
    let userID: String
    let schemaVersion: Int
    let tag: String
    let tagTone: RideAnalysisTone
    let summary: String
    let insights: [RideAnalysisInsight]
    let highlights: [String]
    let nextRideTarget: RideAnalysisNextRideTarget?
    let advice: String
    let visual: RideAnalysisVisual
    let rideUpdatedAt: Date
    let generatedAt: Date
    let model: String
    let contextFingerprint: String?

    private enum CodingKeys: String, CodingKey {
        case rideID = "rideId"
        case userID = "userId"
        case schemaVersion
        case tag
        case tagTone
        case summary
        case insights
        case highlights
        case nextRideTarget
        case advice
        case visual
        case rideUpdatedAt
        case generatedAt
        case model
        case contextFingerprint
    }

    init(
        rideID: UUID,
        userID: String,
        schemaVersion: Int = RideAnalysisReport.currentSchemaVersion,
        tag: String,
        tagTone: RideAnalysisTone = .blue,
        summary: String,
        insights: [RideAnalysisInsight] = [],
        highlights: [String],
        nextRideTarget: RideAnalysisNextRideTarget? = nil,
        advice: String,
        visual: RideAnalysisVisual,
        rideUpdatedAt: Date,
        generatedAt: Date,
        model: String,
        contextFingerprint: String? = nil
    ) {
        self.rideID = rideID
        self.userID = userID
        self.schemaVersion = schemaVersion
        self.tag = tag
        self.tagTone = tagTone
        self.summary = summary
        self.insights = insights
        self.highlights = highlights
        self.nextRideTarget = nextRideTarget
        self.advice = advice
        self.visual = visual
        self.rideUpdatedAt = rideUpdatedAt
        self.generatedAt = generatedAt
        self.model = model
        self.contextFingerprint = contextFingerprint
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.rideID = try container.decode(UUID.self, forKey: .rideID)
        self.userID = try container.decodeIfPresent(String.self, forKey: .userID) ?? ""
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.tag = try container.decode(String.self, forKey: .tag)
        self.summary = try container.decode(String.self, forKey: .summary)
        self.insights = try container.decodeIfPresent([RideAnalysisInsight].self, forKey: .insights) ?? []
        self.highlights = try container.decodeIfPresent([String].self, forKey: .highlights) ?? []
        self.nextRideTarget = try container.decodeIfPresent(RideAnalysisNextRideTarget.self, forKey: .nextRideTarget)
        self.advice = try container.decode(String.self, forKey: .advice)
        self.visual = try container.decodeIfPresent(RideAnalysisVisual.self, forKey: .visual) ?? RideAnalysisVisual()
        self.tagTone = try container.decodeIfPresent(RideAnalysisTone.self, forKey: .tagTone)
            ?? self.visual.quickStats.first?.tone
            ?? .blue
        self.rideUpdatedAt = try container.decode(Date.self, forKey: .rideUpdatedAt)
        self.generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        self.model = try container.decode(String.self, forKey: .model)
        let rawFingerprint = try container.decodeIfPresent(String.self, forKey: .contextFingerprint)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.contextFingerprint = (rawFingerprint?.isEmpty == false) ? rawFingerprint : nil
    }

    /// 返回绑定明确 `userID` 归属及可选生理上下文指纹的新副本。
    func stamped(userID: String, contextFingerprint: String? = nil) -> RideAnalysisReport {
        let resolvedFingerprint: String?
        if let provided = contextFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !provided.isEmpty {
            resolvedFingerprint = provided
        } else {
            resolvedFingerprint = self.contextFingerprint
        }
        return RideAnalysisReport(
            rideID: rideID,
            userID: userID,
            schemaVersion: schemaVersion,
            tag: tag,
            tagTone: tagTone,
            summary: summary,
            insights: insights,
            highlights: highlights,
            nextRideTarget: nextRideTarget,
            advice: advice,
            visual: visual,
            rideUpdatedAt: rideUpdatedAt,
            generatedAt: generatedAt,
            model: model,
            contextFingerprint: resolvedFingerprint
        )
    }

    /// 返回仅刷新 `rideUpdatedAt` 的报告副本（用于仅修改标题或补全地名时保留本地 AI 分析缓存）。
    func withRideUpdatedAt(_ newRideUpdatedAt: Date) -> RideAnalysisReport {
        RideAnalysisReport(
            rideID: rideID,
            userID: userID,
            schemaVersion: schemaVersion,
            tag: tag,
            tagTone: tagTone,
            summary: summary,
            insights: insights,
            highlights: highlights,
            nextRideTarget: nextRideTarget,
            advice: advice,
            visual: visual,
            rideUpdatedAt: newRideUpdatedAt,
            generatedAt: generatedAt,
            model: model,
            contextFingerprint: contextFingerprint
        )
    }

    /// 校验当前缓存报告是否与本地骑行记录的 `updatedAt` 版本匹配（按 UTC 整秒对齐，避免 SwiftData 亚秒误差）。
    func matches(rideUpdatedAt targetDate: Date) -> Bool {
        Self.canonicalSecondStamp(rideUpdatedAt) == Self.canonicalSecondStamp(targetDate)
    }

    /// 可选天气/风况单行事实摘要（缺省或为空字符串时返回 `nil`）。
    var weatherWindDisplayLine: String? {
        visual.weatherWind?.displayLine
    }

    /// 将 `highlights` 解析为带可选小标题与正文的展示结构。
    var parsedHighlights: [RideAnalysisHighlightItem] {
        highlights.enumerated().map { index, raw in
            RideAnalysisHighlightItem.parse(raw, index: index)
        }
    }

    /// 完整校验本地缓存归属、Schema 版本（v5）、骑行更新时间新鲜度及可选生理上下文指纹。
    func isValidCache(
        forUserID expectedUserID: String,
        rideUpdatedAt targetDate: Date,
        expectedContextFingerprint: RideAnalysisContextFingerprint? = nil
    ) -> Bool {
        guard schemaVersion == Self.currentSchemaVersion else { return false }
        guard !userID.isEmpty, userID == expectedUserID else { return false }
        guard matches(rideUpdatedAt: targetDate) else { return false }
        if let expectedContextFingerprint {
            return RideAnalysisContextFingerprint.matches(
                cachedFingerprint: contextFingerprint,
                expected: expectedContextFingerprint
            )
        }
        return true
    }

    /// 将 `Date` 规范化为与云端同步契约一致的整秒 UTC ISO-8601 字符串。
    static func canonicalSecondStamp(_ date: Date) -> String {
        date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: false))
    }
}

/// 骑行分析获取与生成过程中的领域错误类型。
nonisolated enum RideAnalysisError: Error, Sendable, Equatable {
    case invalidServerURL
    case unauthorized
    case rideNotFound
    case serviceUnavailable
    case upstreamFailure
    case uploadRequiredFailed
    case httpError(statusCode: Int)
    case invalidResponse
    case networkError(String)

    /// 单行用户提示文案。
    var userFacingMessage: String {
        switch self {
        case .invalidServerURL:
            return "未配置有效的同步服务器地址"
        case .unauthorized:
            return "服务认证失败"
        case .rideNotFound:
            return "云端未找到该条骑行记录"
        case .serviceUnavailable:
            return "骑行分析服务暂未启用"
        case .upstreamFailure:
            return "分析生成超时或服务繁忙"
        case .uploadRequiredFailed:
            return "记录同步失败，无法生成分析"
        case .httpError:
            return "分析暂时不可用，请重试"
        case .invalidResponse:
            return "分析暂时不可用，请重试"
        case .networkError:
            return "网络连接失败，无法获取骑行分析"
        }
    }
}

/// 骑行分析报告本地缓存、静默预拉取与云端拉取服务协议。
nonisolated protocol RideAnalysisServiceProtocol: Sendable {
    func currentUserID() -> String
    func loadCachedReport(for rideID: UUID) async -> RideAnalysisReport?
    func deleteCachedReport(for rideID: UUID) async
    func clearCachedReports(forUserID userID: String) async
    func cleanupLegacyFlatCache() async
    func cancelAllPrefetches()

    @MainActor
    func memoryCachedReportIfAvailable(for ride: RideRecord) -> RideAnalysisReport?

    @MainActor
    func loadCachedReport(
        for ride: RideRecord,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
        gearUsageSummary: RideGearUsageSummary?
    ) async -> RideAnalysisReport?

    @MainActor
    func fetchAnalysis(
        for ride: RideRecord,
        settings: RideSettings,
        forceRefresh: Bool,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
        gearUsageSummary: RideGearUsageSummary?
    ) async throws -> RideAnalysisReport

    @MainActor
    func prefetchRecentReports(
        for rides: [RideRecord],
        settings: RideSettings
    ) async
}

nonisolated extension RideAnalysisServiceProtocol {
    func cancelAllPrefetches() {}

    @MainActor
    func memoryCachedReportIfAvailable(for ride: RideRecord) -> RideAnalysisReport? {
        nil
    }

    @MainActor
    func loadCachedReport(
        for ride: RideRecord,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
        gearUsageSummary: RideGearUsageSummary?
    ) async -> RideAnalysisReport? {
        guard let cached = await loadCachedReport(for: ride.id) else { return nil }
        let expected = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: postWorkoutRecovery,
            averageCadence: ride.averageCadence,
            maxCadence: ride.maxCadence,
            gearSummary: gearUsageSummary
        )
        return cached.isValidCache(
            forUserID: currentUserID(),
            rideUpdatedAt: ride.updatedAt,
            expectedContextFingerprint: expected
        ) ? cached : nil
    }

    @MainActor
    func fetchAnalysis(
        for ride: RideRecord,
        settings: RideSettings,
        forceRefresh: Bool
    ) async throws -> RideAnalysisReport {
        try await fetchAnalysis(
            for: ride,
            settings: settings,
            forceRefresh: forceRefresh,
            postWorkoutRecovery: nil,
            gearUsageSummary: nil
        )
    }

    @MainActor
    func fetchAnalysis(
        for ride: RideRecord,
        settings: RideSettings,
        forceRefresh: Bool,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    ) async throws -> RideAnalysisReport {
        try await fetchAnalysis(
            for: ride,
            settings: settings,
            forceRefresh: forceRefresh,
            postWorkoutRecovery: postWorkoutRecovery,
            gearUsageSummary: nil
        )
    }
}

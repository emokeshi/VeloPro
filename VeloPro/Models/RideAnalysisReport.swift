//
//  RideAnalysisReport.swift
//  VeloPro
//
//  单次骑行分析报告 v2 数据模型（含多用户归属校验、确定性彩色可视化数据与精简自然文案）。
//

import Foundation

/// 语义色调（用于顶部定性胶囊与 3 枚极简趋势小卡色点）。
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

/// 确定性有氧/无氧 4 档强度占比（总和为 100 的整数百分比）。
nonisolated struct RideAnalysisIntensityBreakdown: Codable, Sendable, Equatable, Hashable {
    let recovery: Int
    let aerobic: Int
    let tempo: Int
    let anaerobic: Int

    var total: Int {
        max(0, recovery) + max(0, aerobic) + max(0, tempo) + max(0, anaerobic)
    }
}

/// 无心率数据时展示的前后半程配速对比数据。
nonisolated struct RideAnalysisPaceComparison: Codable, Sendable, Equatable, Hashable {
    let firstHalfKmh: Double
    let secondHalfKmh: Double
    let label: String

    private enum CodingKeys: String, CodingKey {
        case firstHalfKmh = "first_half_kmh"
        case secondHalfKmh = "second_half_kmh"
        case label
    }
}

/// 快读趋势小卡（固定 3 项：负荷 / 节奏 / 对比）。
nonisolated struct RideAnalysisQuickStat: Codable, Sendable, Equatable, Hashable, Identifiable {
    let label: String
    let value: String
    let tone: RideAnalysisTone

    var id: String {
        "\(label):\(value)"
    }
}

/// 后端确定性计算返回的彩色可视化绘图数据。
nonisolated struct RideAnalysisVisual: Codable, Sendable, Equatable {
    let intensityBreakdown: RideAnalysisIntensityBreakdown?
    let paceComparison: RideAnalysisPaceComparison?
    let quickStats: [RideAnalysisQuickStat]

    private enum CodingKeys: String, CodingKey {
        case intensityBreakdown = "intensity_breakdown"
        case paceComparison = "pace_comparison"
        case quickStats = "quick_stats"
    }

    init(
        intensityBreakdown: RideAnalysisIntensityBreakdown? = nil,
        paceComparison: RideAnalysisPaceComparison? = nil,
        quickStats: [RideAnalysisQuickStat] = []
    ) {
        self.intensityBreakdown = intensityBreakdown
        self.paceComparison = paceComparison
        self.quickStats = quickStats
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

/// 骑行分析生理上下文指纹（覆盖用户最大/静息心率基线与训练后 3 分钟恢复心率可用态）。
/// - 保持 `schemaVersion == 3` 协议兼容；
/// - 当恢复心率就绪/更新或用户修改心率基线时触发缓存精确失效重算；
/// - 当后台预热或离线读取未携带恢复心率时，绝不将已含恢复心率的完整报告降级覆写。
nonisolated struct RideAnalysisContextFingerprint: Sendable, Equatable, Hashable {
    let maxHeartRate: Int
    let restingHeartRate: Int
    let recoveryToken: String
    let cadenceToken: String

    var hasRecovery: Bool {
        recoveryToken != "none"
    }

    var hasCadence: Bool {
        cadenceToken != "none"
    }

    var rawValue: String {
        if hasCadence {
            return "mhr=\(maxHeartRate)|rhr=\(restingHeartRate)|rec=\(recoveryToken)|cad=\(cadenceToken)"
        }
        return "mhr=\(maxHeartRate)|rhr=\(restingHeartRate)|rec=\(recoveryToken)"
    }

    static let defaultMaxHeartRate: Int = 190
    static let defaultRestingHeartRate: Int = 60
    static let fallbackRestingHeartRate: Int = 65
    static let validMaxHeartRateRange: ClosedRange<Int> = 100...230
    static let validRestingHeartRateRange: ClosedRange<Int> = 38...85
    static let validRecoveryDropRange: ClosedRange<Int> = 0...180
    static let validRecoveryHeartRateRange: ClosedRange<Int> = 30...240
    static let validCadenceRange: ClosedRange<Int> = 1...250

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

    /// 与后端 `_sanitize_profile_inputs` 完全一致的心率生理夹逼口径，避免极端手动心率造成双端指纹失配。
    static func canonicalHeartRateBounds(
        maxHeartRate rawMax: Int,
        restingHeartRate rawRest: Int
    ) -> (maxHeartRate: Int, restingHeartRate: Int) {
        let cleanMax = validMaxHeartRateRange.contains(rawMax) ? rawMax : defaultMaxHeartRate
        var cleanRest = validRestingHeartRateRange.contains(rawRest) ? rawRest : fallbackRestingHeartRate
        if cleanRest >= cleanMax - 10 {
            cleanRest = min(fallbackRestingHeartRate, cleanMax - 20)
        }
        return (cleanMax, cleanRest)
    }

    /// 与后端 `_sanitize_post_workout_recovery` 完全一致的恢复心率有效值裁剪口径。
    static func canonicalRecoveryValues(
        from recovery: PostWorkoutHeartRateRecovery?
    ) -> (drop1m: Int?, startHR: Int?, endHR: Int?)? {
        guard let recovery else { return nil }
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
        cadenceToken: String = "none"
    ) {
        let bounds = Self.canonicalHeartRateBounds(
            maxHeartRate: maxHeartRate,
            restingHeartRate: restingHeartRate
        )
        self.maxHeartRate = bounds.maxHeartRate
        self.restingHeartRate = bounds.restingHeartRate
        self.recoveryToken = recoveryToken.isEmpty ? "none" : recoveryToken
        self.cadenceToken = cadenceToken.isEmpty ? "none" : cadenceToken
    }

    init(
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery? = nil,
        averageCadence: Int? = nil,
        maxCadence: Int? = nil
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
        self.init(
            maxHeartRate: settings.maxHeartRate,
            restingHeartRate: settings.restingHeartRate,
            recoveryToken: token,
            cadenceToken: cadToken
        )
    }

    init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var parsedMaxHR: Int?
        var parsedRestHR: Int?
        var parsedRec: String?
        var parsedCad: String?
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
            case "cad":
                parsedCad = value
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
            cadenceToken: parsedCad ?? "none"
        )
    }

    /// 判断已缓存报告的生理与踏频上下文指纹是否满足当前请求的上下文要求。
    static func matches(
        cachedFingerprint: String?,
        expected: RideAnalysisContextFingerprint
    ) -> Bool {
        let trimmed = cachedFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            // 向下兼容未记录指纹的旧 v3 缓存：无恢复心率且无踏频请求允许命中；一旦恢复心率或踏频就绪则自动刷新
            return !expected.hasRecovery && !expected.hasCadence
        }
        guard let cached = RideAnalysisContextFingerprint(rawValue: trimmed) else {
            return false
        }
        guard cached.maxHeartRate == expected.maxHeartRate,
              cached.restingHeartRate == expected.restingHeartRate,
              cached.cadenceToken == expected.cadenceToken else {
            return false
        }
        if expected.hasRecovery {
            return cached.recoveryToken == expected.recoveryToken
        }
        // 请求未附带恢复心率（如后台预热或离线读取）时，兼容已含恢复心率的更完整报告，防止降级覆盖
        return true
    }
}

/// 后端生成的单次骑行分析报告 v3（用于网络解码与按用户分目录的本地 JSON 永久缓存）。
nonisolated struct RideAnalysisReport: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 3

    let rideID: UUID
    let userID: String
    let schemaVersion: Int
    let tag: String
    let tagTone: RideAnalysisTone
    let summary: String
    let highlights: [String]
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
        case highlights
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
        highlights: [String],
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
        self.highlights = highlights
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
        self.highlights = try container.decode([String].self, forKey: .highlights)
        self.advice = try container.decode(String.self, forKey: .advice)
        self.visual = try container.decode(RideAnalysisVisual.self, forKey: .visual)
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
            highlights: highlights,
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
            highlights: highlights,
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

    /// 将 `highlights` 解析为带可选小标题与正文的展示结构（兼容 v3 `小标题：正文` 与纯文本格式）。
    var parsedHighlights: [RideAnalysisHighlightItem] {
        highlights.enumerated().map { index, raw in
            RideAnalysisHighlightItem.parse(raw, index: index)
        }
    }

    /// 完整校验本地缓存归属、Schema 版本（v3）、骑行更新时间新鲜度及可选生理上下文指纹。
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

    /// 极简克制的单行用户提示文案（零营销腔、零 Emoji）。
    var userFacingMessage: String {
        switch self {
        case .invalidServerURL:
            return "未配置有效的同步服务器地址"
        case .unauthorized:
            return "服务器密钥验证失败"
        case .rideNotFound:
            return "云端未找到该条骑行记录"
        case .serviceUnavailable:
            return "骑行分析服务暂未启用"
        case .upstreamFailure:
            return "分析生成超时或服务繁忙"
        case .uploadRequiredFailed:
            return "记录同步失败，无法生成分析"
        case .httpError(let statusCode):
            return "分析请求失败（\(statusCode)）"
        case .invalidResponse:
            return "分析数据格式异常"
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
    func clearCachedReportsForCurrentUser() async
    func clearCachedReports(forUserID userID: String) async
    func cleanupLegacyFlatCache() async
    func clearAllCachedReports() async

    @MainActor
    func cachedReportIfAvailable(for ride: RideRecord) -> RideAnalysisReport?

    @MainActor
    func memoryCachedReportIfAvailable(for ride: RideRecord) -> RideAnalysisReport?

    @MainActor
    func memoryCachedReportIfAvailable(
        for ride: RideRecord,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    ) -> RideAnalysisReport?

    @MainActor
    func loadCachedReport(
        for ride: RideRecord,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    ) async -> RideAnalysisReport?

    @MainActor
    func fetchAnalysis(
        for ride: RideRecord,
        settings: RideSettings,
        forceRefresh: Bool,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    ) async throws -> RideAnalysisReport

    @MainActor
    func prefetchRecentReports(
        for rides: [RideRecord],
        settings: RideSettings
    ) async
}

nonisolated extension RideAnalysisServiceProtocol {
    @MainActor
    func memoryCachedReportIfAvailable(for ride: RideRecord) -> RideAnalysisReport? {
        nil
    }

    @MainActor
    func memoryCachedReportIfAvailable(
        for ride: RideRecord,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    ) -> RideAnalysisReport? {
        guard let cached = memoryCachedReportIfAvailable(for: ride) else { return nil }
        let expected = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: postWorkoutRecovery
        )
        return cached.isValidCache(
            forUserID: currentUserID(),
            rideUpdatedAt: ride.updatedAt,
            expectedContextFingerprint: expected
        ) ? cached : nil
    }

    @MainActor
    func loadCachedReport(
        for ride: RideRecord,
        settings: RideSettings,
        postWorkoutRecovery: PostWorkoutHeartRateRecovery?
    ) async -> RideAnalysisReport? {
        guard let cached = await loadCachedReport(for: ride.id) else { return nil }
        let expected = RideAnalysisContextFingerprint(
            settings: settings,
            postWorkoutRecovery: postWorkoutRecovery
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
            postWorkoutRecovery: nil
        )
    }
}

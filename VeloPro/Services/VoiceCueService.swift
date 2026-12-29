//
//  VoiceCueService.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import AudioToolbox
import AVFAudio
import CryptoKit
import Foundation
import OSLog
import UIKit

/// 清脆系统短提示音与轻量触感映射（暂停与恢复使用不同轻音区分，不中断背景音乐）。
nonisolated struct SoundEffectCueSpec: Sendable, Equatable {
    nonisolated enum HapticKind: Sendable, Equatable {
        case success
        case warning
    }

    let systemSoundID: SystemSoundID
    let hapticKind: HapticKind

    static func spec(for cue: VoiceCue) -> SoundEffectCueSpec {
        switch cue {
        case .rideStarted:
            // 清脆上升启动提示音
            SoundEffectCueSpec(systemSoundID: 1117, hapticKind: .success)
        case .autoPaused, .manualPaused:
            // 柔和下降暂停提示音
            SoundEffectCueSpec(systemSoundID: 1116, hapticKind: .warning)
        case .autoResumed:
            // 轻快确认恢复提示音（与暂停音清晰区分）
            SoundEffectCueSpec(systemSoundID: 1118, hapticKind: .success)
        case .rideFinished:
            // 清脆结束提示音
            SoundEffectCueSpec(systemSoundID: 1057, hapticKind: .success)
        case .buttonConfirmation:
            // 轻量外接按键确认提示音
            SoundEffectCueSpec(systemSoundID: 1104, hapticKind: .success)
        }
    }
}

/// 语音候选描述符（用于严格按 `.premium` -> `.enhanced` -> `.default` 排序筛选）。
nonisolated struct SpeechVoiceCandidate: Sendable, Equatable {
    let identifier: String
    let language: String
    let qualityRank: Int
    let genderRank: Int

    init(
        identifier: String,
        language: String,
        qualityRank: Int,
        genderRank: Int = 0
    ) {
        self.identifier = identifier
        self.language = language
        self.qualityRank = qualityRank
        self.genderRank = genderRank
    }
}

/// 高品质自然人声选择器：过滤 `zh-CN` 并严格按 `.premium` -> `.enhanced` -> `.default` 优先级选取。
nonisolated enum SpeechVoiceSelector: Sendable {
    static func qualityRank(for quality: AVSpeechSynthesisVoiceQuality) -> Int {
        switch quality {
        case .premium:
            return 3
        case .enhanced:
            return 2
        case .default:
            return 1
        @unknown default:
            return 0
        }
    }

    static func genderMatchRank(
        voiceGender: AVSpeechSynthesisVoiceGender,
        preferredStyle: VoiceCueSpeakerStyle?
    ) -> Int {
        guard let preferredStyle else { return 0 }
        switch (preferredStyle, voiceGender) {
        case (.female, .female), (.male, .male):
            return 1
        default:
            return 0
        }
    }

    static func selectBestIdentifier(
        from candidates: [SpeechVoiceCandidate],
        languageCode: String = "zh-CN"
    ) -> String? {
        let normalizedTarget = languageCode.lowercased()
        let matchingVoices = candidates.filter {
            $0.language.lowercased() == normalizedTarget
        }
        guard !matchingVoices.isEmpty else { return nil }
        return matchingVoices.max(by: { lhs, rhs in
            if lhs.qualityRank != rhs.qualityRank {
                return lhs.qualityRank < rhs.qualityRank
            }
            return lhs.genderRank < rhs.genderRank
        })?.identifier
    }

    static func bestSystemVoice(
        for languageCode: String = "zh-CN",
        preferredStyle: VoiceCueSpeakerStyle? = nil
    ) -> AVSpeechSynthesisVoice? {
        let allVoices = AVSpeechSynthesisVoice.speechVoices()
        let candidates = allVoices.map { voice in
            SpeechVoiceCandidate(
                identifier: voice.identifier,
                language: voice.language,
                qualityRank: qualityRank(for: voice.quality),
                genderRank: genderMatchRank(
                    voiceGender: voice.gender,
                    preferredStyle: preferredStyle
                )
            )
        }

        if let bestIdentifier = selectBestIdentifier(from: candidates, languageCode: languageCode),
           let selectedVoice = allVoices.first(where: { $0.identifier == bestIdentifier }) {
            return selectedVoice
        }

        return AVSpeechSynthesisVoice(language: languageCode)
    }
}

/// 本地兜底中文语音断句与节奏优化器（减少 `AVSpeechSynthesizer` 朗读数字与中文混排时的机械顿挫）。
nonisolated enum LocalSpeechUtteranceFormatter: Sendable {
    static func format(_ rawText: String) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // 统一移除中文汉字与阿拉伯数字之间的多余空白，避免本地引擎拆词生硬停顿，同时保留英文词间空格
        let scalars = Array(trimmed.unicodeScalars)
        var result: [UnicodeScalar] = []
        result.reserveCapacity(scalars.count)

        var idx = 0
        while idx < scalars.count {
            let scalar = scalars[idx]
            if CharacterSet.whitespaces.contains(scalar) {
                var end = idx + 1
                while end < scalars.count && CharacterSet.whitespaces.contains(scalars[end]) {
                    end += 1
                }
                let prev = result.last
                let next = end < scalars.count ? scalars[end] : nil
                let bridgesCJKAndDigit = if let prev, let next {
                    (isCJK(prev) && isASCIIDigit(next)) || (isASCIIDigit(prev) && isCJK(next))
                } else {
                    false
                }
                if !bridgesCJKAndDigit {
                    result.append(" ")
                }
                idx = end
            } else {
                result.append(scalar)
                idx += 1
            }
        }
        return String(String.UnicodeScalarView(result))
    }

    private static func isASCIIDigit(_ scalar: UnicodeScalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value)
            || (0x3400...0x4DBF).contains(scalar.value)
    }
}

/// 实时数据播报与外设低电量提示短句格式化器（纯逻辑，便于确定性单元测试）。
nonisolated enum RideMetricsSpeechFormatter: Sendable {
    static let defaultDi2PrimaryBatteryLabel = "电变主电池"

    static func liveRideMetricsText(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        currentSpeedKmh: Double? = nil,
        speedMode: Di2SpeedAnnouncementMode = .averageSpeed,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) -> String {
        let safeDistanceKm = max(0, distanceMeters.isFinite ? distanceMeters / 1000.0 : 0)
        let rawSpeedKmh = speedMode == .currentSpeed
            ? (currentSpeedKmh ?? averageSpeedKmh)
            : averageSpeedKmh
        let safeSpeedKmh = max(0, rawSpeedKmh.isFinite ? rawSpeedKmh : 0)
        let speedLabel = speedMode == .currentSpeed ? "时速" : "均速"
        let posixLocale = Locale(identifier: "en_US_POSIX")

        var parts: [String] = [
            String(format: "%.1f 公里", locale: posixLocale, safeDistanceKm),
            String(format: "%@ %.1f", locale: posixLocale, speedLabel, safeSpeedKmh),
        ]
        if let heartRateBpm, PhysiologyBounds.isValidHeartRateSample(heartRateBpm) {
            parts.append("心率 \(heartRateBpm)")
        }
        if let cadenceRpm, PhysiologyBounds.isValidCadenceRPM(cadenceRpm, allowZero: false) {
            parts.append("踏频 \(cadenceRpm)")
        }
        return parts.joined(separator: "，")
    }

    /// 通用低电量播报短句（支持按电池标签与可选百分比动态生成，空百分比时输出通用短语命中预缓存）。
    static func lowBatteryText(
        deviceLabel: String = defaultDi2PrimaryBatteryLabel,
        percent: Int? = nil
    ) -> String {
        let trimmedLabel = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = trimmedLabel.isEmpty ? defaultDi2PrimaryBatteryLabel : trimmedLabel
        guard let percent else {
            return "\(resolvedLabel)电量偏低"
        }
        let clamped = min(100, max(0, percent))
        return "\(resolvedLabel)电量剩余 \(clamped)%"
    }

    /// 电变主电池低电量通用固定提示语（纳入离线永久预缓存）。
    static func lowDi2BatteryText() -> String {
        lowBatteryText(deviceLabel: defaultDi2PrimaryBatteryLabel, percent: nil)
    }

    /// 电变主电池低电量带百分比提示语。
    static func lowDi2BatteryText(percent: Int) -> String {
        lowBatteryText(deviceLabel: defaultDi2PrimaryBatteryLabel, percent: percent)
    }
}

/// 离线永久预缓存固定短句清单（永不被动态 LRU 淘汰，保障隧道/无网自动启停与电变预警仍为真人级神经语音）。
nonisolated enum VoiceFixedPhraseCatalog: Sendable {
    /// 按优先级排列的固定短句集合（自动去重）：核心骑行状态 -> 切换人声试听 -> 电变低电量通用提醒。
    static func fixedPhrases(for style: VoiceCueSpeakerStyle) -> [String] {
        let phrases: [String] = [
            VoiceCue.rideStarted.spokenText,
            VoiceCue.autoPaused.spokenText,
            VoiceCue.autoResumed.spokenText,
            VoiceCue.rideFinished.spokenText,
            style.previewSpokenText,
            RideMetricsSpeechFormatter.lowDi2BatteryText(),
        ]

        var seen = Set<String>()
        return phrases.filter { phrase in
            let normalized = normalizeText(phrase)
            guard !normalized.isEmpty else { return false }
            return seen.insert(normalized).inserted
        }
    }

    static func normalizeText(_ rawText: String) -> String {
        rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sha256Hex(for text: String) -> String {
        let normalized = normalizeText(text)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func pinnedHashes(for style: VoiceCueSpeakerStyle) -> Set<String> {
        Set(fixedPhrases(for: style).map(sha256Hex(for:)))
    }

    static func isPinnedPhrase(_ text: String, style: VoiceCueSpeakerStyle) -> Bool {
        pinnedHashes(for: style).contains(sha256Hex(for: text))
    }
}

/// 神经网络语音本地磁盘缓存（`Application Support/VeloPro/TTSCache/<cacheNamespace>/<style>/<sha256>.mp3`）。
/// - 通过显式代际命名空间隔离不同引擎/码率版本，首次访问或冷启动时自动清扫历史旧子目录（如旧版无版本号 `female`/`male` 或旧引擎目录）；
/// - 固定短句永久常驻，绝不淘汰；
/// - 动态短句（如实时报数）按修改时间执行轻量化 LRU 淘汰（默认单音色上限 60 条）。
actor VoiceTTSCacheStore {
    static let shared = VoiceTTSCacheStore()
    static let currentCacheNamespace = "v2_cosyvoice_128k"
    static let defaultMaxDynamicEntriesPerStyle: Int = 60

    private let cacheDirectoryName = "VeloPro/TTSCache"
    private let baseDirectoryURL: URL?
    private let cacheNamespace: String
    private let maxDynamicEntriesPerStyle: Int
    private var hasCleanedLegacyNamespaces = false

    init(
        baseDirectoryURL: URL? = nil,
        cacheNamespace: String = VoiceTTSCacheStore.currentCacheNamespace,
        maxDynamicEntriesPerStyle: Int = VoiceTTSCacheStore.defaultMaxDynamicEntriesPerStyle
    ) {
        self.baseDirectoryURL = baseDirectoryURL
        let trimmed = cacheNamespace.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cacheNamespace = trimmed.isEmpty ? Self.currentCacheNamespace : trimmed
        self.maxDynamicEntriesPerStyle = max(1, maxDynamicEntriesPerStyle)
    }

    nonisolated func cacheRootDirectoryURL() throws -> URL {
        let baseURL = try resolveBaseDirectoryURL()
        return baseURL.appending(path: cacheDirectoryName, directoryHint: .isDirectory)
    }

    nonisolated func namespaceDirectoryURL() throws -> URL {
        try cacheRootDirectoryURL()
            .appending(path: cacheNamespace, directoryHint: .isDirectory)
    }

    nonisolated func styleDirectoryURL(for style: VoiceCueSpeakerStyle) throws -> URL {
        try namespaceDirectoryURL()
            .appending(path: style.rawValue, directoryHint: .isDirectory)
    }

    nonisolated func fileURL(for text: String, style: VoiceCueSpeakerStyle) throws -> URL {
        let hash = VoiceFixedPhraseCatalog.sha256Hex(for: text)
        return try styleDirectoryURL(for: style)
            .appending(path: "\(hash).mp3", directoryHint: .notDirectory)
    }

    /// 清扫 `TTSCache/` 根目录中所有不属于当前活跃命名空间的历史旧缓存目录与残留文件（幂等安全）。
    func cleanupLegacyNamespacesIfNeeded() {
        guard !hasCleanedLegacyNamespaces else { return }
        cleanupLegacyNamespaces()
    }

    func cleanupLegacyNamespaces() {
        hasCleanedLegacyNamespaces = true
        guard let rootURL = try? cacheRootDirectoryURL(),
              FileManager.default.fileExists(atPath: rootURL.path(percentEncoded: false)),
              let entries = try? FileManager.default.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else {
            return
        }
        for entryURL in entries where entryURL.lastPathComponent != cacheNamespace {
            try? FileManager.default.removeItem(at: entryURL)
        }
    }

    func hasCachedAudio(for text: String, style: VoiceCueSpeakerStyle) -> Bool {
        cleanupLegacyNamespacesIfNeeded()
        guard let url = try? fileURL(for: text, style: style) else { return false }
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.intValue > 0
    }

    func cachedAudioURL(for text: String, style: VoiceCueSpeakerStyle) -> URL? {
        cleanupLegacyNamespacesIfNeeded()
        guard let url = try? fileURL(for: text, style: style) else { return nil }
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber,
              size.intValue > 0 else {
            return nil
        }

        // 动态短句命中时刷新修改时间，保持 LRU 活跃度
        if !VoiceFixedPhraseCatalog.isPinnedPhrase(text, style: style) {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: path
            )
        }
        return url
    }

    func loadAudio(for text: String, style: VoiceCueSpeakerStyle) -> Data? {
        guard let url = cachedAudioURL(for: text, style: style),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return data
    }

    func saveAudio(
        _ data: Data,
        for text: String,
        style: VoiceCueSpeakerStyle,
        isPinned: Bool? = nil
    ) throws {
        cleanupLegacyNamespacesIfNeeded()
        guard !data.isEmpty else { return }
        let url = try fileURL(for: text, style: style)
        let directoryURL = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: [.atomic])

        let pinned = isPinned ?? VoiceFixedPhraseCatalog.isPinnedPhrase(text, style: style)
        if !pinned {
            evictDynamicEntriesIfNeeded(for: style)
        }
    }

    func removeAudio(for text: String, style: VoiceCueSpeakerStyle) {
        guard let url = try? fileURL(for: text, style: style) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func clearAll() {
        guard let rootURL = try? cacheRootDirectoryURL(),
              FileManager.default.fileExists(atPath: rootURL.path(percentEncoded: false)) else {
            return
        }
        try? FileManager.default.removeItem(at: rootURL)
    }

    private func evictDynamicEntriesIfNeeded(for style: VoiceCueSpeakerStyle) {
        guard let styleDir = try? styleDirectoryURL(for: style),
              let items = try? FileManager.default.contentsOfDirectory(
                at: styleDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else {
            return
        }

        let pinnedHashes = VoiceFixedPhraseCatalog.pinnedHashes(for: style)
        var dynamicEntries: [(url: URL, modifiedAt: Date)] = []

        for itemURL in items where itemURL.pathExtension.lowercased() == "mp3" {
            let hashStem = itemURL.deletingPathExtension().lastPathComponent
            if pinnedHashes.contains(hashStem) {
                continue
            }
            let values = try? itemURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile != false else { continue }
            dynamicEntries.append((itemURL, values?.contentModificationDate ?? .distantPast))
        }

        let overflow = dynamicEntries.count - maxDynamicEntriesPerStyle
        guard overflow > 0 else { return }

        dynamicEntries.sort { $0.modifiedAt < $1.modifiedAt }
        for entry in dynamicEntries.prefix(overflow) {
            try? FileManager.default.removeItem(at: entry.url)
        }
    }

    private nonisolated func resolveBaseDirectoryURL() throws -> URL {
        try VeloAppSupportDirectory.resolve(override: baseDirectoryURL)
    }
}

/// 云端神经网络 TTS 请求错误类型。
nonisolated enum NeuralTTSError: Error, Sendable, Equatable {
    case unconfiguredServer
    case httpStatus(Int)
    case invalidAudioResponse
}

/// 云端神经网络 TTS 客户端协议（便于单测注入成功/超时/错误桩）。
nonisolated protocol NeuralTTSClientProtocol: Sendable {
    func synthesize(
        text: String,
        style: VoiceCueSpeakerStyle,
        settings: RideSettings,
        timeoutSeconds: TimeInterval
    ) async throws -> Data
}

/// 默认基于 `URLSession` 的自建后端 `/api/tts` 客户端。
nonisolated final class URLSessionNeuralTTSClient: NeuralTTSClientProtocol, Sendable {
    private let session: URLSession
    private let identityStore: any RideUserIdentityStoreProtocol

    init(
        session: URLSession = .shared,
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared
    ) {
        self.session = session
        self.identityStore = identityStore
    }

    private struct RequestPayload: Encodable, Sendable {
        let text: String
        let voice: String
    }

    func synthesize(
        text: String,
        style: VoiceCueSpeakerStyle,
        settings: RideSettings,
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        guard let baseURL = settings.resolvedServerBaseURL else {
            throw NeuralTTSError.unconfiguredServer
        }
        let apiKey = settings.serverAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            throw NeuralTTSError.unconfiguredServer
        }

        let body = try JSONEncoder().encode(
            RequestPayload(text: text, voice: style.rawValue)
        )
        let request = VeloAuthenticatedRequestBuilder.makeRequest(
            baseURL: baseURL,
            path: "api/tts",
            method: "POST",
            apiKey: apiKey,
            userID: identityStore.currentUserID(),
            timeoutInterval: timeoutSeconds,
            accept: "audio/mpeg",
            contentType: "application/json",
            body: body
        )

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NeuralTTSError.invalidAudioResponse
        }
        guard httpResponse.statusCode == 200 else {
            throw NeuralTTSError.httpStatus(httpResponse.statusCode)
        }
        if let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           !contentType.contains("audio/") && !contentType.contains("application/octet-stream") {
            throw NeuralTTSError.invalidAudioResponse
        }
        guard !data.isEmpty else {
            throw NeuralTTSError.invalidAudioResponse
        }
        return data
    }
}

/// 音频会话压低（Ducking）控制协议（便于单测确定性验证不打断背景音乐、后台激活失败降级重试与结束恢复原音量）。
@MainActor
protocol AudioSessionControlling: AnyObject, Sendable {
    func activateVoicePromptDucking() throws
    func activateVoicePromptFallbackMixing() throws
    func deactivateVoicePromptDucking()
    func deactivateVoicePromptDuckingThrowing() throws
}

extension AudioSessionControlling {
    func activateVoicePromptFallbackMixing() throws {
        try activateVoicePromptDucking()
    }

    func deactivateVoicePromptDuckingThrowing() throws {
        deactivateVoicePromptDucking()
    }
}

/// 系统默认 `AVAudioSession` 压低控制器：
/// - 首选 `.playback` + `.voicePrompt` + `[.duckOthers, .mixWithOthers]`，无损压低网易云等背景音乐且忽略静音键；
/// - 锁屏后台降级路径优先保留 `[.duckOthers, .mixWithOthers]`（依次尝试 `.spokenAudio` -> `.default`），
///   仅在系统连 `.duckOthers` 本身都报权限错误时才兜底 `[.mixWithOthers]`；
/// - 仅在播报数秒内按需激活，结束立即 `setActive(false, options: [.notifyOthersOnDeactivation])` 释放，平时零耗电。
@MainActor
final class SystemAudioSessionController: AudioSessionControlling {
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "VoiceCue")

    nonisolated struct SessionConfiguration: Equatable, Sendable {
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
    }

    nonisolated static let primaryConfiguration = SessionConfiguration(
        mode: .voicePrompt,
        options: [.duckOthers, .mixWithOthers]
    )

    nonisolated static let fallbackConfigurations: [SessionConfiguration] = [
        SessionConfiguration(mode: .spokenAudio, options: [.duckOthers, .mixWithOthers]),
        SessionConfiguration(mode: .default, options: [.duckOthers, .mixWithOthers]),
        SessionConfiguration(mode: .default, options: [.mixWithOthers]),
    ]

    private let audioSession: AVAudioSession

    init(audioSession: AVAudioSession = .sharedInstance()) {
        self.audioSession = audioSession
    }

    func activateVoicePromptDucking() throws {
        try audioSession.setCategory(
            .playback,
            mode: Self.primaryConfiguration.mode,
            options: Self.primaryConfiguration.options
        )
        try audioSession.setActive(true, options: [])
    }

    func activateVoicePromptFallbackMixing() throws {
        // 先尝试清理可能残留的旧音频会话状态，避免后台冲突持续卡死
        do {
            try audioSession.setActive(false, options: [])
        } catch {
            let nsError = error as NSError
            Self.logger.debug("Pre-fallback AVAudioSession reset ignored (domain=\(nsError.domain, privacy: .public), code=\(nsError.code))")
        }

        var lastError: (any Error)?
        for config in Self.fallbackConfigurations {
            do {
                try audioSession.setCategory(
                    .playback,
                    mode: config.mode,
                    options: config.options
                )
                try audioSession.setActive(true, options: [])
                return
            } catch {
                lastError = error
                let nsError = error as NSError
                Self.logger.warning("Fallback AVAudioSession activation failed (mode=\(config.mode.rawValue, privacy: .public), duck=\(config.options.contains(.duckOthers)), domain=\(nsError.domain, privacy: .public), code=\(nsError.code)): \(error.localizedDescription, privacy: .public)")
            }
        }
        if let lastError {
            throw lastError
        }
    }

    func deactivateVoicePromptDuckingThrowing() throws {
        try audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
    }

    func deactivateVoicePromptDucking() {
        do {
            try deactivateVoicePromptDuckingThrowing()
        } catch {
            let nsError = error as NSError
            Self.logger.warning("Failed to deactivate AVAudioSession (domain=\(nsError.domain, privacy: .public), code=\(nsError.code)): \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// MP3 音频数据播放结果，用于区分文件解码损坏与临时音频路由/会话受限（避免误删有效离线预缓存）。
nonisolated enum AudioPlaybackOutcome: Sendable, Equatable {
    case played
    case decodeFailed
    case playbackUnavailable
}

/// 可注入测试替身的音频与语音提示驱动协议。
@MainActor
protocol SpeechAudioDriverProtocol: AnyObject, Sendable {
    func playSoundEffect(_ spec: SoundEffectCueSpec)
    func playAudioData(_ data: Data) -> Bool
    func playAudioDataWithOutcome(_ data: Data) -> AudioPlaybackOutcome
    /// 直接从持久化缓存文件 URL 播放音频，零整段内存读入与临时文件重写。
    func playAudioFileWithOutcome(at fileURL: URL) -> AudioPlaybackOutcome
    /// 写盘缓存前的音频解码有效性校验（拦截 HTML 错误页、截断字节流等坏载荷，严禁污染 `TTSCache`）。
    func isValidAudioData(_ data: Data) -> Bool
    func speak(_ text: String, languageCode: String)
    func speak(_ text: String, languageCode: String, speakerStyle: VoiceCueSpeakerStyle)
    func stopAll()
}

extension SpeechAudioDriverProtocol {
    func playAudioData(_ data: Data) -> Bool { false }

    func playAudioDataWithOutcome(_ data: Data) -> AudioPlaybackOutcome {
        playAudioData(data) ? .played : .decodeFailed
    }

    func playAudioFileWithOutcome(at fileURL: URL) -> AudioPlaybackOutcome {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            return .decodeFailed
        }
        return playAudioDataWithOutcome(data)
    }

    func isValidAudioData(_ data: Data) -> Bool {
        data.count >= 4
    }

    func speak(_ text: String, languageCode: String, speakerStyle: VoiceCueSpeakerStyle) {
        speak(text, languageCode: languageCode)
    }
}

/// 默认系统提示音、响度增益神经网络 MP3 播放器与调优本地人声兜底驱动（严格绑定 `@MainActor` 主 RunLoop）。
/// - 提示音模式：直接播放轻脆 iOS 系统短音 + `UINotificationFeedbackGenerator` 触感，完全不中断背景音乐；
/// - MP3 模式：优先通过 `AVAudioEngine` + `AVAudioUnitEQ(+6dB)` + `PeakLimiter` 安全抬升响度不破音，异常时平滑回退 `AVAudioPlayer(volume: 1.0)`；
/// - 会话切换时预留 40ms 压低缓冲，确保网易云等背景音乐平滑压低后再发出第一音节，并配超时看门狗防后台卡死会话。
@MainActor
final class SystemSpeechAudioDriver: NSObject, SpeechAudioDriverProtocol, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "VoiceCue")
    static let naturalSpeechRate: Float = 0.49
    static let duckingSettleDelaySeconds: TimeInterval = 0.04
    static let mp3BoostGainDecibels: Float = 6.0
    static let defaultDeactivationRetryDelays: [Duration] = [
        .milliseconds(100),
        .milliseconds(150),
        .milliseconds(200),
        .milliseconds(250),
    ]

    private var synthesizerStorage: AVSpeechSynthesizer?
    private let audioSessionController: any AudioSessionControlling
    private let deactivationRetryDelays: [Duration]
    private var audioPlayer: AVAudioPlayer?
    private var audioEngine: AVAudioEngine?
    private var audioPlayerNode: AVAudioPlayerNode?
    private var audioTempFileURL: URL?
    private var activeUtteranceID: ObjectIdentifier?
    private var activePlaybackToken: UInt64 = 0
    private var audioSessionGeneration: UInt64 = 0
    private(set) var isAudioSessionActive = false
    private var deactivationWatchdogTask: Task<Void, Never>?
    private var deactivationRetryTask: Task<Void, Never>?
    private nonisolated(unsafe) var interruptionObserver: (any NSObjectProtocol)?

    /// 实机音频解码有效性校验：使用 `AVAudioPlayer(data:)` 验证 CoreAudio 可解码且时长有效，防止坏包污染 `TTSCache`。
    nonisolated static func isDecodableAudioData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        do {
            let probe = try AVAudioPlayer(data: data)
            return probe.duration.isFinite && probe.duration > 0
        } catch {
            return false
        }
    }

    /// 后台校验本地缓存音频文件头可解码且包含有效帧，避免损坏缓存命中时才在主线程报错。
    nonisolated static func isDecodableAudioFile(at fileURL: URL) -> Bool {
        do {
            let audioFile = try AVAudioFile(forReading: fileURL)
            return audioFile.length > 0 && audioFile.processingFormat.sampleRate > 0
        } catch {
            return false
        }
    }

    func isValidAudioData(_ data: Data) -> Bool {
        Self.isDecodableAudioData(data)
    }

    init(
        synthesizer: AVSpeechSynthesizer? = nil,
        audioSession: AVAudioSession = .sharedInstance()
    ) {
        self.synthesizerStorage = synthesizer
        self.audioSessionController = SystemAudioSessionController(audioSession: audioSession)
        self.deactivationRetryDelays = Self.defaultDeactivationRetryDelays
        super.init()
        if let synthesizer {
            configureSynthesizer(synthesizer)
        }
    }

    init(
        synthesizer: AVSpeechSynthesizer? = nil,
        audioSessionController: any AudioSessionControlling,
        deactivationRetryDelays: [Duration] = SystemSpeechAudioDriver.defaultDeactivationRetryDelays
    ) {
        self.synthesizerStorage = synthesizer
        self.audioSessionController = audioSessionController
        self.deactivationRetryDelays = deactivationRetryDelays
        super.init()
        if let synthesizer {
            configureSynthesizer(synthesizer)
        }
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
    }

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let synthesizerStorage {
            return synthesizerStorage
        }
        let created = AVSpeechSynthesizer()
        configureSynthesizer(created)
        synthesizerStorage = created
        return created
    }

    private func configureSynthesizer(_ synthesizer: AVSpeechSynthesizer) {
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
    }

    private var isSynthesizerSpeaking: Bool {
        synthesizerStorage?.isSpeaking == true
    }

    private func stopSynthesizerIfSpeaking() {
        if let synthesizerStorage, synthesizerStorage.isSpeaking {
            synthesizerStorage.stopSpeaking(at: .immediate)
        }
    }

    private func registerInterruptionObserverIfNeeded() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let rawType,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType),
                  type == .began else {
                return
            }
            Task { @MainActor [weak self] in
                self?.handleAudioSessionInterruptionBegan()
            }
        }
    }

    private func removeInterruptionObserver() {
        guard let observer = interruptionObserver else { return }
        NotificationCenter.default.removeObserver(observer)
        interruptionObserver = nil
    }

    func playSoundEffect(_ spec: SoundEffectCueSpec) {
        AudioServicesPlaySystemSound(spec.systemSoundID)
        let feedback = UINotificationFeedbackGenerator()
        feedback.prepare()
        switch spec.hapticKind {
        case .success:
            feedback.notificationOccurred(.success)
        case .warning:
            feedback.notificationOccurred(.warning)
        }
    }

    func playAudioData(_ data: Data) -> Bool {
        playAudioDataWithOutcome(data) == .played
    }

    func playAudioFileWithOutcome(at fileURL: URL) -> AudioPlaybackOutcome {
        let probeFile: AVAudioFile
        do {
            probeFile = try AVAudioFile(forReading: fileURL)
            guard probeFile.length > 0, probeFile.processingFormat.sampleRate > 0 else {
                return .decodeFailed
            }
        } catch {
            Self.logger.warning("Failed to open cached TTS audio file: \(error.localizedDescription, privacy: .public)")
            return .decodeFailed
        }

        let estimatedDuration = Double(probeFile.length) / probeFile.processingFormat.sampleRate
        let needsDuckingSettle = !isAudioSessionActive
        let settleDelay = needsDuckingSettle ? Self.duckingSettleDelaySeconds : 0

        activePlaybackToken &+= 1
        let playbackToken = activePlaybackToken
        cancelDeactivationWatchdog()
        stopCurrentAudioPlayerWithoutDeactivating()
        activeUtteranceID = nil
        stopSynthesizerIfSpeaking()

        _ = activateDuckingSessionWithFallback()

        // 直接将缓存文件交给 AVAudioEngine + EQ(+6dB) + PeakLimiter，零内存整段读入与零临时文件重写
        if startGainBoostedEnginePlayback(
            audioFile: probeFile,
            tempFileURL: nil,
            token: playbackToken,
            settleDelay: settleDelay
        ) {
            let watchdogSeconds = max(8.0, min(30.0, estimatedDuration + 4.0))
            schedulePlaybackCompletionWatchdog(token: playbackToken, timeoutSeconds: watchdogSeconds)
            return .played
        }

        // 平滑回退 AVAudioPlayer(contentsOf:)
        let fallbackPlayer: AVAudioPlayer
        do {
            fallbackPlayer = try AVAudioPlayer(contentsOf: fileURL)
        } catch {
            Self.logger.warning("Failed to decode cached TTS file with AVAudioPlayer: \(error.localizedDescription, privacy: .public)")
            deactivateDuckingSession()
            return .decodeFailed
        }

        return startFallbackAudioPlayer(
            fallbackPlayer,
            token: playbackToken,
            settleDelay: settleDelay
        )
    }

    func playAudioDataWithOutcome(_ data: Data) -> AudioPlaybackOutcome {
        guard !data.isEmpty else { return .decodeFailed }

        let fallbackPlayer: AVAudioPlayer
        do {
            fallbackPlayer = try AVAudioPlayer(data: data)
        } catch {
            Self.logger.warning("Failed to decode TTS MP3 data (\(data.count) bytes): \(error.localizedDescription, privacy: .public)")
            return .decodeFailed
        }

        let needsDuckingSettle = !isAudioSessionActive
        let settleDelay = needsDuckingSettle ? Self.duckingSettleDelaySeconds : 0

        activePlaybackToken &+= 1
        let playbackToken = activePlaybackToken
        cancelDeactivationWatchdog()
        stopCurrentAudioPlayerWithoutDeactivating()
        activeUtteranceID = nil
        stopSynthesizerIfSpeaking()

        _ = activateDuckingSessionWithFallback()

        // 优先走 AVAudioEngine + AVAudioUnitEQ(+6dB) + PeakLimiter 安全响度增益链路
        if startGainBoostedEnginePlayback(
            data: data,
            token: playbackToken,
            settleDelay: settleDelay
        ) {
            let watchdogSeconds = max(8.0, min(30.0, fallbackPlayer.duration + 4.0))
            schedulePlaybackCompletionWatchdog(token: playbackToken, timeoutSeconds: watchdogSeconds)
            return .played
        }

        return startFallbackAudioPlayer(
            fallbackPlayer,
            token: playbackToken,
            settleDelay: settleDelay
        )
    }

    private func startFallbackAudioPlayer(
        _ fallbackPlayer: AVAudioPlayer,
        token playbackToken: UInt64,
        settleDelay: TimeInterval
    ) -> AudioPlaybackOutcome {
        fallbackPlayer.delegate = self
        fallbackPlayer.volume = 1.0
        fallbackPlayer.prepareToPlay()
        let startedPrimary = settleDelay > 0
            ? fallbackPlayer.play(atTime: fallbackPlayer.deviceCurrentTime + settleDelay)
            : fallbackPlayer.play()
        if !startedPrimary {
            Self.logger.warning("AVAudioPlayer.play() returned false on first attempt; retrying with fallback audio session")
            _ = activateFallbackSessionOnly()
            fallbackPlayer.prepareToPlay()
            let startedRetry = settleDelay > 0
                ? fallbackPlayer.play(atTime: fallbackPlayer.deviceCurrentTime + settleDelay)
                : fallbackPlayer.play()
            guard startedRetry else {
                Self.logger.error("AVAudioPlayer.play() failed after fallback session retry")
                fallbackPlayer.delegate = nil
                deactivateDuckingSession()
                return .playbackUnavailable
            }
        }

        audioPlayer = fallbackPlayer
        let watchdogSeconds = max(8.0, min(30.0, fallbackPlayer.duration + 4.0))
        schedulePlaybackCompletionWatchdog(token: playbackToken, timeoutSeconds: watchdogSeconds)
        return .played
    }

    func speak(_ text: String, languageCode: String) {
        speak(text, languageCode: languageCode, speakerStyle: .female)
    }

    func speak(_ text: String, languageCode: String, speakerStyle: VoiceCueSpeakerStyle) {
        let needsDuckingSettle = !isAudioSessionActive

        activePlaybackToken &+= 1
        let playbackToken = activePlaybackToken
        cancelDeactivationWatchdog()
        stopCurrentAudioPlayerWithoutDeactivating()
        activeUtteranceID = nil

        let synthesizer = ensureSynthesizer()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        _ = activateDuckingSessionWithFallback()

        let formattedText = LocalSpeechUtteranceFormatter.format(text)
        let effectiveText = formattedText.isEmpty ? text : formattedText
        let utterance = AVSpeechUtterance(string: effectiveText)
        utterance.voice = SpeechVoiceSelector.bestSystemVoice(
            for: languageCode,
            preferredStyle: speakerStyle
        )
        utterance.rate = Self.naturalSpeechRate
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = needsDuckingSettle ? Self.duckingSettleDelaySeconds : 0
        utterance.postUtteranceDelay = 0.04
        activeUtteranceID = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)

        let watchdogSeconds = max(10.0, min(30.0, Double(effectiveText.count) * 0.45 + 6.0))
        schedulePlaybackCompletionWatchdog(token: playbackToken, timeoutSeconds: watchdogSeconds)
    }

    func stopAll() {
        activePlaybackToken &+= 1
        cancelDeactivationWatchdog()
        stopCurrentAudioPlayerWithoutDeactivating()
        activeUtteranceID = nil
        stopSynthesizerIfSpeaking()
        deactivateDuckingSession()
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            self?.handleAudioPlayerCompleted(playerID: finishedID, successfully: flag)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let failedID = ObjectIdentifier(player)
        let errorDescription = error?.localizedDescription ?? "unknown"
        Task { @MainActor [weak self] in
            Self.logger.warning("AVAudioPlayer decode error: \(errorDescription, privacy: .public)")
            self?.handleAudioPlayerCompleted(playerID: failedID, successfully: false)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        let finishedID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleUtteranceCompleted(utteranceID: finishedID)
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        let cancelledID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleUtteranceCompleted(utteranceID: cancelledID)
        }
    }

    // MARK: - 音频会话压低（Ducking）控制与后台超时保险

    private func startGainBoostedEnginePlayback(
        data: Data,
        token: UInt64,
        settleDelay: TimeInterval
    ) -> Bool {
        let tempURL = FileManager.default.temporaryDirectory
            .appending(path: "velopro_tts_\(token)_\(UUID().uuidString).mp3", directoryHint: .notDirectory)
        do {
            try data.write(to: tempURL, options: [.atomic])
            let audioFile = try AVAudioFile(forReading: tempURL)
            guard audioFile.length > 0 else {
                try? FileManager.default.removeItem(at: tempURL)
                return false
            }
            return startGainBoostedEnginePlayback(
                audioFile: audioFile,
                tempFileURL: tempURL,
                token: token,
                settleDelay: settleDelay
            )
        } catch {
            Self.logger.warning("AVAudioEngine boosted playback unavailable; falling back to AVAudioPlayer: \(error.localizedDescription, privacy: .public)")
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
    }

    private func startGainBoostedEnginePlayback(
        audioFile: AVAudioFile,
        tempFileURL: URL?,
        token: UInt64,
        settleDelay: TimeInterval
    ) -> Bool {
        do {
            guard audioFile.length > 0 else {
                if let tempFileURL {
                    try? FileManager.default.removeItem(at: tempFileURL)
                }
                return false
            }

            let engine = AVAudioEngine()
            let playerNode = AVAudioPlayerNode()
            let eqNode = AVAudioUnitEQ(numberOfBands: 0)
            eqNode.globalGain = Self.mp3BoostGainDecibels

            let limiterDesc = AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: kAudioUnitSubType_PeakLimiter,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            let limiterNode = AVAudioUnitEffect(audioComponentDescription: limiterDesc)

            engine.attach(playerNode)
            engine.attach(eqNode)
            engine.attach(limiterNode)

            let format = audioFile.processingFormat
            engine.connect(playerNode, to: eqNode, format: format)
            engine.connect(eqNode, to: limiterNode, format: format)
            engine.connect(limiterNode, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 1.0

            engine.prepare()
            try engine.start()

            playerNode.scheduleFile(audioFile, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleBoostedPlaybackCompleted(token: token)
                }
            }

            if settleDelay > 0 {
                let startSeconds = AVAudioTime.seconds(forHostTime: mach_absolute_time()) + settleDelay
                let startTime = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: startSeconds))
                playerNode.play(at: startTime)
            } else {
                playerNode.play()
            }

            audioEngine = engine
            audioPlayerNode = playerNode
            audioTempFileURL = tempFileURL
            return true
        } catch {
            Self.logger.warning("AVAudioEngine boosted playback unavailable; falling back to AVAudioPlayer: \(error.localizedDescription, privacy: .public)")
            if let tempFileURL {
                try? FileManager.default.removeItem(at: tempFileURL)
            }
            return false
        }
    }

    private func handleBoostedPlaybackCompleted(token: UInt64) {
        guard activePlaybackToken == token else { return }
        stopBoostedAudioEngineWithoutDeactivating()
        if audioPlayer == nil, activeUtteranceID == nil, !isSynthesizerSpeaking {
            cancelDeactivationWatchdog()
            deactivateDuckingSession()
        }
    }

    private func stopBoostedAudioEngineWithoutDeactivating() {
        audioPlayerNode?.stop()
        audioPlayerNode = nil
        if let engine = audioEngine {
            engine.stop()
            engine.reset()
            audioEngine = nil
        }
        if let tempURL = audioTempFileURL {
            try? FileManager.default.removeItem(at: tempURL)
            audioTempFileURL = nil
        }
    }

    private func stopCurrentAudioPlayerWithoutDeactivating() {
        stopBoostedAudioEngineWithoutDeactivating()
        guard let existing = audioPlayer else { return }
        existing.delegate = nil
        existing.stop()
        audioPlayer = nil
    }

    @discardableResult
    private func activateDuckingSessionWithFallback() -> Bool {
        audioSessionGeneration &+= 1
        cancelDeactivationRetry()
        registerInterruptionObserverIfNeeded()
        do {
            try audioSessionController.activateVoicePromptDucking()
            isAudioSessionActive = true
            return true
        } catch {
            let nsError = error as NSError
            Self.logger.warning("Primary AVAudioSession ducking activation failed (domain=\(nsError.domain, privacy: .public), code=\(nsError.code)): \(error.localizedDescription, privacy: .public)")
            return activateFallbackSessionOnly()
        }
    }

    @discardableResult
    private func activateFallbackSessionOnly() -> Bool {
        audioSessionGeneration &+= 1
        cancelDeactivationRetry()
        registerInterruptionObserverIfNeeded()
        do {
            try audioSessionController.activateVoicePromptFallbackMixing()
            isAudioSessionActive = true
            return true
        } catch {
            let nsError = error as NSError
            Self.logger.error("Fallback AVAudioSession activation also failed (domain=\(nsError.domain, privacy: .public), code=\(nsError.code)): \(error.localizedDescription, privacy: .public)")
            isAudioSessionActive = false
            removeInterruptionObserver()
            return false
        }
    }

    private func schedulePlaybackCompletionWatchdog(token: UInt64, timeoutSeconds: TimeInterval) {
        cancelDeactivationWatchdog()
        let timeoutMs = max(500, Int((timeoutSeconds * 1000.0).rounded()))
        deactivationWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard !Task.isCancelled, let self, self.activePlaybackToken == token else { return }
            Self.logger.warning("Voice playback completion watchdog fired after \(timeoutSeconds, format: .fixed(precision: 1))s; cleaning up stuck audio session")
            self.stopCurrentAudioPlayerWithoutDeactivating()
            self.activeUtteranceID = nil
            self.stopSynthesizerIfSpeaking()
            self.deactivateDuckingSession()
        }
    }

    private func cancelDeactivationWatchdog() {
        deactivationWatchdogTask?.cancel()
        deactivationWatchdogTask = nil
    }

    private func cancelDeactivationRetry() {
        deactivationRetryTask?.cancel()
        deactivationRetryTask = nil
    }

    private static func isAudioSessionBusyError(_ error: any Error) -> Bool {
        (error as NSError).code == AVAudioSession.ErrorCode.isBusy.rawValue
    }

    private func handleAudioSessionInterruptionBegan() {
        Self.logger.info("AVAudioSession interruption began; releasing active voice playback state")
        activePlaybackToken &+= 1
        audioSessionGeneration &+= 1
        cancelDeactivationWatchdog()
        cancelDeactivationRetry()
        stopCurrentAudioPlayerWithoutDeactivating()
        activeUtteranceID = nil
        stopSynthesizerIfSpeaking()
        isAudioSessionActive = false
        removeInterruptionObserver()
    }

    private func handleAudioPlayerCompleted(playerID: ObjectIdentifier, successfully: Bool) {
        guard let currentPlayer = audioPlayer,
              ObjectIdentifier(currentPlayer) == playerID else {
            return
        }
        if !successfully {
            Self.logger.warning("AVAudioPlayer finished unsuccessfully")
        }
        currentPlayer.delegate = nil
        currentPlayer.stop()
        audioPlayer = nil
        if activeUtteranceID == nil, audioEngine == nil, !isSynthesizerSpeaking {
            cancelDeactivationWatchdog()
            deactivateDuckingSession()
        }
    }

    private func handleUtteranceCompleted(utteranceID: ObjectIdentifier) {
        guard activeUtteranceID == utteranceID else { return }
        activeUtteranceID = nil
        guard audioPlayer == nil, audioEngine == nil, !isSynthesizerSpeaking else { return }
        cancelDeactivationWatchdog()
        deactivateDuckingSession()
    }

    private func deactivateDuckingSession() {
        cancelDeactivationRetry()
        guard isAudioSessionActive else {
            removeInterruptionObserver()
            return
        }

        // 先彻底停止音频引擎/播放器与合成器，避免 CoreAudio I/O 尚未释放时 setActive(false) 触发 isBusy(560030580)
        stopCurrentAudioPlayerWithoutDeactivating()
        stopSynthesizerIfSpeaking()

        let generation = audioSessionGeneration
        do {
            try audioSessionController.deactivateVoicePromptDuckingThrowing()
            isAudioSessionActive = false
            removeInterruptionObserver()
        } catch {
            let nsError = error as NSError
            if Self.isAudioSessionBusyError(error) {
                Self.logger.warning("AVAudioSession deactivation returned isBusy (domain=\(nsError.domain, privacy: .public), code=\(nsError.code)); scheduling bounded backoff retries")
                scheduleDeactivationBackoffRetry(for: generation)
            } else {
                Self.logger.warning("Failed to deactivate AVAudioSession (domain=\(nsError.domain, privacy: .public), code=\(nsError.code)): \(error.localizedDescription, privacy: .public)")
                isAudioSessionActive = false
                removeInterruptionObserver()
            }
        }
    }

    private func scheduleDeactivationBackoffRetry(for generation: UInt64) {
        cancelDeactivationRetry()
        let retryDelays = deactivationRetryDelays
        deactivationRetryTask = Task { @MainActor [weak self] in
            for (index, delay) in retryDelays.enumerated() {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let self,
                      self.audioSessionGeneration == generation,
                      self.isAudioSessionActive else {
                    return
                }
                do {
                    try self.audioSessionController.deactivateVoicePromptDuckingThrowing()
                    self.isAudioSessionActive = false
                    self.removeInterruptionObserver()
                    self.deactivationRetryTask = nil
                    Self.logger.info("AVAudioSession deactivation succeeded on backoff retry \(index + 1)/\(retryDelays.count)")
                    return
                } catch {
                    let nsError = error as NSError
                    if Self.isAudioSessionBusyError(error) {
                        Self.logger.warning("AVAudioSession deactivation retry \(index + 1)/\(retryDelays.count) still busy (domain=\(nsError.domain, privacy: .public), code=\(nsError.code))")
                        continue
                    }
                    Self.logger.warning("AVAudioSession deactivation retry \(index + 1)/\(retryDelays.count) failed (domain=\(nsError.domain, privacy: .public), code=\(nsError.code)): \(error.localizedDescription, privacy: .public)")
                    self.isAudioSessionActive = false
                    self.removeInterruptionObserver()
                    self.deactivationRetryTask = nil
                    return
                }
            }
            guard !Task.isCancelled,
                  let self,
                  self.audioSessionGeneration == generation else {
                return
            }
            Self.logger.error("AVAudioSession deactivation remained busy after \(retryDelays.count) backoff retries; releasing active state")
            self.isAudioSessionActive = false
            self.removeInterruptionObserver()
            self.deactivationRetryTask = nil
        }
    }
}

/// 骑行声音提示服务：
/// - 支持默认清脆提示音、云端真人级神经网络人声（本地永久预缓存 -> 4.5 秒在线合成 -> 调优本地兜底）与关闭模式；
/// - 音频会话压低（Ducking）仅在拿到可解码 MP3 或切入本地兜底准备发声的一瞬间按需激活，等待云端返回期间绝不提前压低背景音乐；
/// - 新播报到达时自动取消尚未开播的在途旧网络请求，彻底杜绝过时播报排队堆叠。
actor VoiceCueService: VoiceAnnouncementServiceProtocol {
    private static let logger = Logger(subsystem: "com.aaron.VeloPro", category: "VoiceCue")
    static let defaultOnlineTimeoutSeconds: TimeInterval = 4.5
    static let defaultPrewarmTimeoutSeconds: TimeInterval = 6.0

    static let shared = VoiceCueService(
        cacheStore: .shared,
        ttsClient: URLSessionNeuralTTSClient(),
        defaultServerSettings: .default
    )

    private let languageCode: String
    private let cacheStore: VoiceTTSCacheStore
    private let ttsClient: (any NeuralTTSClientProtocol)?
    private let defaultServerSettings: RideSettings?
    private let onlineTimeoutSeconds: TimeInterval
    private let prewarmTimeoutSeconds: TimeInterval
    private let usesSystemDriver: Bool
    private let driverFactory: @MainActor @Sendable () -> any SpeechAudioDriverProtocol
    private var driver: (any SpeechAudioDriverProtocol)?

    private var activeSpeechGeneration: UInt64 = 0
    private var inFlightSynthesisTask: Task<Data?, Never>?
    private var activePrewarmStyles: Set<VoiceCueSpeakerStyle> = []

    init(
        languageCode: String = "zh-CN",
        cacheStore: VoiceTTSCacheStore = .shared,
        ttsClient: (any NeuralTTSClientProtocol)? = nil,
        defaultServerSettings: RideSettings? = nil,
        onlineTimeoutSeconds: TimeInterval = VoiceCueService.defaultOnlineTimeoutSeconds,
        prewarmTimeoutSeconds: TimeInterval = VoiceCueService.defaultPrewarmTimeoutSeconds,
        driverFactory: (@MainActor @Sendable () -> any SpeechAudioDriverProtocol)? = nil
    ) {
        self.languageCode = languageCode
        self.cacheStore = cacheStore
        self.ttsClient = ttsClient
        self.defaultServerSettings = defaultServerSettings
        self.onlineTimeoutSeconds = max(0.05, onlineTimeoutSeconds)
        self.prewarmTimeoutSeconds = max(0.2, prewarmTimeoutSeconds)
        self.usesSystemDriver = (driverFactory == nil)
        self.driverFactory = driverFactory ?? { SystemSpeechAudioDriver() }
    }

    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {
        await announce(cue, mode: mode, speakerStyle: .female, serverSettings: nil)
    }

    func announce(
        _ cue: VoiceCue,
        mode: AudioCueMode,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        switch mode {
        case .off:
            return
        case .soundEffect:
            let spec = SoundEffectCueSpec.spec(for: cue)
            let activeDriver = await ensureDriver()
            await MainActor.run {
                activeDriver.playSoundEffect(spec)
            }
        case .voice:
            await speakWithNeuralPipeline(
                cue.spokenText,
                speakerStyle: speakerStyle,
                serverSettings: serverSettings
            )
        }
    }

    /// 主动按键触发的实时骑行数据语音播报（不受常规声音提示模式静默限制，播报期间压低背景音乐不打断播放）。
    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) async {
        await announceLiveRideMetrics(
            distanceMeters: distanceMeters,
            averageSpeedKmh: averageSpeedKmh,
            heartRateBpm: heartRateBpm,
            cadenceRpm: cadenceRpm,
            speakerStyle: .female,
            serverSettings: nil
        )
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        await announceLiveRideMetrics(
            distanceMeters: distanceMeters,
            averageSpeedKmh: averageSpeedKmh,
            currentSpeedKmh: averageSpeedKmh,
            speedMode: serverSettings?.di2SpeedAnnouncementMode ?? .averageSpeed,
            heartRateBpm: heartRateBpm,
            cadenceRpm: cadenceRpm,
            speakerStyle: speakerStyle,
            serverSettings: serverSettings
        )
    }

    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        currentSpeedKmh: Double,
        speedMode: Di2SpeedAnnouncementMode,
        heartRateBpm: Int?,
        cadenceRpm: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        let speechText = RideMetricsSpeechFormatter.liveRideMetricsText(
            distanceMeters: distanceMeters,
            averageSpeedKmh: averageSpeedKmh,
            currentSpeedKmh: currentSpeedKmh,
            speedMode: speedMode,
            heartRateBpm: heartRateBpm,
            cadenceRpm: cadenceRpm
        )
        await speakWithNeuralPipeline(
            speechText,
            speakerStyle: speakerStyle,
            serverSettings: serverSettings
        )
    }

    /// 电变主电池低电量语音提醒（参数化电池标签与剩余百分比，压低背景音乐不打断播放）。
    func announceLowDi2Battery(percent: Int) async {
        await announceLowDi2Battery(percent: percent, speakerStyle: .female, serverSettings: nil)
    }

    func announceLowDi2Battery(
        percent: Int,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        await announceLowBattery(
            deviceLabel: RideMetricsSpeechFormatter.defaultDi2PrimaryBatteryLabel,
            percent: percent,
            speakerStyle: speakerStyle,
            serverSettings: serverSettings
        )
    }

    /// 通用外设低电量语音提醒（支持自定义电池标签与可选百分比）。
    func announceLowBattery(
        deviceLabel: String,
        percent: Int?,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        let speechText = RideMetricsSpeechFormatter.lowBatteryText(
            deviceLabel: deviceLabel,
            percent: percent
        )
        await speakWithNeuralPipeline(
            speechText,
            speakerStyle: speakerStyle,
            serverSettings: serverSettings
        )
    }

    /// 设置页切换人声后的简短试听（如 `语音播报已切换为女声`）。
    func previewSpeakerStyle(
        _ speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings? = nil
    ) async {
        await speakWithNeuralPipeline(
            speakerStyle.previewSpokenText,
            speakerStyle: speakerStyle,
            serverSettings: serverSettings
        )
    }

    /// 后台静默补齐指定人声尚未缓存的固定短句并永久保存在 `TTSCache`（自动清扫旧代际缓存，已存在则直接跳过，零重复请求）。
    func prewarmFixedVoiceCuesIfNeeded(
        style: VoiceCueSpeakerStyle,
        serverSettings: RideSettings
    ) async {
        await cacheStore.cleanupLegacyNamespacesIfNeeded()
        guard let ttsClient,
              serverSettings.hasConfiguredServer,
              !serverSettings.serverAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        guard !activePrewarmStyles.contains(style) else { return }
        activePrewarmStyles.insert(style)
        defer { activePrewarmStyles.remove(style) }

        let phrases = VoiceFixedPhraseCatalog.fixedPhrases(for: style)
        var consecutiveFailures = 0

        for phrase in phrases {
            guard !Task.isCancelled else { break }
            if await cacheStore.hasCachedAudio(for: phrase, style: style) {
                continue
            }

            let audioData = await Self.fetchOnlineAudioWithHardTimeout(
                client: ttsClient,
                text: phrase,
                style: style,
                settings: serverSettings,
                timeoutSeconds: prewarmTimeoutSeconds
            )
            guard !Task.isCancelled else { break }

            if let audioData, !audioData.isEmpty, await validateAudioOnDriver(audioData) {
                try? await cacheStore.saveAudio(audioData, for: phrase, style: style, isPinned: true)
                consecutiveFailures = 0
            } else {
                consecutiveFailures += 1
                if consecutiveFailures >= 3 {
                    break
                }
            }
        }
    }

    func stop() async {
        activeSpeechGeneration &+= 1
        inFlightSynthesisTask?.cancel()
        inFlightSynthesisTask = nil
        guard let driver else { return }
        await MainActor.run {
            driver.stopAll()
        }
    }

    // MARK: - 统一双通道播报管线（本地缓存 -> 4.5s 云端神经 TTS -> 调优本地兜底）

    private func speakWithNeuralPipeline(
        _ rawText: String,
        speakerStyle: VoiceCueSpeakerStyle,
        serverSettings: RideSettings?
    ) async {
        let speechText = VoiceFixedPhraseCatalog.normalizeText(rawText)
        guard !speechText.isEmpty else { return }

        // 新请求立即接管并取消前一条尚未开播的在途网络合成任务，杜绝过时播报堆积
        activeSpeechGeneration &+= 1
        let generation = activeSpeechGeneration
        inFlightSynthesisTask?.cancel()
        inFlightSynthesisTask = nil

        // Step A：0ms 命中本地持久化缓存（直接将缓存文件 URL 交给 AVAudioFile，零主线程整段读盘与临时文件重写）
        var shouldSkipOnlineSynthesis = false
        if let cachedURL = await cacheStore.cachedAudioURL(for: speechText, style: speakerStyle) {
            guard generation == activeSpeechGeneration, !Task.isCancelled else { return }
            let outcome: AudioPlaybackOutcome
            if usesSystemDriver {
                let isDecodable = await Task.detached(priority: .userInitiated) {
                    SystemSpeechAudioDriver.isDecodableAudioFile(at: cachedURL)
                }.value
                guard generation == activeSpeechGeneration, !Task.isCancelled else { return }
                outcome = isDecodable ? await playMP3FileOnDriverWithOutcome(cachedURL) : .decodeFailed
            } else {
                outcome = await playMP3FileOnDriverWithOutcome(cachedURL)
            }
            switch outcome {
            case .played:
                return
            case .decodeFailed:
                // 仅当缓存 MP3 本身无法解码时才清理损坏项并回退继续
                if ttsClient != nil {
                    await cacheStore.removeAudio(for: speechText, style: speakerStyle)
                }
            case .playbackUnavailable:
                // 缓存文件完好但底层 MP3 播放受限：保留有效缓存并跳过无意义的在线重下，直接走本地兜底
                shouldSkipOnlineSynthesis = true
            }
        }

        guard generation == activeSpeechGeneration, !Task.isCancelled else { return }

        // Step B：4.5s 硬超时在线云端神经 TTS 合成（等待网络返回期间绝不提前激活 Ducking 压低背景音乐）
        let effectiveSettings = serverSettings ?? defaultServerSettings
        if !shouldSkipOnlineSynthesis,
           let ttsClient,
           let effectiveSettings,
           effectiveSettings.hasConfiguredServer,
           !effectiveSettings.serverAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let timeout = onlineTimeoutSeconds
            let synthesisTask = Task<Data?, Never> {
                await Self.fetchOnlineAudioWithHardTimeout(
                    client: ttsClient,
                    text: speechText,
                    style: speakerStyle,
                    settings: effectiveSettings,
                    timeoutSeconds: timeout
                )
            }
            inFlightSynthesisTask = synthesisTask
            let fetchedAudio = await withTaskCancellationHandler {
                await synthesisTask.value
            } onCancel: {
                synthesisTask.cancel()
            }
            if generation == activeSpeechGeneration {
                inFlightSynthesisTask = nil
            }

            guard generation == activeSpeechGeneration, !Task.isCancelled else { return }

            if let fetchedAudio, !fetchedAudio.isEmpty, await validateAudioOnDriver(fetchedAudio) {
                try? await cacheStore.saveAudio(
                    fetchedAudio,
                    for: speechText,
                    style: speakerStyle
                )
                guard generation == activeSpeechGeneration, !Task.isCancelled else { return }
                let outcome: AudioPlaybackOutcome
                if let savedURL = await cacheStore.cachedAudioURL(for: speechText, style: speakerStyle) {
                    outcome = await playMP3FileOnDriverWithOutcome(savedURL)
                } else {
                    outcome = await playMP3OnDriverWithOutcome(fetchedAudio)
                }
                if outcome == .played {
                    return
                }
                if outcome == .decodeFailed {
                    await cacheStore.removeAudio(for: speechText, style: speakerStyle)
                }
            }
        }

        // Step C：隧道/断网/超时无缝本地调优人声兜底
        guard generation == activeSpeechGeneration, !Task.isCancelled else { return }
        let activeDriver = await ensureDriver()
        let code = languageCode
        await MainActor.run {
            activeDriver.speak(speechText, languageCode: code, speakerStyle: speakerStyle)
        }
    }

    private func validateAudioOnDriver(_ data: Data) async -> Bool {
        if usesSystemDriver {
            // 系统默认驱动的解码探针彻底移出 @MainActor，且预热阶段零实例化 AVSpeechSynthesizer
            return await Task.detached(priority: .utility) {
                SystemSpeechAudioDriver.isDecodableAudioData(data)
            }.value
        }
        let activeDriver = await ensureDriver()
        return await MainActor.run {
            activeDriver.isValidAudioData(data)
        }
    }

    private func playMP3FileOnDriverWithOutcome(_ fileURL: URL) async -> AudioPlaybackOutcome {
        let activeDriver = await ensureDriver()
        return await MainActor.run {
            activeDriver.playAudioFileWithOutcome(at: fileURL)
        }
    }

    private func playMP3OnDriverWithOutcome(_ data: Data) async -> AudioPlaybackOutcome {
        let activeDriver = await ensureDriver()
        return await MainActor.run {
            activeDriver.playAudioDataWithOutcome(data)
        }
    }

    private func ensureDriver() async -> any SpeechAudioDriverProtocol {
        if let driver {
            return driver
        }
        let created = await MainActor.run {
            driverFactory()
        }
        driver = created
        return created
    }

    /// 严格墙钟超时赛车：网络请求与定时器并行竞速，超过 `timeoutSeconds` 立即取消网络任务并返回 `nil`。
    private static func fetchOnlineAudioWithHardTimeout(
        client: any NeuralTTSClientProtocol,
        text: String,
        style: VoiceCueSpeakerStyle,
        settings: RideSettings,
        timeoutSeconds: TimeInterval
    ) async -> Data? {
        let timeoutMs = max(50, Int((timeoutSeconds * 1000.0).rounded()))
        return await withTaskGroup(of: Data?.self) { group in
            group.addTask {
                do {
                    return try await client.synthesize(
                        text: text,
                        style: style,
                        settings: settings,
                        timeoutSeconds: timeoutSeconds
                    )
                } catch is CancellationError {
                    return nil
                } catch {
                    Self.logger.info("Online neural TTS synthesis unavailable; falling back to local speech: \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                return nil
            }

            let firstResult = await group.next() ?? nil
            group.cancelAll()
            return firstResult
        }
    }
}

//
//  VoiceCueService.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import AudioToolbox
import AVFAudio
import Foundation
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
        }
    }
}

/// 语音候选描述符（用于严格按 `.premium` -> `.enhanced` -> `.default` 排序筛选）。
nonisolated struct SpeechVoiceCandidate: Sendable, Equatable {
    let identifier: String
    let language: String
    let qualityRank: Int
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
            lhs.qualityRank < rhs.qualityRank
        })?.identifier
    }

    static func bestSystemVoice(for languageCode: String = "zh-CN") -> AVSpeechSynthesisVoice? {
        let allVoices = AVSpeechSynthesisVoice.speechVoices()
        let candidates = allVoices.map { voice in
            SpeechVoiceCandidate(
                identifier: voice.identifier,
                language: voice.language,
                qualityRank: qualityRank(for: voice.quality)
            )
        }

        if let bestIdentifier = selectBestIdentifier(from: candidates, languageCode: languageCode),
           let selectedVoice = allVoices.first(where: { $0.identifier == bestIdentifier }) {
            return selectedVoice
        }

        return AVSpeechSynthesisVoice(language: languageCode)
    }
}

/// 可注入测试替身的音频与语音提示驱动协议。
@MainActor
protocol SpeechAudioDriverProtocol: AnyObject, Sendable {
    func playSoundEffect(_ spec: SoundEffectCueSpec)
    func speak(_ text: String, languageCode: String)
    func stopAll()
}

/// 默认系统提示音与高品质自然人声播报驱动。
/// - 提示音模式：直接播放轻脆 iOS 系统短音 + `UINotificationFeedbackGenerator` 触感，完全不中断背景音乐；
/// - 人声模式：优先选择 `.premium` -> `.enhanced` 自然中文人声，播报前短暂压低背景音乐，播报结束立即恢复。
@MainActor
final class SystemSpeechAudioDriver: NSObject, SpeechAudioDriverProtocol, AVSpeechSynthesizerDelegate {
    static let naturalSpeechRate: Float = 0.50

    private let synthesizer: AVSpeechSynthesizer
    private let audioSession: AVAudioSession
    private var activeSpeechToken: UInt64 = 0
    private var isAudioSessionActive = false

    init(
        synthesizer: AVSpeechSynthesizer = AVSpeechSynthesizer(),
        audioSession: AVAudioSession = .sharedInstance()
    ) {
        self.synthesizer = synthesizer
        self.audioSession = audioSession
        super.init()
        self.synthesizer.delegate = self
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

    func speak(_ text: String, languageCode: String) {
        activeSpeechToken &+= 1

        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        activateDuckingSession()

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = SpeechVoiceSelector.bestSystemVoice(for: languageCode)
        utterance.rate = Self.naturalSpeechRate
        utterance.pitchMultiplier = 1.0
        synthesizer.speak(utterance)
    }

    func stopAll() {
        activeSpeechToken &+= 1
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        deactivateDuckingSession()
    }

    // MARK: - AVSpeechSynthesizerDelegate

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in
            self?.handleUtteranceCompleted()
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in
            self?.handleUtteranceCompleted()
        }
    }

    // MARK: - 音频会话压低（Ducking）控制

    private func activateDuckingSession() {
        do {
            try audioSession.setCategory(
                .playback,
                mode: .voicePrompt,
                options: [.duckOthers, .mixWithOthers]
            )
            try audioSession.setActive(true, options: [])
            isAudioSessionActive = true
        } catch {
            // 模拟器或音频路由受限场景静默降级，不中断骑行记录
            isAudioSessionActive = false
        }
    }

    private func handleUtteranceCompleted() {
        guard !synthesizer.isSpeaking else { return }
        deactivateDuckingSession()
    }

    private func deactivateDuckingSession() {
        guard isAudioSessionActive else { return }
        isAudioSessionActive = false
        try? audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
    }
}

/// 实时数据播报与电变低电量提示短句格式化器（纯逻辑，便于确定性单元测试）。
nonisolated enum RideMetricsSpeechFormatter: Sendable {
    static func liveRideMetricsText(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) -> String {
        let safeDistanceKm = max(0, distanceMeters.isFinite ? distanceMeters / 1000.0 : 0)
        let safeAvgSpeedKmh = max(0, averageSpeedKmh.isFinite ? averageSpeedKmh : 0)
        let posixLocale = Locale(identifier: "en_US_POSIX")

        var parts: [String] = [
            String(format: "%.1f 公里", locale: posixLocale, safeDistanceKm),
            String(format: "均速 %.1f", locale: posixLocale, safeAvgSpeedKmh),
        ]
        if let heartRateBpm, heartRateBpm > 0 {
            parts.append("心率 \(heartRateBpm)")
        }
        if let cadenceRpm, cadenceRpm > 0 {
            parts.append("踏频 \(cadenceRpm)")
        }
        return parts.joined(separator: "，")
    }

    static func lowDi2BatteryText(percent: Int) -> String {
        let clamped = min(100, max(0, percent))
        return "电变电量偏低，剩余 \(clamped)%"
    }
}

/// 骑行声音提示服务（支持默认清脆提示音、高品质自然人声短指令与关闭模式）。
actor VoiceCueService: VoiceAnnouncementServiceProtocol {
    static let shared = VoiceCueService()

    private let languageCode: String
    private let driverFactory: @MainActor @Sendable () -> any SpeechAudioDriverProtocol
    private var driver: (any SpeechAudioDriverProtocol)?

    init(
        languageCode: String = "zh-CN",
        driverFactory: @escaping @MainActor @Sendable () -> any SpeechAudioDriverProtocol = {
            SystemSpeechAudioDriver()
        }
    ) {
        self.languageCode = languageCode
        self.driverFactory = driverFactory
    }

    func announce(_ cue: VoiceCue, mode: AudioCueMode) async {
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
            let speechText = cue.spokenText
            guard !speechText.isEmpty else { return }

            let activeDriver = await ensureDriver()
            let code = languageCode
            await MainActor.run {
                activeDriver.speak(speechText, languageCode: code)
            }
        }
    }

    /// 主动按键触发的实时骑行数据语音播报（不受常规声音提示模式静默限制，播报期间压低背景音乐不打断播放）。
    func announceLiveRideMetrics(
        distanceMeters: Double,
        averageSpeedKmh: Double,
        heartRateBpm: Int?,
        cadenceRpm: Int?
    ) async {
        let speechText = RideMetricsSpeechFormatter.liveRideMetricsText(
            distanceMeters: distanceMeters,
            averageSpeedKmh: averageSpeedKmh,
            heartRateBpm: heartRateBpm,
            cadenceRpm: cadenceRpm
        )
        guard !speechText.isEmpty else { return }

        let activeDriver = await ensureDriver()
        let code = languageCode
        await MainActor.run {
            activeDriver.speak(speechText, languageCode: code)
        }
    }

    /// 电变低电量语音提醒（如 `电变电量偏低，剩余 20%`，同样压低背景音乐不打断播放）。
    func announceLowDi2Battery(percent: Int) async {
        let speechText = RideMetricsSpeechFormatter.lowDi2BatteryText(percent: percent)
        guard !speechText.isEmpty else { return }

        let activeDriver = await ensureDriver()
        let code = languageCode
        await MainActor.run {
            activeDriver.speak(speechText, languageCode: code)
        }
    }

    func stop() async {
        guard let driver else { return }
        await MainActor.run {
            driver.stopAll()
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
}

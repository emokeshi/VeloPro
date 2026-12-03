//
//  SettingsView.swift
//  VeloPro
//
//  Strava 风格极简双列大图标设置弹窗：
//  - 顶部居中“设置”标题 + 右上角带边框圆形“×”关闭按钮
//  - 纯净大留白 2 列大图标网格（屏幕锁定 / 声音提示 / 自动暂停 / 心率传感器 / 身体与车辆 / 云端同步）
//  - 零表单输入框、零服务器手动配置、零 Crr/CdA 暴露、零设备型号露出、零 Emoji
//

import Foundation
import SwiftData
import SwiftUI
import UIKit

/// 切换同步账号（`X-User-Id`）的本地彻底隔离清理与云端全量拉取协调器（便于单元测试）。
@MainActor
enum RideAccountSwitchCoordinator {
    struct SwitchResult: Sendable, Equatable {
        let previousUserID: String
        let newUserID: String
        let clearedLocalRideCount: Int
        let didSyncRemotely: Bool
        let didApplyRemoteProfile: Bool
    }

    static func applyRemoteProfile(
        _ remoteProfile: RemoteUserProfile,
        to settings: inout RideSettings
    ) -> Bool {
        let merged = RideUserProfileMerger.applyRemoteProfile(remoteProfile, to: settings)
        settings = merged.settings
        return merged.didChange
    }

    static func switchAccount(
        to targetUserID: String,
        modelContext: ModelContext,
        settingsStore: RideSettingsStore,
        identityStore: any RideUserIdentityStoreProtocol,
        syncService: any RideSyncServiceProtocol,
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        analysisService: any RideAnalysisServiceProtocol = RideAnalysisService.shared
    ) async throws -> SwitchResult {
        let previousUserID = identityStore.currentUserID()
        guard let normalizedTarget = RideUserIdentityStore.normalizedValidUserID(from: targetUserID) else {
            throw RideSyncError.invalidResponse
        }

        // 1. 清空旧账号在本机的 SwiftData 骑行记录、轨迹文件与路线缩略图缓存
        let existingRides = try modelContext.fetch(FetchDescriptor<RideRecord>())
        let clearedRideCount = existingRides.count
        let tracksToDelete: [(rideID: UUID, path: String)] = existingRides.map {
            (rideID: $0.id, path: $0.trackFileRelativePath)
        }
        for ride in existingRides {
            modelContext.delete(ride)
        }
        if !existingRides.isEmpty {
            try modelContext.save()
        }
        for item in tracksToDelete {
            if !item.path.isEmpty {
                try? await trackStore.deleteTrackFile(relativePath: item.path)
            }
            await RideRouteSnapshotStore.shared.removeSnapshots(for: item.rideID)
        }

        // 2. 清空旧账号本地 AI 分析缓存
        await analysisService.clearCachedReports(forUserID: previousUserID)

        // 3. 切换新 X-User-Id 并重置新账号增量游标
        guard identityStore.importUserID(normalizedTarget) else {
            throw RideSyncError.invalidResponse
        }
        syncService.clearIncrementalSyncCursor()

        // 4. 若已配置服务器，重置旧账号心率观测缓存，先拉取新账号档案再执行 forceFullSync 全量拉取新账号数据与墓碑
        var resetSettings = settingsStore.settings
        resetSettings.observedPeakHeartRate = nil
        resetSettings.observedLowestActiveHeartRate = nil
        resetSettings.profileUpdatedAt = nil
        resetSettings.hasCompletedHistoricalHeartRateCalibration = false
        settingsStore.applySynchronizedProfile(resetSettings)

        var didSyncRemotely = false
        var didApplyRemoteProfile = false
        if settingsStore.settings.hasConfiguredServer {
            if let remoteProfile = await syncService.fetchUserProfile(settings: settingsStore.settings) {
                var updatedSettings = settingsStore.settings
                if applyRemoteProfile(remoteProfile, to: &updatedSettings) {
                    settingsStore.applySynchronizedProfile(updatedSettings)
                    didApplyRemoteProfile = true
                }
            }
            _ = try await syncService.syncAll(
                modelContext: modelContext,
                settings: settingsStore.settings,
                forceFullSync: true,
                onRemoteProfileMerged: { merged in
                    settingsStore.applySynchronizedProfile(merged)
                    didApplyRemoteProfile = true
                }
            )
            didSyncRemotely = true
        }

        return SwitchResult(
            previousUserID: previousUserID,
            newUserID: normalizedTarget,
            clearedLocalRideCount: clearedRideCount,
            didSyncRemotely: didSyncRemotely,
            didApplyRemoteProfile: didApplyRemoteProfile
        )
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager
    @Query private var rides: [RideRecord]

    private let syncService: any RideSyncServiceProtocol
    private let healthKitService: HealthKitWorkoutService
    private let identityStore: any RideUserIdentityStoreProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol

    @State private var isHeartRateAuthorized = false
    @State private var isCheckingHeartRateAuth = false
    @State private var isAudioCueSheetPresented = false
    @State private var isCloudSyncSheetPresented = false
    @State private var isSyncingNow = false
    @State private var isReimportingHealthKit = false
    @State private var isClearingRemoteData = false
    @State private var syncTransientStatus: String?
    @State private var syncTransientIsHighlighted = true
    @State private var cloudSyncSheetStatusMessage: String?
    @State private var cloudSyncSheetStatusTone: CloudSyncSheetStatusTone?
    @State private var currentSyncUserID = ""
    @State private var hasCopiedSyncUserID = false
    @State private var isSwitchUserIDAlertPresented = false
    @State private var isSwitchUserIDConfirmAlertPresented = false
    @State private var switchUserIDInput = ""
    @State private var pendingSwitchUserID = ""
    @State private var isClearRemoteDataAlertPresented = false
    @State private var voicePreviewTask: Task<Void, Never>?
    @State private var voicePrewarmTask: Task<Void, Never>?

    init(
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        healthKitService: HealthKitWorkoutService = .shared,
        identityStore: any RideUserIdentityStoreProtocol = RideUserIdentityStore.shared,
        voiceService: any VoiceAnnouncementServiceProtocol = VoiceCueService.shared
    ) {
        self.syncService = syncService
        self.healthKitService = healthKitService
        self.identityStore = identityStore
        self.voiceService = voiceService
    }

    private let gridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    private var pendingUploadCount: Int {
        rides.filter { $0.syncStatus == .pendingUpload || $0.syncStatus == .failed }.count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerBar

                HairlineDivider(axis: .horizontal)
                    .opacity(0.75)

                ScrollView {
                    VStack(spacing: 14) {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            screenLockTile
                            audioCueTile
                            autoPauseTile
                            heartRateSensorTile
                            bodyAndBikeTile
                            cloudSyncTile
                        }

                        cadenceSensorEntryCard
                        di2ControllerEntryCard
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 22)
                    .padding(.bottom, 28)

                    Text(Self.formattedAppVersion())
                        .font(.system(size: 12, weight: .medium))
                        .fontWidth(.condensed)
                        .tracking(0.6)
                        .monospacedDigit()
                        .foregroundStyle(VeloPalette.secondaryText.opacity(0.72))
                        .padding(.bottom, 28)
                }
                .scrollIndicators(.hidden)
            }
            .background(VeloPalette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
            .task {
                await refreshHealthKitStatusAndProfile()
            }
            .sheet(isPresented: $isAudioCueSheetPresented) {
                audioCueActionSheet
                    .presentationDetents([.height(264)])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(VeloPalette.canvas)
            }
            .sheet(isPresented: $isCloudSyncSheetPresented) {
                cloudSyncActionSheet
                    .presentationDetents([.height(412)])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(VeloPalette.canvas)
            }
        }
        .tint(VeloPalette.cyclingOrange)
        .presentationBackground(VeloPalette.canvas)
    }

    // MARK: - 顶部标题栏（居中“设置” + 右上角圆形边框“×”）

    private var headerBar: some View {
        ZStack {
            Text("设置")
                .font(.system(size: 17, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(VeloPalette.primaryText)

            HStack {
                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                        .frame(width: 40, height: 40)
                        .background(VeloPalette.detailCardBackground, in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    VeloPalette.cardBorderGradient(for: colorScheme),
                                    lineWidth: 0.5
                                )
                        }
                        .shadow(
                            color: colorScheme == .light ? VeloPalette.cardAmbientShadow : .clear,
                            radius: 6,
                            x: 0,
                            y: 2
                        )
                }
                .buttonStyle(.veloTactilePress)
                .accessibilityLabel("关闭设置")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 14)
        .background(VeloPalette.canvas)
    }

    // MARK: - 1. 屏幕锁定

    private var screenLockTile: some View {
        let isEnabled = settingsStore.settings.isScreenLockEnabled
        return SettingsGridTile(
            title: "屏幕锁定",
            statusText: isEnabled ? "已开启" : "关闭",
            isStatusHighlighted: isEnabled,
            action: {
                triggerLightHaptic()
                settingsStore.settings.isScreenLockEnabled.toggle()
            }
        ) {
            Image(systemName: "lock")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(VeloPalette.primaryText)
        }
    }

    // MARK: - 2. 声音提示

    private var audioCueStatusText: String {
        let mode = settingsStore.settings.audioCueMode
        if mode == .voice {
            return "语音 · \(settingsStore.settings.voiceCueSpeakerStyle.displayName)"
        }
        return mode.displayName
    }

    private var audioCueTile: some View {
        let mode = settingsStore.settings.audioCueMode
        return SettingsGridTile(
            title: "声音提示",
            statusText: audioCueStatusText,
            isStatusHighlighted: mode.isEnabled,
            action: {
                triggerLightHaptic()
                isAudioCueSheetPresented = true
            }
        ) {
            Image(systemName: "speaker.wave.2")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(VeloPalette.primaryText)
        }
    }

    private var audioCueActionSheet: some View {
        let mode = settingsStore.settings.audioCueMode
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("声音提示")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(VeloPalette.primaryText)

                Spacer()

                Text(audioCueStatusText)
                    .font(.system(size: 13, weight: .semibold))
                    .fontWidth(.condensed)
                    .tracking(0.4)
                    .foregroundStyle(
                        mode.isEnabled
                            ? VeloPalette.cyclingOrange
                            : VeloPalette.secondaryText
                    )
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("提示模式")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)

                    Spacer(minLength: 8)

                    Picker(
                        "提示模式",
                        selection: Binding(
                            get: { settingsStore.settings.audioCueMode },
                            set: { newMode in
                                guard newMode != settingsStore.settings.audioCueMode else { return }
                                HapticFeedback.selection()
                                settingsStore.settings.audioCueMode = newMode
                                sessionManager.syncPreferences(settingsStore.settings)
                            }
                        )
                    ) {
                        ForEach(AudioCueMode.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 186)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                HStack(spacing: 12) {
                    Text("播报人声")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)

                    Spacer(minLength: 8)

                    Picker(
                        "播报人声",
                        selection: Binding(
                            get: { settingsStore.settings.voiceCueSpeakerStyle },
                            set: { newStyle in
                                guard newStyle != settingsStore.settings.voiceCueSpeakerStyle else { return }
                                selectVoiceSpeakerStyle(newStyle)
                            }
                        )
                    ) {
                        ForEach(VoiceCueSpeakerStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 156)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
            }
            .veloCardChrome(cornerRadius: 20)

            Text("自动启停、电变按键报数与低电量提醒统一使用所选人声，无网时自动切换本地语音。")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(VeloPalette.secondaryText)
                .lineSpacing(3)
                .padding(.horizontal, 4)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .background(VeloPalette.canvas.ignoresSafeArea())
    }

    private func selectVoiceSpeakerStyle(_ newStyle: VoiceCueSpeakerStyle) {
        HapticFeedback.selection()
        settingsStore.settings.voiceCueSpeakerStyle = newStyle
        let activeSettings = settingsStore.settings
        sessionManager.syncPreferences(activeSettings)
        let service = voiceService

        voicePreviewTask?.cancel()
        voicePreviewTask = Task {
            await service.previewSpeakerStyle(newStyle, serverSettings: activeSettings)
        }

        if activeSettings.hasConfiguredServer {
            voicePrewarmTask?.cancel()
            voicePrewarmTask = Task(priority: .utility) {
                await service.prewarmFixedVoiceCuesIfNeeded(
                    style: newStyle,
                    serverSettings: activeSettings
                )
            }
        }
    }

    // MARK: - 3. 自动暂停

    private var autoPauseTile: some View {
        let isEnabled = settingsStore.settings.isAutoPauseEnabled
        return SettingsGridTile(
            title: "自动暂停",
            statusText: isEnabled ? "已开启" : "关闭",
            isStatusHighlighted: isEnabled,
            action: {
                triggerLightHaptic()
                settingsStore.settings.isAutoPauseEnabled.toggle()
            }
        ) {
            Image(systemName: "pause.circle")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(VeloPalette.primaryText)
        }
    }

    // MARK: - 4. 心率传感器

    private var heartRateSensorStatus: (text: String, highlighted: Bool, mutedIcon: Bool) {
        if sessionManager.liveState.heartRateSignalStatus == .active {
            return ("已连接", true, false)
        }
        if isHeartRateAuthorized {
            return ("已就绪", true, false)
        }
        return ("尚未连接", false, true)
    }

    private var heartRateSensorTile: some View {
        let status = heartRateSensorStatus
        return SettingsGridTile(
            title: "心率传感器",
            statusText: status.text,
            isStatusHighlighted: status.highlighted,
            action: {
                handleHeartRateSensorTap()
            }
        ) {
            HeartPulseSymbol(
                strokeColor: status.mutedIcon
                    ? VeloPalette.secondaryText.opacity(0.65)
                    : VeloPalette.primaryText
            )
            .frame(width: 40, height: 36)
            .opacity(isCheckingHeartRateAuth ? 0.55 : 1.0)
        }
    }

    // MARK: - 5. 踏频传感器（全宽卡片入口：完整展示绑定设备名与缓存电量）

    private var cadenceSensorEntryCard: some View {
        let paired = settingsStore.settings.pairedCadenceSensor
        let batteryLevel: Int? = if sessionManager.liveState.state.isActiveSession {
            sessionManager.liveState.cadenceBatteryLevel ?? paired?.lastBatteryLevel
        } else {
            paired?.lastBatteryLevel
        }

        return NavigationLink {
            CadenceSensorSettingsView()
        } label: {
            HStack(spacing: 14) {
                CadenceCrankSymbol(
                    strokeColor: paired == nil
                        ? VeloPalette.secondaryText.opacity(0.65)
                        : VeloPalette.primaryText
                )
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 3) {
                    Text("踏频传感器")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .lineLimit(1)

                    if let paired {
                        Text(paired.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Text("未连接")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let paired {
                    if let batteryLevel {
                        VeloMetricValueText(
                            value: "\(batteryLevel)",
                            unit: "%",
                            valueFontSize: 18,
                            valueWeight: .bold,
                            unitFontSize: 11,
                            unitWeight: .medium,
                            valueColor: batteryLevel <= 15
                                ? VeloPalette.destructiveRed
                                : VeloPalette.cyclingOrange,
                            unitColor: batteryLevel <= 15
                                ? VeloPalette.destructiveRed.opacity(0.8)
                                : VeloPalette.cyclingOrange.opacity(0.85),
                            unitSpacing: 1
                        )
                    } else if sessionManager.liveState.state.isActiveSession {
                        Text(sessionManager.liveState.cadenceConnectionState.displayName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(
                                sessionManager.liveState.cadenceConnectionState == .connected
                                    ? VeloPalette.cyclingOrange
                                    : VeloPalette.secondaryText
                            )
                            .lineLimit(1)
                    } else {
                        Text("已绑定")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.cyclingOrange)
                            .lineLimit(1)
                            .accessibilityLabel("已绑定 \(paired.name)")
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .veloCardChrome(cornerRadius: 20)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.veloTactilePress(scale: 0.98, opacity: 0.94))
    }

    // MARK: - 5.1 电变控制（全宽卡片入口：完整展示绑定设备名与缓存电量）

    private var di2ControllerEntryCard: some View {
        let paired = settingsStore.settings.pairedDi2Device
        let batteryLevel: Int? = if sessionManager.liveState.state.isActiveSession {
            sessionManager.liveState.di2BatteryLevel ?? paired?.lastBatteryLevel
        } else {
            paired?.lastBatteryLevel
        }

        return NavigationLink {
            Di2SettingsView()
        } label: {
            HStack(spacing: 14) {
                Di2ControllerSymbol(
                    strokeColor: paired == nil
                        ? VeloPalette.secondaryText.opacity(0.65)
                        : VeloPalette.primaryText
                )
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 3) {
                    Text("电变控制")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .lineLimit(1)

                    if let paired {
                        Text(paired.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Text("未连接")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let paired {
                    if let batteryLevel {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("电变电量")
                                .font(.system(size: 11, weight: .medium))
                                .tracking(0.4)
                                .foregroundStyle(VeloPalette.secondaryText)
                                .lineLimit(1)

                            VeloMetricValueText(
                                value: "\(batteryLevel)",
                                unit: "%",
                                valueFontSize: 18,
                                valueWeight: .bold,
                                unitFontSize: 11,
                                unitWeight: .medium,
                                valueColor: batteryLevel <= 20
                                    ? VeloPalette.destructiveRed
                                    : VeloPalette.cyclingOrange,
                                unitColor: batteryLevel <= 20
                                    ? VeloPalette.destructiveRed.opacity(0.8)
                                    : VeloPalette.cyclingOrange.opacity(0.85),
                                unitSpacing: 1
                            )
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("电变电量 \(batteryLevel)%")
                    } else if sessionManager.liveState.state.isActiveSession {
                        Text(sessionManager.liveState.di2ConnectionState.displayName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(
                                sessionManager.liveState.di2ConnectionState == .connected
                                    ? VeloPalette.cyclingOrange
                                    : VeloPalette.secondaryText
                            )
                            .lineLimit(1)
                    } else {
                        Text("已绑定")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.cyclingOrange)
                            .lineLimit(1)
                            .accessibilityLabel("已绑定 \(paired.name)")
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .veloCardChrome(cornerRadius: 20)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.veloTactilePress(scale: 0.98, opacity: 0.94))
    }

    // MARK: - 6. 身体与车辆

    private var bodyAndBikeTile: some View {
        NavigationLink {
            BodyAndBikeSettingsView(
                healthKitService: healthKitService,
                syncService: syncService
            )
        } label: {
            SettingsGridTileContent(
                title: "身体与车辆",
                statusText: settingsStore.settings.bikeType.displayName,
                isStatusHighlighted: false
            ) {
                Image(systemName: "bicycle")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(VeloPalette.primaryText)
            }
        }
        .buttonStyle(.veloTactilePress(scale: 0.96, opacity: 0.94))
    }

    // MARK: - 6. 云端同步

    private var cloudSyncStatus: (text: String, highlighted: Bool) {
        if isSyncingNow {
            return ("同步中", true)
        }
        if let syncTransientStatus {
            return (syncTransientStatus, syncTransientIsHighlighted)
        }
        if pendingUploadCount > 0 {
            return ("待同步 \(pendingUploadCount) 条", true)
        }
        return ("已同步", true)
    }

    private var cloudSyncTile: some View {
        let status = cloudSyncStatus
        return SettingsGridTile(
            title: "云端同步",
            statusText: status.text,
            isStatusHighlighted: status.highlighted,
            action: {
                triggerLightHaptic()
                cloudSyncSheetStatusMessage = nil
                cloudSyncSheetStatusTone = nil
                hasCopiedSyncUserID = false
                currentSyncUserID = identityStore.currentUserID()
                isCloudSyncSheetPresented = true
            }
        ) {
            if isSyncingNow || isReimportingHealthKit {
                ProgressView()
                    .tint(VeloPalette.cyclingOrange)
                    .scaleEffect(1.15)
            } else {
                Image(systemName: "icloud")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(VeloPalette.primaryText)
            }
        }
    }

    // MARK: - 6.1 云端同步二级操作面板

    private enum CloudSyncSheetStatusTone {
        case highlighted
        case secondary
        case error
    }

    private var activeCloudSyncSheetStatusColor: Color {
        if let tone = cloudSyncSheetStatusTone, cloudSyncSheetStatusMessage != nil {
            switch tone {
            case .highlighted:
                return VeloPalette.cyclingOrange
            case .secondary:
                return VeloPalette.secondaryText
            case .error:
                return VeloPalette.destructiveRed
            }
        }
        return cloudSyncStatus.highlighted
            ? VeloPalette.cyclingOrange
            : VeloPalette.secondaryText
    }

    private var cloudSyncActionSheet: some View {
        let activeStatusText = cloudSyncSheetStatusMessage ?? cloudSyncStatus.text
        let isBusy = isSyncingNow || isReimportingHealthKit || isClearingRemoteData
        let displayUserID = currentSyncUserID.isEmpty ? identityStore.currentUserID() : currentSyncUserID

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("云端同步")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(VeloPalette.primaryText)

                Spacer()

                Text(activeStatusText)
                    .font(.system(size: 13, weight: .semibold))
                    .fontWidth(.condensed)
                    .tracking(0.4)
                    .monospacedDigit()
                    .foregroundStyle(activeCloudSyncSheetStatusColor)
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Button {
                    performTwoWayCloudSync()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "icloud.and.arrow.up")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(VeloPalette.primaryText)
                            .frame(width: 24)

                        Text("立即同步")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(VeloPalette.primaryText)

                        Spacer()

                        if isSyncingNow {
                            ProgressView()
                                .tint(VeloPalette.cyclingOrange)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress(scale: 0.98, opacity: 0.9))
                .disabled(isBusy)

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 52)

                Button {
                    reimportHealthKitRides()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(VeloPalette.primaryText)
                            .frame(width: 24)

                        Text("重新导入健康记录")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(VeloPalette.primaryText)

                        Spacer()

                        if isReimportingHealthKit {
                            ProgressView()
                                .tint(VeloPalette.cyclingOrange)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress(scale: 0.98, opacity: 0.9))
                .disabled(isBusy)
            }
            .veloCardChrome(cornerRadius: 20)

            HStack(spacing: 10) {
                Button {
                    copySyncUserID(displayUserID)
                } label: {
                    HStack(spacing: 8) {
                        Text("同步 ID")
                            .font(.system(size: 13, weight: .medium))
                            .tracking(0.6)
                            .foregroundStyle(VeloPalette.secondaryText)

                        Text(displayUserID)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(VeloPalette.primaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if hasCopiedSyncUserID {
                            Text("已复制")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(VeloPalette.cyclingOrange)
                        } else {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(VeloPalette.secondaryText)
                        }

                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制同步 ID \(displayUserID)")

                HairlineDivider(axis: .vertical)
                    .frame(height: 14)

                Button {
                    triggerLightHaptic()
                    switchUserIDInput = displayUserID
                    isSwitchUserIDAlertPresented = true
                } label: {
                    Text("切换 ID")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.secondaryText)
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .veloCardChrome(cornerRadius: 16)

            Button(role: .destructive) {
                triggerLightHaptic()
                isClearRemoteDataAlertPresented = true
            } label: {
                HStack(spacing: 10) {
                    Spacer()

                    if isClearingRemoteData {
                        ProgressView()
                            .tint(VeloPalette.destructiveRed)
                    } else {
                        Text("清空云端数据")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(VeloPalette.destructiveRed)
                    }

                    Spacer()
                }
                .padding(.vertical, 15)
                .veloCardChrome(cornerRadius: 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.veloTactilePress(scale: 0.97, opacity: 0.92))
            .disabled(isBusy)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .alert("切换同步 ID", isPresented: $isSwitchUserIDAlertPresented) {
            TextField("u_xxxxxxxxxxxx", text: $switchUserIDInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("继续") {
                prepareImportedSyncUserIDSwitch()
            }
        } message: {
            Text("用于换机找回旧云端数据，格式为 u_ 加 8 至 24 位小写字母或数字。")
        }
        .alert("确认切换账号", isPresented: $isSwitchUserIDConfirmAlertPresented) {
            Button("取消", role: .cancel) {
                pendingSwitchUserID = ""
            }
            Button("清除并切换", role: .destructive) {
                applyImportedSyncUserID()
            }
        } message: {
            Text("切换为 \(pendingSwitchUserID) 将清除本机当前账号的骑行记录、轨迹文件与分析缓存，并立即从云端拉取新账号数据。")
        }
        .alert("清空云端数据", isPresented: $isClearRemoteDataAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("确认清空", role: .destructive) {
                performClearRemoteUserData()
            }
        } message: {
            Text("仅清空当前账号在云端的全部备份，本地记录保留。")
        }
    }

    nonisolated static func formattedAppVersion(bundle: Bundle = .main) -> String {
        let info = bundle.infoDictionary ?? [:]
        let shortVersion = (info["CFBundleShortVersionString"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "3.0"
        let buildNumber = (info["CFBundleVersion"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "30"
        return "VeloPro \(shortVersion) (\(buildNumber))"
    }

    // MARK: - 业务动作

    private func triggerLightHaptic() {
        let feedback = UIImpactFeedbackGenerator(style: .light)
        feedback.impactOccurred()
    }

    private func refreshHealthKitStatusAndProfile() async {
        isHeartRateAuthorized = await healthKitService.isWorkoutAuthorized()
        let profile = await healthKitService.fetchBodyProfile()
        settingsStore.applyHealthKitBodyProfile(profile)
    }

    private func handleHeartRateSensorTap() {
        guard !isCheckingHeartRateAuth else { return }
        triggerLightHaptic()
        isCheckingHeartRateAuth = true
        let service = healthKitService

        Task { @MainActor in
            defer { isCheckingHeartRateAuth = false }
            if await service.isWorkoutAuthorized() {
                isHeartRateAuthorized = true
                let profile = await service.fetchBodyProfile()
                settingsStore.applyHealthKitBodyProfile(profile)
                await service.prewarmAndCleanupOrphanedSessions()
            } else {
                let granted = (try? await service.requestAuthorization()) ?? false
                let authorized = if granted {
                    true
                } else {
                    await service.isWorkoutAuthorized()
                }
                isHeartRateAuthorized = authorized
                if authorized {
                    let profile = await service.fetchBodyProfile()
                    settingsStore.applyHealthKitBodyProfile(profile)
                    await service.prewarmAndCleanupOrphanedSessions()
                }
            }
        }
    }

    private func performTwoWayCloudSync() {
        guard !isSyncingNow, !isReimportingHealthKit else { return }
        triggerLightHaptic()
        isSyncingNow = true
        syncTransientStatus = nil
        cloudSyncSheetStatusTone = .highlighted
        cloudSyncSheetStatusMessage = "同步中"

        let currentSettings = settingsStore.settings
        let service = syncService

        Task { @MainActor in
            _ = await HealthKitRideImportService.shared.importNewRidesIfAuthorized(
                modelContext: modelContext,
                settings: currentSettings,
                ignoreCooldown: true,
                triggerBackgroundSync: false,
                onSettingsCalibrated: { updated in
                    settingsStore.settings = updated
                }
            )

            let latestSettings = settingsStore.settings
            do {
                let summary = try await service.syncAll(
                    modelContext: modelContext,
                    settings: latestSettings,
                    forceFullSync: true,
                    onRemoteProfileMerged: { merged in
                        settingsStore.applySynchronizedProfile(merged)
                    }
                )
                if summary.failedCount > 0 {
                    syncTransientIsHighlighted = true
                    syncTransientStatus = "待同步 \(summary.failedCount) 条"
                    cloudSyncSheetStatusTone = .highlighted
                    cloudSyncSheetStatusMessage = "待同步 \(summary.failedCount) 条"
                } else {
                    syncTransientIsHighlighted = true
                    syncTransientStatus = "已同步"
                    cloudSyncSheetStatusTone = .highlighted
                    cloudSyncSheetStatusMessage = "已同步"
                }
            } catch {
                syncTransientIsHighlighted = false
                syncTransientStatus = "同步失败"
                cloudSyncSheetStatusTone = .error
                cloudSyncSheetStatusMessage = "同步失败"
            }
            isSyncingNow = false
        }
    }

    private func reimportHealthKitRides() {
        guard !isSyncingNow, !isReimportingHealthKit else { return }
        triggerLightHaptic()
        isReimportingHealthKit = true
        cloudSyncSheetStatusTone = .highlighted
        cloudSyncSheetStatusMessage = "扫描中"

        let currentSettings = settingsStore.settings
        let service = syncService

        Task { @MainActor in
            RideSyncTombstoneStore.shared.clearIgnoredHealthKitWorkoutUUIDs()
            if currentSettings.hasConfiguredServer {
                _ = await service.clearRemoteIgnoredHealthKitWorkoutUUIDs(settings: currentSettings)
            }

            let importedCount = await HealthKitRideImportService.shared.importNewRidesIfAuthorized(
                modelContext: modelContext,
                settings: currentSettings,
                ignoreCooldown: true,
                triggerBackgroundSync: currentSettings.enableAutoSync && currentSettings.hasConfiguredServer,
                onSettingsCalibrated: { updated in
                    settingsStore.settings = updated
                }
            )

            if importedCount > 0 {
                syncTransientIsHighlighted = true
                syncTransientStatus = currentSettings.hasConfiguredServer ? "已导入 \(importedCount) 条" : "待同步 \(importedCount) 条"
                cloudSyncSheetStatusTone = .highlighted
                cloudSyncSheetStatusMessage = "已导入 \(importedCount) 条"
            } else {
                cloudSyncSheetStatusTone = .highlighted
                cloudSyncSheetStatusMessage = pendingUploadCount > 0 ? "待同步 \(pendingUploadCount) 条" : "已同步"
            }
            isReimportingHealthKit = false
        }
    }

    private func copySyncUserID(_ userID: String) {
        triggerLightHaptic()
        UIPasteboard.general.string = userID
        hasCopiedSyncUserID = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            hasCopiedSyncUserID = false
        }
    }

    private func prepareImportedSyncUserIDSwitch() {
        let previousUserID = identityStore.currentUserID()
        guard let normalized = RideUserIdentityStore.normalizedValidUserID(from: switchUserIDInput) else {
            syncTransientIsHighlighted = false
            cloudSyncSheetStatusTone = .error
            cloudSyncSheetStatusMessage = "ID 格式无效"
            return
        }
        if normalized == previousUserID {
            Task {
                await RideAnalysisService.shared.cleanupLegacyFlatCache()
            }
            cloudSyncSheetStatusTone = .secondary
            cloudSyncSheetStatusMessage = "当前已使用该 ID"
            return
        }
        pendingSwitchUserID = normalized
        isSwitchUserIDConfirmAlertPresented = true
    }

    private func applyImportedSyncUserID() {
        guard !isSyncingNow, !isReimportingHealthKit, !isClearingRemoteData else { return }
        let targetUserID = pendingSwitchUserID.isEmpty ? switchUserIDInput : pendingSwitchUserID
        pendingSwitchUserID = ""
        guard let normalizedTarget = RideUserIdentityStore.normalizedValidUserID(from: targetUserID) else {
            syncTransientIsHighlighted = false
            cloudSyncSheetStatusTone = .error
            cloudSyncSheetStatusMessage = "ID 格式无效"
            return
        }

        isSyncingNow = true
        syncTransientStatus = nil
        cloudSyncSheetStatusTone = .highlighted
        cloudSyncSheetStatusMessage = "切换同步中"

        let activeIdentityStore = identityStore
        let activeSyncService = syncService

        Task { @MainActor in
            defer { isSyncingNow = false }
            do {
                let result = try await RideAccountSwitchCoordinator.switchAccount(
                    to: normalizedTarget,
                    modelContext: modelContext,
                    settingsStore: settingsStore,
                    identityStore: activeIdentityStore,
                    syncService: activeSyncService
                )
                currentSyncUserID = result.newUserID
                syncTransientIsHighlighted = true
                syncTransientStatus = result.didSyncRemotely ? "已切换并同步" : "已切换 ID"
                cloudSyncSheetStatusTone = .highlighted
                cloudSyncSheetStatusMessage = result.didSyncRemotely ? "已切换并同步" : "已切换 ID"
            } catch {
                currentSyncUserID = activeIdentityStore.currentUserID()
                syncTransientIsHighlighted = false
                syncTransientStatus = "已切换，拉取失败"
                cloudSyncSheetStatusTone = .error
                cloudSyncSheetStatusMessage = "已切换，拉取失败"
            }
        }
    }

    private func performClearRemoteUserData() {
        guard !isSyncingNow, !isReimportingHealthKit, !isClearingRemoteData else { return }
        isClearingRemoteData = true
        cloudSyncSheetStatusTone = .highlighted
        cloudSyncSheetStatusMessage = "清空中"

        let currentSettings = settingsStore.settings
        let service = syncService

        Task { @MainActor in
            do {
                try await service.clearRemoteUserData(
                    modelContext: modelContext,
                    settings: currentSettings,
                    resetLocalSyncStatus: true
                )
                syncTransientIsHighlighted = true
                syncTransientStatus = "云端已清空"
                cloudSyncSheetStatusTone = .highlighted
                cloudSyncSheetStatusMessage = "云端已清空"
            } catch {
                syncTransientIsHighlighted = false
                syncTransientStatus = "清空失败"
                cloudSyncSheetStatusTone = .error
                cloudSyncSheetStatusMessage = "清空失败"
            }
            isClearingRemoteData = false
        }
    }
}

// MARK: - 双列大图标单元组件

private struct SettingsGridTile<Icon: View>: View {
    let title: String
    let statusText: String
    let isStatusHighlighted: Bool
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        Button(action: action) {
            SettingsGridTileContent(
                title: title,
                statusText: statusText,
                isStatusHighlighted: isStatusHighlighted,
                icon: icon
            )
        }
        .buttonStyle(.veloTactilePress(scale: 0.96, opacity: 0.94))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，\(statusText)")
    }
}

private struct SettingsGridTileContent<Icon: View>: View {
    let title: String
    let statusText: String
    let isStatusHighlighted: Bool
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                icon()
            }
            .frame(width: 48, height: 44)

            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .padding(.top, 12)

            Text(statusText)
                .font(.system(size: 13, weight: .medium))
                .fontWidth(.condensed)
                .tracking(0.4)
                .monospacedDigit()
                .foregroundStyle(
                    isStatusHighlighted
                        ? VeloPalette.cyclingOrange
                        : VeloPalette.secondaryText
                )
                .lineLimit(1)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 22)
        .veloCardChrome(cornerRadius: 20)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

// MARK: - 心形脉冲图标（与卡片表面完美融合）

private struct HeartPulseSymbol: View {
    let strokeColor: Color

    var body: some View {
        ZStack {
            HeartOutlineShape()
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
                )

            PulseWaveformShape()
                .stroke(
                    VeloPalette.detailCardBackground,
                    style: StrokeStyle(lineWidth: 5.5, lineCap: .round, lineJoin: .round)
                )

            PulseWaveformShape()
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
                )
        }
    }
}

private nonisolated struct HeartOutlineShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: w * 0.50, y: h * 0.90))
        path.addCurve(
            to: CGPoint(x: w * 0.08, y: h * 0.36),
            control1: CGPoint(x: w * 0.24, y: h * 0.72),
            control2: CGPoint(x: w * 0.08, y: h * 0.55)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.31, y: h * 0.10),
            control1: CGPoint(x: w * 0.08, y: h * 0.18),
            control2: CGPoint(x: w * 0.18, y: h * 0.10)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.50, y: h * 0.25),
            control1: CGPoint(x: w * 0.41, y: h * 0.10),
            control2: CGPoint(x: w * 0.47, y: h * 0.17)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.69, y: h * 0.10),
            control1: CGPoint(x: w * 0.53, y: h * 0.17),
            control2: CGPoint(x: w * 0.59, y: h * 0.10)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.92, y: h * 0.36),
            control1: CGPoint(x: w * 0.82, y: h * 0.10),
            control2: CGPoint(x: w * 0.92, y: h * 0.18)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.50, y: h * 0.90),
            control1: CGPoint(x: w * 0.92, y: h * 0.55),
            control2: CGPoint(x: w * 0.76, y: h * 0.72)
        )
        path.closeSubpath()
        return path
    }
}

private nonisolated struct PulseWaveformShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let midY = h * 0.48
        var path = Path()
        path.move(to: CGPoint(x: w * 0.04, y: midY))
        path.addLine(to: CGPoint(x: w * 0.30, y: midY))
        path.addLine(to: CGPoint(x: w * 0.40, y: h * 0.30))
        path.addLine(to: CGPoint(x: w * 0.53, y: h * 0.66))
        path.addLine(to: CGPoint(x: w * 0.63, y: midY))
        path.addLine(to: CGPoint(x: w * 0.96, y: midY))
        return path
    }
}

/// 踏频曲柄齿轮线性图标（与心形脉冲图标保持一致的精密线性笔触）。
private struct CadenceCrankSymbol: View {
    let strokeColor: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(strokeColor, lineWidth: 2.2)
                .frame(width: 24, height: 24)

            Circle()
                .stroke(strokeColor, lineWidth: 2.0)
                .frame(width: 7, height: 7)

            CadenceCrankArmShape()
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                )
        }
        .accessibilityHidden(true)
    }
}

private nonisolated struct CadenceCrankArmShape: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        var path = Path()
        // 曲柄臂斜向下延伸与脚踏横杆
        path.move(to: CGPoint(x: cx + 2.5, y: cy + 2.5))
        path.addLine(to: CGPoint(x: cx + 11.5, y: cy + 11.5))
        path.move(to: CGPoint(x: cx + 8.5, y: cy + 11.5))
        path.addLine(to: CGPoint(x: cx + 14.5, y: cy + 11.5))
        return path
    }
}

/// 电子变速拨片与双按键线性图标（与踏频曲柄图标保持一致的精密线性笔触）。
private struct Di2ControllerSymbol: View {
    let strokeColor: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(strokeColor, lineWidth: 2.2)
                .frame(width: 22, height: 28)

            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(strokeColor)
                    .frame(width: 10, height: 3.5)

                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(strokeColor.opacity(0.55))
                    .frame(width: 10, height: 3.5)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 轻量二级页面：身体与车辆

private struct BodyAndBikeSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore
    let healthKitService: HealthKitWorkoutService
    let syncService: any RideSyncServiceProtocol

    @State private var isResettingHeartRateCalibration = false

    private enum WeightLimits {
        static let riderRange: ClosedRange<Double> = 30.0...200.0
        static let bikeRange: ClosedRange<Double> = 3.0...50.0
        static let step: Double = 0.5
    }

    private enum HeartRateLimits {
        static let maxRange: ClosedRange<Int> = HeartRateBaselineCalibrator.minPhysiologicalMaxHeartRate...HeartRateBaselineCalibrator.maxPhysiologicalMaxHeartRate
        static let restingRange: ClosedRange<Int> = HeartRateBaselineCalibrator.minValidRestingHeartRate...HeartRateBaselineCalibrator.maxValidRestingHeartRate
    }

    private var hasManualHeartRateLock: Bool {
        settingsStore.settings.isMaxHeartRateLockedManually
            || settingsStore.settings.isRestingHeartRateLockedManually
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // 1. 车型
                VStack(alignment: .leading, spacing: 8) {
                    sectionEyebrow("车型")

                    VStack(spacing: 0) {
                        ForEach(Array(BikeType.allCases.enumerated()), id: \.element.id) { index, bikeType in
                            if index > 0 {
                                HairlineDivider(axis: .horizontal)
                                    .padding(.leading, 16)
                            }

                            Button {
                                HapticFeedback.light()
                                settingsStore.settings.applyBikeTypeDefaults(bikeType)
                            } label: {
                                HStack {
                                    Text(bikeType.displayName)
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(VeloPalette.primaryText)

                                    Spacer()

                                    if settingsStore.settings.bikeType == bikeType {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundStyle(VeloPalette.cyclingOrange)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 52)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                        }
                    }
                    .veloCardChrome(cornerRadius: 20)
                }

                // 2. 体重与车重
                VStack(alignment: .leading, spacing: 8) {
                    sectionEyebrow("体重与车重")

                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            Text("体重")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(VeloPalette.primaryText)

                            Spacer(minLength: 8)

                            VeloMetricValueText(
                                value: formatWeight(settingsStore.settings.riderWeightKg),
                                unit: "kg",
                                valueFontSize: 20,
                                valueWeight: .bold,
                                unitFontSize: 12,
                                unitWeight: .medium,
                                unitSpacing: 2
                            )

                            Stepper(
                                "",
                                value: riderWeightBinding,
                                in: WeightLimits.riderRange,
                                step: WeightLimits.step
                            )
                            .labelsHidden()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                        HairlineDivider(axis: .horizontal)
                            .padding(.leading, 16)

                        HStack(spacing: 12) {
                            Text("车重")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(VeloPalette.primaryText)

                            Spacer(minLength: 8)

                            VeloMetricValueText(
                                value: formatWeight(settingsStore.settings.bikeWeightKg),
                                unit: "kg",
                                valueFontSize: 20,
                                valueWeight: .bold,
                                unitFontSize: 12,
                                unitWeight: .medium,
                                unitSpacing: 2
                            )

                            Stepper(
                                "",
                                value: bikeWeightBinding,
                                in: WeightLimits.bikeRange,
                                step: WeightLimits.step
                            )
                            .labelsHidden()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                    .veloCardChrome(cornerRadius: 20)

                    sectionFooter("体重将自动从 Apple 健康同步，未填写时使用默认估算值；阻力参数随车型自动匹配。")
                }

                // 3. 心率基准（自动校准 / 手动锁定）
                VStack(alignment: .leading, spacing: 8) {
                    sectionEyebrow("心率基准")

                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("最大心率")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(VeloPalette.primaryText)
                                Text(settingsStore.settings.isMaxHeartRateLockedManually ? "手动锁定" : "自动校准")
                                    .font(.system(size: 12, weight: .medium))
                                    .tracking(0.4)
                                    .foregroundStyle(
                                        settingsStore.settings.isMaxHeartRateLockedManually
                                            ? VeloPalette.cyclingOrange
                                            : VeloPalette.secondaryText
                                    )
                            }

                            Spacer(minLength: 8)

                            VeloMetricValueText(
                                value: "\(settingsStore.settings.maxHeartRate)",
                                unit: "bpm",
                                valueFontSize: 20,
                                valueWeight: .bold,
                                unitFontSize: 12,
                                unitWeight: .medium,
                                unitSpacing: 2
                            )

                            Stepper(
                                "",
                                value: maxHeartRateBinding,
                                in: HeartRateLimits.maxRange,
                                step: 1
                            )
                            .labelsHidden()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                        HairlineDivider(axis: .horizontal)
                            .padding(.leading, 16)

                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("静息心率")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(VeloPalette.primaryText)
                                Text(settingsStore.settings.isRestingHeartRateLockedManually ? "手动锁定" : "自动校准")
                                    .font(.system(size: 12, weight: .medium))
                                    .tracking(0.4)
                                    .foregroundStyle(
                                        settingsStore.settings.isRestingHeartRateLockedManually
                                            ? VeloPalette.cyclingOrange
                                            : VeloPalette.secondaryText
                                    )
                            }

                            Spacer(minLength: 8)

                            VeloMetricValueText(
                                value: "\(settingsStore.settings.restingHeartRate)",
                                unit: "bpm",
                                valueFontSize: 20,
                                valueWeight: .bold,
                                unitFontSize: 12,
                                unitWeight: .medium,
                                unitSpacing: 2
                            )

                            Stepper(
                                "",
                                value: restingHeartRateBinding,
                                in: HeartRateLimits.restingRange,
                                step: 1
                            )
                            .labelsHidden()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                        if hasManualHeartRateLock {
                            HairlineDivider(axis: .horizontal)
                                .padding(.leading, 16)

                            Button {
                                restoreAutomaticHeartRateCalibration()
                            } label: {
                                HStack {
                                    Text("恢复自动校准")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(VeloPalette.cyclingOrange)

                                    Spacer()

                                    if isResettingHeartRateCalibration {
                                        ProgressView()
                                            .tint(VeloPalette.cyclingOrange)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 50)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.veloTactilePress(scale: 0.98, opacity: 0.9))
                            .disabled(isResettingHeartRateCalibration)
                        }
                    }
                    .veloCardChrome(cornerRadius: 20)

                    sectionFooter("按健康档案与实测心率自动校准，手动调整后将保持锁定直至恢复自动校准。")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .navigationTitle("身体与车辆")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(VeloPalette.canvas, for: .navigationBar)
        .task {
            let profile = await healthKitService.fetchBodyProfile()
            settingsStore.applyHealthKitBodyProfile(profile)
        }
    }

    private func sectionEyebrow(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(VeloPalette.secondaryText)
            .padding(.horizontal, 4)
    }

    private func sectionFooter(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(VeloPalette.secondaryText)
            .lineSpacing(3)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }

    private var riderWeightBinding: Binding<Double> {
        Binding(
            get: { clamp(settingsStore.settings.riderWeightKg, to: WeightLimits.riderRange) },
            set: { newValue in
                let rounded = (clamp(newValue, to: WeightLimits.riderRange) * 2.0).rounded() / 2.0
                var updated = settingsStore.settings
                updated.riderWeightKg = rounded
                updated.hasCustomRiderWeight = true
                settingsStore.settings = updated
            }
        )
    }

    private var bikeWeightBinding: Binding<Double> {
        Binding(
            get: { clamp(settingsStore.settings.bikeWeightKg, to: WeightLimits.bikeRange) },
            set: { newValue in
                let rounded = (clamp(newValue, to: WeightLimits.bikeRange) * 2.0).rounded() / 2.0
                settingsStore.settings.bikeWeightKg = rounded
            }
        )
    }

    private var maxHeartRateBinding: Binding<Int> {
        Binding(
            get: { min(max(settingsStore.settings.maxHeartRate, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound) },
            set: { newValue in
                let clamped = min(max(newValue, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound)
                var updated = settingsStore.settings
                updated.maxHeartRate = clamped
                updated.isMaxHeartRateLockedManually = true
                if updated.restingHeartRate >= clamped - 10 {
                    updated.restingHeartRate = max(HeartRateLimits.restingRange.lowerBound, clamped - 15)
                }
                settingsStore.settings = updated
            }
        )
    }

    private var restingHeartRateBinding: Binding<Int> {
        Binding(
            get: { min(max(settingsStore.settings.restingHeartRate, HeartRateLimits.restingRange.lowerBound), HeartRateLimits.restingRange.upperBound) },
            set: { newValue in
                let clamped = min(max(newValue, HeartRateLimits.restingRange.lowerBound), HeartRateLimits.restingRange.upperBound)
                var updated = settingsStore.settings
                updated.restingHeartRate = min(clamped, max(HeartRateLimits.restingRange.lowerBound, updated.maxHeartRate - 15))
                updated.isRestingHeartRateLockedManually = true
                settingsStore.settings = updated
            }
        )
    }

    private func restoreAutomaticHeartRateCalibration() {
        guard !isResettingHeartRateCalibration else { return }
        let feedback = UIImpactFeedbackGenerator(style: .light)
        feedback.impactOccurred()
        isResettingHeartRateCalibration = true
        let service = healthKitService

        Task { @MainActor in
            let profile = await service.fetchBodyProfile()
            settingsStore.resetHeartRateCalibrationToAutomatic(bodyProfile: profile)
            _ = await settingsStore.runHistoricalHeartRateCalibrationIfNeeded(
                modelContext: modelContext,
                force: true
            )
            isResettingHeartRateCalibration = false
        }
    }

    private func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private func formatWeight(_ value: Double) -> String {
        String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

#Preview {
    SettingsView()
        .environment(CyclingSessionManager())
        .environment(RideSettingsStore())
        .modelContainer(for: RideRecord.self, inMemory: true)
}

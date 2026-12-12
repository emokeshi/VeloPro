//
//  SettingsView.swift
//  VeloPro
//
//  双列大图标设置弹窗（屏幕锁定 / 声音提示 / 自动暂停 / 外接设备 / 身体与车辆 / 云端同步）。
//

import Foundation
import SwiftData
import SwiftUI
import UIKit

/// 切换同步账号（`X-User-Id`）的本地彻底隔离清理与云端全量拉取协调器（便于单元测试）。
@MainActor
enum RideAccountSwitchCoordinator {
    enum SwitchError: LocalizedError, Sendable, Equatable {
        case activeRideInProgress

        var errorDescription: String? {
            switch self {
            case .activeRideInProgress:
                return "骑行进行中无法切换账号"
            }
        }
    }

    struct SwitchResult: Sendable, Equatable {
        let previousUserID: String
        let newUserID: String
        let clearedLocalRideCount: Int
        let didSyncRemotely: Bool
        let didApplyRemoteProfile: Bool
    }

    static func switchAccount(
        to targetUserID: String,
        modelContext: ModelContext,
        settingsStore: RideSettingsStore,
        identityStore: any RideUserIdentityStoreProtocol,
        syncService: any RideSyncServiceProtocol,
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        analysisService: any RideAnalysisServiceProtocol = RideAnalysisService.shared,
        checkpointStore: any RideCheckpointStoreProtocol = RideCheckpointStore.shared,
        snapshotStore: RideRouteSnapshotStore = .shared,
        isRideSessionActive: Bool = false
    ) async throws -> SwitchResult {
        guard !isRideSessionActive else {
            throw SwitchError.activeRideInProgress
        }

        let previousUserID = identityStore.currentUserID()
        guard let normalizedTarget = RideUserIdentityStore.normalizedValidUserID(from: targetUserID) else {
            throw RideSyncError.invalidResponse
        }

        // 0. 第一时间取消全部在途轨迹拉取与后台 AI 预热，避免旧账号异步回调回写污染新账号
        syncService.cancelAllInFlightTrackFetches()
        analysisService.cancelAllPrefetches()

        // 1. 清理未结束骑行断点，杜绝旧账号崩溃断点在切号后弹给新账号
        try? await checkpointStore.clearCheckpoint()

        // 2. 清空旧账号在本机的 SwiftData 骑行记录、轨迹文件与全量路线缩略图内存/磁盘缓存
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
        }
        await snapshotStore.clearAllSnapshots()

        // 3. 清空旧账号本地 AI 分析内存与磁盘缓存
        await analysisService.clearCachedReports(forUserID: previousUserID)

        // 4. 切换新 X-User-Id 并重置新账号增量游标
        guard identityStore.importUserID(normalizedTarget) else {
            throw RideSyncError.invalidResponse
        }
        syncService.clearIncrementalSyncCursor()

        // 5. 系统性将全部用户专属档案字段复位至初始默认值（单数据源），再按需从云端拉取新账号档案与全量记录
        var resetSettings = settingsStore.settings
        resetSettings.resetUserProfileForAccountSwitch()
        settingsStore.applySynchronizedProfile(resetSettings)

        var didSyncRemotely = false
        var didApplyRemoteProfile = false
        if settingsStore.settings.hasConfiguredServer {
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

    private let syncService: any RideSyncServiceProtocol
    private let healthKitService: HealthKitWorkoutService
    private let identityStore: any RideUserIdentityStoreProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol

    @State private var isHeartRateAuthorized = false
    @State private var pendingUploadCount = 0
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

    private func refreshPendingUploadCount() {
        let pendingRaw = RideSyncStatus.pendingUpload.rawValue
        let failedRaw = RideSyncStatus.failed.rawValue
        let descriptor = FetchDescriptor<RideRecord>(
            predicate: #Predicate<RideRecord> { record in
                record.syncStatusRaw == pendingRaw || record.syncStatusRaw == failedRaw
            }
        )
        pendingUploadCount = (try? modelContext.fetchCount(descriptor)) ?? 0
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerBar

                HairlineDivider(axis: .horizontal)
                    .opacity(0.75)

                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 14) {
                        screenLockTile
                        audioCueTile
                        autoPauseTile
                        externalDevicesTile
                        bodyAndBikeTile
                        cloudSyncTile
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
                refreshPendingUploadCount()
                await refreshHealthKitStatusAndProfile()
            }
            .sheet(isPresented: $isAudioCueSheetPresented) {
                audioCueActionSheet
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(VeloPalette.canvas)
            }
            .sheet(isPresented: $isCloudSyncSheetPresented) {
                cloudSyncActionSheet
                    .presentationDetents([.medium, .large])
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
        settingsStore.settings.audioCueStatusText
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
                        .layoutPriority(1)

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
                    .frame(maxWidth: 196)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                HStack(spacing: 12) {
                    Text("播报人声")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                        .layoutPriority(1)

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
                    .frame(maxWidth: 164)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                HStack(spacing: 12) {
                    Text("播报速度")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                        .layoutPriority(1)

                    Spacer(minLength: 8)

                    Picker(
                        "播报速度",
                        selection: Binding(
                            get: { settingsStore.settings.di2SpeedAnnouncementMode },
                            set: { newMode in
                                guard newMode != settingsStore.settings.di2SpeedAnnouncementMode else { return }
                                HapticFeedback.selection()
                                settingsStore.settings.di2SpeedAnnouncementMode = newMode
                                sessionManager.syncPreferences(settingsStore.settings)
                            }
                        )
                    ) {
                        ForEach(Di2SpeedAnnouncementMode.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 184)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
            }
            .veloCardChrome(cornerRadius: 20)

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

    // MARK: - 4. 外接设备

    private var externalDevicesTile: some View {
        let pairedCadence = settingsStore.settings.pairedCadenceSensor
        let pairedDi2 = settingsStore.settings.pairedDi2Device
        let isRiding = sessionManager.liveState.state.isActiveSession
        let isHeartRateActive = sessionManager.liveState.heartRateSignalStatus == .active

        let cadenceBattery: Int? = if isRiding {
            sessionManager.liveState.cadenceBatteryLevel ?? pairedCadence?.lastBatteryLevel
        } else {
            pairedCadence?.lastBatteryLevel
        }

        let di2Battery: Int? = if isRiding {
            sessionManager.liveState.di2BatteryLevel ?? pairedDi2?.lastBatteryLevel
        } else {
            pairedDi2?.lastBatteryLevel
        }

        let summary = ExternalDevicesEntrySummary.resolve(
            isHeartRateActive: isHeartRateActive,
            isHeartRateAuthorized: isHeartRateAuthorized,
            pairedCadence: pairedCadence,
            cadenceBattery: cadenceBattery,
            cadenceState: sessionManager.liveState.cadenceConnectionState,
            pairedDi2: pairedDi2,
            di2Battery: di2Battery,
            di2State: sessionManager.liveState.di2ConnectionState,
            isRidingSessionActive: isRiding
        )

        return NavigationLink {
            ExternalDevicesSettingsView(healthKitService: healthKitService)
        } label: {
            SettingsGridTileContent(
                title: "外接设备",
                statusText: summary.subtitle,
                isStatusHighlighted: summary.isHighlighted
            ) {
                Image(systemName: "sensor.tag.radiowaves.forward")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(VeloPalette.primaryText)
            }
        }
        .buttonStyle(.veloTactilePress(scale: 0.96, opacity: 0.94))
    }

    // MARK: - 5. 身体与车辆

    private var bodyAndBikeTile: some View {
        NavigationLink {
            BodyAndBikeSettingsView(healthKitService: healthKitService)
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
                refreshPendingUploadCount()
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
        let isRideActive = sessionManager.liveState.state.isActiveSession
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
                        .foregroundStyle(
                            isRideActive
                                ? VeloPalette.secondaryText.opacity(0.45)
                                : VeloPalette.secondaryText
                        )
                }
                .buttonStyle(.plain)
                .disabled(isBusy || isRideActive)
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
            Text("输入 u_ 开头的同步 ID")
        }
        .alert("确认切换账号", isPresented: $isSwitchUserIDConfirmAlertPresented) {
            Button("取消", role: .cancel) {
                pendingSwitchUserID = ""
            }
            Button("清除并切换", role: .destructive) {
                applyImportedSyncUserID()
            }
        } message: {
            Text("切换至 \(pendingSwitchUserID) 并覆盖本地记录")
        }
        .alert("清空云端数据", isPresented: $isClearRemoteDataAlertPresented) {
            Button("取消", role: .cancel) {}
            Button("确认清空", role: .destructive) {
                performClearRemoteUserData()
            }
        } message: {
            Text("仅清空云端，保留本地记录")
        }
    }

    nonisolated static func formattedAppVersion(bundle: Bundle = .main) -> String {
        let info = bundle.infoDictionary ?? [:]
        let shortVersion = (info["CFBundleShortVersionString"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        let buildNumber = (info["CFBundleVersion"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        switch (shortVersion, buildNumber) {
        case let (version?, build?):
            return "VeloPro \(version) (\(build))"
        case let (version?, nil):
            return "VeloPro \(version)"
        case let (nil, build?):
            return "VeloPro (\(build))"
        case (nil, nil):
            return "VeloPro"
        }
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
            refreshPendingUploadCount()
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
                forceFullRepairScan: true,
                triggerBackgroundSync: currentSettings.enableAutoSync && currentSettings.hasConfiguredServer,
                onSettingsCalibrated: { updated in
                    settingsStore.settings = updated
                }
            )

            refreshPendingUploadCount()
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
        guard !sessionManager.liveState.state.isActiveSession else {
            syncTransientIsHighlighted = false
            cloudSyncSheetStatusTone = .error
            cloudSyncSheetStatusMessage = "骑行中无法切换账号"
            return
        }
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
        guard !sessionManager.liveState.state.isActiveSession else {
            syncTransientIsHighlighted = false
            cloudSyncSheetStatusTone = .error
            cloudSyncSheetStatusMessage = "骑行中无法切换账号"
            return
        }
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
        let isRideActive = sessionManager.liveState.state.isActiveSession

        Task { @MainActor in
            defer {
                refreshPendingUploadCount()
                isSyncingNow = false
            }
            do {
                let result = try await RideAccountSwitchCoordinator.switchAccount(
                    to: normalizedTarget,
                    modelContext: modelContext,
                    settingsStore: settingsStore,
                    identityStore: activeIdentityStore,
                    syncService: activeSyncService,
                    isRideSessionActive: isRideActive
                )
                currentSyncUserID = result.newUserID
                syncTransientIsHighlighted = true
                syncTransientStatus = result.didSyncRemotely ? "已切换并同步" : "已切换 ID"
                cloudSyncSheetStatusTone = .highlighted
                cloudSyncSheetStatusMessage = result.didSyncRemotely ? "已切换并同步" : "已切换 ID"
            } catch RideAccountSwitchCoordinator.SwitchError.activeRideInProgress {
                syncTransientIsHighlighted = false
                cloudSyncSheetStatusTone = .error
                cloudSyncSheetStatusMessage = "骑行中无法切换账号"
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
            refreshPendingUploadCount()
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
                .minimumScaleFactor(0.76)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 22)
        .veloCardChrome(cornerRadius: 20)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

// MARK: - 轻量二级页面：身体与车辆（车型 / 体重与车重 / 传动规格 / 心率基准 / 心率区间）

private struct BodyAndBikeSettingsView: View {
    @Environment(RideSettingsStore.self) private var settingsStore
    let healthKitService: HealthKitWorkoutService

    @State private var isChainringSheetPresented = false
    @State private var isCassetteSheetPresented = false

    private enum WeightLimits {
        static let riderRange: ClosedRange<Double> = PhysiologyBounds.validRiderWeightKgRange
        static let bikeRange: ClosedRange<Double> = PhysiologyBounds.validBikeWeightKgRange
        static let step: Double = 0.5
    }

    private var drivetrainConfig: Di2DrivetrainConfig {
        settingsStore.settings.di2DrivetrainConfig
    }

    private var chainringSummaryText: String {
        drivetrainConfig.chainring.isSingle1x
            ? "单盘 \(drivetrainConfig.chainring.displayLabel)"
            : "双盘 \(drivetrainConfig.chainring.displayLabel)"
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
                }

                // 3. 传动规格（脱离电变外设独立存在，支持单/双盘自定义齿数与 8~13 速飞轮自定义序列）
                VStack(alignment: .leading, spacing: 8) {
                    sectionEyebrow("传动规格")

                    VStack(spacing: 0) {
                        Button {
                            HapticFeedback.light()
                            isChainringSheetPresented = true
                        } label: {
                            HStack(spacing: 12) {
                                Text("牙盘")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(VeloPalette.primaryText)
                                Spacer(minLength: 8)
                                Text(chainringSummaryText)
                                    .font(.system(size: 14, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(VeloPalette.secondaryText)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))

                        HairlineDivider(axis: .horizontal)
                            .padding(.leading, 16)

                        Button {
                            HapticFeedback.light()
                            isCassetteSheetPresented = true
                        } label: {
                            HStack(spacing: 12) {
                                Text("飞轮")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(VeloPalette.primaryText)
                                Spacer(minLength: 8)
                                Text(drivetrainConfig.cassetteDisplayLabel)
                                    .font(.system(size: 14, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(VeloPalette.secondaryText)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(VeloPalette.secondaryText.opacity(0.65))
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                    }
                    .veloCardChrome(cornerRadius: 20)
                }

                // 4. 心率基准
                VStack(alignment: .leading, spacing: 8) {
                    sectionEyebrow("心率基准")

                    HeartRateBaselineSectionCard(healthKitService: healthKitService)
                }

                // 5. 心率区间（Karvonen 储备心率法 Z1~Z5 一览，彻底消除与外接设备的双入口重复）
                VStack(alignment: .leading, spacing: 8) {
                    sectionEyebrow("心率区间")

                    VStack(spacing: 0) {
                        ForEach(Array(HeartRateZone.allCases.enumerated()), id: \.element.id) { index, zone in
                            if index > 0 {
                                HairlineDivider(axis: .horizontal)
                                    .padding(.leading, 16)
                            }
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(VeloPalette.heartRateZoneColor(zone))
                                    .frame(width: 8, height: 8)
                                Text(zone.displayName)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(VeloPalette.primaryText)
                                Spacer(minLength: 8)
                                Text(zone.bpmRangeText(for: settingsStore.settings))
                                    .font(.system(size: 14, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(VeloPalette.secondaryText)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 46)
                        }
                    }
                    .veloCardChrome(cornerRadius: 20)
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
        .sheet(isPresented: $isChainringSheetPresented) {
            DrivetrainChainringEditorSheet(
                initialChainring: settingsStore.settings.di2DrivetrainConfig.chainring
            )
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .presentationBackground(VeloPalette.canvas)
        }
        .sheet(isPresented: $isCassetteSheetPresented) {
            DrivetrainCassetteEditorSheet()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(VeloPalette.canvas)
        }
    }

    private func sectionEyebrow(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(VeloPalette.secondaryText)
            .padding(.horizontal, 4)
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

    private func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private func formatWeight(_ value: Double) -> String {
        String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

// MARK: - 牙盘规格编辑弹窗（支持单盘 24~62T 与双盘 20~65T 预设 + 自由微调）

private struct DrivetrainChainringEditorSheet: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case single1x
        case double2x

        var id: String { rawValue }
        var title: String {
            switch self {
            case .single1x: "单盘 1x"
            case .double2x: "双盘 2x"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(RideSettingsStore.self) private var settingsStore

    @State private var mode: Mode
    @State private var singleTeeth: Int
    @State private var doubleSmallTeeth: Int
    @State private var doubleLargeTeeth: Int

    init(initialChainring: Di2ChainringConfig) {
        switch initialChainring {
        case .single1x(let teeth):
            _mode = State(initialValue: .single1x)
            _singleTeeth = State(initialValue: Di2ChainringConfig.clampedSingleTeeth(teeth))
            _doubleSmallTeeth = State(initialValue: 36)
            _doubleLargeTeeth = State(initialValue: 52)
        case .double2x(let small, let large):
            let clamped = Di2ChainringConfig.clampedDoubleTeeth(small: small, large: large)
            let safeLarge = max(clamped.small + 1, clamped.large)
            _mode = State(initialValue: .double2x)
            _doubleSmallTeeth = State(initialValue: clamped.small)
            _doubleLargeTeeth = State(initialValue: safeLarge)
            _singleTeeth = State(initialValue: safeLarge)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("牙盘规格")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(VeloPalette.primaryText)
                Spacer()
                Button("完成") {
                    HapticFeedback.light()
                    dismiss()
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(VeloPalette.cyclingOrange)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            Picker(
                "牙盘类型",
                selection: Binding(
                    get: { mode },
                    set: { newMode in
                        guard newMode != mode else { return }
                        mode = newMode
                        HapticFeedback.selection()
                        commitCurrentSelection(for: newMode)
                    }
                )
            ) {
                ForEach(Mode.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)

            if mode == .single1x {
                singleChainringEditor
            } else {
                doubleChainringEditor
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 16)
        .background(VeloPalette.canvas.ignoresSafeArea())
    }

    private var singleChainringEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("前盘齿数")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                    Spacer(minLength: 8)
                    VeloMetricValueText(
                        value: "\(singleTeeth)",
                        unit: "T",
                        valueFontSize: 22,
                        valueWeight: .bold,
                        unitFontSize: 13,
                        unitWeight: .medium,
                        unitSpacing: 2
                    )
                    Stepper(
                        "",
                        value: Binding(
                            get: { singleTeeth },
                            set: { newValue in
                                singleTeeth = Di2ChainringConfig.clampedSingleTeeth(newValue)
                                commitCurrentSelection(for: .single1x)
                            }
                        ),
                        in: Di2ChainringConfig.single1xTeethRange,
                        step: 1
                    )
                    .labelsHidden()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .veloCardChrome(cornerRadius: 20)

            VStack(alignment: .leading, spacing: 8) {
                Text("常用预设")
                    .font(.system(size: 13, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(VeloPalette.secondaryText)
                    .padding(.horizontal, 4)

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 68), spacing: 8)],
                    spacing: 8
                ) {
                    ForEach(Di2ChainringConfig.single1xQuickPresets, id: \.self) { teeth in
                        let isSelected = singleTeeth == teeth
                        Button {
                            HapticFeedback.selection()
                            singleTeeth = teeth
                            commitCurrentSelection(for: .single1x)
                        } label: {
                            Text("\(teeth)T")
                                .font(.system(size: 14, weight: isSelected ? .bold : .medium))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? VeloPalette.cyclingOrange : VeloPalette.primaryText)
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                                .veloCardChrome(cornerRadius: 12)
                                .overlay {
                                    if isSelected {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(VeloPalette.cyclingOrange, lineWidth: 1.2)
                                    }
                                }
                        }
                        .buttonStyle(.veloTactilePress(scale: 0.97, opacity: 0.92))
                    }
                }
            }
        }
    }

    private var doubleChainringEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("大盘齿数")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                    Spacer(minLength: 8)
                    VeloMetricValueText(
                        value: "\(doubleLargeTeeth)",
                        unit: "T",
                        valueFontSize: 22,
                        valueWeight: .bold,
                        unitFontSize: 13,
                        unitWeight: .medium,
                        unitSpacing: 2
                    )
                    Stepper(
                        "",
                        value: Binding(
                            get: { doubleLargeTeeth },
                            set: { newValue in
                                let clampedLarge = min(
                                    Di2ChainringConfig.double2xTeethRange.upperBound,
                                    max(doubleSmallTeeth + 1, newValue)
                                )
                                doubleLargeTeeth = clampedLarge
                                commitCurrentSelection(for: .double2x)
                            }
                        ),
                        in: (doubleSmallTeeth + 1)...Di2ChainringConfig.double2xTeethRange.upperBound,
                        step: 1
                    )
                    .labelsHidden()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                HairlineDivider(axis: .horizontal)
                    .padding(.leading, 16)

                HStack(spacing: 12) {
                    Text("小盘齿数")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                    Spacer(minLength: 8)
                    VeloMetricValueText(
                        value: "\(doubleSmallTeeth)",
                        unit: "T",
                        valueFontSize: 22,
                        valueWeight: .bold,
                        unitFontSize: 13,
                        unitWeight: .medium,
                        unitSpacing: 2
                    )
                    Stepper(
                        "",
                        value: Binding(
                            get: { doubleSmallTeeth },
                            set: { newValue in
                                let clampedSmall = max(
                                    Di2ChainringConfig.double2xTeethRange.lowerBound,
                                    min(doubleLargeTeeth - 1, newValue)
                                )
                                doubleSmallTeeth = clampedSmall
                                commitCurrentSelection(for: .double2x)
                            }
                        ),
                        in: Di2ChainringConfig.double2xTeethRange.lowerBound...(doubleLargeTeeth - 1),
                        step: 1
                    )
                    .labelsHidden()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .veloCardChrome(cornerRadius: 20)

            VStack(alignment: .leading, spacing: 8) {
                Text("常用预设")
                    .font(.system(size: 13, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(VeloPalette.secondaryText)
                    .padding(.horizontal, 4)

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 88), spacing: 8)],
                    spacing: 8
                ) {
                    ForEach(Di2ChainringConfig.double2xPresets) { preset in
                        let isSelected = doubleSmallTeeth == preset.smallTeeth && doubleLargeTeeth == preset.largeTeeth
                        Button {
                            HapticFeedback.selection()
                            doubleSmallTeeth = preset.smallTeeth
                            doubleLargeTeeth = preset.largeTeeth
                            commitCurrentSelection(for: .double2x)
                        } label: {
                            Text(preset.displayLabel)
                                .font(.system(size: 14, weight: isSelected ? .bold : .medium))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? VeloPalette.cyclingOrange : VeloPalette.primaryText)
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                                .veloCardChrome(cornerRadius: 12)
                                .overlay {
                                    if isSelected {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(VeloPalette.cyclingOrange, lineWidth: 1.2)
                                    }
                                }
                        }
                        .buttonStyle(.veloTactilePress(scale: 0.97, opacity: 0.92))
                    }
                }
            }
        }
    }

    private func commitCurrentSelection(for targetMode: Mode) {
        switch targetMode {
        case .single1x:
            settingsStore.settings.di2DrivetrainConfig.chainring = .single1x(
                teeth: Di2ChainringConfig.clampedSingleTeeth(singleTeeth)
            )
        case .double2x:
            let clamped = Di2ChainringConfig.clampedDoubleTeeth(small: doubleSmallTeeth, large: doubleLargeTeeth)
            settingsStore.settings.di2DrivetrainConfig.chainring = .double2x(
                smallTeeth: clamped.small,
                largeTeeth: clamped.large
            )
        }
    }
}

// MARK: - 飞轮规格编辑弹窗（支持常用 11/12/13 速预设 + 自定义 8~13 速齿数序列）

private struct DrivetrainCassetteEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(RideSettingsStore.self) private var settingsStore

    @State private var customCogsInput = ""

    private var currentConfig: Di2DrivetrainConfig {
        settingsStore.settings.di2DrivetrainConfig
    }

    private var parsedCustomCogs: [Int]? {
        Di2DrivetrainConfig.parseCustomCassetteText(customCogsInput)
    }

    private var isCustomDirty: Bool {
        guard let parsed = parsedCustomCogs else { return false }
        return parsed != currentConfig.effectiveCassetteCogs
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("飞轮规格")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(VeloPalette.primaryText)
                Spacer()
                Button("完成") {
                    HapticFeedback.light()
                    dismiss()
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(VeloPalette.cyclingOrange)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // 1. 常用飞轮预设
                    VStack(alignment: .leading, spacing: 8) {
                        Text("常用飞轮预设")
                            .font(.system(size: 13, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(VeloPalette.secondaryText)
                            .padding(.horizontal, 4)

                        VStack(spacing: 0) {
                            ForEach(Array(Di2DrivetrainConfig.cassetteQuickOptions.enumerated()), id: \.element.id) { index, option in
                                if index > 0 {
                                    HairlineDivider(axis: .horizontal)
                                        .padding(.leading, 16)
                                }
                                let isSelected = currentConfig.effectiveCassetteCogs == option.effectiveCogs
                                Button {
                                    HapticFeedback.selection()
                                    applyQuickOption(option)
                                } label: {
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(option.title)
                                                .font(.system(size: 16, weight: .medium))
                                                .monospacedDigit()
                                                .foregroundStyle(VeloPalette.primaryText)
                                            Text(option.subtitle)
                                                .font(.system(size: 12, weight: .regular))
                                                .foregroundStyle(VeloPalette.secondaryText)
                                        }
                                        Spacer(minLength: 8)
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 14, weight: .bold))
                                                .foregroundStyle(VeloPalette.cyclingOrange)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.veloTactilePress(scale: 0.99, opacity: 0.9))
                            }
                        }
                        .veloCardChrome(cornerRadius: 20)
                    }

                    // 2. 自定义 8~13 速齿数序列
                    VStack(alignment: .leading, spacing: 8) {
                        Text("自定义齿数")
                            .font(.system(size: 13, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(VeloPalette.secondaryText)
                            .padding(.horizontal, 4)

                        VStack(alignment: .leading, spacing: 0) {
                            TextField(
                                "34, 30, 27, 24, 21, 19, 17, 15, 14, 13, 12, 11",
                                text: $customCogsInput,
                                axis: .vertical
                            )
                            .font(.system(size: 14, weight: .medium, design: .monospaced))
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)

                            HairlineDivider(axis: .horizontal)
                                .padding(.leading, 16)

                            HStack(spacing: 12) {
                                if let parsed = parsedCustomCogs,
                                   let maxCog = parsed.first,
                                   let minCog = parsed.last {
                                    Text("\(parsed.count) 速 · \(minCog)-\(maxCog)T")
                                        .font(.system(size: 13, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(VeloPalette.secondaryText)
                                } else {
                                    Text("需 8–13 个不重复齿数，范围 9–60T")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(VeloPalette.statusAmber)
                                }

                                Spacer(minLength: 8)

                                Button("应用序列") {
                                    guard let parsed = parsedCustomCogs else { return }
                                    HapticFeedback.medium()
                                    applyCustomCogs(parsed)
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(
                                    (parsedCustomCogs != nil && isCustomDirty)
                                        ? VeloPalette.cyclingOrange
                                        : VeloPalette.secondaryText.opacity(0.45)
                                )
                                .disabled(parsedCustomCogs == nil || !isCustomDirty)
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 48)
                        }
                        .veloCardChrome(cornerRadius: 20)
                    }
                }
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .background(VeloPalette.canvas.ignoresSafeArea())
        .onAppear {
            syncInputFromConfig()
        }
    }

    private func syncInputFromConfig() {
        customCogsInput = currentConfig.effectiveCassetteCogs.map(String.init).joined(separator: ", ")
    }

    private func applyQuickOption(_ option: Di2DrivetrainConfig.CassetteQuickOption) {
        var updated = settingsStore.settings.di2DrivetrainConfig
        if let preset = option.preset {
            updated.cassettePreset = preset
            updated.customCassetteCogs = nil
        } else if let custom = option.customCogs {
            updated.customCassetteCogs = Di2DrivetrainConfig.sanitizeCustomCassetteCogs(custom)
        }
        settingsStore.settings.di2DrivetrainConfig = updated
        customCogsInput = updated.effectiveCassetteCogs.map(String.init).joined(separator: ", ")
    }

    private func applyCustomCogs(_ cogs: [Int]) {
        var updated = settingsStore.settings.di2DrivetrainConfig
        if let matchingPreset = Di2CassettePreset.allCases.first(where: { $0.cogTeeth == cogs }) {
            updated.cassettePreset = matchingPreset
            updated.customCassetteCogs = nil
        } else {
            updated.customCassetteCogs = cogs
        }
        settingsStore.settings.di2DrivetrainConfig = updated
        customCogsInput = updated.effectiveCassetteCogs.map(String.init).joined(separator: ", ")
    }
}

// MARK: - 心率基准设置卡片（唯一收口于「身体与车辆」）

struct HeartRateBaselineSectionCard: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore
    let healthKitService: HealthKitWorkoutService

    @State private var isResettingHeartRateCalibration = false

    private enum HeartRateLimits {
        static let maxRange: ClosedRange<Int> = PhysiologyBounds.validMaxHeartRateRange
        static let restingRange: ClosedRange<Int> = PhysiologyBounds.validRestingHeartRateRange
    }

    private var hasManualHeartRateLock: Bool {
        settingsStore.settings.isMaxHeartRateLockedManually
            || settingsStore.settings.isRestingHeartRateLockedManually
    }

    var body: some View {
        VStack(spacing: 0) {
            heartRateStepperRow(
                title: "最大心率",
                isManual: settingsStore.settings.isMaxHeartRateLockedManually,
                value: settingsStore.settings.maxHeartRate,
                range: HeartRateLimits.maxRange,
                binding: maxHeartRateBinding
            )

            HairlineDivider(axis: .horizontal).padding(.leading, 16)

            heartRateStepperRow(
                title: "静息心率",
                isManual: settingsStore.settings.isRestingHeartRateLockedManually,
                value: settingsStore.settings.restingHeartRate,
                range: HeartRateLimits.restingRange,
                binding: restingHeartRateBinding
            )

            if hasManualHeartRateLock {
                HairlineDivider(axis: .horizontal).padding(.leading, 16)

                Button(action: restoreAutomaticHeartRateCalibration) {
                    HStack {
                        Text("恢复自动校准")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(VeloPalette.cyclingOrange)
                        Spacer()
                        if isResettingHeartRateCalibration {
                            ProgressView().tint(VeloPalette.cyclingOrange)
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
    }

    private func heartRateStepperRow(
        title: String,
        isManual: Bool,
        value: Int,
        range: ClosedRange<Int>,
        binding: Binding<Int>
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(VeloPalette.primaryText)
                Text(isManual ? "手动锁定" : "自动校准")
                    .font(.system(size: 12, weight: .medium))
                    .tracking(0.4)
                    .foregroundStyle(isManual ? VeloPalette.cyclingOrange : VeloPalette.secondaryText)
            }
            Spacer(minLength: 8)
            VeloMetricValueText(
                value: "\(value)",
                unit: "bpm",
                valueFontSize: 20,
                valueWeight: .bold,
                unitFontSize: 12,
                unitWeight: .medium,
                unitSpacing: 2
            )
            Stepper("", value: binding, in: range, step: 1).labelsHidden()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var maxHeartRateBinding: Binding<Int> {
        Binding(
            get: { min(max(settingsStore.settings.maxHeartRate, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound) },
            set: { newValue in
                let clamped = min(max(newValue, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound)
                var updated = settingsStore.settings
                updated.maxHeartRate = clamped
                updated.isMaxHeartRateLockedManually = true
                if updated.restingHeartRate > clamped - PhysiologyBounds.minHeartRateReserveSpread {
                    updated.restingHeartRate = max(
                        HeartRateLimits.restingRange.lowerBound,
                        clamped - PhysiologyBounds.minHeartRateReserveSpread
                    )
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
                updated.restingHeartRate = min(
                    clamped,
                    max(HeartRateLimits.restingRange.lowerBound, updated.maxHeartRate - PhysiologyBounds.minHeartRateReserveSpread)
                )
                updated.isRestingHeartRateLockedManually = true
                settingsStore.settings = updated
            }
        )
    }

    private func restoreAutomaticHeartRateCalibration() {
        guard !isResettingHeartRateCalibration else { return }
        HapticFeedback.light()
        isResettingHeartRateCalibration = true
        let service = healthKitService
        Task { @MainActor in
            let profile = await service.fetchBodyProfile()
            settingsStore.resetHeartRateCalibrationToAutomatic(bodyProfile: profile)
            _ = await settingsStore.runHistoricalHeartRateCalibrationIfNeeded(modelContext: modelContext, force: true)
            isResettingHeartRateCalibration = false
        }
    }
}

#Preview {
    SettingsView()
        .environment(CyclingSessionManager())
        .environment(RideSettingsStore())
        .modelContainer(for: RideRecord.self, inMemory: true)
}

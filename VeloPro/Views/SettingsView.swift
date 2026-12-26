//
//  SettingsView.swift
//  VeloPro
//
//  原生 Apple 分组列表设置页（骑行 / 设备与档案 / 数据）。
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
        healthKitImportService: HealthKitRideImportService = .shared,
        isRideSessionActive: Bool = false
    ) async throws -> SwitchResult {
        guard !isRideSessionActive else {
            throw SwitchError.activeRideInProgress
        }

        let previousUserID = identityStore.currentUserID()
        guard let normalizedTarget = RideUserIdentityStore.normalizedValidUserID(from: targetUserID) else {
            throw RideSyncError.invalidResponse
        }

        // 0. 第一时间取消并排空在途 HealthKit 导入、云端同步、单条上传/删除任务、轨迹拉取与后台 AI 预热，避免旧账号异步回调回写污染新账号
        await healthKitImportService.cancelAndDrainActiveImport()
        await syncService.cancelAndDrainActiveSync()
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
    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(CyclingSessionManager.self) private var sessionManager

    private let syncService: any RideSyncServiceProtocol
    private let healthKitService: HealthKitWorkoutService
    private let identityStore: any RideUserIdentityStoreProtocol
    private let voiceService: any VoiceAnnouncementServiceProtocol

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
    @State private var isSwitchUserIDConfirmAlertPresented = false
    @State private var switchUserIDInput = ""
    @State private var pendingSwitchUserID = ""
    @FocusState private var isBackupCodeFocused: Bool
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
            List {
                Section("骑行") {
                    screenLockRow
                    audioCueRow
                    autoPauseRow
                }

                Section("设备与档案") {
                    externalDevicesRow
                    bodyAndBikeRow
                }

                Section {
                    cloudSyncRow
                } header: {
                    Text("数据")
                } footer: {
                    Text(Self.formattedAppVersion())
                        .font(VeloTypography.caption(size: 12.5, weight: .regular))
                        .foregroundStyle(VeloPalette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 16)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(VeloPalette.canvasBackground.ignoresSafeArea())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(VeloPalette.primaryText)
                    }
                    .accessibilityLabel("关闭设置")
                }
            }
            .task {
                refreshPendingUploadCount()
                await refreshHealthKitStatusAndProfile()
            }
            .sheet(isPresented: $isAudioCueSheetPresented) {
                audioCueActionSheet
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(VeloPalette.canvasBackground)
            }
            .sheet(isPresented: $isCloudSyncSheetPresented) {
                cloudSyncActionSheet
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(VeloPalette.canvasBackground)
            }
        }
        .presentationBackground(VeloPalette.canvasBackground)
    }

    // MARK: - 1. 骑行分组

    private var screenLockRow: some View {
        Toggle(
            isOn: Binding(
                get: { settingsStore.settings.isScreenLockEnabled },
                set: { newValue in
                    guard newValue != settingsStore.settings.isScreenLockEnabled else { return }
                    triggerLightHaptic()
                    settingsStore.settings.isScreenLockEnabled = newValue
                }
            )
        ) {
            settingsRowLabel(title: "屏幕锁定", systemImage: "lock")
        }
        .listRowBackground(VeloPalette.cardSurface)
    }

    private var audioCueStatusText: String {
        settingsStore.settings.audioCueStatusText
    }

    private var audioCueRow: some View {
        Button {
            triggerLightHaptic()
            isAudioCueSheetPresented = true
        } label: {
            HStack(spacing: 12) {
                settingsRowLabel(title: "声音提示", systemImage: "speaker.wave.2")
                Spacer(minLength: 8)
                Text(audioCueStatusText)
                    .font(.subheadline)
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(VeloPalette.cardSurface)
    }

    private var autoPauseRow: some View {
        Toggle(
            isOn: Binding(
                get: { settingsStore.settings.isAutoPauseEnabled },
                set: { newValue in
                    guard newValue != settingsStore.settings.isAutoPauseEnabled else { return }
                    triggerLightHaptic()
                    settingsStore.settings.isAutoPauseEnabled = newValue
                }
            )
        ) {
            settingsRowLabel(title: "自动暂停", systemImage: "pause.circle")
        }
        .listRowBackground(VeloPalette.cardSurface)
    }

    // MARK: - 2. 设备与档案分组

    private var externalDevicesRow: some View {
        NavigationLink {
            ExternalDevicesSettingsView(healthKitService: healthKitService)
        } label: {
            settingsRowLabel(title: "外接设备", systemImage: "sensor.tag.radiowaves.forward")
        }
        .listRowBackground(VeloPalette.cardSurface)
    }

    private var bodyAndBikeRow: some View {
        NavigationLink {
            BodyAndBikeSettingsView(healthKitService: healthKitService)
        } label: {
            settingsRowLabel(title: "身体与车辆", systemImage: "bicycle")
        }
        .listRowBackground(VeloPalette.cardSurface)
    }

    // MARK: - 3. 数据分组

    private var cloudSyncStatus: (text: String, highlighted: Bool, isError: Bool) {
        if !settingsStore.settings.hasConfiguredServer {
            return ("未启用", false, false)
        }
        if isSyncingNow {
            return ("同步中", true, false)
        }
        if let syncTransientStatus {
            return (syncTransientStatus, syncTransientIsHighlighted, !syncTransientIsHighlighted)
        }
        if pendingUploadCount > 0 {
            return ("待同步 \(pendingUploadCount) 条", true, false)
        }
        return ("已同步", false, false)
    }

    private var cloudSyncRow: some View {
        let status = cloudSyncStatus
        return Button {
            triggerLightHaptic()
            refreshPendingUploadCount()
            cloudSyncSheetStatusMessage = nil
            cloudSyncSheetStatusTone = nil
            hasCopiedSyncUserID = false
            currentSyncUserID = identityStore.currentUserID()
            isCloudSyncSheetPresented = true
        } label: {
            HStack(spacing: 12) {
                if isSyncingNow || isReimportingHealthKit {
                    HStack(spacing: 12) {
                        ProgressView()
                            .frame(width: 24)
                        Text("云端同步")
                            .font(.body)
                            .foregroundStyle(VeloPalette.primaryText)
                    }
                } else {
                    settingsRowLabel(title: "云端同步", systemImage: "icloud")
                }
                Spacer(minLength: 8)
                Text(status.text)
                    .font(VeloTypography.body(size: 14, weight: .regular))
                    .foregroundStyle(status.isError ? VeloPalette.destructiveRed : VeloPalette.secondaryText)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(VeloPalette.cardSurface)
    }

    private func settingsRowLabel(title: String, systemImage: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(VeloPalette.primaryText)
                .frame(width: 24, alignment: .center)

            Text(title)
                .font(.body)
                .foregroundStyle(VeloPalette.primaryText)
        }
    }

    // MARK: - 声音提示弹窗

    private var audioCueActionSheet: some View {
        let hasPairedDi2 = settingsStore.settings.pairedDi2Device != nil
        let showsVoiceSpeakerStyle = settingsStore.settings.audioCueMode == .voice || hasPairedDi2

        return NavigationStack {
            List {
                Section {
                    VeloSegmentedPickerRow(
                        title: "提示模式",
                        options: AudioCueMode.allCases,
                        pickerMaxWidth: 196,
                        selection: Binding(
                            get: { settingsStore.settings.audioCueMode },
                            set: { newMode in
                                guard newMode != settingsStore.settings.audioCueMode else { return }
                                HapticFeedback.selection()
                                settingsStore.settings.audioCueMode = newMode
                                sessionManager.syncPreferences(settingsStore.settings)
                            }
                        ),
                        optionTitle: \.displayName
                    )
                    .listRowBackground(VeloPalette.cardSurface)

                    if showsVoiceSpeakerStyle {
                        VeloSegmentedPickerRow(
                            title: "播报人声",
                            options: VoiceCueSpeakerStyle.allCases,
                            pickerMaxWidth: 164,
                            selection: Binding(
                                get: { settingsStore.settings.voiceCueSpeakerStyle },
                                set: { newStyle in
                                    guard newStyle != settingsStore.settings.voiceCueSpeakerStyle else { return }
                                    selectVoiceSpeakerStyle(newStyle)
                                }
                            ),
                            optionTitle: \.displayName
                        )
                        .listRowBackground(VeloPalette.cardSurface)
                    }

                    if hasPairedDi2 {
                        VeloSegmentedPickerRow(
                            title: "播报速度",
                            options: Di2SpeedAnnouncementMode.allCases,
                            pickerMaxWidth: 184,
                            selection: Binding(
                                get: { settingsStore.settings.di2SpeedAnnouncementMode },
                                set: { newMode in
                                    guard newMode != settingsStore.settings.di2SpeedAnnouncementMode else { return }
                                    HapticFeedback.selection()
                                    settingsStore.settings.di2SpeedAnnouncementMode = newMode
                                    sessionManager.syncPreferences(settingsStore.settings)
                                }
                            ),
                            optionTitle: \.displayName
                        )
                        .listRowBackground(VeloPalette.cardSurface)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(VeloPalette.canvasBackground.ignoresSafeArea())
            .navigationTitle("声音提示")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        isAudioCueSheetPresented = false
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(VeloPalette.athleticBlue)
                }
            }
        }
    }

    private func selectVoiceSpeakerStyle(_ newStyle: VoiceCueSpeakerStyle) {
        HapticFeedback.selection()
        settingsStore.settings.voiceCueSpeakerStyle = newStyle
        let activeSettings = settingsStore.settings
        sessionManager.syncPreferences(activeSettings)
        let service = voiceService

        voicePreviewTask?.cancel()
        if activeSettings.audioCueMode != .off {
            voicePreviewTask = Task {
                await service.previewSpeakerStyle(newStyle, serverSettings: activeSettings)
            }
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

    // MARK: - 云端同步二级操作面板

    private enum CloudSyncSheetStatusTone {
        case highlighted
        case secondary
        case error
    }

    private var activeCloudSyncSheetStatusColor: Color {
        if let tone = cloudSyncSheetStatusTone, cloudSyncSheetStatusMessage != nil {
            switch tone {
            case .highlighted:
                return VeloPalette.primaryText
            case .secondary:
                return VeloPalette.secondaryText
            case .error:
                return VeloPalette.destructiveRed
            }
        }
        return cloudSyncStatus.isError ? VeloPalette.destructiveRed : VeloPalette.secondaryText
    }

    private var cloudSyncActionSheet: some View {
        let hasServer = settingsStore.settings.hasConfiguredServer
        let activeStatusText = cloudSyncSheetStatusMessage ?? cloudSyncStatus.text
        let isBusy = isSyncingNow || isReimportingHealthKit || isClearingRemoteData
        let isRideActive = sessionManager.liveState.state.isActiveSession
        let displayUserID = currentSyncUserID.isEmpty ? identityStore.currentUserID() : currentSyncUserID

        return NavigationStack {
            List {
                if hasServer {
                    Section {
                        HStack {
                            Text("同步状态")
                                .font(.body)
                                .foregroundStyle(VeloPalette.primaryText)
                            Spacer()
                            Text(activeStatusText)
                                .font(VeloTypography.body(size: 14, weight: .medium))
                                .foregroundStyle(activeCloudSyncSheetStatusColor)
                        }
                        .listRowBackground(VeloPalette.cardSurface)

                        Button(action: performTwoWayCloudSync) {
                            HStack(spacing: 12) {
                                Text(isSyncingNow ? "同步中" : "立即同步")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(
                                        isBusy
                                            ? VeloPalette.athleticBlue.opacity(0.45)
                                            : VeloPalette.athleticBlue
                                    )
                                Spacer()
                                if isSyncingNow {
                                    ProgressView()
                                        .tint(VeloPalette.athleticBlue)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                        .listRowBackground(VeloPalette.cardSurface)
                    }
                }

                Section {
                    Button(action: reimportHealthKitRides) {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 16, weight: .regular))
                                .foregroundStyle(VeloPalette.primaryText)
                                .frame(width: 24)
                            Text("重新导入健康记录")
                                .font(.body)
                                .foregroundStyle(VeloPalette.primaryText)
                            Spacer()
                            if isReimportingHealthKit {
                                ProgressView()
                            } else if !hasServer, let statusMessage = cloudSyncSheetStatusMessage {
                                Text(statusMessage)
                                    .font(VeloTypography.body(size: 14, weight: .medium))
                                    .foregroundStyle(activeCloudSyncSheetStatusColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .listRowBackground(VeloPalette.cardSurface)

                    if hasServer {
                        NavigationLink {
                            backupCodeDetailView(
                                displayUserID: displayUserID,
                                isBusy: isBusy,
                                isRideActive: isRideActive
                            )
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "key")
                                    .font(.system(size: 16, weight: .regular))
                                    .foregroundStyle(VeloPalette.primaryText)
                                    .frame(width: 24)
                                Text("换机备份码")
                                    .font(.body)
                                    .foregroundStyle(VeloPalette.primaryText)
                            }
                        }
                        .listRowBackground(VeloPalette.cardSurface)
                    }
                } footer: {
                    if !hasServer {
                        Text("当前为本地模式，骑行记录仅保存在本机。")
                            .font(.footnote)
                            .foregroundStyle(VeloPalette.secondaryText)
                    }
                }

                if hasServer {
                    Section {
                        Button(role: .destructive) {
                            triggerLightHaptic()
                            isClearRemoteDataAlertPresented = true
                        } label: {
                            HStack {
                                Spacer()
                                if isClearingRemoteData {
                                    ProgressView()
                                        .tint(VeloPalette.destructiveRed)
                                } else {
                                    Text("清空云端数据")
                                        .font(.body)
                                        .foregroundStyle(VeloPalette.destructiveRed)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .disabled(isBusy)
                        .listRowBackground(VeloPalette.cardSurface)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(VeloPalette.canvasBackground.ignoresSafeArea())
            .navigationTitle(hasServer ? "云端同步" : "数据导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        isCloudSyncSheetPresented = false
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(VeloPalette.athleticBlue)
                }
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
    }

    private func backupCodeDetailView(
        displayUserID: String,
        isBusy: Bool,
        isRideActive: Bool
    ) -> some View {
        let canSubmitSwitch = !isBusy
            && !isRideActive
            && !switchUserIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return List {
            Section {
                HStack(spacing: 10) {
                    Text(displayUserID)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(VeloPalette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button {
                        copySyncUserID(displayUserID)
                    } label: {
                        if hasCopiedSyncUserID {
                            Text("已复制")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(VeloPalette.statusGreen)
                        } else {
                            Text("复制")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(VeloPalette.athleticBlue)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制换机备份码 \(displayUserID)")
                }
                .listRowBackground(VeloPalette.cardSurface)
            } header: {
                Text("当前备份码")
            } footer: {
                Text("更换设备时输入此备份码即可拉取云端骑行记录。")
                    .font(.footnote)
                    .foregroundStyle(VeloPalette.secondaryText)
            }

            Section {
                HStack(spacing: 8) {
                    TextField("输入 u_ 开头的换机备份码", text: $switchUserIDInput)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(VeloPalette.primaryText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isBackupCodeFocused)
                        .disabled(isBusy || isRideActive)
                        .submitLabel(.done)
                        .onSubmit {
                            if canSubmitSwitch {
                                prepareImportedSyncUserIDSwitch()
                            }
                        }

                    if !switchUserIDInput.isEmpty && !isBusy {
                        Button {
                            switchUserIDInput = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(VeloPalette.secondaryText)
                                .frame(minWidth: 32, minHeight: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空备份码输入")
                    }
                }
                .listRowBackground(VeloPalette.cardSurface)

                Button {
                    triggerLightHaptic()
                    isBackupCodeFocused = false
                    prepareImportedSyncUserIDSwitch()
                } label: {
                    HStack(spacing: 12) {
                        Text(isSyncingNow ? "切换中" : "切换备份码")
                            .font(.body.weight(.medium))
                            .foregroundStyle(
                                canSubmitSwitch
                                    ? VeloPalette.athleticBlue
                                    : VeloPalette.secondaryText.opacity(0.45)
                            )
                        Spacer()
                        if isSyncingNow {
                            ProgressView()
                                .tint(VeloPalette.athleticBlue)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmitSwitch)
                .listRowBackground(VeloPalette.cardSurface)
            } header: {
                Text("切换备份码")
            } footer: {
                if let statusMessage = cloudSyncSheetStatusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(activeCloudSyncSheetStatusColor)
                } else if isRideActive {
                    Text("骑行中无法切换备份码。")
                        .font(.footnote)
                        .foregroundStyle(VeloPalette.secondaryText)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(VeloPalette.canvasBackground.ignoresSafeArea())
        .navigationTitle("换机备份码")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            switchUserIDInput = ""
            cloudSyncSheetStatusMessage = nil
            cloudSyncSheetStatusTone = nil
        }
        .alert("确认切换备份码", isPresented: $isSwitchUserIDConfirmAlertPresented) {
            Button("取消", role: .cancel) {
                pendingSwitchUserID = ""
            }
            Button("清除并切换", role: .destructive) {
                applyImportedSyncUserID()
            }
        } message: {
            Text("切换至 \(pendingSwitchUserID) 并覆盖本地记录")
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
            do {
                let summary = try await service.syncAll(
                    modelContext: modelContext,
                    settings: currentSettings,
                    forceFullSync: true,
                    onRemoteProfileMerged: { merged in
                        settingsStore.applySynchronizedProfile(merged)
                    }
                )

                // 云端全量对账后再执行 Apple 健康导入，确保云端已删/忽略墓碑先生效
                let postSyncSettings = settingsStore.settings
                _ = await HealthKitRideImportService.shared.importNewRidesIfAuthorized(
                    modelContext: modelContext,
                    settings: postSyncSettings,
                    ignoreCooldown: true,
                    triggerBackgroundSync: true,
                    onSettingsCalibrated: { updated in
                        settingsStore.settings = updated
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
            HealthKitImportStateStore.shared.clearRepairAttemptFingerprints()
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
                syncTransientStatus = "已导入 \(importedCount) 条"
                cloudSyncSheetStatusTone = .highlighted
                cloudSyncSheetStatusMessage = "已导入 \(importedCount) 条"
            } else if currentSettings.hasConfiguredServer {
                cloudSyncSheetStatusTone = .highlighted
                cloudSyncSheetStatusMessage = pendingUploadCount > 0 ? "待同步 \(pendingUploadCount) 条" : "已同步"
            } else {
                cloudSyncSheetStatusTone = .secondary
                cloudSyncSheetStatusMessage = "无新增记录"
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
            cloudSyncSheetStatusMessage = "骑行中无法切换备份码"
            return
        }
        let previousUserID = identityStore.currentUserID()
        guard let normalized = RideUserIdentityStore.normalizedValidUserID(from: switchUserIDInput) else {
            syncTransientIsHighlighted = false
            cloudSyncSheetStatusTone = .error
            cloudSyncSheetStatusMessage = "备份码格式无效"
            return
        }
        if normalized == previousUserID {
            Task {
                await RideAnalysisService.shared.cleanupLegacyFlatCache()
            }
            cloudSyncSheetStatusTone = .secondary
            cloudSyncSheetStatusMessage = "当前已使用该备份码"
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
            cloudSyncSheetStatusMessage = "骑行中无法切换备份码"
            return
        }
        let targetUserID = pendingSwitchUserID.isEmpty ? switchUserIDInput : pendingSwitchUserID
        pendingSwitchUserID = ""
        guard let normalizedTarget = RideUserIdentityStore.normalizedValidUserID(from: targetUserID) else {
            syncTransientIsHighlighted = false
            cloudSyncSheetStatusTone = .error
            cloudSyncSheetStatusMessage = "备份码格式无效"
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
                switchUserIDInput = ""
                syncTransientIsHighlighted = true
                syncTransientStatus = result.didSyncRemotely ? "已切换并同步" : "已切换备份码"
                cloudSyncSheetStatusTone = .highlighted
                cloudSyncSheetStatusMessage = result.didSyncRemotely ? "已切换并同步" : "已切换备份码"
            } catch RideAccountSwitchCoordinator.SwitchError.activeRideInProgress {
                syncTransientIsHighlighted = false
                cloudSyncSheetStatusTone = .error
                cloudSyncSheetStatusMessage = "骑行中无法切换备份码"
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

// MARK: - 轻量二级页面：身体与车辆（车辆与身体 / 条件传动规格 / 心率基准 / 心率区间）

private struct BodyAndBikeSettingsView: View {
    private enum WheelMetricEditor: String, Identifiable {
        case riderWeight
        case bikeWeight
        case maxHeartRate
        case restingHeartRate

        var id: String { rawValue }
    }

    @Environment(\.modelContext) private var modelContext
    @Environment(RideSettingsStore.self) private var settingsStore
    let healthKitService: HealthKitWorkoutService

    @State private var activeWheelEditor: WheelMetricEditor?
    @State private var isChainringSheetPresented = false
    @State private var isCassetteSheetPresented = false
    @State private var isResettingHeartRateCalibration = false

    private enum WeightLimits {
        static let riderRange: ClosedRange<Double> = PhysiologyBounds.validRiderWeightKgRange
        static let bikeRange: ClosedRange<Double> = PhysiologyBounds.validBikeWeightKgRange
        static let step: Double = 0.5
    }

    private enum HeartRateLimits {
        static let maxRange: ClosedRange<Int> = PhysiologyBounds.validMaxHeartRateRange
        static let restingRange: ClosedRange<Int> = PhysiologyBounds.validRestingHeartRateRange
    }

    private var drivetrainConfig: Di2DrivetrainConfig {
        settingsStore.settings.di2DrivetrainConfig
    }

    private var chainringSummaryText: String {
        drivetrainConfig.chainring.isSingle1x
            ? "单盘 \(drivetrainConfig.chainring.displayLabel)"
            : "双盘 \(drivetrainConfig.chainring.displayLabel)"
    }

    private var hasManualHeartRateLock: Bool {
        settingsStore.settings.isMaxHeartRateLockedManually
            || settingsStore.settings.isRestingHeartRateLockedManually
    }

    private var bikeTypeBinding: Binding<BikeType> {
        Binding(
            get: { settingsStore.settings.bikeType },
            set: { newType in
                guard newType != settingsStore.settings.bikeType else { return }
                HapticFeedback.selection()
                settingsStore.settings.applyBikeTypeDefaults(newType)
            }
        )
    }

    var body: some View {
        List {
            Section("车辆与身体") {
                Picker(selection: bikeTypeBinding) {
                    ForEach(BikeType.allCases) { bikeType in
                        Text(bikeType.displayName).tag(bikeType)
                    }
                } label: {
                    Text("车型")
                        .font(.body)
                        .foregroundStyle(VeloPalette.primaryText)
                }
                .pickerStyle(.menu)
                .tint(VeloPalette.athleticBlue)
                .listRowBackground(VeloPalette.cardSurface)

                metricPickerRow(
                    title: "体重",
                    valueText: formatWeight(settingsStore.settings.riderWeightKg),
                    unit: "kg"
                ) {
                    activeWheelEditor = .riderWeight
                }
                .listRowBackground(VeloPalette.cardSurface)

                metricPickerRow(
                    title: "车重",
                    valueText: formatWeight(settingsStore.settings.bikeWeightKg),
                    unit: "kg"
                ) {
                    activeWheelEditor = .bikeWeight
                }
                .listRowBackground(VeloPalette.cardSurface)
            }

            if settingsStore.settings.pairedDi2Device != nil {
                Section("传动规格") {
                    drivetrainNavigationRow(title: "牙盘", summary: chainringSummaryText) {
                        isChainringSheetPresented = true
                    }
                    .listRowBackground(VeloPalette.cardSurface)

                    drivetrainNavigationRow(title: "飞轮", summary: drivetrainConfig.cassetteDisplayLabel) {
                        isCassetteSheetPresented = true
                    }
                    .listRowBackground(VeloPalette.cardSurface)
                }
            }

            Section("心率基准") {
                metricPickerRow(
                    title: "最大心率",
                    subtitle: settingsStore.settings.isMaxHeartRateLockedManually ? "手动锁定" : "自动校准",
                    subtitleHighlighted: settingsStore.settings.isMaxHeartRateLockedManually,
                    valueText: "\(settingsStore.settings.maxHeartRate)",
                    unit: "bpm"
                ) {
                    activeWheelEditor = .maxHeartRate
                }
                .listRowBackground(VeloPalette.cardSurface)

                metricPickerRow(
                    title: "静息心率",
                    subtitle: settingsStore.settings.isRestingHeartRateLockedManually ? "手动锁定" : "自动校准",
                    subtitleHighlighted: settingsStore.settings.isRestingHeartRateLockedManually,
                    valueText: "\(settingsStore.settings.restingHeartRate)",
                    unit: "bpm"
                ) {
                    activeWheelEditor = .restingHeartRate
                }
                .listRowBackground(VeloPalette.cardSurface)

                if hasManualHeartRateLock {
                    Button(action: restoreAutomaticHeartRateCalibration) {
                        HStack {
                            Text("恢复自动校准")
                                .font(.body.weight(.medium))
                                .foregroundStyle(VeloPalette.athleticBlue)
                            Spacer()
                            if isResettingHeartRateCalibration {
                                ProgressView()
                                    .tint(VeloPalette.athleticBlue)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isResettingHeartRateCalibration)
                    .listRowBackground(VeloPalette.cardSurface)
                }
            }

            Section("心率区间") {
                ForEach(HeartRateZone.allCases) { zone in
                    HStack(spacing: 12) {
                        Circle()
                            .fill(VeloPalette.heartRateZoneColor(zone))
                            .frame(width: 9, height: 9)
                        Text(zone.displayName)
                            .font(.body)
                            .foregroundStyle(VeloPalette.primaryText)
                        Spacer(minLength: 8)
                        Text(zone.bpmRangeText(for: settingsStore.settings))
                            .font(VeloTypography.body(size: 14, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(VeloPalette.cardSurface)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(VeloPalette.canvasBackground.ignoresSafeArea())
        .navigationTitle("身体与车辆")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let profile = await healthKitService.fetchBodyProfile()
            settingsStore.applyHealthKitBodyProfile(profile)
        }
        .sheet(item: $activeWheelEditor) { editor in
            wheelEditorSheet(for: editor)
                .presentationDetents([.height(376)])
                .presentationDragIndicator(.visible)
                .presentationBackground(VeloPalette.canvasBackground)
        }
        .sheet(isPresented: $isChainringSheetPresented) {
            DrivetrainChainringEditorSheet(
                initialChainring: settingsStore.settings.di2DrivetrainConfig.chainring
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            .presentationBackground(VeloPalette.canvasBackground)
        }
        .sheet(isPresented: $isCassetteSheetPresented) {
            DrivetrainCassetteEditorSheet()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(VeloPalette.canvasBackground)
        }
    }

    private func metricPickerRow(
        title: String,
        subtitle: String? = nil,
        subtitleHighlighted: Bool = false,
        valueText: String,
        unit: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            HapticFeedback.light()
            action()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(VeloPalette.primaryText)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(subtitleHighlighted ? VeloPalette.athleticBlue : VeloPalette.secondaryText)
                    }
                }

                Spacer(minLength: 8)

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(valueText)
                        .font(VeloTypography.body(size: 16, weight: .semibold))
                        .foregroundStyle(VeloPalette.athleticBlue)
                    Text(unit)
                        .font(VeloTypography.metricUnit(size: 13.5, weight: .medium))
                        .foregroundStyle(VeloPalette.secondaryText)
                }

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func wheelEditorSheet(for editor: WheelMetricEditor) -> some View {
        switch editor {
        case .riderWeight:
            let minTicks = Int((WeightLimits.riderRange.lowerBound / WeightLimits.step).rounded())
            let maxTicks = Int((WeightLimits.riderRange.upperBound / WeightLimits.step).rounded())
            let currentTicks = Int((clamp(settingsStore.settings.riderWeightKg, to: WeightLimits.riderRange) / WeightLimits.step).rounded())
            VeloNumericWheelPickerSheet(
                title: "体重",
                unit: "kg",
                initialIndex: currentTicks,
                range: minTicks...maxTicks,
                formatIndex: { formatWeight(Double($0) * WeightLimits.step) },
                onCommit: { selectedTicks in
                    let rounded = Double(selectedTicks) * WeightLimits.step
                    var updated = settingsStore.settings
                    updated.riderWeightKg = rounded
                    updated.hasCustomRiderWeight = true
                    settingsStore.settings = updated
                }
            )

        case .bikeWeight:
            let minTicks = Int((WeightLimits.bikeRange.lowerBound / WeightLimits.step).rounded())
            let maxTicks = Int((WeightLimits.bikeRange.upperBound / WeightLimits.step).rounded())
            let currentTicks = Int((clamp(settingsStore.settings.bikeWeightKg, to: WeightLimits.bikeRange) / WeightLimits.step).rounded())
            VeloNumericWheelPickerSheet(
                title: "车重",
                unit: "kg",
                initialIndex: currentTicks,
                range: minTicks...maxTicks,
                formatIndex: { formatWeight(Double($0) * WeightLimits.step) },
                onCommit: { selectedTicks in
                    settingsStore.settings.bikeWeightKg = Double(selectedTicks) * WeightLimits.step
                }
            )

        case .maxHeartRate:
            let current = min(max(settingsStore.settings.maxHeartRate, HeartRateLimits.maxRange.lowerBound), HeartRateLimits.maxRange.upperBound)
            VeloNumericWheelPickerSheet(
                title: "最大心率",
                unit: "bpm",
                initialIndex: current,
                range: HeartRateLimits.maxRange,
                formatIndex: { "\($0)" },
                onCommit: { clamped in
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

        case .restingHeartRate:
            let upper = min(
                HeartRateLimits.restingRange.upperBound,
                max(HeartRateLimits.restingRange.lowerBound, settingsStore.settings.maxHeartRate - PhysiologyBounds.minHeartRateReserveSpread)
            )
            let effectiveRange = HeartRateLimits.restingRange.lowerBound...upper
            let current = min(max(settingsStore.settings.restingHeartRate, effectiveRange.lowerBound), effectiveRange.upperBound)
            VeloNumericWheelPickerSheet(
                title: "静息心率",
                unit: "bpm",
                initialIndex: current,
                range: effectiveRange,
                formatIndex: { "\($0)" },
                onCommit: { clamped in
                    var updated = settingsStore.settings
                    updated.restingHeartRate = clamped
                    updated.isRestingHeartRateLockedManually = true
                    settingsStore.settings = updated
                }
            )
        }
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

    private func drivetrainNavigationRow(
        title: String,
        summary: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            HapticFeedback.light()
            action()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(VeloPalette.primaryText)
                Spacer(minLength: 8)
                Text(summary)
                    .font(VeloTypography.body(size: 14, weight: .regular))
                    .foregroundStyle(VeloPalette.secondaryText)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private func formatWeight(_ value: Double) -> String {
        String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

// MARK: - 原生滚轮数值选择器 Sheet（支持快速滑动直选 + 步进微调）

private struct VeloNumericWheelPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let unit: String
    let range: ClosedRange<Int>
    let formatIndex: (Int) -> String
    let onCommit: (Int) -> Void

    @State private var selectedIndex: Int

    init(
        title: String,
        unit: String,
        initialIndex: Int,
        range: ClosedRange<Int>,
        formatIndex: @escaping (Int) -> String,
        onCommit: @escaping (Int) -> Void
    ) {
        self.title = title
        self.unit = unit
        self.range = range
        self.formatIndex = formatIndex
        self.onCommit = onCommit
        self._selectedIndex = State(initialValue: min(max(initialIndex, range.lowerBound), range.upperBound))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                HStack(spacing: 24) {
                    stepButton(systemImage: "minus", disabled: selectedIndex <= range.lowerBound) {
                        selectedIndex = max(range.lowerBound, selectedIndex - 1)
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(formatIndex(selectedIndex))
                            .font(VeloTypography.heroMetric(size: 32))
                            .foregroundStyle(VeloPalette.primaryText)
                            .contentTransition(.numericText())
                        Text(unit)
                            .font(VeloTypography.metricUnit(size: 14, weight: .medium))
                            .foregroundStyle(VeloPalette.secondaryText)
                    }
                    .frame(minWidth: 112)

                    stepButton(systemImage: "plus", disabled: selectedIndex >= range.upperBound) {
                        selectedIndex = min(range.upperBound, selectedIndex + 1)
                    }
                }
                .padding(.top, 12)

                Picker(title, selection: $selectedIndex) {
                    ForEach(range, id: \.self) { index in
                        Text("\(formatIndex(index)) \(unit)")
                            .font(VeloTypography.body(size: 16, weight: .regular))
                            .tag(index)
                    }
                }
                .pickerStyle(.wheel)
                .labelsHidden()
                .frame(height: 180)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(VeloPalette.canvasBackground.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .foregroundStyle(VeloPalette.secondaryText)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        HapticFeedback.light()
                        onCommit(selectedIndex)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(VeloPalette.athleticBlue)
                }
            }
        }
    }

    private func stepButton(
        systemImage: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            HapticFeedback.selection()
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(disabled ? VeloPalette.secondaryText.opacity(0.35) : VeloPalette.athleticBlue)
                .frame(width: 36, height: 36)
                .background(VeloPalette.cardSurface, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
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
        NavigationStack {
            List {
                Section {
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
                    .listRowBackground(VeloPalette.cardSurface)

                    if mode == .single1x {
                        VeloStepperSettingRow(
                            title: "前盘齿数",
                            valueText: "\(singleTeeth)",
                            unit: "T",
                            valueFontSize: 20,
                            unitFontSize: 13,
                            value: Binding(
                                get: { singleTeeth },
                                set: { newValue in
                                    singleTeeth = Di2ChainringConfig.clampedSingleTeeth(newValue)
                                    commitCurrentSelection(for: .single1x)
                                }
                            ),
                            range: Di2ChainringConfig.single1xTeethRange,
                            step: 1
                        )
                        .listRowBackground(VeloPalette.cardSurface)
                    } else {
                        VeloStepperSettingRow(
                            title: "大盘齿数",
                            valueText: "\(doubleLargeTeeth)",
                            unit: "T",
                            valueFontSize: 20,
                            unitFontSize: 13,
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
                            range: (doubleSmallTeeth + 1)...Di2ChainringConfig.double2xTeethRange.upperBound,
                            step: 1
                        )
                        .listRowBackground(VeloPalette.cardSurface)

                        VeloStepperSettingRow(
                            title: "小盘齿数",
                            valueText: "\(doubleSmallTeeth)",
                            unit: "T",
                            valueFontSize: 20,
                            unitFontSize: 13,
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
                            range: Di2ChainringConfig.double2xTeethRange.lowerBound...(doubleLargeTeeth - 1),
                            step: 1
                        )
                        .listRowBackground(VeloPalette.cardSurface)
                    }
                }

                Section("常用预设") {
                    if mode == .single1x {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 68), spacing: 8)],
                            spacing: 8
                        ) {
                            ForEach(Di2ChainringConfig.single1xQuickPresets, id: \.self) { teeth in
                                let isSelected = singleTeeth == teeth
                                chainringPresetButton(title: "\(teeth)T", isSelected: isSelected) {
                                    singleTeeth = teeth
                                    commitCurrentSelection(for: .single1x)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(VeloPalette.cardSurface)
                    } else {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 88), spacing: 8)],
                            spacing: 8
                        ) {
                            ForEach(Di2ChainringConfig.double2xPresets) { preset in
                                let isSelected = doubleSmallTeeth == preset.smallTeeth && doubleLargeTeeth == preset.largeTeeth
                                chainringPresetButton(title: preset.displayLabel, isSelected: isSelected) {
                                    doubleSmallTeeth = preset.smallTeeth
                                    doubleLargeTeeth = preset.largeTeeth
                                    commitCurrentSelection(for: .double2x)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(VeloPalette.cardSurface)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(VeloPalette.canvasBackground.ignoresSafeArea())
            .navigationTitle("牙盘规格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        HapticFeedback.light()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(VeloPalette.athleticBlue)
                }
            }
        }
    }

    private func chainringPresetButton(
        title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            HapticFeedback.selection()
            action()
        } label: {
            Text(title)
                .font(VeloTypography.body(size: 14, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .white : VeloPalette.primaryText)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(
                    isSelected ? VeloPalette.athleticBlue : VeloPalette.secondarySurface,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        }
        .buttonStyle(.plain)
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
    @State private var showValidationErrorOnDone = false
    @FocusState private var isCustomCogsFocused: Bool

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
        NavigationStack {
            List {
                Section("常用飞轮预设") {
                    ForEach(Di2DrivetrainConfig.cassetteQuickOptions) { option in
                        let isSelected = currentConfig.effectiveCassetteCogs == option.effectiveCogs
                        Button {
                            HapticFeedback.selection()
                            isCustomCogsFocused = false
                            showValidationErrorOnDone = false
                            applyQuickOption(option)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.title)
                                        .font(VeloTypography.body(size: 16, weight: .regular))
                                        .foregroundStyle(VeloPalette.primaryText)
                                    Text(option.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(VeloPalette.secondaryText)
                                }
                                Spacer(minLength: 8)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(VeloPalette.athleticBlue)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(VeloPalette.cardSurface)
                    }
                }

                Section("自定义齿数") {
                    TextField(
                        "34, 30, 27, 24, 21, 19, 17, 15, 14, 13, 12, 11",
                        text: $customCogsInput,
                        axis: .vertical
                    )
                    .font(.system(.subheadline, design: .monospaced))
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($isCustomCogsFocused)
                    .onChange(of: customCogsInput) { _, newValue in
                        showValidationErrorOnDone = false
                        if newValue.contains("\n") || newValue.contains("\r") {
                            customCogsInput = newValue
                                .replacingOccurrences(of: "\r", with: "")
                                .replacingOccurrences(of: "\n", with: "")
                            isCustomCogsFocused = false
                        }
                    }
                    .listRowBackground(VeloPalette.cardSurface)

                    HStack(spacing: 12) {
                        if let parsed = parsedCustomCogs,
                           let maxCog = parsed.first,
                           let minCog = parsed.last {
                            Text("\(parsed.count) 速 · \(minCog)-\(maxCog)T")
                                .font(VeloTypography.body(size: 14, weight: .regular))
                                .foregroundStyle(VeloPalette.secondaryText)
                        } else {
                            Text("需 8–13 个不重复齿数，范围 9–60T")
                                .font(.footnote)
                                .foregroundStyle(
                                    showValidationErrorOnDone
                                        ? VeloPalette.destructiveRed
                                        : VeloPalette.statusAmber
                                )
                        }

                        Spacer(minLength: 8)

                        let canApply = parsedCustomCogs != nil && isCustomDirty
                        Button {
                            guard let parsed = parsedCustomCogs else { return }
                            HapticFeedback.medium()
                            isCustomCogsFocused = false
                            showValidationErrorOnDone = false
                            applyCustomCogs(parsed)
                        } label: {
                            Text("应用齿比")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(canApply ? .white : VeloPalette.secondaryText)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(
                                    canApply ? VeloPalette.athleticBlue : VeloPalette.secondarySurface,
                                    in: Capsule()
                                )
                        }
                        .disabled(!canApply)
                        .buttonStyle(.plain)
                    }
                    .listRowBackground(VeloPalette.cardSurface)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(VeloPalette.canvasBackground.ignoresSafeArea())
            .navigationTitle("飞轮规格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        isCustomCogsFocused = false
                        dismiss()
                    }
                    .foregroundStyle(VeloPalette.secondaryText)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        handleDoneTap()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(VeloPalette.athleticBlue)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        isCustomCogsFocused = false
                    }
                    .fontWeight(.semibold)
                    .tint(VeloPalette.athleticBlue)
                }
            }
            .onAppear {
                syncInputFromConfig()
            }
        }
    }

    private func handleDoneTap() {
        isCustomCogsFocused = false
        let normalizedCurrent = currentConfig.effectiveCassetteCogs.map(String.init).joined(separator: ", ")
        let trimmedInput = customCogsInput.trimmingCharacters(in: .whitespacesAndNewlines)

        if let parsed = parsedCustomCogs {
            if parsed != currentConfig.effectiveCassetteCogs {
                applyCustomCogs(parsed)
            }
            HapticFeedback.light()
            dismiss()
            return
        }

        if trimmedInput == normalizedCurrent {
            HapticFeedback.light()
            dismiss()
            return
        }

        showValidationErrorOnDone = true
        HapticFeedback.light()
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

// MARK: - 设置表单共享轻量控件（Stepper 调节行 / 分段选择器行）

private struct VeloStepperSettingRow<Value: Strideable>: View {
    let title: String
    var subtitle: String? = nil
    var subtitleHighlighted: Bool = false
    let valueText: String
    let unit: String
    var valueFontSize: CGFloat = 18
    var unitFontSize: CGFloat = 13
    let value: Binding<Value>
    let range: ClosedRange<Value>
    var step: Value.Stride = 1

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(VeloPalette.primaryText)

                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(subtitleHighlighted ? VeloPalette.primaryText : VeloPalette.secondaryText)
                }
            }

            Spacer(minLength: 8)

            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(valueText)
                    .font(VeloTypography.metric(size: valueFontSize, weight: .semibold))
                    .foregroundStyle(VeloPalette.primaryText)

                Text(unit)
                    .font(VeloTypography.metricUnit(size: unitFontSize, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)
            }

            Stepper("", value: value, in: range, step: step)
                .labelsHidden()
                .accessibilityLabel(title)
        }
        .padding(.vertical, 2)
    }
}

private struct VeloSegmentedPickerRow<Option: Hashable & Identifiable>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    let options: [Option]
    let pickerMaxWidth: CGFloat
    let selection: Binding<Option>
    let optionTitle: (Option) -> String

    var body: some View {
        Group {
            if dynamicTypeSize >= .xxLarge {
                stackedLayout
            } else {
                ViewThatFits(in: .horizontal) {
                    inlineLayout
                    stackedLayout
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var inlineLayout: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 8)

            Picker(title, selection: selection) {
                ForEach(options) { item in
                    Text(optionTitle(item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: pickerMaxWidth)
        }
    }

    private var stackedLayout: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.body)
                .foregroundStyle(VeloPalette.primaryText)

            Picker(title, selection: selection) {
                ForEach(options) { item in
                    Text(optionTitle(item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
        }
    }
}

#Preview {
    SettingsView()
        .environment(CyclingSessionManager())
        .environment(RideSettingsStore())
        .modelContainer(for: RideRecord.self, inMemory: true)
}

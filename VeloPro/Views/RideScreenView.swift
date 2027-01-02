//
//  RideScreenView.swift
//  VeloPro
//

import Foundation
import SwiftData
import SwiftUI
import UIKit

/// 骑行主视图显示模式：地图优先（默认） / 全屏大字码表（展开态）。
enum RideDisplayMode: Equatable {
    case map
    case dashboard
}

/// 骑行主页面：
/// - 待命地图态（`.idle`）将指标方格（时间 ｜ 速度 ｜ 距离，右上角 `↗↙` 展开全屏码表）、上拉快捷面板与底部操作行（宽大电光蓝「开始骑行」胶囊 + 等高圆形设置按钮）整合进单一悬浮圆角玻璃卡，地图完整延伸至屏幕底部与悬浮 TabBar 后方；
/// - 骑行态（`.riding` / `.autoPaused` / `.manualPaused`）隐藏原生底栏，保留独立悬浮指标方格与低矮可靠的操控底座（暂停 / 继续 + 长按结束 / 长按解锁，禁用上拉抽屉）；
/// - 全屏码表态在无缝画布上直接承接与地图态一致的操作按钮。
struct RideScreenView: View {
    @Environment(CyclingSessionManager.self) private var sessionManager
    @Environment(RideSettingsStore.self) private var settingsStore
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    let pendingCheckpoint: RideCheckpoint?
    let onTapRecoveryBanner: @MainActor () -> Void
    let onRideSaved: @MainActor (UUID) -> Void

    @State private var displayMode: RideDisplayMode = .map
    @State private var isSatelliteMapEnabled = false
    @State private var is3DMapEnabled = false
    @State private var mapTrackingMode: MapTrackingMode = .followLocation
    @State private var floatingSpeedDisplayMode: RideSpeedDisplayMode = .defaultMode
    @State private var isScreenLocked = false
    @State private var isUnlockControlPulsing = false
    @State private var unlockPulseTask: Task<Void, Never>?
    @State private var isStartingRide = false
    @State private var isFinishSheetPresented = false
    @State private var isSettingsSheetPresented = false
    @State private var isExternalDevicesSheetPresented = false
    @State private var isHealthHeartRateAuthorized = false
    @State private var heartRateAccessState: HeartRateAccessCheckState = .authorized
    @State private var isRequestingHeartRateAccess = false
    @State private var isQuickPanelExpanded = false
    @State private var bottomPanelHeight: CGFloat = 220
    @State private var headingTracker = CompassHeadingTracker()
    @State private var standbyTracker = ForegroundStandbyLocationTracker()

    init(
        pendingCheckpoint: RideCheckpoint? = nil,
        onTapRecoveryBanner: @escaping @MainActor () -> Void = {},
        onRideSaved: @escaping @MainActor (UUID) -> Void = { _ in }
    ) {
        self.pendingCheckpoint = pendingCheckpoint
        self.onTapRecoveryBanner = onTapRecoveryBanner
        self.onRideSaved = onRideSaved
    }

    private var liveState: LiveRideState {
        sessionManager.liveState
    }

    private var activeSettings: RideSettings {
        liveState.state.isActiveSession ? sessionManager.currentSettings : settingsStore.settings
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // 地图与全屏码表切换期间保持底层 MAMapView 实例常驻不销毁（隐藏态同步冻结高德 GPU 渲染），彻底消除切回闪烁重建
            mapStage
                .opacity(displayMode == .map ? 1 : 0)
                .allowsHitTesting(displayMode == .map)
                .accessibilityHidden(displayMode != .map)

            if displayMode == .dashboard {
                fullScreenDashboardStage
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if let errorMessage = sessionManager.lastErrorMessage {
                    floatingErrorBanner(message: errorMessage)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if liveState.state == .idle, let checkpoint = pendingCheckpoint {
                    floatingPendingCheckpointBanner(checkpoint: checkpoint)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 56)
        }
        .background(VeloPalette.canvas)
        .onChange(of: liveState.state, initial: true) { oldState, newState in
            UIApplication.shared.isIdleTimerDisabled = RideIdleTimerPolicy.shouldDisableIdleTimer(for: newState)
            if newState == .idle || newState == .finished {
                isScreenLocked = false
                if oldState != .idle {
                    displayMode = .map
                }
                isQuickPanelExpanded = false
                Task { @MainActor in
                    await refreshStandbyHeartRateAccessState()
                }
            } else if oldState == .idle, newState == .riding, settingsStore.settings.isScreenLockEnabled {
                isScreenLocked = true
            }
            if newState.isActiveSession {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    isQuickPanelExpanded = false
                }
            }
        }
        .onChange(of: settingsStore.settings, initial: true) { oldSettings, updatedSettings in
            sessionManager.syncPreferences(updatedSettings)
            if liveState.state.isActiveSession,
               oldSettings.isScreenLockEnabled != updatedSettings.isScreenLockEnabled {
                isScreenLocked = updatedSettings.isScreenLockEnabled
            }
        }
        .onDisappear {
            unlockPulseTask?.cancel()
            if RideIdleTimerPolicy.shouldResetIdleTimerOnDisappear(for: liveState.state) {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        .task {
            await refreshStandbyHeartRateAccessState()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active, !liveState.state.isActiveSession else { return }
            Task { @MainActor in
                await refreshStandbyHeartRateAccessState()
            }
        }
        .onChange(of: isQuickPanelExpanded) { _, expanded in
            guard expanded else { return }
            Task { @MainActor in
                await refreshStandbyHeartRateAccessState()
            }
        }
        .onChange(of: isSettingsSheetPresented) { _, presented in
            guard !presented, !liveState.state.isActiveSession else { return }
            Task { @MainActor in
                await refreshStandbyHeartRateAccessState()
            }
        }
        .onChange(of: isExternalDevicesSheetPresented) { _, presented in
            guard !presented else { return }
            Task { @MainActor in
                await refreshStandbyHeartRateAccessState()
            }
        }
        .sheet(isPresented: $isFinishSheetPresented) {
            RideFinishSheetView(
                initialTrackPoints: sessionManager.liveState.trackPoints,
                onRideSaved: onRideSaved
            )
            .presentationDragIndicator(.visible)
            .presentationBackground(VeloPalette.canvas)
        }
        .onChange(of: isFinishSheetPresented) { _, presented in
            if !presented,
               sessionManager.liveState.state.isActiveSession,
               !sessionManager.hasPendingFinalizedRide {
                sessionManager.clearFinishSheetStopAnchor()
            }
        }
        .sheet(isPresented: $isSettingsSheetPresented) {
            SettingsView()
                .presentationBackground(VeloPalette.canvas)
        }
        .sheet(isPresented: $isExternalDevicesSheetPresented) {
            NavigationStack {
                ExternalDevicesSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("完成") {
                                isExternalDevicesSheetPresented = false
                            }
                            .fontWeight(.semibold)
                            .foregroundStyle(VeloPalette.athleticBlue)
                        }
                    }
            }
            .presentationBackground(VeloPalette.canvasBackground)
        }
    }

    // MARK: - 地图态主舞台（待命态一体悬浮玻璃卡 / 骑行态悬浮数据方格 + 操控底座）

    private var mapStage: some View {
        ZStack(alignment: .bottom) {
            LiveRideMapView(
                liveState: liveState,
                headingTracker: headingTracker,
                standbyTracker: standbyTracker,
                isSatelliteEnabled: $isSatelliteMapEnabled,
                is3DEnabled: $is3DMapEnabled,
                trackingMode: $mapTrackingMode,
                isScreenLocked: isScreenLocked,
                isVisible: displayMode == .map,
                bottomInset: bottomPanelHeight,
                windServerSettings: activeSettings,
                onLockScreen: lockScreenAction,
                onLockedTap: pulseUnlockControlAction,
                onOpenSettings: openSettingsAction
            )

            Group {
                if liveState.state.isActiveSession {
                    VStack(spacing: 12) {
                        FloatingRideMetricsCardView(
                            liveState: liveState,
                            speedDisplayMode: $floatingSpeedDisplayMode,
                            isScreenLocked: isScreenLocked,
                            hasPairedCadenceSensor: activeSettings.activeCadenceSensor != nil,
                            onExpandDashboard: expandDashboardAction
                        )
                        .padding(.horizontal, 16)

                        activeBottomControlDock
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                } else {
                    VStack(spacing: 10) {
                        if heartRateAccessState.shouldShowStandbyPill {
                            standbyHeartRatePermissionPill(state: heartRateAccessState)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        idleUnifiedFloatingCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .animation(.easeInOut(duration: 0.22), value: heartRateAccessState)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                bottomPanelHeight = newHeight
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: liveState.state.isActiveSession)
    }

    // MARK: - 全屏大字码表态（无缝纯白/纯黑一体化画布，无独立白盒边框与投影）

    private var fullScreenDashboardStage: some View {
        VStack(spacing: 0) {
            RideDashboardGridView(
                liveState: liveState,
                settings: activeSettings,
                speedDisplayMode: $floatingSpeedDisplayMode,
                isScreenLocked: isScreenLocked,
                onCollapseToMap: {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                        displayMode = .map
                    }
                },
                onLockScreen: lockScreenAction,
                onLockedTap: pulseUnlockControlAction,
                onOpenSettings: openSettingsAction
            )

            if liveState.state.isActiveSession {
                activeRideControls
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
            } else {
                idleControlsRow
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    }

    // MARK: - 待命态静默心率权限自检胶囊（仅缺失/拒绝/缺能力且非骑行态显示）

    private func standbyHeartRatePermissionPill(state: HeartRateAccessCheckState) -> some View {
        let text = state.standbyPillText ?? ""

        return Button {
            handleStandbyHeartRatePermissionTap(state: state)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "heart.slash")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeloPalette.semanticHeartRate)

                Text(text)
                    .font(.system(size: 12.5, weight: .medium, design: .default))
                    .foregroundStyle(VeloPalette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(VeloPalette.secondaryText)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .veloFloatingGlassCapsule()
        }
        .buttonStyle(.veloTactilePress)
        .disabled(isRequestingHeartRateAccess)
        .accessibilityLabel(text)
    }

    private func refreshStandbyHeartRateAccessState() async {
        let accessState = await HealthKitWorkoutService.shared.checkHeartRateAccessState()
        let workoutAuthorized = await HealthKitWorkoutService.shared.isWorkoutAuthorized()
        heartRateAccessState = accessState
        isHealthHeartRateAuthorized = workoutAuthorized && !accessState.shouldShowStandbyPill
    }

    private func handleStandbyHeartRatePermissionTap(state: HeartRateAccessCheckState) {
        HapticFeedback.light()
        if state.prefersDirectAuthorizationRequest {
            guard !isRequestingHeartRateAccess else { return }
            isRequestingHeartRateAccess = true
            Task { @MainActor in
                defer { isRequestingHeartRateAccess = false }
                _ = await HealthKitWorkoutService.shared.requestAuthorizationOutcome()
                await refreshStandbyHeartRateAccessState()
            }
        } else if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }

    // MARK: - 顶部悬浮错误提示条

    private func floatingErrorBanner(message: String) -> some View {
        let isLocationDenied = message == "未获得定位权限"

        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeloPalette.destructiveRed)

            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(2)

            Spacer(minLength: 6)

            if isLocationDenied {
                Button("前往设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeloPalette.athleticBlue)
                .buttonStyle(.plain)
            }

            Button("关闭") {
                withAnimation(.easeOut(duration: 0.2)) {
                    sessionManager.clearErrorMessage()
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(VeloPalette.secondaryText)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .veloFloatingGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func floatingPendingCheckpointBanner(checkpoint: RideCheckpoint) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeloPalette.statusAmber)

            Text("有未结束骑行（\(RideMetricsFormatter.distanceKm(checkpoint.totalDistance)) km）")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)

            Spacer(minLength: 6)

            Button("继续处理") {
                HapticFeedback.light()
                onTapRecoveryBanner()
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(VeloPalette.athleticBlue)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .veloFloatingGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 骑行中（非 .idle）简洁低矮底部操控底座（禁用上拉抽屉）

    private var activeBottomControlDock: some View {
        VStack(spacing: 0) {
            activeRideControls
                .padding(.horizontal, 24)
                .padding(.top, 14)
                .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity)
        .background { dockBackground }
    }

    // MARK: - 骑行中操控按钮组（地图一体化面板与全屏码表无缝共用）

    @ViewBuilder
    private var activeRideControls: some View {
        Group {
            if isScreenLocked {
                CircularLongPressHoldButton(
                    label: "长按解锁",
                    systemImage: "lock.open.fill",
                    duration: 1.0,
                    diameter: 72,
                    fillColor: VeloPalette.accent,
                    iconColor: VeloPalette.accentForeground,
                    ringColor: VeloPalette.accent,
                    labelColor: VeloPalette.primaryText
                ) {
                    isScreenLocked = false
                }
                .scaleEffect(isUnlockControlPulsing ? 1.08 : 1.0)
                .animation(.spring(response: 0.22, dampingFraction: 0.62), value: isUnlockControlPulsing)
            } else if liveState.state == .manualPaused || liveState.state == .autoPaused {
                pausedControlsRow
            } else {
                ridingPauseControl
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: liveState.state)
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: isScreenLocked)
    }

    // MARK: - 待命态（.idle）一体悬浮圆角玻璃卡（指标 + 上拉快捷面板 + 主操作行）

    private var idleUnifiedFloatingCard: some View {
        VStack(spacing: 0) {
            // 顶部短横条（轻点或上下滑动展开/收起快捷开关面板）
            dockGrabberArea

            // 核心指标区（独立子视图收敛 1Hz 观测）
            FloatingRideMetricsContentView(
                liveState: liveState,
                speedDisplayMode: $floatingSpeedDisplayMode,
                isScreenLocked: isScreenLocked,
                hasPairedCadenceSensor: activeSettings.activeCadenceSensor != nil,
                topPadding: 8,
                bottomPadding: 12,
                onExpandDashboard: expandDashboardAction
            )

            // 展开后的极简快捷开关列表（直接融入玻璃卡，不套嵌套小灰盒）
            if isQuickPanelExpanded {
                HairlineDivider(axis: .horizontal)
                    .opacity(0.45)
                    .padding(.horizontal, 16)

                quickOptionsPanel
                    .padding(.vertical, 4)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // 饱满平衡 2 键操作行：宽大电光蓝「开始骑行」胶囊 + 等高 52pt 圆形设置按钮
            idleControlsRow
                .padding(.horizontal, 14)
                .padding(.top, isQuickPanelExpanded ? 6 : 2)
                .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity)
        .veloFloatingGlass(
            in: RoundedRectangle(cornerRadius: 24, style: .continuous),
            material: .regularMaterial,
            shadowRadius: 12,
            shadowY: 4
        )
        .gesture(dockSwipeGesture)
    }

    private var dockBackground: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: 24,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: 24,
            style: .continuous
        )
        .fill(.regularMaterial)
        .overlay(alignment: .top) {
            HairlineDivider(axis: .horizontal)
                .opacity(0.45)
                .padding(.horizontal, 24)
        }
        .ignoresSafeArea(edges: .bottom)
    }

    private var dockGrabberArea: some View {
        Button {
            toggleQuickPanel()
        } label: {
            VStack(spacing: 0) {
                Capsule()
                    .fill(Color(uiColor: .systemGray4))
                    .frame(width: 36, height: 4)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isQuickPanelExpanded ? "收起快捷面板" : "展开快捷面板")
    }

    private var dockSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .local)
            .onEnded { value in
                let verticalDrag = value.translation.height
                if verticalDrag < -28, !isQuickPanelExpanded {
                    setQuickPanelExpanded(true)
                } else if verticalDrag > 28, isQuickPanelExpanded {
                    setQuickPanelExpanded(false)
                }
            }
    }

    // MARK: - 未开始（.idle）：宽大电光蓝「开始骑行」胶囊 + 右侧等高 52pt 圆形设置按钮

    private var idleControlsRow: some View {
        HStack(alignment: .center, spacing: 10) {
            startCapsuleButton
            quickSettingsButton
        }
    }

    private var startCapsuleButton: some View {
        Button {
            startRideAction()
        } label: {
            HStack(spacing: 8) {
                if isStartingRide {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Text(isStartingRide ? "启动中" : "开始骑行")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(VeloPalette.athleticBlue, in: Capsule())
        }
        .buttonStyle(.veloTactilePress)
        .disabled(isStartingRide)
        .accessibilityLabel(isStartingRide ? "正在启动骑行" : "开始骑行")
    }

    private var quickSettingsButton: some View {
        Button {
            HapticFeedback.light()
            isQuickPanelExpanded = false
            isSettingsSheetPresented = true
        } label: {
            Circle()
                .fill(Color(uiColor: .secondarySystemFill))
                .frame(width: 52, height: 52)
                .overlay {
                    Circle()
                        .strokeBorder(VeloPalette.hairline.opacity(0.35), lineWidth: 0.5)
                }
                .overlay {
                    Image(systemName: "gearshape")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(VeloPalette.primaryText)
                }
        }
        .buttonStyle(.veloTactilePress)
        .accessibilityLabel("打开设置")
    }

    // MARK: - 骑行中（.riding / .autoPaused）：中央高反差暂停圆按钮

    private var ridingPauseControl: some View {
        Button {
            HapticFeedback.medium()
            sessionManager.manualPause()
        } label: {
            VStack(spacing: 8) {
                Circle()
                    .fill(VeloPalette.accent)
                    .frame(width: 72, height: 72)
                    .overlay {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(VeloPalette.accentForeground)
                    }
                    .frame(width: 86, height: 86)

                Text("暂停")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeloPalette.primaryText)
            }
        }
        .buttonStyle(.veloTactilePress)
        .accessibilityLabel("暂停骑行")
    }

    // MARK: - 暂停中（.manualPaused）：左运动绿继续 ｜ 右系统红环形进度长按结束

    private var pausedControlsRow: some View {
        HStack(alignment: .top, spacing: 44) {
            Button {
                HapticFeedback.medium()
                sessionManager.manualResume()
            } label: {
                VStack(spacing: 8) {
                    Circle()
                        .fill(VeloPalette.athleticGreen)
                        .frame(width: 72, height: 72)
                        .overlay {
                            Image(systemName: "play.fill")
                                .font(.system(size: 26, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: 2)
                        }
                        .frame(width: 86, height: 86)

                    Text("继续")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)
                }
            }
            .buttonStyle(.veloTactilePress)
            .accessibilityLabel("继续骑行")

            CircularLongPressHoldButton(
                label: "长按结束",
                systemImage: "stop.fill",
                duration: 1.1,
                diameter: 72,
                fillColor: VeloPalette.destructiveRed,
                iconColor: .white,
                ringColor: VeloPalette.destructiveRed,
                labelColor: VeloPalette.destructiveRed
            ) {
                isQuickPanelExpanded = false
                sessionManager.freezeAutoPauseForFinishSheet()
                isFinishSheetPresented = true
            }
        }
    }

    // MARK: - 上拉快捷开关列表（自动暂停 / 声音提示 / 心率传感器）

    private var quickOptionsPanel: some View {
        @Bindable var bindableStore = settingsStore

        return VStack(spacing: 0) {
            // 1. 自动暂停
            quickToggleRow(
                icon: "pause.circle",
                title: "自动暂停",
                isOn: $bindableStore.settings.isAutoPauseEnabled
            )

            quickPanelSeparator

            // 2. 声音提示（循环切换：提示音 -> 语音 -> 关闭）
            Button {
                HapticFeedback.light()
                settingsStore.settings.audioCueMode = settingsStore.settings.audioCueMode.next
            } label: {
                quickStatusRow(
                    icon: "speaker.wave.2",
                    iconColor: VeloPalette.primaryText,
                    title: "声音提示",
                    detail: settingsStore.settings.audioCueStatusText,
                    detailColor: settingsStore.settings.audioCueMode.isEnabled
                        ? VeloPalette.primaryText
                        : VeloPalette.secondaryText,
                    trailingSymbol: "chevron.up.chevron.down"
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            quickPanelSeparator

            // 3. 心率传感器（独立子视图收敛 1Hz 心率观测，待命态诚实呈现 Apple 健康授权就绪态，轻点直达外接设备）
            HeartRateQuickStatusRowView(
                liveState: liveState,
                isHealthAuthorized: isHealthHeartRateAuthorized,
                onTap: openExternalDevicesAction
            )

            // 4. 踏频传感器（仅已绑定且启用的踏频传感器展示，独立子视图收敛 1Hz 观测，停用/未绑定用户 0 干扰）
            if let pairedCadenceSensor = settingsStore.settings.activeCadenceSensor {
                quickPanelSeparator
                CadenceQuickStatusRowView(
                    liveState: liveState,
                    pairedSensor: pairedCadenceSensor,
                    onTap: openExternalDevicesAction
                )
            }

            // 5. 电变状态（仅已绑定且启用的电变展示，独立叶节点子视图收敛档位与电量观测，停用/未绑定用户 0 干扰）
            if let pairedDi2Device = settingsStore.settings.activeDi2Device {
                quickPanelSeparator
                Di2QuickStatusRowView(
                    liveState: liveState,
                    pairedDevice: pairedDi2Device,
                    drivetrainConfig: settingsStore.settings.di2DrivetrainConfig,
                    onTap: openExternalDevicesAction
                )
            }
        }
    }

    private func quickToggleRow(
        icon: String,
        title: String,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(VeloPalette.primaryText)
                .frame(width: 24)

            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(VeloPalette.primaryText)

            Spacer(minLength: 8)

            Toggle("", isOn: isOn)
                .labelsHidden()
                .accessibilityLabel(title)
        }
        .padding(.horizontal, 16)
        .frame(height: 54)
    }

    private func quickStatusRow(
        icon: String,
        iconColor: Color,
        title: String,
        detail: String,
        detailColor: Color,
        trailingSymbol: String? = nil
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(iconColor)
                .frame(width: 24)

            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Text(detail)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(detailColor)
                    .lineLimit(1)

                if let trailingSymbol {
                    Image(systemName: trailingSymbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 54)
    }

    private var quickPanelSeparator: some View {
        Rectangle()
            .fill(VeloPalette.hairline.opacity(0.35))
            .frame(height: 0.5)
            .padding(.leading, 52)
    }

    // MARK: - 动作

    private func expandDashboardAction() {
        HapticFeedback.light()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
            isQuickPanelExpanded = false
            displayMode = .dashboard
        }
    }

    private func toggleQuickPanel() {
        setQuickPanelExpanded(!isQuickPanelExpanded)
    }

    private func setQuickPanelExpanded(_ expanded: Bool) {
        HapticFeedback.light()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            isQuickPanelExpanded = expanded
        }
    }

    private func openSettingsAction() {
        guard !isScreenLocked else { return }
        isQuickPanelExpanded = false
        isSettingsSheetPresented = true
    }

    private func openExternalDevicesAction() {
        guard !isScreenLocked else { return }
        HapticFeedback.light()
        isQuickPanelExpanded = false
        isExternalDevicesSheetPresented = true
    }

    private func lockScreenAction() {
        guard liveState.state.isActiveSession, !isScreenLocked else { return }
        HapticFeedback.medium()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
            isQuickPanelExpanded = false
            isScreenLocked = true
        }
    }

    private func pulseUnlockControlAction() {
        guard isScreenLocked else { return }
        HapticFeedback.light()
        unlockPulseTask?.cancel()
        isUnlockControlPulsing = true
        unlockPulseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            isUnlockControlPulsing = false
        }
    }

    private func startRideAction() {
        guard !isStartingRide else { return }
        if pendingCheckpoint != nil || sessionManager.pendingUnrecoveredCheckpoint != nil {
            HapticFeedback.light()
            onTapRecoveryBanner()
            return
        }
        isStartingRide = true
        withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
            isQuickPanelExpanded = false
        }

        HapticFeedback.medium()

        let settings = settingsStore.settings
        Task { @MainActor in
            await sessionManager.startRide(settings: settings)
            isStartingRide = false
        }
    }
}

// MARK: - 独立 1Hz 遥测数据子视图（将高频数值观测与外层 RideScreenView / 地图容器彻底隔离）

/// 骑行态独立悬浮“骑行”数据方格（包裹共享内容子视图，仅叶节点订阅 1Hz 数值更新）。
private struct FloatingRideMetricsCardView: View {
    let liveState: LiveRideState
    @Binding var speedDisplayMode: RideSpeedDisplayMode
    let isScreenLocked: Bool
    let hasPairedCadenceSensor: Bool
    let onExpandDashboard: () -> Void

    var body: some View {
        FloatingRideMetricsContentView(
            liveState: liveState,
            speedDisplayMode: $speedDisplayMode,
            isScreenLocked: isScreenLocked,
            hasPairedCadenceSensor: hasPairedCadenceSensor,
            topPadding: 14,
            bottomPadding: 14,
            onExpandDashboard: onExpandDashboard
        )
        .frame(maxWidth: .infinity)
        .veloFloatingGlass(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            material: .regularMaterial,
            shadowRadius: 10,
            shadowY: 3
        )
    }
}

/// 悬浮“骑行”指标核心内容（待命一体玻璃卡与骑行态独立方格共用，仅此子视图订阅 1Hz 时间/速度/距离/踏频更新）。
private struct FloatingRideMetricsContentView: View {
    let liveState: LiveRideState
    @Binding var speedDisplayMode: RideSpeedDisplayMode
    let isScreenLocked: Bool
    let hasPairedCadenceSensor: Bool
    let topPadding: CGFloat
    let bottomPadding: CGFloat
    let onExpandDashboard: () -> Void

    private var shouldShowCadenceStrip: Bool {
        (hasPairedCadenceSensor && liveState.state.isActiveSession)
            || liveState.currentCadence != nil
    }

    private var isPaused: Bool {
        liveState.state == .autoPaused || liveState.state == .manualPaused
    }

    var body: some View {
        let speedText = RideMetricsFormatter.speedKmh(
            speedDisplayMode.resolvedSpeedMetersPerSecond(
                averageMovingSpeed: liveState.averageMovingSpeed,
                currentSpeed: liveState.currentSpeed
            )
        )

        VStack(spacing: 0) {
            if isPaused {
                floatingCardHeader
                    .padding(.top, topPadding)
                    .padding(.bottom, 6)
            }

            VStack(spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    floatingCardValueText(
                        RideMetricsFormatter.compactDuration(liveState.movingTime),
                        size: 25
                    )

                    Button {
                        toggleSpeedDisplayMode()
                    } label: {
                        floatingCardValueText(
                            speedText,
                            size: 36,
                            tracking: -0.5
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isScreenLocked)
                    .accessibilityLabel(speedDisplayMode.accessibilityLabel)
                    .accessibilityValue("\(speedText) 公里每小时")

                    floatingCardValueText(
                        RideMetricsFormatter.distanceKm(liveState.totalDistance),
                        size: 25
                    )
                }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    floatingCardLabelText("时间")

                    Button {
                        toggleSpeedDisplayMode()
                    } label: {
                        floatingCardLabelText(speedDisplayMode.label)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isScreenLocked)
                    .accessibilityHidden(true)

                    floatingCardLabelText("距离 km")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, isPaused ? 2 : topPadding)
            .padding(.bottom, shouldShowCadenceStrip ? 12 : bottomPadding)

            if shouldShowCadenceStrip {
                HairlineDivider(axis: .horizontal)
                    .padding(.horizontal, 14)

                LiveCadenceCompactStripView(liveState: liveState)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                guard !isScreenLocked else { return }
                onExpandDashboard()
            } label: {
                DiagonalResizeGlyph(mode: .expand, size: 15)
                    .foregroundStyle(isScreenLocked ? Color.secondary.opacity(0.45) : Color.primary)
                    .padding(.top, isPaused ? max(6, topPadding - 2) : max(6, topPadding - 4))
                    .padding(.trailing, 12)
                    .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.veloTactilePress)
            .disabled(isScreenLocked)
            .accessibilityLabel("展开全屏大字码表")
        }
    }

    @ViewBuilder
    private var floatingCardHeader: some View {
        switch liveState.state {
        case .autoPaused:
            pauseStatusBadge("自动暂停")
        case .manualPaused:
            pauseStatusBadge("已暂停")
        case .idle, .riding, .finished:
            EmptyView()
        }
    }

    private func pauseStatusBadge(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.black)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(VeloPalette.pausedYellow, in: Capsule())
    }

    private func toggleSpeedDisplayMode() {
        guard !isScreenLocked else { return }
        HapticFeedback.light()
        withAnimation(.easeInOut(duration: 0.16)) {
            speedDisplayMode.toggle()
        }
    }

    private func floatingCardValueText(
        _ value: String,
        size: CGFloat,
        tracking: CGFloat = 0
    ) -> some View {
        VeloCondensedValueText(
            text: value,
            size: size,
            weight: .semibold,
            tracking: tracking,
            isLiveTicking: true
        )
        .frame(maxWidth: .infinity)
    }

    private func floatingCardLabelText(_ label: String) -> some View {
        VeloMetricCaptionText(
            text: label,
            size: 12,
            weight: .medium,
            useSystemFont: true
        )
        .frame(maxWidth: .infinity)
    }
}

/// 快捷面板心率传感器状态行（独立收敛 1Hz 心率观测，不触发外层 `RideScreenView` 重建）。
private struct HeartRateQuickStatusRowView: View {
    let liveState: LiveRideState
    let isHealthAuthorized: Bool
    let onTap: () -> Void

    private var statusDisplay: (text: String, iconTint: Color, textTint: Color) {
        switch liveState.heartRateSignalStatus {
        case .active:
            if let hr = liveState.currentHeartRate {
                return ("\(hr) bpm · 已连接", VeloPalette.semanticHeartRate, VeloPalette.statusGreen)
            }
            return ("已连接", VeloPalette.semanticHeartRate, VeloPalette.statusGreen)
        case .stale:
            return ("心率中断", VeloPalette.statusAmber, VeloPalette.statusAmber)
        case .noSignal:
            if !liveState.state.isActiveSession {
                if isHealthAuthorized {
                    return ("已就绪", VeloPalette.statusGreen, VeloPalette.primaryText)
                }
                return ("未授权", .secondary, .secondary)
            }
            return ("未连接", .secondary, .secondary)
        }
    }

    var body: some View {
        let status = statusDisplay

        Button(action: onTap) {
            HStack(spacing: 12) {
                Image(systemName: liveState.heartRateSignalStatus == .active ? "heart.fill" : "heart")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(status.iconTint)
                    .frame(width: 24)

                Text("心率传感器")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Text(status.text)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(status.textTint)
                        .lineLimit(1)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 悬浮数据方格底部轻量化实时踏频条（仅在已绑定传感器且骑行中或有读数时渲染，独立收敛踏频观测）。
private struct LiveCadenceCompactStripView: View {
    let liveState: LiveRideState

    private var trailingStatus: (text: String, color: Color) {
        switch liveState.cadenceConnectionState {
        case .wrongModeSpeedOnly:
            return ("模式不符", VeloPalette.statusAmber)
        case .bluetoothUnavailable:
            return ("蓝牙关闭", VeloPalette.statusAmber)
        case .connecting where liveState.currentCadence == nil:
            return ("连接中", VeloPalette.secondaryText)
        default:
            if let average = liveState.averageCadence {
                return ("均频 \(average) RPM", VeloPalette.secondaryText)
            }
            return (liveState.cadenceConnectionState.displayName, VeloPalette.secondaryText)
        }
    }

    var body: some View {
        let status = trailingStatus

        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("踏频")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeloPalette.secondaryText)

            VeloMetricValueText(
                value: RideMetricsFormatter.cadence(liveState.currentCadence),
                unit: "RPM",
                valueFontSize: 20,
                valueWeight: .semibold,
                unitFontSize: 11.5,
                unitWeight: .medium,
                valueColor: liveState.currentCadence == nil
                    ? VeloPalette.secondaryText.opacity(0.6)
                    : VeloPalette.primaryText,
                unitSpacing: 2,
                isLiveTicking: true
            )

            Spacer(minLength: 8)

            Text(status.text)
                .font(VeloTypography.liveTimerMetric(size: 12, weight: .medium))
                .foregroundStyle(status.color)
                .lineLimit(1)
        }
    }
}

/// 快捷面板踏频传感器状态行（独立收敛 1Hz 踏频观测，仅用户已绑定传感器时展示）。
private struct CadenceQuickStatusRowView: View {
    let liveState: LiveRideState
    let pairedSensor: CadenceSensorBinding
    let onTap: () -> Void

    private var statusDisplay: (text: String, iconTint: Color, textTint: Color) {
        switch liveState.cadenceConnectionState {
        case .wrongModeSpeedOnly:
            return ("模式不符", VeloPalette.statusAmber, VeloPalette.statusAmber)
        case .bluetoothUnavailable:
            return ("蓝牙关闭", VeloPalette.statusAmber, VeloPalette.statusAmber)
        case .connected:
            if let rpm = liveState.currentCadence {
                return ("\(rpm) RPM · 已连接", VeloPalette.statusGreen, VeloPalette.statusGreen)
            }
            return ("已连接", VeloPalette.statusGreen, VeloPalette.statusGreen)
        case .connecting:
            return ("连接中", VeloPalette.primaryText, VeloPalette.secondaryText)
        case .scanning:
            return ("搜索中", VeloPalette.primaryText, VeloPalette.secondaryText)
        case .disconnected:
            let battery = liveState.cadenceBatteryLevel ?? pairedSensor.lastBatteryLevel
            if let battery {
                return ("\(pairedSensor.displayName) · \(battery)%", .secondary, .secondary)
            }
            return (pairedSensor.displayName, .secondary, .secondary)
        }
    }

    var body: some View {
        let status = statusDisplay

        Button(action: onTap) {
            HStack(spacing: 12) {
                Image(systemName: "dial.medium")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(status.iconTint)
                    .frame(width: 24)

                Text("踏频传感器")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Text(status.text)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(status.textTint)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 快捷面板电变状态文案格式化纯逻辑（便于单元测试验证已连接/待机/低电/档位组合展示）。
nonisolated enum Di2QuickStatusFormatter: Sendable {
    enum Tone: Equatable, Sendable {
        case connected
        case connecting
        case warning
        case lowBattery
        case neutral
    }

    struct DisplayState: Equatable, Sendable {
        let detailText: String
        let tone: Tone
    }

    static func format(
        connectionState: Di2ConnectionState,
        currentGear: Di2GearState?,
        drivetrainConfig: Di2DrivetrainConfig,
        liveBatteryLevel: Int?,
        cachedBatteryLevel: Int?
    ) -> DisplayState {
        let battery = liveBatteryLevel ?? cachedBatteryLevel
        let batteryText = battery.map { "主电池 \($0)%" }
        let isLowBattery = (battery ?? 100) <= BLEDeviceConnectionGuard.BatteryReadPolicy.directPrimary.lowBatteryWarningThresholdPercent

        switch connectionState {
        case .bluetoothUnavailable:
            return DisplayState(detailText: "蓝牙关闭", tone: .warning)
        case .connected:
            var parts: [String] = []
            if let currentGear {
                if let resolved = drivetrainConfig.resolveGear(
                    frontIndex: currentGear.frontGearIndex,
                    rearIndex: currentGear.rearGearIndex
                ) {
                    parts.append(resolved.combinationText)
                } else {
                    parts.append("\(currentGear.rearGearIndex)档")
                }
            } else {
                parts.append("已连接")
            }
            if let batteryText {
                parts.append(batteryText)
            }
            return DisplayState(
                detailText: parts.joined(separator: " · "),
                tone: isLowBattery ? .lowBattery : .connected
            )
        case .connecting:
            if let batteryText {
                return DisplayState(detailText: "连接中 · \(batteryText)", tone: .connecting)
            }
            return DisplayState(detailText: "连接中", tone: .connecting)
        case .scanning:
            return DisplayState(detailText: "搜索中", tone: .connecting)
        case .disconnected:
            if let batteryText {
                return DisplayState(
                    detailText: batteryText,
                    tone: isLowBattery ? .lowBattery : .neutral
                )
            }
            return DisplayState(detailText: "未连接", tone: .neutral)
        }
    }
}

/// 快捷面板电变状态行（独立叶节点子视图，收敛 Di2 档位与电量观测，绝不泄漏至顶层 `RideScreenView.body`）。
private struct Di2QuickStatusRowView: View {
    let liveState: LiveRideState
    let pairedDevice: Di2DeviceBinding
    let drivetrainConfig: Di2DrivetrainConfig
    let onTap: () -> Void

    private var resolvedDisplay: (text: String, iconTint: Color, textTint: Color) {
        let formatted = Di2QuickStatusFormatter.format(
            connectionState: liveState.di2ConnectionState,
            currentGear: liveState.currentDi2Gear,
            drivetrainConfig: drivetrainConfig,
            liveBatteryLevel: liveState.di2BatteryLevel,
            cachedBatteryLevel: pairedDevice.lastBatteryLevel
        )
        switch formatted.tone {
        case .connected:
            return (formatted.detailText, VeloPalette.statusGreen, VeloPalette.statusGreen)
        case .connecting:
            return (formatted.detailText, VeloPalette.primaryText, VeloPalette.secondaryText)
        case .warning:
            return (formatted.detailText, VeloPalette.statusAmber, VeloPalette.statusAmber)
        case .lowBattery:
            return (formatted.detailText, VeloPalette.destructiveRed, VeloPalette.destructiveRed)
        case .neutral:
            return (formatted.detailText, .secondary, .secondary)
        }
    }

    var body: some View {
        let status = resolvedDisplay

        Button(action: onTap) {
            HStack(spacing: 12) {
                Image(systemName: "gearshape.2")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(status.iconTint)
                    .frame(width: 24)

                Text("电变状态")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Text(status.text)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(status.textTint)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("电变状态，\(status.text)")
    }
}

#Preview {
    RideScreenView()
        .environment(CyclingSessionManager())
        .environment(RideSettingsStore())
        .modelContainer(for: RideRecord.self, inMemory: true)
}
